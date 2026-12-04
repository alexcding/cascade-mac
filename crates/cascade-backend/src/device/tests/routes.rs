//! The Simulator pane's routes, Synara's frame socket, and the device tools through `POST /mcp`, on the
//! real router with the fake backend behind the manager. Synara's counterpart is
//! `wsDeviceHandlers.test.ts`.

use std::{sync::Arc, time::Duration};

use axum::{
    body::{to_bytes, Body},
    http::{Request, StatusCode},
    Router,
};
use base64::Engine;
use cascade_chat::{contracts::base::ThreadId, AgentGateway};
use serde_json::{json, Value};
use tokio_tungstenite::tungstenite::Message as WsMessage;
use tower::ServiceExt;

use super::fake::{FakeCall, FakeDeviceBackend, DEVICE_A, DEVICE_B};
use crate::{
    device::{
        backend::{DeviceBackend, DeviceTouchPhase},
        frame::decode_device_frame,
        manager::{DeviceManager, DeviceManagerOptions},
    },
    gateway::{CWD_HEADER, MCP_PATH, RUN_HEADER},
    AppState,
};

const OWNER: &str = "/work/session";

struct App {
    state: AppState,
    router: Router,
    backend: Arc<FakeDeviceBackend>,
    dir: tempfile::TempDir,
}

fn app_with(backend: Option<Arc<FakeDeviceBackend>>) -> App {
    let dir = tempfile::tempdir().unwrap();
    let state = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    let backend = backend.unwrap_or_else(FakeDeviceBackend::new);
    let mut options = DeviceManagerOptions::new(backend.clone());
    options.attach_deadline = Duration::ZERO;
    state.device.install(&state, DeviceManager::new(options));
    state.device.set_proofs_dir(dir.path().join("proof"));
    let router = crate::build_app(state.clone());
    App { state, router, backend, dir }
}

async fn send(router: &Router, request: Request<Body>) -> (StatusCode, Value) {
    let response = router.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let bytes = to_bytes(response.into_body(), usize::MAX).await.unwrap();
    (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}

async fn post(router: &Router, path: &str, body: Value) -> (StatusCode, Value) {
    let request = Request::post(path).header("content-type", "application/json").body(Body::from(body.to_string())).unwrap();
    send(router, request).await
}

async fn rpc(router: &Router, method: &str, params: Value) -> (StatusCode, Value) {
    post(router, "/api/device/rpc", json!({ "method": method, "params": params })).await
}

async fn until(what: &str, mut check: impl FnMut() -> bool) {
    for _ in 0..2_000 {
        if check() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    panic!("never observed: {what}");
}

fn events_of(receiver: &mut tokio::sync::broadcast::Receiver<Value>, kind: &str) -> Vec<Value> {
    let mut found = Vec::new();
    while let Ok(event) = receiver.try_recv() {
        if event["type"] == kind {
            found.push(event);
        }
    }
    found
}

#[tokio::test(start_paused = true)]
async fn the_panel_reads_its_state_and_drives_the_device_through_synaras_rpc() {
    let app = app_with(None);
    let mut events = app.state.events.subscribe();

    let (status, state) = rpc(&app.router, "device.getThreadState", json!({ "threadId": "/work/session/" })).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(state["threadId"], OWNER, "a trailing slash names the same owner, as Synara's threadId");
    assert_eq!(state["attachedDeviceUdid"], Value::Null);
    assert_eq!(state["availability"], json!({ "kind": "available" }));
    assert_eq!(state["devices"].as_array().unwrap().len(), 4);

    let (_, listed) = rpc(&app.router, "device.list", json!({})).await;
    assert_eq!(listed["devices"], json!([]), "only booted devices without includeShutdown");
    let (_, listed) = rpc(&app.router, "device.list", json!({ "includeShutdown": true })).await;
    assert_eq!(listed["devices"].as_array().unwrap().len(), 4);

    let (status, booted) = rpc(&app.router, "device.boot", json!({ "udid": DEVICE_A })).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(booted["kind"], "booted");
    assert_eq!(booted["device"]["bootSource"], "synara", "Synara's spelling for a device it booted");

    let (_, attached) = rpc(&app.router, "device.attach", json!({ "threadId": OWNER, "udid": DEVICE_A })).await;
    assert_eq!(attached["attachedDeviceUdid"], DEVICE_A);
    assert_eq!(attached["attachPhase"], "connecting");
    until("the stream", || app.backend.has_stream(DEVICE_A)).await;

    // The user's own input: sent as is, with no settle observation.
    let (status, _) = rpc(&app.router, "device.tap", json!({ "udid": DEVICE_A, "x": 10, "y": 20 })).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(app.backend.last_call(), Some(FakeCall::Tap { udid: DEVICE_A.into(), x: 10.0, y: 20.0, hold_ms: None }));
    assert_eq!(app.backend.count("describeUi"), 0);
    rpc(&app.router, "device.tap", json!({ "udid": DEVICE_A, "label": "Continue" })).await;
    assert_eq!(app.backend.last_call(), Some(FakeCall::Tap { udid: DEVICE_A.into(), x: 196.0, y: 725.0, hold_ms: None }));
    let (status, _) = rpc(
        &app.router,
        "device.swipe",
        json!({ "udid": DEVICE_A, "fromX": 200, "fromY": 600, "toX": 200, "toY": 200, "durationMs": 250 }),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(matches!(app.backend.last_call(), Some(FakeCall::Swipe { gesture, .. }) if gesture.duration_ms == 250 && gesture.edge.is_none()));
    rpc(&app.router, "device.typeText", json!({ "udid": DEVICE_A, "text": "hi" })).await;
    assert_eq!(app.backend.last_call(), Some(FakeCall::TypeText { udid: DEVICE_A.into(), text: "hi".into() }));
    let (status, _) =
        rpc(&app.router, "device.keyEvent", json!({ "udid": DEVICE_A, "keyCode": 40, "modifiers": ["shift"], "direction": "down" })).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(app.backend.count("keyEvent"), 1);
    rpc(&app.router, "device.pressButton", json!({ "udid": DEVICE_A, "button": "home" })).await;
    assert_eq!(app.backend.count("pressButton"), 1);
    // What the panel's toolbar reads: the accessibility tree and a screenshot, in Synara's shapes.
    let (status, tree) = rpc(&app.router, "device.describeUi", json!({ "udid": DEVICE_A })).await;
    assert_eq!(status, StatusCode::OK, "{tree}");
    assert_eq!(tree["udid"], DEVICE_A);
    assert!(tree["root"].is_object());
    let (status, shot) = rpc(&app.router, "device.screenshot", json!({ "udid": DEVICE_A })).await;
    assert_eq!(status, StatusCode::OK, "{shot}");
    assert_eq!(shot["mimeType"], "image/png");
    // Synara's void results are null; a method the panel never calls is refused by name.
    let (status, nothing) = rpc(&app.router, "device.pressButton", json!({ "udid": DEVICE_A, "button": "home" })).await;
    assert_eq!((status, nothing), (StatusCode::OK, Value::Null));
    let (status, error) = rpc(&app.router, "device.installApp", json!({ "udid": DEVICE_A, "appPath": "/tmp/A.app" })).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert!(error["error"].as_str().unwrap().contains("Unknown device method"));

    // Refused before anything is sent.
    let (status, error) = rpc(&app.router, "device.tap", json!({ "udid": "not a udid", "x": 1, "y": 1 })).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert!(error["error"].is_string());
    let (status, _) = rpc(&app.router, "device.tap", json!({ "udid": DEVICE_A, "x": -1, "y": 1 })).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    let (status, error) = rpc(&app.router, "device.tap", json!({ "udid": DEVICE_B, "x": 1, "y": 1 })).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "a device that is not booted");
    assert!(error["error"].as_str().unwrap().contains("not booted"));

    let (_, detached) = rpc(&app.router, "device.detach", json!({ "threadId": OWNER })).await;
    assert_eq!(detached["attachedDeviceUdid"], Value::Null);
    let (status, _) = rpc(&app.router, "device.shutdown", json!({ "udid": DEVICE_A })).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(app.backend.udids_of("shutdown"), [DEVICE_A]);

    // The pane hears every change as a `device` event for its owner.
    tokio::time::sleep(Duration::from_millis(5)).await;
    let device_events = events_of(&mut events, "device");
    assert!(!device_events.is_empty());
    assert!(device_events.iter().all(|event| event["owner"] == OWNER && event["state"]["owner"] == OWNER));
    let versions: Vec<u64> = device_events.iter().map(|event| event["state"]["version"].as_u64().unwrap()).collect();
    assert!(versions.windows(2).all(|pair| pair[0] <= pair[1]), "{versions:?}");
}

/// The router on a loopback port, as the backend serves the page's frame socket.
async fn listen(app: &App) -> u16 {
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let router = app.router.clone();
    tokio::spawn(async move {
        let _ = axum::serve(listener, router).await;
    });
    app.state.device.frames().set_port(port);
    port
}

type FrameClient = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn open_frames(origin: &str, udid: &str, token: &str) -> Result<FrameClient, tokio_tungstenite::tungstenite::Error> {
    let url = format!("{origin}/ws/device-frames?udid={udid}&token={token}");
    tokio_tungstenite::connect_async(url).await.map(|(socket, _)| socket)
}

/// The next frame envelope off the socket; text messages before it are kept in `texts`.
async fn next_envelope(socket: &mut FrameClient, texts: &mut Vec<Value>) -> Vec<u8> {
    use futures_util::StreamExt;
    loop {
        let message = tokio::time::timeout(Duration::from_secs(5), socket.next()).await.unwrap().unwrap().unwrap();
        match message {
            WsMessage::Binary(bytes) => return bytes.to_vec(),
            WsMessage::Text(text) => texts.push(serde_json::from_str(text.as_str()).unwrap()),
            _ => {}
        }
    }
}

async fn send_text(socket: &mut FrameClient, text: &str) {
    use futures_util::SinkExt;
    socket.send(WsMessage::Text(text.to_owned().into())).await.unwrap();
}

#[tokio::test]
async fn synaras_frame_socket_streams_to_every_viewer_admitted_by_the_launch_token() {
    let app = app_with(None);
    app.backend.boot(DEVICE_A).await.unwrap();
    listen(&app).await;

    let (status, body) = post(&app.router, "/api/device/frames", json!({})).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let origin = body["origin"].as_str().unwrap().to_owned();
    let token = body["token"].as_str().unwrap().to_owned();
    assert!(origin.starts_with("ws://127.0.0.1:"), "{origin}");
    assert!(open_frames(&origin, DEVICE_A, "not-the-token").await.is_err(), "a socket without the launch's token is refused");
    assert!(open_frames(&origin, DEVICE_A, "").await.is_err());

    // A viewer is a subscriber: connecting starts the stream.
    let mut viewer = open_frames(&origin, DEVICE_A, &token).await.unwrap();
    until("the stream", || app.backend.has_stream(DEVICE_A)).await;
    app.backend.emit_frame(DEVICE_A, false, true).unwrap();
    app.backend.emit_frame(DEVICE_A, true, false).unwrap();

    let mut texts = Vec::new();
    let config = next_envelope(&mut viewer, &mut texts).await;
    let (header, _) = decode_device_frame(&config).unwrap();
    assert_eq!(header.device_id, DEVICE_A);
    assert!(header.codec_config);
    let keyframe = next_envelope(&mut viewer, &mut texts).await;
    assert!(decode_device_frame(&keyframe).unwrap().0.keyframe);
    assert!(texts.iter().all(|text| text["type"] == "device.frame.geometry"), "{texts:?}");

    // A late viewer is primed with the cached codec config and keyframe.
    let mut late = open_frames(&origin, DEVICE_A, &token).await.unwrap();
    assert!(decode_device_frame(&next_envelope(&mut late, &mut texts).await).unwrap().0.codec_config);
    assert!(decode_device_frame(&next_envelope(&mut late, &mut texts).await).unwrap().0.keyframe);

    // A resync rebuilds the stream for a fresh keyframe; a message it does not know changes nothing.
    send_text(&mut viewer, r#"{"type":"something-else"}"#).await;
    let attaches = app.backend.count("attachStream");
    send_text(&mut viewer, r#"{"type":"device.frame.resync"}"#).await;
    until("the rebuilt stream", || app.backend.count("attachStream") > attaches && app.backend.has_stream(DEVICE_A)).await;

    // The last viewer leaving stops the encode.
    drop(viewer);
    drop(late);
    until("the stream to stop", || !app.backend.has_stream(DEVICE_A)).await;
}

#[tokio::test]
async fn a_drag_on_the_frame_socket_reaches_the_device_in_order_and_a_viewer_that_leaves_lets_go() {
    let app = app_with(None);
    app.backend.boot(DEVICE_A).await.unwrap();
    listen(&app).await;
    let (_, body) = post(&app.router, "/api/device/frames", json!({})).await;
    let (origin, token) = (body["origin"].as_str().unwrap().to_owned(), body["token"].as_str().unwrap().to_owned());
    let mut viewer = open_frames(&origin, DEVICE_A, &token).await.unwrap();

    for (phase, y) in [("down", 600), ("move", 400), ("up", 200)] {
        send_text(&mut viewer, &json!({ "type": "device.frame.touch", "phase": phase, "x": 200, "y": y }).to_string()).await;
    }
    send_text(&mut viewer, r#"{"type":"device.frame.touch","phase":"hover","x":1,"y":1}"#).await;
    until("the drag", || app.backend.count("touch") == 3).await;
    let touches: Vec<FakeCall> = app.backend.calls().into_iter().filter(|call| matches!(call, FakeCall::Touch { .. })).collect();
    assert_eq!(
        touches,
        [("down", 600.0), ("move", 400.0), ("up", 200.0)]
            .map(|(phase, y)| FakeCall::Touch {
                udid: DEVICE_A.into(),
                phase: match phase { "down" => DeviceTouchPhase::Down, "move" => DeviceTouchPhase::Move, _ => DeviceTouchPhase::Up },
                x: 200.0,
                y,
            })
            .to_vec()
    );

    // A finger still down when its socket closes is lifted.
    send_text(&mut viewer, r#"{"type":"device.frame.touch","phase":"down","x":10,"y":10}"#).await;
    until("the press", || app.backend.count("touch") == 4).await;
    drop(viewer);
    until("the release", || app.backend.count("touch") == 5).await;
    assert_eq!(
        app.backend.calls_of("touch").last(),
        Some(&FakeCall::Touch { udid: DEVICE_A.into(), phase: DeviceTouchPhase::Up, x: 10.0, y: 10.0 })
    );
}

#[tokio::test]
async fn off_a_mac_the_pane_is_told_the_platform_rather_than_an_error() {
    let dir = tempfile::tempdir().unwrap();
    let state = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    let router = crate::build_app(state);

    let (status, body) = rpc(&router, "device.getThreadState", json!({ "threadId": OWNER })).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(body["availability"]["kind"], "unsupported-platform");
    assert_eq!(body["devices"], json!([]));
    let (status, body) = rpc(&router, "device.list", json!({})).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert!(body["error"].as_str().unwrap().contains("requires macOS"));
}

// ── Through the gateway ────────────────────────────────────────────────

async fn mcp(app: &App, token: &str, run: Option<&str>, cwd: Option<&str>, body: Value) -> Value {
    let mut request =
        Request::post(MCP_PATH).header("content-type", "application/json").header("authorization", format!("Bearer {token}"));
    if let Some(run) = run {
        request = request.header(RUN_HEADER, run);
    }
    if let Some(cwd) = cwd {
        request = request.header(CWD_HEADER, base64::engine::general_purpose::STANDARD.encode(cwd));
    }
    let (status, body) = send(&app.router, request.body(Body::from(body.to_string())).unwrap()).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body
}

async fn call_tool(app: &App, token: &str, run: Option<&str>, cwd: Option<&str>, name: &str, arguments: Value) -> Value {
    let body = mcp(
        app,
        token,
        run,
        cwd,
        json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": { "name": name, "arguments": arguments } }),
    )
    .await;
    body["result"].clone()
}

fn first_json(result: &Value) -> Value {
    serde_json::from_str(result["content"][0]["text"].as_str().unwrap()).unwrap()
}

#[tokio::test(start_paused = true)]
async fn a_terminal_agent_lists_boots_launches_and_taps_through_the_gateway() {
    let app = app_with(None);
    app.state.gateway.configure(4321, app.dir.path()).unwrap();
    app.state.gateway.register_all();
    let token = std::fs::read_to_string(app.dir.path().join(".gateway-token")).unwrap();
    let (run, cwd) = (Some("run-7"), Some("/work/session"));
    let mut events = app.state.events.subscribe();

    let initialized = mcp(&app, &token, run, cwd, json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {} })).await;
    assert!(initialized["result"]["instructions"].as_str().unwrap().contains("call device_* directly"));
    let listed = mcp(&app, &token, run, cwd, json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/list" })).await;
    let names: Vec<&str> = listed["result"]["tools"].as_array().unwrap().iter().map(|tool| tool["name"].as_str().unwrap()).collect();
    assert_eq!(names.len(), 15, "{names:?}");
    assert!(names.iter().all(|name| name.starts_with("device_")));

    let devices = first_json(&call_tool(&app, &token, run, cwd, "device_list", json!({ "includeShutdown": true })).await);
    assert_eq!(devices["devices"].as_array().unwrap().len(), 4);

    let booted = first_json(&call_tool(&app, &token, run, cwd, "device_boot", json!({ "udid": DEVICE_A })).await);
    assert_eq!(booted["kind"], "booted");

    let launched = call_tool(&app, &token, run, cwd, "device_launch", json!({ "udid": DEVICE_A, "bundleId": "com.example.Demo" })).await;
    assert_eq!(launched["isError"], Value::Null, "{launched}");
    assert_eq!(first_json(&launched)["bundleId"], "com.example.Demo");

    let tapped = call_tool(&app, &token, run, cwd, "device_tap", json!({ "udid": DEVICE_A, "label": "Continue" })).await;
    assert_eq!(first_json(&tapped)["element"]["label"], "Continue");
    assert!(matches!(app.backend.last_call(), Some(FakeCall::DescribeUi(_))), "the screen is read after the tap");
    assert!(app.backend.calls().contains(&FakeCall::Tap { udid: DEVICE_A.into(), x: 196.0, y: 725.0, hold_ms: None }));

    // The terminal's folder owns the device: that session's pane is attached and asked to open.
    let state = app.state.device.manager().unwrap().owner_state(OWNER).await;
    assert_eq!(state.attached_device_udid.as_deref(), Some(DEVICE_A));
    tokio::time::sleep(Duration::from_millis(5)).await;
    let opened = events_of(&mut events, "device-open-pane");
    assert_eq!(opened, [json!({ "type": "device-open-pane", "owner": OWNER, "udid": DEVICE_A, "reason": "agent-launch" })]);

    let failed = call_tool(&app, &token, run, cwd, "device_tap", json!({ "udid": DEVICE_A })).await;
    assert_eq!(failed["isError"], true);
}

#[tokio::test(start_paused = true)]
async fn a_chat_is_offered_the_device_tools_and_drives_its_own_owner() {
    let app = app_with(None);
    app.state.gateway.configure(4321, app.dir.path()).unwrap();
    app.state.gateway.register_all();
    let token = app.state.gateway.connection(&ThreadId::new("thread-1"), cascade_chat::contracts::orchestration::ProviderKind::ClaudeAgent).unwrap().bearer_token;

    let listed = mcp(&app, &token, None, None, json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/list" })).await;
    let names: Vec<&str> = listed["result"]["tools"].as_array().unwrap().iter().map(|tool| tool["name"].as_str().unwrap()).collect();
    assert!(names.contains(&"device_list") && names.contains(&"device_tap"), "{names:?}");

    first_json(&call_tool(&app, &token, None, None, "device_boot", json!({ "udid": DEVICE_A })).await);
    // No chat engine here, so the thread's folder is unknown and it keys by its own id.
    let state = app.state.device.manager().unwrap().owner_state("chat:thread-1").await;
    assert_eq!(state.attached_device_udid.as_deref(), Some(DEVICE_A));
}

// ── Review fixes ───────────────────────────────────────────────────────

#[tokio::test(start_paused = true)]
async fn a_deleted_chat_releases_the_device_its_own_owner_held() {
    let app = app_with(None);
    app.state.gateway.configure(4321, app.dir.path()).unwrap();
    app.state.gateway.register_all();
    let token = app.state.gateway.connection(&ThreadId::new("thread-1"), cascade_chat::contracts::orchestration::ProviderKind::ClaudeAgent).unwrap().bearer_token;
    first_json(&call_tool(&app, &token, None, None, "device_boot", json!({ "udid": DEVICE_A })).await);
    let manager = app.state.device.manager().unwrap().clone();
    assert_eq!(manager.owner_state("chat:thread-1").await.attached_device_udid.as_deref(), Some(DEVICE_A));

    crate::device::service::chat_removed(&app.state.device, &Arc::downgrade(&app.state.chat), &app.state.db, "thread-1").await;

    assert_eq!(manager.owner_state("chat:thread-1").await.attached_device_udid, None);
    // Cascade booted it and nobody watches it now: it shuts down after the idle wait.
    tokio::time::sleep(crate::device::manager::DEVICE_IDLE_SHUTDOWN + Duration::from_millis(1)).await;
    until("the idle shutdown", || app.backend.udids_of("shutdown") == [DEVICE_A]).await;
}

#[tokio::test(start_paused = true)]
async fn a_deleted_chat_leaves_a_folder_a_session_still_works_in() {
    let app = app_with(None);
    let manager = app.state.device.manager().unwrap().clone();
    app.backend.boot(DEVICE_A).await.unwrap();
    let removed = |thread: &'static str| {
        let state = app.state.clone();
        async move { crate::device::service::chat_removed(&state.device, &Arc::downgrade(&state.chat), &state.db, thread).await }
    };

    // A session works in /w/s: the chat's deletion leaves its pane alone.
    app.state.device.remember_chat_owner("thread-2", "/w/s");
    manager.attach("/w/s", DEVICE_A).await;
    let session = crate::Session {
        id: "t".into(),
        project_id: "p".into(),
        workspace: "/w".into(),
        worktree: "/w/s".into(),
        title: "Page".into(),
        ..Default::default()
    };
    assert!(app.state.db.upsert_task(&session).await.unwrap());
    removed("thread-2").await;
    assert_eq!(manager.owner_state("/w/s").await.attached_device_udid.as_deref(), Some(DEVICE_A));

    // Another chat still works in /w/c: kept; once the last one goes, released.
    app.state.device.remember_chat_owner("thread-3", "/w/c");
    app.state.device.remember_chat_owner("thread-4", "/w/c");
    manager.attach("/w/c", DEVICE_A).await;
    removed("thread-3").await;
    assert_eq!(manager.owner_state("/w/c").await.attached_device_udid.as_deref(), Some(DEVICE_A));
    removed("thread-4").await;
    assert_eq!(manager.owner_state("/w/c").await.attached_device_udid, None);
}

/// A terminal agent's `SessionStart` (a `/clear` or `/resume` after an interrupt that sent no
/// `Stop`) ends the turn its run still held (review fix 1).
#[tokio::test(start_paused = true)]
async fn a_terminal_session_change_ends_the_turn_its_run_held() {
    let app = app_with(None);
    let manager = app.state.device.manager().unwrap().clone();
    manager.boot(DEVICE_A).await.unwrap();
    crate::device::service::terminal_turn_started(&app.state, "pty1-1");
    let turn = app.state.device.terminal_turn("pty1-1");
    let used = Some(crate::device::manager::DeviceUse { udid: DEVICE_A.into(), turn, lapses: false });
    manager.with_agent_activity(OWNER, used, manager.ensure_attached(OWNER, DEVICE_A)).await.unwrap();

    // A compaction mid-turn is the same conversation going on: the turn keeps its device.
    let (status, _) = post(&app.router, "/api/hooks/session-start?cli=claude&runId=pty1-1", json!({ "session_id": "s", "source": "compact" })).await;
    assert!(status.is_success(), "{status}");
    assert!(app.state.device.terminal_turn("pty1-1").is_some(), "a compaction keeps the run's turn");
    tokio::time::sleep(crate::device::manager::DEVICE_IDLE_SHUTDOWN + Duration::from_millis(1)).await;
    tokio::task::yield_now().await;
    assert_eq!(app.backend.count("shutdown"), 0, "the turn still holds its device");

    let (status, _) = post(&app.router, "/api/hooks/session-start?cli=claude&runId=pty1-1", json!({ "session_id": "s", "source": "clear" })).await;
    assert!(status.is_success(), "{status}");
    tokio::time::sleep(crate::device::manager::DEVICE_IDLE_SHUTDOWN + Duration::from_millis(1)).await;
    until("the idle shutdown", || app.backend.count("shutdown") == 1).await;
}

/// As the chat's and the files' routes refuse one: a web page's origin gets neither the token nor a
/// socket, so a page that rebinds its name to the loopback address cannot watch or drive a device.
/// The Simulator tab's page, on the app's own scheme, is let through.
#[tokio::test]
async fn a_web_pages_origin_gets_neither_the_frame_token_nor_a_socket_nor_the_rpc() {
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    let app = app_with(None);
    app.backend.boot(DEVICE_A).await.unwrap();
    listen(&app).await;

    let request = Request::post("/api/device/frames")
        .header("content-type", "application/json")
        .header("origin", "https://evil.example")
        .body(Body::from("{}"))
        .unwrap();
    let (status, _) = send(&app.router, request).await;
    assert_eq!(status, StatusCode::FORBIDDEN, "a web page cannot read the token");

    let (_, body) = post(&app.router, "/api/device/frames", json!({})).await;
    let (origin, token) = (body["origin"].as_str().unwrap().to_owned(), body["token"].as_str().unwrap().to_owned());
    let open_from = |page: &'static str| {
        let mut request = format!("{origin}/ws/device-frames?udid={DEVICE_A}&token={token}").into_client_request().unwrap();
        request.headers_mut().insert("origin", page.parse().unwrap());
        tokio_tungstenite::connect_async(request)
    };
    assert!(open_from("https://evil.example").await.is_err(), "a web page cannot open a socket, token or not");
    assert!(open_from("http://localhost:3000").await.is_ok(), "the loopback's own origin may");
    assert!(open_from("cascade-chat://page").await.is_ok(), "the Simulator tab's page may");
    assert!(open_from("null").await.is_ok(), "as WebKit may name the page's origin");
    assert!(open_from("chrome-extension://abc").await.is_err(), "nor may another scheme");

    // Nor drive or read a device through the panel's RPC.
    let request = Request::post("/api/device/rpc")
        .header("content-type", "application/json")
        .header("origin", "https://evil.example")
        .body(Body::from(json!({ "method": "device.screenshot", "params": { "udid": DEVICE_A } }).to_string()))
        .unwrap();
    let (status, _) = send(&app.router, request).await;
    assert_eq!(status, StatusCode::FORBIDDEN, "a web page cannot reach the device RPC");
}
