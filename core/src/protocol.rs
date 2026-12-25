//! Messages between a platform shell and the core. See docs/protocol.md.
//!
//! Every message is one JSON object with a `type` field. The shell sends
//! [`Inbound`] messages and receives [`Outbound`] events through the callback it
//! registered with `flash_core_new`. Unknown fields are ignored.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fmt;

/// Bumped on any incompatible change to the messages below.
pub const PROTOCOL_VERSION: u32 = 1;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum Inbound {
    #[serde(rename = "hello")]
    Hello {
        protocol: u32,
        shell: String,
        #[serde(default)]
        tools: Vec<String>,
    },
    #[serde(rename = "config")]
    Config {
        #[serde(default)]
        brain: Option<BrainConfig>,
        #[serde(default)]
        settings: Settings,
    },
    #[serde(rename = "session.start")]
    SessionStart,
    #[serde(rename = "session.stop")]
    SessionStop { reason: StopReason },
    #[serde(rename = "user.partial")]
    UserPartial { text: String },
    #[serde(rename = "user.final")]
    UserFinal { text: String },
    #[serde(rename = "user.interrupt")]
    UserInterrupt,
    #[serde(rename = "user.audio")]
    UserAudio {
        /// Base64-encoded 16-bit little-endian PCM samples.
        pcm16: String,
        rate: u32,
    },
    #[serde(rename = "tool.result")]
    ToolResult {
        id: String,
        ok: bool,
        #[serde(default)]
        output: Value,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    #[serde(rename = "confirm.result")]
    ConfirmResult { id: String, allow: bool },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum Outbound {
    #[serde(rename = "hello")]
    Hello { protocol: u32, core: String },
    #[serde(rename = "state")]
    State { state: SessionState },
    #[serde(rename = "step")]
    Step {
        id: String,
        label: String,
        status: StepStatus,
    },
    #[serde(rename = "tool.call")]
    ToolCall {
        id: String,
        name: String,
        args: Value,
    },
    #[serde(rename = "say")]
    Say { text: String, done: bool },
    #[serde(rename = "audio")]
    Audio {
        /// Base64-encoded 16-bit little-endian PCM samples.
        pcm16: String,
        rate: u32,
    },
    #[serde(rename = "confirm")]
    Confirm {
        id: String,
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        target: Option<Target>,
    },
    #[serde(rename = "error")]
    Error { code: ErrorCode, message: String },
}

/// A tool call the core asks the shell to run.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ToolCall {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub args: Value,
}

impl From<ToolCall> for Outbound {
    fn from(call: ToolCall) -> Self {
        Outbound::ToolCall {
            id: call.id,
            name: call.name,
            args: call.args,
        }
    }
}

/// Where a confirmation appears: an element reference or a global point.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum Target {
    /// An element reference from `screen.read`, such as `"#12"`.
    Element(String),
    Point {
        x: f64,
        y: f64,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StopReason {
    Escape,
    Timeout,
    Menu,
    Quit,
}

/// Which model the core talks to. The shell reads the key from the platform's
/// secret store and passes it in memory only.
#[derive(Clone, PartialEq, Deserialize)]
pub struct BrainConfig {
    pub kind: BrainKind,
    #[serde(default)]
    pub base_url: Option<String>,
    pub model: String,
    #[serde(default)]
    pub api_key: Option<String>,
}

/// Serializes back to the shell (a settings screen may round-trip it) but
/// `Debug` never shows the key.
impl fmt::Debug for BrainConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("BrainConfig")
            .field("kind", &self.kind)
            .field("base_url", &self.base_url)
            .field("model", &self.model)
            .field("api_key", &self.api_key.as_ref().map(|_| "<redacted>"))
            .finish()
    }
}

impl Serialize for BrainConfig {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeStruct;
        let mut state = serializer.serialize_struct("BrainConfig", 4)?;
        state.serialize_field("kind", &self.kind)?;
        state.serialize_field("base_url", &self.base_url)?;
        state.serialize_field("model", &self.model)?;
        state.serialize_field("api_key", &self.api_key)?;
        state.end()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BrainKind {
    OpenaiCompatible,
    Anthropic,
    Gemini,
    Codex,
    OpenaiRealtime,
    GeminiLive,
}

impl BrainKind {
    pub fn as_str(self) -> &'static str {
        match self {
            BrainKind::OpenaiCompatible => "openai_compatible",
            BrainKind::Anthropic => "anthropic",
            BrainKind::Gemini => "gemini",
            BrainKind::Codex => "codex",
            BrainKind::OpenaiRealtime => "openai_realtime",
            BrainKind::GeminiLive => "gemini_live",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionState {
    Idle,
    Listening,
    Thinking,
    Acting,
    Speaking,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StepStatus {
    Running,
    Done,
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    BadMessage,
    ProtocolMismatch,
    NoBrain,
    NotInSession,
    UnknownTool,
    BrainFailed,
    BrainTimeout,
    PermissionMissing,
    BlockedByOs,
}

impl ErrorCode {
    pub fn as_str(self) -> &'static str {
        match self {
            ErrorCode::BadMessage => "bad_message",
            ErrorCode::ProtocolMismatch => "protocol_mismatch",
            ErrorCode::NoBrain => "no_brain",
            ErrorCode::NotInSession => "not_in_session",
            ErrorCode::UnknownTool => "unknown_tool",
            ErrorCode::BrainFailed => "brain_failed",
            ErrorCode::BrainTimeout => "brain_timeout",
            ErrorCode::PermissionMissing => "permission_missing",
            ErrorCode::BlockedByOs => "blocked_by_os",
        }
    }
}

/// The shell's behaviour settings, sent in `config`. Only the fields the core
/// needs live here; unknown settings are ignored.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    pub control_mode: ControlMode,
    /// Apps Flash must never touch, as names or bundle identifiers.
    pub blocked_apps: Vec<String>,
    /// Seconds without speech before a session ends; zero turns it off.
    pub session_timeout: u32,
    pub answer_with: AnswerWith,
    pub speak_answers: bool,
    pub interrupting: bool,
    pub history_enabled: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            control_mode: ControlMode::Background,
            blocked_apps: Vec::new(),
            session_timeout: 300,
            answer_with: AnswerWith::Both,
            speak_answers: true,
            interrupting: true,
            history_enabled: true,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ControlMode {
    Background,
    Takeover,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AnswerWith {
    Voice,
    Screen,
    Both,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn round_trip_inbound(message: Inbound) {
        let json = serde_json::to_string(&message).expect("serialize inbound");
        let back: Inbound = serde_json::from_str(&json).expect("deserialize inbound");
        assert_eq!(message, back);
    }

    fn round_trip_outbound(event: Outbound) {
        let json = serde_json::to_string(&event).expect("serialize outbound");
        let back: Outbound = serde_json::from_str(&json).expect("deserialize outbound");
        assert_eq!(event, back);
    }

    fn brain() -> BrainConfig {
        BrainConfig {
            kind: BrainKind::OpenaiCompatible,
            base_url: Some("https://example.test/v1".into()),
            model: "model".into(),
            api_key: Some("sk-test".into()),
        }
    }

    #[test]
    fn every_inbound_message_round_trips() {
        round_trip_inbound(Inbound::Hello {
            protocol: PROTOCOL_VERSION,
            shell: "macos".into(),
            tools: vec!["app.open".into(), "screen.read".into()],
        });
        round_trip_inbound(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
        });
        round_trip_inbound(Inbound::Config {
            brain: None,
            settings: Settings::default(),
        });
        round_trip_inbound(Inbound::SessionStart);
        for reason in [
            StopReason::Escape,
            StopReason::Timeout,
            StopReason::Menu,
            StopReason::Quit,
        ] {
            round_trip_inbound(Inbound::SessionStop { reason });
        }
        round_trip_inbound(Inbound::UserPartial {
            text: "open no".into(),
        });
        round_trip_inbound(Inbound::UserFinal {
            text: "open Notes".into(),
        });
        round_trip_inbound(Inbound::UserInterrupt);
        round_trip_inbound(Inbound::UserAudio {
            pcm16: "AAAA".into(),
            rate: 24_000,
        });
        round_trip_inbound(Inbound::ToolResult {
            id: "i1".into(),
            ok: true,
            output: json!({"width": 100}),
            error: None,
        });
        round_trip_inbound(Inbound::ToolResult {
            id: "i2".into(),
            ok: false,
            output: Value::Null,
            error: Some("permission_missing".into()),
        });
        round_trip_inbound(Inbound::ConfirmResult {
            id: "c1".into(),
            allow: true,
        });
    }

    #[test]
    fn every_outbound_event_round_trips() {
        round_trip_outbound(Outbound::Hello {
            protocol: PROTOCOL_VERSION,
            core: "0.0.0".into(),
        });
        for state in [
            SessionState::Idle,
            SessionState::Listening,
            SessionState::Thinking,
            SessionState::Acting,
            SessionState::Speaking,
        ] {
            round_trip_outbound(Outbound::State { state });
        }
        for status in [StepStatus::Running, StepStatus::Done, StepStatus::Failed] {
            round_trip_outbound(Outbound::Step {
                id: "s1".into(),
                label: "Open Notes".into(),
                status,
            });
        }
        round_trip_outbound(Outbound::ToolCall {
            id: "i1".into(),
            name: "app.open".into(),
            args: json!({"name": "Notes"}),
        });
        round_trip_outbound(Outbound::Say {
            text: "Done.".into(),
            done: true,
        });
        round_trip_outbound(Outbound::Audio {
            pcm16: "AAAA".into(),
            rate: 24_000,
        });
        round_trip_outbound(Outbound::Confirm {
            id: "c1".into(),
            text: "Send this message?".into(),
            target: None,
        });
        round_trip_outbound(Outbound::Confirm {
            id: "c2".into(),
            text: "Send this message?".into(),
            target: Some(Target::Element("#4".into())),
        });
        round_trip_outbound(Outbound::Confirm {
            id: "c3".into(),
            text: "Send this message?".into(),
            target: Some(Target::Point { x: 10.5, y: 20.0 }),
        });
        for code in [
            ErrorCode::BadMessage,
            ErrorCode::ProtocolMismatch,
            ErrorCode::NoBrain,
            ErrorCode::NotInSession,
            ErrorCode::UnknownTool,
            ErrorCode::BrainFailed,
            ErrorCode::BrainTimeout,
            ErrorCode::PermissionMissing,
            ErrorCode::BlockedByOs,
        ] {
            round_trip_outbound(Outbound::Error {
                code,
                message: "why".into(),
            });
        }
    }

    #[test]
    fn messages_use_the_wire_names_from_the_protocol() {
        let hello = serde_json::to_value(Inbound::Hello {
            protocol: 1,
            shell: "macos".into(),
            tools: vec![],
        })
        .expect("json");
        assert_eq!(
            hello,
            json!({"type": "hello", "protocol": 1, "shell": "macos", "tools": []})
        );

        let stop = serde_json::to_value(Inbound::SessionStop {
            reason: StopReason::Escape,
        })
        .expect("json");
        assert_eq!(stop, json!({"type": "session.stop", "reason": "escape"}));

        let audio = serde_json::to_value(Outbound::Audio {
            pcm16: "AAAA".into(),
            rate: 24_000,
        })
        .expect("json");
        assert_eq!(
            audio,
            json!({"type": "audio", "pcm16": "AAAA", "rate": 24000})
        );

        let code = serde_json::to_value(Outbound::Error {
            code: ErrorCode::BlockedByOs,
            message: "secure input".into(),
        })
        .expect("json");
        assert_eq!(
            code,
            json!({"type": "error", "code": "blocked_by_os", "message": "secure input"})
        );
    }

    #[test]
    fn unknown_fields_and_missing_optional_fields_are_fine() {
        let message: Inbound = serde_json::from_str(
            r#"{"type":"config","brain":{"kind":"anthropic","model":"m","extra":1},"settings":{"cursor_size":"l","future":true},"future":true}"#,
        )
        .expect("parse");
        match message {
            Inbound::Config { brain, settings } => {
                let brain = brain.expect("brain");
                assert_eq!(brain.kind, BrainKind::Anthropic);
                assert_eq!(brain.api_key, None);
                assert_eq!(settings, Settings::default());
            }
            other => panic!("unexpected {other:?}"),
        }
        let event: Outbound =
            serde_json::from_str(r#"{"type":"confirm","id":"c1","text":"ok","future":1}"#)
                .expect("parse");
        assert_eq!(
            event,
            Outbound::Confirm {
                id: "c1".into(),
                text: "ok".into(),
                target: None
            }
        );
    }

    #[test]
    fn brain_config_debug_hides_the_key() {
        let printed = format!("{:?}", brain());
        assert!(!printed.contains("sk-test"));
        assert!(printed.contains("<redacted>"));
    }

    #[test]
    fn brain_config_round_trips_nested_in_a_message() {
        round_trip_inbound(Inbound::Config {
            brain: Some(brain()),
            settings: Settings {
                control_mode: ControlMode::Takeover,
                blocked_apps: vec!["Mail".into()],
                session_timeout: 0,
                answer_with: AnswerWith::Screen,
                speak_answers: false,
                interrupting: false,
                history_enabled: false,
            },
        });
    }
}
