//! The engine host behind C functions for Swift, as upstream's Android app has it behind JNI
//! (packages/android/natives/rust/src/engine_host.rs). The page's stream messages go in as
//! JSON; the host's answers come back as JSON through the callback.
//!
//! A panic unwinding out of an `extern "C"` function ends the app, so each one here runs its body
//! under `guarded` and answers as if it failed instead. One on the engine's own threads ends only
//! that thread. The hook `aio_engine_set_logger` installs logs either. As the Apple TV app's has it.

use std::collections::HashSet;
use std::ffi::{CStr, CString, c_char, c_void};
use std::panic::{self, AssertUnwindSafe};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use host::{Held, Host, Profile};

/// How long a new host waits for the one stopped before it to let go of the state folder.
const LET_GO: Duration = Duration::from_secs(5);
/// How long a stop waits for it, with iOS about to suspend the app.
const STOPPING: Duration = Duration::from_secs(2);

/// iOS takes a suspended app's sockets, the host's loopback listener among them, whose accept loop
/// then fails for good. So the app stops the host before that and starts another once it's back.
static STATE: Mutex<State> = Mutex::new(State {
    running: None,
    stopping: None,
});

struct State {
    running: Option<Running>,
    /// The host stopped last, until it has let go of everything.
    stopping: Option<Arc<Stopped>>,
}

struct Running {
    host: Arc<Host>,
    /// The downloads still waiting for an address, each with a handle of the host.
    waiting: Arc<Mutex<HashSet<String>>>,
    stopped: Arc<Stopped>,
    /// Set as it's stopped: what it still says is of streams that are gone.
    quiet: Arc<AtomicBool>,
}

/// Whether a host has finished stopping. Its worker owns the closure it speaks through and drops it
/// once the engines have let go of the state folder, and the `Gone` in it with it.
#[derive(Default)]
struct Stopped {
    done: Mutex<bool>,
    told: Condvar,
}

impl Stopped {
    /// Whether it had stopped within `longest`.
    fn wait(&self, longest: Duration) -> bool {
        let done = self.done.lock().unwrap_or_else(|e| e.into_inner());
        let (done, _) = self
            .told
            .wait_timeout_while(done, longest, |done| !*done)
            .unwrap_or_else(|e| e.into_inner());
        *done
    }
}

struct Gone(Arc<Stopped>);

impl Drop for Gone {
    fn drop(&mut self) {
        *self.0.done.lock().unwrap_or_else(|e| e.into_inner()) = true;
        self.0.told.notify_all();
    }
}

fn state() -> MutexGuard<'static, State> {
    STATE.lock().unwrap_or_else(|e| e.into_inner())
}

/// Called on the host's own threads with a message for the page, as JSON. The text is only
/// valid during the call.
pub type Emit = extern "C" fn(context: *mut c_void, json: *const c_char);

struct Listener {
    emit: Emit,
    context: *mut c_void,
}

// The context is the app's, which takes calls from any thread.
unsafe impl Send for Listener {}
unsafe impl Sync for Listener {}

fn text(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().ok().map(str::to_owned)
}

/// `body`'s answer, or `failed` if it panicked.
fn guarded<T>(failed: T, body: impl FnOnce() -> T) -> T {
    panic::catch_unwind(AssertUnwindSafe(body)).unwrap_or(failed)
}

/// The engine's release, to free with `aio_engine_free`.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_version() -> *mut c_char {
    CString::new(host::VERSION).map_or(std::ptr::null_mut(), CString::into_raw)
}

/// Gets a log line, valid only during the call, on one of the engine's threads.
pub type OnLine = extern "C" fn(line: *const c_char);

/// Sends the engine's log lines at Info and above to `on_line`, as "LEVEL target: message", panics
/// included, which otherwise go to a standard error nobody reads. Once per process; false when a
/// logger was already set.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_set_logger(on_line: OnLine) -> bool {
    struct Logger(OnLine);
    impl log::Log for Logger {
        fn enabled(&self, metadata: &log::Metadata) -> bool {
            metadata.level() <= log::Level::Info
        }
        fn log(&self, record: &log::Record) {
            if !self.enabled(record.metadata()) {
                return;
            }
            let line = format!("{} {}: {}", record.level(), record.target(), record.args());
            if let Ok(line) = CString::new(line.replace('\0', "")) {
                (self.0)(line.as_ptr());
            }
        }
        fn flush(&self) {}
    }
    guarded(false, || {
        let set = log::set_boxed_logger(Box::new(Logger(on_line))).is_ok();
        if set {
            log::set_max_level(log::LevelFilter::Info);
            panic::set_hook(Box::new(|info| log::error!("panicked: {info}")));
        }
        set
    })
}

/// Starts the host unless one runs, keeping its state and cache in `dir`, once the one stopped
/// before it has let go of them. `profile` is `phone`, `tv`, `lite` or `desktop`. True once it runs,
/// false when it couldn't start. `emit` gets `context` with each message of this host's.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_start(
    dir: *const c_char,
    profile: *const c_char,
    emit: Emit,
    context: *mut c_void,
) -> bool {
    guarded(false, || start(dir, profile, emit, context))
}

fn start(
    dir: *const c_char,
    profile: *const c_char,
    emit: Emit,
    context: *mut c_void,
) -> bool {
    let mut state = state();
    if state.running.is_some() {
        return true;
    }
    let Some(dir) = text(dir) else { return false };
    let profile = match text(profile).as_deref() {
        Some("tv") => Profile::Tv,
        Some("lite") => Profile::Lite,
        Some("desktop") => Profile::Desktop,
        _ => Profile::Phone,
    };
    if let Some(stopping) = state.stopping.take() {
        stopping.wait(LET_GO);
    }
    let listener = Listener { emit, context };
    let stopped = Arc::new(Stopped::default());
    let quiet = Arc::new(AtomicBool::new(false));
    let (gone, hushed) = (Gone(stopped.clone()), quiet.clone());
    let started = Host::start(dir.into(), profile, move |message| {
        let (listener, _held) = (&listener, &gone);
        if hushed.load(Ordering::Acquire) {
            return;
        }
        if let Ok(json) = CString::new(message.to_json()) {
            (listener.emit)(listener.context, json.as_ptr());
        }
    });
    let Ok(host) = started else { return false };
    state.running = Some(Running {
        host: Arc::new(host),
        waiting: Arc::default(),
        stopped,
        quiet,
    });
    true
}

/// Stops the host, with every stream it serves; `aio_engine_start` starts another. Waits up to two
/// seconds for it to have let go. False when none ran.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_stop() -> bool {
    guarded(false, stop)
}

fn stop() -> bool {
    let mut state = state();
    let Some(Running {
        host,
        waiting,
        stopped,
        quiet,
    }) = state.running.take()
    else {
        return false;
    };
    quiet.store(true, Ordering::Release);
    // Its worker quits with its last handle, which a download still waiting has too until it's let go.
    // More than once, as one can still be about to ask.
    let since = Instant::now();
    loop {
        let keys = waiting.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if keys.is_empty() || since.elapsed() >= STOPPING {
            break;
        }
        for key in &keys {
            host.release(key);
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    drop(host);
    if !stopped.wait(STOPPING) {
        state.stopping = Some(stopped);
    }
    true
}

/// A page message as JSON; false when it is none of the host's, or the host isn't running.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_send(json: *const c_char) -> bool {
    guarded(false, || match (&state().running, text(json)) {
        (Some(running), Some(json)) => running.host.send_json(&json),
        _ => false,
    })
}

/// Opens a release's file for a download, under the app's own `key`, and waits up to `timeout_ms` for the
/// address to read it at: `{"url"}` or `{"error"}`, to free with `aio_engine_free`. `held` is JSON with
/// the page's `torrent` or `usenet`, and `choose`. A torrent's file is served only as verified. It stays
/// open until `aio_engine_release` or a stop, whatever the page closes.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_hold(
    key: *const c_char,
    held: *const c_char,
    timeout_ms: u64,
) -> *mut c_char {
    let held = guarded(Err("the stream engine panicked".into()), || {
        hold(text(key), text(held), Duration::from_millis(timeout_ms))
    });
    let answer = match held {
        Ok(url) => serde_json::json!({ "url": url }),
        Err(error) => serde_json::json!({ "error": error }),
    };
    CString::new(answer.to_string()).map_or(std::ptr::null_mut(), CString::into_raw)
}

fn hold(key: Option<String>, held: Option<String>, timeout: Duration) -> Result<String, String> {
    let (Some(key), Some(held)) = (key, held) else {
        return Err("nothing to hold".into());
    };
    let held: Held = serde_json::from_str(&held).map_err(|e| e.to_string())?;
    // Not under the lock, which a stop and the page's messages take meanwhile.
    let (host, waiting) = match &state().running {
        Some(running) => {
            let keys = &running.waiting;
            keys.lock().unwrap_or_else(|e| e.into_inner()).insert(key.clone());
            (running.host.clone(), keys.clone())
        }
        None => return Err("the engine isn't running".into()),
    };
    let answer = host.hold(&key, held, timeout);
    waiting.lock().unwrap_or_else(|e| e.into_inner()).remove(&key);
    answer
}

/// Closes a file `aio_engine_hold` opened, or stops waiting for it.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_release(key: *const c_char) {
    guarded((), || {
        if let (Some(running), Some(key)) = (&state().running, text(key)) {
            running.host.release(&key);
        }
    })
}

/// Frees text this library gave out.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_free(text: *mut c_char) {
    if !text.is_null() {
        drop(unsafe { CString::from_raw(text) });
    }
}
