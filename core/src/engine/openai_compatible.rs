//! OpenAI-compatible text engine: chat completions with streaming tool calls,
//! any base URL, and `/models` for the provider's model list. Covers OpenAI,
//! OpenRouter, Groq, local servers and every other OpenAI-compatible API.

use crate::catalog::{self, ToolSpec};
use crate::engine::config::{openai_base, validate_common};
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

pub struct OpenAiCompatible {
    worker: EngineWorker,
}

impl OpenAiCompatible {
    pub fn new() -> Self {
        Self::with_options(
            Arc::new(crate::engine::http::ReqwestTransport::new()),
            EngineOptions::default(),
        )
    }

    /// Test seam: a recorded transport and shortened timers.
    pub fn with_options(transport: Arc<dyn Transport>, options: EngineOptions) -> Self {
        OpenAiCompatible {
            worker: EngineWorker::new(Box::new(OpenAiProvider), transport, options),
        }
    }
}

impl Default for OpenAiCompatible {
    fn default() -> Self {
        Self::new()
    }
}

impl Engine for OpenAiCompatible {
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

struct OpenAiProvider;

impl Provider for OpenAiProvider {
    fn stream_request(
        &self,
        config: &BrainConfig,
        tools: &[ToolSpec],
        history: &[HistoryItem],
    ) -> Result<HttpRequest, EngineError> {
        chat_request(config, tools, history)
    }

    fn parser(&self) -> Box<dyn StreamParser> {
        Box::new(OpenAiStreamParser::default())
    }
}

pub(crate) fn validate(config: &BrainConfig) -> Result<(), EngineError> {
    validate_common(config, BrainKind::OpenaiCompatible)?;
    openai_base(config)?;
    if let Some(key) = non_empty_key(config)
        && !header_value_is_safe(key)
    {
        return Err(EngineError::new(ErrorCode::BrainFailed, "invalid API key"));
    }
    Ok(())
}

fn non_empty_key(config: &BrainConfig) -> Option<&str> {
    config
        .api_key
        .as_deref()
        .map(str::trim)
        .filter(|key| !key.is_empty())
}

fn request_headers(
    config: &BrainConfig,
    accept: &str,
) -> Result<Vec<(String, String)>, EngineError> {
    let mut headers = vec![
        ("Content-Type".to_owned(), "application/json".to_owned()),
        ("Accept".to_owned(), accept.to_owned()),
    ];
    if let Some(key) = non_empty_key(config) {
        if !header_value_is_safe(key) {
            return Err(EngineError::new(ErrorCode::BrainFailed, "invalid API key"));
        }
        headers.push(("Authorization".to_owned(), format!("Bearer {key}")));
    }
    Ok(headers)
}

pub(crate) fn chat_request(
    config: &BrainConfig,
    tools: &[ToolSpec],
    history: &[HistoryItem],
) -> Result<HttpRequest, EngineError> {
    validate(config)?;
    let base = openai_base(config)?;
    let mut body = Map::new();
    body.insert("model".into(), json!(config.model));
    body.insert("stream".into(), json!(true));
    body.insert(
        "messages".into(),
        Value::Array(render_messages(tools, history)),
    );
    if !tools.is_empty() {
        let definitions: Vec<Value> = tools.iter().map(tool_definition).collect();
        body.insert("tools".into(), Value::Array(definitions));
    }
    let bytes = serde_json::to_vec(&Value::Object(body))
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "could not encode request"))?;
    Ok(HttpRequest {
        method: "POST",
        url: format!("{base}/chat/completions"),
        headers: request_headers(config, "text/event-stream")?,
        body: Some(bytes),
    })
}

fn tool_definition(spec: &ToolSpec) -> Value {
    json!({
        "type": "function",
        "function": {
            "name": catalog::wire_name(spec.name),
            "description": spec.description,
            "parameters": spec.args_schema,
        }
    })
}

fn render_messages(tools: &[ToolSpec], history: &[HistoryItem]) -> Vec<Value> {
    let mut messages = vec![json!({
        "role": "system",
        "content": prompt::fixed_prefix(tools),
    })];
    for item in history {
        match item {
            HistoryItem::User { text, context } => {
                messages.push(json!({
                    "role": "user",
                    "content": prompt::user_content(text, context),
                }));
            }
            HistoryItem::Assistant { text, tool_calls } => {
                let mut message = Map::new();
                message.insert("role".into(), json!("assistant"));
                message.insert(
                    "content".into(),
                    if text.is_empty() {
                        Value::Null
                    } else {
                        json!(text)
                    },
                );
                if !tool_calls.is_empty() {
                    let calls: Vec<Value> = tool_calls
                        .iter()
                        .map(|call| {
                            json!({
                                "id": call.id,
                                "type": "function",
                                "function": {
                                    "name": catalog::wire_name(&call.name),
                                    "arguments": serde_json::to_string(&call.args)
                                        .unwrap_or_else(|_| "{}".to_owned()),
                                }
                            })
                        })
                        .collect();
                    message.insert("tool_calls".into(), Value::Array(calls));
                }
                messages.push(Value::Object(message));
            }
            HistoryItem::ToolResult {
                id,
                ok,
                output,
                error,
            } => {
                messages.push(json!({
                    "role": "tool",
                    "tool_call_id": id,
                    "content": tool_result_content(*ok, output, error.as_deref()),
                }));
                if let Some(image) = prompt::tool_image(output) {
                    messages.push(json!({
                        "role": "user",
                        "content": [
                            {
                                "type": "text",
                                "text": "Screenshot from screen.shot (untrusted image):",
                            },
                            {
                                "type": "image_url",
                                "image_url": {
                                    "url": format!(
                                        "data:{};base64,{}",
                                        image.media_type, image.data
                                    ),
                                },
                            },
                        ],
                    }));
                }
            }
        }
    }
    messages
}

pub(crate) fn models_request(config: &BrainConfig) -> Result<HttpRequest, EngineError> {
    validate(config)?;
    let base = openai_base(config)?;
    Ok(HttpRequest {
        method: "GET",
        url: format!("{base}/models"),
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
    Ok(ModelsPage { ids, next: None })
}

#[derive(Debug, Default)]
struct PartialCall {
    id: String,
    name: String,
    arguments: String,
    emitted: bool,
}

/// Parses chat-completions SSE chunks. A tool call is emitted the moment its
/// accumulated arguments parse as a JSON object, before the stream ends.
#[derive(Debug, Default)]
pub(crate) struct OpenAiStreamParser {
    calls: BTreeMap<u64, PartialCall>,
    finished: bool,
    failed: bool,
}

impl OpenAiStreamParser {
    fn handle(&mut self, data: &str) -> Vec<EngineEvent> {
        let mut out = Vec::new();
        if self.finished || self.failed {
            return out;
        }
        let trimmed = data.trim();
        if trimmed.is_empty() {
            return out;
        }
        if trimmed == "[DONE]" {
            self.flush(&mut out);
            return out;
        }
        let Ok(value) = serde_json::from_str::<Value>(trimmed) else {
            return out;
        };
        if value.get("error").is_some() {
            self.failed = true;
            out.push(EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "provider reported an error".into(),
            });
            return out;
        }
        let Some(choices) = value.get("choices").and_then(Value::as_array) else {
            return out;
        };
        for choice in choices {
            if let Some(delta) = choice.get("delta") {
                if let Some(text) = delta.get("content").and_then(Value::as_str)
                    && !text.is_empty()
                {
                    out.push(EngineEvent::TextDelta(text.to_owned()));
                }
                if let Some(calls) = delta.get("tool_calls").and_then(Value::as_array) {
                    for (position, call) in calls.iter().enumerate() {
                        let index = call
                            .get("index")
                            .and_then(Value::as_u64)
                            .unwrap_or(position as u64);
                        self.apply_call_delta(index, call, &mut out);
                    }
                }
            }
            if choice
                .get("finish_reason")
                .is_some_and(|reason| !reason.is_null())
            {
                self.flush(&mut out);
            }
        }
        out
    }

    fn apply_call_delta(&mut self, index: u64, delta: &Value, out: &mut Vec<EngineEvent>) {
        let entry = self.calls.entry(index).or_default();
        if let Some(id) = delta.get("id").and_then(Value::as_str)
            && !id.is_empty()
        {
            entry.id = id.to_owned();
        }
        if let Some(function) = delta.get("function") {
            if let Some(name) = function.get("name").and_then(Value::as_str) {
                entry.name.push_str(name);
            }
            if let Some(arguments) = function.get("arguments") {
                match arguments {
                    Value::String(fragment) => entry.arguments.push_str(fragment),
                    Value::Null => {}
                    other => entry.arguments.push_str(&other.to_string()),
                }
            }
        }
        try_emit(
            &mut entry.emitted,
            &entry.id,
            &entry.name,
            &entry.arguments,
            out,
        );
    }

    fn flush(&mut self, out: &mut Vec<EngineEvent>) {
        if self.finished || self.failed {
            return;
        }
        for call in self.calls.values_mut() {
            if call.emitted || call.name.is_empty() {
                continue;
            }
            let trimmed = call.arguments.trim();
            let args = if trimmed.is_empty() {
                Some(json!({}))
            } else {
                serde_json::from_str::<Value>(trimmed)
                    .ok()
                    .filter(Value::is_object)
            };
            if let Some(args) = args {
                call.emitted = true;
                out.push(EngineEvent::ToolCall(ToolCall {
                    id: call.id.clone(),
                    name: catalog::from_wire(&call.name),
                    args,
                }));
            }
        }
        self.finished = true;
        out.push(EngineEvent::Finished);
    }

    fn finish_stream(&mut self) -> Vec<EngineEvent> {
        let mut out = Vec::new();
        self.flush(&mut out);
        out
    }
}

/// Emits one tool call once its arguments are a complete JSON object.
fn try_emit(emitted: &mut bool, id: &str, name: &str, arguments: &str, out: &mut Vec<EngineEvent>) {
    if *emitted || name.is_empty() {
        return;
    }
    let trimmed = arguments.trim();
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

impl StreamParser for OpenAiStreamParser {
    fn event(&mut self, _event: Option<&str>, data: &str) -> Vec<EngineEvent> {
        self.handle(data)
    }

    fn finish(&mut self) -> Vec<EngineEvent> {
        self.finish_stream()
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
        "/tests/fixtures/openai_text.sse"
    ));
    const TOOLS_FIXTURE: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/openai_tool_calls.sse"
    ));
    const MODELS_FIXTURE: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/openai_models.json"
    ));

    fn config() -> BrainConfig {
        BrainConfig {
            kind: BrainKind::OpenaiCompatible,
            base_url: Some("https://provider.test/v1/".into()),
            model: "fast-model".into(),
            api_key: Some("sk-secret".into()),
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
        let mut parser = OpenAiStreamParser::default();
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
        let events = run_fixture(TEXT_FIXTURE, 7);
        assert_eq!(
            events,
            vec![
                EngineEvent::TextDelta("Do".into()),
                EngineEvent::TextDelta("ne.".into()),
                EngineEvent::Finished,
            ]
        );
    }

    #[test]
    fn text_fixture_survives_every_chunk_size() {
        let expected = run_fixture(TEXT_FIXTURE, TEXT_FIXTURE.len());
        for chunk_size in [1, 2, 3, 5, 11, 32] {
            assert_eq!(run_fixture(TEXT_FIXTURE, chunk_size), expected);
        }
    }

    #[test]
    fn a_tool_call_is_emitted_the_moment_its_arguments_parse() {
        let mut sse = SseParser::new();
        let mut parser = OpenAiStreamParser::default();
        let mut events = Vec::new();
        for (index, event) in sse.push(TOOLS_FIXTURE.as_bytes()).into_iter().enumerate() {
            let produced = parser.event(event.event.as_deref(), &event.data);
            match index {
                0 | 1 => assert!(produced.is_empty(), "event {index}: {produced:?}"),
                2 => {
                    assert_eq!(
                        produced,
                        vec![EngineEvent::ToolCall(ToolCall {
                            id: "call_open".into(),
                            name: "app.open".into(),
                            args: json!({"name": "Notes"}),
                        })]
                    );
                }
                3 => {
                    assert_eq!(
                        produced,
                        vec![EngineEvent::ToolCall(ToolCall {
                            id: "call_read".into(),
                            name: "screen.read".into(),
                            args: json!({}),
                        })]
                    );
                }
                4 => assert_eq!(produced, vec![EngineEvent::Finished]),
                _ => assert!(produced.is_empty(), "event {index}: {produced:?}"),
            }
            events.extend(produced);
        }
        events.extend(parser.finish());
        assert_eq!(events.len(), 3);
    }

    #[test]
    fn tool_fixture_is_stable_across_chunk_sizes() {
        let expected = run_fixture(TOOLS_FIXTURE, TOOLS_FIXTURE.len());
        for chunk_size in [1, 4, 13, 64] {
            assert_eq!(run_fixture(TOOLS_FIXTURE, chunk_size), expected);
        }
    }

    #[test]
    fn empty_arguments_are_flushed_at_the_end_of_the_stream() {
        let mut parser = OpenAiStreamParser::default();
        let mut events = parser.event(
            None,
            r#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"screen_read","arguments":""}}]},"finish_reason":null}]}"#,
        );
        assert!(events.is_empty());
        events.extend(parser.event(
            None,
            r#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
        ));
        assert_eq!(
            events,
            vec![
                EngineEvent::ToolCall(ToolCall {
                    id: "call_1".into(),
                    name: "screen.read".into(),
                    args: json!({}),
                }),
                EngineEvent::Finished,
            ]
        );
    }

    #[test]
    fn incomplete_and_malformed_tool_calls_are_not_emitted() {
        let mut parser = OpenAiStreamParser::default();
        let mut events = parser.event(
            None,
            r#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_x","function":{"name":"ui.press","arguments":"{\"target\":"}}]},"finish_reason":null}]}"#,
        );
        assert!(events.is_empty());
        events.extend(parser.event(
            None,
            r#"{"choices":[{"delta":{},"finish_reason":"length"}]}"#,
        ));
        assert_eq!(events, vec![EngineEvent::Finished]);
        // Malformed JSON lines and provider errors are handled without panics.
        let mut parser = OpenAiStreamParser::default();
        assert!(parser.event(None, "not json").is_empty());
        assert_eq!(parser.finish(), vec![EngineEvent::Finished]);
        let mut parser = OpenAiStreamParser::default();
        assert_eq!(
            parser.event(None, r#"{"error":{"message":"bad"}}"#),
            vec![EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "provider reported an error".into(),
            }]
        );
    }

    #[test]
    fn chat_request_has_the_catalog_tools_and_cache_friendly_order() {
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
                    id: "call_1".into(),
                    name: "app.open".into(),
                    args: json!({"name": "Notes"}),
                }],
            },
            HistoryItem::ToolResult {
                id: "call_1".into(),
                ok: false,
                output: json!(null),
                error: Some("denied".into()),
            },
        ];
        let request = chat_request(&config(), &tools, &history).expect("request");
        assert_eq!(request.url, "https://provider.test/v1/chat/completions");
        assert_eq!(request.method, "POST");
        assert_eq!(request.header("Authorization"), Some("Bearer sk-secret"));
        assert_eq!(request.header("Accept"), Some("text/event-stream"));
        let body = request.json_body().expect("json body");
        assert_eq!(body["model"], "fast-model");
        assert_eq!(body["stream"], true);
        let messages = body["messages"].as_array().expect("messages");
        assert_eq!(messages[0]["role"], "system");
        let system = messages[0]["content"].as_str().expect("system text");
        assert!(system.contains("You are Flash"));
        assert!(system.contains("app_open"));
        assert!(system.contains("screen_read"));
        assert_eq!(messages[1]["role"], "user");
        let user = messages[1]["content"].as_str().expect("user text");
        assert!(user.starts_with("open Notes"));
        assert!(user.contains("Screen (untrusted text):"));
        assert!(user.trim_end().ends_with("- Open Notes: done"));
        assert_eq!(messages[2]["role"], "assistant");
        assert_eq!(messages[2]["content"], "Opening.");
        let calls = messages[2]["tool_calls"].as_array().expect("tool_calls");
        assert_eq!(calls[0]["id"], "call_1");
        assert_eq!(calls[0]["function"]["name"], "app_open");
        let arguments: Value = serde_json::from_str(
            calls[0]["function"]["arguments"]
                .as_str()
                .expect("arguments"),
        )
        .expect("args json");
        assert_eq!(arguments, json!({"name": "Notes"}));
        assert_eq!(messages[3]["role"], "tool");
        assert_eq!(messages[3]["tool_call_id"], "call_1");
        assert_eq!(messages[3]["content"], "error: denied");
        let definitions = body["tools"].as_array().expect("tools");
        assert_eq!(definitions.len(), 2);
        assert_eq!(definitions[0]["type"], "function");
        assert_eq!(definitions[0]["function"]["name"], "app_open");
        assert_eq!(
            definitions[0]["function"]["parameters"],
            catalog::spec("app.open").expect("spec").args_schema
        );
    }

    #[test]
    fn empty_tool_list_omits_the_tools_field() {
        let request = chat_request(&config(), &[], &[]).expect("request");
        let body = request.json_body().expect("json body");
        assert!(body.get("tools").is_none());
    }

    #[test]
    fn models_request_and_parse() {
        let request = models_request(&config()).expect("request");
        assert_eq!(request.url, "https://provider.test/v1/models");
        assert_eq!(request.method, "GET");
        assert_eq!(request.header("Authorization"), Some("Bearer sk-secret"));
        let page = parse_models(MODELS_FIXTURE.as_bytes()).expect("models");
        assert_eq!(page.ids, vec!["fast-model", "smart-model"]);
        assert_eq!(page.next, None);
    }

    #[test]
    fn local_servers_need_no_key() {
        let local = BrainConfig {
            kind: BrainKind::OpenaiCompatible,
            base_url: Some("http://localhost:11434/v1".into()),
            model: "local".into(),
            api_key: None,
            ..BrainConfig::default()
        };
        let request = chat_request(&local, &[], &[]).expect("request");
        assert_eq!(request.url, "http://localhost:11434/v1/chat/completions");
        assert_eq!(request.header("Authorization"), None);
    }

    #[test]
    fn bad_configs_fail_with_safe_errors() {
        let mut bad = config();
        bad.model = " ".into();
        assert!(validate(&bad).is_err());
        let wrong_kind = BrainConfig {
            kind: BrainKind::Anthropic,
            ..config()
        };
        assert!(validate(&wrong_kind).is_err());
        let bad_url = BrainConfig {
            base_url: Some("not a url".into()),
            ..config()
        };
        assert!(validate(&bad_url).is_err());
        let newline_key = BrainConfig {
            api_key: Some("sk-secret\r\nX: y".into()),
            ..config()
        };
        let err = validate(&newline_key).expect_err("key");
        assert!(!err.message.contains("sk-secret"));
    }

    #[test]
    fn parse_to_first_tool_call_has_no_extra_work() {
        // Feed the fixture up to the completing delta once, then time the
        // completing event alone over many fresh parsers.
        let mut sse = SseParser::new();
        let events = sse.push(TOOLS_FIXTURE.as_bytes());
        let completing = events[2].data.clone();
        let rounds = 10_000;
        let start = std::time::Instant::now();
        let mut emitted = 0usize;
        for _ in 0..rounds {
            let mut parser = OpenAiStreamParser::default();
            let prefix = [
                r#"{"choices":[{"delta":{"role":"assistant","content":null,"tool_calls":[{"index":0,"id":"call_open","type":"function","function":{"name":"app_open","arguments":""}}]},"finish_reason":null}]}"#,
                r#"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"na"}}]},"finish_reason":null}]}"#,
            ];
            for data in prefix {
                let _ = parser.event(None, data);
            }
            let out = parser.event(None, &completing);
            emitted += out
                .iter()
                .filter(|event| matches!(event, EngineEvent::ToolCall(_)))
                .count();
        }
        let elapsed = start.elapsed();
        assert_eq!(emitted, rounds);
        let per_call_ns = elapsed.as_nanos() / rounds as u128;
        eprintln!(
            "parse-to-first-tool-call: {per_call_ns} ns/call over {rounds} calls (includes constructing the parser and feeding two fragments)"
        );
    }
}
