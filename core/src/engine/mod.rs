//! Model engines. A text engine takes a finished turn and streams text and
//! tool calls; a live engine additionally takes and returns audio (phase 2).
//!
//! Phase 0 defines the trait and ships a `Scripted` engine for tests. F5
//! (P1.5) fills in the HTTP clients: `openai_compatible`, `anthropic`, and the
//! prompt and stream parser they share.

pub mod anthropic;
pub mod openai_compatible;

use crate::catalog::ToolSpec;
use crate::protocol::{BrainConfig, BrainKind, ErrorCode, ToolCall};
use std::sync::mpsc::{Receiver, Sender, channel};

/// One finished user turn, spoken or typed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Turn {
    pub text: String,
}

/// What an engine reports while answering a turn.
#[derive(Debug, Clone, PartialEq)]
pub enum EngineEvent {
    /// A chunk of answer text, streamed as it arrives.
    TextDelta(String),
    /// A complete tool call. The core may send the next one before the model
    /// has finished writing.
    ToolCall(ToolCall),
    /// The reply is complete and no more events follow for this turn.
    Finished,
    /// The request failed. `message` is safe for logs: no user content.
    Failed { code: ErrorCode, message: String },
}

/// An engine could not start or send a request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EngineError {
    pub code: ErrorCode,
    pub message: String,
}

impl EngineError {
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        EngineError {
            code,
            message: message.into(),
        }
    }
}

/// A model route. One engine belongs to one session and is only touched by the
/// core thread. Implementations buffer events on their own threads so
/// [`Engine::events`] never blocks.
pub trait Engine: Send {
    /// Open the connection and send the fixed prompt and tool list.
    fn start(&mut self, config: &BrainConfig, tools: &[ToolSpec]) -> Result<(), EngineError>;
    /// Send one finished user turn. `user.partial` may warm this early (F5).
    fn send_turn(&mut self, turn: &Turn) -> Result<(), EngineError>;
    /// Drop the reply in progress. The next `send_turn` starts fresh.
    fn cancel(&mut self);
    /// The stream of events produced so far. Draining it never blocks.
    fn events(&self) -> &Receiver<EngineEvent>;
}

/// Builds the engine for a brain config. F5 replaces the stubs with real
/// clients; `Scripted` is only chosen by tests.
pub fn build(config: &BrainConfig, _tools: &[ToolSpec]) -> Result<Box<dyn Engine>, EngineError> {
    match config.kind {
        BrainKind::OpenaiCompatible => Ok(Box::new(openai_compatible::OpenAiCompatible::new())),
        BrainKind::Anthropic => Ok(Box::new(anthropic::Anthropic::new())),
        other => Err(EngineError::new(
            ErrorCode::BrainFailed,
            format!("{} is not available in this build", other.as_str()),
        )),
    }
}

/// A deterministic engine for tests: it plays back a fixed script of events
/// on each turn and never touches the network.
#[derive(Debug)]
pub struct Scripted {
    script: Vec<EngineEvent>,
    tx: Sender<EngineEvent>,
    rx: Receiver<EngineEvent>,
}

impl Scripted {
    pub fn new(script: Vec<EngineEvent>) -> Self {
        let (tx, rx) = channel();
        Scripted { script, tx, rx }
    }

    /// The standard script for "open Notes and write hello": open the app,
    /// read the screen, set the field, then answer.
    pub fn open_notes_and_write_hello() -> Self {
        Scripted::new(vec![
            EngineEvent::ToolCall(ToolCall {
                id: String::new(),
                name: "app.open".into(),
                args: serde_json::json!({"name": "Notes"}),
            }),
            EngineEvent::ToolCall(ToolCall {
                id: String::new(),
                name: "screen.read".into(),
                args: serde_json::json!({}),
            }),
            EngineEvent::ToolCall(ToolCall {
                id: String::new(),
                name: "ui.set_value".into(),
                args: serde_json::json!({"target": "#4", "text": "hello"}),
            }),
            EngineEvent::TextDelta("Done.".into()),
            EngineEvent::Finished,
        ])
    }
}

impl Engine for Scripted {
    fn start(&mut self, _config: &BrainConfig, _tools: &[ToolSpec]) -> Result<(), EngineError> {
        Ok(())
    }

    fn send_turn(&mut self, _turn: &Turn) -> Result<(), EngineError> {
        for event in &self.script {
            let _ = self.tx.send(event.clone());
        }
        Ok(())
    }

    fn cancel(&mut self) {
        while self.rx.try_recv().is_ok() {}
    }

    fn events(&self) -> &Receiver<EngineEvent> {
        &self.rx
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(kind: BrainKind) -> BrainConfig {
        BrainConfig {
            kind,
            base_url: None,
            model: "test".into(),
            api_key: None,
        }
    }

    #[test]
    fn scripted_plays_its_script_on_each_turn() {
        let mut engine = Scripted::new(vec![
            EngineEvent::TextDelta("hi".into()),
            EngineEvent::Finished,
        ]);
        let cfg = config(BrainKind::OpenaiCompatible);
        assert_eq!(engine.start(&cfg, &[]), Ok(()));
        engine
            .send_turn(&Turn {
                text: "hello".into(),
            })
            .expect("send");
        let events: Vec<EngineEvent> = engine.events().try_iter().collect();
        assert_eq!(
            events,
            vec![EngineEvent::TextDelta("hi".into()), EngineEvent::Finished]
        );
        engine.cancel();
        assert!(engine.events().try_recv().is_err());
    }

    #[test]
    fn build_rejects_routes_that_are_not_wired_yet() {
        let result = build(&config(BrainKind::Gemini), &[]);
        assert!(matches!(
            result,
            Err(EngineError {
                code: ErrorCode::BrainFailed,
                ..
            })
        ));
    }
}
