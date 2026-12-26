//! Model lists come from the provider. The request shapes and parsing live
//! with each client; this module runs them and follows Anthropic's pagination.

use crate::engine::EngineError;
use crate::engine::anthropic;
use crate::engine::http::{ByteStream, ReqwestTransport, Transport};
use crate::engine::openai_compatible;
use crate::protocol::{BrainConfig, BrainKind, ErrorCode, ProviderError, ProviderErrorCode};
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

/// Which provider client lists the models for a kind. OpenAI Realtime uses
/// OpenAI's own key and `/v1/models`, so it shares the OpenAI-compatible list.
fn listable_kind(kind: BrainKind) -> Option<BrainKind> {
    match kind {
        BrainKind::OpenaiCompatible | BrainKind::OpenaiRealtime => {
            Some(BrainKind::OpenaiCompatible)
        }
        BrainKind::Anthropic => Some(BrainKind::Anthropic),
        _ => None,
    }
}

fn unsupported(kind: BrainKind) -> EngineError {
    EngineError::new(
        ErrorCode::BrainFailed,
        format!("model lists are not available for {}", kind.as_str()),
    )
}

/// Config the listing client can validate: a model is not picked yet while
/// Settings tests a connection, so a placeholder stands in for validation.
fn listable(config: &BrainConfig) -> Result<BrainConfig, EngineError> {
    let Some(kind) = listable_kind(config.kind) else {
        return Err(unsupported(config.kind));
    };
    let mut listable = config.clone();
    listable.kind = kind;
    if listable.model.trim().is_empty() {
        listable.model = "list-models".into();
    }
    check_url_policy(&listable)?;
    Ok(listable)
}

/// Provider requests go over https, or plain http only to a local server.
fn check_url_policy(config: &BrainConfig) -> Result<(), EngineError> {
    let default = match config.kind {
        BrainKind::Anthropic => "https://api.anthropic.com",
        _ => "https://api.openai.com/v1",
    };
    let raw = config
        .base_url
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or(default);
    let url = reqwest::Url::parse(raw)
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "invalid base URL"))?;
    if !matches!(url.scheme(), "http" | "https") {
        return Err(EngineError::new(ErrorCode::BrainFailed, "invalid base URL"));
    }
    let Some(host) = url.host_str() else {
        return Err(EngineError::new(ErrorCode::BrainFailed, "invalid base URL"));
    };
    if url.scheme() == "https" || is_local_host(host) {
        return Ok(());
    }
    Err(EngineError::new(
        ErrorCode::BrainFailed,
        "insecure base URL",
    ))
}

fn is_local_host(host: &str) -> bool {
    matches!(
        host.to_ascii_lowercase().as_str(),
        "localhost" | "127.0.0.1" | "::1" | "[::1]"
    )
}

/// Fetches every model id the provider offers, with a transport supplied by
/// the caller (the real one in the app, or a recorded fixture in tests).
pub async fn fetch_models_with(
    config: &BrainConfig,
    transport: &dyn Transport,
) -> Result<Vec<String>, EngineError> {
    let requested = config.kind;
    let listable = listable(config)?;
    let config = &listable;
    match config.kind {
        BrainKind::OpenaiCompatible => openai_compatible::validate(config)?,
        BrainKind::Anthropic => anthropic::validate(config)?,
        other => return Err(unsupported(other)),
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
    // OpenAI's /v1/models lists chat, image, audio and realtime models alike.
    // The Realtime route can only open a realtime model, so keep those when
    // the provider reported any.
    if requested == BrainKind::OpenaiRealtime {
        let realtime: Vec<String> = ids
            .iter()
            .filter(|id| id.to_ascii_lowercase().contains("realtime"))
            .cloned()
            .collect();
        if !realtime.is_empty() {
            return Ok(realtime);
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

/// Maps a model-list failure to a safe code for `brain.models.result`. Only
/// the status and the kind of failure travel; provider text and the key never
/// do.
pub fn provider_error(err: &EngineError) -> ProviderError {
    let message = err.message.as_str();
    if let Some(status) = message
        .strip_prefix("provider returned HTTP ")
        .and_then(|rest| rest.trim().parse::<u16>().ok())
    {
        return if matches!(status, 401 | 403) {
            ProviderError::status(ProviderErrorCode::Unauthorized, status)
        } else {
            ProviderError::status(ProviderErrorCode::ProviderError, status)
        };
    }
    let code = match message {
        "missing API key" => ProviderErrorCode::MissingKey,
        "invalid API key" => ProviderErrorCode::InvalidKey,
        "invalid base URL" => ProviderErrorCode::InvalidUrl,
        "insecure base URL" => ProviderErrorCode::InsecureUrl,
        "could not reach the provider" => ProviderErrorCode::Unreachable,
        "request timed out" => ProviderErrorCode::Timeout,
        "unexpected models response" | "model list response too large" => {
            ProviderErrorCode::BadResponse
        }
        _ if message.starts_with("model lists are not available") => ProviderErrorCode::Unsupported,
        _ if err.code == ErrorCode::BrainTimeout => ProviderErrorCode::Timeout,
        _ => ProviderErrorCode::Failed,
    };
    ProviderError::new(code)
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
            ..BrainConfig::default()
        }
    }

    struct FailingTransport;

    impl Transport for FailingTransport {
        fn send(&self, _request: HttpRequest) -> crate::engine::http::ResponseFuture {
            Box::pin(async {
                Err(EngineError::new(
                    ErrorCode::BrainFailed,
                    "could not reach the provider",
                ))
            })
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
    async fn realtime_models_keep_only_realtime_models() {
        let body =
            r#"{"data":[{"id":"gpt-4o"},{"id":"gpt-realtime"},{"id":"gpt-4o-realtime-preview"}]}"#;
        let transport = FakeTransport::new(vec![(200, body.into())]);
        let ids = fetch_models_with(
            &config(BrainKind::OpenaiRealtime, "https://provider.test/v1"),
            &transport,
        )
        .await
        .expect("models");
        assert_eq!(ids, vec!["gpt-realtime", "gpt-4o-realtime-preview"]);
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

    #[tokio::test]
    async fn a_bad_key_is_unauthorized_without_echoing_it() {
        for status in [401, 403] {
            let transport =
                FakeTransport::new(vec![(status, "{\"error\":\"bad key sk-secret\"}".into())]);
            let err = fetch_models_with(
                &config(BrainKind::OpenaiCompatible, "https://provider.test/v1"),
                &transport,
            )
            .await
            .expect_err("status");
            let error = provider_error(&err);
            assert_eq!(error.code, ProviderErrorCode::Unauthorized);
            assert_eq!(error.status, Some(status));
            let printed = format!("{error:?}");
            assert!(!printed.contains("sk-secret"));
            assert!(!printed.contains("bad key"));
        }
    }

    #[tokio::test]
    async fn an_unreachable_provider_maps_to_a_safe_code() {
        let err = fetch_models_with(
            &config(BrainKind::OpenaiCompatible, "https://provider.test/v1"),
            &FailingTransport,
        )
        .await
        .expect_err("transport");
        let error = provider_error(&err);
        assert_eq!(
            error,
            ProviderError::new(ProviderErrorCode::Unreachable),
            "{err:?}"
        );
    }

    #[tokio::test]
    async fn a_provider_server_error_keeps_only_the_status() {
        let transport = FakeTransport::new(vec![(503, "overloaded sk-secret".into())]);
        let err = fetch_models_with(
            &config(BrainKind::OpenaiCompatible, "https://provider.test/v1"),
            &transport,
        )
        .await
        .expect_err("status");
        assert_eq!(
            provider_error(&err),
            ProviderError::status(ProviderErrorCode::ProviderError, 503)
        );
    }

    #[tokio::test]
    async fn model_lists_refuse_plain_http_except_localhost() {
        for base in [
            "http://provider.test/v1",
            "ftp://provider.test/v1",
            "not a url",
        ] {
            let transport = FakeTransport::new(vec![]);
            let err = fetch_models_with(&config(BrainKind::OpenaiCompatible, base), &transport)
                .await
                .expect_err("url policy");
            let expected = if base.starts_with("http://") {
                ProviderErrorCode::InsecureUrl
            } else {
                ProviderErrorCode::InvalidUrl
            };
            assert_eq!(provider_error(&err).code, expected, "{base}");
            assert!(transport.requests.lock().expect("requests").is_empty());
        }
        let transport =
            FakeTransport::new(vec![(200, "{\"data\":[{\"id\":\"local-model\"}]}".into())]);
        let ids = fetch_models_with(
            &config(BrainKind::OpenaiCompatible, "http://localhost:11434/v1"),
            &transport,
        )
        .await
        .expect("local");
        assert_eq!(ids, vec!["local-model"]);
    }

    #[tokio::test]
    async fn missing_keys_and_unsupported_kinds_have_their_own_codes() {
        let mut anthropic = config(BrainKind::Anthropic, "https://api.anthropic.com");
        anthropic.api_key = None;
        let err = fetch_models_with(&anthropic, &FakeTransport::new(vec![]))
            .await
            .expect_err("key");
        assert_eq!(
            provider_error(&err),
            ProviderError::new(ProviderErrorCode::MissingKey)
        );

        for kind in [
            BrainKind::Gemini,
            BrainKind::Bedrock,
            BrainKind::Vertex,
            BrainKind::AzureOpenai,
            BrainKind::GeminiLive,
            BrainKind::Codex,
        ] {
            let transport = FakeTransport::new(vec![]);
            let err = fetch_models_with(&config(kind, "https://provider.test"), &transport)
                .await
                .expect_err("kind");
            assert_eq!(
                provider_error(&err),
                ProviderError::new(ProviderErrorCode::Unsupported),
                "{kind:?}"
            );
        }
    }

    #[tokio::test]
    async fn an_openai_realtime_config_lists_openai_models() {
        let fixture = include_str!("../../tests/fixtures/openai_models.json");
        let transport = FakeTransport::new(vec![(200, fixture.into())]);
        let mut config = config(BrainKind::OpenaiRealtime, "https://api.openai.com/v1");
        config.model = String::new();
        let ids = fetch_models_with(&config, &transport)
            .await
            .expect("models");
        assert_eq!(ids, vec!["fast-model", "smart-model"]);
        let requests = transport.requests.lock().expect("requests");
        assert_eq!(requests[0].url, "https://api.openai.com/v1/models");
        assert_eq!(
            requests[0].header("Authorization"),
            Some("Bearer sk-secret")
        );
    }

    #[tokio::test]
    async fn an_empty_model_still_lists_models() {
        let fixture = include_str!("../../tests/fixtures/openai_models.json");
        let transport = FakeTransport::new(vec![(200, fixture.into())]);
        let mut config = config(BrainKind::OpenaiCompatible, "https://provider.test/v1");
        config.model = String::new();
        let ids = fetch_models_with(&config, &transport)
            .await
            .expect("models");
        assert_eq!(ids, vec!["fast-model", "smart-model"]);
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
