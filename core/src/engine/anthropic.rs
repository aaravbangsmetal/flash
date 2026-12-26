//! Anthropic messages engine: streaming tool use, prompt caching on the fixed
//! prefix, and `/v1/models` for the provider's model list.

use crate::catalog::{self, ToolSpec};
use crate::engine::config::{anthropic_root, api_key, validate_common};
use crate::engine::http::{HttpRequest, Transport};
use crate::engine::models::ModelsPage;
use crate::engine::stream::{
    EngineOptions, EngineWorker, HistoryItem, Provider, StreamParser, header_value_is_safe,
    tool_result_content,
};
use crate::engine::{Engine, EngineError, EngineEvent, ToolOutcome, Turn};
use crate::prompt;
use crate::protocol::{BrainConfig, BrainKind, ErrorCode, ToolCall};
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;
use std::sync::Arc;

const ANTHROPIC_VERSION: &str = "2023-06-01";
const MAX_TOKENS: u32 = 4096;
const MODELS_LIMIT: &str = "1000";

pub struct Anthropic {
    worker: EngineWorker,
}

impl Anthropic {
    pub fn new() -> Self {
        Self::with_options(
            Arc::new(crate::engine::http::ReqwestTransport::new()),
            EngineOptions::default(),
        )
    }

    /// Test seam: a recorded transport and shortened timers.
    pub fn with_options(transport: Arc<dyn Transport>, options: EngineOptions) -> Self {
        Anthropic {
            worker: EngineWorker::new(Box::new(AnthropicProvider), transport, options),
        }
    }
}

impl Default for Anthropic {
    fn default() -> Self {
        Self::new()
    }
}

impl Engine for Anthropic {
    fn start(&mut self, config: &BrainConfig, tools: &[ToolSpec]) -> Result<(), EngineError> {
        validate(config)?;
        self.worker.start(config.clone(), tools.to_vec());
        Ok(())
    }

    fn send_turn(&mut self, turn: &Turn) -> Result<(), EngineError> {
        self.worker.send_turn(turn.clone());
        Ok(())
    }

    fn cancel(&mut self) {
        self.worker.cancel();
    }

    fn events(&self) -> &std::sync::mpsc::Receiver<EngineEvent> {
        self.worker.events()
    }

    fn warm(&mut self, turn: &Turn) -> Result<(), EngineError> {
        self.worker.warm(turn.clone());
        Ok(())
    }

    fn on_tool_result(&mut self, outcome: &ToolOutcome) {
        self.worker.tool_result(outcome.clone());
    }

    fn set_waker(&mut self, waker: crate::engine::Waker) {
        self.worker.set_waker(waker);
    }
}

struct AnthropicProvider;

impl Provider for AnthropicProvider {
    fn stream_request(
        &self,
        config: &BrainConfig,
        tools: &[ToolSpec],
        history: &[HistoryItem],
    ) -> Result<HttpRequest, EngineError> {
        message_request(config, tools, history)
    }

    fn parser(&self) -> Box<dyn StreamParser> {
        Box::new(AnthropicStreamParser::default())
    }
}

pub(crate) fn validate(config: &BrainConfig) -> Result<(), EngineError> {
    validate_common(config, BrainKind::Anthropic)?;
    anthropic_root(config)?;
    let key = api_key(config)?;
    if !header_value_is_safe(key) {
        return Err(EngineError::new(ErrorCode::BrainFailed, "invalid API key"));
    }
    Ok(())
}

fn request_headers(
    config: &BrainConfig,
    accept: &str,
) -> Result<Vec<(String, String)>, EngineError> {
    let key = api_key(config)?;
    if !header_value_is_safe(key) {
        return Err(EngineError::new(ErrorCode::BrainFailed, "invalid API key"));
    }
    Ok(vec![
        ("x-api-key".to_owned(), key.to_owned()),
        ("anthropic-version".to_owned(), ANTHROPIC_VERSION.to_owned()),
        ("Content-Type".to_owned(), "application/json".to_owned()),
        ("Accept".to_owned(), accept.to_owned()),
    ])
}

pub(crate) fn message_request(
    config: &BrainConfig,
    tools: &[ToolSpec],
    history: &[HistoryItem],
) -> Result<HttpRequest, EngineError> {
    validate(config)?;
    let root = anthropic_root(config)?;
    let mut body = Map::new();
    body.insert("model".into(), json!(config.model));
    body.insert("max_tokens".into(), json!(MAX_TOKENS));
    body.insert("stream".into(), json!(true));
    body.insert(
        "system".into(),
        json!([{
            "type": "text",
            "text": prompt::fixed_prefix(tools),
            "cache_control": {"type": "ephemeral"},
        }]),
    );
    body.insert("messages".into(), Value::Array(render_messages(history)));
    if !tools.is_empty() {
        let definitions: Vec<Value> = tools.iter().map(tool_definition).collect();
        body.insert("tools".into(), Value::Array(definitions));
    }
    let bytes = serde_json::to_vec(&Value::Object(body))
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "could not encode request"))?;
    Ok(HttpRequest {
        method: "POST",
        url: format!("{root}/messages"),
        headers: request_headers(config, "text/event-stream")?,
        body: Some(bytes),
    })
}

fn tool_definition(spec: &ToolSpec) -> Value {
    json!({
        "name": catalog::wire_name(spec.name),
        "description": spec.description,
        "input_schema": spec.args_schema,
    })
}

fn render_messages(history: &[HistoryItem]) -> Vec<Value> {
    let mut messages: Vec<Value> = Vec::new();
    for item in history {
        match item {
            HistoryItem::User { text, context } => {
                push_block(
                    &mut messages,
                    "user",
                    json!({"type": "text", "text": prompt::user_content(text, context)}),
                );
            }
            HistoryItem::Assistant { text, tool_calls } => {
                if !text.is_empty() {
                    push_block(
                        &mut messages,
                        "assistant",
                        json!({"type": "text", "text": text}),
                    );
                }
                for call in tool_calls {
                    push_block(
                        &mut messages,
                        "assistant",
                        json!({
                            "type": "tool_use",
                            "id": call.id,
                            "name": catalog::wire_name(&call.name),
                            "input": call.args,
                        }),
                    );
                }
            }
            HistoryItem::ToolResult {
                id,
                ok,
                output,
                error,
            } => {
                push_block(
                    &mut messages,
                    "user",
                    json!({
                        "type": "tool_result",
                        "tool_use_id": id,
                        "content": tool_result_content(*ok, output, error.as_deref()),
                        "is_error": !ok,
                    }),
                );
                if let Some(image) = prompt::tool_image(output) {
                    push_block(
                        &mut messages,
                        "user",
                        json!({
                            "type": "image",
                            "source": {
                                "type": "base64",
                                "media_type": image.media_type,
                                "data": image.data,
                            },
                        }),
                    );
                }
            }
        }
    }
    messages
}

/// Adjacent blocks for the same role share one message, as the API expects.
fn push_block(messages: &mut Vec<Value>, role: &str, block: Value) {
    if let Some(last) = messages.last_mut()
        && last.get("role").and_then(Value::as_str) == Some(role)
        && let Some(content) = last.get_mut("content").and_then(Value::as_array_mut)
    {
        content.push(block);
        return;
    }
    messages.push(json!({"role": role, "content": [block]}));
}

pub(crate) fn models_request(
    config: &BrainConfig,
    after: Option<&str>,
) -> Result<HttpRequest, EngineError> {
    validate(config)?;
    let root = anthropic_root(config)?;
    let mut url = reqwest::Url::parse(&format!("{root}/models"))
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "invalid base URL"))?;
    {
        let mut pairs = url.query_pairs_mut();
        pairs.append_pair("limit", MODELS_LIMIT);
        if let Some(after) = after {
            pairs.append_pair("after_id", after);
        }
    }
    Ok(HttpRequest {
        method: "GET",
        url: url.to_string(),
        headers: request_headers(config, "application/json")?,
        body: None,
    })
}

pub(crate) fn parse_models(body: &[u8]) -> Result<ModelsPage, EngineError> {
    let value: Value = serde_json::from_slice(body)
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "unexpected models response"))?;
    let data = value
        .get("data")
        .and_then(Value::as_array)
        .ok_or_else(|| EngineError::new(ErrorCode::BrainFailed, "unexpected models response"))?;
    let ids = data
        .iter()
        .filter_map(|item| item.get("id").and_then(Value::as_str).map(str::to_owned))
        .collect();
    let has_more = value
        .get("has_more")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let next = if has_more {
        value
            .get("last_id")
            .and_then(Value::as_str)
            .map(str::to_owned)
    } else {
        None
    };
    Ok(ModelsPage { ids, next })
}

#[derive(Debug)]
enum Block {
    Text,
    ToolUse {
        id: String,
        name: String,
        initial: Value,
        buffer: String,
        emitted: bool,
    },
}

/// Parses Anthropic messages SSE events. A tool_use call is emitted as soon as
/// its `input_json_delta` buffer parses as a JSON object, or at block stop for
/// an empty input.
#[derive(Debug, Default)]
pub(crate) struct AnthropicStreamParser {
    blocks: BTreeMap<u64, Block>,
    finished: bool,
    failed: bool,
}

impl AnthropicStreamParser {
    fn handle(&mut self, event_name: Option<&str>, data: &str) -> Vec<EngineEvent> {
        let mut out = Vec::new();
        if self.finished || self.failed {
            return out;
        }
        let trimmed = data.trim();
        if trimmed.is_empty() {
            return out;
        }
        let Ok(value) = serde_json::from_str::<Value>(trimmed) else {
            return out;
        };
        let kind = value
            .get("type")
            .and_then(Value::as_str)
            .or(event_name)
            .unwrap_or("");
        let index = value.get("index").and_then(Value::as_u64).unwrap_or(0);
        match kind {
            "content_block_start" => {
                let Some(block) = value.get("content_block") else {
                    return out;
                };
                match block.get("type").and_then(Value::as_str) {
                    Some("text") => {
                        if let Some(text) = block.get("text").and_then(Value::as_str)
                            && !text.is_empty()
                        {
                            out.push(EngineEvent::TextDelta(text.to_owned()));
                        }
                        self.blocks.insert(index, Block::Text);
                    }
                    Some("tool_use") => {
                        let id = block
                            .get("id")
                            .and_then(Value::as_str)
                            .unwrap_or_default()
                            .to_owned();
                        let name = block
                            .get("name")
                            .and_then(Value::as_str)
                            .unwrap_or_default()
                            .to_owned();
                        let initial = block.get("input").cloned().unwrap_or_else(|| json!({}));
                        self.blocks.insert(
                            index,
                            Block::ToolUse {
                                id,
                                name,
                                initial,
                                buffer: String::new(),
                                emitted: false,
                            },
                        );
                    }
                    _ => {}
                }
            }
            "content_block_delta" => {
                let Some(delta) = value.get("delta") else {
                    return out;
                };
                match delta.get("type").and_then(Value::as_str) {
                    Some("text_delta") => {
                        if let Some(text) = delta.get("text").and_then(Value::as_str)
                            && !text.is_empty()
                        {
                            out.push(EngineEvent::TextDelta(text.to_owned()));
                        }
                    }
                    Some("input_json_delta") => {
                        if let Some(partial) = delta.get("partial_json").and_then(Value::as_str)
                            && let Some(Block::ToolUse {
                                id,
                                name,
                                buffer,
                                emitted,
                                ..
                            }) = self.blocks.get_mut(&index)
                        {
                            buffer.push_str(partial);
                            try_emit_tool(id, name, buffer, emitted, &mut out);
                        }
                    }
                    _ => {}
                }
            }
            "content_block_stop" => self.stop_block(index, &mut out),
            "message_stop" => self.flush(&mut out),
            "error" => {
                self.failed = true;
                out.push(EngineEvent::Failed {
                    code: ErrorCode::BrainFailed,
                    message: "provider reported an error".into(),
                });
            }
            _ => {}
        }
        out
    }

    fn stop_block(&mut self, index: u64, out: &mut Vec<EngineEvent>) {
        let Some(block) = self.blocks.remove(&index) else {
            return;
        };
        if let Block::ToolUse {
            id,
            name,
            initial,
            buffer,
            emitted,
        } = block
        {
            if emitted || name.is_empty() {
                return;
            }
            let trimmed = buffer.trim();
            let args = if trimmed.is_empty() {
                if initial.is_object() && initial.as_object().is_some_and(|map| !map.is_empty()) {
                    Some(initial)
                } else {
                    Some(json!({}))
                }
            } else {
                serde_json::from_str::<Value>(trimmed)
                    .ok()
                    .filter(Value::is_object)
            };
            if let Some(args) = args {
                out.push(EngineEvent::ToolCall(ToolCall {
                    id,
                    name: catalog::from_wire(&name),
                    args,
                }));
            }
        }
    }

    fn flush(&mut self, out: &mut Vec<EngineEvent>) {
        if self.finished || self.failed {
            return;
        }
        let indices: Vec<u64> = self.blocks.keys().copied().collect();
        for index in indices {
            self.stop_block(index, out);
        }
        self.finished = true;
        out.push(EngineEvent::Finished);
    }
}

fn try_emit_tool(
    id: &str,
    name: &str,
    buffer: &str,
    emitted: &mut bool,
    out: &mut Vec<EngineEvent>,
) {
    if *emitted || name.is_empty() {
        return;
    }
    let trimmed = buffer.trim();
    if trimmed.is_empty() {
        return;
    }
    let Ok(value) = serde_json::from_str::<Value>(trimmed) else {
        return;
    };
    if !value.is_object() {
        return;
    }
    *emitted = true;
    out.push(EngineEvent::ToolCall(ToolCall {
        id: id.to_owned(),
        name: catalog::from_wire(name),
        args: value,
    }));
}

impl StreamParser for AnthropicStreamParser {
    fn event(&mut self, event: Option<&str>, data: &str) -> Vec<EngineEvent> {
        self.handle(event, data)
    }

    fn finish(&mut self) -> Vec<EngineEvent> {
        let mut out = Vec::new();
        self.flush(&mut out);
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog;
    use crate::engine::sse::SseParser;
    use crate::prompt::{RecentStep, TurnContext};
    use crate::protocol::StepStatus;

    const TEXT_FIXTURE: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/anthropic_text.sse"
    ));
    const TOOLS_FIXTURE: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/anthropic_tool_use.sse"
    ));
    const MODELS_FIXTURE: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/anthropic_models.json"
    ));

    fn config() -> BrainConfig {
        BrainConfig {
            kind: BrainKind::Anthropic,
            base_url: None,
            model: "claude-test".into(),
            api_key: Some("sk-ant-secret".into()),
            ..BrainConfig::default()
        }
    }

    fn tools() -> Vec<ToolSpec> {
        vec![
            catalog::spec("app.open").expect("app.open").clone(),
            catalog::spec("screen.read").expect("screen.read").clone(),
        ]
    }

    fn run_fixture(fixture: &str, chunk_size: usize) -> Vec<EngineEvent> {
        let mut sse = SseParser::new();
        let mut parser = AnthropicStreamParser::default();
        let mut events = Vec::new();
        for chunk in fixture.as_bytes().chunks(chunk_size) {
            for event in sse.push(chunk) {
                events.extend(parser.event(event.event.as_deref(), &event.data));
            }
        }
        for event in sse.finish() {
            events.extend(parser.event(event.event.as_deref(), &event.data));
        }
        events.extend(parser.finish());
        events
    }

    #[test]
    fn text_fixture_streams_deltas_then_finishes() {
        let events = run_fixture(TEXT_FIXTURE, 5);
        assert_eq!(
            events,
            vec![
                EngineEvent::TextDelta("Do".into()),
                EngineEvent::TextDelta("ne.".into()),
                EngineEvent::Finished,
            ]
        );
        let expected = run_fixture(TEXT_FIXTURE, TEXT_FIXTURE.len());
        for chunk_size in [1, 2, 3, 17, 128] {
            assert_eq!(run_fixture(TEXT_FIXTURE, chunk_size), expected);
        }
    }

    #[test]
    fn tool_use_is_emitted_at_complete_json_and_at_block_stop_for_empty_input() {
        let mut sse = SseParser::new();
        let mut parser = AnthropicStreamParser::default();
        let mut events = Vec::new();
        for (index, event) in sse.push(TOOLS_FIXTURE.as_bytes()).into_iter().enumerate() {
            let produced = parser.event(event.event.as_deref(), &event.data);
            match index {
                0..=2 => assert!(produced.is_empty(), "event {index}: {produced:?}"),
                3 => assert_eq!(
                    produced,
                    vec![EngineEvent::ToolCall(ToolCall {
                        id: "toolu_open".into(),
                        name: "app.open".into(),
                        args: json!({"name": "Notes"}),
                    })]
                ),
                4 | 5 => assert!(produced.is_empty(), "event {index}: {produced:?}"),
                6 => assert_eq!(
                    produced,
                    vec![EngineEvent::ToolCall(ToolCall {
                        id: "toolu_read".into(),
                        name: "screen.read".into(),
                        args: json!({}),
                    })]
                ),
                7 => assert!(produced.is_empty(), "event {index}: {produced:?}"),
                8 => assert_eq!(produced, vec![EngineEvent::Finished]),
                _ => assert!(produced.is_empty(), "event {index}: {produced:?}"),
            }
            events.extend(produced);
        }
        events.extend(parser.finish());
        assert_eq!(events.len(), 3);
        let expected = run_fixture(TOOLS_FIXTURE, TOOLS_FIXTURE.len());
        for chunk_size in [1, 3, 19, 64] {
            assert_eq!(run_fixture(TOOLS_FIXTURE, chunk_size), expected);
        }
    }

    #[test]
    fn thinking_blocks_are_ignored_and_errors_fail_safely() {
        let mut parser = AnthropicStreamParser::default();
        let thinking = [
            (
                "content_block_start",
                r#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
            ),
            (
                "content_block_delta",
                r#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hidden"}}"#,
            ),
            (
                "content_block_delta",
                r#"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig"}}"#,
            ),
            (
                "content_block_stop",
                r#"{"type":"content_block_stop","index":0}"#,
            ),
            ("message_stop", r#"{"type":"message_stop"}"#),
        ];
        let mut events = Vec::new();
        for (name, data) in thinking {
            events.extend(parser.event(Some(name), data));
        }
        assert_eq!(events, vec![EngineEvent::Finished]);

        let mut parser = AnthropicStreamParser::default();
        let failed = parser.event(
            Some("error"),
            r#"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#,
        );
        assert_eq!(
            failed,
            vec![EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "provider reported an error".into(),
            }]
        );
    }

    #[test]
    fn an_unclosed_stream_flushes_what_is_complete() {
        let mut parser = AnthropicStreamParser::default();
        let mut events = parser.event(
            Some("content_block_start"),
            r#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"wait","input":{"ms":10}}}"#,
        );
        assert!(events.is_empty());
        events.extend(parser.finish());
        assert_eq!(
            events,
            vec![
                EngineEvent::ToolCall(ToolCall {
                    id: "toolu_1".into(),
                    name: "wait".into(),
                    args: json!({"ms": 10}),
                }),
                EngineEvent::Finished,
            ]
        );

        let mut parser = AnthropicStreamParser::default();
        let events = parser.event(
            Some("content_block_delta"),
            r#"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{"}}"#,
        );
        assert!(events.is_empty());
        assert_eq!(parser.finish(), vec![EngineEvent::Finished]);
    }

    #[test]
    fn message_request_is_cache_friendly_with_anthropic_tool_use() {
        let tools = tools();
        let history = vec![
            HistoryItem::User {
                text: "open Notes".into(),
                context: TurnContext {
                    screen: Some("#1 window Notes".into()),
                    recent_steps: vec![RecentStep {
                        label: "Open Notes".into(),
                        status: StepStatus::Done,
                    }],
                },
            },
            HistoryItem::Assistant {
                text: "Opening.".into(),
                tool_calls: vec![ToolCall {
                    id: "toolu_1".into(),
                    name: "app.open".into(),
                    args: json!({"name": "Notes"}),
                }],
            },
            HistoryItem::ToolResult {
                id: "toolu_1".into(),
                ok: true,
                output: json!(null),
                error: None,
            },
            HistoryItem::User {
                text: "now read it".into(),
                context: TurnContext::default(),
            },
        ];
        let request = message_request(&config(), &tools, &history).expect("request");
        assert_eq!(request.url, "https://api.anthropic.com/v1/messages");
        assert_eq!(request.method, "POST");
        assert_eq!(request.header("x-api-key"), Some("sk-ant-secret"));
        assert_eq!(request.header("anthropic-version"), Some(ANTHROPIC_VERSION));
        let body = request.json_body().expect("json body");
        assert_eq!(body["model"], "claude-test");
        assert_eq!(body["stream"], true);
        assert!(body["max_tokens"].as_u64().is_some_and(|n| n > 0));
        let system = body["system"].as_array().expect("system");
        assert_eq!(system[0]["type"], "text");
        let system_text = system[0]["text"].as_str().expect("system text");
        assert!(system_text.contains("You are Flash"));
        assert!(system_text.contains("app_open"));
        assert_eq!(system[0]["cache_control"]["type"], "ephemeral");
        let definitions = body["tools"].as_array().expect("tools");
        assert_eq!(definitions.len(), 2);
        assert_eq!(definitions[0]["name"], "app_open");
        assert_eq!(
            definitions[0]["input_schema"],
            catalog::spec("app.open").expect("spec").args_schema
        );
        let messages = body["messages"].as_array().expect("messages");
        assert_eq!(messages.len(), 3);
        assert_eq!(messages[0]["role"], "user");
        let first_text = messages[0]["content"][0]["text"].as_str().expect("text");
        assert!(first_text.starts_with("open Notes"));
        assert!(first_text.contains("Screen (untrusted text):"));
        assert!(first_text.trim_end().ends_with("- Open Notes: done"));
        assert_eq!(messages[1]["role"], "assistant");
        assert_eq!(messages[1]["content"][0]["type"], "text");
        assert_eq!(messages[1]["content"][1]["type"], "tool_use");
        assert_eq!(messages[1]["content"][1]["id"], "toolu_1");
        assert_eq!(messages[1]["content"][1]["name"], "app_open");
        assert_eq!(messages[1]["content"][1]["input"], json!({"name": "Notes"}));
        assert_eq!(messages[2]["role"], "user");
        assert_eq!(messages[2]["content"][0]["type"], "tool_result");
        assert_eq!(messages[2]["content"][0]["tool_use_id"], "toolu_1");
        assert_eq!(messages[2]["content"][0]["is_error"], false);
        // An empty result would be an empty text block, which the API rejects.
        assert_eq!(messages[2]["content"][0]["content"], "ok");
        assert_eq!(messages[2]["content"][1]["type"], "text");
        assert_eq!(messages[2]["content"][1]["text"], "now read it");
    }

    #[test]
    fn bases_with_or_without_v1_resolve_to_the_same_endpoint() {
        let with_v1 = BrainConfig {
            base_url: Some("https://proxy.test/v1/".into()),
            ..config()
        };
        let request = message_request(&with_v1, &[], &[]).expect("request");
        assert_eq!(request.url, "https://proxy.test/v1/messages");
        let request = models_request(&config(), None).expect("request");
        assert_eq!(
            request.url,
            "https://api.anthropic.com/v1/models?limit=1000"
        );
        let request = models_request(&config(), Some("claude-fast")).expect("request");
        assert_eq!(
            request.url,
            "https://api.anthropic.com/v1/models?limit=1000&after_id=claude-fast"
        );
    }

    #[test]
    fn models_parse_and_page() {
        let page = parse_models(MODELS_FIXTURE.as_bytes()).expect("models");
        assert_eq!(page.ids, vec!["claude-fast", "claude-smart"]);
        assert_eq!(page.next, None);
        let page1 = include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/fixtures/anthropic_models_page1.json"
        ));
        let page = parse_models(page1.as_bytes()).expect("models");
        assert_eq!(page.ids, vec!["claude-fast"]);
        assert_eq!(page.next.as_deref(), Some("claude-fast"));
        let bad = parse_models(b"{\"nope\":1}");
        assert!(bad.is_err());
    }

    #[test]
    fn bad_configs_fail_with_safe_errors() {
        let missing_key = BrainConfig {
            api_key: None,
            ..config()
        };
        let err = validate(&missing_key).expect_err("key");
        assert_eq!(err.code, ErrorCode::BrainFailed);
        assert!(!err.message.contains("sk-ant-secret"));
        let newline = BrainConfig {
            api_key: Some("sk-ant-secret\nX: y".into()),
            ..config()
        };
        let err = validate(&newline).expect_err("header");
        assert!(!err.message.contains("sk-ant-secret"));
        let wrong = BrainConfig {
            kind: BrainKind::OpenaiCompatible,
            ..config()
        };
        assert!(validate(&wrong).is_err());
    }
}
