//! One conversation, from the start key to Esc Esc. Pure state: it takes an
//! inbound message and returns the events to emit, so it is easy to test and
//! never calls back into the shell while it holds a lock.
//!
//! Instant requests run from the catalog without a model. Everything else is
//! routed to the engine for the configured brain; events come back one tool
//! call at a time, and each call waits for its `tool.result` before the next
//! streamed event is read.

use crate::catalog::{self, ToolSpec};
use crate::engine::speech::{self, SpeechJob};
use crate::engine::{Engine, EngineError, EngineEvent, ToolOutcome, Turn};
use crate::gate::{self, Verdict};
use crate::instant;
use crate::prompt::{RecentStep, TurnContext};
use crate::protocol::{
    BrainConfig, ErrorCode, FRAME_MIN_INTERVAL_MS, Inbound, MAX_FRAME_BYTES, MAX_FRAME_SIDE,
    Outbound, PROTOCOL_VERSION, ProviderError, ProviderErrorCode, SessionState, Settings,
    SpeechConfig, StepStatus, Target, ToolCall, base64_decoded_len,
};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::Instant;

/// Runs blocking provider work off the core thread and returns one event.
type ModelLister = Arc<dyn Fn(&BrainConfig) -> Result<Vec<String>, EngineError> + Send + Sync>;

/// Runs one cloud speech job off the core thread and returns its reply.
type SpeechRunner = Arc<dyn Fn(SpeechJob) -> Outbound + Send + Sync>;

/// Reads a `screen.shot` file into memory off the hot path (tests pass fixtures).
type ImageLoader = Arc<dyn Fn(&str) -> Result<Vec<u8>, ()> + Send + Sync>;

/// Largest screenshot the core attaches to a model request.
const MAX_IMAGE_BYTES: usize = 5 * 1024 * 1024;

/// How many finished steps the prompt shows the model.
const MAX_RECENT_STEPS: usize = 12;

/// A turn that keeps asking for tools past this is stopped, so a confused
/// model can't act or spend forever.
const MAX_CALLS_PER_TURN: usize = 40;

/// `user.audio` carries mono 16-bit PCM between 8 and 48 kHz.
const AUDIO_MIN_RATE: u32 = 8_000;
const AUDIO_MAX_RATE: u32 = 48_000;

type Factory =
    Box<dyn Fn(&BrainConfig, &[ToolSpec]) -> Result<Box<dyn Engine>, EngineError> + Send>;

/// A tool call on its way to the shell.
struct PendingCall {
    call: ToolCall,
    label: String,
}

/// A `screen.read` result held while the screenshot it triggered runs.
struct DeferredRead {
    id: String,
    ok: bool,
    output: Value,
    error: Option<String>,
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
    /// A model request for this turn is still streaming or waiting on tools.
    model_running: bool,
    next_id: u64,
    waker: Option<Arc<dyn Fn() + Send + Sync>>,
    screen: Option<String>,
    /// True when the latest successful `screen.read` named an app.
    screen_named: bool,
    /// Whether the in-flight `screen.read` named an app, for when it returns.
    in_flight_screen_named: Option<bool>,
    recent_steps: Vec<RecentStep>,
    last_element: Option<String>,
    call_names: HashMap<String, String>,
    /// Calls and confirms from a turn that was replaced or interrupted. Their
    /// late answers are expected and ignored quietly.
    dropped: HashSet<String>,
    /// The words of an instant request, kept so a failed instant call can
    /// fall back to the model.
    instant_text: Option<String>,
    /// Tool calls the model asked for in this turn.
    turn_calls: usize,
    /// A permission or OS block was already explained in this turn.
    explained_block: bool,
    /// Cloud speech providers from the latest `config`.
    speech: Option<SpeechConfig>,
    /// Results from worker threads that have not been drained yet.
    results: Arc<Mutex<Vec<Outbound>>>,
    /// Blocking model lister, on its own worker thread in production.
    models_lister: ModelLister,
    /// Blocking cloud speech runner, on its own worker thread in production.
    speech_runner: SpeechRunner,
    /// When the last accepted `user.frame` arrived, to cap the feed rate.
    last_frame: Option<Instant>,
    /// Blocking image reader for `screen.shot` results; tests pass fixtures.
    image_loader: ImageLoader,
    /// A `screen.read` result waiting for its automatic screenshot.
    deferred_read: Option<DeferredRead>,
    /// At most one automatic screenshot per turn.
    shot_taken: bool,
    /// The screen text the last screenshot was taken for, and whether the
    /// screen changed since, so the core captures only when it changed.
    shot_for: Option<String>,
    screen_dirty: bool,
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
            model_running: false,
            next_id: 0,
            waker: None,
            screen: None,
            screen_named: false,
            in_flight_screen_named: None,
            recent_steps: Vec::new(),
            last_element: None,
            call_names: HashMap::new(),
            dropped: HashSet::new(),
            instant_text: None,
            turn_calls: 0,
            explained_block: false,
            speech: None,
            results: Arc::new(Mutex::new(Vec::new())),
            models_lister: Arc::new(crate::engine::models::list_models),
            speech_runner: Arc::new(speech::run),
            last_frame: None,
            image_loader: Arc::new(read_image_file),
            deferred_read: None,
            shot_taken: false,
            shot_for: None,
            screen_dirty: true,
        }
    }

    /// Lets the engine wake the core thread when streamed events arrive.
    pub fn set_waker(&mut self, waker: Arc<dyn Fn() + Send + Sync>) {
        self.waker = Some(waker.clone());
        if let Some(engine) = self.engine.as_mut() {
            engine.set_waker(waker);
        }
    }

    /// Replaces the blocking model lister `brain.models` uses. Tests pass a
    /// fixture; the app gets the provider clients on a worker thread.
    pub fn set_models_lister<F>(&mut self, lister: F)
    where
        F: Fn(&BrainConfig) -> Result<Vec<String>, EngineError> + Send + Sync + 'static,
    {
        self.models_lister = Arc::new(lister);
    }

    /// Replaces the blocking cloud speech runner. Tests pass fixtures so no
    /// provider is called.
    pub fn set_speech_runner<F>(&mut self, runner: F)
    where
        F: Fn(SpeechJob) -> Outbound + Send + Sync + 'static,
    {
        self.speech_runner = Arc::new(runner);
    }

    /// Replaces the screenshot reader. Tests pass fake image payloads so no
    /// file or display is read.
    pub fn set_image_loader<F>(&mut self, loader: F)
    where
        F: Fn(&str) -> Result<Vec<u8>, ()> + Send + Sync + 'static,
    {
        self.image_loader = Arc::new(loader);
    }

    /// Drains events that arrived since the last message: worker results and
    /// engine events. The C ABI's wake command calls this; tests call it too.
    pub fn pump(&mut self) -> Vec<Outbound> {
        let mut events = self.take_results();
        if !self.active() {
            return events;
        }
        events.extend(self.drain_engine());
        events.extend(self.maybe_listen());
        events
    }

    fn take_results(&self) -> Vec<Outbound> {
        match self.results.lock() {
            Ok(mut queue) => std::mem::take(&mut *queue),
            Err(poisoned) => std::mem::take(&mut *poisoned.into_inner()),
        }
    }

    pub fn handle(&mut self, message: Inbound) -> Vec<Outbound> {
        match message {
            Inbound::Hello {
                protocol,
                shell: _,
                tools,
            } => self.on_hello(protocol, tools),
            Inbound::Config {
                brain,
                settings,
                speech,
            } => self.on_config(brain, settings, speech),
            Inbound::BrainModels { id, brain } => self.on_brain_models(id, brain),
            Inbound::SpeechTranscribe {
                id,
                pcm16,
                rate,
                language,
            } => self.on_speech_transcribe(id, &pcm16, rate, language.as_deref()),
            Inbound::SpeechSynthesize { id, text, voice } => {
                self.on_speech_synthesize(id, &text, voice.as_deref())
            }
            Inbound::SessionStart => self.on_start(),
            Inbound::SessionStop { .. } => self.on_stop(),
            _ if !self.active() => vec![error_event(
                ErrorCode::NotInSession,
                "start a session first".to_owned(),
            )],
            Inbound::UserPartial { text } => self.on_partial(&text),
            Inbound::UserInterrupt => self.on_interrupt(),
            Inbound::UserFinal { text } => self.on_request(&text),
            Inbound::UserAudio { pcm16, rate } => self.on_user_audio(&pcm16, rate),
            Inbound::UserFrame {
                jpeg,
                width,
                height,
            } => self.on_user_frame(&jpeg, width, height),
            Inbound::ToolResult {
                id,
                ok,
                output,
                error,
            } => self.on_tool_result(id, ok, output, error),
            Inbound::ConfirmResult { id, allow } => self.on_confirm_result(id, allow),
        }
    }

    fn on_hello(&mut self, protocol: u32, tools: Vec<String>) -> Vec<Outbound> {
        if protocol != PROTOCOL_VERSION {
            return vec![error_event(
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

    fn on_config(
        &mut self,
        brain: Option<BrainConfig>,
        settings: Settings,
        speech: Option<Box<SpeechConfig>>,
    ) -> Vec<Outbound> {
        self.settings = settings;
        self.speech = speech.map(|speech| *speech);
        if self.brain == brain {
            return Vec::new();
        }
        let was_running = self.model_running;
        self.brain = brain;
        self.drop_engine();
        let mut events = Vec::new();
        if was_running && self.active() {
            // The brain changed under a running turn: its engine is gone, so
            // end the turn instead of leaving the notch thinking forever.
            self.queue.clear();
            self.turn_finished = true;
            events.extend(self.close_say());
            events.extend(self.maybe_listen());
        }
        // Codex starts with the config and stays warm between turns.
        self.ensure_warm_engine();
        // A live route opens its connection as soon as it is configured.
        if self.active() {
            events.extend(self.ensure_live_engine());
        }
        events
    }

    fn on_start(&mut self) -> Vec<Outbound> {
        if self.keeps_warm_engine() {
            if let Some(engine) = self.engine.as_mut() {
                engine.cancel();
            }
        } else {
            self.drop_engine();
        }
        self.reset_turn();
        self.reset_session_context();
        let mut events = self.set(SessionState::Listening);
        events.extend(self.ensure_live_engine());
        events
    }

    /// True while a route that stays alive between sessions owns the engine.
    fn keeps_warm_engine(&self) -> bool {
        self.engine.is_some()
            && self
                .brain
                .as_ref()
                .is_some_and(|brain| crate::engine::keeps_warm(brain.kind))
    }

    /// Starts a route that stays warm as soon as its config arrives, even
    /// outside a session, so the first turn doesn't pay for process startup.
    fn ensure_warm_engine(&mut self) {
        let Some(brain) = self.brain.clone() else {
            return;
        };
        if !crate::engine::keeps_warm(brain.kind) || self.engine.is_some() {
            return;
        }
        // Startup failures are reported on the first turn as a brain error.
        let _ = self.ensure_engine(&brain);
    }

    /// Live engines stream audio for the whole session, so their connection
    /// opens at `session.start` instead of waiting for a finished turn.
    fn ensure_live_engine(&mut self) -> Vec<Outbound> {
        let Some(brain) = self.brain.clone() else {
            return Vec::new();
        };
        if !crate::engine::is_live(brain.kind) || self.engine.is_some() {
            return Vec::new();
        }
        match self.ensure_engine(&brain) {
            Ok(()) => Vec::new(),
            Err(err) => self.fail_turn(err),
        }
    }

    fn on_stop(&mut self) -> Vec<Outbound> {
        if self.keeps_warm_engine() {
            if let Some(engine) = self.engine.as_mut() {
                engine.cancel();
            }
        } else {
            self.drop_engine();
        }
        self.reset_turn();
        self.reset_session_context();
        self.set(SessionState::Idle)
    }

    fn reset_session_context(&mut self) {
        self.screen = None;
        self.screen_named = false;
        self.in_flight_screen_named = None;
        self.recent_steps.clear();
        self.last_element = None;
        self.dropped.clear();
        self.last_frame = None;
        self.deferred_read = None;
        self.shot_for = None;
        self.screen_dirty = true;
    }

    /// Runs one blocking job on a worker thread and wakes the core thread
    /// when its event is ready. `handle` never waits on the network.
    fn spawn_worker<F>(&self, job: F)
    where
        F: FnOnce() -> Outbound + Send + 'static,
    {
        let results = self.results.clone();
        let waker = self.waker.clone();
        let spawned = std::thread::Builder::new()
            .name("flash-worker".into())
            .spawn(move || {
                let event = job();
                match results.lock() {
                    Ok(mut queue) => queue.push(event),
                    Err(poisoned) => poisoned.into_inner().push(event),
                }
                if let Some(wake) = waker {
                    wake();
                }
            });
        let _ = spawned;
    }

    /// Lists a provider's models with the core's clients. Works in or out of
    /// a session so Settings › Brains can test a connection at any time.
    fn on_brain_models(&mut self, id: String, brain: BrainConfig) -> Vec<Outbound> {
        let lister = self.models_lister.clone();
        self.spawn_worker(move || {
            let (ok, models, error) = match lister(&brain) {
                Ok(models) => (true, normalize_models(models), None),
                Err(err) => (
                    false,
                    Vec::new(),
                    Some(crate::engine::models::provider_error(&err)),
                ),
            };
            Outbound::BrainModelsResult {
                id,
                ok,
                models,
                error,
            }
        });
        Vec::new()
    }

    /// `user.frame` feeds Gemini Live's optional low-rate screen stream.
    /// Frames outside the documented limits are rejected; faster frames are
    /// dropped. Live engines consume accepted frames in P2.2.
    fn on_user_frame(&mut self, jpeg: &str, width: u32, height: u32) -> Vec<Outbound> {
        if width == 0 || height == 0 || width > MAX_FRAME_SIDE || height > MAX_FRAME_SIDE {
            return vec![error_event(
                ErrorCode::BadMessage,
                "frame dimensions are out of range".to_owned(),
            )];
        }
        let bytes = base64_decoded_len(jpeg);
        if bytes == 0 || bytes > MAX_FRAME_BYTES {
            return vec![error_event(
                ErrorCode::BadMessage,
                "frame is empty or too large".to_owned(),
            )];
        }
        let now = Instant::now();
        if self.last_frame.is_some_and(|last| {
            now.duration_since(last).as_millis() < FRAME_MIN_INTERVAL_MS as u128
        }) {
            return Vec::new();
        }
        self.last_frame = Some(now);
        if let Some(engine) = self.engine.as_mut()
            && engine.takes_video()
        {
            engine.frame(jpeg, width, height);
        }
        Vec::new()
    }

    /// Microphone audio for live engines. Text routes ignore it; a live route
    /// checks the chunk and hands base64 PCM16 to its engine, which resamples
    /// it to the provider's documented input rate.
    fn on_user_audio(&mut self, pcm16: &str, rate: u32) -> Vec<Outbound> {
        let Some(engine) = self.engine.as_ref() else {
            return Vec::new();
        };
        if !engine.takes_audio() {
            return Vec::new();
        }
        let bytes = base64_decoded_len(pcm16);
        if bytes == 0
            || !bytes.is_multiple_of(2)
            || !(AUDIO_MIN_RATE..=AUDIO_MAX_RATE).contains(&rate)
        {
            return vec![error_event(
                ErrorCode::BadMessage,
                "audio chunk is invalid".to_owned(),
            )];
        }
        if let Some(engine) = self.engine.as_mut() {
            engine.audio(pcm16, rate);
        }
        Vec::new()
    }

    /// Cloud speech-to-text. Validation happens on the core thread; the
    /// provider call runs on a worker thread and wakes the core with one
    /// `speech.transcript`.
    fn on_speech_transcribe(
        &mut self,
        id: String,
        pcm16: &str,
        rate: u32,
        language: Option<&str>,
    ) -> Vec<Outbound> {
        let provider = self
            .speech
            .as_ref()
            .and_then(|speech| speech.transcribe.clone());
        if let Err(error) = speech::validate_transcribe(provider.as_ref(), pcm16, rate) {
            return vec![Outbound::SpeechTranscript {
                id,
                ok: false,
                text: String::new(),
                error: Some(error),
            }];
        }
        let Some(provider) = provider else {
            return vec![Outbound::SpeechTranscript {
                id,
                ok: false,
                text: String::new(),
                error: Some(ProviderError::new(ProviderErrorCode::NoProvider)),
            }];
        };
        let runner = self.speech_runner.clone();
        let pcm16 = pcm16.to_owned();
        let language = language.map(str::to_owned);
        self.spawn_worker(move || {
            runner(SpeechJob::Transcribe {
                id,
                provider,
                pcm16,
                rate,
                language,
            })
        });
        Vec::new()
    }

    /// Provider speech out. Validation happens on the core thread; the
    /// provider call runs on a worker thread and wakes the core with one
    /// `speech.audio`.
    fn on_speech_synthesize(
        &mut self,
        id: String,
        text: &str,
        voice: Option<&str>,
    ) -> Vec<Outbound> {
        let provider = self
            .speech
            .as_ref()
            .and_then(|speech| speech.synthesize.clone());
        if let Err(error) = speech::validate_synthesize(provider.as_ref(), text, voice) {
            return vec![Outbound::SpeechAudio {
                id,
                ok: false,
                pcm16: String::new(),
                rate: 0,
                error: Some(error),
            }];
        }
        let Some(provider) = provider else {
            return vec![Outbound::SpeechAudio {
                id,
                ok: false,
                pcm16: String::new(),
                rate: 0,
                error: Some(ProviderError::new(ProviderErrorCode::NoProvider)),
            }];
        };
        let runner = self.speech_runner.clone();
        let text = text.to_owned();
        let voice = voice.map(str::to_owned);
        self.spawn_worker(move || {
            runner(SpeechJob::Synthesize {
                id,
                provider,
                text,
                voice,
            })
        });
        Vec::new()
    }

    fn on_interrupt(&mut self) -> Vec<Outbound> {
        // The current step finishes; queued steps, unanswered confirms and the
        // reply in progress are dropped. The engine is cancelled, not dropped,
        // so the conversation so far is kept for the next turn.
        if let Some(engine) = self.engine.as_mut() {
            engine.cancel();
        }
        self.model_running = false;
        self.queue.clear();
        self.dropped.extend(self.confirms.drain().map(|(id, _)| id));
        self.pending_confirm = false;
        self.instant_text = None;
        self.deferred_read = None;
        self.shot_taken = false;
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
        self.dropped.extend(self.labels.drain().map(|(id, _)| id));
        self.dropped.extend(self.confirms.drain().map(|(id, _)| id));
        self.instant_text = None;
        self.turn_calls = 0;
        self.explained_block = false;
        self.call_names.clear();
        self.queue.clear();
        self.confirms.clear();
        self.pending_confirm = false;
        self.say_open = false;
        self.turn_finished = false;
        self.model_running = false;
        self.deferred_read = None;
        self.shot_taken = false;
    }

    fn drop_engine(&mut self) {
        self.model_running = false;
        if let Some(mut engine) = self.engine.take() {
            engine.cancel();
        }
    }

    fn turn(&self, text: &str) -> Turn {
        Turn {
            text: text.to_owned(),
            context: TurnContext {
                screen: self.screen.clone(),
                recent_steps: self.recent_steps.clone(),
            },
        }
    }

    fn gate_context(&self) -> gate::Context<'_> {
        gate::Context {
            screen: self.screen.as_deref(),
            last_element: self.last_element.as_deref(),
            screen_app_named: self.screen_named,
        }
    }

    fn on_partial(&mut self, text: &str) -> Vec<Outbound> {
        if text.trim().is_empty() || instant::could_be_instant(text) {
            return Vec::new();
        }
        let Some(brain) = self.brain.clone() else {
            return Vec::new();
        };
        if self.ensure_engine(&brain).is_err() {
            return Vec::new();
        }
        let turn = self.turn(text);
        if let Some(engine) = self.engine.as_mut() {
            let _ = engine.warm(&turn);
        }
        Vec::new()
    }

    fn on_request(&mut self, text: &str) -> Vec<Outbound> {
        let previous_model_running = self.model_running;
        self.reset_turn();
        if let Some(call) = instant::match_request(text) {
            if let Some(engine) = self.engine.as_mut() {
                engine.cancel();
            }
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
            self.instant_text = Some(text.to_owned());
            let mut events = self.set(SessionState::Acting);
            events.extend(self.dispatch_next());
            events.extend(self.maybe_listen());
            return events;
        }
        self.start_model_turn(text, previous_model_running)
    }

    /// Sends the user's words to the engine for the configured brain.
    fn start_model_turn(&mut self, text: &str, previous_model_running: bool) -> Vec<Outbound> {
        self.turn_finished = false;
        let Some(brain) = self.brain.clone() else {
            return vec![
                Outbound::Say {
                    text: "Connect a model in Settings so I can do that.".to_owned(),
                    done: true,
                },
                error_event(ErrorCode::NoBrain, "no model is configured".to_owned()),
            ];
        };
        let mut events = self.set(SessionState::Thinking);
        if let Err(err) = self.ensure_engine(&brain) {
            events.extend(self.fail_turn(err));
            return events;
        }
        if previous_model_running && let Some(engine) = self.engine.as_mut() {
            // The user spoke again before the last answer finished: drop that
            // turn and its events before sending the new words.
            engine.cancel();
        }
        let turn = self.turn(text);
        let sent = match self.engine.as_mut() {
            Some(engine) => engine.send_turn(&turn),
            None => Err(EngineError::new(ErrorCode::BrainFailed, "no engine")),
        };
        match sent {
            Ok(()) => {
                self.model_running = true;
                events.extend(self.drain_engine())
            }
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
        if let Some(waker) = &self.waker {
            engine.set_waker(waker.clone());
        }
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
                EngineEvent::Audio { pcm16, rate } => {
                    if rate > 0 && base64_decoded_len(&pcm16) > 0 {
                        self.turn_finished = false;
                        self.model_running = true;
                        events.extend(self.set(SessionState::Speaking));
                        events.push(Outbound::Audio { pcm16, rate });
                    }
                }
                EngineEvent::Step { id, label, status } => {
                    if status == StepStatus::Running {
                        events.extend(self.set(SessionState::Acting));
                    }
                    events.push(Outbound::Step { id, label, status });
                }
                EngineEvent::ToolCall(call) => {
                    events.extend(self.close_say());
                    self.turn_finished = false;
                    self.model_running = true;
                    self.turn_calls += 1;
                    if self.turn_calls > MAX_CALLS_PER_TURN {
                        events.extend(self.fail_turn(EngineError::new(
                            ErrorCode::BrainFailed,
                            "too many tool calls in one turn",
                        )));
                        break;
                    }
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
                    self.model_running = false;
                    events.extend(self.close_say());
                    events.extend(self.maybe_listen());
                }
                EngineEvent::Failed { code, message } => {
                    self.turn_finished = true;
                    self.model_running = false;
                    self.queue.clear();
                    events.extend(self.close_say());
                    events.push(Outbound::Say {
                        text: "The model couldn't answer. Check Settings \u{203a} Brains.".into(),
                        done: true,
                    });
                    events.push(error_event(code, message));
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
                self.notify_engine_result(
                    &pending.call.id,
                    false,
                    Value::Null,
                    Some("unknown_tool".to_owned()),
                );
                events.push(error_event(
                    ErrorCode::UnknownTool,
                    format!("the app does not implement {}", pending.call.name),
                ));
                events.push(Outbound::Step {
                    id: pending.call.id,
                    label: pending.label,
                    status: StepStatus::Failed,
                });
                if pending.call.name == "screen.shot" {
                    self.resolve_deferred_read();
                }
                continue;
            }
            let verdict = {
                let context = self.gate_context();
                gate::check_with(&pending.call, &self.settings, &context)
            };
            match verdict {
                Verdict::Allow => {
                    events.extend(self.dispatch(pending));
                    break;
                }
                Verdict::Ask(question) => {
                    self.next_id += 1;
                    let id = format!("c{}", self.next_id);
                    self.pending_confirm = true;
                    let target = confirm_target(&pending.call);
                    self.confirms.insert(id.clone(), pending);
                    events.extend(self.set(SessionState::Acting));
                    events.push(Outbound::Confirm {
                        id,
                        text: question,
                        target,
                    });
                    break;
                }
                Verdict::Deny(reason) => {
                    self.notify_engine_result(
                        &pending.call.id,
                        false,
                        Value::Null,
                        Some(reason.clone()),
                    );
                    events.push(Outbound::Step {
                        id: pending.call.id,
                        label: pending.label,
                        status: StepStatus::Failed,
                    });
                    events.push(Outbound::Say {
                        text: format!("I can't do that: {reason}."),
                        done: true,
                    });
                    if pending.call.name == "screen.shot" {
                        self.resolve_deferred_read();
                    }
                }
            }
        }
        events
    }

    fn dispatch(&mut self, pending: PendingCall) -> Vec<Outbound> {
        let id = pending.call.id.clone();
        if pending.call.name == "screen.shot" {
            self.shot_taken = true;
        } else if !matches!(pending.call.name.as_str(), "screen.read") {
            self.screen_dirty = true;
        }
        self.labels.insert(id.clone(), pending.label.clone());
        self.call_names
            .insert(id.clone(), pending.call.name.clone());
        if pending.call.name == "screen.read" {
            let named = pending
                .call
                .args
                .get("app")
                .and_then(Value::as_str)
                .is_some_and(|app| !app.trim().is_empty());
            self.in_flight_screen_named = Some(named);
        }
        if matches!(
            pending.call.name.as_str(),
            "ui.press" | "ui.click" | "ui.focus" | "ui.set_value"
        ) && let Some(reference) = gate::target_reference(&pending.call, self.screen.as_deref())
        {
            self.last_element = Some(reference);
        }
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

    fn on_tool_result(
        &mut self,
        id: String,
        ok: bool,
        output: Value,
        error: Option<String>,
    ) -> Vec<Outbound> {
        let Some(label) = self.labels.remove(&id) else {
            if self.dropped.remove(&id) {
                return Vec::new();
            }
            return vec![error_event(ErrorCode::UnknownTool, format!("no call {id}"))];
        };
        let name = self.call_names.remove(&id);
        if self.in_flight.as_deref() == Some(id.as_str()) {
            self.in_flight = None;
        }
        let status = if ok {
            StepStatus::Done
        } else {
            StepStatus::Failed
        };
        let named_read = if name.as_deref() == Some("screen.read") {
            self.in_flight_screen_named.take().unwrap_or(false)
        } else {
            false
        };
        if name.as_deref() == Some("screen.read")
            && ok
            && let Some(text) = screen_text(&output)
        {
            self.screen = Some(text);
            self.screen_named = named_read;
        }
        self.remember_step(&label, status);
        let explained = if ok {
            Vec::new()
        } else {
            self.explain_failure(error.as_deref(), &output)
        };
        let blocked = !explained.is_empty();
        let mut events = vec![Outbound::Step {
            id: id.clone(),
            label: label.clone(),
            status,
        }];
        events.extend(explained);

        if name.as_deref() == Some("screen.read")
            && self.should_request_shot(ok, &output, error.as_deref())
        {
            events.extend(self.request_shot(id, ok, output, error));
            return events;
        }

        if name.as_deref() == Some("screen.shot") {
            self.finish_shot(&id, ok, output, error);
            events.extend(self.dispatch_next());
            events.extend(self.drain_engine());
            events.extend(self.maybe_listen());
            return events;
        }

        if let Some(text) = self.instant_text.take()
            && !ok
            && !blocked
        {
            self.notify_engine_result(&id, ok, output, error);
            events.extend(self.instant_fallback(&text, &label));
            return events;
        }
        self.notify_engine_result(&id, ok, output, error);
        events.extend(self.dispatch_next());
        events.extend(self.drain_engine());
        events.extend(self.maybe_listen());
        events
    }

    /// True when a `screen.read` left too little for the model to act on and
    /// a vision route should receive a screenshot, through the gate like any
    /// other tool call. Canvases and apps that expose nothing read as just a
    /// window or a header.
    fn should_request_shot(&self, ok: bool, output: &Value, error: Option<&str>) -> bool {
        let Some(brain) = self.brain.as_ref() else {
            return false;
        };
        if !crate::engine::takes_image(brain.kind)
            || self.engine.is_none()
            || self.shot_taken
            || self.deferred_read.is_some()
        {
            return false;
        }
        if !self.shell_tools.is_empty()
            && !self.shell_tools.iter().any(|name| name == "screen.shot")
        {
            return false;
        }
        if !ok && error != Some("bad_message") {
            return false;
        }
        if !screen_is_insufficient(ok, output) {
            return false;
        }
        let key = if ok {
            screen_text(output).unwrap_or_default()
        } else {
            String::new()
        };
        self.screen_dirty || self.shot_for.as_deref() != Some(key.as_str())
    }

    /// Holds the model's `screen.read` result and asks the shell for one
    /// `screen.shot` through the queue, so the gate and step card see it.
    fn request_shot(
        &mut self,
        id: String,
        ok: bool,
        output: Value,
        error: Option<String>,
    ) -> Vec<Outbound> {
        self.deferred_read = Some(DeferredRead {
            id,
            ok,
            output,
            error,
        });
        self.next_id += 1;
        let shot_id = format!("shot{}", self.next_id);
        self.queue.push_back(PendingCall {
            call: ToolCall {
                id: shot_id,
                name: "screen.shot".into(),
                args: json!({}),
            },
            label: "Look at the screen".into(),
        });
        self.dispatch_next()
    }

    fn resolve_deferred_read(&mut self) {
        if let Some(deferred) = self.deferred_read.take() {
            self.notify_engine_result(&deferred.id, deferred.ok, deferred.output, deferred.error);
        }
    }

    /// Turns a `screen.shot` result into an image tool result. A screenshot
    /// that was requested by the core resolves the deferred `screen.read`;
    /// one the model asked for directly gets the image on its own result.
    fn finish_shot(&mut self, id: &str, ok: bool, output: Value, error: Option<String>) {
        let vision = self
            .brain
            .as_ref()
            .is_some_and(|brain| crate::engine::takes_image(brain.kind));
        let image = if ok && vision {
            self.load_shot_image(&output)
        } else {
            None
        };
        if let Some(deferred) = self.deferred_read.take() {
            if let Some((media_type, data)) = image {
                let combined = combined_screen_output(&deferred, &media_type, &data);
                self.shot_for = Some(screen_text(&deferred.output).unwrap_or_default());
                self.screen_dirty = false;
                self.notify_engine_result(&deferred.id, true, combined, None);
            } else {
                self.notify_engine_result(
                    &deferred.id,
                    deferred.ok,
                    deferred.output,
                    deferred.error,
                );
            }
            return;
        }
        if let Some((media_type, data)) = image {
            self.shot_for = self.screen.clone();
            self.screen_dirty = false;
            let attached = json!({
                "text": "Screenshot of the display attached.",
                "screenshot": { "media_type": media_type, "data": data },
            });
            self.notify_engine_result(id, true, attached, None);
        } else {
            self.notify_engine_result(id, ok, output, error);
        }
    }

    fn load_shot_image(&self, output: &Value) -> Option<(String, String)> {
        let path = output.get("path")?.as_str()?.trim();
        if path.is_empty() {
            return None;
        }
        let bytes = (self.image_loader)(path).ok()?;
        if bytes.is_empty() || bytes.len() > MAX_IMAGE_BYTES {
            return None;
        }
        Some(("image/png".to_owned(), BASE64.encode(bytes)))
    }

    /// A failed instant call hands the words to the model, which may know
    /// another way; without a model, Flash says what it couldn't do.
    fn instant_fallback(&mut self, text: &str, label: &str) -> Vec<Outbound> {
        if self.brain.is_some() {
            let mut events = self.start_model_turn(text, false);
            events.extend(self.maybe_listen());
            return events;
        }
        let mut chars = label.chars();
        let action: String = match chars.next() {
            Some(first) => first.to_lowercase().chain(chars).collect(),
            None => "do that".to_owned(),
        };
        let mut events = vec![Outbound::Say {
            text: format!("I couldn't {action}."),
            done: true,
        }];
        events.extend(self.maybe_listen());
        events
    }

    /// Says why a step was blocked when the shell reports a missing
    /// permission or an OS block (docs/behaviour.md › When something goes
    /// wrong), once per turn, and raises the matching error so the shell can
    /// offer the right settings.
    fn explain_failure(&mut self, error: Option<&str>, output: &Value) -> Vec<Outbound> {
        let (code, text) = match error {
            Some("permission_missing") => {
                let permission = output
                    .get("permission")
                    .and_then(Value::as_str)
                    .map(permission_title)
                    .unwrap_or_else(|| "a".to_owned());
                (
                    ErrorCode::PermissionMissing,
                    format!("Flash needs the {permission} permission for that."),
                )
            }
            Some("blocked_by_os") => (
                ErrorCode::BlockedByOs,
                "macOS is blocking that step. Please do it yourself, then carry on.".to_owned(),
            ),
            _ => return Vec::new(),
        };
        if self.explained_block {
            return vec![error_event(code, "tool reported a block".to_owned())];
        }
        self.explained_block = true;
        vec![
            Outbound::Say { text, done: true },
            error_event(code, "tool reported a block".to_owned()),
        ]
    }

    fn remember_step(&mut self, label: &str, status: StepStatus) {
        self.recent_steps.push(RecentStep {
            label: label.to_owned(),
            status,
        });
        if self.recent_steps.len() > MAX_RECENT_STEPS {
            self.recent_steps.remove(0);
        }
    }

    fn notify_engine_result(&mut self, id: &str, ok: bool, output: Value, error: Option<String>) {
        if let Some(engine) = self.engine.as_mut() {
            engine.on_tool_result(&ToolOutcome {
                id: id.to_owned(),
                ok,
                output,
                error,
            });
        }
    }

    fn on_confirm_result(&mut self, id: String, allow: bool) -> Vec<Outbound> {
        let Some(pending) = self.confirms.remove(&id) else {
            if self.dropped.remove(&id) {
                return Vec::new();
            }
            return vec![error_event(
                ErrorCode::BadMessage,
                format!("no confirm {id}"),
            )];
        };
        self.pending_confirm = false;
        let mut events = Vec::new();
        if allow {
            events.extend(self.dispatch(pending));
        } else {
            self.notify_engine_result(
                &pending.call.id,
                false,
                Value::Null,
                Some("denied".to_owned()),
            );
            self.remember_step(&pending.label, StepStatus::Failed);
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
        self.model_running = false;
        let mut events = self.close_say();
        events.push(Outbound::Say {
            text: "The model couldn't answer. Check Settings \u{203a} Brains.".into(),
            done: true,
        });
        events.push(error_event(err.code, err.message));
        events.extend(self.maybe_listen());
        events
    }
}

fn error_event(code: ErrorCode, message: String) -> Outbound {
    Outbound::Error { code, message }
}

/// Reads a screenshot file through the same limits as the request path. A
/// relative path or an oversized file is ignored, never attached.
fn read_image_file(path: &str) -> Result<Vec<u8>, ()> {
    let path = std::path::Path::new(path);
    if !path.is_absolute() {
        return Err(());
    }
    let metadata = std::fs::metadata(path).map_err(|_| ())?;
    if !metadata.is_file() || metadata.len() == 0 || metadata.len() > MAX_IMAGE_BYTES as u64 {
        return Err(());
    }
    let bytes = std::fs::read(path).map_err(|_| ())?;
    if bytes.is_empty() || bytes.len() > MAX_IMAGE_BYTES {
        return Err(());
    }
    Ok(bytes)
}

/// True when a `screen.read` has no element the model can name: empty text,
/// only an app header, or only a window frame (as canvases expose).
fn screen_is_insufficient(ok: bool, output: &Value) -> bool {
    if !ok {
        return true;
    }
    let Some(text) = screen_text(output) else {
        return true;
    };
    !text.lines().any(has_content_element)
}

fn has_content_element(line: &str) -> bool {
    let Some(rest) = line.strip_prefix('#') else {
        return false;
    };
    let digits = rest.chars().take_while(char::is_ascii_digit).count();
    if digits == 0 {
        return false;
    }
    let role = rest[digits..].split_whitespace().next().unwrap_or("");
    !role.is_empty() && role != "window"
}

fn combined_screen_output(deferred: &DeferredRead, media_type: &str, data: &str) -> Value {
    let text = screen_text(&deferred.output)
        .filter(|text| !text.trim().is_empty())
        .unwrap_or_else(|| "The screen had no readable Accessibility text.".to_owned());
    let text = format!(
        "{text}\nA screenshot of the display is attached because the Accessibility text was insufficient."
    );
    json!({
        "text": text,
        "screenshot": { "media_type": media_type, "data": data },
    })
}

/// Trimmed, unique model ids sorted case-insensitively, as the app shows them.
fn normalize_models(models: Vec<String>) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut out: Vec<String> = Vec::new();
    for id in models {
        let trimmed = id.trim();
        if trimmed.is_empty() || !seen.insert(trimmed.to_ascii_lowercase()) {
            continue;
        }
        out.push(trimmed.to_owned());
    }
    out.sort_by_key(|id| id.to_ascii_lowercase());
    out
}

/// `screen_recording` → `Screen Recording`.
fn permission_title(raw: &str) -> String {
    raw.split(['_', ' '])
        .filter(|word| !word.is_empty())
        .map(|word| {
            let mut chars = word.chars();
            match chars.next() {
                Some(first) => first.to_uppercase().chain(chars).collect::<String>(),
                None => String::new(),
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// `screen.read` returns compact text; accept it as a string or in the usual
/// JSON wrappers so the gate and prompt don't depend on one shell's shape.
fn screen_text(output: &Value) -> Option<String> {
    let text = match output {
        Value::String(text) => Some(text.clone()),
        Value::Object(map) => ["text", "content", "screen", "output"]
            .iter()
            .find_map(|key| map.get(*key).and_then(Value::as_str).map(str::to_owned)),
        _ => None,
    }?;
    (!text.trim().is_empty()).then_some(text)
}

/// Where the confirmation should appear: the element a call targets, or its
/// first point argument.
fn confirm_target(call: &ToolCall) -> Option<Target> {
    for key in ["target", "at", "from"] {
        let Some(value) = call.args.get(key) else {
            continue;
        };
        match value {
            Value::String(reference) if reference.starts_with('#') => {
                return Some(Target::Element(reference.clone()));
            }
            Value::Object(map) => {
                if let (Some(x), Some(y)) = (
                    map.get("x").and_then(Value::as_f64),
                    map.get("y").and_then(Value::as_f64),
                ) {
                    return Some(Target::Point { x, y });
                }
            }
            _ => {}
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog;
    use crate::engine::{Engine, EngineError, EngineEvent, Scripted};
    use crate::protocol::{BrainKind, SPEECH_MAX_TEXT_CHARS, StopReason};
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
            ..BrainConfig::default()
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
            speech: None,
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
    fn text_before_a_tool_call_is_closed_before_the_step_starts() {
        let script = vec![
            EngineEvent::TextDelta("Opening Notes.".into()),
            EngineEvent::ToolCall(ToolCall {
                id: "call_open".into(),
                name: "app.open".into(),
                args: json!({"name": "Notes"}),
            }),
            EngineEvent::Finished,
        ];
        let mut session = Session::new(scripted_with(script));
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
            speech: None,
        });
        let events = session.handle(Inbound::UserFinal {
            text: "open Notes and write hello".into(),
        });
        let say_then_done = events.windows(3).find(|window| {
            matches!(window[0], Outbound::Say { text: ref t, done: false } if t == "Opening Notes.")
                && matches!(window[1], Outbound::Say { text: ref t, done: true } if t.is_empty())
                && matches!(
                    window[2],
                    Outbound::State {
                        state: SessionState::Acting
                    }
                )
        });
        assert!(say_then_done.is_some(), "{events:?}");
        assert!(events.iter().any(|event| matches!(
            event,
            Outbound::ToolCall { name, .. } if name == "app.open"
        )));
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
            speech: None,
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
            speech: None,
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
        let mut session = Session::new(|_, _| {
            Err(EngineError::new(
                ErrorCode::BrainFailed,
                "the engine could not start",
            ))
        });
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(BrainConfig {
                kind: BrainKind::Anthropic,
                base_url: None,
                model: "claude".into(),
                api_key: Some("k".into()),
                ..BrainConfig::default()
            }),
            settings: Settings::default(),
            speech: None,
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

    #[derive(Default)]
    struct RecorderState {
        warms: Vec<Turn>,
        turns: Vec<Turn>,
        cancels: usize,
        outcomes: Vec<ToolOutcome>,
        tools: Vec<String>,
        waker_set: bool,
        tx: Option<std::sync::mpsc::Sender<EngineEvent>>,
    }

    struct RecordingEngine {
        state: std::sync::Arc<std::sync::Mutex<RecorderState>>,
        rx: std::sync::mpsc::Receiver<EngineEvent>,
    }

    impl RecordingEngine {
        fn new(state: std::sync::Arc<std::sync::Mutex<RecorderState>>) -> Self {
            let (tx, rx) = std::sync::mpsc::channel();
            state.lock().expect("lock").tx = Some(tx);
            RecordingEngine { state, rx }
        }
    }

    impl Engine for RecordingEngine {
        fn start(&mut self, _config: &BrainConfig, tools: &[ToolSpec]) -> Result<(), EngineError> {
            self.state.lock().expect("lock").tools =
                tools.iter().map(|spec| spec.name.to_owned()).collect();
            Ok(())
        }

        fn send_turn(&mut self, turn: &Turn) -> Result<(), EngineError> {
            self.state.lock().expect("lock").turns.push(turn.clone());
            Ok(())
        }

        fn cancel(&mut self) {
            self.state.lock().expect("lock").cancels += 1;
            while self.rx.try_recv().is_ok() {}
        }

        fn events(&self) -> &std::sync::mpsc::Receiver<EngineEvent> {
            &self.rx
        }

        fn warm(&mut self, turn: &Turn) -> Result<(), EngineError> {
            self.state.lock().expect("lock").warms.push(turn.clone());
            Ok(())
        }

        fn on_tool_result(&mut self, outcome: &ToolOutcome) {
            self.state
                .lock()
                .expect("lock")
                .outcomes
                .push(outcome.clone());
        }

        fn set_waker(&mut self, _waker: crate::engine::Waker) {
            self.state.lock().expect("lock").waker_set = true;
        }
    }

    fn recording_session() -> (Session, std::sync::Arc<std::sync::Mutex<RecorderState>>) {
        let state = std::sync::Arc::new(std::sync::Mutex::new(RecorderState::default()));
        let factory_state = state.clone();
        let mut session =
            Session::new(move |_, _| Ok(Box::new(RecordingEngine::new(factory_state.clone()))));
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
            speech: None,
        });
        (session, state)
    }

    fn push_engine_event(
        state: &std::sync::Arc<std::sync::Mutex<RecorderState>>,
        event: EngineEvent,
    ) {
        state
            .lock()
            .expect("lock")
            .tx
            .as_ref()
            .expect("engine started")
            .send(event)
            .expect("send");
    }

    #[test]
    fn partial_warms_the_engine_and_final_sends_the_turn() {
        let (mut session, state) = recording_session();
        let woken = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let counter = woken.clone();
        session.set_waker(std::sync::Arc::new(move || {
            counter.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }));

        let events = session.handle(Inbound::UserPartial {
            text: "what's the wea".into(),
        });
        assert!(events.is_empty());
        {
            let state = state.lock().expect("lock");
            assert_eq!(state.warms.len(), 1);
            assert_eq!(state.warms[0].text, "what's the wea");
            assert!(state.turns.is_empty());
            assert!(state.waker_set);
            assert_eq!(state.tools, catalog::names());
        }

        let events = session.handle(Inbound::UserFinal {
            text: "what's the weather".into(),
        });
        assert_eq!(
            events,
            vec![Outbound::State {
                state: SessionState::Thinking
            }]
        );
        {
            let state = state.lock().expect("lock");
            assert_eq!(state.turns.len(), 1);
            assert_eq!(state.turns[0].text, "what's the weather");
            assert_eq!(state.warms.len(), 1);
        }
        assert_eq!(woken.load(std::sync::atomic::Ordering::SeqCst), 0);
    }

    #[test]
    fn instant_like_partials_do_not_warm_the_model() {
        let (mut session, state) = recording_session();
        assert!(
            session
                .handle(Inbound::UserPartial {
                    text: "open Notes".into()
                })
                .is_empty()
        );
        assert!(state.lock().expect("lock").warms.is_empty());
        assert!(state.lock().expect("lock").turns.is_empty());
    }

    #[test]
    fn pump_delivers_engine_events_that_arrive_asynchronously() {
        let (mut session, state) = recording_session();
        session.handle(Inbound::UserFinal {
            text: "say hi".into(),
        });
        push_engine_event(&state, EngineEvent::TextDelta("hi".into()));
        push_engine_event(&state, EngineEvent::Finished);
        let events = session.pump();
        assert_eq!(
            events,
            vec![
                Outbound::State {
                    state: SessionState::Speaking
                },
                Outbound::Say {
                    text: "hi".into(),
                    done: false
                },
                Outbound::Say {
                    text: String::new(),
                    done: true
                },
                Outbound::State {
                    state: SessionState::Listening
                },
            ]
        );
    }

    #[test]
    fn stop_and_interrupt_cancel_the_engine() {
        let (mut session, state) = recording_session();
        session.handle(Inbound::UserFinal {
            text: "do something".into(),
        });
        assert_eq!(state.lock().expect("lock").cancels, 0);
        let stopped = session.handle(Inbound::SessionStop {
            reason: StopReason::Escape,
        });
        assert_eq!(
            stopped,
            vec![Outbound::State {
                state: SessionState::Idle
            }]
        );
        assert_eq!(state.lock().expect("lock").cancels, 1);

        session.handle(Inbound::SessionStart);
        session.handle(Inbound::UserFinal {
            text: "do something else".into(),
        });
        let interrupted = session.handle(Inbound::UserInterrupt);
        assert!(interrupted.iter().any(|event| matches!(
            event,
            Outbound::State {
                state: SessionState::Listening
            }
        )));
        assert_eq!(state.lock().expect("lock").cancels, 2);
    }

    #[test]
    fn screen_read_result_feeds_the_gate_so_send_waits_for_confirm() {
        let script = vec![
            EngineEvent::ToolCall(ToolCall {
                id: "call_read".into(),
                name: "screen.read".into(),
                args: json!({}),
            }),
            EngineEvent::ToolCall(ToolCall {
                id: "call_press".into(),
                name: "ui.press".into(),
                args: json!({"target": "#5"}),
            }),
            EngineEvent::Finished,
        ];
        let mut session = Session::new(scripted_with(script));
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
            speech: None,
        });
        let events = session.handle(Inbound::UserFinal {
            text: "read and send".into(),
        });
        assert_eq!(tool_calls(&events)[0].1, "screen.read");
        let read_result = session.handle(Inbound::ToolResult {
            id: "call_read".into(),
            ok: true,
            output: json!("#1 window Compose\n#5 button Send"),
            error: None,
        });
        assert!(tool_calls(&read_result).is_empty());
        let Some(Outbound::Confirm { id, text, target }) = read_result
            .iter()
            .find(|event| matches!(event, Outbound::Confirm { .. }))
        else {
            panic!("expected a confirm, got {read_result:?}");
        };
        assert_eq!(text, "Send this?");
        assert_eq!(target, &Some(Target::Element("#5".into())));
        let confirm_id = id.clone();

        // Denying fails the step and the press is never sent.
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

        // A second turn asks again; allowing sends the press.
        session.handle(Inbound::UserFinal {
            text: "read and send".into(),
        });
        let read_result = session.handle(Inbound::ToolResult {
            id: "call_read".into(),
            ok: true,
            output: json!("#1 window Compose\n#5 button Send"),
            error: None,
        });
        let confirm_id = read_result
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
        assert_eq!(calls[0].1, "ui.press");
        assert_eq!(calls[0].2, json!({"target": "#5"}));
    }

    #[test]
    fn tool_results_and_screen_context_reach_the_engine() {
        let (mut session, state) = recording_session();
        session.handle(Inbound::UserFinal {
            text: "read the screen".into(),
        });
        push_engine_event(
            &state,
            EngineEvent::ToolCall(ToolCall {
                id: "call_read".into(),
                name: "screen.read".into(),
                args: json!({}),
            }),
        );
        let events = session.pump();
        assert_eq!(tool_calls(&events)[0].1, "screen.read");
        let result = session.handle(Inbound::ToolResult {
            id: "call_read".into(),
            ok: true,
            output: json!({"text": "#1 window Notes\n#2 button Done"}),
            error: None,
        });
        assert!(result.iter().any(|event| matches!(
            event,
            Outbound::Step {
                status: StepStatus::Done,
                ..
            }
        )));
        {
            let state = state.lock().expect("lock");
            assert_eq!(state.outcomes.len(), 1);
            assert_eq!(state.outcomes[0].id, "call_read");
            assert!(state.outcomes[0].ok);
        }
        session.handle(Inbound::UserFinal {
            text: "now write hello".into(),
        });
        let state = state.lock().expect("lock");
        let turn = state.turns.last().expect("turn");
        assert_eq!(
            turn.context.screen.as_deref(),
            Some("#1 window Notes\n#2 button Done")
        );
        assert_eq!(
            turn.context.recent_steps,
            vec![RecentStep {
                label: "Read the screen".into(),
                status: StepStatus::Done,
            }]
        );
    }

    #[test]
    fn shell_subset_drives_the_engine_tool_list() {
        let state = std::sync::Arc::new(std::sync::Mutex::new(RecorderState::default()));
        let factory_state = state.clone();
        let mut session =
            Session::new(move |_, _| Ok(Box::new(RecordingEngine::new(factory_state.clone()))));
        hello(&mut session, &["screen.read", "wait"]);
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
            speech: None,
        });
        session.handle(Inbound::UserFinal {
            text: "summarise this".into(),
        });
        let tools = state.lock().expect("lock").tools.clone();
        assert_eq!(tools, vec!["screen.read", "wait"]);
    }

    #[test]
    fn denied_and_unimplemented_calls_report_outcomes_to_the_engine() {
        let (mut session, state) = recording_session();
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings {
                blocked_apps: vec!["Mail".into()],
                ..Settings::default()
            },
            speech: None,
        });
        session.handle(Inbound::UserFinal {
            text: "please open Mail for me".into(),
        });
        push_engine_event(
            &state,
            EngineEvent::ToolCall(ToolCall {
                id: "call_mail".into(),
                name: "app.open".into(),
                args: json!({"name": "Mail"}),
            }),
        );
        let events = session.pump();
        assert!(tool_calls(&events).is_empty());
        assert!(events.iter().any(|event| matches!(
            event,
            Outbound::Say { text, done: true } if text.contains("can't do that")
        )));
        {
            let state = state.lock().expect("lock");
            assert_eq!(state.outcomes.len(), 1);
            assert_eq!(state.outcomes[0].id, "call_mail");
            assert!(!state.outcomes[0].ok);
            assert!(
                state.outcomes[0]
                    .error
                    .as_deref()
                    .is_some_and(|e| e.contains("never-touch"))
            );
        }
    }

    fn says(events: &[Outbound]) -> Vec<String> {
        events
            .iter()
            .filter_map(|event| match event {
                Outbound::Say { text, .. } if !text.is_empty() => Some(text.clone()),
                _ => None,
            })
            .collect()
    }

    fn errors(events: &[Outbound]) -> Vec<ErrorCode> {
        events
            .iter()
            .filter_map(|event| match event {
                Outbound::Error { code, .. } => Some(*code),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn interrupt_keeps_the_engine_and_its_conversation() {
        let builds = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let counted = builds.clone();
        let state = std::sync::Arc::new(std::sync::Mutex::new(RecorderState::default()));
        let factory_state = state.clone();
        let mut session = Session::new(move |_, _| {
            counted.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(Box::new(RecordingEngine::new(factory_state.clone())))
        });
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
            speech: None,
        });
        session.handle(Inbound::UserFinal {
            text: "tell me a story".into(),
        });
        let interrupted = session.handle(Inbound::UserInterrupt);
        assert_eq!(states(&interrupted), vec![SessionState::Listening]);
        session.handle(Inbound::UserFinal {
            text: "what about a shorter one".into(),
        });
        assert_eq!(builds.load(std::sync::atomic::Ordering::SeqCst), 1);
        let recorded = state.lock().expect("lock");
        assert_eq!(recorded.turns.len(), 2);
        assert!(recorded.cancels >= 1);
    }

    #[test]
    fn interrupt_drops_an_unanswered_confirm_and_ignores_its_late_answer() {
        let mut session = Session::new(scripted_with(vec![
            EngineEvent::ToolCall(ToolCall {
                id: "c-call".into(),
                name: "ui.drag".into(),
                args: json!({"from": {"x": 1, "y": 1}, "to": {"x": 5, "y": 5}}),
            }),
            EngineEvent::Finished,
        ]));
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
            speech: None,
        });
        let asked = session.handle(Inbound::UserFinal {
            text: "drag that over".into(),
        });
        let confirm_id = asked
            .iter()
            .find_map(|event| match event {
                Outbound::Confirm { id, .. } => Some(id.clone()),
                _ => None,
            })
            .expect("confirm");
        let interrupted = session.handle(Inbound::UserInterrupt);
        assert_eq!(states(&interrupted), vec![SessionState::Listening]);
        let late = session.handle(Inbound::ConfirmResult {
            id: confirm_id,
            allow: true,
        });
        assert!(late.is_empty(), "{late:?}");
        assert!(tool_calls(&late).is_empty());
    }

    #[test]
    fn a_late_result_from_a_replaced_turn_is_ignored_quietly() {
        let mut session = started();
        hello(&mut session, &all_tools());
        let first = session.handle(Inbound::UserFinal {
            text: "open Safari".into(),
        });
        let (old_id, _, _) = tool_calls(&first).remove(0);
        session.handle(Inbound::UserFinal {
            text: "open Notes".into(),
        });
        let late = session.handle(Inbound::ToolResult {
            id: old_id,
            ok: true,
            output: Value::Null,
            error: None,
        });
        assert!(late.is_empty(), "{late:?}");
        let unknown = session.handle(Inbound::ToolResult {
            id: "never-sent".into(),
            ok: true,
            output: Value::Null,
            error: None,
        });
        assert_eq!(errors(&unknown), vec![ErrorCode::UnknownTool]);
    }

    #[test]
    fn changing_the_brain_mid_turn_ends_the_turn() {
        let (mut session, _state) = recording_session();
        let thinking = session.handle(Inbound::UserFinal {
            text: "what's on my calendar".into(),
        });
        assert_eq!(states(&thinking), vec![SessionState::Thinking]);
        let mut other = brain();
        other.model = "another-model".into();
        let changed = session.handle(Inbound::Config {
            brain: Some(other),
            settings: Settings::default(),
            speech: None,
        });
        assert_eq!(states(&changed), vec![SessionState::Listening]);
    }

    #[test]
    fn a_failed_instant_call_without_a_brain_says_what_failed() {
        let mut session = started();
        hello(&mut session, &all_tools());
        let events = session.handle(Inbound::UserFinal {
            text: "open the pod bay doors".into(),
        });
        let (id, name, _) = tool_calls(&events).remove(0);
        assert_eq!(name, "app.open");
        let failed = session.handle(Inbound::ToolResult {
            id,
            ok: false,
            output: json!({"message": "app not found"}),
            error: Some("bad_message".into()),
        });
        assert_eq!(says(&failed), vec!["I couldn't open the pod bay doors."]);
        assert_eq!(states(&failed), vec![SessionState::Listening]);
    }

    #[test]
    fn a_failed_instant_call_falls_back_to_the_model() {
        let mut session = Session::new(scripted_with(vec![
            EngineEvent::ToolCall(ToolCall {
                id: "m1".into(),
                name: "url.open".into(),
                args: json!({"url": "https://example.com/downloads"}),
            }),
            EngineEvent::TextDelta("Opened.".into()),
            EngineEvent::Finished,
        ]));
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
            speech: None,
        });
        let events = session.handle(Inbound::UserFinal {
            text: "open my downloads folder".into(),
        });
        let (id, name, _) = tool_calls(&events).remove(0);
        assert_eq!(name, "app.open");
        let failed = session.handle(Inbound::ToolResult {
            id,
            ok: false,
            output: Value::Null,
            error: Some("bad_message".into()),
        });
        assert!(states(&failed).contains(&SessionState::Thinking));
        let calls = tool_calls(&failed);
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0].1, "url.open");
        assert!(!states(&failed).contains(&SessionState::Listening));
        let done = session.handle(Inbound::ToolResult {
            id: calls[0].0.clone(),
            ok: true,
            output: Value::Null,
            error: None,
        });
        assert_eq!(says(&done), vec!["Opened."]);
        assert_eq!(states(&done).last(), Some(&SessionState::Listening));
    }

    #[test]
    fn a_missing_permission_is_named_once_and_raised_to_the_shell() {
        let mut session = Session::new(scripted_with(vec![
            EngineEvent::ToolCall(ToolCall {
                id: "r1".into(),
                name: "screen.read".into(),
                args: json!({}),
            }),
            EngineEvent::ToolCall(ToolCall {
                id: "r2".into(),
                name: "screen.read".into(),
                args: json!({}),
            }),
            EngineEvent::Finished,
        ]));
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
            speech: None,
        });
        session.handle(Inbound::UserFinal {
            text: "what's on screen".into(),
        });
        let first = session.handle(Inbound::ToolResult {
            id: "r1".into(),
            ok: false,
            output: json!({"permission": "screen_recording"}),
            error: Some("permission_missing".into()),
        });
        assert_eq!(
            says(&first),
            vec!["Flash needs the Screen Recording permission for that."]
        );
        assert_eq!(errors(&first), vec![ErrorCode::PermissionMissing]);
        let second = session.handle(Inbound::ToolResult {
            id: "r2".into(),
            ok: false,
            output: json!({"permission": "screen_recording"}),
            error: Some("permission_missing".into()),
        });
        assert!(says(&second).is_empty(), "{second:?}");
        assert_eq!(errors(&second), vec![ErrorCode::PermissionMissing]);
    }

    #[test]
    fn an_os_block_asks_the_user_to_do_the_step() {
        let mut session = started();
        hello(&mut session, &all_tools());
        let events = session.handle(Inbound::UserFinal {
            text: "open Safari".into(),
        });
        let (id, _, _) = tool_calls(&events).remove(0);
        let blocked = session.handle(Inbound::ToolResult {
            id,
            ok: false,
            output: Value::Null,
            error: Some("blocked_by_os".into()),
        });
        assert_eq!(errors(&blocked), vec![ErrorCode::BlockedByOs]);
        assert_eq!(says(&blocked).len(), 1);
        assert!(says(&blocked)[0].contains("do it yourself"));
    }

    #[test]
    fn a_runaway_tool_loop_is_stopped() {
        let mut script: Vec<EngineEvent> = (0..MAX_CALLS_PER_TURN + 5)
            .map(|n| {
                EngineEvent::ToolCall(ToolCall {
                    id: format!("w{n}"),
                    name: "wait".into(),
                    args: json!({"ms": 1}),
                })
            })
            .collect();
        script.push(EngineEvent::Finished);
        let mut session = Session::new(scripted_with(script));
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
            speech: None,
        });
        let mut events = session.handle(Inbound::UserFinal {
            text: "wait a lot".into(),
        });
        let mut calls = 0;
        while let Some((id, _, _)) = tool_calls(&events).pop() {
            calls += 1;
            assert!(calls <= MAX_CALLS_PER_TURN, "too many calls ran");
            events = session.handle(Inbound::ToolResult {
                id,
                ok: true,
                output: Value::Null,
                error: None,
            });
        }
        assert_eq!(calls, MAX_CALLS_PER_TURN);
        assert_eq!(errors(&events), vec![ErrorCode::BrainFailed]);
        assert_eq!(states(&events).last(), Some(&SessionState::Listening));
    }

    #[test]
    fn permission_titles_read_naturally() {
        assert_eq!(permission_title("accessibility"), "Accessibility");
        assert_eq!(permission_title("screen_recording"), "Screen Recording");
        assert_eq!(permission_title("speech recognition"), "Speech Recognition");
    }

    /// Polls `pump` until a worker event arrives; tests never wait on the network.
    fn pump_until_result(session: &mut Session) -> Outbound {
        let deadline = Instant::now() + std::time::Duration::from_secs(3);
        loop {
            if let Some(event) = session.pump().into_iter().next() {
                return event;
            }
            assert!(Instant::now() < deadline, "no worker result arrived");
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
    }

    #[test]
    fn brain_models_answers_outside_a_session_with_sorted_unique_ids() {
        let mut session = Session::default();
        session.set_models_lister(|_| {
            Ok(vec![
                "zeta".into(),
                "Alpha".into(),
                "alpha".into(),
                " ".into(),
            ])
        });
        assert!(
            session
                .handle(Inbound::BrainModels {
                    id: "m1".into(),
                    brain: brain(),
                })
                .is_empty()
        );
        assert_eq!(
            pump_until_result(&mut session),
            Outbound::BrainModelsResult {
                id: "m1".into(),
                ok: true,
                models: vec!["Alpha".into(), "zeta".into()],
                error: None,
            }
        );
    }

    #[test]
    fn brain_models_failures_carry_a_safe_code() {
        let mut session = Session::default();
        session.set_models_lister(|_| {
            Err(EngineError::new(
                ErrorCode::BrainFailed,
                "provider returned HTTP 401",
            ))
        });
        session.handle(Inbound::BrainModels {
            id: "m2".into(),
            brain: brain(),
        });
        assert_eq!(
            pump_until_result(&mut session),
            Outbound::BrainModelsResult {
                id: "m2".into(),
                ok: false,
                models: Vec::new(),
                error: Some(ProviderError::status(ProviderErrorCode::Unauthorized, 401)),
            }
        );
    }

    fn cloud_speech() -> SpeechConfig {
        let provider = crate::protocol::SpeechProvider {
            kind: crate::protocol::SpeechKind::OpenaiCompatible,
            base_url: None,
            model: Some("whisper-1".into()),
            voice: None,
            api_key: Some("sk-speech".into()),
        };
        SpeechConfig {
            transcribe: Some(provider.clone()),
            synthesize: Some(provider),
        }
    }

    #[test]
    fn speech_requests_answer_with_safe_codes_and_limits() {
        let mut session = Session::default();
        let outcome = session.handle(Inbound::SpeechTranscribe {
            id: "s1".into(),
            pcm16: "AAAA".into(),
            rate: 16_000,
            language: None,
        });
        assert_eq!(
            outcome,
            vec![Outbound::SpeechTranscript {
                id: "s1".into(),
                ok: false,
                text: String::new(),
                error: Some(ProviderError::new(ProviderErrorCode::NoProvider)),
            }]
        );
        let outcome = session.handle(Inbound::SpeechSynthesize {
            id: "s2".into(),
            text: "Done.".into(),
            voice: None,
        });
        assert_eq!(
            outcome,
            vec![Outbound::SpeechAudio {
                id: "s2".into(),
                ok: false,
                pcm16: String::new(),
                rate: 0,
                error: Some(ProviderError::new(ProviderErrorCode::NoProvider)),
            }]
        );

        session.handle(Inbound::Config {
            brain: None,
            settings: Settings::default(),
            speech: Some(Box::new(cloud_speech())),
        });
        let bad_rate = session.handle(Inbound::SpeechTranscribe {
            id: "s3".into(),
            pcm16: "AAAA".into(),
            rate: 4_000,
            language: None,
        });
        assert!(matches!(
            &bad_rate[0],
            Outbound::SpeechTranscript { error: Some(error), .. }
                if error.code == ProviderErrorCode::BadRequest
        ));
        let too_long = "A".repeat(1_300_000);
        let too_large = session.handle(Inbound::SpeechTranscribe {
            id: "s4".into(),
            pcm16: too_long,
            rate: 8_000,
            language: None,
        });
        assert!(matches!(
            &too_large[0],
            Outbound::SpeechTranscript { error: Some(error), .. }
                if error.code == ProviderErrorCode::TooLarge
        ));
        session.set_speech_runner(|job| match job {
            SpeechJob::Transcribe {
                id, pcm16, rate, ..
            } => Outbound::SpeechTranscript {
                id,
                ok: true,
                text: format!("{}@{rate}", pcm16.len()),
                error: None,
            },
            SpeechJob::Synthesize { id, .. } => Outbound::SpeechAudio {
                id,
                ok: true,
                pcm16: "AAAA".into(),
                rate: 24_000,
                error: None,
            },
        });
        assert!(
            session
                .handle(Inbound::SpeechTranscribe {
                    id: "s5".into(),
                    pcm16: "AAAAAA".into(),
                    rate: 16_000,
                    language: Some("en".into()),
                })
                .is_empty()
        );
        assert_eq!(
            pump_until_result(&mut session),
            Outbound::SpeechTranscript {
                id: "s5".into(),
                ok: true,
                text: "6@16000".into(),
                error: None,
            }
        );
        let empty_text = session.handle(Inbound::SpeechSynthesize {
            id: "s6".into(),
            text: "   ".into(),
            voice: None,
        });
        assert!(matches!(
            &empty_text[0],
            Outbound::SpeechAudio { error: Some(error), .. }
                if error.code == ProviderErrorCode::BadRequest
        ));
        let long_text = "a".repeat(SPEECH_MAX_TEXT_CHARS + 1);
        let too_much_text = session.handle(Inbound::SpeechSynthesize {
            id: "s7".into(),
            text: long_text,
            voice: None,
        });
        assert!(matches!(
            &too_much_text[0],
            Outbound::SpeechAudio { error: Some(error), .. }
                if error.code == ProviderErrorCode::TooLarge
        ));
        assert!(
            session
                .handle(Inbound::SpeechSynthesize {
                    id: "s8".into(),
                    text: "Done.".into(),
                    voice: Some("alloy".into()),
                })
                .is_empty()
        );
        assert_eq!(
            pump_until_result(&mut session),
            Outbound::SpeechAudio {
                id: "s8".into(),
                ok: true,
                pcm16: "AAAA".into(),
                rate: 24_000,
                error: None,
            }
        );
        let debug = format!("{:?}", cloud_speech());
        assert!(!debug.contains("sk-speech"));
    }

    #[test]
    fn user_frames_are_only_accepted_inside_a_session_and_within_limits() {
        let mut session = Session::default();
        let outside = session.handle(Inbound::UserFrame {
            jpeg: "AAAA".into(),
            width: 100,
            height: 100,
        });
        assert_eq!(errors(&outside), vec![ErrorCode::NotInSession]);

        session.handle(Inbound::SessionStart);
        let too_wide = session.handle(Inbound::UserFrame {
            jpeg: "AAAA".into(),
            width: MAX_FRAME_SIDE + 1,
            height: 100,
        });
        assert_eq!(errors(&too_wide), vec![ErrorCode::BadMessage]);
        let empty = session.handle(Inbound::UserFrame {
            jpeg: String::new(),
            width: 100,
            height: 100,
        });
        assert_eq!(errors(&empty), vec![ErrorCode::BadMessage]);
        let bad = session.handle(Inbound::UserFrame {
            jpeg: "not base64!".into(),
            width: 100,
            height: 100,
        });
        assert_eq!(errors(&bad), vec![ErrorCode::BadMessage]);
        let first = session.handle(Inbound::UserFrame {
            jpeg: "AAAA".into(),
            width: 100,
            height: 100,
        });
        assert!(first.is_empty(), "{first:?}");
        // Frames faster than one a second are dropped quietly.
        let second = session.handle(Inbound::UserFrame {
            jpeg: "AAAA".into(),
            width: 100,
            height: 100,
        });
        assert!(second.is_empty(), "{second:?}");
    }

    #[test]
    fn a_user_stop_ends_the_session() {
        let mut session = started();
        let events = session.handle(Inbound::SessionStop {
            reason: StopReason::User,
        });
        assert_eq!(
            events,
            vec![Outbound::State {
                state: SessionState::Idle
            }]
        );
    }

    #[test]
    fn a_point_click_on_a_framed_send_button_asks_like_a_reference() {
        let script = vec![
            EngineEvent::ToolCall(ToolCall {
                id: "call_read".into(),
                name: "screen.read".into(),
                args: json!({}),
            }),
            EngineEvent::ToolCall(ToolCall {
                id: "call_click".into(),
                name: "ui.click".into(),
                args: json!({"target": {"x": 800, "y": 660}}),
            }),
            EngineEvent::Finished,
        ];
        let mut session = Session::new(scripted_with(script));
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
            speech: None,
        });
        let events = session.handle(Inbound::UserFinal {
            text: "click send".into(),
        });
        assert_eq!(tool_calls(&events)[0].1, "screen.read");
        let read_result = session.handle(Inbound::ToolResult {
            id: "call_read".into(),
            ok: true,
            output: json!(
                "app \"Compose\" com.example.compose\n#1 window \"New Message\" @100,100,800,600\n#3 button \"Send\" @760,650,100,32"
            ),
            error: None,
        });
        assert!(tool_calls(&read_result).is_empty());
        assert!(
            read_result.iter().any(|event| matches!(
                event,
                Outbound::Confirm { text, target: Some(Target::Point { x, y }), .. }
                    if text == "Send this?" && *x == 800.0 && *y == 660.0
            )),
            "{read_result:?}"
        );
    }

    #[test]
    fn a_step_inside_a_blocked_app_is_denied_and_never_dispatched() {
        let script = vec![
            EngineEvent::ToolCall(ToolCall {
                id: "call_read".into(),
                name: "screen.read".into(),
                args: json!({}),
            }),
            EngineEvent::ToolCall(ToolCall {
                id: "call_press".into(),
                name: "ui.press".into(),
                args: json!({"target": "#2"}),
            }),
            EngineEvent::Finished,
        ];
        let mut session = Session::new(scripted_with(script));
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings {
                blocked_apps: vec!["com.example.compose".into()],
                ..Settings::default()
            },
            speech: None,
        });
        session.handle(Inbound::UserFinal {
            text: "press cancel".into(),
        });
        let read_result = session.handle(Inbound::ToolResult {
            id: "call_read".into(),
            ok: true,
            output: json!(
                "app \"Compose\" com.example.compose\n#1 window \"New Message\" @0,0,800,600\n#2 button \"Cancel\" @10,10,80,30"
            ),
            error: None,
        });
        assert!(tool_calls(&read_result).is_empty());
        assert!(
            !read_result
                .iter()
                .any(|event| matches!(event, Outbound::Confirm { .. }))
        );
        assert!(read_result.iter().any(|event| matches!(
            event,
            Outbound::Step { id, status: StepStatus::Failed, .. } if id == "call_press"
        )));
        assert!(read_result.iter().any(
            |event| matches!(event, Outbound::Say { text, .. } if text.contains("never-touch"))
        ));
    }

    #[test]
    fn a_named_background_read_asks_before_typing_into_the_frontmost_app() {
        let script = vec![
            EngineEvent::ToolCall(ToolCall {
                id: "call_read".into(),
                name: "screen.read".into(),
                args: json!({"app": "Notes"}),
            }),
            EngineEvent::ToolCall(ToolCall {
                id: "call_type".into(),
                name: "ui.type".into(),
                args: json!({"text": "hello"}),
            }),
            EngineEvent::Finished,
        ];
        let mut session = Session::new(scripted_with(script));
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
            speech: None,
        });
        let events = session.handle(Inbound::UserFinal {
            text: "write hello".into(),
        });
        assert_eq!(tool_calls(&events)[0].1, "screen.read");
        let read_result = session.handle(Inbound::ToolResult {
            id: "call_read".into(),
            ok: true,
            output: json!(
                "app \"Notes\" com.apple.Notes\n#1 window \"Notes\" @0,0,400,300\n#2 button \"Done\" @10,10,60,30"
            ),
            error: None,
        });
        assert!(
            tool_calls(&read_result).is_empty(),
            "named read must not let typing reach the frontmost app without asking: {read_result:?}"
        );
        assert!(
            read_result.iter().any(|event| matches!(
                event,
                Outbound::Confirm { text, .. }
                    if text == "I can't tell which app is on screen. Continue?"
            )),
            "{read_result:?}"
        );

        // An unqualified read of the frontmost app clears the unknown state.
        let script = vec![
            EngineEvent::ToolCall(ToolCall {
                id: "call_named".into(),
                name: "screen.read".into(),
                args: json!({"app": "Notes"}),
            }),
            EngineEvent::ToolCall(ToolCall {
                id: "call_front".into(),
                name: "screen.read".into(),
                args: json!({}),
            }),
            EngineEvent::ToolCall(ToolCall {
                id: "call_type".into(),
                name: "ui.type".into(),
                args: json!({"text": "hello"}),
            }),
            EngineEvent::Finished,
        ];
        let mut session = Session::new(scripted_with(script));
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
            speech: None,
        });
        session.handle(Inbound::UserFinal {
            text: "write hello".into(),
        });
        session.handle(Inbound::ToolResult {
            id: "call_named".into(),
            ok: true,
            output: json!(
                "app \"Notes\" com.apple.Notes\n#1 window \"Notes\" @0,0,400,300\n#2 button \"Done\" @10,10,60,30"
            ),
            error: None,
        });
        let next = session.handle(Inbound::ToolResult {
            id: "call_front".into(),
            ok: true,
            output: json!(
                "app \"Notes\" com.apple.Notes\n#1 window \"Notes\" @0,0,400,300\n#2 button \"Done\" @10,10,60,30"
            ),
            error: None,
        });
        let calls = tool_calls(&next);
        assert_eq!(calls.len(), 1, "{next:?}");
        assert_eq!(calls[0].1, "ui.type");
    }

    #[test]
    fn a_point_click_remembers_the_password_field_so_typing_asks() {
        let script = vec![
            EngineEvent::ToolCall(ToolCall {
                id: "call_read".into(),
                name: "screen.read".into(),
                args: json!({}),
            }),
            EngineEvent::ToolCall(ToolCall {
                id: "call_click".into(),
                name: "ui.click".into(),
                args: json!({"target": {"x": 150, "y": 110}}),
            }),
            EngineEvent::ToolCall(ToolCall {
                id: "call_type".into(),
                name: "ui.type".into(),
                args: json!({"text": "hunter2"}),
            }),
            EngineEvent::Finished,
        ];
        let mut session = Session::new(scripted_with(script));
        hello(&mut session, &all_tools());
        session.handle(Inbound::SessionStart);
        session.handle(Inbound::Config {
            brain: Some(brain()),
            settings: Settings::default(),
            speech: None,
        });
        session.handle(Inbound::UserFinal {
            text: "sign in".into(),
        });
        let read = session.handle(Inbound::ToolResult {
            id: "call_read".into(),
            ok: true,
            output: json!(
                "app \"Login\" com.example.login\n#1 window \"Sign in\" @0,0,400,300\n#2 field \"Password\" @100,100,200,30"
            ),
            error: None,
        });
        let click_confirm = read
            .iter()
            .find_map(|event| match event {
                Outbound::Confirm { id, text, .. } => Some((id.clone(), text.clone())),
                _ => None,
            })
            .expect("click on the password field asks first");
        assert_eq!(click_confirm.1, "Use this password or payment field?");
        let allowed = session.handle(Inbound::ConfirmResult {
            id: click_confirm.0,
            allow: true,
        });
        let calls = tool_calls(&allowed);
        assert_eq!(calls[0].1, "ui.click");
        let typed = session.handle(Inbound::ToolResult {
            id: "call_click".into(),
            ok: true,
            output: Value::Null,
            error: None,
        });
        assert!(
            tool_calls(&typed).is_empty(),
            "typing after a point click on the password field must ask: {typed:?}"
        );
        assert!(
            typed.iter().any(|event| matches!(
                event,
                Outbound::Confirm { text, .. } if text == "Use this password or payment field?"
            )),
            "{typed:?}"
        );
    }
}
