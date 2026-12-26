//! End-to-end engine-worker tests with recorded fixtures and a fake transport.
//! No sockets, no network and no real provider calls.

use flash_core::catalog::{self, ToolSpec};
use flash_core::engine::anthropic::Anthropic;
use flash_core::engine::http::{HttpRequest, HttpResponse, ResponseFuture, Transport};
use flash_core::engine::models::fetch_models_with;
use flash_core::engine::openai_compatible::OpenAiCompatible;
use flash_core::engine::stream::EngineOptions;
use flash_core::engine::{Engine, EngineError, EngineEvent, ToolOutcome, Turn};
use flash_core::protocol::{
    BrainConfig, BrainKind, ErrorCode, Inbound, Outbound, PROTOCOL_VERSION, SessionState, Settings,
    StepStatus,
};
use flash_core::session::Session;
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const OPENAI_TEXT: &str = include_str!("fixtures/openai_text.sse");
const OPENAI_TOOLS: &str = include_str!("fixtures/openai_tool_calls.sse");
const OPENAI_MODELS: &str = include_str!("fixtures/openai_models.json");
const ANTHROPIC_TEXT: &str = include_str!("fixtures/anthropic_text.sse");
const ANTHROPIC_TOOLS: &str = include_str!("fixtures/anthropic_tool_use.sse");
const ANTHROPIC_MODELS_PAGE1: &str = include_str!("fixtures/anthropic_models_page1.json");
const ANTHROPIC_MODELS_PAGE2: &str = include_str!("fixtures/anthropic_models_page2.json");

enum Reply {
    Fixture { status: u16, chunks: Vec<Vec<u8>> },
    Failure(EngineError),
    Hang,
    HangSend,
}

impl Reply {
    fn fixture(text: &str) -> Self {
        Reply::Fixture {
            status: 200,
            chunks: text
                .as_bytes()
                .chunks(7)
                .map(|chunk| chunk.to_vec())
                .collect(),
        }
    }

    fn status(status: u16) -> Self {
        Reply::Fixture {
            status,
            chunks: vec![b"{\"error\":\"provider body\"}".to_vec()],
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
                Some(Reply::Fixture { status, chunks }) => {
                    let stream = futures_util::stream::iter(chunks.into_iter().map(Ok));
                    Ok(HttpResponse {
                        status,
                        body: Box::pin(stream),
                    })
                }
                Some(Reply::Failure(error)) => Err(error),
                Some(Reply::Hang) => {
                    let stream = futures_util::stream::pending::<Result<Vec<u8>, EngineError>>();
                    Ok(HttpResponse {
                        status: 200,
                        body: Box::pin(stream),
                    })
                }
                Some(Reply::HangSend) => {
                    std::future::pending::<Result<HttpResponse, EngineError>>().await
                }
                None => Err(EngineError::new(
                    ErrorCode::BrainFailed,
                    "no fixture for request",
                )),
            }
        })
    }
}

fn options(warm_ms: u64, connect_ms: u64, idle_ms: u64) -> EngineOptions {
    EngineOptions {
        warm_delay: Duration::from_millis(warm_ms),
        connect_timeout: Duration::from_millis(connect_ms),
        idle_timeout: Duration::from_millis(idle_ms),
    }
}

fn quick() -> EngineOptions {
    options(5, 300, 2_000)
}

fn openai_config() -> BrainConfig {
    BrainConfig {
        kind: BrainKind::OpenaiCompatible,
        base_url: Some("https://fixture.test/v1".into()),
        model: "fast-model".into(),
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

fn tools(names: &[&str]) -> Vec<ToolSpec> {
    names
        .iter()
        .map(|name| catalog::spec(name).expect("catalog tool").clone())
        .collect()
}

fn next_event(engine: &dyn Engine) -> EngineEvent {
    engine
        .events()
        .recv_timeout(Duration::from_secs(2))
        .expect("engine event")
}

fn collect_until_finished(engine: &dyn Engine) -> Vec<EngineEvent> {
    let mut events = Vec::new();
    loop {
        let event = next_event(engine);
        let finished = matches!(event, EngineEvent::Finished | EngineEvent::Failed { .. });
        events.push(event);
        if finished {
            return events;
        }
    }
}

fn wait_for_requests(transport: &FakeTransport, count: usize) {
    let deadline = Instant::now() + Duration::from_secs(2);
    while transport.request_count() < count {
        assert!(
            Instant::now() < deadline,
            "expected {count} requests, saw {}",
            transport.request_count()
        );
        std::thread::sleep(Duration::from_millis(2));
    }
}

fn wait_for_event(
    engine: &dyn Engine,
    predicate: impl Fn(&EngineEvent) -> bool,
) -> Vec<EngineEvent> {
    let mut events = Vec::new();
    loop {
        let event = next_event(engine);
        let matched = predicate(&event);
        events.push(event);
        if matched {
            return events;
        }
    }
}

#[test]
fn openai_streams_tool_calls_then_continues_after_results() {
    let transport = FakeTransport::new(vec![
        Reply::fixture(OPENAI_TOOLS),
        Reply::fixture(OPENAI_TEXT),
    ]);
    let woken = Arc::new(AtomicUsize::new(0));
    let woken_counter = woken.clone();
    let mut engine = OpenAiCompatible::with_options(transport.clone(), quick());
    engine.set_waker(Arc::new(move || {
        woken_counter.fetch_add(1, Ordering::SeqCst);
    }));
    engine
        .start(&openai_config(), &tools(&["app.open", "screen.read"]))
        .expect("start");
    engine
        .send_turn(&Turn::new("open Notes and write hello"))
        .expect("send");

    let events = wait_for_event(&engine, |event| matches!(event, EngineEvent::ToolCall(_)));
    assert_eq!(
        events,
        vec![EngineEvent::ToolCall(flash_core::protocol::ToolCall {
            id: "call_open".into(),
            name: "app.open".into(),
            args: json!({"name": "Notes"}),
        })]
    );
    let more = wait_for_event(&engine, |event| matches!(event, EngineEvent::ToolCall(_)));
    assert_eq!(
        more,
        vec![EngineEvent::ToolCall(flash_core::protocol::ToolCall {
            id: "call_read".into(),
            name: "screen.read".into(),
            args: json!({}),
        })]
    );
    // Two tool calls are out, but the turn is not finished until their results.
    std::thread::sleep(Duration::from_millis(20));
    assert!(engine.events().try_recv().is_err());

    engine.on_tool_result(&ToolOutcome {
        id: "call_open".into(),
        ok: true,
        output: json!(null),
        error: None,
    });
    std::thread::sleep(Duration::from_millis(20));
    assert_eq!(transport.request_count(), 1, "wait for every result");

    engine.on_tool_result(&ToolOutcome {
        id: "call_read".into(),
        ok: true,
        output: json!({"text": "#1 window Notes"}),
        error: None,
    });
    let events = collect_until_finished(&engine);
    assert_eq!(
        events,
        vec![
            EngineEvent::TextDelta("Do".into()),
            EngineEvent::TextDelta("ne.".into()),
            EngineEvent::Finished,
        ]
    );
    assert!(woken.load(Ordering::SeqCst) > 0);

    let requests = transport.requests();
    assert_eq!(requests.len(), 2);
    assert_eq!(requests[0].url, "https://fixture.test/v1/chat/completions");
    assert_eq!(
        requests[0].header("Authorization"),
        Some("Bearer sk-secret")
    );
    let first = requests[0].json_body().expect("json");
    let tool_names: Vec<&str> = first["tools"]
        .as_array()
        .expect("tools")
        .iter()
        .map(|tool| tool["function"]["name"].as_str().expect("name"))
        .collect();
    // Providers only accept [A-Za-z0-9_-] in tool names.
    assert_eq!(tool_names, vec!["app_open", "screen_read"]);
    let first_messages = first["messages"].as_array().expect("messages");
    assert_eq!(first_messages.len(), 2);
    assert_eq!(first_messages[0]["role"], "system");
    assert_eq!(first_messages[1]["role"], "user");
    let user_text = first_messages[1]["content"].as_str().expect("user");
    assert!(user_text.starts_with("open Notes and write hello"));

    let second = requests[1].json_body().expect("json");
    let roles: Vec<&str> = second["messages"]
        .as_array()
        .expect("messages")
        .iter()
        .map(|message| message["role"].as_str().expect("role"))
        .collect();
    assert_eq!(roles, vec!["system", "user", "assistant", "tool", "tool"]);
    let messages = second["messages"].as_array().expect("messages");
    let calls = messages[2]["tool_calls"].as_array().expect("tool_calls");
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[0]["id"], "call_open");
    assert_eq!(calls[1]["id"], "call_read");
    assert_eq!(calls[0]["function"]["name"], "app_open");
    assert_eq!(messages[3]["tool_call_id"], "call_open");
    assert_eq!(messages[3]["content"], "ok");
    assert_eq!(messages[4]["tool_call_id"], "call_read");
    assert_eq!(messages[4]["content"], "{\"text\":\"#1 window Notes\"}");
}

#[test]
fn anthropic_streams_tool_use_then_continues_after_results() {
    let transport = FakeTransport::new(vec![
        Reply::fixture(ANTHROPIC_TOOLS),
        Reply::fixture(ANTHROPIC_TEXT),
    ]);
    let mut engine = Anthropic::with_options(transport.clone(), quick());
    engine
        .start(&anthropic_config(), &tools(&["app.open", "screen.read"]))
        .expect("start");
    engine
        .send_turn(&Turn::new("open Notes and write hello"))
        .expect("send");

    let first = wait_for_event(&engine, |event| matches!(event, EngineEvent::ToolCall(_)));
    assert_eq!(
        first,
        vec![EngineEvent::ToolCall(flash_core::protocol::ToolCall {
            id: "toolu_open".into(),
            name: "app.open".into(),
            args: json!({"name": "Notes"}),
        })]
    );
    let second = wait_for_event(&engine, |event| matches!(event, EngineEvent::ToolCall(_)));
    assert_eq!(
        second,
        vec![EngineEvent::ToolCall(flash_core::protocol::ToolCall {
            id: "toolu_read".into(),
            name: "screen.read".into(),
            args: json!({}),
        })]
    );
    std::thread::sleep(Duration::from_millis(20));
    assert!(engine.events().try_recv().is_err());

    engine.on_tool_result(&ToolOutcome {
        id: "toolu_open".into(),
        ok: true,
        output: json!(null),
        error: None,
    });
    engine.on_tool_result(&ToolOutcome {
        id: "toolu_read".into(),
        ok: true,
        output: json!({"text": "#1 window Notes"}),
        error: None,
    });
    let events = collect_until_finished(&engine);
    assert_eq!(
        events,
        vec![
            EngineEvent::TextDelta("Do".into()),
            EngineEvent::TextDelta("ne.".into()),
            EngineEvent::Finished,
        ]
    );

    let requests = transport.requests();
    assert_eq!(requests.len(), 2);
    assert_eq!(requests[0].url, "https://api.anthropic.com/v1/messages");
    assert_eq!(requests[0].header("x-api-key"), Some("sk-ant-secret"));
    assert_eq!(requests[0].header("anthropic-version"), Some("2023-06-01"));
    let first = requests[0].json_body().expect("json");
    assert_eq!(first["stream"], true);
    assert_eq!(first["system"][0]["cache_control"]["type"], "ephemeral");
    assert!(
        first["system"][0]["text"]
            .as_str()
            .is_some_and(|text| text.contains("app_open"))
    );
    assert_eq!(first["tools"].as_array().expect("tools").len(), 2);
    assert_eq!(
        first["tools"][0]["input_schema"],
        catalog::spec("app.open").expect("spec").args_schema
    );

    let second = requests[1].json_body().expect("json");
    let messages = second["messages"].as_array().expect("messages");
    assert_eq!(messages.len(), 3);
    assert_eq!(messages[0]["role"], "user");
    assert_eq!(messages[1]["role"], "assistant");
    let assistant = messages[1]["content"].as_array().expect("blocks");
    assert_eq!(assistant.len(), 2);
    assert_eq!(assistant[0]["type"], "tool_use");
    assert_eq!(assistant[0]["id"], "toolu_open");
    assert_eq!(assistant[1]["id"], "toolu_read");
    assert_eq!(messages[2]["role"], "user");
    let results = messages[2]["content"].as_array().expect("blocks");
    assert_eq!(results.len(), 2);
    assert_eq!(results[0]["type"], "tool_result");
    assert_eq!(results[0]["tool_use_id"], "toolu_open");
    assert_eq!(results[0]["is_error"], false);
    assert_eq!(results[1]["tool_use_id"], "toolu_read");
    assert_eq!(results[1]["content"], "{\"text\":\"#1 window Notes\"}");
}

#[test]
fn partial_warms_and_final_promotes_when_words_match() {
    let transport = FakeTransport::new(vec![Reply::fixture(OPENAI_TEXT)]);
    let mut engine = OpenAiCompatible::with_options(transport.clone(), quick());
    engine.start(&openai_config(), &[]).expect("start");
    engine
        .warm(&Turn::new("open Notes and write hello"))
        .expect("warm");
    wait_for_requests(&transport, 1);
    // The speculative reply is buffered, not emitted.
    std::thread::sleep(Duration::from_millis(40));
    assert!(engine.events().try_recv().is_err());
    assert_eq!(transport.request_count(), 1);
    let first_body = transport.requests()[0].json_body().expect("json");
    assert!(
        first_body["messages"][1]["content"]
            .as_str()
            .is_some_and(|text| text.starts_with("open Notes and write hello"))
    );

    engine
        .send_turn(&Turn::new("open Notes and write hello"))
        .expect("send");
    let events = collect_until_finished(&engine);
    assert_eq!(
        events,
        vec![
            EngineEvent::TextDelta("Do".into()),
            EngineEvent::TextDelta("ne.".into()),
            EngineEvent::Finished,
        ]
    );
    assert_eq!(transport.request_count(), 1, "promoted, not resent");
}

#[test]
fn partial_warms_and_final_replaces_when_words_differ() {
    let transport = FakeTransport::new(vec![
        Reply::fixture(OPENAI_TEXT),
        Reply::fixture(OPENAI_TEXT),
    ]);
    let mut engine = OpenAiCompatible::with_options(transport.clone(), quick());
    engine.start(&openai_config(), &[]).expect("start");
    engine.warm(&Turn::new("open no")).expect("warm");
    wait_for_requests(&transport, 1);
    std::thread::sleep(Duration::from_millis(40));
    // Even if the speculative stream produced text, it stays hidden.
    assert!(engine.events().try_recv().is_err());

    engine
        .send_turn(&Turn::new("open Notes and write hello"))
        .expect("send");
    let events = collect_until_finished(&engine);
    assert_eq!(
        events,
        vec![
            EngineEvent::TextDelta("Do".into()),
            EngineEvent::TextDelta("ne.".into()),
            EngineEvent::Finished,
        ]
    );
    let requests = transport.requests();
    assert_eq!(requests.len(), 2);
    let first = requests[0].json_body().expect("json");
    assert_eq!(first["messages"][1]["content"], "open no");
    let second = requests[1].json_body().expect("json");
    assert!(
        second["messages"][1]["content"]
            .as_str()
            .is_some_and(|text| text.starts_with("open Notes and write hello"))
    );
}

#[test]
fn cancelling_drops_the_reply_and_the_next_turn_starts_fresh() {
    let transport = FakeTransport::new(vec![Reply::Hang, Reply::fixture(OPENAI_TEXT)]);
    let mut engine = OpenAiCompatible::with_options(transport.clone(), options(5, 300, 2_000));
    engine.start(&openai_config(), &[]).expect("start");
    engine.send_turn(&Turn::new("first")).expect("send");
    wait_for_requests(&transport, 1);
    engine.cancel();
    std::thread::sleep(Duration::from_millis(20));
    assert!(engine.events().try_recv().is_err());

    engine.send_turn(&Turn::new("second")).expect("send");
    let events = collect_until_finished(&engine);
    assert_eq!(
        events,
        vec![
            EngineEvent::TextDelta("Do".into()),
            EngineEvent::TextDelta("ne.".into()),
            EngineEvent::Finished,
        ]
    );
    let requests = transport.requests();
    assert_eq!(requests.len(), 2);
    let messages = requests[1].json_body().expect("json")["messages"]
        .as_array()
        .expect("messages")
        .clone();
    assert_eq!(messages.len(), 2, "the cancelled turn is not in history");
    assert_eq!(messages[1]["content"], "second");
}

#[test]
fn cancel_after_a_tool_call_rolls_back_the_whole_unfinished_turn() {
    let transport = FakeTransport::new(vec![
        Reply::fixture(OPENAI_TOOLS),
        Reply::fixture(OPENAI_TEXT),
    ]);
    let mut engine = OpenAiCompatible::with_options(transport.clone(), quick());
    engine.start(&openai_config(), &[]).expect("start");
    engine.send_turn(&Turn::new("first")).expect("send");
    wait_for_event(&engine, |event| matches!(event, EngineEvent::ToolCall(_)));
    wait_for_event(&engine, |event| matches!(event, EngineEvent::ToolCall(_)));
    // The assistant tool-call message is already committed; its results never
    // arrive because the turn is cancelled.
    engine.cancel();
    std::thread::sleep(Duration::from_millis(20));
    assert!(engine.events().try_recv().is_err());

    engine.send_turn(&Turn::new("second")).expect("send");
    let events = collect_until_finished(&engine);
    assert_eq!(events.last(), Some(&EngineEvent::Finished));
    let requests = transport.requests();
    assert_eq!(requests.len(), 2);
    let messages = requests[1].json_body().expect("json")["messages"]
        .as_array()
        .expect("messages")
        .clone();
    assert_eq!(messages.len(), 2, "cancelled tool calls and user turn drop");
    assert_eq!(messages[0]["role"], "system");
    assert_eq!(messages[1]["role"], "user");
    assert_eq!(messages[1]["content"], "second");
}

#[test]
fn cancel_discards_events_that_were_already_produced() {
    let transport = FakeTransport::new(vec![
        Reply::fixture(OPENAI_TEXT),
        Reply::fixture(OPENAI_TEXT),
    ]);
    let mut engine = OpenAiCompatible::with_options(transport.clone(), quick());
    engine.start(&openai_config(), &[]).expect("start");
    engine.send_turn(&Turn::new("first")).expect("send");
    wait_for_requests(&transport, 1);
    std::thread::sleep(Duration::from_millis(40));
    // The whole reply may be buffered by now; cancelling drops it.
    engine.cancel();
    assert!(engine.events().try_recv().is_err());

    engine.send_turn(&Turn::new("second")).expect("send");
    let events = collect_until_finished(&engine);
    assert_eq!(
        events,
        vec![
            EngineEvent::TextDelta("Do".into()),
            EngineEvent::TextDelta("ne.".into()),
            EngineEvent::Finished,
        ]
    );
    assert_eq!(transport.request_count(), 2);
}

#[test]
fn a_warm_timer_that_fires_after_final_is_ignored() {
    let transport = FakeTransport::new(vec![Reply::fixture(OPENAI_TEXT)]);
    let mut engine = OpenAiCompatible::with_options(transport.clone(), options(80, 300, 2_000));
    engine.start(&openai_config(), &[]).expect("start");
    engine.warm(&Turn::new("open no")).expect("warm");
    engine
        .send_turn(&Turn::new("open Notes and write hello"))
        .expect("send");
    let events = collect_until_finished(&engine);
    assert_eq!(events.last(), Some(&EngineEvent::Finished));
    std::thread::sleep(Duration::from_millis(120));
    assert_eq!(transport.request_count(), 1, "final cancelled the timer");
}

#[test]
fn timeouts_http_errors_and_transport_errors_are_safe() {
    // Idle timeout after the response starts.
    let transport = FakeTransport::new(vec![Reply::Hang]);
    let mut engine = OpenAiCompatible::with_options(transport, options(5, 300, 30));
    engine.start(&openai_config(), &[]).expect("start");
    engine.send_turn(&Turn::new("slow")).expect("send");
    assert_eq!(
        next_event(&engine),
        EngineEvent::Failed {
            code: ErrorCode::BrainTimeout,
            message: "request timed out".into(),
        }
    );

    // Connect timeout before a response arrives.
    let transport = FakeTransport::new(vec![Reply::HangSend]);
    let mut engine = OpenAiCompatible::with_options(transport, options(5, 30, 300));
    engine.start(&openai_config(), &[]).expect("start");
    engine.send_turn(&Turn::new("slow")).expect("send");
    assert_eq!(
        next_event(&engine),
        EngineEvent::Failed {
            code: ErrorCode::BrainTimeout,
            message: "request timed out".into(),
        }
    );

    // Transport failure.
    let transport = FakeTransport::new(vec![Reply::Failure(EngineError::new(
        ErrorCode::BrainFailed,
        "could not reach the provider",
    ))]);
    let mut engine = Anthropic::with_options(transport, quick());
    engine.start(&anthropic_config(), &[]).expect("start");
    engine.send_turn(&Turn::new("hello")).expect("send");
    assert_eq!(
        next_event(&engine),
        EngineEvent::Failed {
            code: ErrorCode::BrainFailed,
            message: "could not reach the provider".into(),
        }
    );

    // Non-2xx HTTP status: the body is never echoed into the error.
    let transport = FakeTransport::new(vec![Reply::status(401)]);
    let mut engine = OpenAiCompatible::with_options(transport, quick());
    engine.start(&openai_config(), &[]).expect("start");
    engine.send_turn(&Turn::new("hello")).expect("send");
    let failed = next_event(&engine);
    assert_eq!(
        failed,
        EngineEvent::Failed {
            code: ErrorCode::BrainFailed,
            message: "provider returned HTTP 401".into(),
        }
    );
    if let EngineEvent::Failed { message, .. } = &failed {
        assert!(!message.contains("sk-secret"));
        assert!(!message.contains("hello"));
    }

    // An SSE error event.
    let transport = FakeTransport::new(vec![Reply::fixture(
        "data: {\"error\":{\"message\":\"overloaded\"}}\n\n",
    )]);
    let mut engine = OpenAiCompatible::with_options(transport, quick());
    engine.start(&openai_config(), &[]).expect("start");
    engine.send_turn(&Turn::new("hello")).expect("send");
    assert_eq!(
        next_event(&engine),
        EngineEvent::Failed {
            code: ErrorCode::BrainFailed,
            message: "provider reported an error".into(),
        }
    );
}

#[tokio::test]
async fn model_lists_are_fetched_from_the_provider_with_fixtures() {
    let transport = FakeTransport::new(vec![Reply::fixture(OPENAI_MODELS)]);
    let ids = fetch_models_with(&openai_config(), transport.as_ref())
        .await
        .expect("models");
    assert_eq!(ids, vec!["fast-model", "smart-model"]);
    let requests = transport.requests();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].method, "GET");
    assert_eq!(requests[0].url, "https://fixture.test/v1/models");
    assert_eq!(
        requests[0].header("Authorization"),
        Some("Bearer sk-secret")
    );

    let transport = FakeTransport::new(vec![
        Reply::fixture(ANTHROPIC_MODELS_PAGE1),
        Reply::fixture(ANTHROPIC_MODELS_PAGE2),
    ]);
    let ids = fetch_models_with(&anthropic_config(), transport.as_ref())
        .await
        .expect("models");
    assert_eq!(ids, vec!["claude-fast", "claude-smart"]);
    let requests = transport.requests();
    assert_eq!(requests.len(), 2);
    assert_eq!(requests[0].header("x-api-key"), Some("sk-ant-secret"));
    assert_eq!(requests[0].header("anthropic-version"), Some("2023-06-01"));
    assert!(requests[1].url.contains("after_id=claude-fast"));
}

#[test]
fn session_brain_loop_streams_tools_and_finishes_with_listening() {
    let transport = FakeTransport::new(vec![
        Reply::fixture(OPENAI_TOOLS),
        Reply::fixture(OPENAI_TEXT),
    ]);
    let factory_transport = transport.clone();
    let mut session = Session::new(move |_, _| {
        Ok(Box::new(OpenAiCompatible::with_options(
            factory_transport.clone(),
            quick(),
        )))
    });
    session.handle(Inbound::Hello {
        protocol: PROTOCOL_VERSION,
        shell: "test".into(),
        tools: catalog::names()
            .iter()
            .map(|name| (*name).to_owned())
            .collect(),
    });
    session.handle(Inbound::SessionStart);
    session.handle(Inbound::Config {
        brain: Some(openai_config()),
        settings: Settings::default(),
        speech: None,
    });

    let mut out: Vec<Outbound> = session.handle(Inbound::UserFinal {
        text: "open Notes and write hello".into(),
    });
    let mut calls: Vec<(String, String, Value)> = Vec::new();
    let mut answered = false;
    let deadline = Instant::now() + Duration::from_secs(3);
    while !answered {
        let tool = out.iter().find_map(|event| match event {
            Outbound::ToolCall { id, name, args }
                if !calls.iter().any(|(seen, _, _)| seen == id) =>
            {
                Some((id.clone(), name.clone(), args.clone()))
            }
            _ => None,
        });
        if let Some((id, name, args)) = tool {
            calls.push((id.clone(), name.clone(), args.clone()));
            let output = if name == "screen.read" {
                json!({"text": "#1 window Notes\n#5 button Send"})
            } else {
                json!(null)
            };
            out.extend(session.handle(Inbound::ToolResult {
                id,
                ok: true,
                output,
                error: None,
            }));
        }
        out.extend(session.pump());
        answered = calls.len() == 2
            && out.iter().any(|event| {
                matches!(
                    event,
                    Outbound::State {
                        state: SessionState::Listening
                    }
                )
            })
            && out
                .iter()
                .any(|event| matches!(event, Outbound::Say { done: true, .. }));
        assert!(Instant::now() < deadline, "session did not finish: {out:?}");
        std::thread::sleep(Duration::from_millis(2));
    }
    let names: Vec<&str> = calls.iter().map(|(_, name, _)| name.as_str()).collect();
    assert_eq!(names, vec!["app.open", "screen.read"]);
    let said: String = out
        .iter()
        .filter_map(|event| match event {
            Outbound::Say { text, done: false } => Some(text.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(said, "Done.");
    assert!(out.iter().any(|event| matches!(
        event,
        Outbound::Step {
            status: StepStatus::Done,
            ..
        }
    )));
    assert_eq!(transport.request_count(), 2);
}

#[test]
fn an_instant_request_cancels_a_running_model_turn_and_starts_the_next_one_fresh() {
    let transport = FakeTransport::new(vec![Reply::Hang, Reply::fixture(OPENAI_TEXT)]);
    let factory_transport = transport.clone();
    let mut session = Session::new(move |_, _| {
        Ok(Box::new(OpenAiCompatible::with_options(
            factory_transport.clone(),
            quick(),
        )))
    });
    session.handle(Inbound::Hello {
        protocol: PROTOCOL_VERSION,
        shell: "test".into(),
        tools: catalog::names()
            .iter()
            .map(|name| (*name).to_owned())
            .collect(),
    });
    session.handle(Inbound::SessionStart);
    session.handle(Inbound::Config {
        brain: Some(openai_config()),
        settings: Settings::default(),
        speech: None,
    });

    let first = session.handle(Inbound::UserFinal {
        text: "what's the weather".into(),
    });
    assert!(first.iter().any(|event| matches!(
        event,
        Outbound::State {
            state: SessionState::Thinking
        }
    )));
    wait_for_requests(&transport, 1);

    let instant = session.handle(Inbound::UserFinal {
        text: "open Notes".into(),
    });
    let (call_id, name) = instant
        .iter()
        .find_map(|event| match event {
            Outbound::ToolCall { id, name, .. } => Some((id.clone(), name.clone())),
            _ => None,
        })
        .expect("instant tool call");
    assert_eq!(name, "app.open");
    let closed = session.handle(Inbound::ToolResult {
        id: call_id,
        ok: true,
        output: json!(null),
        error: None,
    });
    assert!(closed.iter().any(|event| matches!(
        event,
        Outbound::State {
            state: SessionState::Listening
        }
    )));
    assert!(session.pump().is_empty());

    let mut events = session.handle(Inbound::UserFinal {
        text: "what now".into(),
    });
    let deadline = Instant::now() + Duration::from_secs(3);
    loop {
        events.extend(session.pump());
        let done = events
            .iter()
            .any(|event| matches!(event, Outbound::Say { done: true, .. }));
        let listening = events.iter().any(|event| {
            matches!(
                event,
                Outbound::State {
                    state: SessionState::Listening
                }
            )
        });
        if done && listening {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "second turn did not finish: {events:?}"
        );
        std::thread::sleep(Duration::from_millis(2));
    }
    let requests = transport.requests();
    assert_eq!(requests.len(), 2);
    let messages = requests[1].json_body().expect("json")["messages"]
        .as_array()
        .expect("messages")
        .clone();
    assert_eq!(messages.len(), 2, "the cancelled turn is not in history");
    assert_eq!(messages[0]["role"], "system");
    let content = messages[1]["content"].as_str().expect("content");
    assert!(content.starts_with("what now"), "{content}");
    assert!(!content.contains("weather"), "{content}");
}

#[test]
fn a_new_user_turn_cancels_the_previous_model_turn_before_sending() {
    let transport = FakeTransport::new(vec![Reply::Hang, Reply::fixture(OPENAI_TEXT)]);
    let factory_transport = transport.clone();
    let mut session = Session::new(move |_, _| {
        Ok(Box::new(OpenAiCompatible::with_options(
            factory_transport.clone(),
            quick(),
        )))
    });
    session.handle(Inbound::Hello {
        protocol: PROTOCOL_VERSION,
        shell: "test".into(),
        tools: catalog::names()
            .iter()
            .map(|name| (*name).to_owned())
            .collect(),
    });
    session.handle(Inbound::SessionStart);
    session.handle(Inbound::Config {
        brain: Some(openai_config()),
        settings: Settings::default(),
        speech: None,
    });

    let first = session.handle(Inbound::UserFinal {
        text: "first words".into(),
    });
    assert!(first.iter().any(|event| matches!(
        event,
        Outbound::State {
            state: SessionState::Thinking
        }
    )));
    wait_for_requests(&transport, 1);

    let mut events = session.handle(Inbound::UserFinal {
        text: "second words".into(),
    });
    let deadline = Instant::now() + Duration::from_secs(3);
    loop {
        events.extend(session.pump());
        let said: String = events
            .iter()
            .filter_map(|event| match event {
                Outbound::Say { text, done: false } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        if said == "Done." {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "new turn did not answer: {events:?}"
        );
        std::thread::sleep(Duration::from_millis(2));
    }
    let requests = transport.requests();
    assert_eq!(requests.len(), 2);
    let messages = requests[1].json_body().expect("json")["messages"]
        .as_array()
        .expect("messages")
        .clone();
    assert_eq!(messages.len(), 2, "the cancelled turn is not in history");
    let content = messages[1]["content"].as_str().expect("content");
    assert!(content.starts_with("second words"), "{content}");
    assert!(!content.contains("first words"), "{content}");
}

#[test]
fn session_gate_confirm_carries_ui_evidence_from_screen_read() {
    let mut session = Session::new(|_, _| {
        Ok(Box::new(flash_core::engine::Scripted::new(vec![
            EngineEvent::ToolCall(flash_core::protocol::ToolCall {
                id: "call_read".into(),
                name: "screen.read".into(),
                args: json!({}),
            }),
            EngineEvent::ToolCall(flash_core::protocol::ToolCall {
                id: "call_send".into(),
                name: "ui.press".into(),
                args: json!({"target": "#5"}),
            }),
            EngineEvent::Finished,
        ])))
    });
    session.handle(Inbound::Hello {
        protocol: PROTOCOL_VERSION,
        shell: "test".into(),
        tools: catalog::names()
            .iter()
            .map(|name| (*name).to_owned())
            .collect(),
    });
    session.handle(Inbound::SessionStart);
    session.handle(Inbound::Config {
        brain: Some(openai_config()),
        settings: Settings::default(),
        speech: None,
    });
    let _ = session.handle(Inbound::UserFinal {
        text: "send the message".into(),
    });
    let events = session.handle(Inbound::ToolResult {
        id: "call_read".into(),
        ok: true,
        output: Value::String("#1 window Compose\n#5 button Send".into()),
        error: None,
    });
    let confirm = events.iter().find_map(|event| match event {
        Outbound::Confirm { id, text, target } => Some((id.clone(), text.clone(), target.clone())),
        _ => None,
    });
    let (id, text, target) = confirm.expect("confirm from the gate");
    assert_eq!(text, "Send this?");
    assert_eq!(
        target,
        Some(flash_core::protocol::Target::Element("#5".into()))
    );
    let allowed = session.handle(Inbound::ConfirmResult { id, allow: true });
    assert!(allowed.iter().any(|event| matches!(
        event,
        Outbound::ToolCall { name, .. } if name == "ui.press"
    )));
}
