//! Text-route tests with recorded fixtures and fake transports, plus the
//! Codex route with a scripted fake child. No sockets, no real provider and no
//! real `codex` process.

use flash_core::catalog;
use flash_core::engine::cloud::{AzureOpenAi, Bedrock, Vertex};
use flash_core::engine::codex::{Codex, CodexProcess};
use flash_core::engine::gemini::Gemini;
use flash_core::engine::http::{HttpRequest, HttpResponse, ResponseFuture, Transport};
use flash_core::engine::stream::EngineOptions;
use flash_core::engine::{Engine, EngineError, EngineEvent, ToolOutcome, Turn};
use flash_core::prompt::{RecentStep, TurnContext};
use flash_core::protocol::{
    BrainConfig, BrainKind, CloudConfig, ErrorCode, Inbound, Outbound, Settings, StepStatus,
};
use flash_core::session::Session;
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::io::{self, BufReader, Read, Write};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const GEMINI_TEXT: &str = include_str!("fixtures/gemini_text.sse");
const GEMINI_TOOLS: &str = include_str!("fixtures/gemini_tool_calls.sse");
const OPENAI_TEXT: &str = include_str!("fixtures/openai_text.sse");
const OPENAI_TOOLS: &str = include_str!("fixtures/openai_tool_calls.sse");
const BEDROCK_TEXT: &[u8] = include_bytes!("fixtures/bedrock_text.eventstream");
const BEDROCK_TOOLS: &[u8] = include_bytes!("fixtures/bedrock_tool_use.eventstream");

fn quick() -> EngineOptions {
    EngineOptions {
        warm_delay: Duration::from_millis(10),
        connect_timeout: Duration::from_secs(2),
        idle_timeout: Duration::from_secs(2),
    }
}

enum Reply {
    Fixture { status: u16, chunks: Vec<Vec<u8>> },
    Failure(EngineError),
}

impl Reply {
    fn text(text: &str) -> Self {
        Reply::Fixture {
            status: 200,
            chunks: text
                .as_bytes()
                .chunks(7)
                .map(|chunk| chunk.to_vec())
                .collect(),
        }
    }

    fn bytes(bytes: &[u8], chunk_size: usize) -> Self {
        Reply::Fixture {
            status: 200,
            chunks: bytes
                .chunks(chunk_size)
                .map(|chunk| chunk.to_vec())
                .collect(),
        }
    }

    fn status(status: u16) -> Self {
        Reply::Fixture {
            status,
            chunks: vec![b"{\"error\":{\"message\":\"provider body sk-secret\"}}".to_vec()],
        }
    }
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
}

impl Transport for FakeTransport {
    fn send(&self, request: HttpRequest) -> ResponseFuture {
        self.requests.lock().expect("requests").push(request);
        let reply = self.replies.lock().expect("replies").pop_front();
        Box::pin(async move {
            match reply {
                Some(Reply::Fixture { status, chunks }) => Ok(HttpResponse {
                    status,
                    body: Box::pin(futures_util::stream::iter(
                        chunks.into_iter().map(Ok).collect::<Vec<_>>(),
                    )),
                }),
                Some(Reply::Failure(err)) => Err(err),
                None => Err(EngineError::new(
                    ErrorCode::BrainFailed,
                    "could not reach the provider",
                )),
            }
        })
    }
}

fn tool_specs() -> Vec<catalog::ToolSpec> {
    vec![
        catalog::spec("app.open").expect("app.open").clone(),
        catalog::spec("screen.read").expect("screen.read").clone(),
    ]
}

fn wait_for_event(
    engine: &dyn Engine,
    mut matches: impl FnMut(&EngineEvent) -> bool,
) -> Vec<EngineEvent> {
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut seen = Vec::new();
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        assert!(!left.is_zero(), "timed out; saw {seen:?}");
        match engine
            .events()
            .recv_timeout(left.min(Duration::from_millis(50)))
        {
            Ok(event) => {
                let done = matches(&event);
                seen.push(event);
                if done {
                    return seen;
                }
            }
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                panic!("engine closed; saw {seen:?}");
            }
        }
    }
}

fn collect_until(engine: &dyn Engine, done: impl Fn(&[EngineEvent]) -> bool) -> Vec<EngineEvent> {
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut seen = Vec::new();
    loop {
        if done(&seen) {
            return seen;
        }
        let left = deadline.saturating_duration_since(Instant::now());
        assert!(!left.is_zero(), "timed out; saw {seen:?}");
        match engine
            .events()
            .recv_timeout(left.min(Duration::from_millis(20)))
        {
            Ok(event) => seen.push(event),
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                panic!("engine closed; saw {seen:?}");
            }
        }
    }
}

fn drain_until(engine: &dyn Engine, terminal: bool) -> Vec<EngineEvent> {
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut seen = Vec::new();
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        assert!(!left.is_zero(), "timed out; saw {seen:?}");
        match engine
            .events()
            .recv_timeout(left.min(Duration::from_millis(20)))
        {
            Ok(event) => {
                let end = matches!(event, EngineEvent::Finished | EngineEvent::Failed { .. });
                seen.push(event);
                if terminal && end {
                    return seen;
                }
            }
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                if !terminal {
                    return seen;
                }
            }
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                if !terminal {
                    return seen;
                }
                panic!("engine closed; saw {seen:?}");
            }
        }
    }
}

fn history() -> Vec<flash_core::engine::stream::HistoryItem> {
    vec![
        flash_core::engine::stream::HistoryItem::User {
            text: "open Notes".into(),
            context: TurnContext {
                screen: Some("#1 window Notes".into()),
                recent_steps: vec![RecentStep {
                    label: "Open Notes".into(),
                    status: StepStatus::Done,
                }],
            },
        },
        flash_core::engine::stream::HistoryItem::Assistant {
            text: "Opening.".into(),
            tool_calls: vec![flash_core::protocol::ToolCall {
                id: "call_1".into(),
                name: "app.open".into(),
                args: json!({"name": "Notes"}),
            }],
        },
        flash_core::engine::stream::HistoryItem::ToolResult {
            id: "call_1".into(),
            ok: true,
            output: json!(null),
            error: None,
        },
    ]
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

fn azure_config() -> BrainConfig {
    BrainConfig {
        kind: BrainKind::AzureOpenai,
        model: "deploy-1".into(),
        api_key: Some("azure-secret".into()),
        cloud: Box::new(CloudConfig {
            endpoint: Some("https://resource.openai.azure.com".into()),
            api_version: Some("2024-10-21".into()),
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

#[test]
fn gemini_streams_a_tool_turn_then_continues_with_the_result() {
    let transport = FakeTransport::new(vec![Reply::text(GEMINI_TOOLS), Reply::text(GEMINI_TEXT)]);
    let mut engine = Gemini::with_options(transport.clone(), quick());
    let tools = tool_specs();
    engine.start(&gemini_config(), &tools).expect("start");
    engine.send_turn(&Turn::new("open Notes")).expect("send");
    let first = collect_until(&engine, |events| {
        events
            .iter()
            .filter(|event| matches!(event, EngineEvent::ToolCall(_)))
            .count()
            == 2
    });
    assert_eq!(
        first,
        vec![
            EngineEvent::TextDelta("Opening.".into()),
            EngineEvent::ToolCall(flash_core::protocol::ToolCall {
                id: "gemini_call_1".into(),
                name: "app.open".into(),
                args: json!({"name": "Notes"}),
            }),
            EngineEvent::ToolCall(flash_core::protocol::ToolCall {
                id: "gemini_call_2".into(),
                name: "screen.read".into(),
                args: json!({}),
            }),
        ]
    );
    engine.on_tool_result(&ToolOutcome {
        id: "gemini_call_1".into(),
        ok: true,
        output: json!(null),
        error: None,
    });
    engine.on_tool_result(&ToolOutcome {
        id: "gemini_call_2".into(),
        ok: false,
        output: json!({}),
        error: Some("denied".into()),
    });
    let second = drain_until(&engine, true);
    assert_eq!(
        second,
        vec![
            EngineEvent::TextDelta("Do".into()),
            EngineEvent::TextDelta("ne.".into()),
            EngineEvent::Finished,
        ]
    );
    let requests = transport.requests();
    assert_eq!(requests.len(), 2);
    assert_eq!(
        requests[0].url,
        "https://generativelanguage.googleapis.com/v1beta/models/gemini-test:streamGenerateContent?alt=sse"
    );
    assert_eq!(requests[0].header("x-goog-api-key"), Some("AIza-secret"));
    let second_body = requests[1].json_body().expect("json");
    let contents = second_body["contents"].as_array().expect("contents");
    assert_eq!(contents.len(), 3);
    let last = contents.last().expect("last");
    assert_eq!(last["role"], "user");
    assert_eq!(last["parts"][0]["functionResponse"]["name"], "app_open");
    assert_eq!(last["parts"][1]["functionResponse"]["name"], "screen_read");
}

#[test]
fn vertex_streams_the_gemini_fixture_with_a_bearer_token() {
    let transport = FakeTransport::new(vec![Reply::text(GEMINI_TEXT)]);
    let mut engine = Vertex::with_options(transport.clone(), quick());
    engine
        .start(&vertex_config(), &tool_specs())
        .expect("start");
    engine.send_turn(&Turn::new("hello")).expect("send");
    assert_eq!(
        drain_until(&engine, true),
        vec![
            EngineEvent::TextDelta("Do".into()),
            EngineEvent::TextDelta("ne.".into()),
            EngineEvent::Finished,
        ]
    );
    let requests = transport.requests();
    assert_eq!(
        requests[0].url,
        "https://us-central1-aiplatform.googleapis.com/v1/projects/project-1/locations/us-central1/publishers/google/models/gemini-test:streamGenerateContent?alt=sse"
    );
    assert_eq!(
        requests[0].header("Authorization"),
        Some("Bearer ya29.secret")
    );
    assert_eq!(requests[0].header("x-goog-api-key"), None);
    assert!(!requests[0].url.contains("ya29.secret"));
}

#[test]
fn azure_openai_streams_the_chat_completions_fixture() {
    let transport = FakeTransport::new(vec![Reply::text(OPENAI_TOOLS), Reply::text(OPENAI_TEXT)]);
    let mut engine = AzureOpenAi::with_options(transport.clone(), quick());
    engine.start(&azure_config(), &tool_specs()).expect("start");
    engine.send_turn(&Turn::new("open Notes")).expect("send");
    let first = collect_until(&engine, |events| {
        events
            .iter()
            .filter(|event| matches!(event, EngineEvent::ToolCall(_)))
            .count()
            == 2
    });
    assert!(first.iter().any(|event| matches!(
        event,
        EngineEvent::ToolCall(call) if call.name == "app.open" && call.args == json!({"name": "Notes"})
    )));
    engine.on_tool_result(&ToolOutcome {
        id: "call_open".into(),
        ok: true,
        output: json!(null),
        error: None,
    });
    engine.on_tool_result(&ToolOutcome {
        id: "call_read".into(),
        ok: true,
        output: json!("#1 window Notes"),
        error: None,
    });
    let second = drain_until(&engine, true);
    assert_eq!(
        second,
        vec![
            EngineEvent::TextDelta("Do".into()),
            EngineEvent::TextDelta("ne.".into()),
            EngineEvent::Finished,
        ]
    );
    let requests = transport.requests();
    assert_eq!(
        requests[0].url,
        "https://resource.openai.azure.com/openai/deployments/deploy-1/chat/completions?api-version=2024-10-21"
    );
    assert_eq!(requests[0].header("api-key"), Some("azure-secret"));
    assert_eq!(requests[0].header("Authorization"), None);
    let body = requests[0].json_body().expect("json");
    assert_eq!(body["model"], "deploy-1");
    assert_eq!(body["stream"], true);
}

#[test]
fn bedrock_streams_the_binary_eventstream_fixture() {
    let transport = FakeTransport::new(vec![
        Reply::bytes(BEDROCK_TOOLS, 5),
        Reply::bytes(BEDROCK_TEXT, 3),
    ]);
    let mut engine = Bedrock::with_options(transport.clone(), quick());
    engine
        .start(&bedrock_config(), &tool_specs())
        .expect("start");
    engine.send_turn(&Turn::new("open Notes")).expect("send");
    let first = collect_until(&engine, |events| {
        events
            .iter()
            .filter(|event| matches!(event, EngineEvent::ToolCall(_)))
            .count()
            == 2
    });
    assert_eq!(
        first,
        vec![
            EngineEvent::TextDelta("Opening.".into()),
            EngineEvent::ToolCall(flash_core::protocol::ToolCall {
                id: "toolu_open".into(),
                name: "app.open".into(),
                args: json!({"name": "Notes"}),
            }),
            EngineEvent::ToolCall(flash_core::protocol::ToolCall {
                id: "toolu_read".into(),
                name: "screen.read".into(),
                args: json!({}),
            }),
        ]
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
        output: json!("#1 window Notes"),
        error: None,
    });
    let second = drain_until(&engine, true);
    assert_eq!(
        second,
        vec![
            EngineEvent::TextDelta("Do".into()),
            EngineEvent::TextDelta("ne.".into()),
            EngineEvent::Finished,
        ]
    );
    let requests = transport.requests();
    assert_eq!(
        requests[0].url,
        "https://bedrock-runtime.us-east-1.amazonaws.com/model/amazon.nova-test/converse-stream"
    );
    assert_eq!(
        requests[0].header("Accept"),
        Some("application/vnd.amazon.eventstream")
    );
    assert!(
        requests[0]
            .header("Authorization")
            .is_some_and(|value| value.starts_with("AWS4-HMAC-SHA256 "))
    );
    assert!(!requests[0].url.contains("wJalrXUtnFEMI"));
    let printed = format!("{:?}", requests[0]);
    assert!(!printed.contains("wJalrXUtnFEMI"));
    assert!(!printed.contains("open Notes"));
}

#[test]
fn provider_http_errors_become_safe_brain_failures() {
    for (engine, config) in [
        (
            Box::new(Gemini::with_options(
                FakeTransport::new(vec![Reply::status(401)]),
                quick(),
            )) as Box<dyn Engine>,
            gemini_config(),
        ),
        (
            Box::new(Vertex::with_options(
                FakeTransport::new(vec![Reply::status(503)]),
                quick(),
            )),
            vertex_config(),
        ),
        (
            Box::new(AzureOpenAi::with_options(
                FakeTransport::new(vec![Reply::status(429)]),
                quick(),
            )),
            azure_config(),
        ),
        (
            Box::new(Bedrock::with_options(
                FakeTransport::new(vec![Reply::status(403)]),
                quick(),
            )),
            bedrock_config(),
        ),
    ] {
        let mut engine = engine;
        engine.start(&config, &tool_specs()).expect("start");
        engine.send_turn(&Turn::new("hello")).expect("send");
        let events = drain_until(engine.as_ref(), true);
        let failed = events
            .iter()
            .find_map(|event| match event {
                EngineEvent::Failed { code, message } => Some((*code, message.clone())),
                _ => None,
            })
            .expect("failure");
        assert_eq!(failed.0, ErrorCode::BrainFailed);
        assert!(
            failed.1.starts_with("provider returned HTTP "),
            "{}",
            failed.1
        );
        assert!(!failed.1.contains("sk-secret"));
        assert!(!failed.1.contains("provider body"));
    }
}

#[test]
fn provider_transport_failures_are_safe() {
    let transport = FakeTransport::new(vec![Reply::Failure(EngineError::new(
        ErrorCode::BrainFailed,
        "could not reach the provider",
    ))]);
    let mut engine = Gemini::with_options(transport, quick());
    engine
        .start(&gemini_config(), &tool_specs())
        .expect("start");
    engine.send_turn(&Turn::new("hello")).expect("send");
    assert_eq!(
        drain_until(&engine, true),
        vec![EngineEvent::Failed {
            code: ErrorCode::BrainFailed,
            message: "could not reach the provider".into(),
        }]
    );
}

#[test]
fn cloud_engines_refuse_to_start_without_credentials() {
    let mut g = Gemini::with_options(FakeTransport::new(vec![]), quick());
    assert!(g.start(&BrainConfig::default(), &[]).is_err());
    let mut v = Vertex::with_options(FakeTransport::new(vec![]), quick());
    assert!(v.start(&BrainConfig::default(), &[]).is_err());
    let mut a = AzureOpenAi::with_options(FakeTransport::new(vec![]), quick());
    assert!(a.start(&BrainConfig::default(), &[]).is_err());
    let mut b = Bedrock::with_options(FakeTransport::new(vec![]), quick());
    assert!(b.start(&BrainConfig::default(), &[]).is_err());
    let _ = history();
}

// CODEX_TESTS

#[derive(Clone)]
struct FakeCodex {
    inner: Arc<FakeCodexInner>,
}

struct FakeCodexInner {
    tx: Mutex<Option<Sender<String>>>,
    written: Mutex<Vec<Value>>,
    launches: AtomicUsize,
    shutdowns: AtomicUsize,
    handshake_error: Mutex<Option<(String, String)>>,
    turn_script: Mutex<VecDeque<String>>,
    after_tool_script: Mutex<VecDeque<String>>,
    tool_response_id: Mutex<Option<u64>>,
    turn_counter: Mutex<u64>,
    current_turn: Mutex<String>,
    tool_responded: AtomicBool,
}

impl FakeCodex {
    fn new() -> Self {
        FakeCodex {
            inner: Arc::new(FakeCodexInner {
                tx: Mutex::new(None),
                written: Mutex::new(Vec::new()),
                launches: AtomicUsize::new(0),
                shutdowns: AtomicUsize::new(0),
                handshake_error: Mutex::new(None),
                turn_script: Mutex::new(VecDeque::new()),
                after_tool_script: Mutex::new(VecDeque::new()),
                tool_response_id: Mutex::new(None),
                turn_counter: Mutex::new(0),
                current_turn: Mutex::new(String::new()),
                tool_responded: AtomicBool::new(false),
            }),
        }
    }

    fn set_handshake_error(&self, method: &str, message: &str) {
        *self.inner.handshake_error.lock().expect("lock") =
            Some((method.to_owned(), message.to_owned()));
    }

    fn set_turn_script(&self, lines: Vec<&str>) {
        *self.inner.turn_script.lock().expect("lock") =
            lines.into_iter().map(str::to_owned).collect();
    }

    fn set_after_tool_script(&self, lines: Vec<&str>) {
        *self.inner.after_tool_script.lock().expect("lock") =
            lines.into_iter().map(str::to_owned).collect();
    }

    fn expect_tool_response(&self, id: u64) {
        *self.inner.tool_response_id.lock().expect("lock") = Some(id);
        self.inner.tool_responded.store(false, Ordering::SeqCst);
    }

    fn launches(&self) -> usize {
        self.inner.launches.load(Ordering::SeqCst)
    }

    fn shutdowns(&self) -> usize {
        self.inner.shutdowns.load(Ordering::SeqCst)
    }

    fn written(&self) -> Vec<Value> {
        self.inner.written.lock().expect("lock").clone()
    }

    fn wait_for(&self, mut predicate: impl FnMut(&Value) -> bool) -> Value {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            if let Some(value) = self.written().into_iter().find(|value| predicate(value)) {
                return value;
            }
            assert!(
                Instant::now() < deadline,
                "not written; saw {:?}",
                self.written()
            );
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    fn send_line(&self, line: String) {
        if let Some(tx) = self.inner.tx.lock().expect("lock").as_ref() {
            let _ = tx.send(line);
        }
    }

    fn send(&self, value: Value) {
        self.send_line(value.to_string());
    }

    fn on_line(&self, line: &str) {
        let Ok(value) = serde_json::from_str::<Value>(line) else {
            return;
        };
        self.inner.written.lock().expect("lock").push(value.clone());
        if let Some(id) = value.get("id").and_then(Value::as_u64)
            && (value.get("result").is_some() || value.get("error").is_some())
            && *self.inner.tool_response_id.lock().expect("lock") == Some(id)
            && !self.inner.tool_responded.swap(true, Ordering::SeqCst)
        {
            let lines: Vec<String> = self
                .inner
                .after_tool_script
                .lock()
                .expect("lock")
                .drain(..)
                .collect();
            for line in lines {
                self.send_line(self.expand(&line));
            }
            return;
        }
        let Some(method) = value.get("method").and_then(Value::as_str) else {
            return;
        };
        let id = value.get("id").cloned();
        match method {
            "initialize" => {
                let handshake = self.inner.handshake_error.lock().expect("lock").clone();
                if let Some((target, message)) = handshake
                    && target == "initialize"
                {
                    self.send(json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32000, "message": message}}));
                    return;
                }
                self.send(json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": {
                        "codexHome": "/tmp/codex-test",
                        "platformFamily": "unix",
                        "platformOs": "macos",
                        "userAgent": "codex-test",
                    },
                }));
            }
            "initialized" => {}
            "thread/start" => {
                let handshake = self.inner.handshake_error.lock().expect("lock").clone();
                if let Some((target, message)) = handshake
                    && target == "thread/start"
                {
                    self.send(json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32000, "message": message}}));
                    return;
                }
                self.send(json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": {
                        "approvalPolicy": "never",
                        "approvalsReviewer": "user",
                        "cwd": "/tmp/codex-test",
                        "model": "test",
                        "modelProvider": "openai",
                        "sandbox": "read-only",
                        "thread": {"id": "thread-1"},
                    },
                }));
            }
            "turn/start" => {
                let turn_id = {
                    let mut counter = self.inner.turn_counter.lock().expect("lock");
                    *counter += 1;
                    format!("turn-{counter}")
                };
                *self.inner.current_turn.lock().expect("lock") = turn_id.clone();
                self.send(json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": {"turn": {"id": turn_id, "status": "inProgress"}},
                }));
                let lines: Vec<String> = self
                    .inner
                    .turn_script
                    .lock()
                    .expect("lock")
                    .drain(..)
                    .collect();
                for line in lines {
                    self.send_line(self.expand(&line));
                }
            }
            "turn/interrupt" => {
                let turn_id = self.inner.current_turn.lock().expect("lock").clone();
                self.send(json!({"jsonrpc": "2.0", "id": id, "result": {}}));
                self.send(json!({
                    "jsonrpc": "2.0",
                    "method": "turn/completed",
                    "params": {
                        "threadId": "thread-1",
                        "turn": {"id": turn_id, "status": "interrupted"},
                    },
                }));
            }
            _ => {}
        }
    }

    fn expand(&self, line: &str) -> String {
        let turn = self.inner.current_turn.lock().expect("lock").clone();
        line.replace("{{turn}}", &turn)
            .replace("{{thread}}", "thread-1")
    }

    fn launcher(&self) -> flash_core::engine::codex::CodexLauncher {
        let fake = self.clone();
        Arc::new(move || {
            fake.inner.launches.fetch_add(1, Ordering::SeqCst);
            let (tx, rx) = mpsc::channel::<String>();
            *fake.inner.tx.lock().expect("lock") = Some(tx);
            let actor = fake.clone();
            let shutdown_actor = fake.clone();
            Ok(CodexProcess {
                stdin: Box::new(FakeStdin {
                    actor,
                    buffer: Vec::new(),
                }),
                stdout: Box::new(BufReader::new(LineReader {
                    rx,
                    buf: Vec::new(),
                    pos: 0,
                })),
                shutdown: Box::new(move || {
                    shutdown_actor
                        .inner
                        .shutdowns
                        .fetch_add(1, Ordering::SeqCst);
                    shutdown_actor.inner.tx.lock().expect("lock").take();
                }),
            })
        })
    }
}

struct FakeStdin {
    actor: FakeCodex,
    buffer: Vec<u8>,
}

impl Write for FakeStdin {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        self.buffer.extend_from_slice(data);
        while let Some(pos) = self.buffer.iter().position(|byte| *byte == b'\n') {
            let line: Vec<u8> = self.buffer.drain(..=pos).collect();
            let text = String::from_utf8_lossy(&line[..line.len() - 1])
                .trim()
                .to_owned();
            if !text.is_empty() {
                self.actor.on_line(&text);
            }
        }
        Ok(data.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

struct LineReader {
    rx: mpsc::Receiver<String>,
    buf: Vec<u8>,
    pos: usize,
}

impl Read for LineReader {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        if self.pos >= self.buf.len() {
            match self.rx.recv() {
                Ok(mut line) => {
                    line.push('\n');
                    self.buf = line.into_bytes();
                    self.pos = 0;
                }
                Err(_) => return Ok(0),
            }
        }
        let count = (self.buf.len() - self.pos).min(out.len());
        out[..count].copy_from_slice(&self.buf[self.pos..self.pos + count]);
        self.pos += count;
        Ok(count)
    }
}

fn codex_config() -> BrainConfig {
    BrainConfig {
        kind: BrainKind::Codex,
        model: String::new(),
        ..BrainConfig::default()
    }
}

fn tool_turn_script() -> Vec<&'static str> {
    vec![
        r#"{"jsonrpc":"2.0","method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"{{turn}}","status":"inProgress"}}}"#,
        r#"{"jsonrpc":"2.0","method":"item/started","params":{"threadId":"thread-1","turnId":"{{turn}}","item":{"type":"commandExecution","id":"cmd-1","command":"ls","status":"inProgress"}}}"#,
        r#"{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"threadId":"thread-1","turnId":"{{turn}}","itemId":"msg-1","delta":"Opening."}}"#,
        r#"{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"thread-1","turnId":"{{turn}}","item":{"type":"commandExecution","id":"cmd-1","command":"ls","status":"completed"}}}"#,
        r#"{"jsonrpc":"2.0","id":900,"method":"item/tool/call","params":{"threadId":"thread-1","turnId":"{{turn}}","callId":"call_open","tool":"app_open","arguments":{"name":"Notes"}}}"#,
    ]
}

fn tool_turn_after_script() -> Vec<&'static str> {
    vec![
        r#"{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"thread-1","turnId":"{{turn}}","item":{"type":"agentMessage","id":"msg-1","text":"Opening."}}}"#,
        r#"{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"thread-1","turnId":"{{turn}}","item":{"type":"dynamicToolCall","id":"dyn-1","tool":"app_open","status":"completed","arguments":{}}}}"#,
        r#"{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"{{turn}}","status":"completed"}}}"#,
    ]
}

#[test]
fn codex_warms_at_start_maps_steps_tools_and_text_and_shuts_down() {
    let fake = FakeCodex::new();
    fake.set_turn_script(tool_turn_script());
    fake.expect_tool_response(900);
    fake.set_after_tool_script(tool_turn_after_script());
    let mut engine = Codex::with_launcher(fake.launcher());
    engine.start(&codex_config(), &tool_specs()).expect("start");
    fake.wait_for(|value| value["method"] == "initialized");
    assert_eq!(fake.launches(), 1);
    let thread_start = fake.wait_for(|value| value["method"] == "thread/start");
    assert_eq!(thread_start["params"]["sandbox"], "read-only");
    assert_eq!(thread_start["params"]["approvalPolicy"], "never");
    assert_eq!(
        thread_start["params"]["dynamicTools"][0]["name"],
        "app_open"
    );
    assert!(
        thread_start["params"]["baseInstructions"]
            .as_str()
            .expect("instructions")
            .contains("You are Flash")
    );
    engine.send_turn(&Turn::new("open Notes")).expect("send");
    let early = wait_for_event(&engine, |event| matches!(event, EngineEvent::ToolCall(_)));
    assert_eq!(
        early,
        vec![
            EngineEvent::Step {
                id: "codex-cmd-1".into(),
                label: "Run a command".into(),
                status: StepStatus::Running,
            },
            EngineEvent::TextDelta("Opening.".into()),
            EngineEvent::Step {
                id: "codex-cmd-1".into(),
                label: "Run a command".into(),
                status: StepStatus::Done,
            },
            EngineEvent::ToolCall(flash_core::protocol::ToolCall {
                id: "call_open".into(),
                name: "app.open".into(),
                args: json!({"name": "Notes"}),
            }),
        ]
    );
    engine.on_tool_result(&ToolOutcome {
        id: "call_open".into(),
        ok: true,
        output: json!(null),
        error: None,
    });
    assert_eq!(drain_until(&engine, true), vec![EngineEvent::Finished]);
    let response = fake.wait_for(|value| value["id"] == 900);
    assert_eq!(response["result"]["success"], true);
    assert_eq!(response["result"]["contentItems"][0]["type"], "inputText");
    assert_eq!(response["result"]["contentItems"][0]["text"], "ok");
    let turn_request = fake
        .written()
        .into_iter()
        .find(|value| value["method"] == "turn/start")
        .expect("turn/start");
    assert_eq!(turn_request["params"]["threadId"], "thread-1");
    assert!(
        turn_request["params"]["input"][0]["text"]
            .as_str()
            .expect("text")
            .starts_with("open Notes")
    );
    drop(engine);
    assert!(fake.shutdowns() >= 1);
}

#[test]
fn codex_missing_binary_is_a_safe_brain_error() {
    let launcher: flash_core::engine::codex::CodexLauncher = Arc::new(|| {
        Err(EngineError::new(
            ErrorCode::BrainFailed,
            "codex is not installed",
        ))
    });
    let mut engine = Codex::with_launcher(launcher);
    engine.start(&codex_config(), &tool_specs()).expect("start");
    engine.send_turn(&Turn::new("hello")).expect("send");
    assert_eq!(
        drain_until(&engine, true),
        vec![EngineEvent::Failed {
            code: ErrorCode::BrainFailed,
            message: "codex is not installed".into(),
        }]
    );
}

#[test]
fn codex_signed_out_errors_are_safe_and_stick() {
    let fake = FakeCodex::new();
    fake.set_handshake_error(
        "thread/start",
        "Not logged in. Run codex login with sk-codex-secret",
    );
    let mut engine = Codex::with_launcher(fake.launcher());
    engine.start(&codex_config(), &tool_specs()).expect("start");
    engine.send_turn(&Turn::new("hello")).expect("send");
    let events = drain_until(&engine, true);
    assert_eq!(
        events,
        vec![EngineEvent::Failed {
            code: ErrorCode::BrainFailed,
            message: "codex is not signed in".into(),
        }]
    );
    assert!(!format!("{events:?}").contains("sk-codex-secret"));
    engine.send_turn(&Turn::new("again")).expect("send");
    assert_eq!(
        drain_until(&engine, true),
        vec![EngineEvent::Failed {
            code: ErrorCode::BrainFailed,
            message: "codex is not signed in".into(),
        }]
    );
}

#[test]
fn codex_cancel_interrupts_the_turn_and_answers_pending_calls() {
    let fake = FakeCodex::new();
    fake.set_turn_script(vec![
        r#"{"jsonrpc":"2.0","method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"{{turn}}","status":"inProgress"}}}"#,
        r#"{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"threadId":"thread-1","turnId":"{{turn}}","itemId":"m","delta":"Hel"}}"#,
        r#"{"jsonrpc":"2.0","id":901,"method":"item/tool/call","params":{"threadId":"thread-1","turnId":"{{turn}}","callId":"call_wait","tool":"screen_read","arguments":{}}}"#,
    ]);
    let mut engine = Codex::with_launcher(fake.launcher());
    engine.start(&codex_config(), &tool_specs()).expect("start");
    engine.send_turn(&Turn::new("hi")).expect("send");
    let early = wait_for_event(&engine, |event| matches!(event, EngineEvent::ToolCall(_)));
    assert!(
        early
            .iter()
            .any(|event| matches!(event, EngineEvent::TextDelta(text) if text == "Hel"))
    );
    engine.cancel();
    let interrupt = fake.wait_for(|value| value["method"] == "turn/interrupt");
    assert_eq!(interrupt["params"]["turnId"], "turn-1");
    let response = fake.wait_for(|value| value["id"] == 901);
    assert_eq!(response["result"]["success"], false);
    assert_eq!(response["result"]["errorMessage"], "cancelled");
    assert!(drain_until(&engine, false).is_empty());
    fake.set_turn_script(vec![
        r#"{"jsonrpc":"2.0","method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"{{turn}}","status":"inProgress"}}}"#,
        r#"{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"thread-1","turnId":"{{turn}}","item":{"type":"agentMessage","id":"m2","text":"Done."}}}"#,
        r#"{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"{{turn}}","status":"completed"}}}"#,
    ]);
    engine.send_turn(&Turn::new("again")).expect("send");
    assert_eq!(
        drain_until(&engine, true),
        vec![
            EngineEvent::TextDelta("Done.".into()),
            EngineEvent::Finished,
        ]
    );
    assert_eq!(fake.launches(), 1);
}

fn pump_events(
    session: &mut Session,
    mut initial: Vec<Outbound>,
    done: impl Fn(&[Outbound]) -> bool,
) -> Vec<Outbound> {
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut all = Vec::new();
    all.append(&mut initial);
    loop {
        all.extend(session.pump());
        if done(&all) {
            return all;
        }
        assert!(Instant::now() < deadline, "timed out; saw {all:?}");
        std::thread::sleep(Duration::from_millis(5));
    }
}

#[test]
fn session_warms_codex_from_config_and_keeps_it_warm_between_sessions() {
    let fake = FakeCodex::new();
    fake.set_turn_script(tool_turn_script());
    fake.expect_tool_response(900);
    fake.set_after_tool_script(tool_turn_after_script());
    let launcher = fake.launcher();
    let mut session =
        Session::new(move |_, _| Ok(Box::new(Codex::with_launcher(launcher.clone()))));
    let events = session.handle(Inbound::Config {
        brain: Some(codex_config()),
        settings: Settings::default(),
        speech: None,
    });
    assert!(events.is_empty());
    fake.wait_for(|value| value["method"] == "thread/start");
    assert_eq!(fake.launches(), 1);
    assert!(
        session
            .handle(Inbound::SessionStart)
            .iter()
            .any(|event| matches!(
                event,
                Outbound::State {
                    state: flash_core::protocol::SessionState::Listening
                }
            ))
    );
    let started = session.handle(Inbound::UserFinal {
        text: "help me with my notes".into(),
    });
    let events = pump_events(&mut session, started, |events| {
        events
            .iter()
            .any(|event| matches!(event, Outbound::ToolCall { .. }))
    });
    assert!(events.iter().any(|event| matches!(
        event,
        Outbound::Step { id, label, status: StepStatus::Running }
            if id == "codex-cmd-1" && label == "Run a command"
    )));
    assert!(events.iter().any(|event| matches!(
        event,
        Outbound::Step { label, status: StepStatus::Done, .. } if label == "Run a command"
    )));
    assert!(events.iter().any(|event| matches!(
        event,
        Outbound::Say { text, done: false } if text == "Opening."
    )));
    let call_id = events
        .iter()
        .find_map(|event| match event {
            Outbound::ToolCall { id, name, .. } if name == "app.open" => Some(id.clone()),
            _ => None,
        })
        .expect("app.open call");
    let after_tool = session.handle(Inbound::ToolResult {
        id: call_id,
        ok: true,
        output: json!(null),
        error: None,
    });
    let _events = pump_events(&mut session, after_tool, |events| {
        events.iter().any(|event| {
            matches!(
                event,
                Outbound::State {
                    state: flash_core::protocol::SessionState::Listening
                }
            )
        })
    });
    let _ = session.handle(Inbound::SessionStop {
        reason: flash_core::protocol::StopReason::Escape,
    });
    assert_eq!(fake.launches(), 1);
    assert_eq!(fake.shutdowns(), 0);
    let _ = session.handle(Inbound::Config {
        brain: None,
        settings: Settings::default(),
        speech: None,
    });
    assert_eq!(fake.shutdowns(), 1);
}
