//! The shared worker behind the live engines: one WebSocket per session, a
//! long-lived receive loop, microphone and frame input, tool-result
//! continuation, cancellation and a clean close.
//!
//! The provider-specific wire shapes live behind [`LiveProtocol`]; this module
//! owns the parts both live routes share, so tool calls, the gate and the
//! session see the same flow on either one.

use crate::catalog::ToolSpec;
use crate::engine::stream::Waker;
use crate::engine::ws::{ConnectFuture, Connector, Socket, WsMessage, WsRequest};
use crate::engine::{EngineError, EngineEvent, ToolOutcome, Turn};
use crate::protocol::{BrainConfig, ErrorCode};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde_json::Value;
use std::collections::VecDeque;
use std::sync::mpsc::{Receiver, Sender, SyncSender, channel, sync_channel};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};

/// Tuning for one live worker. Defaults are the production values; tests
/// shorten the timers.
#[derive(Debug, Clone)]
pub struct LiveOptions {
    pub connect_timeout: Duration,
    /// How long one WebSocket write may take before the connection is failed.
    pub send_timeout: Duration,
    /// How long a stop waits for the close frame to leave the socket.
    pub close_timeout: Duration,
}

impl Default for LiveOptions {
    fn default() -> Self {
        LiveOptions {
            connect_timeout: Duration::from_secs(15),
            send_timeout: Duration::from_secs(2),
            close_timeout: Duration::from_millis(300),
        }
    }
}

/// One live provider's wire protocol: connection, setup, input framing, tool
/// results, cancellation and server-event parsing.
pub(crate) trait LiveProtocol: Send + 'static {
    /// Clear per-session state before a new connection.
    fn reset(&mut self) {}
    /// The WebSocket opening handshake, with keys in headers.
    fn request(&self, config: &BrainConfig, tools: &[ToolSpec]) -> Result<WsRequest, EngineError>;
    /// Messages sent first on every connection (`session.update` or `setup`).
    fn setup(&mut self, config: &BrainConfig, tools: &[ToolSpec]) -> Vec<Value>;
    /// Input audio rate the provider documents; microphone audio is resampled
    /// to this rate when it arrives at another one.
    fn input_rate(&self) -> u32;
    /// One base64 PCM16 microphone chunk at [`Self::input_rate`].
    fn audio(&mut self, pcm16_base64: &str) -> Vec<Value>;
    /// A typed user turn.
    fn text(&mut self, turn: &Turn) -> Vec<Value>;
    /// An optional screen frame; `None` when the route doesn't take video.
    fn frame(&mut self, _jpeg: &str, _width: u32, _height: u32) -> Option<Value> {
        None
    }
    /// Messages that hand all pending tool results back to the model.
    fn tool_results(&mut self, outcomes: &[ToolOutcome]) -> Vec<Value>;
    /// Messages that stop the response in progress and drop its pending work.
    fn cancel(&mut self) -> Vec<Value>;
    /// Consumes one server text message into engine events.
    fn server(&mut self, text: &str) -> Vec<EngineEvent>;
    /// True once the provider has acknowledged setup and takes input.
    fn ready(&self) -> bool {
        true
    }
}

enum Command {
    Start {
        config: BrainConfig,
        tools: Vec<ToolSpec>,
    },
    Audio {
        pcm16: String,
        rate: u32,
    },
    Turn(Turn),
    Frame {
        jpeg: String,
        width: u32,
        height: u32,
    },
    ToolResult(ToolOutcome),
    Cancel {
        ack: Option<SyncSender<()>>,
    },
    Shutdown,
}

enum Input {
    Audio {
        pcm16: String,
        rate: u32,
    },
    Turn(Turn),
    Frame {
        jpeg: String,
        width: u32,
        height: u32,
    },
}

/// Input that arrives before setup completes waits in this queue. A 15 s
/// connect at 10 microphone chunks a second stays far below the cap.
const MAX_BUFFERED_INPUT: usize = 1024;

struct PendingCall {
    id: String,
    outcome: Option<ToolOutcome>,
}

type SharedWaker = Arc<Mutex<Option<Waker>>>;

/// The core-thread half of a live engine. Every method enqueues and returns.
pub(crate) struct LiveWorker {
    cmd_tx: UnboundedSender<Command>,
    rx: Receiver<EngineEvent>,
    waker: SharedWaker,
    thread: Option<JoinHandle<()>>,
}

impl LiveWorker {
    pub(crate) fn new(
        protocol: Box<dyn LiveProtocol>,
        connector: Arc<dyn Connector>,
        options: LiveOptions,
    ) -> Self {
        let (cmd_tx, cmd_rx) = unbounded_channel();
        let (evt_tx, rx) = channel();
        let waker: SharedWaker = Arc::new(Mutex::new(None));
        let runtime = Runtime {
            protocol,
            connector,
            options,
            setup: Vec::new(),
            pending: Vec::new(),
            buffered: VecDeque::new(),
            reported_failure: false,
            next_call_id: 0,
        };
        let waker_thread = waker.clone();
        let thread = std::thread::Builder::new()
            .name("flash-live".into())
            .spawn(move || run_live(runtime, cmd_rx, evt_tx, waker_thread))
            .ok();
        LiveWorker {
            cmd_tx,
            rx,
            waker,
            thread,
        }
    }

    pub(crate) fn start(&self, config: BrainConfig, tools: Vec<ToolSpec>) {
        let _ = self.cmd_tx.send(Command::Start { config, tools });
    }

    pub(crate) fn audio(&self, pcm16: String, rate: u32) {
        let _ = self.cmd_tx.send(Command::Audio { pcm16, rate });
    }

    pub(crate) fn send_turn(&self, turn: Turn) {
        let _ = self.cmd_tx.send(Command::Turn(turn));
    }

    pub(crate) fn frame(&self, jpeg: String, width: u32, height: u32) {
        let _ = self.cmd_tx.send(Command::Frame {
            jpeg,
            width,
            height,
        });
    }

    pub(crate) fn tool_result(&self, outcome: ToolOutcome) {
        let _ = self.cmd_tx.send(Command::ToolResult(outcome));
    }

    /// Stops the response in progress and discards its events. Waits briefly
    /// for the worker to acknowledge, so no stale event leaks into the next
    /// turn; the connection and conversation stay open.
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

impl Drop for LiveWorker {
    fn drop(&mut self) {
        let _ = self.cmd_tx.send(Command::Shutdown);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

struct Runtime {
    protocol: Box<dyn LiveProtocol>,
    connector: Arc<dyn Connector>,
    options: LiveOptions,
    setup: Vec<Value>,
    pending: Vec<PendingCall>,
    buffered: VecDeque<Input>,
    reported_failure: bool,
    next_call_id: u64,
}

enum Next {
    Command(Option<Command>),
    Connected(Result<Box<dyn Socket>, EngineError>),
    Message(Option<Result<WsMessage, EngineError>>),
}

fn run_live(
    mut runtime: Runtime,
    mut cmd_rx: UnboundedReceiver<Command>,
    evt_tx: Sender<EngineEvent>,
    waker: SharedWaker,
) {
    let built = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build();
    let Ok(rt) = built else {
        let _ = evt_tx.send(EngineEvent::Failed {
            code: ErrorCode::BrainFailed,
            message: "engine runtime unavailable".into(),
        });
        return;
    };
    rt.block_on(async move {
        let mut socket: Option<Box<dyn Socket>> = None;
        let mut connecting: Option<ConnectFuture> = None;
        loop {
            let next = if let Some(sock) = socket.as_mut() {
                tokio::select! {
                    biased;
                    cmd = cmd_rx.recv() => Next::Command(cmd),
                    msg = sock.recv() => Next::Message(msg),
                }
            } else if let Some(future) = connecting.as_mut() {
                tokio::select! {
                    biased;
                    cmd = cmd_rx.recv() => Next::Command(cmd),
                    result = future => Next::Connected(result),
                }
            } else {
                match cmd_rx.recv().await {
                    Some(command) => Next::Command(Some(command)),
                    None => break,
                }
            };
            match next {
                Next::Command(Some(Command::Shutdown)) | Next::Command(None) => {
                    close_socket(socket.take(), runtime.options.close_timeout).await;
                    break;
                }
                Next::Command(Some(command)) => {
                    runtime
                        .command(command, &mut socket, &mut connecting, &evt_tx, &waker)
                        .await;
                }
                Next::Connected(result) => {
                    connecting = None;
                    match result {
                        Ok(mut sock) => {
                            let setup = std::mem::take(&mut runtime.setup);
                            let mut failure = None;
                            let send_timeout = runtime.options.send_timeout;
                            for message in &setup {
                                if let Err(err) = send_json(&mut sock, message, send_timeout).await
                                {
                                    failure = Some(err);
                                    break;
                                }
                            }
                            match failure {
                                Some(err) => {
                                    close_socket(Some(sock), runtime.options.close_timeout).await;
                                    runtime.fail(&evt_tx, &waker, err.code, err.message);
                                }
                                None => {
                                    socket = Some(sock);
                                    runtime.flush_buffered(&mut socket, &evt_tx, &waker).await;
                                }
                            }
                        }
                        Err(err) => runtime.fail(&evt_tx, &waker, err.code, err.message),
                    }
                }
                Next::Message(message) => {
                    runtime.message(message, &mut socket, &evt_tx, &waker).await;
                }
            }
        }
        close_socket(socket.take(), runtime.options.close_timeout).await;
    });
}

impl Runtime {
    fn fail(
        &mut self,
        evt_tx: &Sender<EngineEvent>,
        waker: &SharedWaker,
        code: ErrorCode,
        message: String,
    ) {
        self.reported_failure = true;
        emit(evt_tx, waker, EngineEvent::Failed { code, message });
    }

    async fn command(
        &mut self,
        command: Command,
        socket: &mut Option<Box<dyn Socket>>,
        connecting: &mut Option<ConnectFuture>,
        evt_tx: &Sender<EngineEvent>,
        waker: &SharedWaker,
    ) {
        match command {
            Command::Start { config, tools } => {
                if let Some(old) = socket.take() {
                    close_socket(Some(old), self.options.close_timeout).await;
                }
                *connecting = None;
                self.protocol.reset();
                self.setup.clear();
                self.pending.clear();
                self.buffered.clear();
                self.reported_failure = false;
                match self.protocol.request(&config, &tools) {
                    Ok(request) => {
                        self.setup = self.protocol.setup(&config, &tools);
                        let connector = self.connector.clone();
                        let timeout = self.options.connect_timeout;
                        *connecting = Some(Box::pin(async move {
                            match tokio::time::timeout(timeout, connector.connect(request)).await {
                                Err(_) => Err(EngineError::new(
                                    ErrorCode::BrainTimeout,
                                    "connection timed out",
                                )),
                                Ok(result) => result,
                            }
                        }));
                    }
                    Err(err) => self.fail(evt_tx, waker, err.code, err.message),
                }
            }
            Command::Audio { pcm16, rate } => {
                if socket.is_some() && self.protocol.ready() {
                    self.send_audio(socket, &pcm16, rate, evt_tx, waker).await;
                } else if socket.is_some() || connecting.is_some() {
                    self.buffer(Input::Audio { pcm16, rate });
                }
            }
            Command::Turn(turn) => {
                if socket.is_some() && self.protocol.ready() {
                    let messages = self.protocol.text(&turn);
                    self.send_messages(socket, messages, evt_tx, waker).await;
                } else if socket.is_some() || connecting.is_some() {
                    self.buffer(Input::Turn(turn));
                }
            }
            Command::Frame {
                jpeg,
                width,
                height,
            } => {
                if socket.is_some() && self.protocol.ready() {
                    if let Some(message) = self.protocol.frame(&jpeg, width, height) {
                        self.send_messages(socket, vec![message], evt_tx, waker)
                            .await;
                    }
                } else if socket.is_some() || connecting.is_some() {
                    self.buffer(Input::Frame {
                        jpeg,
                        width,
                        height,
                    });
                }
            }
            Command::ToolResult(outcome) => {
                let Some(slot) = self
                    .pending
                    .iter_mut()
                    .find(|call| call.id == outcome.id && call.outcome.is_none())
                else {
                    return;
                };
                slot.outcome = Some(outcome);
                if self.pending.iter().any(|call| call.outcome.is_none()) {
                    return;
                }
                let outcomes: Vec<ToolOutcome> = self
                    .pending
                    .iter()
                    .filter_map(|call| call.outcome.clone())
                    .collect();
                self.pending.clear();
                let messages = self.protocol.tool_results(&outcomes);
                self.send_messages(socket, messages, evt_tx, waker).await;
            }
            Command::Cancel { ack } => {
                self.pending.clear();
                self.buffered
                    .retain(|input| !matches!(input, Input::Turn(_)));
                let messages = self.protocol.cancel();
                if socket.is_some() && self.protocol.ready() {
                    self.send_messages(socket, messages, evt_tx, waker).await;
                }
                if let Some(ack) = ack {
                    let _ = ack.send(());
                }
            }
            Command::Shutdown => {}
        }
    }

    async fn message(
        &mut self,
        message: Option<Result<WsMessage, EngineError>>,
        socket: &mut Option<Box<dyn Socket>>,
        evt_tx: &Sender<EngineEvent>,
        waker: &SharedWaker,
    ) {
        match message {
            Some(Ok(WsMessage::Text(text))) => {
                let events = self.protocol.server(&text);
                self.handle_events(events, evt_tx, waker);
                if self.protocol.ready() {
                    self.flush_buffered(socket, evt_tx, waker).await;
                }
            }
            Some(Ok(WsMessage::Binary(_))) => {}
            Some(Ok(WsMessage::Close { code })) => {
                socket.take();
                self.pending.clear();
                self.buffered.clear();
                if !self.reported_failure {
                    let message = match code {
                        Some(code) => format!("provider closed the connection ({code})"),
                        None => "provider closed the connection".to_owned(),
                    };
                    self.fail(evt_tx, waker, ErrorCode::BrainFailed, message);
                }
            }
            Some(Err(err)) => {
                socket.take();
                self.pending.clear();
                self.buffered.clear();
                if !self.reported_failure {
                    self.fail(evt_tx, waker, err.code, err.message);
                }
            }
            None => {
                socket.take();
                self.pending.clear();
                self.buffered.clear();
                if !self.reported_failure {
                    self.fail(
                        evt_tx,
                        waker,
                        ErrorCode::BrainFailed,
                        "provider closed the connection".to_owned(),
                    );
                }
            }
        }
    }

    fn handle_events(
        &mut self,
        events: Vec<EngineEvent>,
        evt_tx: &Sender<EngineEvent>,
        waker: &SharedWaker,
    ) {
        for event in events {
            match event {
                EngineEvent::ToolCall(mut call) => {
                    if call.id.trim().is_empty() {
                        self.next_call_id += 1;
                        call.id = format!("call_{}", self.next_call_id);
                    }
                    if self.pending.iter().any(|pending| pending.id == call.id) {
                        continue;
                    }
                    self.pending.push(PendingCall {
                        id: call.id.clone(),
                        outcome: None,
                    });
                    emit(evt_tx, waker, EngineEvent::ToolCall(call));
                }
                EngineEvent::Finished => {
                    // A response with tool calls is not done until its results
                    // come back and the follow-up response ends.
                    if self.pending.is_empty() {
                        emit(evt_tx, waker, EngineEvent::Finished);
                    }
                }
                EngineEvent::Failed { code, message } => {
                    self.reported_failure = true;
                    emit(evt_tx, waker, EngineEvent::Failed { code, message });
                }
                other => emit(evt_tx, waker, other),
            }
        }
    }

    fn buffer(&mut self, input: Input) {
        while self.buffered.len() >= MAX_BUFFERED_INPUT {
            self.buffered.pop_front();
        }
        self.buffered.push_back(input);
    }

    async fn flush_buffered(
        &mut self,
        socket: &mut Option<Box<dyn Socket>>,
        evt_tx: &Sender<EngineEvent>,
        waker: &SharedWaker,
    ) {
        while socket.is_some() && self.protocol.ready() {
            let Some(input) = self.buffered.pop_front() else {
                break;
            };
            match input {
                Input::Audio { pcm16, rate } => {
                    self.send_audio(socket, &pcm16, rate, evt_tx, waker).await;
                }
                Input::Turn(turn) => {
                    let messages = self.protocol.text(&turn);
                    self.send_messages(socket, messages, evt_tx, waker).await;
                }
                Input::Frame {
                    jpeg,
                    width,
                    height,
                } => {
                    if let Some(message) = self.protocol.frame(&jpeg, width, height) {
                        self.send_messages(socket, vec![message], evt_tx, waker)
                            .await;
                    }
                }
            }
        }
    }

    async fn send_audio(
        &mut self,
        socket: &mut Option<Box<dyn Socket>>,
        pcm16: &str,
        rate: u32,
        evt_tx: &Sender<EngineEvent>,
        waker: &SharedWaker,
    ) {
        let target = self.protocol.input_rate();
        let encoded = if rate == target {
            pcm16.to_owned()
        } else {
            let Ok(bytes) = BASE64.decode(pcm16.trim()) else {
                return;
            };
            let resampled = resample_pcm16(&bytes, rate, target);
            if resampled.is_empty() {
                return;
            }
            BASE64.encode(resampled)
        };
        let messages = self.protocol.audio(&encoded);
        self.send_messages(socket, messages, evt_tx, waker).await;
    }

    async fn send_messages(
        &mut self,
        socket: &mut Option<Box<dyn Socket>>,
        messages: Vec<Value>,
        evt_tx: &Sender<EngineEvent>,
        waker: &SharedWaker,
    ) {
        let Some(mut sock) = socket.take() else {
            return;
        };
        let send_timeout = self.options.send_timeout;
        for message in messages {
            let Ok(text) = serde_json::to_string(&message) else {
                continue;
            };
            match tokio::time::timeout(send_timeout, sock.send_text(text)).await {
                Ok(Ok(())) => {}
                Ok(Err(err)) => {
                    close_socket(Some(sock), self.options.close_timeout).await;
                    self.fail(evt_tx, waker, err.code, err.message);
                    return;
                }
                Err(_) => {
                    close_socket(Some(sock), self.options.close_timeout).await;
                    self.fail(
                        evt_tx,
                        waker,
                        ErrorCode::BrainTimeout,
                        "could not reach the provider".to_owned(),
                    );
                    return;
                }
            }
        }
        *socket = Some(sock);
    }
}

async fn send_json(
    sock: &mut Box<dyn Socket>,
    value: &Value,
    timeout: Duration,
) -> Result<(), EngineError> {
    let Ok(text) = serde_json::to_string(value) else {
        return Ok(());
    };
    match tokio::time::timeout(timeout, sock.send_text(text)).await {
        Ok(result) => result,
        Err(_) => Err(EngineError::new(
            ErrorCode::BrainTimeout,
            "could not reach the provider",
        )),
    }
}

async fn close_socket(socket: Option<Box<dyn Socket>>, timeout: Duration) {
    if let Some(mut sock) = socket {
        let _ = tokio::time::timeout(timeout, sock.send_close()).await;
    }
}

fn emit(evt_tx: &Sender<EngineEvent>, waker: &SharedWaker, event: EngineEvent) {
    if evt_tx.send(event).is_ok() {
        let waker = match waker.lock() {
            Ok(guard) => guard.clone(),
            Err(poisoned) => poisoned.into_inner().clone(),
        };
        if let Some(wake) = waker {
            wake();
        }
    }
}

/// Resamples mono 16-bit little-endian PCM from `from` Hz to `to` Hz with
/// linear interpolation. Same-rate input is copied. A trailing odd byte is
/// dropped.
pub fn resample_pcm16(pcm: &[u8], from: u32, to: u32) -> Vec<u8> {
    let bytes = pcm.len() - pcm.len() % 2;
    if bytes == 0 || from == 0 || to == 0 {
        return Vec::new();
    }
    if from == to {
        return pcm[..bytes].to_vec();
    }
    let samples: Vec<i16> = pcm[..bytes]
        .as_chunks::<2>()
        .0
        .iter()
        .map(|chunk| i16::from_le_bytes(*chunk))
        .collect();
    let count = ((samples.len() as u128 * to as u128) / from as u128).max(1) as usize;
    let mut out = Vec::with_capacity(count * 2);
    for index in 0..count {
        let position = index as f64 * from as f64 / to as f64;
        let base = position.floor() as usize;
        let fraction = position - base as f64;
        let first = samples[base.min(samples.len() - 1)] as f64;
        let second = samples[(base + 1).min(samples.len() - 1)] as f64;
        let value = (first + (second - first) * fraction)
            .round()
            .clamp(-32768.0, 32767.0) as i16;
        out.extend_from_slice(&value.to_le_bytes());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn samples(bytes: &[u8]) -> Vec<i16> {
        bytes
            .as_chunks::<2>()
            .0
            .iter()
            .map(|chunk| i16::from_le_bytes(*chunk))
            .collect()
    }

    fn pcm(values: &[i16]) -> Vec<u8> {
        values
            .iter()
            .flat_map(|value| value.to_le_bytes())
            .collect()
    }

    #[test]
    fn the_same_rate_copies_the_samples() {
        let input = pcm(&[0, 100, -100, 32767]);
        assert_eq!(resample_pcm16(&input, 24_000, 24_000), input);
    }

    #[test]
    fn downsampling_keeps_the_duration_and_shape() {
        let input = pcm(&[0, 1000, 2000, 3000, 4000, 5000]);
        let out = resample_pcm16(&input, 48_000, 16_000);
        assert_eq!(samples(&out), vec![0, 3000]);
        let zeros = pcm(&[0, 0, 0, 0, 0, 0]);
        assert_eq!(
            samples(&resample_pcm16(&zeros, 24_000, 16_000)),
            vec![0, 0, 0, 0]
        );
    }

    #[test]
    fn upsampling_interpolates_between_samples() {
        let input = pcm(&[0, 100]);
        let out = resample_pcm16(&input, 8_000, 24_000);
        assert_eq!(samples(&out), vec![0, 33, 67, 100, 100, 100]);
        let single = resample_pcm16(&pcm(&[1234]), 16_000, 24_000);
        assert!(samples(&single).iter().all(|value| *value == 1234));
    }

    #[test]
    fn odd_bytes_and_empty_input_are_safe() {
        assert_eq!(resample_pcm16(&[], 16_000, 24_000), Vec::<u8>::new());
        assert_eq!(resample_pcm16(&[1, 2, 3], 16_000, 24_000).len() % 2, 0);
        assert_eq!(resample_pcm16(&pcm(&[1, 2]), 0, 24_000), Vec::<u8>::new());
        assert_eq!(resample_pcm16(&pcm(&[1, 2]), 16_000, 0), Vec::<u8>::new());
    }
}
