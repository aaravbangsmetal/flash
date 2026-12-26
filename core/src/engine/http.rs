//! The small HTTP seam under the engines. Everything above it (requests,
//! headers, SSE parsers) is pure and tested with fixtures; only
//! [`ReqwestTransport`] touches the network.

use crate::engine::EngineError;
use crate::protocol::ErrorCode;
use futures_util::StreamExt;
use serde_json::Value;
use std::fmt;
use std::future::Future;
use std::pin::Pin;

/// One HTTP request, already built by a provider.
#[derive(Clone, PartialEq, Eq)]
pub struct HttpRequest {
    pub method: &'static str,
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: Option<Vec<u8>>,
}

impl HttpRequest {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str())
    }

    pub fn json_body(&self) -> Option<Value> {
        self.body
            .as_ref()
            .and_then(|bytes| serde_json::from_slice(bytes).ok())
    }
}

/// Never prints header values (keys) or the body (prompts, screen text).
impl fmt::Debug for HttpRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let headers: Vec<(&str, &str)> = self
            .headers
            .iter()
            .map(|(name, _)| {
                let shown = if is_sensitive_header(name) {
                    "<redacted>"
                } else {
                    "<value>"
                };
                (name.as_str(), shown)
            })
            .collect();
        f.debug_struct("HttpRequest")
            .field("method", &self.method)
            .field("url", &self.url)
            .field("headers", &headers)
            .field(
                "body",
                &self
                    .body
                    .as_ref()
                    .map(|bytes| format!("<{} bytes>", bytes.len())),
            )
            .finish()
    }
}

fn is_sensitive_header(name: &str) -> bool {
    [
        "authorization",
        "x-api-key",
        "api-key",
        "x-goog-api-key",
        "proxy-authorization",
        "x-amz-security-token",
    ]
    .iter()
    .any(|sensitive| name.eq_ignore_ascii_case(sensitive))
}

/// The response head plus a stream of body chunks. A response is returned for
/// any HTTP status; the caller turns non-2xx statuses into a safe error.
pub struct HttpResponse {
    pub status: u16,
    pub body: ByteStream,
}

pub type ByteStream =
    Pin<Box<dyn futures_util::Stream<Item = Result<Vec<u8>, EngineError>> + Send>>;
pub type ResponseFuture = Pin<Box<dyn Future<Output = Result<HttpResponse, EngineError>> + Send>>;

/// Sends one request. Implementations must be safe to call from the engine's
/// own thread; tests substitute a recorded fixture transport.
pub trait Transport: Send + Sync + 'static {
    fn send(&self, request: HttpRequest) -> ResponseFuture;
}

/// The real transport: `reqwest` with rustls.
pub struct ReqwestTransport {
    client: reqwest::Client,
}

impl ReqwestTransport {
    pub fn new() -> Self {
        let client = reqwest::Client::builder()
            .connect_timeout(std::time::Duration::from_secs(15))
            .read_timeout(std::time::Duration::from_secs(60))
            .build();
        let client = match client {
            Ok(client) => client,
            Err(_) => reqwest::Client::new(),
        };
        ReqwestTransport { client }
    }
}

impl Default for ReqwestTransport {
    fn default() -> Self {
        Self::new()
    }
}

impl Transport for ReqwestTransport {
    fn send(&self, request: HttpRequest) -> ResponseFuture {
        let client = self.client.clone();
        Box::pin(async move {
            let method = reqwest::Method::from_bytes(request.method.as_bytes())
                .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "invalid request method"))?;
            let mut builder = client.request(method, &request.url);
            for (name, value) in &request.headers {
                let header_name = reqwest::header::HeaderName::from_bytes(name.as_bytes())
                    .map_err(|_| {
                        EngineError::new(ErrorCode::BrainFailed, "invalid request header")
                    })?;
                let header_value = reqwest::header::HeaderValue::from_str(value).map_err(|_| {
                    EngineError::new(ErrorCode::BrainFailed, "invalid request header")
                })?;
                builder = builder.header(header_name, header_value);
            }
            if let Some(body) = request.body {
                builder = builder.body(body);
            }
            let response = builder.send().await.map_err(transport_error)?;
            let status = response.status().as_u16();
            let stream = response
                .bytes_stream()
                .map(|chunk| chunk.map(|bytes| bytes.to_vec()).map_err(transport_error));
            Ok(HttpResponse {
                status,
                body: Box::pin(stream),
            })
        })
    }
}

/// Safe for logs: no URL, body, key or provider text.
fn transport_error(error: reqwest::Error) -> EngineError {
    if error.is_timeout() {
        EngineError::new(ErrorCode::BrainTimeout, "request timed out")
    } else {
        EngineError::new(ErrorCode::BrainFailed, "could not reach the provider")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn debug_redacts_keys_and_body() {
        let request = HttpRequest {
            method: "POST",
            url: "https://example.test/v1/chat/completions".into(),
            headers: vec![
                ("Authorization".into(), "Bearer sk-secret".into()),
                ("x-api-key".into(), "sk-ant-secret".into()),
                ("Content-Type".into(), "application/json".into()),
            ],
            body: Some(br#"{"messages":[{"content":"private words"}]}"#.to_vec()),
        };
        let printed = format!("{request:?}");
        assert!(!printed.contains("sk-secret"));
        assert!(!printed.contains("sk-ant-secret"));
        assert!(!printed.contains("private words"));
        assert!(printed.contains("<redacted>"));
    }

    #[test]
    fn header_and_json_body_helpers_read_the_request() {
        let request = HttpRequest {
            method: "POST",
            url: "https://example.test".into(),
            headers: vec![("content-type".into(), "application/json".into())],
            body: Some(serde_json::to_vec(&json!({"a": 1})).expect("json")),
        };
        assert_eq!(request.header("Content-Type"), Some("application/json"));
        assert_eq!(request.json_body(), Some(json!({"a": 1})));
    }
}
