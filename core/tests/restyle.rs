//! P2.6: spoken restyle runs instantly from the catalog, without a model,
//! and still passes the local safety gate. No network or engine is built.

use flash_core::catalog;
use flash_core::engine::{EngineError, EngineEvent, Scripted};
use flash_core::protocol::{
    BrainConfig, BrainKind, ErrorCode, Inbound, Outbound, PROTOCOL_VERSION, SessionState, Settings,
    StepStatus,
};
use flash_core::session::Session;
use serde_json::{Value, json};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

fn brain() -> BrainConfig {
    BrainConfig {
        kind: BrainKind::OpenaiCompatible,
        base_url: Some("https://fixture.test/v1".into()),
        model: "test".into(),
        api_key: Some("sk-secret".into()),
        ..BrainConfig::default()
    }
}

fn hello(session: &mut Session) {
    let events = session.handle(Inbound::Hello {
        protocol: PROTOCOL_VERSION,
        shell: "test".into(),
        tools: catalog::names().into_iter().map(str::to_owned).collect(),
    });
    assert!(matches!(events[..], [Outbound::Hello { .. }]));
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
fn instant_restyle_phrases_run_without_building_a_model() {
    let builds = Arc::new(AtomicUsize::new(0));
    let counted = builds.clone();
    let mut session = Session::new(move |_, _| {
        counted.fetch_add(1, Ordering::SeqCst);
        Err(EngineError::new(
            ErrorCode::BrainFailed,
            "no model in this test",
        ))
    });
    hello(&mut session);
    session.handle(Inbound::SessionStart);
    session.handle(Inbound::Config {
        brain: Some(brain()),
        settings: Settings::default(),
        speech: None,
    });

    let cases: [(&str, &str, Value, &str); 9] = [
        (
            "bigger",
            "draw.edit",
            json!({"id": "that", "sizeStep": 1}),
            "Make it bigger",
        ),
        (
            "make it red",
            "draw.edit",
            json!({"id": "that", "color": "red"}),
            "Make it red",
        ),
        (
            "move that",
            "draw.edit",
            json!({"id": "that", "move": "pointer"}),
            "Move that",
        ),
        (
            "move that left",
            "draw.edit",
            json!({"id": "that", "move": "left"}),
            "Move that left",
        ),
        (
            "close that",
            "draw.erase",
            json!({"id": "that"}),
            "Close that",
        ),
        (
            "pin that",
            "draw.edit",
            json!({"id": "that", "pinned": true}),
            "Pin that",
        ),
        (
            "smaller",
            "draw.edit",
            json!({"id": "that", "sizeStep": -1}),
            "Make it smaller",
        ),
        (
            "make that blue",
            "draw.edit",
            json!({"id": "that", "color": "blue"}),
            "Make it blue",
        ),
        (
            "unpin that",
            "draw.edit",
            json!({"id": "that", "pinned": false}),
            "Unpin that",
        ),
    ];
    for (text, name, args, label) in cases {
        let events = session.handle(Inbound::UserFinal { text: text.into() });
        assert_eq!(
            events
                .iter()
                .filter_map(|event| match event {
                    Outbound::State { state } => Some(*state),
                    _ => None,
                })
                .collect::<Vec<_>>(),
            vec![SessionState::Acting],
            "{text}: {events:?}"
        );
        assert!(
            events.iter().any(|event| matches!(
                event,
                Outbound::Step { label: step, status: StepStatus::Running, .. } if step == label
            )),
            "{text}: {events:?}"
        );
        let calls = tool_calls(&events);
        assert_eq!(calls.len(), 1, "{text}: {events:?}");
        assert_eq!(calls[0].1, name, "{text}");
        assert_eq!(calls[0].2, args, "{text}");
        let done = session.handle(Inbound::ToolResult {
            id: calls[0].0.clone(),
            ok: true,
            output: Value::Null,
            error: None,
        });
        assert!(
            done.iter().any(|event| matches!(
                event,
                Outbound::Step { id, status: StepStatus::Done, .. } if *id == calls[0].0
            )),
            "{text}: {done:?}"
        );
        assert!(
            done.iter().any(|event| matches!(
                event,
                Outbound::State {
                    state: SessionState::Listening
                }
            )),
            "{text}: {done:?}"
        );
    }
    assert_eq!(
        builds.load(Ordering::SeqCst),
        0,
        "instant restyle must not build or call a model"
    );
}

#[test]
fn instant_restyle_still_obeys_the_safety_gate() {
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
    hello(&mut session);
    session.handle(Inbound::SessionStart);
    session.handle(Inbound::Config {
        brain: Some(brain()),
        settings: Settings {
            blocked_apps: vec!["Mail".into()],
            ..Settings::default()
        },
        speech: None,
    });
    let started = session.handle(Inbound::UserFinal {
        text: "what's in my inbox".into(),
    });
    let read = tool_calls(&started)
        .into_iter()
        .find(|(_, name, _)| name == "screen.read")
        .expect("screen.read call");
    let after_read = session.handle(Inbound::ToolResult {
        id: read.0,
        ok: true,
        output: json!(
            "app \"Mail\" com.apple.mail\n#1 window \"Inbox\" @0,0,800,600\n#2 button \"Send\" @10,10,80,30"
        ),
        error: None,
    });
    assert!(
        after_read.iter().any(|event| matches!(
            event,
            Outbound::State {
                state: SessionState::Listening
            }
        )),
        "{after_read:?}"
    );

    let blocked = session.handle(Inbound::UserFinal {
        text: "make it red".into(),
    });
    assert!(
        tool_calls(&blocked).is_empty(),
        "blocked app restyle reached the shell: {blocked:?}"
    );
    assert!(
        blocked.iter().any(|event| matches!(
            event,
            Outbound::Step { label, status: StepStatus::Failed, .. } if label == "Make it red"
        )),
        "{blocked:?}"
    );
    assert!(
        blocked.iter().any(|event| matches!(
            event,
            Outbound::Say { text, .. } if text.contains("never-touch")
        )),
        "{blocked:?}"
    );
    assert!(blocked.iter().any(|event| matches!(
        event,
        Outbound::State {
            state: SessionState::Listening
        }
    )));

    // A denied restyle leaves the session able to answer the next request.
    let next = session.handle(Inbound::UserFinal {
        text: "open Notes".into(),
    });
    let opened = tool_calls(&next);
    assert_eq!(opened.len(), 1, "{next:?}");
    assert_eq!(opened[0].1, "app.open");
    let done = session.handle(Inbound::ToolResult {
        id: opened[0].0.clone(),
        ok: true,
        output: Value::Null,
        error: None,
    });
    assert!(done.iter().any(|event| matches!(
        event,
        Outbound::State {
            state: SessionState::Listening
        }
    )));
}
