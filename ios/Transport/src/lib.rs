// Compile the same wire client as the Mac without pulling in its server or SQLite.
#[path = "../../../crates/cascade-backend/src/remote/client.rs"]
mod client;
#[path = "../../../crates/cascade-backend/src/remote/compression.rs"]
mod compression;
mod events;
#[path = "../../../crates/cascade-backend/src/remote/handshake.rs"]
mod handshake;
#[allow(dead_code)]
#[path = "../../../crates/cascade-backend/src/remote/identity.rs"]
mod identity;
mod pool;
mod stream;
use stream::Sink;
mod terminal;

use anyhow::{bail, Context, Result};
use http_body_util::BodyExt;
use hyper::{Method, StatusCode};
use percent_encoding::{utf8_percent_encode, NON_ALPHANUMERIC};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    ffi::{c_char, CStr, CString},
    panic::catch_unwind,
};

#[derive(Deserialize)]
struct Mac {
    id: String,
    address: String,
    token: String,
}

impl Mac {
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
            || (path == "/api/session-browser" && body.is_some_and(|b| b["input"].is_null()));
        let (status, value) = if retry || matches!(path, "/api/dictation" | "/api/session-input") {
            pool::exchange(self, method, path, body, retry).await?
        } else {
            client::request(
                &self.address,
                identity::pinned_client_config(&self.id)?,
                method,
                path,
                Some(&self.token),
                body,
                client::PAIRED_BODY,
            )
            .await?
        };
        match status {
            StatusCode::OK | StatusCode::ACCEPTED => Ok(value),
            StatusCode::UNAUTHORIZED => bail!("Access was revoked. Pair this Mac again."),
            StatusCode::NOT_FOUND
                if path == "/api/session-browser" && value["error"] == "Not found" =>
            {
                bail!("Update Cascade on the Mac to stream a browser tab.")
            }
            StatusCode::NOT_FOUND if matches!(path, "/api/dictation" | "/api/dictation/send") => {
                bail!("Update Cascade on your Mac to use dictation.")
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
    Dictation { mac: Mac, frame: Value },
    SendDictation { mac: Mac, delivery: Value },
    SessionInput { mac: Mac, input: Value },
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
    },
    Browser {
        mac: Mac,
        browser: Value,
    },
    Completions {
        mac: Mac,
        task: String,
        files: Option<String>,
    },
    Message {
        mac: Mac,
        task: String,
        run: String,
        text: String,
    },
    Transcript {
        mac: Mac,
        task: String,
        since: Option<String>,
    },
}

fn transcript_path(task: &str, since: Option<&str>) -> String {
    let mut path = format!(
        "/api/session-transcript?task={0}&format=thread&threadId=transcript-{0}",
        utf8_percent_encode(task, NON_ALPHANUMERIC)
    );
    if let Some(since) = since {
        path.push_str("&since=");
        path.push_str(&utf8_percent_encode(since, NON_ALPHANUMERIC).to_string());
    }
    path
}

// Start listening before posting. A fast host can finish before the acceptance
// response arrives. Match only the server-issued key and never replay a POST.
async fn command_result(mac: &Mac, command: &Value) -> Result<Value> {
    let client::Open {
        response,
        connection: _connection,
        packed,
    } = client::open(
        &mac.address,
        identity::pinned_client_config(&mac.id)?,
        Method::GET,
        "/api/stream",
        Some(&mac.token),
        None,
    )
    .await?;
    anyhow::ensure!(
        response.status().is_success(),
        "Couldn’t connect to Mac events."
    );
    let mut body = response.into_body();
    let accepted = mac
        .request(Method::POST, "/api/session-command", Some(command))
        .await?;
    if accepted["done"] == true {
        return Ok(json!({}));
    }
    let key = accepted["key"]
        .as_str()
        .context("Missing command receipt.")?;
    let mut parser = client::Sse::default();
    while let Some(piece) = body.frame().await {
        let Ok(bytes) = piece?.into_data() else {
            continue;
        };
        for item in parser.events(&bytes, packed) {
            let Ok(event) = serde_json::from_str::<Value>(&item?) else {
                continue;
            };
            if event["type"] != "session-command-done" || event["key"] != key {
                continue;
            }
            if event["ok"] != true {
                bail!(
                    "{}",
                    event["error"]
                        .as_str()
                        .unwrap_or("The Mac refused this action.")
                );
            }
            let data = &event["data"];
            return Ok(if data.is_null() {
                json!({})
            } else {
                data.clone()
            });
        }
        anyhow::ensure!(!parser.oversized(), "The Mac sent an oversized event.");
    }
    bail!("Lost the reply. Check the Mac before retrying.")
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
        Request::SessionInput { mac, input } => {
            mac.request(Method::POST, "/api/session-input", Some(&input)).await
        }
        Request::SendDictation { mac, delivery } => {
            // A lost reply could mean Return already arrived. Never retry.
            mac.request(Method::POST, "/api/dictation/send", Some(&delivery)).await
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
        Request::Chat { mac, task, since } => {
            let reply = mac
                .request(
                    Method::POST,
                    "/api/chat/rpc",
                    Some(&json!({
                        "method":"orchestration.getThreadDetailSnapshot",
                        "params":{"threadId":task, "sinceSequence":since.as_deref().and_then(|s| s.parse::<u64>().ok())}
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
                Ok(json!({"revision": revision, "snapshot": raw.to_string(), "latestTurn": raw["thread"]["latestTurn"]}))
            }
        }
        Request::Browser { mac, browser } => {
            mac.request(Method::POST, "/api/session-browser", Some(&browser))
                .await
        }
        Request::Completions { mac, task, files } => {
            let mut path = format!(
                "/api/session-completions?task={}",
                utf8_percent_encode(&task, NON_ALPHANUMERIC)
            );
            if let Some(files) = files {
                path.push_str("&files=");
                path.push_str(&utf8_percent_encode(&files, NON_ALPHANUMERIC).to_string());
            }
            mac.get(&path).await
        }
        Request::Transcript { mac, task, since } => {
            let mut reply = mac.get(&transcript_path(&task, since.as_deref())).await?;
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
        Request::Message {
            mac,
            task,
            run,
            text,
        } => {
            tokio::time::timeout(
                std::time::Duration::from_secs(18),
                terminal::message(mac, task, run, text),
            )
            .await
            .context("Delivery timed out. Check Terminal before retrying.")??;
            Ok(Value::Bool(true))
        }
    }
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

fn response(result: Result<Value>) -> *mut c_char {
    let body = match result {
        Ok(value) => Value::Object(serde_json::Map::from_iter([("value".into(), value)])),
        Err(error)
            if error.is::<std::io::Error>() && error.to_string().starts_with("connect to ") =>
        {
            json!({"error":"Can’t reach this Mac. Check its address, network and Remote settings."})
        }
        Err(error) => json!({"error":error.to_string()}),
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
        transcript_path("a&b", Some("x+1#")),
        "/api/session-transcript?task=a%26b&format=thread&threadId=transcript-a%26b&since=x%2B1%23"
    );
}

#[test]
fn status_reads_keep_legacy_maps_and_explicitly_empty_sidebars_distinct() {
    let states = json!({"s":{"busy":false}});
    assert_eq!(session_report(states.clone()), json!({"states":states}));
    let filtered = json!({"states":states, "sidebar":[]});
    assert_eq!(session_report(filtered.clone()), filtered);
}
