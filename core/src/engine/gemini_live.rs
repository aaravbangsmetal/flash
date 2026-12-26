//! Gemini Live engine: a WebSocket session with audio in and out, tools
//! mid-speech and an optional low-rate JPEG screen feed. The key travels in
//! the `x-goog-api-key` header so it never appears in a URL.

use crate::catalog::{self, ToolSpec};
use crate::engine::config::{api_key, validate_common};
use crate::engine::live::{LiveOptions, LiveProtocol, LiveWorker};
use crate::engine::stream::{Waker, header_value_is_safe, tool_result_content};
use crate::engine::ws::{Connector, TungsteniteConnector, WsRequest};
use crate::engine::{Engine, EngineError, EngineEvent, ToolOutcome, Turn};
use crate::prompt;
use crate::protocol::{BrainConfig, BrainKind, ErrorCode, ToolCall};
use serde_json::{Map, Value, json};
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::mpsc::Receiver;

const LIVE_URL: &str = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent";
/// Gemini Live takes 16 kHz mono PCM16 audio and answers with 24 kHz audio.
pub const INPUT_RATE: u32 = 16_000;
pub const OUTPUT_RATE: u32 = 24_000;

pub struct GeminiLive {
    worker: LiveWorker,
}

impl GeminiLive {
    pub fn new() -> Self {
        Self::with_connector(
            Arc::new(TungsteniteConnector::new()),
            LiveOptions::default(),
        )
    }

    /// Test seam: a recorded WebSocket connector and shortened timers.
    pub fn with_connector(connector: Arc<dyn Connector>, options: LiveOptions) -> Self {
        GeminiLive {
            worker: LiveWorker::new(Box::new(GeminiLiveProtocol::default()), connector, options),
        }
    }
}

impl Default for GeminiLive {
    fn default() -> Self {
        Self::new()
    }
}

impl Engine for GeminiLive {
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

    fn frame(&mut self, jpeg: &str, width: u32, height: u32) {
        self.worker.frame(jpeg.to_owned(), width, height);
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

    fn takes_video(&self) -> bool {
        true
    }
}

pub(crate) fn validate(config: &BrainConfig) -> Result<(), EngineError> {
    validate_common(config, BrainKind::GeminiLive)?;
    let key = api_key(config)?;
    if !header_value_is_safe(key) {
        return Err(EngineError::new(ErrorCode::BrainFailed, "invalid API key"));
    }
    Ok(())
}

pub(crate) fn live_request(
    config: &BrainConfig,
    _tools: &[ToolSpec],
) -> Result<WsRequest, EngineError> {
    validate(config)?;
    let key = api_key(config)?;
    Ok(WsRequest {
        url: LIVE_URL.to_owned(),
        headers: vec![("x-goog-api-key".to_owned(), key.to_owned())],
    })
}

fn model_resource(model: &str) -> String {
    let trimmed = model.trim();
    if trimmed.starts_with("models/") {
        trimmed.to_owned()
    } else {
        format!("models/{trimmed}")
    }
}

/// Gemini's function declaration schema is a small OpenAPI subset: it has
/// `anyOf` but not `oneOf` or `additionalProperties`. Keep only the supported
/// keywords and translate `oneOf` branches to `anyOf`.
pub(crate) fn gemini_schema(schema: &Value) -> Value {
    match schema {
        Value::Object(map) => {
            let mut out = Map::new();
            for (key, value) in map {
                match key.as_str() {
                    "oneOf" | "anyOf" => {
                        if out.contains_key("anyOf") {
                            continue;
                        }
                        let branches: Vec<Value> = match value {
                            Value::Array(items) => items.iter().map(gemini_schema).collect(),
                            _ => Vec::new(),
                        };
                        if !branches.is_empty() {
                            out.insert("anyOf".into(), Value::Array(branches));
                        }
                    }
                    "properties" => {
                        if let Some(properties) = value.as_object() {
                            let mapped: Map<String, Value> = properties
                                .iter()
                                .map(|(name, value)| (name.clone(), gemini_schema(value)))
                                .collect();
                            out.insert("properties".into(), Value::Object(mapped));
                        }
                    }
                    "items" => {
                        out.insert("items".into(), gemini_schema(value));
                    }
                    "type" | "format" | "title" | "description" | "nullable" | "enum"
                    | "maxItems" | "minItems" | "required" | "minProperties" | "maxProperties"
                    | "minLength" | "maxLength" | "pattern" | "example" | "minimum" | "maximum"
                    | "propertyOrdering" | "default" => {
                        out.insert(key.clone(), value.clone());
                    }
                    _ => {}
                }
            }
            Value::Object(out)
        }
        other => other.clone(),
    }
}

/// The first event of every connection: model, audio response, instructions,
/// the catalog's tools and sliding-window compression so a long session lasts.
pub(crate) fn setup_message(config: &BrainConfig, tools: &[ToolSpec]) -> Value {
    let mut setup = Map::new();
    setup.insert("model".into(), json!(model_resource(&config.model)));
    setup.insert(
        "generationConfig".into(),
        json!({"responseModalities": ["AUDIO"]}),
    );
    setup.insert(
        "systemInstruction".into(),
        json!({"parts": [{"text": prompt::fixed_prefix(tools)}]}),
    );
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
        setup.insert(
            "tools".into(),
            json!([{"functionDeclarations": declarations}]),
        );
    }
    setup.insert(
        "contextWindowCompression".into(),
        json!({"slidingWindow": {}}),
    );
    json!({"setup": Value::Object(setup)})
}

#[derive(Default)]
pub(crate) struct GeminiLiveProtocol {
    ready: bool,
    /// A model turn is being received; used to know what a cancel drops.
    turn_active: bool,
    /// Set by a user interrupt while a model turn is active: drop its audio
    /// and tool calls until the turn completes or the server says interrupted.
    discard: bool,
    /// Wire names for tool calls waiting for results, keyed by call id.
    call_names: HashMap<String, String>,
    next_call: u64,
}

impl LiveProtocol for GeminiLiveProtocol {
    fn reset(&mut self) {
        self.ready = false;
        self.turn_active = false;
        self.discard = false;
        self.call_names.clear();
    }

    fn request(&self, config: &BrainConfig, tools: &[ToolSpec]) -> Result<WsRequest, EngineError> {
        live_request(config, tools)
    }

    fn setup(&mut self, config: &BrainConfig, tools: &[ToolSpec]) -> Vec<Value> {
        vec![setup_message(config, tools)]
    }

    fn input_rate(&self) -> u32 {
        INPUT_RATE
    }

    fn audio(&mut self, pcm16_base64: &str) -> Vec<Value> {
        vec![json!({
            "realtimeInput": {
                "audio": {
                    "data": pcm16_base64,
                    "mimeType": format!("audio/pcm;rate={INPUT_RATE}")
                }
            }
        })]
    }

    fn text(&mut self, turn: &Turn) -> Vec<Value> {
        vec![json!({
            "clientContent": {
                "turns": [{
                    "role": "user",
                    "parts": [{"text": prompt::user_content(&turn.text, &turn.context)}]
                }],
                "turnComplete": true
            }
        })]
    }

    fn frame(&mut self, jpeg: &str, _width: u32, _height: u32) -> Option<Value> {
        Some(json!({
            "realtimeInput": {
                "video": {
                    "data": jpeg,
                    "mimeType": "image/jpeg"
                }
            }
        }))
    }

    fn tool_results(&mut self, outcomes: &[ToolOutcome]) -> Vec<Value> {
        let responses: Vec<Value> = outcomes
            .iter()
            .map(|outcome| {
                let text =
                    tool_result_content(outcome.ok, &outcome.output, outcome.error.as_deref());
                let mut response = Map::new();
                response.insert("ok".into(), json!(outcome.ok));
                response.insert("output".into(), json!(text));
                if let Some(error) = &outcome.error {
                    response.insert("error".into(), json!(error));
                }
                let mut item = Map::new();
                item.insert("id".into(), json!(outcome.id));
                if let Some(name) = self.call_names.remove(&outcome.id) {
                    item.insert("name".into(), json!(name));
                }
                item.insert("response".into(), Value::Object(response));
                Value::Object(item)
            })
            .collect();
        self.call_names.clear();
        vec![json!({"toolResponse": {"functionResponses": responses}})]
    }

    fn cancel(&mut self) -> Vec<Value> {
        self.call_names.clear();
        // Gemini Live has no client cancel event; a local interrupt drops the
        // rest of the turn and waits for its boundary before speaking again.
        if self.turn_active {
            self.discard = true;
        }
        Vec::new()
    }

    fn server(&mut self, text: &str) -> Vec<EngineEvent> {
        let mut out = Vec::new();
        let Ok(value) = serde_json::from_str::<Value>(text) else {
            return out;
        };
        if value.get("error").is_some() {
            out.push(EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "provider reported an error".into(),
            });
            return out;
        }
        if value.get("setupComplete").is_some() {
            self.ready = true;
            return out;
        }
        if let Some(content) = value.get("serverContent") {
            self.server_content(content, &mut out);
        }
        if let Some(call) = value.get("toolCall") {
            self.tool_call(call, &mut out);
        }
        if let Some(cancel) = value.get("toolCallCancellation")
            && let Some(ids) = cancel.get("ids").and_then(Value::as_array)
        {
            for id in ids.iter().filter_map(Value::as_str) {
                self.call_names.remove(id);
            }
        }
        out
    }

    fn ready(&self) -> bool {
        self.ready
    }
}

impl GeminiLiveProtocol {
    fn server_content(&mut self, content: &Value, out: &mut Vec<EngineEvent>) {
        if content.get("interrupted").and_then(Value::as_bool) == Some(true) {
            self.turn_active = false;
            if self.discard {
                self.discard = false;
            } else {
                out.push(EngineEvent::Finished);
            }
            return;
        }
        if let Some(turn) = content.get("modelTurn") {
            self.turn_active = true;
            if !self.discard
                && let Some(parts) = turn.get("parts").and_then(Value::as_array)
            {
                for part in parts {
                    let Some(inline) = part.get("inlineData") else {
                        continue;
                    };
                    let mime = inline.get("mimeType").and_then(Value::as_str).unwrap_or("");
                    let data = inline.get("data").and_then(Value::as_str).unwrap_or("");
                    if !mime.starts_with("audio/pcm") || data.is_empty() {
                        continue;
                    }
                    out.push(EngineEvent::Audio {
                        pcm16: data.to_owned(),
                        rate: OUTPUT_RATE,
                    });
                }
            }
        }
        if content.get("turnComplete").and_then(Value::as_bool) == Some(true) {
            self.turn_active = false;
            if self.discard {
                self.discard = false;
            } else {
                out.push(EngineEvent::Finished);
            }
        }
    }

    fn tool_call(&mut self, call: &Value, out: &mut Vec<EngineEvent>) {
        if self.discard {
            return;
        }
        let Some(calls) = call.get("functionCalls").and_then(Value::as_array) else {
            return;
        };
        let mut any = false;
        for item in calls {
            let Some(name) = item.get("name").and_then(Value::as_str) else {
                continue;
            };
            let name = name.trim();
            if name.is_empty() {
                continue;
            }
            let id = match item.get("id").and_then(Value::as_str).map(str::trim) {
                Some(id) if !id.is_empty() => id.to_owned(),
                _ => {
                    self.next_call += 1;
                    format!("call_{}", self.next_call)
                }
            };
            let args = match item.get("args") {
                Some(Value::Object(map)) => Value::Object(map.clone()),
                Some(Value::String(text)) => serde_json::from_str::<Value>(text)
                    .ok()
                    .filter(Value::is_object)
                    .unwrap_or_else(|| json!({})),
                _ => json!({}),
            };
            self.call_names.insert(id.clone(), name.to_owned());
            out.push(EngineEvent::ToolCall(ToolCall {
                id,
                name: catalog::from_wire(name),
                args,
            }));
            any = true;
        }
        if any {
            self.turn_active = true;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config() -> BrainConfig {
        BrainConfig {
            kind: BrainKind::GeminiLive,
            base_url: None,
            model: "gemini-live-test".into(),
            api_key: Some("AIza-secret".into()),
            ..BrainConfig::default()
        }
    }

    fn tools() -> Vec<ToolSpec> {
        vec![
            catalog::spec("app.open").expect("app.open").clone(),
            catalog::spec("ui.press").expect("ui.press").clone(),
        ]
    }

    fn feed(protocol: &mut GeminiLiveProtocol, fixture: &str) -> Vec<EngineEvent> {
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

    const AUDIO_TOOL: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/gemini_live_audio_tool.jsonl"
    ));
    const INTERRUPTED: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/gemini_live_interrupted.jsonl"
    ));
    const FOLLOW_UP: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/gemini_live_follow_up.jsonl"
    ));

    #[test]
    fn request_keeps_the_key_out_of_the_url() {
        let request = live_request(&config(), &tools()).expect("request");
        assert_eq!(request.url, LIVE_URL);
        assert!(!request.url.contains("AIza"));
        assert_eq!(request.header("x-goog-api-key"), Some("AIza-secret"));
        let printed = format!("{request:?}");
        assert!(!printed.contains("AIza-secret"));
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
        newline.api_key = Some("AIza-secret\r\nX: y".into());
        let err = validate(&newline).expect_err("key");
        assert!(!err.message.contains("AIza-secret"));
        let wrong = BrainConfig {
            kind: BrainKind::OpenaiRealtime,
            ..config()
        };
        assert!(validate(&wrong).is_err());
    }

    #[test]
    fn setup_carries_the_model_audio_response_instructions_and_tools() {
        let setup = setup_message(&config(), &tools());
        let setup = &setup["setup"];
        assert_eq!(setup["model"], "models/gemini-live-test");
        assert_eq!(
            setup["generationConfig"]["responseModalities"],
            json!(["AUDIO"])
        );
        let instruction = setup["systemInstruction"]["parts"][0]["text"]
            .as_str()
            .expect("instruction");
        assert!(instruction.contains("You are Flash"));
        let declarations = setup["tools"][0]["functionDeclarations"]
            .as_array()
            .expect("declarations");
        assert_eq!(declarations.len(), 2);
        assert_eq!(declarations[0]["name"], "app_open");
        assert!(setup.get("speechConfig").is_none());
        assert!(setup["contextWindowCompression"]["slidingWindow"].is_object());

        let mut prefixed = config();
        prefixed.model = "models/already-prefixed".into();
        assert_eq!(
            setup_message(&prefixed, &[])["setup"]["model"],
            "models/already-prefixed"
        );
    }

    #[test]
    fn every_catalog_schema_uses_only_gemini_keywords() {
        let allowed = [
            "anyOf",
            "default",
            "description",
            "enum",
            "example",
            "format",
            "items",
            "maxItems",
            "maxLength",
            "maxProperties",
            "maximum",
            "minItems",
            "minLength",
            "minProperties",
            "minimum",
            "nullable",
            "pattern",
            "properties",
            "propertyOrdering",
            "required",
            "title",
            "type",
        ];
        fn check(value: &Value, allowed: &[&str]) {
            if let Value::Object(map) = value {
                for (key, child) in map {
                    assert!(allowed.contains(&key.as_str()), "unsupported key {key}");
                    match key.as_str() {
                        "properties" => {
                            if let Some(properties) = child.as_object() {
                                for value in properties.values() {
                                    check(value, allowed);
                                }
                            }
                        }
                        "items" => check(child, allowed),
                        "anyOf" => {
                            if let Some(items) = child.as_array() {
                                for value in items {
                                    check(value, allowed);
                                }
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
        for spec in catalog::catalog() {
            let schema = gemini_schema(&spec.args_schema);
            check(&schema, &allowed);
            if spec.args_schema.pointer("/properties/target").is_some() {
                assert!(
                    schema.pointer("/properties/target/anyOf").is_some(),
                    "{}",
                    spec.name
                );
            }
            let text = schema.to_string();
            assert!(!text.contains("oneOf"), "{}: {text}", spec.name);
            assert!(
                !text.contains("additionalProperties"),
                "{}: {text}",
                spec.name
            );
        }
    }

    #[test]
    fn setup_acknowledges_ready_and_fixture_streams_audio_and_tools() {
        let mut protocol = GeminiLiveProtocol::default();
        assert!(!protocol.ready());
        let events = feed(&mut protocol, AUDIO_TOOL);
        assert!(protocol.ready());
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
    }

    #[test]
    fn audio_frames_text_and_tool_results_have_the_documented_shapes() {
        let mut protocol = GeminiLiveProtocol::default();
        feed(&mut protocol, AUDIO_TOOL);
        assert_eq!(
            protocol.audio("AAAA"),
            vec![json!({
                "realtimeInput": {
                    "audio": {"data": "AAAA", "mimeType": "audio/pcm;rate=16000"}
                }
            })]
        );
        assert_eq!(
            protocol.frame("/9j/", 640, 480),
            Some(json!({
                "realtimeInput": {
                    "video": {"data": "/9j/", "mimeType": "image/jpeg"}
                }
            }))
        );
        let messages = protocol.text(&Turn::new("open Notes"));
        assert_eq!(
            messages[0]["clientContent"]["turns"][0]["parts"][0]["text"],
            "open Notes"
        );
        assert_eq!(messages[0]["clientContent"]["turnComplete"], true);
        let messages = protocol.tool_results(&[ToolOutcome {
            id: "call_open".into(),
            ok: false,
            output: json!(null),
            error: Some("denied".into()),
        }]);
        let response = &messages[0]["toolResponse"]["functionResponses"][0];
        assert_eq!(response["id"], "call_open");
        assert_eq!(response["name"], "app_open");
        assert_eq!(response["response"]["ok"], false);
        assert_eq!(response["response"]["output"], "error: denied");
        assert_eq!(response["response"]["error"], "denied");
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
    fn cancel_discards_the_rest_of_the_turn_until_turn_complete() {
        let mut protocol = GeminiLiveProtocol::default();
        protocol.server(r#"{"setupComplete":{}}"#);
        assert_eq!(
            protocol.server(
                r#"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AAAA"}}]}}}"#
            ),
            vec![EngineEvent::Audio {
                pcm16: "AAAA".into(),
                rate: 24_000
            }]
        );
        assert!(protocol.cancel().is_empty());
        assert!(
            protocol
                .server(
                    r#"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"BAUG"}}]}}}"#
                )
                .is_empty()
        );
        assert!(
            protocol
                .server(
                    r#"{"toolCall":{"functionCalls":[{"id":"call_x","name":"app_open","args":{}}]}}"#
                )
                .is_empty()
        );
        assert!(
            protocol
                .server(r#"{"serverContent":{"turnComplete":true}}"#)
                .is_empty()
        );
        assert_eq!(
            protocol.server(
                r#"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AAAA"}}]},"turnComplete":true}}"#
            ),
            vec![
                EngineEvent::Audio {
                    pcm16: "AAAA".into(),
                    rate: 24_000
                },
                EngineEvent::Finished,
            ]
        );
    }

    #[test]
    fn server_side_interrupt_ends_the_turn() {
        let mut protocol = GeminiLiveProtocol::default();
        feed(&mut protocol, INTERRUPTED);
        let events = protocol.server(r#"{"serverContent":{"interrupted":true}}"#);
        assert_eq!(events, vec![EngineEvent::Finished]);
        assert!(
            protocol
                .server(
                    r#"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AAAA"}}]}}}"#
                )
                .len()
                == 1
        );
    }

    #[test]
    fn provider_errors_never_leak_text() {
        let mut protocol = GeminiLiveProtocol::default();
        assert!(protocol.server("not json").is_empty());
        let events = protocol.server(r#"{"error":{"code":400,"message":"private user words"}}"#);
        assert_eq!(
            events,
            vec![EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "provider reported an error".into(),
            }]
        );
        assert!(!format!("{events:?}").contains("private"));
    }
}
