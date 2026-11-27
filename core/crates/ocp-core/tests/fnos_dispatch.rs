use ocp_core::Core;
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

fn call_ok(core: &Core, method: &str, args: Value) -> Value {
    let raw = core.call(method, &args.to_string()).unwrap();
    let parsed: Value = serde_json::from_str(&raw).unwrap();
    assert_eq!(
        parsed["ok"],
        json!(true),
        "expected {method} ok, got: {parsed}"
    );
    parsed["data"].clone()
}

fn call_raw(core: &Core, method: &str, args: Value) -> Value {
    let raw = core.call(method, &args.to_string()).unwrap();
    serde_json::from_str(&raw).unwrap()
}

fn spawn_mock_fnos_thread() -> String {
    let std_listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    std_listener.set_nonblocking(true).unwrap();
    let addr = std_listener.local_addr().unwrap();
    std::thread::spawn(move || {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async move {
            let listener = TcpListener::from_std(std_listener).unwrap();
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    break;
                };
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 16384];
                    let Ok(n) = stream.read(&mut buf).await else {
                        return;
                    };
                    if n == 0 {
                        return;
                    }
                    let raw = String::from_utf8_lossy(&buf[..n]);
                    let req_line = raw.lines().next().unwrap_or("");
                    let mut parts = req_line.split_whitespace();
                    let method = parts.next().unwrap_or("GET");
                    let target = parts.next().unwrap_or("/");
                    let path = target.split('?').next().unwrap_or("/");

                    if path == "/System/Info/Public" {
                        let body = "<!doctype html><html>not jellyfin</html>";
                        let resp = format!(
                            "HTTP/1.1 404 Not Found\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                            body.len(),
                            body
                        );
                        let _ = stream.write_all(resp.as_bytes()).await;
                        return;
                    }

                    let body: Value = match (method, path) {
                        ("GET", "/v/api/v1/sys/config") => json!({
                            "code": 0, "msg": "",
                            "data": { "server_name": "CoreFnOS", "server_guid": "80fc304b672c4bb199c87ae3f7bcc52e" }
                        }),
                        ("GET", "/v/api/v1/sys/version") => json!({
                            "code": 0, "msg": "",
                            "data": { "version": "0.9.8", "mediasrvVersion": "0.8.45" }
                        }),
                        ("POST", "/v/api/v1/login") => json!({
                            "code": 0, "msg": "",
                            "data": { "token": "coretok0000000000000000000000001" }
                        }),
                        ("GET", "/v/api/v1/user/info") => json!({
                            "code": 0, "msg": "",
                            "data": { "guid": "u-1", "username": "alice", "is_admin": 1 }
                        }),
                        ("GET", "/v/api/v1/mediadb/list") => json!({
                            "code": 0, "msg": "",
                            "data": [{ "guid": "mdb-1", "title": "电影", "category": "Movie", "posters": ["/p/lib.jpg"] }]
                        }),
                        ("GET", "/v/api/v1/play/list") => json!({ "code": 0, "msg": "", "data": [] }),
                        ("POST", "/v/api/v1/item/list") => json!({
                            "code": 0, "msg": "",
                            "data": { "total": 1, "list": [{ "guid": "m-1", "title": "片一", "type": "Movie", "poster": "/p/m1.jpg", "duration": 6000 }] }
                        }),
                        ("GET", "/v/api/v1/item/m-1") => json!({
                            "code": 0, "msg": "",
                            "data": { "guid": "m-1", "title": "片一", "type": "Movie", "posters": "/p/m1.jpg", "backdrops": "/p/bg1.jpg", "ancestor_guid": "mdb-1" }
                        }),
                        ("POST", "/v/api/v1/person/list/m-1") => json!({ "code": 0, "msg": "", "data": { "list": [] } }),
                        ("GET", "/v/api/v1/tag/genres") => json!({ "code": 0, "msg": "", "data": [] }),
                        ("POST", "/v/api/v1/play/info") => json!({
                            "code": 0, "msg": "",
                            "data": { "guid": "m-1", "media_guid": "mg-1", "ts": 0 }
                        }),
                        ("GET", "/v/api/v1/stream/list/m-1") => json!({
                            "code": 0, "msg": "",
                            "data": {
                                "files": [{ "guid": "mg-1", "file_name": "m1.mkv", "path": "/v/m1.mkv", "size": 2048, "can_play": 1 }],
                                "video_streams": [{ "media_guid": "mg-1", "codec_name": "hevc", "width": 1920, "height": 1080, "duration": 6000, "wrapper": "MKV" }],
                                "audio_streams": [],
                                "subtitle_streams": []
                            }
                        }),
                        ("POST", "/v/api/v1/play/record")
                        | ("POST", "/v/api/v1/item/watched")
                        | ("DELETE", "/v/api/v1/item/watched") => json!({ "code": 0, "msg": "", "data": true }),
                        _ => json!({ "code": -1, "msg": format!("unexpected {method} {target}"), "data": null }),
                    };
                    let payload = body.to_string();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        payload.len(),
                        payload
                    );
                    let _ = stream.write_all(resp.as_bytes()).await;
                });
            }
        });
    });
    format!("http://{addr}")
}

#[test]
fn core_auto_detects_and_dispatches_fnos_commands() {
    let base_url = spawn_mock_fnos_thread();
    let core = Core::new("{}").unwrap();

    // 1. Probe starting from default `jellyfin` kind auto-detects fnOS!
    let probed = call_ok(
        &core,
        "server.probe",
        json!({
            "profile": { "id": "login", "kind": "jellyfin", "baseURL": base_url }
        }),
    );
    assert_eq!(probed["productName"], "fnOS TrimMedia");
    assert_eq!(probed["serverName"], "CoreFnOS");
    assert_eq!(probed["id"], "80fc304b672c4bb199c87ae3f7bcc52e");

    // 2. Endpoint latency probe also detects fnOS!
    let ep_probe = call_ok(
        &core,
        "endpoint.probe",
        json!({ "url": format!("{base_url}/v"), "expectedServerID": "80fc304b672c4bb199c87ae3f7bcc52e" }),
    );
    assert_eq!(ep_probe["productName"], "fnOS TrimMedia");
    assert_eq!(ep_probe["serverID"], "80fc304b672c4bb199c87ae3f7bcc52e");

    // 3. Login + QuickConnect disabled
    let login = call_ok(
        &core,
        "server.login",
        json!({
            "profile": { "id": "login", "kind": "fnos", "baseURL": base_url },
            "username": "alice",
            "password": "pw"
        }),
    );
    let token = login["token"].as_str().unwrap().to_owned();
    assert_eq!(token, "coretok0000000000000000000000001");

    let profile = json!({
        "id": "80fc304b672c4bb199c87ae3f7bcc52e:u-1",
        "kind": "fnos",
        "baseURL": format!("{base_url}/v"),
        "userID": "u-1",
        "token": token,
        "authorizationHeader": token,
    });

    let qc = call_raw(
        &core,
        "server.quickConnect.initiate",
        json!({ "profile": profile }),
    );
    assert_eq!(qc["ok"], json!(false));
    assert_eq!(qc["code"], json!(2401));

    // 4. URLs
    let img = call_ok(
        &core,
        "server.imageURL",
        json!({ "profile": profile, "itemId": "m-1", "imageType": "Primary", "tag": "/p/m1.jpg", "maxWidth": 400 }),
    );
    assert_eq!(
        img["url"],
        format!("{base_url}/v/api/v1/sys/img/p/m1.jpg?w=400")
    );

    let stream = call_ok(
        &core,
        "server.streamURL",
        json!({ "profile": profile, "itemId": "m-1", "mediaSourceId": "mg-1" }),
    );
    assert_eq!(
        stream["url"],
        format!("{base_url}/v/api/v1/media/range/mg-1")
    );

    // 5. Home, detail, playback, fileInfo, segments, chapters, reporting
    let home = call_ok(&core, "browse.home", json!({ "profile": profile }));
    assert_eq!(home["libraries"].as_array().unwrap().len(), 1);
    assert!(home["libraries"][0]["primaryImageTag"].is_null());
    assert_eq!(home["latest"].as_array().unwrap().len(), 1);
    assert_eq!(home["latest"][0]["backdropImageTag"], "/p/bg1.jpg");
    assert_eq!(home["random"][0]["backdropImageTag"], "/p/bg1.jpg");

    let pb = call_ok(
        &core,
        "playback.info",
        json!({ "profile": profile, "itemId": "m-1" }),
    );
    assert_eq!(pb["mediaSources"][0]["id"], "mg-1");

    let fi = call_ok(
        &core,
        "media.fileInfo",
        json!({ "profile": profile, "itemId": "m-1" }),
    );
    assert_eq!(fi["fileInfo"]["container"], "mkv");

    let segs = call_ok(
        &core,
        "media.segments",
        json!({ "profile": profile, "itemId": "m-1" }),
    );
    assert_eq!(segs["items"], json!([]));

    let chaps = call_ok(
        &core,
        "browse.chapters",
        json!({ "profile": profile, "itemId": "m-1" }),
    );
    assert_eq!(chaps["chapters"], json!([]));

    let rep = call_ok(
        &core,
        "report.progress",
        json!({ "profile": profile, "itemId": "m-1", "mediaSourceId": "mg-1", "positionSeconds": 60.0 }),
    );
    assert_eq!(rep["reported"], json!(true));
}

#[test]
#[ignore = "live fnOS core dispatch test; set FNOS_TEST_URL, FNOS_TEST_USER, FNOS_TEST_PASS"]
fn live_core_fnos_end_to_end() {
    let base_url = std::env::var("FNOS_TEST_URL").expect("FNOS_TEST_URL required");
    let username = std::env::var("FNOS_TEST_USER").expect("FNOS_TEST_USER required");
    let password = std::env::var("FNOS_TEST_PASS").expect("FNOS_TEST_PASS required");

    let core = Core::new("{}").unwrap();
    let probed = call_ok(
        &core,
        "server.probe",
        json!({ "profile": { "id": "probe", "kind": "jellyfin", "baseURL": base_url } }),
    );
    assert_eq!(probed["productName"], "fnOS TrimMedia");
    let server_id = probed["id"].as_str().unwrap().to_owned();

    let login = call_ok(
        &core,
        "server.login",
        json!({
            "profile": { "id": "login", "kind": "fnos", "baseURL": base_url },
            "username": username,
            "password": password
        }),
    );
    let token = login["token"].as_str().unwrap().to_owned();
    let user_id = login["userId"].as_str().unwrap().to_owned();

    let profile = json!({
        "id": format!("{server_id}:{user_id}"),
        "kind": "fnos",
        "baseURL": base_url,
        "userID": user_id,
        "token": token,
        "authorizationHeader": token,
    });

    let home = call_ok(&core, "browse.home", json!({ "profile": profile }));
    let libs = home["libraries"].as_array().unwrap();
    assert!(!libs.is_empty());
    assert!(libs.iter().all(|l| l["primaryImageTag"].is_null()));

    let latest = home["latest"].as_array().unwrap();
    assert!(!latest.is_empty());
    assert!(
        latest.iter().any(|it| !it["backdropImageTag"].is_null()
            && it["genres"].as_array().is_some_and(|g| !g.is_empty())),
        "expected home.latest to have hydrated backdropImageTag and genres"
    );

    let random = call_ok(
        &core,
        "browse.random",
        json!({ "profile": profile, "limit": 8 }),
    );
    let random_arr = random.as_array().unwrap();
    assert!(!random_arr.is_empty());
    assert!(random_arr
        .iter()
        .any(|it| !it["backdropImageTag"].is_null()));

    let resume = home["resume"].as_array().unwrap();
    let next_up = home["nextUp"].as_array().unwrap();
    for ep in resume.iter().filter(|it| it["kind"] == "episode") {
        let series_id = ep["seriesID"]
            .as_str()
            .expect("resume episode must resolve seriesID");
        assert!(!ep["parentBackdropImageTag"].is_null());
        let series_detail = call_ok(
            &core,
            "browse.detail",
            json!({ "profile": profile, "itemId": series_id }),
        );
        assert_eq!(series_detail["kind"], "series");
    }
    assert!(
        next_up
            .iter()
            .all(|n| !resume.iter().any(|r| r["id"] == n["id"])),
        "nextUp must not duplicate resume items"
    );

    let movie_lib = libs
        .iter()
        .find(|l| l["collectionType"] == "movies")
        .unwrap();
    let tv_lib = libs
        .iter()
        .find(|l| l["collectionType"] == "tvshows")
        .unwrap();

    let movies = call_ok(
        &core,
        "browse.library",
        json!({ "profile": profile, "parentId": movie_lib["id"], "startIndex": 0, "limit": 5 }),
    );
    let first_movie_id = movies["items"][0]["id"].as_str().unwrap().to_owned();
    let first_movie_tag = movies["items"][0]["primaryImageTag"]
        .as_str()
        .unwrap()
        .to_owned();

    let detail = call_ok(
        &core,
        "browse.detail",
        json!({ "profile": profile, "itemId": first_movie_id }),
    );
    assert_eq!(detail["id"], first_movie_id);

    let pb = call_ok(
        &core,
        "playback.info",
        json!({ "profile": profile, "itemId": first_movie_id }),
    );
    let source_id = pb["mediaSources"][0]["id"].as_str().unwrap().to_owned();

    let stream = call_ok(
        &core,
        "server.streamURL",
        json!({ "profile": profile, "itemId": first_movie_id, "mediaSourceId": source_id }),
    );
    assert!(stream["url"]
        .as_str()
        .unwrap()
        .contains("/v/api/v1/media/range/"));

    let img = call_ok(
        &core,
        "server.imageURL",
        json!({ "profile": profile, "itemId": first_movie_id, "imageType": "Primary", "tag": first_movie_tag, "maxWidth": 400 }),
    );
    assert!(img["url"].as_str().unwrap().contains("/v/api/v1/sys/img/"));

    let fi = call_ok(
        &core,
        "media.fileInfo",
        json!({ "profile": profile, "itemId": first_movie_id }),
    );
    assert!(fi["fileInfo"].is_object());

    let shows = call_ok(
        &core,
        "browse.library",
        json!({ "profile": profile, "parentId": tv_lib["id"], "startIndex": 0, "limit": 5 }),
    );
    let tv_id = shows["items"][0]["id"].as_str().unwrap().to_owned();
    let seasons = call_ok(
        &core,
        "browse.seasons",
        json!({ "profile": profile, "seriesId": tv_id }),
    );
    let season_id = seasons[0]["id"].as_str().unwrap().to_owned();
    let eps = call_ok(
        &core,
        "browse.episodes",
        json!({ "profile": profile, "seriesId": tv_id, "seasonId": season_id }),
    );
    assert!(!eps.as_array().unwrap().is_empty());

    let searched = call_ok(
        &core,
        "browse.library",
        json!({ "profile": profile, "searchTerm": "摇曳", "startIndex": 0, "limit": 10 }),
    );
    assert!(!searched["items"].as_array().unwrap().is_empty());

    let ep_probe = call_ok(
        &core,
        "endpoint.probe",
        json!({ "url": base_url, "expectedServerID": server_id }),
    );
    assert_eq!(ep_probe["productName"], "fnOS TrimMedia");
}
