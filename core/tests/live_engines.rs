//! Live engine tests with recorded fixture streams and a fake WebSocket.
//! No sockets, no network and no real provider calls.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use flash_core::catalog;
use flash_core::engine::Engine;
use flash_core::engine::gemini_live::GeminiLive;
use flash_core::engine::live::{LiveOptions, resample_pcm16};
use flash_core::engine::openai_realtime::OpenAiRealtime;
use flash_core::engine::ws::{
    ConnectFuture, Connector, Socket, SocketFuture, WsMessage, WsRequest,
};
use flash_core::protocol::{
    BrainConfig, BrainKind, ErrorCode, Inbound, Outbound, PROTOCOL_VERSION, SessionState, Settings,
    StepStatus,
};
use flash_core::session::Session;
use serde_json::{Value, json};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const OPENAI_AUDIO: &str = include_str!("fixtures/openai_realtime_audio.jsonl");
const OPENAI_TOOL: &str = include_str!("fixtures/openai_realtime_tool.jsonl");
const OPENAI_FOLLOW_UP: &str = include_str!("fixtures/openai_realtime_follow_up.jsonl");
const GEMINI_AUDIO_TOOL: &str = include_str!("fixtures/gemini_live_audio_tool.jsonl");
const GEMINI_FOLLOW_UP: &str = include_str!("fixtures/gemini_live_follow_up.jsonl");

fn quick() -> LiveOptions {
    LiveOptions {
        connect_timeout: Duration::from_millis(500),
        send_timeout: Duration::from_millis(500),
        close_timeout: Duration::from_millis(100),
    }
}

struct FakePeer {
    incoming_tx:
        tokio::sync::mpsc::UnboundedSender<Result<WsMessage, flash_core::engine::EngineError>>,
    incoming_rx: tokio::sync::Mutex<
        tokio::sync::mpsc::UnboundedReceiver<Result<WsMessage, flash_core::engine::EngineError>>,
    >,
    sent: Mutex<Vec<Value>>,
    closes: AtomicUsize,
}

impl FakePeer {
    fn new() -> Arc<FakePeer> {
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        Arc::new(FakePeer {
            incoming_tx: tx,
            incoming_rx: tokio::sync::Mutex::new(rx),
            sent: Mutex::new(Vec::new()),
            closes: AtomicUsize::new(0),
        })
    }

    fn push(&self, value: Value) {
        let _ = self
            .incoming_tx
            .send(Ok(WsMessage::Text(value.to_string())));
    }

    fn push_lines(&self, fixture: &str) {
        for line in fixture
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty())
        {
            let value: Value = serde_json::from_str(line).expect("fixture JSON");
            self.push(value);
        }
    }

    fn close(&self, code: Option<u16>) {
        let _ = self.incoming_tx.send(Ok(WsMessage::Close { code }));
    }

    fn fail(&self, code: ErrorCode, message: &str) {
        let _ = self
            .incoming_tx
            .send(Err(flash_core::engine::EngineError::new(code, message)));
    }

    fn sent(&self) -> Vec<Value> {
        self.sent.lock().expect("sent").clone()
    }

    fn wait_sent(&self, count: usize) -> Vec<Value> {
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            let sent = self.sent();
            if sent.len() >= count {
                return sent;
            }
            assert!(
                Instant::now() < deadline,
                "expected {count} sent messages, saw {}: {sent:?}",
                sent.len()
            );
            std::thread::sleep(Duration::from_millis(2));
        }
    }

    fn wait_sent_where(&self, predicate: impl Fn(&Value) -> bool) -> Value {
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            if let Some(value) = self.sent().into_iter().find(|value| predicate(value)) {
                return value;
            }
            assert!(
                Instant::now() < deadline,
                "message not sent; saw {:?}",
                self.sent()
            );
            std::thread::sleep(Duration::from_millis(2));
        }
    }

    fn wait_closed(&self) -> usize {
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            let closes = self.closes.load(Ordering::SeqCst);
            if closes > 0 {
                return closes;
            }
            assert!(Instant::now() < deadline, "socket was not closed");
            std::thread::sleep(Duration::from_millis(2));
        }
    }
}

struct FakeSocket {
    peer: Arc<FakePeer>,
}

impl Socket for FakeSocket {
    fn send_text(
        &mut self,
        text: String,
    ) -> SocketFuture<'_, Result<(), flash_core::engine::EngineError>> {
        let peer = self.peer.clone();
        Box::pin(async move {
            let value: Value = serde_json::from_str(&text).expect("engine sends JSON");
            peer.sent.lock().expect("sent").push(value);
            Ok(())
        })
    }

    fn send_close(&mut self) -> SocketFuture<'_, ()> {
        let peer = self.peer.clone();
        Box::pin(async move {
            peer.closes.fetch_add(1, Ordering::SeqCst);
        })
    }

    fn recv(
        &mut self,
    ) -> SocketFuture<'_, Option<Result<WsMessage, flash_core::engine::EngineError>>> {
        let peer = self.peer.clone();
        Box::pin(async move {
            let mut incoming = peer.incoming_rx.lock().await;
            incoming.recv().await
        })
    }
}

struct FakeConnector {
    requests: Mutex<Vec<WsRequest>>,
    peer: Arc<FakePeer>,
    fail: Option<flash_core::engine::EngineError>,
    hang: AtomicBool,
}

impl FakeConnector {
    fn new(peer: Arc<FakePeer>) -> Arc<FakeConnector> {
        Arc::new(FakeConnector {
            requests: Mutex::new(Vec::new()),
            peer,
            fail: None,
            hang: AtomicBool::new(false),
        })
    }

    fn failing(error: flash_core::engine::EngineError) -> Arc<FakeConnector> {
        Arc::new(FakeConnector {
            requests: Mutex::new(Vec::new()),
            peer: FakePeer::new(),
            fail: Some(error),
            hang: AtomicBool::new(false),
        })
    }

    fn hanging(peer: Arc<FakePeer>) -> Arc<FakeConnector> {
        Arc::new(FakeConnector {
            requests: Mutex::new(Vec::new()),
            peer,
            fail: None,
            hang: AtomicBool::new(true),
        })
    }

    fn requests(&self) -> Vec<WsRequest> {
        self.requests.lock().expect("requests").clone()
    }

    fn wait_request(&self) -> WsRequest {
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            if let Some(request) = self.requests().into_iter().next() {
                return request;
            }
            assert!(Instant::now() < deadline, "expected a connection request");
            std::thread::sleep(Duration::from_millis(2));
        }
    }
}

impl Connector for FakeConnector {
    fn connect(&self, request: WsRequest) -> ConnectFuture {
        self.requests.lock().expect("requests").push(request);
        let peer = self.peer.clone();
        let fail = self.fail.clone();
        let hang = self.hang.load(Ordering::SeqCst);
        Box::pin(async move {
            if hang {
                std::future::pending::<()>().await;
            }
            match fail {
                Some(error) => Err(error),
                None => Ok(Box::new(FakeSocket { peer }) as Box<dyn Socket>),
            }
        })
    }
}

fn openai_brain() -> BrainConfig {
    BrainConfig {
        kind: BrainKind::OpenaiRealtime,
        base_url: None,
        model: "realtime-test".into(),
        api_key: Some("sk-secret".into()),
        ..BrainConfig::default()
    }
}

fn gemini_brain() -> BrainConfig {
    BrainConfig {
        kind: BrainKind::GeminiLive,
        base_url: None,
        model: "gemini-live-test".into(),
        api_key: Some("AIza-secret".into()),
        ..BrainConfig::default()
    }
}

fn hello(session: &mut Session) {
    let tools = catalog::names().into_iter().map(str::to_owned).collect();
    session.handle(Inbound::Hello {
        protocol: PROTOCOL_VERSION,
        shell: "test".into(),
        tools,
    });
}

fn configure(session: &mut Session, brain: BrainConfig) {
    session.handle(Inbound::Config {
        brain: Some(brain),
        settings: Settings::default(),
        speech: None,
    });
}

fn started_with(
    connector: Arc<FakeConnector>,
    brain: BrainConfig,
    live: fn(Arc<dyn Connector>, LiveOptions) -> Box<dyn Engine>,
) -> Session {
    let mut session = Session::new(move |_, _| Ok(live(connector.clone(), quick())));
    hello(&mut session);
    configure(&mut session, brain);
    session.handle(Inbound::SessionStart);
    session
}

fn openai_session(connector: Arc<FakeConnector>) -> Session {
    started_with(connector, openai_brain(), |connector, options| {
        Box::new(OpenAiRealtime::with_connector(connector, options))
    })
}

fn gemini_session(connector: Arc<FakeConnector>) -> Session {
    started_with(connector, gemini_brain(), |connector, options| {
        Box::new(GeminiLive::with_connector(connector, options))
    })
}

fn pump_until(session: &mut Session, mut done: impl FnMut(&[Outbound]) -> bool) -> Vec<Outbound> {
    let deadline = Instant::now() + Duration::from_secs(3);
    let mut all = Vec::new();
    loop {
        all.extend(session.pump());
        if done(&all) {
            return all;
        }
        assert!(
            Instant::now() < deadline,
            "timed out waiting for events; got {all:?}"
        );
        std::thread::sleep(Duration::from_millis(2));
    }
}

fn settle(session: &mut Session) -> Vec<Outbound> {
    std::thread::sleep(Duration::from_millis(60));
    let mut events = session.pump();
    std::thread::sleep(Duration::from_millis(20));
    events.extend(session.pump());
    events
}

fn states(events: &[Outbound]) -> Vec<SessionState> {
    events
        .iter()
        .filter_map(|event| match event {
            Outbound::State { state } => Some(*state),
            _ => None,
        })
        .collect()
}

fn audios(events: &[Outbound]) -> Vec<(String, u32)> {
    events
        .iter()
        .filter_map(|event| match event {
            Outbound::Audio { pcm16, rate } => Some((pcm16.clone(), *rate)),
            _ => None,
        })
        .collect()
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

fn errors(events: &[Outbound]) -> Vec<ErrorCode> {
    events
        .iter()
        .filter_map(|event| match event {
            Outbound::Error { code, .. } => Some(*code),
            _ => None,
        })
        .collect()
}

fn expects_audio_and_listening(events: &[Outbound], pcm16: &str, rate: u32) {
    assert_eq!(audios(events), vec![(pcm16.to_owned(), rate)], "{events:?}");
    assert!(
        states(events).contains(&SessionState::Speaking),
        "{events:?}"
    );
    assert_eq!(
        states(events).last(),
        Some(&SessionState::Listening),
        "{events:?}"
    );
}

#[test]
fn openai_realtime_streams_audio_and_runs_tool_calls_mid_speech() {
    let peer = FakePeer::new();
    let connector = FakeConnector::new(peer.clone());
    let mut session = openai_session(connector.clone());

    let request = connector.wait_request();
    assert_eq!(
        request.url,
        "wss://api.openai.com/v1/realtime?model=realtime-test"
    );
    assert_eq!(request.header("Authorization"), Some("Bearer sk-secret"));
    assert!(!request.url.contains("sk-secret"));
    let setup = peer.wait_sent(1);
    assert_eq!(setup[0]["type"], "session.update");
    assert_eq!(
        setup[0]["session"]["audio"]["input"]["format"]["rate"],
        24_000
    );
    let names: Vec<&str> = setup[0]["session"]["tools"]
        .as_array()
        .expect("tools")
        .iter()
        .filter_map(|tool| tool["name"].as_str())
        .collect();
    assert!(names.contains(&"app_open"));
    assert!(names.contains(&"ui_press"));

    // Audio sent before the session is ready waits and is then forwarded.
    let chunk = "AAC4C3AX";
    assert!(
        session
            .handle(Inbound::UserAudio {
                pcm16: chunk.into(),
                rate: 24_000
            })
            .is_empty()
    );
    peer.push_lines(OPENAI_AUDIO);
    let appended = peer.wait_sent_where(|value| value["type"] == "input_audio_buffer.append");
    assert_eq!(appended["audio"], chunk);

    let events = pump_until(&mut session, |events| {
        audios(events).len() >= 2 && states(events).contains(&SessionState::Listening)
    });
    assert_eq!(
        audios(&events),
        vec![("AAAA".to_owned(), 24_000), ("AQUC".to_owned(), 24_000)]
    );
    assert!(states(&events).contains(&SessionState::Speaking));
    assert_eq!(states(&events).last(), Some(&SessionState::Listening));

    // A tool call arrives while the model is still speaking.
    peer.push_lines(OPENAI_TOOL);
    let events = pump_until(&mut session, |events| !tool_calls(events).is_empty());
    assert_eq!(
        audios(&events),
        vec![("AAAA".to_owned(), 24_000)],
        "{events:?}"
    );
    assert_eq!(
        tool_calls(&events),
        vec![(
            "call_open".into(),
            "app.open".into(),
            json!({"name": "Notes"})
        )]
    );
    assert!(events.iter().any(|event| matches!(
        event,
        Outbound::Step {
            status: StepStatus::Running,
            ..
        }
    )));
    // The turn is not over while the tool runs, even though the model sent
    // response.done, so the notch stays in acting rather than listening.
    assert_eq!(
        states(&events).last(),
        Some(&SessionState::Acting),
        "{events:?}"
    );
    assert!(!states(&events).contains(&SessionState::Listening));

    let result = session.handle(Inbound::ToolResult {
        id: "call_open".into(),
        ok: true,
        output: json!(null),
        error: None,
    });
    assert!(result.iter().any(|event| matches!(
        event,
        Outbound::Step {
            status: StepStatus::Done,
            ..
        }
    )));
    let output = peer.wait_sent_where(|value| {
        value["type"] == "conversation.item.create"
            && value["item"]["type"] == "function_call_output"
    });
    assert_eq!(output["item"]["call_id"], "call_open");
    assert_eq!(output["item"]["output"], "ok");
    peer.wait_sent_where(|value| value["type"] == "response.create");

    peer.push_lines(OPENAI_FOLLOW_UP);
    let events = pump_until(&mut session, |events| {
        !audios(events).is_empty() && states(events).contains(&SessionState::Listening)
    });
    expects_audio_and_listening(&events, "BAUG", 24_000);
    assert_eq!(states(&events).last(), Some(&SessionState::Listening));
}

#[test]
fn openai_realtime_cancel_drops_late_audio_and_keeps_the_session() {
    let peer = FakePeer::new();
    let connector = FakeConnector::new(peer.clone());
    let mut session = openai_session(connector);
    let _ = peer.wait_sent(1);
    peer.push_lines(OPENAI_AUDIO);
    let _ = pump_until(&mut session, |events| {
        states(events).contains(&SessionState::Listening)
    });

    peer.push(
        json!({"type":"response.created","response":{"id":"resp_cut","status":"in_progress"}}),
    );
    peer.push(
        json!({"type":"response.output_audio.delta","response_id":"resp_cut","delta":"AAAA"}),
    );
    let events = pump_until(&mut session, |events| !audios(events).is_empty());
    assert_eq!(audios(&events), vec![("AAAA".to_owned(), 24_000)]);

    let interrupt = session.handle(Inbound::UserInterrupt);
    assert_eq!(
        states(&interrupt).last(),
        Some(&SessionState::Listening),
        "{interrupt:?}"
    );
    peer.wait_sent_where(|value| value["type"] == "response.cancel");

    // Late events from the cancelled response are dropped.
    peer.push(
        json!({"type":"response.output_audio.delta","response_id":"resp_cut","delta":"BAUG"}),
    );
    peer.push(json!({"type":"response.done","response":{"id":"resp_cut","status":"cancelled"}}));
    let quiet = settle(&mut session);
    assert!(audios(&quiet).is_empty(), "{quiet:?}");
    assert!(
        !states(&quiet).contains(&SessionState::Speaking),
        "{quiet:?}"
    );

    // The connection and conversation stay open for the next response.
    peer.push(
        json!({"type":"response.created","response":{"id":"resp_next","status":"in_progress"}}),
    );
    peer.push(
        json!({"type":"response.output_audio.delta","response_id":"resp_next","delta":"AQUC"}),
    );
    peer.push(json!({"type":"response.done","response":{"id":"resp_next","status":"completed"}}));
    let events = pump_until(&mut session, |events| {
        !audios(events).is_empty() && states(events).contains(&SessionState::Listening)
    });
    expects_audio_and_listening(&events, "AQUC", 24_000);

    let stopped = session.handle(Inbound::SessionStop {
        reason: flash_core::protocol::StopReason::Escape,
    });
    assert_eq!(
        states(&stopped).last(),
        Some(&SessionState::Idle),
        "{stopped:?}"
    );
    peer.wait_closed();
    let late = session.handle(Inbound::UserAudio {
        pcm16: "AQUC".into(),
        rate: 24_000,
    });
    assert_eq!(errors(&late), vec![ErrorCode::NotInSession]);
}

#[test]
fn openai_realtime_ignores_frames_and_refuses_bad_audio() {
    let peer = FakePeer::new();
    let connector = FakeConnector::new(peer.clone());
    let mut session = openai_session(connector);
    let _ = peer.wait_sent(1);
    peer.push(json!({"type":"session.created"}));
    peer.push_lines(OPENAI_AUDIO);
    let _ = pump_until(&mut session, |events| {
        states(events).contains(&SessionState::Listening)
    });

    let before = peer.sent().len();
    assert!(
        session
            .handle(Inbound::UserFrame {
                jpeg: "AAAA".into(),
                width: 640,
                height: 480
            })
            .is_empty()
    );
    std::thread::sleep(Duration::from_millis(40));
    assert_eq!(peer.sent().len(), before, "OpenAI Realtime takes no video");

    for (pcm16, rate) in [("not base64!", 24_000), ("AAAA", 1_000), ("AAAA", 24_000)] {
        let events = session.handle(Inbound::UserAudio {
            pcm16: pcm16.into(),
            rate,
        });
        assert_eq!(
            errors(&events),
            vec![ErrorCode::BadMessage],
            "{pcm16} {rate}"
        );
    }
    // "AAAA" decodes to three bytes, not whole 16-bit samples.
    let valid = session.handle(Inbound::UserAudio {
        pcm16: "AAC4C3AX".into(),
        rate: 48_000,
    });
    assert!(valid.is_empty(), "{valid:?}");
    let appended = peer.wait_sent_where(|value| value["type"] == "input_audio_buffer.append");
    let decoded = BASE64
        .decode(appended["audio"].as_str().expect("audio"))
        .expect("base64");
    assert_eq!(
        decoded,
        resample_pcm16(&BASE64.decode("AAC4C3AX").expect("in"), 48_000, 24_000)
    );
}

#[test]
fn openai_realtime_reports_errors_without_provider_text() {
    let peer = FakePeer::new();
    let connector = FakeConnector::new(peer.clone());
    let mut session = openai_session(connector);
    let _ = peer.wait_sent(1);
    peer.push(json!({"type":"session.created"}));
    peer.push(json!({"type":"error","error":{"message":"private user words"}}));
    let events = pump_until(&mut session, |events| !errors(events).is_empty());
    assert_eq!(errors(&events), vec![ErrorCode::BrainFailed]);
    assert!(events.iter().any(|event| matches!(
        event,
        Outbound::Say { text, done: true } if text.contains("couldn't answer")
    )));
    let printed = format!("{events:?}");
    assert!(!printed.contains("private"));
    // The session was already listening at start, so no state change is sent.
    assert!(states(&events).is_empty(), "{events:?}");

    // A server close on a fresh connection reports a safe close code.
    let peer = FakePeer::new();
    let connector = FakeConnector::new(peer.clone());
    let mut session = openai_session(connector);
    let _ = peer.wait_sent(1);
    peer.push(json!({"type":"session.created"}));
    peer.close(Some(1008));
    let events = pump_until(&mut session, |events| !errors(events).is_empty());
    assert_eq!(errors(&events), vec![ErrorCode::BrainFailed]);
    let Outbound::Error { message, .. } = events
        .iter()
        .find(|event| matches!(event, Outbound::Error { .. }))
        .expect("error")
    else {
        unreachable!()
    };
    assert!(message.contains("1008"), "{message}");
    assert!(!message.to_lowercase().contains("private"));
    assert!(states(&events).is_empty(), "{events:?}");
}

#[test]
fn live_start_failures_are_reported_and_never_connect() {
    let connector = FakeConnector::failing(flash_core::engine::EngineError::new(
        ErrorCode::BrainTimeout,
        "connection timed out",
    ));
    let mut session = openai_session(connector);
    let events = pump_until(&mut session, |events| !errors(events).is_empty());
    assert_eq!(errors(&events), vec![ErrorCode::BrainTimeout]);
    assert!(events.iter().any(|event| matches!(
        event,
        Outbound::Say { text, done: true } if text.contains("couldn't answer")
    )));
    assert!(states(&events).is_empty(), "{events:?}");

    // A hang hits the connect timeout instead of blocking the core.
    let peer = FakePeer::new();
    let connector = FakeConnector::hanging(peer);
    let options = LiveOptions {
        connect_timeout: Duration::from_millis(20),
        send_timeout: Duration::from_millis(100),
        close_timeout: Duration::from_millis(50),
    };
    let mut engine = GeminiLive::with_connector(connector.clone(), options);
    engine.start(&gemini_brain(), &[]).expect("start validates");
    let event = engine
        .events()
        .recv_timeout(Duration::from_secs(2))
        .expect("event");
    assert!(
        matches!(
            event,
            flash_core::engine::EngineEvent::Failed {
                code: ErrorCode::BrainTimeout,
                ..
            }
        ),
        "{event:?}"
    );
    assert_eq!(connector.requests().len(), 1);
}

#[test]
fn gemini_live_streams_audio_resamples_input_and_forwards_frames() {
    let peer = FakePeer::new();
    let connector = FakeConnector::new(peer.clone());
    let mut session = gemini_session(connector.clone());

    let request = connector.wait_request();
    assert_eq!(
        request.url,
        "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    );
    assert_eq!(request.header("x-goog-api-key"), Some("AIza-secret"));
    assert!(!request.url.contains("AIza"));
    let setup = peer.wait_sent(1);
    let setup = &setup[0]["setup"];
    assert_eq!(setup["model"], "models/gemini-live-test");
    assert_eq!(
        setup["generationConfig"]["responseModalities"],
        json!(["AUDIO"])
    );
    let declarations = setup["tools"][0]["functionDeclarations"]
        .as_array()
        .expect("declarations");
    assert!(declarations.iter().any(|item| item["name"] == "app_open"));
    let setup_text = setup.to_string();
    assert!(!setup_text.contains("oneOf"), "{setup_text}");
    assert!(!setup_text.contains("additionalProperties"), "{setup_text}");
    assert!(setup_text.contains("anyOf"), "{setup_text}");

    // Input waits for setupComplete, then is forwarded: 24 kHz mic audio is
    // resampled to the 16 kHz Gemini Live expects.
    let mic = "AAC4C3AX";
    assert!(
        session
            .handle(Inbound::UserAudio {
                pcm16: mic.into(),
                rate: 24_000
            })
            .is_empty()
    );
    assert!(
        session
            .handle(Inbound::UserFrame {
                jpeg: "/9j/".into(),
                width: 640,
                height: 480
            })
            .is_empty()
    );
    peer.push_lines(GEMINI_AUDIO_TOOL);
    let audio = peer.wait_sent_where(|value| {
        value
            .get("realtimeInput")
            .is_some_and(|input| input.get("audio").is_some())
    });
    assert_eq!(
        audio["realtimeInput"]["audio"]["mimeType"],
        "audio/pcm;rate=16000"
    );
    assert_eq!(audio["realtimeInput"]["audio"]["data"], "AACUEQ==");
    let video = peer.wait_sent_where(|value| {
        value
            .get("realtimeInput")
            .is_some_and(|input| input.get("video").is_some())
    });
    assert_eq!(video["realtimeInput"]["video"]["mimeType"], "image/jpeg");
    assert_eq!(video["realtimeInput"]["video"]["data"], "/9j/");

    // A frame faster than once a second is dropped quietly.
    let _ = session.handle(Inbound::UserFrame {
        jpeg: "/9j/4AAQ".into(),
        width: 640,
        height: 480,
    });
    std::thread::sleep(Duration::from_millis(40));
    let videos = peer
        .sent()
        .into_iter()
        .filter(|value| {
            value
                .get("realtimeInput")
                .is_some_and(|input| input.get("video").is_some())
        })
        .count();
    assert_eq!(videos, 1, "only one frame a second reaches the provider");

    let events = pump_until(&mut session, |events| !tool_calls(events).is_empty());
    assert_eq!(audios(&events), vec![("AAAA".to_owned(), 24_000)]);
    assert_eq!(
        tool_calls(&events),
        vec![(
            "call_open".into(),
            "app.open".into(),
            json!({"name": "Notes"})
        )]
    );
    assert_eq!(states(&events).last(), Some(&SessionState::Acting));

    let result = session.handle(Inbound::ToolResult {
        id: "call_open".into(),
        ok: true,
        output: json!(null),
        error: None,
    });
    assert!(result.iter().any(|event| matches!(
        event,
        Outbound::Step {
            status: StepStatus::Done,
            ..
        }
    )));
    let tool_response = peer.wait_sent_where(|value| value.get("toolResponse").is_some());
    let responses = tool_response["toolResponse"]["functionResponses"]
        .as_array()
        .expect("responses");
    assert_eq!(responses.len(), 1);
    assert_eq!(responses[0]["id"], "call_open");
    assert_eq!(responses[0]["name"], "app_open");
    assert_eq!(responses[0]["response"]["ok"], true);
    assert_eq!(responses[0]["response"]["output"], "ok");

    peer.push_lines(GEMINI_FOLLOW_UP);
    let events = pump_until(&mut session, |events| {
        !audios(events).is_empty() && states(events).contains(&SessionState::Listening)
    });
    expects_audio_and_listening(&events, "BAUG", 24_000);

    let stopped = session.handle(Inbound::SessionStop {
        reason: flash_core::protocol::StopReason::Menu,
    });
    assert_eq!(states(&stopped).last(), Some(&SessionState::Idle));
    peer.wait_closed();
}

#[test]
fn gemini_live_cancel_discards_the_turn_and_stop_closes_the_socket() {
    let peer = FakePeer::new();
    let connector = FakeConnector::new(peer.clone());
    let mut session = gemini_session(connector);
    let _ = peer.wait_sent(1);
    peer.push(json!({"setupComplete":{}}));
    peer.push(json!({"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AAAA"}}]}}}));
    let events = pump_until(&mut session, |events| !audios(events).is_empty());
    assert_eq!(audios(&events), vec![("AAAA".to_owned(), 24_000)]);

    let interrupt = session.handle(Inbound::UserInterrupt);
    assert_eq!(states(&interrupt).last(), Some(&SessionState::Listening));
    // Gemini Live has no client cancel event; the core drops the rest of the
    // turn and waits for its boundary.
    std::thread::sleep(Duration::from_millis(30));
    assert!(
        !peer
            .sent()
            .iter()
            .any(|value| value.get("toolResponse").is_some() || value["type"] == "response.cancel"),
        "nothing is sent to cancel on Gemini Live"
    );

    peer.push(json!({"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"BAUG"}}]}}}));
    peer.push(json!({"toolCall":{"functionCalls":[{"id":"call_late","name":"app_open","args":{"name":"Notes"}}]}}));
    peer.push(json!({"serverContent":{"turnComplete":true}}));
    let quiet = settle(&mut session);
    assert!(audios(&quiet).is_empty(), "{quiet:?}");
    assert!(tool_calls(&quiet).is_empty(), "{quiet:?}");
    assert!(
        !states(&quiet).contains(&SessionState::Speaking),
        "{quiet:?}"
    );

    peer.push(json!({"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AQUC"}}]},"turnComplete":true}}));
    let events = pump_until(&mut session, |events| {
        !audios(events).is_empty() && states(events).contains(&SessionState::Listening)
    });
    expects_audio_and_listening(&events, "AQUC", 24_000);

    session.handle(Inbound::SessionStop {
        reason: flash_core::protocol::StopReason::Escape,
    });
    peer.wait_closed();
}

#[test]
fn gemini_live_server_interrupt_and_errors_keep_the_session_going() {
    let peer = FakePeer::new();
    let connector = FakeConnector::new(peer.clone());
    let mut session = gemini_session(connector);
    let _ = peer.wait_sent(1);
    peer.push(json!({"setupComplete":{}}));
    peer.push(json!({"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AAAA"}}]}}}));
    let _ = pump_until(&mut session, |events| !audios(events).is_empty());
    peer.push(json!({"serverContent":{"interrupted":true}}));
    let events = pump_until(&mut session, |events| {
        states(events).contains(&SessionState::Listening)
    });
    assert_eq!(states(&events).last(), Some(&SessionState::Listening));

    peer.push(json!({"error":{"code":400,"message":"private user words"}}));
    let events = pump_until(&mut session, |events| !errors(events).is_empty());
    assert_eq!(errors(&events), vec![ErrorCode::BrainFailed]);
    let printed = format!("{events:?}");
    assert!(!printed.contains("private"));
    assert!(states(&events).is_empty(), "{events:?}");

    // A transport failure on a fresh connection is reported once.
    let peer = FakePeer::new();
    let connector = FakeConnector::new(peer.clone());
    let mut session = gemini_session(connector);
    let _ = peer.wait_sent(1);
    peer.fail(ErrorCode::BrainFailed, "could not reach the provider");
    let events = pump_until(&mut session, |events| !errors(events).is_empty());
    assert_eq!(errors(&events), vec![ErrorCode::BrainFailed]);
}

#[test]
fn invalid_live_configs_fail_before_connecting() {
    let peer = FakePeer::new();
    let connector = FakeConnector::new(peer.clone());
    let mut no_key = openai_brain();
    no_key.api_key = None;
    let mut session = Session::new({
        let connector = connector.clone();
        move |_, _| {
            Ok(Box::new(OpenAiRealtime::with_connector(
                connector.clone(),
                quick(),
            )))
        }
    });
    hello(&mut session);
    configure(&mut session, no_key);
    let events = session.handle(Inbound::SessionStart);
    assert_eq!(errors(&events), vec![ErrorCode::BrainFailed]);
    assert!(states(&events).contains(&SessionState::Listening));
    assert!(connector.requests().is_empty());

    let connector = FakeConnector::new(FakePeer::new());
    let mut engine = GeminiLive::with_connector(connector.clone(), quick());
    let mut empty_model = gemini_brain();
    empty_model.model = " ".into();
    assert!(engine.start(&empty_model, &[]).is_err());
    assert!(connector.requests().is_empty());

    let mut newline = gemini_brain();
    newline.api_key = Some("AIza-secret\r\nX: y".into());
    assert!(engine.start(&newline, &[]).is_err());
    assert!(connector.requests().is_empty());
}

#[test]
fn text_routes_ignore_live_audio() {
    use flash_core::engine::Scripted;
    let mut session = Session::new(|_, _| Ok(Box::new(Scripted::new(Vec::new()))));
    hello(&mut session);
    configure(
        &mut session,
        BrainConfig {
            kind: BrainKind::OpenaiCompatible,
            base_url: Some("http://localhost:11434/v1".into()),
            model: "local".into(),
            api_key: None,
            ..BrainConfig::default()
        },
    );
    session.handle(Inbound::SessionStart);
    session.handle(Inbound::UserFinal {
        text: "say hello".into(),
    });
    let events = session.handle(Inbound::UserAudio {
        pcm16: "not base64!".into(),
        rate: 1,
    });
    assert!(events.is_empty(), "{events:?}");
    let events = session.handle(Inbound::UserFrame {
        jpeg: "AAAA".into(),
        width: 10,
        height: 10,
    });
    assert!(events.is_empty(), "{events:?}");
}

#[test]
fn openai_realtime_tools_go_through_the_safety_gate() {
    let peer = FakePeer::new();
    let connector = FakeConnector::new(peer.clone());
    let mut session = Session::new({
        let connector = connector.clone();
        move |_, _| {
            Ok(
                Box::new(OpenAiRealtime::with_connector(connector.clone(), quick()))
                    as Box<dyn Engine>,
            )
        }
    });
    hello(&mut session);
    session.handle(Inbound::Config {
        brain: Some(openai_brain()),
        settings: Settings {
            blocked_apps: vec!["Notes".into()],
            ..Settings::default()
        },
        speech: None,
    });
    session.handle(Inbound::SessionStart);
    let _ = peer.wait_sent(1);
    peer.push(json!({"type":"session.created"}));
    peer.push_lines(OPENAI_TOOL);

    let events = pump_until(&mut session, |events| {
        events.iter().any(|event| {
            matches!(
                event,
                Outbound::Say { text, done: true } if text.contains("can't do that")
            )
        })
    });
    assert!(
        tool_calls(&events).is_empty(),
        "the gate denied the call: {events:?}"
    );
    assert!(events.iter().any(|event| matches!(
        event,
        Outbound::Step {
            status: StepStatus::Failed,
            ..
        }
    )));
    let output = peer.wait_sent_where(|value| {
        value["type"] == "conversation.item.create"
            && value["item"]["type"] == "function_call_output"
    });
    let output = output["item"]["output"].as_str().expect("output");
    assert!(output.contains("error:"), "{output}");
    assert!(output.contains("never-touch list"), "{output}");
    peer.wait_sent_where(|value| value["type"] == "response.create");

    peer.push_lines(OPENAI_FOLLOW_UP);
    let events = pump_until(&mut session, |events| {
        !audios(events).is_empty() && states(events).last() == Some(&SessionState::Listening)
    });
    assert_eq!(
        audios(&events),
        vec![("BAUG".to_owned(), 24_000)],
        "{events:?}"
    );
    assert_eq!(
        states(&events).last(),
        Some(&SessionState::Listening),
        "{events:?}"
    );
}

#[test]
fn live_routes_take_typed_turns() {
    // OpenAI Realtime: a typed turn becomes a user message and a response.
    let peer = FakePeer::new();
    let connector = FakeConnector::new(peer.clone());
    let mut session = openai_session(connector);
    let _ = peer.wait_sent(1);
    peer.push(json!({"type":"session.created"}));
    let events = session.handle(Inbound::UserFinal {
        text: "tell me a joke".into(),
    });
    assert_eq!(states(&events), vec![SessionState::Thinking]);
    let message = peer.wait_sent_where(|value| value["type"] == "conversation.item.create");
    assert_eq!(message["item"]["content"][0]["type"], "input_text");
    assert_eq!(message["item"]["content"][0]["text"], "tell me a joke");
    peer.wait_sent_where(|value| value["type"] == "response.create");
    peer.push(
        json!({"type":"response.created","response":{"id":"resp_typed","status":"in_progress"}}),
    );
    peer.push(
        json!({"type":"response.output_audio.delta","response_id":"resp_typed","delta":"AAAA"}),
    );
    peer.push(json!({"type":"response.output_audio.done","response_id":"resp_typed"}));
    peer.push(json!({"type":"response.done","response":{"id":"resp_typed","status":"completed"}}));
    let events = pump_until(&mut session, |events| {
        !audios(events).is_empty() && states(events).contains(&SessionState::Listening)
    });
    expects_audio_and_listening(&events, "AAAA", 24_000);

    // Gemini Live: a typed turn becomes a clientContent turn.
    let peer = FakePeer::new();
    let connector = FakeConnector::new(peer.clone());
    let mut session = gemini_session(connector);
    let _ = peer.wait_sent(1);
    peer.push(json!({"setupComplete":{}}));
    let events = session.handle(Inbound::UserFinal {
        text: "tell me a joke".into(),
    });
    assert_eq!(states(&events), vec![SessionState::Thinking]);
    let content = peer.wait_sent_where(|value| value.get("clientContent").is_some());
    assert_eq!(
        content["clientContent"]["turns"][0]["parts"][0]["text"],
        "tell me a joke"
    );
    assert_eq!(content["clientContent"]["turnComplete"], true);
    peer.push(json!({"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AQUC"}}]},"turnComplete":true}}));
    let events = pump_until(&mut session, |events| {
        !audios(events).is_empty() && states(events).contains(&SessionState::Listening)
    });
    expects_audio_and_listening(&events, "AQUC", 24_000);
}
