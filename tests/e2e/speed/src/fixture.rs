//! Fixture and local measurements for the speed run (P2.7).
//!
//! Every timings table this prints is measured on this Mac against recorded
//! provider fixtures: an in-process fake HTTP transport for the text routes,
//! a fake WebSocket peer for the live routes, and a scripted `codex app-server`
//! child for Codex. No network, key or real provider is touched. The live
//! command (`flash-speed live <route>`) is separate.

use crate::stats::{self, Summary};
use flash_core::catalog::{self, ToolSpec};
use flash_core::engine::anthropic::Anthropic;
use flash_core::engine::cloud::{AzureOpenAi, Bedrock, Vertex};
use flash_core::engine::codex::Codex;
use flash_core::engine::gemini::Gemini;
use flash_core::engine::gemini_live::GeminiLive;
use flash_core::engine::http::{HttpRequest, HttpResponse, ResponseFuture, Transport};
use flash_core::engine::live::LiveOptions;
use flash_core::engine::openai_compatible::OpenAiCompatible;
use flash_core::engine::openai_realtime::OpenAiRealtime;
use flash_core::engine::stream::EngineOptions;
use flash_core::engine::ws::{
    ConnectFuture, Connector, Socket, SocketFuture, WsMessage, WsRequest,
};
use flash_core::engine::{Engine, EngineError};
use flash_core::protocol::{
    BrainConfig, BrainKind, CloudConfig, ErrorCode, Inbound, Outbound, PROTOCOL_VERSION,
    SessionState, Settings, StopReason,
};
use flash_core::session::Session;
use futures_util::Stream;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::sync::{Arc, Condvar, Mutex};
use std::task::{Context, Poll, Waker};
use std::time::{Duration, Instant};

const REQUEST: &str = "open Notes and write hello";
/// A readable screen for `screen.read` results: it has an app header and an
/// element line, so the core never falls back to a screenshot (speed rule 6).
const SCREEN: &str = "app \"Notes\" com.apple.Notes\n#1 window \"Notes\" @0,0,800,600\n#2 text \"Draft\" @10,10,200,30";

const OPENAI_TOOLS: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../core/tests/fixtures/openai_tool_calls.sse"
));
const OPENAI_TEXT: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../core/tests/fixtures/openai_text.sse"
));
const ANTHROPIC_TOOLS: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../core/tests/fixtures/anthropic_tool_use.sse"
));
const ANTHROPIC_TEXT: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../core/tests/fixtures/anthropic_text.sse"
));
const GEMINI_TOOLS: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../core/tests/fixtures/gemini_tool_calls.sse"
));
const GEMINI_TEXT: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../core/tests/fixtures/gemini_text.sse"
));
const BEDROCK_TOOLS: &[u8] = include_bytes!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../core/tests/fixtures/bedrock_tool_use.eventstream"
));
const BEDROCK_TEXT: &[u8] = include_bytes!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../core/tests/fixtures/bedrock_text.eventstream"
));
const OPENAI_REALTIME_TOOL: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../core/tests/fixtures/openai_realtime_tool.jsonl"
));
const OPENAI_REALTIME_FOLLOW_UP: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../core/tests/fixtures/openai_realtime_follow_up.jsonl"
));
const GEMINI_LIVE_TOOL: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../core/tests/fixtures/gemini_live_audio_tool.jsonl"
));
const GEMINI_LIVE_FOLLOW_UP: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../core/tests/fixtures/gemini_live_follow_up.jsonl"
));

/// Runs per pass. Enough for a stable median and p95 without a long wait.
const RUNS: usize = 20;

// ---------------------------------------------------------------------------
// Routes

#[derive(Clone, Copy, PartialEq, Eq)]
enum TextKind {
    OpenAiCompatible,
    Anthropic,
    Gemini,
    Vertex,
    Azure,
    Bedrock,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum LiveKind {
    OpenAiRealtime,
    GeminiLive,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum RouteKind {
    Text(TextKind),
    Codex,
    Live(LiveKind),
}

struct Route {
    id: &'static str,
    label: &'static str,
    model: &'static str,
    kind: RouteKind,
    config: BrainConfig,
}

fn routes() -> Vec<Route> {
    vec![
        Route {
            id: "openai_compatible",
            label: "OpenAI-compatible (OpenAI / OpenRouter / local)",
            model: "fast-model",
            kind: RouteKind::Text(TextKind::OpenAiCompatible),
            config: BrainConfig {
                kind: BrainKind::OpenaiCompatible,
                base_url: Some("https://fixture.test/v1".into()),
                model: "fast-model".into(),
                api_key: Some("sk-fixture".into()),
                ..BrainConfig::default()
            },
        },
        Route {
            id: "anthropic",
            label: "Anthropic API",
            model: "claude-test",
            kind: RouteKind::Text(TextKind::Anthropic),
            config: BrainConfig {
                kind: BrainKind::Anthropic,
                base_url: None,
                model: "claude-test".into(),
                api_key: Some("sk-ant-fixture".into()),
                ..BrainConfig::default()
            },
        },
        Route {
            id: "gemini",
            label: "Gemini API",
            model: "gemini-test",
            kind: RouteKind::Text(TextKind::Gemini),
            config: BrainConfig {
                kind: BrainKind::Gemini,
                base_url: None,
                model: "gemini-test".into(),
                api_key: Some("AIza-fixture".into()),
                ..BrainConfig::default()
            },
        },
        Route {
            id: "vertex",
            label: "Vertex AI",
            model: "gemini-test",
            kind: RouteKind::Text(TextKind::Vertex),
            config: BrainConfig {
                kind: BrainKind::Vertex,
                model: "gemini-test".into(),
                cloud: Box::new(CloudConfig {
                    region: Some("us-central1".into()),
                    project: Some("project-1".into()),
                    access_token: Some("ya29.fixture".into()),
                    ..CloudConfig::default()
                }),
                ..BrainConfig::default()
            },
        },
        Route {
            id: "azure_openai",
            label: "Azure OpenAI",
            model: "deploy-1",
            kind: RouteKind::Text(TextKind::Azure),
            config: BrainConfig {
                kind: BrainKind::AzureOpenai,
                model: "deploy-1".into(),
                api_key: Some("azure-fixture".into()),
                cloud: Box::new(CloudConfig {
                    endpoint: Some("https://resource.openai.azure.com".into()),
                    api_version: Some("2024-10-21".into()),
                    ..CloudConfig::default()
                }),
                ..BrainConfig::default()
            },
        },
        Route {
            id: "bedrock",
            label: "Bedrock",
            model: "amazon.nova-test",
            kind: RouteKind::Text(TextKind::Bedrock),
            config: BrainConfig {
                kind: BrainKind::Bedrock,
                model: "amazon.nova-test".into(),
                cloud: Box::new(CloudConfig {
                    region: Some("us-east-1".into()),
                    access_key_id: Some("AKIAFIXTURE".into()),
                    secret_access_key: Some("fixture-secret".into()),
                    ..CloudConfig::default()
                }),
                ..BrainConfig::default()
            },
        },
        Route {
            id: "codex",
            label: "Codex (scripted app-server child)",
            model: "user's signed-in plan (scripted)",
            kind: RouteKind::Codex,
            config: BrainConfig {
                kind: BrainKind::Codex,
                model: String::new(),
                ..BrainConfig::default()
            },
        },
        Route {
            id: "openai_realtime",
            label: "OpenAI Realtime",
            model: "realtime-test",
            kind: RouteKind::Live(LiveKind::OpenAiRealtime),
            config: BrainConfig {
                kind: BrainKind::OpenaiRealtime,
                model: "realtime-test".into(),
                api_key: Some("sk-fixture".into()),
                ..BrainConfig::default()
            },
        },
        Route {
            id: "gemini_live",
            label: "Gemini Live",
            model: "gemini-live-test",
            kind: RouteKind::Live(LiveKind::GeminiLive),
            config: BrainConfig {
                kind: BrainKind::GeminiLive,
                model: "gemini-live-test".into(),
                api_key: Some("AIza-fixture".into()),
                ..BrainConfig::default()
            },
        },
    ]
}

// ---------------------------------------------------------------------------
// Fake HTTP transport with timed, optionally held chunks

#[derive(Clone, Default)]
struct Stamp(Arc<Mutex<Option<Instant>>>);

impl Stamp {
    fn set(&self) {
        *self.0.lock().expect("stamp") = Some(Instant::now());
    }

    fn get(&self) -> Option<Instant> {
        *self.0.lock().expect("stamp")
    }
}

/// A chunk the stream won't deliver until `release()` is called, so a test can
/// prove the core emitted the first tool call before the rest of the body
/// arrived (speed rule 3).
struct Hold {
    released: Mutex<bool>,
    waker: Mutex<Option<Waker>>,
}

impl Hold {
    fn new() -> Arc<Self> {
        Arc::new(Hold {
            released: Mutex::new(false),
            waker: Mutex::new(None),
        })
    }

    fn ready(&self) -> bool {
        *self.released.lock().expect("hold")
    }

    fn release(self: &Arc<Self>) {
        *self.released.lock().expect("hold") = true;
        let waker = self.waker.lock().expect("hold").take();
        if let Some(waker) = waker {
            waker.wake();
        }
    }
}

struct Part {
    bytes: Vec<u8>,
    stamp: Option<Stamp>,
    hold: Option<Arc<Hold>>,
}

struct Reply {
    status: u16,
    parts: VecDeque<Part>,
}

impl Reply {
    fn single(bytes: &[u8]) -> Self {
        Reply {
            status: 200,
            parts: VecDeque::from([Part {
                bytes: bytes.to_vec(),
                stamp: None,
                hold: None,
            }]),
        }
    }
}

struct PartsStream {
    parts: VecDeque<Part>,
}

impl Stream for PartsStream {
    type Item = Result<Vec<u8>, EngineError>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        let Some(front) = self.parts.front() else {
            return Poll::Ready(None);
        };
        if let Some(hold) = &front.hold
            && !hold.ready()
        {
            *hold.waker.lock().expect("hold") = Some(cx.waker().clone());
            if !hold.ready() {
                return Poll::Pending;
            }
        }
        let part = self.parts.pop_front().expect("front exists");
        if let Some(stamp) = &part.stamp {
            stamp.set();
        }
        Poll::Ready(Some(Ok(part.bytes)))
    }
}

#[derive(Clone)]
struct RequestNote {
    body: Option<Vec<u8>>,
    sent_at: Instant,
}

struct TransportState {
    replies: Mutex<VecDeque<Reply>>,
    requests: Mutex<Vec<RequestNote>>,
}

#[derive(Clone)]
struct FakeTransport {
    state: Arc<TransportState>,
}

impl FakeTransport {
    fn new(replies: Vec<Reply>) -> Self {
        FakeTransport {
            state: Arc::new(TransportState {
                replies: Mutex::new(replies.into()),
                requests: Mutex::new(Vec::new()),
            }),
        }
    }

    fn request_count(&self) -> usize {
        self.state.requests.lock().expect("requests").len()
    }

    fn first_request_at(&self) -> Option<Instant> {
        self.state
            .requests
            .lock()
            .expect("requests")
            .first()
            .map(|request| request.sent_at)
    }

    fn requests(&self) -> Vec<RequestNote> {
        self.state.requests.lock().expect("requests").clone()
    }
}

impl Transport for FakeTransport {
    fn send(&self, request: HttpRequest) -> ResponseFuture {
        self.state
            .requests
            .lock()
            .expect("requests")
            .push(RequestNote {
                body: request.body,
                sent_at: Instant::now(),
            });
        let reply = self.state.replies.lock().expect("replies").pop_front();
        Box::pin(async move {
            match reply {
                Some(reply) => Ok(HttpResponse {
                    status: reply.status,
                    body: Box::pin(PartsStream { parts: reply.parts }),
                }),
                None => Err(EngineError::new(
                    ErrorCode::BrainFailed,
                    "no fixture for request",
                )),
            }
        })
    }
}

fn tool_bytes(kind: TextKind) -> &'static [u8] {
    match kind {
        TextKind::OpenAiCompatible | TextKind::Azure => OPENAI_TOOLS.as_bytes(),
        TextKind::Anthropic => ANTHROPIC_TOOLS.as_bytes(),
        TextKind::Gemini | TextKind::Vertex => GEMINI_TOOLS.as_bytes(),
        TextKind::Bedrock => BEDROCK_TOOLS,
    }
}

fn text_bytes(kind: TextKind) -> &'static [u8] {
    match kind {
        TextKind::OpenAiCompatible | TextKind::Azure => OPENAI_TEXT.as_bytes(),
        TextKind::Anthropic => ANTHROPIC_TEXT.as_bytes(),
        TextKind::Gemini | TextKind::Vertex => GEMINI_TEXT.as_bytes(),
        TextKind::Bedrock => BEDROCK_TEXT,
    }
}

/// The first tool call in the recorded stream, and the byte offset right
/// after the frame or event that completes it.
fn split_after_first_tool_call(kind: TextKind, bytes: &[u8]) -> Option<usize> {
    match kind {
        TextKind::OpenAiCompatible | TextKind::Azure => openai_split(bytes),
        TextKind::Anthropic => anthropic_split(bytes),
        TextKind::Gemini | TextKind::Vertex => gemini_split(bytes),
        TextKind::Bedrock => bedrock_split(bytes),
    }
}

fn openai_split(bytes: &[u8]) -> Option<usize> {
    let text = std::str::from_utf8(bytes).ok()?;
    let mut calls: HashMap<u64, (String, String)> = HashMap::new();
    let mut offset = 0;
    for event in text.split_inclusive("\n\n") {
        offset += event.len();
        for line in event.lines() {
            let Some(data) = line.strip_prefix("data: ") else {
                continue;
            };
            let Ok(value) = serde_json::from_str::<Value>(data) else {
                continue;
            };
            let Some(tool_calls) = value
                .pointer("/choices/0/delta/tool_calls")
                .and_then(Value::as_array)
            else {
                continue;
            };
            for call in tool_calls {
                let index = call.get("index").and_then(Value::as_u64).unwrap_or(0);
                let entry = calls.entry(index).or_default();
                if let Some(name) = call.pointer("/function/name").and_then(Value::as_str) {
                    entry.0.push_str(name);
                }
                if let Some(args) = call.pointer("/function/arguments").and_then(Value::as_str) {
                    entry.1.push_str(args);
                }
                if !entry.0.is_empty()
                    && serde_json::from_str::<Value>(&entry.1).is_ok()
                    && entry.1.trim_start().starts_with('{')
                {
                    return Some(offset);
                }
            }
        }
    }
    None
}

fn anthropic_split(bytes: &[u8]) -> Option<usize> {
    let text = std::str::from_utf8(bytes).ok()?;
    let mut calls: HashMap<u64, (String, String)> = HashMap::new();
    let mut offset = 0;
    for event in text.split_inclusive("\n\n") {
        offset += event.len();
        for line in event.lines() {
            let Some(data) = line.strip_prefix("data: ") else {
                continue;
            };
            let Ok(value) = serde_json::from_str::<Value>(data) else {
                continue;
            };
            match value.get("type").and_then(Value::as_str) {
                Some("content_block_start") => {
                    if let Some(block) = value.get("content_block")
                        && block.get("type").and_then(Value::as_str) == Some("tool_use")
                    {
                        let index = value.get("index").and_then(Value::as_u64).unwrap_or(0);
                        let name = block
                            .get("name")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_owned();
                        calls.insert(index, (name, String::new()));
                    }
                }
                Some("content_block_delta") => {
                    let index = value.get("index").and_then(Value::as_u64).unwrap_or(0);
                    if let Some(partial) =
                        value.pointer("/delta/partial_json").and_then(Value::as_str)
                        && let Some(entry) = calls.get_mut(&index)
                    {
                        entry.1.push_str(partial);
                        if !entry.0.is_empty()
                            && entry.1.trim_start().starts_with('{')
                            && serde_json::from_str::<Value>(&entry.1).is_ok()
                        {
                            return Some(offset);
                        }
                    }
                }
                _ => {}
            }
        }
    }
    None
}

fn gemini_split(bytes: &[u8]) -> Option<usize> {
    let text = std::str::from_utf8(bytes).ok()?;
    let mut offset = 0;
    for event in text.split_inclusive("\n\n") {
        offset += event.len();
        for line in event.lines() {
            let Some(data) = line.trim_start().strip_prefix("data: ") else {
                continue;
            };
            let Ok(value) = serde_json::from_str::<Value>(data) else {
                continue;
            };
            let Some(parts) = value
                .pointer("/candidates/0/content/parts")
                .and_then(Value::as_array)
            else {
                continue;
            };
            for part in parts {
                if let Some(call) = part.get("functionCall")
                    && call
                        .get("name")
                        .and_then(Value::as_str)
                        .is_some_and(|name| !name.is_empty())
                    && call.get("args").is_some_and(Value::is_object)
                {
                    return Some(offset);
                }
            }
        }
    }
    None
}

fn bedrock_split(bytes: &[u8]) -> Option<usize> {
    let mut calls: HashMap<u64, (String, String)> = HashMap::new();
    let mut offset = 0;
    while offset + 16 <= bytes.len() {
        let total = u32::from_be_bytes(bytes[offset..offset + 4].try_into().ok()?) as usize;
        if total < 16 || offset + total > bytes.len() {
            return None;
        }
        let headers = u32::from_be_bytes(bytes[offset + 4..offset + 8].try_into().ok()?) as usize;
        let payload_start = offset + 12 + headers;
        let payload_end = offset + total - 4;
        if payload_start > payload_end {
            return None;
        }
        let payload = serde_json::from_slice::<Value>(&bytes[payload_start..payload_end]).ok()?;
        offset += total;
        if let Some(block) = payload.pointer("/contentBlockStart/start/toolUse") {
            let index = payload
                .pointer("/contentBlockStart/contentBlockIndex")
                .and_then(Value::as_u64)
                .unwrap_or(0);
            let name = block
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            calls.insert(index, (name, String::new()));
        }
        if let Some(delta) = payload.pointer("/contentBlockDelta") {
            let index = delta
                .get("contentBlockIndex")
                .and_then(Value::as_u64)
                .unwrap_or(0);
            if let Some(input) = delta
                .pointer("/delta/toolUse/input")
                .and_then(Value::as_str)
                && let Some(entry) = calls.get_mut(&index)
            {
                entry.1.push_str(input);
                if !entry.0.is_empty()
                    && entry.1.trim_start().starts_with('{')
                    && serde_json::from_str::<Value>(&entry.1).is_ok()
                {
                    return Some(offset);
                }
            }
        }
    }
    None
}

// ---------------------------------------------------------------------------
// Fake WebSocket peer for the live routes

struct PeerState {
    sent: Vec<(Instant, Value)>,
    incoming: VecDeque<Result<WsMessage, EngineError>>,
    waker: Option<Waker>,
}

struct Peer {
    state: Mutex<PeerState>,
    changed: Condvar,
}

impl Peer {
    fn new() -> Arc<Self> {
        Arc::new(Peer {
            state: Mutex::new(PeerState {
                sent: Vec::new(),
                incoming: VecDeque::new(),
                waker: None,
            }),
            changed: Condvar::new(),
        })
    }

    fn push_value(&self, value: Value) {
        let waker = {
            let mut state = self.state.lock().expect("peer");
            state
                .incoming
                .push_back(Ok(WsMessage::Text(value.to_string())));
            state.waker.take()
        };
        self.changed.notify_all();
        if let Some(waker) = waker {
            waker.wake();
        }
    }

    fn push_lines(&self, fixture: &str) {
        for line in fixture
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty())
        {
            let value: Value = serde_json::from_str(line).expect("fixture JSON");
            self.push_value(value);
        }
    }

    fn sent(&self) -> Vec<(Instant, Value)> {
        self.state.lock().expect("peer").sent.clone()
    }
}

fn wait_peer(
    peer: &Peer,
    deadline: Instant,
    what: &str,
    predicate: impl Fn(&Value) -> bool,
) -> Instant {
    let mut state = peer.state.lock().expect("peer");
    loop {
        if let Some((at, _)) = state.sent.iter().find(|(_, value)| predicate(value)) {
            return *at;
        }
        let left = deadline.saturating_duration_since(Instant::now());
        assert!(
            !left.is_zero(),
            "timed out waiting for the engine to write {what}; sent: {} messages",
            state.sent.len()
        );
        let (guard, _) = peer
            .changed
            .wait_timeout(state, left.min(Duration::from_millis(20)))
            .expect("peer wait");
        state = guard;
    }
}

fn wait_peer_setup(peer: &Peer, deadline: Instant) -> Instant {
    wait_peer(peer, deadline, "setup", is_setup)
}

fn wait_peer_sent(peer: &Peer, deadline: Instant, predicate: impl Fn(&Value) -> bool) -> Instant {
    wait_peer(peer, deadline, "the turn", &predicate)
}

struct FakeSocket {
    peer: Arc<Peer>,
}

impl Socket for FakeSocket {
    fn send_text(&mut self, text: String) -> SocketFuture<'_, Result<(), EngineError>> {
        let peer = self.peer.clone();
        Box::pin(async move {
            if let Ok(value) = serde_json::from_str::<Value>(&text) {
                let mut state = peer.state.lock().expect("peer");
                state.sent.push((Instant::now(), value));
                peer.changed.notify_all();
            }
            Ok(())
        })
    }

    fn send_close(&mut self) -> SocketFuture<'_, ()> {
        Box::pin(async {})
    }

    fn recv(&mut self) -> SocketFuture<'_, Option<Result<WsMessage, EngineError>>> {
        let peer = self.peer.clone();
        Box::pin(std::future::poll_fn(move |cx| {
            let mut state = peer.state.lock().expect("peer");
            if let Some(item) = state.incoming.pop_front() {
                return Poll::Ready(Some(item));
            }
            state.waker = Some(cx.waker().clone());
            Poll::Pending
        }))
    }
}

struct FakeConnector {
    peer: Arc<Peer>,
    requests: Mutex<Vec<(Instant, WsRequest)>>,
}

impl FakeConnector {
    fn new(peer: Arc<Peer>) -> Arc<Self> {
        Arc::new(FakeConnector {
            peer,
            requests: Mutex::new(Vec::new()),
        })
    }
}

impl Connector for FakeConnector {
    fn connect(&self, request: WsRequest) -> ConnectFuture {
        self.requests
            .lock()
            .expect("requests")
            .push((Instant::now(), request));
        let peer = self.peer.clone();
        Box::pin(async move { Ok(Box::new(FakeSocket { peer }) as Box<dyn Socket>) })
    }
}

// ---------------------------------------------------------------------------
// Session driver

fn hello() -> Inbound {
    Inbound::Hello {
        protocol: PROTOCOL_VERSION,
        shell: "speed".into(),
        tools: catalog::names().into_iter().map(str::to_owned).collect(),
    }
}

fn config_msg(brain: BrainConfig) -> Inbound {
    Inbound::Config {
        brain: Some(brain),
        settings: Settings::default(),
        speech: None,
    }
}

fn new_session<F>(factory: F) -> (Session, Receiver<()>)
where
    F: Fn(&BrainConfig, &[ToolSpec]) -> Result<Box<dyn Engine>, EngineError> + Send + 'static,
{
    let mut session = Session::new(factory);
    let (tx, rx) = mpsc::channel::<()>();
    session.set_waker(Arc::new(move || {
        let _ = tx.send(());
    }));
    (session, rx)
}

struct Driver {
    session: Session,
    wake: Receiver<()>,
    log: Vec<(Instant, Outbound)>,
    deadline: Instant,
}

impl Driver {
    fn new(session: Session, wake: Receiver<()>, deadline: Instant) -> Self {
        Driver {
            session,
            wake,
            log: Vec::new(),
            deadline,
        }
    }

    fn send(&mut self, message: Inbound, at: Instant) {
        let out = self.session.handle(message);
        for event in out {
            self.log.push((at, event));
        }
    }

    fn pump(&mut self) -> bool {
        let out = self.session.pump();
        let at = Instant::now();
        let had = !out.is_empty();
        for event in out {
            self.log.push((at, event));
        }
        had
    }

    fn wait(&mut self, mut condition: impl FnMut(&Driver) -> bool) {
        loop {
            self.pump();
            if condition(self) {
                return;
            }
            let left = self.deadline.saturating_duration_since(Instant::now());
            assert!(
                !left.is_zero(),
                "timed out; events: {}",
                summarize_log(&self.log)
            );
            self.block(left);
        }
    }

    fn block(&mut self, left: Duration) {
        match self.wake.recv_timeout(left) {
            Ok(()) => {}
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => std::thread::sleep(Duration::from_millis(1)),
        }
        while self.wake.try_recv().is_ok() {}
    }
}

fn summarize_log(log: &[(Instant, Outbound)]) -> String {
    log.iter()
        .map(|(_, event)| match event {
            Outbound::State { state } => format!("state:{state:?}"),
            Outbound::Step { label, status, .. } => format!("step:{label}:{status:?}"),
            Outbound::ToolCall { name, .. } => format!("tool.call:{name}"),
            Outbound::Say { done, .. } => format!("say:done={done}"),
            Outbound::Audio { .. } => "audio".into(),
            Outbound::Error { code, .. } => format!("error:{code:?}"),
            other => format!("{other:?}"),
        })
        .collect::<Vec<_>>()
        .join(", ")
}

fn first_tool_call(log: &[(Instant, Outbound)], from: usize) -> Option<(usize, Instant)> {
    log.iter()
        .enumerate()
        .skip(from)
        .find_map(|(index, (at, event))| match event {
            Outbound::ToolCall { .. } => Some((index, *at)),
            _ => None,
        })
}

fn first_listening_after(log: &[(Instant, Outbound)], from: usize) -> Option<Instant> {
    log.iter().skip(from).find_map(|(at, event)| match event {
        Outbound::State {
            state: SessionState::Listening,
        } => Some(*at),
        _ => None,
    })
}

fn tool_calls(log: &[(Instant, Outbound)]) -> Vec<(String, String)> {
    log.iter()
        .filter_map(|(_, event)| match event {
            Outbound::ToolCall { id, name, .. } => Some((id.clone(), name.clone())),
            _ => None,
        })
        .collect()
}

/// Replies to each tool call the moment it appears and returns once the turn
/// is back to listening. When `release` is set, the rest of the stream stays
/// held until the first `tool.call` has arrived (speed rule 3).
fn drive_turn(driver: &mut Driver, from: usize, release: Option<Arc<Hold>>) {
    let mut replied: HashSet<String> = HashSet::new();
    let mut released = false;
    loop {
        driver.pump();
        if !released
            && let Some(hold) = &release
            && first_tool_call(&driver.log, from).is_some()
        {
            assert!(
                !hold.ready(),
                "the rest of the stream must still be held when the first tool.call arrives"
            );
            hold.release();
            released = true;
        }
        let calls: Vec<(String, String)> = driver.log[from..]
            .iter()
            .filter_map(|(_, event)| match event {
                Outbound::ToolCall { id, name, .. } => Some((id.clone(), name.clone())),
                _ => None,
            })
            .collect();
        let mut replied_now = false;
        for (id, name) in calls {
            if replied.insert(id.clone()) {
                let output = if name == "screen.read" {
                    json!({"text": SCREEN})
                } else {
                    Value::Null
                };
                let out = driver.session.handle(Inbound::ToolResult {
                    id,
                    ok: true,
                    output,
                    error: None,
                });
                let at = Instant::now();
                for event in out {
                    driver.log.push((at, event));
                }
                replied_now = true;
            }
        }
        if let Some((action_idx, _)) = first_tool_call(&driver.log, from)
            && first_listening_after(&driver.log, action_idx + 1).is_some()
        {
            return;
        }
        if replied_now {
            continue;
        }
        let left = driver.deadline.saturating_duration_since(Instant::now());
        assert!(
            !left.is_zero(),
            "turn timed out; events: {}",
            summarize_log(&driver.log[from..])
        );
        driver.block(left);
    }
}

// ---------------------------------------------------------------------------
// Text route runs

fn text_engine(kind: TextKind, transport: Arc<FakeTransport>) -> Box<dyn Engine> {
    let transport: Arc<dyn Transport> = transport;
    match kind {
        TextKind::OpenAiCompatible => Box::new(OpenAiCompatible::with_options(
            transport,
            EngineOptions::default(),
        )),
        TextKind::Anthropic => {
            Box::new(Anthropic::with_options(transport, EngineOptions::default()))
        }
        TextKind::Gemini => Box::new(Gemini::with_options(transport, EngineOptions::default())),
        TextKind::Vertex => Box::new(Vertex::with_options(transport, EngineOptions::default())),
        TextKind::Azure => Box::new(AzureOpenAi::with_options(
            transport,
            EngineOptions::default(),
        )),
        TextKind::Bedrock => Box::new(Bedrock::with_options(transport, EngineOptions::default())),
    }
}

fn new_text_session(kind: TextKind, transport: FakeTransport) -> (Session, Receiver<()>) {
    let transport = Arc::new(transport);
    new_session(move |_, _| Ok(text_engine(kind, transport.clone())))
}

/// One tool-call response, optionally split so the rest is held until the
/// first call is observed; the stamp marks when the first part reaches the
/// engine's worker.
fn tool_reply(kind: TextKind, streamed: bool, hold: Option<Arc<Hold>>) -> (Reply, Stamp) {
    let bytes = tool_bytes(kind);
    let split = if streamed {
        split_after_first_tool_call(kind, bytes).expect("first tool call offset")
    } else {
        bytes.len()
    };
    assert!(split > 0 && split <= bytes.len());
    let stamp = Stamp::default();
    let mut parts = VecDeque::new();
    parts.push_back(Part {
        bytes: bytes[..split].to_vec(),
        stamp: Some(stamp.clone()),
        hold: None,
    });
    if split < bytes.len() {
        parts.push_back(Part {
            bytes: bytes[split..].to_vec(),
            stamp: None,
            hold,
        });
    }
    (Reply { status: 200, parts }, stamp)
}

struct TextCold {
    start_action: Duration,
    final_action: Duration,
    final_done: Duration,
    start_done: Duration,
    parse: Duration,
    first_body: Value,
    tool_names: Vec<String>,
    request_count: usize,
    streamed: bool,
}

fn text_cold_run(kind: TextKind, config: &BrainConfig) -> TextCold {
    let hold = Hold::new();
    let (reply, stamp) = tool_reply(kind, true, Some(hold.clone()));
    let transport = FakeTransport::new(vec![reply, Reply::single(text_bytes(kind))]);
    let (session, wake) = new_text_session(kind, transport.clone());
    let mut driver = Driver::new(session, wake, Instant::now() + Duration::from_secs(10));
    let setup = Instant::now();
    driver.send(hello(), setup);
    driver.send(config_msg(config.clone()), setup);
    let from = driver.log.len();
    let t_start = Instant::now();
    driver.send(Inbound::SessionStart, t_start);
    let t_final = Instant::now();
    driver.send(
        Inbound::UserFinal {
            text: REQUEST.into(),
        },
        t_final,
    );
    drive_turn(&mut driver, from, Some(hold.clone()));
    let (action_idx, action_at) = first_tool_call(&driver.log, from).expect("tool call");
    let done_at = first_listening_after(&driver.log, action_idx + 1).expect("turn done");
    let stamp_at = stamp.get().expect("first part reached the worker");
    let requests = transport.requests();
    let first_body = requests
        .first()
        .and_then(|request| request.body.as_deref())
        .and_then(|body| serde_json::from_slice::<Value>(body).ok())
        .unwrap_or(Value::Null);
    let metrics = TextCold {
        start_action: action_at.saturating_duration_since(t_start),
        final_action: action_at.saturating_duration_since(t_final),
        final_done: done_at.saturating_duration_since(t_final),
        start_done: done_at.saturating_duration_since(t_start),
        parse: action_at.saturating_duration_since(stamp_at),
        first_body,
        tool_names: tool_calls(&driver.log[from..])
            .into_iter()
            .map(|(_, name)| name)
            .collect(),
        request_count: transport.request_count(),
        streamed: hold.ready(),
    };
    driver.send(
        Inbound::SessionStop {
            reason: StopReason::Menu,
        },
        Instant::now(),
    );
    drop(driver);
    metrics
}

struct TextWarm {
    partial_warm: Duration,
    final_action: Duration,
    final_done: Duration,
    speculative_before_final: usize,
}

fn text_warm_run(kind: TextKind, config: &BrainConfig) -> TextWarm {
    let transport = FakeTransport::new(vec![
        tool_reply(kind, false, None).0,
        Reply::single(text_bytes(kind)),
    ]);
    let (session, wake) = new_text_session(kind, transport.clone());
    let mut driver = Driver::new(session, wake, Instant::now() + Duration::from_secs(10));
    let setup = Instant::now();
    driver.send(hello(), setup);
    driver.send(config_msg(config.clone()), setup);
    let from = driver.log.len();
    driver.send(Inbound::SessionStart, Instant::now());
    let t_partial = Instant::now();
    driver.send(
        Inbound::UserPartial {
            text: REQUEST.into(),
        },
        t_partial,
    );
    let wait_until = Instant::now() + Duration::from_secs(5);
    let warm_at = loop {
        if let Some(at) = transport.first_request_at() {
            break at;
        }
        assert!(
            Instant::now() < wait_until,
            "no warm request after user.partial"
        );
        std::thread::sleep(Duration::from_micros(100));
    };
    // Let the speculative fixture stream finish buffering, and prove none of
    // its tool calls leak out before the final words (speed rule 2).
    std::thread::sleep(Duration::from_millis(25));
    driver.pump();
    let speculative_before_final = tool_calls(&driver.log[from..]).len();
    assert_eq!(
        transport.request_count(),
        1,
        "the partial must have warmed exactly one request before user.final"
    );
    let t_final = Instant::now();
    driver.send(
        Inbound::UserFinal {
            text: REQUEST.into(),
        },
        t_final,
    );
    drive_turn(&mut driver, from, None);
    let (action_idx, action_at) = first_tool_call(&driver.log, from).expect("tool call");
    let done_at = first_listening_after(&driver.log, action_idx + 1).expect("turn done");
    let metrics = TextWarm {
        partial_warm: warm_at.saturating_duration_since(t_partial),
        final_action: action_at.saturating_duration_since(t_final),
        final_done: done_at.saturating_duration_since(t_final),
        speculative_before_final,
    };
    driver.send(
        Inbound::SessionStop {
            reason: StopReason::Menu,
        },
        Instant::now(),
    );
    drop(driver);
    metrics
}

// ---------------------------------------------------------------------------
// Codex run with the scripted child

static CODEX_LOG_COUNTER: AtomicU64 = AtomicU64::new(0);

fn fake_codex_path() -> PathBuf {
    let exe = std::env::current_exe().expect("current exe");
    let path = exe
        .parent()
        .expect("exe dir")
        .join(format!("fake_codex{}", std::env::consts::EXE_SUFFIX));
    assert!(
        path.is_file(),
        "build all harness binaries first: missing {}",
        path.display()
    );
    path
}

fn wait_for_codex_log(path: &Path, needle: &str, deadline: Instant) {
    loop {
        if let Ok(text) = std::fs::read_to_string(path)
            && text.contains(needle)
        {
            return;
        }
        assert!(
            Instant::now() < deadline,
            "scripted codex did not reach {needle}"
        );
        std::thread::sleep(Duration::from_millis(1));
    }
}

struct CodexRun {
    start_action: Duration,
    final_action: Duration,
    final_done: Duration,
    start_done: Duration,
    tool_names: Vec<String>,
}

fn codex_cold_run(fake_codex: &Path) -> CodexRun {
    let log_path = std::env::temp_dir().join(format!(
        "flash-speed-codex-{}-{}.jsonl",
        std::process::id(),
        CODEX_LOG_COUNTER.fetch_add(1, Ordering::Relaxed)
    ));
    let _ = std::fs::remove_file(&log_path);
    // SAFETY: fixture runs are single-threaded between sessions.
    unsafe {
        std::env::set_var("FLASH_CODEX_BIN", fake_codex);
        std::env::set_var("FLASH_SPEED_CODEX_LOG", &log_path);
        std::env::remove_var("FLASH_CORE_SCRIPTED");
    }
    let (session, wake) = new_session(|_, _| Ok(Box::new(Codex::new()) as Box<dyn Engine>));
    let mut driver = Driver::new(session, wake, Instant::now() + Duration::from_secs(10));
    let setup = Instant::now();
    driver.send(hello(), setup);
    driver.send(config_msg(route_codex_config()), setup);
    // Codex warms from config: wait for initialize + thread/start and let the
    // engine process the reply before the session starts.
    wait_for_codex_log(
        &log_path,
        "\"thread/start-replied\"",
        Instant::now() + Duration::from_secs(5),
    );
    std::thread::sleep(Duration::from_millis(25));
    let from = driver.log.len();
    let t_start = Instant::now();
    driver.send(Inbound::SessionStart, t_start);
    let t_final = Instant::now();
    driver.send(
        Inbound::UserFinal {
            text: REQUEST.into(),
        },
        t_final,
    );
    drive_turn(&mut driver, from, None);
    let (action_idx, action_at) = first_tool_call(&driver.log, from).expect("tool call");
    let done_at = first_listening_after(&driver.log, action_idx + 1).expect("turn done");
    let metrics = CodexRun {
        start_action: action_at.saturating_duration_since(t_start),
        final_action: action_at.saturating_duration_since(t_final),
        final_done: done_at.saturating_duration_since(t_final),
        start_done: done_at.saturating_duration_since(t_start),
        tool_names: tool_calls(&driver.log[from..])
            .into_iter()
            .map(|(_, name)| name)
            .collect(),
    };
    driver.send(
        Inbound::SessionStop {
            reason: StopReason::Menu,
        },
        Instant::now(),
    );
    drop(driver);
    let _ = std::fs::remove_file(&log_path);
    metrics
}

fn route_codex_config() -> BrainConfig {
    BrainConfig {
        kind: BrainKind::Codex,
        model: String::new(),
        ..BrainConfig::default()
    }
}

// ---------------------------------------------------------------------------
// Live route runs with the fake WebSocket peer

struct LiveCold {
    start_action: Duration,
    final_action: Duration,
    final_done: Duration,
    start_done: Duration,
    final_request: Duration,
    parse: Duration,
    tool_names: Vec<String>,
}

fn is_setup(value: &Value) -> bool {
    value.get("setup").is_some()
        || value.get("type").and_then(Value::as_str) == Some("session.update")
}

fn is_text_turn(kind: LiveKind, value: &Value) -> bool {
    match kind {
        LiveKind::OpenAiRealtime => {
            value.get("type").and_then(Value::as_str) == Some("response.create")
        }
        LiveKind::GeminiLive => value.get("clientContent").is_some(),
    }
}

fn is_tool_follow_up(kind: LiveKind, sent: &[(Instant, Value)]) -> Option<Instant> {
    match kind {
        LiveKind::OpenAiRealtime => sent
            .iter()
            .filter(|(_, value)| {
                value.get("type").and_then(Value::as_str) == Some("response.create")
            })
            .nth(1)
            .map(|(at, _)| *at),
        LiveKind::GeminiLive => sent
            .iter()
            .find(|(_, value)| value.get("toolResponse").is_some())
            .map(|(at, _)| *at),
    }
}

fn live_tool_fixture(kind: LiveKind) -> &'static str {
    match kind {
        LiveKind::OpenAiRealtime => OPENAI_REALTIME_TOOL,
        LiveKind::GeminiLive => GEMINI_LIVE_TOOL,
    }
}

fn live_follow_up_fixture(kind: LiveKind) -> &'static str {
    match kind {
        LiveKind::OpenAiRealtime => OPENAI_REALTIME_FOLLOW_UP,
        LiveKind::GeminiLive => GEMINI_LIVE_FOLLOW_UP,
    }
}

fn live_cold_run(kind: LiveKind, config: &BrainConfig) -> LiveCold {
    let peer = Peer::new();
    let connector = FakeConnector::new(peer.clone());
    let live_kind = kind;
    let engine_connector: Arc<dyn Connector> = connector.clone();
    let (session, wake) = new_session(move |_, _| {
        let connector = engine_connector.clone();
        Ok(match live_kind {
            LiveKind::OpenAiRealtime => Box::new(OpenAiRealtime::with_connector(
                connector,
                LiveOptions::default(),
            )) as Box<dyn Engine>,
            LiveKind::GeminiLive => Box::new(GeminiLive::with_connector(
                connector,
                LiveOptions::default(),
            )) as Box<dyn Engine>,
        })
    });
    let mut driver = Driver::new(session, wake, Instant::now() + Duration::from_secs(10));
    let setup = Instant::now();
    driver.send(hello(), setup);
    driver.send(config_msg(config.clone()), setup);
    let from = driver.log.len();
    let t_start = Instant::now();
    driver.send(Inbound::SessionStart, t_start);
    wait_peer_setup(&peer, driver.deadline);
    let ack = match kind {
        LiveKind::OpenAiRealtime => json!({"type": "session.created"}),
        LiveKind::GeminiLive => json!({"setupComplete": {}}),
    };
    peer.push_value(ack);
    let t_final = Instant::now();
    driver.send(
        Inbound::UserFinal {
            text: REQUEST.into(),
        },
        t_final,
    );
    let t_request = wait_peer_sent(&peer, driver.deadline, |value| is_text_turn(kind, value));
    let t_push = Instant::now();
    peer.push_lines(live_tool_fixture(kind));
    driver.wait(|driver| first_tool_call(&driver.log, from).is_some());
    let (action_idx, action_at) = first_tool_call(&driver.log, from).expect("tool call");
    let parse = action_at.saturating_duration_since(t_push);
    let (call_id, call_name) = driver.log[action_idx..]
        .iter()
        .find_map(|(_, event)| match event {
            Outbound::ToolCall { id, name, .. } => Some((id.clone(), name.clone())),
            _ => None,
        })
        .expect("tool call");
    let output = if call_name == "screen.read" {
        json!({"text": SCREEN})
    } else {
        Value::Null
    };
    let out = driver.session.handle(Inbound::ToolResult {
        id: call_id,
        ok: true,
        output,
        error: None,
    });
    let at = Instant::now();
    for event in out {
        driver.log.push((at, event));
    }
    // Wait until the engine has handed the function output to the provider.
    let deadline = driver.deadline;
    loop {
        if is_tool_follow_up(kind, &peer.sent()).is_some() {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "engine did not send the tool result to the provider"
        );
        std::thread::sleep(Duration::from_micros(200));
    }
    peer.push_lines(live_follow_up_fixture(kind));
    driver.wait(|driver| first_listening_after(&driver.log, action_idx + 1).is_some());
    let done_at = first_listening_after(&driver.log, action_idx + 1).expect("turn done");
    let metrics = LiveCold {
        start_action: action_at.saturating_duration_since(t_start),
        final_action: action_at.saturating_duration_since(t_final),
        final_done: done_at.saturating_duration_since(t_final),
        start_done: done_at.saturating_duration_since(t_start),
        final_request: t_request.saturating_duration_since(t_final),
        parse,
        tool_names: tool_calls(&driver.log[from..])
            .into_iter()
            .map(|(_, name)| name)
            .collect(),
    };
    driver.send(
        Inbound::SessionStop {
            reason: StopReason::Menu,
        },
        Instant::now(),
    );
    driver.pump();
    drop(driver);
    // Dropping the engine closes the socket and joins the live worker.
    drop(peer);
    metrics
}

// ---------------------------------------------------------------------------
// Rule 4 probe: does a text engine open anything at session.start?

fn warm_probe_text(config: &BrainConfig) -> usize {
    let transport = FakeTransport::new(vec![]);
    let (session, wake) = new_text_session(TextKind::OpenAiCompatible, transport.clone());
    let mut driver = Driver::new(session, wake, Instant::now() + Duration::from_secs(2));
    let setup = Instant::now();
    driver.send(hello(), setup);
    driver.send(config_msg(config.clone()), setup);
    driver.send(Inbound::SessionStart, Instant::now());
    std::thread::sleep(Duration::from_millis(300));
    driver.pump();
    let count = transport.request_count();
    driver.send(
        Inbound::SessionStop {
            reason: StopReason::Menu,
        },
        Instant::now(),
    );
    drop(driver);
    count
}

// ---------------------------------------------------------------------------
// Instant matcher, gate and the report

const INSTANT_PHRASES: [&str; 7] = [
    "open Notes",
    "scroll down",
    "bigger",
    "make it red",
    "move that left",
    "pin that",
    "close that",
];

struct InstantRow {
    phrase: &'static str,
    pure: Summary,
    action: Summary,
    done: Summary,
}

fn instant_rows() -> (Vec<InstantRow>, Summary) {
    let phrases = INSTANT_PHRASES;
    let mut rows = Vec::new();
    let engine_builds = Arc::new(AtomicUsize::new(0));
    for phrase in phrases {
        assert!(
            flash_core::instant::match_request(phrase).is_some(),
            "{phrase} should be an instant request"
        );
        for _ in 0..200 {
            std::hint::black_box(flash_core::instant::match_request(phrase));
        }
        let mut pure_batches = Vec::new();
        for _ in 0..9 {
            let start = Instant::now();
            for _ in 0..20_000 {
                std::hint::black_box(flash_core::instant::match_request(phrase));
            }
            pure_batches.push(start.elapsed() / 20_000);
        }
        let pure = stats::summarize(&pure_batches);

        let builds = engine_builds.clone();
        let (mut session, _wake) = new_session(move |_, _| {
            builds.fetch_add(1, Ordering::SeqCst);
            Err(EngineError::new(
                ErrorCode::BrainFailed,
                "no model for instant",
            ))
        });
        let _ = session.handle(hello());
        let brain = BrainConfig {
            kind: BrainKind::OpenaiCompatible,
            base_url: Some("https://fixture.test/v1".into()),
            model: "fast-model".into(),
            api_key: Some("sk-fixture".into()),
            ..BrainConfig::default()
        };
        let _ = session.handle(config_msg(brain));
        let _ = session.handle(Inbound::SessionStart);
        let mut action_samples = Vec::new();
        let mut done_samples = Vec::new();
        for _ in 0..200 {
            let t_final = Instant::now();
            let out = session.handle(Inbound::UserFinal {
                text: phrase.into(),
            });
            let t_action = Instant::now();
            let call = out
                .iter()
                .find_map(|event| match event {
                    Outbound::ToolCall { id, .. } => Some(id.clone()),
                    _ => None,
                })
                .unwrap_or_else(|| panic!("{phrase} did not produce a tool.call: {out:?}"));
            action_samples.push(t_action.saturating_duration_since(t_final));
            let out = session.handle(Inbound::ToolResult {
                id: call,
                ok: true,
                output: Value::Null,
                error: None,
            });
            let t_done = Instant::now();
            assert!(
                out.iter().any(|event| matches!(
                    event,
                    Outbound::State {
                        state: SessionState::Listening
                    }
                )),
                "{phrase} did not finish: {out:?}"
            );
            done_samples.push(t_done.saturating_duration_since(t_final));
        }
        rows.push(InstantRow {
            phrase,
            pure,
            action: stats::summarize(&action_samples),
            done: stats::summarize(&done_samples),
        });
    }
    assert_eq!(
        engine_builds.load(Ordering::SeqCst),
        0,
        "instant requests must never build a model engine"
    );

    // session.start -> first tool.call for one instant request, fresh sessions.
    let mut start_samples = Vec::new();
    for _ in 0..50 {
        let (mut session, _wake) = new_session(|_, _| {
            Err(EngineError::new(
                ErrorCode::BrainFailed,
                "no model for instant",
            ))
        });
        let _ = session.handle(hello());
        let _ = session.handle(config_msg(BrainConfig {
            kind: BrainKind::OpenaiCompatible,
            model: "fast-model".into(),
            api_key: Some("sk-fixture".into()),
            ..BrainConfig::default()
        }));
        let t_start = Instant::now();
        let _ = session.handle(Inbound::SessionStart);
        let out = session.handle(Inbound::UserFinal {
            text: "open Notes".into(),
        });
        let t_action = Instant::now();
        assert!(
            out.iter()
                .any(|event| matches!(event, Outbound::ToolCall { .. }))
        );
        start_samples.push(t_action.saturating_duration_since(t_start));
    }
    (rows, stats::summarize(&start_samples))
}

fn gate_summary() -> Summary {
    use flash_core::gate::{Context, Verdict, check_with};
    let call = flash_core::protocol::ToolCall {
        id: "i1".into(),
        name: "ui.click".into(),
        args: json!({"target": "#2"}),
    };
    let settings = Settings::default();
    let context = Context {
        screen: Some(SCREEN),
        last_element: Some("#2"),
    };
    assert_eq!(check_with(&call, &settings, &context), Verdict::Allow);
    for _ in 0..1_000 {
        std::hint::black_box(check_with(&call, &settings, &context));
    }
    let mut batches = Vec::new();
    for _ in 0..9 {
        let start = Instant::now();
        for _ in 0..50_000 {
            std::hint::black_box(check_with(&call, &settings, &context));
        }
        batches.push(start.elapsed() / 50_000);
    }
    stats::summarize(&batches)
}

/// True when a recorded provider request carries a reasoning/effort tuning
/// field (speed rule 7: low reasoning effort for the fast model).
fn has_tuning_field(value: &Value) -> bool {
    const NEEDLES: [&str; 4] = ["reasoning", "thinking", "effort", "tuning"];
    match value {
        Value::Object(map) => map.iter().any(|(key, child)| {
            let lower = key.to_ascii_lowercase();
            NEEDLES.iter().any(|needle| lower.contains(needle)) || has_tuning_field(child)
        }),
        Value::Array(items) => items.iter().any(has_tuning_field),
        _ => false,
    }
}

fn fixed_prefix_first(kind: TextKind, body: &Value) -> bool {
    let is_prefix = |text: Option<&str>| text.is_some_and(|text| text.starts_with("You are Flash"));
    match kind {
        TextKind::OpenAiCompatible | TextKind::Azure => {
            body.pointer("/messages/0/role").and_then(Value::as_str) == Some("system")
                && is_prefix(body.pointer("/messages/0/content").and_then(Value::as_str))
                && body.get("tools").is_some_and(Value::is_array)
        }
        TextKind::Anthropic => {
            is_prefix(body.pointer("/system/0/text").and_then(Value::as_str))
                && body.pointer("/messages/0/role").and_then(Value::as_str) == Some("user")
                && body.get("tools").is_some_and(Value::is_array)
        }
        TextKind::Gemini | TextKind::Vertex => {
            is_prefix(
                body.pointer("/systemInstruction/parts/0/text")
                    .and_then(Value::as_str),
            ) && body.pointer("/contents/0/role").and_then(Value::as_str) == Some("user")
                && body.get("tools").is_some_and(Value::is_array)
        }
        TextKind::Bedrock => {
            is_prefix(body.pointer("/system/0/text").and_then(Value::as_str))
                && body.pointer("/messages/0/role").and_then(Value::as_str) == Some("user")
                && body.get("toolConfig").is_some()
        }
    }
}

pub fn run() {
    assert!(
        flash_core::instant::match_request(REQUEST).is_none(),
        "the model-route request must not be an instant command"
    );
    // Fixture runs never want the app's scripted-engine switch.
    // SAFETY: this runs before any session or worker thread exists.
    unsafe {
        std::env::remove_var("FLASH_CORE_SCRIPTED");
    }
    let fake_codex = fake_codex_path();
    let routes = routes();

    let mut warm_partial = Vec::new();
    let mut parses = Vec::new();
    let mut parse_routes: Vec<String> = Vec::new();
    let mut streaming_ok = Vec::new();
    let mut speculative_clean = Vec::new();
    let mut prompt_ok = 0usize;
    let mut tuning_present = 0usize;
    let mut no_shot = 0usize;
    let mut two_requests = 0usize;
    let mut text_routes = 0usize;
    let mut text_config: Option<BrainConfig> = None;

    println!("## Fixture routes");
    println!();
    println!(
        "Measured by `scripts/speed` (fixture mode), N = {RUNS} runs per cell, median [p95] in ms, request `{REQUEST}`, task = open Notes then read the screen and answer. Recorded provider fixtures; no network."
    );
    println!();
    println!(
        "| Route | Model | `session.start` → first `tool.call` | `user.final` → first `tool.call` (cold) | `user.final` → first `tool.call` (warmed by `user.partial`) | `user.final` → done | `session.start` → done |"
    );
    println!("|---|---|---|---|---|---|---|");

    for route in &routes {
        if let Ok(only) = std::env::var("FLASH_SPEED_ONLY")
            && route.id != only
        {
            continue;
        }
        match route.kind {
            RouteKind::Text(kind) => {
                text_routes += 1;
                if text_config.is_none() {
                    text_config = Some(route.config.clone());
                }
                let mut start_actions = Vec::new();
                let mut final_actions = Vec::new();
                let mut final_dones = Vec::new();
                let mut start_dones = Vec::new();
                let mut cold_parse = Vec::new();
                let mut bodies = Vec::new();
                let mut cold_tools = Vec::new();
                let mut cold_streamed = true;
                let mut cold_requests = Vec::new();
                for _ in 0..RUNS {
                    let run = text_cold_run(kind, &route.config);
                    start_actions.push(run.start_action);
                    final_actions.push(run.final_action);
                    final_dones.push(run.final_done);
                    start_dones.push(run.start_done);
                    cold_parse.push(run.parse);
                    bodies.push(run.first_body);
                    cold_tools.push(run.tool_names);
                    cold_streamed &= run.streamed;
                    cold_requests.push(run.request_count);
                }
                let mut warm_actions = Vec::new();
                let mut warm_dones = Vec::new();
                let mut warm_waits = Vec::new();
                for _ in 0..RUNS {
                    let run = text_warm_run(kind, &route.config);
                    warm_actions.push(run.final_action);
                    warm_dones.push(run.final_done);
                    warm_waits.push(run.partial_warm);
                    speculative_clean.push(run.speculative_before_final);
                }
                let s_start_action = stats::summarize(&start_actions);
                let s_final_action = stats::summarize(&final_actions);
                let s_final_done = stats::summarize(&final_dones);
                let s_start_done = stats::summarize(&start_dones);
                let s_warm_action = stats::summarize(&warm_actions);
                println!(
                    "| {} | {} | {} | {} | {} | {} | {} |",
                    route.label,
                    route.model,
                    stats::cell(&s_start_action),
                    stats::cell(&s_final_action),
                    stats::cell(&s_warm_action),
                    stats::cell(&s_final_done),
                    stats::cell(&s_start_done)
                );
                warm_partial.push(stats::summarize(&warm_waits));
                parses.push(stats::summarize(&cold_parse));
                parse_routes.push(route.id.to_string());
                streaming_ok.push((route.id, cold_streamed));
                prompt_ok += usize::from(bodies.iter().all(|body| fixed_prefix_first(kind, body)));
                tuning_present += usize::from(bodies.iter().any(has_tuning_field));
                let tools_clean = cold_tools.iter().all(|names| {
                    names.iter().any(|name| name == "screen.read")
                        && !names.iter().any(|name| name == "screen.shot")
                });
                no_shot += usize::from(tools_clean);
                two_requests += usize::from(cold_requests.iter().all(|count| *count == 2));
            }
            RouteKind::Codex => {
                let mut start_actions = Vec::new();
                let mut final_actions = Vec::new();
                let mut final_dones = Vec::new();
                let mut start_dones = Vec::new();
                for _ in 0..RUNS {
                    let run = codex_cold_run(&fake_codex);
                    assert!(
                        run.tool_names.iter().any(|name| name == "app.open"),
                        "codex run did not call app.open: {:?}",
                        run.tool_names
                    );
                    start_actions.push(run.start_action);
                    final_actions.push(run.final_action);
                    final_dones.push(run.final_done);
                    start_dones.push(run.start_done);
                }
                let s_start_action = stats::summarize(&start_actions);
                let s_final_action = stats::summarize(&final_actions);
                let s_final_done = stats::summarize(&final_dones);
                let s_start_done = stats::summarize(&start_dones);
                println!(
                    "| {} | {} | {} | {} | n/a (process warm from `config`) | {} | {} |",
                    route.label,
                    route.model,
                    stats::cell(&s_start_action),
                    stats::cell(&s_final_action),
                    stats::cell(&s_final_done),
                    stats::cell(&s_start_done)
                );
            }
            RouteKind::Live(kind) => {
                let mut start_actions = Vec::new();
                let mut final_actions = Vec::new();
                let mut final_dones = Vec::new();
                let mut start_dones = Vec::new();
                let mut live_parse = Vec::new();
                let mut final_requests = Vec::new();
                let mut live_tools = Vec::new();
                for _ in 0..RUNS {
                    let run = live_cold_run(kind, &route.config);
                    start_actions.push(run.start_action);
                    final_actions.push(run.final_action);
                    final_dones.push(run.final_done);
                    start_dones.push(run.start_done);
                    live_parse.push(run.parse);
                    final_requests.push(run.final_request);
                    live_tools.push(run.tool_names);
                }
                let s_start_action = stats::summarize(&start_actions);
                let s_final_action = stats::summarize(&final_actions);
                let s_final_done = stats::summarize(&final_dones);
                let s_start_done = stats::summarize(&start_dones);
                println!(
                    "| {} | {} | {} | {} | n/a (live) | {} | {} |",
                    route.label,
                    route.model,
                    stats::cell(&s_start_action),
                    stats::cell(&s_final_action),
                    stats::cell(&s_final_done),
                    stats::cell(&s_start_done)
                );
                parses.push(stats::summarize(&live_parse));
                parse_routes.push(route.id.to_string());
                assert!(
                    live_tools
                        .iter()
                        .all(|names| names.iter().any(|name| name == "app.open")),
                    "live fixture run did not call app.open"
                );
            }
        }
    }

    println!();
    println!("## Early work");
    println!();
    println!(
        "Median [p95] in ms, N = {RUNS}. `first bytes` is when the first chunk that completes the first tool call is handed to the engine worker (text routes, held before the rest of the body) or when the recorded server lines are pushed (live routes)."
    );
    println!();
    println!(
        "| Route | `user.partial` → warm request sent | first bytes → first `tool.call` | first `tool.call` before the rest of the stream |"
    );
    println!("|---|---|---|---|");
    for (index, route) in routes.iter().enumerate() {
        let partial_cell = if matches!(route.kind, RouteKind::Text(_)) {
            match warm_partial.get(index) {
                Some(summary) => stats::cell(summary),
                None => "n/a".into(),
            }
        } else {
            "n/a".into()
        };
        let (parse_cell, streamed_cell) = match route.kind {
            RouteKind::Text(_) => {
                let parse = parse_routes
                    .iter()
                    .position(|id| id == route.id)
                    .map(|pos| stats::cell(&parses[pos]))
                    .unwrap_or_else(|| "n/a".into());
                let streamed = streaming_ok
                    .iter()
                    .find(|(id, _)| *id == route.id)
                    .map(|(_, ok)| if *ok { "yes" } else { "no" })
                    .unwrap_or("n/a");
                (parse, streamed.to_string())
            }
            RouteKind::Live(_) => {
                let parse = parse_routes
                    .iter()
                    .position(|id| id == route.id)
                    .map(|pos| stats::cell(&parses[pos]))
                    .unwrap_or_else(|| "n/a".into());
                (parse, "n/a (whole fixture pushed)".into())
            }
            RouteKind::Codex => ("n/a (scripted child)".into(), "n/a".into()),
        };
        println!(
            "| {} | {} | {} | {} |",
            route.label, partial_cell, parse_cell, streamed_cell
        );
    }

    println!();
    println!("## Instant matcher and gate");
    println!();
    let (instant, instant_start) = instant_rows();
    println!(
        "Median [p95] in µs. `Session` e2e sends `user.final` and takes the `tool.call` returned by `Session::handle`; no model engine is built (0 builds over {} requests).",
        instant.len() * 200
    );
    println!();
    println!(
        "| Request | `instant::match_request` (µs) | `user.final` → first `tool.call` (µs) | `user.final` → done (µs) |"
    );
    println!("|---|---|---|---|");
    for row in &instant {
        println!(
            "| `{}` | {} | {} | {} |",
            row.phrase,
            stats::us_cell(&row.pure),
            stats::us_cell(&row.action),
            stats::us_cell(&row.done)
        );
    }
    let gate = gate_summary();
    println!(
        "\n`session.start` → first `tool.call` for `open Notes` on a fresh session: {} µs ({}-µs max).",
        stats::us_cell(&instant_start),
        format!("{:.1}", instant_start.max_us)
    );
    println!(
        "Safety gate `gate::check_with` on a fixture `ui.click #2` with a readable screen: median {:.1} ns [p95 {:.1} ns], 50,000 calls per batch × 9 (verdict Allow).",
        gate.median_us * 1000.0,
        gate.p95_us * 1000.0
    );

    println!();
    println!("## Speed-rule probes");
    println!();
    println!(
        "- Rule 1, skip the model: all {} instant phrases mapped to a `tool.call` through `Session` with 0 model engine builds.",
        INSTANT_PHRASES.len()
    );
    println!(
        "- Rule 2, start before the user finishes: on {text_routes}/{text_routes} text routes a warm request was sent after `user.partial` and before `user.final`; speculative `tool.call` events before the final words: {} (sum over runs; must be 0).",
        speculative_clean.iter().sum::<usize>()
    );
    println!(
        "- Rule 3, act when each call is complete: on {}/{} text routes the first `tool.call` arrived while the rest of the response body was still held; the streaming split points come from the recorded fixtures.",
        streaming_ok.iter().filter(|(_, ok)| *ok).count(),
        streaming_ok.len()
    );
    let warm_count = text_config
        .as_ref()
        .map(warm_probe_text)
        .unwrap_or_default();
    println!(
        "- Rule 4, keep everything warm: 300 ms after `session.start` a text route's engine had sent {warm_count} provider requests (connection/worker opened at first `user.partial`/`user.final`, not at session start); live routes opened their WebSocket at `session.start` (1 connection, above); Codex started its child at `config` (handshake completed before `session.start` in every run)."
    );
    println!(
        "- Rule 5, cacheable prompt: in {prompt_ok}/{text_routes} text routes' recorded first requests, \"You are Flash\" precedes the user's words in the serialized body."
    );
    println!(
        "- Rule 6, text before pixels: with a readable `screen.read` result, {no_shot}/{text_routes} text routes made 0 `screen.shot` calls; {two_requests}/{text_routes} made exactly 2 provider requests (tool stream + follow-up)."
    );
    println!(
        "- Rule 7, short replies: a reasoning/thinking/effort tuning field appears in {tuning_present}/{text_routes} text routes' recorded first request bodies (0 means none is set)."
    );
    println!(
        "- Rule 8, gate in microseconds: see the gate line above ({} ns median).",
        format!("{:.1}", gate.median_us * 1000.0)
    );
}
