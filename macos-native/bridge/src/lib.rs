//! C ABI over the LocalSend core for the native macOS app.
//! See `include/localsend_bridge.h`.

mod engine;
mod identity;
mod link;
mod paths;
mod protocol;
mod receive;
mod send;

use engine::{Engine, Msg};
use protocol::{Command, Config, Event};
use std::ffi::{CStr, CString, c_char, c_void};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::runtime::Runtime;
use tokio::sync::{mpsc, oneshot};

pub type Callback = extern "C" fn(*mut c_void, *const c_char);

struct Target {
    callback: Callback,
    context: *mut c_void,
}

// SAFETY: the context is only passed back to the callback, which the header
// requires to accept calls from any thread.
unsafe impl Send for Target {}

/// Delivers events to the app.
#[derive(Clone)]
struct Emitter(Arc<Mutex<Option<Target>>>);

impl Emitter {
    fn emit(&self, event: &Event) {
        let Ok(json) = serde_json::to_string(event) else {
            return;
        };
        // JSON escapes NUL, so this cannot fail.
        let Ok(json) = CString::new(json) else {
            return;
        };
        let target = self.0.lock().unwrap_or_else(|err| err.into_inner());
        if let Some(target) = target.as_ref() {
            (target.callback)(target.context, json.as_ptr());
        }
    }

    /// No event is delivered any more once this has returned.
    fn close(&self) {
        *self.0.lock().unwrap_or_else(|err| err.into_inner()) = None;
    }
}

struct Handle {
    runtime: Runtime,
    tx: mpsc::UnboundedSender<Msg>,
    emitter: Emitter,
}

/// Returns NULL when no identity could be generated.
#[unsafe(no_mangle)]
pub extern "C" fn localsend_generate_identity() -> *mut c_char {
    identity::generate()
        .ok()
        .and_then(|identity| CString::new(identity.to_string()).ok())
        .map_or(std::ptr::null_mut(), CString::into_raw)
}

/// # Safety
/// `string` must come from this library and must not be used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn localsend_free_string(string: *mut c_char) {
    if !string.is_null() {
        drop(unsafe { CString::from_raw(string) });
    }
}

/// # Safety
/// `config_json` must be a valid C string. `context` must stay valid until
/// [`localsend_stop`] has returned.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn localsend_start(
    config_json: *const c_char,
    callback: Callback,
    context: *mut c_void,
) -> *mut c_void {
    let emitter = Emitter(Arc::new(Mutex::new(Some(Target { callback, context }))));
    let config = unsafe { CStr::from_ptr(config_json) }.to_bytes();
    let start = || -> anyhow::Result<Handle> {
        let config: Config = serde_json::from_slice(config)?;
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .thread_name("localsend")
            .enable_all()
            .build()?;
        let tx = runtime.block_on(Engine::start(config, emitter.clone()))?;
        Ok(Handle {
            runtime,
            tx,
            emitter: emitter.clone(),
        })
    };
    match start() {
        Ok(handle) => Box::into_raw(Box::new(handle)).cast(),
        Err(err) => {
            emitter.emit(&Event::Failed {
                error: format!("{err:#}"),
            });
            std::ptr::null_mut()
        }
    }
}

/// # Safety
/// `engine` must come from [`localsend_start`] and not be stopped yet.
/// `command_json` must be a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn localsend_command(engine: *mut c_void, command_json: *const c_char) {
    let handle = unsafe { &*engine.cast::<Handle>() };
    let json = unsafe { CStr::from_ptr(command_json) }.to_bytes();
    match serde_json::from_slice::<Command>(json) {
        Ok(command) => drop(handle.tx.send(Msg::Command(command))),
        Err(err) => eprintln!("localsend-bridge: invalid command: {err}"),
    }
}

/// # Safety
/// `engine` must come from [`localsend_start`] and must not be used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn localsend_stop(engine: *mut c_void) {
    let handle = unsafe { Box::from_raw(engine.cast::<Handle>()) };
    let (done_tx, done_rx) = oneshot::channel();
    if handle.tx.send(Msg::Stop(done_tx)).is_ok() {
        handle.runtime.block_on(async {
            let _ = tokio::time::timeout(Duration::from_secs(5), done_rx).await;
        });
    }
    handle.emitter.close();
    handle.runtime.shutdown_timeout(Duration::from_secs(1));
}
