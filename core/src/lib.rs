//! Flash's core: everything that is the same on every operating system.
//!
//! A platform shell (the Mac app today) links this library and talks to it
//! through the C functions below, exchanging the JSON messages in [`protocol`].
//! The C header is `include/flash_core.h`.
//!
//! [`flash_core_send`] never blocks: it parses the message and pushes it onto a
//! channel. One core thread owns the [`Session`] and is the only thread that
//! runs the shell's callback. [`flash_core_free`] closes the channel and joins
//! that thread, so no callback runs after it returns.

pub mod catalog;
pub mod engine;
pub mod gate;
pub mod instant;
pub mod prompt;
pub mod protocol;
pub mod session;

use protocol::{ErrorCode, Inbound, Outbound};
use session::Session;
use std::ffi::{c_char, c_void};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;

/// Called with one UTF-8 JSON event. `json` is valid only during the call.
/// It may run on any thread; the shell hops to its UI thread itself.
pub type EventCallback = extern "C" fn(context: *mut c_void, json: *const c_char, length: usize);

/// Shared with the core thread only; the context pointer belongs to the shell,
/// which promises it is safe to pass back on that thread.
struct Sink {
    callback: EventCallback,
    context: *mut c_void,
}

// SAFETY: the shell's contract for `context` is that it may be passed to the
// callback from any thread.
unsafe impl Send for Sink {}

impl Sink {
    fn emit(&self, event: &Outbound) {
        let Ok(json) = serde_json::to_vec(event) else {
            return;
        };
        (self.callback)(self.context, json.as_ptr().cast(), json.len());
    }
}

enum Command {
    Message(Inbound),
    /// The bytes were not a valid message; the core thread reports why.
    Rejected(String),
    /// An engine has events waiting; drain them.
    Wake,
    /// Stop the core thread and drop the session.
    Shutdown,
}

pub struct FlashCore {
    sender: Mutex<Option<Sender<Command>>>,
    thread: Mutex<Option<JoinHandle<()>>>,
}

fn run(mut session: Session, rx: Receiver<Command>, sink: Sink) {
    while let Ok(command) = rx.recv() {
        match command {
            Command::Message(message) => {
                for event in session.handle(message) {
                    sink.emit(&event);
                }
            }
            Command::Wake => {
                for event in session.pump() {
                    sink.emit(&event);
                }
            }
            Command::Rejected(reason) => sink.emit(&Outbound::Error {
                code: ErrorCode::BadMessage,
                message: reason,
            }),
            Command::Shutdown => break,
        }
    }
}

/// Creates a core. Free it with [`flash_core_free`].
#[unsafe(no_mangle)]
pub extern "C" fn flash_core_new(callback: EventCallback, context: *mut c_void) -> *mut FlashCore {
    let (tx, rx) = channel();
    let sink = Sink { callback, context };
    let mut session = Session::default();
    let wake_tx = tx.clone();
    session.set_waker(Arc::new(move || {
        let _ = wake_tx.send(Command::Wake);
    }));
    let thread = std::thread::Builder::new()
        .name("flash-core".into())
        .spawn(move || run(session, rx, sink));
    match thread {
        Ok(handle) => Box::into_raw(Box::new(FlashCore {
            sender: Mutex::new(Some(tx)),
            thread: Mutex::new(Some(handle)),
        })),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Sends one JSON message. Returns 0 on success and -1 if the message was
/// rejected; the reason arrives as an `error` event. Never blocks on the
/// network or a model: it only parses and enqueues.
///
/// # Safety
/// `core` must come from [`flash_core_new`] and `json` must point to `length`
/// readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn flash_core_send(
    core: *const FlashCore,
    json: *const c_char,
    length: usize,
) -> i32 {
    if core.is_null() || (json.is_null() && length > 0) {
        return -1;
    }
    // SAFETY: the caller guarantees both pointers per the contract above.
    let core = unsafe { &*core };
    let bytes: &[u8] = if length == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(json.cast::<u8>(), length) }
    };
    let rejected = match serde_json::from_slice::<Inbound>(bytes) {
        Ok(message) => Command::Message(message),
        Err(err) => Command::Rejected(rejection_reason(&err)),
    };
    let accepted = matches!(rejected, Command::Message(_));
    let sender = match core.sender.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    };
    let queued = sender.as_ref().is_some_and(|tx| tx.send(rejected).is_ok());
    if queued && accepted { 0 } else { -1 }
}

/// Why a message was rejected, safe for logs. serde's own text can quote the
/// offending value, which may be what the user said, so only its category and
/// position are kept.
fn rejection_reason(err: &serde_json::Error) -> String {
    let kind = match err.classify() {
        serde_json::error::Category::Io => "unreadable",
        serde_json::error::Category::Syntax => "not valid JSON",
        serde_json::error::Category::Data => "not a known message",
        serde_json::error::Category::Eof => "incomplete JSON",
    };
    format!("{kind} at line {} column {}", err.line(), err.column())
}

/// Frees a core. No callback runs after this returns.
///
/// # Safety
/// `core` must come from [`flash_core_new`] and must not be used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn flash_core_free(core: *mut FlashCore) {
    if core.is_null() {
        return;
    }
    // SAFETY: ownership returns from the shell exactly once.
    let core = unsafe { Box::from_raw(core) };
    // Close the channel so the core thread drains what is queued and exits,
    // then wait for it. After the join nothing can call the shell back.
    let sender = match core.sender.lock() {
        Ok(mut guard) => guard.take(),
        Err(poisoned) => poisoned.into_inner().take(),
    };
    if let Some(sender) = &sender {
        let _ = sender.send(Command::Shutdown);
    }
    drop(sender);
    let thread = match core.thread.lock() {
        Ok(mut guard) => guard.take(),
        Err(poisoned) => poisoned.into_inner().take(),
    };
    if let Some(handle) = thread {
        let _ = handle.join();
    }
}

/// The core's version as a static NUL-terminated string.
#[unsafe(no_mangle)]
pub extern "C" fn flash_core_version() -> *const c_char {
    concat!(env!("CARGO_PKG_VERSION"), "\0").as_ptr().cast()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;
    use std::ffi::CStr;
    use std::sync::atomic::{AtomicPtr, AtomicUsize, Ordering};
    use std::sync::{Condvar, Mutex as StdMutex};
    use std::time::{Duration, Instant};

    /// Per-test event recorder passed as the callback context. `follow_up`
    /// sends one message from inside the callback the first time the event
    /// count reaches `after` — the protocol allows send from a callback.
    struct Recorder {
        events: StdMutex<Vec<String>>,
        changed: Condvar,
        calls: AtomicUsize,
        after: usize,
        follow_up: &'static str,
        core: AtomicPtr<FlashCore>,
    }

    impl Recorder {
        fn new() -> Box<Recorder> {
            Box::new(Recorder {
                events: StdMutex::new(Vec::new()),
                changed: Condvar::new(),
                calls: AtomicUsize::new(0),
                after: usize::MAX,
                follow_up: "",
                core: AtomicPtr::new(std::ptr::null_mut()),
            })
        }

        fn wait_for(&self, count: usize) -> Vec<String> {
            let deadline = Instant::now() + Duration::from_secs(5);
            let mut events = match self.events.lock() {
                Ok(guard) => guard,
                Err(poisoned) => poisoned.into_inner(),
            };
            while events.len() < count {
                let left = deadline.saturating_duration_since(Instant::now());
                if left.is_zero() {
                    break;
                }
                let (guard, _) = match self.changed.wait_timeout(events, left) {
                    Ok(pair) => pair,
                    Err(poisoned) => poisoned.into_inner(),
                };
                events = guard;
            }
            events.clone()
        }

        fn calls(&self) -> usize {
            self.calls.load(Ordering::SeqCst)
        }
    }

    extern "C" fn record(context: *mut c_void, json: *const c_char, length: usize) {
        if context.is_null() || json.is_null() {
            return;
        }
        // SAFETY: every test passes a live `Recorder` as the context until
        // after `flash_core_free` returns.
        let recorder = unsafe { &*context.cast::<Recorder>() };
        let bytes = unsafe { std::slice::from_raw_parts(json.cast::<u8>(), length) };
        let Ok(text) = std::str::from_utf8(bytes) else {
            return;
        };
        let count = {
            let mut events = match recorder.events.lock() {
                Ok(guard) => guard,
                Err(poisoned) => poisoned.into_inner(),
            };
            events.push(text.to_owned());
            recorder.changed.notify_all();
            recorder.calls.fetch_add(1, Ordering::SeqCst) + 1
        };
        if count == recorder.after && !recorder.follow_up.is_empty() {
            let core = recorder.core.load(Ordering::SeqCst);
            let message = recorder.follow_up;
            if !core.is_null() {
                let _ = unsafe {
                    flash_core_send(core.cast_const(), message.as_ptr().cast(), message.len())
                };
            }
        }
    }

    fn send(core: *const FlashCore, json: &str) -> i32 {
        unsafe { flash_core_send(core, json.as_ptr().cast(), json.len()) }
    }

    fn json_events(raw: &[String]) -> Vec<Value> {
        raw.iter()
            .map(|event| serde_json::from_str(event).expect("event is JSON"))
            .collect()
    }

    fn core_with(recorder: &mut Box<Recorder>) -> *mut FlashCore {
        let core = flash_core_new(record, (&mut **recorder as *mut Recorder).cast());
        recorder.core.store(core, Ordering::SeqCst);
        core
    }

    #[test]
    fn round_trip_through_the_c_abi() {
        let mut recorder = Recorder::new();
        let core = core_with(&mut recorder);
        assert!(!core.is_null());

        assert_eq!(
            send(
                core,
                r#"{"type":"hello","protocol":1,"shell":"test","tools":["app.open","screen.read"]}"#
            ),
            0
        );
        assert_eq!(send(core, r#"{"type":"session.start"}"#), 0);
        assert_eq!(
            send(core, r#"{"type":"user.final","text":"open Safari"}"#),
            0
        );
        let events = json_events(&recorder.wait_for(5));
        assert_eq!(events[0]["type"], "hello");
        assert_eq!(events[0]["protocol"], 1);
        assert_eq!(events[0]["core"], env!("CARGO_PKG_VERSION"));
        assert_eq!(
            events[1],
            serde_json::json!({"type": "state", "state": "listening"})
        );
        assert_eq!(
            events[2],
            serde_json::json!({"type": "state", "state": "acting"})
        );
        assert_eq!(events[3]["type"], "step");
        assert_eq!(events[3]["status"], "running");
        assert_eq!(
            events[4],
            serde_json::json!({
                "type": "tool.call",
                "id": "i1",
                "name": "app.open",
                "args": {"name": "Safari"}
            })
        );

        assert_eq!(send(core, "not json"), -1);
        let events = json_events(&recorder.wait_for(6));
        assert_eq!(events[5]["type"], "error");
        assert_eq!(events[5]["code"], "bad_message");

        unsafe { flash_core_free(core) };
    }

    #[test]
    fn rejections_never_quote_the_message() {
        let mut recorder = Recorder::new();
        let core = core_with(&mut recorder);
        assert_eq!(
            send(
                core,
                r#"{"type":"user.final","text":7,"secret words":"private"}"#
            ),
            -1
        );
        assert_eq!(
            send(core, r#"{"type":"session.stop","reason":"private words"}"#),
            -1
        );
        let events = json_events(&recorder.wait_for(2));
        for event in &events {
            assert_eq!(event["code"], "bad_message");
            let message = event["message"].as_str().expect("message");
            assert!(!message.contains("private"), "{message}");
        }
        unsafe { flash_core_free(core) };
    }

    #[test]
    fn null_and_empty_inputs_are_rejected() {
        let mut recorder = Recorder::new();
        let core = core_with(&mut recorder);
        assert_eq!(send(std::ptr::null(), r#"{"type":"session.start"}"#), -1);
        assert_eq!(unsafe { flash_core_send(core, std::ptr::null(), 4) }, -1);
        assert_eq!(send(core, ""), -1);
        let events = json_events(&recorder.wait_for(1));
        assert_eq!(events[0]["code"], "bad_message");
        unsafe { flash_core_free(core) };
    }

    #[test]
    fn send_from_inside_the_callback_does_not_deadlock() {
        let mut recorder = Recorder::new();
        recorder.after = 1;
        recorder.follow_up = r#"{"type":"session.stop","reason":"menu"}"#;
        let core = core_with(&mut recorder);
        assert_eq!(send(core, r#"{"type":"session.start"}"#), 0);
        let events = json_events(&recorder.wait_for(2));
        assert_eq!(events[0]["state"], "listening");
        assert_eq!(
            events[1],
            serde_json::json!({"type": "state", "state": "idle"})
        );
        unsafe { flash_core_free(core) };
    }

    #[test]
    fn no_callback_runs_after_free() {
        let mut recorder = Recorder::new();
        let core = core_with(&mut recorder);
        assert_eq!(send(core, r#"{"type":"session.start"}"#), 0);
        assert_eq!(
            send(core, r#"{"type":"user.final","text":"open Notes"}"#),
            0
        );
        let _ = recorder.wait_for(1);
        unsafe { flash_core_free(core) };
        let after_free = recorder.calls();
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(recorder.calls(), after_free);
    }

    #[test]
    fn free_is_null_safe() {
        unsafe { flash_core_free(std::ptr::null_mut()) };
    }

    #[test]
    fn version_is_static_and_nul_terminated() {
        let version = unsafe { CStr::from_ptr(flash_core_version()) };
        assert_eq!(version.to_str().expect("utf-8"), env!("CARGO_PKG_VERSION"));
    }
}
