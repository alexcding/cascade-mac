// Compile the same wire client as the Mac without pulling in its server or SQLite.
#[path = "../../../crates/cascade-backend/src/remote/client.rs"]
mod client;
#[path = "../../../crates/cascade-backend/src/remote/compression.rs"]
mod compression;
#[path = "../../../crates/cascade-backend/src/remote/delta.rs"]
mod delta;
mod events;
#[path = "../../../crates/cascade-backend/src/remote/handshake.rs"]
mod handshake;
#[allow(dead_code)]
#[path = "../../../crates/cascade-backend/src/remote/identity.rs"]
mod identity;
mod live;
#[path = "../../../crates/cascade-backend/src/remote/pool.rs"]
mod pool;
#[cfg(test)]
mod pool_tests;
#[path = "../../../crates/cascade-backend/src/remote/punch.rs"]
mod punch;
#[path = "../../../crates/cascade-backend/src/remote/quic.rs"]
mod quic;
#[path = "../../../crates/cascade-backend/src/remote/screen.rs"]
mod screen;
#[cfg(test)]
mod request_tests;
mod roads;
mod session;
mod stream;
use stream::Sink;
mod tunnel;

use anyhow::{bail, Context, Result};
use futures_util::FutureExt;
use hyper::{Method, StatusCode};
use percent_encoding::{utf8_percent_encode, NON_ALPHANUMERIC};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    ffi::{c_char, CStr, CString},
    panic::catch_unwind,
};

#[derive(Clone, Deserialize)]
struct Mac {
    id: String,
    address: String,
    token: String,
}

impl Mac {
    /// One request by the best way now, its answer read as it comes.
    async fn open(&self, method: Method, path: &str, body: Option<&Value>) -> Result<client::Open> {
        roads::channel(self).await?.open(method, path, Some(&self.token), body).await
    }

    async fn get(&self, path: &str) -> Result<Value> {
        self.request(Method::GET, path, None).await
    }

    async fn request(&self, method: Method, path: &str, body: Option<&Value>) -> Result<Value> {
        // Never send an operation with side effects through the read retry path.
        let read_rpc = path == "/api/chat/rpc"
            && matches!(
                body.and_then(|request| request["method"].as_str()),
                Some("chat.listThreads" | "orchestration.getThreadDetailSnapshot")
            );
        let retry = method == Method::GET
            || read_rpc
            || path.starts_with(screen::SYNC)
            || (path == "/api/session-browser" && body.is_some_and(|b| b["input"].is_null()))
            // The Mac's draft, waited for until it is another.
            || (path == "/api/session-input" && body.is_some_and(|b| b["wait"].is_u64()));
        let ask = pool::Ask { id: &self.id, token: &self.token, method: &method, path, body, retry };
        let connect = || roads::channel(self).boxed();
        let moved = roads::until_moved();
        let (status, value) = tokio::select! {
            answer = pool::exchange(ask, &connect) => answer?,
            // What was asked on the last network is not answered on this one.
            _ = moved, if retry => pool::exchange(ask, &connect).await?,
        };
        match status {
            StatusCode::OK | StatusCode::ACCEPTED | StatusCode::NO_CONTENT => Ok(value),
            StatusCode::UNAUTHORIZED => bail!("Access was revoked. Pair this Mac again."),
            StatusCode::NOT_FOUND if path.starts_with(screen::SYNC) && value["error"] == "Not found" => Err(session::Older.into()),
            StatusCode::NOT_FOUND
                if path == "/api/session-browser" && value["error"] == "Not found" =>
            {
                bail!("Update Cascade on the Mac to stream a browser tab.")
            }
            StatusCode::NOT_FOUND if matches!(path, "/api/dictation" | "/api/dictation/send") => {
                bail!("Update Cascade on your Mac to use dictation.")
            }
            StatusCode::NOT_FOUND if path == "/api/session-answer" && value["error"] == "Not found" => {
                bail!("Update Cascade on your Mac to answer from here.")
            }
            StatusCode::NOT_FOUND if path == "/api/session-input/file" => {
                bail!("Update Cascade on your Mac to send files.")
            }
            StatusCode::NOT_FOUND if path.starts_with("/api/session-input") => {
                bail!("Update Cascade on your Mac to use the shared composer.")
            }
            StatusCode::NOT_FOUND => bail!("This task is no longer available."),
            _ => match value["error"]
                .as_str()
                .or_else(|| value["error"]["message"].as_str())
            {
                Some(message) => bail!("{message}"),
                None => bail!("The Mac returned {status}."),
            },
        }
    }
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum Request {
    Pair {
        address: String,
        code: String,
        label: String,
        held: HashMap<String, String>,
    },
    /// Asks to be let in by a Mac's QR code, whose token `mac` has: `{token}`, this device's own.
    Accept {
        mac: Mac,
        reach: roads::Known,
        label: String,
        replaces: Option<String>,
    },
    /// The offer for the Mac to answer, for Swift to leave in iCloud.
    Offer { mac: Mac },
    /// The Mac's answer to `offer`: connects to it.
    Join { mac: Mac, offer: String, candidates: Vec<std::net::SocketAddr> },
    /// `Join` with an invitation: asks to be let in, and answers this device's token.
    Redeem {
        mac: Mac,
        offer: String,
        candidates: Vec<std::net::SocketAddr>,
        label: String,
        replaces: Option<String>,
    },
    /// Gives up on an offer, answered or not.
    Abandon { offer: String },
    /// Lets go of what is open to a Mac forgotten here.
    Leave { id: String },
    /// What Swift keeps of how each Mac is reached.
    Know {
        macs: HashMap<String, roads::Known>,
    },
    /// Asks a Mac how else it is reached.
    Reach { mac: Mac },
    /// Whether the Mac is at the address given, whatever other way to it is open.
    Check { mac: Mac },
    /// This device changed network.
    Moved,
    /// Whether the Mac tells this device, through iCloud, that an agent finished or asks.
    Notifications { mac: Mac, wanted: bool },
    /// Tells the Mac of connections lost, for its log.
    Drops { mac: Mac, drops: Value },
    Dictation { mac: Mac, frame: Value },
    SessionInput { mac: Mac, input: Value },
    SendChat { mac: Mac, chat: Value },
    /// Part of a file that goes with a message.
    SendFile { mac: Mac, file: Value },
    Sessions {
        mac: Mac,
    },
    Command {
        mac: Mac,
        command: Value,
    },
    States {
        mac: Mac,
    },
    Chats {
        mac: Mac,
    },
    Chat {
        mac: Mac,
        task: String,
        since: Option<String>,
        #[serde(flatten)]
        part: Part,
    },
    Browser {
        mac: Mac,
        browser: Value,
    },
    Compose { mac: Mac, compose: Value },
    /// The person's answer to what a task's agent asks.
    Answer { mac: Mac, answer: Value },
    /// What each agent's plan has used on the Mac, for Settings.
    Usage { mac: Mac },
    /// What a task's agent runs on and what it has used; with what it can switch to when `models`.
    Agent {
        mac: Mac,
        task: String,
        #[serde(default)]
        models: bool,
    },
    /// What is in one step of a conversation, for which its transcript has a short row.
    Step { mac: Mac, task: String, step: String },
    Transcript {
        mac: Mac,
        task: String,
        since: Option<String>,
        /// Seconds the Mac may hold the read until there is something newer than `since`.
        #[serde(default)]
        wait: Option<u64>,
        #[serde(flatten)]
        part: Part,
    },
}

/// The part of a conversation to read: the last so many messages, or so many before the one `from`, and further back
/// than that until there are so many lines. A Mac that knows of none of it answers with all of the conversation.
#[derive(Default, Deserialize)]
struct Part {
    last: Option<usize>,
    from: Option<String>,
    lines: Option<usize>,
}

fn transcript_path(task: &str, since: Option<&str>, wait: Option<u64>, part: &Part) -> String {
    let mut path = format!(
        "/api/session-transcript?task={0}&format=thread&asks=true&brief=true&threadId=transcript-{0}",
        utf8_percent_encode(task, NON_ALPHANUMERIC)
    );
    if let Some(since) = since {
        path.push_str("&since=");
        path.push_str(&utf8_percent_encode(since, NON_ALPHANUMERIC).to_string());
    }
    if let Some(wait) = wait {
        path.push_str(&format!("&wait={wait}"));
    }
    if let Some(last) = part.last {
        path.push_str(&format!("&last={last}"));
    }
    if let Some(lines) = part.lines {
        path.push_str(&format!("&lines={lines}"));
    }
    if let Some(from) = &part.from {
        path.push_str("&from=");
        path.push_str(&utf8_percent_encode(from, NON_ALPHANUMERIC).to_string());
    }
    path
}

// Start listening before posting. A fast host can finish before the acceptance
// response arrives. Match only the server-issued key and never replay a POST.
async fn command_result(mac: &Mac, command: &Value) -> Result<Value> {
    let connect = || roads::channel(mac).boxed();
    let open = pool::ready(&mac.id, &connect, mac.open(Method::GET, "/api/stream", None)).await?;
    anyhow::ensure!(open.response.status().is_success(), "Couldn’t connect to Mac events.");
    let mut events = client::Events::new(open);
    let accepted = mac
        .request(Method::POST, "/api/session-command", Some(command))
        .await?;
    if accepted["done"] == true {
        return Ok(json!({}));
    }
    let key = accepted["key"]
        .as_str()
        .context("Missing command receipt.")?;
    loop {
        let event = events.next().await.context("Lost the reply. Check the Mac before retrying.")?;
        if event["type"] != "session-command-done" || event["key"] != key {
            continue;
        }
        if event["ok"] != true {
            bail!("{}", event["error"].as_str().unwrap_or("The Mac refused this action."));
        }
        let data = &event["data"];
        return Ok(if data.is_null() { json!({}) } else { data.clone() });
    }
}

/// Tells this device from any other that has the same invitation, for as long as the app runs.
static ASKER: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| identity::token().unwrap_or_default());

async fn accept(mac: &Mac, reach: roads::Known, label: &str, replaces: Option<&str>) -> Result<Value> {
    roads::learn(&mac.id, reach);
    let body = json!({ "label": label, "replaces": replaces, "asker": *ASKER });
    let client::Open { response, connection: _connection, .. } =
        roads::knock(mac).await?.open(Method::POST, "/pair/request", Some(&mac.token), Some(&body)).await?;
    let (status, answer) = client::read_json(response, client::PAIRING_BODY).await?;
    match status {
        StatusCode::OK if answer["token"].is_string() => {
            roads::leave(&mac.id);
            Ok(json!({ "token": answer["token"] }))
        }
        StatusCode::FORBIDDEN => bail!("This code was used or has ended. Show a new one on the Mac."),
        StatusCode::NOT_FOUND => bail!("Update Cascade on the Mac to pair by its QR code."),
        _ => bail!("The Mac returned {status}."),
    }
}

// Older hosts ignore the query and return only the session-to-status map.
fn session_report(reply: Value) -> Value {
    if reply["states"].is_object() && reply.get("sidebar").is_some() {
        reply
    } else {
        json!({"states":reply})
    }
}

const SESSION_REPORT: &str = "/api/session-status?sidebar=true";

async fn perform(request: Request) -> Result<Value> {
    match request {
        Request::Pair {
            address,
            code,
            label,
            held,
        } => {
            let (peer, token) = tokio::time::timeout(
                handshake::DEADLINE,
                handshake::exchange(&address, &code, &label, &held),
            )
            .await
            .context("Pairing timed out.")??;
            Ok(json!({"id":peer.id, "name":peer.name, "address":address, "token":token}))
        }
        Request::Accept { mac, reach, label, replaces } => accept(&mac, reach, &label, replaces.as_deref()).await,
        Request::Offer { mac } => Ok(serde_json::to_value(tunnel::offer(&mac, punch::STUN).await?)?),
        Request::Join { mac, offer, candidates } => {
            tunnel::join(&mac, &offer, candidates).await?;
            Ok(Value::Bool(true))
        }
        Request::Redeem { mac, offer, candidates, label, replaces } => {
            let patience = std::time::Duration::from_secs(180);
            let ask = json!({ "label": label, "replaces": replaces, "asker": *ASKER });
            Ok(Value::String(tunnel::redeem(&mac, &offer, candidates, &ask, patience).await?))
        }
        Request::Abandon { offer } => {
            tunnel::abandon(&offer);
            Ok(Value::Bool(true))
        }
        Request::Leave { id } => {
            roads::leave(&id);
            session::leave(&id);
            Ok(Value::Bool(true))
        }
        Request::Know { macs } => {
            roads::know(macs);
            Ok(Value::Bool(true))
        }
        Request::Reach { mac } => roads::ask(&mac).await,
        Request::Check { mac } => {
            let tls = identity::pinned_client_config(&mac.id)?;
            let (status, _) =
                client::request(&mac.address, tls, Method::GET, "/api/backend/health", Some(&mac.token), None, client::PAIRING_BODY).await?;
            anyhow::ensure!(status.is_success(), "The Mac returned {status}.");
            Ok(Value::Bool(true))
        }
        Request::Moved => {
            roads::moved();
            Ok(Value::Bool(true))
        }
        Request::Notifications { mac, wanted } => {
            mac.request(Method::POST, "/api/notifications", Some(&json!({ "wanted": wanted }))).await?;
            Ok(Value::Bool(true))
        }
        Request::Drops { mac, drops } => {
            mac.request(Method::POST, "/api/drops", Some(&json!({ "drops": drops }))).await?;
            Ok(Value::Bool(true))
        }
        Request::SessionInput { mac, input } => {
            mac.request(Method::POST, "/api/session-input", Some(&input)).await
        }
        Request::SendChat { mac, chat } => {
            // The Mac owns submission. What it did not acknowledge is never sent again.
            mac.request(Method::POST, "/api/session-input/send", Some(&chat)).await
        }
        Request::SendFile { mac, file } => {
            mac.request(Method::POST, "/api/session-input/file", Some(&file)).await
        }
        Request::Dictation { mac, frame } => {
            mac.request(Method::POST, "/api/dictation", Some(&frame)).await
        }
        Request::Sessions { mac } => {
            let (projects, tasks, status) = tokio::try_join!(
                mac.get("/api/projects"),
                mac.get("/api/tasks"),
                mac.get(SESSION_REPORT)
            )?;
            let mut reply = session_report(status);
            reply["projects"] = projects;
            reply["tasks"] = tasks;
            Ok(reply)
        }
        Request::Command { mac, command } => tokio::time::timeout(
            std::time::Duration::from_secs(180),
            command_result(&mac, &command),
        )
        .await
        .context("The command timed out. Check the Mac before retrying.")?,
        Request::States { mac } => mac.get(SESSION_REPORT).await.map(session_report),
        Request::Chats { mac } => {
            let reply = mac
                .request(
                    Method::POST,
                    "/api/chat/rpc",
                    Some(&json!({"method":"chat.listThreads","params":{}})),
                )
                .await?;
            Ok(reply["result"].clone())
        }
        Request::Chat { mac, task, since, part } => {
            let reply = mac
                .request(
                    Method::POST,
                    "/api/chat/rpc",
                    Some(&json!({
                        "method":"orchestration.getThreadDetailSnapshot",
                        "params":{"threadId":task, "sinceSequence":since.as_deref().and_then(|s| s.parse::<u64>().ok()),
                                  "last":part.last, "from":part.from, "lines":part.lines}
                    })),
                )
                .await?;
            let raw = &reply["result"];
            let revision = raw["snapshotSequence"]
                .as_u64()
                .context("Chat is no longer available.")?
                .to_string();
            anyhow::ensure!(
                raw["thread"]["id"] == task
                    || (raw["unchanged"] == true && since.as_deref() == Some(&revision)),
                "Chat is no longer available."
            );
            if since.as_deref() == Some(&revision) {
                Ok(json!({"revision": revision}))
            } else {
                Ok(json!({"revision": revision, "snapshot": raw.to_string(), "latestTurn": raw["thread"]["latestTurn"],
                         "from": raw["from"], "earlier": raw["earlier"], "requests": requests(&raw["thread"])}))
            }
        }
        Request::Browser { mac, browser } => {
            mac.request(Method::POST, "/api/session-browser", Some(&browser))
                .await
        }
        Request::Compose { mac, compose } => {
            mac.request(Method::POST, "/api/session-input/compose", Some(&compose)).await
        }
        Request::Answer { mac, answer } => {
            // Named by the prompt it answers, and never sent again: it may have been taken.
            mac.request(Method::POST, "/api/session-answer", Some(&answer)).await
        }
        Request::Usage { mac } => mac.get("/api/usage").await,
        Request::Agent { mac, task, models } => {
            mac.get(&format!("/api/session-agent?task={}&models={models}", utf8_percent_encode(&task, NON_ALPHANUMERIC))).await
        }
        Request::Step { mac, task, step } => {
            let [task, step] = [&task, &step].map(|name| utf8_percent_encode(name, NON_ALPHANUMERIC));
            // As it is: the chat view alone reads it.
            mac.get(&format!("/api/session-step?task={task}&step={step}")).await.map(|step| Value::String(step.to_string()))
        }
        Request::Transcript { mac, task, since, wait, part } => {
            let mut reply = session::read(&mac, &task, since.as_deref(), wait, &part).await?;
            // Keep the full snapshot opaque. Only turn identity and lifecycle
            // are needed to associate a rendered reply with its unread receipt.
            if let Some(turn) = reply.pointer("/snapshot/thread/latestTurn").cloned() {
                reply["latestTurn"] = turn;
            }
            if let Some(snapshot) = reply.get_mut("snapshot") {
                *snapshot = Value::String(if snapshot["thread"].is_null() {
                    String::new()
                } else {
                    snapshot.to_string()
                });
            }
            Ok(reply)
        }
    }
}

/// What a chat's thread says of the approvals and questions asked in it, for the app to read which still wait.
fn requests(thread: &Value) -> Value {
    let told: Vec<&Value> = thread["activities"].as_array().into_iter().flatten()
        .filter(|activity| activity["kind"].as_str().is_some_and(|kind| {
            matches!(kind, "approval.requested" | "approval.resolved" | "user-input.requested" | "user-input.resolved"
                | "provider.approval.respond.failed" | "provider.user-input.respond.failed")
        }))
        .collect();
    json!({"activities": told, "pendingInteractions": thread["pendingInteractions"]})
}

fn runtime() -> Result<&'static tokio::runtime::Runtime> {
    static SHARED: std::sync::OnceLock<std::io::Result<tokio::runtime::Runtime>> =
        std::sync::OnceLock::new();
    SHARED
        .get_or_init(|| {
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
        })
        .as_ref()
        .map_err(|error| anyhow::anyhow!("{error}"))
}

/// No answer came at all, as opposed to one that refuses.
fn unreachable(error: &anyhow::Error) -> bool {
    error.is::<roads::NoRoad>()
        || error.is::<client::Unanswered>()
        || error.is::<client::Unsent>()
        || error.chain().any(|cause| {
            cause.is::<std::io::Error>()
                || cause.is::<tokio::time::error::Elapsed>()
                || cause.is::<hyper::Error>()
                || cause.is::<quinn::ConnectionError>()
        }) && !error.is::<client::CertificateChanged>()
}

fn failure(error: &anyhow::Error) -> Value {
    let message = if error.is::<std::io::Error>() && error.to_string().starts_with("connect to ") {
        "Can’t reach this Mac. Check its address, network and Remote settings.".to_string()
    } else {
        error.to_string()
    };
    let why = match error.downcast_ref::<roads::NoRoad>() {
        Some(none) => none.why(),
        None => format!("{error:#}"),
    };
    let mut body = json!({ "error": message, "unreachable": unreachable(error), "why": why });
    if let Some(dropped) = error.downcast_ref::<events::Dropped>() {
        // What it wraps says why; its own words are for the screen.
        body["why"] = json!(error.chain().skip(1).map(ToString::to_string).collect::<Vec<_>>().join(": "));
        body["dropped"] = json!({ "road": dropped.road, "seconds": dropped.seconds });
    }
    body
}

fn response(result: Result<Value>) -> *mut c_char {
    let body = match result {
        Ok(value) => Value::Object(serde_json::Map::from_iter([("value".into(), value)])),
        Err(error) => failure(&error),
    };
    CString::new(body.to_string())
        .expect("JSON escapes NUL")
        .into_raw()
}

/// # Safety
/// The input must be a live C string for this call. Release the result with cascade_mobile_free.
#[no_mangle]
pub unsafe extern "C" fn cascade_mobile_request(request: *const c_char) -> *mut c_char {
    let result = catch_unwind(|| {
        let request = serde_json::from_slice(CStr::from_ptr(request).to_bytes())?;
        runtime()?.block_on(perform(request))
    });
    response(result.unwrap_or_else(|_| Err(anyhow::anyhow!("Remote request failed."))))
}

/// # Safety
/// Pass each string returned by the transport exactly once.
#[no_mangle]
pub unsafe extern "C" fn cascade_mobile_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

#[test]
fn transcript_parameters_are_data() {
    assert_eq!(
        transcript_path("a&b", Some("x+1#"), None, &Part { last: Some(40), from: Some("u&1".into()), lines: Some(100) }),
        "/api/session-transcript?task=a%26b&format=thread&asks=true&brief=true&threadId=transcript-a%26b&since=x%2B1%23&last=40&lines=100&from=u%261"
    );
}

#[test]
fn a_chat_and_a_transcript_are_asked_for_by_the_same_part() {
    for op in ["chat", "transcript"] {
        let request = json!({"op":op, "mac":{"id":"m","name":"Mac","address":"mac.local:1","fingerprint":"","token":"test"}, "task":"t", "last":2, "lines":100});
        let part = match serde_json::from_value(request).unwrap() {
            Request::Chat { part, .. } | Request::Transcript { part, .. } => part,
            _ => unreachable!(),
        };
        assert_eq!((part.last, part.from, part.lines), (Some(2), None, Some(100)));
    }
}

#[test]
fn status_reads_keep_legacy_maps_and_explicitly_empty_sidebars_distinct() {
    let states = json!({"s":{"busy":false}});
    assert_eq!(session_report(states.clone()), json!({"states":states}));
    let filtered = json!({"states":states, "sidebar":[]});
    assert_eq!(session_report(filtered.clone()), filtered);
}

#[test]
fn only_an_answer_that_never_came_calls_for_another_way() {
    let refused = std::io::Error::from(std::io::ErrorKind::ConnectionRefused);
    assert!(unreachable(&anyhow::Error::new(refused).context("connect to studio.local:1")));
    assert!(!unreachable(&anyhow::anyhow!("Access was revoked. Pair this Mac again.")));
    assert!(!unreachable(&anyhow::Error::new(client::CertificateChanged)));
}

#[test]
fn a_lost_connection_tells_its_way_and_its_cause() {
    let error = anyhow::Error::new(std::io::Error::from(std::io::ErrorKind::ConnectionReset))
        .context("the Mac closed the connection")
        .context(events::Dropped { road: "direct", seconds: 90 });
    assert_eq!(
        failure(&error),
        json!({"error":"The connection to the Mac was lost.", "unreachable":true, "why":"the Mac closed the connection: connection reset", "dropped":{"road":"direct", "seconds":90}})
    );
}
