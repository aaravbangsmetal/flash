//! Model lists come from the provider. The request shapes and parsing live
//! with each client; this module runs them and follows Anthropic's pagination.

use crate::engine::EngineError;
use crate::engine::anthropic;
use crate::engine::http::{ByteStream, ReqwestTransport, Transport};
use crate::engine::openai_compatible;
use crate::protocol::{BrainConfig, BrainKind, ErrorCode};
use futures_util::StreamExt;
use std::time::Duration;

/// One page of a provider's model list. `next` is the cursor for the next
/// page when the provider paginates (Anthropic does).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModelsPage {
    pub ids: Vec<String>,
    pub next: Option<String>,
}

const PAGE_TIMEOUT: Duration = Duration::from_secs(30);
const MAX_MODELS_BODY: usize = 8 * 1024 * 1024;
const MAX_PAGES: usize = 64;

/// Fetches every model id the provider offers, with a transport supplied by
/// the caller (the real one in the app, or a recorded fixture in tests).
pub async fn fetch_models_with(
    config: &BrainConfig,
    transport: &dyn Transport,
) -> Result<Vec<String>, EngineError> {
    match config.kind {
        BrainKind::OpenaiCompatible => openai_compatible::validate(config)?,
        BrainKind::Anthropic => anthropic::validate(config)?,
        other => {
            return Err(EngineError::new(
                ErrorCode::BrainFailed,
                format!("model lists are not available for {}", other.as_str()),
            ));
        }
    }
    let mut ids = Vec::new();
    let mut cursor: Option<String> = None;
    for _ in 0..MAX_PAGES {
        let request = match config.kind {
            BrainKind::OpenaiCompatible => openai_compatible::models_request(config)?,
            BrainKind::Anthropic => anthropic::models_request(config, cursor.as_deref())?,
            _ => break,
        };
        let sent = tokio::time::timeout(PAGE_TIMEOUT, transport.send(request)).await;
        let response = match sent {
            Err(_) => {
                return Err(EngineError::new(
                    ErrorCode::BrainTimeout,
                    "request timed out",
                ));
            }
            Ok(Err(err)) => return Err(err),
            Ok(Ok(response)) => response,
        };
        if !(200..300).contains(&response.status) {
            return Err(EngineError::new(
                ErrorCode::BrainFailed,
                format!("provider returned HTTP {}", response.status),
            ));
        }
        let body = read_body(response.body).await?;
        let page = match config.kind {
            BrainKind::OpenaiCompatible => openai_compatible::parse_models(&body)?,
            BrainKind::Anthropic => anthropic::parse_models(&body)?,
            _ => break,
        };
        ids.extend(page.ids);
        match page.next {
            Some(next)
                if config.kind == BrainKind::Anthropic && cursor.as_deref() != Some(&next) =>
            {
                cursor = Some(next);
            }
            _ => break,
        }
    }
    Ok(ids)
}

async fn read_body(mut body: ByteStream) -> Result<Vec<u8>, EngineError> {
    let mut bytes = Vec::new();
    loop {
        let next = tokio::time::timeout(PAGE_TIMEOUT, body.next()).await;
        match next {
            Err(_) => {
                return Err(EngineError::new(
                    ErrorCode::BrainTimeout,
                    "request timed out",
                ));
            }
            Ok(Some(Err(err))) => return Err(err),
            Ok(Some(Ok(chunk))) => {
                if bytes.len() + chunk.len() > MAX_MODELS_BODY {
                    return Err(EngineError::new(
                        ErrorCode::BrainFailed,
                        "model list response too large",
                    ));
                }
                bytes.extend_from_slice(&chunk);
            }
            Ok(None) => return Ok(bytes),
        }
    }
}

/// Async fetch with the real transport. Needs a Tokio runtime.
pub async fn fetch_models(config: &BrainConfig) -> Result<Vec<String>, EngineError> {
    let transport = ReqwestTransport::new();
    fetch_models_with(config, &transport).await
}

/// Blocking convenience for a shell worker thread. Never call it on the core
/// thread; `flash_core_send` must not wait on the network.
pub fn list_models(config: &BrainConfig) -> Result<Vec<String>, EngineError> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "runtime unavailable"))?;
    runtime.block_on(fetch_models(config))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::http::{HttpRequest, HttpResponse};
    use serde_json::json;
    use std::collections::VecDeque;
    use std::sync::Mutex;

    struct FakeTransport {
        responses: Mutex<VecDeque<(u16, String)>>,
        requests: Mutex<Vec<HttpRequest>>,
    }

    impl FakeTransport {
        fn new(responses: Vec<(u16, String)>) -> Self {
            FakeTransport {
                responses: Mutex::new(responses.into()),
                requests: Mutex::new(Vec::new()),
            }
        }
    }

    impl Transport for FakeTransport {
        fn send(&self, request: HttpRequest) -> crate::engine::http::ResponseFuture {
            self.requests.lock().expect("requests").push(request);
            let response = self.responses.lock().expect("responses").pop_front();
            Box::pin(async move {
                let (status, body) = response.unwrap_or((500, String::new()));
                let stream = futures_util::stream::iter(vec![Ok(body.into_bytes())]);
                Ok(HttpResponse {
                    status,
                    body: Box::pin(stream),
                })
            })
        }
    }

    fn config(kind: BrainKind, base: &str) -> BrainConfig {
        BrainConfig {
            kind,
            base_url: Some(base.into()),
            model: "test".into(),
            api_key: Some("sk-secret".into()),
        }
    }

    #[tokio::test]
    async fn openai_models_come_from_data_ids() {
        let fixture = include_str!("../../tests/fixtures/openai_models.json");
        let transport = FakeTransport::new(vec![(200, fixture.into())]);
        let ids = fetch_models_with(
            &config(BrainKind::OpenaiCompatible, "https://provider.test/v1"),
            &transport,
        )
        .await
        .expect("models");
        assert_eq!(ids, vec!["fast-model", "smart-model"]);
        let requests = transport.requests.lock().expect("requests");
        assert_eq!(requests[0].method, "GET");
        assert_eq!(requests[0].url, "https://provider.test/v1/models");
        assert_eq!(
            requests[0].header("Authorization"),
            Some("Bearer sk-secret")
        );
    }

    #[tokio::test]
    async fn anthropic_models_follow_pagination() {
        let page1 = include_str!("../../tests/fixtures/anthropic_models_page1.json");
        let page2 = include_str!("../../tests/fixtures/anthropic_models_page2.json");
        let transport = FakeTransport::new(vec![(200, page1.into()), (200, page2.into())]);
        let ids = fetch_models_with(
            &config(BrainKind::Anthropic, "https://api.anthropic.com"),
            &transport,
        )
        .await
        .expect("models");
        assert_eq!(ids, vec!["claude-fast", "claude-smart"]);
        let requests = transport.requests.lock().expect("requests");
        assert_eq!(requests.len(), 2);
        assert_eq!(
            requests[0].url,
            "https://api.anthropic.com/v1/models?limit=1000"
        );
        assert_eq!(
            requests[1].url,
            "https://api.anthropic.com/v1/models?limit=1000&after_id=claude-fast"
        );
        assert_eq!(requests[0].header("x-api-key"), Some("sk-secret"));
        assert_eq!(requests[0].header("anthropic-version"), Some("2023-06-01"));
    }

    #[tokio::test]
    async fn errors_are_safe_and_have_a_code() {
        let transport = FakeTransport::new(vec![(401, "{\"error\":\"bad key sk-secret\"}".into())]);
        let err = fetch_models_with(
            &config(BrainKind::OpenaiCompatible, "https://provider.test/v1"),
            &transport,
        )
        .await
        .expect_err("status");
        assert_eq!(err.code, ErrorCode::BrainFailed);
        assert!(err.message.contains("401"));
        assert!(!err.message.contains("sk-secret"));

        let transport = FakeTransport::new(vec![(200, "not json".into())]);
        let err = fetch_models_with(
            &config(BrainKind::OpenaiCompatible, "https://provider.test/v1"),
            &transport,
        )
        .await
        .expect_err("parse");
        assert_eq!(err.code, ErrorCode::BrainFailed);
    }

    #[tokio::test]
    async fn unsupported_kinds_are_rejected() {
        let transport = FakeTransport::new(vec![]);
        let err = fetch_models_with(
            &config(BrainKind::Gemini, "https://provider.test"),
            &transport,
        )
        .await
        .expect_err("kind");
        assert_eq!(err.code, ErrorCode::BrainFailed);
        assert!(transport.requests.lock().expect("requests").is_empty());
    }

    #[test]
    fn pages_compare_and_parse() {
        let page = ModelsPage {
            ids: vec![json!("m").as_str().expect("str").to_owned()],
            next: Some("m".into()),
        };
        assert_eq!(page.ids, vec!["m"]);
    }
}
