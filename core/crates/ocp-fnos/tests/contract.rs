use std::sync::{Arc, Mutex};

use ocp_fnos::FnOsClient;
use ocp_jellyfin::{ItemsQuery, ItemsSort, ServerKind, ServerProfile, SortField};
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

async fn spawn_mock_fnos() -> (
    String,
    Arc<Mutex<Vec<(String, String, bool, Option<String>)>>>,
) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let log = Arc::new(Mutex::new(
        Vec::<(String, String, bool, Option<String>)>::new(),
    ));
    let log_clone = log.clone();

    tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = listener.accept().await else {
                break;
            };
            let log = log_clone.clone();
            tokio::spawn(async move {
                let mut buf = vec![0u8; 16384];
                let Ok(n) = stream.read(&mut buf).await else {
                    return;
                };
                if n == 0 {
                    return;
                }
                let raw = String::from_utf8_lossy(&buf[..n]);
                let mut lines = raw.lines();
                let req_line = lines.next().unwrap_or("");
                let mut parts = req_line.split_whitespace();
                let method = parts.next().unwrap_or("GET").to_string();
                let target = parts.next().unwrap_or("/").to_string();
                let mut has_authx = false;
                let mut auth_header = None;
                for line in lines {
                    if line.is_empty() {
                        break;
                    }
                    if let Some((k, v)) = line.split_once(':') {
                        let kl = k.trim().to_ascii_lowercase();
                        if kl == "authx" {
                            has_authx = v.contains("nonce=") && v.contains("sign=");
                        } else if kl == "authorization" {
                            auth_header = Some(v.trim().to_string());
                        }
                    }
                }
                log.lock().unwrap().push((
                    method.clone(),
                    target.clone(),
                    has_authx,
                    auth_header.clone(),
                ));

                let path = target.split('?').next().unwrap_or("/");
                let body: Value = match (method.as_str(), path) {
                    ("GET", "/v/api/v1/sys/config") => json!({
                        "code": 0, "msg": "",
                        "data": { "server_name": "MockFnOS", "server_guid": "80fc304b672c4bb199c87ae3f7bcc52e" }
                    }),
                    ("GET", "/v/api/v1/sys/version") => json!({
                        "code": 0, "msg": "",
                        "data": { "version": "0.9.8", "mediasrvVersion": "0.8.45" }
                    }),
                    ("POST", "/v/api/v1/login") => json!({
                        "code": 0, "msg": "",
                        "data": { "token": "mocktoken32chars0000000000000001" }
                    }),
                    ("GET", "/v/api/v1/user/info") => json!({
                        "code": 0, "msg": "",
                        "data": { "guid": "user-guid-1", "username": "tester", "is_admin": 1 }
                    }),
                    ("GET", "/v/api/v1/mediadb/list") => json!({
                        "code": 0, "msg": "",
                        "data": [
                            { "guid": "mdb-movie", "title": "电影", "category": "Movie", "posters": ["/a/b.jpg"] },
                            { "guid": "mdb-tv", "title": "电视剧", "category": "TV", "posters": ["/c/d.jpg"] }
                        ]
                    }),
                    ("GET", "/v/api/v1/play/list") => json!({
                        "code": 0, "msg": "",
                        "data": [
                            {
                                "guid": "ep-1", "title": "第1集", "tv_title": "测试剧集",
                                "parent_guid": "season-1", "parent_title": "",
                                "type": "Episode", "season_number": 1, "episode_number": 1,
                                "duration": 1440, "ts": 69, "watched": 0, "poster": "/ep/1.jpg"
                            },
                            {
                                "guid": "ep-2", "title": "第2集", "tv_title": "测试剧集",
                                "parent_guid": "season-1", "parent_title": "",
                                "type": "Episode", "season_number": 1, "episode_number": 2,
                                "duration": 1440, "ts": 0, "watched": 0, "poster": "/ep/2.jpg"
                            }
                        ]
                    }),
                    ("POST", "/v/api/v1/item/list") => json!({
                        "code": 0, "msg": "",
                        "data": {
                            "total": 1,
                            "list": [{
                                "guid": "movie-1", "title": "测试电影", "type": "Movie",
                                "trim_id": "tm12345", "poster": "/m/1.jpg", "release_date": "2025-05-01",
                                "duration": 7200, "ts": 0, "watched": 0, "vote_average": "8.4"
                            }]
                        }
                    }),
                    ("GET", "/v/api/v1/search/list") => json!({
                        "code": 0, "msg": "",
                        "data": [{
                            "guid": "tv-1", "title": "测试剧集", "type": "TV",
                            "trim_id": "tt99999", "poster": "/t/1.jpg", "release_date": "2024-01-01",
                            "ancestor_guid": "mdb-tv"
                        }]
                    }),
                    ("GET", "/v/api/v1/item/movie-1") => json!({
                        "code": 0, "msg": "",
                        "data": {
                            "guid": "movie-1", "title": "测试电影", "type": "Movie",
                            "posters": "/m/1.jpg", "backdrops": "/m/bg.jpg", "logos": "/m/logo.png",
                            "genres": [1, 7], "release_date": "2025-05-01", "duration": 7200,
                            "ancestor_guid": "mdb-movie"
                        }
                    }),
                    ("GET", "/v/api/v1/item/season-1") => json!({
                        "code": 0, "msg": "",
                        "data": {
                            "guid": "season-1", "title": "第 1 季", "type": "Season",
                            "parent_guid": "tv-1", "tv_title": "测试剧集", "season_number": 1
                        }
                    }),
                    ("GET", "/v/api/v1/item/tv-1") => json!({
                        "code": 0, "msg": "",
                        "data": {
                            "guid": "tv-1", "title": "测试剧集", "type": "TV",
                            "posters": "/t/1.jpg", "backdrops": "/t/bg.jpg", "logos": "/t/logo.png",
                            "genres": [3, 4], "first_air_date": "2024-01-01"
                        }
                    }),
                    ("POST", "/v/api/v1/person/list/movie-1") => json!({
                        "code": 0, "msg": "",
                        "data": { "list": [{ "person_guid": "p-1", "name": "演员A", "role": "主角", "job": "Actor" }] }
                    }),
                    ("GET", "/v/api/v1/tag/genres") => json!({
                        "code": 0, "msg": "",
                        "data": [{ "id": 1, "value": "Action" }, { "id": 7, "value": "Drama" }]
                    }),
                    ("GET", "/v/api/v1/season/list/tv-1") => json!({
                        "code": 0, "msg": "",
                        "data": [{ "guid": "season-1", "title": "第1季", "type": "Season", "season_number": 1, "local_number_of_episodes": 12 }]
                    }),
                    ("GET", "/v/api/v1/episode/list/season-1") => json!({
                        "code": 0, "msg": "",
                        "data": [{ "guid": "ep-1", "title": "第1集", "type": "Episode", "season_number": 1, "episode_number": 1, "parent_guid": "season-1" }]
                    }),
                    ("POST", "/v/api/v1/play/info") => json!({
                        "code": 0, "msg": "",
                        "data": { "guid": "movie-1", "media_guid": "media-guid-1", "ts": 0 }
                    }),
                    ("GET", "/v/api/v1/stream/list/movie-1") => json!({
                        "code": 0, "msg": "",
                        "data": {
                            "files": [{ "guid": "media-guid-1", "file_name": "test.mkv", "path": "/vol1/test.mkv", "size": 1000, "can_play": 1 }],
                            "video_streams": [{ "media_guid": "media-guid-1", "codec_name": "hevc", "width": 3840, "height": 2160, "duration": 7200, "color_range_type": "DolbyVision", "wrapper": "MKV" }],
                            "audio_streams": [{ "media_guid": "media-guid-1", "codec_name": "eac3", "channels": 6, "sample_rate": "48000", "is_default": 1 }],
                            "subtitle_streams": [{ "media_guid": "media-guid-1", "guid": "sub-1", "codec_name": "srt", "language": "chi", "is_external": 1, "index": 2 }]
                        }
                    }),
                    ("POST", "/v/api/v1/play/record")
                    | ("POST", "/v/api/v1/item/watched")
                    | ("DELETE", "/v/api/v1/item/watched") => {
                        json!({ "code": 0, "msg": "", "data": true })
                    }
                    _ => {
                        json!({ "code": -1, "msg": format!("unexpected {method} {target}"), "data": null })
                    }
                };

                let payload = body.to_string();
                let response = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    payload.len(),
                    payload
                );
                let _ = stream.write_all(response.as_bytes()).await;
            });
        }
    });

    (format!("http://{addr}"), log)
}

#[tokio::test]
async fn full_mock_fnos_protocol_contract() {
    let (base_url, log) = spawn_mock_fnos().await;
    let anon = ServerProfile {
        id: "probe".into(),
        kind: ServerKind::FnOs,
        base_url: base_url.clone(),
        user_id: None,
        token: None,
        authorization_header: None,
        user_agent: None,
    };
    let client = FnOsClient::new(anon);
    let info = client.probe().await.unwrap();
    assert_eq!(info.server_name.as_deref(), Some("MockFnOS"));
    assert_eq!(info.product_name.as_deref(), Some("fnOS TrimMedia"));
    assert_eq!(info.version.as_deref(), Some("0.9.8"));

    let login = client.login("tester", "secret").await.unwrap();
    assert_eq!(login.token, "mocktoken32chars0000000000000001");
    assert_eq!(login.user_id, "user-guid-1");

    let authed = FnOsClient::new(ServerProfile {
        id: "srv:user-guid-1".into(),
        kind: ServerKind::FnOs,
        base_url,
        user_id: Some(login.user_id),
        token: Some(login.token.clone()),
        authorization_header: Some(login.token.clone()),
        user_agent: None,
    });

    let libs = authed.libraries().await.unwrap();
    assert_eq!(libs.len(), 2);
    assert_eq!(libs[0].collection_type.as_deref(), Some("movies"));
    assert_eq!(libs[1].collection_type.as_deref(), Some("tvshows"));
    assert!(libs[0].image_tags.is_null());
    assert!(libs[1].image_tags.is_null());

    let latest = authed.latest_items(10).await.unwrap();
    assert_eq!(latest.len(), 1);
    assert_eq!(latest[0].id, "movie-1");
    assert_eq!(latest[0].backdrop_image_tags, json!(["/m/bg.jpg"]));
    assert_eq!(latest[0].genres, vec!["Action", "Drama"]);

    let random = authed.random_items(8).await.unwrap();
    assert_eq!(random.len(), 1);
    assert_eq!(random[0].backdrop_image_tags, json!(["/m/bg.jpg"]));

    let random_page = authed
        .items_page_filtered(&ItemsQuery {
            sort: Some(ItemsSort {
                field: SortField::Random,
                ascending: true,
            }),
            ..Default::default()
        })
        .await
        .unwrap();
    assert_eq!(random_page.items.len(), 1);
    assert_eq!(
        random_page.items[0].backdrop_image_tags,
        json!(["/m/bg.jpg"])
    );

    let resume = authed.resume_items(10).await.unwrap();
    assert_eq!(resume.len(), 1);
    assert_eq!(resume[0].id, "ep-1");
    assert_eq!(resume[0].series_id.as_deref(), Some("tv-1"));
    assert_eq!(resume[0].season_name.as_deref(), Some("第 1 季"));
    assert_eq!(resume[0].parent_backdrop_item_id.as_deref(), Some("tv-1"));
    assert_eq!(resume[0].parent_backdrop_image_tags, json!(["/t/bg.jpg"]));
    assert_eq!(
        resume[0].series_primary_image_tag.as_deref(),
        Some("/t/1.jpg")
    );

    let next_up = authed.next_up(10).await.unwrap();
    assert_eq!(next_up.len(), 1);
    assert_eq!(next_up[0].id, "ep-2");
    assert_eq!(next_up[0].series_id.as_deref(), Some("tv-1"));

    let searched = authed
        .items_page_filtered(&ItemsQuery {
            search_term: Some("测试".into()),
            ..Default::default()
        })
        .await
        .unwrap();
    assert_eq!(searched.items.len(), 1);
    assert_eq!(searched.items[0].id, "tv-1");

    let detail = authed.item("movie-1").await.unwrap();
    assert_eq!(detail.genres, vec!["Action", "Drama"]);
    assert_eq!(detail.cast.len(), 1);
    assert_eq!(detail.cast[0].name, "演员A");

    let seasons = authed.seasons("tv-1").await.unwrap();
    assert_eq!(seasons.len(), 1);
    assert_eq!(seasons[0].series_id.as_deref(), Some("tv-1"));

    let eps = authed
        .episodes("tv-1", Some("season-1"), None, None, None)
        .await
        .unwrap();
    assert_eq!(eps.len(), 1);
    assert_eq!(eps[0].series_id.as_deref(), Some("tv-1"));

    let all_eps = authed
        .episodes("tv-1", None, None, None, None)
        .await
        .unwrap();
    assert_eq!(all_eps.len(), 1);
    assert_eq!(all_eps[0].id, "ep-1");

    let pb = authed.playback_info("movie-1").await.unwrap();
    assert_eq!(pb.media_sources[0].id.as_deref(), Some("media-guid-1"));
    assert_eq!(
        pb.media_sources[0].video_range_type.as_deref(),
        Some("DOVI")
    );

    let proj = authed.media_projection("movie-1", None).await.unwrap();
    assert_eq!(
        proj["subtitles"][0]["remotePath"],
        "/v/api/v1/subtitle/dl/sub-1"
    );

    authed
        .report_progress("movie-1", Some("media-guid-1"), 42.0)
        .await
        .unwrap();
    assert!(authed.mark_played("movie-1").await.unwrap().played);
    assert!(!authed.mark_unplayed("movie-1").await.unwrap().played);

    let recorded = log.lock().unwrap();
    assert!(recorded.iter().all(|(m, p, has_authx, _)| {
        // POST /play/record is unsigned per protocol; all other endpoints are signed.
        if m == "POST" && p == "/v/api/v1/play/record" {
            !*has_authx
        } else {
            *has_authx
        }
    }));
}

#[tokio::test]
#[ignore = "live fnOS integration test; set FNOS_TEST_URL, FNOS_TEST_USER, FNOS_TEST_PASS"]
async fn live_fnos_smoke_test() {
    let base_url = std::env::var("FNOS_TEST_URL").expect("FNOS_TEST_URL required");
    let username = std::env::var("FNOS_TEST_USER").expect("FNOS_TEST_USER required");
    let password = std::env::var("FNOS_TEST_PASS").expect("FNOS_TEST_PASS required");

    let anon = FnOsClient::new(ServerProfile {
        id: "live-probe".into(),
        kind: ServerKind::FnOs,
        base_url: base_url.clone(),
        user_id: None,
        token: None,
        authorization_header: None,
        user_agent: None,
    });
    let info = anon.probe().await.expect("probe should succeed");
    assert_eq!(info.product_name.as_deref(), Some("fnOS TrimMedia"));

    let login = anon
        .login(&username, &password)
        .await
        .expect("login should succeed");
    assert!(!login.token.is_empty());

    let client = FnOsClient::new(ServerProfile {
        id: format!("{}:{}", info.id.unwrap_or_default(), login.user_id),
        kind: ServerKind::FnOs,
        base_url,
        user_id: Some(login.user_id),
        token: Some(login.token.clone()),
        authorization_header: Some(login.token),
        user_agent: None,
    });

    let libs = client.libraries().await.expect("libraries should succeed");
    assert!(!libs.is_empty());
    let latest = client.latest_items(5).await.expect("latest should succeed");
    assert!(!latest.is_empty());
    let detail = client
        .item(&latest[0].id)
        .await
        .expect("detail should succeed");
    assert_eq!(detail.id, latest[0].id);
}
