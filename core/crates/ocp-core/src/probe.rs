//! A probe connection pool whose executor has the same lifetime as its Core.

use std::time::{Duration, Instant};

use reqwest::{header, Client, Method, Url};
use serde_json::{json, Value};

use crate::CommandError;

async fn read_bounded(mut response: reqwest::Response) -> Option<Vec<u8>> {
    if !response.status().is_success() {
        return None;
    }
    let mut bytes = Vec::new();
    loop {
        match response.chunk().await {
            Ok(Some(chunk)) if bytes.len() + chunk.len() <= 64 * 1024 => {
                bytes.extend_from_slice(&chunk)
            }
            Ok(None) => return Some(bytes),
            _ => return None,
        }
    }
}

async fn probe_jellyfin(
    client: &Client,
    raw_url: &str,
    base: &Url,
    timeout: Duration,
    authorization: Option<&str>,
    user_agent: Option<&str>,
    expected: Option<&str>,
) -> Option<Value> {
    let mut target = base.clone();
    let path = format!("{}/System/Info/Public", target.path().trim_end_matches('/'));
    target.set_path(&path);
    target.set_fragment(None);
    let start = Instant::now();
    let mut request = client
        .get(target)
        .header(header::ACCEPT, "application/json")
        .header(header::ACCEPT_ENCODING, "gzip, deflate, br")
        .timeout(timeout);
    if let Some(authorization) = authorization {
        request = request.header(header::AUTHORIZATION, authorization);
    }
    if let Some(user_agent) = user_agent {
        request = request.header(header::USER_AGENT, user_agent);
    }
    let response = ocp_http::decoded_response(request.send().await.ok()?);
    let bytes = read_bounded(response).await?;
    let info = serde_json::from_slice::<ocp_jellyfin::ServerInfo>(&bytes).ok()?;
    if ![
        &info.id,
        &info.server_name,
        &info.product_name,
        &info.version,
    ]
    .iter()
    .any(|value| value.as_ref().is_some_and(|value| !value.is_empty()))
    {
        return None;
    }
    if expected
        .zip(info.id.as_deref())
        .is_some_and(|(expected, actual)| !actual.is_empty() && expected != actual)
    {
        return None;
    }
    Some(json!({
        "url": raw_url,
        "latency": start.elapsed().as_secs_f64(),
        "serverID": info.id,
        "serverName": info.server_name,
        "productName": info.product_name,
        "version": info.version,
    }))
}

async fn probe_fnos(
    client: &Client,
    raw_url: &str,
    timeout: Duration,
    user_agent: Option<&str>,
    expected: Option<&str>,
) -> Option<Value> {
    let target = ocp_fnos::authx::api_v1_url(raw_url, "/sys/config", &[]).ok()?;
    let authx = ocp_fnos::authx::sign_request(&Method::GET, &target, None);
    let start = Instant::now();
    let mut request = client
        .get(target)
        .header(header::ACCEPT, "application/json")
        .header(header::ACCEPT_ENCODING, "gzip, deflate, br")
        .header("authx", authx)
        .timeout(timeout);
    if let Some(user_agent) = user_agent {
        request = request.header(header::USER_AGENT, user_agent);
    }
    let response = ocp_http::decoded_response(request.send().await.ok()?);
    let bytes = read_bounded(response).await?;
    let env =
        serde_json::from_slice::<ocp_fnos::dto::Envelope<ocp_fnos::dto::SysConfig>>(&bytes).ok()?;
    if env.code != 0 {
        return None;
    }
    let config = env.data?;
    let info = ocp_fnos::dto::server_info(config, None);
    if info.id.is_none() && info.server_name.is_none() {
        return None;
    }
    if expected
        .zip(info.id.as_deref())
        .is_some_and(|(expected, actual)| !actual.is_empty() && expected != actual)
    {
        return None;
    }
    Some(json!({
        "url": raw_url,
        "latency": start.elapsed().as_secs_f64(),
        "serverID": info.id,
        "serverName": info.server_name,
        "productName": info.product_name,
        "version": info.version,
    }))
}

pub(crate) async fn run(client: Client, arguments: Value) -> Result<Value, CommandError> {
    let raw_url = arguments
        .get("url")
        .and_then(Value::as_str)
        .ok_or_else(|| CommandError::invalid("url is required"))?;
    let target = Url::parse(raw_url).map_err(|_| CommandError::invalid("invalid probe URL"))?;
    if !matches!(target.scheme(), "http" | "https") || target.host_str().is_none() {
        return Err(CommandError::invalid(
            "probe URL must use HTTP(S) with a host",
        ));
    }
    let timeout = match arguments.get("timeout") {
        Some(value) => value
            .as_f64()
            .filter(|value| value.is_finite() && *value > 0.0)
            .and_then(|value| Duration::try_from_secs_f64(value).ok())
            .ok_or_else(|| CommandError::invalid("timeout must be a finite positive number"))?,
        None => Duration::from_secs(2),
    };
    let optional_string = |key: &str| -> Result<Option<String>, CommandError> {
        match arguments.get(key) {
            None | Some(Value::Null) => Ok(None),
            Some(Value::String(value)) => Ok(Some(value.clone())),
            _ => Err(CommandError::invalid(format!(
                "{key} must be a string or null"
            ))),
        }
    };
    let authorization = optional_string("authorizationHeader")?;
    let user_agent = optional_string("userAgent")?;
    let expected = optional_string("expectedServerID")?;
    let prefer_fnos = target.path().trim_end_matches('/').ends_with("/v");

    if prefer_fnos {
        if let Some(hit) = probe_fnos(
            &client,
            raw_url,
            timeout,
            user_agent.as_deref(),
            expected.as_deref(),
        )
        .await
        {
            return Ok(hit);
        }
    }

    if let Some(hit) = probe_jellyfin(
        &client,
        raw_url,
        &target,
        timeout,
        authorization.as_deref(),
        user_agent.as_deref(),
        expected.as_deref(),
    )
    .await
    {
        return Ok(hit);
    }

    if !prefer_fnos {
        if let Some(hit) = probe_fnos(
            &client,
            raw_url,
            timeout,
            user_agent.as_deref(),
            expected.as_deref(),
        )
        .await
        {
            return Ok(hit);
        }
    }

    Ok(Value::Null)
}
