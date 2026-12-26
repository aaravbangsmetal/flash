//! The shared streaming worker behind the text engines: one thread per engine,
//! one request in flight, cancellation, speculative `user.partial` warming,
//! tool-result continuation and the buffer between streams and the core.

use crate::catalog::ToolSpec;
use crate::engine::http::{HttpRequest, Transport};
use crate::engine::sse::SseParser;
use crate::engine::{EngineError, EngineEvent, ToolOutcome, Turn};
use crate::prompt::{self, TurnContext};
use crate::protocol::{BrainConfig, ErrorCode, ToolCall};
use futures_util::StreamExt;
use serde_json::Value;
use std::sync::mpsc::{Receiver, Sender, SyncSender, channel, sync_channel};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};
use tokio::task::JoinHandle as TaskHandle;

/// One message in the conversation the engine keeps for its provider.
#[derive(Debug, Clone, PartialEq)]
pub enum HistoryItem {
    User {
        text: String,
        context: TurnContext,
    },
    Assistant {
        text: String,
        tool_calls: Vec<ToolCall>,
    },
    ToolResult {
        id: String,
        ok: bool,
        output: Value,
        error: Option<String>,
    },
}

/// The text a provider gets for one tool result. Never empty: Anthropic
/// rejects empty text blocks, and "ok" tells any model the step worked.
pub fn tool_result_content(ok: bool, output: &Value, error: Option<&str>) -> String {
    let cleaned;
    let output = if output.get(prompt::SCREENSHOT_KEY).is_some() {
        cleaned = prompt::without_screenshot(output);
        &cleaned
    } else {
        output
    };
    if !ok {
        let detail = match output {
            Value::Object(map) => map
                .iter()
                .filter_map(|(key, value)| value.as_str().map(|text| format!("{key}={text}")))
                .collect::<Vec<_>>()
                .join(", "),
            _ => String::new(),
        };
        let code = match error {
            Some(error) if !error.is_empty() => format!("error: {error}"),
            _ => "error".to_owned(),
        };
        return if detail.is_empty() {
            code
        } else {
            format!("{code} ({detail})")
        };
    }
    let text = match output {
        Value::Null => String::new(),
        Value::String(text) => text.clone(),
        other => serde_json::to_string(other).unwrap_or_default(),
    };
    if text.trim().is_empty() {
        "ok".to_owned()
    } else {
        text
    }
}

/// Parses one provider's server-sent events into engine events.
pub(crate) trait StreamParser: Send + 'static {
    /// Feeds one SSE event. Emits a tool call as soon as its arguments parse.
    fn event(&mut self, event: Option<&str>, data: &str) -> Vec<EngineEvent>;
    /// Feeds raw body bytes for providers that don't use SSE (AWS event
    /// streams). SSE parsers leave this alone.
    fn bytes(&mut self, _chunk: &[u8]) -> Vec<EngineEvent> {
        Vec::new()
    }
    /// Flushes at end of stream: pending tool calls and a terminal event.
    fn finish(&mut self) -> Vec<EngineEvent>;
}

/// How a provider frames its streamed body.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum StreamFraming {
    Sse,
    Raw,
}

/// One provider's request and stream shapes.
pub(crate) trait Provider: Send + Sync + 'static {
    fn stream_request(
        &self,
        config: &BrainConfig,
        tools: &[ToolSpec],
        history: &[HistoryItem],
    ) -> Result<HttpRequest, EngineError>;
    fn parser(&self) -> Box<dyn StreamParser>;
    fn framing(&self) -> StreamFraming {
        StreamFraming::Sse
    }
}

/// Tuning for one worker. Defaults are the production values; tests shorten
/// the timers.
#[derive(Debug, Clone)]
pub struct EngineOptions {
    /// How long a partial waits for another partial before warming a request.
    pub warm_delay: Duration,
    pub connect_timeout: Duration,
    /// How long a stream may stay silent before it times out.
    pub idle_timeout: Duration,
}

impl Default for EngineOptions {
    fn default() -> Self {
        EngineOptions {
            warm_delay: Duration::from_millis(150),
            connect_timeout: Duration::from_secs(15),
            idle_timeout: Duration::from_secs(60),
        }
    }
}

pub type Waker = Arc<dyn Fn() + Send + Sync>;
type SharedWaker = Arc<Mutex<Option<Waker>>>;

enum Command {
    Start {
        config: BrainConfig,
        tools: Vec<ToolSpec>,
    },
    Warm {
        turn: Turn,
    },
    WarmReady {
        generation: u64,
        turn: Turn,
    },
    SendTurn {
        turn: Turn,
    },
    ToolResult(ToolOutcome),
    Cancel {
        ack: Option<SyncSender<()>>,
    },
    Shutdown,
}

struct StreamMessage {
    stream_id: u64,
    event: EngineEvent,
}

/// The core-thread half of an engine. Every method enqueues and returns.
pub(crate) struct EngineWorker {
    cmd_tx: UnboundedSender<Command>,
    rx: Receiver<EngineEvent>,
    waker: SharedWaker,
    thread: Option<JoinHandle<()>>,
}

impl EngineWorker {
    pub(crate) fn new(
        provider: Box<dyn Provider>,
        transport: Arc<dyn Transport>,
        options: EngineOptions,
    ) -> Self {
        let (cmd_tx, cmd_rx) = unbounded_channel();
        let (msg_tx, msg_rx) = unbounded_channel();
        let (evt_tx, rx) = channel();
        let waker: SharedWaker = Arc::new(Mutex::new(None));
        let worker = Worker {
            provider,
            transport,
            options,
            cmd_tx: cmd_tx.clone(),
            evt_tx: evt_tx.clone(),
            waker: waker.clone(),
            msg_tx,
            config: None,
            tools: Vec::new(),
            history: Vec::new(),
            active: None,
            warm_generation: 0,
            warm_timer: None,
            next_stream_id: 0,
            next_call_id: 0,
        };
        let thread = std::thread::Builder::new()
            .name("flash-engine".into())
            .spawn(move || run_worker(worker, cmd_rx, msg_rx, evt_tx));
        let thread = thread.ok();
        EngineWorker {
            cmd_tx,
            rx,
            waker,
            thread,
        }
    }

    pub(crate) fn start(&self, config: BrainConfig, tools: Vec<ToolSpec>) {
        let _ = self.cmd_tx.send(Command::Start { config, tools });
    }

    pub(crate) fn warm(&self, turn: Turn) {
        let _ = self.cmd_tx.send(Command::Warm { turn });
    }

    pub(crate) fn send_turn(&self, turn: Turn) {
        let _ = self.cmd_tx.send(Command::SendTurn { turn });
    }

    pub(crate) fn tool_result(&self, outcome: ToolOutcome) {
        let _ = self.cmd_tx.send(Command::ToolResult(outcome));
    }

    /// Stops the request in progress and discards its events. Waits for the
    /// worker to acknowledge, so no stale event can leak into the next turn.
    pub(crate) fn cancel(&self) {
        let (ack_tx, ack_rx) = sync_channel(0);
        if self
            .cmd_tx
            .send(Command::Cancel { ack: Some(ack_tx) })
            .is_ok()
        {
            let _ = ack_rx.recv_timeout(Duration::from_millis(200));
        }
        while self.rx.try_recv().is_ok() {}
    }

    pub(crate) fn events(&self) -> &Receiver<EngineEvent> {
        &self.rx
    }

    pub(crate) fn set_waker(&self, waker: Waker) {
        match self.waker.lock() {
            Ok(mut guard) => *guard = Some(waker),
            Err(poisoned) => *poisoned.into_inner() = Some(waker),
        }
    }
}

impl Drop for EngineWorker {
    fn drop(&mut self) {
        let _ = self.cmd_tx.send(Command::Shutdown);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

fn run_worker(
    worker: Worker,
    mut cmd_rx: UnboundedReceiver<Command>,
    mut msg_rx: UnboundedReceiver<StreamMessage>,
    evt_tx: Sender<EngineEvent>,
) {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build();
    let Ok(runtime) = runtime else {
        let _ = evt_tx.send(EngineEvent::Failed {
            code: ErrorCode::BrainFailed,
            message: "engine runtime unavailable".into(),
        });
        return;
    };
    runtime.block_on(async move {
        let mut worker = worker;
        loop {
            let has_active = worker.active.is_some();
            let next = tokio::select! {
                biased;
                cmd = cmd_rx.recv() => Next::Command(cmd),
                msg = msg_rx.recv(), if has_active => Next::Stream(msg),
            };
            match next {
                Next::Command(Some(Command::Shutdown)) => break,
                Next::Command(Some(command)) => worker.command(command),
                Next::Command(None) => break,
                Next::Stream(Some(message)) => worker.stream_message(message),
                Next::Stream(None) => {}
            }
        }
        worker.shutdown();
    });
}

enum Next {
    Command(Option<Command>),
    Stream(Option<StreamMessage>),
}

struct Worker {
    provider: Box<dyn Provider>,
    transport: Arc<dyn Transport>,
    options: EngineOptions,
    cmd_tx: UnboundedSender<Command>,
    evt_tx: Sender<EngineEvent>,
    waker: SharedWaker,
    msg_tx: UnboundedSender<StreamMessage>,
    config: Option<BrainConfig>,
    tools: Vec<ToolSpec>,
    history: Vec<HistoryItem>,
    active: Option<Active>,
    warm_generation: u64,
    warm_timer: Option<TaskHandle<()>>,
    next_stream_id: u64,
    next_call_id: u64,
}

#[derive(Clone)]
enum StreamKind {
    Final,
    Speculative { turn: Turn },
}

struct Pending {
    id: String,
    outcome: Option<ToolOutcome>,
    recorded: bool,
}

struct Active {
    id: u64,
    kind: StreamKind,
    task: TaskHandle<()>,
    text: String,
    calls: Vec<ToolCall>,
    pending: Vec<Pending>,
    parser_done: bool,
    assistant_committed: bool,
    buffered: Vec<EngineEvent>,
    failure: Option<EngineError>,
}

impl Worker {
    fn command(&mut self, command: Command) {
        match command {
            Command::Start { config, tools } => {
                self.cancel_all();
                self.config = Some(config);
                self.tools = tools;
            }
            Command::Warm { turn } => self.warm(turn),
            Command::WarmReady { generation, turn } => self.warm_ready(generation, turn),
            Command::SendTurn { turn } => self.send_turn(turn),
            Command::ToolResult(outcome) => self.tool_result(outcome),
            Command::Cancel { ack } => {
                self.cancel_all();
                if let Some(ack) = ack {
                    let _ = ack.send(());
                }
            }
            Command::Shutdown => {}
        }
    }

    fn shutdown(&mut self) {
        self.cancel_all();
    }

    fn cancel_all(&mut self) {
        self.abort_timer();
        self.warm_generation += 1;
        if let Some(active) = self.active.take() {
            active.task.abort();
            if matches!(active.kind, StreamKind::Final) {
                self.rollback_turn();
            }
        }
    }

    fn abort_timer(&mut self) {
        if let Some(timer) = self.warm_timer.take() {
            timer.abort();
        }
    }

    fn wake(&self) {
        let waker = match self.waker.lock() {
            Ok(guard) => guard.clone(),
            Err(poisoned) => poisoned.into_inner().clone(),
        };
        if let Some(waker) = waker {
            waker();
        }
    }

    fn emit(&self, event: EngineEvent) {
        if self.evt_tx.send(event).is_ok() {
            self.wake();
        }
    }

    fn forward(&self, active: &mut Active, event: EngineEvent) {
        match active.kind {
            StreamKind::Final => self.emit(event),
            StreamKind::Speculative { .. } => active.buffered.push(event),
        }
    }

    fn warm(&mut self, turn: Turn) {
        if self.config.is_none() || turn.text.trim().is_empty() {
            return;
        }
        if self
            .active
            .as_ref()
            .is_some_and(|active| matches!(active.kind, StreamKind::Final))
        {
            return;
        }
        self.abort_timer();
        if let Some(active) = self.active.take() {
            active.task.abort();
        }
        self.warm_generation += 1;
        let generation = self.warm_generation;
        let delay = self.options.warm_delay;
        let cmd_tx = self.cmd_tx.clone();
        let timer = tokio::spawn(async move {
            if !delay.is_zero() {
                tokio::time::sleep(delay).await;
            }
            let _ = cmd_tx.send(Command::WarmReady { generation, turn });
        });
        self.warm_timer = Some(timer);
    }

    fn warm_ready(&mut self, generation: u64, turn: Turn) {
        self.warm_timer = None;
        if generation != self.warm_generation || self.active.is_some() {
            return;
        }
        let Some(config) = self.config.clone() else {
            return;
        };
        let mut history = self.history.clone();
        history.push(HistoryItem::User {
            text: turn.text.clone(),
            context: turn.context.clone(),
        });
        if let Ok(active) = self.spawn_stream(config, &history, StreamKind::Speculative { turn }) {
            self.active = Some(active);
        }
    }

    fn send_turn(&mut self, turn: Turn) {
        let Some(config) = self.config.clone() else {
            self.emit(EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "engine is not started".into(),
            });
            return;
        };
        self.abort_timer();
        self.warm_generation += 1;
        if let Some(active) = self.active.take() {
            let same = matches!(
                &active.kind,
                StreamKind::Speculative { turn: partial }
                    if partial.text.trim() == turn.text.trim()
            );
            if same {
                if let Some(next) = self.promote(active, &turn) {
                    self.active = Some(next);
                }
                return;
            }
            active.task.abort();
            if matches!(active.kind, StreamKind::Final) {
                self.rollback_turn();
            }
        }
        self.history.push(HistoryItem::User {
            text: turn.text.clone(),
            context: turn.context.clone(),
        });
        let history = self.history.clone();
        match self.spawn_stream(config, &history, StreamKind::Final) {
            Ok(active) => self.active = Some(active),
            Err(err) => {
                self.emit(EngineEvent::Failed {
                    code: err.code,
                    message: err.message,
                });
                self.rollback_turn();
            }
        }
    }

    /// The final words matched the warmed partial: keep the request, append
    /// the user turn the request used, and release its buffered events.
    fn promote(&mut self, mut active: Active, _final_turn: &Turn) -> Option<Active> {
        let StreamKind::Speculative { turn } = active.kind.clone() else {
            return Some(active);
        };
        self.history.push(HistoryItem::User {
            text: turn.text,
            context: turn.context,
        });
        active.kind = StreamKind::Final;
        for event in std::mem::take(&mut active.buffered) {
            self.emit(event);
        }
        if active.parser_done
            && let Some(error) = active.failure.take()
        {
            active.task.abort();
            self.emit(EngineEvent::Failed {
                code: error.code,
                message: error.message,
            });
            self.rollback_turn();
            return None;
        }
        self.advance(active)
    }

    fn tool_result(&mut self, outcome: ToolOutcome) {
        let Some(mut active) = self.active.take() else {
            return;
        };
        if matches!(active.kind, StreamKind::Speculative { .. }) {
            self.active = Some(active);
            return;
        }
        let mut record_now = false;
        {
            let Some(slot) = active
                .pending
                .iter_mut()
                .find(|pending| pending.id == outcome.id && pending.outcome.is_none())
            else {
                self.active = Some(active);
                return;
            };
            slot.outcome = Some(outcome.clone());
            if active.assistant_committed && !slot.recorded {
                slot.recorded = true;
                record_now = true;
            }
        }
        if record_now {
            self.record_outcome(&outcome);
        }
        if let Some(next) = self.advance(active) {
            self.active = Some(next);
        }
    }

    fn record_outcome(&mut self, outcome: &ToolOutcome) {
        self.history.push(HistoryItem::ToolResult {
            id: outcome.id.clone(),
            ok: outcome.ok,
            output: outcome.output.clone(),
            error: outcome.error.clone(),
        });
    }

    fn stream_message(&mut self, message: StreamMessage) {
        let Some(mut active) = self.active.take() else {
            return;
        };
        if active.id != message.stream_id {
            self.active = Some(active);
            return;
        }
        match message.event {
            EngineEvent::TextDelta(text) => {
                if !text.is_empty() {
                    active.text.push_str(&text);
                    self.forward(&mut active, EngineEvent::TextDelta(text));
                }
                self.active = Some(active);
            }
            EngineEvent::Audio { .. } => {
                self.active = Some(active);
            }
            EngineEvent::Step { .. } => {
                self.active = Some(active);
            }
            EngineEvent::ToolCall(mut call) => {
                if call.id.trim().is_empty() {
                    self.next_call_id += 1;
                    call.id = format!("call_{}", self.next_call_id);
                }
                active.pending.push(Pending {
                    id: call.id.clone(),
                    outcome: None,
                    recorded: false,
                });
                active.calls.push(call.clone());
                self.forward(&mut active, EngineEvent::ToolCall(call));
                self.active = Some(active);
            }
            EngineEvent::Finished => {
                active.parser_done = true;
                if let Some(next) = self.advance(active) {
                    self.active = Some(next);
                }
            }
            EngineEvent::Failed { code, message } => match active.kind {
                StreamKind::Final => {
                    active.task.abort();
                    self.emit(EngineEvent::Failed { code, message });
                    self.rollback_turn();
                }
                StreamKind::Speculative { .. } => {
                    active.parser_done = true;
                    active.failure = Some(EngineError { code, message });
                    self.active = Some(active);
                }
            },
        }
    }

    /// Commits a finished assistant reply and either waits for tool results,
    /// starts the follow-up request, or ends the turn.
    fn advance(&mut self, mut active: Active) -> Option<Active> {
        if !active.parser_done {
            return Some(active);
        }
        if matches!(active.kind, StreamKind::Speculative { .. }) {
            return Some(active);
        }
        if let Some(error) = active.failure.take() {
            active.task.abort();
            self.emit(EngineEvent::Failed {
                code: error.code,
                message: error.message,
            });
            self.rollback_turn();
            return None;
        }
        if !active.assistant_committed {
            if !active.text.is_empty() || !active.calls.is_empty() {
                self.history.push(HistoryItem::Assistant {
                    text: active.text.clone(),
                    tool_calls: active.calls.clone(),
                });
            }
            active.assistant_committed = true;
            let mut to_record = Vec::new();
            for pending in &mut active.pending {
                if let Some(outcome) = &pending.outcome
                    && !pending.recorded
                {
                    pending.recorded = true;
                    to_record.push(outcome.clone());
                }
            }
            for outcome in to_record {
                self.record_outcome(&outcome);
            }
        }
        let all_resolved = active
            .pending
            .iter()
            .all(|pending| pending.outcome.is_some());
        if !all_resolved {
            return Some(active);
        }
        if active.calls.is_empty() {
            self.emit(EngineEvent::Finished);
            return None;
        }
        let Some(config) = self.config.clone() else {
            self.emit(EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "engine is not started".into(),
            });
            return None;
        };
        let history = self.history.clone();
        match self.spawn_stream(config, &history, StreamKind::Final) {
            Ok(next) => {
                active.task.abort();
                Some(next)
            }
            Err(err) => {
                active.task.abort();
                self.emit(EngineEvent::Failed {
                    code: err.code,
                    message: err.message,
                });
                self.rollback_turn();
                None
            }
        }
    }

    fn spawn_stream(
        &mut self,
        config: BrainConfig,
        history: &[HistoryItem],
        kind: StreamKind,
    ) -> Result<Active, EngineError> {
        let request = self
            .provider
            .stream_request(&config, &self.tools, history)?;
        self.next_stream_id += 1;
        let id = self.next_stream_id;
        let transport = self.transport.clone();
        let options = self.options.clone();
        let framing = self.provider.framing();
        let msg_tx = self.msg_tx.clone();
        let mut parser = self.provider.parser();
        let task = tokio::spawn(async move {
            stream_response(
                id,
                transport,
                request,
                options,
                parser.as_mut(),
                framing,
                msg_tx,
            )
            .await;
        });
        Ok(Active {
            id,
            kind,
            task,
            text: String::new(),
            calls: Vec::new(),
            pending: Vec::new(),
            parser_done: false,
            assistant_committed: false,
            buffered: Vec::new(),
            failure: None,
        })
    }

    /// Drops the turn that was in progress when its stream was cancelled or
    /// failed, so a later request never sends an unanswered user message,
    /// tool call or tool result to the provider.
    fn rollback_turn(&mut self) {
        if let Some(start) = self
            .history
            .iter()
            .rposition(|item| matches!(item, HistoryItem::User { .. }))
        {
            self.history.truncate(start);
        }
    }
}

async fn stream_response(
    id: u64,
    transport: Arc<dyn Transport>,
    request: HttpRequest,
    options: EngineOptions,
    parser: &mut dyn StreamParser,
    framing: StreamFraming,
    msg_tx: UnboundedSender<StreamMessage>,
) {
    let sent = tokio::time::timeout(options.connect_timeout, transport.send(request)).await;
    let response = match sent {
        Err(_) => {
            send_event(
                &msg_tx,
                id,
                EngineEvent::Failed {
                    code: ErrorCode::BrainTimeout,
                    message: "request timed out".into(),
                },
            );
            return;
        }
        Ok(Err(err)) => {
            send_event(
                &msg_tx,
                id,
                EngineEvent::Failed {
                    code: err.code,
                    message: err.message,
                },
            );
            return;
        }
        Ok(Ok(response)) => response,
    };
    if !(200..300).contains(&response.status) {
        send_event(
            &msg_tx,
            id,
            EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: format!("provider returned HTTP {}", response.status),
            },
        );
        return;
    }
    let mut body = response.body;
    let mut sse = SseParser::new();
    loop {
        let next = tokio::time::timeout(options.idle_timeout, body.next()).await;
        match next {
            Err(_) => {
                send_event(
                    &msg_tx,
                    id,
                    EngineEvent::Failed {
                        code: ErrorCode::BrainTimeout,
                        message: "request timed out".into(),
                    },
                );
                return;
            }
            Ok(Some(Err(err))) => {
                send_event(
                    &msg_tx,
                    id,
                    EngineEvent::Failed {
                        code: err.code,
                        message: err.message,
                    },
                );
                return;
            }
            Ok(Some(Ok(chunk))) => {
                if framing == StreamFraming::Raw {
                    for parsed in parser.bytes(&chunk) {
                        if send_event(&msg_tx, id, parsed) {
                            return;
                        }
                    }
                    continue;
                }
                for event in sse.push(&chunk) {
                    for parsed in parser.event(event.event.as_deref(), &event.data) {
                        if send_event(&msg_tx, id, parsed) {
                            return;
                        }
                    }
                }
            }
            Ok(None) => {
                let mut tail = Vec::new();
                if framing == StreamFraming::Raw {
                    tail.extend(parser.finish());
                } else {
                    for event in sse.finish() {
                        tail.extend(parser.event(event.event.as_deref(), &event.data));
                    }
                    tail.extend(parser.finish());
                }
                let mut terminal = false;
                for parsed in tail {
                    terminal |= send_event(&msg_tx, id, parsed);
                }
                if !terminal {
                    send_event(&msg_tx, id, EngineEvent::Finished);
                }
                return;
            }
        }
    }
}

/// Returns true when the event ends this stream.
fn send_event(msg_tx: &UnboundedSender<StreamMessage>, id: u64, event: EngineEvent) -> bool {
    let terminal = matches!(event, EngineEvent::Finished | EngineEvent::Failed { .. });
    let _ = msg_tx.send(StreamMessage {
        stream_id: id,
        event,
    });
    terminal
}

/// Makes sure a token is only sent as a header if it has no line breaks.
pub(crate) fn header_value_is_safe(value: &str) -> bool {
    !value.contains(['\r', '\n'])
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn tool_result_content_drops_an_attached_screenshot_from_text() {
        let output = serde_json::json!({
            "text": "app \"Canvas\" com.example.canvas",
            "screenshot": {"media_type": "image/png", "data": "ZmFrZQ=="}
        });
        assert_eq!(
            tool_result_content(true, &output, None),
            "app \"Canvas\" com.example.canvas"
        );
        let detail = serde_json::json!({
            "text": "no elements",
            "screenshot": {"media_type": "image/png", "data": "ZmFrZQ=="}
        });
        assert_eq!(tool_result_content(true, &detail, None), "no elements");
    }

    #[test]
    fn tool_result_content_keeps_strings_and_encodes_other_json() {
        assert_eq!(tool_result_content(true, &json!(null), None), "ok");
        assert_eq!(tool_result_content(true, &json!(""), None), "ok");
        assert_eq!(
            tool_result_content(
                false,
                &json!({"permission": "accessibility"}),
                Some("permission_missing")
            ),
            "error: permission_missing (permission=accessibility)"
        );
        assert_eq!(
            tool_result_content(true, &json!("#1 button Send"), None),
            "#1 button Send"
        );
        assert_eq!(
            tool_result_content(true, &json!({"path": "/tmp/a.png"}), None),
            r#"{"path":"/tmp/a.png"}"#
        );
        assert_eq!(
            tool_result_content(false, &json!(null), Some("denied")),
            "error: denied"
        );
        assert_eq!(tool_result_content(false, &json!(null), None), "error");
    }

    #[test]
    fn history_items_are_comparable_for_tests() {
        let item = HistoryItem::User {
            text: "hi".into(),
            context: TurnContext::default(),
        };
        assert_eq!(item.clone(), item);
    }
}
