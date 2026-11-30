//! Native fnOS TrimMedia (`/v/api/v1/...`) client and canonical OcPlayer projections.

pub mod authx;
pub mod dto;

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use ocp_http::{HttpClient, HttpError, HttpTransport};
use ocp_jellyfin::{
    ItemsQuery, MediaItem, MediaItemsPage, MediaLibrary, PlayState, PlaybackInfo, PlayedItem,
    PlayedItemsPage, ServerInfo, ServerProfile, SortField, WatchState,
};
use reqwest::{
    header::{HeaderMap, HeaderValue},
    Method, Url,
};
use serde::de::DeserializeOwned;
use serde_json::{json, Value};
use thiserror::Error;

use crate::authx::{api_v1_url, sign_request};
use crate::dto::{
    build_media_projection, build_playback_info, item_backdrop_image, item_logo_image,
    item_primary_image, map_item, map_library, map_person, merge_item_detail, played_state,
    server_info, Envelope, FnGenre, FnItem, FnPersonListData, FnPlayInfo, FnStreamList,
    ItemListData, LoginData, MapItemContext, MediaDb, SysConfig, SysVersion, UserInfo,
};

static SHUFFLE_COUNTER: AtomicU64 = AtomicU64::new(1);

type BoxedOptFuture<'a, O> = Option<Pin<Box<dyn Future<Output = O> + Send + 'a>>>;

async fn opt_fut<O>(fut: BoxedOptFuture<'_, O>) -> Option<O> {
    match fut {
        Some(f) => Some(f.await),
        None => None,
    }
}

async fn map_concurrent_8<'a, I, O, F, Fut>(items: Vec<I>, mut f: F) -> Vec<O>
where
    F: FnMut(I) -> Fut,
    Fut: Future<Output = O> + Send + 'a,
    O: Send,
{
    let mut results = Vec::with_capacity(items.len());
    let mut iter = items.into_iter();
    loop {
        let mut batch: [BoxedOptFuture<'a, O>; 8] =
            [None, None, None, None, None, None, None, None];
        let mut count = 0;
        for slot in &mut batch {
            if let Some(item) = iter.next() {
                *slot = Some(Box::pin(f(item)));
                count += 1;
            } else {
                break;
            }
        }
        if count == 0 {
            break;
        }
        let [f0, f1, f2, f3, f4, f5, f6, f7] = batch;
        let (r0, r1, r2, r3, r4, r5, r6, r7) = tokio::join!(
            opt_fut(f0),
            opt_fut(f1),
            opt_fut(f2),
            opt_fut(f3),
            opt_fut(f4),
            opt_fut(f5),
            opt_fut(f6),
            opt_fut(f7),
        );
        for res in [r0, r1, r2, r3, r4, r5, r6, r7].into_iter().flatten() {
            results.push(res);
        }
    }
    results
}

fn shuffle_slice<T>(slice: &mut [T]) {
    if slice.len() <= 1 {
        return;
    }
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0x9e37_79b9_7f4a_7c15);
    let seq = SHUFFLE_COUNTER.fetch_add(1, Ordering::Relaxed);
    let mut state = nanos ^ seq.wrapping_mul(0x517c_c1b7_2722_0a95) ^ 0x9e37_79b9_7f4a_7c15;
    if state == 0 {
        state = 0x9e37_79b9_7f4a_7c15;
    }
    for i in (1..slice.len()).rev() {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        let j = (state as usize) % (i + 1);
        slice.swap(i, j);
    }
}

fn is_episode_type(item: &FnItem) -> bool {
    matches!(item.item_type.as_deref(), Some("Episode") | Some("episode"))
}

fn is_played_item(item: &FnItem) -> bool {
    item.watched == Some(1) || item.is_watched == Some(1)
}

fn trimmed_opt(opt: Option<&str>) -> Option<&str> {
    opt.map(str::trim).filter(|s| !s.is_empty())
}

#[derive(Debug, Error)]
pub enum FnOsError {
    #[error("authentication failed or session expired")]
    Unauthorized,
    #[error("invalid server profile: {0}")]
    InvalidProfile(String),
    #[error("HTTP: {0}")]
    Http(#[from] HttpError),
    #[error("fnOS API error ({code}): {message}")]
    Api { code: i64, message: String },
    #[error("fnOS server response: {0}")]
    Server(String),
}

pub fn image_url(
    profile: &ServerProfile,
    _item_id: &str,
    _image_type: &str,
    tag: Option<&str>,
    max_width: Option<u32>,
) -> Result<Url, FnOsError> {
    let path = tag
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| FnOsError::InvalidProfile("fnOS image tag (path) is missing".into()))?;
    authx::image_url(&profile.base_url, path, max_width)
}

pub fn stream_url(
    profile: &ServerProfile,
    item_id: &str,
    media_source_id: Option<&str>,
) -> Result<Url, FnOsError> {
    let media_guid = media_source_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(item_id);
    authx::stream_url(&profile.base_url, media_guid)
}

pub fn extract_raw_token(profile: &ServerProfile) -> Option<&str> {
    if let Some(token) = profile
        .token
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return Some(token);
    }
    profile
        .authorization_header
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.starts_with("MediaBrowser ") && !s.starts_with("Emby "))
}

pub struct FnOsClient<T = reqwest::Client> {
    pub profile: ServerProfile,
    http: HttpClient<T>,
}

impl FnOsClient<reqwest::Client> {
    pub fn new(profile: ServerProfile) -> Self {
        Self {
            profile,
            http: HttpClient::new(),
        }
    }
}

impl<T: HttpTransport> FnOsClient<T> {
    pub fn with_http(profile: ServerProfile, http: HttpClient<T>) -> Self {
        Self { profile, http }
    }

    fn build_headers(
        &self,
        method: &Method,
        url: &Url,
        body_json: Option<&str>,
        token_override: Option<&str>,
        sign: bool,
    ) -> HeaderMap {
        let mut headers = HeaderMap::new();
        headers.insert(
            reqwest::header::ACCEPT,
            HeaderValue::from_static("application/json"),
        );
        if sign {
            let authx = sign_request(method, url, body_json);
            if let Ok(value) = HeaderValue::from_str(&authx) {
                headers.insert("authx", value);
            }
        }
        let token = token_override.or_else(|| extract_raw_token(&self.profile));
        if let Some(token) = token {
            if let Ok(value) = HeaderValue::from_str(token) {
                headers.insert(reqwest::header::AUTHORIZATION, value);
            }
        }
        if let Some(ua) = self
            .profile
            .user_agent
            .as_deref()
            .filter(|s| !s.trim().is_empty())
        {
            if let Ok(value) = HeaderValue::from_str(ua) {
                headers.insert(reqwest::header::USER_AGENT, value);
            }
        }
        headers
    }

    async fn request<R: DeserializeOwned>(
        &self,
        method: Method,
        api_path: &str,
        query: &[(&str, String)],
        body: Option<Value>,
        token_override: Option<&str>,
        retry: bool,
    ) -> Result<R, FnOsError> {
        let url = api_v1_url(&self.profile.base_url, api_path, query)?;
        let body_str = body.as_ref().map(Value::to_string);
        let skip_sign = method == Method::POST && api_path == "/play/record";
        let headers = self.build_headers(
            &method,
            &url,
            body_str.as_deref(),
            token_override,
            !skip_sign,
        );
        let env: Envelope<R> = if retry {
            self.http.json(method, url, headers, body).await?
        } else {
            self.http.json_once(method, url, headers, body).await?
        };
        classify_envelope(env)
    }

    async fn request_opt<R: DeserializeOwned>(
        &self,
        method: Method,
        api_path: &str,
        query: &[(&str, String)],
        body: Option<Value>,
        token_override: Option<&str>,
        retry: bool,
    ) -> Result<Option<R>, FnOsError> {
        let url = api_v1_url(&self.profile.base_url, api_path, query)?;
        let body_str = body.as_ref().map(Value::to_string);
        let skip_sign = method == Method::POST && api_path == "/play/record";
        let headers = self.build_headers(
            &method,
            &url,
            body_str.as_deref(),
            token_override,
            !skip_sign,
        );
        let env: Envelope<R> = if retry {
            self.http.json(method, url, headers, body).await?
        } else {
            self.http.json_once(method, url, headers, body).await?
        };
        classify_envelope_opt(env)
    }

    /// Public server probe (`/v/api/v1/sys/config` + `/v/api/v1/sys/version`).
    pub async fn probe(&self) -> Result<ServerInfo, FnOsError> {
        let config: SysConfig = self
            .request(Method::GET, "/sys/config", &[], None, None, false)
            .await?;
        let version: Option<SysVersion> = self
            .request_opt(Method::GET, "/sys/version", &[], None, None, false)
            .await
            .ok()
            .flatten();
        Ok(server_info(config, version))
    }

    /// Username/password login (`POST /v/api/v1/login` -> `GET /v/api/v1/user/info`).
    pub async fn login(
        &self,
        username: &str,
        password: &str,
    ) -> Result<ocp_jellyfin::LoginResult, FnOsError> {
        let body = json!({
            "username": username,
            "password": password,
            "app_name": "trimemedia-web",
        });
        let login_data: LoginData = self
            .request(Method::POST, "/login", &[], Some(body), None, false)
            .await
            .map_err(|err| match err {
                FnOsError::Api { .. } => FnOsError::Unauthorized,
                other => other,
            })?;
        let token = login_data
            .token
            .filter(|s| !s.is_empty())
            .ok_or(FnOsError::Unauthorized)?;
        let user: Option<UserInfo> = self
            .request_opt(Method::GET, "/user/info", &[], None, Some(&token), false)
            .await
            .ok()
            .flatten();
        let user_id = user
            .as_ref()
            .and_then(|u| u.guid.as_deref())
            .filter(|s| !s.is_empty())
            .unwrap_or(username)
            .to_owned();
        let user_name = user
            .and_then(|u| u.username)
            .filter(|s| !s.is_empty())
            .or_else(|| Some(username.to_owned()));
        Ok(ocp_jellyfin::LoginResult {
            token,
            user_id,
            user_name,
            primary_image_tag: None,
        })
    }

    pub async fn current_user(&self) -> Result<Value, FnOsError> {
        let user: UserInfo = self
            .request(Method::GET, "/user/info", &[], None, None, true)
            .await?;
        Ok(json!({
            "Id": user.guid,
            "Name": user.username,
            "PrimaryImageTag": Value::Null,
        }))
    }

    async fn genre_map(&self) -> HashMap<i64, String> {
        let genres: Option<Vec<FnGenre>> = self
            .request_opt(Method::GET, "/tag/genres", &[], None, None, true)
            .await
            .ok()
            .flatten();
        genres
            .unwrap_or_default()
            .into_iter()
            .map(|g| (g.id, g.value))
            .collect()
    }

    async fn fetch_item_opt(&self, guid: &str) -> Option<(String, FnItem)> {
        let path = format!("/item/{guid}");
        let item = self
            .request_opt::<FnItem>(Method::GET, &path, &[], None, None, true)
            .await
            .ok()
            .flatten()?;
        Some((guid.to_owned(), item))
    }

    async fn hydrate_items(&self, list: &[FnItem], fetch_genres: bool) -> Vec<MediaItem> {
        let guids: Vec<String> = list
            .iter()
            .filter(|it| !it.guid.trim().is_empty())
            .map(|it| it.guid.clone())
            .collect();
        let details_fut =
            map_concurrent_8(
                guids,
                |guid| async move { self.fetch_item_opt(&guid).await },
            );
        let (details, genres) = if fetch_genres {
            let (details, genres) = tokio::join!(details_fut, self.genre_map());
            (details, genres)
        } else {
            (details_fut.await, HashMap::new())
        };
        let mut detail_map: HashMap<String, FnItem> = details.into_iter().flatten().collect();
        list.iter()
            .map(|raw| {
                let merged = detail_map
                    .remove(&raw.guid)
                    .map(|detail| merge_item_detail(raw, detail));
                let target = merged.as_ref().unwrap_or(raw);
                map_item(target, MapItemContext::empty(&genres))
            })
            .collect()
    }

    async fn resolve_play_list_items(&self, list: &[FnItem]) -> Vec<MediaItem> {
        let mut season_guids = Vec::new();
        let mut seen_seasons = HashSet::new();
        let mut direct_series_guids = Vec::new();
        let mut seen_series = HashSet::new();
        let mut non_ep_guids = Vec::new();
        let mut seen_non_ep = HashSet::new();

        for raw in list {
            if is_episode_type(raw) {
                if let Some(series_guid) = trimmed_opt(raw.grand_guid.as_deref()) {
                    if seen_series.insert(series_guid.to_owned()) {
                        direct_series_guids.push(series_guid.to_owned());
                    }
                } else if let Some(season_guid) = trimmed_opt(raw.parent_guid.as_deref()) {
                    if seen_seasons.insert(season_guid.to_owned()) {
                        season_guids.push(season_guid.to_owned());
                    }
                }
            } else if !raw.guid.trim().is_empty() && seen_non_ep.insert(raw.guid.clone()) {
                non_ep_guids.push(raw.guid.clone());
            }
        }

        let season_results = map_concurrent_8(season_guids, |guid| async move {
            self.fetch_item_opt(&guid).await
        })
        .await;
        let seasons_map: HashMap<String, FnItem> = season_results.into_iter().flatten().collect();

        for season in seasons_map.values() {
            if let Some(series_guid) = trimmed_opt(season.parent_guid.as_deref()) {
                if seen_series.insert(series_guid.to_owned()) {
                    direct_series_guids.push(series_guid.to_owned());
                }
            }
        }

        let mut item_guids_to_fetch = direct_series_guids;
        item_guids_to_fetch.extend(non_ep_guids);
        let extra_results = map_concurrent_8(item_guids_to_fetch, |guid| async move {
            self.fetch_item_opt(&guid).await
        })
        .await;
        let mut extra_map: HashMap<String, FnItem> = extra_results.into_iter().flatten().collect();

        let genres = HashMap::new();
        list.iter()
            .map(|raw| {
                if is_episode_type(raw) {
                    let season = trimmed_opt(raw.parent_guid.as_deref())
                        .and_then(|guid| seasons_map.get(guid));
                    let resolved_series_id = trimmed_opt(raw.grand_guid.as_deref())
                        .or_else(|| season.and_then(|s| trimmed_opt(s.parent_guid.as_deref())))
                        .map(str::to_owned);
                    let resolved_season_name = season
                        .and_then(|s| trimmed_opt(s.title.as_deref()))
                        .map(str::to_owned);
                    let series = resolved_series_id
                        .as_deref()
                        .and_then(|id| extra_map.get(id));
                    let series_name = series
                        .and_then(|s| trimmed_opt(s.title.as_deref()))
                        .map(str::to_owned);
                    let parent_backdrop_tag = series.and_then(item_backdrop_image);
                    let parent_backdrop_id = parent_backdrop_tag
                        .as_ref()
                        .and(resolved_series_id.as_deref());
                    let series_primary_tag = series.and_then(item_primary_image);
                    let parent_logo_tag = series.and_then(item_logo_image);
                    let parent_logo_id =
                        parent_logo_tag.as_ref().and(resolved_series_id.as_deref());

                    map_item(
                        raw,
                        MapItemContext {
                            genre_map: &genres,
                            cast: Vec::new(),
                            series_id_override: resolved_series_id.as_deref(),
                            series_name_override: series_name.as_deref(),
                            season_name_override: resolved_season_name.as_deref(),
                            parent_backdrop_item_id: parent_backdrop_id,
                            parent_backdrop_image_tag: parent_backdrop_tag.as_deref(),
                            series_primary_image_tag: series_primary_tag.as_deref(),
                            parent_logo_item_id: parent_logo_id,
                            parent_logo_image_tag: parent_logo_tag.as_deref(),
                        },
                    )
                } else {
                    let merged = extra_map
                        .remove(&raw.guid)
                        .map(|detail| merge_item_detail(raw, detail));
                    let target = merged.as_ref().unwrap_or(raw);
                    map_item(target, MapItemContext::empty(&genres))
                }
            })
            .collect()
    }

    pub async fn libraries(&self) -> Result<Vec<MediaLibrary>, FnOsError> {
        let list: Vec<MediaDb> = self
            .request_opt(Method::GET, "/mediadb/list", &[], None, None, true)
            .await?
            .unwrap_or_default();
        Ok(list.into_iter().map(map_library).collect())
    }

    pub async fn resume_items(&self, limit: i32) -> Result<Vec<MediaItem>, FnOsError> {
        let list: Vec<FnItem> = self
            .request_opt(Method::GET, "/play/list", &[], None, None, true)
            .await?
            .unwrap_or_default();
        let filtered: Vec<FnItem> = list
            .into_iter()
            .filter(|it| !is_played_item(it) && it.ts.unwrap_or(0) > 0)
            .take(limit.clamp(1, 100) as usize)
            .collect();
        Ok(self.resolve_play_list_items(&filtered).await)
    }

    pub async fn next_up(&self, limit: i32) -> Result<Vec<MediaItem>, FnOsError> {
        let list: Vec<FnItem> = self
            .request_opt(Method::GET, "/play/list", &[], None, None, true)
            .await?
            .unwrap_or_default();
        let filtered: Vec<FnItem> = list
            .into_iter()
            .filter(|it| is_episode_type(it) && !is_played_item(it) && it.ts.unwrap_or(0) <= 0)
            .take(limit.clamp(1, 100) as usize)
            .collect();
        Ok(self.resolve_play_list_items(&filtered).await)
    }

    pub async fn latest_items(&self, limit: i32) -> Result<Vec<MediaItem>, FnOsError> {
        let body = json!({
            "exclude_grouped_video": 1,
            "tags": { "type": ["Movie", "TV", "Video"] },
            "page": 1,
            "page_size": limit.clamp(1, 100),
            "sort_column": "create_time",
            "sort_type": "DESC",
        });
        let data: ItemListData = self
            .request(Method::POST, "/item/list", &[], Some(body), None, true)
            .await?;
        Ok(self.hydrate_items(&data.list, true).await)
    }

    pub async fn random_items(&self, limit: i32) -> Result<Vec<MediaItem>, FnOsError> {
        let wanted = limit.clamp(1, 100) as usize;
        let body = json!({
            "exclude_grouped_video": 1,
            "tags": { "type": ["Movie", "TV"] },
            "page": 1,
            "page_size": (wanted * 2).clamp(16, 48),
            "sort_column": "vote_average",
            "sort_type": "DESC",
        });
        let mut data: ItemListData = self
            .request(Method::POST, "/item/list", &[], Some(body), None, true)
            .await?;
        shuffle_slice(&mut data.list);
        let sample_count = (wanted * 2).min(24).min(data.list.len());
        let hydrated = self.hydrate_items(&data.list[..sample_count], false).await;
        let with_backdrops: Vec<MediaItem> = hydrated
            .iter()
            .filter(|it| {
                it.backdrop_image_tags
                    .as_array()
                    .is_some_and(|arr| !arr.is_empty())
            })
            .take(wanted)
            .cloned()
            .collect();
        if !with_backdrops.is_empty() {
            Ok(with_backdrops)
        } else {
            Ok(hydrated.into_iter().take(wanted).collect())
        }
    }

    pub async fn item(&self, id: &str) -> Result<MediaItem, FnOsError> {
        let id = authx::validate_path_segment(id)?;
        let detail_path = format!("/item/{id}");
        let persons_path = format!("/person/list/{id}");
        let detail_fut = self.request::<FnItem>(Method::GET, &detail_path, &[], None, None, true);
        let persons_fut = self.request_opt::<FnPersonListData>(
            Method::POST,
            &persons_path,
            &[],
            Some(json!({ "page": 1, "page_size": 30 })),
            None,
            true,
        );
        let genres_fut = self.genre_map();

        let (detail, persons, genres) = tokio::join!(detail_fut, persons_fut, genres_fut);
        let detail = detail?;
        let cast = persons
            .ok()
            .flatten()
            .map(|p| p.list.into_iter().filter_map(map_person).collect())
            .unwrap_or_default();

        let season =
            if is_episode_type(&detail) && trimmed_opt(detail.grand_guid.as_deref()).is_none() {
                match trimmed_opt(detail.parent_guid.as_deref()) {
                    Some(season_guid) => self.fetch_item_opt(season_guid).await.map(|(_, s)| s),
                    None => None,
                }
            } else {
                None
            };
        let resolved_series_id = if is_episode_type(&detail) {
            trimmed_opt(detail.grand_guid.as_deref())
                .or_else(|| {
                    season
                        .as_ref()
                        .and_then(|s| trimmed_opt(s.parent_guid.as_deref()))
                })
                .map(str::to_owned)
        } else {
            None
        };
        let series = match resolved_series_id.as_deref() {
            Some(series_guid) => self.fetch_item_opt(series_guid).await.map(|(_, s)| s),
            None => None,
        };
        let series_name = series
            .as_ref()
            .and_then(|s| trimmed_opt(s.title.as_deref()))
            .map(str::to_owned);
        let season_name = season
            .as_ref()
            .and_then(|s| trimmed_opt(s.title.as_deref()))
            .map(str::to_owned);
        let parent_backdrop_tag = series.as_ref().and_then(item_backdrop_image);
        let parent_backdrop_id = parent_backdrop_tag
            .as_ref()
            .and(resolved_series_id.as_deref());
        let series_primary_tag = series.as_ref().and_then(item_primary_image);
        let parent_logo_tag = series.as_ref().and_then(item_logo_image);
        let parent_logo_id = parent_logo_tag.as_ref().and(resolved_series_id.as_deref());

        Ok(map_item(
            &detail,
            MapItemContext {
                genre_map: &genres,
                cast,
                series_id_override: resolved_series_id.as_deref(),
                series_name_override: series_name.as_deref(),
                season_name_override: season_name.as_deref(),
                parent_backdrop_item_id: parent_backdrop_id,
                parent_backdrop_image_tag: parent_backdrop_tag.as_deref(),
                series_primary_image_tag: series_primary_tag.as_deref(),
                parent_logo_item_id: parent_logo_id,
                parent_logo_image_tag: parent_logo_tag.as_deref(),
            },
        ))
    }

    pub async fn seasons(&self, series_id: &str) -> Result<Vec<MediaItem>, FnOsError> {
        let list: Vec<FnItem> = self
            .request_opt(
                Method::GET,
                &format!("/season/list/{series_id}"),
                &[],
                None,
                None,
                true,
            )
            .await?
            .unwrap_or_default();
        let genres = HashMap::new();
        let mut items: Vec<MediaItem> = list
            .iter()
            .map(|it| {
                map_item(
                    it,
                    MapItemContext {
                        series_id_override: Some(series_id),
                        ..MapItemContext::empty(&genres)
                    },
                )
            })
            .collect();
        items.sort_by_key(|s| s.index_number.unwrap_or(i32::MAX));
        Ok(items)
    }

    async fn season_episodes(
        &self,
        series_id: &str,
        season_guid: &str,
        genres: &HashMap<i64, String>,
    ) -> Result<Vec<MediaItem>, FnOsError> {
        let list: Vec<FnItem> = self
            .request_opt(
                Method::GET,
                &format!("/episode/list/{season_guid}"),
                &[],
                None,
                None,
                true,
            )
            .await?
            .unwrap_or_default();
        Ok(list
            .iter()
            .map(|it| {
                map_item(
                    it,
                    MapItemContext {
                        series_id_override: Some(series_id),
                        ..MapItemContext::empty(genres)
                    },
                )
            })
            .collect())
    }

    pub async fn episodes(
        &self,
        series_id: &str,
        season_id: Option<&str>,
        start_item_id: Option<&str>,
        start_index: Option<i32>,
        limit: Option<i32>,
    ) -> Result<Vec<MediaItem>, FnOsError> {
        let genres = HashMap::new();
        let mut items: Vec<MediaItem> = if let Some(season_guid) = season_id {
            self.season_episodes(series_id, season_guid, &genres)
                .await?
        } else {
            let seasons = self.seasons(series_id).await?;
            let season_ids: Vec<String> = seasons.into_iter().map(|s| s.id).collect();
            let batches = map_concurrent_8(season_ids, |sid| {
                let genres_ref = &genres;
                async move { self.season_episodes(series_id, &sid, genres_ref).await }
            })
            .await;
            let mut all = Vec::new();
            for batch in batches {
                all.extend(batch?);
            }
            all
        };

        items.sort_by(|a, b| {
            (
                a.season_number.map(i64::from).unwrap_or(i64::MAX),
                a.index_number.map(i64::from).unwrap_or(i64::MAX),
                &a.id,
            )
                .cmp(&(
                    b.season_number.map(i64::from).unwrap_or(i64::MAX),
                    b.index_number.map(i64::from).unwrap_or(i64::MAX),
                    &b.id,
                ))
        });

        if let Some(start_id) = start_item_id {
            if let Some(pos) = items.iter().position(|ep| ep.id == start_id) {
                items = items.split_off(pos);
            }
        }
        if let Some(offset) = start_index.filter(|&i| i > 0) {
            let skip = (offset as usize).min(items.len());
            items = items.split_off(skip);
        }
        if let Some(max) = limit.filter(|&l| l > 0) {
            items.truncate(max as usize);
        }
        Ok(items)
    }

    pub async fn items_page_filtered(
        &self,
        query: &ItemsQuery,
    ) -> Result<MediaItemsPage, FnOsError> {
        let start = query.start_index.max(0);
        let limit = query.limit.clamp(1, 500);
        let genres = HashMap::new();

        // 1. Season query shortcut (matches `browse.seasons` pattern).
        if let (Some(parent_id), Some(kinds)) = (&query.parent_id, &query.kinds) {
            if kinds.len() == 1 && kinds[0].eq_ignore_ascii_case("season") {
                let seasons = self.seasons(parent_id).await?;
                let total = seasons.len() as i32;
                let items = seasons
                    .into_iter()
                    .skip(start as usize)
                    .take(limit as usize)
                    .collect();
                return Ok(MediaItemsPage {
                    items,
                    start_index: start,
                    total_record_count: Some(total),
                });
            }
        }

        // 2. Full-text search via `GET /v/api/v1/search/list?q=...`.
        if let Some(term) = query
            .search_term
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let raw: Vec<FnItem> = self
                .request_opt(
                    Method::GET,
                    "/search/list",
                    &[("q", term.to_owned())],
                    None,
                    None,
                    true,
                )
                .await?
                .unwrap_or_default();
            let filtered: Vec<MediaItem> = raw
                .iter()
                .filter(|it| matches_filters(it, query))
                .map(|it| map_item(it, MapItemContext::empty(&genres)))
                .collect();
            let total = filtered.len() as i32;
            let items = filtered
                .into_iter()
                .skip(start as usize)
                .take(limit as usize)
                .collect();
            return Ok(MediaItemsPage {
                items,
                start_index: start,
                total_record_count: Some(total),
            });
        }

        // 3. Random ambient backdrop queries (`sort=random`, empty parent/search/watch filter)
        // need hydrated `backdrops` that `/item/list` omits.
        if query
            .parent_id
            .as_deref()
            .is_none_or(|s| s.trim().is_empty())
            && query
                .search_term
                .as_deref()
                .is_none_or(|s| s.trim().is_empty())
            && matches!(query.watch_state, None | Some(WatchState::All))
            && matches!(
                query.sort.as_ref().map(|s| &s.field),
                Some(SortField::Random)
            )
        {
            let items = self.random_items(limit).await?;
            return Ok(MediaItemsPage {
                items,
                start_index: start,
                total_record_count: None,
            });
        }

        // 4. Standard library listing via `POST /v/api/v1/item/list`.
        let fn_types = map_query_kinds(query.kinds.as_deref());
        let (sort_column, sort_type) = map_query_sort(query.sort.as_ref());
        let needs_watch_filter = matches!(
            query.watch_state,
            Some(WatchState::Watched | WatchState::Unwatched)
        );

        if needs_watch_filter {
            const PAGE_SIZE: i32 = 200;
            const MAX_PAGES: i32 = 25;
            let mut filtered: Vec<MediaItem> = Vec::new();
            let mut fetched = 0usize;
            for page in 1..=MAX_PAGES {
                let mut body = json!({
                    "exclude_grouped_video": 1,
                    "tags": { "type": fn_types },
                    "page": page,
                    "page_size": PAGE_SIZE,
                    "sort_column": sort_column,
                    "sort_type": sort_type,
                });
                if let Some(parent_id) = query.parent_id.as_deref().filter(|s| !s.is_empty()) {
                    body["ancestor_guid"] = json!(parent_id);
                }
                let data: ItemListData = self
                    .request(Method::POST, "/item/list", &[], Some(body), None, true)
                    .await?;
                let batch_len = data.list.len();
                fetched += batch_len;
                for it in &data.list {
                    if matches_watch_state(it, query.watch_state) {
                        filtered.push(map_item(it, MapItemContext::empty(&genres)));
                    }
                }
                let total_known = data.total.filter(|&t| t >= 0).map(|t| t as usize);
                if batch_len < PAGE_SIZE as usize || total_known.is_some_and(|t| fetched >= t) {
                    break;
                }
            }
            let total = filtered.len() as i32;
            let items = filtered
                .into_iter()
                .skip(start as usize)
                .take(limit as usize)
                .collect();
            Ok(MediaItemsPage {
                items,
                start_index: start,
                total_record_count: Some(total),
            })
        } else {
            let page = (start / limit) + 1;
            let offset = (start % limit) as usize;
            let make_body = |p: i32| {
                let mut body = json!({
                    "exclude_grouped_video": 1,
                    "tags": { "type": fn_types },
                    "page": p,
                    "page_size": limit,
                    "sort_column": sort_column,
                    "sort_type": sort_type,
                });
                if let Some(parent_id) = query.parent_id.as_deref().filter(|s| !s.is_empty()) {
                    body["ancestor_guid"] = json!(parent_id);
                }
                body
            };
            let first: ItemListData = self
                .request(
                    Method::POST,
                    "/item/list",
                    &[],
                    Some(make_body(page)),
                    None,
                    true,
                )
                .await?;
            let total_record_count = first.total;
            let mut combined = first.list;
            if offset > 0
                && combined.len() == limit as usize
                && total_record_count.is_none_or(|t| page.saturating_mul(limit) < t)
            {
                let second: ItemListData = self
                    .request(
                        Method::POST,
                        "/item/list",
                        &[],
                        Some(make_body(page + 1)),
                        None,
                        true,
                    )
                    .await?;
                combined.extend(second.list);
            }
            let items: Vec<MediaItem> = combined
                .iter()
                .skip(offset)
                .take(limit as usize)
                .map(|it| map_item(it, MapItemContext::empty(&genres)))
                .collect();
            Ok(MediaItemsPage {
                items,
                start_index: start,
                total_record_count,
            })
        }
    }

    pub async fn played_items_page(
        &self,
        start: i32,
        limit: i32,
    ) -> Result<PlayedItemsPage, FnOsError> {
        const PAGE_SIZE: i32 = 200;
        const MAX_PAGES: i32 = 25;
        let start = start.max(0);
        let limit = limit.clamp(1, 500);
        let genres = HashMap::new();
        let mut watched: Vec<PlayedItem> = Vec::new();
        let mut fetched = 0usize;
        for page in 1..=MAX_PAGES {
            let body = json!({
                "exclude_grouped_video": 1,
                "tags": { "type": ["Movie", "TV", "Video"] },
                "page": page,
                "page_size": PAGE_SIZE,
                "sort_column": "create_time",
                "sort_type": "DESC",
            });
            let data: ItemListData = self
                .request(Method::POST, "/item/list", &[], Some(body), None, true)
                .await?;
            let batch_len = data.list.len();
            fetched += batch_len;
            for it in &data.list {
                if it.watched == Some(1) || it.is_watched == Some(1) {
                    let item = map_item(it, MapItemContext::empty(&genres));
                    let last_played_at = item.normalized_play_state().last_played_at;
                    watched.push(PlayedItem {
                        item,
                        last_played_at,
                    });
                }
            }
            let total_known = data.total.filter(|&t| t >= 0).map(|t| t as usize);
            if batch_len < PAGE_SIZE as usize || total_known.is_some_and(|t| fetched >= t) {
                break;
            }
        }
        let total = watched.len() as i32;
        let items = watched
            .into_iter()
            .skip(start as usize)
            .take(limit as usize)
            .collect();
        Ok(PlayedItemsPage {
            items,
            start_index: start,
            total_record_count: Some(total),
        })
    }

    pub async fn similar_items(&self, id: &str, limit: i32) -> Result<Vec<MediaItem>, FnOsError> {
        let id = authx::validate_path_segment(id)?;
        let target: FnItem = self
            .request(Method::GET, &format!("/item/{id}"), &[], None, None, true)
            .await?;
        let target_type = match target.item_type.as_deref() {
            Some("TV") | Some("Season") | Some("Episode") => "TV",
            _ => "Movie",
        };
        let mut body = json!({
            "exclude_grouped_video": 1,
            "tags": { "type": [target_type] },
            "page": 1,
            "page_size": (limit.clamp(1, 50) + 1),
            "sort_column": "vote_average",
            "sort_type": "DESC",
        });
        if let Some(ancestor) = target.ancestor_guid.as_deref().filter(|s| !s.is_empty()) {
            body["ancestor_guid"] = json!(ancestor);
        }
        let data: ItemListData = self
            .request(Method::POST, "/item/list", &[], Some(body), None, true)
            .await?;
        let genres = HashMap::new();
        Ok(data
            .list
            .iter()
            .filter(|it| it.guid != id)
            .take(limit.clamp(1, 100) as usize)
            .map(|it| map_item(it, MapItemContext::empty(&genres)))
            .collect())
    }

    pub async fn playback_info(&self, item_id: &str) -> Result<PlaybackInfo, FnOsError> {
        let stream_path = format!("/stream/list/{item_id}");
        let play_fut = self.request_opt::<FnPlayInfo>(
            Method::POST,
            "/play/info",
            &[],
            Some(json!({ "item_guid": item_id })),
            None,
            true,
        );
        let stream_fut =
            self.request_opt::<FnStreamList>(Method::GET, &stream_path, &[], None, None, true);
        let (play_res, stream_res) = tokio::join!(play_fut, stream_fut);
        let play_info = play_res.ok().flatten();
        let streams = stream_res?.unwrap_or_default();
        Ok(build_playback_info(play_info.as_ref(), &streams))
    }

    pub async fn media_projection(
        &self,
        item_id: &str,
        selected_source_id: Option<&str>,
    ) -> Result<Value, FnOsError> {
        let streams = self
            .request_opt::<FnStreamList>(
                Method::GET,
                &format!("/stream/list/{item_id}"),
                &[],
                None,
                None,
                true,
            )
            .await?
            .unwrap_or_default();
        Ok(build_media_projection(
            item_id,
            &streams,
            selected_source_id,
        ))
    }

    pub async fn report_progress(
        &self,
        item_id: &str,
        media_source_id: Option<&str>,
        position_seconds: f64,
    ) -> Result<(), FnOsError> {
        let ts = position_seconds.max(0.0).round() as i64;
        let media_guid = if let Some(id) = media_source_id.filter(|s| !s.is_empty()) {
            id.to_owned()
        } else {
            self.request_opt::<FnPlayInfo>(
                Method::POST,
                "/play/info",
                &[],
                Some(json!({ "item_guid": item_id })),
                None,
                false,
            )
            .await?
            .and_then(|p| p.media_guid)
            .unwrap_or_default()
        };
        let mut body = json!({
            "item_guid": item_id,
            "ts": ts,
        });
        if !media_guid.is_empty() {
            body["media_guid"] = json!(media_guid);
        }
        let _: Option<Value> = self
            .request_opt(Method::POST, "/play/record", &[], Some(body), None, false)
            .await?;
        Ok(())
    }

    pub async fn mark_played(&self, item_id: &str) -> Result<PlayState, FnOsError> {
        let _: Option<Value> = self
            .request_opt(
                Method::POST,
                "/item/watched",
                &[],
                Some(json!({ "item_guid": item_id })),
                None,
                false,
            )
            .await?;
        Ok(played_state(true))
    }

    pub async fn mark_unplayed(&self, item_id: &str) -> Result<PlayState, FnOsError> {
        let _: Option<Value> = self
            .request_opt(
                Method::DELETE,
                "/item/watched",
                &[],
                Some(json!({ "item_guid": item_id })),
                None,
                false,
            )
            .await?;
        Ok(played_state(false))
    }
}

fn is_auth_failure(code: i64, msg: &str) -> bool {
    let lower = msg.to_ascii_lowercase();
    code == 401
        || code == 403
        || lower.contains("auth fail")
        || lower.contains("unauthorized")
        || lower.contains("invalid token")
        || lower.contains("token expired")
        || lower.contains("not login")
}

fn classify_envelope<R>(env: Envelope<R>) -> Result<R, FnOsError> {
    if env.code != 0 {
        let message = env.msg.unwrap_or_else(|| "unknown fnOS error".into());
        if is_auth_failure(env.code, &message) {
            return Err(FnOsError::Unauthorized);
        }
        return Err(FnOsError::Api {
            code: env.code,
            message,
        });
    }
    env.data
        .ok_or_else(|| FnOsError::Server("fnOS response returned empty data".into()))
}

fn classify_envelope_opt<R>(env: Envelope<R>) -> Result<Option<R>, FnOsError> {
    if env.code != 0 {
        let message = env.msg.unwrap_or_else(|| "unknown fnOS error".into());
        if is_auth_failure(env.code, &message) {
            return Err(FnOsError::Unauthorized);
        }
        return Err(FnOsError::Api {
            code: env.code,
            message,
        });
    }
    Ok(env.data)
}

fn map_query_kinds(kinds: Option<&[String]>) -> Vec<&'static str> {
    let Some(kinds) = kinds else {
        return vec!["Movie", "TV", "Video"];
    };
    let mut mapped = Vec::new();
    let mut push_unique = |val: &'static str| {
        if !mapped.contains(&val) {
            mapped.push(val);
        }
    };
    for kind in kinds {
        match kind.to_ascii_lowercase().as_str() {
            "movie" => {
                push_unique("Movie");
                push_unique("Video");
            }
            "series" | "tv" => push_unique("TV"),
            "episode" => push_unique("Episode"),
            "season" => push_unique("Season"),
            _ => {}
        }
    }
    if mapped.is_empty() {
        vec!["Movie", "TV", "Video"]
    } else {
        mapped
    }
}

fn map_query_sort(sort: Option<&ocp_jellyfin::ItemsSort>) -> (&'static str, &'static str) {
    let Some(sort) = sort else {
        return ("create_time", "DESC");
    };
    let col = match sort.field {
        SortField::Name => "title",
        SortField::DateAdded => "create_time",
        SortField::Year => "air_date",
        SortField::Rating => "vote_average",
        SortField::Runtime => "runtime",
        SortField::Random => "create_time",
    };
    let order = if sort.ascending { "ASC" } else { "DESC" };
    (col, order)
}

fn matches_watch_state(item: &FnItem, state: Option<WatchState>) -> bool {
    let played = item.watched == Some(1) || item.is_watched == Some(1);
    match state {
        Some(WatchState::Watched) => played,
        Some(WatchState::Unwatched) => !played,
        _ => true,
    }
}

fn matches_filters(item: &FnItem, query: &ItemsQuery) -> bool {
    if !matches_watch_state(item, query.watch_state) {
        return false;
    }
    if let Some(parent) = query.parent_id.as_deref().filter(|s| !s.is_empty()) {
        if item.ancestor_guid.as_deref() != Some(parent) {
            return false;
        }
    }
    if let Some(kinds) = query.kinds.as_deref() {
        let fn_types = map_query_kinds(Some(kinds));
        let actual = item.item_type.as_deref().unwrap_or("");
        if !fn_types.iter().any(|t| t.eq_ignore_ascii_case(actual)) {
            return false;
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use ocp_jellyfin::ServerKind;

    #[test]
    fn maps_library_and_item_fields_accurately() {
        let mdb: MediaDb = serde_json::from_value(json!({
            "guid": "lib-1",
            "title": "电影",
            "category": "Movie",
            "poster": "",
            "posters": ["/3b/01/local_a.jpg"]
        }))
        .unwrap();
        let mapped_lib = map_library(mdb);
        assert_eq!(mapped_lib.id.as_deref(), Some("lib-1"));
        assert_eq!(mapped_lib.name.as_deref(), Some("电影"));
        assert_eq!(mapped_lib.collection_type.as_deref(), Some("movies"));
        // Do not borrow item posters as a single library cover so the native 2x2 collage activates.
        assert!(mapped_lib.image_tags.is_null());

        let custom_lib: MediaDb = serde_json::from_value(json!({
            "guid": "lib-2",
            "title": "动漫",
            "category": "TV",
            "poster": "/custom/lib.jpg",
            "posters": ["/3b/01/local_a.jpg"]
        }))
        .unwrap();
        assert_eq!(
            map_library(custom_lib).image_tags["Primary"],
            "/custom/lib.jpg"
        );

        let raw_item: FnItem = serde_json::from_value(json!({
            "guid": "m-1",
            "title": "花漾少女杀人事件",
            "original_title": "Original",
            "type": "Movie",
            "imdb_id": "tt33368478",
            "trim_id": "tm1464818",
            "posters": "/3b/01/poster.jpg",
            "backdrops": "/4d/19/backdrop.jpg",
            "logos": "/b1/17/logo.png",
            "poster_width": 2000,
            "poster_height": 3000,
            "vote_average": "6.5",
            "genres": [13, 7],
            "release_date": "2025-07-12",
            "duration": 6515,
            "ts": 120,
            "watched": 0
        }))
        .unwrap();
        let genres = HashMap::from([(13, "Mystery".into()), (7, "Drama".into())]);
        let item = map_item(&raw_item, MapItemContext::empty(&genres));
        let serialized = serde_json::to_value(&item).unwrap();
        assert_eq!(serialized["id"], "m-1");
        assert_eq!(serialized["kind"], "movie");
        assert_eq!(serialized["year"], 2025);
        assert_eq!(serialized["tmdbID"], "1464818");
        assert_eq!(serialized["primaryImageTag"], "/3b/01/poster.jpg");
        assert_eq!(serialized["backdropImageTag"], "/4d/19/backdrop.jpg");
        assert_eq!(serialized["logoImageTag"], "/b1/17/logo.png");
        assert_eq!(serialized["genres"], json!(["Mystery", "Drama"]));
        assert_eq!(serialized["runtimeSeconds"], 6515.0);
        assert_eq!(serialized["playState"]["positionSeconds"], 120.0);
        assert_eq!(serialized["playState"]["played"], false);

        assert_eq!(dto::unix_to_iso8601(69), None);
        assert!(dto::unix_to_iso8601(1_730_000_000).is_some());
        assert!(dto::unix_to_iso8601(1_730_000_000_000).is_some());

        let actor = map_person(dto::FnPerson {
            person_guid: Some("p-1".into()),
            name: Some("声优A".into()),
            role: Some("主角".into()),
            job: Some("演员".into()),
            profile_path: None,
        })
        .unwrap();
        assert_eq!(actor.kind, "Actor");
    }

    #[test]
    fn maps_playback_info_and_file_projection() {
        let streams: FnStreamList = serde_json::from_value(json!({
            "files": [{
                "guid": "media-1",
                "path": "/vol02/movie/test.mkv",
                "file_name": "test.mkv",
                "size": 14446682733_i64,
                "can_play": 1
            }],
            "video_streams": [{
                "media_guid": "media-1",
                "guid": "v-1",
                "codec_name": "hevc",
                "profile": "Main 10",
                "index": 0,
                "width": 3840,
                "height": 1608,
                "duration": 6515,
                "bps": 17287754,
                "bit_depth": 10,
                "color_range_type": "DolbyVision",
                "avg_frame_rate": "24 fps",
                "progressive": 1,
                "wrapper": "MKV"
            }],
            "audio_streams": [{
                "media_guid": "media-1",
                "guid": "a-1",
                "title": "普通话",
                "codec_name": "eac3",
                "language": "chi",
                "channels": 6,
                "sample_rate": "48000",
                "index": 1,
                "is_default": 1
            }],
            "subtitle_streams": [
                {
                    "media_guid": "media-1",
                    "guid": "sub-int",
                    "title": "Embedded ASS",
                    "codec_name": "ass",
                    "language": "chi",
                    "index": 2,
                    "is_external": 0,
                    "is_default": 1
                },
                {
                    "media_guid": "media-1",
                    "guid": "sub-ext",
                    "title": "External SRT",
                    "codec_name": "srt",
                    "language": "chi",
                    "index": 3,
                    "is_external": 1,
                    "is_default": 0
                }
            ]
        }))
        .unwrap();

        let pb = build_playback_info(None, &streams);
        assert_eq!(pb.media_sources.len(), 1);
        assert_eq!(pb.media_sources[0].id.as_deref(), Some("media-1"));
        assert_eq!(pb.media_sources[0].container.as_deref(), Some("mkv"));
        assert_eq!(
            pb.media_sources[0].video_range_type.as_deref(),
            Some("DOVI")
        );

        let proj = build_media_projection("item-1", &streams, None);
        assert_eq!(proj["fileInfo"]["container"], "mkv");
        assert_eq!(proj["fileInfo"]["video"]["width"], 3840);
        assert_eq!(proj["fileInfo"]["video"]["videoRangeType"], "DOVI");
        assert_eq!(proj["fileInfo"]["video"]["frameRate"], 24.0);
        assert_eq!(proj["fileInfo"]["audioTracks"][0]["sampleRate"], 48000);
        assert_eq!(proj["subtitles"].as_array().unwrap().len(), 1);
        assert_eq!(proj["subtitles"][0]["codec"], "srt");
        assert_eq!(
            proj["subtitles"][0]["remotePath"],
            "/v/api/v1/subtitle/dl/sub-ext"
        );
    }

    #[test]
    fn extracts_raw_token_ignoring_mediabrowser_scheme() {
        let p1 = ServerProfile {
            id: "s:u".into(),
            kind: ServerKind::FnOs,
            base_url: "http://nas:5666".into(),
            user_id: Some("u".into()),
            token: Some("abc123".into()),
            authorization_header: Some("MediaBrowser Token=\"wrong\"".into()),
            user_agent: None,
        };
        assert_eq!(extract_raw_token(&p1), Some("abc123"));

        let p2 = ServerProfile {
            token: None,
            authorization_header: Some("rawtoken456".into()),
            ..p1.clone()
        };
        assert_eq!(extract_raw_token(&p2), Some("rawtoken456"));

        let p3 = ServerProfile {
            token: None,
            authorization_header: Some("MediaBrowser Client=\"OcPlayer\"".into()),
            ..p1
        };
        assert_eq!(extract_raw_token(&p3), None);
    }
}
