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
        /// Cloud speech providers. Keys stay in core memory only.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        speech: Option<Box<SpeechConfig>>,
    },
    #[serde(rename = "brain.models")]
    BrainModels { id: String, brain: BrainConfig },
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
    #[serde(rename = "user.frame")]
    UserFrame {
        /// Base64-encoded JPEG of the screen.
        jpeg: String,
        width: u32,
        height: u32,
    },
    #[serde(rename = "speech.transcribe")]
    SpeechTranscribe {
        id: String,
        /// Base64-encoded 16-bit little-endian mono PCM samples.
        pcm16: String,
        rate: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        language: Option<String>,
    },
    #[serde(rename = "speech.synthesize")]
    SpeechSynthesize {
        id: String,
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        voice: Option<String>,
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
    #[serde(rename = "brain.models.result")]
    BrainModelsResult {
        id: String,
        ok: bool,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        models: Vec<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<ProviderError>,
    },
    #[serde(rename = "speech.transcript")]
    SpeechTranscript {
        id: String,
        ok: bool,
        #[serde(default, skip_serializing_if = "String::is_empty")]
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<ProviderError>,
    },
    #[serde(rename = "speech.audio")]
    SpeechAudio {
        id: String,
        ok: bool,
        /// Base64-encoded 16-bit little-endian mono PCM samples.
        #[serde(default, skip_serializing_if = "String::is_empty")]
        pcm16: String,
        #[serde(default, skip_serializing_if = "is_zero")]
        rate: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<ProviderError>,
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

fn is_zero(value: &u32) -> bool {
    *value == 0
}

fn redacted(value: &Option<String>) -> Option<&'static str> {
    value.as_ref().map(|_| "<redacted>")
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StopReason {
    Escape,
    Timeout,
    Menu,
    Quit,
    /// Takeover stopped by real user input (a key press or mouse move).
    User,
}

/// Extra fields for the cloud routes (Bedrock, Vertex, Azure OpenAI). Kept in
/// a box on [`BrainConfig`] so the common config stays small on the channel;
/// serialized flat inside `brain`.
#[derive(Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct CloudConfig {
    /// Bedrock region, or Vertex location.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub region: Option<String>,
    /// Vertex project id.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project: Option<String>,
    /// Azure OpenAI resource endpoint.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub endpoint: Option<String>,
    /// Azure OpenAI API version.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_version: Option<String>,
    /// Bedrock access key id.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub access_key_id: Option<String>,
    /// Bedrock secret access key.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secret_access_key: Option<String>,
    /// Bedrock temporary session token.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_token: Option<String>,
    /// Vertex OAuth access token.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub access_token: Option<String>,
}

/// `Debug` never shows a secret.
impl fmt::Debug for CloudConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CloudConfig")
            .field("region", &self.region)
            .field("project", &self.project)
            .field("endpoint", &self.endpoint)
            .field("api_version", &self.api_version)
            .field("access_key_id", &redacted(&self.access_key_id))
            .field("secret_access_key", &redacted(&self.secret_access_key))
            .field("session_token", &redacted(&self.session_token))
            .field("access_token", &redacted(&self.access_token))
            .finish()
    }
}

/// Which model the core talks to. The shell reads the key from the platform's
/// secret store and passes it in memory only. Cloud routes carry their other
/// credentials in `cloud`; every secret is redacted in `Debug`.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
pub struct BrainConfig {
    pub kind: BrainKind,
    #[serde(default)]
    pub base_url: Option<String>,
    /// Empty while Settings tests a connection before a model is picked.
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub api_key: Option<String>,
    #[serde(flatten)]
    pub cloud: Box<CloudConfig>,
}

impl Default for BrainConfig {
    fn default() -> Self {
        BrainConfig {
            kind: BrainKind::OpenaiCompatible,
            base_url: None,
            model: String::new(),
            api_key: None,
            cloud: Box::default(),
        }
    }
}

/// Serializes back to the shell (a settings screen may round-trip it) but
/// `Debug` never shows a secret.
impl fmt::Debug for BrainConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("BrainConfig")
            .field("kind", &self.kind)
            .field("base_url", &self.base_url)
            .field("model", &self.model)
            .field("api_key", &redacted(&self.api_key))
            .field("cloud", &self.cloud)
            .finish()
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
    Bedrock,
    Vertex,
    AzureOpenai,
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
            BrainKind::Bedrock => "bedrock",
            BrainKind::Vertex => "vertex",
            BrainKind::AzureOpenai => "azure_openai",
        }
    }
}

/// A safe code for a failed provider request: model lists, cloud speech or a
/// connection test. It never carries provider text, a URL or a key.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderErrorCode {
    MissingKey,
    InvalidKey,
    InvalidUrl,
    InsecureUrl,
    NoProvider,
    Unsupported,
    BadRequest,
    TooLarge,
    Unauthorized,
    ProviderError,
    Unreachable,
    Timeout,
    BadResponse,
    Failed,
}

/// Why a provider request failed. `status` is the HTTP status when the
/// provider answered with an error.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderError {
    pub code: ProviderErrorCode,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<u16>,
}

impl ProviderError {
    pub fn new(code: ProviderErrorCode) -> Self {
        ProviderError { code, status: None }
    }

    pub fn status(code: ProviderErrorCode, status: u16) -> Self {
        ProviderError {
            code,
            status: Some(status),
        }
    }
}

/// The cloud provider for one speech direction. `api_key` lives in core
/// memory only and is redacted in `Debug`.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
pub struct SpeechProvider {
    pub kind: SpeechKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_key: Option<String>,
}

impl fmt::Debug for SpeechProvider {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SpeechProvider")
            .field("kind", &self.kind)
            .field("base_url", &self.base_url)
            .field("model", &self.model)
            .field("voice", &self.voice)
            .field("api_key", &redacted(&self.api_key))
            .finish()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpeechKind {
    OpenaiCompatible,
}

/// The configured cloud speech providers, sent in `config.speech`. Apple's
/// speech stays in the app; only cloud providers travel to the core.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct SpeechConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transcribe: Option<SpeechProvider>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub synthesize: Option<SpeechProvider>,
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

/// Limits for the low-rate screen feed `user.frame` carries to Gemini Live.
/// Frames arrive at most once a second, no side is longer than
/// [`MAX_FRAME_SIDE`] pixels, and the JPEG is no larger than [`MAX_FRAME_BYTES`].
pub const MAX_FRAME_SIDE: u32 = 1024;
pub const MAX_FRAME_BYTES: usize = 512 * 1024;
pub const FRAME_MIN_INTERVAL_MS: u32 = 1000;

/// Limits for `speech.transcribe`: mono 16-bit PCM between 8 and 48 kHz, at
/// most 60 seconds and [`SPEECH_MAX_AUDIO_BYTES`] decoded bytes. Larger input
/// and longer text for `speech.synthesize` return `too_large`.
pub const SPEECH_MIN_RATE: u32 = 8_000;
pub const SPEECH_MAX_RATE: u32 = 48_000;
pub const SPEECH_MAX_AUDIO_SECONDS: u32 = 60;
pub const SPEECH_MAX_AUDIO_BYTES: usize = 8 * 1024 * 1024;
pub const SPEECH_MAX_TEXT_CHARS: usize = 4096;
pub const SPEECH_MAX_OUTPUT_BYTES: usize = 8 * 1024 * 1024;

/// Decoded size of a base64 string, good enough for size limits. Returns zero
/// for characters outside the base64 alphabet.
pub fn base64_decoded_len(encoded: &str) -> usize {
    let trimmed = encoded.trim();
    if trimmed.is_empty() || !trimmed.bytes().all(is_base64_byte) {
        return 0;
    }
    let data = trimmed.trim_end_matches('=');
    data.len() * 3 / 4
}

fn is_base64_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'+' | b'/' | b'=')
}

/// The first header line of `screen.read`: `app "<localized name>" <bundle id>`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenApp {
    pub name: String,
    pub bundle_id: String,
}

impl ScreenApp {
    /// Reads the header line. Returns `None` when it is missing or malformed.
    pub fn parse(line: &str) -> Option<ScreenApp> {
        let rest = line.trim().strip_prefix("app \"")?;
        let close = rest.rfind('"')?;
        let name = rest[..close].trim();
        let bundle_id = rest[close + 1..].trim();
        if name.is_empty()
            || bundle_id.is_empty()
            || bundle_id.chars().any(char::is_whitespace)
            || name.contains('\n')
        {
            return None;
        }
        Some(ScreenApp {
            name: name.to_owned(),
            bundle_id: bundle_id.to_owned(),
        })
    }

    /// True when the header names the entry, by localized name or bundle id.
    pub fn matches(&self, entry: &str) -> bool {
        self.name.eq_ignore_ascii_case(entry) || self.bundle_id.eq_ignore_ascii_case(entry)
    }

    pub fn header(&self) -> String {
        format!("app \"{}\" {}", self.name, self.bundle_id)
    }
}

/// The header of a `screen.read` result, or `None` when it has none.
pub fn screen_app(screen: &str) -> Option<ScreenApp> {
    ScreenApp::parse(screen.lines().next()?)
}

/// An element's top-left global frame, written `@x,y,w,h` at the end of its
/// `screen.read` line.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ScreenFrame {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl ScreenFrame {
    pub fn parse_token(token: &str) -> Option<ScreenFrame> {
        let rest = token.strip_prefix('@')?;
        let mut parts = rest.split(',');
        let x: f64 = parts.next()?.parse().ok()?;
        let y: f64 = parts.next()?.parse().ok()?;
        let width: f64 = parts.next()?.parse().ok()?;
        let height: f64 = parts.next()?.parse().ok()?;
        if parts.next().is_some() {
            return None;
        }
        if ![x, y, width, height].iter().all(|value| value.is_finite())
            || width < 0.0
            || height < 0.0
        {
            return None;
        }
        Some(ScreenFrame {
            x,
            y,
            width,
            height,
        })
    }

    pub fn token(&self) -> String {
        format!("@{},{},{},{}", self.x, self.y, self.width, self.height)
    }

    pub fn contains(&self, x: f64, y: f64) -> bool {
        x >= self.x && x < self.x + self.width && y >= self.y && y < self.y + self.height
    }

    pub fn area(&self) -> f64 {
        self.width * self.height
    }
}

/// The frame on a `screen.read` element line, if it carries one.
pub fn screen_frame(line: &str) -> Option<ScreenFrame> {
    line.split_whitespace()
        .rev()
        .find_map(ScreenFrame::parse_token)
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
            cloud: Box::default(),
        }
    }

    fn cloud_brain() -> BrainConfig {
        BrainConfig {
            kind: BrainKind::Bedrock,
            base_url: None,
            model: "model".into(),
            api_key: None,
            cloud: Box::new(CloudConfig {
                region: Some("us-east-1".into()),
                project: Some("project-1".into()),
                endpoint: Some("https://resource.openai.azure.com".into()),
                api_version: Some("2024-10-21".into()),
                access_key_id: Some("AKIA-TEST".into()),
                secret_access_key: Some("secret-access-key".into()),
                session_token: Some("session-token".into()),
                access_token: Some("access-token".into()),
            }),
        }
    }

    fn speech() -> SpeechConfig {
        SpeechConfig {
            transcribe: Some(SpeechProvider {
                kind: SpeechKind::OpenaiCompatible,
                base_url: Some("https://api.openai.com/v1".into()),
                model: Some("whisper-1".into()),
                voice: None,
                api_key: Some("sk-speech".into()),
            }),
            synthesize: Some(SpeechProvider {
                kind: SpeechKind::OpenaiCompatible,
                base_url: None,
                model: Some("tts-1".into()),
                voice: Some("alloy".into()),
                api_key: Some("sk-speech".into()),
            }),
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
            speech: None,
        });
        round_trip_inbound(Inbound::Config {
            brain: Some(cloud_brain()),
            settings: Settings::default(),
            speech: Some(Box::new(speech())),
        });
        round_trip_inbound(Inbound::Config {
            brain: None,
            settings: Settings::default(),
            speech: None,
        });
        round_trip_inbound(Inbound::BrainModels {
            id: "m1".into(),
            brain: brain(),
        });
        round_trip_inbound(Inbound::BrainModels {
            id: "m2".into(),
            brain: cloud_brain(),
        });
        round_trip_inbound(Inbound::SessionStart);
        for reason in [
            StopReason::Escape,
            StopReason::Timeout,
            StopReason::Menu,
            StopReason::Quit,
            StopReason::User,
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
        round_trip_inbound(Inbound::UserFrame {
            jpeg: "/9j/".into(),
            width: 1024,
            height: 640,
        });
        round_trip_inbound(Inbound::SpeechTranscribe {
            id: "s1".into(),
            pcm16: "AAAA".into(),
            rate: 16_000,
            language: Some("en".into()),
        });
        round_trip_inbound(Inbound::SpeechTranscribe {
            id: "s2".into(),
            pcm16: "AAAA".into(),
            rate: 16_000,
            language: None,
        });
        round_trip_inbound(Inbound::SpeechSynthesize {
            id: "s3".into(),
            text: "Done.".into(),
            voice: Some("alloy".into()),
        });
        round_trip_inbound(Inbound::SpeechSynthesize {
            id: "s4".into(),
            text: "Done.".into(),
            voice: None,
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
        round_trip_outbound(Outbound::BrainModelsResult {
            id: "m1".into(),
            ok: true,
            models: vec!["fast-model".into(), "smart-model".into()],
            error: None,
        });
        round_trip_outbound(Outbound::BrainModelsResult {
            id: "m1".into(),
            ok: false,
            models: Vec::new(),
            error: Some(ProviderError::status(ProviderErrorCode::Unauthorized, 401)),
        });
        round_trip_outbound(Outbound::SpeechTranscript {
            id: "s1".into(),
            ok: true,
            text: "Open Notes.".into(),
            error: None,
        });
        round_trip_outbound(Outbound::SpeechTranscript {
            id: "s1".into(),
            ok: false,
            text: String::new(),
            error: Some(ProviderError::new(ProviderErrorCode::NoProvider)),
        });
        round_trip_outbound(Outbound::SpeechAudio {
            id: "s3".into(),
            ok: true,
            pcm16: "AAAA".into(),
            rate: 24_000,
            error: None,
        });
        round_trip_outbound(Outbound::SpeechAudio {
            id: "s3".into(),
            ok: false,
            pcm16: String::new(),
            rate: 0,
            error: Some(ProviderError::new(ProviderErrorCode::TooLarge)),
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

        let user_stop = serde_json::to_value(Inbound::SessionStop {
            reason: StopReason::User,
        })
        .expect("json");
        assert_eq!(user_stop, json!({"type": "session.stop", "reason": "user"}));

        let models = serde_json::to_value(Inbound::BrainModels {
            id: "m1".into(),
            brain: brain(),
        })
        .expect("json");
        assert_eq!(
            models,
            json!({
                "type": "brain.models",
                "id": "m1",
                "brain": {
                    "kind": "openai_compatible",
                    "model": "model",
                    "base_url": "https://example.test/v1",
                    "api_key": "sk-test"
                }
            })
        );

        let frame = serde_json::to_value(Inbound::UserFrame {
            jpeg: "/9j/".into(),
            width: 1024,
            height: 640,
        })
        .expect("json");
        assert_eq!(
            frame,
            json!({"type": "user.frame", "jpeg": "/9j/", "width": 1024, "height": 640})
        );

        let transcribe = serde_json::to_value(Inbound::SpeechTranscribe {
            id: "s1".into(),
            pcm16: "AAAA".into(),
            rate: 16_000,
            language: Some("en".into()),
        })
        .expect("json");
        assert_eq!(
            transcribe,
            json!({
                "type": "speech.transcribe",
                "id": "s1",
                "pcm16": "AAAA",
                "rate": 16000,
                "language": "en"
            })
        );

        let synthesize = serde_json::to_value(Inbound::SpeechSynthesize {
            id: "s2".into(),
            text: "Done.".into(),
            voice: None,
        })
        .expect("json");
        assert_eq!(
            synthesize,
            json!({"type": "speech.synthesize", "id": "s2", "text": "Done."})
        );

        let result = serde_json::to_value(Outbound::BrainModelsResult {
            id: "m1".into(),
            ok: false,
            models: Vec::new(),
            error: Some(ProviderError::status(ProviderErrorCode::Unauthorized, 401)),
        })
        .expect("json");
        assert_eq!(
            result,
            json!({
                "type": "brain.models.result",
                "id": "m1",
                "ok": false,
                "error": {"code": "unauthorized", "status": 401}
            })
        );

        let transcript = serde_json::to_value(Outbound::SpeechTranscript {
            id: "s1".into(),
            ok: true,
            text: "Open Notes.".into(),
            error: None,
        })
        .expect("json");
        assert_eq!(
            transcript,
            json!({"type": "speech.transcript", "id": "s1", "ok": true, "text": "Open Notes."})
        );

        let speech_audio = serde_json::to_value(Outbound::SpeechAudio {
            id: "s2".into(),
            ok: true,
            pcm16: "AAAA".into(),
            rate: 24_000,
            error: None,
        })
        .expect("json");
        assert_eq!(
            speech_audio,
            json!({
                "type": "speech.audio",
                "id": "s2",
                "ok": true,
                "pcm16": "AAAA",
                "rate": 24000
            })
        );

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
            Inbound::Config {
                brain,
                settings,
                speech,
            } => {
                let brain = brain.expect("brain");
                assert_eq!(brain.kind, BrainKind::Anthropic);
                assert_eq!(brain.api_key, None);
                assert_eq!(brain.cloud.region, None);
                assert_eq!(settings, Settings::default());
                assert_eq!(speech, None);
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
    fn cloud_route_config_round_trips_and_hides_every_secret() {
        let config = cloud_brain();
        let json = serde_json::to_value(&config).expect("json");
        assert_eq!(json["kind"], "bedrock");
        assert_eq!(json["region"], "us-east-1");
        assert_eq!(json["project"], "project-1");
        assert_eq!(json["access_key_id"], "AKIA-TEST");
        let back: BrainConfig = serde_json::from_value(json).expect("parse");
        assert_eq!(back, config);

        let printed = format!("{config:?}");
        for secret in [
            "AKIA-TEST",
            "secret-access-key",
            "session-token",
            "access-token",
        ] {
            assert!(!printed.contains(secret), "{printed}");
        }
        assert!(printed.contains("us-east-1"));
        assert!(printed.contains("<redacted>"));
    }

    #[test]
    fn cloud_brain_kinds_use_the_documented_names() {
        for (kind, name) in [
            (BrainKind::Gemini, "gemini"),
            (BrainKind::Bedrock, "bedrock"),
            (BrainKind::Vertex, "vertex"),
            (BrainKind::AzureOpenai, "azure_openai"),
        ] {
            let json = serde_json::to_value(kind).expect("json");
            assert_eq!(json, json!(name));
            assert_eq!(kind.as_str(), name);
            let back: BrainKind = serde_json::from_value(json).expect("parse");
            assert_eq!(back, kind);
        }
    }

    #[test]
    fn speech_config_debug_hides_keys() {
        let printed = format!("{:?}", speech());
        assert!(!printed.contains("sk-speech"));
        assert!(printed.contains("<redacted>"));
        let json = serde_json::to_value(speech()).expect("json");
        let back: SpeechConfig = serde_json::from_value(json).expect("parse");
        assert_eq!(back, speech());
    }

    #[test]
    fn provider_errors_use_safe_codes_and_optional_status() {
        let json =
            serde_json::to_value(ProviderError::status(ProviderErrorCode::ProviderError, 500))
                .expect("json");
        assert_eq!(json, json!({"code": "provider_error", "status": 500}));
        let json =
            serde_json::to_value(ProviderError::new(ProviderErrorCode::MissingKey)).expect("json");
        assert_eq!(json, json!({"code": "missing_key"}));
        for code in [
            ProviderErrorCode::MissingKey,
            ProviderErrorCode::InvalidKey,
            ProviderErrorCode::InvalidUrl,
            ProviderErrorCode::InsecureUrl,
            ProviderErrorCode::NoProvider,
            ProviderErrorCode::Unsupported,
            ProviderErrorCode::BadRequest,
            ProviderErrorCode::TooLarge,
            ProviderErrorCode::Unauthorized,
            ProviderErrorCode::ProviderError,
            ProviderErrorCode::Unreachable,
            ProviderErrorCode::Timeout,
            ProviderErrorCode::BadResponse,
            ProviderErrorCode::Failed,
        ] {
            let json = serde_json::to_value(code).expect("json");
            let back: ProviderErrorCode = serde_json::from_value(json).expect("parse");
            assert_eq!(back, code);
        }
    }

    #[test]
    fn screen_app_header_parses_and_rejects_a_missing_or_broken_header() {
        let app = ScreenApp::parse(r#"app "Notes" com.apple.Notes"#).expect("header");
        assert_eq!(app.name, "Notes");
        assert_eq!(app.bundle_id, "com.apple.Notes");
        assert!(app.matches("notes"));
        assert!(app.matches("COM.APPLE.NOTES"));
        assert!(!app.matches("Mail"));
        assert_eq!(app.header(), r#"app "Notes" com.apple.Notes"#);

        let quoted = ScreenApp::parse(r#"app "Bob's "Best" App" com.example.app"#).expect("quoted");
        assert_eq!(quoted.name, r#"Bob's "Best" App"#);
        assert_eq!(quoted.bundle_id, "com.example.app");

        for bad in [
            "",
            "#1 window Notes",
            "app Notes com.apple.Notes",
            r#"app "" com.apple.Notes"#,
            r#"app "Notes""#,
            r#"app "Notes" com.apple.notes extra"#,
        ] {
            assert!(ScreenApp::parse(bad).is_none(), "{bad:?}");
        }
        assert_eq!(
            screen_app("app \"Notes\" com.apple.Notes\n#1 window Notes"),
            Some(ScreenApp {
                name: "Notes".into(),
                bundle_id: "com.apple.Notes".into()
            })
        );
        assert_eq!(screen_app("#1 window Notes"), None);
    }

    #[test]
    fn screen_frames_parse_only_at_the_end_of_an_element_line() {
        let line = r##"#5 button "Send" @1200,700,80,32"##;
        let frame = screen_frame(line).expect("frame");
        assert_eq!(
            frame,
            ScreenFrame {
                x: 1200.0,
                y: 700.0,
                width: 80.0,
                height: 32.0
            }
        );
        assert!(frame.contains(1200.0, 700.0));
        assert!(frame.contains(1239.5, 731.9));
        assert!(!frame.contains(1280.0, 700.0));
        assert!(!frame.contains(1200.0, 732.0));
        assert_eq!(frame.area(), 2560.0);
        assert_eq!(frame.token(), "@1200,700,80,32");

        let decimal = screen_frame("#2 field \"To\" @-10.5,20.25,300,22.5").expect("decimal");
        assert_eq!(decimal.x, -10.5);
        assert_eq!(decimal.width, 300.0);
        assert_eq!(screen_frame("#2 button \"Read @ my mail\""), None);
        assert_eq!(screen_frame("#2 button @1,2,3"), None);
        assert_eq!(screen_frame("#2 button @1,2,-3,4"), None);
        assert_eq!(screen_frame("#2 button @1,2,3,4,5"), None);
        assert_eq!(screen_frame("#2 button @1,2,NaN,4"), None);
    }

    #[test]
    fn size_limits_are_counted_from_the_wire_bytes() {
        assert_eq!(base64_decoded_len("AAAA"), 3);
        assert_eq!(base64_decoded_len("AAA="), 2);
        assert_eq!(base64_decoded_len("AA=="), 1);
        assert_eq!(base64_decoded_len(""), 0);
        assert_eq!(base64_decoded_len("not base64!"), 0);
        assert_eq!(MAX_FRAME_SIDE, 1024);
        assert_eq!(MAX_FRAME_BYTES, 512 * 1024);
        assert_eq!(SPEECH_MAX_AUDIO_SECONDS, 60);
        assert_eq!(SPEECH_MAX_TEXT_CHARS, 4096);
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
            speech: Some(Box::new(speech())),
        });
    }
}
