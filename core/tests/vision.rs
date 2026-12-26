//! P2.5 vision fallback with recorded fixtures, fake transports and fake
//! image payloads. No network, no display and no real screenshot file.

use flash_core::catalog;
use flash_core::engine::anthropic::Anthropic;
use flash_core::engine::cloud::{Bedrock, Vertex};
use flash_core::engine::gemini::Gemini;
use flash_core::engine::http::{HttpRequest, HttpResponse, ResponseFuture, Transport};
use flash_core::engine::openai_compatible::OpenAiCompatible;
use flash_core::engine::stream::EngineOptions;
use flash_core::engine::{Engine, EngineError, EngineEvent, Scripted, ToolOutcome, Turn};
use flash_core::protocol::{
    BrainConfig, BrainKind, CloudConfig, ErrorCode, Inbound, Outbound, PROTOCOL_VERSION, Settings,
    StepStatus,
};
use flash_core::session::Session;
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const OPENAI_TOOLS: &str = include_str!("fixtures/openai_tool_calls.sse");
const OPENAI_TEXT: &str = include_str!("fixtures/openai_text.sse");
const OPENAI_SHOT: &str = include_str!("fixtures/openai_shot_targeted.sse");
const ANTHROPIC_TOOLS: &str = include_str!("fixtures/anthropic_tool_use.sse");
const ANTHROPIC_TEXT: &str = include_str!("fixtures/anthropic_text.sse");
const GEMINI_TOOLS: &str = include_str!("fixtures/gemini_tool_calls.sse");
const GEMINI_TEXT: &str = include_str!("fixtures/gemini_text.sse");
const BEDROCK_TOOLS: &[u8] = include_bytes!("fixtures/bedrock_tool_use.eventstream");
const BEDROCK_TEXT: &[u8] = include_bytes!("fixtures/bedrock_text.eventstream");
const FAKE_IMAGE: &[u8] = b"fake-png-bytes";
const FAKE_IMAGE_B64: &str = "ZmFrZS1wbmctYnl0ZXM=";

fn quick() -> EngineOptions {
    EngineOptions {
        warm_delay: Duration::from_millis(5),
        connect_timeout: Duration::from_secs(2),
        idle_timeout: Duration::from_secs(2),
    }
}

enum Reply {
    Text(String),
    Bytes(Vec<u8>),
}

struct FakeTransport {
    replies: Mutex<VecDeque<Reply>>,
    requests: Mutex<Vec<HttpRequest>>,
}

impl FakeTransport {
    fn new(replies: Vec<Reply>) -> Arc<Self> {
        Arc::new(FakeTransport {
            replies: Mutex::new(replies.into()),
            requests: Mutex::new(Vec::new()),
        })
    }

    fn requests(&self) -> Vec<HttpRequest> {
        self.requests.lock().expect("requests").clone()
    }

    fn request_count(&self) -> usize {
        self.requests.lock().expect("requests").len()
    }
}

impl Transport for FakeTransport {
    fn send(&self, request: HttpRequest) -> ResponseFuture {
        self.requests.lock().expect("requests").push(request);
        let reply = self.replies.lock().expect("replies").pop_front();
        Box::pin(async move {
            match reply {
                Some(Reply::Text(text)) => Ok(Response {
                    status: 200,
                    chunks: text
                        .as_bytes()
                        .chunks(7)
                        .map(|chunk| chunk.to_vec())
                        .collect(),
                }
                .into_http()),
                Some(Reply::Bytes(bytes)) => Ok(Response {
                    status: 200,
                    chunks: bytes.chunks(5).map(|chunk| chunk.to_vec()).collect(),
                }
                .into_http()),
                None => Err(EngineError::new(
                    ErrorCode::BrainFailed,
                    "no fixture for request",
                )),
            }
        })
    }
}

struct Response {
    status: u16,
    chunks: Vec<Vec<u8>>,
}

impl Response {
    fn into_http(self) -> HttpResponse {
        HttpResponse {
            status: self.status,
            body: Box::pin(futures_util::stream::iter(self.chunks.into_iter().map(Ok))),
        }
    }
}

fn tools(names: &[&str]) -> Vec<catalog::ToolSpec> {
    names
        .iter()
        .map(|name| catalog::spec(name).expect("catalog tool").clone())
        .collect()
}

fn openai_config() -> BrainConfig {
    BrainConfig {
        kind: BrainKind::OpenaiCompatible,
        base_url: Some("https://fixture.test/v1".into()),
        model: "vision-test".into(),
        api_key: Some("sk-secret".into()),
        ..BrainConfig::default()
    }
}

fn anthropic_config() -> BrainConfig {
    BrainConfig {
        kind: BrainKind::Anthropic,
        base_url: None,
        model: "claude-test".into(),
        api_key: Some("sk-ant-secret".into()),
        ..BrainConfig::default()
    }
}

fn gemini_config() -> BrainConfig {
    BrainConfig {
        kind: BrainKind::Gemini,
        model: "gemini-test".into(),
        api_key: Some("AIza-secret".into()),
        ..BrainConfig::default()
    }
}

fn vertex_config() -> BrainConfig {
    BrainConfig {
        kind: BrainKind::Vertex,
        model: "gemini-test".into(),
        cloud: Box::new(CloudConfig {
            region: Some("us-central1".into()),
            project: Some("project-1".into()),
            access_token: Some("ya29.secret".into()),
            ..CloudConfig::default()
        }),
        ..BrainConfig::default()
    }
}

fn bedrock_config() -> BrainConfig {
    BrainConfig {
        kind: BrainKind::Bedrock,
        model: "amazon.nova-test".into(),
        cloud: Box::new(CloudConfig {
            region: Some("us-east-1".into()),
            access_key_id: Some("AKIAEXAMPLE".into()),
            secret_access_key: Some("wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY".into()),
            ..CloudConfig::default()
        }),
        ..BrainConfig::default()
    }
}

fn said(events: &[Outbound]) -> String {
    events
        .iter()
        .filter_map(|event| match event {
            Outbound::Say { text, .. } if !text.is_empty() => Some(text.as_str()),
            _ => None,
        })
        .collect()
}

fn screenshot_output() -> Value {
    json!({
        "text": "app \"Canvas\" com.example.canvas",
        "screenshot": { "media_type": "image/png", "data": FAKE_IMAGE_B64 },
    })
}

fn next_event(engine: &dyn Engine) -> EngineEvent {
    engine
        .events()
        .recv_timeout(Duration::from_secs(3))
        .expect("engine event")
}

fn collect_tool_calls(engine: &dyn Engine, count: usize) -> Vec<EngineEvent> {
    let mut events = Vec::new();
    loop {
        let event = next_event(engine);
        let done = events
            .iter()
            .filter(|event| matches!(event, EngineEvent::ToolCall(_)))
            .count();
        events.push(event);
        if done + usize::from(matches!(events.last(), Some(EngineEvent::ToolCall(_)))) >= count {
            return events;
        }
    }
}

fn wait_for_requests(transport: &FakeTransport, count: usize) {
    let deadline = Instant::now() + Duration::from_secs(3);
    while transport.request_count() < count {
        assert!(
            Instant::now() < deadline,
            "expected {count} requests, saw {}",
            transport.request_count()
        );
        std::thread::sleep(Duration::from_millis(2));
    }
}

fn started_session<F>(factory: F, transport: &FakeTransport) -> Session
where
    F: Fn(&BrainConfig, &[catalog::ToolSpec]) -> Result<Box<dyn Engine>, EngineError>
        + Send
        + 'static,
{
    let mut session = Session::new(factory);
    session.set_image_loader(|path| {
        if path == "/fixture/shot.png" {
            Ok(FAKE_IMAGE.to_vec())
        } else {
            Err(())
        }
    });
    let hello = session.handle(Inbound::Hello {
        protocol: PROTOCOL_VERSION,
        shell: "test".into(),
        tools: catalog::names().into_iter().map(str::to_owned).collect(),
    });
    assert!(matches!(hello[..], [Outbound::Hello { .. }]));
    session.handle(Inbound::SessionStart);
    session.handle(Inbound::Config {
        brain: Some(openai_config()),
        settings: Settings::default(),
        speech: None,
    });
    let _ = transport;
    session
}

fn pump_until(session: &mut Session, mut done: impl FnMut(&[Outbound]) -> bool) -> Vec<Outbound> {
    let deadline = Instant::now() + Duration::from_secs(3);
    let mut all = Vec::new();
    loop {
        all.extend(session.pump());
        if done(&all) {
            return all;
        }
        assert!(Instant::now() < deadline, "no expected events in {all:?}");
        std::thread::sleep(Duration::from_millis(2));
    }
}

fn tool_calls(events: &[Outbound]) -> Vec<(String, String, Value)> {
    events
        .iter()
        .filter_map(|event| match event {
            Outbound::ToolCall { id, name, args } => Some((id.clone(), name.clone(), args.clone())),
            _ => None,
        })
        .collect()
}

#[test]
fn session_requests_a_screenshot_only_when_screen_text_is_insufficient() {
    let transport = FakeTransport::new(vec![
        Reply::Text(OPENAI_TOOLS.into()),
        Reply::Text(OPENAI_TEXT.into()),
    ]);
    let engine_transport = transport.clone();
    let mut session = started_session(
        move |_, _| {
            Ok(Box::new(OpenAiCompatible::with_options(
                engine_transport.clone(),
                quick(),
            )))
        },
        &transport,
    );

    session.handle(Inbound::UserFinal {
        text: "what's on the canvas".into(),
    });
    let first = pump_until(&mut session, |events| {
        tool_calls(events)
            .iter()
            .any(|(_, name, _)| name == "app.open")
    });
    let open = tool_calls(&first)
        .into_iter()
        .find(|(_, name, _)| name == "app.open")
        .expect("app.open call");
    let after_open = session.handle(Inbound::ToolResult {
        id: open.0,
        ok: true,
        output: json!(null),
        error: None,
    });
    let read = tool_calls(&after_open)
        .into_iter()
        .find(|(_, name, _)| name == "screen.read")
        .expect("screen.read call");
    assert_eq!(read.2, json!({}));

    // An app that exposes only its header is not enough for the model.
    let after_read = session.handle(Inbound::ToolResult {
        id: read.0,
        ok: true,
        output: json!("app \"Canvas\" com.example.canvas"),
        error: None,
    });
    let shot = tool_calls(&after_read)
        .into_iter()
        .find(|(_, name, _)| name == "screen.shot")
        .expect("automatic screen.shot call");
    assert_eq!(shot.2, json!({}));
    assert!(
        after_read.iter().any(
            |event| matches!(event, Outbound::Step { label, status: StepStatus::Running, .. } if label == "Look at the screen")
        ),
        "{after_read:?}"
    );
    assert_eq!(
        transport.request_count(),
        1,
        "model waits for the tool result"
    );

    let after_shot = session.handle(Inbound::ToolResult {
        id: shot.0,
        ok: true,
        output: json!({
            "path": "/fixture/shot.png",
            "width": 800,
            "height": 600,
            "scale": 2,
        }),
        error: None,
    });
    assert!(
        after_shot.iter().any(|event| matches!(
            event,
            Outbound::Step {
                label,
                status: StepStatus::Done,
                ..
            } if label == "Look at the screen"
        )),
        "{after_shot:?}"
    );
    let done = pump_until(&mut session, |events| said(events).contains("Done."));
    assert!(done.iter().any(|event| matches!(
        event,
        Outbound::State {
            state: flash_core::protocol::SessionState::Listening
        }
    )));

    let requests = transport.requests();
    assert_eq!(requests.len(), 2);
    let body = requests[1].json_body().expect("json");
    let messages = body["messages"].as_array().expect("messages");
    let tool_message = messages
        .iter()
        .find(|message| message["role"] == "tool" && message["tool_call_id"] == "call_read")
        .expect("screen.read tool result");
    let content = tool_message["content"].as_str().expect("text content");
    assert!(content.contains("com.example.canvas"), "{content}");
    assert!(content.contains("screenshot of the display is attached"));
    assert!(
        !content.contains(FAKE_IMAGE_B64),
        "image data leaked into text"
    );
    let image_message = messages
        .iter()
        .find(|message| message["role"] == "user" && message["content"].is_array())
        .expect("image user message");
    assert_eq!(image_message["content"][0]["type"], "text");
    assert_eq!(image_message["content"][1]["type"], "image_url");
    assert_eq!(
        image_message["content"][1]["image_url"]["url"],
        format!("data:image/png;base64,{FAKE_IMAGE_B64}")
    );
    let printed = format!("{:?}", requests[1]);
    assert!(
        !printed.contains(FAKE_IMAGE_B64),
        "Debug printed image data"
    );
}

#[test]
fn a_readable_screen_never_triggers_a_screenshot() {
    let transport = FakeTransport::new(vec![
        Reply::Text(OPENAI_TOOLS.into()),
        Reply::Text(OPENAI_TEXT.into()),
    ]);
    let engine_transport = transport.clone();
    let mut session = started_session(
        move |_, _| {
            Ok(Box::new(OpenAiCompatible::with_options(
                engine_transport.clone(),
                quick(),
            )))
        },
        &transport,
    );
    session.handle(Inbound::UserFinal {
        text: "open Notes and write hello".into(),
    });
    let first = pump_until(&mut session, |events| {
        tool_calls(events)
            .iter()
            .any(|(_, name, _)| name == "app.open")
    });
    let open = tool_calls(&first)
        .into_iter()
        .find(|(_, name, _)| name == "app.open")
        .expect("app.open call");
    let after_open = session.handle(Inbound::ToolResult {
        id: open.0,
        ok: true,
        output: json!(null),
        error: None,
    });
    let read = tool_calls(&after_open)
        .into_iter()
        .find(|(_, name, _)| name == "screen.read")
        .expect("screen.read call");
    let after_read = session.handle(Inbound::ToolResult {
        id: read.0,
        ok: true,
        output: json!(
            "app \"Notes\" com.apple.Notes\n#1 window \"Notes\" @0,0,800,600\n#2 button \"New Note\" @10,10,80,30"
        ),
        error: None,
    });
    assert!(
        !tool_calls(&after_read)
            .iter()
            .any(|(_, name, _)| name == "screen.shot"),
        "readable screen requested a screenshot: {after_read:?}"
    );
    let done = pump_until(&mut session, |events| said(events).contains("Done."));
    assert!(
        !tool_calls(&done)
            .iter()
            .any(|(_, name, _)| name == "screen.shot")
    );
    let requests = transport.requests();
    assert_eq!(requests.len(), 2);
    let body = requests[1].json_body().expect("json");
    let messages = body["messages"].as_array().expect("messages");
    assert!(
        !messages.iter().any(|message| message["content"].is_array()),
        "no image block should be sent when text was enough"
    );
    assert_eq!(
        messages
            .iter()
            .filter(|message| message["role"] == "tool")
            .count(),
        2
    );
}

#[test]
fn codex_never_requests_a_screenshot() {
    let mut session = Session::new(|_, _| {
        Ok(Box::new(Scripted::new(vec![
            EngineEvent::ToolCall(flash_core::protocol::ToolCall {
                id: String::new(),
                name: "screen.read".into(),
                args: json!({}),
            }),
            EngineEvent::Finished,
        ])))
    });
    let hello = session.handle(Inbound::Hello {
        protocol: PROTOCOL_VERSION,
        shell: "test".into(),
        tools: catalog::names().into_iter().map(str::to_owned).collect(),
    });
    assert!(matches!(hello[..], [Outbound::Hello { .. }]));
    session.handle(Inbound::SessionStart);
    session.handle(Inbound::Config {
        brain: Some(BrainConfig {
            kind: BrainKind::Codex,
            model: String::new(),
            ..BrainConfig::default()
        }),
        settings: Settings::default(),
        speech: None,
    });
    let started = session.handle(Inbound::UserFinal {
        text: "what's on the canvas".into(),
    });
    let read = tool_calls(&started)
        .into_iter()
        .find(|(_, name, _)| name == "screen.read")
        .expect("screen.read call");
    let after_read = session.handle(Inbound::ToolResult {
        id: read.0,
        ok: true,
        output: json!("app \"Canvas\" com.example.canvas"),
        error: None,
    });
    assert!(
        !tool_calls(&after_read)
            .iter()
            .any(|(_, name, _)| name == "screen.shot"),
        "Codex has no screenshot path: {after_read:?}"
    );
}

#[test]
fn a_targeted_model_screenshot_keeps_its_args_and_attaches_the_image() {
    let transport = FakeTransport::new(vec![
        Reply::Text(OPENAI_SHOT.into()),
        Reply::Text(OPENAI_TEXT.into()),
    ]);
    let engine_transport = transport.clone();
    let mut session = started_session(
        move |_, _| {
            Ok(Box::new(OpenAiCompatible::with_options(
                engine_transport.clone(),
                quick(),
            )))
        },
        &transport,
    );
    session.handle(Inbound::UserFinal {
        text: "look at the second display".into(),
    });
    let first = pump_until(&mut session, |events| {
        tool_calls(events)
            .iter()
            .any(|(_, name, _)| name == "screen.shot")
    });
    let shot = tool_calls(&first)
        .into_iter()
        .find(|(_, name, _)| name == "screen.shot")
        .expect("screen.shot call");
    assert_eq!(
        shot.2,
        json!({"display": 2, "region": {"x": 10, "y": 20, "width": 300, "height": 200}})
    );
    session.handle(Inbound::ToolResult {
        id: shot.0,
        ok: true,
        output: json!({"path": "/fixture/shot.png", "width": 300, "height": 200, "scale": 2}),
        error: None,
    });
    pump_until(&mut session, |events| said(events).contains("Done."));
    let requests = transport.requests();
    assert_eq!(requests.len(), 2);
    let body = requests[1].json_body().expect("json");
    let messages = body["messages"].as_array().expect("messages");
    let tool_message = messages
        .iter()
        .find(|message| message["role"] == "tool" && message["tool_call_id"] == "call_shot")
        .expect("screen.shot result");
    assert_eq!(
        tool_message["content"],
        "Screenshot of the display attached."
    );
    let image_message = messages
        .iter()
        .find(|message| message["role"] == "user" && message["content"].is_array())
        .expect("image user message");
    assert_eq!(
        image_message["content"][1]["image_url"]["url"],
        format!("data:image/png;base64,{FAKE_IMAGE_B64}")
    );
}

#[test]
fn a_failed_image_read_sends_the_text_result_without_an_image() {
    let transport = FakeTransport::new(vec![
        Reply::Text(OPENAI_TOOLS.into()),
        Reply::Text(OPENAI_TEXT.into()),
    ]);
    let engine_transport = transport.clone();
    let mut session = Session::new(move |_, _| {
        Ok(Box::new(OpenAiCompatible::with_options(
            engine_transport.clone(),
            quick(),
        )))
    });
    session.set_image_loader(|_| Err(()));
    session.handle(Inbound::Hello {
        protocol: PROTOCOL_VERSION,
        shell: "test".into(),
        tools: catalog::names().into_iter().map(str::to_owned).collect(),
    });
    session.handle(Inbound::SessionStart);
    session.handle(Inbound::Config {
        brain: Some(openai_config()),
        settings: Settings::default(),
        speech: None,
    });
    session.handle(Inbound::UserFinal {
        text: "what's on the canvas".into(),
    });
    let first = pump_until(&mut session, |events| {
        tool_calls(events)
            .iter()
            .any(|(_, name, _)| name == "app.open")
    });
    let open = tool_calls(&first)
        .into_iter()
        .find(|(_, name, _)| name == "app.open")
        .expect("app.open call");
    let after_open = session.handle(Inbound::ToolResult {
        id: open.0,
        ok: true,
        output: json!(null),
        error: None,
    });
    let read = tool_calls(&after_open)
        .into_iter()
        .find(|(_, name, _)| name == "screen.read")
        .expect("screen.read call");
    let after_read = session.handle(Inbound::ToolResult {
        id: read.0,
        ok: true,
        output: json!("app \"Canvas\" com.example.canvas"),
        error: None,
    });
    let shot = tool_calls(&after_read)
        .into_iter()
        .find(|(_, name, _)| name == "screen.shot")
        .expect("screen.shot call");
    session.handle(Inbound::ToolResult {
        id: shot.0,
        ok: true,
        output: json!({"path": "/fixture/missing.png", "width": 1, "height": 1, "scale": 1}),
        error: None,
    });
    pump_until(&mut session, |events| said(events).contains("Done."));
    let body = transport.requests()[1].json_body().expect("json");
    let messages = body["messages"].as_array().expect("messages");
    assert!(
        !messages.iter().any(|message| message["content"].is_array()),
        "no image block should be sent when the file could not be read"
    );
    let tool_message = messages
        .iter()
        .find(|message| message["role"] == "tool" && message["tool_call_id"] == "call_read")
        .expect("screen.read result");
    assert!(
        tool_message["content"]
            .as_str()
            .is_some_and(|text| text.contains("com.example.canvas"))
    );
}

#[test]
fn anthropic_renders_the_screenshot_as_an_image_block() {
    let transport = FakeTransport::new(vec![
        Reply::Text(ANTHROPIC_TOOLS.into()),
        Reply::Text(ANTHROPIC_TEXT.into()),
    ]);
    let mut engine = Anthropic::with_options(transport.clone(), quick());
    engine
        .start(&anthropic_config(), &tools(&["app.open", "screen.read"]))
        .expect("start");
    engine.send_turn(&Turn::new("look")).expect("send");
    let calls = collect_tool_calls(&engine, 2);
    assert_eq!(
        calls
            .iter()
            .filter(|event| matches!(event, EngineEvent::ToolCall(_)))
            .count(),
        2
    );
    engine.on_tool_result(&ToolOutcome {
        id: "toolu_open".into(),
        ok: true,
        output: json!(null),
        error: None,
    });
    engine.on_tool_result(&ToolOutcome {
        id: "toolu_read".into(),
        ok: true,
        output: screenshot_output(),
        error: None,
    });
    wait_for_requests(&transport, 2);
    let body = transport.requests()[1].json_body().expect("json");
    let messages = body["messages"].as_array().expect("messages");
    let blocks = messages
        .iter()
        .flat_map(|message| message["content"].as_array().into_iter().flatten())
        .collect::<Vec<_>>();
    let image = blocks
        .iter()
        .find(|block| block["type"] == "image")
        .expect("image block");
    assert_eq!(image["source"]["type"], "base64");
    assert_eq!(image["source"]["media_type"], "image/png");
    assert_eq!(image["source"]["data"], FAKE_IMAGE_B64);
    let result = blocks
        .iter()
        .find(|block| block["type"] == "tool_result" && block["tool_use_id"] == "toolu_read")
        .expect("tool result");
    assert_eq!(result["content"], "app \"Canvas\" com.example.canvas");
}

#[test]
fn gemini_renders_the_screenshot_as_inline_data() {
    let transport = FakeTransport::new(vec![
        Reply::Text(GEMINI_TOOLS.into()),
        Reply::Text(GEMINI_TEXT.into()),
    ]);
    let mut engine = Gemini::with_options(transport.clone(), quick());
    engine
        .start(&gemini_config(), &tools(&["app.open", "screen.read"]))
        .expect("start");
    engine.send_turn(&Turn::new("look")).expect("send");
    let calls = collect_tool_calls(&engine, 2);
    assert_eq!(
        calls
            .iter()
            .filter(|event| matches!(event, EngineEvent::ToolCall(_)))
            .count(),
        2
    );
    let open_id = calls
        .iter()
        .find_map(|event| match event {
            EngineEvent::ToolCall(call) if call.name == "app.open" => Some(call.id.clone()),
            _ => None,
        })
        .expect("app.open call id");
    let read_id = calls
        .iter()
        .find_map(|event| match event {
            EngineEvent::ToolCall(call) if call.name == "screen.read" => Some(call.id.clone()),
            _ => None,
        })
        .expect("screen.read call id");
    engine.on_tool_result(&ToolOutcome {
        id: open_id,
        ok: true,
        output: json!(null),
        error: None,
    });
    engine.on_tool_result(&ToolOutcome {
        id: read_id,
        ok: true,
        output: screenshot_output(),
        error: None,
    });
    wait_for_requests(&transport, 2);
    let body = transport.requests()[1].json_body().expect("json");
    let contents = body["contents"].as_array().expect("contents");
    let parts = contents
        .iter()
        .flat_map(|content| content["parts"].as_array().into_iter().flatten())
        .collect::<Vec<_>>();
    let image = parts
        .iter()
        .find(|part| part.get("inlineData").is_some())
        .expect("inlineData part");
    assert_eq!(image["inlineData"]["mimeType"], "image/png");
    assert_eq!(image["inlineData"]["data"], FAKE_IMAGE_B64);
    let printed = format!("{:?}", transport.requests()[1]);
    assert!(!printed.contains(FAKE_IMAGE_B64));
}

#[test]
fn bedrock_renders_the_screenshot_inside_the_tool_result() {
    let transport = FakeTransport::new(vec![
        Reply::Bytes(BEDROCK_TOOLS.to_vec()),
        Reply::Bytes(BEDROCK_TEXT.to_vec()),
    ]);
    let mut engine = Bedrock::with_options(transport.clone(), quick());
    engine
        .start(&bedrock_config(), &tools(&["app.open", "screen.read"]))
        .expect("start");
    engine.send_turn(&Turn::new("look")).expect("send");
    let calls = collect_tool_calls(&engine, 2);
    assert_eq!(
        calls
            .iter()
            .filter(|event| matches!(event, EngineEvent::ToolCall(_)))
            .count(),
        2
    );
    engine.on_tool_result(&ToolOutcome {
        id: "toolu_open".into(),
        ok: true,
        output: json!(null),
        error: None,
    });
    engine.on_tool_result(&ToolOutcome {
        id: "toolu_read".into(),
        ok: true,
        output: screenshot_output(),
        error: None,
    });
    wait_for_requests(&transport, 2);
    let body = transport.requests()[1].json_body().expect("json");
    let messages = body["messages"].as_array().expect("messages");
    let result = messages
        .iter()
        .flat_map(|message| message["content"].as_array().into_iter().flatten())
        .find(|block| block["toolResult"]["toolUseId"] == "toolu_read")
        .expect("bedrock tool result");
    let content = result["toolResult"]["content"].as_array().expect("content");
    assert_eq!(content[0]["text"], "app \"Canvas\" com.example.canvas");
    assert_eq!(content[1]["image"]["format"], "png");
    assert_eq!(content[1]["image"]["source"]["bytes"], FAKE_IMAGE_B64);
}

#[test]
fn vertex_uses_the_same_inline_data_body() {
    let transport = FakeTransport::new(vec![
        Reply::Text(GEMINI_TOOLS.into()),
        Reply::Text(GEMINI_TEXT.into()),
    ]);
    let mut engine = Vertex::with_options(transport.clone(), quick());
    engine
        .start(&vertex_config(), &tools(&["app.open", "screen.read"]))
        .expect("start");
    engine.send_turn(&Turn::new("look")).expect("send");
    let calls = collect_tool_calls(&engine, 2);
    let open_id = calls
        .iter()
        .find_map(|event| match event {
            EngineEvent::ToolCall(call) if call.name == "app.open" => Some(call.id.clone()),
            _ => None,
        })
        .expect("app.open call id");
    let read_id = calls
        .iter()
        .find_map(|event| match event {
            EngineEvent::ToolCall(call) if call.name == "screen.read" => Some(call.id.clone()),
            _ => None,
        })
        .expect("screen.read call id");
    engine.on_tool_result(&ToolOutcome {
        id: open_id,
        ok: true,
        output: json!(null),
        error: None,
    });
    engine.on_tool_result(&ToolOutcome {
        id: read_id,
        ok: true,
        output: screenshot_output(),
        error: None,
    });
    wait_for_requests(&transport, 2);
    let body = transport.requests()[1].json_body().expect("json");
    let contents = body["contents"].as_array().expect("contents");
    assert!(
        contents.iter().any(
            |content| content["parts"].as_array().is_some_and(|parts| parts
                .iter()
                .any(|part| part["inlineData"]["data"] == FAKE_IMAGE_B64))
        )
    );
}
