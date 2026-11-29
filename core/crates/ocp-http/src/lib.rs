//! Shared HTTP transport with bounded retries and stable error classification.

use async_trait::async_trait;
use reqwest::{
    header::{HeaderMap, HeaderValue, RETRY_AFTER},
    Method, StatusCode, Url,
};
use serde::de::DeserializeOwned;
use std::time::Duration;
use thiserror::Error;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorCategory {
    Cancelled,
    Timeout,
    Unauthorized,
    NotFound,
    RateLimited,
    Server,
    Transport,
    Decode,
    InvalidRequest,
}

#[derive(Debug, Error)]
pub enum HttpError {
    #[error("{category:?}: {message}")]
    Request {
        category: ErrorCategory,
        message: String,
        status: Option<u16>,
        retryable: bool,
        retry_after: Option<Duration>,
    },
    #[error("invalid URL: {0}")]
    InvalidUrl(#[from] url::ParseError),
    #[error("JSON decode failed: {0}")]
    Decode(#[from] reqwest::Error),
}

impl HttpError {
    pub fn category(&self) -> Option<ErrorCategory> {
        match self {
            Self::Request { category, .. } => Some(*category),
            Self::InvalidUrl(_) => Some(ErrorCategory::InvalidRequest),
            Self::Decode(error) => Some(if error.is_timeout() {
                ErrorCategory::Timeout
            } else if error.is_connect() || error.is_body() || error.is_request() {
                ErrorCategory::Transport
            } else {
                ErrorCategory::Decode
            }),
        }
    }

    pub fn retryable(&self) -> bool {
        matches!(
            self,
            Self::Request {
                retryable: true,
                ..
            }
        ) || matches!(self, Self::Decode(error) if error.is_timeout() || error.is_connect() || error.is_body() || error.is_request())
    }

    pub fn retry_after(&self) -> Option<Duration> {
        match self {
            Self::Request { retry_after, .. } => *retry_after,
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct RetryPolicy {
    pub max_attempts: usize,
    pub base_delay: Duration,
}

impl Default for RetryPolicy {
    fn default() -> Self {
        Self {
            max_attempts: 3,
            base_delay: Duration::from_millis(250),
        }
    }
}

#[async_trait]
pub trait HttpTransport: Send + Sync {
    async fn send(&self, request: reqwest::Request) -> Result<reqwest::Response, reqwest::Error>;
}

#[async_trait]
impl HttpTransport for reqwest::Client {
    async fn send(
        &self,
        mut request: reqwest::Request,
    ) -> Result<reqwest::Response, reqwest::Error> {
        if !request
            .headers()
            .contains_key(reqwest::header::ACCEPT_ENCODING)
            && !request.headers().contains_key(reqwest::header::RANGE)
        {
            request.headers_mut().insert(
                reqwest::header::ACCEPT_ENCODING,
                HeaderValue::from_static("gzip, deflate, br"),
            );
        }
        self.execute(request).await
    }
}

#[derive(Clone)]
pub struct HttpClient<T = reqwest::Client> {
    transport: T,
    pub retry: RetryPolicy,
    retry_server_errors: bool,
}

pub const MAX_RESPONSE_BYTES: usize = 32 * 1024 * 1024;
const MAX_RETRY_AFTER_SLEEP: Duration = Duration::from_secs(30);

/// Restrict redirects to the initial request's exact origin (scheme, host, port)
/// and at most 5 hops so custom auth headers/cookies are never sent cross-origin
/// or downgraded from HTTPS to HTTP.
pub fn same_origin_redirect_policy() -> reqwest::redirect::Policy {
    reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 5 {
            return attempt.error("too many redirects");
        }
        let Some(first) = attempt.previous().first() else {
            return attempt.stop();
        };
        let next = attempt.url();
        if next.origin() != first.origin()
            || !next.username().is_empty()
            || next.password().is_some()
        {
            return attempt.error("cross-origin redirect is not allowed");
        }
        attempt.follow()
    })
}

/// Reads an HTTP response body (including decompressed streams) with an explicit
/// byte ceiling so decompression bombs cannot exhaust memory.
pub async fn read_bounded_bytes(
    mut response: reqwest::Response,
    max_bytes: usize,
) -> Result<Vec<u8>, HttpError> {
    if let Some(len) = response.content_length() {
        if len > max_bytes as u64 {
            return Err(HttpError::Request {
                category: ErrorCategory::Decode,
                message: format!("response body exceeds {max_bytes} byte limit"),
                status: None,
                retryable: false,
                retry_after: None,
            });
        }
    }
    let mut out = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|error| HttpError::Decode(error.without_url()))?
    {
        if chunk.len() > max_bytes.saturating_sub(out.len()) {
            return Err(HttpError::Request {
                category: ErrorCategory::Decode,
                message: format!("response body exceeds {max_bytes} byte limit"),
                status: None,
                retryable: false,
                retry_after: None,
            });
        }
        out.extend_from_slice(&chunk);
    }
    Ok(out)
}

impl HttpClient<reqwest::Client> {
    pub fn new() -> Self {
        Self {
            transport: reqwest::Client::builder()
                .redirect(same_origin_redirect_policy())
                .connect_timeout(Duration::from_secs(10))
                .timeout(Duration::from_secs(30))
                .build()
                .expect("default HTTP client configuration is valid"),
            retry: RetryPolicy::default(),
            retry_server_errors: true,
        }
    }
}

impl Default for HttpClient<reqwest::Client> {
    fn default() -> Self {
        Self::new()
    }
}

impl<T> HttpClient<T> {
    pub fn with_transport(transport: T) -> Self {
        Self {
            transport,
            retry: RetryPolicy::default(),
            retry_server_errors: true,
        }
    }

    /// Some domains retry rate limits and transport failures, while treating
    /// other HTTP failures as final. This preserves the existing connection pool.
    pub fn retry_rate_limits_only(mut self) -> Self {
        self.retry_server_errors = false;
        self
    }
}

/// Decode response bodies as URLSession does while retaining original headers,
/// status and final URL. The stream remains cancellable and SSE is never buffered.
pub fn decoded_response(response: reqwest::Response) -> reqwest::Response {
    use futures_util::TryStreamExt;
    use reqwest::ResponseBuilderExt;
    use std::io;
    use tokio::io::{AsyncRead, BufReader};
    use tokio_util::io::{ReaderStream, StreamReader};
    let encodings = response
        .headers()
        .get(reqwest::header::CONTENT_ENCODING)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .split(',')
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>();
    if encodings.is_empty()
        || encodings.iter().any(|s| {
            !matches!(
                s.as_str(),
                "gzip" | "x-gzip" | "deflate" | "br" | "identity"
            )
        })
    {
        return response;
    }
    let mut builder = http::Response::builder()
        .status(response.status())
        .version(response.version())
        .url(response.url().clone());
    *builder.headers_mut().expect("valid response builder") = response.headers().clone();
    if encodings.len() > 1 {
        // Foundation rejects stacked Content-Encoding rather than decoding it.
        let failure = futures_util::stream::once(async {
            Err::<Vec<u8>, _>(io::Error::new(
                io::ErrorKind::InvalidData,
                "stacked Content-Encoding is unsupported",
            ))
        });
        return builder
            .body(reqwest::Body::wrap_stream(failure))
            .expect("valid response parts")
            .into();
    }

    let stream = response
        .bytes_stream()
        .map_err(|error| io::Error::other(error.without_url()));
    let mut reader: Box<dyn AsyncRead + Send + Unpin> =
        Box::new(StreamReader::new(Box::pin(stream)));
    for encoding in encodings.iter().rev() {
        reader = match encoding.as_str() {
            "gzip" | "x-gzip" => {
                let mut decoder =
                    async_compression::tokio::bufread::GzipDecoder::new(BufReader::new(reader));
                // URLSession consumes only the first gzip member.
                decoder.multiple_members(false);
                Box::new(decoder)
            }
            "deflate" => Box::new(async_compression::tokio::bufread::ZlibDecoder::new(
                BufReader::new(reader),
            )),
            "br" => Box::new(async_compression::tokio::bufread::BrotliDecoder::new(
                BufReader::new(reader),
            )),
            _ => reader,
        };
    }
    builder
        .body(reqwest::Body::wrap_stream(ReaderStream::new(reader)))
        .expect("valid response parts")
        .into()
}

impl<T: HttpTransport> HttpClient<T> {
    /// A single JSON attempt for a caller-owned polling/retry policy.
    pub async fn json_once<R: DeserializeOwned>(
        &self,
        method: Method,
        url: Url,
        headers: HeaderMap,
        body: Option<serde_json::Value>,
    ) -> Result<R, HttpError> {
        let mut request = reqwest::Request::new(method, url);
        *request.headers_mut() = headers;
        if let Some(body) = body {
            *request.body_mut() = Some(reqwest::Body::from(body.to_string()));
            request.headers_mut().insert(
                reqwest::header::CONTENT_TYPE,
                HeaderValue::from_static("application/json"),
            );
        }
        let mut response = self.exchange_once(request).await?;
        if !response.status().is_success() {
            let error = status_error(response.status(), response.headers());
            // Drain small error bodies so the shared connection stays reusable.
            // Never include authentication response payloads in diagnostics.
            let mut bytes = 0;
            while let Ok(Some(chunk)) = response.chunk().await {
                bytes += chunk.len();
                if bytes > 16 * 1024 {
                    break;
                }
            }
            return Err(error);
        }
        let bytes = read_bounded_bytes(response, MAX_RESPONSE_BYTES).await?;
        serde_json::from_slice(&bytes).map_err(|error| HttpError::Request {
            category: ErrorCategory::Decode,
            message: error.to_string(),
            status: None,
            retryable: false,
            retry_after: None,
        })
    }

    /// Executes exactly once, preserving status and binary response bodies.
    /// Platform authentication/retry loops can reuse the pool without nested retries.
    pub async fn exchange_once(
        &self,
        request: reqwest::Request,
    ) -> Result<reqwest::Response, HttpError> {
        self.transport
            .send(request)
            .await
            .map(decoded_response)
            .map_err(|error| HttpError::Decode(error.without_url()))
    }

    /// Explicitly read-only POST operations such as issuing a login token.
    pub async fn exchange_idempotent(
        &self,
        method: Method,
        url: Url,
        headers: HeaderMap,
        body: Option<(Vec<u8>, &'static str)>,
    ) -> Result<reqwest::Response, HttpError> {
        self.exchange_with_status(method, url, headers, body, false, true)
            .await
    }

    pub async fn json<R: DeserializeOwned>(
        &self,
        method: Method,
        url: Url,
        headers: HeaderMap,
        body: Option<serde_json::Value>,
    ) -> Result<R, HttpError> {
        let bytes = self.bytes(method, url, headers, body).await?;
        serde_json::from_slice(&bytes).map_err(|error| HttpError::Request {
            category: ErrorCategory::Decode,
            message: error.to_string(),
            status: None,
            retryable: false,
            retry_after: None,
        })
    }

    /// For domain operations known to be read-only despite using POST (search).
    pub async fn json_idempotent<R: DeserializeOwned>(
        &self,
        method: Method,
        url: Url,
        headers: HeaderMap,
        body: Option<serde_json::Value>,
    ) -> Result<R, HttpError> {
        let response = self
            .exchange_with_status(
                method,
                url,
                headers,
                body.map(|value| (value.to_string().into_bytes(), "application/json")),
                false,
                true,
            )
            .await?;
        let bytes = read_bounded_bytes(response, MAX_RESPONSE_BYTES).await?;
        serde_json::from_slice(&bytes).map_err(|error| HttpError::Request {
            category: ErrorCategory::Decode,
            message: error.to_string(),
            status: None,
            retryable: false,
            retry_after: None,
        })
    }

    pub async fn bytes(
        &self,
        method: Method,
        url: Url,
        headers: HeaderMap,
        body: Option<serde_json::Value>,
    ) -> Result<Vec<u8>, HttpError> {
        let body = body.map(|value| (value.to_string().into_bytes(), "application/json"));
        self.bytes_with_body(method, url, headers, body).await
    }

    pub async fn form<I, K, V>(
        &self,
        method: Method,
        url: Url,
        headers: HeaderMap,
        fields: I,
    ) -> Result<Vec<u8>, HttpError>
    where
        I: IntoIterator<Item = (K, V)>,
        K: AsRef<str>,
        V: AsRef<str>,
    {
        let body = {
            let mut serializer = url::form_urlencoded::Serializer::new(String::new());
            for (key, value) in fields {
                serializer.append_pair(key.as_ref(), value.as_ref());
            }
            serializer.finish().into_bytes()
        };
        self.bytes_with_body(
            method,
            url,
            headers,
            Some((body, "application/x-www-form-urlencoded")),
        )
        .await
    }

    async fn bytes_with_body(
        &self,
        method: Method,
        url: Url,
        headers: HeaderMap,
        body: Option<(Vec<u8>, &'static str)>,
    ) -> Result<Vec<u8>, HttpError> {
        let response = self.exchange(method, url, headers, body).await?;
        read_bounded_bytes(response, MAX_RESPONSE_BYTES).await
    }

    /// Returns headers immediately, allowing callers to consume an SSE body incrementally.
    pub async fn exchange(
        &self,
        method: Method,
        url: Url,
        headers: HeaderMap,
        body: Option<(Vec<u8>, &'static str)>,
    ) -> Result<reqwest::Response, HttpError> {
        self.exchange_with_status(method, url, headers, body, false, false)
            .await
    }

    /// Preserves the final status, headers and body for host-owned authentication
    /// lifecycle and domain error envelopes. Only idempotent operations are retried.
    pub async fn exchange_preserving_status(
        &self,
        method: Method,
        url: Url,
        headers: HeaderMap,
        body: Option<(Vec<u8>, &'static str)>,
        idempotent: bool,
    ) -> Result<reqwest::Response, HttpError> {
        self.exchange_with_status(method, url, headers, body, true, idempotent)
            .await
    }

    async fn exchange_with_status(
        &self,
        method: Method,
        url: Url,
        headers: HeaderMap,
        body: Option<(Vec<u8>, &'static str)>,
        preserve_status: bool,
        idempotent: bool,
    ) -> Result<reqwest::Response, HttpError> {
        // A failed response does not prove a creation request was never applied.
        let attempts = if idempotent
            || matches!(
                method,
                Method::GET | Method::HEAD | Method::PUT | Method::DELETE | Method::OPTIONS
            ) {
            self.retry.max_attempts.max(1)
        } else {
            1
        };
        for attempt in 0..attempts {
            let mut retry_after = None;
            let mut request = reqwest::Request::new(method.clone(), url.clone());
            *request.headers_mut() = headers.clone();
            if let Some((body, content_type)) = body.clone() {
                *request.body_mut() = Some(reqwest::Body::from(body));
                request.headers_mut().insert(
                    reqwest::header::CONTENT_TYPE,
                    content_type.parse().expect("static header"),
                );
            }
            match self.transport.send(request).await.map(decoded_response) {
                Ok(response) if response.status().is_success() => {
                    return Ok(response);
                }
                Ok(mut response) => {
                    let mut error = status_error(response.status(), response.headers());
                    if !self.retry_server_errors
                        && response.status() != StatusCode::TOO_MANY_REQUESTS
                    {
                        if let HttpError::Request { retryable, .. } = &mut error {
                            *retryable = false;
                        }
                    }
                    let retry_after_exceeded = error
                        .retry_after()
                        .is_some_and(|delay| delay > MAX_RETRY_AFTER_SLEEP);
                    if preserve_status
                        && (!error.retryable() || retry_after_exceeded || attempt + 1 >= attempts)
                    {
                        return Ok(response);
                    }
                    // Read only a bounded error payload; never include the request URL.
                    let mut body = Vec::new();
                    while let Ok(Some(chunk)) = response.chunk().await {
                        if body.len() + chunk.len() > 16 * 1024 {
                            break;
                        }
                        body.extend_from_slice(&chunk);
                    }
                    if let Ok(value) = serde_json::from_slice::<serde_json::Value>(&body) {
                        if let Some(text) = value
                            .get("message")
                            .or_else(|| value.get("detail"))
                            .and_then(serde_json::Value::as_str)
                        {
                            if let HttpError::Request { message, .. } = &mut error {
                                *message = text.to_owned();
                            }
                        }
                    }
                    if !error.retryable() || attempt + 1 >= attempts {
                        return Err(error);
                    }
                    retry_after = error.retry_after();
                    if retry_after.is_some_and(|delay| delay > MAX_RETRY_AFTER_SLEEP) {
                        return Err(error);
                    }
                }
                Err(error) => {
                    let classified = HttpError::Decode(error.without_url());
                    if !classified.retryable() || attempt + 1 >= attempts {
                        return Err(classified);
                    }
                }
            }
            let delay = retry_after
                .unwrap_or_else(|| self.retry.base_delay.saturating_mul(1u32 << attempt.min(4)));
            tokio::time::sleep(delay).await;
        }
        unreachable!("retry loop returns on every attempt")
    }

    pub async fn empty(
        &self,
        method: Method,
        url: Url,
        headers: HeaderMap,
    ) -> Result<(), HttpError> {
        self.bytes(method, url, headers, None).await.map(|_| ())
    }
}

fn status_error(status: StatusCode, headers: &HeaderMap) -> HttpError {
    let (category, retryable) = match status {
        StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => (ErrorCategory::Unauthorized, false),
        StatusCode::NOT_FOUND => (ErrorCategory::NotFound, false),
        StatusCode::TOO_MANY_REQUESTS => (ErrorCategory::RateLimited, true),
        status if status.is_server_error() => (ErrorCategory::Server, true),
        _ => (ErrorCategory::InvalidRequest, false),
    };
    HttpError::Request {
        category,
        message: format!("HTTP {status}"),
        status: Some(status.as_u16()),
        retryable,
        retry_after: if status == StatusCode::TOO_MANY_REQUESTS {
            headers.get(RETRY_AFTER).and_then(parse_retry_after)
        } else {
            None
        },
    }
}

fn parse_retry_after(value: &reqwest::header::HeaderValue) -> Option<Duration> {
    let value = value.to_str().ok()?.trim();
    let seconds = value.parse::<f64>().ok()?;
    (seconds.is_finite() && seconds >= 0.0).then(|| Duration::from_secs_f64(seconds.min(86_400.0)))
}

/// Returns `true` when `url` targets loopback, RFC 1918 private LAN, link-local,
/// ULA IPv6, Tailscale CGNAT (`100.64.0.0/10`), `localhost`, or mDNS `.local`.
pub fn is_local_or_private_host(url: &Url) -> bool {
    match url.host() {
        Some(url::Host::Ipv4(ip)) => {
            ip.is_private()
                || ip.is_loopback()
                || ip.is_link_local()
                || (ip.octets()[0] == 100 && (ip.octets()[1] & 0b1100_0000) == 64)
        }
        Some(url::Host::Ipv6(ip)) => {
            ip.is_loopback()
                || (ip.segments()[0] & 0xfe00) == 0xfc00
                || (ip.segments()[0] & 0xffc0) == 0xfe80
        }
        Some(url::Host::Domain(host)) => {
            host.eq_ignore_ascii_case("localhost") || host.to_ascii_lowercase().ends_with(".local")
        }
        None => false,
    }
}

/// Parses `raw_url` and checks whether it points to a local or private host.
pub fn is_local_or_private_url(raw_url: &str) -> bool {
    Url::parse(raw_url)
        .map(|url| is_local_or_private_host(&url))
        .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;
    use reqwest::header::HeaderValue;

    struct FailingTransport(std::sync::atomic::AtomicUsize);

    #[async_trait]
    impl HttpTransport for FailingTransport {
        async fn send(&self, _: reqwest::Request) -> Result<reqwest::Response, reqwest::Error> {
            self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(reqwest::Response::from(
                http::Response::builder()
                    .status(503)
                    .body("unavailable")
                    .unwrap(),
            ))
        }
    }

    #[tokio::test]
    async fn retries_reads_but_never_replays_creation_requests() {
        for (method, expected) in [
            (Method::GET, 3),
            (Method::POST, 1),
            (Method::PATCH, 1),
            (Method::PUT, 3),
            (Method::DELETE, 3),
        ] {
            let mut client = HttpClient::with_transport(FailingTransport(
                std::sync::atomic::AtomicUsize::new(0),
            ));
            client.retry.base_delay = Duration::ZERO;
            assert!(client
                .bytes(
                    method,
                    Url::parse("http://localhost/test").unwrap(),
                    HeaderMap::new(),
                    None
                )
                .await
                .is_err());
            assert_eq!(
                client.transport.0.load(std::sync::atomic::Ordering::SeqCst),
                expected
            );
        }
    }

    #[test]
    fn classifies_statuses() {
        assert_eq!(
            status_error(StatusCode::UNAUTHORIZED, &HeaderMap::new()).category(),
            Some(ErrorCategory::Unauthorized)
        );
        assert!(status_error(StatusCode::SERVICE_UNAVAILABLE, &HeaderMap::new()).retryable());
        assert!(!status_error(StatusCode::BAD_REQUEST, &HeaderMap::new()).retryable());
    }

    #[tokio::test]
    async fn rate_limit_only_policy_keeps_http_errors_final_without_changing_other_domains() {
        struct StatusTransport {
            status: u16,
            calls: std::sync::atomic::AtomicUsize,
        }
        #[async_trait]
        impl HttpTransport for StatusTransport {
            async fn send(&self, _: reqwest::Request) -> Result<reqwest::Response, reqwest::Error> {
                self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(reqwest::Response::from(
                    http::Response::builder()
                        .status(self.status)
                        .body("{}".to_owned())
                        .unwrap(),
                ))
            }
        }
        for (status, limited, expected, retryable) in [
            (500, true, 1, false),
            (503, true, 1, false),
            (429, true, 3, true),
            (401, true, 1, false),
            (503, false, 3, true),
        ] {
            let client = HttpClient::with_transport(StatusTransport {
                status,
                calls: Default::default(),
            });
            let mut client = if limited {
                client.retry_rate_limits_only()
            } else {
                client
            };
            client.retry.base_delay = Duration::ZERO;
            let error = client
                .bytes(
                    Method::GET,
                    Url::parse("http://localhost/fixture").unwrap(),
                    HeaderMap::new(),
                    None,
                )
                .await
                .unwrap_err();
            assert_eq!(
                client
                    .transport
                    .calls
                    .load(std::sync::atomic::Ordering::SeqCst),
                expected
            );
            assert_eq!(error.retryable(), retryable);
        }
    }

    #[test]
    fn parses_retry_after_seconds_only_for_rate_limits() {
        let mut headers = HeaderMap::new();
        headers.insert(RETRY_AFTER, HeaderValue::from_static("2.5"));
        assert_eq!(
            status_error(StatusCode::TOO_MANY_REQUESTS, &headers).retry_after(),
            Some(Duration::from_millis(2500))
        );
        assert_eq!(
            status_error(StatusCode::SERVICE_UNAVAILABLE, &headers).retry_after(),
            None
        );
    }

    #[test]
    fn detects_local_and_private_hosts_for_proxy_bypass() {
        for url in [
            "http://10.0.0.2:5666",
            "http://192.168.1.10:8096",
            "http://172.16.0.5:8096",
            "http://100.64.0.1:8096",
            "http://100.127.255.1:8096",
            "http://127.0.0.1:8080",
            "http://[::1]:8096",
            "http://[fd00::1]:8096",
            "http://[fe80::1]:8096",
            "http://localhost:5666",
            "https://LOCALHOST/v",
            "http://nas.local:5666",
        ] {
            assert!(is_local_or_private_url(url), "expected private: {url}");
        }

        for url in [
            "https://8.8.8.8/",
            "http://100.63.0.1:8096",
            "https://api.themoviedb.org/3/movie/1",
            "not-a-url",
        ] {
            assert!(!is_local_or_private_url(url), "expected non-private: {url}");
        }
    }
}
