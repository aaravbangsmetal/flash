//! Model engines. A text engine takes a finished turn and streams text and
//! tool calls; a live engine additionally takes and returns audio (phase 2).
//!
//! Phase 1 ships two text routes: `openai_compatible` (chat completions with
//! tool calls, any base URL) and `anthropic` (messages with tool use). Both
//! stream server-sent events through the shared worker in [`stream`], send a
//! tool call the moment its arguments parse, warm a request on `user.partial`
//! and continue after tool results.

pub mod anthropic;
pub mod cloud;
pub mod codex;
mod config;
pub mod gemini;
pub mod gemini_live;
pub mod http;
pub mod live;
pub mod models;
pub mod openai_compatible;
pub mod openai_realtime;
pub mod speech;
pub mod sse;
pub mod stream;
pub mod ws;

use crate::catalog::ToolSpec;
use crate::prompt::TurnContext;
use crate::protocol::{BrainConfig, BrainKind, ErrorCode, StepStatus, ToolCall};
use serde_json::Value;
use std::sync::mpsc::{Receiver, Sender, channel};

pub use stream::Waker;

/// One finished user turn, spoken or typed, with the changing context last.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Turn {
    pub text: String,
    pub context: TurnContext,
}

impl Turn {
    pub fn new(text: impl Into<String>) -> Self {
        Turn {
            text: text.into(),
            context: TurnContext::default(),
        }
    }
}

/// The result of one tool call, fed back to the model.
#[derive(Debug, Clone, PartialEq)]
pub struct ToolOutcome {
    pub id: String,
    pub ok: bool,
    pub output: Value,
    pub error: Option<String>,
}

/// What an engine reports while answering a turn.
#[derive(Debug, Clone, PartialEq)]
pub enum EngineEvent {
    /// A chunk of answer text, streamed as it arrives.
    TextDelta(String),
    /// Live engines: base64 PCM16 speech to play at `rate` Hz.
    Audio { pcm16: String, rate: u32 },
    /// A complete tool call. The core may send the next one before the model
    /// has finished writing.
    ToolCall(ToolCall),
    /// A step the engine ran itself, such as a Codex command or file change.
    /// It is shown in the notch and never dispatched to the shell as a tool.
    Step {
        id: String,
        label: String,
        status: StepStatus,
    },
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
    /// Send one finished user turn. `user.partial` may warm this early.
    fn send_turn(&mut self, turn: &Turn) -> Result<(), EngineError>;
    /// Drop the reply in progress. The next `send_turn` starts fresh.
    fn cancel(&mut self);
    /// The stream of events produced so far. Draining it never blocks.
    fn events(&self) -> &Receiver<EngineEvent>;
    /// Warm a request for unfinished words; the final turn replaces or
    /// promotes it. Never emits events until `send_turn`.
    fn warm(&mut self, _turn: &Turn) -> Result<(), EngineError> {
        Ok(())
    }
    /// Feed a tool result back so the model can continue the turn.
    fn on_tool_result(&mut self, _outcome: &ToolOutcome) {}
    /// Lets the core wake its thread when an event arrives.
    fn set_waker(&mut self, _waker: Waker) {}
    /// Live engines: one base64 PCM16 microphone chunk at `rate` Hz.
    fn audio(&mut self, _pcm16: &str, _rate: u32) {}
    /// Gemini Live: one base64 JPEG screen frame.
    fn frame(&mut self, _jpeg: &str, _width: u32, _height: u32) {}
    /// Whether the engine consumes `user.audio`.
    fn takes_audio(&self) -> bool {
        false
    }
    /// Whether the engine consumes `user.frame`.
    fn takes_video(&self) -> bool {
        false
    }
}

/// Routes whose text engine can carry a screenshot image in a tool result.
/// Codex and the live engines take no screenshots this way.
pub fn takes_image(kind: BrainKind) -> bool {
    matches!(
        kind,
        BrainKind::OpenaiCompatible
            | BrainKind::Anthropic
            | BrainKind::Gemini
            | BrainKind::Bedrock
            | BrainKind::Vertex
            | BrainKind::AzureOpenai
            | BrainKind::OpenaiRealtime
    )
}

/// Routes that keep a live audio connection open for the whole session.
pub fn is_live(kind: BrainKind) -> bool {
    matches!(kind, BrainKind::OpenaiRealtime | BrainKind::GeminiLive)
}

/// Routes whose process stays alive between turns and sessions. Codex is
/// started when its config arrives and kept warm until the route is dropped.
pub fn keeps_warm(kind: BrainKind) -> bool {
    matches!(kind, BrainKind::Codex)
}

/// Builds the engine for a brain config. The caller then calls
/// [`Engine::start`] with the config and the tool list.
///
/// In debug builds, `FLASH_CORE_SCRIPTED` selects the deterministic
/// [`Scripted`] engine so the app's end-to-end checks can drive the real C ABI
/// without a network or a key: `open_notes_and_write_hello` plays that one
/// script, and `runbook` picks the script for each runbook task by its words.
pub fn build(_config: &BrainConfig, _tools: &[ToolSpec]) -> Result<Box<dyn Engine>, EngineError> {
    if cfg!(debug_assertions) {
        match std::env::var("FLASH_CORE_SCRIPTED").as_deref() {
            Ok("open_notes_and_write_hello") => {
                return Ok(Box::new(Scripted::open_notes_and_write_hello()));
            }
            Ok("runbook") => return Ok(Box::new(Scripted::runbook())),
            _ => {}
        }
    }
    match _config.kind {
        BrainKind::OpenaiCompatible => Ok(Box::new(openai_compatible::OpenAiCompatible::new())),
        BrainKind::Anthropic => Ok(Box::new(anthropic::Anthropic::new())),
        BrainKind::Gemini => Ok(Box::new(gemini::Gemini::new())),
        BrainKind::Codex => Ok(Box::new(codex::Codex::new())),
        BrainKind::OpenaiRealtime => Ok(Box::new(openai_realtime::OpenAiRealtime::new())),
        BrainKind::GeminiLive => Ok(Box::new(gemini_live::GeminiLive::new())),
        BrainKind::Bedrock => Ok(Box::new(cloud::Bedrock::new())),
        BrainKind::Vertex => Ok(Box::new(cloud::Vertex::new())),
        BrainKind::AzureOpenai => Ok(Box::new(cloud::AzureOpenAi::new())),
    }
}

/// A deterministic engine for tests: it plays back a fixed script of events
/// on each turn and never touches the network.
#[derive(Debug)]
pub struct Scripted {
    script: Vec<EngineEvent>,
    /// Scripts chosen by the turn's words; `script` plays when none match.
    by_words: Vec<(String, Vec<EngineEvent>)>,
    tx: Sender<EngineEvent>,
    rx: Receiver<EngineEvent>,
}

fn scripted_call(name: &str, args: Value) -> EngineEvent {
    EngineEvent::ToolCall(ToolCall {
        id: String::new(),
        name: name.into(),
        args,
    })
}

fn scripted_words(text: &str) -> String {
    text.trim()
        .trim_end_matches(['.', '!', '?'])
        .trim()
        .to_lowercase()
}

impl Scripted {
    pub fn new(script: Vec<EngineEvent>) -> Self {
        let (tx, rx) = channel();
        Scripted {
            script,
            by_words: Vec::new(),
            tx,
            rx,
        }
    }

    /// The P1.7 runbook's model turns (tests/e2e/README.md): "write hello"
    /// types at the caret, "point at the New Note button" reads the screen
    /// and points at `#2`, and "open Notes and write hello" plays
    /// [`Scripted::open_notes_and_write_hello`]. Anything else just answers.
    pub fn runbook() -> Self {
        let mut engine = Scripted::new(vec![
            EngineEvent::TextDelta("I can't do that in a scripted run.".into()),
            EngineEvent::Finished,
        ]);
        engine.by_words = vec![
            (
                "open notes and write hello".into(),
                Scripted::open_notes_and_write_hello().script,
            ),
            (
                "write hello".into(),
                vec![
                    scripted_call("ui.type", serde_json::json!({"text": "hello"})),
                    EngineEvent::TextDelta("Done.".into()),
                    EngineEvent::Finished,
                ],
            ),
            (
                "point at the new note button".into(),
                vec![
                    scripted_call("screen.read", serde_json::json!({})),
                    scripted_call(
                        "cursor.point",
                        serde_json::json!({"target": "#2", "label": "New Note"}),
                    ),
                    EngineEvent::TextDelta("It's here.".into()),
                    EngineEvent::Finished,
                ],
            ),
        ];
        engine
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

    fn send_turn(&mut self, turn: &Turn) -> Result<(), EngineError> {
        let words = scripted_words(&turn.text);
        let script = self
            .by_words
            .iter()
            .find(|(phrase, _)| *phrase == words)
            .map_or(&self.script, |(_, script)| script);
        for event in script {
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
            ..BrainConfig::default()
        }
    }

    #[test]
    fn text_routes_take_screenshots_and_live_routes_do_not() {
        assert!(takes_image(BrainKind::OpenaiCompatible));
        assert!(takes_image(BrainKind::Anthropic));
        assert!(takes_image(BrainKind::Gemini));
        assert!(takes_image(BrainKind::Bedrock));
        assert!(takes_image(BrainKind::Vertex));
        assert!(takes_image(BrainKind::AzureOpenai));
        assert!(!takes_image(BrainKind::Codex));
        assert!(takes_image(BrainKind::OpenaiRealtime));
        assert!(!takes_image(BrainKind::GeminiLive));
    }

    #[test]
    fn scripted_plays_its_script_on_each_turn() {
        let mut engine = Scripted::new(vec![
            EngineEvent::TextDelta("hi".into()),
            EngineEvent::Finished,
        ]);
        let cfg = config(BrainKind::OpenaiCompatible);
        assert_eq!(engine.start(&cfg, &[]), Ok(()));
        engine.send_turn(&Turn::new("hello")).expect("send");
        let events: Vec<EngineEvent> = engine.events().try_iter().collect();
        assert_eq!(
            events,
            vec![EngineEvent::TextDelta("hi".into()), EngineEvent::Finished]
        );
        engine.cancel();
        assert!(engine.events().try_recv().is_err());
    }

    #[test]
    fn the_runbook_script_picks_each_task_by_its_words() {
        let mut engine = Scripted::runbook();
        let names = |engine: &Scripted| -> Vec<String> {
            engine
                .events()
                .try_iter()
                .filter_map(|event| match event {
                    EngineEvent::ToolCall(call) => Some(call.name),
                    _ => None,
                })
                .collect()
        };
        engine.send_turn(&Turn::new("Write hello.")).expect("send");
        assert_eq!(names(&engine), vec!["ui.type"]);
        engine
            .send_turn(&Turn::new("point at the New Note button"))
            .expect("send");
        assert_eq!(names(&engine), vec!["screen.read", "cursor.point"]);
        engine
            .send_turn(&Turn::new("open Notes and write hello"))
            .expect("send");
        assert_eq!(
            names(&engine),
            vec!["app.open", "screen.read", "ui.set_value"]
        );
        engine
            .send_turn(&Turn::new("something else"))
            .expect("send");
        assert!(names(&engine).is_empty());
    }

    #[test]
    fn build_accepts_the_live_routes() {
        let realtime = build(&config(BrainKind::OpenaiRealtime), &[]).expect("realtime");
        assert!(realtime.takes_audio());
        assert!(!realtime.takes_video());
        let live = build(&config(BrainKind::GeminiLive), &[]).expect("gemini live");
        assert!(live.takes_audio());
        assert!(live.takes_video());
        assert!(is_live(BrainKind::OpenaiRealtime));
        assert!(is_live(BrainKind::GeminiLive));
        assert!(!is_live(BrainKind::OpenaiCompatible));
        assert!(!is_live(BrainKind::Anthropic));
    }

    #[test]
    fn build_wires_every_route_and_validates_cloud_configs() {
        let gemini = build(&config(BrainKind::Gemini), &[]).expect("gemini engine");
        assert!(!gemini.takes_audio());
        let missing_key = config(BrainKind::Gemini);
        let mut engine = build(&missing_key, &[]).expect("gemini");
        assert!(matches!(
            engine.start(&missing_key, &[]),
            Err(EngineError {
                code: ErrorCode::BrainFailed,
                ..
            })
        ));
        for kind in [
            BrainKind::Bedrock,
            BrainKind::Vertex,
            BrainKind::AzureOpenai,
        ] {
            let cfg = config(kind);
            let mut engine = build(&cfg, &[]).expect("cloud route");
            assert!(!engine.takes_audio());
            assert!(engine.start(&cfg, &[]).is_err());
        }
        assert!(keeps_warm(BrainKind::Codex));
        assert!(!keeps_warm(BrainKind::Gemini));
        assert!(build(&config(BrainKind::Codex), &[]).is_ok());
    }

    #[test]
    fn build_accepts_both_text_routes_and_start_checks_the_config() {
        let openai = BrainConfig {
            kind: BrainKind::OpenaiCompatible,
            base_url: Some("http://localhost:11434/v1".into()),
            model: "local".into(),
            api_key: None,
            ..BrainConfig::default()
        };
        let mut engine = build(&openai, &[]).expect("openai engine");
        assert_eq!(engine.start(&openai, &[]), Ok(()));
        let anthropic_without_key = config(BrainKind::Anthropic);
        let mut engine = build(&anthropic_without_key, &[]).expect("anthropic engine");
        assert!(matches!(
            engine.start(&anthropic_without_key, &[]),
            Err(EngineError {
                code: ErrorCode::BrainFailed,
                ..
            })
        ));
    }
}
