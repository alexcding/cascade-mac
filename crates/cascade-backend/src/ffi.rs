//! C ABI for hosting the backend inside a native app process.
//!
//! The native macOS app links this crate as a static library and dispatches its
//! API calls straight into the axum `Router` (no TCP hop, no child process), so
//! every route, model and contract stays exactly what the web client sees. A
//! loopback listener on an ephemeral port is still served for the things that
//! must reach the backend over HTTP: webhook forwarders, agent hooks and the
//! web renderer during development. Its port is published in `.server-port` as
//! before.
//!
//! Every entry point catches panics: unwinding across the boundary is undefined
//! behaviour and would take the host app down with it.
use std::{
    collections::HashMap,
    ffi::{c_char, c_void, CStr, CString},
    net::Ipv4Addr,
    panic::{catch_unwind, AssertUnwindSafe},
    path::PathBuf,
    sync::{
        atomic::{AtomicU64, Ordering},
        Mutex,
    },
    time::Duration,
};

use axum::{
    body::Body,
    http::{header, HeaderValue, Method, Request},
    Router,
};
pub use crate::device::embedded::SimulatorPacket;
pub use tokio_util::sync::{CancellationToken as VideoToken, DropGuard as VideoGuard};
pub use tokio_util::sync::{CancellationToken as SearchToken, DropGuard as SearchGuard};
use tokio::{net::TcpListener, runtime::Runtime, sync::oneshot, task::JoinHandle};
use tower::ServiceExt;

use crate::{build_app, cli, recovery, AppState, Database};

/// Receives one response per `cascade_backend_request`, on a runtime thread.
/// `content_type` may be null; `body` is valid only for the duration of the call.
pub type ResponseCallback = Option<
    unsafe extern "C" fn(ctx: *mut c_void, status: i32, content_type: *const c_char, body: *const u8, len: usize),
>;
/// Receives one broadcast event (the JSON the SSE route would put in `data:`).
pub type EventCallback = Option<unsafe extern "C" fn(ctx: *mut c_void, json: *const u8, len: usize)>;
/// Called exactly once when a subscription ends, however it ends, so the host can
/// release `ctx`.
pub type DropCallback = Option<unsafe extern "C" fn(ctx: *mut c_void)>;

pub struct CascadeBackend {
    runtime: Runtime,
    state: AppState,
    router: Router,
    port: u16,
    port_file: PathBuf,
    subscriptions: Mutex<HashMap<u64, JoinHandle<()>>>,
    next_subscription: AtomicU64,
    shutdown: Mutex<Option<oneshot::Sender<()>>>,
    server: Mutex<Option<JoinHandle<()>>>,
    _lease: Option<recovery::NativeLease>,
}

/// Raw host pointers are opaque tokens to us; the host promises they stay valid
/// until the matching callback has run (responses) or the drop callback fires.
#[derive(Clone, Copy)]
struct HostContext(*mut c_void);
unsafe impl Send for HostContext {}
unsafe impl Sync for HostContext {}
impl HostContext {
    // Closures must capture the whole wrapper (Send), never the raw field.
    fn ptr(self) -> *mut c_void {
        self.0
    }
}

struct SubscriptionGuard {
    ctx: HostContext,
    dropped: DropCallback,
}
impl Drop for SubscriptionGuard {
    fn drop(&mut self) {
        if let Some(dropped) = self.dropped {
            unsafe { dropped(self.ctx.ptr()) };
        }
    }
}

fn c_string(value: &str) -> CString {
    CString::new(value.replace('\0', " ")).expect("interior NUL removed")
}

unsafe fn write_error(out: *mut *mut c_char, message: String) {
    if !out.is_null() {
        *out = c_string(&message).into_raw();
    }
}

unsafe fn read_str<'a>(value: *const c_char) -> Result<&'a str, String> {
    if value.is_null() {
        return Err("null string".into());
    }
    CStr::from_ptr(value).to_str().map_err(|_| "string is not UTF-8".into())
}

fn start(data_dir: PathBuf, packaged: bool, instance_id: Option<String>) -> anyhow::Result<CascadeBackend> {
    use anyhow::Context;
    let _ = tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .with_target(false)
        .try_init();
    std::fs::create_dir_all(&data_dir)
        .with_context(|| format!("create data directory {}", data_dir.display()))?;
    let lease = if packaged { Some(recovery::prepare_packaged(&data_dir)?) } else { None };
    // The host's thread runs what the `block_on`s below run and makes the threads started here
    // (the stores, the shell probe): none may hand the host's signal mask on to a child.
    let _unblocked = cli::SignalsUnblocked::new();
    let runtime = cli::runtime().context("start the backend runtime")?;
    // Pollers and forwarders spawn onto the ambient runtime, as they do under main.rs.
    let _entered = runtime.enter();
    let listener = runtime
        .block_on(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)))
        .context("bind a loopback port for webhooks and hooks")?;
    let port = listener.local_addr()?.port();
    let database = Database::open(&data_dir)?;
    // Off the request path: the first poll and the first warm-up must not wait on the shell.
    cli::prime_shell_environment();
    let state = AppState::new(database, instance_id);
    let port_file = data_dir.join(".server-port");
    std::fs::write(&port_file, port.to_string())
        .with_context(|| format!("write {}", port_file.display()))?;
    runtime.block_on(crate::start_background(&state, port));
    if let Err(error) = state.gateway.configure(port, &data_dir) {
        tracing::error!(error = %format!("{error:#}"), "gateway: agents get no tools");
    }
    state.gateway.register_all();
    crate::start_devices(&state, &data_dir);
    runtime.block_on(crate::chat::start(&state, &data_dir));
    let router = build_app(state.clone());
    let (shutdown, stopped) = oneshot::channel::<()>();
    let served = router.clone();
    let server = runtime.spawn(async move {
        let _ = axum::serve(listener, served)
            .with_graceful_shutdown(async { let _ = stopped.await; })
            .await;
    });
    tracing::info!("Cascade backend embedded; loopback listener at http://127.0.0.1:{port}");
    Ok(CascadeBackend {
        runtime,
        state,
        router,
        port,
        port_file,
        subscriptions: Mutex::new(HashMap::new()),
        next_subscription: AtomicU64::new(1),
        shutdown: Mutex::new(Some(shutdown)),
        server: Mutex::new(Some(server)),
        _lease: lease,
    })
}

/// Starts the backend on `data_dir`. Returns 0 and writes the handle to `out`;
/// otherwise returns 1 and writes a message to `error` (free with
/// `cascade_string_free`). `instance_id` may be null.
///
/// # Safety
/// `data_dir` and `instance_id` are NUL-terminated strings; `out` and `error`
/// are writable or null.
#[no_mangle]
pub unsafe extern "C" fn cascade_backend_start(
    data_dir: *const c_char,
    packaged: i32,
    instance_id: *const c_char,
    out: *mut *mut CascadeBackend,
    error: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| -> Result<CascadeBackend, String> {
        let dir = PathBuf::from(read_str(data_dir)?);
        let instance = if instance_id.is_null() { None } else { Some(read_str(instance_id)?.to_owned()) };
        start(dir, packaged != 0, instance).map_err(|e| format!("{e:#}"))
    }));
    match result {
        Ok(Ok(backend)) => {
            if out.is_null() {
                drop(backend);
                write_error(error, "output handle pointer is null".into());
                return 1;
            }
            *out = Box::into_raw(Box::new(backend));
            0
        }
        Ok(Err(message)) => {
            write_error(error, message);
            1
        }
        Err(_) => {
            write_error(error, "the backend panicked while starting".into());
            1
        }
    }
}

/// The loopback port the embedded backend also serves on (webhooks, hooks, web UI).
///
/// # Safety
/// `backend` came from `cascade_backend_start` and has not been stopped.
#[no_mangle]
pub unsafe extern "C" fn cascade_backend_port(backend: *const CascadeBackend) -> u16 {
    if backend.is_null() { 0 } else { (*backend).port }
}

/// Owns the host's response callback until it has run exactly once. Dropped
/// undelivered (a request task discarded at stop), it answers 503 so the host
/// never waits on a reply that cannot come.
struct PendingResponse {
    ctx: HostContext,
    callback: unsafe extern "C" fn(*mut c_void, i32, *const c_char, *const u8, usize),
    delivered: bool,
}
impl PendingResponse {
    fn deliver(&mut self, status: i32, content_type: Option<CString>, bytes: Vec<u8>) {
        if self.delivered {
            return;
        }
        self.delivered = true;
        let callback = self.callback;
        let ctx = self.ctx;
        let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
            callback(
                ctx.ptr(),
                status,
                content_type.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()),
                bytes.as_ptr(),
                bytes.len(),
            )
        }));
    }
}
impl Drop for PendingResponse {
    fn drop(&mut self) {
        if !self.delivered {
            let (status, kind, body) = error_response(503, "the backend stopped before answering");
            self.deliver(status, kind, body);
        }
    }
}

fn error_response(status: i32, message: &str) -> (i32, Option<CString>, Vec<u8>) {
    let body = serde_json::json!({ "error": message }).to_string().into_bytes();
    (status, Some(c_string("application/json")), body)
}

/// Dispatches one request into the router. `path_and_query` is the request
/// target (`/api/projects?x=1`); `body` may be null with `body_len` 0. The
/// callback runs exactly once, on a runtime thread, with the response.
///
/// # Safety
/// Strings are NUL-terminated and `body` is readable for `body_len` bytes for
/// the duration of this call (it is copied); `ctx` stays valid until the
/// callback has returned.
#[no_mangle]
pub unsafe extern "C" fn cascade_backend_request(
    backend: *const CascadeBackend,
    method: *const c_char,
    path_and_query: *const c_char,
    body: *const u8,
    body_len: usize,
    ctx: *mut c_void,
    callback: ResponseCallback,
) {
    let Some(callback) = callback else { return };
    let mut pending = PendingResponse { ctx: HostContext(ctx), callback, delivered: false };
    let prepared = catch_unwind(AssertUnwindSafe(|| -> Result<(Method, String, Vec<u8>), String> {
        if backend.is_null() {
            return Err("backend handle is null".into());
        }
        let method = Method::from_bytes(read_str(method)?.as_bytes()).map_err(|e| e.to_string())?;
        let target = read_str(path_and_query)?.to_owned();
        if !target.starts_with('/') {
            return Err("request target must start with '/'".into());
        }
        let bytes = if body.is_null() || body_len == 0 {
            Vec::new()
        } else {
            std::slice::from_raw_parts(body, body_len).to_vec()
        };
        Ok((method, target, bytes))
    }));
    let (method, target, bytes) = match prepared {
        Ok(Ok(values)) => values,
        Ok(Err(message)) => {
            let (status, kind, body) = error_response(400, &message);
            return pending.deliver(status, kind, body);
        }
        Err(_) => {
            let (status, kind, body) = error_response(500, "the backend panicked while reading the request");
            return pending.deliver(status, kind, body);
        }
    };
    let backend = &*backend;
    backend.dispatch(method, target, bytes, None, move |status, kind, body| pending.deliver(status, kind, body));
}

impl CascadeBackend {
    /// A Rust host owns the same runtime and packaged data lease as the C host.
    pub fn open(data_dir: PathBuf) -> anyhow::Result<Self> {
        start(data_dir, true, None)
    }

    pub fn request(&self, method: &str, target: String, bytes: Vec<u8>,
                   reply: impl FnOnce(i32, Vec<u8>) + Send + 'static) {
        let Ok(method) = Method::from_bytes(method.as_bytes()) else {
            return reply(400, error_response(400, "invalid method").2);
        };
        self.dispatch(method, target, bytes, None, move |status, _, body| reply(status, body));
    }

    /// Paired draft exchanges are private to the authenticated requester.
    /// Keep the body off the event stream and let the host answer once.
    pub fn session_input(&self, receive: impl Fn(&str, &[u8], DictationReply) + Send + Sync + 'static) {
        let _ = self.state.remote.dictation.set(Box::new(receive));
    }

    /// Only the embedded host can confirm that a run is unused on this Mac.
    pub fn prune_runs(&self, automation: String, current: String, candidates: Vec<String>,
                      unused: impl Fn(crate::Session) -> bool + Send + Clone + 'static) {
        let app = self.state.clone();
        self.runtime.spawn(async move {
            for id in candidates.into_iter().take(3) {
                let _ = crate::removal::prune_run(&app, &automation, &current, &id, unused.clone()).await;
            }
        });
    }

    /// The Rust host receives compressed packets only while its pane is visible.
    pub fn simulator_video(&self, udid: String, cancel: VideoToken,
                           receive: impl FnMut(Result<SimulatorPacket<'_>, &'static str>) -> bool + Send + 'static) {
        let manager = self.state.device.supported().cloned();
        self.runtime.spawn(crate::device::embedded::watch(manager, udid, cancel, receive));
    }

    /// An abandoned search drops its router future. Mutating requests always
    /// run to completion, even after the originating screen has gone away.
    pub fn search(&self, bytes: Vec<u8>, token: SearchToken,
                  reply: impl FnOnce(i32, Vec<u8>) + Send + 'static) {
        self.dispatch(Method::POST, "/api/search".into(), bytes, Some(token),
                      move |status, _, body| reply(status, body));
    }

    fn dispatch(&self, method: Method, target: String, bytes: Vec<u8>, cancel: Option<SearchToken>,
                reply: impl FnOnce(i32, Option<CString>, Vec<u8>) + Send + 'static) {
        let router = self.router.clone();
        self.runtime.spawn(async move {
            let outcome = AssertUnwindSafe(async move {
                let mut request = Request::builder().method(method).uri(target);
                if !bytes.is_empty() {
                    request = request.header(header::CONTENT_TYPE, HeaderValue::from_static("application/json"));
                }
                let request = request.body(Body::from(bytes)).map_err(|e| e.to_string())?;
                let call = router.oneshot(request);
                let response = if let Some(token) = cancel {
                    tokio::select! {
                        biased;
                        _ = token.cancelled() => return Ok((499, None, Vec::new())),
                        response = call => response,
                    }
                } else {
                    call.await
                }.unwrap_or_else(|never| match never {});
                let status = response.status().as_u16() as i32;
                let content_type = response
                    .headers()
                    .get(header::CONTENT_TYPE)
                    .and_then(|v| v.to_str().ok())
                    .map(c_string);
                let body = axum::body::to_bytes(response.into_body(), usize::MAX)
                    .await
                    .map_err(|e| e.to_string())?;
                Ok::<_, String>((status, content_type, body.to_vec()))
            });
            match futures_util::FutureExt::catch_unwind(outcome).await {
                Ok(Ok((status, kind, body))) => reply(status, kind, body),
                Ok(Err(message)) => {
                    let (status, kind, body) = error_response(500, &message);
                    reply(status, kind, body)
                }
                Err(_) => {
                    let (status, kind, body) = error_response(500, "the backend panicked while handling the request");
                    reply(status, kind, body)
                }
            }
        });
    }

    /// Receive changes until shutdown. A lagged reader must reload its snapshots.
    pub fn listen(&self, receive: impl Fn(serde_json::Value) + Send + 'static) {
        let mut events = self.state.events.subscribe();
        self.runtime.spawn(async move {
            loop {
                match events.recv().await {
                    Ok(value) => receive(value),
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => receive(crate::Event::Reload.into()),
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                }
            }
        });
    }
}

/// Subscribes to broadcast events. Returns a subscription id (never 0) or 0 on
/// failure. `dropped` runs exactly once when the subscription ends: after
/// `cascade_backend_unsubscribe`, at `cascade_backend_stop`, or if the event
/// channel closes.
///
/// # Safety
/// `ctx` stays valid until `dropped` has run.
#[no_mangle]
pub unsafe extern "C" fn cascade_backend_subscribe(
    backend: *const CascadeBackend,
    ctx: *mut c_void,
    callback: EventCallback,
    dropped: DropCallback,
) -> u64 {
    let (Some(callback), false) = (callback, backend.is_null()) else {
        if let Some(dropped) = dropped {
            dropped(ctx);
        }
        return 0;
    };
    let backend = &*backend;
    let ctx = HostContext(ctx);
    let mut receiver = backend.state.events.subscribe();
    let id = backend.next_subscription.fetch_add(1, Ordering::Relaxed);
    // Built outside the future: a task aborted before its first poll drops its
    // captures without running its body, and the host must still get `dropped`.
    let guard = SubscriptionGuard { ctx, dropped };
    let task = backend.runtime.spawn(async move {
        let _guard = guard;
        loop {
            match receiver.recv().await {
                Ok(value) => {
                    let json = value.to_string();
                    let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
                        callback(ctx.ptr(), json.as_ptr(), json.len())
                    }));
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                    // Events were missed. A reload has the host refetch everything, rather than
                    // stay stale until the next change happens to be broadcast.
                    let json = crate::Event::lagged();
                    let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
                        callback(ctx.ptr(), json.as_ptr(), json.len())
                    }));
                }
                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
            }
        }
    });
    backend.subscriptions.lock().unwrap().insert(id, task);
    id
}

/// Ends a subscription; its `dropped` callback fires shortly after (asynchronously).
///
/// # Safety
/// `backend` came from `cascade_backend_start` and has not been stopped.
#[no_mangle]
pub unsafe extern "C" fn cascade_backend_unsubscribe(backend: *const CascadeBackend, id: u64) {
    if backend.is_null() {
        return;
    }
    if let Some(task) = (*backend).subscriptions.lock().unwrap().remove(&id) {
        task.abort();
    }
}

/// Stops forwarders, the loopback listener and every subscription, then frees
/// the handle. The handle must not be used afterwards.
///
/// # Safety
/// `backend` came from `cascade_backend_start` and is stopped exactly once.
#[no_mangle]
pub unsafe extern "C" fn cascade_backend_stop(backend: *mut CascadeBackend) {
    if backend.is_null() {
        return;
    }
    Box::from_raw(backend).shutdown();
}

impl CascadeBackend {
    pub fn shutdown(self) {
        let backend = self;
        let _ = catch_unwind(AssertUnwindSafe(|| {
            // The shutdown below runs on the host's thread, as `start` does.
            let _unblocked = cli::SignalsUnblocked::new();
            let subscriptions: Vec<_> = backend.subscriptions.lock().unwrap().drain().map(|(_, task)| task).collect();
            for task in &subscriptions {
                task.abort();
            }
            if let Some(shutdown) = backend.shutdown.lock().unwrap().take() {
                let _ = shutdown.send(());
            }
            let state = backend.state.clone();
            let server = backend.server.lock().unwrap().take();
            backend.runtime.block_on(async move {
                // Awaiting an aborted task guarantees its future (and the host
                // context guard) is dropped before the host sees stop() return.
                for task in subscriptions {
                    let _ = task.await;
                }
                state.forwarders.stop().await;
                state.chat.shutdown().await;
                crate::stop_devices(&state).await;
                if let Some(server) = server {
                    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
                }
            });
            let _ = std::fs::remove_file(&backend.port_file);
        }));
        let CascadeBackend { runtime, .. } = backend;
        runtime.shutdown_timeout(Duration::from_secs(2));
    }
}

/// Frees a string returned through an `error` out-parameter.
///
/// # Safety
/// `value` came from this library and is freed once.
#[no_mangle]
pub unsafe extern "C" fn cascade_string_free(value: *mut c_char) {
    if !value.is_null() {
        drop(CString::from_raw(value));
    }
}

pub type DictationReply = oneshot::Sender<Result<String, String>>;
type DictationCallback = unsafe extern "C" fn(usize, *const c_char, *const u8, usize);

/// Register the app's dictation and draft handlers for paired requests.
/// # Safety
/// The backend is live. The callback lasts for the process, copies its inputs
/// before returning and replies exactly once, even on decoding failure.
#[no_mangle]
pub unsafe extern "C" fn cascade_backend_dictation(backend: *const CascadeBackend, callback: DictationCallback) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let backend = &*backend;
        backend.session_input(move |client, bytes, reply| {
            let client = c_string(client);
            let ticket = Box::into_raw(Box::new(reply)) as usize;
            callback(ticket, client.as_ptr(), bytes.as_ptr(), bytes.len());
        });
    }));
}

/// # Safety
/// The ticket came from the callback above and is consumed once. The UTF-8
/// string is NUL terminated. The receiver may already have disconnected.
#[no_mangle]
pub unsafe extern "C" fn cascade_dictation_reply(ticket: usize, ok: i32, message: *const c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let reply = Box::from_raw(ticket as *mut DictationReply);
        let text = read_str(message).unwrap_or_default().to_owned();
        let _ = reply.send(if ok != 0 { Ok(text) } else { Err(text) });
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    struct Reply {
        status: i32,
        content_type: Option<String>,
        body: String,
    }

    unsafe extern "C" fn on_response(ctx: *mut c_void, status: i32, content_type: *const c_char, body: *const u8, len: usize) {
        let sender = &*(ctx as *const mpsc::Sender<Reply>);
        let content_type = if content_type.is_null() { None } else { Some(CStr::from_ptr(content_type).to_string_lossy().into_owned()) };
        let body = String::from_utf8_lossy(std::slice::from_raw_parts(body, len)).into_owned();
        sender.send(Reply { status, content_type, body }).unwrap();
    }
    unsafe extern "C" fn on_event(ctx: *mut c_void, json: *const u8, len: usize) {
        let sender = &*(ctx as *const mpsc::Sender<String>);
        sender.send(String::from_utf8_lossy(std::slice::from_raw_parts(json, len)).into_owned()).unwrap();
    }
    static DROPS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
    unsafe extern "C" fn on_dropped(ctx: *mut c_void) {
        drop(Box::from_raw(ctx as *mut mpsc::Sender<String>));
        DROPS.fetch_add(1, Ordering::SeqCst);
    }

    fn call(backend: *const CascadeBackend, method: &str, target: &str, body: &str) -> Reply {
        let (sender, receiver) = mpsc::channel();
        let sender = Box::new(sender);
        let method = CString::new(method).unwrap();
        let target = CString::new(target).unwrap();
        unsafe {
            cascade_backend_request(
                backend,
                method.as_ptr(),
                target.as_ptr(),
                body.as_ptr(),
                body.len(),
                &*sender as *const _ as *mut c_void,
                Some(on_response),
            );
        }
        receiver.recv_timeout(Duration::from_secs(10)).expect("response")
    }

    fn start_temp() -> (*mut CascadeBackend, tempfile::TempDir) {
        let dir = tempfile::tempdir().unwrap();
        let path = CString::new(dir.path().to_str().unwrap()).unwrap();
        let instance = CString::new("test-instance").unwrap();
        let mut handle: *mut CascadeBackend = std::ptr::null_mut();
        let mut error: *mut c_char = std::ptr::null_mut();
        let code = unsafe { cascade_backend_start(path.as_ptr(), 0, instance.as_ptr(), &mut handle, &mut error) };
        assert_eq!(code, 0, "start failed: {}", unsafe { CStr::from_ptr(error).to_string_lossy() });
        assert!(!handle.is_null());
        (handle, dir)
    }

    #[test]
    fn dispatches_requests_in_process_and_serves_a_loopback_port() {
        let (backend, dir) = start_temp();
        let port = unsafe { cascade_backend_port(backend) };
        assert!(port > 0);
        assert_eq!(std::fs::read_to_string(dir.path().join(".server-port")).unwrap(), port.to_string());

        let health = call(backend, "GET", "/api/backend/health", "");
        assert_eq!(health.status, 200);
        assert_eq!(health.content_type.as_deref(), Some("application/json"));
        let value: serde_json::Value = serde_json::from_str(&health.body).unwrap();
        assert_eq!(value["service"], "cascade");
        assert_eq!(value["instanceId"], "test-instance");
        assert_eq!(value["pid"], std::process::id());

        let projects = call(backend, "GET", "/api/projects", "");
        assert_eq!((projects.status, projects.body.as_str()), (200, "[]"));

        let created = call(backend, "POST", "/api/tasks", r#"{"id":"t","projectId":"p","workspace":"/tmp/w","worktree":"/tmp/w/t"}"#);
        assert_eq!(created.status, 200, "{}", created.body);
        let tasks = call(backend, "GET", "/api/tasks", "");
        let tasks: serde_json::Value = serde_json::from_str(&tasks.body).unwrap();
        assert_eq!(tasks[0]["id"], "t");
        let deleted = call(backend, "DELETE", "/api/tasks?id=t", "");
        assert_eq!(deleted.status, 200, "{}", deleted.body);
        let tasks = call(backend, "GET", "/api/tasks", "");
        assert_eq!((tasks.status, tasks.body.as_str()), (200, "[]"));
        let incomplete = call(backend, "POST", "/api/tasks", r#"{"id":"t"}"#);
        assert_eq!(incomplete.status, 400);

        let bad = call(backend, "GET", "/api/projects/missing", "");
        assert_eq!(bad.status, 404);
        let invalid = call(backend, "BOGUS METHOD", "/api/projects", "");
        assert_eq!(invalid.status, 400);
        let relative = call(backend, "GET", "api/projects", "");
        assert_eq!(relative.status, 400);

        // The loopback listener serves the same router for webhook forwarders.
        let over_tcp = std::net::TcpStream::connect(("127.0.0.1", port)).map(|mut s| {
            use std::io::{Read, Write};
            s.write_all(b"GET /api/backend/health HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n").unwrap();
            let mut out = String::new();
            s.read_to_string(&mut out).unwrap();
            out
        });
        assert!(over_tcp.unwrap().contains("\"service\":\"cascade\""));

        // A request still queued when the backend stops is answered, not dropped.
        let (sender, receiver) = mpsc::channel::<Reply>();
        let sender = Box::new(sender);
        let (method, target) = (CString::new("GET").unwrap(), CString::new("/api/projects").unwrap());
        unsafe {
            cascade_backend_request(backend, method.as_ptr(), target.as_ptr(), std::ptr::null(), 0,
                                    &*sender as *const _ as *mut c_void, Some(on_response));
            cascade_backend_stop(backend);
        }
        let late = receiver.recv_timeout(Duration::from_secs(5)).expect("queued request answered at stop");
        assert!(late.status == 200 || late.status == 503, "{}", late.body);
        assert!(!dir.path().join(".server-port").exists());
    }

    #[test]
    fn subscriptions_deliver_broadcasts_and_release_their_context() {
        let (backend, _dir) = start_temp();
        let (sender, receiver) = mpsc::channel::<String>();
        let ctx = Box::into_raw(Box::new(sender)) as *mut c_void;
        let drops = DROPS.load(Ordering::SeqCst);
        let id = unsafe { cascade_backend_subscribe(backend, ctx, Some(on_event), Some(on_dropped)) };
        assert!(id > 0);
        // Give the subscriber task a moment to attach before broadcasting.
        std::thread::sleep(Duration::from_millis(50));
        unsafe { (*backend).state.broadcast(serde_json::json!({"type":"test","projectId":"p1"})) };
        let event = receiver.recv_timeout(Duration::from_secs(5)).unwrap();
        assert_eq!(serde_json::from_str::<serde_json::Value>(&event).unwrap()["type"], "test");

        unsafe { cascade_backend_unsubscribe(backend, id) };
        // Dropping the guard frees the sender; the receiver then disconnects.
        assert_released(&receiver, drops + 1);

        // A subscription still open at stop is released the same way.
        let (sender, receiver) = mpsc::channel::<String>();
        let ctx = Box::into_raw(Box::new(sender)) as *mut c_void;
        let drops = DROPS.load(Ordering::SeqCst);
        assert!(unsafe { cascade_backend_subscribe(backend, ctx, Some(on_event), Some(on_dropped)) } > 0);
        unsafe { cascade_backend_stop(backend) };
        assert_released(&receiver, drops + 1);
    }

    #[test]
    fn a_terminal_browser_request_is_relayed_as_the_terminal_that_asked() {
        let (backend, _dir) = start_temp();
        let (sender, receiver) = mpsc::channel::<String>();
        let ctx = Box::into_raw(Box::new(sender)) as *mut c_void;
        let id = unsafe { cascade_backend_subscribe(backend, ctx, Some(on_event), Some(on_dropped)) };
        std::thread::sleep(Duration::from_millis(50));
        // As cascade-ptyd's helper sends it: curl's form encoding, `+` for a space.
        let reply = call(backend, "POST", "/api/hooks/open-url?url=https%3a%2f%2fexample.com%2fa+b%3fx%3d1%26y%3d2&runId=pty1-2", "");
        assert_eq!(reply.status, 204);
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        let event = loop {
            let raw = receiver.recv_timeout(deadline - std::time::Instant::now()).expect("open-url event");
            let event: serde_json::Value = serde_json::from_str(&raw).unwrap();
            if event["type"] == "terminal-open-url" { break event; }
        };
        assert_eq!(event["url"], "https://example.com/a b?x=1&y=2");
        assert_eq!(event["runId"], "pty1-2");
        assert_eq!(call(backend, "POST", "/api/hooks/open-url?url=&runId=pty1-2", "").status, 400);
        // Only a web address: the helper sends nothing else, and a page must not open a file.
        assert_eq!(call(backend, "POST", "/api/hooks/open-url?url=file%3a%2f%2f%2fetc%2fpasswd&runId=pty1-2", "").status, 400);
        // A web page may send this POST without a preflight; its origin is refused.
        let port = unsafe { cascade_backend_port(backend) };
        let mut stream = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
        use std::io::{Read, Write};
        write!(stream, "POST /api/hooks/open-url?url=https%3a%2f%2fexample.com&runId=pty1-2 HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://evil.example\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        assert!(response.starts_with("HTTP/1.1 403"), "{response}");
        unsafe { cascade_backend_unsubscribe(backend, id) };
        // With no app listening, the helper is told to open the link itself.
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        let mut status = 0;
        while std::time::Instant::now() < deadline {
            status = call(backend, "POST", "/api/hooks/open-url?url=https%3a%2f%2fexample.com&runId=pty1-2", "").status;
            if status == 503 { break; }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(status, 503);
        unsafe { cascade_backend_stop(backend) };
    }

    #[test]
    fn a_run_asks_the_copy_it_rebuilt_to_leave() {
        let (backend, _dir) = start_temp();
        let (sender, receiver) = mpsc::channel::<String>();
        let ctx = Box::into_raw(Box::new(sender)) as *mut c_void;
        let id = unsafe { cascade_backend_subscribe(backend, ctx, Some(on_event), Some(on_dropped)) };
        std::thread::sleep(Duration::from_millis(50));
        assert_eq!(call(backend, "POST", "/api/hooks/relaunch?pid=4242", "").status, 204);
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        let event = loop {
            let raw = receiver.recv_timeout(deadline - std::time::Instant::now()).expect("relaunch event");
            let event: serde_json::Value = serde_json::from_str(&raw).unwrap();
            if event["type"] == "terminal-relaunch" { break event; }
        };
        assert_eq!(event["pid"], 4242);
        // It names a copy by its process ID and nothing else.
        assert_eq!(call(backend, "POST", "/api/hooks/relaunch", "").status, 400);
        assert_eq!(call(backend, "POST", "/api/hooks/relaunch?pid=all", "").status, 400);
        // A web page may send this POST without a preflight; its origin is refused.
        let port = unsafe { cascade_backend_port(backend) };
        let mut stream = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
        use std::io::{Read, Write};
        write!(stream, "POST /api/hooks/relaunch?pid=4242 HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://evil.example\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        assert!(response.starts_with("HTTP/1.1 403"), "{response}");
        unsafe { cascade_backend_unsubscribe(backend, id) };
        unsafe { cascade_backend_stop(backend) };
    }

    // The release is the drop callback firing (it runs on a runtime thread);
    // pollers and forwarders may still broadcast while shutting down.
    fn assert_released(receiver: &mpsc::Receiver<String>, expected: usize) {
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while std::time::Instant::now() < deadline {
            if DROPS.load(Ordering::SeqCst) >= expected {
                return;
            }
            let _ = receiver.recv_timeout(Duration::from_millis(20));
        }
        panic!("subscription context was not released: drops={} expected={expected}", DROPS.load(Ordering::SeqCst));
    }

    // The C header the app compiles against is written by hand; every exported
    // function must be declared there under the same name.
    #[test]
    fn the_swift_header_declares_every_exported_function() {
        let source = include_str!("ffi.rs");
        let header = include_str!("../../../macos/Vendor/CascadeBackend/cascade_backend.h");
        let exported: Vec<&str> = source
            .split("#[no_mangle]\npub unsafe extern \"C\" fn ")
            .skip(1)
            .map(|rest| rest.split('(').next().unwrap())
            .collect();
        assert_eq!(exported.len(), 9, "{exported:?}");
        for name in exported {
            assert!(header.contains(&format!(" {name}(")), "{name} is missing from cascade_backend.h");
        }
    }

    #[test]
    fn start_reports_errors_instead_of_panicking() {
        let file = tempfile::NamedTempFile::new().unwrap();
        let path = CString::new(file.path().to_str().unwrap()).unwrap();
        let mut handle: *mut CascadeBackend = std::ptr::null_mut();
        let mut error: *mut c_char = std::ptr::null_mut();
        let code = unsafe { cascade_backend_start(path.as_ptr(), 0, std::ptr::null(), &mut handle, &mut error) };
        assert_eq!(code, 1);
        assert!(handle.is_null());
        assert!(!error.is_null());
        assert!(unsafe { CStr::from_ptr(error) }.to_string_lossy().contains("create data directory"));
        unsafe { cascade_string_free(error) };
    }
}
