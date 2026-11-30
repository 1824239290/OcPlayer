//! fnOS TrimMedia (`authx`) request signing and URL builders.

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use md5::{Digest, Md5};
use reqwest::{Method, Url};

use crate::FnOsError;

const AUTHX_SALT: &str = "NDzZTVxnRKP8Z0jXg1VAMonaG8akvh";
const WEB_API_KEY: &str = "16CCEB3D-AB42-077D-36A1-F355324E4237";

static NONCE_COUNTER: AtomicU64 = AtomicU64::new(1);

fn md5_hex(input: &str) -> String {
    let mut hasher = Md5::new();
    hasher.update(input.as_bytes());
    let digest = hasher.finalize();
    let mut out = String::with_capacity(32);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{byte:02x}");
    }
    out
}

/// Normalize a user-supplied fnOS server address to its `/v` web-app root.
///
/// Examples:
/// - `http://10.0.0.2:5666` -> `http://10.0.0.2:5666/v`
/// - `http://10.0.0.2:5666/v/` -> `http://10.0.0.2:5666/v`
/// - `https://nas.example.com/proxy` -> `https://nas.example.com/proxy/v`
/// - `https://nas.example.com/proxy/v/api/v1` -> `https://nas.example.com/proxy/v`
pub fn validate_path_segment(segment: &str) -> Result<&str, FnOsError> {
    let trimmed = segment.trim();
    if trimmed.is_empty()
        || matches!(trimmed, "." | "..")
        || trimmed.contains(['/', '\\', '?', '#', '%', '\0', '\r', '\n'])
    {
        return Err(FnOsError::InvalidProfile("invalid path segment".into()));
    }
    Ok(trimmed)
}

pub fn normalize_api_base(raw: &str) -> Result<Url, FnOsError> {
    let mut url = Url::parse(raw).map_err(|e| FnOsError::InvalidProfile(e.to_string()))?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err(FnOsError::InvalidProfile(
            "scheme must be http or https with a host and no userinfo".into(),
        ));
    }
    url.set_query(None);
    url.set_fragment(None);
    let mut path = url.path().trim_end_matches('/').to_string();
    for suffix in ["/api/v1", "/api/v2"] {
        if path.ends_with(suffix) {
            path.truncate(path.len() - suffix.len());
            break;
        }
    }
    if !path.ends_with("/v") {
        path.push_str("/v");
    }
    url.set_path(&path);
    Ok(url)
}

/// Build an API v1 endpoint URL (e.g. `api_path = "/sys/config"` -> `.../v/api/v1/sys/config`).
pub fn api_v1_url(
    base_url: &str,
    api_path: &str,
    query: &[(&str, String)],
) -> Result<Url, FnOsError> {
    let mut url = normalize_api_base(base_url)?;
    let trimmed = api_path.trim_start_matches('/');
    if trimmed.contains(['\\', '?', '#', '\0', '\r', '\n'])
        || trimmed.split('/').any(|seg| matches!(seg, "." | ".."))
    {
        return Err(FnOsError::InvalidProfile("invalid API path".into()));
    }
    {
        let mut segments = url
            .path_segments_mut()
            .map_err(|_| FnOsError::InvalidProfile("base URL cannot be a base".into()))?;
        segments.pop_if_empty();
        segments.push("api");
        segments.push("v1");
        for seg in trimmed.split('/').filter(|s| !s.is_empty()) {
            segments.push(seg);
        }
    }
    if !query.is_empty() {
        let mut sorted: Vec<(&str, &str)> = query.iter().map(|(k, v)| (*k, v.as_str())).collect();
        sorted.sort_by(|a, b| a.0.cmp(b.0));
        let mut pairs = url.query_pairs_mut();
        for (k, v) in sorted {
            pairs.append_pair(k, v);
        }
    }
    Ok(url)
}

/// Build a direct image URL under `/v/api/v1/sys/img/{relative_path}`.
///
/// The fnOS server requires `Authorization: <token>` header (no `authx` needed)
/// and supports `?w=<maxWidth>` for server-side image resizing.
pub fn image_url(
    base_url: &str,
    image_path: &str,
    max_width: Option<u32>,
) -> Result<Url, FnOsError> {
    let trimmed = image_path.trim();
    if trimmed.is_empty() {
        return Err(FnOsError::InvalidProfile("image path is required".into()));
    }
    if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
        let parsed = Url::parse(trimmed).map_err(|e| FnOsError::InvalidProfile(e.to_string()))?;
        if !parsed.username().is_empty() || parsed.password().is_some() {
            return Err(FnOsError::InvalidProfile(
                "image URL must not contain userinfo".into(),
            ));
        }
        return Ok(parsed);
    }
    let mut url = normalize_api_base(base_url)?;
    let clean = trimmed.trim_start_matches('/');
    if clean.contains(['\\', '?', '#', '\0', '\r', '\n'])
        || clean.split('/').any(|seg| matches!(seg, "." | ".."))
    {
        return Err(FnOsError::InvalidProfile("invalid image path".into()));
    }
    {
        let mut segments = url
            .path_segments_mut()
            .map_err(|_| FnOsError::InvalidProfile("base URL cannot be a base".into()))?;
        segments.pop_if_empty();
        segments.push("api");
        segments.push("v1");
        segments.push("sys");
        segments.push("img");
        for seg in clean.split('/').filter(|s| !s.is_empty()) {
            segments.push(seg);
        }
    }
    if let Some(width) = max_width.filter(|w| *w > 0) {
        url.query_pairs_mut().append_pair("w", &width.to_string());
    }
    Ok(url)
}

/// Build a direct byte-range stream URL `/v/api/v1/media/range/{media_guid}`.
///
/// Requires `Authorization: <token>` header (no `authx` needed).
pub fn stream_url(base_url: &str, media_guid: &str) -> Result<Url, FnOsError> {
    let trimmed = validate_path_segment(media_guid)?;
    let mut url = normalize_api_base(base_url)?;
    {
        let mut segments = url
            .path_segments_mut()
            .map_err(|_| FnOsError::InvalidProfile("base URL cannot be a base".into()))?;
        segments.pop_if_empty();
        segments.push("api");
        segments.push("v1");
        segments.push("media");
        segments.push("range");
        segments.push(trimmed);
    }
    Ok(url)
}

/// Build an external subtitle download path (`/api/v1/subtitle/dl/{guid}` relative to `/v`).
pub fn subtitle_download_path(subtitle_guid: &str) -> String {
    format!("/v/api/v1/subtitle/dl/{}", subtitle_guid.trim())
}

/// Compute the fnOS `authx` header value for a request.
pub fn sign_request(method: &Method, url: &Url, body_json: Option<&str>) -> String {
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    let seq = NONCE_COUNTER.fetch_add(1, Ordering::Relaxed);
    let nonce =
        100_000 + ((now_ms.wrapping_mul(31).wrapping_add(seq.wrapping_mul(7919))) % 900_000);
    sign_request_deterministic(method, url, body_json, nonce, now_ms)
}

/// Deterministic `authx` computation (also used in unit tests).
pub fn sign_request_deterministic(
    method: &Method,
    url: &Url,
    body_json: Option<&str>,
    nonce: u64,
    timestamp_ms: u64,
) -> String {
    let data_hash = if *method == Method::GET {
        let mut pairs: Vec<(String, String)> = url
            .query_pairs()
            .filter(|(_, v)| v != "undefined" && v != "null")
            .map(|(k, v)| (k.into_owned(), v.into_owned()))
            .collect();
        pairs.sort_by(|a, b| a.0.cmp(&b.0));
        // Matches the live fnOS web client: URLSearchParams sorted by key,
        // `+` replaced with `%20`, then `decodeURIComponent` before MD5.
        let unencoded: String = pairs
            .into_iter()
            .map(|(k, v)| format!("{k}={v}"))
            .collect::<Vec<_>>()
            .join("&");
        md5_hex(&unencoded)
    } else {
        md5_hex(body_json.unwrap_or(""))
    };

    let pathname = url.path();
    let payload =
        format!("{AUTHX_SALT}_{pathname}_{nonce}_{timestamp_ms}_{data_hash}_{WEB_API_KEY}");
    let sign = md5_hex(&payload);
    format!("nonce={nonce}&timestamp={timestamp_ms}&sign={sign}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_various_user_supplied_urls() {
        assert_eq!(
            normalize_api_base("http://192.168.1.10:5666")
                .unwrap()
                .as_str(),
            "http://192.168.1.10:5666/v"
        );
        assert_eq!(
            normalize_api_base("http://192.168.1.10:5666/v/")
                .unwrap()
                .as_str(),
            "http://192.168.1.10:5666/v"
        );
        assert_eq!(
            normalize_api_base("https://nas.example.com/fn/v/api/v1")
                .unwrap()
                .as_str(),
            "https://nas.example.com/fn/v"
        );
        assert_eq!(
            normalize_api_base("https://nas.example.com/fn")
                .unwrap()
                .as_str(),
            "https://nas.example.com/fn/v"
        );
        assert!(normalize_api_base("ftp://example.com").is_err());
    }

    #[test]
    fn deterministic_get_and_post_signatures_match_protocol() {
        let get_url = api_v1_url(
            "http://127.0.0.1:5666",
            "/search/list",
            &[("q", "摇曳".to_string())],
        )
        .unwrap();
        let header =
            sign_request_deterministic(&Method::GET, &get_url, None, 123456, 1700000000000);
        let expected_data_hash = md5_hex("q=摇曳");
        let expected_sign = md5_hex(&format!(
            "{AUTHX_SALT}_/v/api/v1/search/list_123456_1700000000000_{expected_data_hash}_{WEB_API_KEY}"
        ));
        assert_eq!(
            header,
            format!("nonce=123456&timestamp=1700000000000&sign={expected_sign}")
        );

        let post_url = api_v1_url("http://127.0.0.1:5666", "/login", &[]).unwrap();
        let body = r#"{"app_name":"trimemedia-web","password":"pw","username":"u"}"#;
        let post_header =
            sign_request_deterministic(&Method::POST, &post_url, Some(body), 654321, 1700000000001);
        let expected_post_hash = md5_hex(body);
        let expected_post_sign = md5_hex(&format!(
            "{AUTHX_SALT}_/v/api/v1/login_654321_1700000000001_{expected_post_hash}_{WEB_API_KEY}"
        ));
        assert_eq!(
            post_header,
            format!("nonce=654321&timestamp=1700000000001&sign={expected_post_sign}")
        );
    }

    #[test]
    fn builds_image_and_stream_urls() {
        assert_eq!(
            image_url("http://nas:5666", "/3b/01/local_a.jpg", Some(400))
                .unwrap()
                .as_str(),
            "http://nas:5666/v/api/v1/sys/img/3b/01/local_a.jpg?w=400"
        );
        assert_eq!(
            image_url("http://nas:5666/v", "3b/01/local_a.jpg", None)
                .unwrap()
                .as_str(),
            "http://nas:5666/v/api/v1/sys/img/3b/01/local_a.jpg"
        );
        assert_eq!(
            stream_url("http://nas:5666", "abf0183e7cec4eab85719df35c0fbfb3")
                .unwrap()
                .as_str(),
            "http://nas:5666/v/api/v1/media/range/abf0183e7cec4eab85719df35c0fbfb3"
        );
    }
}
