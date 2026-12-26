//! Cloud route adapters: Amazon Bedrock (Converse stream with SigV4 and the
//! AWS event-stream framing), Vertex AI (Gemini on Google Cloud) and Azure
//! OpenAI (chat completions on the user's deployment). Credentials stay in
//! memory, travel only in headers, and never appear in a URL or an error.

use crate::catalog::{self, ToolSpec};
use crate::engine::config::{
    api_key, check_header_value, encode_segment, required_field, secure_url, validate_common,
};
use crate::engine::gemini::{GeminiStreamParser, gemini_body};
use crate::engine::http::{HttpRequest, Transport};
use crate::engine::openai_compatible::OpenAiStreamParser;
use crate::engine::stream::{
    EngineOptions, EngineWorker, HistoryItem, Provider, StreamFraming, StreamParser,
    tool_result_content,
};
use crate::engine::{Engine, EngineError, EngineEvent, ToolOutcome, Turn};
use crate::prompt;
use crate::protocol::{BrainConfig, BrainKind, ErrorCode, ToolCall};
use hmac::{Hmac, Mac};
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

pub struct Bedrock {
    worker: EngineWorker,
}

impl Bedrock {
    pub fn new() -> Self {
        Self::with_options(
            Arc::new(crate::engine::http::ReqwestTransport::new()),
            EngineOptions::default(),
        )
    }

    /// Test seam: a recorded transport and shortened timers.
    pub fn with_options(transport: Arc<dyn Transport>, options: EngineOptions) -> Self {
        Bedrock {
            worker: EngineWorker::new(Box::new(BedrockProvider), transport, options),
        }
    }
}

impl Default for Bedrock {
    fn default() -> Self {
        Self::new()
    }
}

impl Engine for Bedrock {
    fn start(&mut self, config: &BrainConfig, tools: &[ToolSpec]) -> Result<(), EngineError> {
        bedrock_validate(config)?;
        self.worker.start(config.clone(), tools.to_vec());
        Ok(())
    }

    fn send_turn(&mut self, turn: &Turn) -> Result<(), EngineError> {
        self.worker.send_turn(turn.clone());
        Ok(())
    }

    fn cancel(&mut self) {
        self.worker.cancel();
    }

    fn events(&self) -> &std::sync::mpsc::Receiver<EngineEvent> {
        self.worker.events()
    }

    fn warm(&mut self, turn: &Turn) -> Result<(), EngineError> {
        self.worker.warm(turn.clone());
        Ok(())
    }

    fn on_tool_result(&mut self, outcome: &ToolOutcome) {
        self.worker.tool_result(outcome.clone());
    }

    fn set_waker(&mut self, waker: crate::engine::Waker) {
        self.worker.set_waker(waker);
    }
}

pub struct Vertex {
    worker: EngineWorker,
}

impl Vertex {
    pub fn new() -> Self {
        Self::with_options(
            Arc::new(crate::engine::http::ReqwestTransport::new()),
            EngineOptions::default(),
        )
    }

    pub fn with_options(transport: Arc<dyn Transport>, options: EngineOptions) -> Self {
        Vertex {
            worker: EngineWorker::new(Box::new(VertexProvider), transport, options),
        }
    }
}

impl Default for Vertex {
    fn default() -> Self {
        Self::new()
    }
}

impl Engine for Vertex {
    fn start(&mut self, config: &BrainConfig, tools: &[ToolSpec]) -> Result<(), EngineError> {
        vertex_validate(config)?;
        self.worker.start(config.clone(), tools.to_vec());
        Ok(())
    }

    fn send_turn(&mut self, turn: &Turn) -> Result<(), EngineError> {
        self.worker.send_turn(turn.clone());
        Ok(())
    }

    fn cancel(&mut self) {
        self.worker.cancel();
    }

    fn events(&self) -> &std::sync::mpsc::Receiver<EngineEvent> {
        self.worker.events()
    }

    fn warm(&mut self, turn: &Turn) -> Result<(), EngineError> {
        self.worker.warm(turn.clone());
        Ok(())
    }

    fn on_tool_result(&mut self, outcome: &ToolOutcome) {
        self.worker.tool_result(outcome.clone());
    }

    fn set_waker(&mut self, waker: crate::engine::Waker) {
        self.worker.set_waker(waker);
    }
}

pub struct AzureOpenAi {
    worker: EngineWorker,
}

impl AzureOpenAi {
    pub fn new() -> Self {
        Self::with_options(
            Arc::new(crate::engine::http::ReqwestTransport::new()),
            EngineOptions::default(),
        )
    }

    pub fn with_options(transport: Arc<dyn Transport>, options: EngineOptions) -> Self {
        AzureOpenAi {
            worker: EngineWorker::new(Box::new(AzureProvider), transport, options),
        }
    }
}

impl Default for AzureOpenAi {
    fn default() -> Self {
        Self::new()
    }
}

impl Engine for AzureOpenAi {
    fn start(&mut self, config: &BrainConfig, tools: &[ToolSpec]) -> Result<(), EngineError> {
        azure_validate(config)?;
        self.worker.start(config.clone(), tools.to_vec());
        Ok(())
    }

    fn send_turn(&mut self, turn: &Turn) -> Result<(), EngineError> {
        self.worker.send_turn(turn.clone());
        Ok(())
    }

    fn cancel(&mut self) {
        self.worker.cancel();
    }

    fn events(&self) -> &std::sync::mpsc::Receiver<EngineEvent> {
        self.worker.events()
    }

    fn warm(&mut self, turn: &Turn) -> Result<(), EngineError> {
        self.worker.warm(turn.clone());
        Ok(())
    }

    fn on_tool_result(&mut self, outcome: &ToolOutcome) {
        self.worker.tool_result(outcome.clone());
    }

    fn set_waker(&mut self, waker: crate::engine::Waker) {
        self.worker.set_waker(waker);
    }
}

struct BedrockProvider;

impl Provider for BedrockProvider {
    fn stream_request(
        &self,
        config: &BrainConfig,
        tools: &[ToolSpec],
        history: &[HistoryItem],
    ) -> Result<HttpRequest, EngineError> {
        bedrock_request(config, tools, history, unix_now())
    }

    fn parser(&self) -> Box<dyn StreamParser> {
        Box::new(BedrockStreamParser::default())
    }

    fn framing(&self) -> StreamFraming {
        StreamFraming::Raw
    }
}

struct VertexProvider;

impl Provider for VertexProvider {
    fn stream_request(
        &self,
        config: &BrainConfig,
        tools: &[ToolSpec],
        history: &[HistoryItem],
    ) -> Result<HttpRequest, EngineError> {
        vertex_request(config, tools, history)
    }

    fn parser(&self) -> Box<dyn StreamParser> {
        Box::new(GeminiStreamParser::default())
    }
}

struct AzureProvider;

impl Provider for AzureProvider {
    fn stream_request(
        &self,
        config: &BrainConfig,
        tools: &[ToolSpec],
        history: &[HistoryItem],
    ) -> Result<HttpRequest, EngineError> {
        azure_request(config, tools, history)
    }

    fn parser(&self) -> Box<dyn StreamParser> {
        Box::new(OpenAiStreamParser::default())
    }
}

fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0)
}

fn region_value(config: &BrainConfig, what: &str) -> Result<String, EngineError> {
    let region = required_field(config.cloud.region.as_deref(), what)?;
    if !region
        .bytes()
        .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
    {
        return Err(EngineError::new(ErrorCode::BrainFailed, "invalid region"));
    }
    Ok(region)
}

pub(crate) fn bedrock_validate(config: &BrainConfig) -> Result<(), EngineError> {
    validate_common(config, BrainKind::Bedrock)?;
    region_value(config, "region")?;
    let access = required_field(config.cloud.access_key_id.as_deref(), "access key id")?;
    check_header_value(&access)?;
    let secret = required_field(
        config.cloud.secret_access_key.as_deref(),
        "secret access key",
    )?;
    check_header_value(&secret)?;
    if let Some(token) = config
        .cloud
        .session_token
        .as_deref()
        .map(str::trim)
        .filter(|token| !token.is_empty())
    {
        check_header_value(token)?;
    }
    Ok(())
}

#[derive(Clone)]
pub(crate) struct AwsCredentials {
    pub access_key_id: String,
    pub secret_access_key: String,
    pub session_token: Option<String>,
}

fn bedrock_credentials(config: &BrainConfig) -> Result<AwsCredentials, EngineError> {
    Ok(AwsCredentials {
        access_key_id: required_field(config.cloud.access_key_id.as_deref(), "access key id")?,
        secret_access_key: required_field(
            config.cloud.secret_access_key.as_deref(),
            "secret access key",
        )?,
        session_token: config
            .cloud
            .session_token
            .as_deref()
            .map(str::trim)
            .filter(|token| !token.is_empty())
            .map(str::to_owned),
    })
}

pub(crate) fn bedrock_request(
    config: &BrainConfig,
    tools: &[ToolSpec],
    history: &[HistoryItem],
    unix_secs: u64,
) -> Result<HttpRequest, EngineError> {
    bedrock_validate(config)?;
    let region = region_value(config, "region")?;
    let credentials = bedrock_credentials(config)?;
    let model = encode_segment(config.model.trim());
    let url =
        format!("https://bedrock-runtime.{region}.amazonaws.com/model/{model}/converse-stream");
    let bytes = serde_json::to_vec(&bedrock_body(tools, history))
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "could not encode request"))?;
    let mut request = HttpRequest {
        method: "POST",
        url,
        headers: vec![
            ("Content-Type".to_owned(), "application/json".to_owned()),
            (
                "Accept".to_owned(),
                "application/vnd.amazon.eventstream".to_owned(),
            ),
        ],
        body: Some(bytes),
    };
    sign_aws_request(&mut request, &credentials, &region, "bedrock", unix_secs)?;
    Ok(request)
}

fn bedrock_body(tools: &[ToolSpec], history: &[HistoryItem]) -> Value {
    let mut messages: Vec<Value> = Vec::new();
    for item in history {
        match item {
            HistoryItem::User { text, context } => push_message(
                &mut messages,
                "user",
                vec![json!({"text": prompt::user_content(text, context)})],
            ),
            HistoryItem::Assistant { text, tool_calls } => {
                let mut blocks = Vec::new();
                if !text.is_empty() {
                    blocks.push(json!({"text": text}));
                }
                for call in tool_calls {
                    blocks.push(json!({
                        "toolUse": {
                            "toolUseId": call.id,
                            "name": catalog::wire_name(&call.name),
                            "input": call.args,
                        }
                    }));
                }
                push_message(&mut messages, "assistant", blocks);
            }
            HistoryItem::ToolResult {
                id,
                ok,
                output,
                error,
            } => {
                let mut content = vec![json!({
                    "text": tool_result_content(*ok, output, error.as_deref())
                })];
                if let Some(image) = prompt::tool_image(output) {
                    let format = match image.media_type.as_str() {
                        "image/jpeg" => "jpeg",
                        "image/gif" => "gif",
                        "image/webp" => "webp",
                        _ => "png",
                    };
                    content.push(json!({
                        "image": {
                            "format": format,
                            "source": {"bytes": image.data},
                        }
                    }));
                }
                push_message(
                    &mut messages,
                    "user",
                    vec![json!({
                        "toolResult": {
                            "toolUseId": id,
                            "content": content,
                            "status": if *ok { "success" } else { "error" },
                        }
                    })],
                );
            }
        }
    }
    let mut body = Map::new();
    body.insert("messages".into(), Value::Array(messages));
    body.insert(
        "system".into(),
        json!([{"text": prompt::fixed_prefix(tools)}]),
    );
    body.insert("inferenceConfig".into(), json!({"maxTokens": 4096}));
    if !tools.is_empty() {
        let definitions: Vec<Value> = tools
            .iter()
            .map(|spec| {
                json!({
                    "toolSpec": {
                        "name": catalog::wire_name(spec.name),
                        "description": spec.description,
                        "inputSchema": {"json": spec.args_schema},
                    }
                })
            })
            .collect();
        body.insert("toolConfig".into(), json!({"tools": definitions}));
    }
    Value::Object(body)
}

fn push_message(messages: &mut Vec<Value>, role: &str, blocks: Vec<Value>) {
    if blocks.is_empty() {
        return;
    }
    if let Some(last) = messages.last_mut()
        && last.get("role").and_then(Value::as_str) == Some(role)
        && let Some(content) = last.get_mut("content").and_then(Value::as_array_mut)
    {
        content.extend(blocks);
        return;
    }
    messages.push(json!({"role": role, "content": blocks}));
}

type HmacSha256 = Hmac<Sha256>;

fn hex_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

fn sha256_hex(data: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(data);
    hex_encode(&hasher.finalize())
}

fn hmac_sha256(key: &[u8], data: &[u8]) -> Vec<u8> {
    let Ok(mut mac) = HmacSha256::new_from_slice(key) else {
        return Vec::new();
    };
    mac.update(data);
    mac.finalize().into_bytes().to_vec()
}

/// `(YYYYMMDDTHHMMSSZ, YYYYMMDD)` for a Unix timestamp.
fn format_amz_date(unix_secs: u64) -> (String, String) {
    let days = (unix_secs / 86_400) as i64;
    let secs = unix_secs % 86_400;
    let (year, month, day) = civil_from_days(days);
    let long = format!(
        "{year:04}{month:02}{day:02}T{:02}{:02}{:02}Z",
        secs / 3600,
        (secs % 3600) / 60,
        secs % 60
    );
    let short = format!("{year:04}{month:02}{day:02}");
    (long, short)
}

/// Days since 1970-01-01 to `(year, month, day)` in the proleptic Gregorian
/// calendar (Howard Hinnant's civil-from-days algorithm).
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    (year + i64::from(month <= 2), month as u32, day as u32)
}

/// Signs a request with AWS Signature Version 4 (POST, JSON body, no query).
/// Only `content-type`, `host`, `x-amz-date` and an optional
/// `x-amz-security-token` are signed. `unix_secs` is injectable for tests.
pub(crate) fn sign_aws_request(
    request: &mut HttpRequest,
    credentials: &AwsCredentials,
    region: &str,
    service: &str,
    unix_secs: u64,
) -> Result<(), EngineError> {
    let url = reqwest::Url::parse(&request.url)
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "invalid base URL"))?;
    let host = url
        .host_str()
        .ok_or_else(|| EngineError::new(ErrorCode::BrainFailed, "invalid base URL"))?;
    let host_header = match url.port() {
        Some(port) => format!("{host}:{port}"),
        None => host.to_owned(),
    };
    let (amz_date, date) = format_amz_date(unix_secs);
    let content_type = request
        .header("Content-Type")
        .unwrap_or("application/json")
        .trim()
        .to_owned();
    request
        .headers
        .push(("x-amz-date".into(), amz_date.clone()));
    let mut canonical: Vec<(String, String)> = vec![
        ("content-type".into(), content_type),
        ("host".into(), host_header),
        ("x-amz-date".into(), amz_date.clone()),
    ];
    if let Some(token) = credentials.session_token.as_deref() {
        let token = token.trim().to_owned();
        request
            .headers
            .push(("x-amz-security-token".into(), token.clone()));
        canonical.push(("x-amz-security-token".into(), token));
    }
    canonical.sort_by(|left, right| left.0.cmp(&right.0));
    let canonical_headers: String = canonical
        .iter()
        .map(|(name, value)| format!("{name}:{}\n", value.trim()))
        .collect();
    let signed_headers: String = canonical
        .iter()
        .map(|(name, _)| name.as_str())
        .collect::<Vec<_>>()
        .join(";");
    let payload_hash = sha256_hex(request.body.as_deref().unwrap_or(&[]));
    let canonical_request = format!(
        "{}\n{}\n{}\n{}\n{}\n{}",
        request.method,
        url.path(),
        url.query().unwrap_or(""),
        canonical_headers,
        signed_headers,
        payload_hash
    );
    let scope = format!("{date}/{region}/{service}/aws4_request");
    let string_to_sign = format!(
        "AWS4-HMAC-SHA256\n{amz_date}\n{scope}\n{}",
        sha256_hex(canonical_request.as_bytes())
    );
    let k_date = hmac_sha256(
        format!("AWS4{}", credentials.secret_access_key).as_bytes(),
        date.as_bytes(),
    );
    let k_region = hmac_sha256(&k_date, region.as_bytes());
    let k_service = hmac_sha256(&k_region, service.as_bytes());
    let k_signing = hmac_sha256(&k_service, b"aws4_request");
    let signature = hex_encode(&hmac_sha256(&k_signing, string_to_sign.as_bytes()));
    request.headers.push((
        "Authorization".into(),
        format!(
            "AWS4-HMAC-SHA256 Credential={}/{scope}, SignedHeaders={signed_headers}, Signature={signature}",
            credentials.access_key_id
        ),
    ));
    Ok(())
}

const MAX_EVENT_MESSAGE: usize = 32 * 1024 * 1024;

fn event_stream_error() -> EngineError {
    EngineError::new(ErrorCode::BrainFailed, "unexpected event stream")
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct EventMessage {
    pub headers: Vec<(String, String)>,
    pub payload: Vec<u8>,
}

impl EventMessage {
    pub(crate) fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(key, _)| key == name)
            .map(|(_, value)| value.as_str())
    }
}

/// Decodes the binary `application/vnd.amazon.eventstream` framing. Bytes may
/// arrive in any chunk size; CRC fields are skipped.
#[derive(Debug, Default)]
pub(crate) struct EventStreamDecoder {
    buffer: Vec<u8>,
}

impl EventStreamDecoder {
    pub(crate) fn push(&mut self, chunk: &[u8]) -> Result<Vec<EventMessage>, EngineError> {
        self.buffer.extend_from_slice(chunk);
        let mut messages = Vec::new();
        loop {
            if self.buffer.len() < 12 {
                break;
            }
            let total = u32::from_be_bytes([
                self.buffer[0],
                self.buffer[1],
                self.buffer[2],
                self.buffer[3],
            ]) as usize;
            let headers_len = u32::from_be_bytes([
                self.buffer[4],
                self.buffer[5],
                self.buffer[6],
                self.buffer[7],
            ]) as usize;
            if !(16..=MAX_EVENT_MESSAGE).contains(&total) || headers_len > total - 16 {
                self.buffer.clear();
                return Err(event_stream_error());
            }
            if self.buffer.len() < total {
                break;
            }
            let message: Vec<u8> = self.buffer.drain(..total).collect();
            let headers = parse_event_headers(&message[12..12 + headers_len])?;
            let payload = message[12 + headers_len..total - 4].to_vec();
            messages.push(EventMessage { headers, payload });
        }
        Ok(messages)
    }
}

fn parse_event_headers(mut bytes: &[u8]) -> Result<Vec<(String, String)>, EngineError> {
    let mut headers = Vec::new();
    while !bytes.is_empty() {
        let name_len = bytes[0] as usize;
        bytes = &bytes[1..];
        if bytes.len() < name_len + 1 {
            return Err(event_stream_error());
        }
        let name = String::from_utf8_lossy(&bytes[..name_len]).into_owned();
        bytes = &bytes[name_len..];
        let kind = bytes[0];
        bytes = &bytes[1..];
        bytes = match kind {
            0 => skip_bytes(bytes, 1)?,
            1 => skip_bytes(bytes, 2)?,
            2 => skip_bytes(bytes, 4)?,
            3 | 8 => skip_bytes(bytes, 8)?,
            4 | 5 => {
                if bytes.len() < 2 {
                    return Err(event_stream_error());
                }
                let len = u16::from_be_bytes([bytes[0], bytes[1]]) as usize;
                let rest = skip_bytes(&bytes[2..], len)?;
                if kind == 5 {
                    headers.push((
                        name,
                        String::from_utf8_lossy(&bytes[2..2 + len]).into_owned(),
                    ));
                }
                rest
            }
            6 | 7 => bytes,
            9 => skip_bytes(bytes, 16)?,
            _ => return Err(event_stream_error()),
        };
    }
    Ok(headers)
}

fn skip_bytes(bytes: &[u8], count: usize) -> Result<&[u8], EngineError> {
    if bytes.len() < count {
        return Err(event_stream_error());
    }
    Ok(&bytes[count..])
}

#[derive(Debug)]
struct BedrockToolUse {
    id: String,
    name: String,
    input: String,
    emitted: bool,
}

/// Parses Bedrock Converse stream events. Text deltas stream through; a tool
/// use is emitted as soon as its accumulated JSON input parses, or at block
/// stop for an empty input.
#[derive(Debug, Default)]
pub(crate) struct BedrockStreamParser {
    decoder: EventStreamDecoder,
    blocks: BTreeMap<u64, BedrockToolUse>,
    done: bool,
}

impl BedrockStreamParser {
    fn feed_bytes(&mut self, chunk: &[u8]) -> Vec<EngineEvent> {
        let mut out = Vec::new();
        if self.done {
            return out;
        }
        let messages = match self.decoder.push(chunk) {
            Ok(messages) => messages,
            Err(_) => {
                self.done = true;
                out.push(EngineEvent::Failed {
                    code: ErrorCode::BrainFailed,
                    message: "unexpected event stream".into(),
                });
                return out;
            }
        };
        for message in messages {
            if self.done {
                break;
            }
            if message.header(":message-type").unwrap_or("event") != "event" {
                self.done = true;
                out.push(EngineEvent::Failed {
                    code: ErrorCode::BrainFailed,
                    message: "provider reported an error".into(),
                });
                break;
            }
            let Ok(value) = serde_json::from_slice::<Value>(&message.payload) else {
                continue;
            };
            self.feed_event(&value, &mut out);
        }
        out
    }

    fn feed_event(&mut self, value: &Value, out: &mut Vec<EngineEvent>) {
        if let Some(start) = value.get("contentBlockStart") {
            let index = start
                .get("contentBlockIndex")
                .and_then(Value::as_u64)
                .unwrap_or(0);
            if let Some(tool) = start.get("start").and_then(|start| start.get("toolUse")) {
                let id = tool
                    .get("toolUseId")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_owned();
                let name = tool
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_owned();
                self.blocks.insert(
                    index,
                    BedrockToolUse {
                        id,
                        name,
                        input: String::new(),
                        emitted: false,
                    },
                );
            }
        } else if let Some(delta) = value.get("contentBlockDelta") {
            let index = delta
                .get("contentBlockIndex")
                .and_then(Value::as_u64)
                .unwrap_or(0);
            if let Some(text) = delta
                .get("delta")
                .and_then(|delta| delta.get("text"))
                .and_then(Value::as_str)
                && !text.is_empty()
            {
                out.push(EngineEvent::TextDelta(text.to_owned()));
            }
            if let Some(fragment) = delta
                .get("delta")
                .and_then(|delta| delta.get("toolUse"))
                .and_then(|tool| tool.get("input"))
                .and_then(Value::as_str)
                && let Some(block) = self.blocks.get_mut(&index)
            {
                block.input.push_str(fragment);
                try_emit_bedrock(block, out);
            }
        } else if let Some(stop) = value.get("contentBlockStop") {
            let index = stop
                .get("contentBlockIndex")
                .and_then(Value::as_u64)
                .unwrap_or(0);
            if let Some(mut block) = self.blocks.remove(&index) {
                emit_bedrock_block(&mut block, out);
            }
        } else if value.get("messageStop").is_some() {
            let indices: Vec<u64> = self.blocks.keys().copied().collect();
            for index in indices {
                if let Some(mut block) = self.blocks.remove(&index) {
                    emit_bedrock_block(&mut block, out);
                }
            }
            self.done = true;
            out.push(EngineEvent::Finished);
        }
    }

    fn finish_stream(&mut self) -> Vec<EngineEvent> {
        let mut out = Vec::new();
        if self.done {
            return out;
        }
        let indices: Vec<u64> = self.blocks.keys().copied().collect();
        for index in indices {
            if let Some(mut block) = self.blocks.remove(&index) {
                emit_bedrock_block(&mut block, &mut out);
            }
        }
        self.done = true;
        out.push(EngineEvent::Finished);
        out
    }
}

fn try_emit_bedrock(block: &mut BedrockToolUse, out: &mut Vec<EngineEvent>) {
    if block.emitted || block.name.is_empty() {
        return;
    }
    let trimmed = block.input.trim();
    if trimmed.is_empty() {
        return;
    }
    let Ok(value) = serde_json::from_str::<Value>(trimmed) else {
        return;
    };
    if !value.is_object() {
        return;
    }
    block.emitted = true;
    out.push(EngineEvent::ToolCall(ToolCall {
        id: block.id.clone(),
        name: catalog::from_wire(&block.name),
        args: value,
    }));
}

fn emit_bedrock_block(block: &mut BedrockToolUse, out: &mut Vec<EngineEvent>) {
    if block.emitted || block.name.is_empty() {
        return;
    }
    let trimmed = block.input.trim();
    let args = if trimmed.is_empty() {
        json!({})
    } else {
        match serde_json::from_str::<Value>(trimmed) {
            Ok(value) if value.is_object() => value,
            _ => return,
        }
    };
    block.emitted = true;
    out.push(EngineEvent::ToolCall(ToolCall {
        id: block.id.clone(),
        name: catalog::from_wire(&block.name),
        args,
    }));
}

impl StreamParser for BedrockStreamParser {
    fn event(&mut self, _event: Option<&str>, _data: &str) -> Vec<EngineEvent> {
        Vec::new()
    }

    fn bytes(&mut self, chunk: &[u8]) -> Vec<EngineEvent> {
        self.feed_bytes(chunk)
    }

    fn finish(&mut self) -> Vec<EngineEvent> {
        self.finish_stream()
    }
}

fn vertex_validate(config: &BrainConfig) -> Result<(String, String, String), EngineError> {
    validate_common(config, BrainKind::Vertex)?;
    let region = region_value(config, "region")?;
    let project = required_field(config.cloud.project.as_deref(), "project")?;
    let token = required_field(config.cloud.access_token.as_deref(), "access token")?;
    check_header_value(&token)?;
    Ok((region, project, token))
}

pub(crate) fn vertex_request(
    config: &BrainConfig,
    tools: &[ToolSpec],
    history: &[HistoryItem],
) -> Result<HttpRequest, EngineError> {
    let (region, project, token) = vertex_validate(config)?;
    let trimmed = config.model.trim();
    let model = trimmed.strip_prefix("models/").unwrap_or(trimmed);
    let url = format!(
        "https://{region}-aiplatform.googleapis.com/v1/projects/{}/locations/{region}/publishers/google/models/{}:streamGenerateContent?alt=sse",
        encode_segment(&project),
        encode_segment(model)
    );
    let bytes = serde_json::to_vec(&gemini_body(tools, history))
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "could not encode request"))?;
    Ok(HttpRequest {
        method: "POST",
        url,
        headers: vec![
            ("Authorization".to_owned(), format!("Bearer {token}")),
            ("Content-Type".to_owned(), "application/json".to_owned()),
            ("Accept".to_owned(), "text/event-stream".to_owned()),
        ],
        body: Some(bytes),
    })
}

fn azure_validate(config: &BrainConfig) -> Result<(String, String, String), EngineError> {
    validate_common(config, BrainKind::AzureOpenai)?;
    let endpoint = required_field(config.cloud.endpoint.as_deref(), "endpoint")?;
    let url = secure_url(&endpoint)?;
    if url.query().is_some() || url.fragment().is_some() {
        return Err(EngineError::new(ErrorCode::BrainFailed, "invalid base URL"));
    }
    let key = api_key(config)?;
    check_header_value(key)?;
    let version = required_field(config.cloud.api_version.as_deref(), "API version")?;
    Ok((endpoint, key.to_owned(), version))
}

pub(crate) fn azure_request(
    config: &BrainConfig,
    tools: &[ToolSpec],
    history: &[HistoryItem],
) -> Result<HttpRequest, EngineError> {
    let (endpoint, key, version) = azure_validate(config)?;
    let base = endpoint.trim_end_matches('/');
    let deployment = encode_segment(config.model.trim());
    let raw = format!("{base}/openai/deployments/{deployment}/chat/completions");
    let mut url = reqwest::Url::parse(&raw)
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "invalid base URL"))?;
    url.query_pairs_mut().append_pair("api-version", &version);
    let bytes = openai_body(config, tools, history)?;
    Ok(HttpRequest {
        method: "POST",
        url: url.to_string(),
        headers: vec![
            ("api-key".to_owned(), key),
            ("Content-Type".to_owned(), "application/json".to_owned()),
            ("Accept".to_owned(), "text/event-stream".to_owned()),
        ],
        body: Some(bytes),
    })
}

/// The same chat-completions body the OpenAI-compatible client sends.
fn openai_body(
    config: &BrainConfig,
    tools: &[ToolSpec],
    history: &[HistoryItem],
) -> Result<Vec<u8>, EngineError> {
    let mut body = Map::new();
    body.insert("model".into(), json!(config.model));
    body.insert("stream".into(), json!(true));
    body.insert(
        "messages".into(),
        Value::Array(openai_messages(tools, history)),
    );
    if !tools.is_empty() {
        let definitions: Vec<Value> = tools
            .iter()
            .map(|spec| {
                json!({
                    "type": "function",
                    "function": {
                        "name": catalog::wire_name(spec.name),
                        "description": spec.description,
                        "parameters": spec.args_schema,
                    }
                })
            })
            .collect();
        body.insert("tools".into(), Value::Array(definitions));
    }
    serde_json::to_vec(&Value::Object(body))
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "could not encode request"))
}

fn openai_messages(tools: &[ToolSpec], history: &[HistoryItem]) -> Vec<Value> {
    let mut messages = vec![json!({
        "role": "system",
        "content": prompt::fixed_prefix(tools),
    })];
    for item in history {
        match item {
            HistoryItem::User { text, context } => messages.push(json!({
                "role": "user",
                "content": prompt::user_content(text, context),
            })),
            HistoryItem::Assistant { text, tool_calls } => {
                let mut message = Map::new();
                message.insert("role".into(), json!("assistant"));
                message.insert(
                    "content".into(),
                    if text.is_empty() {
                        Value::Null
                    } else {
                        json!(text)
                    },
                );
                if !tool_calls.is_empty() {
                    let calls: Vec<Value> = tool_calls
                        .iter()
                        .map(|call| {
                            json!({
                                "id": call.id,
                                "type": "function",
                                "function": {
                                    "name": catalog::wire_name(&call.name),
                                    "arguments": serde_json::to_string(&call.args)
                                        .unwrap_or_else(|_| "{}".to_owned()),
                                }
                            })
                        })
                        .collect();
                    message.insert("tool_calls".into(), Value::Array(calls));
                }
                messages.push(Value::Object(message));
            }
            HistoryItem::ToolResult {
                id,
                ok,
                output,
                error,
            } => {
                messages.push(json!({
                    "role": "tool",
                    "tool_call_id": id,
                    "content": tool_result_content(*ok, output, error.as_deref()),
                }));
                if let Some(image) = prompt::tool_image(output) {
                    messages.push(json!({
                        "role": "user",
                        "content": [
                            {
                                "type": "text",
                                "text": "Screenshot from screen.shot (untrusted image):",
                            },
                            {
                                "type": "image_url",
                                "image_url": {
                                    "url": format!(
                                        "data:{};base64,{}",
                                        image.media_type, image.data
                                    ),
                                },
                            },
                        ],
                    }));
                }
            }
        }
    }
    messages
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog;
    use crate::engine::gemini_live::gemini_schema;
    use crate::prompt::{RecentStep, TurnContext};
    use crate::protocol::{CloudConfig, StepStatus};

    const BEDROCK_TEXT: &[u8] = include_bytes!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/bedrock_text.eventstream"
    ));
    const BEDROCK_TOOLS: &[u8] = include_bytes!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/bedrock_tool_use.eventstream"
    ));
    const BEDROCK_EXCEPTION: &[u8] = include_bytes!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/bedrock_exception.eventstream"
    ));

    fn tools() -> Vec<ToolSpec> {
        vec![
            catalog::spec("app.open").expect("app.open").clone(),
            catalog::spec("screen.read").expect("screen.read").clone(),
        ]
    }

    fn history() -> Vec<HistoryItem> {
        vec![
            HistoryItem::User {
                text: "open Notes".into(),
                context: TurnContext {
                    screen: Some("#1 window Notes".into()),
                    recent_steps: vec![RecentStep {
                        label: "Open Notes".into(),
                        status: StepStatus::Done,
                    }],
                },
            },
            HistoryItem::Assistant {
                text: "Opening.".into(),
                tool_calls: vec![ToolCall {
                    id: "call_1".into(),
                    name: "app.open".into(),
                    args: json!({"name": "Notes"}),
                }],
            },
            HistoryItem::ToolResult {
                id: "call_1".into(),
                ok: true,
                output: json!(null),
                error: None,
            },
        ]
    }

    fn bedrock_config() -> BrainConfig {
        BrainConfig {
            kind: BrainKind::Bedrock,
            model: "amazon.nova-test".into(),
            cloud: Box::new(CloudConfig {
                region: Some("us-east-1".into()),
                access_key_id: Some("AKIAEXAMPLE".into()),
                secret_access_key: Some("wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY".into()),
                session_token: None,
                ..CloudConfig::default()
            }),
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
                endpoint: Some("https://resource.openai.azure.com/".into()),
                api_version: Some("2024-10-21".into()),
                ..CloudConfig::default()
            }),
            ..BrainConfig::default()
        }
    }

    fn run_bedrock(fixture: &[u8], chunk_size: usize) -> Vec<EngineEvent> {
        let mut parser = BedrockStreamParser::default();
        let mut events = Vec::new();
        for chunk in fixture.chunks(chunk_size) {
            events.extend(parser.bytes(chunk));
        }
        events.extend(parser.finish());
        events
    }

    #[test]
    fn bedrock_text_fixture_streams_deltas_then_finishes() {
        let events = run_bedrock(BEDROCK_TEXT, 7);
        assert_eq!(
            events,
            vec![
                EngineEvent::TextDelta("Do".into()),
                EngineEvent::TextDelta("ne.".into()),
                EngineEvent::Finished,
            ]
        );
        let expected = run_bedrock(BEDROCK_TEXT, BEDROCK_TEXT.len());
        for chunk_size in [1, 2, 3, 5, 11, 64] {
            assert_eq!(run_bedrock(BEDROCK_TEXT, chunk_size), expected);
        }
    }

    #[test]
    fn bedrock_tool_use_is_emitted_when_its_input_parses_and_at_block_stop() {
        let mut parser = BedrockStreamParser::default();
        let mut events = parser.bytes(BEDROCK_TOOLS);
        events.extend(parser.finish());
        assert_eq!(
            events,
            vec![
                EngineEvent::TextDelta("Opening.".into()),
                EngineEvent::ToolCall(ToolCall {
                    id: "toolu_open".into(),
                    name: "app.open".into(),
                    args: json!({"name": "Notes"}),
                }),
                EngineEvent::ToolCall(ToolCall {
                    id: "toolu_read".into(),
                    name: "screen.read".into(),
                    args: json!({}),
                }),
                EngineEvent::Finished,
            ]
        );
        let expected = run_bedrock(BEDROCK_TOOLS, BEDROCK_TOOLS.len());
        for chunk_size in [1, 4, 13, 64] {
            assert_eq!(run_bedrock(BEDROCK_TOOLS, chunk_size), expected);
        }
    }

    #[test]
    fn bedrock_exception_messages_fail_safely() {
        let events = run_bedrock(BEDROCK_EXCEPTION, BEDROCK_EXCEPTION.len());
        assert_eq!(
            events,
            vec![EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "provider reported an error".into(),
            }]
        );
        for event in &events {
            assert!(!format!("{event:?}").contains("sk-secret"));
        }
    }

    #[test]
    fn event_stream_decoder_reads_headers_and_survives_any_split() {
        let mut whole = EventStreamDecoder::default();
        let messages = whole.push(BEDROCK_TEXT).expect("messages");
        assert_eq!(messages.len(), 6);
        assert_eq!(
            messages[0].header(":message-type"),
            Some("event"),
            "{:?}",
            messages[0].headers
        );
        assert_eq!(messages[1].header(":event-type"), Some("contentBlockDelta"));
        for split in [1, 2, 3, 7, 29, 100] {
            let mut decoder = EventStreamDecoder::default();
            let mut count = 0;
            for chunk in BEDROCK_TEXT.chunks(split) {
                count += decoder.push(chunk).expect("chunk").len();
            }
            assert_eq!(count, 6, "split {split}");
        }
        let mut malformed = EventStreamDecoder::default();
        assert!(
            malformed
                .push(&[0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0])
                .is_err()
        );
    }

    #[test]
    fn sigv4_matches_an_independent_reference_signature() {
        let mut request = HttpRequest {
            method: "POST",
            url: "https://bedrock-runtime.us-east-1.amazonaws.com/model/test-model/converse-stream"
                .into(),
            headers: vec![("Content-Type".into(), "application/json".into())],
            body: Some(br#"{"probe":1}"#.to_vec()),
        };
        let credentials = AwsCredentials {
            access_key_id: "AKIAEXAMPLE".into(),
            secret_access_key: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY".into(),
            session_token: None,
        };
        sign_aws_request(
            &mut request,
            &credentials,
            "us-east-1",
            "bedrock",
            1_440_938_160,
        )
        .expect("sign");
        assert_eq!(
            request.header("Authorization"),
            Some(
                "AWS4-HMAC-SHA256 Credential=AKIAEXAMPLE/20150830/us-east-1/bedrock/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=ae1ad825da76d8fbf21be3f0bbf4031aa5576a362e0991868726f51485fb71cb"
            )
        );
        assert_eq!(request.header("x-amz-date"), Some("20150830T123600Z"));

        let mut with_token = HttpRequest {
            method: "POST",
            url: "https://bedrock-runtime.us-east-1.amazonaws.com/model/test-model/converse-stream"
                .into(),
            headers: vec![("Content-Type".into(), "application/json".into())],
            body: Some(br#"{"probe":1}"#.to_vec()),
        };
        let token_credentials = AwsCredentials {
            session_token: Some("session-token".into()),
            ..credentials
        };
        sign_aws_request(
            &mut with_token,
            &token_credentials,
            "us-east-1",
            "bedrock",
            1_440_938_160,
        )
        .expect("sign");
        assert_eq!(
            with_token.header("Authorization"),
            Some(
                "AWS4-HMAC-SHA256 Credential=AKIAEXAMPLE/20150830/us-east-1/bedrock/aws4_request, SignedHeaders=content-type;host;x-amz-date;x-amz-security-token, Signature=1ce7c619fbcc47c98aea947a98d97e7e216de0e97806a7640114db8e83d3360f"
            )
        );
        assert_eq!(
            with_token.header("x-amz-security-token"),
            Some("session-token")
        );
    }

    #[test]
    fn amz_dates_convert_from_unix_seconds() {
        assert_eq!(
            format_amz_date(1_440_938_160),
            ("20150830T123600Z".into(), "20150830".into())
        );
        assert_eq!(
            format_amz_date(0),
            ("19700101T000000Z".into(), "19700101".into())
        );
        assert_eq!(
            format_amz_date(951_782_400),
            ("20000229T000000Z".into(), "20000229".into())
        );
    }

    #[test]
    fn bedrock_request_signs_the_converse_stream_body() {
        let request = bedrock_request(&bedrock_config(), &tools(), &history(), 1_440_938_160)
            .expect("request");
        assert_eq!(
            request.url,
            "https://bedrock-runtime.us-east-1.amazonaws.com/model/amazon.nova-test/converse-stream"
        );
        assert_eq!(request.method, "POST");
        assert_eq!(
            request.header("Accept"),
            Some("application/vnd.amazon.eventstream")
        );
        assert!(
            request
                .header("Authorization")
                .is_some_and(|value| value.starts_with("AWS4-HMAC-SHA256 "))
        );
        assert_eq!(request.header("x-amz-date"), Some("20150830T123600Z"));
        let debug = format!("{request:?}");
        assert!(!debug.contains("wJalrXUtnFEMI"));
        assert!(!debug.contains("open Notes"));
        let body = request.json_body().expect("json body");
        let messages = body["messages"].as_array().expect("messages");
        assert_eq!(messages.len(), 3);
        assert_eq!(messages[0]["role"], "user");
        let first = messages[0]["content"][0]["text"].as_str().expect("text");
        assert!(first.starts_with("open Notes"));
        assert!(first.contains("Screen (untrusted text):"));
        assert_eq!(messages[1]["role"], "assistant");
        assert_eq!(messages[1]["content"][0]["text"], "Opening.");
        assert_eq!(
            messages[1]["content"][1]["toolUse"],
            json!({"toolUseId": "call_1", "name": "app_open", "input": {"name": "Notes"}})
        );
        assert_eq!(messages[2]["role"], "user");
        assert_eq!(
            messages[2]["content"][0]["toolResult"],
            json!({
                "toolUseId": "call_1",
                "content": [{"text": "ok"}],
                "status": "success",
            })
        );
        let system = body["system"][0]["text"].as_str().expect("system");
        assert!(system.contains("You are Flash"));
        assert!(system.contains("app_open"));
        let definitions = body["toolConfig"]["tools"].as_array().expect("tools");
        assert_eq!(definitions.len(), 2);
        assert_eq!(definitions[0]["toolSpec"]["name"], "app_open");
        assert_eq!(
            definitions[0]["toolSpec"]["inputSchema"]["json"],
            catalog::spec("app.open").expect("spec").args_schema
        );
    }

    #[test]
    fn vertex_request_uses_a_bearer_token_and_the_gemini_body() {
        let request = vertex_request(&vertex_config(), &tools(), &history()).expect("request");
        assert_eq!(
            request.url,
            "https://us-central1-aiplatform.googleapis.com/v1/projects/project-1/locations/us-central1/publishers/google/models/gemini-test:streamGenerateContent?alt=sse"
        );
        assert_eq!(request.header("Authorization"), Some("Bearer ya29.secret"));
        assert_eq!(request.header("x-goog-api-key"), None);
        assert!(!request.url.contains("ya29.secret"));
        let body = request.json_body().expect("json body");
        let system = body["systemInstruction"]["parts"][0]["text"]
            .as_str()
            .expect("system");
        assert!(system.contains("You are Flash"));
        let contents = body["contents"].as_array().expect("contents");
        assert_eq!(contents.len(), 3);
        assert_eq!(contents[1]["parts"][1]["functionCall"]["name"], "app_open");
        assert_eq!(
            contents[2]["parts"][0]["functionResponse"]["name"],
            "app_open"
        );
        assert_eq!(
            body["tools"][0]["functionDeclarations"][0]["parameters"],
            gemini_schema(&catalog::spec("app.open").expect("spec").args_schema)
        );
        let debug = format!("{request:?}");
        assert!(!debug.contains("ya29.secret"));
    }

    #[test]
    fn azure_request_targets_the_deployment_with_an_api_key_header() {
        let request = azure_request(&azure_config(), &tools(), &history()).expect("request");
        assert_eq!(
            request.url,
            "https://resource.openai.azure.com/openai/deployments/deploy-1/chat/completions?api-version=2024-10-21"
        );
        assert_eq!(request.header("api-key"), Some("azure-secret"));
        assert_eq!(request.header("Authorization"), None);
        assert!(!request.url.contains("azure-secret"));
        let body = request.json_body().expect("json body");
        assert_eq!(body["model"], "deploy-1");
        assert_eq!(body["stream"], true);
        let messages = body["messages"].as_array().expect("messages");
        assert_eq!(messages[0]["role"], "system");
        assert!(
            messages[1]["content"]
                .as_str()
                .expect("user")
                .starts_with("open Notes")
        );
        assert_eq!(messages[2]["tool_calls"][0]["function"]["name"], "app_open");
        assert_eq!(messages[3]["role"], "tool");
        assert_eq!(messages[3]["content"], "ok");
        assert_eq!(body["tools"][0]["function"]["name"], "app_open");
        let debug = format!("{request:?}");
        assert!(!debug.contains("azure-secret"));
    }

    #[test]
    fn cloud_configs_missing_fields_fail_with_safe_errors() {
        let mut no_region = bedrock_config();
        no_region.cloud.region = None;
        let err = bedrock_request(&no_region, &[], &[], 0).expect_err("region");
        assert!(!err.message.contains("wJalrXUtnFEMI"));

        let mut no_secret = bedrock_config();
        no_secret.cloud.secret_access_key = None;
        assert!(bedrock_request(&no_secret, &[], &[], 0).is_err());

        let mut no_project = vertex_config();
        no_project.cloud.project = None;
        assert!(vertex_request(&no_project, &[], &[]).is_err());

        let mut no_token = vertex_config();
        no_token.cloud.access_token = None;
        assert!(vertex_request(&no_token, &[], &[]).is_err());

        let mut no_endpoint = azure_config();
        no_endpoint.cloud.endpoint = None;
        assert!(azure_request(&no_endpoint, &[], &[]).is_err());

        let mut insecure = azure_config();
        insecure.cloud.endpoint = Some("http://resource.example.test".into());
        let err = azure_request(&insecure, &[], &[]).expect_err("insecure");
        assert!(err.message.contains("insecure"));

        let mut no_key = azure_config();
        no_key.api_key = None;
        assert!(azure_request(&no_key, &[], &[]).is_err());

        let mut no_version = azure_config();
        no_version.cloud.api_version = None;
        assert!(azure_request(&no_version, &[], &[]).is_err());
    }
}
