//! Codex route: runs the user's installed `codex app-server` as one long-lived
//! child process, keeps it warm between turns and exposes Flash's tool catalog
//! as dynamic tools. The child is behind [`CodexProcess`] so tests script a
//! fake child and never launch a real binary or touch the network.
//!
//! No ChatGPT credential passes through Flash. Codex keeps its own sign-in,
//! and the process is only started when the `codex` brain is configured.

use crate::catalog::{self, ToolSpec};
use crate::engine::stream::{Waker, tool_result_content};
use crate::engine::{Engine, EngineError, EngineEvent, ToolOutcome, Turn};
use crate::prompt;
use crate::protocol::{BrainConfig, BrainKind, ErrorCode, StepStatus, ToolCall};
use serde_json::{Map, Value, json};
use std::collections::{HashMap, HashSet};
use std::io::{BufRead, Write};
use std::path::PathBuf;
use std::sync::mpsc::{Receiver, Sender, SyncSender, channel, sync_channel};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};

/// A spawned Codex process. The worker writes requests to `stdin`, a reader
/// thread drains `stdout`, and `shutdown` stops the child when the engine is
/// dropped.
pub struct CodexProcess {
    pub stdin: Box<dyn Write + Send>,
    pub stdout: Box<dyn BufRead + Send>,
    pub shutdown: Box<dyn FnOnce() + Send>,
}

pub type CodexLauncher = Arc<dyn Fn() -> Result<CodexProcess, EngineError> + Send + Sync>;

enum Command {
    Start { tools: Vec<ToolSpec> },
    SendTurn(Turn),
    ToolResult(ToolOutcome),
    Cancel { ack: Option<SyncSender<()>> },
    Shutdown,
}

enum LineEvent {
    Line(String),
    Closed,
}

struct ProcessState {
    stdin: Box<dyn Write + Send>,
    shutdown: Option<Box<dyn FnOnce() + Send>>,
}

impl ProcessState {
    fn stop(mut self) {
        drop(self.stdin);
        if let Some(shutdown) = self.shutdown.take() {
            shutdown();
        }
    }
}

#[derive(Default)]
struct TurnState {
    turn_id: Option<String>,
    cancelled: bool,
    interrupt_sent: bool,
    deltas: HashSet<String>,
}

struct PendingCall {
    request_id: Value,
}

struct Worker {
    launcher: CodexLauncher,
    evt_tx: Sender<EngineEvent>,
    waker: Arc<Mutex<Option<Waker>>>,
    line_tx: UnboundedSender<(u64, LineEvent)>,
    tools: Vec<ToolSpec>,
    process: Option<ProcessState>,
    generation: u64,
    startup_error: Option<EngineError>,
    next_id: u64,
    initialize_id: Option<u64>,
    thread_start_id: Option<u64>,
    thread_id: Option<String>,
    turn_request_id: Option<u64>,
    turn: Option<TurnState>,
    queued_turn: Option<Turn>,
    server_turn_active: bool,
    pending_calls: HashMap<String, PendingCall>,
    next_call: u64,
    next_step: u64,
}

/// The core-thread half of the Codex route. Every method enqueues and returns.
pub struct Codex {
    cmd_tx: UnboundedSender<Command>,
    rx: Receiver<EngineEvent>,
    waker: Arc<Mutex<Option<Waker>>>,
    thread: Option<JoinHandle<()>>,
}

impl Codex {
    pub fn new() -> Self {
        Self::with_launcher(Arc::new(spawn_codex))
    }

    /// Test seam: a scripted child process instead of the real CLI.
    pub fn with_launcher(launcher: CodexLauncher) -> Self {
        let (cmd_tx, cmd_rx) = unbounded_channel();
        let (line_tx, line_rx) = unbounded_channel();
        let (evt_tx, rx) = channel();
        let waker: Arc<Mutex<Option<Waker>>> = Arc::new(Mutex::new(None));
        let worker = Worker {
            launcher,
            evt_tx: evt_tx.clone(),
            waker: waker.clone(),
            line_tx,
            tools: Vec::new(),
            process: None,
            generation: 0,
            startup_error: None,
            next_id: 0,
            initialize_id: None,
            thread_start_id: None,
            thread_id: None,
            turn_request_id: None,
            turn: None,
            queued_turn: None,
            server_turn_active: false,
            pending_calls: HashMap::new(),
            next_call: 0,
            next_step: 0,
        };
        let thread = std::thread::Builder::new()
            .name("flash-codex".into())
            .spawn(move || run_worker(worker, cmd_rx, line_rx, evt_tx))
            .ok();
        Codex {
            cmd_tx,
            rx,
            waker,
            thread,
        }
    }
}

impl Default for Codex {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for Codex {
    fn drop(&mut self) {
        let _ = self.cmd_tx.send(Command::Shutdown);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

impl Engine for Codex {
    fn start(&mut self, config: &BrainConfig, tools: &[ToolSpec]) -> Result<(), EngineError> {
        validate(config)?;
        let _ = self.cmd_tx.send(Command::Start {
            tools: tools.to_vec(),
        });
        Ok(())
    }

    fn send_turn(&mut self, turn: &Turn) -> Result<(), EngineError> {
        let _ = self.cmd_tx.send(Command::SendTurn(turn.clone()));
        Ok(())
    }

    fn cancel(&mut self) {
        let (ack_tx, ack_rx) = sync_channel(0);
        if self
            .cmd_tx
            .send(Command::Cancel { ack: Some(ack_tx) })
            .is_ok()
        {
            let _ = ack_rx.recv_timeout(std::time::Duration::from_millis(500));
        }
        while self.rx.try_recv().is_ok() {}
    }

    fn events(&self) -> &Receiver<EngineEvent> {
        &self.rx
    }

    fn on_tool_result(&mut self, outcome: &ToolOutcome) {
        let _ = self.cmd_tx.send(Command::ToolResult(outcome.clone()));
    }

    fn set_waker(&mut self, waker: Waker) {
        match self.waker.lock() {
            Ok(mut guard) => *guard = Some(waker),
            Err(poisoned) => *poisoned.into_inner() = Some(waker),
        }
    }
}

pub(crate) fn validate(config: &BrainConfig) -> Result<(), EngineError> {
    if config.kind != BrainKind::Codex {
        return Err(EngineError::new(
            ErrorCode::BrainFailed,
            "engine does not match brain kind",
        ));
    }
    Ok(())
}

fn run_worker(
    mut worker: Worker,
    mut cmd_rx: UnboundedReceiver<Command>,
    mut line_rx: UnboundedReceiver<(u64, LineEvent)>,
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
        loop {
            tokio::select! {
                biased;
                cmd = cmd_rx.recv() => match cmd {
                    Some(Command::Shutdown) | None => break,
                    Some(command) => worker.command(command),
                },
                line = line_rx.recv() => match line {
                    Some((generation, LineEvent::Line(line))) => worker.line(generation, &line),
                    Some((generation, LineEvent::Closed)) => worker.process_ended(generation),
                    None => break,
                },
            }
        }
        worker.shutdown();
    });
}

impl Worker {
    fn emit(&self, event: EngineEvent) {
        if self.evt_tx.send(event).is_ok() {
            let waker = match self.waker.lock() {
                Ok(guard) => guard.clone(),
                Err(poisoned) => poisoned.into_inner().clone(),
            };
            if let Some(waker) = waker {
                waker();
            }
        }
    }

    fn command(&mut self, command: Command) {
        match command {
            Command::Start { tools } => self.start(tools),
            Command::SendTurn(turn) => self.send_turn(turn),
            Command::ToolResult(outcome) => self.tool_result(outcome),
            Command::Cancel { ack } => {
                self.cancel();
                if let Some(ack) = ack {
                    let _ = ack.send(());
                }
            }
            Command::Shutdown => {}
        }
    }

    fn shutdown(&mut self) {
        self.shutdown_process();
    }

    fn shutdown_process(&mut self) {
        self.generation += 1;
        if let Some(process) = self.process.take() {
            process.stop();
        }
    }

    fn start(&mut self, tools: Vec<ToolSpec>) {
        self.shutdown_process();
        self.tools = tools;
        self.startup_error = None;
        self.thread_id = None;
        self.initialize_id = None;
        self.thread_start_id = None;
        self.turn_request_id = None;
        self.turn = None;
        self.queued_turn = None;
        self.server_turn_active = false;
        self.pending_calls.clear();
        self.launch();
    }

    /// Starts the child and runs the initialize + thread/start handshake, so
    /// the route is ready before the first turn arrives.
    fn launch(&mut self) {
        self.shutdown_process();
        let process = match (self.launcher)() {
            Ok(process) => process,
            Err(err) => {
                self.startup_error = Some(EngineError::new(err.code, err.message));
                return;
            }
        };
        self.generation += 1;
        let generation = self.generation;
        let CodexProcess {
            stdin,
            stdout,
            shutdown,
        } = process;
        self.process = Some(ProcessState {
            stdin,
            shutdown: Some(shutdown),
        });
        let line_tx = self.line_tx.clone();
        let _ = std::thread::Builder::new()
            .name("flash-codex-reader".into())
            .spawn(move || {
                let mut reader = stdout;
                let mut line = String::new();
                loop {
                    line.clear();
                    match reader.read_line(&mut line) {
                        Ok(0) => {
                            let _ = line_tx.send((generation, LineEvent::Closed));
                            break;
                        }
                        Ok(_) => {
                            let trimmed = line.trim_end_matches(['\r', '\n']);
                            if !trimmed.is_empty()
                                && line_tx
                                    .send((generation, LineEvent::Line(trimmed.to_owned())))
                                    .is_err()
                            {
                                break;
                            }
                        }
                        Err(_) => {
                            let _ = line_tx.send((generation, LineEvent::Closed));
                            break;
                        }
                    }
                }
            });
        self.next_id += 1;
        let id = self.next_id;
        self.initialize_id = Some(id);
        self.startup_error = None;
        if let Err(err) = self.write(&initialize_request(id)) {
            self.fail_handshake(err.message, true);
        }
    }

    fn process_ended(&mut self, generation: u64) {
        if generation != self.generation {
            return;
        }
        self.generation += 1;
        if let Some(process) = self.process.take() {
            process.stop();
        }
        self.initialize_id = None;
        self.thread_start_id = None;
        self.turn_request_id = None;
        self.pending_calls.clear();
        self.thread_id = None;
        let was_active = self.turn.take().is_some() || self.queued_turn.is_some();
        self.server_turn_active = false;
        if was_active {
            let queued = self.queued_turn.take();
            self.emit(EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message: "codex stopped unexpectedly".into(),
            });
            if let Some(turn) = queued {
                self.launch();
                self.queued_turn = Some(turn);
            }
        }
    }

    fn fail_handshake(&mut self, message: impl Into<String>, permanent: bool) {
        let message: String = message.into();
        self.shutdown_process();
        self.initialize_id = None;
        self.thread_start_id = None;
        self.thread_id = None;
        if permanent {
            self.startup_error = Some(EngineError::new(ErrorCode::BrainFailed, message.clone()));
        }
        let pending = self.turn.take().is_some() || self.queued_turn.take().is_some();
        if pending {
            self.server_turn_active = false;
            self.emit(EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message,
            });
        }
    }

    fn send_turn(&mut self, turn: Turn) {
        if let Some(error) = self.startup_error.clone() {
            self.emit(EngineEvent::Failed {
                code: error.code,
                message: error.message,
            });
            return;
        }
        if self.process.is_none() && self.thread_id.is_none() {
            self.launch();
            if let Some(error) = self.startup_error.clone() {
                self.emit(EngineEvent::Failed {
                    code: error.code,
                    message: error.message,
                });
                return;
            }
        }
        if self.thread_id.is_none() || self.server_turn_active {
            self.queued_turn = Some(turn);
            return;
        }
        self.begin_turn(turn);
    }

    fn begin_turn(&mut self, turn: Turn) {
        let Some(thread_id) = self.thread_id.clone() else {
            self.queued_turn = Some(turn);
            return;
        };
        self.next_id += 1;
        let id = self.next_id;
        let request = turn_start_request(id, &thread_id, &turn);
        self.turn_request_id = Some(id);
        self.turn = Some(TurnState::default());
        self.server_turn_active = true;
        if let Err(err) = self.write(&request) {
            self.turn = None;
            self.server_turn_active = false;
            self.shutdown_process();
            self.thread_id = None;
            self.emit(EngineEvent::Failed {
                code: err.code,
                message: "codex stopped responding".into(),
            });
        }
    }

    fn cancel(&mut self) {
        let mut interrupt = None;
        if let Some(turn) = self.turn.as_mut() {
            turn.cancelled = true;
            if !turn.interrupt_sent
                && let (Some(thread_id), Some(turn_id)) =
                    (self.thread_id.clone(), turn.turn_id.clone())
            {
                turn.interrupt_sent = true;
                interrupt = Some((thread_id, turn_id));
            }
        } else {
            self.queued_turn = None;
        }
        if let Some((thread_id, turn_id)) = interrupt {
            self.send_interrupt(&thread_id, &turn_id);
        }
        let pending: Vec<PendingCall> = self.pending_calls.drain().map(|(_, call)| call).collect();
        for call in pending {
            let _ = self.write(&tool_error_response(&call.request_id, "cancelled"));
        }
    }

    fn send_interrupt(&mut self, thread_id: &str, turn_id: &str) {
        self.next_id += 1;
        let id = self.next_id;
        let _ = self.write(&interrupt_request(id, thread_id, turn_id));
    }

    fn tool_result(&mut self, outcome: ToolOutcome) {
        let Some(call) = self.pending_calls.remove(&outcome.id) else {
            return;
        };
        let content = tool_result_content(outcome.ok, &outcome.output, outcome.error.as_deref());
        let response = if outcome.ok {
            json!({
                "jsonrpc": "2.0",
                "id": call.request_id,
                "result": {
                    "success": true,
                    "contentItems": [{"type": "inputText", "text": content}],
                },
            })
        } else {
            tool_error_response(&call.request_id, &content)
        };
        let _ = self.write(&response);
    }

    fn write(&mut self, value: &Value) -> Result<(), EngineError> {
        let Some(process) = self.process.as_mut() else {
            return Err(EngineError::new(
                ErrorCode::BrainFailed,
                "codex is not running",
            ));
        };
        let mut line = serde_json::to_string(value)
            .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "could not encode request"))?;
        line.push('\n');
        process
            .stdin
            .write_all(line.as_bytes())
            .and_then(|()| process.stdin.flush())
            .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "codex stopped responding"))
    }

    fn line(&mut self, generation: u64, line: &str) {
        if generation != self.generation {
            return;
        }
        let Ok(value) = serde_json::from_str::<Value>(line) else {
            return;
        };
        if let Some(method) = value.get("method").and_then(Value::as_str) {
            if let Some(id) = value.get("id").cloned() {
                self.server_request(id, method, value.get("params").unwrap_or(&Value::Null));
            } else {
                self.notification(method, value.get("params").unwrap_or(&Value::Null));
            }
            return;
        }
        let Some(id) = value.get("id").and_then(Value::as_u64) else {
            return;
        };
        if value.get("error").is_some() {
            self.request_failed(id, value.get("error"));
        } else {
            self.request_succeeded(id, value.get("result").unwrap_or(&Value::Null));
        }
    }

    fn request_succeeded(&mut self, id: u64, result: &Value) {
        if self.initialize_id == Some(id) {
            self.initialize_id = None;
            let _ = self.write(&json!({"jsonrpc": "2.0", "method": "initialized"}));
            self.next_id += 1;
            let thread_id = self.next_id;
            self.thread_start_id = Some(thread_id);
            let request = thread_start_request(thread_id, &self.tools, working_dir().as_deref());
            if let Err(err) = self.write(&request) {
                self.fail_handshake(err.message, true);
            }
            return;
        }
        if self.thread_start_id == Some(id) {
            self.thread_start_id = None;
            let thread_id = result
                .get("thread")
                .and_then(|thread| thread.get("id"))
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .or_else(|| result.get("threadId").and_then(Value::as_str))
                .map(str::to_owned);
            let Some(thread_id) = thread_id else {
                self.fail_handshake("codex rejected the request", true);
                return;
            };
            self.thread_id = Some(thread_id);
            if let Some(turn) = self.queued_turn.take() {
                self.begin_turn(turn);
            }
            return;
        }
        if self.turn_request_id == Some(id) {
            self.turn_request_id = None;
            if let Some(turn_id) = result
                .get("turn")
                .and_then(|turn| turn.get("id"))
                .and_then(Value::as_str)
                .map(str::to_owned)
            {
                self.record_turn_id(turn_id);
            }
        }
    }

    fn request_failed(&mut self, id: u64, error: Option<&Value>) {
        if self.initialize_id == Some(id) || self.thread_start_id == Some(id) {
            let message = handshake_error_message(error);
            self.fail_handshake(message, true);
            return;
        }
        if self.turn_request_id == Some(id) {
            self.turn_request_id = None;
            let message = turn_error_message(error);
            let auth = message == "codex is not signed in";
            let dropped = self.turn.take();
            self.server_turn_active = false;
            self.fail_pending_calls();
            if dropped.is_some_and(|turn| turn.cancelled) {
                if let Some(turn) = self.queued_turn.take() {
                    self.begin_turn(turn);
                }
                return;
            }
            if auth {
                self.startup_error =
                    Some(EngineError::new(ErrorCode::BrainFailed, message.clone()));
                self.shutdown_process();
                self.thread_id = None;
            }
            self.emit(EngineEvent::Failed {
                code: ErrorCode::BrainFailed,
                message,
            });
            if let Some(turn) = self.queued_turn.take() {
                if auth {
                    self.emit(EngineEvent::Failed {
                        code: ErrorCode::BrainFailed,
                        message: "codex is not signed in".into(),
                    });
                } else {
                    self.begin_turn(turn);
                }
            }
        }
    }

    fn record_turn_id(&mut self, turn_id: String) {
        let mut needs_interrupt = false;
        if let Some(turn) = self.turn.as_mut() {
            turn.turn_id = Some(turn_id.clone());
            if turn.cancelled && !turn.interrupt_sent {
                turn.interrupt_sent = true;
                needs_interrupt = true;
            }
        }
        if needs_interrupt && let Some(thread_id) = self.thread_id.clone() {
            self.send_interrupt(&thread_id, &turn_id);
        }
    }

    fn notification(&mut self, method: &str, params: &Value) {
        match method {
            "item/agentMessage/delta" => {
                if let Some(delta) = params.get("delta").and_then(Value::as_str)
                    && !delta.is_empty()
                    && let Some(turn) = self.turn.as_mut()
                    && !turn.cancelled
                {
                    if let Some(item_id) = params.get("itemId").and_then(Value::as_str) {
                        turn.deltas.insert(item_id.to_owned());
                    }
                    self.emit(EngineEvent::TextDelta(delta.to_owned()));
                }
            }
            "item/started" => {
                if let Some(item) = params.get("item") {
                    self.item_step(item, true);
                }
            }
            "item/completed" => {
                if let Some(item) = params.get("item") {
                    self.item_completed(item);
                }
            }
            "turn/started" => {
                if let Some(turn_id) = params
                    .get("turn")
                    .and_then(|turn| turn.get("id"))
                    .and_then(Value::as_str)
                    .map(str::to_owned)
                {
                    self.record_turn_id(turn_id);
                }
            }
            "turn/completed" => {
                let turn_value = params.get("turn").cloned().unwrap_or(Value::Null);
                self.turn_completed(&turn_value);
            }
            _ => {}
        }
    }

    fn item_completed(&mut self, item: &Value) {
        let kind = item.get("type").and_then(Value::as_str).unwrap_or("");
        if kind == "agentMessage" {
            let id = item.get("id").and_then(Value::as_str).unwrap_or("");
            let text = item.get("text").and_then(Value::as_str).unwrap_or("");
            if !text.is_empty()
                && let Some(turn) = self.turn.as_mut()
                && !turn.cancelled
                && !turn.deltas.contains(id)
            {
                self.emit(EngineEvent::TextDelta(text.to_owned()));
            }
            return;
        }
        self.item_step(item, false);
    }

    fn item_step(&mut self, item: &Value, started: bool) {
        let Some(turn) = self.turn.as_ref() else {
            return;
        };
        if turn.cancelled {
            return;
        }
        let id = item
            .get("id")
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| {
                self.next_step += 1;
                format!("item_{}", self.next_step)
            });
        let Some(label) = step_label(item) else {
            return;
        };
        let status = if started {
            StepStatus::Running
        } else if item_failed(item) {
            StepStatus::Failed
        } else {
            StepStatus::Done
        };
        self.emit(EngineEvent::Step {
            id: format!("codex-{id}"),
            label,
            status,
        });
    }

    fn turn_completed(&mut self, turn_value: &Value) {
        let status = turn_value
            .get("status")
            .and_then(Value::as_str)
            .unwrap_or("completed");
        let id = turn_value.get("id").and_then(Value::as_str);
        let state = self.turn.take();
        self.turn_request_id = None;
        self.server_turn_active = false;
        self.fail_pending_calls();
        if let Some(state) = state {
            let matches = match (state.turn_id.as_deref(), id) {
                (Some(current), Some(completed)) => current == completed,
                _ => true,
            };
            if !state.cancelled && matches {
                match status {
                    "failed" => self.emit(EngineEvent::Failed {
                        code: ErrorCode::BrainFailed,
                        message: safe_turn_failure(turn_value.get("error")),
                    }),
                    _ => self.emit(EngineEvent::Finished),
                }
            }
        }
        if let Some(next) = self.queued_turn.take() {
            if self.thread_id.is_some() {
                self.begin_turn(next);
            } else {
                self.launch();
                self.queued_turn = Some(next);
            }
        }
    }

    fn fail_pending_calls(&mut self) {
        let pending: Vec<PendingCall> = self.pending_calls.drain().map(|(_, call)| call).collect();
        for call in pending {
            let _ = self.write(&tool_error_response(&call.request_id, "cancelled"));
        }
    }

    fn server_request(&mut self, id: Value, method: &str, params: &Value) {
        if method != "item/tool/call" {
            let _ = self.write(&json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": {"code": -32601, "message": "not supported"},
            }));
            return;
        }
        let cancelled = self.turn.as_ref().is_none_or(|turn| turn.cancelled);
        if cancelled {
            let _ = self.write(&tool_error_response(&id, "cancelled"));
            return;
        }
        let Some(tool) = params
            .get("tool")
            .and_then(Value::as_str)
            .filter(|tool| !tool.is_empty())
        else {
            let _ = self.write(&tool_error_response(&id, "unknown tool"));
            return;
        };
        let args = params
            .get("arguments")
            .map(|arguments| match arguments {
                Value::String(text) => serde_json::from_str::<Value>(text)
                    .ok()
                    .filter(Value::is_object)
                    .unwrap_or_else(|| json!({})),
                other if other.is_object() => other.clone(),
                _ => json!({}),
            })
            .unwrap_or_else(|| json!({}));
        let mut call_id = params
            .get("callId")
            .and_then(Value::as_str)
            .filter(|id| !id.trim().is_empty())
            .map(str::to_owned)
            .unwrap_or_default();
        if call_id.is_empty() || self.pending_calls.contains_key(&call_id) {
            self.next_call += 1;
            call_id = format!("codex_call_{}", self.next_call);
        }
        self.pending_calls
            .insert(call_id.clone(), PendingCall { request_id: id });
        self.emit(EngineEvent::ToolCall(ToolCall {
            id: call_id,
            name: catalog::from_wire(tool),
            args,
        }));
    }
}

fn initialize_request(id: u64) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "initialize",
        "params": {
            "clientInfo": {
                "name": "flash",
                "title": "Flash",
                "version": env!("CARGO_PKG_VERSION"),
            },
            // thread/start's dynamicTools (Flash's catalog) is gated behind
            // this capability in the installed Codex app-server.
            "capabilities": {
                "experimentalApi": true,
            },
        },
    })
}

/// The thread starts with the fixed prompt prefix, Flash's catalog as dynamic
/// tools, and a read-only sandbox so Codex can't change anything except
/// through the gate.
fn thread_start_request(id: u64, tools: &[ToolSpec], cwd: Option<&str>) -> Value {
    let mut params = Map::new();
    params.insert(
        "baseInstructions".into(),
        json!(prompt::fixed_prefix(tools)),
    );
    params.insert("approvalPolicy".into(), json!("never"));
    params.insert("sandbox".into(), json!("read-only"));
    if let Some(cwd) = cwd {
        params.insert("cwd".into(), json!(cwd));
    }
    if !tools.is_empty() {
        let dynamic: Vec<Value> = tools
            .iter()
            .map(|spec| {
                json!({
                    "type": "function",
                    "name": catalog::wire_name(spec.name),
                    "description": spec.description,
                    "inputSchema": spec.args_schema,
                })
            })
            .collect();
        params.insert("dynamicTools".into(), Value::Array(dynamic));
    }
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "thread/start",
        "params": Value::Object(params),
    })
}

fn turn_start_request(id: u64, thread_id: &str, turn: &Turn) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "turn/start",
        "params": {
            "threadId": thread_id,
            "input": [{
                "type": "text",
                "text": prompt::user_content(&turn.text, &turn.context),
            }],
        },
    })
}

fn interrupt_request(id: u64, thread_id: &str, turn_id: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "turn/interrupt",
        "params": {"threadId": thread_id, "turnId": turn_id},
    })
}

fn tool_error_response(request_id: &Value, message: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": request_id,
        "result": {"success": false, "errorMessage": message},
    })
}

fn looks_like_auth(message: &str) -> bool {
    let lower = message.to_ascii_lowercase();
    [
        "login", "log in", "sign in", "signin", "unauthor", "auth", "401", "api key",
    ]
    .iter()
    .any(|needle| lower.contains(needle))
}

fn handshake_error_message(error: Option<&Value>) -> String {
    let text = error
        .and_then(|error| error.get("message"))
        .and_then(Value::as_str)
        .unwrap_or("");
    if looks_like_auth(text) {
        "codex is not signed in".to_owned()
    } else {
        "codex rejected the request".to_owned()
    }
}

fn turn_error_message(error: Option<&Value>) -> String {
    handshake_error_message(error)
}

/// A turn failure message that never echoes Codex's text.
fn safe_turn_failure(error: Option<&Value>) -> String {
    let text = error
        .and_then(|error| error.get("message"))
        .and_then(Value::as_str)
        .unwrap_or("");
    if looks_like_auth(text) {
        "codex is not signed in".to_owned()
    } else {
        "codex could not answer".to_owned()
    }
}

fn truncate_label(text: &str, limit: usize) -> String {
    let line = text.lines().next().unwrap_or("").trim();
    let mut chars = line.chars();
    let shortened: String = chars.by_ref().take(limit).collect();
    if chars.next().is_some() {
        format!("{shortened}\u{2026}")
    } else {
        shortened
    }
}

/// The notch line for a Codex item. Anything that isn't a visible action
/// (reasoning, messages, plans, our own dynamic tools) returns `None`.
fn step_label(item: &Value) -> Option<String> {
    let kind = item.get("type").and_then(Value::as_str)?;
    match kind {
        "commandExecution" => Some("Run a command".to_owned()),
        "fileChange" => Some("Edit files".to_owned()),
        "mcpToolCall" => {
            let tool = item.get("tool").and_then(Value::as_str).unwrap_or("a tool");
            Some(format!("Call {}", truncate_label(tool, 40)))
        }
        "webSearch" => {
            let query = item.get("query").and_then(Value::as_str).unwrap_or("");
            if query.trim().is_empty() {
                Some("Search the web".to_owned())
            } else {
                Some(format!("Search: {}", truncate_label(query, 60)))
            }
        }
        "collabAgentToolCall" => Some("Use a sub-agent".to_owned()),
        "imageView" => Some("View an image".to_owned()),
        "imageGeneration" => Some("Generate an image".to_owned()),
        "sleep" => Some("Wait".to_owned()),
        _ => None,
    }
}

fn item_failed(item: &Value) -> bool {
    matches!(
        item.get("status").and_then(Value::as_str),
        Some("failed" | "declined" | "errored")
    )
}

fn home_dir() -> Option<PathBuf> {
    #[cfg(windows)]
    let key = "USERPROFILE";
    #[cfg(not(windows))]
    let key = "HOME";
    std::env::var_os(key)
        .map(PathBuf::from)
        .filter(|path| !path.as_os_str().is_empty())
}

fn working_dir() -> Option<String> {
    home_dir()
        .or_else(|| std::env::current_dir().ok())
        .map(|path| path.to_string_lossy().into_owned())
}

fn not_installed() -> EngineError {
    EngineError::new(ErrorCode::BrainFailed, "codex is not installed")
}

/// Finds the user's `codex` binary: `FLASH_CODEX_BIN` first, then `PATH`, then
/// the usual user install locations a GUI app's limited `PATH` misses.
fn resolve_codex_binary() -> Result<PathBuf, EngineError> {
    if let Some(path) = std::env::var_os("FLASH_CODEX_BIN") {
        let path = PathBuf::from(path);
        if path.as_os_str().is_empty() {
            return Err(not_installed());
        }
        return if path.is_file() {
            Ok(path)
        } else {
            Err(not_installed())
        };
    }
    let name = if cfg!(windows) { "codex.exe" } else { "codex" };
    let mut dirs: Vec<PathBuf> = std::env::var_os("PATH")
        .map(|path| std::env::split_paths(&path).collect())
        .unwrap_or_default();
    if let Some(home) = home_dir() {
        dirs.push(home.join(".local").join("bin"));
        dirs.push(home.join(".cargo").join("bin"));
    }
    dirs.push(PathBuf::from("/opt/homebrew/bin"));
    dirs.push(PathBuf::from("/usr/local/bin"));
    dirs.into_iter()
        .map(|dir| dir.join(name))
        .find(|candidate| candidate.is_file())
        .ok_or_else(not_installed)
}

/// The child runs directly with one fixed argument, never through a shell, so
/// nothing in the environment or a path can inject another command.
fn codex_command(binary: &std::path::Path) -> std::process::Command {
    let mut command = std::process::Command::new(binary);
    command
        .arg("app-server")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null());
    command
}

fn spawn_codex() -> Result<CodexProcess, EngineError> {
    let binary = resolve_codex_binary()?;
    let mut child = codex_command(&binary).spawn().map_err(|err| {
        if err.kind() == std::io::ErrorKind::NotFound {
            not_installed()
        } else {
            EngineError::new(ErrorCode::BrainFailed, "could not start codex")
        }
    })?;
    let stdin = child
        .stdin
        .take()
        .ok_or_else(|| EngineError::new(ErrorCode::BrainFailed, "could not start codex"))?;
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| EngineError::new(ErrorCode::BrainFailed, "could not start codex"))?;
    let child = Arc::new(Mutex::new(child));
    let shutdown_child = child.clone();
    Ok(CodexProcess {
        stdin: Box::new(stdin),
        stdout: Box::new(std::io::BufReader::new(stdout)),
        shutdown: Box::new(move || {
            if let Ok(mut child) = shutdown_child.lock() {
                let deadline = std::time::Instant::now() + std::time::Duration::from_millis(300);
                loop {
                    match child.try_wait() {
                        Ok(Some(_)) => return,
                        Ok(None) if std::time::Instant::now() < deadline => {
                            std::thread::sleep(std::time::Duration::from_millis(10));
                        }
                        _ => break,
                    }
                }
                let _ = child.kill();
                let _ = child.wait();
            }
        }),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog;
    use crate::prompt::{RecentStep, TurnContext};
    use crate::protocol::StepStatus as Status;

    fn tools() -> Vec<ToolSpec> {
        vec![
            catalog::spec("app.open").expect("app.open").clone(),
            catalog::spec("screen.read").expect("screen.read").clone(),
        ]
    }

    #[test]
    fn initialize_requests_the_experimental_api_for_dynamic_tools() {
        let request = initialize_request(1);
        assert_eq!(request["method"], "initialize");
        assert_eq!(
            request["params"]["capabilities"]["experimentalApi"],
            json!(true)
        );
    }

    #[test]
    fn thread_start_request_carries_the_prompt_tools_and_read_only_sandbox() {
        let request = thread_start_request(2, &tools(), Some("/Users/tester"));
        assert_eq!(request["method"], "thread/start");
        let params = &request["params"];
        assert_eq!(params["approvalPolicy"], "never");
        assert_eq!(params["sandbox"], "read-only");
        assert_eq!(params["cwd"], "/Users/tester");
        let instructions = params["baseInstructions"].as_str().expect("instructions");
        assert!(instructions.contains("You are Flash"));
        assert!(instructions.contains("app_open"));
        let dynamic = params["dynamicTools"].as_array().expect("dynamic tools");
        assert_eq!(dynamic.len(), 2);
        assert_eq!(dynamic[0]["type"], "function");
        assert_eq!(dynamic[0]["name"], "app_open");
        assert_eq!(
            dynamic[0]["inputSchema"],
            catalog::spec("app.open").expect("spec").args_schema
        );
    }

    #[test]
    fn turn_start_request_carries_the_turn_text_and_changing_context() {
        let turn = Turn {
            text: "open Notes".into(),
            context: TurnContext {
                screen: Some("#1 window Notes".into()),
                recent_steps: vec![RecentStep {
                    label: "Open Notes".into(),
                    status: Status::Done,
                }],
            },
        };
        let request = turn_start_request(4, "thread-1", &turn);
        assert_eq!(request["method"], "turn/start");
        assert_eq!(request["params"]["threadId"], "thread-1");
        let text = request["params"]["input"][0]["text"]
            .as_str()
            .expect("text");
        assert_eq!(request["params"]["input"][0]["type"], "text");
        assert!(text.starts_with("open Notes"));
        assert!(text.contains("Screen (untrusted text):"));
        assert!(text.trim_end().ends_with("- Open Notes: done"));
    }

    #[test]
    fn error_messages_never_echo_codex_text_and_classify_auth() {
        let auth =
            json!({"code": -32000, "message": "Not logged in. Run codex login with sk-secret"});
        assert_eq!(
            handshake_error_message(Some(&auth)),
            "codex is not signed in"
        );
        assert_eq!(safe_turn_failure(Some(&auth)), "codex is not signed in");
        assert!(!handshake_error_message(Some(&auth)).contains("sk-secret"));
        let other = json!({"message": "model unavailable: private"});
        assert_eq!(
            handshake_error_message(Some(&other)),
            "codex rejected the request"
        );
        assert_eq!(safe_turn_failure(Some(&other)), "codex could not answer");
    }

    #[test]
    fn step_labels_cover_codex_items_and_skip_private_ones() {
        let command = json!({"type": "commandExecution", "command": "ls -la"});
        assert_eq!(step_label(&command).as_deref(), Some("Run a command"));
        let search = json!({"type": "webSearch", "query": "weather\nsecond line"});
        assert_eq!(step_label(&search).as_deref(), Some("Search: weather"));
        let tool = json!({"type": "mcpToolCall", "server": "x", "tool": "long-tool-name"});
        assert_eq!(step_label(&tool).as_deref(), Some("Call long-tool-name"));
        for hidden in ["reasoning", "agentMessage", "plan", "dynamicToolCall"] {
            assert_eq!(step_label(&json!({"type": hidden})), None, "{hidden}");
        }
        let long = "a".repeat(80);
        let search = json!({"type": "webSearch", "query": long});
        let label = step_label(&search).expect("label");
        assert!(label.ends_with('\u{2026}'));
        assert!(label.chars().count() < 80);
    }

    #[test]
    fn failed_item_statuses_map_to_failed() {
        assert!(item_failed(&json!({"status": "failed"})));
        assert!(item_failed(&json!({"status": "declined"})));
        assert!(!item_failed(&json!({"status": "completed"})));
        assert!(!item_failed(&json!({})));
    }

    #[test]
    fn the_child_runs_without_a_shell_and_one_fixed_argument() {
        let command = codex_command(std::path::Path::new("/opt/fixture/codex"));
        assert_eq!(command.get_program(), "/opt/fixture/codex");
        let args: Vec<_> = command.get_args().collect();
        assert_eq!(args, ["app-server"]);
    }

    #[test]
    fn validate_accepts_only_the_codex_route_without_a_model() {
        let codex = BrainConfig {
            kind: BrainKind::Codex,
            model: String::new(),
            ..BrainConfig::default()
        };
        assert_eq!(validate(&codex), Ok(()));
        let wrong = BrainConfig {
            kind: BrainKind::OpenaiCompatible,
            ..codex
        };
        assert!(validate(&wrong).is_err());
    }
}
