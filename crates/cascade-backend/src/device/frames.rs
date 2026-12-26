//! `GET /ws/device-frames?udid=<udid>&token=<token>`: Synara's device frame socket
//! (`apps/server/src/device/deviceFrameRoute.ts`), which the Simulator tab's page opens with
//! Synara's own `lib/deviceFrameSource.ts`, on the backend's loopback port.
//!
//! As in Synara: each binary message is one device-frame envelope (H.264 Annex B inside); a viewer
//! is primed with the latest codec config and keyframe and counts toward the stream's subscribers;
//! a `device.frame.geometry` text message announces the helper's point bounds when they change; and
//! the client sends `{"type":"device.frame.resync"}` to have the stream rebuilt from a fresh
//! keyframe, or a live touch, `{"type":"device.frame.touch", phase, x, y}`, which goes to the device
//! in order, at most one move waiting per contact (`Touches`, Synara's `DeviceFrameTouches`). A
//! touch that fails is answered `{"type":"device.frame.touch-error"}`.
//!
//! Synara admits the upgrade as it admits its RPC socket, by its auth. Cascade's backend has no
//! sign-in: a socket is admitted by a token made at launch (`FrameSocket::token`), which the app asks
//! for and hands the page, so a web page in a browser cannot open one. A local process can ask for the
//! token as it can call any other route: the backend's loopback port trusts the user's own processes.
//! A web page's own origin is refused besides (`web_origin`), as the backend's other routes refuse
//! one, so a page that rebinds its name to the loopback address gets no socket either.

use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Mutex, OnceLock,
    },
    time::Duration,
};

use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        Query, State,
    },
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
};
use futures_util::{Sink, SinkExt, Stream, StreamExt};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::{sync::mpsc, time::Instant};

use super::{backend::DeviceTouchPhase, contracts::DeviceGeometry, manager::DeviceManager, transport::FrameRecord};
use crate::{flow::Flow, AppState};

/// Synara `DEVICE_FRAME_WS_PATH`.
pub const WS_PATH: &str = "/ws/device-frames";
/// Synara `DEVICE_FRAME_RESYNC_MESSAGE`.
pub const RESYNC_MESSAGE: &str = "device.frame.resync";
/// Synara `DEVICE_FRAME_TOUCH_MESSAGE`.
pub const TOUCH_MESSAGE: &str = "device.frame.touch";
/// Client control messages on the frame socket are tiny JSON envelopes.
const MAX_CLIENT_MESSAGE_BYTES: usize = 1_024;
/// Mirrors the `DeviceCoordinate` upper bound.
const MAX_TOUCH_COORDINATE: f64 = 20_000.0;
/// The helper's length prefix before each envelope; the socket sends the envelope alone.
const LENGTH_PREFIX_BYTES: usize = 4;

/// What a client may send on the frame socket (Synara `DeviceFrameClientMessage`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum ClientMessage {
    Resync,
    Touch { phase: DeviceTouchPhase, x: f64, y: f64 },
}

/// A client message, or `None` for anything unrecognised or out of bounds, which is ignored rather
/// than treated as a protocol error (Synara `decodeDeviceFrameClientMessage`).
pub fn decode_client_message(text: &str) -> Option<ClientMessage> {
    if text.len() > MAX_CLIENT_MESSAGE_BYTES {
        return None;
    }
    let message: Value = serde_json::from_str(text).ok()?;
    match message.get("type")?.as_str()? {
        RESYNC_MESSAGE => Some(ClientMessage::Resync),
        TOUCH_MESSAGE => {
            let phase = match message.get("phase")?.as_str()? {
                "down" => DeviceTouchPhase::Down,
                "move" => DeviceTouchPhase::Move,
                "up" => DeviceTouchPhase::Up,
                _ => return None,
            };
            let coordinate = |key: &str| {
                message.get(key)?.as_f64().filter(|value| value.is_finite() && (0.0..=MAX_TOUCH_COORDINATE).contains(value))
            };
            Some(ClientMessage::Touch { phase, x: coordinate("x")?, y: coordinate("y")? })
        }
        _ => None,
    }
}

/// `AppState.device`'s frame socket: the token that admits one, the loopback port it is served on,
/// and the live touches of each device being driven.
pub struct FrameSocket {
    token: String,
    port: OnceLock<u16>,
    touches: Mutex<HashMap<String, (Arc<Touches>, usize)>>,
    next_owner: AtomicU64,
}

impl Default for FrameSocket {
    fn default() -> Self {
        Self {
            token: uuid::Uuid::new_v4().simple().to_string(),
            port: OnceLock::new(),
            touches: Mutex::default(),
            next_owner: AtomicU64::new(1),
        }
    }
}

impl FrameSocket {
    /// The token a socket must carry, for the app to hand the page.
    pub fn token(&self) -> &str {
        &self.token
    }

    /// The loopback port the backend serves on, once it is known.
    pub fn set_port(&self, port: u16) {
        let _ = self.port.set(port);
    }

    /// `ws://127.0.0.1:<port>`, the origin the page opens the socket on.
    pub fn origin(&self) -> Option<String> {
        self.port.get().map(|port| format!("ws://127.0.0.1:{port}"))
    }

    fn admits(&self, token: Option<&str>) -> bool {
        token.is_some_and(|token| token.len() == self.token.len() && token.bytes().zip(self.token.bytes()).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0)
    }

    /// The device's live touches, shared by every socket driving it, and counted.
    fn join(&self, manager: &DeviceManager, udid: &str) -> Arc<Touches> {
        let key = udid.to_lowercase();
        let mut touches = self.touches.lock().unwrap();
        let entry = touches.entry(key).or_insert_with(|| (Touches::start(manager.clone(), udid.to_owned()), 0));
        entry.1 += 1;
        entry.0.clone()
    }

    fn leave(&self, udid: &str) {
        let key = udid.to_lowercase();
        let mut touches = self.touches.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(entry) = touches.get_mut(&key) {
            entry.1 -= 1;
            if entry.1 == 0 {
                touches.remove(&key);
            }
        }
    }
}

#[derive(Deserialize)]
pub struct FrameQuery {
    udid: Option<String>,
    token: Option<String>,
}

pub async fn route(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(query): Query<FrameQuery>,
    upgrade: WebSocketUpgrade,
) -> Response {
    if web_origin(&headers) {
        return (StatusCode::FORBIDDEN, "Forbidden").into_response();
    }
    let Some(manager) = state.device.supported().cloned() else {
        return (StatusCode::NOT_FOUND, "Device streaming is unavailable").into_response();
    };
    let Some(udid) = query.udid.map(|udid| udid.trim().to_owned()).filter(|udid| !udid.is_empty()) else {
        return (StatusCode::BAD_REQUEST, "Missing udid").into_response();
    };
    if !state.device.frames().admits(query.token.as_deref()) {
        return (StatusCode::FORBIDDEN, "Forbidden").into_response();
    }
    upgrade.max_message_size(MAX_CLIENT_MESSAGE_BYTES).on_upgrade(move |socket| serve(socket, state, manager, udid))
}

/// An origin other than the loopback's own or the app's page. The Simulator tab's page is served
/// on the app's own scheme (`cascade-chat://`), which WebKit may also send as `null`; a request with
/// no origin is a native client's. Anything else, any web page or extension, is refused.
fn web_origin(headers: &HeaderMap) -> bool {
    let Some(raw) = headers.get("origin").and_then(|v| v.to_str().ok()) else { return false };
    if raw == "null" {
        return false;
    }
    match url::Url::parse(raw) {
        Ok(url) if matches!(url.scheme(), "http" | "https") => crate::local::foreign_origin(headers),
        Ok(url) => url.scheme() != "cascade-chat",
        Err(_) => true,
    }
}

async fn serve(socket: WebSocket, state: AppState, manager: DeviceManager, udid: String) {
    let (sink, stream) = socket.split();
    let out = sink.with(|told: Told| async move {
        Ok::<_, axum::Error>(match told {
            Told::Text(text) => Message::Text(text.into()),
            Told::Envelope(record) => Message::Binary(envelope(&record).to_vec().into()),
        })
    });
    let heard = stream
        .take_while(|message| std::future::ready(matches!(message, Ok(message) if !matches!(message, Message::Close(_)))))
        .filter_map(|message| async move {
            match message {
                Ok(Message::Text(text)) => Some(text.as_str().to_owned()),
                Ok(Message::Binary(bytes)) => Some(String::from_utf8_lossy(&bytes).into_owned()),
                _ => None,
            }
        });
    relay(state, manager, udid, Box::pin(out), Box::pin(heard), None).await;
}

/// What a viewer is told: a control message, or a frame's record, its length before the envelope.
pub(crate) enum Told {
    Text(String),
    Envelope(FrameRecord),
}

pub(crate) fn envelope(record: &FrameRecord) -> &[u8] {
    record.get(LENGTH_PREFIX_BYTES..).unwrap_or_default()
}

/// Holds a viewer over the network to what it has shown (`flow.rs`). It says so of each envelope, in order.
#[derive(Default)]
pub(crate) struct Pace {
    flow: Mutex<Flow<()>>,
    told: tokio::sync::Notify,
}

/// The most frames kept for a viewer that is waited for, a quarter of a second of them. Past it they are let go,
/// for one of the screen as it is by then: that is whole, so a short wait is better caught up on.
const BEHIND: usize = 15;
/// Such a frame is large: a network too slow for the video is asked to take one no oftener than this.
const FRESH: Duration = Duration::from_secs(1);

impl Pace {
    fn flow(&self) -> std::sync::MutexGuard<'_, Flow<()>> {
        self.flow.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub(crate) fn shown(&self) {
        self.flow().shown(&());
        self.told.notify_one();
    }

    /// Waits until another frame may go. False once the viewer is gone.
    async fn ready(&self) -> bool {
        loop {
            {
                let flow = self.flow();
                if flow.keeps_up() {
                    return true;
                }
                if flow.gone() {
                    return false;
                }
            }
            let _ = tokio::time::timeout(crate::flow::GONE, self.told.notified()).await;
        }
    }
}

/// Shows `udid` to one viewer and takes its touches until either end closes: the page's socket here, a
/// paired phone's line (`remote/live.rs`), which has a `pace`.
pub(crate) async fn relay(
    state: AppState,
    manager: DeviceManager,
    udid: String,
    mut sink: impl Sink<Told> + Unpin,
    mut stream: impl Stream<Item = String> + Unpin,
    pace: Option<Arc<Pace>>,
) {
    let subscription = manager.subscribe_frames(&udid).await;
    let id = subscription.id();
    // An idle screen emits no frames, so a viewer joining a running stream with no keyframe cached
    // would wait for the next screen change: rebuild the stream for it instead.
    if manager.is_streaming(&udid).await && !manager.transport().has_keyframe(&udid) {
        let (manager, udid) = (manager.clone(), udid.clone());
        tokio::spawn(async move {
            let _ = manager.request_keyframe(&udid).await;
        });
    }
    let frames = state.device.frames();
    let touches = frames.join(&manager, &udid);
    let owner = frames.next_owner.fetch_add(1, Ordering::Relaxed);
    let open = Arc::new(AtomicBool::new(true));
    // However the socket ends, closed, cancelled or panicking: its finger is lifted, and the device's
    // touch lane is let go only once that has run, so a socket that comes right after shares the lane
    // and its press is never lifted by this one's release.
    let _visit = Visit { state: state.clone(), udid: udid.clone(), owner, open: open.clone(), touches: touches.clone() };
    // Touch errors come back from the touch lane; the writer is the one place that sends.
    let (errors, mut touch_errors) = mpsc::unbounded_channel::<()>();
    let writer = async {
        let mut last_geometry: Option<DeviceGeometry> = None;
        // When a fresh frame was asked for last, or is about to be.
        let mut fresh: Option<Instant> = None;
        let mut paused = false;
        loop {
            if let Some(pace) = &pace {
                if !pace.ready().await {
                    return;
                }
                let now = Instant::now();
                if manager.transport().skip(id, BEHIND) && fresh.is_none_or(|at| at <= now) {
                    let at = fresh.map_or(now, |at| now.max(at + FRESH));
                    fresh = Some(at);
                    let (manager, udid) = (manager.clone(), udid.clone());
                    tokio::spawn(async move {
                        tokio::time::sleep_until(at).await;
                        manager.fresh_frame(&udid).await;
                    });
                }
            }
            tokio::select! {
                record = manager.transport().next(id) => {
                    let Some(record) = record else { return };
                    paused = false;
                    // Announce the helper's point bounds independently of the encoded scale.
                    let geometry = manager.frame_geometry(&udid);
                    if geometry.is_some() && geometry != last_geometry {
                        last_geometry = geometry;
                        let message = json!({ "type": "device.frame.geometry", "geometry": geometry });
                        if sink.send(Told::Text(message.to_string())).await.is_err() {
                            return;
                        }
                    }
                    if let Some(pace) = &pace {
                        pace.flow().sent(());
                    }
                    if sink.send(Told::Envelope(record)).await.is_err() {
                        return;
                    }
                }
                // Another device's viewer has the stream (`resume_watched_stream`), or it is starting again: a
                // picture that stands still would look like the device's.
                () = tokio::time::sleep(Duration::from_secs(1)), if pace.is_some() && !paused => {
                    paused = !manager.is_streaming(&udid).await;
                    if paused && sink.send(Told::Text(json!({ "type": "device.frame.paused" }).to_string())).await.is_err() {
                        return;
                    }
                }
                Some(()) = touch_errors.recv() => {
                    let message = json!({ "type": "device.frame.touch-error" });
                    if sink.send(Told::Text(message.to_string())).await.is_err() {
                        return;
                    }
                }
            }
        }
    };
    let reader = async {
        while let Some(text) = stream.next().await {
            match decode_client_message(&text) {
                Some(ClientMessage::Resync) => {
                    let (manager, udid) = (manager.clone(), udid.clone());
                    tokio::spawn(async move {
                        let _ = manager.request_keyframe(&udid).await;
                    });
                }
                Some(ClientMessage::Touch { phase, x, y }) => touches.touch(owner, phase, (x, y), open.clone(), errors.clone()),
                None => {}
            }
        }
    };
    tokio::select! {
        () = writer => {}
        () = reader => {}
    }
    drop(subscription);
}

/// One socket's hold on its device's touch lane (Synara's connection finalizer).
struct Visit {
    state: AppState,
    udid: String,
    owner: u64,
    open: Arc<AtomicBool>,
    touches: Arc<Touches>,
}

impl Drop for Visit {
    fn drop(&mut self) {
        self.open.store(false, Ordering::Relaxed);
        let released = self.touches.disconnect(self.owner);
        let (state, udid) = (self.state.clone(), self.udid.clone());
        let leave = async move {
            let _ = released.await;
            state.device.frames().leave(&udid);
        };
        match tokio::runtime::Handle::try_current() {
            Ok(runtime) => {
                runtime.spawn(leave);
            }
            Err(_) => self.state.device.frames().leave(&self.udid),
        }
    }
}

type Point = (f64, f64);

/// What the touch lane runs, in the order the sockets sent it.
enum Job {
    Move { owner: u64, point: Arc<Mutex<Point>>, open: Arc<AtomicBool>, errors: mpsc::UnboundedSender<()> },
    Boundary { owner: u64, phase: DeviceTouchPhase, point: Point, open: Arc<AtomicBool>, errors: mpsc::UnboundedSender<()> },
    Disconnect { owner: u64, released: tokio::sync::oneshot::Sender<()> },
}

#[derive(Default)]
struct TouchState {
    /// The finger on the glass, and the socket it belongs to.
    contact: Option<Contact>,
    /// The socket whose last press is down, from its `down` until its `up`.
    requested_owner: Option<u64>,
    /// The one move waiting to be sent, whose point later moves update.
    pending_move: Option<(u64, Arc<Mutex<Point>>)>,
}

struct Contact {
    owner: u64,
    point: Point,
    holding: bool,
}

/// Orders contact boundaries across sockets and keeps at most one queued move per contact
/// (Synara `DeviceFrameTouches`): a lane that delivers one touch at a time, in the order sent.
struct Touches {
    state: Arc<Mutex<TouchState>>,
    jobs: mpsc::UnboundedSender<Job>,
}

impl Touches {
    fn start(manager: DeviceManager, udid: String) -> Arc<Self> {
        let state = Arc::new(Mutex::new(TouchState::default()));
        let (jobs, mut queue) = mpsc::unbounded_channel::<Job>();
        let lane = state.clone();
        tokio::spawn(async move {
            let deliver = |phase: DeviceTouchPhase, (x, y): Point| {
                let (manager, udid) = (manager.clone(), udid.clone());
                async move { manager.touch(&udid, phase, x, y).await }
            };
            // Retains a contact whose release failed, so close or the next down can retry it.
            let release = |point: Option<Point>| {
                let lane = lane.clone();
                let deliver = deliver.clone();
                async move {
                    let at = {
                        let mut state = lane.lock().unwrap();
                        let Some(contact) = state.contact.as_mut() else { return Ok(()) };
                        contact.holding = false;
                        point.unwrap_or(contact.point)
                    };
                    deliver(DeviceTouchPhase::Up, at).await?;
                    lane.lock().unwrap().contact = None;
                    Ok::<(), super::backend::DeviceBackendError>(())
                }
            };
            while let Some(job) = queue.recv().await {
                match job {
                    Job::Move { owner, point, open, errors } => {
                        let to = {
                            let mut state = lane.lock().unwrap();
                            if state.pending_move.as_ref().is_some_and(|(_, pending)| Arc::ptr_eq(pending, &point)) {
                                state.pending_move = None;
                            }
                            let holding = state.contact.as_ref().is_some_and(|contact| contact.owner == owner && contact.holding);
                            if !open.load(Ordering::Relaxed) || !holding {
                                continue;
                            }
                            *point.lock().unwrap()
                        };
                        match deliver(DeviceTouchPhase::Move, to).await {
                            Ok(()) => {
                                if let Some(contact) = lane.lock().unwrap().contact.as_mut() {
                                    contact.point = to;
                                }
                            }
                            Err(_) => {
                                let _ = release(None).await;
                                let _ = errors.send(());
                            }
                        }
                    }
                    Job::Boundary { owner, phase, point, open, errors } => {
                        if !open.load(Ordering::Relaxed) {
                            continue;
                        }
                        if phase == DeviceTouchPhase::Up {
                            let mine = lane.lock().unwrap().contact.as_ref().is_some_and(|contact| contact.owner == owner);
                            if mine && release(Some(point)).await.is_err() {
                                let _ = errors.send(());
                            }
                            continue;
                        }
                        if release(None).await.is_err() {
                            let _ = errors.send(());
                            continue;
                        }
                        if !open.load(Ordering::Relaxed) {
                            continue;
                        }
                        lane.lock().unwrap().contact = Some(Contact { owner, point, holding: false });
                        match deliver(DeviceTouchPhase::Down, point).await {
                            Ok(()) => {
                                if let Some(contact) = lane.lock().unwrap().contact.as_mut() {
                                    contact.holding = true;
                                }
                            }
                            Err(_) => {
                                let _ = release(None).await;
                                let _ = errors.send(());
                            }
                        }
                    }
                    Job::Disconnect { owner, released } => {
                        let mine = lane.lock().unwrap().contact.as_ref().is_some_and(|contact| contact.owner == owner);
                        if mine {
                            let _ = release(None).await;
                        }
                        let _ = released.send(());
                    }
                }
            }
        });
        Arc::new(Self { state, jobs })
    }

    fn touch(&self, owner: u64, phase: DeviceTouchPhase, point: Point, open: Arc<AtomicBool>, errors: mpsc::UnboundedSender<()>) {
        let mut state = self.state.lock().unwrap();
        if phase == DeviceTouchPhase::Move {
            if state.requested_owner != Some(owner) {
                return;
            }
            if let Some((pending_owner, pending)) = &state.pending_move {
                if *pending_owner == owner {
                    *pending.lock().unwrap() = point;
                    return;
                }
            }
            let shared = Arc::new(Mutex::new(point));
            state.pending_move = Some((owner, shared.clone()));
            let _ = self.jobs.send(Job::Move { owner, point: shared, open, errors });
            return;
        }
        if phase == DeviceTouchPhase::Down {
            state.requested_owner = Some(owner);
        } else if state.requested_owner == Some(owner) {
            state.requested_owner = None;
        }
        state.pending_move = None;
        let _ = self.jobs.send(Job::Boundary { owner, phase, point, open, errors });
    }

    /// Lifts `owner`'s finger, in turn; the receiver hears once that has run.
    fn disconnect(&self, owner: u64) -> tokio::sync::oneshot::Receiver<()> {
        let (released, done) = tokio::sync::oneshot::channel();
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.requested_owner == Some(owner) {
            state.requested_owner = None;
        }
        if state.pending_move.as_ref().is_some_and(|(pending_owner, _)| *pending_owner == owner) {
            state.pending_move = None;
        }
        let _ = self.jobs.send(Job::Disconnect { owner, released });
        done
    }
}

#[cfg(test)]
mod tests {
    use super::{decode_client_message, ClientMessage, DeviceTouchPhase};

    #[test]
    fn client_messages_are_read_as_synara_reads_them() {
        assert_eq!(decode_client_message(r#"{"type":"device.frame.resync"}"#), Some(ClientMessage::Resync));
        assert_eq!(
            decode_client_message(r#"{"type":"device.frame.touch","phase":"move","x":10.5,"y":20}"#),
            Some(ClientMessage::Touch { phase: DeviceTouchPhase::Move, x: 10.5, y: 20.0 })
        );
        for ignored in [
            r#"{"type":"device.frame.touch","phase":"hover","x":1,"y":1}"#,
            r#"{"type":"device.frame.touch","phase":"down","x":-1,"y":1}"#,
            r#"{"type":"device.frame.touch","phase":"down","x":1,"y":20001}"#,
            r#"{"type":"other"}"#,
            "not json",
        ] {
            assert_eq!(decode_client_message(ignored), None, "{ignored}");
        }
        assert_eq!(decode_client_message(&format!(r#"{{"type":"device.frame.resync","pad":"{}"}}"#, "x".repeat(1100))), None);
    }
}
