//! TMDB matching and season/episode derivation.

pub mod enrichment;
pub mod matcher;
mod wire;

use regex::Regex;
use reqwest::{
    header::{HeaderMap, HeaderValue, ACCEPT, AUTHORIZATION},
    Method, Url,
};
use serde::{Deserialize, Serialize};
use std::sync::OnceLock;
use thiserror::Error;
use unicode_normalization::UnicodeNormalization;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum MediaType {
    Movie,
    Tv,
    Collection,
}

impl Default for MediaType {
    fn default() -> Self {
        Self::Movie
    }
}

#[derive(Debug, Error)]
pub enum TmdbError {
    #[error("TMDB API key is not configured")]
    NotConfigured,
    #[error("invalid TMDB endpoint: {0}")]
    InvalidEndpoint(String),
    #[error("HTTP: {0}")]
    Http(#[from] ocp_http::HttpError),
    #[error("TMDB response: {0}")]
    Response(String),
    #[error("JSON: {0}")]
    Json(#[from] serde_json::Error),
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub struct TmdbSearchResult {
    pub id: i64,
    #[serde(default)]
    pub media_type: MediaType,
    pub title: Option<String>,
    pub original_title: Option<String>,
    pub name: Option<String>,
    pub original_name: Option<String>,
    pub release_date: Option<String>,
    pub first_air_date: Option<String>,
    pub popularity: Option<f64>,
    pub overview: Option<String>,
    pub poster_path: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub struct TmdbSeason {
    pub season_number: i64,
    pub name: Option<String>,
    pub overview: Option<String>,
    pub poster_path: Option<String>,
    #[serde(default)]
    pub episodes: Vec<TmdbEpisode>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub struct TmdbEpisode {
    pub id: i64,
    pub episode_number: i64,
    pub name: Option<String>,
    pub overview: Option<String>,
    pub still_path: Option<String>,
    pub air_date: Option<String>,
    pub runtime: Option<i64>,
    pub vote_average: Option<f64>,
}

pub struct TmdbClient<T = reqwest::Client> {
    api_key: String,
    api_base: String,
    http: ocp_http::HttpClient<T>,
}

impl TmdbClient<reqwest::Client> {
    pub fn new(api_key: impl Into<String>) -> Self {
        Self::with_endpoint(api_key, "https://api.themoviedb.org/3")
    }
    pub fn with_endpoint(api_key: impl Into<String>, api_base: impl Into<String>) -> Self {
        Self {
            api_key: api_key.into(),
            api_base: api_base.into(),
            http: ocp_http::HttpClient::new().retry_rate_limits_only(),
        }
    }
}

impl<T: ocp_http::HttpTransport> TmdbClient<T> {
    pub fn with_http(
        api_key: impl Into<String>,
        api_base: impl Into<String>,
        http: ocp_http::HttpClient<T>,
    ) -> Self {
        Self {
            api_key: api_key.into().trim().to_owned(),
            api_base: api_base.into(),
            http: http.retry_rate_limits_only(),
        }
    }

    fn endpoint(
        &self,
        path: &str,
        language: &str,
        query: &[(&str, String)],
    ) -> Result<Url, TmdbError> {
        let api_key = self.api_key.trim();
        if api_key.is_empty() {
            return Err(TmdbError::NotConfigured);
        }
        let mut base =
            Url::parse(&self.api_base).map_err(|e| TmdbError::InvalidEndpoint(e.to_string()))?;
        if !matches!(base.scheme(), "http" | "https") {
            return Err(TmdbError::InvalidEndpoint(
                "scheme must be http or https".into(),
            ));
        }
        if base.scheme() == "http" && !ocp_http::is_local_or_private_host(&base) {
            return Err(TmdbError::InvalidEndpoint(
                "public TMDB endpoint must use https".into(),
            ));
        }
        let prefix = base.path().trim_end_matches('/');
        base.set_path(&format!("{prefix}/{}", path.trim_start_matches('/')));
        {
            let mut pairs = base.query_pairs_mut();
            if api_key.starts_with("eyJ") {
                pairs.append_pair("language", language);
            } else {
                pairs.append_pair("api_key", api_key);
                pairs.append_pair("language", language);
            }
            for (key, value) in query {
                pairs.append_pair(key, value);
            }
        }
        Ok(base)
    }

    async fn get<R: for<'de> Deserialize<'de>>(
        &self,
        path: &str,
        language: &str,
        query: &[(&str, String)],
    ) -> Result<R, TmdbError> {
        let url = self.endpoint(path, language, query)?;
        let mut headers = HeaderMap::new();
        headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
        let api_key = self.api_key.trim();
        if api_key.starts_with("eyJ") {
            let value = HeaderValue::from_str(&format!("Bearer {api_key}"))
                .map_err(|e| TmdbError::InvalidEndpoint(e.to_string()))?;
            headers.insert(AUTHORIZATION, value);
        }
        let bytes = self.http.bytes(Method::GET, url, headers, None).await?;
        let value = wire::decode(&bytes).map_err(TmdbError::Response)?;
        serde_json::from_value(value).map_err(Into::into)
    }

    /// Requires authenticated configuration data, not merely a nonempty key or HTTP 200.
    pub async fn validate_access(&self) -> Result<(), TmdbError> {
        #[derive(Deserialize)]
        struct Images {
            secure_base_url: String,
            poster_sizes: Vec<String>,
        }
        #[derive(Deserialize)]
        struct Configuration {
            images: Images,
            change_keys: Vec<String>,
        }
        let config: Configuration = self.get("configuration", "en-US", &[]).await?;
        let image_url = Url::parse(&config.images.secure_base_url)
            .map_err(|_| TmdbError::Response("invalid configuration image URL".into()))?;
        if image_url.scheme() != "https"
            || config.images.poster_sizes.is_empty()
            || config.change_keys.is_empty()
        {
            return Err(TmdbError::Response(
                "incomplete TMDB configuration response".into(),
            ));
        }
        Ok(())
    }

    pub async fn search(
        &self,
        query: &str,
        media_type: MediaType,
        year: Option<i64>,
        language: &str,
    ) -> Result<Vec<TmdbSearchResult>, TmdbError> {
        self.read_search(query, media_type, year, language, false)
            .await
    }

    pub async fn search_checked(
        &self,
        query: &str,
        media_type: MediaType,
        year: Option<i64>,
        language: &str,
    ) -> Result<Vec<TmdbSearchResult>, TmdbError> {
        self.read_search(query, media_type, year, language, true)
            .await
    }

    async fn read_search(
        &self,
        query: &str,
        media_type: MediaType,
        year: Option<i64>,
        language: &str,
        strict: bool,
    ) -> Result<Vec<TmdbSearchResult>, TmdbError> {
        let mut params = vec![("query", query.to_owned())];
        if let Some(year) = year {
            match media_type {
                MediaType::Movie => params.push(("year", year.to_string())),
                MediaType::Tv => params.push(("first_air_date_year", year.to_string())),
                MediaType::Collection => {}
            }
        }
        let endpoint = match media_type {
            MediaType::Movie => "search/movie",
            MediaType::Tv => "search/tv",
            MediaType::Collection => "search/collection",
        };
        let raw: serde_json::Value = self.get(endpoint, language, &params).await?;
        let raw = object(&raw)?;
        if strict {
            let Some(results) = raw.get("results").and_then(serde_json::Value::as_array) else {
                return Err(TmdbError::Response(
                    "search response has no results array".into(),
                ));
            };
            if !results.iter().all(serde_json::Value::is_object) {
                return Err(TmdbError::Response(
                    "search response contains non-object results".into(),
                ));
            }
        }
        Ok(entries(raw, "results")
            .filter_map(|entry| {
                Some(TmdbSearchResult {
                    id: integer(entry, "id")?,
                    media_type,
                    title: text(entry, "title"),
                    original_title: text(entry, "original_title"),
                    name: text(entry, "name"),
                    original_name: text(entry, "original_name"),
                    release_date: text(entry, "release_date"),
                    first_air_date: text(entry, "first_air_date"),
                    popularity: number(entry, "popularity"),
                    overview: text(entry, "overview"),
                    poster_path: text(entry, "poster_path"),
                })
            })
            .collect())
    }

    pub async fn entity(
        &self,
        id: i64,
        media_type: MediaType,
        language: &str,
    ) -> Result<TmdbEntity, TmdbError> {
        self.read_entity(id, media_type, language, false).await
    }

    pub async fn entity_checked(
        &self,
        id: i64,
        media_type: MediaType,
        language: &str,
    ) -> Result<TmdbEntity, TmdbError> {
        self.read_entity(id, media_type, language, true).await
    }

    async fn read_entity(
        &self,
        id: i64,
        media_type: MediaType,
        language: &str,
        strict: bool,
    ) -> Result<TmdbEntity, TmdbError> {
        let path = match media_type {
            MediaType::Movie => format!("movie/{id}"),
            MediaType::Tv => format!("tv/{id}"),
            MediaType::Collection => format!("collection/{id}"),
        };
        let query = [
            (
                "append_to_response",
                "credits,images,external_ids,content_ratings".into(),
            ),
            ("include_image_language", image_language_filter(language)),
        ];
        let raw: serde_json::Value = self.get(&path, language, &query).await?;
        let mut primary = decode_entity(&raw, media_type, language)?;
        if strict && primary.id != id {
            return Err(TmdbError::Response(
                "entity response identity mismatch".into(),
            ));
        }
        let title = if media_type == MediaType::Movie {
            &primary.title
        } else {
            &primary.name
        };
        if language != "en-US" && (title.is_none() || primary.overview.is_none()) {
            // Optional translation failure must not discard usable primary metadata.
            // Cancellation of the enclosing command still drops this entire future.
            let fallback_query = [
                (
                    "append_to_response",
                    "credits,images,external_ids,content_ratings".into(),
                ),
                ("include_image_language", image_language_filter("en-US")),
            ];
            if let Ok(raw) = self
                .get::<serde_json::Value>(&path, "en-US", &fallback_query)
                .await
            {
                if let Ok(other) = decode_entity(&raw, media_type, "en-US") {
                    if strict && other.id != id {
                        return Ok(primary);
                    }
                    primary.title = primary.title.or(other.title);
                    primary.name = primary.name.or(other.name);
                    primary.overview = primary.overview.or(other.overview);
                    primary.poster_path = primary.poster_path.or(other.poster_path);
                    primary.textless_poster_path =
                        primary.textless_poster_path.or(other.textless_poster_path);
                    primary.logo_path = primary.logo_path.or(other.logo_path);
                    primary.backdrop_path = primary.backdrop_path.or(other.backdrop_path);
                    if primary.backdrops.is_empty() && !other.backdrops.is_empty() {
                        primary.backdrops = other.backdrops;
                    }
                    primary.content_rating = primary.content_rating.or(other.content_rating);
                }
            }
        }
        Ok(primary)
    }

    pub async fn season(
        &self,
        tv_id: i64,
        season_number: i64,
        language: &str,
    ) -> Result<TmdbSeason, TmdbError> {
        self.read_season(tv_id, season_number, language, false)
            .await
    }

    /// File catalogs require an explicit matching season number before writing
    /// permanent local episode projections. Legacy enrichment stays tolerant.
    pub async fn season_checked(
        &self,
        tv_id: i64,
        season_number: i64,
        language: &str,
    ) -> Result<TmdbSeason, TmdbError> {
        self.read_season(tv_id, season_number, language, true).await
    }

    async fn read_season(
        &self,
        tv_id: i64,
        season_number: i64,
        language: &str,
        strict: bool,
    ) -> Result<TmdbSeason, TmdbError> {
        let raw: serde_json::Value = self
            .get(&format!("tv/{tv_id}/season/{season_number}"), language, &[])
            .await?;
        let raw = object(&raw)?;
        if strict
            && (raw.get("season_number").and_then(serde_json::Value::as_i64) != Some(season_number)
                || !raw.get("episodes").is_some_and(serde_json::Value::is_array))
        {
            return Err(TmdbError::Response(
                "season response identity mismatch".into(),
            ));
        }
        if strict {
            let Some(raw_episodes) = raw.get("episodes").and_then(serde_json::Value::as_array)
            else {
                return Err(TmdbError::Response(
                    "season response identity mismatch".into(),
                ));
            };
            let mut numbers = std::collections::HashSet::new();
            for item in raw_episodes {
                let Some(entry) = item.as_object() else {
                    return Err(TmdbError::Response(
                        "season contains invalid episode entries".into(),
                    ));
                };
                let number = entry
                    .get("episode_number")
                    .and_then(serde_json::Value::as_i64);
                if number.is_none_or(|n| n < 0 || !numbers.insert(n))
                    || entry
                        .get("id")
                        .and_then(serde_json::Value::as_i64)
                        .is_none_or(|id| id <= 0)
                {
                    return Err(TmdbError::Response(
                        "season contains invalid episode identities".into(),
                    ));
                }
            }
        }
        Ok(TmdbSeason {
            season_number: integer(raw, "season_number").unwrap_or(season_number),
            name: text(raw, "name"),
            overview: text(raw, "overview"),
            poster_path: text(raw, "poster_path"),
            episodes: entries(raw, "episodes")
                .filter_map(|entry| {
                    Some(TmdbEpisode {
                        id: integer(entry, "id").unwrap_or_default(),
                        episode_number: integer(entry, "episode_number")?,
                        name: text(entry, "name"),
                        overview: text(entry, "overview"),
                        still_path: text(entry, "still_path"),
                        air_date: text(entry, "air_date"),
                        runtime: integer(entry, "runtime"),
                        vote_average: number(entry, "vote_average"),
                    })
                })
                .collect(),
        })
    }
}

type Object = serde_json::Map<String, serde_json::Value>;
fn object(raw: &serde_json::Value) -> Result<&Object, TmdbError> {
    raw.as_object()
        .ok_or_else(|| TmdbError::Response("response must be a JSON object".into()))
}
fn text(raw: &Object, key: &str) -> Option<String> {
    raw.get(key)?
        .as_str()
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
}
fn number(raw: &Object, key: &str) -> Option<f64> {
    wire::number(raw.get(key)?)
}
fn integer(raw: &Object, key: &str) -> Option<i64> {
    wire::integer(raw.get(key)?)
}
fn entries<'a>(raw: &'a Object, key: &str) -> impl Iterator<Item = &'a Object> {
    raw.get(key)
        .and_then(serde_json::Value::as_array)
        .filter(|values| values.iter().all(serde_json::Value::is_object))
        .into_iter()
        .flatten()
        .filter_map(serde_json::Value::as_object)
}
/// Builds TMDB's `include_image_language` filter so `images.posters` includes
/// textless (`null`) portrait artwork alongside the requested language and English.
fn image_language_filter(language: &str) -> String {
    let mut langs = vec!["null".to_owned()];
    let primary = language
        .split(['-', '_'])
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    if !primary.is_empty() && primary != "null" {
        langs.push(primary);
    }
    if !langs.iter().any(|lang| lang == "en") {
        langs.push("en".to_owned());
    }
    langs.join(",")
}

/// Picks the highest-quality textless (`iso_639_1 == null`) portrait poster from
/// TMDB's appended `images.posters` list.
fn select_textless_poster(raw: &Object) -> Option<String> {
    let posters = raw
        .get("images")
        .and_then(serde_json::Value::as_object)
        .and_then(|images| images.get("posters"))
        .and_then(serde_json::Value::as_array)?;
    let mut best: Option<(bool, f64, i64, i64, String)> = None;
    for entry in posters {
        let Some(entry) = entry.as_object() else {
            continue;
        };
        if entry
            .get("iso_639_1")
            .and_then(serde_json::Value::as_str)
            .is_some_and(|lang| !lang.trim().is_empty())
        {
            continue;
        }
        let Some(path) = text(entry, "file_path").filter(|p| p.starts_with('/')) else {
            continue;
        };
        let width = integer(entry, "width");
        let height = integer(entry, "height");
        let aspect = number(entry, "aspect_ratio").or_else(|| match (width, height) {
            (Some(w), Some(h)) if w > 0 && h > 0 => Some(w as f64 / h as f64),
            _ => None,
        });
        if aspect.is_some_and(|ratio| ratio <= 0.0 || ratio >= 1.0) {
            continue;
        }
        let has_full_width = width.is_none_or(|w| w >= 600);
        let vote_average = number(entry, "vote_average").unwrap_or(0.0);
        let vote_count = integer(entry, "vote_count").unwrap_or(0);
        let pixel_width = width.unwrap_or(0);
        let is_better = match &best {
            None => true,
            Some(current) => has_full_width
                .cmp(&current.0)
                .then_with(|| vote_average.total_cmp(&current.1))
                .then_with(|| vote_count.cmp(&current.2))
                .then_with(|| pixel_width.cmp(&current.3))
                .is_gt(),
        };
        if is_better {
            best = Some((has_full_width, vote_average, vote_count, pixel_width, path));
        }
    }
    best.map(|(_, _, _, _, path)| path)
}

/// Picks usable landscape stills from TMDB's appended `images.backdrops` list.
/// The ranking mirrors Swift `TMDbDecoding.backdropPaths`: vote average, then
/// vote count, then width, then path; at most 24 entries. Empty means the
/// images block was fetched but TMDB has no usable stills (not "missing field").
fn select_backdrops(raw: &Object) -> Vec<String> {
    let Some(entries) = raw
        .get("images")
        .and_then(serde_json::Value::as_object)
        .and_then(|images| images.get("backdrops"))
        .and_then(serde_json::Value::as_array)
    else {
        return Vec::new();
    };
    let mut seen = std::collections::HashSet::new();
    let mut candidates: Vec<(f64, i64, i64, String)> = Vec::new();
    for entry in entries {
        let Some(entry) = entry.as_object() else {
            continue;
        };
        let Some(path) = text(entry, "file_path").filter(|path| path.starts_with('/')) else {
            continue;
        };
        if !seen.insert(path.clone()) {
            continue;
        }
        let width = integer(entry, "width").unwrap_or(0);
        let height = integer(entry, "height").unwrap_or(0);
        let aspect = number(entry, "aspect_ratio").or_else(|| match (width, height) {
            (w, h) if w > 0 && h > 0 => Some(w as f64 / h as f64),
            _ => None,
        });
        if aspect.is_some_and(|ratio| ratio <= 1.0) {
            continue;
        }
        candidates.push((
            number(entry, "vote_average").unwrap_or(0.0),
            integer(entry, "vote_count").unwrap_or(0),
            width,
            path,
        ));
    }
    candidates.sort_by(|a, b| {
        b.0.total_cmp(&a.0)
            .then_with(|| b.1.cmp(&a.1))
            .then_with(|| b.2.cmp(&a.2))
            .then_with(|| a.3.cmp(&b.3))
    });
    candidates
        .into_iter()
        .take(24)
        .map(|(_, _, _, path)| path)
        .collect()
}

/// Picks the highest-ranked raster ClearLogo from TMDB's appended `images.logos`
/// list. Skips `.svg` files because raster image decoders (CGImageSource / WinUI)
/// expect PNG/JPG/WebP. Language preference order: requested primary language ->
/// English -> language-neutral (`null`) -> any other language; ties break by
/// vote average, vote count, pixel width, then path.
fn select_logo(raw: &Object, preferred_language: &str) -> Option<String> {
    let entries = raw
        .get("images")
        .and_then(serde_json::Value::as_object)
        .and_then(|images| images.get("logos"))
        .and_then(serde_json::Value::as_array)?;
    let primary_lang = preferred_language
        .split(['-', '_'])
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    let mut seen = std::collections::HashSet::new();
    let mut candidates: Vec<(u8, f64, i64, i64, String)> = Vec::new();
    for entry in entries {
        let Some(entry) = entry.as_object() else {
            continue;
        };
        let Some(path) = text(entry, "file_path").filter(|p| p.starts_with('/')) else {
            continue;
        };
        if path.to_ascii_lowercase().ends_with(".svg") {
            continue;
        }
        if !seen.insert(path.clone()) {
            continue;
        }
        let lang = entry
            .get("iso_639_1")
            .and_then(serde_json::Value::as_str)
            .map(|value| value.trim().to_ascii_lowercase())
            .filter(|value| !value.is_empty());
        let tier: u8 = match lang.as_deref() {
            Some(code) if !primary_lang.is_empty() && code == primary_lang => 3,
            Some("en") => 2,
            None => 1,
            Some(_) => 0,
        };
        candidates.push((
            tier,
            number(entry, "vote_average").unwrap_or(0.0),
            integer(entry, "vote_count").unwrap_or(0),
            integer(entry, "width").unwrap_or(0),
            path,
        ));
    }
    candidates.sort_by(|a, b| {
        b.0.cmp(&a.0)
            .then_with(|| b.1.total_cmp(&a.1))
            .then_with(|| b.2.cmp(&a.2))
            .then_with(|| b.3.cmp(&a.3))
            .then_with(|| a.4.cmp(&b.4))
    });
    candidates.into_iter().next().map(|(_, _, _, _, path)| path)
}

fn decode_entity(
    raw: &serde_json::Value,
    media_type: MediaType,
    preferred_language: &str,
) -> Result<TmdbEntity, TmdbError> {
    let raw = object(raw)?;
    let content_rating = raw
        .get("content_ratings")
        .and_then(serde_json::Value::as_object)
        .and_then(|ratings| {
            let ratings: Vec<_> = entries(ratings, "results").collect();
            let preferred = text(raw, "__language").unwrap_or_else(|| "US".into());
            ratings
                .iter()
                .find(|rating| text(rating, "iso_3166_1").as_deref() == Some("US"))
                .or_else(|| {
                    ratings.iter().find(|rating| {
                        text(rating, "iso_3166_1").as_deref() == Some(preferred.as_str())
                    })
                })
                .or_else(|| ratings.first())
                .and_then(|rating| text(rating, "rating"))
        });
    Ok(TmdbEntity {
        id: integer(raw, "id")
            .ok_or_else(|| TmdbError::Response("response is missing id".into()))?,
        media_type,
        title: text(raw, "title"),
        original_title: text(raw, "original_title"),
        name: text(raw, "name"),
        original_name: text(raw, "original_name"),
        release_date: text(raw, "release_date"),
        first_air_date: text(raw, "first_air_date"),
        popularity: number(raw, "popularity"),
        vote_average: number(raw, "vote_average"),
        overview: text(raw, "overview"),
        poster_path: text(raw, "poster_path"),
        textless_poster_path: select_textless_poster(raw),
        logo_path: select_logo(raw, preferred_language),
        backdrop_path: text(raw, "backdrop_path"),
        backdrops: select_backdrops(raw),
        genres: entries(raw, "genres")
            .filter_map(|genre| text(genre, "name"))
            .collect(),
        cast: raw
            .get("credits")
            .and_then(serde_json::Value::as_object)
            .map(|credits| {
                entries(credits, "cast")
                    .take(20)
                    .filter_map(|entry| {
                        Some(TmdbCastMember {
                            id: integer(entry, "id")?,
                            name: text(entry, "name")?,
                            character: text(entry, "character"),
                            profile_path: text(entry, "profile_path"),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default(),
        seasons: entries(raw, "seasons")
            .filter_map(|entry| {
                Some(TmdbSeasonSummary {
                    season_number: integer(entry, "season_number")?,
                    name: text(entry, "name"),
                    overview: text(entry, "overview"),
                    poster_path: text(entry, "poster_path"),
                    episode_count: integer(entry, "episode_count"),
                })
            })
            .collect(),
        original_language: text(raw, "original_language"),
        imdb_id: raw
            .get("external_ids")
            .and_then(serde_json::Value::as_object)
            .and_then(|ids| text(ids, "imdb_id")),
        content_rating,
        collection_id: raw
            .get("belongs_to_collection")
            .and_then(|value| value.get("id"))
            .and_then(wire::integer),
        parts: entries(raw, "parts")
            .filter_map(|entry| {
                Some(TmdbCollectionPart {
                    id: integer(entry, "id")?,
                    title: text(entry, "title"),
                    original_title: text(entry, "original_title"),
                    overview: text(entry, "overview"),
                    poster_path: text(entry, "poster_path"),
                    backdrop_path: text(entry, "backdrop_path"),
                    release_date: text(entry, "release_date"),
                    vote_average: number(entry, "vote_average"),
                })
            })
            .collect(),
    })
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TmdbEntity {
    pub id: i64,
    pub media_type: MediaType,
    pub title: Option<String>,
    pub original_title: Option<String>,
    pub name: Option<String>,
    pub original_name: Option<String>,
    pub release_date: Option<String>,
    pub first_air_date: Option<String>,
    pub popularity: Option<f64>,
    pub vote_average: Option<f64>,
    pub overview: Option<String>,
    pub poster_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub textless_poster_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub logo_path: Option<String>,
    pub backdrop_path: Option<String>,
    /// Still paths from `images.backdrops`, pre-ranked. Omitted when empty so
    /// existing wire payloads without stills stay byte-identical.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub backdrops: Vec<String>,
    #[serde(default)]
    pub genres: Vec<String>,
    #[serde(default)]
    pub cast: Vec<TmdbCastMember>,
    #[serde(default)]
    pub seasons: Vec<TmdbSeasonSummary>,
    pub original_language: Option<String>,
    pub imdb_id: Option<String>,
    pub content_rating: Option<String>,
    pub collection_id: Option<i64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub parts: Vec<TmdbCollectionPart>,
}

/// One movie in a TMDB collection response (`/collection/{id}` → `parts[]`).
/// Only the fields needed for list display and local-library mapping are kept.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TmdbCollectionPart {
    pub id: i64,
    pub title: Option<String>,
    pub original_title: Option<String>,
    pub overview: Option<String>,
    pub poster_path: Option<String>,
    pub backdrop_path: Option<String>,
    pub release_date: Option<String>,
    pub vote_average: Option<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TmdbCastMember {
    pub id: i64,
    pub name: String,
    pub character: Option<String>,
    pub profile_path: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TmdbSeasonSummary {
    pub season_number: i64,
    pub name: Option<String>,
    pub overview: Option<String>,
    pub poster_path: Option<String>,
    pub episode_count: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TmdbMatch {
    pub id: i64,
    pub media_type: MediaType,
    pub score: i32,
    pub matched_title: String,
    pub year_delta: Option<i32>,
}

pub fn normalize_title(value: &str) -> String {
    let mut normalized: String = value
        .nfkc()
        .flat_map(char::to_lowercase)
        .filter(|c| c.is_alphanumeric())
        .collect();
    for suffix in [
        "season2", "season3", "season4", "season5", "season6", "season7", "season8", "season9",
    ] {
        if normalized.ends_with(suffix) {
            normalized.truncate(normalized.len() - suffix.len());
            break;
        }
    }
    for suffix in [
        "第一季",
        "第二季",
        "第三季",
        "第四季",
        "第五季",
        "第六季",
        "第七季",
        "第八季",
        "第九季",
    ] {
        if normalized.ends_with(suffix) {
            normalized.truncate(normalized.len() - suffix.len());
            break;
        }
    }
    normalized
}

pub fn extract_year(value: &str) -> Option<i32> {
    static YEAR: OnceLock<Regex> = OnceLock::new();
    YEAR.get_or_init(|| Regex::new(r"(?P<year>19\d{2}|20\d{2})").expect("valid year regex"))
        .captures(value)?
        .name("year")?
        .as_str()
        .parse()
        .ok()
}

pub fn score_title(query: &str, candidate: &TmdbEntity) -> i32 {
    let query = normalize_title(query);
    if query.is_empty() {
        return 0;
    }
    let mut best = 0;
    for title in [
        candidate.title.as_deref(),
        candidate.original_title.as_deref(),
        candidate.name.as_deref(),
        candidate.original_name.as_deref(),
    ]
    .into_iter()
    .flatten()
    {
        let title = normalize_title(title);
        if title == query {
            best = best.max(1000);
        } else if !title.is_empty() && (title.contains(&query) || query.contains(&title)) {
            best = best.max(600);
        } else {
            best = best.max(overlap_score(&query, &title));
        }
    }
    best
}

pub fn match_candidates(
    query: &str,
    year: Option<i32>,
    candidates: &[TmdbEntity],
) -> Option<TmdbMatch> {
    candidates
        .iter()
        .filter_map(|candidate| {
            let score = score_title(query, candidate);
            let exact = score == 1000;
            let matched_title = [
                candidate.title.as_deref(),
                candidate.name.as_deref(),
                candidate.original_title.as_deref(),
                candidate.original_name.as_deref(),
            ]
            .into_iter()
            .flatten()
            .find(|title| normalize_title(title) == normalize_title(query))
            .or_else(|| candidate.title.as_deref().or(candidate.name.as_deref()))
            .unwrap_or_default()
            .to_owned();
            let candidate_year = candidate
                .release_date
                .as_deref()
                .or(candidate.first_air_date.as_deref())
                .and_then(extract_year);
            let query_year = year.or_else(|| extract_parenthesized_year(query));
            let year_delta = query_year.zip(candidate_year).map(|(a, b)| (a - b).abs());
            let score = match (exact, year_delta) {
                (true, Some(0)) => 950,
                (true, Some(1)) => 800,
                (true, Some(_)) => 400,
                (true, None) => 700,
                (false, Some(0)) => 600,
                (false, Some(1)) => 500,
                (false, Some(_)) => 100,
                (false, None) => (score / 10).min(300),
            };
            (score >= 500).then_some(TmdbMatch {
                id: candidate.id,
                media_type: candidate.media_type,
                score,
                matched_title,
                year_delta,
            })
        })
        .max_by_key(|candidate| candidate.score)
}

fn extract_parenthesized_year(value: &str) -> Option<i32> {
    static YEAR: OnceLock<Regex> = OnceLock::new();
    YEAR.get_or_init(|| Regex::new(r"[（(](19\d{2}|20\d{2})[)）]").expect("valid year regex"))
        .captures(value)?
        .get(1)?
        .as_str()
        .parse()
        .ok()
}

pub fn image_url(base: &str, path: Option<&str>, size: &str) -> Option<String> {
    let path = path?.trim();
    if !path.starts_with('/')
        || path.contains(['\\', '?', '#', '@', '\0', '\r', '\n'])
        || path.split('/').any(|seg| matches!(seg, "." | ".."))
        || path.chars().any(char::is_whitespace)
    {
        return None;
    }
    Some(format!("{}/{}{}", base.trim_end_matches('/'), size, path))
}

fn overlap_score(a: &str, b: &str) -> i32 {
    if a.is_empty() || b.is_empty() {
        return 0;
    }
    let common = a.chars().filter(|character| b.contains(*character)).count();
    ((common * 500) / a.chars().count().max(b.chars().count())) as i32
}

#[cfg(test)]
mod tests {
    use super::*;
    fn entity(title: &str, date: &str) -> TmdbEntity {
        TmdbEntity {
            id: 1,
            media_type: MediaType::Tv,
            title: None,
            original_title: None,
            name: Some(title.into()),
            original_name: None,
            release_date: None,
            first_air_date: Some(date.into()),
            popularity: Some(5.0),
            vote_average: None,
            overview: None,
            poster_path: None,
            textless_poster_path: None,
            logo_path: None,
            backdrop_path: None,
            backdrops: vec![],
            genres: vec![],
            cast: vec![],
            seasons: vec![],
            original_language: None,
            imdb_id: None,
            content_rating: None,
            collection_id: None,
            parts: vec![],
        }
    }
    #[test]
    fn normalizes_and_matches() {
        let candidate = entity("Frieren: Beyond Journey's End", "2023-09-29");
        let result =
            match_candidates("Frieren Beyond Journey's End", Some(2023), &[candidate]).unwrap();
        assert_eq!(result.score, 950);
    }
    #[test]
    fn requires_year_and_exactness_for_automatic_confidence() {
        let exact_wrong_year = entity("Frieren: Beyond Journey's End", "2021-09-29");
        assert!(match_candidates(
            "Frieren Beyond Journey's End",
            Some(2023),
            &[exact_wrong_year]
        )
        .is_none());

        let exact_unknown_year = entity("Frieren: Beyond Journey's End", "");
        let match_result =
            match_candidates("Frieren Beyond Journey's End", None, &[exact_unknown_year]).unwrap();
        assert_eq!(match_result.score, 700);
    }
    #[test]
    fn builds_image_url() {
        assert_eq!(
            image_url("https://image.tmdb.org/t/p", Some("/a.jpg"), "w500").unwrap(),
            "https://image.tmdb.org/t/p/w500/a.jpg"
        );
    }
    #[test]
    fn builds_image_language_filter_with_null_first() {
        assert_eq!(image_language_filter("zh-CN"), "null,zh,en");
        assert_eq!(image_language_filter("en-US"), "null,en");
        assert_eq!(image_language_filter("ja-JP"), "null,ja,en");
        assert_eq!(image_language_filter(""), "null,en");
    }
    #[test]
    fn decodes_collection_parts_and_defaults_them_to_empty() {
        let raw = serde_json::json!({
            "id": 210303,
            "name": "Collection",
            "parts": [
                {"id": 75629, "title": "Part One", "original_title": "Original",
                 "overview": "Overview", "poster_path": "/p.jpg", "backdrop_path": "/b.jpg",
                 "release_date": "2012-11-17", "vote_average": 7.9},
                {"id": 283566, "title": "Part Two", "release_date": "2021-03-08"}
            ]
        });
        let entity = decode_entity(&raw, MediaType::Collection, "zh-CN").unwrap();
        assert_eq!(entity.parts.len(), 2);
        assert_eq!(entity.parts[0].id, 75629);
        assert_eq!(entity.parts[0].title.as_deref(), Some("Part One"));
        assert_eq!(entity.parts[0].backdrop_path.as_deref(), Some("/b.jpg"));
        assert_eq!(entity.parts[0].release_date.as_deref(), Some("2012-11-17"));

        let movie = decode_entity(
            &serde_json::json!({"id": 1, "title": "Movie"}),
            MediaType::Movie,
            "zh-CN",
        )
        .unwrap();
        assert!(movie.parts.is_empty());
    }
    #[test]
    fn selects_best_textless_portrait_poster_from_appended_images() {
        let raw = serde_json::json!({
            "id": 603,
            "title": "黑客帝国",
            "poster_path": "/localized.jpg",
            "images": {
                "posters": [
                    {"file_path": "/zh.jpg", "iso_639_1": "zh", "aspect_ratio": 0.667, "width": 2000, "height": 3000, "vote_average": 9.9, "vote_count": 100},
                    {"file_path": "/wide.jpg", "iso_639_1": null, "aspect_ratio": 1.778, "width": 1920, "height": 1080, "vote_average": 9.5, "vote_count": 50},
                    {"file_path": "/tiny.jpg", "iso_639_1": null, "aspect_ratio": 0.667, "width": 300, "height": 450, "vote_average": 9.0, "vote_count": 40},
                    {"file_path": "/clean-a.jpg", "iso_639_1": null, "aspect_ratio": 0.667, "width": 1000, "height": 1500, "vote_average": 5.3, "vote_count": 12},
                    {"file_path": "/clean-best.jpg", "iso_639_1": null, "aspect_ratio": 0.667, "width": 2000, "height": 3000, "vote_average": 5.4, "vote_count": 18}
                ]
            }
        });
        let decoded = decode_entity(&raw, MediaType::Movie, "zh-CN").unwrap();
        assert_eq!(
            decoded.textless_poster_path.as_deref(),
            Some("/clean-best.jpg")
        );
    }
    #[test]
    fn selects_best_raster_logo_preferring_requested_language() {
        let raw = serde_json::json!({
            "id": 129,
            "title": "千与千寻",
            "images": {
                "logos": [
                    {"file_path": "/zh-svg.svg", "iso_639_1": "zh", "width": 2000, "vote_average": 9.9, "vote_count": 50},
                    {"file_path": "/en-top.png", "iso_639_1": "en", "width": 1600, "vote_average": 9.0, "vote_count": 30},
                    {"file_path": "/neutral.png", "iso_639_1": null, "width": 1200, "vote_average": 8.0, "vote_count": 10},
                    {"file_path": "/zh-low.png", "iso_639_1": "zh", "width": 800, "vote_average": 5.0, "vote_count": 2},
                    {"file_path": "/zh-best.png", "iso_639_1": "zh", "width": 1400, "vote_average": 6.5, "vote_count": 5}
                ]
            }
        });
        assert_eq!(
            decode_entity(&raw, MediaType::Movie, "zh-CN")
                .unwrap()
                .logo_path
                .as_deref(),
            Some("/zh-best.png")
        );
        assert_eq!(
            decode_entity(&raw, MediaType::Movie, "ja-JP")
                .unwrap()
                .logo_path
                .as_deref(),
            Some("/en-top.png")
        );
    }
    #[test]
    fn ranks_landscape_stills_from_appended_images() {
        let raw = serde_json::json!({
            "id": 603,
            "title": "黑客帝国",
            "images": {
                "backdrops": [
                    {"file_path": "/portrait.jpg", "aspect_ratio": 0.667, "width": 2000, "height": 3000, "vote_average": 9.9, "vote_count": 100},
                    {"file_path": "/low.jpg", "aspect_ratio": 1.778, "width": 1280, "height": 720, "vote_average": 5.0, "vote_count": 2},
                    {"file_path": "/best.jpg", "aspect_ratio": 1.778, "width": 1920, "height": 1080, "vote_average": 8.0, "vote_count": 12},
                    {"file_path": "/same-score.jpg", "aspect_ratio": 1.778, "width": 1920, "height": 1080, "vote_average": 6.0, "vote_count": 9},
                    {"file_path": "/same-score-wide.jpg", "aspect_ratio": 1.778, "width": 3000, "height": 1688, "vote_average": 6.0, "vote_count": 9},
                    {"file_path": "relative.jpg", "aspect_ratio": 1.778}
                ]
            }
        });
        let decoded = decode_entity(&raw, MediaType::Movie, "zh-CN").unwrap();
        assert_eq!(
            decoded.backdrops,
            vec![
                "/best.jpg",
                "/same-score-wide.jpg",
                "/same-score.jpg",
                "/low.jpg"
            ]
        );

        let none = decode_entity(
            &serde_json::json!({"id": 1, "title": "Movie", "images": {}}),
            MediaType::Movie,
            "zh-CN",
        )
        .unwrap();
        assert!(none.backdrops.is_empty());
        assert!(serde_json::to_value(&none)
            .unwrap()
            .get("backdrops")
            .is_none());
    }
}
