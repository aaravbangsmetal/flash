//! OpenAI Realtime engine: a WebSocket session that takes microphone audio,
//! speaks PCM audio back and calls the catalog's tools mid-speech. Keys travel
//! in the `Authorization` header and never in the URL.

use crate::catalog::{self, ToolSpec};
use crate::engine::config::{api_key, validate_common};
use crate::engine::live::{LiveOptions, LiveProtocol, LiveWorker};
use crate::engine::stream::{Waker, header_value_is_safe, tool_result_content};
use crate::engine::ws::{Connector, TungsteniteConnector, WsRequest};
use crate::engine::{Engine, EngineError, EngineEvent, ToolOutcome, Turn};
use crate::prompt;
use crate::protocol::{BrainConfig, BrainKind, ErrorCode, ToolCall};
use serde_json::{Map, Value, json};
use std::collections::HashSet;
use std::sync::Arc;
use std::sync::mpsc::Receiver;

const REALTIME_URL: &str = "wss://api.openai.com/v1/realtime";
/// The Realtime API's PCM16 input and output rate.
pub const AUDIO_RATE: u32 = 24_000;

pub struct OpenAiRealtime {
    worker: LiveWorker,
}

impl OpenAiRealtime {
    pub fn new() -> Self {
        Self::with_connector(
            Arc::new(TungsteniteConnector::new()),
            LiveOptions::default(),
        )
    }

    /// Test seam: a recorded WebSocket connector and shortened timers.
    pub fn with_connector(connector: Arc<dyn Connector>, options: LiveOptions) -> Self {
        OpenAiRealtime {
            worker: LiveWorker::new(Box::new(OpenAiProtocol::default()), connector, options),
        }
    }
}

impl Default for OpenAiRealtime {
    fn default() -> Self {
        Self::new()
    }
}

impl Engine for OpenAiRealtime {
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

    fn events(&self) -> &Receiver<EngineEvent> {
        self.worker.events()
    }

    fn audio(&mut self, pcm16: &str, rate: u32) {
        self.worker.audio(pcm16.to_owned(), rate);
    }

    fn on_tool_result(&mut self, outcome: &ToolOutcome) {
        self.worker.tool_result(outcome.clone());
    }

    fn set_waker(&mut self, waker: Waker) {
        self.worker.set_waker(waker);
    }

    fn takes_audio(&self) -> bool {
        true
    }
}

pub(crate) fn validate(config: &BrainConfig) -> Result<(), EngineError> {
    validate_common(config, BrainKind::OpenaiRealtime)?;
    let key = api_key(config)?;
    if !header_value_is_safe(key) {
        return Err(EngineError::new(ErrorCode::BrainFailed, "invalid API key"));
    }
    Ok(())
}

pub(crate) fn realtime_request(
    config: &BrainConfig,
    _tools: &[ToolSpec],
) -> Result<WsRequest, EngineError> {
    validate(config)?;
    let key = api_key(config)?;
    let mut url = reqwest::Url::parse(REALTIME_URL)
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "invalid URL"))?;
    url.query_pairs_mut()
        .append_pair("model", config.model.trim());
    Ok(WsRequest {
        url: url.into(),
        headers: vec![("Authorization".to_owned(), format!("Bearer {key}"))],
    })
}

/// The first event of every connection: instructions, audio format, server
/// voice activity and the catalog's tools.
pub(crate) fn session_update(tools: &[ToolSpec]) -> Value {
    let mut session = Map::new();
    session.insert("type".into(), json!("realtime"));
    session.insert("instructions".into(), json!(prompt::fixed_prefix(tools)));
    session.insert("output_modalities".into(), json!(["audio"]));
    session.insert(
        "audio".into(),
        json!({
            "input": {
                "format": {"type": "audio/pcm", "rate": AUDIO_RATE},
                "turn_detection": {"type": "server_vad"}
            },
            "output": {
                "format": {"type": "audio/pcm", "rate": AUDIO_RATE}
            }
        }),
    );
    if !tools.is_empty() {
        let definitions: Vec<Value> = tools
            .iter()
            .map(|spec| {
                json!({
                    "type": "function",
                    "name": catalog::wire_name(spec.name),
                    "description": spec.description,
                    "parameters": spec.args_schema,
                })
            })
            .collect();
        session.insert("tools".into(), Value::Array(definitions));
        session.insert("tool_choice".into(), json!("auto"));
    }
    json!({"type": "session.update", "session": Value::Object(session)})
}

fn user_message(text: &str) -> Value {
    json!({
        "type": "conversation.item.create",
        "item": {
            "type": "message",
            "role": "user",
            "content": [{"type": "input_text", "text": text}]
        }
    })
}

#[derive(Default)]
struct PartialCall {
    item_id: String,
    call_id: String,
    name: String,
    arguments: String,
    emitted: bool,
}

#[derive(Default)]
pub(crate) struct OpenAiProtocol {
    ready: bool,
    /// True between `response.created` and `response.done`.
    active: bool,
    /// The current response's id, when the provider gave one.
    current: Option<String>,
    /// Responses cancelled by a user interrupt, so their late events are
    /// dropped instead of ending or speaking into the next turn.
    cancelled: HashSet<String>,
    cancel_unnamed: bool,
    calls: Vec<PartialCall>,
    next_call: u64,
}

impl LiveProtocol for OpenAiProtocol {
    fn reset(&mut self) {
        self.ready = false;
        self.active = false;
        self.current = None;
        self.cancelled.clear();
        self.cancel_unnamed = false;
        self.calls.clear();
    }

    fn request(&self, config: &BrainConfig, tools: &[ToolSpec]) -> Result<WsRequest, EngineError> {
        realtime_request(config, tools)
    }

    fn setup(&mut self, _config: &BrainConfig, tools: &[ToolSpec]) -> Vec<Value> {
        vec![session_update(tools)]
    }

    fn input_rate(&self) -> u32 {
        AUDIO_RATE
    }

    fn audio(&mut self, pcm16_base64: &str) -> Vec<Value> {
        vec![json!({
            "type": "input_audio_buffer.append",
            "audio": pcm16_base64
        })]
    }

    fn text(&mut self, turn: &Turn) -> Vec<Value> {
        let mut messages = Vec::new();
        if self.active {
            messages.extend(self.cancel());
        }
        messages.push(user_message(&prompt::user_content(
            &turn.text,
            &turn.context,
        )));
        messages.push(json!({"type": "response.create"}));
        messages
    }

    fn tool_results(&mut self, outcomes: &[ToolOutcome]) -> Vec<Value> {
        let mut messages: Vec<Value> = Vec::new();
        for outcome in outcomes {
            let output = tool_result_content(outcome.ok, &outcome.output, outcome.error.as_deref());
            messages.push(json!({
                "type": "conversation.item.create",
                "item": {
                    "type": "function_call_output",
                    "call_id": outcome.id,
                    "output": output
                }
            }));
            // A screen.shot result carries an image. Realtime takes the pixels
            // as a user message with input_image; the tool output text stays
            // clean of the base64 payload.
            if let Some(shot) = outcome.output.get(prompt::SCREENSHOT_KEY)
                && let (Some(media), Some(data)) = (
                    shot.get("media_type").and_then(Value::as_str),
                    shot.get("data").and_then(Value::as_str),
                )
                && media.starts_with("image/")
                && !data.is_empty()
            {
                messages.push(json!({
                    "type": "conversation.item.create",
                    "item": {
                        "type": "message",
                        "role": "user",
                        "content": [
                            {"type": "input_text", "text": "Screenshot of the screen after the tool call:"},
                            {"type": "input_image", "image_url": format!("data:{media};base64,{data}")}
                        ]
                    }
                }));
            }
        }
        messages.push(json!({"type": "response.create"}));
        messages
    }

    fn cancel(&mut self) -> Vec<Value> {
        self.calls.clear();
        if !self.active {
            return Vec::new();
        }
        self.active = false;
        match self.current.take() {
            Some(id) => {
                self.cancelled.insert(id);
            }
            None => self.cancel_unnamed = true,
        }
        vec![json!({"type": "response.cancel"})]
    }

    fn server(&mut self, text: &str) -> Vec<EngineEvent> {
        let mut out = Vec::new();
        let Ok(value) = serde_json::from_str::<Value>(text) else {
            return out;
        };
        let Some(kind) = value.get("type").and_then(Value::as_str) else {
            return out;
        };
        match kind {
            "session.created" | "session.updated" => {
                self.ready = true;
            }
            "response.created" => {
                let id = value
                    .pointer("/response/id")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                self.current = (!id.is_empty()).then_some(id);
                self.active = true;
                self.cancel_unnamed = false;
                self.calls.clear();
            }
            // Captions for the spoken answer, so the notch shows its text.
            "response.output_audio_transcript.delta" | "response.audio_transcript.delta" => {
                if self.is_cancelled(&value) {
                    return out;
                }
                if let Some(delta) = value.get("delta").and_then(Value::as_str)
                    && !delta.is_empty()
                {
                    out.push(EngineEvent::TextDelta(delta.to_owned()));
                }
            }
            // GA name, plus the earlier preview alias.
            "response.output_audio.delta" | "response.audio.delta" => {
                if self.is_cancelled(&value) {
                    return out;
                }
                if let Some(delta) = value.get("delta").and_then(Value::as_str)
                    && !delta.is_empty()
                {
                    out.push(EngineEvent::Audio {
                        pcm16: delta.to_owned(),
                        rate: AUDIO_RATE,
                    });
                }
            }
            "response.output_item.added" => {
                if let Some(item) = value.get("item")
                    && item.get("type").and_then(Value::as_str) == Some("function_call")
                {
                    self.track_call(item);
                }
            }
            "response.function_call_arguments.delta" => {
                if self.is_cancelled(&value) {
                    return out;
                }
                let item_id = value.get("item_id").and_then(Value::as_str).unwrap_or("");
                let call_id = value.get("call_id").and_then(Value::as_str).unwrap_or("");
                let delta = value.get("delta").and_then(Value::as_str).unwrap_or("");
                let index = self.call_slot(item_id, call_id);
                self.calls[index].arguments.push_str(delta);
            }
            "response.function_call_arguments.done" => {
                if self.is_cancelled(&value) {
                    return out;
                }
                let item_id = value.get("item_id").and_then(Value::as_str).unwrap_or("");
                let call_id = value.get("call_id").and_then(Value::as_str).unwrap_or("");
                let index = self.call_slot(item_id, call_id);
                {
                    let call = &mut self.calls[index];
                    if let Some(id) = value.get("call_id").and_then(Value::as_str)
                        && !id.is_empty()
                    {
                        call.call_id = id.to_owned();
                    }
                    if let Some(name) = value.get("name").and_then(Value::as_str)
                        && !name.is_empty()
                    {
                        call.name = name.to_owned();
                    }
                    if let Some(arguments) = value.get("arguments").and_then(Value::as_str) {
                        call.arguments = arguments.to_owned();
                    }
                }
                self.emit_call(index, &mut out);
            }
            "response.output_item.done" => {
                if self.is_cancelled(&value) {
                    return out;
                }
                if let Some(item) = value.get("item")
                    && item.get("type").and_then(Value::as_str) == Some("function_call")
                {
                    let index = self.track_call(item);
                    if let Some(arguments) = item.get("arguments").and_then(Value::as_str) {
                        self.calls[index].arguments = arguments.to_owned();
                    }
                    if let Some(name) = item.get("name").and_then(Value::as_str)
                        && !name.is_empty()
                    {
                        self.calls[index].name = name.to_owned();
                    }
                    self.emit_call(index, &mut out);
                }
            }
            "response.done" => {
                let id = value
                    .pointer("/response/id")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                if self.cancelled.remove(&id) || self.cancel_unnamed {
                    self.cancel_unnamed = false;
                    return out;
                }
                let is_current = match &self.current {
                    Some(current) => current == &id,
                    None => true,
                };
                if !is_current {
                    return out;
                }
                let status = value
                    .pointer("/response/status")
                    .and_then(Value::as_str)
                    .unwrap_or("completed");
                if status != "failed"
                    && let Some(items) = value.pointer("/response/output").and_then(Value::as_array)
                {
                    for item in items {
                        if item.get("type").and_then(Value::as_str) != Some("function_call") {
                            continue;
                        }
                        let index = self.track_call(item);
                        if let Some(arguments) = item.get("arguments").and_then(Value::as_str) {
                            self.calls[index].arguments = arguments.to_owned();
                        }
                        if let Some(name) = item.get("name").and_then(Value::as_str)
                            && !name.is_empty()
                        {
                            self.calls[index].name = name.to_owned();
                        }
                        self.emit_call(index, &mut out);
                    }
                }
                self.active = false;
                self.current = None;
                self.calls.clear();
                match status {
                    "failed" => out.push(EngineEvent::Failed {
                        code: ErrorCode::BrainFailed,
                        message: "provider reported an error".into(),
                    }),
                    _ => out.push(EngineEvent::Finished),
                }
            }
            "error" => out.push(EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "provider reported an error".into(),
            }),
            _ => {}
        }
        out
    }

    fn ready(&self) -> bool {
        self.ready
    }
}

impl OpenAiProtocol {
    fn is_cancelled(&self, value: &Value) -> bool {
        if self.cancel_unnamed {
            return true;
        }
        if self.cancelled.is_empty() {
            return false;
        }
        if let Some(id) = value.get("response_id").and_then(Value::as_str)
            && !id.is_empty()
        {
            return self.cancelled.contains(id);
        }
        match &self.current {
            Some(id) => self.cancelled.contains(id),
            None => true,
        }
    }

    fn track_call(&mut self, item: &Value) -> usize {
        let item_id = item.get("id").and_then(Value::as_str).unwrap_or("");
        let call_id = item.get("call_id").and_then(Value::as_str).unwrap_or("");
        if let Some(index) = self.calls.iter().position(|call| {
            (!item_id.is_empty() && call.item_id == item_id)
                || (!call_id.is_empty() && call.call_id == call_id)
        }) {
            let call = &mut self.calls[index];
            if call.item_id.is_empty() && !item_id.is_empty() {
                call.item_id = item_id.to_owned();
            }
            if call.call_id.is_empty() && !call_id.is_empty() {
                call.call_id = call_id.to_owned();
            }
            if call.name.is_empty()
                && let Some(name) = item.get("name").and_then(Value::as_str)
            {
                call.name = name.to_owned();
            }
            return index;
        }
        self.calls.push(PartialCall {
            item_id: item_id.to_owned(),
            call_id: call_id.to_owned(),
            name: item
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned(),
            arguments: item
                .get("arguments")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned(),
            emitted: false,
        });
        self.calls.len() - 1
    }

    fn call_slot(&mut self, item_id: &str, call_id: &str) -> usize {
        if let Some(index) = self.calls.iter().position(|call| {
            (!item_id.is_empty() && call.item_id == item_id)
                || (!call_id.is_empty() && call.call_id == call_id)
                || (item_id.is_empty() && call_id.is_empty() && !call.emitted)
        }) {
            return index;
        }
        self.calls.push(PartialCall {
            item_id: item_id.to_owned(),
            call_id: call_id.to_owned(),
            ..PartialCall::default()
        });
        self.calls.len() - 1
    }

    fn emit_call(&mut self, index: usize, out: &mut Vec<EngineEvent>) {
        let call = &mut self.calls[index];
        if call.emitted || call.name.is_empty() {
            return;
        }
        let trimmed = call.arguments.trim();
        let args = if trimmed.is_empty() {
            Some(json!({}))
        } else {
            serde_json::from_str::<Value>(trimmed)
                .ok()
                .filter(Value::is_object)
        };
        let Some(args) = args else {
            return;
        };
        call.emitted = true;
        let id = if call.call_id.trim().is_empty() {
            self.next_call += 1;
            format!("call_{}", self.next_call)
        } else {
            call.call_id.clone()
        };
        let name = catalog::from_wire(&call.name);
        out.push(EngineEvent::ToolCall(ToolCall { id, name, args }));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::BrainKind;

    fn config() -> BrainConfig {
        BrainConfig {
            kind: BrainKind::OpenaiRealtime,
            base_url: None,
            model: "realtime-test".into(),
            api_key: Some("sk-secret".into()),
            ..BrainConfig::default()
        }
    }

    fn tools() -> Vec<ToolSpec> {
        vec![
            catalog::spec("app.open").expect("app.open").clone(),
            catalog::spec("ui.press").expect("ui.press").clone(),
        ]
    }

    fn feed(protocol: &mut OpenAiProtocol, fixture: &str) -> Vec<EngineEvent> {
        let mut events = Vec::new();
        for line in fixture
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty())
        {
            events.extend(protocol.server(line));
        }
        events
    }

    const AUDIO: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/openai_realtime_audio.jsonl"
    ));
    const TOOL: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/openai_realtime_tool.jsonl"
    ));
    const CANCELLED: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/openai_realtime_cancel.jsonl"
    ));
    const FOLLOW_UP: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/openai_realtime_follow_up.jsonl"
    ));

    #[test]
    fn request_uses_the_realtime_endpoint_and_a_header_key() {
        let request = realtime_request(&config(), &tools()).expect("request");
        assert_eq!(
            request.url,
            "wss://api.openai.com/v1/realtime?model=realtime-test"
        );
        assert_eq!(request.header("Authorization"), Some("Bearer sk-secret"));
        assert!(!request.url.contains("sk-secret"));
        let printed = format!("{request:?}");
        assert!(!printed.contains("sk-secret"));
        assert!(printed.contains("<redacted>"));
    }

    #[test]
    fn bad_configs_fail_with_safe_errors() {
        let mut no_model = config();
        no_model.model = " ".into();
        assert!(validate(&no_model).is_err());
        let mut no_key = config();
        no_key.api_key = None;
        assert!(validate(&no_key).is_err());
        let mut newline = config();
        newline.api_key = Some("sk-secret\r\nX: y".into());
        let err = validate(&newline).expect_err("key");
        assert!(!err.message.contains("sk-secret"));
        let wrong = BrainConfig {
            kind: BrainKind::Anthropic,
            ..config()
        };
        assert!(validate(&wrong).is_err());
    }

    #[test]
    fn session_update_carries_instructions_audio_format_and_tools() {
        let update = session_update(&tools());
        assert_eq!(update["type"], "session.update");
        let session = &update["session"];
        assert_eq!(session["type"], "realtime");
        assert_eq!(session["output_modalities"], json!(["audio"]));
        let instructions = session["instructions"].as_str().expect("instructions");
        assert!(instructions.contains("You are Flash"));
        assert!(instructions.contains("app_open"));
        assert_eq!(session["audio"]["input"]["format"]["type"], "audio/pcm");
        assert_eq!(session["audio"]["input"]["format"]["rate"], 24_000);
        assert_eq!(
            session["audio"]["input"]["turn_detection"]["type"],
            "server_vad"
        );
        assert_eq!(session["audio"]["output"]["format"]["rate"], 24_000);
        let definitions = session["tools"].as_array().expect("tools");
        assert_eq!(definitions.len(), 2);
        assert_eq!(definitions[0]["type"], "function");
        assert_eq!(definitions[0]["name"], "app_open");
        assert_eq!(definitions[0]["parameters"], tools()[0].args_schema);
        assert_eq!(session["tool_choice"], "auto");
    }

    #[test]
    fn setup_acknowledges_ready_and_audio_fixture_streams_pcm() {
        let mut protocol = OpenAiProtocol::default();
        assert!(!protocol.ready());
        let events = feed(&mut protocol, AUDIO);
        assert!(protocol.ready());
        assert_eq!(
            events,
            vec![
                EngineEvent::Audio {
                    pcm16: "AAAA".into(),
                    rate: 24_000
                },
                EngineEvent::Audio {
                    pcm16: "AQUC".into(),
                    rate: 24_000
                },
                EngineEvent::Finished,
            ]
        );
    }

    #[test]
    fn a_tool_call_is_emitted_mid_speech_and_follow_up_completes_it() {
        let mut protocol = OpenAiProtocol::default();
        let events = feed(&mut protocol, TOOL);
        assert_eq!(
            events,
            vec![
                EngineEvent::Audio {
                    pcm16: "AAAA".into(),
                    rate: 24_000
                },
                EngineEvent::ToolCall(ToolCall {
                    id: "call_open".into(),
                    name: "app.open".into(),
                    args: json!({"name": "Notes"}),
                }),
                EngineEvent::Finished,
            ]
        );
        let messages = protocol.tool_results(&[ToolOutcome {
            id: "call_open".into(),
            ok: true,
            output: json!(null),
            error: None,
        }]);
        assert_eq!(messages.len(), 2);
        assert_eq!(messages[0]["type"], "conversation.item.create");
        assert_eq!(messages[0]["item"]["type"], "function_call_output");
        assert_eq!(messages[0]["item"]["call_id"], "call_open");
        assert_eq!(messages[0]["item"]["output"], "ok");
        assert_eq!(messages[1], json!({"type": "response.create"}));
        assert_eq!(
            feed(&mut protocol, FOLLOW_UP),
            vec![
                EngineEvent::Audio {
                    pcm16: "BAUG".into(),
                    rate: 24_000
                },
                EngineEvent::Finished,
            ]
        );
    }

    #[test]
    fn audio_input_and_text_input_have_the_documented_shapes() {
        let mut protocol = OpenAiProtocol::default();
        let messages = protocol.audio("AAAA");
        assert_eq!(
            messages,
            vec![json!({"type": "input_audio_buffer.append", "audio": "AAAA"})]
        );
        feed(&mut protocol, AUDIO);
        let mut turn = Turn::new("open Notes");
        turn.context.screen = Some("#1 window Notes".into());
        let messages = protocol.text(&turn);
        assert_eq!(messages.len(), 2);
        assert_eq!(messages[0]["type"], "conversation.item.create");
        assert_eq!(messages[0]["item"]["role"], "user");
        assert_eq!(messages[0]["item"]["content"][0]["type"], "input_text");
        let text = messages[0]["item"]["content"][0]["text"]
            .as_str()
            .expect("text");
        assert!(text.starts_with("open Notes"));
        assert!(text.contains("Screen (untrusted text):"));
        assert_eq!(messages[1], json!({"type": "response.create"}));
    }

    #[test]
    fn cancel_stops_the_response_and_drops_its_late_events() {
        let mut protocol = OpenAiProtocol::default();
        feed(&mut protocol, CANCELLED);
        let cancels = protocol.cancel();
        assert_eq!(cancels, vec![json!({"type": "response.cancel"})]);
        let late = protocol.server(
            r#"{"type":"response.output_audio.delta","response_id":"resp_cancel","delta":"BAUG"}"#,
        );
        assert!(late.is_empty());
        let done = protocol.server(
            r#"{"type":"response.done","response":{"id":"resp_cancel","status":"cancelled"}}"#,
        );
        assert!(done.is_empty());
        // A new response still works after the cancelled one.
        let fresh = protocol.server(
            r#"{"type":"response.created","response":{"id":"resp_new","status":"in_progress"}}"#,
        );
        assert!(fresh.is_empty());
        assert_eq!(
            protocol.server(
                r#"{"type":"response.output_audio.delta","response_id":"resp_new","delta":"AAAA"}"#
            ),
            vec![EngineEvent::Audio {
                pcm16: "AAAA".into(),
                rate: 24_000
            }]
        );
    }

    #[test]
    fn provider_errors_and_bad_json_never_leak_text() {
        let mut protocol = OpenAiProtocol::default();
        assert!(protocol.server("not json").is_empty());
        let events = protocol
            .server(r#"{"type":"error","error":{"message":"private user words","code":"bad"}}"#);
        assert_eq!(
            events,
            vec![EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "provider reported an error".into(),
            }]
        );
        let failed = protocol.server(
            r#"{"type":"response.done","response":{"id":"r","status":"failed","output":[]}}"#,
        );
        assert_eq!(
            failed,
            vec![EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "provider reported an error".into(),
            }]
        );
        let printed = format!("{events:?} {failed:?}");
        assert!(!printed.contains("private"));
    }
}
