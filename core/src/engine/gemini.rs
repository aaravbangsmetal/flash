//! Gemini API text engine: streaming `generateContent` with function calls and
//! the key in the `x-goog-api-key` header so it never appears in a URL. The
//! request body and stream parser are shared with the Vertex adapter.

use crate::catalog::{self, ToolSpec};
use crate::engine::config::{api_key, check_header_value, encode_segment, validate_common};
use crate::engine::gemini_live::gemini_schema;
use crate::engine::http::{HttpRequest, Transport};
use crate::engine::stream::{
    EngineOptions, EngineWorker, HistoryItem, Provider, StreamParser, tool_result_content,
};
use crate::engine::{Engine, EngineError, EngineEvent, ToolOutcome, Turn};
use crate::prompt;
use crate::protocol::{BrainConfig, BrainKind, ErrorCode, ToolCall};
use serde_json::{Map, Value, json};
use std::collections::HashMap;
use std::sync::Arc;

const GEMINI_API_ROOT: &str = "https://generativelanguage.googleapis.com/v1beta";

pub struct Gemini {
    worker: EngineWorker,
}

impl Gemini {
    pub fn new() -> Self {
        Self::with_options(
            Arc::new(crate::engine::http::ReqwestTransport::new()),
            EngineOptions::default(),
        )
    }

    /// Test seam: a recorded transport and shortened timers.
    pub fn with_options(transport: Arc<dyn Transport>, options: EngineOptions) -> Self {
        Gemini {
            worker: EngineWorker::new(Box::new(GeminiProvider), transport, options),
        }
    }
}

impl Default for Gemini {
    fn default() -> Self {
        Self::new()
    }
}

impl Engine for Gemini {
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

struct GeminiProvider;

impl Provider for GeminiProvider {
    fn stream_request(
        &self,
        config: &BrainConfig,
        tools: &[ToolSpec],
        history: &[HistoryItem],
    ) -> Result<HttpRequest, EngineError> {
        stream_request(config, tools, history)
    }

    fn parser(&self) -> Box<dyn StreamParser> {
        Box::new(GeminiStreamParser::default())
    }
}

pub(crate) fn validate(config: &BrainConfig) -> Result<(), EngineError> {
    validate_common(config, BrainKind::Gemini)?;
    let key = api_key(config)?;
    check_header_value(key)?;
    Ok(())
}

/// `models/<id>` whether or not the user's model id already has the prefix.
pub(crate) fn model_resource(model: &str) -> String {
    let trimmed = model.trim();
    let name = trimmed.strip_prefix("models/").unwrap_or(trimmed);
    format!("models/{}", encode_segment(name))
}

fn stream_url(config: &BrainConfig) -> String {
    format!(
        "{GEMINI_API_ROOT}/{}:streamGenerateContent?alt=sse",
        model_resource(&config.model)
    )
}

pub(crate) fn stream_request(
    config: &BrainConfig,
    tools: &[ToolSpec],
    history: &[HistoryItem],
) -> Result<HttpRequest, EngineError> {
    validate(config)?;
    let key = api_key(config)?;
    let bytes = serde_json::to_vec(&gemini_body(tools, history))
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "could not encode request"))?;
    Ok(HttpRequest {
        method: "POST",
        url: stream_url(config),
        headers: vec![
            ("Content-Type".to_owned(), "application/json".to_owned()),
            ("Accept".to_owned(), "text/event-stream".to_owned()),
            ("x-goog-api-key".to_owned(), key.to_owned()),
        ],
        body: Some(bytes),
    })
}

/// The request body shared by Gemini API and Vertex AI.
pub(crate) fn gemini_body(tools: &[ToolSpec], history: &[HistoryItem]) -> Value {
    let mut body = Map::new();
    body.insert(
        "systemInstruction".into(),
        json!({"parts": [{"text": prompt::fixed_prefix(tools)}]}),
    );
    body.insert("contents".into(), Value::Array(render_contents(history)));
    if !tools.is_empty() {
        let declarations: Vec<Value> = tools
            .iter()
            .map(|spec| {
                json!({
                    "name": catalog::wire_name(spec.name),
                    "description": spec.description,
                    "parameters": gemini_schema(&spec.args_schema),
                })
            })
            .collect();
        body.insert(
            "tools".into(),
            json!([{"functionDeclarations": declarations}]),
        );
    }
    Value::Object(body)
}

fn render_contents(history: &[HistoryItem]) -> Vec<Value> {
    let mut contents: Vec<Value> = Vec::new();
    let mut names: HashMap<String, String> = HashMap::new();
    for item in history {
        match item {
            HistoryItem::User { text, context } => push_parts(
                &mut contents,
                "user",
                vec![json!({"text": prompt::user_content(text, context)})],
            ),
            HistoryItem::Assistant { text, tool_calls } => {
                let mut parts = Vec::new();
                if !text.is_empty() {
                    parts.push(json!({"text": text}));
                }
                for call in tool_calls {
                    let wire = catalog::wire_name(&call.name);
                    if !call.id.trim().is_empty() {
                        names.insert(call.id.clone(), wire.clone());
                    }
                    parts.push(json!({"functionCall": {"name": wire, "args": call.args}}));
                }
                if !parts.is_empty() {
                    push_parts(&mut contents, "model", parts);
                }
            }
            HistoryItem::ToolResult {
                id,
                ok,
                output,
                error,
            } => {
                let Some(name) = names.get(id) else {
                    continue;
                };
                let mut parts = vec![json!({
                    "functionResponse": {
                        "name": name,
                        "response": {"content": tool_result_content(*ok, output, error.as_deref())},
                    }
                })];
                if let Some(image) = prompt::tool_image(output) {
                    parts.push(json!({
                        "inlineData": {
                            "mimeType": image.media_type,
                            "data": image.data,
                        }
                    }));
                }
                push_parts(&mut contents, "user", parts);
            }
        }
    }
    contents
}

/// Adjacent parts with the same role share one content, as Gemini expects.
fn push_parts(contents: &mut Vec<Value>, role: &str, parts: Vec<Value>) {
    if parts.is_empty() {
        return;
    }
    if let Some(last) = contents.last_mut()
        && last.get("role").and_then(Value::as_str) == Some(role)
        && let Some(existing) = last.get_mut("parts").and_then(Value::as_array_mut)
    {
        existing.extend(parts);
        return;
    }
    contents.push(json!({"role": role, "parts": parts}));
}

/// Parses Gemini `streamGenerateContent` SSE events. A function call is
/// emitted as soon as its part arrives.
#[derive(Debug, Default)]
pub(crate) struct GeminiStreamParser {
    finished: bool,
    failed: bool,
    next_call: u64,
}

impl GeminiStreamParser {
    fn handle(&mut self, event_name: Option<&str>, data: &str) -> Vec<EngineEvent> {
        let mut out = Vec::new();
        if self.finished || self.failed {
            return out;
        }
        let trimmed = data.trim();
        if trimmed.is_empty() {
            return out;
        }
        if trimmed == "[DONE]" {
            self.finish_into(&mut out);
            return out;
        }
        let Ok(value) = serde_json::from_str::<Value>(trimmed) else {
            return out;
        };
        if event_name == Some("error") || value.get("error").is_some() {
            self.fail(&mut out, "provider reported an error");
            return out;
        }
        if value
            .get("promptFeedback")
            .and_then(|feedback| feedback.get("blockReason"))
            .is_some_and(|reason| !reason.is_null())
        {
            self.fail(&mut out, "provider blocked the request");
            return out;
        }
        let Some(candidates) = value.get("candidates").and_then(Value::as_array) else {
            return out;
        };
        for candidate in candidates {
            if let Some(parts) = candidate
                .get("content")
                .and_then(|content| content.get("parts"))
                .and_then(Value::as_array)
            {
                for part in parts {
                    if part.get("thought").and_then(Value::as_bool) == Some(true) {
                        continue;
                    }
                    if let Some(text) = part.get("text").and_then(Value::as_str)
                        && !text.is_empty()
                    {
                        out.push(EngineEvent::TextDelta(text.to_owned()));
                    }
                    if let Some(call) = part.get("functionCall") {
                        self.tool_call(call, &mut out);
                    }
                }
            }
            if candidate
                .get("finishReason")
                .is_some_and(|reason| !reason.is_null())
            {
                self.finish_into(&mut out);
            }
        }
        out
    }

    fn tool_call(&mut self, call: &Value, out: &mut Vec<EngineEvent>) {
        let Some(name) = call
            .get("name")
            .and_then(Value::as_str)
            .filter(|name| !name.is_empty())
        else {
            return;
        };
        let id = call
            .get("id")
            .and_then(Value::as_str)
            .filter(|id| !id.trim().is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| {
                self.next_call += 1;
                format!("gemini_call_{}", self.next_call)
            });
        let args = match call.get("args") {
            Some(Value::Object(map)) => Value::Object(map.clone()),
            Some(Value::String(text)) => serde_json::from_str::<Value>(text)
                .ok()
                .filter(Value::is_object)
                .unwrap_or_else(|| json!({})),
            _ => json!({}),
        };
        out.push(EngineEvent::ToolCall(ToolCall {
            id,
            name: catalog::from_wire(name),
            args,
        }));
    }

    fn fail(&mut self, out: &mut Vec<EngineEvent>, message: &str) {
        if self.finished || self.failed {
            return;
        }
        self.failed = true;
        out.push(EngineEvent::Failed {
            code: ErrorCode::BrainFailed,
            message: message.to_owned(),
        });
    }

    fn finish_into(&mut self, out: &mut Vec<EngineEvent>) {
        if self.finished || self.failed {
            return;
        }
        self.finished = true;
        out.push(EngineEvent::Finished);
    }

    fn finish_stream(&mut self) -> Vec<EngineEvent> {
        let mut out = Vec::new();
        self.finish_into(&mut out);
        out
    }
}

impl StreamParser for GeminiStreamParser {
    fn event(&mut self, event: Option<&str>, data: &str) -> Vec<EngineEvent> {
        self.handle(event, data)
    }

    fn finish(&mut self) -> Vec<EngineEvent> {
        self.finish_stream()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::sse::SseParser;
    use crate::prompt::{RecentStep, TurnContext};
    use crate::protocol::StepStatus;

    const TEXT_FIXTURE: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/gemini_text.sse"
    ));
    const TOOLS_FIXTURE: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/gemini_tool_calls.sse"
    ));

    fn config() -> BrainConfig {
        BrainConfig {
            kind: BrainKind::Gemini,
            model: "gemini-test".into(),
            api_key: Some("AIza-secret".into()),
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
        let mut parser = GeminiStreamParser::default();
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
        let expected = run_fixture(TEXT_FIXTURE, TEXT_FIXTURE.len());
        for chunk_size in [1, 2, 3, 5, 11, 64] {
            assert_eq!(run_fixture(TEXT_FIXTURE, chunk_size), expected);
        }
    }

    #[test]
    fn tool_fixture_emits_text_and_tool_calls_then_finishes() {
        let events = run_fixture(TOOLS_FIXTURE, 5);
        assert_eq!(
            events,
            vec![
                EngineEvent::TextDelta("Opening.".into()),
                EngineEvent::ToolCall(ToolCall {
                    id: "gemini_call_1".into(),
                    name: "app.open".into(),
                    args: json!({"name": "Notes"}),
                }),
                EngineEvent::ToolCall(ToolCall {
                    id: "gemini_call_2".into(),
                    name: "screen.read".into(),
                    args: json!({}),
                }),
                EngineEvent::Finished,
            ]
        );
        let expected = run_fixture(TOOLS_FIXTURE, TOOLS_FIXTURE.len());
        for chunk_size in [1, 3, 13, 64] {
            assert_eq!(run_fixture(TOOLS_FIXTURE, chunk_size), expected);
        }
    }

    #[test]
    fn thought_parts_are_ignored_and_provider_errors_fail_safely() {
        let mut parser = GeminiStreamParser::default();
        let events = parser.event(
            None,
            r#"{"candidates":[{"content":{"role":"model","parts":[{"text":"hidden","thought":true},{"text":"Shown."}]}}]}"#,
        );
        assert_eq!(events, vec![EngineEvent::TextDelta("Shown.".into())]);

        let failed = parser.event(
            None,
            r#"{"error":{"code":400,"message":"API key AIza-secret not valid"}}"#,
        );
        assert_eq!(
            failed,
            vec![EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "provider reported an error".into(),
            }]
        );
        let mut parser = GeminiStreamParser::default();
        let blocked = parser.event(None, r#"{"promptFeedback":{"blockReason":"SAFETY"}}"#);
        assert_eq!(
            blocked,
            vec![EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "provider blocked the request".into(),
            }]
        );
    }

    #[test]
    fn a_function_call_id_is_kept_when_the_provider_sends_one() {
        let mut parser = GeminiStreamParser::default();
        let events = parser.event(
            None,
            r##"{"candidates":[{"content":{"parts":[{"functionCall":{"id":"fc_1","name":"ui_press","args":"{\"target\":\"#2\"}"}}]}}]}"##,
        );
        assert_eq!(
            events,
            vec![EngineEvent::ToolCall(ToolCall {
                id: "fc_1".into(),
                name: "ui.press".into(),
                args: json!({"target": "#2"}),
            })]
        );
    }

    #[test]
    fn stream_request_keeps_the_key_out_of_the_url_and_carries_tools() {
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
                ok: true,
                output: json!(null),
                error: None,
            },
        ];
        let request = stream_request(&config(), &tools(), &history).expect("request");
        assert_eq!(
            request.url,
            "https://generativelanguage.googleapis.com/v1beta/models/gemini-test:streamGenerateContent?alt=sse"
        );
        assert_eq!(request.method, "POST");
        assert_eq!(request.header("x-goog-api-key"), Some("AIza-secret"));
        assert!(!request.url.contains("AIza-secret"));
        let body = request.json_body().expect("json body");
        let system = body["systemInstruction"]["parts"][0]["text"]
            .as_str()
            .expect("system");
        assert!(system.contains("You are Flash"));
        assert!(system.contains("app_open"));
        let contents = body["contents"].as_array().expect("contents");
        assert_eq!(contents.len(), 3);
        assert_eq!(contents[0]["role"], "user");
        let user = contents[0]["parts"][0]["text"].as_str().expect("user text");
        assert!(user.starts_with("open Notes"));
        assert!(user.contains("Screen (untrusted text):"));
        assert_eq!(contents[1]["role"], "model");
        assert_eq!(contents[1]["parts"][0]["text"], "Opening.");
        assert_eq!(contents[1]["parts"][1]["functionCall"]["name"], "app_open");
        assert_eq!(
            contents[1]["parts"][1]["functionCall"]["args"],
            json!({"name": "Notes"})
        );
        assert_eq!(contents[2]["role"], "user");
        assert_eq!(
            contents[2]["parts"][0]["functionResponse"]["name"],
            "app_open"
        );
        assert_eq!(
            contents[2]["parts"][0]["functionResponse"]["response"]["content"],
            "ok"
        );
        let declarations = body["tools"][0]["functionDeclarations"]
            .as_array()
            .expect("declarations");
        assert_eq!(declarations.len(), 2);
        assert_eq!(declarations[0]["name"], "app_open");
        assert_eq!(
            declarations[0]["parameters"],
            gemini_schema(&catalog::spec("app.open").expect("spec").args_schema)
        );
    }

    #[test]
    fn a_models_prefix_is_not_repeated() {
        let config = BrainConfig {
            model: "models/gemini-test".into(),
            ..config()
        };
        let request = stream_request(&config, &[], &[]).expect("request");
        assert_eq!(
            request.url,
            "https://generativelanguage.googleapis.com/v1beta/models/gemini-test:streamGenerateContent?alt=sse"
        );
    }

    #[test]
    fn bad_configs_fail_with_safe_errors() {
        let missing_key = BrainConfig {
            api_key: None,
            ..config()
        };
        let err = validate(&missing_key).expect_err("key");
        assert!(!err.message.contains("AIza-secret"));
        let newline = BrainConfig {
            api_key: Some("AIza-secret\r\nX: y".into()),
            ..config()
        };
        assert!(validate(&newline).is_err());
        let no_model = BrainConfig {
            model: " ".into(),
            ..config()
        };
        assert!(validate(&no_model).is_err());
        let wrong = BrainConfig {
            kind: BrainKind::GeminiLive,
            ..config()
        };
        assert!(validate(&wrong).is_err());
    }
}
