//! The phone's line for moving pictures, over the listener as a phone opens it.
use std::{sync::Arc, time::{Duration, Instant}};

use futures_util::{SinkExt, StreamExt};
use hyper::StatusCode;
use serde_json::{json, Value};
use tokio_util::{bytes::Bytes, codec::{Framed, LengthDelimitedCodec}};

use super::{client, identity, live, start, store, Status};
use crate::{
    device::{backend::DeviceTouchPhase, manager::{DeviceManager, DeviceManagerOptions}, tests::fake::{FakeCall, FakeDeviceBackend, DEVICE_A, DEVICE_B}},
    AppState,
};

type Line = Framed<client::Socket, LengthDelimitedCodec>;

struct Host {
    state: AppState,
    status: Status,
    client: String,
    token: String,
    worktree: tempfile::TempDir,
    _dir: tempfile::TempDir,
}

async fn host() -> Host {
    let (dir, worktree) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let state = AppState::new(crate::Database::open(dir.path()).unwrap(), Some("test-host".into()));
    let status = start(&state, std::net::IpAddr::V4(std::net::Ipv4Addr::LOCALHOST)).await.unwrap();
    let (client, token) = store::add_client(&state.db, "Phone").await.unwrap();
    let folder = worktree.path().to_str().unwrap().to_owned();
    let session = crate::domain::Session { id: "s".into(), project_id: "p".into(), workspace: folder.clone(), worktree: folder, ..Default::default() };
    assert!(state.db.upsert_task(&session).await.unwrap());
    Host { state, status, client, token, worktree, _dir: dir }
}

impl Host {
    async fn open(&self, task: &str, show: &str, token: &str) -> Result<Line, StatusCode> {
        let tls = identity::pinned_client_config(self.status.fingerprint.as_deref().unwrap()).unwrap();
        let address = format!("127.0.0.1:{}", self.status.port.unwrap());
        let dialled = client::dial((&address).into(), tls).await.unwrap();
        let path = format!("{}?task={task}&show={show}", live::PATH);
        client::upgraded(dialled, &path, live::UPGRADE, token).await.unwrap()
            .map(|line| Framed::new(line.io, LengthDelimitedCodec::builder().little_endian().new_codec()))
    }

    /// The app: answers what it is asked for a picture with what `answer` makes of the request.
    fn app(&self, answer: impl Fn(u64, &Value) -> Option<Value> + Send + 'static) -> tokio::sync::mpsc::UnboundedReceiver<Value> {
        let (state, mut events) = (self.state.clone(), self.state.events.subscribe());
        let (heard, hears) = tokio::sync::mpsc::unbounded_channel();
        tokio::spawn(async move {
            let mut count = 0;
            while let Ok(event) = events.recv().await {
                if event["op"] != "browser-frame" { continue }
                let _ = heard.send(event["args"].clone());
                if event["args"]["close"] == true { continue }
                count += 1;
                let body = match answer(count, &event["args"]) {
                    Some(data) => json!({ "key": event["key"], "ok": true, "data": data }),
                    None => json!({ "key": event["key"], "ok": false, "error": "The panel changed." }),
                };
                super::commands::done(&state, serde_json::from_value(body).unwrap());
            }
        });
        hears
    }
}

async fn say(line: &mut Line, word: Value) {
    line.send(Bytes::from(word.to_string())).await.unwrap();
}

async fn hear(line: &mut Line) -> Value {
    let record = tokio::time::timeout(Duration::from_secs(5), line.next()).await.expect("nothing came").expect("the line ended").unwrap();
    serde_json::from_slice(&record).unwrap()
}

fn picture(count: u64) -> Value {
    json!({ "cursor": format!("c{count}"), "tab": "one", "tabs": [], "document": "d", "acceptsInput": true, "packet": "AAAA" })
}

/// The same picture, taking input or not.
fn still(takes: bool) -> Value {
    json!({ "cursor": "c1", "tab": "one", "tabs": [], "document": "d", "acceptsInput": takes, "unchanged": true })
}

fn view(number: u32) -> Value {
    json!({ "view": { "number": number, "tab": "one", "width": 390, "height": 700 } })
}

#[tokio::test]
async fn only_a_paired_phone_opens_a_line_and_only_to_a_session() {
    let host = host().await;
    assert_eq!(host.open("s", "tabs", "wrong").await.err(), Some(StatusCode::UNAUTHORIZED));
    assert_eq!(host.open("missing", "tabs", &host.token).await.err(), Some(StatusCode::NOT_FOUND));
    assert_eq!(host.open("s", "simulator", &host.token).await.err(), Some(StatusCode::CONFLICT), "no simulator");
    let mut line = host.open("s", "tabs", &host.token).await.unwrap();
    assert!(super::revoke(&host.state, &host.client).await.unwrap());
    assert!(matches!(tokio::time::timeout(Duration::from_secs(5), line.next()).await.unwrap(), None | Some(Err(_))), "ends with its phone's access");
}

#[tokio::test]
async fn pictures_are_pushed_without_being_asked_for_each_time() {
    let host = host().await;
    let mut asked = host.app(|count, _| Some(picture(count)));
    let mut line = host.open("s", "tabs", &host.token).await.unwrap();
    say(&mut line, view(1)).await;
    let first = hear(&mut line).await;
    assert_eq!((first["view"].as_u64(), first["picture"]["cursor"].as_str()), (Some(1), Some("c1")));
    say(&mut line, json!({ "shown": "c1" })).await;
    let began = Instant::now();
    for count in 2..=31 {
        assert_eq!(hear(&mut line).await["picture"]["cursor"], format!("c{count}"));
        say(&mut line, json!({ "shown": format!("c{count}") })).await;
    }
    let took = began.elapsed();
    assert!(took > Duration::from_millis(450), "no more than 60 a second: {took:?}");
    let args = asked.recv().await.unwrap();
    assert_eq!((&args["live"], &args["cursor"], &args["viewer"]), (&json!(true), &Value::Null, &json!(host.client)));
    assert_eq!(asked.recv().await.unwrap()["cursor"], "c1", "each is of the one before");

    // Another view begins afresh, and is told from the one before by its number.
    say(&mut line, view(2)).await;
    while hear(&mut line).await["view"] != 2 {}
    drop(line);
    let stream = args["stream"].clone();
    let closed = tokio::time::timeout(Duration::from_secs(5), async {
        while let Some(args) = asked.recv().await {
            if args["close"] == true { return args }
        }
        panic!("never closed")
    }).await.unwrap();
    assert_eq!(closed["stream"], stream, "the Mac has its panel back");
}

#[tokio::test]
async fn a_phone_that_falls_behind_is_not_sent_more() {
    let host = host().await;
    let mut asked = host.app(|count, _| Some(picture(count)));
    let mut line = host.open("s", "tabs", &host.token).await.unwrap();
    say(&mut line, view(1)).await;
    hear(&mut line).await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    asked.recv().await.unwrap();
    assert!(asked.try_recv().is_err(), "one is on its way and nothing says how long that takes");
    say(&mut line, json!({ "shown": "c1" })).await;
    tokio::time::sleep(Duration::from_millis(900)).await;
    let mut more = 0;
    while asked.try_recv().is_ok() { more += 1 }
    assert!((1..=crate::flow::AWAY).contains(&more), "{more} went without a word of any drawn");
}

#[tokio::test]
async fn a_tap_names_the_picture_it_was_on_and_scrolling_adds_up() {
    let host = host().await;
    let mut asked = host.app(|count, _| Some(picture(count)));
    let mut line = host.open("s", "tabs", &host.token).await.unwrap();
    say(&mut line, view(1)).await;
    hear(&mut line).await;
    // Nothing is made while a finger is down.
    say(&mut line, json!({ "hold": true })).await;
    say(&mut line, json!({ "shown": "c1" })).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    asked.recv().await.unwrap();
    assert!(asked.try_recv().is_err());
    say(&mut line, json!({ "input": { "x": 0.25, "y": 0.5 }, "seen": "c1" })).await;
    let tap = tokio::time::timeout(Duration::from_secs(5), asked.recv()).await.unwrap().unwrap();
    assert_eq!((&tap["seen"], &tap["input"]["x"], &tap["cursor"]), (&json!("c1"), &json!(0.25), &json!("c1")));
    for word in [json!({ "input": { "x": 0.5, "y": 0.5, "scroll": 1.5 } }), json!({ "input": { "x": 0.5, "y": 0.5, "scroll": 1.0 } }), json!({ "input": { "x": 2.0, "y": 0.5 } })] {
        say(&mut line, word).await;
    }
    say(&mut line, json!({ "shown": "c2" })).await;
    let mut total = 0.0;
    while total < 2.5 {
        let next = tokio::time::timeout(Duration::from_secs(5), asked.recv()).await.unwrap().unwrap();
        let by = next["input"]["scroll"].as_f64().unwrap_or_default();
        assert!(by <= 2.0);
        total += by;
        let shown = hear(&mut line).await["picture"]["cursor"].clone();
        say(&mut line, json!({ "shown": shown })).await;
    }
    assert_eq!(total, 2.5);
}

#[tokio::test]
async fn a_pinch_is_no_tap_and_adds_up_with_moving() {
    let host = host().await;
    let mut asked = host.app(|count, _| Some(picture(count)));
    let mut line = host.open("s", "tabs", &host.token).await.unwrap();
    say(&mut line, view(1)).await;
    hear(&mut line).await;
    asked.recv().await.unwrap();
    // No picture is made until the first was drawn, so all of these go with the next.
    for input in [
        json!({ "x": 0.2, "y": 0.2, "zoom": 1.5 }),
        json!({ "x": 0.5, "y": 0.25, "scroll": 0.5, "scrollX": -0.25, "zoom": 2.0 }),
        json!({ "x": 0.5, "y": 0.5, "scrollX": 3.0 }),
        json!({ "x": 0.5, "y": 0.5, "typed": [{ "text": "not on this line" }] }),
        json!({ "x": 0.5, "y": 0.5, "zoom": 100.0 }),
    ] {
        say(&mut line, json!({ "input": input })).await;
    }
    tokio::time::sleep(Duration::from_millis(100)).await;
    say(&mut line, json!({ "shown": "c1" })).await;
    let mut inputs = Vec::new();
    while inputs.is_empty() {
        let next = tokio::time::timeout(Duration::from_secs(5), asked.recv()).await.unwrap().unwrap();
        if !next["input"].is_null() {
            inputs.push(next["input"].clone());
        }
    }
    assert_eq!(inputs, [json!({ "x": 0.5, "y": 0.25, "scroll": 0.5, "scrollX": -0.25, "zoom": 3.0 })], "what is out of bounds is left out");
}

#[tokio::test]
async fn a_still_page_sends_nothing_and_a_panel_that_changed_begins_afresh() {
    let host = host().await;
    let mut asked = host.app(|count, _| match count {
        1 => Some(picture(1)),
        2 => Some(still(true)),
        // A dialog came up on it.
        3 => Some(still(false)),
        4 => None,
        _ => Some(picture(count)),
    });
    let mut line = host.open("s", "tabs", &host.token).await.unwrap();
    say(&mut line, view(1)).await;
    hear(&mut line).await;
    say(&mut line, json!({ "shown": "c1" })).await;
    assert_eq!(hear(&mut line).await["picture"]["acceptsInput"], false);
    assert_eq!(hear(&mut line).await["picture"]["cursor"], "c5");
    let cursors: Vec<Value> = std::iter::from_fn(|| asked.try_recv().ok()).map(|args| args["cursor"].clone()).collect();
    assert_eq!(cursors[..5], [Value::Null, json!("c1"), json!("c1"), json!("c1"), Value::Null]);
}

#[tokio::test]
async fn a_simulators_own_stream_comes_through_and_takes_touches() {
    let host = host().await;
    let backend = FakeDeviceBackend::new();
    let mut options = DeviceManagerOptions::new(backend.clone());
    options.attach_deadline = Duration::ZERO;
    let manager = DeviceManager::new(options);
    host.state.device.install(&host.state, manager.clone());
    let owner = crate::device::service::normalize_owner(host.worktree.path().to_str().unwrap());
    backend.boot_externally(DEVICE_A);
    backend.boot_externally(DEVICE_B);
    manager.attach(&owner, DEVICE_A).await;

    let mut line = host.open("s", "simulator", &host.token).await.unwrap();
    let emit = Arc::clone(&backend);
    let sending = tokio::spawn(async move {
        loop {
            emit.emit_frame(DEVICE_A, true, false);
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    });
    let geometry = hear(&mut line).await;
    assert_eq!(geometry["geometry"]["pointWidth"], 402.0);
    let frame = tokio::time::timeout(Duration::from_secs(5), line.next()).await.unwrap().unwrap().unwrap();
    let (header, _) = crate::device::frame::decode_device_frame(&frame).unwrap();
    assert!(header.keyframe && header.device_id == DEVICE_A);
    sending.abort();

    // Not told that it was shown, no more goes; what waits by then is let go for the screen as it is.
    backend.support_in_place_keyframes();
    let asked = backend.count("requestKeyframe");
    for _ in 0..40 { backend.emit_frame(DEVICE_A, false, false); }
    assert!(tokio::time::timeout(Duration::from_millis(200), line.next()).await.is_err(), "sent on behind a frame not shown");
    say(&mut line, json!({ "shown": "" })).await;
    tokio::time::timeout(Duration::from_secs(5), async {
        while backend.count("requestKeyframe") == asked { tokio::time::sleep(Duration::from_millis(10)).await }
    }).await.expect("no fresh frame was asked for");
    backend.emit_frame(DEVICE_A, false, false);
    backend.emit_frame(DEVICE_A, true, false);
    let frame = tokio::time::timeout(Duration::from_secs(5), line.next()).await.unwrap().unwrap().unwrap();
    assert!(crate::device::frame::decode_device_frame(&frame).unwrap().0.keyframe, "none of the forty");

    for (phase, y) in [("down", 10.0), ("up", 40.0)] {
        say(&mut line, json!({ "type": "device.frame.touch", "phase": phase, "x": 5.0, "y": y })).await;
    }
    let touch = |phase, y| FakeCall::Touch { udid: DEVICE_A.into(), phase, x: 5.0, y };
    tokio::time::timeout(Duration::from_secs(5), async {
        while backend.count("touch") < 2 { tokio::time::sleep(Duration::from_millis(10)).await }
    }).await.expect("the touches never came");
    assert_eq!(backend.calls_of("touch"), [touch(DeviceTouchPhase::Down, 10.0), touch(DeviceTouchPhase::Up, 40.0)]);

    // The Mac turns to another device: the phone is told, and has its own back once that is no longer watched.
    let other = manager.subscribe_frames(DEVICE_B).await;
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let record = line.next().await.unwrap().unwrap();
            if serde_json::from_slice::<Value>(&record).is_ok_and(|told| told["type"] == "device.frame.paused") { break }
            say(&mut line, json!({ "shown": "" })).await;
        }
    }).await.expect("a picture stands still and nobody says so");
    drop(other);
    tokio::time::timeout(Duration::from_secs(5), async {
        while !manager.is_streaming(DEVICE_A).await { tokio::time::sleep(Duration::from_millis(10)).await }
    }).await.expect("the phone's device does not stream again");

    // Another device in its place is another line.
    manager.attach(&owner, DEVICE_B).await;
    tokio::time::timeout(Duration::from_secs(5), async { while let Some(Ok(_)) = line.next().await {} }).await.expect("still shows the one let go");
}

/// Another Mac's app hears and says the same on a socket of its own backend's.
#[tokio::test]
async fn a_paired_mac_works_a_simulator_through_its_own_backend() {
    use axum::{body::Body, http::Request};
    use tower::ServiceExt;
    let (host_dir, client_dir, worktree) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, _status, other, id) = super::tests::paired(host_dir.path(), client_dir.path()).await;
    let folder = worktree.path().to_str().unwrap().to_owned();
    let session = crate::domain::Session { id: "a &b".into(), project_id: "p".into(), workspace: folder.clone(), worktree: folder.clone(), ..Default::default() };
    assert!(host.db.upsert_task(&session).await.unwrap());
    let router = crate::build_app(other);
    let ask = async |peer: &str, task: &str| {
        let request = Request::post(format!("/api/remote/peers/{peer}/live")).header("content-type", "application/json");
        let response = router.clone().oneshot(request.body(Body::from(json!({ "task": task }).to_string())).unwrap()).await.unwrap();
        let status = response.status();
        let body = axum::body::to_bytes(response.into_body(), 1 << 16).await.unwrap();
        (status, serde_json::from_slice::<Value>(&body).unwrap())
    };
    assert_eq!(ask("nobody", "a &b").await.0, StatusCode::NOT_FOUND);
    assert_eq!(ask(&id, "a &b").await, (StatusCode::OK, json!({ "refused": 409 })), "none is open");
    assert_eq!(ask(&id, "other").await.1, json!({ "refused": 404 }));

    let backend = FakeDeviceBackend::new();
    let mut options = DeviceManagerOptions::new(backend.clone());
    options.attach_deadline = Duration::ZERO;
    let manager = DeviceManager::new(options);
    host.device.install(&host, manager.clone());
    backend.boot_externally(DEVICE_A);
    manager.attach(&crate::device::service::normalize_owner(&folder), DEVICE_A).await;
    let opened = ask(&id, "a &b").await.1;
    let socket = tokio::net::UnixStream::connect(opened["socket"].as_str().unwrap()).await.unwrap();
    let mut line = Framed::new(socket, LengthDelimitedCodec::builder().little_endian().new_codec());
    let emit = Arc::clone(&backend);
    let sending = tokio::spawn(async move {
        loop {
            emit.emit_frame(DEVICE_A, true, false);
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    });
    let mut records = Vec::new();
    while records.len() < 2 {
        records.push(tokio::time::timeout(Duration::from_secs(5), line.next()).await.expect("nothing came").unwrap().unwrap());
    }
    sending.abort();
    assert_eq!(serde_json::from_slice::<Value>(&records[0]).unwrap()["geometry"]["pointWidth"], 402.0);
    assert!(crate::device::frame::decode_device_frame(&records[1]).unwrap().0.keyframe);
    line.send(Bytes::from(json!({ "type": "device.frame.touch", "phase": "down", "x": 5.0, "y": 10.0 }).to_string())).await.unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        while backend.count("touch") < 1 { tokio::time::sleep(Duration::from_millis(10)).await }
    }).await.expect("the touch never came");
    drop(line);
    tokio::time::timeout(Duration::from_secs(5), async {
        while manager.is_streaming(DEVICE_A).await { tokio::time::sleep(Duration::from_millis(10)).await }
    }).await.expect("it streams on with nobody watching");
}
