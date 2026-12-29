//! The chat RPC through the router, with the engine's CLIs scripted, and a terminal transcript
//! read as a thread.

use std::{path::Path, sync::Arc, time::Duration};

use axum::{
    body::Body,
    http::{Request, StatusCode},
    Router,
};
use cascade_chat::{
    contracts::orchestration::PROVIDER_SEND_TURN_MAX_FILE_BYTES, provider::process::ScriptedSpawner, ChatEngineConfig,
    STANDALONE_PROJECT_ID,
};
use http_body_util::BodyExt;
use serde_json::{json, Value};
use tokio::{sync::broadcast, time::timeout};
use tower::ServiceExt;

use super::{transcript::{thread_of_transcript, transcript_thread_in}, *};
use crate::build_app;

const WAIT: Duration = Duration::from_secs(10);
const T0: &str = "2026-10-05T10:00:00.000Z";

async fn app_with_engine(dir: &Path, spawner: &ScriptedSpawner) -> AppState {
    let app = AppState::new(crate::Database::open(dir).unwrap(), None);
    let config = ChatEngineConfig {
        data_dir: dir.join("chat"),
        spawner: Arc::new(spawner.clone()),
        adapters: None,
        over_acp: Default::default(),
        publish: publisher(app.events.clone()),
        git: None,
        text_generation: None,
        agent_gateway: None,
    };
    start_with(&app, config).await.unwrap();
    app
}

async fn post(router: &Router, path: &str, body: Value) -> (StatusCode, Value) {
    let request = Request::post(path).header("content-type", "application/json").body(Body::from(body.to_string())).unwrap();
    let response = router.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}

async fn rpc_call(router: &Router, method: &str, params: Value) -> (StatusCode, Value) {
    post(router, "/api/chat/rpc", json!({ "method": method, "params": params })).await
}

fn create(thread: &str, cwd: &Path) -> Value {
    json!({ "command": {
        "type": "thread.create",
        "commandId": format!("create-{thread}"),
        "threadId": thread,
        "projectId": STANDALONE_PROJECT_ID,
        "title": "New chat",
        "modelSelection": { "provider": "claudeAgent", "model": "claude-opus-4-6" },
        "runtimeMode": "approval-required",
        "branch": null,
        "worktreePath": null,
        "workingDirectory": cwd.to_string_lossy(),
        "createdAt": T0,
    }})
}

/// The next chat event on the app's event stream that `wanted` takes.
async fn next_event(events: &mut broadcast::Receiver<Value>, wanted: impl Fn(&Value) -> bool) -> Value {
    timeout(WAIT, async {
        loop {
            let event = events.recv().await.unwrap();
            if wanted(&event) {
                return event;
            }
        }
    })
    .await
    .expect("the event was published")
}

/// A reader is sent a chat's end, then what is before it, and always what still holds.
#[test]
fn a_chat_is_read_in_parts_from_its_end() {
    let at = |n: usize, s: usize| format!("2026-10-05T10:{n:02}:{s:02}.000Z");
    let message = |id: String, role: &str, at: String, starts: Option<bool>| json!({
        "id": id, "role": role, "text": format!("text of {id}"), "turnId": null, "streaming": false, "startsNewTurn": starts, "createdAt": at, "updatedAt": at });
    let activity = |id: String, kind: &str, at: String, payload: Value| json!({
        "id": id, "tone": "info", "kind": kind, "summary": "", "payload": payload, "turnId": null, "createdAt": at });
    let (mut messages, mut activities) = (Vec::new(), Vec::new());
    for n in 0..30 {
        messages.push(message(format!("q{n}"), "user", at(n, 0), Some(true)));
        activities.push(activity(format!("t{n}"), "tool.completed", at(n, 1), json!({})));
        messages.push(message(format!("a{n}"), "assistant", at(n, 2), None));
    }
    // Sent into the turn at work: no place to start at.
    messages.insert(59, message("joined".into(), "user", at(29, 1), Some(false)));
    activities.push(activity("usage-old".into(), "context-window.updated", at(1, 1), json!({})));
    activities.push(activity("usage".into(), "context-window.updated", at(2, 1), json!({})));
    activities.push(activity("open".into(), "user-input.requested", at(3, 1), json!({ "requestId": "r1" })));
    activities.push(activity("done".into(), "approval.requested", at(3, 1), json!({ "requestId": "r2" })));
    activities.push(activity("done-too".into(), "approval.resolved", at(3, 2), json!({ "requestId": "r2" })));
    let mut whole = create("chat", Path::new("/w"))["command"].clone();
    for (key, value) in [("id", json!("chat")), ("latestTurn", Value::Null), ("updatedAt", json!(T0)), ("deletedAt", Value::Null), ("messages", json!(messages)),
                         ("activities", json!(activities)), ("checkpoints", json!([])), ("session", Value::Null)] {
        whole[key] = value;
    }
    let whole: cascade_chat::contracts::orchestration::OrchestrationThread = serde_json::from_value(whole).unwrap();
    let read_lines = |last: Option<usize>, from: Option<&str>, lines: usize| {
        let mut thread = whole.clone();
        let part = keep_part(&mut thread, last, from, lines);
        let ids: Vec<String> = thread.activities.iter().map(|each| each.id.as_str().to_owned()).collect();
        (part, thread.messages.first().unwrap().id.as_str().to_owned(), thread.messages.len(), ids)
    };
    let read = |last: Option<usize>, from: Option<&str>| read_lines(last, from, 0);

    assert_eq!(read(None, None), (None, "q0".into(), 61, whole.activities.iter().map(|each| each.id.as_str().to_owned()).collect()));
    let (part, first, count, ids) = read(Some(2), None);
    let (from, earlier, said) = part.unwrap();
    assert_eq!((from.as_str(), earlier, first.as_str(), count), ("q28", true, "q28", 5));
    assert_eq!((said.len(), &said[27]), (28, &json!({ "id": "q27", "text": "text of q27" })));
    assert_eq!(ids, ["t28", "t29", "usage", "open"]);
    // The same part again, then more of it, to its very start.
    assert_eq!(read(Some(0), Some("q28")).1, "q28");
    assert_eq!(read(Some(20), Some("q28")).1, "q8");
    let (part, first, ..) = read(Some(20), Some("q8"));
    assert_eq!((part, first.as_str()), (Some(("q0".into(), false, vec![])), "q0"));
    // Not in the chat any more.
    assert_eq!(read(Some(0), Some("gone")).1, "q10");
    // Short ones are read further back, until they fill the window: three lines each message has here, and one was sent on the way.
    assert_eq!(read_lines(Some(2), None, 15).1, "q28");
    assert_eq!(read_lines(Some(2), None, 16).1, "q27");
    assert_eq!(read_lines(Some(2), None, 10_000).1, "q10", "a page at most");
    assert_eq!(read_lines(Some(3), Some("q28"), 10_000).1, "q25", "older ones are as many as were asked for");
}

#[tokio::test]
async fn a_chat_is_created_read_and_sent_a_turn_through_the_rpc() {
    let dir = tempfile::tempdir().unwrap();
    let work = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let app = app_with_engine(dir.path(), &spawner).await;
    let mut events = app.events.subscribe();
    let router = build_app(app.clone());

    let (status, created) = rpc_call(&router, "orchestration.dispatchCommand", create("chat-1", work.path())).await;
    assert_eq!(status, StatusCode::OK, "{created}");
    let created_sequence = created["result"]["sequence"].as_u64().unwrap();
    assert!(created_sequence >= 1);
    let shell = next_event(&mut events, |event| event["type"] == "chat-shell").await;
    assert_eq!(shell["shell"]["id"], "chat-1");

    let (status, snapshot) = rpc_call(&router, "orchestration.getThreadDetailSnapshot", json!({ "threadId": "chat-1" })).await;
    assert_eq!(status, StatusCode::OK);
    let snapshot = &snapshot["result"];
    assert_eq!(snapshot["snapshotSequence"].as_u64(), Some(created_sequence));
    assert_eq!(snapshot["thread"]["id"], "chat-1");
    assert_eq!(snapshot["thread"]["workingDirectory"], work.path().to_string_lossy().as_ref());

    let (_, same) = rpc_call(&router, "orchestration.getThreadDetailSnapshot",
        json!({ "threadId": "chat-1", "sinceSequence": created_sequence })).await;
    assert_eq!(same["result"], json!({"snapshotSequence": created_sequence, "unchanged": true}));
    let (_, stale) = rpc_call(&router, "orchestration.getThreadDetailSnapshot",
        json!({ "threadId": "chat-1", "sinceSequence": created_sequence + 1 })).await;
    assert_eq!(stale["result"]["thread"]["id"], "chat-1");

    let (_, missing) = rpc_call(&router, "orchestration.getThreadDetailSnapshot", json!({ "threadId": "none" })).await;
    assert_eq!(missing, json!({ "result": null }));

    let (_, listed) = rpc_call(&router, "chat.listThreads", json!({ "projectId": STANDALONE_PROJECT_ID })).await;
    assert_eq!(listed["result"].as_array().map(|shells| shells.len()), Some(1));

    let turn = json!({ "command": {
        "type": "thread.turn.start",
        "commandId": "turn-1",
        "threadId": "chat-1",
        "message": { "messageId": "message-1", "role": "user", "text": "hello", "attachments": [] },
        "assistantDeliveryMode": "streaming",
        "dispatchMode": "queue",
        "runtimeMode": "approval-required",
        "interactionMode": "default",
        "createdAt": T0,
    }});
    let (status, sent) = rpc_call(&router, "orchestration.dispatchCommand", turn).await;
    assert_eq!(status, StatusCode::OK, "{sent}");
    assert!(sent["result"]["sequence"].as_u64().unwrap() > created_sequence);
    let published = next_event(&mut events, |event| {
        event["type"] == "chat-thread"
            && event["events"].as_array().is_some_and(|list| list.iter().any(|e| e["type"] == "thread.message-sent"))
    })
    .await;
    assert_eq!(published["threadId"], "chat-1");
    assert!(published["events"].as_array().unwrap().iter().all(|event| event["sequence"].as_u64().unwrap() > created_sequence));

    // The turn starts the CLI through the engine's spawner, in the chat's folder.
    let child = timeout(WAIT, spawner.next()).await.expect("the engine started the CLI");
    assert_eq!(child.spec.cwd.as_deref(), Some(work.path()));
    drop(child);
    app.chat.shutdown().await;
}

#[tokio::test]
async fn an_unknown_method_is_unavailable_and_a_rejected_command_invalid() {
    let dir = tempfile::tempdir().unwrap();
    let work = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let app = app_with_engine(dir.path(), &spawner).await;
    let router = build_app(app.clone());

    let (status, unknown) = rpc_call(&router, "server.reboot", json!({})).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    assert_eq!(unknown["error"]["code"], "unavailable");

    let (status, _) = rpc_call(&router, "orchestration.dispatchCommand", create("chat-2", work.path())).await;
    assert_eq!(status, StatusCode::OK);
    let (status, again) = rpc_call(&router, "orchestration.dispatchCommand", create("chat-2", work.path())).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "{again}");
    assert_eq!(again["error"]["code"], "invalid");
    assert!(again["error"]["message"].as_str().is_some_and(|message| !message.is_empty()));

    let (status, malformed) = rpc_call(&router, "orchestration.dispatchCommand", json!({ "command": { "type": "thread.nonsense" } })).await;
    assert_eq!((status, malformed["error"]["code"].as_str()), (StatusCode::BAD_REQUEST, Some("invalid")));

    let (_, plugins) = rpc_call(&router, "provider.listPlugins", json!({ "provider": "codex" })).await;
    assert_eq!(plugins["result"]["marketplaces"], json!([]));
    let (_, capabilities) = rpc_call(&router, "provider.getComposerCapabilities", json!({ "provider": "claudeAgent" })).await;
    assert_eq!(capabilities["result"]["supportsThreadCompaction"], true);
    let (_, codex) = rpc_call(&router, "provider.getComposerCapabilities", json!({ "provider": "codex" })).await;
    assert_eq!(codex["result"]["supportsThreadCompaction"], false);
    app.chat.shutdown().await;
}

#[tokio::test]
async fn without_an_engine_the_chat_calls_are_unavailable() {
    let dir = tempfile::tempdir().unwrap();
    let router = build_app(AppState::new(crate::Database::open(dir.path()).unwrap(), None));
    let (status, reply) = rpc_call(&router, "chat.listThreads", json!({})).await;
    assert_eq!((status, reply["error"]["code"].as_str()), (StatusCode::NOT_FOUND, Some("unavailable")));
}

#[tokio::test]
async fn an_attachment_is_saved_from_base64() {
    let dir = tempfile::tempdir().unwrap();
    let app = app_with_engine(dir.path(), &ScriptedSpawner::new()).await;
    let router = build_app(app.clone());
    let (status, saved) = rpc_call(
        &router,
        "attachments.save",
        json!({ "threadId": "chat-3", "type": "file", "name": "note.txt", "mimeType": "text/plain", "dataBase64": "aGVsbG8gd29ybGQ=" }),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{saved}");
    assert_eq!((saved["result"]["type"].as_str(), saved["result"]["sizeBytes"].as_u64()), (Some("file"), Some(11)));
    let id = saved["result"]["id"].as_str().unwrap();
    let stored: Vec<_> = std::fs::read_dir(dir.path().join("chat/attachments")).unwrap().flatten().collect();
    assert!(stored.iter().any(|entry| entry.file_name().to_string_lossy().starts_with(id)));
    app.chat.shutdown().await;
}

/// `attachments.save` of `size` bytes of zeros, as base64.
fn attachment(size: usize) -> Value {
    json!({ "threadId": "chat-big", "type": "file", "name": "big.bin", "mimeType": "application/octet-stream", "dataBase64": "AAAA".repeat(size / 3) })
}

#[tokio::test]
async fn an_attachment_up_to_the_engine_limit_saves_and_a_larger_one_is_invalid() {
    assert!(
        RPC_BODY_LIMIT as u64 >= PROVIDER_SEND_TURN_MAX_FILE_BYTES.div_ceil(3) * 4 + 64 * 1024,
        "the route takes the largest file the engine takes, as base64"
    );
    let dir = tempfile::tempdir().unwrap();
    let app = app_with_engine(dir.path(), &ScriptedSpawner::new()).await;
    let router = build_app(app.clone());

    // 20 MB: past the router's own 15 MiB as base64, inside the route's.
    let (status, saved) = rpc_call(&router, "attachments.save", attachment(20_000_000)).await;
    assert_eq!(status, StatusCode::OK, "{}", saved.to_string().chars().take(300).collect::<String>());
    assert_eq!(saved["result"]["sizeBytes"].as_u64(), Some(19_999_998));

    // 26 MB: the body is taken, but the file is refused before it is decoded.
    let (status, refused) = rpc_call(&router, "attachments.save", attachment(26 * 1024 * 1024)).await;
    assert_eq!((status, refused["error"]["code"].as_str()), (StatusCode::BAD_REQUEST, Some("invalid")), "{refused}");
    // An image by the engine's image limit.
    let mut image = attachment(11 * 1024 * 1024);
    image["mimeType"] = json!("image/png");
    let (status, refused) = rpc_call(&router, "attachments.save", image).await;
    assert_eq!((status, refused["error"]["code"].as_str()), (StatusCode::BAD_REQUEST, Some("invalid")), "{refused}");

    // 40 MB: past the route's limit, still answered as an error the page reads.
    let (status, refused) = rpc_call(&router, "attachments.save", attachment(40_000_000)).await;
    assert_eq!((status, refused["error"]["code"].as_str()), (StatusCode::PAYLOAD_TOO_LARGE, Some("invalid")), "{refused}");
    assert!(refused["error"]["message"].as_str().is_some_and(|message| !message.is_empty()));
    app.chat.shutdown().await;
}

#[test]
fn a_decoded_length_is_counted_without_decoding() {
    for text in ["aGVsbG8gd29ybGQ=", "aGk", "-_8=", "aGVs\nbG8=", ""] {
        assert_eq!(decoded_length(text), decode_base64(text).unwrap().len() as u64, "{text}");
    }
}

#[tokio::test]
async fn a_body_the_route_cannot_read_is_an_invalid_error() {
    let dir = tempfile::tempdir().unwrap();
    let router = build_app(AppState::new(crate::Database::open(dir.path()).unwrap(), None));
    let send = |content_type: Option<&str>, body: &str| {
        let mut request = Request::post("/api/chat/rpc");
        if let Some(content_type) = content_type {
            request = request.header("content-type", content_type);
        }
        let request = request.body(Body::from(body.to_owned())).unwrap();
        let router = router.clone();
        async move {
            let response = router.oneshot(request).await.unwrap();
            let status = response.status();
            let bytes = response.into_body().collect().await.unwrap().to_bytes();
            (status, serde_json::from_slice::<Value>(&bytes).expect("a JSON error"))
        }
    };
    for (content_type, body, expected) in [
        (Some("application/json"), "{not json", StatusCode::BAD_REQUEST),
        (Some("application/json"), r#"{"params":{}}"#, StatusCode::UNPROCESSABLE_ENTITY),
        (None, r#"{"method":"chat.listThreads"}"#, StatusCode::UNSUPPORTED_MEDIA_TYPE),
    ] {
        let (status, reply) = send(content_type, body).await;
        assert_eq!((status, reply["error"]["code"].as_str()), (expected, Some("invalid")), "{body}: {reply}");
        assert!(reply["error"]["message"].as_str().is_some_and(|message| !message.is_empty()));
    }
}

#[tokio::test]
async fn a_chats_files_are_read_in_its_own_folder_whatever_cwd_the_page_sends() {
    let work = tempfile::tempdir().unwrap();
    std::fs::write(work.path().join("mine.txt"), "mine").unwrap();
    let foreign = tempfile::tempdir().unwrap();
    std::fs::write(foreign.path().join("secret.txt"), "secret").unwrap();
    let dir = tempfile::tempdir().unwrap();
    let app = app_with_engine(dir.path(), &ScriptedSpawner::new()).await;
    let router = build_app(app.clone());
    let (status, _) = rpc_call(&router, "orchestration.dispatchCommand", create("chat-folder", work.path())).await;
    assert_eq!(status, StatusCode::OK);
    let cwd = foreign.path().to_string_lossy().into_owned();
    let read = |thread: &str, relative: &str| {
        let params = json!({ "cwd": cwd, "threadId": thread, "relativePath": relative });
        let router = router.clone();
        async move { rpc_call(&router, "projects.readFile", params).await }
    };

    let (status, refused) = read("chat-folder", "secret.txt").await;
    assert!(status.is_client_error(), "the page's cwd is not the chat's folder: {refused}");
    let (status, mine) = read("chat-folder", "mine.txt").await;
    assert_eq!((status, mine["result"]["contents"].as_str()), (StatusCode::OK, Some("mine")));
    let (_, found) = rpc_call(&router, "projects.searchEntries", json!({ "cwd": cwd, "threadId": "chat-folder", "query": "" })).await;
    assert_eq!(found["result"]["entries"], json!([{ "path": "mine.txt", "kind": "file" }]));
    let (_, refs) = rpc_call(
        &router,
        "projects.resolveWorkspaceFileReferences",
        json!({ "cwd": cwd, "threadId": "chat-folder", "relativePaths": ["secret.txt", "mine.txt"] }),
    )
    .await;
    assert_eq!(refs["result"]["relativePaths"], json!([null, "mine.txt"]));

    // A chat not created yet reads where the page says.
    let (status, new) = read("chat-not-yet", "secret.txt").await;
    assert_eq!((status, new["result"]["contents"].as_str()), (StatusCode::OK, Some("secret")));
    app.chat.shutdown().await;
}

/// Answers `git ls-files` slowly, counting how often it is asked.
#[derive(Default)]
struct SlowGit {
    listings: std::sync::atomic::AtomicUsize,
}

impl cli::CommandRunner for SlowGit {
    fn output<'a>(&'a self, invocation: cli::Invocation) -> std::pin::Pin<Box<dyn std::future::Future<Output = anyhow::Result<Vec<u8>>> + Send + 'a>> {
        Box::pin(async move {
            assert_eq!(invocation.program, "git");
            self.listings.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            tokio::time::sleep(Duration::from_millis(150)).await;
            Ok(b"src/a.rs\0src/b.rs\0".to_vec())
        })
    }
}

#[tokio::test]
async fn concurrent_cold_searches_of_a_folder_share_one_listing() {
    let work = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let router = build_app(AppState::new(crate::Database::open(dir.path()).unwrap(), None));
    let git = Arc::new(SlowGit::default());
    let search = |query: &str| rpc_call(&router, "projects.searchEntries", json!({ "cwd": work.path().to_string_lossy(), "query": query }));
    let (a, b, c) = cli::scoped(git.clone(), async { tokio::join!(search("a"), search("b"), search("src")) }).await;
    assert_eq!(git.listings.load(std::sync::atomic::Ordering::SeqCst), 1, "one listing for three cold searches");
    assert_eq!(a.1["result"]["entries"][0]["path"], "src/a.rs");
    assert_eq!(b.1["result"]["entries"][0]["path"], "src/b.rs");
    assert_eq!(c.1["result"]["entries"][0], json!({ "path": "src", "kind": "directory" }));
}

/// Answers `--version` slowly, counting how often it is asked.
#[derive(Default)]
struct SlowVersion {
    asked: std::sync::atomic::AtomicUsize,
}

impl cli::CommandRunner for SlowVersion {
    fn output<'a>(&'a self, _: cli::Invocation) -> std::pin::Pin<Box<dyn std::future::Future<Output = anyhow::Result<Vec<u8>>> + Send + 'a>> {
        Box::pin(async move {
            self.asked.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            tokio::time::sleep(Duration::from_millis(300)).await;
            Ok(b"1.2.3 (CLI)".to_vec())
        })
    }
}

#[tokio::test]
async fn provider_statuses_probe_the_clis_at_once_and_concurrent_calls_share_the_probes() {
    let dir = tempfile::tempdir().unwrap();
    let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    let installed = Agent::ALL.into_iter().filter(|agent| cli::find(agent.profile().command).is_some()).count();
    let runner = Arc::new(SlowVersion::default());
    let started = std::time::Instant::now();
    let (first, second) = cli::scoped(runner.clone(), async { tokio::join!(provider_statuses(&app), provider_statuses(&app)) }).await;
    let elapsed = started.elapsed();
    assert_eq!(first, second);
    assert_eq!(runner.asked.load(std::sync::atomic::Ordering::SeqCst), installed, "each installed CLI asked once, for both calls");
    if installed > 1 {
        assert!(elapsed < Duration::from_millis(550), "asked at once, not one after another: {elapsed:?}");
    }
    assert_eq!(first.as_array().map(Vec::len), Some(Agent::ALL.len()));
}

#[test]
fn base64_decodes_standard_and_url_safe_text() {
    assert_eq!(decode_base64("aGVsbG8gd29ybGQ=").unwrap(), b"hello world");
    assert_eq!(decode_base64("aGk").unwrap(), b"hi");
    assert_eq!(decode_base64("-_8=").unwrap(), [0xfb, 0xff]);
    assert!(decode_base64("not base64!").is_none());
}

#[test]
fn a_chat_cli_starts_by_its_path_and_out_of_the_agent_hooks() {
    let spec = SpawnSpec {
        program: "claude".into(),
        args: vec!["--verbose".into()],
        cwd: None,
        env: vec![("PATH".into(), "/adapter".into())],
        env_remove: vec!["CLAUDECODE".into()],
    };
    let launched = launch_spec(&spec);
    assert!(launched.program.starts_with('/'), "never a bare name: {}", launched.program);
    assert!(launched.program.ends_with("/claude"));
    let paths: Vec<&str> = launched.env.iter().filter(|(key, _)| key == "PATH").map(|(_, value)| value.as_str()).collect();
    assert_eq!(paths.last(), Some(&"/adapter"), "the adapter's own variable wins");
    assert!(paths.len() == 2, "the search path is set first");
    for name in ["CLAUDECODE", "CASCADE_RUN_ID", "CASCADE_PORT_FILE"] {
        assert!(launched.env_remove.iter().any(|removed| removed == name), "{name}");
    }
}

#[test]
fn an_adapter_is_told_where_its_cli_is() {
    let told = |value: &str| {
        let env = vec![("CODEX_PATH".to_owned(), value.to_owned())];
        let launched = launch_spec(&SpawnSpec { program: "codex-acp".into(), env, ..SpawnSpec::default() });
        launched.env.into_iter().find(|(key, _)| key == "CODEX_PATH").unwrap().1
    };
    let found = told("sh");
    assert!(found.starts_with('/') && found.ends_with("/sh"), "a bare name is found in the project's folder too: {found}");
    assert_eq!(told("/opt/codex"), "/opt/codex");
    assert_eq!(told("no-such-cli"), "no-such-cli", "the adapter says that it is missing");
}

#[tokio::test]
async fn read_file_stays_inside_the_folder() {
    let outside = tempfile::tempdir().unwrap();
    std::fs::write(outside.path().join("secret.txt"), "secret").unwrap();
    let folder = outside.path().join("work");
    std::fs::create_dir_all(folder.join("src")).unwrap();
    std::fs::write(folder.join("src/a.rs"), "fn main() {}\r\n").unwrap();
    std::os::unix::fs::symlink(outside.path().join("secret.txt"), folder.join("leak.txt")).unwrap();
    std::os::unix::fs::symlink(folder.join("src/a.rs"), folder.join("inside.rs")).unwrap();
    let dir = tempfile::tempdir().unwrap();
    let router = build_app(AppState::new(crate::Database::open(dir.path()).unwrap(), None));
    let cwd = folder.to_string_lossy().into_owned();
    let read = |relative: &str| {
        let router = router.clone();
        let params = json!({ "cwd": cwd, "relativePath": relative });
        async move { rpc_call(&router, "projects.readFile", params).await }
    };

    let (status, found) = read("./src/a.rs").await;
    assert_eq!(status, StatusCode::OK, "{found}");
    let found = &found["result"];
    assert_eq!((found["relativePath"].as_str(), found["contents"].as_str()), (Some("src/a.rs"), Some("fn main() {}\r\n")));
    assert_eq!((found["lineEnding"].as_str(), found["encoding"].as_str()), (Some("crlf"), Some("utf8")));
    for escape in ["../secret.txt", "src/../../secret.txt", "/etc/hosts", "leak.txt"] {
        let (status, refused) = read(escape).await;
        assert!(status.is_client_error(), "{escape} was read: {refused}");
        assert!(refused["result"].is_null());
    }
    let (status, linked) = read("inside.rs").await;
    assert_eq!((status, linked["result"]["symlink"].as_bool()), (StatusCode::OK, Some(true)), "a link that stays inside is read");

    let (_, refs) = rpc_call(
        &router,
        "projects.resolveWorkspaceFileReferences",
        json!({ "cwd": cwd, "relativePaths": ["a.rs", "src/a.rs", "../secret.txt", "missing.rs"] }),
    )
    .await;
    assert_eq!(refs["result"]["relativePaths"], json!(["src/a.rs", "src/a.rs", null, null]));
    let (_, found) = rpc_call(&router, "projects.searchEntries", json!({ "cwd": cwd, "query": "a.r", "limit": 10 })).await;
    assert_eq!(found["result"]["entries"][0], json!({ "path": "src/a.rs", "kind": "file", "parentPath": "src" }));
}

/// The fixture is a Claude Code session file as Claude writes it: a turn that ran a command, and
/// one waiting on an approval to run another.
const CLAUDE_TRANSCRIPT: &str = include_str!("fixtures/claude-transcript.jsonl");
const SESSION: &str = "5b0c2f1e-4f7a-4d8e-9a51-0d3c6e2b7a10";

fn read_fixture(home: &Path, run: Option<&str>) -> (Agent, crate::agents::TranscriptQuery, Value) {
    let project = home.join(".claude/projects/-w-chat");
    std::fs::create_dir_all(&project).unwrap();
    std::fs::write(project.join(format!("{SESSION}.jsonl")), CLAUDE_TRANSCRIPT).unwrap();
    let query: crate::agents::TranscriptQuery = serde_json::from_value(json!({
        "cli": "claude", "worktree": "/w/chat", "session": SESSION, "format": "thread", "runId": run, "threadId": "session-1",
    }))
    .unwrap();
    let found = crate::agents::transcript::read_with(home, Agent::Claude, "/w/chat", None, Some(SESSION), true);
    (Agent::Claude, query, found)
}

#[tokio::test]
async fn a_terminal_transcript_reads_as_a_thread_of_messages_and_tool_activities() {
    let home = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    let (agent, query, found) = read_fixture(home.path(), None);
    let read = thread_of_transcript(&app, agent, &query, found.clone()).await;
    let snapshot = &read["snapshot"];
    assert!(snapshot["snapshotSequence"].as_i64().unwrap() > 0);
    let thread: OrchestrationThread = serde_json::from_value(snapshot["thread"].clone()).expect("an OrchestrationThread");
    assert_eq!(thread.id.as_str(), "session-1");
    assert_eq!(thread.project_id.as_str(), STANDALONE_PROJECT_ID);

    let messages: Vec<(String, &str)> = thread.messages.iter().map(|m| (json!(m.role).as_str().unwrap().to_owned(), m.text.as_str())).collect();
    assert_eq!(
        messages,
        vec![
            ("user".to_owned(), "List the files here, then tell me how many there are."),
            ("assistant".to_owned(), "There are 2 entries: `README.md` and `src`."),
            ("user".to_owned(), "Now delete the build folder."),
        ]
    );
    let kinds: Vec<&str> = thread.activities.iter().map(|a| a.kind.as_str()).collect();
    assert_eq!(kinds, ["task.progress", "tool.started", "tool.completed", "tool.started"]);
    let started = &thread.activities[1];
    assert_eq!(started.payload["itemType"], "command_execution");
    assert_eq!(started.payload["detail"], "Bash: ls -1");
    assert_eq!(started.payload["data"]["toolCallId"], "toolu_01ABC");
    assert_eq!(started.payload["data"]["input"]["command"], "ls -1");
    let completed = &thread.activities[2];
    assert_eq!(completed.payload["status"], "completed");
    assert_eq!(completed.payload["data"]["result"]["content"], "README.md\nsrc");
    assert_eq!(thread.activities[0].payload["detail"], "I should run ls to see the files.");
    // In the order they happened, each with its turn.
    let times: Vec<&str> = thread.activities.iter().map(|a| a.created_at.as_str()).collect();
    assert!(times.windows(2).all(|pair| pair[0] < pair[1]), "{times:?}");
    assert_eq!(thread.activities[3].turn_id.as_ref().map(|t| t.as_str()), Some("turn:0b6d1a2e-0000-4000-8000-000000000008"));
    // The second turn waits on its command: the agent is at work.
    let latest = thread.latest_turn.as_ref().unwrap();
    assert_eq!(json!(latest.state), "running");
    assert_eq!(json!(thread.session.as_ref().unwrap().status), "running");

    let again = thread_of_transcript(&app, agent, &query, found).await;
    assert_eq!(again, read, "an unchanged transcript reads the same");
}

#[tokio::test]
async fn a_question_the_terminal_waits_on_is_asked_in_the_pages_own_panel() {
    let home = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    let router = build_app(app.clone());
    let _app_listening = app.events.subscribe();
    let input = json!({ "questions": [{ "question": "Which guard?", "header": "Dictation", "multiSelect": false,
        "options": [{ "label": "Sound guard", "description": "Only when nothing plays" },
                    { "label": "Trigger word", "description": "Say type first" }] }] });
    let hook = tokio::spawn({
        let (router, input) = (router.clone(), input.clone());
        async move { post(&router, "/api/hooks/permission?cli=claude&runId=pty7", json!({ "tool_name": "AskUserQuestion", "tool_input": input })).await }
    });
    timeout(WAIT, async {
        while app.permissions.waiting("pty7").await.0.is_empty() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("the hook's request was offered");

    let (agent, query, found) = read_fixture(home.path(), Some("pty7"));
    let read = thread_of_transcript(&app, agent, &query, found.clone()).await;
    let thread: OrchestrationThread = serde_json::from_value(read["snapshot"]["thread"].clone()).unwrap();
    assert!(!read.to_string().contains("approval.requested"), "a question is not an approval");
    let asked = thread.activities.iter().find(|a| a.kind == "user-input.requested").expect("a question asked");
    let offer = asked.payload["requestId"].as_str().unwrap().to_owned();
    assert_eq!(offer, app.permissions.waiting("pty7").await.0[0].id);
    let question = &asked.payload["questions"][0];
    assert_eq!((question["id"].as_str(), question["header"].as_str()), (Some("q-0"), Some("Dictation")));
    assert_eq!(question["options"][1]["label"], "Trigger word");
    assert_eq!(thread.has_pending_user_input, Some(true));

    // The page's answer, keyed by the question's id, reaches Claude keyed by the question's text.
    let reply = json!({ "id": offer, "reply": { "choice": "answer", "answers": { "q-0": ["Trigger word"] } } });
    let (status, _) = post(&router, "/api/agent/permission", reply).await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    let (_, decision) = timeout(WAIT, hook).await.unwrap().unwrap();
    let decision = &decision["hookSpecificOutput"]["decision"];
    assert_eq!(decision["behavior"], "allow");
    assert_eq!(decision["updatedInput"]["answers"]["Which guard?"], "Trigger word");
    let after = thread_of_transcript(&app, agent, &query, found).await;
    assert!(!after.to_string().contains("user-input.requested"), "answered, it is gone");
}

#[tokio::test]
async fn an_approval_the_terminal_waits_on_is_a_pending_request_its_offer_answers() {
    let home = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    let router = build_app(app.clone());
    // An offer nobody hears is left to the terminal at once: the app listens.
    let _app_listening = app.events.subscribe();
    // The terminal's hook asks, and waits for an answer.
    let hook = tokio::spawn({
        let router = router.clone();
        async move {
            post(
                &router,
                "/api/hooks/permission?cli=claude&runId=pty7",
                json!({ "tool_name": "Bash", "tool_input": { "command": "rm -rf build", "description": "Delete the build folder" } }),
            )
            .await
        }
    });
    timeout(WAIT, async {
        while app.permissions.waiting("pty7").await.0.is_empty() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("the hook's request was offered");

    let (agent, query, found) = read_fixture(home.path(), Some("pty7"));
    let read = thread_of_transcript(&app, agent, &query, found.clone()).await;
    let thread: OrchestrationThread = serde_json::from_value(read["snapshot"]["thread"].clone()).unwrap();
    let approval = thread.activities.iter().find(|a| a.kind == "approval.requested").expect("a pending approval");
    let offer = approval.payload["requestId"].as_str().unwrap().to_owned();
    assert_eq!(offer, app.permissions.waiting("pty7").await.0[0].id);
    assert_eq!(approval.payload["requestKind"], "command");
    assert_eq!(approval.payload["detail"], "Bash: rm -rf build");
    assert_eq!(approval.payload["sessionApprovalAvailable"], false, "Claude suggested nothing to keep");
    assert_eq!(thread.has_pending_approvals, Some(true));

    // Another terminal's read shows none of it.
    let (_, other, _) = read_fixture(home.path(), Some("pty8"));
    let elsewhere = thread_of_transcript(&app, agent, &other, found.clone()).await;
    assert!(!elsewhere.to_string().contains("approval.requested"));

    // The offer's id is what the app answers it by.
    let (status, _) = post(&router, "/api/agent/permission", json!({ "id": offer, "decision": "deny" })).await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    let (status, decision) = timeout(WAIT, hook).await.unwrap().unwrap();
    assert_eq!(status, StatusCode::OK);
    assert_eq!(decision["hookSpecificOutput"]["decision"]["behavior"], "deny");
    let after = thread_of_transcript(&app, agent, &query, found).await;
    assert!(!after.to_string().contains("approval.requested"), "answered, it is gone");
    assert!(
        after["snapshot"]["snapshotSequence"].as_i64() >= read["snapshot"]["snapshotSequence"].as_i64(),
        "the sequence never goes back"
    );
}

#[tokio::test]
async fn a_thread_read_since_its_revision_answers_the_revision_alone() {
    let home = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    read_fixture(home.path(), None);
    let query = |since: Option<&str>| -> crate::agents::TranscriptQuery {
        serde_json::from_value(json!({
            "cli": "claude", "worktree": "/w/chat", "session": SESSION, "format": "thread", "threadId": "session-1", "since": since,
        }))
        .unwrap()
    };
    let full = transcript_thread_in(&app, query(None), home.path().to_path_buf()).await;
    let revision = full["revision"].as_str().unwrap().to_owned();
    assert!(full["snapshot"]["thread"].is_object());
    assert!(revision.ends_with(":0"), "no terminal, no approvals: {revision}");

    let unchanged = transcript_thread_in(&app, query(Some(&revision)), home.path().to_path_buf()).await;
    assert_eq!(unchanged, json!({ "revision": revision }), "nothing rebuilt");

    // The approvals changed since (another time after the colon): rebuilt.
    let (file, _) = revision.rsplit_once(':').unwrap();
    let approvals = transcript_thread_in(&app, query(Some(&format!("{file}:1"))), home.path().to_path_buf()).await;
    assert_eq!(approvals, full);
    // The transcript changed since: rebuilt.
    let written = transcript_thread_in(&app, query(Some("1-1:0")), home.path().to_path_buf()).await;
    assert_eq!(written, full);
}

/// A phone reads a long conversation from its end, and what is older a part at a time.
#[tokio::test]
async fn a_thread_is_read_in_parts() {
    let home = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    read_fixture(home.path(), None);
    let file = crate::agents::transcript::path(home.path(), Agent::Claude, "/w/chat", Some(SESSION)).unwrap();
    let write = |count: usize| {
        let lines: Vec<String> = (0..count)
            .flat_map(|n| {
                [
                    json!({"type": "user", "uuid": format!("u{n}"), "message": {"role": "user", "content": format!("ask {n}")}}).to_string(),
                    json!({"type": "assistant", "uuid": format!("a{n}"), "message": {"id": format!("m{n}"), "model": "m", "content": [{"type": "text", "text": format!("answer {n}")}]}}).to_string(),
                ]
            })
            .collect();
        std::fs::write(&file, lines.join("\n") + "\n").unwrap();
    };
    let read = |since: Option<String>, last: Option<usize>, from: Option<&str>| {
        let query = serde_json::from_value(json!({
            "cli": "claude", "worktree": "/w/chat", "session": SESSION, "format": "thread", "threadId": "session-1", "since": since, "last": last, "from": from,
        }));
        transcript_thread_in(&app, query.unwrap(), home.path().to_path_buf())
    };
    let first = |answer: &Value| answer["snapshot"]["thread"]["messages"][0]["text"].clone();
    write(50);
    let latest = read(None, Some(20), None).await;
    assert_eq!((first(&latest), &latest["earlier"]), (json!("ask 30"), &json!(true)));
    let from = latest["from"].as_str().unwrap().to_owned();
    let older = read(None, Some(25), Some(&from)).await;
    assert_eq!((first(&older), &older["earlier"]), (json!("ask 5"), &json!(true)));
    let all = read(None, Some(25), older["from"].as_str()).await;
    assert_eq!((first(&all), &all["earlier"]), (json!("ask 0"), &json!(false)));
    assert_eq!(all["snapshot"], read(None, None, None).await["snapshot"], "all of it, as it is read without parts");
    // Short ones are read further back, until they fill the window.
    let filled = serde_json::from_value(json!({
        "cli": "claude", "worktree": "/w/chat", "session": SESSION, "format": "thread", "last": 2, "lines": 30,
    }));
    assert_eq!(first(&transcript_thread_in(&app, filled.unwrap(), home.path().to_path_buf()).await), json!("ask 45"));
    // The part a reader has is the same one once more was said.
    let had = latest["revision"].as_str().unwrap().to_owned();
    assert!(read(Some(had.clone()), Some(0), Some(&from)).await.get("snapshot").is_none(), "nothing new");
    write(53);
    let grown = read(Some(had), Some(0), Some(&from)).await;
    assert_eq!((first(&grown), &grown["from"]), (json!("ask 30"), &json!(from)));
    assert_eq!(grown["snapshot"]["thread"]["messages"].as_array().unwrap().len(), 46);
    // Another conversation took its place.
    assert_eq!(first(&read(None, Some(0), Some("gone")).await), json!("ask 33"));

    // A long one is read from its end alone, however often, until more is asked for than the end has.
    let printed = "x".repeat(64 * 1024);
    let lines: Vec<String> = (0..300)
        .flat_map(|n| {
            [
                json!({"type": "user", "uuid": format!("u{n}"), "message": {"role": "user", "content": format!("ask {n}")}}),
                json!({"type": "assistant", "uuid": format!("a{n}"), "message": {"id": format!("m{n}"), "model": "m", "content": [{"type": "tool_use", "id": format!("t{n}"), "name": "Bash", "input": {"command": "ls"}}]}}),
                json!({"type": "user", "uuid": format!("r{n}"), "message": {"content": [{"type": "tool_result", "tool_use_id": format!("t{n}"), "content": printed}]}}),
            ]
        })
        .map(|line| line.to_string())
        .collect();
    std::fs::write(&file, lines.join("\n") + "\n").unwrap();
    let latest = read(None, Some(200), None).await;
    let from = latest["from"].as_str().unwrap().to_owned();
    assert_eq!((&latest["earlier"], &latest["partial"]), (&json!(true), &json!(false)));
    let start: usize = first(&latest).as_str().unwrap()[4..].parse().unwrap();
    assert!((220..260).contains(&start), "what its end has of them: {start}");
    let had = latest["revision"].as_str().unwrap().to_owned();
    assert!(read(Some(had), Some(0), Some(&from)).await.get("snapshot").is_none(), "nothing more to read for that");
    let again = read(Some("older".into()), Some(0), Some(&from)).await;
    assert_eq!(first(&again), first(&latest));
    let older = read(None, Some(40), Some(&from)).await;
    assert_eq!((first(&older), &older["earlier"]), (json!(format!("ask {}", start - 40)), &json!(true)));
    let all = read(None, Some(300), Some(&from)).await;
    assert_eq!((first(&all), &all["earlier"]), (json!("ask 0"), &json!(false)));
}

/// A page of history comes by itself, its first items under the turn they are of.
#[tokio::test]
async fn a_page_of_a_thread_is_read_by_its_cursor() {
    let home = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    read_fixture(home.path(), None);
    let file = crate::agents::transcript::path(home.path(), Agent::Claude, "/w/chat", Some(SESSION)).unwrap();
    let mut lines = vec![json!({"type": "user", "uuid": "u", "message": {"role": "user", "content": "go"}}).to_string()];
    lines.extend((0..120).map(|n| json!({"type": "assistant", "uuid": format!("a{n}"), "message": {"model": "m", "content": [{"type": "text", "text": format!("step {n}")}]}}).to_string()));
    std::fs::write(&file, lines.join("\n") + "\n").unwrap();
    let read = |before: &str| {
        let query = json!({"cli": "claude", "worktree": "/w/chat", "session": SESSION, "format": "thread", "threadId": "s", "before": before});
        transcript_thread_in(&app, serde_json::from_value(query).unwrap(), home.path().to_path_buf())
    };
    let (mut before, mut said) = (String::new(), Vec::new());
    loop {
        let page = read(&before).await;
        let messages = page["snapshot"]["thread"]["messages"].as_array().unwrap().clone();
        assert!(messages.len() <= 50 && messages.iter().all(|message| message["turnId"] == "turn:u"));
        said.splice(0..0, messages.iter().map(|message| (message["id"].clone(), message["text"].clone())));
        if page["earlier"] == false {
            break;
        }
        before = page["before"].as_str().unwrap().to_owned();
    }
    assert_eq!((said.len(), &said[0].1, &said[120].1), (121, &json!("go"), &json!("step 119")));
    let whole = transcript_thread_in(&app, serde_json::from_value(json!({"cli": "claude", "worktree": "/w/chat", "session": SESSION, "format": "thread", "threadId": "s"})).unwrap(), home.path().to_path_buf()).await;
    let whole = whole["snapshot"]["thread"]["messages"].as_array().unwrap().iter().map(|message| (message["id"].clone(), message["text"].clone())).collect::<Vec<_>>();
    assert_eq!(said, whole, "the same names as a read of it all gives");
    assert_eq!(read("1:5").await, json!({"gone": true}));
}

/// A reader that shows a row for each call is given no more, and what is in one by itself.
#[tokio::test]
async fn a_thread_comes_with_short_rows_and_a_step_by_itself() {
    let (home, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    read_fixture(home.path(), None);
    let file = crate::agents::transcript::path(home.path(), Agent::Claude, "/w/chat", Some(SESSION)).unwrap();
    let printed = "x".repeat(5_000);
    let lines = [
        json!({"type": "user", "uuid": "u", "message": {"role": "user", "content": "go"}}),
        json!({"type": "assistant", "uuid": "a", "message": {"model": "m", "content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "ls"}}]}}),
        json!({"type": "user", "uuid": "r", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": printed}]}}),
    ];
    std::fs::write(&file, lines.map(|line| line.to_string()).join("\n") + "\n").unwrap();
    let read = async |more: Value| {
        let mut query = json!({"cli": "claude", "worktree": "/w/chat", "session": SESSION, "format": "thread", "threadId": "s"});
        query.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        transcript_thread_in(&app, serde_json::from_value(query).unwrap(), home.path().to_path_buf()).await
    };
    for part in [json!({"brief": true}), json!({"brief": true, "last": 2, "lines": 100}), json!({"brief": true, "before": ""})] {
        let short = read(part).await;
        let steps = short["snapshot"]["thread"]["activities"].as_array().unwrap();
        let steps: Vec<_> = steps.iter().filter(|step| step["payload"]["data"]["toolCallId"] == "t1").collect();
        assert_eq!((steps.len(), &steps[0]["payload"]["data"]["more"], &steps[0]["payload"]["data"]["input"]), (1, &json!(true), &json!({"command": "ls"})));
        assert!(!short.to_string().contains(&printed));
    }
    assert!(read(json!({})).await.to_string().contains(&printed), "one that asks for no rows has it all");
    let step = read(json!({"step": "t1"})).await;
    assert_eq!((&step["status"], step["data"]["result"]["content"].as_str().map(str::len)), (&json!("completed"), Some(5_000)));
    assert_eq!(read(json!({"step": "t2"})).await, Value::Null);
}

#[tokio::test]
async fn an_attachment_is_read_back_as_base64_and_only_by_its_id() {
    let dir = tempfile::tempdir().unwrap();
    let app = app_with_engine(dir.path(), &ScriptedSpawner::new()).await;
    let router = build_app(app.clone());
    let (_, saved) = rpc_call(
        &router,
        "attachments.save",
        json!({ "threadId": "chat-4", "type": "image", "name": "dot.png", "mimeType": "image/png", "dataBase64": "iVBORw0KGgo=" }),
    )
    .await;
    let id = saved["result"]["id"].as_str().unwrap().to_owned();
    let (status, read) = rpc_call(&router, "attachments.read", json!({ "attachmentId": id })).await;
    assert_eq!(status, StatusCode::OK, "{read}");
    assert_eq!(read["result"], json!({ "mimeType": "image/png", "dataBase64": "iVBORw0KGgo=" }));

    std::fs::write(dir.path().join("chat/secret.txt"), "no").unwrap();
    for refused in ["../secret", "../chat/secret", "/etc/passwd", &format!("{id}.png"), &format!("{id}/x"), ""] {
        let (status, body) = rpc_call(&router, "attachments.read", json!({ "attachmentId": refused })).await;
        assert_eq!((status, body["error"]["code"].as_str()), (StatusCode::BAD_REQUEST, Some("invalid")), "{refused}: {body}");
    }
    let unknown = "chat-4-0f8fad5b-d9cb-469f-a165-70867728950e";
    let (status, _) = rpc_call(&router, "attachments.read", json!({ "attachmentId": unknown })).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    app.chat.shutdown().await;
}

#[test]
fn base64_round_trips() {
    for bytes in [&b""[..], b"f", b"fo", b"foo", b"foob", b"\xff\x00\x10"] {
        assert_eq!(decode_base64(&encode_base64(bytes)).unwrap(), bytes);
    }
    assert_eq!(encode_base64(b"hello world"), "aGVsbG8gd29ybGQ=");
}

#[tokio::test]
async fn the_shell_snapshot_and_diffs_are_served_in_synaras_shapes() {
    let dir = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let app = app_with_engine(dir.path(), &ScriptedSpawner::new()).await;
    let router = build_app(app.clone());
    let (status, _) = rpc_call(&router, "orchestration.dispatchCommand", create("chat-5", workspace.path())).await;
    assert_eq!(status, StatusCode::OK);

    let (status, snapshot) = rpc_call(&router, "orchestration.getShellSnapshot", json!({})).await;
    assert_eq!(status, StatusCode::OK, "{snapshot}");
    let snapshot = &snapshot["result"];
    assert_eq!(snapshot["threads"][0]["id"], "chat-5");
    assert!(snapshot["snapshotSequence"].as_u64().unwrap() >= 1);
    assert_eq!((snapshot["spaces"].clone(), snapshot["projects"].clone()), (json!([]), json!([])));

    // No turn has run: an empty range is an empty diff, and a turn with no checkpoint is not there.
    let (status, empty) =
        rpc_call(&router, "orchestration.getTurnDiff", json!({ "threadId": "chat-5", "fromTurnCount": 0, "toTurnCount": 0 })).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(empty["result"], json!({ "threadId": "chat-5", "fromTurnCount": 0, "toTurnCount": 0, "diff": "" }));
    let (status, missing) =
        rpc_call(&router, "orchestration.getFullThreadDiff", json!({ "threadId": "chat-5", "toTurnCount": 1 })).await;
    assert_eq!(status, StatusCode::NOT_FOUND, "{missing}");
    assert_eq!(missing["error"]["message"], "Turn diff range exceeds current turn count: requested 1, current 0.");
    let (status, reversed) =
        rpc_call(&router, "orchestration.getTurnDiff", json!({ "threadId": "chat-5", "fromTurnCount": 2, "toTurnCount": 1 })).await;
    assert_eq!((status, reversed["error"]["code"].as_str()), (StatusCode::BAD_REQUEST, Some("invalid")));
    app.chat.shutdown().await;
}

// --- a chat that starts with a terminal session's knowledge ---

fn create_knowing(thread: &str, provider: &str, model: &str, worktree: &str, conversation: &str) -> ClientThreadCommand {
    serde_json::from_value(json!({
        "type": "thread.create",
        "commandId": format!("create-{thread}"),
        "threadId": thread,
        "projectId": "project-1",
        "title": "New chat",
        "modelSelection": { "provider": provider, "model": model },
        "runtimeMode": "approval-required",
        "branch": null,
        "worktreePath": worktree,
        "workingDirectory": worktree,
        "knowledgeSource": { "provider": "claudeAgent", "conversationId": conversation },
        "createdAt": T0,
    }))
    .unwrap()
}

#[test]
fn a_sessions_recap_keeps_what_was_said_and_stays_in_its_budget() {
    let home = tempfile::tempdir().unwrap();
    let (_, _, _) = read_fixture(home.path(), None);
    let read = crate::agents::transcript::read_with(home.path(), Agent::Claude, "/w/chat", None, Some(SESSION), false);
    let recap = knowledge::recap(Agent::Claude, "/w/chat", read["turns"].as_array().unwrap()).unwrap();
    assert!(recap.starts_with("This chat starts with what the Claude Code agent of a terminal session"), "{recap}");
    assert!(recap.contains("Worktree path: /w/chat"));
    assert!(recap.contains("User:\nList the files here, then tell me how many there are."), "{recap}");
    assert!(recap.contains("Assistant:\nThere are 2 entries: `README.md` and `src`."), "{recap}");
    assert!(!recap.contains("I should run ls"), "thinking is left out: {recap}");
    assert!(!recap.contains("ls -1"), "tool calls are left out: {recap}");

    let long: Vec<Value> = (0..500)
        .map(|i| json!({ "role": if i % 2 == 0 { "user" } else { "assistant" }, "blocks": [{ "type": "text", "text": "y".repeat(3_000) }] }))
        .collect();
    let bounded = knowledge::recap(Agent::Claude, "/w/chat", &long).unwrap();
    assert!(bounded.chars().count() <= cascade_chat::orchestration::handoff::BOOTSTRAP_TRANSCRIPT_CHAR_BUDGET);
    assert_eq!(knowledge::recap(Agent::Claude, "/w/chat", &[]), None);
}

/// A session whose worktree is `/w/chat`, as the app records one.
async fn with_session_at(app: &AppState, worktree: &str) {
    let session = crate::domain::Session {
        id: "session-1".into(),
        project_id: "project-1".into(),
        workspace: "/w".into(),
        worktree: worktree.into(),
        cli: "claude".into(),
        ..Default::default()
    };
    app.db.upsert_task(&session).await.unwrap();
}

#[tokio::test]
async fn a_chat_created_with_a_sessions_knowledge_has_it_found_and_read() {
    let home = tempfile::tempdir().unwrap();
    read_fixture(home.path(), None);
    let dir = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let app = app_with_engine(dir.path(), &spawner).await;
    with_session_at(&app, "/w/chat").await;
    let home_path = Some(home.path().to_path_buf());
    let none = std::collections::HashSet::new();

    // Whether the pane may offer it: the session's conversation, named and in its worktree.
    let ask = |conversation: Value| json!({ "provider": "claudeAgent", "worktree": "/w/chat", "conversationId": conversation });
    assert_eq!(session_knowledge_in(&app, ask(json!(SESSION)), home_path.clone()).await.unwrap(), json!({ "conversationId": SESSION }));
    assert_eq!(session_knowledge_in(&app, ask(Value::Null), home_path.clone()).await.unwrap(), Value::Null, "no newest stands in");
    let elsewhere = json!({ "provider": "claudeAgent", "worktree": "/w/other", "conversationId": SESSION });
    assert_eq!(session_knowledge_in(&app, elsewhere, home_path.clone()).await.unwrap(), Value::Null, "not a session's worktree");
    assert_eq!(knowledge::describe(home.path(), "claudeAgent", "/w/chat", Some("0b7f3f52-0000-4000-8000-000000000000"), &none), Value::Null);

    // Same provider: forked natively, so the divider names the conversation, not a recap.
    run_command_in(&app, create_knowing("chat-same", "claudeAgent", "haiku", "/w/chat", SESSION), home_path.clone()).await.unwrap();
    let engine = app.chat.engine().unwrap();
    let same = engine.thread(ThreadId::new("chat-same")).await.unwrap().unwrap();
    assert!(same.messages.is_empty());
    let divider = same.activities.iter().find(|a| a.kind == "provider.handoff").expect("the divider");
    assert_eq!(divider.payload["sourceModel"], "claude-opus-4-6", "the model the session ran");
    assert!(divider.payload["contextText"].as_str().unwrap().contains(SESSION));

    // Another provider: the transcript's recap.
    run_command_in(&app, create_knowing("chat-other", "codex", "gpt-6-astra", "/w/chat", SESSION), home_path.clone()).await.unwrap();
    let other = engine.thread(ThreadId::new("chat-other")).await.unwrap().unwrap();
    let divider = other.activities.iter().find(|a| a.kind == "provider.handoff").expect("the divider");
    let context = divider.payload["contextText"].as_str().unwrap();
    assert!(context.contains("List the files here"), "{context}");
    assert!(other.messages.is_empty(), "the session's messages are not imported");

    // Refused, and no chat made: no conversation named; a worktree that is no session's; a
    // conversation Claude filed for another folder only.
    let refused = run_command_in(&app, create_knowing("chat-none", "claudeAgent", "haiku", "/w/chat", ""), home_path.clone()).await.unwrap_err();
    assert_eq!((refused.code, refused.message.as_str()), (Some("invalid"), "The session's agent has no conversation to start from yet."));
    let refused = run_command_in(&app, create_knowing("chat-none", "claudeAgent", "haiku", "/w/other", SESSION), home_path.clone()).await.unwrap_err();
    assert_eq!(refused.code, Some("invalid"));
    let moved = "7c1d2e3f-0000-4000-8000-000000000001";
    let filed_elsewhere = home.path().join(".claude/projects/-w-elsewhere");
    std::fs::create_dir_all(&filed_elsewhere).unwrap();
    std::fs::write(filed_elsewhere.join(format!("{moved}.jsonl")), CLAUDE_TRANSCRIPT).unwrap();
    let refused = run_command_in(&app, create_knowing("chat-none", "claudeAgent", "haiku", "/w/chat", moved), home_path).await.unwrap_err();
    assert_eq!(refused.message, "The session's agent's conversation is not on disk in this worktree.");
    assert!(engine.thread(ThreadId::new("chat-none")).await.unwrap().is_none());
    engine.shutdown().await;
}

/// A conversation a chat holds (a pane chat runs in the same worktree) is never taken for the
/// session's agent's, though it is on disk there.
#[test]
fn a_conversation_a_chat_holds_is_not_the_sessions() {
    let home = tempfile::tempdir().unwrap();
    read_fixture(home.path(), None);
    let held: std::collections::HashSet<String> = [SESSION.to_owned()].into();
    assert_eq!(knowledge::describe(home.path(), "claudeAgent", "/w/chat", Some(SESSION), &held), Value::Null);
    let refused = knowledge::find(home.path(), "claudeAgent", "/w/chat", SESSION, &held).err().unwrap();
    assert_eq!(refused, "That conversation is a chat's, not the session's agent's.");
}

/// Codex: the session file named after the conversation, whose `session_meta` names that id and
/// the worktree; another worktree's, or a file whose meta names another id, is not it.
#[test]
fn a_codex_conversation_is_found_by_its_id_and_worktree() {
    let home = tempfile::tempdir().unwrap();
    let day = home.path().join(".codex/sessions/2026/10/05");
    std::fs::create_dir_all(&day).unwrap();
    let write = |id: &str, meta_id: &str, cwd: &str| {
        let meta = json!({ "timestamp": T0, "type": "session_meta", "payload": { "id": meta_id, "cwd": cwd } });
        std::fs::write(day.join(format!("rollout-2026-10-05T10-00-00-{id}.jsonl")), format!("{meta}\n")).unwrap();
    };
    let ours = "0199a1b2-0000-7000-8000-000000000001";
    let theirs = "0199a1b2-0000-7000-8000-000000000002";
    let mislabeled = "0199a1b2-0000-7000-8000-000000000003";
    write(ours, ours, "/w/chat");
    write(theirs, theirs, "/w/other");
    write(mislabeled, ours, "/w/chat");
    let found = crate::agents::conversation_in(home.path(), Agent::Codex, "/w/chat", ours).unwrap();
    assert!(found.to_string_lossy().ends_with(&format!("{ours}.jsonl")), "{found:?}");
    assert_eq!(crate::agents::conversation_in(home.path(), Agent::Codex, "/w/chat", theirs), None);
    assert_eq!(crate::agents::conversation_in(home.path(), Agent::Codex, "/w/chat", mislabeled), None);
    assert_eq!(crate::agents::conversation_in(home.path(), Agent::Codex, "/w/chat", "../x"), None);
    let none = std::collections::HashSet::new();
    assert_eq!(knowledge::describe(home.path(), "codex", "/w/chat", Some(ours), &none), json!({ "conversationId": ours }));
}

// ---- a chat with no folder, and generated titles ----

fn create_without_folder(thread: &str) -> Value {
    let mut command = create(thread, Path::new("/unused"));
    command["command"]["workingDirectory"] = Value::Null;
    command["command"]["title"] = json!("New thread");
    command
}

#[tokio::test]
async fn a_chat_created_with_no_folder_works_in_a_scratch_folder_of_its_own() {
    let dir = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let app = app_with_engine(dir.path(), &spawner).await;
    let router = build_app(app.clone());

    let (status, created) = rpc_call(&router, "orchestration.dispatchCommand", create_without_folder("loose-1")).await;
    assert_eq!(status, StatusCode::OK, "{created}");
    let folder = dir.path().join("chat").join("workspaces").join("loose-1");
    assert_eq!(created["result"]["workingDirectory"], folder.to_string_lossy().as_ref());
    assert!(folder.is_dir());
    // A repository of its own, so its checkpoints never reach a repository the data folder is in.
    assert!(folder.join(".git").is_dir());
    let (_, snapshot) = rpc_call(&router, "orchestration.getThreadDetailSnapshot", json!({ "threadId": "loose-1" })).await;
    assert_eq!(snapshot["result"]["thread"]["workingDirectory"], folder.to_string_lossy().as_ref());
    assert_eq!(snapshot["result"]["thread"]["projectId"], STANDALONE_PROJECT_ID);

    // A picked folder is kept as it is, and nothing is made for it.
    let work = tempfile::tempdir().unwrap();
    let (_, picked) = rpc_call(&router, "orchestration.dispatchCommand", create("picked", work.path())).await;
    assert_eq!(picked["result"]["workingDirectory"], work.path().to_string_lossy().as_ref());
    assert!(!dir.path().join("chat").join("workspaces").join("picked").exists());

    // An id that is no folder name is refused.
    let (status, _) = rpc_call(&router, "orchestration.dispatchCommand", create_without_folder("../escape")).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);

    // Deleting the chat takes its scratch folder along; a picked folder stays.
    for thread in ["loose-1", "picked"] {
        let delete = json!({ "command": { "type": "thread.delete", "commandId": format!("delete-{thread}"), "threadId": thread } });
        let (status, body) = rpc_call(&router, "orchestration.dispatchCommand", delete).await;
        assert_eq!(status, StatusCode::OK, "{body}");
    }
    assert!(!folder.exists());
    assert!(work.path().is_dir());
    app.chat.shutdown().await;
}

fn claude_envelope(title: &str) -> Vec<u8> {
    json!({ "type": "result", "subtype": "success", "is_error": false, "result": format!("{{\"title\":\"{title}\"}}"),
            "structured_output": { "title": title } })
    .to_string()
    .into_bytes()
}

#[tokio::test]
async fn the_first_message_is_titled_by_a_headless_claude_on_sonnet() {
    let dir = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let runner = Arc::new(cli::ScriptedRunner::new().on("claude", |_| Some(Ok(claude_envelope("Basic arithmetic question.")))));
    let scripted: Arc<dyn cli::CommandRunner> = runner.clone();
    let app = cli::scoped(scripted, async {
        let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
        let config = ChatEngineConfig {
            data_dir: dir.path().join("chat"),
            spawner: Arc::new(spawner.clone()),
            adapters: None,
            over_acp: Default::default(),
            publish: publisher(app.events.clone()),
            git: None,
            text_generation: Some(Arc::new(titles::CliTitles::new())),
            agent_gateway: None,
        };
        start_with(&app, config).await.unwrap();
        app
    })
    .await;
    let router = build_app(app.clone());
    rpc_call(&router, "orchestration.dispatchCommand", create_without_folder("titled")).await;
    let turn = json!({ "command": {
        "type": "thread.turn.start", "commandId": "turn-1", "threadId": "titled",
        "message": { "messageId": "message-1", "role": "user", "text": "hi, what's 2+2", "attachments": [] },
        "dispatchMode": "queue", "runtimeMode": "approval-required", "interactionMode": "default", "createdAt": T0,
    }});
    let (status, body) = rpc_call(&router, "orchestration.dispatchCommand", turn).await;
    assert_eq!(status, StatusCode::OK, "{body}");

    let title = timeout(WAIT, async {
        loop {
            let thread = app.chat.engine().unwrap().thread(ThreadId::new("titled")).await.unwrap().unwrap();
            if thread.title != "hi what's 2+2" && thread.title != "New thread" {
                return thread.title;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the title was generated");
    assert_eq!(title, "Basic arithmetic question");

    let asked = runner.asked.lock().unwrap().clone();
    let call = asked.iter().find(|call| call.program == "claude").expect("claude was asked");
    let args: Vec<String> = call.args.iter().map(|arg| arg.to_string_lossy().into_owned()).collect();
    assert_eq!(args, titles::claude_args());
    for flag in ["--safe-mode", "--strict-mcp-config", "--no-session-persistence"] {
        assert!(args.iter().any(|arg| arg == flag), "{flag}");
    }
    let at = |flag: &str| args[args.iter().position(|arg| arg == flag).unwrap() + 1].clone();
    assert_eq!((at("--model"), at("--tools"), at("--setting-sources"), at("--output-format")), ("sonnet".into(), String::new(), String::new(), "json".into()));
    let prompt = String::from_utf8(call.input.clone().unwrap()).unwrap();
    assert!(prompt.starts_with("You generate concise chat thread titles.") && prompt.ends_with("User message:\nhi, what's 2+2"));
    // Not in the chat's folder: an empty one of its own, gone once the title came.
    let cwd = call.cwd.clone().unwrap();
    assert!(!cwd.starts_with(dir.path()) && !cwd.exists());
    drop(timeout(WAIT, spawner.next()).await);
    app.chat.shutdown().await;
}

#[test]
fn a_claude_reply_is_read_for_its_title() {
    assert_eq!(titles::title_of_claude_output(&String::from_utf8(claude_envelope("Fix login")).unwrap()).as_deref(), Some("Fix login"));
    let raw = json!({ "type": "result", "is_error": false, "result": "{\"title\":\"From result\"}" }).to_string();
    assert_eq!(titles::title_of_claude_output(&raw).as_deref(), Some("From result"));
    let text = json!({ "type": "result", "is_error": false, "result": "Plain words title" }).to_string();
    assert_eq!(titles::title_of_claude_output(&text).as_deref(), Some("Plain words title"));
    let prose = json!({ "type": "result", "is_error": false, "result": "word ".repeat(20) }).to_string();
    assert_eq!(titles::title_of_claude_output(&prose), None);
    let failed = json!({ "type": "result", "is_error": true, "result": "Not logged in" }).to_string();
    assert_eq!(titles::title_of_claude_output(&failed), None);
    assert_eq!(titles::title_of_claude_output("not json"), None);
}

#[tokio::test]
async fn a_codex_chat_is_titled_by_codex_and_claude_only_when_codex_cannot() {
    use cascade_chat::text_generation::TextGeneration;
    let input = || cascade_chat::text_generation::ThreadTitleGenerationInput {
        cwd: None,
        message: "port the fixes".into(),
        attachments: Vec::new(),
        model_selection: serde_json::from_value(json!({ "provider": "codex", "model": "gpt-6" })).unwrap(),
    };
    let codex_answers = Arc::new(
        cli::ScriptedRunner::new()
            .on("codex", |_| Some(Ok(br#"{"title":"Port fixes"}"#.to_vec())))
            .on("claude", |_| Some(Ok(claude_envelope("From Claude")))),
    );
    let runner: Arc<dyn cli::CommandRunner> = codex_answers.clone();
    let generator = cli::scoped(runner, async { titles::CliTitles::new() }).await;
    assert_eq!(generator.generate_thread_title(input()).await.unwrap(), "Port fixes");
    let asked = codex_answers.asked.lock().unwrap().clone();
    assert!(asked.iter().all(|call| call.program == "codex"), "Claude, perhaps signed out, is not asked");
    let args: Vec<String> = asked[0].args.iter().map(|arg| arg.to_string_lossy().into_owned()).collect();
    assert!(args.windows(2).any(|pair| pair == ["--model", titles::CODEX_TITLE_MODEL]), "{args:?}");

    // Codex unable to answer on any model: Claude is the last resort.
    let codex_down: Arc<dyn cli::CommandRunner> = Arc::new(
        cli::ScriptedRunner::new()
            .on("codex", |_| Some(Err(cli::Failed::timed_out("codex", titles::TITLE_TIMEOUT))))
            .on("claude", |_| Some(Ok(claude_envelope("From Claude")))),
    );
    let generator = cli::scoped(codex_down, async { titles::CliTitles::new() }).await;
    assert_eq!(generator.generate_thread_title(input()).await.unwrap(), "From Claude");
}

#[tokio::test]
async fn a_failed_claude_leaves_no_title() {
    let runner: Arc<dyn cli::CommandRunner> =
        Arc::new(cli::ScriptedRunner::new().on("claude", |_| Some(Err(cli::Failed::timed_out("claude", titles::TITLE_TIMEOUT)))));
    let generator = cli::scoped(runner, async { titles::CliTitles::new() }).await;
    let input = cascade_chat::text_generation::ThreadTitleGenerationInput {
        cwd: None,
        message: "hello".into(),
        attachments: Vec::new(),
        model_selection: serde_json::from_value(json!({ "provider": "claudeAgent", "model": "opus" })).unwrap(),
    };
    use cascade_chat::text_generation::TextGeneration;
    let result = generator.generate_thread_title(input).await;
    assert!(result.unwrap_err().contains("timed out"));
}

#[tokio::test]
async fn a_refused_create_leaves_no_scratch_folder_and_only_a_chats_own_folder_is_removed() {
    let dir = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let app = app_with_engine(dir.path(), &spawner).await;
    let router = build_app(app.clone());
    let root = dir.path().join("chat").join("workspaces");

    // A thread that exists already: the engine refuses the create, and the folder made for it goes.
    let work = tempfile::tempdir().unwrap();
    let (status, _) = rpc_call(&router, "orchestration.dispatchCommand", create("dup", work.path())).await;
    assert_eq!(status, StatusCode::OK);
    let (status, _) = rpc_call(&router, "orchestration.dispatchCommand", create_without_folder("dup")).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert!(!root.join("dup").exists());

    // A chat whose folder only sits under the root, by `..`, is deleted without touching the data.
    let escape = root.join("..");
    std::fs::create_dir_all(&root).unwrap();
    let (status, body) = rpc_call(&router, "orchestration.dispatchCommand", create("sneaky", &escape)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let delete = json!({ "command": { "type": "thread.delete", "commandId": "delete-sneaky", "threadId": "sneaky" } });
    let (status, _) = rpc_call(&router, "orchestration.dispatchCommand", delete).await;
    assert_eq!(status, StatusCode::OK);
    assert!(dir.path().join("chat").join("chat.db").exists(), "the engine's data stays");
    assert!(root.is_dir());
    app.chat.shutdown().await;
}

#[tokio::test]
async fn a_scratch_folder_shared_with_a_fork_goes_with_the_last_of_them() {
    let dir = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let app = app_with_engine(dir.path(), &spawner).await;
    let router = build_app(app.clone());
    let (_, created) = rpc_call(&router, "orchestration.dispatchCommand", create_without_folder("source")).await;
    let folder = std::path::PathBuf::from(created["result"]["workingDirectory"].as_str().unwrap());
    // A chat in the same folder, as a fork is.
    let (status, _) = rpc_call(&router, "orchestration.dispatchCommand", create("sharer", &folder)).await;
    assert_eq!(status, StatusCode::OK);
    let delete = |id: &str| json!({ "command": { "type": "thread.delete", "commandId": format!("delete-{id}"), "threadId": id } });
    rpc_call(&router, "orchestration.dispatchCommand", delete("source")).await;
    assert!(folder.is_dir(), "kept while another chat works there");
    rpc_call(&router, "orchestration.dispatchCommand", delete("sharer")).await;
    assert!(!folder.exists(), "removed with the last chat in it");
    app.chat.shutdown().await;
}

#[tokio::test]
async fn a_deleted_projects_chats_go_with_it() {
    let dir = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let app = app_with_engine(dir.path(), &spawner).await;
    let router = build_app(app.clone());
    let work = tempfile::tempdir().unwrap();
    let in_project = |thread: &str, project: &str| {
        let mut command = create(thread, work.path());
        command["command"]["projectId"] = json!(project);
        command
    };
    for (thread, project) in [("kept", "other"), ("first", "gone"), ("second", "gone")] {
        let (status, body) = rpc_call(&router, "orchestration.dispatchCommand", in_project(thread, project)).await;
        assert_eq!(status, StatusCode::OK, "{body}");
    }
    // A pane chat of the project's whose session outlives the project stays with the session.
    let worktree = tempfile::tempdir().unwrap();
    let session = crate::domain::Session {
        id: "survivor".into(), project_id: "gone".into(), workspace: "/w".into(),
        worktree: worktree.path().to_string_lossy().into_owned(), cli: "claude".into(), ..Default::default()
    };
    assert!(app.db.upsert_task(&session).await.unwrap());
    let mut pane = in_project("pane", "gone");
    pane["command"]["workingDirectory"] = json!(worktree.path().to_string_lossy());
    pane["command"]["worktreePath"] = json!(worktree.path().to_string_lossy());
    let (status, body) = rpc_call(&router, "orchestration.dispatchCommand", pane).await;
    assert_eq!(status, StatusCode::OK, "{body}");

    let request = Request::delete("/api/projects/gone").body(Body::empty()).unwrap();
    assert_eq!(router.clone().oneshot(request).await.unwrap().status(), StatusCode::OK);

    let mut left: Vec<String> = app.chat.engine().unwrap().shells(None).await.unwrap().into_iter().map(|shell| shell.id.to_string()).collect();
    left.sort();
    assert_eq!(left, ["kept", "pane"]);
    assert!(work.path().is_dir(), "a project's own folder is never removed");
    app.chat.shutdown().await;
}

#[tokio::test]
async fn a_panes_chats_go_with_the_last_session_on_its_worktree() {
    let dir = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let app = app_with_engine(dir.path(), &spawner).await;
    let router = build_app(app.clone());
    let worktree = tempfile::tempdir().unwrap();
    let path = worktree.path().to_string_lossy().into_owned();
    // The same folder written two ways: one session's has a trailing slash.
    for (id, worktree) in [("first", path.clone()), ("second", format!("{path}/"))] {
        let session = crate::domain::Session {
            id: id.into(), project_id: "project-1".into(), workspace: "/w".into(), worktree,
            cli: "claude".into(), ..Default::default()
        };
        assert!(app.db.upsert_task(&session).await.unwrap());
    }
    // The chat names the folder by its real path (`/private/var/…`), the sessions as made (`/var/…`).
    let mut pane = create("pane", worktree.path());
    pane["command"]["worktreePath"] = json!(std::fs::canonicalize(worktree.path()).unwrap().to_string_lossy());
    let (status, body) = rpc_call(&router, "orchestration.dispatchCommand", pane).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let (status, body) = rpc_call(&router, "orchestration.dispatchCommand", create("loose", worktree.path())).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let ids = || async { app.chat.engine().unwrap().shells(None).await.unwrap().into_iter().map(|shell| shell.id.to_string()).collect::<Vec<_>>() };
    let delete = |id: &str| Request::delete(format!("/api/tasks?id={id}")).body(Body::empty()).unwrap();

    assert_eq!(router.clone().oneshot(delete("first")).await.unwrap().status(), StatusCode::OK);
    let mut left = ids().await;
    left.sort();
    assert_eq!(left, ["loose", "pane"], "kept while another session works there");

    // Remove Task deletes the worktree before the task.
    std::fs::remove_dir_all(worktree.path()).unwrap();
    assert_eq!(router.clone().oneshot(delete("second")).await.unwrap().status(), StatusCode::OK);
    assert_eq!(ids().await, ["loose"], "a chat merely working in the folder is no pane's");
    app.chat.shutdown().await;
}

/// Nothing stored is off where the app brings no program for it, as here: a backend that runs by itself
/// leaves Codex's chats as they were.
#[test]
fn chats_go_over_acp_unasked_only_with_the_apps_own_program() {
    assert!(!over_acp_unasked(AcpAgent::Codex) && !over_acp_unasked(AcpAgent::Claude));
}

/// Settings' "Use ACP for … chats": off with no program of the app's own, heard by the next chat to start,
/// and read back when the backend starts.
#[tokio::test]
async fn chats_go_over_acp_only_once_it_is_turned_on() {
    for (setting, model, direct, over_acp) in [
        ("chat_acp_codex", json!({ "provider": "codex", "model": "gpt-6-astra" }), "codex", "codex-acp"),
        ("chat_acp_claude", json!({ "provider": "claudeAgent", "model": "claude-opus-5-6" }), "claude", "claude-agent-acp"),
    ] {
        goes_over_acp(setting, model, direct, over_acp).await;
    }
}

async fn goes_over_acp(setting: &str, model: Value, direct: &str, over_acp: &str) {
    let dir = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let model = &model;
    let started = |router: Router, spawner: ScriptedSpawner, thread: &'static str| async move {
        let mut create = create_without_folder(thread);
        create["command"]["modelSelection"] = model.clone();
        create["command"]["runtimeMode"] = json!("full-access");
        let (status, said) = rpc_call(&router, "orchestration.dispatchCommand", create).await;
        assert_eq!(status, StatusCode::OK, "{said}");
        let turn = json!({ "command": {
            "type": "thread.turn.start", "commandId": format!("turn-{thread}"), "threadId": thread,
            "message": { "messageId": format!("msg-{thread}"), "role": "user", "text": "Hello", "attachments": [] },
            "runtimeMode": "full-access", "interactionMode": "default", "createdAt": T0,
        } });
        let (status, said) = rpc_call(&router, "orchestration.dispatchCommand", turn).await;
        assert_eq!(status, StatusCode::OK, "{said}");
        timeout(WAIT, spawner.next()).await.unwrap().spec.program
    };
    let app = app_with_engine(dir.path(), &spawner).await;
    let router = build_app(app.clone());
    assert_eq!(started(router.clone(), spawner.clone(), "chat-off").await, direct);
    assert_eq!(post(&router, "/api/config", json!({ setting: "true" })).await.0, StatusCode::OK);
    assert_eq!(started(router.clone(), spawner.clone(), "chat-on").await, over_acp);
    // A save of something else leaves it as it is.
    post(&router, "/api/config", json!({ "poll_interval": "90" })).await;
    assert_eq!(started(router.clone(), spawner.clone(), "chat-still-on").await, over_acp);
    app.chat.shutdown().await;
    drop((app, router));

    let app = app_with_engine(dir.path(), &spawner).await;
    let router = build_app(app.clone());
    assert_eq!(started(router.clone(), spawner.clone(), "chat-after").await, over_acp);
    post(&router, "/api/config", json!({ setting: "false" })).await;
    assert_eq!(started(router, spawner, "chat-off-again").await, direct);
    app.chat.shutdown().await;
}

#[test]
fn a_phone_answers_only_what_a_chat_still_asks() {
    let thread = |status: &str, more: Value| {
        let mut payload = json!({ "requestId": "r1", "lifecycleGeneration": "g2", "requestKind": "command", "detail": "npm test" });
        payload.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        json!({ "id": "t1", "activities": [
            { "kind": "approval.requested", "payload": { "requestId": "r1", "lifecycleGeneration": "g1", "detail": "rm -rf build" } },
            { "kind": "approval.requested", "payload": payload },
            { "kind": "user-input.requested", "payload": { "requestId": "q1", "questions": [] } }],
            "pendingInteractions": [{ "requestId": "r1", "lifecycleGeneration": "g2", "status": status },
                                    { "requestId": "q1", "lifecycleGeneration": null, "status": "pending" }] })
    };
    let ask = |thread: &Value, asked: Value| reply_to_request(thread, &asked).map(|command| json!(command)).map_err(|error| error.status.as_u16());
    let allow = |generation: &str, decision: &str| json!({ "thread": "t1", "id": "r1", "generation": generation, "decision": decision });
    let waits = thread("pending", json!({}));
    let command = ask(&waits, allow("g2", "accept")).unwrap();
    assert_eq!((command["type"].as_str(), command["threadId"].as_str(), command["requestId"].as_str(), command["lifecycleGeneration"].as_str(), command["decision"].as_str()),
               (Some("thread.approval.respond"), Some("t1"), Some("r1"), Some("g2"), Some("accept")));
    assert!(ask(&thread("retryable", json!({})), allow("g2", "acceptForSession")).is_ok());
    assert_eq!(ask(&waits, allow("g1", "accept")), Err(410), "the asking before it");
    assert_eq!(ask(&thread("responding", json!({})), allow("g2", "accept")), Err(410), "answered already");
    assert_eq!(ask(&waits, json!({ "thread": "t1", "id": "other", "decision": "accept" })), Err(410));
    assert_eq!(ask(&waits, allow("g2", "anything")), Err(403));
    let long = thread("pending", json!({ "truncated": true }));
    assert_eq!(ask(&long, allow("g2", "accept")), Err(403), "never allowed unseen");
    assert!(ask(&long, allow("g2", "decline")).is_ok());
    assert_eq!(ask(&thread("pending", json!({ "sessionApprovalAvailable": false })), allow("g2", "acceptForSession")), Err(403));
    let mut unkept = waits.clone();
    unkept["pendingInteractions"] = Value::Null;
    assert!(ask(&unkept, allow("g2", "accept")).is_ok(), "read from what was asked, where no list is kept");
    let failed = |more: Value| { let mut thread = unkept.clone(); thread["activities"].as_array_mut().unwrap().push(more); thread };
    let respond = |status: &str| json!({ "kind": "provider.approval.respond.failed", "payload": { "requestId": "r1", "settlementStatus": status } });
    assert!(ask(&failed(respond("retryable")), allow("g2", "accept")).is_ok());
    assert_eq!(ask(&failed(respond("uncertain")), allow("g2", "accept")), Err(410));
    assert_eq!(ask(&failed(json!({ "kind": "approval.resolved", "payload": { "requestId": "r1", "lifecycleGeneration": "g2" } })), allow("g2", "decline")), Err(410));
    let said = ask(&waits, json!({ "thread": "t1", "id": "q1", "answers": { "a": "Yes" } })).unwrap();
    assert_eq!((said["type"].as_str(), &said["answers"]), (Some("thread.user-input.respond"), &json!({ "a": "Yes" })));
    assert_eq!(ask(&waits, json!({ "thread": "t1", "id": "q1", "decision": "accept" })), Err(400), "a question is not allowed");
}

/// Claude's own approval, asked in a real turn of the engine's: a phone's answer reaches the CLI, once.
#[tokio::test]
async fn a_phones_answer_reaches_the_chats_agent() {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    let (dir, work) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let spawner = ScriptedSpawner::new();
    let app = app_with_engine(dir.path(), &spawner).await;
    let mut events = app.events.subscribe();
    let router = build_app(app.clone());
    rpc_call(&router, "orchestration.dispatchCommand", create("asked", work.path())).await;
    let turn = json!({ "command": {
        "type": "thread.turn.start", "commandId": "turn", "threadId": "asked",
        "message": { "messageId": "m", "role": "user", "text": "Run it", "attachments": [] },
        "assistantDeliveryMode": "streaming", "dispatchMode": "queue", "runtimeMode": "approval-required",
        "interactionMode": "default", "createdAt": T0,
    }});
    let (status, sent) = rpc_call(&router, "orchestration.dispatchCommand", turn).await;
    assert_eq!(status, StatusCode::OK, "{sent}");

    let mut child = timeout(WAIT, spawner.next()).await.unwrap();
    let (heard, mut replies) = tokio::sync::mpsc::unbounded_channel();
    let stdin = child.stdin;
    tokio::spawn(async move {
        let mut lines = BufReader::new(stdin).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let _ = heard.send(serde_json::from_str::<Value>(&line).unwrap());
        }
    });
    // Its requests are agreed to until it has the message; then the recorded turn, up to what it asks.
    loop {
        let line = timeout(WAIT, replies.recv()).await.unwrap().unwrap();
        if line["type"] == "user" {
            break;
        }
        if line["type"] == "control_request" {
            let agreed = json!({ "type": "control_response", "response": { "subtype": "success", "request_id": line["request_id"], "response": {} } });
            child.stdout.write_all(format!("{agreed}\n").as_bytes()).await.unwrap();
        }
    }
    let recorded = include_str!("../../../cascade-chat/tests/fixtures/claude-turn-with-approval.jsonl");
    let asks = recorded.lines().position(|line| line.contains("\"can_use_tool\"")).unwrap();
    for line in recorded.lines().take(asks + 1) {
        child.stdout.write_all(format!("{line}\n").as_bytes()).await.unwrap();
    }
    next_event(&mut events, |event| event["type"] == "chat-thread" && event.to_string().contains("approval.requested")).await;

    let (_, read) = rpc_call(&router, "orchestration.getThreadDetailSnapshot", json!({ "threadId": "asked" })).await;
    let activities = read["result"]["thread"]["activities"].as_array().unwrap().clone();
    let payload = activities.iter().find(|activity| activity["kind"] == "approval.requested").unwrap()["payload"].clone();
    let answer = json!({ "thread": "asked", "id": payload["requestId"], "generation": payload["lifecycleGeneration"], "decision": "accept" });
    let mut other = answer.clone();
    other["id"] = json!("other");
    assert_eq!(answer_from_afar(&app, other).await.unwrap_err().status, StatusCode::GONE);
    answer_from_afar(&app, answer.clone()).await.map_err(|error| error.message).unwrap();
    let allowed = timeout(WAIT, async {
        loop {
            let line = replies.recv().await.unwrap();
            if line["type"] == "control_response" {
                return line;
            }
        }
    }).await.unwrap();
    assert_eq!(allowed["response"]["response"]["behavior"], "allow", "{allowed}");
    timeout(WAIT, async {
        while answer_from_afar(&app, answer.clone()).await.err().map(|error| error.status) != Some(StatusCode::GONE) {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }).await.expect("answered, it waits no longer");
    app.chat.shutdown().await;
}
