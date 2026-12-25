//! One conversation, from the start key to Esc Esc. Pure state: it takes an
//! inbound message and returns the events to emit, so it is easy to test and
//! never calls back into the shell while it holds a lock.
//!
//! Instant requests run from the catalog without a model. Everything else is
//! routed to the engine for the configured brain; events come back one tool
//! call at a time, and each call waits for its `tool.result` before the next
//! streamed event is read.

use crate::catalog::{self, ToolSpec};
use crate::engine::{Engine, EngineError, EngineEvent, Turn};
use crate::gate::{self, Verdict};
use crate::instant;
use crate::protocol::{
    BrainConfig, ErrorCode, Inbound, Outbound, PROTOCOL_VERSION, SessionState, Settings,
    StepStatus, ToolCall,
};
use std::collections::{HashMap, VecDeque};

type Factory =
    Box<dyn Fn(&BrainConfig, &[ToolSpec]) -> Result<Box<dyn Engine>, EngineError> + Send>;

/// A tool call on its way to the shell.
struct PendingCall {
    call: ToolCall,
    label: String,
}

pub struct Session {
    factory: Factory,
    state: Option<SessionState>,
    brain: Option<BrainConfig>,
    settings: Settings,
    shell_tools: Vec<String>,
    engine: Option<Box<dyn Engine>>,
    /// The call whose `tool.result` we are waiting for.
    in_flight: Option<String>,
    labels: HashMap<String, String>,
    queue: VecDeque<PendingCall>,
    confirms: HashMap<String, PendingCall>,
    pending_confirm: bool,
    say_open: bool,
    turn_finished: bool,
    next_id: u64,
}

impl Default for Session {
    fn default() -> Self {
        Session::new(crate::engine::build)
    }
}

impl Session {
    pub fn new<F>(factory: F) -> Self
    where
        F: Fn(&BrainConfig, &[ToolSpec]) -> Result<Box<dyn Engine>, EngineError> + Send + 'static,
    {
        Session {
            factory: Box::new(factory),
            state: None,
            brain: None,
            settings: Settings::default(),
            shell_tools: Vec::new(),
            engine: None,
            in_flight: None,
            labels: HashMap::new(),
            queue: VecDeque::new(),
            confirms: HashMap::new(),
            pending_confirm: false,
            say_open: false,
            turn_finished: false,
            next_id: 0,
        }
    }

    pub fn handle(&mut self, message: Inbound) -> Vec<Outbound> {
        match message {
            Inbound::Hello {
                protocol,
                shell: _,
                tools,
            } => self.on_hello(protocol, tools),
            Inbound::Config { brain, settings } => self.on_config(brain, settings),
            Inbound::SessionStart => self.on_start(),
            Inbound::SessionStop { .. } => self.on_stop(),
            _ if !self.active() => vec![error(
                ErrorCode::NotInSession,
                "start a session first".to_owned(),
            )],
            Inbound::UserPartial { .. } => Vec::new(),
            Inbound::UserInterrupt => self.on_interrupt(),
            Inbound::UserFinal { text } => self.on_request(&text),
            // P2.1: live engines forward microphone audio.
            Inbound::UserAudio { .. } => Vec::new(),
            Inbound::ToolResult { id, ok, .. } => self.on_tool_result(id, ok),
            Inbound::ConfirmResult { id, allow } => self.on_confirm_result(id, allow),
        }
    }

    fn on_hello(&mut self, protocol: u32, tools: Vec<String>) -> Vec<Outbound> {
        if protocol != PROTOCOL_VERSION {
            return vec![error(
                ErrorCode::ProtocolMismatch,
                format!("core speaks protocol {PROTOCOL_VERSION}, shell sent {protocol}"),
            )];
        }
        self.shell_tools = tools;
        vec![Outbound::Hello {
            protocol: PROTOCOL_VERSION,
            core: env!("CARGO_PKG_VERSION").to_owned(),
        }]
    }

    fn on_config(&mut self, brain: Option<BrainConfig>, settings: Settings) -> Vec<Outbound> {
        self.settings = settings;
        if self.brain != brain {
            self.brain = brain;
            self.drop_engine();
        }
        Vec::new()
    }

    fn on_start(&mut self) -> Vec<Outbound> {
        self.drop_engine();
        self.reset_turn();
        self.set(SessionState::Listening)
    }

    fn on_stop(&mut self) -> Vec<Outbound> {
        self.drop_engine();
        self.reset_turn();
        self.set(SessionState::Idle)
    }

    fn on_interrupt(&mut self) -> Vec<Outbound> {
        // The current step finishes; queued steps and the reply in progress are
        // dropped.
        self.drop_engine();
        self.queue.clear();
        self.turn_finished = true;
        let mut events = Vec::new();
        if self.say_open {
            self.say_open = false;
            events.push(Outbound::Say {
                text: String::new(),
                done: true,
            });
        }
        if self.in_flight.is_none() && !self.pending_confirm {
            events.extend(self.set(SessionState::Listening));
        }
        events
    }

    fn active(&self) -> bool {
        matches!(self.state, Some(state) if state != SessionState::Idle)
    }

    fn set(&mut self, state: SessionState) -> Vec<Outbound> {
        if self.state == Some(state) {
            return Vec::new();
        }
        self.state = Some(state);
        vec![Outbound::State { state }]
    }

    fn reset_turn(&mut self) {
        self.in_flight = None;
        self.labels.clear();
        self.queue.clear();
        self.confirms.clear();
        self.pending_confirm = false;
        self.say_open = false;
        self.turn_finished = false;
    }

    fn drop_engine(&mut self) {
        if let Some(mut engine) = self.engine.take() {
            engine.cancel();
        }
    }

    fn on_request(&mut self, text: &str) -> Vec<Outbound> {
        self.reset_turn();
        if let Some(call) = instant::match_request(text) {
            self.next_id += 1;
            let id = format!("i{}", self.next_id);
            self.queue.push_back(PendingCall {
                call: ToolCall {
                    id,
                    name: call.name.to_owned(),
                    args: call.args,
                },
                label: call.label,
            });
            self.turn_finished = true;
            let mut events = self.set(SessionState::Acting);
            events.extend(self.dispatch_next());
            events.extend(self.maybe_listen());
            return events;
        }
        let Some(brain) = self.brain.clone() else {
            return vec![
                Outbound::Say {
                    text: "Connect a model in Settings so I can do that.".to_owned(),
                    done: true,
                },
                error(ErrorCode::NoBrain, "no model is configured".to_owned()),
            ];
        };
        let mut events = self.set(SessionState::Thinking);
        if let Err(err) = self.ensure_engine(&brain) {
            events.extend(self.fail_turn(err));
            return events;
        }
        let sent = match self.engine.as_mut() {
            Some(engine) => engine.send_turn(&Turn {
                text: text.to_owned(),
            }),
            None => Err(EngineError::new(ErrorCode::BrainFailed, "no engine")),
        };
        match sent {
            Ok(()) => events.extend(self.drain_engine()),
            Err(err) => events.extend(self.fail_turn(err)),
        }
        events
    }

    fn ensure_engine(&mut self, brain: &BrainConfig) -> Result<(), EngineError> {
        if self.engine.is_some() {
            return Ok(());
        }
        let tools = self.tool_specs();
        let mut engine = (self.factory)(brain, &tools)?;
        engine.start(brain, &tools)?;
        self.engine = Some(engine);
        Ok(())
    }

    /// The catalog tools the shell said it implements. An empty list from the
    /// shell (older shells, tests) means the whole catalog.
    fn tool_specs(&self) -> Vec<ToolSpec> {
        catalog::catalog()
            .iter()
            .filter(|spec| {
                self.shell_tools.is_empty() || self.shell_tools.iter().any(|name| name == spec.name)
            })
            .cloned()
            .collect()
    }

    /// Reads engine events in order until a tool call needs the shell or the
    /// stream is empty. Text and tool calls keep their streamed order.
    fn drain_engine(&mut self) -> Vec<Outbound> {
        let mut events = Vec::new();
        loop {
            if self.in_flight.is_some() || self.pending_confirm {
                break;
            }
            let next = self
                .engine
                .as_ref()
                .and_then(|engine| engine.events().try_recv().ok());
            let Some(event) = next else {
                break;
            };
            match event {
                EngineEvent::TextDelta(text) => {
                    if !text.is_empty() {
                        events.extend(self.set(SessionState::Speaking));
                        self.say_open = true;
                        events.push(Outbound::Say { text, done: false });
                    }
                }
                EngineEvent::ToolCall(call) => {
                    self.next_id += 1;
                    let label = catalog::label(&call);
                    let id = if call.id.is_empty() {
                        format!("i{}", self.next_id)
                    } else {
                        call.id.clone()
                    };
                    self.queue.push_back(PendingCall {
                        call: ToolCall { id, ..call },
                        label,
                    });
                    events.extend(self.dispatch_next());
                }
                EngineEvent::Finished => {
                    self.turn_finished = true;
                    events.extend(self.close_say());
                    events.extend(self.maybe_listen());
                }
                EngineEvent::Failed { code, message } => {
                    self.turn_finished = true;
                    self.queue.clear();
                    events.extend(self.close_say());
                    events.push(Outbound::Say {
                        text: "The model couldn't answer. Check Settings \u{203a} Brains.".into(),
                        done: true,
                    });
                    events.push(error(code, message));
                    events.extend(self.maybe_listen());
                }
            }
        }
        events
    }

    fn close_say(&mut self) -> Vec<Outbound> {
        if !self.say_open {
            return Vec::new();
        }
        self.say_open = false;
        vec![Outbound::Say {
            text: String::new(),
            done: true,
        }]
    }

    fn maybe_listen(&mut self) -> Vec<Outbound> {
        if self.turn_finished
            && self.in_flight.is_none()
            && !self.pending_confirm
            && self.queue.is_empty()
            && !self.say_open
        {
            self.set(SessionState::Listening)
        } else {
            Vec::new()
        }
    }

    /// Sends queued calls until one needs the shell or the gate asks first.
    /// Calls the gate denies, or the shell doesn't implement, fail their step
    /// and are skipped.
    fn dispatch_next(&mut self) -> Vec<Outbound> {
        let mut events = Vec::new();
        loop {
            if self.in_flight.is_some() || self.pending_confirm {
                break;
            }
            let Some(pending) = self.queue.pop_front() else {
                break;
            };
            if !self.shell_tools.is_empty()
                && !self
                    .shell_tools
                    .iter()
                    .any(|name| name == &pending.call.name)
            {
                events.push(error(
                    ErrorCode::UnknownTool,
                    format!("the app does not implement {}", pending.call.name),
                ));
                events.push(Outbound::Step {
                    id: pending.call.id,
                    label: pending.label,
                    status: StepStatus::Failed,
                });
                continue;
            }
            match gate::check(&pending.call, &self.settings) {
                Verdict::Allow => {
                    events.extend(self.dispatch(pending));
                    break;
                }
                Verdict::Ask(question) => {
                    self.next_id += 1;
                    let id = format!("c{}", self.next_id);
                    self.pending_confirm = true;
                    self.confirms.insert(id.clone(), pending);
                    events.extend(self.set(SessionState::Acting));
                    events.push(Outbound::Confirm {
                        id,
                        text: question,
                        target: None,
                    });
                    break;
                }
                Verdict::Deny(reason) => {
                    events.push(Outbound::Step {
                        id: pending.call.id,
                        label: pending.label,
                        status: StepStatus::Failed,
                    });
                    events.push(Outbound::Say {
                        text: format!("I can't do that: {reason}."),
                        done: true,
                    });
                }
            }
        }
        events
    }

    fn dispatch(&mut self, pending: PendingCall) -> Vec<Outbound> {
        let id = pending.call.id.clone();
        self.labels.insert(id.clone(), pending.label.clone());
        self.in_flight = Some(id);
        let mut events = self.set(SessionState::Acting);
        events.push(Outbound::Step {
            id: pending.call.id.clone(),
            label: pending.label,
            status: StepStatus::Running,
        });
        events.push(Outbound::ToolCall {
            id: pending.call.id,
            name: pending.call.name,
            args: pending.call.args,
        });
        events
    }

    fn on_tool_result(&mut self, id: String, ok: bool) -> Vec<Outbound> {
        let Some(label) = self.labels.remove(&id) else {
            return vec![error(ErrorCode::UnknownTool, format!("no call {id}"))];
        };
        if self.in_flight.as_deref() == Some(id.as_str()) {
            self.in_flight = None;
        }
        let status = if ok {
            StepStatus::Done
        } else {
            StepStatus::Failed
        };
        let mut events = vec![Outbound::Step { id, label, status }];
        events.extend(self.dispatch_next());
        events.extend(self.drain_engine());
        events.extend(self.maybe_listen());
        events
    }

    fn on_confirm_result(&mut self, id: String, allow: bool) -> Vec<Outbound> {
        let Some(pending) = self.confirms.remove(&id) else {
            return vec![error(ErrorCode::BadMessage, format!("no confirm {id}"))];
        };
        self.pending_confirm = false;
        let mut events = Vec::new();
        if allow {
            events.extend(self.dispatch(pending));
        } else {
            events.push(Outbound::Step {
                id: pending.call.id,
                label: pending.label,
                status: StepStatus::Failed,
            });
            events.push(Outbound::Say {
                text: "Okay, I won't.".to_owned(),
                done: true,
            });
        }
        events.extend(self.dispatch_next());
        events.extend(self.drain_engine());
        events.extend(self.maybe_listen());
        events
    }

    fn fail_turn(&mut self, err: EngineError) -> Vec<Outbound> {
        self.drop_engine();
        self.queue.clear();
        self.turn_finished = true;
        let mut events = self.close_say();
        events.push(Outbound::Say {
            text: "The model couldn't answer. Check Settings \u{203a} Brains.".into(),
            done: true,
        });
        events.push(error(err.code, err.message));
        events.extend(self.maybe_listen());
        events
    }
}

fn error(code: ErrorCode, message: String) -> Outbound {
    Outbound::Error { code, message }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog;
    use crate::engine::{Engine, EngineError, EngineEvent, Scripted};
    use crate::protocol::{BrainKind, StopReason};
    use serde_json::json;

    fn started() -> Session {
        let mut session = Session::default();
        session.handle(Inbound::SessionStart);
        session
    }

    fn hello(session: &mut Session, tools: &[&str]) -> Vec<Outbound> {
        session.handle(Inbound::Hello {
            protocol: PROTOCOL_VERSION,
            shell: "test".into(),
            tools: tools.iter().map(|name| (*name).to_owned()).collect(),
        })
    }

    fn all_tools() -> Vec<&'static str> {
        catalog::names()
    }

    fn brain() -> BrainConfig {
        BrainConfig {
            kind: BrainKind::OpenaiCompatible,
            base_url: None,
            model: "test-model".into(),
            api_key: Some("sk-secret".into()),
        }
    }

    fn scripted_factory(
        _config: &BrainConfig,
        _tools: &[ToolSpec],
    ) -> Result<Box<dyn Engine>, EngineError> {
        Ok(Box::new(Scripted::open_notes_and_write_hello()))
    }

    fn scripted_with(
        script: Vec<EngineEvent>,
    ) -> impl Fn(&BrainConfig, &[ToolSpec]) -> Result<Box<dyn Engine>, EngineError> + Send + 'static
    {
        move |_, _| Ok(Box::new(Scripted::new(script.clone())))
    }

    fn tool_calls(events: &[Outbound]) -> Vec<(String, String, serde_json::Value)> {
        events
            .iter()
            .filter_map(|event| match event {
                Outbound::ToolCall { id, name, args } => {
                    Some((id.clone(), name.clone(), args.clone()))
                }
                _ => None,
            })
            .collect()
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

    #[test]
    fn instant_request_runs_a_step_then_listens_again() {
        let mut session = started();
        let events = session.handle(Inbound::UserFinal {
            text: "open Notes".into(),
        });
        assert_eq!(
            events,
            vec![
                Outbound::State {
                    state: SessionState::Acting
                },
                Outbound::Step {
                    id: "i1".into(),
                    label: "Open Notes".into(),
                    status: StepStatus::Running
                },
                Outbound::ToolCall {
                    id: "i1".into(),
                    name: "app.open".into(),
                    args: json!({ "name": "Notes" })
                },
            ]
        );
        let events = session.handle(Inbound::ToolResult {
            id: "i1".into(),
            ok: true,
            output: json!(null),
            error: None,
        });
        assert_eq!(
            events,
            vec![
                Outbound::Step {
                    id: "i1".into(),
                    label: "Open Notes".into(),
                    status: StepStatus::Done
                },
                Outbound::State {
                    state: SessionState::Listening
                },
            ]
        );
    }

    #[test]
    fn model_request_without_a_brain_says_how_to_fix_it() {
        let mut session = started();
        let events = session.handle(Inbound::UserFinal {
            text: "summarise this page".into(),
        });
        assert!(matches!(
            events.last(),
            Some(Outbound::Error {
                code: ErrorCode::NoBrain,
                ..
            })
        ));
        assert!(
            events
                .iter()
                .any(|event| matches!(event, Outbound::Say { done: true, .. }))
        );
    }

    #[test]
    fn requests_outside_a_session_are_refused() {
        let mut session = Session::default();
        let events = session.handle(Inbound::UserFinal {
            text: "open Notes".into(),
        });
        assert!(matches!(
            events[..],
            [Outbound::Error {
                code: ErrorCode::NotInSession,
                ..
            }]
        ));
        let events = session.handle(Inbound::ToolResult {
            id: "i1".into(),
            ok: true,
            output: json!(null),
            error: None,
        });
        assert!(matches!(
            events[..],
            [Outbound::Error {
                code: ErrorCode::NotInSession,
                ..
            }]
        ));
    }

    #[test]
    fn stop_drops_pending_calls() {
        let mut session = started();
        session.handle(Inbound::UserFinal {
            text: "open Notes".into(),
        });
        let stopped = session.handle(Inbound::SessionStop {
            reason: StopReason::Escape,
        });
        assert_eq!(
            stopped,
            vec![Outbound::State {
                state: SessionState::Idle
            }]
        );
        let refused = session.handle(Inbound::ToolResult {
            id: "i1".into(),
            ok: true,
            output: json!(null),
            error: None,
        });
        assert!(matches!(
            refused[..],
            [Outbound::Error {
                code: ErrorCode::NotInSession,
                ..
            }]
        ));
        session.handle(Inbound::SessionStart);
        let events = session.handle(Inbound::ToolResult {
            id: "i1".into(),
            ok: true,
            output: json!(null),
            error: None,
        });
        assert!(matches!(
            events[..],
            [Outbound::Error {
                code: ErrorCode::UnknownTool,
                ..
            }]
        ));
    }

    #[test]
    fn stop_is_quiet_when_already_idle() {
        let mut session = started();
        session.handle(Inbound::SessionStop {
            reason: StopReason::Menu,
        });
        let again = session.handle(Inbound::SessionStop {
            reason: StopReason::Quit,
        });
        assert!(again.is_empty());
    }

    #[test]
    fn mismatched_protocol_is_reported() {
        let mut session = Session::default();
        let events = session.handle(Inbound::Hello {
            protocol: PROTOCOL_VERSION + 1,
            shell: "test".into(),
            tools: vec![],
        });
        assert!(matches!(
            events[..],
            [Outbound::Error {
                code: ErrorCode::ProtocolMismatch,
                ..
            }]
        ));
    }

    #[test]
    fn hello_replies_with_the_protocol_and_version() {
        let mut session = Session::default();
        let events = hello(&mut session, &["app.open"]);
        assert_eq!(
            events,
            vec![Outbound::Hello {
                protocol: PROTOCOL_VERSION,
                core: env!("CARGO_PKG_VERSION").to_owned()
            }]
        );
    }

    #[test]
    fn scripted_engine_runs_app_open_read_write_say() {
        let mut session = Session::new(scripted_factory);
        hello(
            &mut session,
            &["app.open", "screen.read", "ui.set_value", "ui.type", "wait"],
        );
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
        });
        let mut events = session.handle(Inbound::UserFinal {
            text: "open Notes and write hello".into(),
        });
        let mut calls = Vec::new();
        let mut said = String::new();
        let mut last_state = None;
        for _ in 0..8 {
            calls.extend(tool_calls(&events));
            for event in &events {
                match event {
                    Outbound::Say { text, .. } if !text.is_empty() => said.push_str(text),
                    Outbound::State { state } => last_state = Some(*state),
                    _ => {}
                }
            }
            let Some((id, _, _)) = tool_calls(&events).into_iter().next() else {
                break;
            };
            events = session.handle(Inbound::ToolResult {
                id,
                ok: true,
                output: json!({}),
                error: None,
            });
        }
        let names: Vec<&str> = calls.iter().map(|(_, name, _)| name.as_str()).collect();
        assert_eq!(names, vec!["app.open", "screen.read", "ui.set_value"]);
        assert_eq!(calls[0].2, json!({"name": "Notes"}));
        assert_eq!(calls[2].2, json!({"target": "#4", "text": "hello"}));
        assert_eq!(said, "Done.");
        assert_eq!(last_state, Some(SessionState::Listening));
    }

    #[test]
    fn tools_the_shell_did_not_list_are_never_called() {
        let mut session = started();
        hello(&mut session, &["screen.read"]);
        let events = session.handle(Inbound::UserFinal {
            text: "open Notes".into(),
        });
        assert!(tool_calls(&events).is_empty());
        assert!(events.iter().any(|event| matches!(
            event,
            Outbound::Error {
                code: ErrorCode::UnknownTool,
                ..
            }
        )));
        assert!(events.iter().any(|event| matches!(
            event,
            Outbound::Step {
                status: StepStatus::Failed,
                ..
            }
        )));
    }

    #[test]
    fn blocked_apps_are_refused_by_the_gate() {
        let mut session = started();
        hello(&mut session, &all_tools());
        session.handle(Inbound::Config {
            brain: None,
            settings: Settings {
                blocked_apps: vec!["Mail".into()],
                ..Settings::default()
            },
        });
        let events = session.handle(Inbound::UserFinal {
            text: "open Mail".into(),
        });
        assert!(tool_calls(&events).is_empty());
        assert!(events.iter().any(|event| matches!(
            event,
            Outbound::Say { text, done: true } if text.contains("can't do that")
        )));
        assert!(events.iter().any(|event| matches!(
            event,
            Outbound::State {
                state: SessionState::Listening
            }
        )));
    }

    #[test]
    fn takeover_tools_wait_for_confirm() {
        let mut session = Session::new(scripted_with(vec![
            EngineEvent::ToolCall(ToolCall {
                id: String::new(),
                name: "ui.drag".into(),
                args: json!({"from": {"x": 1, "y": 2}, "to": {"x": 3, "y": 4}}),
            }),
            EngineEvent::Finished,
        ]));
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
        });
        let events = session.handle(Inbound::UserFinal {
            text: "drag that there".into(),
        });
        assert!(tool_calls(&events).is_empty());
        let Some(Outbound::Confirm { id, text, .. }) = events
            .iter()
            .find(|event| matches!(event, Outbound::Confirm { .. }))
        else {
            panic!("expected a confirm, got {events:?}");
        };
        assert_eq!(text, "Take over the mouse?");
        let confirm_id = id.clone();

        // Denying fails the step and ends the turn.
        let denied = session.handle(Inbound::ConfirmResult {
            id: confirm_id.clone(),
            allow: false,
        });
        assert!(tool_calls(&denied).is_empty());
        assert!(denied.iter().any(|event| matches!(
            event,
            Outbound::Step {
                status: StepStatus::Failed,
                ..
            }
        )));
        assert!(states(&denied).contains(&SessionState::Listening));

        // Allowing with an unknown id is a bad message, not panic.
        let unknown = session.handle(Inbound::ConfirmResult {
            id: "c999".into(),
            allow: true,
        });
        assert!(matches!(
            unknown[..],
            [Outbound::Error {
                code: ErrorCode::BadMessage,
                ..
            }]
        ));

        // A new turn asks again, and allowing sends the tool call.
        let events = session.handle(Inbound::UserFinal {
            text: "drag that there".into(),
        });
        let confirm_id = events
            .iter()
            .find_map(|event| match event {
                Outbound::Confirm { id, .. } => Some(id.clone()),
                _ => None,
            })
            .expect("confirm");
        let allowed = session.handle(Inbound::ConfirmResult {
            id: confirm_id,
            allow: true,
        });
        let calls = tool_calls(&allowed);
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0].1, "ui.drag");
    }

    #[test]
    fn engine_start_failure_reports_brain_failed_and_keeps_listening() {
        let mut session = Session::default();
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(BrainConfig {
                kind: BrainKind::Anthropic,
                base_url: None,
                model: "claude".into(),
                api_key: Some("k".into()),
            }),
            settings: Settings::default(),
        });
        let events = session.handle(Inbound::UserFinal {
            text: "open Notes and write hello".into(),
        });
        assert!(events.iter().any(|event| matches!(
            event,
            Outbound::Error {
                code: ErrorCode::BrainFailed,
                ..
            }
        )));
        assert!(
            events
                .iter()
                .any(|event| matches!(event, Outbound::Say { done: true, .. }))
        );
        assert!(states(&events).contains(&SessionState::Listening));
    }

    #[test]
    fn start_again_clears_the_previous_turn() {
        let mut session = started();
        session.handle(Inbound::UserFinal {
            text: "open Notes".into(),
        });
        let events = session.handle(Inbound::SessionStart);
        assert_eq!(
            events,
            vec![Outbound::State {
                state: SessionState::Listening
            }]
        );
        let stale = session.handle(Inbound::ToolResult {
            id: "i1".into(),
            ok: true,
            output: json!(null),
            error: None,
        });
        assert!(matches!(
            stale[..],
            [Outbound::Error {
                code: ErrorCode::UnknownTool,
                ..
            }]
        ));
    }
}
