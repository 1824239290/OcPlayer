//! Wire DTOs for fnOS TrimMedia (`/v/api/v1/...`) and projections into OcPlayer's
//! canonical media server models (`ocp_jellyfin`).

use std::collections::HashMap;

use chrono::{DateTime, Utc};
use ocp_jellyfin::{
    MediaItem, MediaLibrary, MediaStream, Person, PlayState, PlaybackInfo, PlaybackSource,
    ServerInfo,
};
use serde::Deserialize;
use serde_json::{json, Map, Value};

use crate::authx::subtitle_download_path;

pub const FNOS_PRODUCT_NAME: &str = "fnOS TrimMedia";

fn null_default<'de, D, T>(deserializer: D) -> Result<T, D::Error>
where
    D: serde::Deserializer<'de>,
    T: Deserialize<'de> + Default,
{
    Ok(Option::<T>::deserialize(deserializer)?.unwrap_or_default())
}

#[derive(Debug, Deserialize)]
pub struct Envelope<T> {
    #[serde(default)]
    pub code: i64,
    #[serde(default)]
    pub msg: Option<String>,
    pub data: Option<T>,
}

#[derive(Debug, Deserialize)]
pub struct SysConfig {
    pub server_name: Option<String>,
    pub server_guid: Option<String>,
    pub initialized: Option<bool>,
    pub region: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct SysVersion {
    pub version: Option<String>,
    #[serde(rename = "mediasrvVersion")]
    pub mediasrv_version: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct LoginData {
    pub token: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct UserInfo {
    pub guid: Option<String>,
    pub username: Option<String>,
    pub is_admin: Option<i64>,
}

#[derive(Debug, Deserialize)]
pub struct MediaDb {
    pub guid: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub category: Option<String>,
    #[serde(default)]
    pub poster: Option<String>,
    #[serde(default, deserialize_with = "null_default")]
    pub posters: Vec<String>,
}

#[derive(Debug, Deserialize)]
pub struct ItemListData {
    #[serde(default)]
    pub total: Option<i32>,
    #[serde(default, deserialize_with = "null_default")]
    pub list: Vec<FnItem>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct FnItem {
    #[serde(default)]
    pub guid: String,
    #[serde(default)]
    pub imdb_id: Option<String>,
    #[serde(default)]
    pub trim_id: Option<String>,
    #[serde(default)]
    pub tv_title: Option<String>,
    #[serde(default)]
    pub parent_guid: Option<String>,
    #[serde(default)]
    pub parent_title: Option<String>,
    #[serde(default)]
    pub grand_guid: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub original_title: Option<String>,
    #[serde(rename = "type", default)]
    pub item_type: Option<String>,
    #[serde(default)]
    pub poster: Option<String>,
    #[serde(default)]
    pub posters: Option<String>,
    #[serde(default)]
    pub backdrops: Option<String>,
    #[serde(default)]
    pub logos: Option<String>,
    #[serde(default)]
    pub poster_width: Option<f64>,
    #[serde(default)]
    pub poster_height: Option<f64>,
    #[serde(default)]
    pub runtime: Option<i64>,
    #[serde(default)]
    pub duration: Option<i64>,
    #[serde(default)]
    pub ts: Option<i64>,
    #[serde(default)]
    pub watched: Option<i64>,
    #[serde(default)]
    pub is_watched: Option<i64>,
    #[serde(default)]
    pub watched_ts: Option<i64>,
    #[serde(default)]
    pub vote_average: Option<Value>,
    #[serde(default)]
    pub content_ratings: Option<String>,
    #[serde(default)]
    pub release_date: Option<String>,
    #[serde(default)]
    pub air_date: Option<String>,
    #[serde(default)]
    pub first_air_date: Option<String>,
    #[serde(default)]
    pub season_number: Option<i32>,
    #[serde(default)]
    pub episode_number: Option<i32>,
    #[serde(default)]
    pub number_of_seasons: Option<i32>,
    #[serde(default)]
    pub number_of_episodes: Option<i32>,
    #[serde(default)]
    pub local_number_of_seasons: Option<i32>,
    #[serde(default)]
    pub local_number_of_episodes: Option<i32>,
    #[serde(default)]
    pub overview: Option<String>,
    #[serde(default)]
    pub ancestor_guid: Option<String>,
    #[serde(default)]
    pub file_name: Option<String>,
    #[serde(default, deserialize_with = "null_default")]
    pub genres: Vec<Value>,
}

#[derive(Debug, Deserialize)]
pub struct FnPersonListData {
    #[serde(default, deserialize_with = "null_default")]
    pub list: Vec<FnPerson>,
}

#[derive(Debug, Deserialize)]
pub struct FnPerson {
    #[serde(default)]
    pub person_guid: Option<String>,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub role: Option<String>,
    #[serde(default)]
    pub job: Option<String>,
    #[serde(default)]
    pub profile_path: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct FnGenre {
    pub id: i64,
    pub value: String,
}

#[derive(Debug, Deserialize)]
pub struct FnPlayInfo {
    #[serde(default)]
    pub guid: Option<String>,
    #[serde(default)]
    pub media_guid: Option<String>,
    #[serde(default)]
    pub video_guid: Option<String>,
    #[serde(default)]
    pub audio_guid: Option<String>,
    #[serde(default)]
    pub subtitle_guid: Option<String>,
    #[serde(default)]
    pub ts: Option<i64>,
    #[serde(default)]
    pub grand_guid: Option<String>,
    #[serde(default)]
    pub parent_guid: Option<String>,
    #[serde(default)]
    pub item: Option<FnItem>,
}

#[derive(Debug, Default, Deserialize)]
pub struct FnStreamList {
    #[serde(default, deserialize_with = "null_default")]
    pub files: Vec<FnFileStream>,
    #[serde(default, deserialize_with = "null_default")]
    pub video_streams: Vec<FnVideoStream>,
    #[serde(default, deserialize_with = "null_default")]
    pub audio_streams: Vec<FnAudioStream>,
    #[serde(default, deserialize_with = "null_default")]
    pub subtitle_streams: Vec<FnSubtitleStream>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct FnFileStream {
    pub guid: String,
    #[serde(default)]
    pub path: Option<String>,
    #[serde(default)]
    pub file_name: Option<String>,
    #[serde(default)]
    pub size: Option<i64>,
    #[serde(default)]
    pub can_play: Option<i64>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct FnVideoStream {
    #[serde(default)]
    pub media_guid: Option<String>,
    #[serde(default)]
    pub guid: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub codec_name: Option<String>,
    #[serde(default)]
    pub profile: Option<String>,
    #[serde(default)]
    pub index: Option<i32>,
    #[serde(default)]
    pub width: Option<i64>,
    #[serde(default)]
    pub height: Option<i64>,
    #[serde(default)]
    pub duration: Option<i64>,
    #[serde(default)]
    pub bps: Option<i64>,
    #[serde(default)]
    pub bit_depth: Option<i64>,
    #[serde(default)]
    pub color_range: Option<String>,
    #[serde(default)]
    pub color_range_type: Option<String>,
    #[serde(default)]
    pub color_space: Option<String>,
    #[serde(default)]
    pub color_transfer: Option<String>,
    #[serde(default)]
    pub color_primaries: Option<String>,
    #[serde(default)]
    pub r_frame_rate: Option<String>,
    #[serde(default)]
    pub avg_frame_rate: Option<String>,
    #[serde(default)]
    pub progressive: Option<i64>,
    #[serde(default)]
    pub wrapper: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct FnAudioStream {
    #[serde(default)]
    pub media_guid: Option<String>,
    #[serde(default)]
    pub guid: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub codec_name: Option<String>,
    #[serde(default)]
    pub language: Option<String>,
    #[serde(default)]
    pub channels: Option<i64>,
    #[serde(default)]
    pub sample_rate: Option<Value>,
    #[serde(default)]
    pub bps: Option<i64>,
    #[serde(default)]
    pub index: Option<i32>,
    #[serde(default)]
    pub is_default: Option<i64>,
    #[serde(default)]
    pub audio_type: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct FnSubtitleStream {
    #[serde(default)]
    pub media_guid: Option<String>,
    #[serde(default)]
    pub guid: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub codec_name: Option<String>,
    #[serde(default)]
    pub format: Option<String>,
    #[serde(default)]
    pub language: Option<String>,
    #[serde(default)]
    pub index: Option<i32>,
    #[serde(default)]
    pub is_default: Option<i64>,
    #[serde(default)]
    pub forced: Option<i64>,
    #[serde(default)]
    pub is_external: Option<i64>,
}

pub fn server_info(config: SysConfig, version: Option<SysVersion>) -> ServerInfo {
    let ver = version.and_then(|v| v.version.or(v.mediasrv_version));
    ServerInfo {
        id: config.server_guid.filter(|s| !s.is_empty()),
        server_name: config.server_name.filter(|s| !s.is_empty()),
        product_name: Some(FNOS_PRODUCT_NAME.to_owned()),
        version: ver,
    }
}

pub fn map_library(mdb: MediaDb) -> MediaLibrary {
    let collection_type = match mdb.category.as_deref() {
        Some("Movie") | Some("movie") => Some("movies".to_owned()),
        Some("TV") | Some("tv") => Some("tvshows".to_owned()),
        _ => Some("homevideos".to_owned()),
    };
    let primary_poster = mdb.poster.as_deref().filter(|s| !s.is_empty());
    let image_tags = match primary_poster {
        Some(path) => json!({ "Primary": path }),
        None => Value::Null,
    };
    MediaLibrary {
        id: Some(mdb.guid),
        name: mdb
            .title
            .filter(|s| !s.is_empty())
            .or_else(|| mdb.name.filter(|s| !s.is_empty())),
        collection_type,
        image_tags,
    }
}

fn non_empty(opt: &Option<String>) -> Option<String> {
    opt.as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

fn parse_year(item: &FnItem) -> Option<i32> {
    for candidate in [&item.release_date, &item.air_date, &item.first_air_date] {
        if let Some(prefix) = candidate.as_deref().and_then(|s| s.trim().get(..4)) {
            if let Ok(year) = prefix.parse::<i32>() {
                if (1800..=2200).contains(&year) {
                    return Some(year);
                }
            }
        }
    }
    None
}

fn parse_rating(value: &Option<Value>) -> Option<f64> {
    let raw = match value.as_ref()? {
        Value::Number(n) => n.as_f64()?,
        Value::String(s) => s.trim().parse::<f64>().ok()?,
        _ => return None,
    };
    (raw.is_finite() && raw > 0.0).then_some(raw)
}

fn parse_tmdb_id(trim_id: Option<&str>) -> Option<String> {
    let raw = trim_id?.trim();
    if let Some(rest) = raw.strip_prefix("tm").or_else(|| raw.strip_prefix("tt")) {
        if !rest.is_empty() && rest.chars().all(|c| c.is_ascii_digit()) {
            return Some(rest.to_owned());
        }
    }
    None
}

pub fn unix_to_iso8601(ts: i64) -> Option<String> {
    if ts <= 0 {
        return None;
    }
    let secs = if ts > 1_000_000_000_000 {
        ts / 1000
    } else {
        ts
    };
    // fnOS `/episode/list` sometimes populates `watched_ts` with elapsed playback seconds
    // (e.g. `69`) instead of a real Unix timestamp; reject anything before 2000-01-01 UTC.
    if secs < 946_684_800 {
        return None;
    }
    DateTime::<Utc>::from_timestamp(secs, 0).map(|dt| dt.to_rfc3339())
}

fn map_item_kind(fn_type: Option<&str>) -> &'static str {
    match fn_type.unwrap_or("") {
        "Movie" | "movie" | "Video" | "video" => "Movie",
        "TV" | "tv" | "Series" | "series" => "Series",
        "Season" | "season" => "Season",
        "Episode" | "episode" => "Episode",
        "Directory" | "directory" => "Folder",
        _ => "Movie",
    }
}

pub fn default_genre_name(id: i64) -> Option<&'static str> {
    Some(match id {
        1 => "动作",
        2 => "冒险",
        3 => "动画",
        4 => "喜剧",
        5 => "犯罪",
        6 => "纪录片",
        7 => "剧情",
        8 => "家庭",
        9 => "科幻奇幻",
        10 => "历史",
        11 => "恐怖",
        12 => "音乐",
        13 => "悬疑",
        14 => "爱情",
        15 => "科幻",
        16 => "电视电影",
        17 => "惊悚",
        18 => "战争",
        19 => "西部",
        30 => "动作冒险",
        31 => "儿童",
        32 => "新闻",
        33 => "真人秀",
        35 => "肥皂剧",
        36 => "脱口秀",
        _ => return None,
    })
}

fn resolve_genres(raw: &[Value], genre_map: &HashMap<i64, String>) -> Vec<String> {
    raw.iter()
        .filter_map(|v| match v {
            Value::String(s) if !s.trim().is_empty() => Some(s.trim().to_owned()),
            Value::Number(n) => {
                let id = n.as_i64()?;
                genre_map
                    .get(&id)
                    .cloned()
                    .or_else(|| default_genre_name(id).map(str::to_owned))
            }
            _ => None,
        })
        .collect()
}

pub struct MapItemContext<'a> {
    pub genre_map: &'a HashMap<i64, String>,
    pub cast: Vec<Person>,
    pub series_id_override: Option<&'a str>,
    pub series_name_override: Option<&'a str>,
    pub season_name_override: Option<&'a str>,
    pub parent_backdrop_item_id: Option<&'a str>,
    pub parent_backdrop_image_tag: Option<&'a str>,
    pub series_primary_image_tag: Option<&'a str>,
    pub parent_logo_item_id: Option<&'a str>,
    pub parent_logo_image_tag: Option<&'a str>,
}

impl<'a> MapItemContext<'a> {
    pub fn empty(genre_map: &'a HashMap<i64, String>) -> Self {
        Self {
            genre_map,
            cast: Vec::new(),
            series_id_override: None,
            series_name_override: None,
            season_name_override: None,
            parent_backdrop_item_id: None,
            parent_backdrop_image_tag: None,
            series_primary_image_tag: None,
            parent_logo_item_id: None,
            parent_logo_image_tag: None,
        }
    }
}

fn prefer_non_empty(primary: Option<String>, fallback: &Option<String>) -> Option<String> {
    primary
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
        .or_else(|| non_empty(fallback))
}

/// Merge rich fields from `/v/api/v1/item/{guid}` detail response onto a list/play item
/// while preserving any fallback metadata or progress fields only carried on the list entry.
pub fn merge_item_detail(list_item: &FnItem, detail: FnItem) -> FnItem {
    FnItem {
        guid: if detail.guid.is_empty() {
            list_item.guid.clone()
        } else {
            detail.guid
        },
        imdb_id: prefer_non_empty(detail.imdb_id, &list_item.imdb_id),
        trim_id: prefer_non_empty(detail.trim_id, &list_item.trim_id),
        tv_title: prefer_non_empty(detail.tv_title, &list_item.tv_title),
        parent_guid: prefer_non_empty(detail.parent_guid, &list_item.parent_guid),
        parent_title: prefer_non_empty(detail.parent_title, &list_item.parent_title),
        grand_guid: prefer_non_empty(detail.grand_guid, &list_item.grand_guid),
        title: prefer_non_empty(detail.title, &list_item.title),
        original_title: prefer_non_empty(detail.original_title, &list_item.original_title),
        item_type: prefer_non_empty(detail.item_type, &list_item.item_type),
        poster: prefer_non_empty(detail.poster, &list_item.poster),
        posters: prefer_non_empty(detail.posters, &list_item.posters),
        backdrops: prefer_non_empty(detail.backdrops, &list_item.backdrops),
        logos: prefer_non_empty(detail.logos, &list_item.logos),
        poster_width: detail.poster_width.or(list_item.poster_width),
        poster_height: detail.poster_height.or(list_item.poster_height),
        runtime: detail.runtime.filter(|&r| r > 0).or(list_item.runtime),
        duration: detail.duration.filter(|&d| d > 0).or(list_item.duration),
        ts: list_item.ts.filter(|&t| t > 0).or(detail.ts),
        watched: list_item.watched.or(detail.watched),
        is_watched: list_item.is_watched.or(detail.is_watched),
        watched_ts: list_item
            .watched_ts
            .filter(|&w| w > 0)
            .or(detail.watched_ts),
        vote_average: detail
            .vote_average
            .or_else(|| list_item.vote_average.clone()),
        content_ratings: prefer_non_empty(detail.content_ratings, &list_item.content_ratings),
        release_date: prefer_non_empty(detail.release_date, &list_item.release_date),
        air_date: prefer_non_empty(detail.air_date, &list_item.air_date),
        first_air_date: prefer_non_empty(detail.first_air_date, &list_item.first_air_date),
        season_number: detail
            .season_number
            .filter(|&n| n > 0)
            .or(list_item.season_number),
        episode_number: detail
            .episode_number
            .filter(|&n| n > 0)
            .or(list_item.episode_number),
        number_of_seasons: detail
            .number_of_seasons
            .filter(|&n| n > 0)
            .or(list_item.number_of_seasons),
        number_of_episodes: detail
            .number_of_episodes
            .filter(|&n| n > 0)
            .or(list_item.number_of_episodes),
        local_number_of_seasons: detail
            .local_number_of_seasons
            .filter(|&n| n > 0)
            .or(list_item.local_number_of_seasons),
        local_number_of_episodes: detail
            .local_number_of_episodes
            .filter(|&n| n > 0)
            .or(list_item.local_number_of_episodes),
        overview: prefer_non_empty(detail.overview, &list_item.overview),
        ancestor_guid: prefer_non_empty(detail.ancestor_guid, &list_item.ancestor_guid),
        file_name: prefer_non_empty(detail.file_name, &list_item.file_name),
        genres: if detail.genres.is_empty() {
            list_item.genres.clone()
        } else {
            detail.genres
        },
    }
}

pub fn item_primary_image(item: &FnItem) -> Option<String> {
    non_empty(&item.poster).or_else(|| non_empty(&item.posters))
}

pub fn item_backdrop_image(item: &FnItem) -> Option<String> {
    non_empty(&item.backdrops)
}

pub fn item_logo_image(item: &FnItem) -> Option<String> {
    non_empty(&item.logos)
}

pub fn map_item(item: &FnItem, ctx: MapItemContext<'_>) -> MediaItem {
    let kind = map_item_kind(item.item_type.as_deref());
    let name = non_empty(&item.title)
        .or_else(|| non_empty(&item.file_name))
        .unwrap_or_else(|| "未命名".to_owned());

    let duration_secs = item.duration.filter(|&d| d > 0).or_else(|| {
        item.runtime
            .filter(|&r| r > 0)
            .map(|r| r.saturating_mul(60))
    });
    let run_time_ticks = duration_secs.map(|s| s.saturating_mul(10_000_000));

    let played = item.watched == Some(1) || item.is_watched == Some(1);
    let ts_secs = item.ts.unwrap_or(0).max(0);
    let playback_position_ticks = ts_secs.saturating_mul(10_000_000);
    let played_percentage = if played {
        100.0
    } else if let Some(dur) = duration_secs.filter(|&d| d > 0) {
        ((ts_secs as f64 / dur as f64) * 100.0).clamp(0.0, 100.0)
    } else {
        0.0
    };

    let primary_poster = non_empty(&item.poster).or_else(|| non_empty(&item.posters));
    let backdrop = non_empty(&item.backdrops);
    let logo = non_empty(&item.logos);

    let mut image_tags = Map::new();
    if let Some(p) = primary_poster {
        image_tags.insert("Primary".into(), Value::String(p));
    }
    if let Some(l) = logo {
        image_tags.insert("Logo".into(), Value::String(l));
    }

    let backdrop_image_tags = match backdrop {
        Some(b) => json!([b]),
        None => Value::Null,
    };

    let aspect_ratio = match (item.poster_width, item.poster_height) {
        (Some(w), Some(h)) if w > 0.0 && h > 0.0 => Some(w / h),
        _ => None,
    };

    let mut provider_ids = Map::new();
    if let Some(tmdb) = parse_tmdb_id(item.trim_id.as_deref()) {
        provider_ids.insert("Tmdb".into(), Value::String(tmdb));
    }
    if let Some(imdb) = non_empty(&item.imdb_id) {
        provider_ids.insert("Imdb".into(), Value::String(imdb));
    }

    let (series_id, series_name, season_id, season_name, season_number, index_number, child_count) =
        match kind {
            "Season" => (
                ctx.series_id_override
                    .map(str::to_owned)
                    .or_else(|| non_empty(&item.parent_guid)),
                non_empty(&item.tv_title).or_else(|| non_empty(&item.parent_title)),
                Some(item.guid.clone()),
                Some(name.clone()),
                None,
                item.season_number,
                item.local_number_of_episodes
                    .filter(|&n| n > 0)
                    .or(item.episode_number.filter(|&n| n > 0)),
            ),
            "Episode" => (
                ctx.series_id_override
                    .map(str::to_owned)
                    .or_else(|| non_empty(&item.grand_guid)),
                ctx.series_name_override
                    .map(str::to_owned)
                    .or_else(|| non_empty(&item.tv_title)),
                non_empty(&item.parent_guid),
                ctx.season_name_override
                    .map(str::to_owned)
                    .or_else(|| non_empty(&item.parent_title)),
                item.season_number,
                item.episode_number,
                None,
            ),
            "Series" => (
                None,
                None,
                None,
                None,
                None,
                None,
                item.local_number_of_seasons
                    .filter(|&n| n > 0)
                    .or(item.number_of_seasons.filter(|&n| n > 0)),
            ),
            _ => (None, None, None, None, None, None, None),
        };

    let people_json: Vec<Value> = ctx
        .cast
        .into_iter()
        .map(|p| {
            json!({
                "Id": p.id,
                "Name": p.name,
                "Role": p.role,
                "Type": p.kind,
            })
        })
        .collect();

    let wire = json!({
        "Id": item.guid,
        "Name": name,
        "Type": kind,
        "Overview": non_empty(&item.overview),
        "OriginalTitle": non_empty(&item.original_title),
        "ProductionYear": parse_year(item),
        "Genres": resolve_genres(&item.genres, ctx.genre_map),
        "CommunityRating": parse_rating(&item.vote_average),
        "OfficialRating": non_empty(&item.content_ratings),
        "SeriesId": series_id,
        "SeriesName": series_name,
        "SeasonId": season_id,
        "SeasonName": season_name,
        "ParentIndexNumber": season_number,
        "IndexNumber": index_number,
        "RunTimeTicks": run_time_ticks,
        "ChildCount": child_count,
        "ImageTags": if image_tags.is_empty() { Value::Null } else { Value::Object(image_tags) },
        "BackdropImageTags": backdrop_image_tags,
        "ParentBackdropItemId": ctx.parent_backdrop_item_id,
        "ParentBackdropImageTags": ctx
            .parent_backdrop_image_tag
            .map(|t| json!([t]))
            .unwrap_or(Value::Null),
        "SeriesPrimaryImageTag": ctx.series_primary_image_tag,
        "ParentLogoItemId": ctx.parent_logo_item_id,
        "ParentLogoImageTag": ctx.parent_logo_image_tag,
        "PrimaryImageAspectRatio": aspect_ratio,
        "People": people_json,
        "ProviderIds": if provider_ids.is_empty() { Value::Null } else { Value::Object(provider_ids) },
        "UserData": {
            "PlaybackPositionTicks": playback_position_ticks,
            "Played": played,
            "PlayedPercentage": played_percentage,
            "LastPlayedDate": item.watched_ts.and_then(unix_to_iso8601),
        }
    });

    serde_json::from_value(wire).expect("synthesized canonical MediaItem is always valid")
}

pub fn map_person(person: FnPerson) -> Option<Person> {
    let id = non_empty(&person.person_guid)?;
    let name = non_empty(&person.name)?;
    let kind = match non_empty(&person.job) {
        None => "Actor".to_owned(),
        Some(raw) => match raw.to_ascii_lowercase().as_str() {
            "actor" | "演员" | "主演" | "配音" | "声优" => "Actor".to_owned(),
            "director" | "导演" => "Director".to_owned(),
            "writer" | "screenplay" | "编剧" => "Writer".to_owned(),
            "producer" | "制片人" | "监制" => "Producer".to_owned(),
            _ => raw,
        },
    };
    Some(Person {
        id,
        name,
        role: non_empty(&person.role),
        kind,
    })
}

fn parse_frame_rate(raw: Option<&str>) -> Option<f64> {
    let text = raw?.trim();
    if text.is_empty() {
        return None;
    }
    let cleaned = text.trim_end_matches("fps").trim_end_matches("FPS").trim();
    if let Some((num, den)) = cleaned.split_once('/') {
        let n: f64 = num.trim().parse().ok()?;
        let d: f64 = den.trim().parse().ok()?;
        if d > 0.0 && n > 0.0 {
            let fps = n / d;
            return (fps.is_finite() && fps > 0.0 && fps < 1000.0).then_some(fps);
        }
        return None;
    }
    let fps: f64 = cleaned.parse().ok()?;
    (fps.is_finite() && fps > 0.0 && fps < 1000.0).then_some(fps)
}

fn parse_sample_rate(value: &Option<Value>) -> Option<i64> {
    match value.as_ref()? {
        Value::Number(n) => n.as_i64(),
        Value::String(s) => s.trim().parse::<i64>().ok(),
        _ => None,
    }
}

fn map_video_range_type(raw: Option<&str>) -> Option<String> {
    let val = raw?.trim();
    if val.is_empty() {
        return None;
    }
    Some(
        match val.to_ascii_lowercase().as_str() {
            "dolbyvision" | "dovi" | "dv" => "DOVI",
            "hdr10" | "hdr" => "HDR10",
            "hdr10plus" | "hdr10+" => "HDR10Plus",
            "hlg" => "HLG",
            "sdr" => "SDR",
            _ => val,
        }
        .to_owned(),
    )
}

fn infer_container(video: Option<&FnVideoStream>, file: &FnFileStream) -> Option<String> {
    if let Some(wrapper) = video.and_then(|v| non_empty(&v.wrapper)) {
        return Some(wrapper.to_ascii_lowercase());
    }
    let name = file.file_name.as_deref().or(file.path.as_deref())?;
    let (_, ext) = name.rsplit_once('.')?;
    (!ext.is_empty() && ext.len() <= 8).then(|| ext.to_ascii_lowercase())
}

fn text_subtitle_codec(codec: &str) -> bool {
    matches!(codec, "srt" | "subrip" | "ass" | "ssa" | "vtt" | "webvtt")
}

/// Build OcPlayer's `PlaybackInfo` from fnOS `play/info` + `stream/list`.
pub fn build_playback_info(play_info: Option<&FnPlayInfo>, streams: &FnStreamList) -> PlaybackInfo {
    let preferred_media_guid = play_info.and_then(|p| non_empty(&p.media_guid));

    let mut files = streams.files.clone();
    if let Some(pref) = preferred_media_guid.as_deref() {
        if let Some(pos) = files.iter().position(|f| f.guid == pref) {
            if pos > 0 {
                let item = files.remove(pos);
                files.insert(0, item);
            }
        }
    }

    let mut sources: Vec<PlaybackSource> = files
        .iter()
        .map(|file| {
            let videos: Vec<&FnVideoStream> = streams
                .video_streams
                .iter()
                .filter(|v| v.media_guid.as_deref() == Some(file.guid.as_str()))
                .collect();
            let audios: Vec<&FnAudioStream> = streams
                .audio_streams
                .iter()
                .filter(|a| a.media_guid.as_deref() == Some(file.guid.as_str()))
                .collect();
            let subs: Vec<&FnSubtitleStream> = streams
                .subtitle_streams
                .iter()
                .filter(|s| s.media_guid.as_deref() == Some(file.guid.as_str()))
                .collect();

            let primary_video = videos.first().copied();
            let mut media_streams = Vec::new();
            for v in &videos {
                let mut fields = Map::new();
                if let Some(w) = v.width {
                    fields.insert("Width".into(), json!(w));
                }
                if let Some(h) = v.height {
                    fields.insert("Height".into(), json!(h));
                }
                if let Some(bps) = v.bps {
                    fields.insert("BitRate".into(), json!(bps));
                }
                if let Some(fps) = parse_frame_rate(v.avg_frame_rate.as_deref())
                    .or_else(|| parse_frame_rate(v.r_frame_rate.as_deref()))
                {
                    fields.insert("AverageFrameRate".into(), json!(fps));
                }
                if let Some(bd) = v.bit_depth {
                    fields.insert("BitDepth".into(), json!(bd));
                }
                if let Some(cp) = non_empty(&v.color_primaries) {
                    fields.insert("ColorPrimaries".into(), json!(cp));
                }
                if let Some(ct) = non_empty(&v.color_transfer) {
                    fields.insert("ColorTransfer".into(), json!(ct));
                }
                if let Some(cs) = non_empty(&v.color_space) {
                    fields.insert("ColorSpace".into(), json!(cs));
                }
                if let Some(cr) = non_empty(&v.color_range) {
                    fields.insert("ColorRange".into(), json!(cr));
                }
                if let Some(prof) = non_empty(&v.profile) {
                    fields.insert("Profile".into(), json!(prof));
                }
                if let Some(prog) = v.progressive {
                    fields.insert("IsInterlaced".into(), json!(prog == 0));
                }
                media_streams.push(MediaStream {
                    index: v.index,
                    kind: Some("Video".into()),
                    language: None,
                    display_title: non_empty(&v.title),
                    codec: non_empty(&v.codec_name),
                    is_forced: Some(false),
                    is_default: Some(true),
                    video_range_type: map_video_range_type(v.color_range_type.as_deref()),
                    fields,
                });
            }

            for a in &audios {
                let mut fields = Map::new();
                if let Some(ch) = a.channels {
                    fields.insert("Channels".into(), json!(ch));
                }
                if let Some(sr) = parse_sample_rate(&a.sample_rate) {
                    fields.insert("SampleRate".into(), json!(sr));
                }
                if let Some(bps) = a.bps {
                    fields.insert("BitRate".into(), json!(bps));
                }
                if let Some(title) = non_empty(&a.title) {
                    fields.insert("Title".into(), json!(title));
                }
                media_streams.push(MediaStream {
                    index: a.index,
                    kind: Some("Audio".into()),
                    language: non_empty(&a.language),
                    display_title: non_empty(&a.title),
                    codec: non_empty(&a.codec_name),
                    is_forced: Some(false),
                    is_default: Some(a.is_default == Some(1)),
                    video_range_type: None,
                    fields,
                });
            }

            for s in &subs {
                let mut fields = Map::new();
                let is_ext = s.is_external == Some(1);
                fields.insert("IsExternal".into(), json!(is_ext));
                if let Some(title) = non_empty(&s.title) {
                    fields.insert("Title".into(), json!(title));
                }
                if let Some(guid) = non_empty(&s.guid) {
                    fields.insert("DeliveryUrl".into(), json!(subtitle_download_path(&guid)));
                }
                let codec = non_empty(&s.codec_name).or_else(|| non_empty(&s.format));
                media_streams.push(MediaStream {
                    index: s.index,
                    kind: Some("Subtitle".into()),
                    language: non_empty(&s.language),
                    display_title: non_empty(&s.title),
                    codec,
                    is_forced: Some(s.forced == Some(1)),
                    is_default: Some(s.is_default == Some(1)),
                    video_range_type: None,
                    fields,
                });
            }

            PlaybackSource {
                id: Some(file.guid.clone()),
                path: non_empty(&file.path),
                protocol: Some("Http".into()),
                container: infer_container(primary_video, file),
                bitrate: primary_video.and_then(|v| v.bps),
                name: non_empty(&file.file_name),
                size: file.size,
                supports_direct_play: Some(file.can_play != Some(0)),
                supports_direct_stream: Some(true),
                supports_transcoding: Some(false),
                run_time_ticks: primary_video
                    .and_then(|v| v.duration)
                    .filter(|&d| d > 0)
                    .map(|d| d.saturating_mul(10_000_000)),
                video_range_type: primary_video
                    .and_then(|v| map_video_range_type(v.color_range_type.as_deref())),
                media_streams,
            }
        })
        .collect();

    if sources.is_empty() {
        if let Some(media_guid) = preferred_media_guid {
            sources.push(PlaybackSource {
                id: Some(media_guid),
                path: None,
                protocol: Some("Http".into()),
                container: None,
                bitrate: None,
                name: None,
                size: None,
                supports_direct_play: Some(true),
                supports_direct_stream: Some(true),
                supports_transcoding: Some(false),
                run_time_ticks: None,
                video_range_type: None,
                media_streams: Vec::new(),
            });
        }
    }

    PlaybackInfo {
        media_sources: sources,
        play_session_id: play_info.and_then(|p| non_empty(&p.guid)),
    }
}

/// Build the canonical `media.fileInfo` + `media.subtitles` response payload
/// expected by `ocp-core` consumers (Apple & Windows).
pub fn build_media_projection(
    item_id: &str,
    streams: &FnStreamList,
    selected_source_id: Option<&str>,
) -> Value {
    let selected_file = match selected_source_id {
        Some(id) => streams.files.iter().find(|f| f.guid == id),
        None => streams
            .files
            .iter()
            .find(|f| f.can_play != Some(0))
            .or_else(|| streams.files.first()),
    };

    let Some(file) = selected_file else {
        return json!({
            "Items": [],
            "subtitles": [],
            "fileInfo": Value::Null,
        });
    };

    let media_guid = file.guid.as_str();
    let video = streams
        .video_streams
        .iter()
        .find(|v| v.media_guid.as_deref() == Some(media_guid));
    let audios: Vec<&FnAudioStream> = streams
        .audio_streams
        .iter()
        .filter(|a| a.media_guid.as_deref() == Some(media_guid))
        .collect();
    let subs: Vec<&FnSubtitleStream> = streams
        .subtitle_streams
        .iter()
        .filter(|s| s.media_guid.as_deref() == Some(media_guid))
        .collect();

    let subtitles_projection: Vec<Value> = subs
        .iter()
        .enumerate()
        .filter_map(|(pos, sub)| {
            if sub.is_external != Some(1) {
                return None;
            }
            let codec = non_empty(&sub.codec_name)
                .or_else(|| non_empty(&sub.format))?
                .to_ascii_lowercase();
            if !text_subtitle_codec(&codec) {
                return None;
            }
            let index = sub.index.unwrap_or(pos as i32);
            let delivery_url = non_empty(&sub.guid).map(|g| subtitle_download_path(&g));
            Some(json!({
                "itemId": item_id,
                "mediaSourceId": media_guid,
                "index": index,
                "codec": codec,
                "title": non_empty(&sub.title),
                "language": non_empty(&sub.language),
                "remotePath": delivery_url,
            }))
        })
        .collect();

    let video_json = video.map(|v| {
        json!({
            "codec": non_empty(&v.codec_name),
            "width": v.width,
            "height": v.height,
            "bitrate": v.bps,
            "frameRate": parse_frame_rate(v.avg_frame_rate.as_deref())
                .or_else(|| parse_frame_rate(v.r_frame_rate.as_deref())),
            "bitDepth": v.bit_depth,
            "colorPrimaries": non_empty(&v.color_primaries),
            "colorTransfer": non_empty(&v.color_transfer),
            "colorSpace": non_empty(&v.color_space),
            "colorRange": non_empty(&v.color_range),
            "videoRangeType": map_video_range_type(v.color_range_type.as_deref()),
            "profile": non_empty(&v.profile),
            "isInterlaced": v.progressive == Some(0),
        })
    });

    let audio_json: Vec<Value> = audios
        .iter()
        .map(|a| {
            json!({
                "codec": non_empty(&a.codec_name),
                "channels": a.channels,
                "channelLayout": non_empty(&a.audio_type),
                "sampleRate": parse_sample_rate(&a.sample_rate),
                "bitrate": a.bps,
                "language": non_empty(&a.language),
                "title": non_empty(&a.title),
                "isDefault": a.is_default == Some(1),
            })
        })
        .collect();

    let sub_tracks_json: Vec<Value> = subs
        .iter()
        .map(|s| {
            json!({
                "codec": non_empty(&s.codec_name).or_else(|| non_empty(&s.format)),
                "language": non_empty(&s.language),
                "title": non_empty(&s.title),
                "isDefault": s.is_default == Some(1),
                "isForced": s.forced == Some(1),
                "isExternal": s.is_external == Some(1),
            })
        })
        .collect();

    let file_name = non_empty(&file.file_name).or_else(|| {
        file.path
            .as_deref()
            .map(|p| p.trim_end_matches('/'))
            .and_then(|p| p.rsplit('/').next())
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
    });

    let file_info = json!({
        "video": video_json,
        "audioTracks": audio_json,
        "subtitleTracks": sub_tracks_json,
        "container": infer_container(video, file),
        "sizeBytes": file.size,
        "durationSeconds": video.and_then(|v| v.duration).filter(|&d| d > 0).map(|d| d as f64),
        "fileName": file_name,
        "sourceCount": streams.files.len(),
    });

    json!({
        "Items": [],
        "subtitles": subtitles_projection,
        "fileInfo": file_info,
    })
}

pub fn played_state(played: bool) -> PlayState {
    if played {
        PlayState {
            position_seconds: 0.0,
            played: true,
            percentage: 1.0,
            unplayed_count: None,
            last_played_at: None,
        }
    } else {
        PlayState::default()
    }
}
