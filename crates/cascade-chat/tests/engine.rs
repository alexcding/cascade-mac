//! The chat engine end to end: commands in, recorded CLI sessions replayed through scripted
//! processes, threads and published events out.

use std::{
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::Duration,
};

use cascade_chat::{
    contracts::{
        base::{ThreadId, TurnId},
        orchestration::{
            ClientThreadCommand, OrchestrationCheckpointStatus, OrchestrationLatestTurnState, OrchestrationMessageRole,
            OrchestrationMessageSource, OrchestrationSessionStatus, OrchestrationThread, RuntimeMode,
        },
    },
    provider::{
        claude::ClaudeAdapter,
        codex::CodexAdapter,
        process::{ScriptedChild, ScriptedSpawner},
    },
    ChatEngine, ChatEngineConfig, ChatEngineEvent, ChatError,
};
use serde_json::{json, Value};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream, Lines},
    time::timeout,
};

const CLAUDE_FIXTURE: &str = include_str!("fixtures/claude-turn-with-approval.jsonl");
const CODEX_FIXTURE: &str = include_str!("fixtures/codex-turn-with-approval.jsonl");
const CLAUDE_SESSION: &str = "f17ee499-d743-47c0-965c-a383d97a0b55";
const WAIT: Duration = Duration::from_secs(10);
const T0: &str = "2026-10-05T10:00:00.000Z";

type Published = Arc<Mutex<Vec<ChatEngineEvent>>>;

async fn start(data_dir: &Path, spawner: &ScriptedSpawner) -> (ChatEngine, Published) {
    let published: Published = Arc::default();
    let sink = published.clone();
    let attachments = data_dir.join("attachments");
    let engine = ChatEngine::start(ChatEngineConfig {
        data_dir: data_dir.to_path_buf(),
        spawner: Arc::new(spawner.clone()),
        adapters: Some(vec![
            Arc::new(ClaudeAdapter::new(attachments.clone()).with_config_dir(claude_home(data_dir))),
            Arc::new(CodexAdapter::with_attachments_dir(attachments)),
        ]),
        publish: Arc::new(move |event| sink.lock().unwrap().push(event)),
        git: None,
        text_generation: None,
        agent_gateway: None,
    })
    .await
    .unwrap();
    (engine, published)
}

/// Claude has written the transcript of every conversation the chats have. A Claude cursor names
/// its chat beside its session, and only the session is Claude's.
async fn keep_transcripts(engine: &ChatEngine, data_dir: &Path) -> Vec<String> {
    let held = engine.chat_conversations().await.unwrap();
    let sessions: Vec<String> = held.into_iter().filter(|id| !id.starts_with("thread-")).collect();
    sessions.iter().for_each(|session| keep_transcript(data_dir, session));
    sessions
}

/// Claude's own folder in these tests, never the person's.
fn claude_home(data_dir: &Path) -> PathBuf {
    data_dir.join("claude-home")
}

/// Claude has written `session`'s transcript, as the CLI does: only then can it be resumed.
fn keep_transcript(data_dir: &Path, session: &str) {
    let project = claude_home(data_dir).join("projects/-a-project");
    std::fs::create_dir_all(&project).unwrap();
    std::fs::write(project.join(format!("{session}.jsonl")), "{}\n").unwrap();
}

fn command(value: Value) -> ClientThreadCommand {
    serde_json::from_value(value).unwrap()
}

fn create_thread(thread: &str, provider: &str, model: &str, cwd: &Path) -> ClientThreadCommand {
    command(json!({
        "type": "thread.create",
        "commandId": format!("create-{thread}"),
        "threadId": thread,
        "projectId": "project-1",
        "title": "New thread",
        "modelSelection": { "provider": provider, "model": model },
        "runtimeMode": "approval-required",
        "branch": null,
        "worktreePath": cwd.to_string_lossy(),
        "createdAt": T0,
    }))
}

fn turn_start(thread: &str, message: &str, text: &str, dispatch_mode: &str) -> ClientThreadCommand {
    command(json!({
        "type": "thread.turn.start",
        "commandId": format!("turn-{message}"),
        "threadId": thread,
        "message": { "messageId": message, "role": "user", "text": text, "attachments": [] },
        "assistantDeliveryMode": "streaming",
        "dispatchMode": dispatch_mode,
        "runtimeMode": "approval-required",
        "interactionMode": "default",
        "createdAt": T0,
    }))
}

fn approve(thread: &str, request_id: &str) -> ClientThreadCommand {
    command(json!({
        "type": "thread.approval.respond",
        "commandId": format!("approve-{request_id}"),
        "threadId": thread,
        "requestId": request_id,
        "decision": "accept",
        "createdAt": T0,
    }))
}

/// Polls the thread until `done` holds.
async fn wait_for(engine: &ChatEngine, thread: &str, what: &str, done: impl Fn(&OrchestrationThread) -> bool) -> OrchestrationThread {
    let deadline = tokio::time::Instant::now() + WAIT;
    loop {
        if let Some(found) = engine.thread(ThreadId::new(thread)).await.unwrap() {
            if done(&found) {
                return found;
            }
            if tokio::time::Instant::now() > deadline {
                panic!("timed out waiting for {what}: {}", serde_json::to_string_pretty(&found).unwrap());
            }
        } else if tokio::time::Instant::now() > deadline {
            panic!("timed out waiting for {what}: no thread");
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// `thread` as a new engine reads it back: the same, but for its session, which no CLI outlived
/// and the start stopped.
fn stopped_on_restart(thread: &OrchestrationThread, read_back: &OrchestrationThread) -> OrchestrationThread {
    let mut expected = thread.clone();
    let session = expected.session.as_mut().expect("a session");
    session.status = OrchestrationSessionStatus::Stopped;
    session.active_turn_id = None;
    session.updated_at = read_back.session.as_ref().unwrap().updated_at.clone();
    expected.updated_at = read_back.updated_at.clone();
    expected
}

fn running(thread: &OrchestrationThread) -> bool {
    thread
        .session
        .as_ref()
        .is_some_and(|s| s.status == OrchestrationSessionStatus::Running && s.active_turn_id.is_some())
}

fn pending_approval(thread: &OrchestrationThread) -> Option<String> {
    thread
        .activities
        .iter()
        .find(|a| a.kind == "approval.requested")
        .and_then(|a| a.payload["requestId"].as_str())
        .map(str::to_owned)
}

fn turn_completed(thread: &OrchestrationThread) -> bool {
    thread.latest_turn.as_ref().is_some_and(|t| t.state == OrchestrationLatestTurnState::Completed)
        && thread.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Ready)
}

/// Every event published for `thread`, in order.
fn published_sequences(published: &Published, thread: &str) -> Vec<u64> {
    published
        .lock()
        .unwrap()
        .iter()
        .filter_map(|event| match event {
            ChatEngineEvent::Thread { thread_id, events } if thread_id.as_str() == thread => {
                Some(events.iter().map(|e| e.sequence).collect::<Vec<_>>())
            }
            _ => None,
        })
        .flatten()
        .collect()
}

/// A deleted chat's checkpoints go with it, and no other chat's.
#[tokio::test]
async fn deleting_a_thread_removes_its_checkpoint_refs() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-delete-refs";
    let (_cli, _exit) = thread_after_one_turn(&engine, &spawner, workspace.path(), thread).await;
    let refs = || {
        let out = std::process::Command::new("git").args(["for-each-ref", "--format=%(refname)"]).current_dir(workspace.path()).output().unwrap();
        String::from_utf8(out.stdout).unwrap().lines().map(str::to_owned).collect::<Vec<_>>()
    };
    let other = "refs/cascade/checkpoints/b3RoZXI/turn/0";
    let head = std::process::Command::new("git").args(["rev-parse", refs()[0].as_str()]).current_dir(workspace.path()).output().unwrap();
    let head = String::from_utf8(head.stdout).unwrap();
    assert!(std::process::Command::new("git").args(["update-ref", other, head.trim()]).current_dir(workspace.path()).status().unwrap().success());
    assert!(refs().len() > 1, "{:?}", refs());

    engine.dispatch(command(json!({ "type": "thread.delete", "commandId": "delete-it", "threadId": thread }))).await.unwrap();
    let deadline = std::time::Instant::now() + WAIT;
    while refs() != [other.to_owned()] {
        assert!(std::time::Instant::now() < deadline, "left: {:?}", refs());
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    engine.shutdown().await;
}

fn git_init(dir: &Path) {
    let status = std::process::Command::new("git").args(["init", "-q"]).current_dir(dir).status().unwrap();
    assert!(status.success());
}

// --- the Claude CLI's side ---

struct ClaudeCli {
    stdin: Lines<BufReader<DuplexStream>>,
    stdout: DuplexStream,
}

impl ClaudeCli {
    async fn spawned(spawner: &ScriptedSpawner) -> (Self, tokio::sync::oneshot::Sender<Option<i32>>) {
        let child: ScriptedChild = timeout(WAIT, spawner.next()).await.expect("the engine started no CLI");
        assert_eq!(child.spec.program, "claude");
        (Self { stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout }, child.exit)
    }

    /// Reads what the engine wrote until a line matches.
    async fn read_until(&mut self, what: &str, matches: impl Fn(&Value) -> bool) -> Value {
        loop {
            let line = timeout(WAIT, self.stdin.next_line())
                .await
                .unwrap_or_else(|_| panic!("timed out reading {what}"))
                .unwrap()
                .unwrap_or_else(|| panic!("stdin closed before {what}"));
            let value: Value = serde_json::from_str(&line).unwrap();
            if matches(&value) {
                return value;
            }
        }
    }

    async fn read_user_message(&mut self) -> Value {
        self.read_until("a user message", |v| v["type"] == "user").await
    }

    async fn write_line(&mut self, line: &str) {
        self.stdout.write_all(line.as_bytes()).await.unwrap();
        self.stdout.write_all(b"\n").await.unwrap();
    }

    async fn write_lines(&mut self, lines: &[&str]) {
        for line in lines {
            self.write_line(line).await;
        }
    }

    /// Reads stdin to its end: the engine stopped the session.
    /// Nothing more is written to the CLI as a user message for a moment.
    async fn expect_quiet(&mut self) {
        let until = tokio::time::Instant::now() + Duration::from_millis(400);
        while let Ok(line) = tokio::time::timeout_at(until, self.stdin.next_line()).await {
            let Some(line) = line.unwrap() else { return };
            let value: Value = serde_json::from_str(&line).unwrap_or(Value::Null);
            assert_ne!(value["type"], "user", "no message was to go: {line}");
        }
    }

    async fn expect_closed(&mut self) {
        loop {
            match timeout(WAIT, self.stdin.next_line()).await.expect("stdin stayed open").unwrap() {
                None => return,
                Some(_) => continue,
            }
        }
    }
}

fn claude_lines() -> (Vec<&'static str>, usize) {
    let lines: Vec<&str> = CLAUDE_FIXTURE.lines().filter(|l| !l.trim().is_empty()).collect();
    let approval = lines.iter().position(|l| l.contains("\"can_use_tool\"")).unwrap();
    (lines, approval)
}

fn claude_result(uuid: &str, subtype: &str) -> String {
    json!({
        "type": "result",
        "subtype": subtype,
        "is_error": subtype != "success",
        "duration_ms": 5,
        "num_turns": 1,
        "result": "ok",
        "session_id": CLAUDE_SESSION,
        "uuid": uuid,
    })
    .to_string()
}

/// Runs the recorded Claude turn through the engine up to its end.
async fn play_claude_turn(engine: &ChatEngine, cli: &mut ClaudeCli, thread: &str) -> OrchestrationThread {
    write_claude_turn(engine, cli, thread).await;
    wait_for(engine, thread, "the turn's end", turn_completed).await
}

/// Writes the recorded Claude turn, answering its approval through the engine.
async fn write_claude_turn(engine: &ChatEngine, cli: &mut ClaudeCli, thread: &str) {
    write_claude_turn_as(engine, cli, thread, CLAUDE_SESSION).await;
}

/// [`write_claude_turn`] as a CLI whose session is `session`.
async fn write_claude_turn_as(engine: &ChatEngine, cli: &mut ClaudeCli, thread: &str, session: &str) {
    let (lines, approval) = claude_lines();
    let lines: Vec<String> = lines.iter().map(|line| line.replace(CLAUDE_SESSION, session)).collect();
    let lines: Vec<&str> = lines.iter().map(String::as_str).collect();
    cli.write_lines(&lines[..=approval]).await;
    let request_id = pending_approval(&wait_for(engine, thread, "the approval", |t| pending_approval(t).is_some()).await).unwrap();
    engine.dispatch(approve(thread, &request_id)).await.unwrap();
    let response = cli.read_until("the approval response", |v| v["type"] == "control_response").await;
    assert_eq!(response["response"]["response"]["behavior"], "allow");
    cli.write_lines(&lines[approval + 1..]).await;
}

#[tokio::test]
async fn a_claude_turn_with_an_approval_runs_end_to_end() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    git_init(workspace.path());
    std::fs::write(workspace.path().join("README.md"), "hello\n").unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, published) = start(data.path(), &spawner).await;
    let thread = "thread-claude";

    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    let started = engine
        .dispatch(turn_start(thread, "msg-1", "Run the shell command `echo hi > probe.txt` with Bash, then reply with one word.", "queue"))
        .await
        .unwrap();
    assert!(started.sequence >= 3);
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    let user = cli.read_user_message().await;
    assert!(user["message"]["content"][0]["text"].as_str().unwrap().starts_with("Run the shell command"));
    wait_for(&engine, thread, "the turn to run", running).await;

    // The tool's write happens while the turn runs, so the turn's diff shows it.
    std::fs::write(workspace.path().join("probe.txt"), "hi\n").unwrap();
    let done = play_claude_turn(&engine, &mut cli, thread).await;

    assert_eq!(done.title, "Run the shell command echo hi", "the first message names the thread");
    let assistant: Vec<_> = done.messages.iter().filter(|m| m.role == OrchestrationMessageRole::Assistant).collect();
    assert_eq!(assistant.len(), 1);
    assert_eq!(assistant[0].text, "Done.");
    assert!(!assistant[0].streaming);
    let latest = done.latest_turn.clone().unwrap();
    assert_eq!(assistant[0].turn_id.as_ref(), Some(&latest.turn_id));
    let kinds: Vec<&str> = done.activities.iter().map(|a| a.kind.as_str()).collect();
    for kind in ["approval.requested", "approval.resolved", "tool.completed"] {
        assert!(kinds.contains(&kind), "{kind} missing from {kinds:?}");
    }
    let session = done.session.clone().unwrap();
    assert_eq!(session.status, OrchestrationSessionStatus::Ready);
    assert_eq!(session.active_turn_id, None);
    assert_eq!(session.provider_name.as_deref(), Some("claudeAgent"));

    // The turn's checkpoint and its diff.
    let done = wait_for(&engine, thread, "the turn's checkpoint", |t| {
        t.activities.iter().any(|a| a.kind == "checkpoint.captured")
    })
    .await;
    let checkpoint = &done.checkpoints[0];
    assert_eq!(checkpoint.turn_id, latest.turn_id);
    assert_eq!(checkpoint.checkpoint_turn_count, 1);
    assert_eq!(checkpoint.status, OrchestrationCheckpointStatus::Ready);
    let files: Vec<(&str, &str)> = checkpoint.files.iter().map(|f| (f.path.as_str(), f.kind.as_str())).collect();
    assert_eq!(files, [("probe.txt", "added")]);
    assert_eq!(done.latest_turn.as_ref().unwrap().state, OrchestrationLatestTurnState::Completed);

    // Every event was published, numbered without gaps.
    let sequences = published_sequences(&published, thread);
    assert!(sequences.len() > 10);
    assert_eq!(sequences, (1..=sequences.len() as u64).collect::<Vec<_>>());
    let shells = published.lock().unwrap().iter().filter(|e| matches!(e, ChatEngineEvent::Shell { .. })).count();
    assert!(shells > 0);
    let listed = engine.shells(None).await.unwrap();
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0].title, done.title);

    // A new engine on the same folder reads the same thread back, and numbering carries on.
    engine.shutdown().await;
    let (reopened, republished) = start(data.path(), &ScriptedSpawner::new()).await;
    let read_back = reopened.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    assert_eq!(read_back, stopped_on_restart(&done, &read_back));
    let next = reopened
        .dispatch(command(json!({
            "type": "thread.meta.update", "commandId": "rename", "threadId": thread, "title": "Renamed",
        })))
        .await
        .unwrap();
    // The start's stop of the session is the one event between.
    let settled = *sequences.last().unwrap() + 1;
    assert_eq!(next.sequence, settled + 1);
    assert_eq!(published_sequences(&republished, thread), [settled, next.sequence]);
    reopened.shutdown().await;
}

#[tokio::test]
async fn changing_access_on_an_idle_chat_leaves_its_session_settled() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    git_init(workspace.path());
    let spawner = ScriptedSpawner::new();
    let (engine, _published) = start(data.path(), &spawner).await;
    let thread = "thread-access";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Go", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    play_claude_turn(&engine, &mut cli, thread).await;

    engine
        .dispatch(command(json!({
            "type": "thread.runtime-mode.set", "commandId": "cmd-mode", "threadId": thread,
            "runtimeMode": "full-access", "createdAt": T0,
        })))
        .await
        .unwrap();
    // The mode waits for the next turn: no CLI is started now and the session stays ready,
    // rather than showing `starting` with no turn.
    assert!(timeout(Duration::from_millis(300), spawner.next()).await.is_err(), "the session was restarted");
    let after = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    assert_eq!(after.runtime_mode, RuntimeMode::FullAccess);
    assert_eq!(after.session.unwrap().status, OrchestrationSessionStatus::Ready);
    engine.shutdown().await;
}

#[tokio::test]
async fn a_running_session_is_settled_when_the_engine_starts_again() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-settle";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Take your time", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    let before = wait_for(&engine, thread, "the turn to run", running).await;
    engine.shutdown().await;

    let (reopened, published) = start(data.path(), &ScriptedSpawner::new()).await;
    let after = reopened.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    let session = after.session.clone().unwrap();
    assert_eq!(session.status, OrchestrationSessionStatus::Stopped);
    assert_eq!(session.active_turn_id, None);
    let latest = after.latest_turn.unwrap();
    assert_eq!(latest.turn_id, before.latest_turn.unwrap().turn_id);
    assert_eq!(latest.state, OrchestrationLatestTurnState::Interrupted);
    assert_eq!(after.messages.len(), before.messages.len());
    assert!(!published_sequences(&published, thread).is_empty(), "the settling is published");
    reopened.shutdown().await;
}

/// A session the last run left ready has no CLI now: the next start stops it once, so the start
/// after that does not read the thread again, and its finished turn stays as it was.
#[tokio::test]
async fn a_ready_session_is_stopped_once_when_the_engine_starts_again() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-ready";
    let (_cli, _exit) = thread_after_one_turn(&engine, &spawner, workspace.path(), thread).await;
    let before = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    assert_ne!(before.session.as_ref().unwrap().status, OrchestrationSessionStatus::Stopped);
    engine.shutdown().await;

    let (reopened, _) = start(data.path(), &ScriptedSpawner::new()).await;
    let after = reopened.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    assert_eq!(after.session.as_ref().unwrap().status, OrchestrationSessionStatus::Stopped);
    assert_eq!(after.latest_turn, before.latest_turn, "the finished turn is left as it was");
    assert_eq!(after.messages, before.messages);
    reopened.shutdown().await;

    let (again, published) = start(data.path(), &ScriptedSpawner::new()).await;
    assert!(published_sequences(&published, thread).is_empty(), "a stopped thread is not settled again");
    again.shutdown().await;
}

#[tokio::test]
async fn an_interrupt_settles_the_running_turn() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-interrupt";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Count to a million", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    wait_for(&engine, thread, "the turn to run", running).await;

    engine
        .dispatch(command(json!({
            "type": "thread.turn.interrupt", "commandId": "stop-it", "threadId": thread, "createdAt": T0,
        })))
        .await
        .unwrap();
    let interrupt = cli.read_until("the interrupt", |v| v["request"]["subtype"] == "interrupt").await;
    cli.write_line(
        &json!({
            "type": "control_response",
            "response": { "subtype": "success", "request_id": interrupt["request_id"], "response": {} },
        })
        .to_string(),
    )
    .await;
    cli.write_line(&claude_result("result-interrupted", "error_during_execution")).await;

    let done = wait_for(&engine, thread, "the interrupted turn", |t| {
        t.latest_turn.as_ref().is_some_and(|l| l.state == OrchestrationLatestTurnState::Interrupted)
    })
    .await;
    let session = done.session.unwrap();
    assert_eq!(session.active_turn_id, None);
    assert_ne!(session.status, OrchestrationSessionStatus::Running);
    assert!(!done.activities.iter().any(|a| a.kind == "provider.turn.interrupt.failed"));
    engine.shutdown().await;
}

fn interrupt(thread: &str, command_id: &str) -> ClientThreadCommand {
    command(json!({ "type": "thread.turn.interrupt", "commandId": command_id, "threadId": thread, "createdAt": T0 }))
}

fn interrupt_failures(thread: &OrchestrationThread) -> Vec<&cascade_chat::contracts::orchestration::OrchestrationThreadActivity> {
    thread.activities.iter().filter(|a| a.kind == "provider.turn.interrupt.failed").collect()
}

/// 3f55b77ef: an interrupt's late failure belongs to the turn it was for. When that turn ended
/// meanwhile and the queued one started, the new turn is neither settled nor stopped by it.
#[tokio::test]
async fn a_late_interrupt_failure_leaves_the_next_turn_running() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-late-interrupt";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Count to a million", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    let first = wait_for(&engine, thread, "the first turn to run", running).await.session.unwrap().active_turn_id.unwrap();
    engine.dispatch(turn_start(thread, "msg-2", "Then the second thing", "queue")).await.unwrap();

    engine.dispatch(interrupt(thread, "stop-first")).await.unwrap();
    let request = cli.read_until("the interrupt", |v| v["request"]["subtype"] == "interrupt").await;
    // The first turn ends on its own before the CLI answers the interrupt, and the queued one starts.
    cli.write_line(&claude_result("result-first", "success")).await;
    let second = cli.read_user_message().await;
    assert_eq!(second["message"]["content"][0]["text"], "Then the second thing");
    let second = wait_for(&engine, thread, "the second turn to run", |t| {
        running(t) && t.session.as_ref().unwrap().active_turn_id.as_ref() != Some(&first)
    })
    .await
    .session
    .unwrap()
    .active_turn_id
    .unwrap();
    // Only now does the CLI refuse the interrupt.
    cli.write_line(
        &json!({ "type": "control_response", "response": { "subtype": "error", "request_id": request["request_id"], "error": "no turn to interrupt" } })
            .to_string(),
    )
    .await;
    let reported = wait_for(&engine, thread, "the interrupt's failure", |t| !interrupt_failures(t).is_empty()).await;
    let session = reported.session.clone().unwrap();
    assert_eq!(session.status, OrchestrationSessionStatus::Running, "{session:?}");
    assert_eq!(session.active_turn_id, Some(second));
    engine.shutdown().await;
}

/// 3f55b77ef: a Stop of a thread with nothing running (a second click, one that raced the
/// turn's end) asks no provider and shows no error.
#[tokio::test]
async fn stopping_a_settled_thread_shows_no_error() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-settled-stop";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Say hi", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    cli.write_line(&claude_result("result-1", "success")).await;
    wait_for(&engine, thread, "the turn's end", turn_completed).await;
    engine
        .dispatch(command(json!({ "type": "thread.session.stop", "commandId": "stop-session", "threadId": thread, "createdAt": T0 })))
        .await
        .unwrap();
    cli.expect_closed().await;
    wait_for(&engine, thread, "the stopped session", |t| {
        t.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Stopped)
    })
    .await;

    engine.dispatch(interrupt(thread, "stop-again")).await.unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    let after = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    assert!(interrupt_failures(&after).is_empty(), "{:#?}", interrupt_failures(&after));
    assert_eq!(after.session.unwrap().status, OrchestrationSessionStatus::Stopped);
    engine.shutdown().await;
}

/// Claude, but an interrupt is never answered, so the engine's own interrupt timeout runs out.
struct DeafToInterrupts(cascade_chat::provider::claude::ClaudeAdapter);

impl cascade_chat::provider::adapter::ProviderAdapter for DeafToInterrupts {
    fn provider(&self) -> cascade_chat::contracts::orchestration::ProviderKind {
        self.0.provider()
    }

    fn capabilities(&self) -> cascade_chat::provider::adapter::ProviderAdapterCapabilities {
        self.0.capabilities()
    }

    fn models(&self) -> Vec<cascade_chat::provider::adapter::ProviderModel> {
        self.0.models()
    }

    fn start_session(
        &self,
        input: cascade_chat::contracts::provider::ProviderSessionStartInput,
        events: cascade_chat::provider::adapter::EventSink,
        spawner: Arc<dyn cascade_chat::provider::process::Spawner>,
    ) -> cascade_chat::provider::adapter::ProviderSessionHandle {
        use cascade_chat::provider::adapter::{ProviderSessionHandle, SessionCommand};
        let inner = self.0.start_session(input, events, spawner);
        let thread_id = inner.thread_id.clone();
        let (commands, mut inbox) = tokio::sync::mpsc::unbounded_channel();
        tokio::spawn(async move {
            let mut unanswered = Vec::new();
            while let Some(command) = inbox.recv().await {
                let inner = inner.clone();
                match command {
                    SessionCommand::InterruptTurn { reply, .. } => unanswered.push(reply),
                    SessionCommand::Stop { reply } => {
                        let _ = reply.send(inner.stop().await);
                        break;
                    }
                    SessionCommand::SendTurn { input, reply } => {
                        tokio::spawn(async move { let _ = reply.send(inner.send_turn(input).await); });
                    }
                    SessionCommand::SteerTurn { input, reply } => {
                        tokio::spawn(async move { let _ = reply.send(inner.steer_turn(input).await); });
                    }
                    SessionCommand::StartReview { target, reply } => {
                        tokio::spawn(async move { let _ = reply.send(inner.start_review(target).await); });
                    }
                    SessionCommand::RespondToRequest { request_id, decision, reply } => {
                        tokio::spawn(async move { let _ = reply.send(inner.respond_to_request(request_id, decision).await); });
                    }
                    SessionCommand::RespondToUserInput { request_id, answers, reply } => {
                        tokio::spawn(async move { let _ = reply.send(inner.respond_to_user_input(request_id, answers).await); });
                    }
                    SessionCommand::SetRuntimeMode { mode, reply } => {
                        tokio::spawn(async move { let _ = reply.send(inner.set_runtime_mode(mode).await); });
                    }
                }
            }
        });
        ProviderSessionHandle::new(thread_id, commands)
    }
}

/// b1dca5b25: a Stop whose interrupt the Claude CLI never acknowledges stops the session, and a
/// session that stopped is the Stop done: no interrupt failure is shown.
#[tokio::test]
async fn a_claude_stop_that_retires_the_session_reports_no_interrupt_failure() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let published: Published = Arc::default();
    let sink = published.clone();
    let engine = ChatEngine::start(ChatEngineConfig {
        data_dir: data.path().to_path_buf(),
        spawner: Arc::new(spawner.clone()),
        adapters: Some(vec![Arc::new(DeafToInterrupts(cascade_chat::provider::claude::ClaudeAdapter::new(
            data.path().join("attachments"),
        )))]),
        publish: Arc::new(move |event| sink.lock().unwrap().push(event)),
        git: None,
        text_generation: None,
        agent_gateway: None,
    })
    .await
    .unwrap();
    let thread = "thread-deaf-stop";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Count to a million", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    wait_for(&engine, thread, "the turn to run", running).await;

    engine.dispatch(interrupt(thread, "stop-it")).await.unwrap();
    // The engine waits out its interrupt timeout (10 s), then stops the session.
    tokio::time::sleep(Duration::from_secs(8)).await;
    cli.expect_closed().await;
    let stopped = wait_for(&engine, thread, "the stopped session", |t| {
        t.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Stopped && s.active_turn_id.is_none())
    })
    .await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    let after = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap_or(stopped);
    assert!(interrupt_failures(&after).is_empty(), "{:#?}", interrupt_failures(&after));
    assert!(!after.activities.iter().any(|a| a.kind == "provider.session.stop.failed"));
    engine.shutdown().await;
}

/// An interrupted turn keeps status missing but its end is captured: its exact start/end pair is
/// still a readable single-turn diff (94407ef8e `isCapturedInterruptedSnapshot`).
#[tokio::test]
async fn an_interrupted_turns_captured_diff_is_readable() {
    use cascade_chat::contracts::orchestration::{OrchestrationCheckpointStatus, OrchestrationGetTurnDiffInput};
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    git_init(workspace.path());
    std::fs::write(workspace.path().join("README.md"), "hello\n").unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-interrupted-diff";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Write the probe", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    wait_for(&engine, thread, "the turn to run", running).await;
    std::fs::write(workspace.path().join("probe.txt"), "hi\n").unwrap();
    engine
        .dispatch(command(json!({ "type": "thread.turn.interrupt", "commandId": "stop-it", "threadId": thread, "createdAt": T0 })))
        .await
        .unwrap();
    let interrupt = cli.read_until("the interrupt", |v| v["request"]["subtype"] == "interrupt").await;
    cli.write_line(
        &json!({ "type": "control_response", "response": { "subtype": "success", "request_id": interrupt["request_id"], "response": {} } })
            .to_string(),
    )
    .await;
    cli.write_line(&claude_result("result-interrupted", "error_during_execution")).await;
    let done = wait_for(&engine, thread, "the interrupted turn's checkpoint", |t| {
        t.checkpoints.iter().any(|c| c.checkpoint_turn_count == 1 && c.checkpoint_ref.as_str().ends_with("/turn/1"))
    })
    .await;
    assert_eq!(done.checkpoints[0].status, OrchestrationCheckpointStatus::Missing);
    let diff = engine
        .turn_diff(OrchestrationGetTurnDiffInput {
            thread_id: ThreadId::new(thread),
            from_turn_count: 0,
            to_turn_count: 1,
            ignore_whitespace: None,
        })
        .await
        .unwrap();
    assert!(diff.diff.contains("diff --git a/probe.txt b/probe.txt"), "{}", diff.diff);
    engine.shutdown().await;
}

#[tokio::test]
async fn a_queued_turn_runs_when_the_first_one_ends() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, published) = start(data.path(), &spawner).await;
    let thread = "thread-queue";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine
        .dispatch(turn_start(thread, "msg-1", "Run the shell command `echo hi > probe.txt` with Bash, then reply with one word.", "queue"))
        .await
        .unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    let first = wait_for(&engine, thread, "the first turn to run", running).await;
    let first_turn = first.session.unwrap().active_turn_id.unwrap();

    engine.dispatch(turn_start(thread, "msg-2", "And now the second thing", "queue")).await.unwrap();
    let queued = published.lock().unwrap().iter().any(|e| match e {
        ChatEngineEvent::Thread { events, .. } => {
            events.iter().any(|ev| serde_json::to_value(ev).unwrap()["type"] == "thread.turn-queued")
        }
        _ => false,
    });
    assert!(queued, "the second turn waits in the queue");

    write_claude_turn(&engine, &mut cli, thread).await;
    // The first turn's end hands the second to the CLI.
    let second = cli.read_user_message().await;
    assert_eq!(second["message"]["content"][0]["text"], "And now the second thing");
    cli.write_line(&claude_result("result-second", "success")).await;
    let done = wait_for(&engine, thread, "the second turn's end", |t| {
        turn_completed(t) && t.latest_turn.as_ref().is_some_and(|l| l.turn_id != first_turn)
    })
    .await;
    // Synara leaves a queued user message unbound (only a steer binds one to its turn).
    let users: Vec<&str> =
        done.messages.iter().filter(|m| m.role == OrchestrationMessageRole::User).map(|m| m.id.as_str()).collect();
    assert_eq!(users, ["msg-1", "msg-2"]);
    let second_turn: TurnId = done.latest_turn.clone().unwrap().turn_id;
    assert_ne!(second_turn, first_turn);
    assert!(!done.activities.iter().any(|a| a.kind == "provider.turn.start.failed"));
    engine.shutdown().await;
}

/// Cascade: a queued message steered goes into the turn at work, and is that turn's.
#[tokio::test]
async fn a_queued_turn_steered_goes_into_the_turn_at_work() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-steer-queued";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Count to a thousand", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    let first = wait_for(&engine, thread, "the first turn to run", running).await;
    let turn = first.session.unwrap().active_turn_id.unwrap();
    engine.dispatch(turn_start(thread, "msg-2", "Stop at ten", "queue")).await.unwrap();

    engine
        .dispatch(command(json!({ "type": "thread.turn.steer", "commandId": "steer-it", "threadId": thread, "messageId": "msg-2", "createdAt": T0 })))
        .await
        .unwrap();
    let steered = cli.read_user_message().await;
    assert_eq!(steered["message"]["content"][0]["text"], "Stop at ten");
    let joined = wait_for(&engine, thread, "the message to join the turn", |t| {
        t.messages.iter().any(|m| m.id.as_str() == "msg-2" && m.starts_new_turn == Some(false))
    })
    .await;
    assert_eq!(joined.session.unwrap().active_turn_id, Some(turn));
    assert!(joined.queued_message_ids.is_empty(), "{:?}", joined.queued_message_ids);
    // Steered once, it is no longer queued: a second steer finds nothing, and the turn's end starts none.
    engine
        .dispatch(command(json!({ "type": "thread.turn.steer", "commandId": "steer-again", "threadId": thread, "messageId": "msg-2", "createdAt": T0 })))
        .await
        .unwrap();
    cli.write_line(&claude_result("result-first", "success")).await;
    wait_for(&engine, thread, "the turn's end", turn_completed).await;
    cli.expect_quiet().await;
    // A message the thread does not have is refused.
    let refused = engine
        .dispatch(command(json!({ "type": "thread.turn.steer", "commandId": "steer-none", "threadId": thread, "messageId": "msg-9", "createdAt": T0 })))
        .await
        .unwrap_err();
    assert!(matches!(refused, ChatError::Invalid(_)));
    engine.shutdown().await;
}

/// Cascade: a command is never steered, as in Codex's CLI: sent to steer (⌘Return) or steered from the queue, it waits for the
/// turn at work and runs as a turn of its own.
#[tokio::test]
async fn a_command_waits_for_the_turn_at_work() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-steer-command";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Count to a thousand", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    wait_for(&engine, thread, "the first turn to run", running).await;
    engine.dispatch(turn_start(thread, "msg-2", "/compact", "steer")).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-3", "/compact keep it short", "queue")).await.unwrap();
    engine
        .dispatch(command(json!({ "type": "thread.turn.steer", "commandId": "steer-it", "threadId": thread, "messageId": "msg-3", "createdAt": T0 })))
        .await
        .unwrap();
    let waiting = wait_for(&engine, thread, "both queued", |t| queued_ids(t) == ["msg-2", "msg-3"]).await;
    assert!(waiting.session.unwrap().active_turn_id.is_some());
    // A turn of its own, drawn as one.
    assert!(waiting.messages.iter().filter(|m| m.id.as_str() != "msg-1").all(|m| m.starts_new_turn == Some(true)));
    cli.expect_quiet().await;
    cli.write_line(&claude_result("result-first", "success")).await;
    let next = cli.read_user_message().await;
    assert_eq!(next["message"]["content"][0]["text"], "/compact");
    engine.shutdown().await;
}

/// Cascade: a message sent with access the turn at work was not started with waits for that turn (a steer carries only words),
/// and one sent while the first turn is still being sent waits in the order sent. A path is no command: it steers.
#[tokio::test]
async fn a_message_steers_only_where_the_turn_can_take_it() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-steerable";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Count to a thousand", "steer")).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-2", "second", "steer")).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-3", "third", "steer")).await.unwrap();
    wait_for(&engine, thread, "two sent as it starts, queued in order", |t| queued_ids(t) == ["msg-2", "msg-3"]).await;
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    wait_for(&engine, thread, "the first turn to run", running).await;
    cli.write_line(&claude_result("result-first", "success")).await;
    assert_eq!(cli.read_user_message().await["message"]["content"][0]["text"], "second");
    wait_for(&engine, thread, "the second turn to run", running).await;

    // A path at the start is words: into the turn at work.
    engine.dispatch(turn_start(thread, "msg-4", "/Users/me/a.swift fails, fix that first", "steer")).await.unwrap();
    assert_eq!(cli.read_user_message().await["message"]["content"][0]["text"], "/Users/me/a.swift fails, fix that first");
    // Sent with full access, which the turn was not started with: it waits.
    let mut full = turn_start(thread, "msg-5", "and update the tests", "steer");
    if let ClientThreadCommand::TurnStart(start) = &mut full { start.runtime_mode = RuntimeMode::FullAccess; }
    engine.dispatch(full).await.unwrap();
    let waiting = wait_for(&engine, thread, "msg-5 queued", |t| queued_ids(t).contains(&"msg-5")).await;
    assert!(waiting.messages.iter().any(|m| m.id.as_str() == "msg-5" && m.starts_new_turn == Some(true)));
    assert!(waiting.session.unwrap().last_error.is_none());
    cli.expect_quiet().await;
    engine.shutdown().await;
}

fn unqueue(thread: &str, command_id: &str, message: Option<&str>) -> ClientThreadCommand {
    let mut value = json!({ "type": "thread.turn.unqueue", "commandId": command_id, "threadId": thread, "createdAt": T0 });
    if let Some(message) = message {
        value["messageId"] = json!(message);
    }
    command(value)
}

fn queued_ids(thread: &OrchestrationThread) -> Vec<&str> {
    thread.queued_message_ids.iter().map(|id| id.as_str()).collect()
}

fn stranded_ids(thread: &OrchestrationThread) -> Vec<&str> {
    thread.stranded_message_ids.iter().map(|id| id.as_str()).collect()
}

/// Cascade: a message sent while the first turn's send is still in flight waits in the queue too, and is shown so; a
/// stopped agent leaves what waited with nothing to wait for (Not sent), to be sent or taken back by the person.
#[tokio::test]
async fn a_message_sent_as_the_agent_starts_is_queued_and_a_stop_strands_it() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-strand";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Count to a thousand", "queue")).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-2", "Sent as it starts", "queue")).await.unwrap();
    wait_for(&engine, thread, "msg-2 shown queued", |t| queued_ids(t) == ["msg-2"]).await;
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    let first = cli.read_user_message().await;
    assert_eq!(first["message"]["content"][0]["text"], "Count to a thousand");
    wait_for(&engine, thread, "the first turn to run", running).await;

    engine
        .dispatch(command(json!({ "type": "thread.session.stop", "commandId": "stop-session", "threadId": thread, "createdAt": T0 })))
        .await
        .unwrap();
    let stopped = wait_for(&engine, thread, "msg-2 stranded", |t| stranded_ids(t) == ["msg-2"]).await;
    assert!(stopped.queued_message_ids.is_empty());
    // Taken back from there, it leaves the conversation.
    engine.dispatch(unqueue(thread, "take-two", Some("msg-2"))).await.unwrap();
    let taken = wait_for(&engine, thread, "msg-2 to go", |t| !t.messages.iter().any(|m| m.id.as_str() == "msg-2")).await;
    assert!(taken.stranded_message_ids.is_empty());
    engine.shutdown().await;
}

/// Cascade: queued messages are kept with the thread, and taken back (×, or a Stop, which in both CLIs puts them back in the
/// box) out of the queue and the conversation before any turn has them.
#[tokio::test]
async fn queued_messages_are_taken_back_before_any_turn_has_them() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-unqueue";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Count to a thousand", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    wait_for(&engine, thread, "the first turn to run", running).await;
    for (id, text) in [("msg-2", "Then two"), ("msg-3", "Then three"), ("msg-4", "Then four")] {
        engine.dispatch(turn_start(thread, id, text, "queue")).await.unwrap();
    }
    wait_for(&engine, thread, "three queued", |t| queued_ids(t) == ["msg-2", "msg-3", "msg-4"]).await;

    // One taken back.
    engine.dispatch(unqueue(thread, "take-three", Some("msg-3"))).await.unwrap();
    let left = wait_for(&engine, thread, "msg-3 to go", |t| !t.messages.iter().any(|m| m.id.as_str() == "msg-3")).await;
    assert_eq!(queued_ids(&left), ["msg-2", "msg-4"]);
    // The rest, as a Stop takes them, then the Stop itself: the turn's end starts nothing.
    engine.dispatch(unqueue(thread, "take-all", None)).await.unwrap();
    engine.dispatch(interrupt(thread, "stop-it")).await.unwrap();
    let emptied = wait_for(&engine, thread, "the queue to empty", |t| t.queued_message_ids.is_empty()).await;
    let said: Vec<&str> = emptied.messages.iter().filter(|m| m.role == OrchestrationMessageRole::User).map(|m| m.id.as_str()).collect();
    assert_eq!(said, ["msg-1"]);
    cli.read_until("the interrupt", |v| v["request"]["subtype"] == "interrupt").await;
    cli.write_line(&claude_result("result-first", "error_during_execution")).await;
    wait_for(&engine, thread, "the turn's end", |t| !running(t)).await;
    cli.expect_quiet().await;
    engine.shutdown().await;
}

/// Cascade: a message left queued when the app quit is still shown queued, runs on nothing by itself, and is sent when the
/// person says.
#[tokio::test]
async fn a_message_left_queued_by_a_restart_is_sent_when_asked() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-lost-queue";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Count to a thousand", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    wait_for(&engine, thread, "the first turn to run", running).await;
    engine.dispatch(turn_start(thread, "msg-2", "And then the next thing", "queue")).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-3", "And the last", "queue")).await.unwrap();
    wait_for(&engine, thread, "msg-2 and msg-3 queued", |t| queued_ids(t) == ["msg-2", "msg-3"]).await;
    engine.shutdown().await;

    let spawner = ScriptedSpawner::new();
    let (reopened, _) = start(data.path(), &spawner).await;
    let read_back = reopened.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    // It waits for nothing now: drawn Not sent, and it runs on no other turn's end.
    assert!(read_back.queued_message_ids.is_empty());
    assert_eq!(stranded_ids(&read_back), ["msg-2", "msg-3"]);
    reopened
        .dispatch(command(json!({ "type": "thread.turn.steer", "commandId": "send-it", "threadId": thread, "messageId": "msg-2", "createdAt": T0 })))
        .await
        .unwrap();
    // Sent while msg-2's turn is still being sent: it waits for that one, shown Queued.
    reopened
        .dispatch(command(json!({ "type": "thread.turn.steer", "commandId": "send-three", "threadId": thread, "messageId": "msg-3", "createdAt": T0 })))
        .await
        .unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    let sent = cli.read_user_message().await;
    assert_eq!(sent["message"]["content"][0]["text"], "And then the next thing");
    let sent = wait_for(&reopened, thread, "its own turn", running).await;
    assert!(sent.stranded_message_ids.is_empty(), "{:?}", sent.stranded_message_ids);
    assert_eq!(queued_ids(&sent), ["msg-3"]);
    reopened.shutdown().await;
}

#[tokio::test]
async fn deleting_a_thread_stops_its_session_and_removes_it() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, published) = start(data.path(), &spawner).await;
    let thread = "thread-delete";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Hello", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    wait_for(&engine, thread, "the turn to run", running).await;

    engine
        .dispatch(command(json!({ "type": "thread.delete", "commandId": "delete-it", "threadId": thread })))
        .await
        .unwrap();
    cli.expect_closed().await;
    assert_eq!(engine.thread(ThreadId::new(thread)).await.unwrap(), None);
    assert!(engine.shells(None).await.unwrap().is_empty());
    assert!(published
        .lock()
        .unwrap()
        .iter()
        .any(|e| matches!(e, ChatEngineEvent::Removed { thread_id } if thread_id.as_str() == thread)));
    // The thread is gone for good: a command for it is refused.
    let refused = engine.dispatch(turn_start(thread, "msg-2", "Still there?", "queue")).await.unwrap_err();
    assert!(matches!(refused, ChatError::Invalid(_)));
    engine.shutdown().await;
}

#[tokio::test]
async fn an_invalid_command_returns_the_deciders_error() {
    let data = tempfile::tempdir().unwrap();
    let (engine, published) = start(data.path(), &ScriptedSpawner::new()).await;
    let error = engine.dispatch(turn_start("thread-nowhere", "msg-1", "Hello", "queue")).await.unwrap_err();
    match error {
        ChatError::Invalid(detail) => {
            assert_eq!(detail, "Thread 'thread-nowhere' does not exist for command 'thread.turn.start'.")
        }
        ChatError::Internal(error) => panic!("expected an invalid command, got {error:#}"),
    }
    assert!(published.lock().unwrap().is_empty());
    engine.shutdown().await;
}

#[tokio::test]
async fn a_thread_without_a_workspace_fails_its_turn() {
    let data = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-no-cwd";
    engine
        .dispatch(command(json!({
            "type": "thread.create", "commandId": "create", "threadId": thread, "projectId": "",
            "title": "New thread", "modelSelection": { "provider": "claudeAgent", "model": "haiku" },
            "runtimeMode": "full-access", "envMode": "worktree", "branch": null, "worktreePath": null, "createdAt": T0,
        })))
        .await
        .unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Hello", "queue")).await.unwrap();
    let failed = wait_for(&engine, thread, "the failed start", |t| {
        t.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Error)
    })
    .await;
    let activity = failed.activities.iter().find(|a| a.kind == "provider.turn.start.failed").unwrap();
    assert_eq!(activity.payload["detail"], "Thread 'thread-no-cwd' targets a worktree that has not been created yet.");
    assert_eq!(
        failed.session.unwrap().last_error.as_deref(),
        Some("Thread 'thread-no-cwd' targets a worktree that has not been created yet.")
    );
    engine.shutdown().await;
}

// --- the Codex app-server's side (as in tests/codex_adapter.rs) ---

struct CodexCli {
    from_engine: Lines<BufReader<DuplexStream>>,
    to_engine: DuplexStream,
}

impl CodexCli {
    async fn read(&mut self) -> Option<Value> {
        let line = timeout(WAIT, self.from_engine.next_line()).await.expect("the engine went quiet").unwrap()?;
        Some(serde_json::from_str(&line).unwrap())
    }

    async fn write(&mut self, message: &Value) {
        let mut line = serde_json::to_vec(message).unwrap();
        line.push(b'\n');
        self.to_engine.write_all(&line).await.unwrap();
    }

    async fn expect_request(&mut self, method: &str) -> Value {
        loop {
            let message = self.read().await.unwrap_or_else(|| panic!("stdin closed before {method}"));
            match message.get("method").and_then(Value::as_str) {
                Some(found) if found == method && message.get("id").is_some() => return message,
                Some(_) if message.get("id").is_some() => {
                    let id = message["id"].clone();
                    self.write(&json!({ "id": id, "error": { "code": -32601, "message": "not recorded" } })).await;
                }
                _ => {}
            }
        }
    }

    /// Plays the recording, waiting at each response for its request and at the approval for the
    /// engine's answer; ends when the engine closes stdin.
    async fn play(mut self, exit: tokio::sync::oneshot::Sender<Option<i32>>) {
        let recorded_methods = [(1, "initialize"), (2, "thread/start"), (3, "turn/start")];
        for line in CODEX_FIXTURE.lines().filter(|line| !line.trim().is_empty()) {
            let mut message: Value = serde_json::from_str(line).unwrap();
            let is_response = message.get("method").is_none();
            let is_server_request = message.get("method").is_some() && message.get("id").is_some();
            if is_response {
                let recorded_id = message["id"].as_i64().unwrap();
                let method = recorded_methods.iter().find(|(id, _)| *id == recorded_id).unwrap().1;
                let request = self.expect_request(method).await;
                message["id"] = request["id"].clone();
                self.write(&message).await;
            } else if is_server_request {
                self.write(&message).await;
                let answer = loop {
                    let answer = self.read().await.expect("stdin closed before the approval was answered");
                    if answer.get("id") == message.get("id") && answer.get("method").is_none() {
                        break answer;
                    }
                };
                assert_eq!(answer, json!({ "id": message["id"], "result": { "decision": "accept" } }));
            } else {
                self.write(&message).await;
            }
        }
        while self.read().await.is_some() {}
        let _ = exit.send(Some(0));
    }
}

/// Cascade: a steer Codex refuses (it takes none into a review or a compaction) leaves the message waiting for the turn, as a
/// turn of its own; the session is not failed.
#[tokio::test]
async fn a_steer_codex_refuses_waits_for_the_turn() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-codex-refused";
    engine.dispatch(create_thread(thread, "codex", "gpt-6-astra", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Review this", "steer")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the engine started no CLI");
    let mut cli = CodexCli { from_engine: BufReader::new(child.stdin).lines(), to_engine: child.stdout };
    // The recording up to its turn's start.
    for line in CODEX_FIXTURE.lines().filter(|line| !line.trim().is_empty()).take(10) {
        let mut message: Value = serde_json::from_str(line).unwrap();
        if message.get("method").is_none() {
            let method = ["initialize", "thread/start", "turn/start"][message["id"].as_i64().unwrap() as usize - 1];
            message["id"] = cli.expect_request(method).await["id"].clone();
        }
        cli.write(&message).await;
    }
    wait_for(&engine, thread, "the first turn to run", running).await;
    engine.dispatch(turn_start(thread, "msg-2", "also check auth", "steer")).await.unwrap();
    let steer = cli.expect_request("turn/steer").await;
    cli.write(&json!({ "id": steer["id"], "error": { "code": -32600, "message": "cannot steer a review turn" } })).await;
    let waiting = wait_for(&engine, thread, "msg-2 queued", |t| queued_ids(t) == ["msg-2"]).await;
    let session = waiting.session.unwrap();
    assert!(session.last_error.is_none() && session.active_turn_id.is_some(), "{session:?}");
    assert!(waiting.messages.iter().any(|m| m.id.as_str() == "msg-2" && m.starts_new_turn == Some(true)));
    engine.shutdown().await;
}

#[tokio::test]
async fn a_codex_turn_with_an_approval_runs_end_to_end() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, published) = start(data.path(), &spawner).await;
    let thread = "thread-codex";

    engine.dispatch(create_thread(thread, "codex", "gpt-6-astra", workspace.path())).await.unwrap();
    engine
        .dispatch(turn_start(thread, "msg-1", "Run the shell command `echo hi > codex.txt`, then reply with one word.", "queue"))
        .await
        .unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the engine started no CLI");
    assert_eq!(child.spec.program, "codex");
    let cli = CodexCli { from_engine: BufReader::new(child.stdin).lines(), to_engine: child.stdout };
    let script = tokio::spawn(cli.play(child.exit));

    let request_id = pending_approval(&wait_for(&engine, thread, "the approval", |t| pending_approval(t).is_some()).await).unwrap();
    engine.dispatch(approve(thread, &request_id)).await.unwrap();
    let done = wait_for(&engine, thread, "the turn's end", turn_completed).await;

    let assistant: Vec<_> = done.messages.iter().filter(|m| m.role == OrchestrationMessageRole::Assistant).collect();
    assert!(!assistant.is_empty());
    let text: String = assistant.iter().map(|m| m.text.as_str()).collect::<Vec<_>>().join("\n");
    assert!(text.contains("Done"), "{text}");
    assert!(assistant.iter().all(|m| !m.streaming));
    let kinds: Vec<&str> = done.activities.iter().map(|a| a.kind.as_str()).collect();
    for kind in ["approval.requested", "approval.resolved", "tool.completed"] {
        assert!(kinds.contains(&kind), "{kind} missing from {kinds:?}");
    }
    // Codex resolves an approval twice: the decision Cascade sent (`item/requestApproval/decision`)
    // and the app-server's `serverRequest/resolved`. Synara records both too; its work log shows
    // only the activities of the turns on screen and hides accepted resolutions, so the decision
    // row is the one that can show, and the other, like the session's startup notices
    // (`provider.event.unmapped`), carries no turn and never does.
    let resolved: Vec<_> = done.activities.iter().filter(|a| a.kind == "approval.resolved").collect();
    let in_turn: Vec<_> = resolved.iter().filter(|a| a.turn_id.is_some()).collect();
    assert_eq!(in_turn.len(), 1, "{resolved:?}");
    assert_eq!(in_turn[0].payload["requestId"], json!(request_id));
    assert_eq!(in_turn[0].payload["decision"], "accept");
    assert!(resolved.iter().filter(|a| a.turn_id.is_none()).all(|a| a.payload.get("requestId").is_none()));
    let unmapped: Vec<_> = done.activities.iter().filter(|a| a.kind == "provider.event.unmapped").collect();
    assert!(!unmapped.is_empty());
    assert!(unmapped.iter().all(|a| a.turn_id.is_none()), "{unmapped:?}");
    let session = done.session.clone().unwrap();
    assert_eq!(session.status, OrchestrationSessionStatus::Ready);
    assert_eq!(session.provider_name.as_deref(), Some("codex"));
    assert_eq!(done.latest_turn.as_ref().unwrap().state, OrchestrationLatestTurnState::Completed);
    let sequences = published_sequences(&published, thread);
    assert_eq!(sequences, (1..=sequences.len() as u64).collect::<Vec<_>>());

    engine.shutdown().await;
    timeout(WAIT, script).await.expect("the recording did not finish").unwrap();
    let (reopened, _) = start(data.path(), &ScriptedSpawner::new()).await;
    let read_back = reopened.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    assert_eq!(read_back, stopped_on_restart(&done, &read_back));
    reopened.shutdown().await;
}

#[tokio::test]
async fn an_unreadable_thread_row_fails_only_that_thread() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    engine.dispatch(create_thread("thread-good", "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(create_thread("thread-bad", "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start("thread-bad", "msg-1", "Take your time", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    wait_for(&engine, "thread-bad", "the turn to run", running).await;
    engine.shutdown().await;

    // A running thread whose message no longer decodes (so settling it cannot load it), and a
    // thread row that is not a thread at all.
    let db = rusqlite::Connection::open(data.path().join("chat.db")).unwrap();
    assert!(db.execute("UPDATE messages SET json = '{' WHERE thread_id = 'thread-bad'", []).unwrap() > 0);
    db.execute(
        "INSERT INTO threads (id, project_id, deleted, updated_at, json) VALUES ('thread-garbage', 'project-1', 0, ?1, '{\"nope\":1}')",
        [T0],
    )
    .unwrap();
    drop(db);

    let (reopened, _) = start(data.path(), &ScriptedSpawner::new()).await;
    let mut listed: Vec<String> = reopened.shells(None).await.unwrap().into_iter().map(|s| s.id.as_str().to_owned()).collect();
    listed.sort();
    assert_eq!(listed, ["thread-bad", "thread-good"]);
    assert!(reopened.thread(ThreadId::new("thread-good")).await.unwrap().is_some());
    assert!(reopened.thread(ThreadId::new("thread-bad")).await.is_err());
    reopened.shutdown().await;
}

fn edit_and_resend(thread: &str, message: &str, text: &str) -> ClientThreadCommand {
    command(json!({
        "type": "thread.message.edit-and-resend",
        "commandId": format!("edit-{message}"),
        "threadId": thread,
        "messageId": message,
        "text": text,
        "assistantDeliveryMode": "streaming",
        "runtimeMode": "approval-required",
        "interactionMode": "default",
        "createdAt": T0,
    }))
}

fn git_refs(dir: &Path) -> Vec<String> {
    let output = std::process::Command::new("git").args(["for-each-ref", "--format=%(refname)"]).current_dir(dir).output().unwrap();
    String::from_utf8(output.stdout).unwrap().lines().map(str::to_owned).collect()
}

/// A git workspace whose thread has run the recorded turn (which writes `probe.txt`) and has its
/// checkpoint; the CLI is still running.
async fn thread_after_one_turn(
    engine: &ChatEngine,
    spawner: &ScriptedSpawner,
    workspace: &Path,
    thread: &str,
) -> (ClaudeCli, tokio::sync::oneshot::Sender<Option<i32>>) {
    git_init(workspace);
    std::fs::write(workspace.join("README.md"), "hello\n").unwrap();
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace)).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Write the probe", "queue")).await.unwrap();
    let (mut cli, exit) = ClaudeCli::spawned(spawner).await;
    cli.read_user_message().await;
    wait_for(engine, thread, "the turn to run", running).await;
    std::fs::write(workspace.join("probe.txt"), "hi\n").unwrap();
    play_claude_turn(engine, &mut cli, thread).await;
    wait_for(engine, thread, "the turn's checkpoint", |t| t.checkpoints.iter().any(|c| c.checkpoint_turn_count == 1)).await;
    (cli, exit)
}

#[tokio::test]
async fn an_edit_whose_restore_checkpoint_is_gone_changes_nothing() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-edit-missing";
    let (mut cli, _exit) = thread_after_one_turn(&engine, &spawner, workspace.path(), thread).await;

    // The turn's end checkpoint is gone: there is nothing to take its changes back from.
    let end = git_refs(workspace.path()).into_iter().find(|r| r.ends_with("/turn/1")).expect("turn 1's checkpoint");
    let status = std::process::Command::new("git").args(["update-ref", "-d", &end]).current_dir(workspace.path()).status().unwrap();
    assert!(status.success());
    std::fs::write(workspace.path().join("later.txt"), "kept\n").unwrap();

    engine.dispatch(edit_and_resend(thread, "msg-1", "Write the probe again")).await.unwrap();
    let failed = wait_for(&engine, thread, "the refused edit", |t| {
        t.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Error)
    })
    .await;
    assert_eq!(
        failed.session.unwrap().last_error.as_deref(),
        Some("Filesystem checkpoint for edit replay turn 0 is unavailable.")
    );
    // Not HEAD, not a clean: the workspace is as it was.
    assert!(workspace.path().join("probe.txt").exists());
    assert!(workspace.path().join("later.txt").exists());
    // The conversation was not reset: the CLI was not stopped.
    let read = timeout(Duration::from_millis(300), cli.stdin.next_line()).await;
    assert!(!matches!(read, Ok(Ok(None))), "the edit stopped the CLI before it found its checkpoint");
    assert!(!git_refs(workspace.path()).iter().any(|r| r.contains("/revert-rescue/")));
    engine.shutdown().await;
}

#[tokio::test]
async fn an_edit_stops_the_cli_then_restores_the_workspace_and_resends() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-edit";
    let (mut cli, exit) = thread_after_one_turn(&engine, &spawner, workspace.path(), thread).await;

    engine.dispatch(edit_and_resend(thread, "msg-1", "Write the probe again")).await.unwrap();
    // The old CLI is stopped first, and the workspace is untouched until it has gone.
    cli.expect_closed().await;
    assert!(workspace.path().join("probe.txt").exists(), "the workspace was restored before the CLI had stopped");
    let _ = exit.send(Some(0));

    let (mut resent, _exit) = ClaudeCli::spawned(&spawner).await;
    let user = resent.read_user_message().await;
    assert_eq!(user["message"]["content"][0]["text"], "Write the probe again");
    assert!(!workspace.path().join("probe.txt").exists(), "the workspace is back at turn 0");
    assert!(workspace.path().join("README.md").exists());
    assert!(!git_refs(workspace.path()).iter().any(|r| r.contains("/revert-rescue/")), "the rescue snapshot is cleaned up");
    engine.shutdown().await;
}

fn undo_files(thread: &str, turn_count: u64, id: &str) -> ClientThreadCommand {
    command(json!({
        "type": "thread.checkpoint.revert",
        "commandId": id,
        "threadId": thread,
        "turnCount": turn_count,
        "scope": "files",
        "createdAt": T0,
    }))
}

#[tokio::test]
async fn a_files_undo_takes_back_one_turns_changes_and_keeps_the_conversation() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-undo-files";
    let (mut cli, _exit) = thread_after_one_turn(&engine, &spawner, workspace.path(), thread).await;
    let before = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    assert!(before.checkpoints.iter().any(|c| c.checkpoint_turn_count == 1 && c.files.iter().any(|f| f.path == "probe.txt")));
    // An edit made after the turn, to a file the turn did not touch, is left alone.
    std::fs::write(workspace.path().join("README.md"), "hello\nlater\n").unwrap();

    engine.dispatch(undo_files(thread, 1, "undo-1")).await.unwrap();
    let undone = wait_for(&engine, thread, "the files undo", |t| {
        t.activities.iter().any(|a| a.kind == "checkpoint.revert.succeeded" || a.kind == "checkpoint.revert.failed")
    })
    .await;
    assert!(
        undone.activities.iter().any(|a| a.kind == "checkpoint.revert.succeeded" && a.payload["turnCount"] == 1),
        "{:#?}",
        undone.activities.iter().map(|a| (&a.kind, &a.payload)).collect::<Vec<_>>()
    );
    assert!(!workspace.path().join("probe.txt").exists(), "the turn's file was taken back");
    assert_eq!(std::fs::read_to_string(workspace.path().join("README.md")).unwrap(), "hello\nlater\n");
    let checkpoint = undone.checkpoints.iter().find(|c| c.checkpoint_turn_count == 1).unwrap();
    assert!(checkpoint.files.is_empty(), "the turn's diff is now empty");
    // The conversation stays: same messages, same latest turn, the CLI still running.
    assert_eq!(undone.messages.len(), before.messages.len());
    assert_eq!(undone.latest_turn.as_ref().map(|t| &t.turn_id), before.latest_turn.as_ref().map(|t| &t.turn_id));
    let read = timeout(Duration::from_millis(300), cli.stdin.next_line()).await;
    assert!(!matches!(read, Ok(Ok(None))), "a files undo stopped the CLI");

    // Undoing it again is refused: there is nothing left to take back.
    engine.dispatch(undo_files(thread, 1, "undo-2")).await.unwrap();
    let refused = wait_for(&engine, thread, "the refused second undo", |t| {
        t.activities.iter().any(|a| a.kind == "checkpoint.revert.failed")
    })
    .await;
    let failure = refused.activities.iter().find(|a| a.kind == "checkpoint.revert.failed").unwrap();
    assert_eq!(failure.payload["detail"], "File changes for turn 1 are unavailable or already undone.");

    // A revert past the undone turn does not take it back again: the README edit made after it,
    // which its recaptured end holds, stays.
    engine.dispatch(revert_to(thread, 0, "revert-after-undo")).await.unwrap();
    let reverted = wait_for(&engine, thread, "the revert after the undo", |t| {
        t.activities.iter().filter(|a| a.kind == "checkpoint.revert.succeeded").count() == 2
            || t.activities.iter().filter(|a| a.kind == "checkpoint.revert.failed").count() == 2
    })
    .await;
    assert_eq!(
        reverted.activities.iter().filter(|a| a.kind == "checkpoint.revert.succeeded").count(),
        2,
        "{:#?}",
        reverted.activities.iter().map(|a| (&a.kind, &a.payload)).collect::<Vec<_>>()
    );
    assert_eq!(std::fs::read_to_string(workspace.path().join("README.md")).unwrap(), "hello\nlater\n");
    assert!(!workspace.path().join("probe.txt").exists());
    engine.shutdown().await;
}

#[tokio::test]
async fn a_files_undo_that_conflicts_leaves_the_workspace_as_it_was() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-undo-conflict";
    let (_cli, _exit) = thread_after_one_turn(&engine, &spawner, workspace.path(), thread).await;
    // The file the turn wrote has since been rewritten: its reverse no longer applies.
    std::fs::write(workspace.path().join("probe.txt"), "rewritten\n").unwrap();

    engine.dispatch(undo_files(thread, 1, "undo-conflict")).await.unwrap();
    let failed = wait_for(&engine, thread, "the failed undo", |t| {
        t.activities.iter().any(|a| a.kind == "checkpoint.revert.failed" || a.kind == "checkpoint.revert.succeeded")
    })
    .await;
    let failure = failed.activities.iter().find(|a| a.kind == "checkpoint.revert.failed").expect("the undo failed");
    assert!(
        failure.payload["detail"].as_str().unwrap().starts_with("Undo could not be applied because the workspace changed"),
        "{}",
        failure.payload["detail"]
    );
    assert_eq!(std::fs::read_to_string(workspace.path().join("probe.txt")).unwrap(), "rewritten\n");
    assert!(!failed.checkpoints.iter().find(|c| c.checkpoint_turn_count == 1).unwrap().files.is_empty());
    engine.shutdown().await;
}

/// [`thread_after_one_turn`], then a second turn that writes `second.txt`; the CLI still runs.
async fn thread_after_two_turns(
    engine: &ChatEngine,
    spawner: &ScriptedSpawner,
    workspace: &Path,
    thread: &str,
) -> (ClaudeCli, tokio::sync::oneshot::Sender<Option<i32>>) {
    let (mut cli, exit) = thread_after_one_turn(engine, spawner, workspace, thread).await;
    let first = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap().latest_turn.unwrap().turn_id;
    engine.dispatch(turn_start(thread, "msg-2", "Write the second file", "queue")).await.unwrap();
    cli.read_user_message().await;
    wait_for(engine, thread, "the second turn to run", |t| {
        running(t) && t.session.as_ref().and_then(|s| s.active_turn_id.as_ref()) != Some(&first)
    })
    .await;
    std::fs::write(workspace.join("second.txt"), "two\n").unwrap();
    let reply = json!({
        "type": "assistant",
        "message": { "id": "msg_second", "type": "message", "role": "assistant", "model": "claude-haiku-4-5-20251001",
                     "content": [{ "type": "text", "text": "Written." }], "stop_reason": null, "usage": {} },
        "parent_tool_use_id": null,
        "session_id": CLAUDE_SESSION,
        "uuid": "assistant-second",
    });
    cli.write_line(&reply.to_string()).await;
    cli.write_line(&claude_result("result-second", "success")).await;
    let done = wait_for(engine, thread, "the second turn's checkpoint", |t| {
        t.checkpoints.iter().any(|c| c.checkpoint_turn_count == 2 && c.files.iter().any(|f| f.path == "second.txt"))
    })
    .await;
    assert!(done.checkpoints.iter().any(|c| c.checkpoint_turn_count == 1 && c.files.iter().any(|f| f.path == "probe.txt")));
    (cli, exit)
}

fn revert_to(thread: &str, turn_count: u64, id: &str) -> ClientThreadCommand {
    command(json!({ "type": "thread.checkpoint.revert", "commandId": id, "threadId": thread, "turnCount": turn_count, "createdAt": T0 }))
}

/// What the person did beside the chat: an edit to a file no turn touched, and a new file.
fn edit_beside_the_chat(workspace: &Path) {
    std::fs::write(workspace.join("README.md"), "hello\nthe person's line\n").unwrap();
    std::fs::write(workspace.join("notes.txt"), "untracked\n").unwrap();
}

fn assert_kept_beside_the_chat(workspace: &Path) {
    assert_eq!(std::fs::read_to_string(workspace.join("README.md")).unwrap(), "hello\nthe person's line\n");
    assert_eq!(std::fs::read_to_string(workspace.join("notes.txt")).unwrap(), "untracked\n");
}

/// A revert takes back the chat's own turns, newest first, and nothing else in the folder: not the
/// person's edit, not their new file (Synara restores and cleans the whole folder).
#[tokio::test]
async fn a_revert_takes_back_only_the_chats_own_changes() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-revert-own";
    let (mut cli, _exit) = thread_after_two_turns(&engine, &spawner, workspace.path(), thread).await;
    edit_beside_the_chat(workspace.path());

    engine.dispatch(revert_to(thread, 0, "revert-own")).await.unwrap();
    let reverted = wait_for(&engine, thread, "the revert", |t| {
        t.activities.iter().any(|a| a.kind == "checkpoint.revert.succeeded" || a.kind == "checkpoint.revert.failed")
    })
    .await;
    assert!(
        reverted.activities.iter().any(|a| a.kind == "checkpoint.revert.succeeded"),
        "{:#?}",
        reverted.activities.iter().map(|a| (&a.kind, &a.payload)).collect::<Vec<_>>()
    );
    assert!(!workspace.path().join("probe.txt").exists(), "turn 1's file was taken back");
    assert!(!workspace.path().join("second.txt").exists(), "turn 2's file was taken back");
    assert_kept_beside_the_chat(workspace.path());
    assert!(reverted.checkpoints.is_empty());
    cli.expect_closed().await;
    // The rescue snapshot is deleted behind the revert.
    let deadline = tokio::time::Instant::now() + WAIT;
    while git_refs(workspace.path()).iter().any(|r| r.contains("/revert-rescue/")) {
        assert!(tokio::time::Instant::now() < deadline, "the rescue snapshot was not cleaned up");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    engine.shutdown().await;
}

/// A turn whose diff summary could not be computed (here, a diff over the cap) lists no files, but
/// its changes are still the chat's: a revert takes them back from its refs.
#[tokio::test]
async fn a_revert_takes_back_a_turn_whose_summary_is_unavailable() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-revert-unsummarized";
    git_init(workspace.path());
    std::fs::write(workspace.path().join("README.md"), "hello\n").unwrap();
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Write a big file", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    wait_for(&engine, thread, "the turn to run", running).await;
    std::fs::write(workspace.path().join("probe.txt"), "hi\n").unwrap();
    std::fs::write(workspace.path().join("big.txt"), "a line of the big file\n".repeat(500_000)).unwrap();
    play_claude_turn(&engine, &mut cli, thread).await;
    let done = wait_for(&engine, thread, "the turn's checkpoint", |t| {
        t.checkpoints.iter().any(|c| c.checkpoint_turn_count == 1)
            && t.activities.iter().any(|a| a.kind == "checkpoint.capture.failed")
    })
    .await;
    assert!(done.checkpoints.iter().find(|c| c.checkpoint_turn_count == 1).unwrap().files.is_empty(), "the summary is unavailable");
    edit_beside_the_chat(workspace.path());

    engine.dispatch(revert_to(thread, 0, "revert-unsummarized")).await.unwrap();
    let reverted = wait_for(&engine, thread, "the revert", |t| {
        t.activities.iter().any(|a| a.kind == "checkpoint.revert.succeeded" || a.kind == "checkpoint.revert.failed")
    })
    .await;
    assert!(
        reverted.activities.iter().any(|a| a.kind == "checkpoint.revert.succeeded"),
        "{:#?}",
        reverted.activities.iter().map(|a| (&a.kind, &a.payload)).collect::<Vec<_>>()
    );
    assert!(!workspace.path().join("big.txt").exists(), "the big file was taken back");
    assert!(!workspace.path().join("probe.txt").exists());
    assert_kept_beside_the_chat(workspace.path());
    engine.shutdown().await;
}

/// A revert whose older turn no longer reverses is refused whole: the newer turn's changes stay
/// too, and the conversation is not rolled back.
#[tokio::test]
async fn a_revert_that_conflicts_changes_nothing() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-revert-conflict";
    let (mut cli, _exit) = thread_after_two_turns(&engine, &spawner, workspace.path(), thread).await;
    let before = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    edit_beside_the_chat(workspace.path());
    std::fs::write(workspace.path().join("probe.txt"), "rewritten\n").unwrap();

    engine.dispatch(revert_to(thread, 0, "revert-conflict")).await.unwrap();
    let failed = wait_for(&engine, thread, "the refused revert", |t| {
        t.activities.iter().any(|a| a.kind == "checkpoint.revert.failed" || a.kind == "checkpoint.revert.succeeded")
    })
    .await;
    let failure = failed.activities.iter().find(|a| a.kind == "checkpoint.revert.failed").expect("the revert was refused");
    assert!(
        failure.payload["detail"].as_str().unwrap().starts_with("Undo could not be applied because the workspace changed"),
        "{}",
        failure.payload["detail"]
    );
    assert_eq!(std::fs::read_to_string(workspace.path().join("probe.txt")).unwrap(), "rewritten\n");
    assert_eq!(std::fs::read_to_string(workspace.path().join("second.txt")).unwrap(), "two\n", "the newer turn stays too");
    assert_kept_beside_the_chat(workspace.path());
    assert_eq!(failed.messages.len(), before.messages.len());
    assert_eq!(failed.checkpoints.len(), before.checkpoints.len());
    let read = timeout(Duration::from_millis(300), cli.stdin.next_line()).await;
    assert!(!matches!(read, Ok(Ok(None))), "a refused revert stopped the CLI");
    assert!(!git_refs(workspace.path()).iter().any(|r| r.contains("/revert-rescue/")), "nothing was snapshotted");
    engine.shutdown().await;
}

/// An edit of the latest message takes back its turn's changes the same way, then resends.
#[tokio::test]
async fn an_edit_takes_back_only_the_chats_own_changes() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-edit-own";
    let (mut cli, exit) = thread_after_two_turns(&engine, &spawner, workspace.path(), thread).await;
    edit_beside_the_chat(workspace.path());

    engine.dispatch(edit_and_resend(thread, "msg-2", "Write the second file again")).await.unwrap();
    cli.expect_closed().await;
    let _ = exit.send(Some(0));
    let (mut resent, _exit) = ClaudeCli::spawned(&spawner).await;
    // The edit rebuilt the conversation, so the turn tells the agent of the chat before it.
    let user = resent.read_user_message().await;
    let text = user["message"]["content"][0]["text"].as_str().unwrap();
    assert!(text.starts_with("<thread_context>\n"), "{text}");
    assert!(text.contains("User:\nWrite the probe"), "the turn before the edit: {text}");
    assert!(!text.contains("Write the second file\n"), "not the edited message: {text}");
    assert!(text.ends_with("</thread_context>\n\n<latest_user_message>\nWrite the second file again\n</latest_user_message>"), "{text}");
    let told = wait_for(&engine, thread, "the row that says so", |t| context_changed(t).is_some()).await;
    let row = context_changed(&told).unwrap();
    assert_eq!(row["restartReason"], "conversation-rebuilt");
    assert_eq!(row["recapInjected"], true);
    assert_eq!(told.messages.last().unwrap().text, "Write the second file again", "the recap is not shown");
    assert!(!workspace.path().join("second.txt").exists(), "the edited turn's file was taken back");
    assert_eq!(std::fs::read_to_string(workspace.path().join("probe.txt")).unwrap(), "hi\n", "the turn before stays");
    assert_kept_beside_the_chat(workspace.path());
    engine.shutdown().await;
}

/// An edit whose turns no longer reverse is refused before the CLI is stopped: nothing changes.
#[tokio::test]
async fn an_edit_that_conflicts_changes_nothing() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-edit-conflict";
    let (mut cli, _exit) = thread_after_two_turns(&engine, &spawner, workspace.path(), thread).await;
    let before = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    edit_beside_the_chat(workspace.path());
    std::fs::write(workspace.path().join("second.txt"), "rewritten\n").unwrap();

    engine.dispatch(edit_and_resend(thread, "msg-2", "Write the second file again")).await.unwrap();
    let failed = wait_for(&engine, thread, "the refused edit", |t| {
        t.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Error)
    })
    .await;
    let detail = failed.session.as_ref().unwrap().last_error.clone().unwrap();
    assert!(detail.starts_with("Undo could not be applied because the workspace changed"), "{detail}");
    assert_eq!(std::fs::read_to_string(workspace.path().join("second.txt")).unwrap(), "rewritten\n");
    assert_eq!(std::fs::read_to_string(workspace.path().join("probe.txt")).unwrap(), "hi\n");
    assert_kept_beside_the_chat(workspace.path());
    assert_eq!(failed.messages.len(), before.messages.len());
    let read = timeout(Duration::from_millis(300), cli.stdin.next_line()).await;
    assert!(!matches!(read, Ok(Ok(None))), "a refused edit stopped the CLI");
    engine.shutdown().await;
}

#[tokio::test]
async fn threads_let_go_from_memory_read_back_and_number_on() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let (engine, _) = start(data.path(), &ScriptedSpawner::new()).await;
    let created = engine.dispatch(create_thread("thread-0", "claudeAgent", "haiku", workspace.path())).await.unwrap();
    for n in 1..=cascade_chat::orchestration::engine::MAX_IDLE_THREADS_IN_MEMORY + 8 {
        engine.dispatch(create_thread(&format!("thread-{n}"), "claudeAgent", "haiku", workspace.path())).await.unwrap();
    }
    // An unknown id is refused and leaves nothing behind.
    assert!(engine.dispatch(turn_start("thread-unknown", "msg-1", "Hello", "queue")).await.is_err());
    assert!(engine.thread(ThreadId::new("thread-unknown")).await.unwrap().is_none());
    // The first thread was let go; it is read back and its numbering carries on.
    let renamed = engine
        .dispatch(command(json!({ "type": "thread.meta.update", "commandId": "rename", "threadId": "thread-0", "title": "Renamed" })))
        .await
        .unwrap();
    assert_eq!(renamed.sequence, created.sequence + 1);
    assert_eq!(engine.thread(ThreadId::new("thread-0")).await.unwrap().unwrap().title, "Renamed");
    engine.shutdown().await;
}

// --- forks ---

fn fork_thread(thread: &str, source: &str, project: &str, provider: &str, model: &str, cwd: &Path, imported: Vec<Value>) -> ClientThreadCommand {
    command(json!({
        "type": "thread.fork.create",
        "commandId": format!("fork-{thread}"),
        "threadId": thread,
        "sourceThreadId": source,
        "projectId": project,
        "title": "Ignored: a fork is titled from its lineage",
        "modelSelection": { "provider": provider, "model": model },
        "runtimeMode": "approval-required",
        "branch": null,
        "worktreePath": cwd.to_string_lossy(),
        "importedMessages": imported,
        "createdAt": T0,
    }))
}

/// The transcript a page imports into a fork: the settled messages, under ids of their own.
fn imported_messages(thread: &OrchestrationThread) -> Vec<Value> {
    thread
        .messages
        .iter()
        .filter(|m| !m.streaming && m.role != OrchestrationMessageRole::System)
        .map(|m| {
            json!({
                "messageId": format!("fork-{}", m.id),
                "role": if m.role == OrchestrationMessageRole::User { "user" } else { "assistant" },
                "text": m.text,
                "createdAt": m.created_at,
                "updatedAt": m.updated_at,
            })
        })
        .collect()
}

/// The payload of the row that says the agent's conversation was lost and recapped.
fn context_changed(thread: &OrchestrationThread) -> Option<&Value> {
    thread.activities.iter().find(|a| a.kind == "provider.context.changed").map(|a| &a.payload)
}

fn sent_text(message: &Value) -> &str {
    message["message"]["content"][0]["text"].as_str().unwrap()
}

/// Ends `cli`'s process and waits until the engine has seen it go.
async fn end_cli(engine: &ChatEngine, thread: &str, cli: ClaudeCli, exit: tokio::sync::oneshot::Sender<Option<i32>>) {
    drop(cli);
    let _ = exit.send(Some(0));
    wait_for(engine, thread, "the CLI to end", |t| t.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Stopped)).await;
}

/// Synara d131c6ca6: a conversation whose transcript is gone is not resumed. A new one starts and
/// is told of the chat, once: by the first turn that is not a command of Claude's own, which must
/// arrive bare. Until then its cursor is not kept, so a session that ends first is followed by
/// another that starts anew and is told.
#[tokio::test]
async fn a_conversation_whose_transcript_is_gone_is_told_of_the_chat() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-gone";
    let (cli, exit) = thread_after_one_turn(&engine, &spawner, workspace.path(), thread).await;
    end_cli(&engine, thread, cli, exit).await;

    engine.dispatch(turn_start(thread, "msg-2", "/context", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("no second CLI");
    assert_eq!(arg_value(&child.spec.args, "--resume"), None, "{:?}", child.spec.args);
    let mut cli = ClaudeCli { stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout };
    assert_eq!(sent_text(&cli.read_user_message().await), "/context");
    let active = wait_for(&engine, thread, "the command to run", running).await;
    assert_eq!(context_changed(&active), None);
    end_cli(&engine, thread, cli, child.exit).await;

    engine.dispatch(turn_start(thread, "msg-3", "Go on", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("no third CLI");
    assert_eq!(arg_value(&child.spec.args, "--resume"), None, "the untold conversation is not resumed: {:?}", child.spec.args);
    let own = arg_value(&child.spec.args, "--session-id").unwrap().to_owned();
    let mut cli = ClaudeCli { stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout };
    let user = cli.read_user_message().await;
    assert!(sent_text(&user).starts_with("<thread_context>\n"), "{user}");
    assert!(sent_text(&user).contains("Write the probe"), "{user}");
    let told = wait_for(&engine, thread, "the row that says so", |t| context_changed(t).is_some()).await;
    assert_eq!(context_changed(&told).unwrap()["restartReason"], "native-resume-failed");

    // Told once: the conversation is the chat's now, and the next CLI resumes it.
    keep_transcript(data.path(), &own);
    cli.write_line(&claude_result("result-told", "success").replace(CLAUDE_SESSION, &own)).await;
    wait_for(&engine, thread, "the turn's end", turn_completed).await;
    engine.dispatch(turn_start(thread, "msg-4", "And on", "queue")).await.unwrap();
    assert_eq!(sent_text(&cli.read_user_message().await), "And on");
    end_cli(&engine, thread, cli, child.exit).await;
    engine.dispatch(turn_start(thread, "msg-5", "Once more", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("no fourth CLI");
    assert_eq!(arg_value(&child.spec.args, "--resume"), Some(own.as_str()), "{:?}", child.spec.args);
    let mut cli = ClaudeCli { stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout };
    assert_eq!(sent_text(&cli.read_user_message().await), "Once more");
    engine.shutdown().await;
}

/// A fork whose source could not be forked (its turn was running) starts a conversation of its own.
/// It does not fork the source later, once the source is idle and has gone on, even when its first
/// turn was a command, which leaves the recap for the next.
#[tokio::test]
async fn a_fork_that_started_anew_never_forks_its_source_later() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let source = "thread-busy-source";
    let (mut source_cli, _source_exit) = thread_after_one_turn(&engine, &spawner, workspace.path(), source).await;
    let done = engine.thread(ThreadId::new(source)).await.unwrap().unwrap();
    engine.dispatch(turn_start(source, "msg-2", "Keep going", "queue")).await.unwrap();
    source_cli.read_user_message().await;
    wait_for(&engine, source, "the source's second turn", running).await;

    let fork = "thread-busy-fork";
    engine
        .dispatch(fork_thread(fork, source, "project-1", "claudeAgent", "haiku", workspace.path(), imported_messages(&done)))
        .await
        .unwrap();
    engine.dispatch(turn_start(fork, "msg-f1", "/context", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the fork started no CLI");
    assert!(!child.spec.args.iter().any(|arg| arg == "--fork-session"), "the source is busy: {:?}", child.spec.args);
    let mut cli = ClaudeCli { stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout };
    assert_eq!(sent_text(&cli.read_user_message().await), "/context");
    wait_for(&engine, fork, "the command to run", running).await;
    end_cli(&engine, fork, cli, child.exit).await;
    source_cli.write_line(&claude_result("result-source", "success")).await;
    wait_for(&engine, source, "the source to be idle", turn_completed).await;
    assert!(!keep_transcripts(&engine, data.path()).await.is_empty(), "the source can be forked now");

    engine.dispatch(turn_start(fork, "msg-f2", "Go on", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the fork started no second CLI");
    assert!(!child.spec.args.iter().any(|arg| arg == "--fork-session"), "{:?}", child.spec.args);
    let mut cli = ClaudeCli { stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout };
    let user = cli.read_user_message().await;
    assert!(sent_text(&user).starts_with("<thread_context>\n"), "{user}");
    assert!(sent_text(&user).contains("Write the probe"), "{user}");
    engine.shutdown().await;
}

/// Changing the access mode restarts the CLI on the same conversation: it is resumed, not left
/// behind for one that knows nothing.
#[tokio::test]
async fn an_access_change_resumes_the_conversation() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-access";
    let (mut cli, exit) = thread_after_one_turn(&engine, &spawner, workspace.path(), thread).await;
    let conversation = keep_transcripts(&engine, data.path()).await.pop().expect("the chat's conversation");

    let mut full_access = serde_json::to_value(turn_start(thread, "msg-2", "Go on", "queue")).unwrap();
    full_access["runtimeMode"] = json!("full-access");
    engine.dispatch(command(full_access)).await.unwrap();
    cli.expect_closed().await;
    let _ = exit.send(Some(0));
    let child = timeout(WAIT, spawner.next()).await.expect("the change started no CLI");
    assert_eq!(arg_value(&child.spec.args, "--resume"), Some(conversation.as_str()), "{:?}", child.spec.args);
    let mut cli = ClaudeCli { stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout };
    assert_eq!(sent_text(&cli.read_user_message().await), "Go on");
    engine.shutdown().await;
}

/// A chat's CLI left alone is stopped, as Stop does, while one that is read stays; the next message resumes the same
/// conversation.
#[tokio::test]
async fn an_idle_chats_cli_is_stopped_and_its_next_message_resumes_it() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-idle";
    let (mut cli, exit) = thread_after_one_turn(&engine, &spawner, workspace.path(), thread).await;
    let conversation = keep_transcripts(&engine, data.path()).await.pop().expect("the chat's conversation");

    engine.stop_idle_sessions_after(Duration::from_millis(400));
    // Read as a device with it open does: kept.
    for _ in 0..8 {
        tokio::time::sleep(Duration::from_millis(100)).await;
        engine.thread_sequence(ThreadId::new(thread)).await.unwrap();
    }
    let kept = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    assert_ne!(kept.session.unwrap().status, OrchestrationSessionStatus::Stopped, "stopped while it was read");

    // Left alone: stopped.
    cli.expect_closed().await;
    let _ = exit.send(Some(0));
    wait_for(&engine, thread, "the stopped session", |t| {
        t.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Stopped)
    })
    .await;

    engine.dispatch(turn_start(thread, "msg-2", "Go on", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the next message started no CLI");
    assert_eq!(arg_value(&child.spec.args, "--resume"), Some(conversation.as_str()), "{:?}", child.spec.args);
    let mut cli = ClaudeCli { stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout };
    assert_eq!(sent_text(&cli.read_user_message().await), "Go on");
    engine.shutdown().await;
}

/// A message edited while its turn runs, before any reply, is sent once more and no more, though
/// the first send may not have come back yet; and it is not tied to the turn the edit ended, so
/// once answered it can be edited again.
#[tokio::test]
async fn a_message_edited_while_its_turn_runs_is_sent_once_and_can_be_edited_again() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    git_init(workspace.path());
    // At once, with the first send still on its way back, and with it long since back.
    for (thread, wait) in [("thread-edit-at-once", 0), ("thread-edit-later", 700)] {
        engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
        engine.dispatch(turn_start(thread, "msg-1", "Write the prboe", "queue")).await.unwrap();
        let (mut cli, exit) = ClaudeCli::spawned(&spawner).await;
        cli.read_user_message().await;
        wait_for(&engine, thread, "the turn to run", running).await;
        tokio::time::sleep(Duration::from_millis(wait)).await;
        engine.dispatch(edit_and_resend(thread, "msg-1", "Write the probe")).await.unwrap();
        cli.expect_closed().await;
        let _ = exit.send(Some(0));

        let (mut resent, _exit) = ClaudeCli::spawned(&spawner).await;
        assert_eq!(sent_text(&resent.read_user_message().await), "Write the probe");
        write_claude_turn(&engine, &mut resent, thread).await;
        wait_for(&engine, thread, "the turn's end", turn_completed).await;
        let again = timeout(Duration::from_millis(500), resent.read_user_message()).await;
        assert!(again.is_err(), "sent twice ({thread}): {again:?}");
        engine.dispatch(edit_and_resend(thread, "msg-1", "Write the probe again")).await.unwrap_or_else(|error| panic!("{thread}: {error}"));
        let (mut last, _exit) = ClaudeCli::spawned(&spawner).await;
        assert_eq!(sent_text(&last.read_user_message().await), "Write the probe again");
    }
    engine.shutdown().await;
}

/// A first message the agent never got is no history: the next one starts the conversation as a
/// first message does, with no recap and nothing said to be lost.
#[tokio::test]
async fn a_chat_whose_agent_never_started_has_no_history_to_lose() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-never-started";
    engine.dispatch(create_thread(thread, "codex", "gpt-6-astra", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Hello", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the chat started no CLI");
    let mut cli = CodexCli { from_engine: BufReader::new(child.stdin).lines(), to_engine: child.stdout };
    let initialize = cli.expect_request("initialize").await;
    cli.write(&json!({ "id": initialize["id"], "error": { "code": -32000, "message": "not today" } })).await;
    wait_for(&engine, thread, "the failed start", |t| t.activities.iter().any(|a| a.kind == "provider.turn.start.failed")).await;
    drop(cli);
    let _ = child.exit.send(Some(1));

    engine.dispatch(turn_start(thread, "msg-2", "Hello again", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("no second CLI");
    let mut cli = CodexCli { from_engine: BufReader::new(child.stdin).lines(), to_engine: child.stdout };
    let initialize = cli.expect_request("initialize").await;
    cli.write(&json!({ "id": initialize["id"], "result": {} })).await;
    let open = cli.expect_request("thread/start").await;
    cli.write(&json!({ "id": open["id"], "result": { "thread": { "id": "chat-codex-thread" }, "model": "gpt-6-astra" } })).await;
    let turn = cli.expect_request("turn/start").await;
    assert!(!turn.to_string().contains("thread_context"), "{turn}");
    engine.shutdown().await;
}

/// Synara 52bb44f93: a turn that failed before the agent said anything can still be edited and
/// sent again.
#[tokio::test]
async fn a_message_whose_turn_failed_before_any_reply_can_be_edited() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-silent";
    git_init(workspace.path());
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Write the probe", "queue")).await.unwrap();
    let (mut cli, exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    wait_for(&engine, thread, "the turn to run", running).await;
    cli.write_line(&claude_result("result-failed", "error_during_execution")).await;
    let failed = wait_for(&engine, thread, "the failed turn to be named by its message", |t| {
        let turn = t.latest_turn.as_ref().filter(|turn| turn.state == OrchestrationLatestTurnState::Error);
        turn.is_some_and(|turn| t.messages.iter().any(|m| m.turn_id.as_ref() == Some(&turn.turn_id)))
    })
    .await;
    assert_eq!(failed.messages.len(), 1, "{:#?}", failed.messages);

    engine.dispatch(edit_and_resend(thread, "msg-1", "Write the probe, please")).await.unwrap();
    cli.expect_closed().await;
    let _ = exit.send(Some(0));
    let (mut resent, _exit) = ClaudeCli::spawned(&spawner).await;
    assert_eq!(sent_text(&resent.read_user_message().await), "Write the probe, please", "nothing came before it to tell");
    engine.shutdown().await;
}

fn arg_value<'a>(args: &'a [String], flag: &str) -> Option<&'a str> {
    args.iter().find_map(|arg| arg.strip_prefix(flag)?.strip_prefix('='))
}

#[tokio::test]
async fn a_claude_fork_resumes_the_source_conversation_under_a_session_of_its_own() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let source = "thread-fork-source";
    engine.dispatch(create_thread(source, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(source, "msg-1", "Write the probe", "queue")).await.unwrap();
    let source_child = timeout(WAIT, spawner.next()).await.expect("the engine started no CLI");
    // The CLI keeps the session id it is started with; the recording's is replaced by it.
    let source_session = arg_value(&source_child.spec.args, "--session-id").unwrap().to_owned();
    let mut cli = ClaudeCli { stdin: BufReader::new(source_child.stdin).lines(), stdout: source_child.stdout };
    cli.read_user_message().await;
    write_claude_turn_as(&engine, &mut cli, source, &source_session).await;
    keep_transcript(data.path(), &source_session);
    let done = wait_for(&engine, source, "the turn's end", turn_completed).await;

    // The fork is a new thread of the same project and folder that names its source, titled in
    // the source's lineage, with the source's transcript imported.
    let imported = imported_messages(&done);
    let fork = "thread-fork";
    engine
        .dispatch(fork_thread(fork, source, "project-1", "claudeAgent", "haiku", workspace.path(), imported.clone()))
        .await
        .unwrap();
    let forked = engine.thread(ThreadId::new(fork)).await.unwrap().unwrap();
    assert_eq!(forked.fork_source_thread_id.as_ref().map(|id| id.as_str()), Some(source));
    assert_eq!(forked.project_id.as_str(), "project-1");
    assert_eq!(forked.worktree_path.as_deref(), Some(workspace.path().to_str().unwrap()));
    assert_eq!(forked.title, format!("{} (2)", done.title));
    assert_eq!(forked.messages.len(), imported.len());
    assert!(forked.messages.iter().all(|m| m.source == OrchestrationMessageSource::ForkImport && m.turn_id.is_none()));
    assert!(forked.session.is_none(), "a fork starts no CLI until its first turn");
    // The next fork of the lineage numbers on; a fork must stay in its source's project.
    engine.dispatch(fork_thread("thread-fork-2", fork, "project-1", "claudeAgent", "haiku", workspace.path(), vec![])).await.unwrap();
    assert_eq!(engine.thread(ThreadId::new("thread-fork-2")).await.unwrap().unwrap().title, format!("{} (3)", done.title));
    let refused = engine
        .dispatch(fork_thread("thread-fork-x", source, "project-2", "claudeAgent", "haiku", workspace.path(), vec![]))
        .await
        .unwrap_err();
    assert!(matches!(&refused, ChatError::Invalid(detail) if detail == &format!("Source thread '{source}' belongs to a different project.")), "{refused}");
    let missing = engine
        .dispatch(fork_thread("thread-fork-y", "thread-none", "project-1", "claudeAgent", "haiku", workspace.path(), vec![]))
        .await
        .unwrap_err();
    assert!(matches!(missing, ChatError::Invalid(_)));
    assert!(engine.thread(ThreadId::new("thread-fork-x")).await.unwrap().is_none());
    // A fork into a new worktree (Synara's "Fork Into New Worktree": worktree mode, no path yet)
    // is refused: nothing here makes the worktree.
    let mut into_worktree = serde_json::to_value(fork_thread("thread-fork-w", source, "project-1", "claudeAgent", "haiku", workspace.path(), vec![])).unwrap();
    into_worktree["envMode"] = json!("worktree");
    into_worktree["worktreePath"] = Value::Null;
    let refused = engine.dispatch(command(into_worktree)).await.unwrap_err();
    assert!(
        matches!(&refused, ChatError::Invalid(detail) if detail.contains("cannot be forked into a new worktree")),
        "{refused}"
    );
    assert!(engine.thread(ThreadId::new("thread-fork-w")).await.unwrap().is_none());

    // Its first turn forks the source's conversation: the CLI resumes the source's session with
    // `--fork-session` under a new session id of the fork's own.
    engine.dispatch(turn_start(fork, "msg-f1", "And again", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the fork started no CLI");
    let args = child.spec.args.clone();
    assert_eq!(arg_value(&args, "--resume"), Some(source_session.as_str()), "{args:?}");
    assert!(args.iter().any(|arg| arg == "--fork-session"), "{args:?}");
    assert_eq!(arg_value(&args, "--resume-session-at"), None, "{args:?}");
    let fork_session = arg_value(&args, "--session-id").expect("a session id of the fork's own").to_owned();
    assert_ne!(fork_session, source_session);
    assert_eq!(child.spec.cwd.as_deref(), Some(workspace.path()));
    let mut fork_cli = ClaudeCli { stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout };
    let user = fork_cli.read_user_message().await;
    assert_eq!(user["message"]["content"][0]["text"], "And again");
    write_claude_turn_as(&engine, &mut fork_cli, fork, &fork_session).await;
    keep_transcript(data.path(), &fork_session);
    wait_for(&engine, fork, "the fork's turn", |t| turn_completed(t) && t.messages.len() > imported.len() + 1).await;
    // The source is untouched by its fork.
    assert_eq!(engine.thread(ThreadId::new(source)).await.unwrap().unwrap().messages, done.messages);

    // Once the fork has a conversation of its own, its next CLI resumes that one, unforked.
    drop(fork_cli);
    let _ = child.exit.send(Some(0));
    wait_for(&engine, fork, "the fork's CLI to end", |t| {
        t.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Stopped)
    })
    .await;
    engine.dispatch(turn_start(fork, "msg-f2", "Once more", "queue")).await.unwrap();
    let again = timeout(WAIT, spawner.next()).await.expect("the fork started no second CLI");
    assert_eq!(arg_value(&again.spec.args, "--resume"), Some(fork_session.as_str()), "{:?}", again.spec.args);
    assert!(!again.spec.args.iter().any(|arg| arg == "--fork-session"));
    engine.shutdown().await;
}

/// A fork forks its source once: when its own first session binds. A revert that takes the fork
/// back to before its first turn clears its conversation, but not that: its next session, even
/// after a restart, starts a conversation of its own rather than forking the source again.
#[tokio::test]
async fn a_fork_reverted_to_its_start_does_not_fork_its_source_again() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let source = "thread-fork-revert-source";
    let (_source_cli, _source_exit) = thread_after_one_turn(&engine, &spawner, workspace.path(), source).await;
    keep_transcripts(&engine, data.path()).await;
    let done = engine.thread(ThreadId::new(source)).await.unwrap().unwrap();

    let fork = "thread-fork-revert";
    let imported = imported_messages(&done);
    engine
        .dispatch(fork_thread(fork, source, "project-1", "claudeAgent", "haiku", workspace.path(), imported.clone()))
        .await
        .unwrap();
    engine.dispatch(turn_start(fork, "msg-f1", "And again", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the fork started no CLI");
    assert!(child.spec.args.iter().any(|arg| arg == "--fork-session"), "{:?}", child.spec.args);
    let source_cursor = arg_value(&child.spec.args, "--resume").expect("the source's conversation").to_owned();
    let fork_session = arg_value(&child.spec.args, "--session-id").unwrap().to_owned();
    let mut fork_cli = ClaudeCli { stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout };
    fork_cli.read_user_message().await;
    write_claude_turn_as(&engine, &mut fork_cli, fork, &fork_session).await;
    wait_for(&engine, fork, "the fork's checkpoint", |t| {
        turn_completed(t) && t.checkpoints.iter().any(|c| c.checkpoint_turn_count == 1)
    })
    .await;

    // Back to before the fork's first turn: its conversation is forgotten and its CLI stopped.
    engine
        .dispatch(command(json!({
            "type": "thread.checkpoint.revert",
            "commandId": "revert-fork",
            "threadId": fork,
            "turnCount": 0,
            "createdAt": T0,
        })))
        .await
        .unwrap();
    let reverted = wait_for(&engine, fork, "the revert", |t| {
        t.activities.iter().any(|a| a.kind == "checkpoint.revert.succeeded" || a.kind == "checkpoint.revert.failed")
    })
    .await;
    assert!(
        reverted.activities.iter().any(|a| a.kind == "checkpoint.revert.succeeded"),
        "{:#?}",
        reverted.activities.iter().map(|a| (&a.kind, &a.payload)).collect::<Vec<_>>()
    );
    fork_cli.expect_closed().await;
    let _ = child.exit.send(Some(0));
    engine.shutdown().await;

    // A new engine on the same data: the fork still knows it was bound.
    let (engine, _) = start(data.path(), &spawner).await;
    engine.dispatch(turn_start(fork, "msg-f2", "Once more", "queue")).await.unwrap();
    let again = timeout(WAIT, spawner.next()).await.expect("the fork started no second CLI");
    let args = &again.spec.args;
    assert!(!args.iter().any(|arg| arg == "--fork-session"), "{args:?}");
    assert_ne!(arg_value(args, "--resume"), Some(source_cursor.as_str()), "{args:?}");
    assert_eq!(arg_value(args, "--resume"), None, "a conversation of its own, started anew: {args:?}");
    engine.shutdown().await;
}

#[tokio::test]
async fn a_codex_fork_opens_its_thread_with_thread_fork() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let source = "thread-codex-source";
    engine.dispatch(create_thread(source, "codex", "gpt-6-astra", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(source, "msg-1", "Run the shell command `echo hi > codex.txt`, then reply with one word.", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the engine started no CLI");
    let cli = CodexCli { from_engine: BufReader::new(child.stdin).lines(), to_engine: child.stdout };
    let script = tokio::spawn(cli.play(child.exit));
    let request_id = pending_approval(&wait_for(&engine, source, "the approval", |t| pending_approval(t).is_some()).await).unwrap();
    engine.dispatch(approve(source, &request_id)).await.unwrap();
    let done = wait_for(&engine, source, "the turn's end", turn_completed).await;

    let fork = "thread-codex-fork";
    engine
        .dispatch(fork_thread(fork, source, "project-1", "codex", "gpt-6-astra", workspace.path(), imported_messages(&done)))
        .await
        .unwrap();
    engine.dispatch(turn_start(fork, "msg-f1", "Now say two words.", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the fork started no CLI");
    assert_eq!(child.spec.program, "codex");
    let mut cli = CodexCli { from_engine: BufReader::new(child.stdin).lines(), to_engine: child.stdout };
    let initialize = cli.expect_request("initialize").await;
    let recorded: Value = serde_json::from_str(CODEX_FIXTURE.lines().find(|l| l.starts_with("{\"id\":1,")).unwrap()).unwrap();
    cli.write(&json!({ "id": initialize["id"], "result": recorded["result"] })).await;
    // The source's Codex thread is forked, not resumed or started anew.
    let open = cli.expect_request("thread/fork").await;
    assert_eq!(open["params"]["threadId"], "01a10cd4-2005-7d13-9f55-5688b88f0ee2");
    assert_eq!(open["params"]["excludeTurns"], true);
    cli.write(&json!({ "id": open["id"], "result": { "thread": { "id": "fork-codex-thread" }, "model": "gpt-6-astra" } })).await;
    let turn = cli.expect_request("turn/start").await;
    assert_eq!(turn["params"]["threadId"], "fork-codex-thread");
    engine.shutdown().await;
    let _ = timeout(WAIT, script).await;
}

#[tokio::test]
async fn a_codex_turn_with_a_review_target_runs_a_native_review() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-codex-review";
    engine.dispatch(create_thread(thread, "codex", "gpt-6-astra", workspace.path())).await.unwrap();
    // The page's /review: a turn whose message names the review and carries its target.
    let mut review = serde_json::to_value(turn_start(thread, "msg-r1", "Review current changes", "queue")).unwrap();
    review["reviewTarget"] = json!({ "type": "uncommittedChanges" });
    engine.dispatch(command(review)).await.unwrap();

    let child = timeout(WAIT, spawner.next()).await.expect("the engine started no CLI");
    let mut cli = CodexCli { from_engine: BufReader::new(child.stdin).lines(), to_engine: child.stdout };
    let recorded = |id: i64| -> Value {
        serde_json::from_str(CODEX_FIXTURE.lines().find(|l| l.starts_with(&format!("{{\"id\":{id},"))).unwrap()).unwrap()
    };
    let initialize = cli.expect_request("initialize").await;
    cli.write(&json!({ "id": initialize["id"], "result": recorded(1)["result"] })).await;
    let open = cli.expect_request("thread/start").await;
    cli.write(&json!({ "id": open["id"], "result": recorded(2)["result"] })).await;
    let provider_thread = recorded(2)["result"]["thread"]["id"].clone();
    // A review, not a message: `review/start` inline on the session's thread.
    let start = cli.expect_request("review/start").await;
    assert_eq!(start["params"]["threadId"], provider_thread);
    assert_eq!(start["params"]["delivery"], "inline");
    assert_eq!(start["params"]["target"], json!({ "type": "uncommittedChanges" }));
    // As codex 0.160 runs a review (recorded live): the review's turn, an inner turn that starts
    // and never completes, every item routed to the review's turn, the result as
    // `exitedReviewMode`, then an agent message repeating it, then the review's turn completes.
    let turn = "review-turn-1";
    cli.write(&json!({ "id": start["id"], "result": { "turn": { "id": turn, "items": [], "status": "inProgress" } } })).await;
    cli.write(&json!({ "method": "item/started", "params": { "threadId": provider_thread, "turnId": turn, "item": { "type": "enteredReviewMode", "id": "entered-1", "review": "current changes" } } })).await;
    cli.write(&json!({ "method": "turn/started", "params": { "threadId": provider_thread, "turn": { "id": "inner-turn", "status": "inProgress" } } })).await;
    wait_for(&engine, thread, "the review to run", running).await;
    let findings = "No issues found in the uncommitted changes.";
    cli.write(&json!({ "method": "item/completed", "params": { "threadId": provider_thread, "turnId": turn, "item": { "type": "exitedReviewMode", "id": "exited-1", "review": findings } } })).await;
    let echo = json!({ "type": "agentMessage", "id": "msg-echo", "text": findings, "phase": "final_answer" });
    cli.write(&json!({ "method": "item/started", "params": { "threadId": provider_thread, "turnId": turn, "item": echo } })).await;
    cli.write(&json!({ "method": "item/agentMessage/delta", "params": { "threadId": provider_thread, "turnId": turn, "itemId": "msg-echo", "delta": findings } })).await;
    cli.write(&json!({ "method": "item/completed", "params": { "threadId": provider_thread, "turnId": turn, "item": echo } })).await;
    let done = wait_for(&engine, thread, "the review's end", turn_completed).await;
    cli.write(&json!({ "method": "turn/completed", "params": { "threadId": provider_thread, "turn": { "id": turn, "status": "completed" } } })).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    let done = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap_or(done);
    let answers: Vec<_> = done.messages.iter().filter(|m| m.role == OrchestrationMessageRole::Assistant).collect();
    assert_eq!(answers.len(), 1, "the review is drawn once: {answers:#?}");
    assert!(answers[0].text.contains(findings));
    assert_eq!(answers[0].turn_id.as_ref().map(|t| t.as_str()), Some(turn));
    assert_eq!(done.latest_turn.as_ref().map(|t| t.turn_id.as_str()), Some(turn));
    engine.shutdown().await;
}

// --- diffs, shells and attachments ---

/// A running Codex turn's diff is the cumulative patch Codex streamed for it, read against the
/// turn's start, not today's folder; each revision is a placeholder of its own (99b090d91,
/// 94407ef8e).
#[tokio::test]
async fn a_running_codex_turn_serves_its_streamed_patch_as_its_diff() {
    use cascade_chat::contracts::orchestration::OrchestrationGetTurnDiffInput;
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    git_init(workspace.path());
    std::fs::write(workspace.path().join("README.md"), "hello\n").unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-codex-live-diff";
    engine.dispatch(create_thread(thread, "codex", "gpt-6-astra", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Edit the README", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the engine started no CLI");
    let mut cli = CodexCli { from_engine: BufReader::new(child.stdin).lines(), to_engine: child.stdout };
    let recorded = |id: i64| -> Value {
        serde_json::from_str(CODEX_FIXTURE.lines().find(|l| l.starts_with(&format!("{{\"id\":{id},"))).unwrap()).unwrap()
    };
    let initialize = cli.expect_request("initialize").await;
    cli.write(&json!({ "id": initialize["id"], "result": recorded(1)["result"] })).await;
    let open = cli.expect_request("thread/start").await;
    cli.write(&json!({ "id": open["id"], "result": recorded(2)["result"] })).await;
    let provider_thread = recorded(2)["result"]["thread"]["id"].clone();
    let start = cli.expect_request("turn/start").await;
    let turn = "turn-live";
    cli.write(&json!({ "id": start["id"], "result": { "turn": { "id": turn, "items": [], "status": "inProgress" } } })).await;
    cli.write(&json!({ "method": "turn/started", "params": { "threadId": provider_thread, "turn": { "id": turn, "status": "inProgress" } } })).await;
    wait_for(&engine, thread, "the turn to run", running).await;
    let input = OrchestrationGetTurnDiffInput {
        thread_id: ThreadId::new(thread),
        from_turn_count: 0,
        to_turn_count: 1,
        ignore_whitespace: Some(false),
    };

    let patch = |line: &str| format!("diff --git a/README.md b/README.md\n--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-hello\n+{line}\n");
    let mut refs = Vec::new();
    for line in ["hello live", "hello again"] {
        cli.write(&json!({ "method": "turn/diff/updated", "params": { "threadId": provider_thread, "turnId": turn, "diff": patch(line) } })).await;
        let placeholder = wait_for(&engine, thread, "the live revision", |t| {
            t.checkpoints.iter().any(|c| c.checkpoint_ref.as_str().starts_with("provider-diff:") && !refs.contains(&c.checkpoint_ref))
        })
        .await;
        refs.push(placeholder.checkpoints[0].checkpoint_ref.clone());
        let diff = engine.turn_diff(input.clone()).await.unwrap();
        assert!(diff.diff.contains(&format!("+{line}")), "{}", diff.diff);
        assert!(diff.diff.contains("diff --git a/README.md b/README.md"), "{}", diff.diff);
    }
    assert_ne!(refs[0], refs[1], "each revision is a ref of its own");
    assert_eq!(std::fs::read_to_string(workspace.path().join("README.md")).unwrap(), "hello\n", "read from the patch, not the folder");
    engine.shutdown().await;
}

#[tokio::test]
async fn turn_and_thread_diffs_come_from_the_checkpoint_refs() {
    use cascade_chat::{
        checkpointing::diff_query::CheckpointDiffError,
        contracts::orchestration::{OrchestrationGetFullThreadDiffInput, OrchestrationGetTurnDiffInput},
    };
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-diff";
    let (_cli, _exit) = thread_after_one_turn(&engine, &spawner, workspace.path(), thread).await;
    let turn = |from, to| OrchestrationGetTurnDiffInput {
        thread_id: ThreadId::new(thread),
        from_turn_count: from,
        to_turn_count: to,
        ignore_whitespace: None,
    };

    let diff = engine.turn_diff(turn(0, 1)).await.unwrap();
    assert_eq!((diff.from_turn_count, diff.to_turn_count), (0, 1));
    assert!(diff.diff.contains("diff --git a/probe.txt b/probe.txt"), "{}", diff.diff);
    assert!(diff.diff.contains("+hi"), "{}", diff.diff);
    assert!(!diff.diff.contains("README.md"), "the baseline already had it: {}", diff.diff);
    let full = engine
        .full_thread_diff(OrchestrationGetFullThreadDiffInput { thread_id: ThreadId::new(thread), to_turn_count: 1, ignore_whitespace: Some(false) })
        .await
        .unwrap();
    assert_eq!(full.diff, diff.diff);
    assert_eq!(serde_json::to_value(&full).unwrap()["fromTurnCount"], 0);

    assert_eq!(engine.turn_diff(turn(1, 1)).await.unwrap().diff, "");
    assert!(matches!(
        engine.turn_diff(turn(0, 2)).await,
        Err(CheckpointDiffError::Unavailable { turn_count: 2, ref detail }) if detail == "Turn diff range exceeds current turn count: requested 2, current 1."
    ));
    assert!(matches!(engine.turn_diff(turn(1, 0)).await, Err(CheckpointDiffError::Invariant(_))));
    let missing = OrchestrationGetTurnDiffInput { thread_id: ThreadId::new("thread-none"), ..turn(0, 1) };
    assert_eq!(engine.turn_diff(missing).await, Err(CheckpointDiffError::Invariant("Thread 'thread-none' not found.".into())));
    engine.shutdown().await;
}

#[tokio::test]
async fn the_shell_snapshot_lists_every_thread() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let (engine, _) = start(data.path(), &ScriptedSpawner::new()).await;
    let first = engine.dispatch(create_thread("thread-a", "claudeAgent", "haiku", workspace.path())).await.unwrap();
    let second = engine.dispatch(create_thread("thread-b", "codex", "gpt-6-astra", workspace.path())).await.unwrap();
    let snapshot = engine.shell_snapshot().await.unwrap();
    let ids: Vec<&str> = snapshot.threads.iter().map(|t| t.id.as_str()).collect();
    assert_eq!(ids.len(), 2);
    assert!(ids.contains(&"thread-a") && ids.contains(&"thread-b"));
    assert_eq!(snapshot.snapshot_sequence, first.sequence + second.sequence);
    let wire = serde_json::to_value(&snapshot).unwrap();
    assert_eq!(wire["spaces"], json!([]));
    assert_eq!(wire["projects"], json!([]));
    assert!(wire["updatedAt"].is_string());
    engine.shutdown().await;

    // After a restart nothing is in memory: every sequence comes from the store, in one read.
    let (engine, _) = start(data.path(), &ScriptedSpawner::new()).await;
    let third = engine.dispatch(create_thread("thread-c", "claudeAgent", "haiku", workspace.path())).await.unwrap();
    let snapshot = engine.shell_snapshot().await.unwrap();
    assert_eq!(snapshot.threads.len(), 3);
    assert_eq!(snapshot.snapshot_sequence, first.sequence + second.sequence + third.sequence);
    engine.shutdown().await;
}

#[tokio::test]
async fn a_saved_attachment_is_read_back_by_its_id_alone() {
    let data = tempfile::tempdir().unwrap();
    let (engine, _) = start(data.path(), &ScriptedSpawner::new()).await;
    let saved = engine
        .save_attachment(ThreadId::new("Thread One"), "shot.png".into(), "image/png".into(), b"\x89PNG".to_vec())
        .await
        .unwrap();
    let id = serde_json::to_value(&saved).unwrap()["id"].as_str().unwrap().to_owned();
    assert!(id.starts_with("thread-one-"), "{id}");
    let (path, bytes) = engine.read_attachment(id.clone()).await.unwrap().unwrap();
    assert_eq!(bytes, b"\x89PNG");
    assert_eq!(path.extension().unwrap(), "png");
    std::fs::write(data.path().join("secret.txt"), "no").unwrap();
    for refused in ["../secret", "secret", &format!("{id}.png"), &format!("../attachments/{id}"), ""] {
        assert!(engine.read_attachment(refused.to_owned()).await.unwrap().is_none(), "{refused}");
    }
    engine.shutdown().await;
}

/// A native review with an attachment is refused before its message is accepted; the saved file
/// stays, and the same draft goes as an ordinary message (16aee33e5).
#[tokio::test]
async fn a_native_review_with_an_attachment_is_refused_before_its_message() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-review-image";
    engine.dispatch(create_thread(thread, "codex", "gpt-6-astra", workspace.path())).await.unwrap();
    let saved = engine
        .save_attachment(ThreadId::new(thread), "shot.png".into(), "image/png".into(), b"\x89PNG".to_vec())
        .await
        .unwrap();
    let id = serde_json::to_value(&saved).unwrap()["id"].as_str().unwrap().to_owned();
    let send = |review: bool| {
        let mut value = serde_json::to_value(turn_start(thread, "msg-review", "Review using this screenshot", "queue")).unwrap();
        value["message"]["attachments"] = serde_json::to_value([&saved]).unwrap();
        if review {
            value["reviewTarget"] = json!({ "type": "uncommittedChanges" });
        }
        command(value)
    };

    let refused = engine.dispatch(send(true)).await;
    assert!(
        matches!(&refused, Err(ChatError::Invalid(detail)) if detail.contains("Native code reviews do not support attachments")),
        "{refused:?}"
    );
    let before = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    assert!(before.messages.is_empty());
    assert!(before.session.is_none(), "nothing was started");
    assert!(timeout(Duration::from_millis(200), spawner.next()).await.is_err(), "no CLI was spawned");
    assert_eq!(engine.read_attachment(id.clone()).await.unwrap().unwrap().1, b"\x89PNG");

    engine.dispatch(send(false)).await.unwrap();
    let after = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    assert_eq!(after.messages.len(), 1);
    assert_eq!(after.messages[0].attachments.as_ref().map(Vec::len), Some(1));
    engine.shutdown().await;
}

#[tokio::test]
async fn a_claude_subagent_gets_a_read_only_child_thread() {
    const SUBAGENT_FIXTURE: &str = include_str!("fixtures/claude-turn-with-subagent.jsonl");
    const AGENT: &str = "toolu_01UURA7ASnZqors4Psep6oL5";
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, published) = start(data.path(), &spawner).await;
    let thread = "thread-parent";
    let child = format!("subagent:{thread}:{AGENT}");

    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Use the Agent tool to list the files", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    let lines: Vec<&str> = SUBAGENT_FIXTURE.lines().filter(|l| !l.trim().is_empty()).collect();
    let approval = lines.iter().position(|l| l.contains("\"can_use_tool\"")).unwrap();
    cli.write_lines(&lines[..=approval]).await;

    // The subagent's Bash approval waits on the parent, where the person answers it.
    let request_id = pending_approval(&wait_for(&engine, thread, "the approval", |t| pending_approval(t).is_some()).await).unwrap();
    let running_child = wait_for(&engine, &child, "the child to run", running).await;
    assert_eq!(pending_approval(&running_child), None);
    engine.dispatch(approve(thread, &request_id)).await.unwrap();
    cli.read_until("the approval response", |v| v["type"] == "control_response").await;
    cli.write_lines(&lines[approval + 1..]).await;
    let parent = wait_for(&engine, thread, "the parent's turn", turn_completed).await;

    // The child: made from the Task tool, linked to its parent, holding the subagent's work.
    let done = wait_for(&engine, &child, "the child's turn", |t| {
        t.latest_turn.as_ref().is_some_and(|turn| turn.state == OrchestrationLatestTurnState::Completed)
    })
    .await;
    assert_eq!(done.parent_thread_id.as_ref().map(ThreadId::as_str), Some(thread));
    assert_eq!(done.project_id, parent.project_id);
    assert_eq!(done.subagent_nickname.as_deref(), Some("List files in current directory"));
    assert_eq!(done.subagent_role.as_deref(), Some("general-purpose"));
    assert_eq!(done.title, "List files in current directory [general-purpose]");
    assert_eq!(serde_json::to_value(done.creation_source).unwrap(), "provider_native");
    assert_eq!(done.worktree_path, parent.worktree_path);
    // The model the subagent ran on (its own assistant messages), not the parent's (1b4252570);
    // the parent keeps the person's selection.
    let model = |t: &OrchestrationThread| serde_json::to_value(&t.model_selection).unwrap();
    assert_eq!(model(&done)["model"], "claude-sonnet-5-5");
    assert_eq!(model(&done)["provider"], "claudeAgent");
    assert_eq!(model(&parent)["model"], "haiku");
    let child_text: Vec<&str> = done
        .messages
        .iter()
        .filter(|m| m.role == OrchestrationMessageRole::Assistant)
        .map(|m| m.text.as_str())
        .collect();
    assert_eq!(child_text.len(), 1, "{child_text:?}");
    assert!(child_text[0].contains("a.txt"), "{child_text:?}");
    assert!(
        done.activities.iter().any(|a| a.kind == "tool.completed" && a.payload["itemType"] == "command_execution"),
        "{:?}",
        done.activities.iter().map(|a| &a.kind).collect::<Vec<_>>()
    );

    // The parent keeps the Task tool as one row naming the child, and only its own words.
    let parent_text: Vec<&str> =
        parent.messages.iter().filter(|m| m.role == OrchestrationMessageRole::Assistant).map(|m| m.text.as_str()).collect();
    assert_eq!(parent_text.len(), 1, "{parent_text:?}");
    assert!(parent_text[0].starts_with("The directory contains five files"));
    let collab = parent
        .activities
        .iter()
        .find(|a| a.kind == "tool.completed" && a.payload["itemType"] == "collab_agent_tool_call")
        .expect("the Task tool's row");
    assert_eq!(collab.payload["data"]["receiverThreadId"], AGENT);
    assert!(!parent.activities.iter().any(|a| a.payload["itemType"] == "command_execution"));

    // Lists see it with its parent, and the app hears of it.
    let shells = engine.shells(None).await.unwrap();
    let listed = shells.iter().find(|s| s.id.as_str() == child).expect("the child is listed");
    assert_eq!(listed.parent_thread_id.as_ref().map(ThreadId::as_str), Some(thread));
    assert!(published.lock().unwrap().iter().any(|e| matches!(e, ChatEngineEvent::Shell { shell } if shell.id.as_str() == child)));

    // Nothing is sent from the child: it follows its parent's agent.
    let refused = engine.dispatch(turn_start(&child, "msg-2", "hello", "queue")).await;
    assert!(matches!(refused, Err(ChatError::Invalid(_))), "{refused:?}");

    // Archiving, restoring and deleting the parent take the child along.
    engine
        .dispatch(command(json!({ "type": "thread.archive", "commandId": "archive", "threadId": thread })))
        .await
        .unwrap();
    assert!(engine.thread(ThreadId::new(child.clone())).await.unwrap().unwrap().archived_at.is_some());
    engine
        .dispatch(command(json!({ "type": "thread.unarchive", "commandId": "unarchive", "threadId": thread })))
        .await
        .unwrap();
    assert!(engine.thread(ThreadId::new(child.clone())).await.unwrap().unwrap().archived_at.is_none());
    engine.dispatch(command(json!({ "type": "thread.delete", "commandId": "delete", "threadId": thread }))).await.unwrap();
    assert!(engine.thread(ThreadId::new(child.clone())).await.unwrap().is_none());
    engine.shutdown().await;
}

const SUBAGENT_FIXTURE: &str = include_str!("fixtures/claude-turn-with-subagent.jsonl");
const SUBAGENT_TOOL: &str = "toolu_01UURA7ASnZqors4Psep6oL5";

#[tokio::test]
async fn a_running_subagent_thread_is_settled_when_the_engine_starts_again() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-parent-restart";
    let child = format!("subagent:{thread}:{SUBAGENT_TOOL}");
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Use the Agent tool to list the files", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    let lines: Vec<&str> = SUBAGENT_FIXTURE.lines().filter(|l| !l.trim().is_empty()).collect();
    let approval = lines.iter().position(|l| l.contains("\"can_use_tool\"")).unwrap();
    cli.write_lines(&lines[..=approval]).await;
    wait_for(&engine, &child, "the child to run", running).await;
    engine.shutdown().await;

    // The app quit mid-subagent: the child is saved running, and is settled with its parent.
    let (reopened, _) = start(data.path(), &ScriptedSpawner::new()).await;
    let after = reopened.thread(ThreadId::new(child.clone())).await.unwrap().unwrap();
    let session = after.session.clone().unwrap();
    assert_eq!(session.status, OrchestrationSessionStatus::Stopped);
    assert_eq!(session.active_turn_id, None);
    assert_eq!(after.latest_turn.unwrap().state, OrchestrationLatestTurnState::Interrupted);
    assert!(after.messages.iter().all(|m| !m.streaming));
    // The subagent's task ends as stopped on its parent, naming its launching call, so the page
    // stops counting it as a running agent (a8ba57587).
    let parent = reopened.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    let started = parent.activities.iter().find(|a| a.kind == "task.started").expect("the task's start");
    let ends: Vec<_> = parent
        .activities
        .iter()
        .filter(|a| a.kind == "task.completed" && a.payload["taskId"] == started.payload["taskId"])
        .collect();
    assert_eq!(ends.len(), 1, "{:?}", parent.activities.iter().map(|a| (&a.kind, &a.payload)).collect::<Vec<_>>());
    assert_eq!(ends[0].payload["status"], "stopped");
    assert_eq!(ends[0].payload["toolUseId"], SUBAGENT_TOOL);
    assert!(ends[0].sequence > started.sequence, "the end sorts after its start");
    reopened.shutdown().await;
}

/// Stopping a session with a subagent at work ends its task as stopped, naming the launching
/// call, so the parent's card and the page's "agents running" count see it end (a8ba57587).
#[tokio::test]
async fn stopping_a_session_retires_its_live_subagent_task_with_its_launching_call() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-parent-stop";
    let child = format!("subagent:{thread}:{SUBAGENT_TOOL}");
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Use the Agent tool to list the files", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    let lines: Vec<&str> = SUBAGENT_FIXTURE.lines().filter(|l| !l.trim().is_empty()).collect();
    let approval = lines.iter().position(|l| l.contains("\"can_use_tool\"")).unwrap();
    cli.write_lines(&lines[..=approval]).await;
    wait_for(&engine, &child, "the child to run", running).await;

    engine
        .dispatch(command(json!({ "type": "thread.session.stop", "commandId": "stop", "threadId": thread, "createdAt": "2026-10-23T10:00:00.000Z" })))
        .await
        .unwrap();
    let parent = wait_for(&engine, thread, "the task's stopped end", |t| t.activities.iter().any(|a| a.kind == "task.completed")).await;
    let ends: Vec<_> = parent.activities.iter().filter(|a| a.kind == "task.completed").collect();
    assert_eq!(ends.len(), 1);
    assert_eq!(ends[0].payload["status"], "stopped");
    assert_eq!(ends[0].payload["taskId"], "a38b7bd2324a4a267");
    assert_eq!(ends[0].payload["toolUseId"], SUBAGENT_TOOL);
    engine.shutdown().await;

    // A clean stop left nothing open: the next run retires nothing more.
    let (reopened, _) = start(data.path(), &ScriptedSpawner::new()).await;
    let after = reopened.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    assert_eq!(after.activities.iter().filter(|a| a.kind == "task.completed").count(), 1);
    reopened.shutdown().await;
}

#[tokio::test]
async fn a_parent_turn_shows_at_most_twenty_subagent_threads() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-many-subagents";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Spawn 21 agents", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    let lines: Vec<&str> = SUBAGENT_FIXTURE.lines().filter(|l| !l.trim().is_empty()).collect();
    let line = |needle: &str| *lines.iter().find(|l| l.contains(needle)).unwrap();
    let tool_start = lines.iter().position(|l| l.contains("\"content_block_start\",\"index\":1")).unwrap();
    let tool_message = line("\"wire_tool_inputs\"");
    let task_started = line("\"subtype\":\"task_started\"");
    let prompt = line("\"task_description\"");
    let child_text = *lines.iter().find(|l| l.contains("\"type\":\"text\",\"text\":\"The current working directory")).unwrap();

    // One assistant message with 21 Task tools, each its own block.
    cli.write_lines(&lines[..tool_start]).await;
    let tool = |i: usize| format!("toolu_many_{i:02}");
    for i in 0..21 {
        let index = i + 1;
        let id = tool(i);
        cli.write_line(&lines[tool_start].replace(SUBAGENT_TOOL, &id).replace("\"index\":1", &format!("\"index\":{index}")).replace("\"uuid\":\"", &format!("\"uuid\":\"s{i}-"))).await;
        cli.write_line(&tool_message.replace(SUBAGENT_TOOL, &id).replace("\"uuid\":\"", &format!("\"uuid\":\"m{i}-"))).await;
        cli.write_line(&format!(
            r#"{{"type":"stream_event","event":{{"type":"content_block_stop","index":{index}}},"session_id":"a67cccb5-1155-486e-ba1f-63ee053c5e97","parent_tool_use_id":null,"uuid":"stop-{i}"}}"#
        ))
        .await;
    }
    let capped = wait_for(&engine, thread, "the cap notice", |t| {
        t.activities.iter().any(|a| a.kind == "subagent.materialization.capped")
    })
    .await;
    let parent_turn = capped.session.as_ref().and_then(|s| s.active_turn_id.clone()).expect("the parent's turn runs");

    // The 21st subagent runs anyway: its own events, under its own turn, make no thread either.
    let last = tool(20);
    for template in [task_started, prompt, child_text] {
        cli.write_line(&template.replace(SUBAGENT_TOOL, &last).replace("\"uuid\":\"", "\"uuid\":\"last-")).await;
    }
    cli.write_line(&claude_result("result-many", "success")).await;
    wait_for(&engine, thread, "the parent's turn", |t| t.session.as_ref().is_some_and(|s| s.active_turn_id.is_none())).await;

    let children: Vec<_> = engine
        .shells(None)
        .await
        .unwrap()
        .into_iter()
        .filter(|s| s.parent_thread_id.as_ref().map(ThreadId::as_str) == Some(thread))
        .collect();
    assert_eq!(children.len(), 20, "{:?}", children.iter().map(|c| c.id.as_str()).collect::<Vec<_>>());
    assert!(children.iter().all(|c| c.source_turn_id.as_ref() == Some(&parent_turn)));
    assert!(engine.thread(ThreadId::new(format!("subagent:{thread}:{last}"))).await.unwrap().is_none());
    engine.shutdown().await;
}

/// A Codex child conversation's own turn lifecycle reaches its subagent thread, which runs and
/// ends with it, and never settles or aborts the parent's turn (4633b7917).
#[tokio::test]
async fn a_codex_child_turn_runs_and_ends_on_its_thread_alone() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-codex-children";
    engine.dispatch(create_thread(thread, "codex", "gpt-6-astra", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Spawn two agents", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the engine started no CLI");
    let mut cli = CodexCli { from_engine: BufReader::new(child.stdin).lines(), to_engine: child.stdout };
    let recorded = |id: i64| -> Value {
        serde_json::from_str(CODEX_FIXTURE.lines().find(|l| l.starts_with(&format!("{{\"id\":{id},"))).unwrap()).unwrap()
    };
    let initialize = cli.expect_request("initialize").await;
    cli.write(&json!({ "id": initialize["id"], "result": recorded(1)["result"] })).await;
    let open = cli.expect_request("thread/start").await;
    cli.write(&json!({ "id": open["id"], "result": recorded(2)["result"] })).await;
    let provider_thread = recorded(2)["result"]["thread"]["id"].clone();
    let start = cli.expect_request("turn/start").await;
    let turn = "turn-parent";
    cli.write(&json!({ "id": start["id"], "result": { "turn": { "id": turn, "items": [], "status": "inProgress" } } })).await;
    cli.write(&json!({ "method": "turn/started", "params": { "threadId": provider_thread, "turn": { "id": turn, "status": "inProgress" } } })).await;
    wait_for(&engine, thread, "the parent's turn to run", running).await;
    let parent_runs = |t: &OrchestrationThread| {
        running(t) && t.session.as_ref().and_then(|s| s.active_turn_id.as_ref()).map(TurnId::as_str) == Some(turn)
    };

    // A child that completes, and one that is aborted: each ends on its own thread.
    for (conversation, child_turn, end) in [
        ("conv-child-a", "turn-child-a", json!({ "method": "turn/completed", "params": { "threadId": "conv-child-a", "turn": { "id": "turn-child-a", "status": "completed" } } })),
        ("conv-child-b", "turn-child-b", json!({ "method": "turn/aborted", "params": { "threadId": "conv-child-b", "turnId": "turn-child-b" } })),
    ] {
        let child_thread = format!("subagent:{thread}:{conversation}");
        cli.write(&json!({ "method": "turn/started", "params": { "threadId": conversation, "turn": { "id": child_turn, "status": "inProgress" } } })).await;
        let started = wait_for(&engine, &child_thread, "the child's turn to run", running).await;
        assert_eq!(started.parent_thread_id.as_ref().map(ThreadId::as_str), Some(thread));
        assert_eq!(started.latest_turn.as_ref().map(|t| t.turn_id.as_str()), Some(child_turn));
        assert!(parent_runs(&engine.thread(ThreadId::new(thread)).await.unwrap().unwrap()));
        cli.write(&end).await;
        wait_for(&engine, &child_thread, "the child's turn to end", |t| {
            t.latest_turn.as_ref().is_some_and(|l| l.state != OrchestrationLatestTurnState::Running)
                && t.session.as_ref().is_some_and(|s| s.active_turn_id.is_none())
        })
        .await;
        let parent = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
        assert!(parent_runs(&parent), "{:?}", parent.session);
        assert_eq!(parent.latest_turn.as_ref().map(|t| t.state), Some(OrchestrationLatestTurnState::Running));
    }

    cli.write(&json!({ "method": "turn/completed", "params": { "threadId": provider_thread, "turn": { "id": turn, "status": "completed" } } })).await;
    wait_for(&engine, thread, "the parent's turn", turn_completed).await;
    engine.shutdown().await;
}

#[tokio::test]
async fn archiving_a_parent_succeeds_when_a_subagent_thread_cannot_follow() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-parent-archive";
    let child = format!("subagent:{thread}:{SUBAGENT_TOOL}");
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "Use the Agent tool to list the files", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    let lines: Vec<&str> = SUBAGENT_FIXTURE.lines().filter(|l| !l.trim().is_empty()).collect();
    let approval = lines.iter().position(|l| l.contains("\"can_use_tool\"")).unwrap();
    cli.write_lines(&lines[..=approval]).await;
    let request_id = pending_approval(&wait_for(&engine, thread, "the approval", |t| pending_approval(t).is_some()).await).unwrap();
    engine.dispatch(approve(thread, &request_id)).await.unwrap();
    cli.read_until("the approval response", |v| v["type"] == "control_response").await;
    cli.write_lines(&lines[approval + 1..]).await;
    wait_for(&engine, thread, "the parent's turn", turn_completed).await;
    wait_for(&engine, &child, "the child's turn", |t| t.latest_turn.as_ref().is_some_and(|l| l.state == OrchestrationLatestTurnState::Completed)).await;
    engine.shutdown().await;

    // The child is listed but can no longer be read whole.
    let db = rusqlite::Connection::open(data.path().join("chat.db")).unwrap();
    assert!(db.execute("UPDATE messages SET json = '{' WHERE thread_id = ?1", [&child]).unwrap() > 0);
    drop(db);

    let (reopened, _) = start(data.path(), &ScriptedSpawner::new()).await;
    reopened
        .dispatch(command(json!({ "type": "thread.archive", "commandId": "archive", "threadId": thread })))
        .await
        .expect("the parent's archive is not undone by its subagent");
    assert!(reopened.thread(ThreadId::new(thread)).await.unwrap().unwrap().archived_at.is_some());
    reopened.shutdown().await;
}

// --- Cascade: a chat that starts with a terminal session's knowledge ---

const TERMINAL_SESSION: &str = "0b7f3f52-4a35-4d1b-9a35-6f4c1c9d2e11";

fn create_with_knowledge(thread: &str, provider: &str, model: &str, cwd: &Path, knowledge: Value) -> ClientThreadCommand {
    let mut create = serde_json::to_value(create_thread(thread, provider, model, cwd)).unwrap();
    create["knowledgeSource"] = knowledge;
    command(create)
}

/// The one divider such a chat shows: Synara's `provider.handoff` activity, outside any turn.
fn knowledge_divider(thread: &OrchestrationThread) -> &cascade_chat::contracts::orchestration::OrchestrationThreadActivity {
    let dividers: Vec<_> = thread.activities.iter().filter(|a| a.kind == "provider.handoff").collect();
    assert_eq!(dividers.len(), 1, "{:#?}", thread.activities);
    assert!(dividers[0].turn_id.is_none());
    dividers[0]
}

/// Same provider: the chat's first session forks the terminal's conversation natively, under a
/// session of its own; the terminal's messages are not imported, and later sessions resume the
/// chat's own conversation, even after a restart.
#[tokio::test]
async fn a_chat_with_a_claude_sessions_knowledge_forks_its_conversation_once() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-knowing";
    let knowledge = json!({ "provider": "claudeAgent", "conversationId": TERMINAL_SESSION, "model": "claude-opus-4-1", "recap": "User: Remember PELICAN" });
    engine.dispatch(create_with_knowledge(thread, "claudeAgent", "haiku", workspace.path(), knowledge)).await.unwrap();
    let created = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    assert!(created.messages.is_empty(), "nothing of the session's conversation is shown");
    assert!(created.fork_source_thread_id.is_none());
    let divider = knowledge_divider(&created);
    assert_eq!(divider.summary, "Started with Claude's knowledge from the session");
    assert_eq!(divider.payload["sourceProvider"], "claudeAgent");
    assert_eq!(divider.payload["sourceModel"], "claude-opus-4-1");
    assert_eq!(divider.payload["targetProvider"], "claudeAgent");
    assert_eq!(divider.payload["targetModel"], "haiku");
    assert!(divider.payload["contextText"].as_str().unwrap().contains(TERMINAL_SESSION), "a native fork, not the recap");

    engine.dispatch(turn_start(thread, "msg-k1", "What word?", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the chat started no CLI");
    let args = child.spec.args.clone();
    assert_eq!(arg_value(&args, "--resume"), Some(TERMINAL_SESSION), "{args:?}");
    assert!(args.iter().any(|arg| arg == "--fork-session"), "{args:?}");
    let own = arg_value(&args, "--session-id").expect("a session of the chat's own").to_owned();
    assert_ne!(own, TERMINAL_SESSION);
    let mut cli = ClaudeCli { stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout };
    let user = cli.read_user_message().await;
    assert_eq!(user["message"]["content"][0]["text"], "What word?", "a native fork carries no recap");
    write_claude_turn_as(&engine, &mut cli, thread, &own).await;
    keep_transcript(data.path(), &own);
    let done = wait_for(&engine, thread, "the first turn", turn_completed).await;
    assert!(done.messages.iter().all(|m| m.source != OrchestrationMessageSource::ForkImport));
    // The chat's conversation is known as a chat's; the terminal's it forked is not.
    let held = engine.chat_conversations().await.unwrap();
    assert!(held.contains(&own), "{held:?}");
    assert!(!held.contains(TERMINAL_SESSION), "{held:?}");
    drop(cli);
    let _ = child.exit.send(Some(0));
    wait_for(&engine, thread, "the CLI to end", |t| t.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Stopped)).await;
    engine.shutdown().await;

    // Read back after a restart: the chat's own conversation, not the terminal's again.
    let (engine, _) = start(data.path(), &spawner).await;
    engine.dispatch(turn_start(thread, "msg-k2", "Again", "queue")).await.unwrap();
    let again = timeout(WAIT, spawner.next()).await.expect("no second CLI");
    assert_eq!(arg_value(&again.spec.args, "--resume"), Some(own.as_str()), "{:?}", again.spec.args);
    assert!(!again.spec.args.iter().any(|arg| arg == "--fork-session"));
    assert_eq!(knowledge_divider(&engine.thread(ThreadId::new(thread)).await.unwrap().unwrap()).kind, "provider.handoff");
    engine.shutdown().await;
}

/// Another provider: no fork; the first turn carries the recap as hidden handoff context, the
/// message shown is what the person wrote, and the next turn carries nothing.
#[tokio::test]
async fn a_chat_with_another_providers_knowledge_sends_the_recap_with_its_first_turn() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-recapped";
    let recap = "This conversation starts with what Codex knew.\n\nMost recent imported messages:\nUser:\nRemember PELICAN";
    let knowledge = json!({ "provider": "codex", "conversationId": "codex-terminal-thread", "recap": recap });
    engine.dispatch(create_with_knowledge(thread, "claudeAgent", "haiku", workspace.path(), knowledge)).await.unwrap();
    let created = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
    let divider = knowledge_divider(&created);
    assert_eq!(divider.summary, "Started with Codex's knowledge from the session");
    assert_eq!(divider.payload["sourceModel"], "session");
    assert_eq!(divider.payload["contextText"], recap);

    engine.dispatch(turn_start(thread, "msg-r1", "What word?", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the chat started no CLI");
    let args = child.spec.args.clone();
    assert_eq!(arg_value(&args, "--resume"), None, "{args:?}");
    assert!(!args.iter().any(|arg| arg == "--fork-session"), "{args:?}");
    let own = arg_value(&args, "--session-id").unwrap().to_owned();
    let mut cli = ClaudeCli { stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout };
    let user = cli.read_user_message().await;
    assert_eq!(
        user["message"]["content"][0]["text"],
        format!("<handoff_context>\n{recap}\n</handoff_context>\n\n<latest_user_message>\nWhat word?\n</latest_user_message>")
    );
    write_claude_turn_as(&engine, &mut cli, thread, &own).await;
    let done = wait_for(&engine, thread, "the first turn", turn_completed).await;
    let sent: Vec<_> = done.messages.iter().filter(|m| m.role == OrchestrationMessageRole::User).collect();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0].text, "What word?", "the recap is not shown");

    engine.dispatch(turn_start(thread, "msg-r2", "And now?", "queue")).await.unwrap();
    let user = cli.read_user_message().await;
    assert_eq!(user["message"]["content"][0]["text"], "And now?");
    engine.shutdown().await;
}

#[tokio::test]
async fn a_chat_with_a_codex_sessions_knowledge_opens_its_thread_with_thread_fork() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-codex-knowing";
    let knowledge = json!({ "provider": "codex", "conversationId": "codex-terminal-thread", "recap": "unused" });
    engine.dispatch(create_with_knowledge(thread, "codex", "gpt-6-astra", workspace.path(), knowledge)).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-c1", "What word?", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the chat started no CLI");
    let mut cli = CodexCli { from_engine: BufReader::new(child.stdin).lines(), to_engine: child.stdout };
    let initialize = cli.expect_request("initialize").await;
    let recorded: Value = serde_json::from_str(CODEX_FIXTURE.lines().find(|l| l.starts_with("{\"id\":1,")).unwrap()).unwrap();
    cli.write(&json!({ "id": initialize["id"], "result": recorded["result"] })).await;
    let open = cli.expect_request("thread/fork").await;
    assert_eq!(open["params"]["threadId"], "codex-terminal-thread");
    cli.write(&json!({ "id": open["id"], "result": { "thread": { "id": "chat-codex-thread" }, "model": "gpt-6-astra" } })).await;
    let turn = cli.expect_request("turn/start").await;
    assert_eq!(turn["params"]["threadId"], "chat-codex-thread");
    assert!(!turn.to_string().contains("handoff_context"), "{turn}");
    engine.shutdown().await;
}

/// The knowledge is used once a turn carrying it has started; a first turn that never started,
/// though the session had bound (Codex answered `thread/start`), leaves it pending, and the retry
/// still carries the recap.
#[tokio::test]
async fn a_first_turn_that_fails_after_the_session_bound_keeps_the_knowledge_pending() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-codex-recap-retry";
    let knowledge = json!({ "provider": "claudeAgent", "conversationId": TERMINAL_SESSION, "recap": "User: Remember PELICAN" });
    engine.dispatch(create_with_knowledge(thread, "codex", "gpt-6-astra", workspace.path(), knowledge)).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-c1", "What word?", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the chat started no CLI");
    let mut cli = CodexCli { from_engine: BufReader::new(child.stdin).lines(), to_engine: child.stdout };
    let initialize = cli.expect_request("initialize").await;
    let recorded: Value = serde_json::from_str(CODEX_FIXTURE.lines().find(|l| l.starts_with("{\"id\":1,")).unwrap()).unwrap();
    cli.write(&json!({ "id": initialize["id"], "result": recorded["result"] })).await;
    let open = cli.expect_request("thread/start").await;
    cli.write(&json!({ "id": open["id"], "result": { "thread": { "id": "chat-codex-thread" }, "model": "gpt-6-astra" } })).await;
    let turn = cli.expect_request("turn/start").await;
    assert!(turn.to_string().contains("handoff_context"), "{turn}");
    cli.write(&json!({ "id": turn["id"], "error": { "code": -32000, "message": "the turn could not start" } })).await;
    wait_for(&engine, thread, "the failed start", |t| t.activities.iter().any(|a| a.kind == "provider.turn.start.failed")).await;

    engine.dispatch(turn_start(thread, "msg-c2", "What word, again?", "queue")).await.unwrap();
    let retry = cli.expect_request("turn/start").await;
    assert!(retry.to_string().contains("handoff_context"), "the retry carries the recap: {retry}");
    assert!(retry.to_string().contains("Remember PELICAN"), "{retry}");
    engine.shutdown().await;
}

/// An edit of the first message while its turn runs resets the conversation before a turn
/// completed: the resent message's session forks the terminal's conversation again.
#[tokio::test]
async fn an_edit_of_the_first_message_forks_the_knowledge_again() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let thread = "thread-knowing-edit";
    let knowledge = json!({ "provider": "claudeAgent", "conversationId": TERMINAL_SESSION });
    engine.dispatch(create_with_knowledge(thread, "claudeAgent", "haiku", workspace.path(), knowledge)).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-k1", "What word?", "queue")).await.unwrap();
    let child = timeout(WAIT, spawner.next()).await.expect("the chat started no CLI");
    assert!(child.spec.args.iter().any(|arg| arg == "--fork-session"), "{:?}", child.spec.args);
    let mut cli = ClaudeCli { stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout };
    cli.read_user_message().await;
    wait_for(&engine, thread, "the first turn to run", running).await;

    engine.dispatch(edit_and_resend(thread, "msg-k1", "What word, really?")).await.unwrap();
    cli.expect_closed().await;
    let _ = child.exit.send(Some(0));
    let again = timeout(WAIT, spawner.next()).await.expect("the edit started no CLI");
    let args = &again.spec.args;
    assert_eq!(arg_value(args, "--resume"), Some(TERMINAL_SESSION), "{args:?}");
    assert!(args.iter().any(|arg| arg == "--fork-session"), "{args:?}");
    engine.shutdown().await;
}

/// A fork of a chat tagged with a session's worktree keeps the tag when its command names none.
#[tokio::test]
async fn a_fork_that_names_no_worktree_keeps_its_sources() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let (engine, _) = start(data.path(), &spawner).await;
    let source = "thread-pane-source";
    engine.dispatch(create_thread(source, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    let mut fork = serde_json::to_value(fork_thread("thread-pane-fork", source, "project-1", "claudeAgent", "haiku", workspace.path(), vec![])).unwrap();
    fork["worktreePath"] = Value::Null;
    engine.dispatch(command(fork)).await.unwrap();
    let forked = engine.thread(ThreadId::new("thread-pane-fork")).await.unwrap().unwrap();
    assert_eq!(forked.worktree_path.as_deref(), Some(workspace.path().to_str().unwrap()));
    engine.shutdown().await;
}

/// Live: a Claude chat (haiku) that starts with what a real Claude conversation knew, natively
/// forked, and one that is only sent a recap. Run with `cargo test --test engine live_knowledge --
/// --ignored --nocapture`, with `CASCADE_KNOWLEDGE_LIVE_DIR` the git folder the conversation ran in
/// and `CASCADE_KNOWLEDGE_LIVE_SESSION` its session id (`claude -p --session-id <id> "Remember the
/// word PELICAN"` there).
#[tokio::test]
#[ignore]
async fn live_knowledge_of_a_claude_conversation() {
    let dir = std::env::var("CASCADE_KNOWLEDGE_LIVE_DIR").expect("CASCADE_KNOWLEDGE_LIVE_DIR");
    let session = std::env::var("CASCADE_KNOWLEDGE_LIVE_SESSION").expect("CASCADE_KNOWLEDGE_LIVE_SESSION");
    let data = tempfile::tempdir().unwrap();
    let engine = ChatEngine::start(ChatEngineConfig {
        data_dir: data.path().to_path_buf(),
        spawner: Arc::new(cascade_chat::provider::process::ProcessSpawner),
        adapters: None,
        publish: Arc::new(|_| {}),
        git: None,
        text_generation: None,
        agent_gateway: None,
    })
    .await
    .unwrap();
    let ask = "What word did I ask you to remember? Reply with that word only.";
    let cases = [
        ("live-native", json!({ "provider": "claudeAgent", "conversationId": session })),
        ("live-recap", json!({ "provider": "codex", "conversationId": "codex-elsewhere",
            "recap": "This chat starts with what the Codex agent of a terminal session knew.\n\nMost recent imported messages:\nUser:\nRemember the word OSPREY\n\nAssistant:\nI will remember OSPREY." })),
    ];
    for (thread, knowledge) in cases {
        engine.dispatch(create_with_knowledge(thread, "claudeAgent", "haiku", Path::new(&dir), knowledge)).await.unwrap();
        engine.dispatch(turn_start(thread, &format!("{thread}-1"), ask, "queue")).await.unwrap();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(180);
        let done = loop {
            let found = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
            if turn_completed(&found) || found.activities.iter().any(|a| a.kind.contains("failed") || a.tone == cascade_chat::contracts::orchestration::OrchestrationThreadActivityTone::Error) {
                break found;
            }
            assert!(tokio::time::Instant::now() < deadline, "timed out: {}", serde_json::to_string_pretty(&found).unwrap());
            tokio::time::sleep(Duration::from_millis(250)).await;
        };
        let messages: Vec<(String, String)> = done.messages.iter().map(|m| (json!(m.role).as_str().unwrap().to_owned(), m.text.clone())).collect();
        println!("{thread}: {messages:?}");
        println!("{thread}: activities {:?}", done.activities.iter().map(|a| (&a.kind, &a.summary)).collect::<Vec<_>>());
    }
    engine.shutdown().await;
}

/// Live: a Claude chat (haiku) whose turn writes a file, beside which the person edits another
/// file and adds one; reverting the turn takes back only the chat's file. Run with `cargo test
/// --test engine live_revert -- --ignored --nocapture`, with `CASCADE_REVERT_LIVE_DIR` a scratch
/// folder to make the git workspace in.
#[tokio::test]
#[ignore]
async fn live_revert_takes_back_only_the_chats_turn() {
    let parent = std::env::var("CASCADE_REVERT_LIVE_DIR").expect("CASCADE_REVERT_LIVE_DIR");
    let workspace = Path::new(&parent).join(format!("revert-{}", std::process::id()));
    std::fs::create_dir_all(&workspace).unwrap();
    git_init(&workspace);
    std::fs::write(workspace.join("README.md"), "hello\n").unwrap();
    let data = tempfile::tempdir().unwrap();
    let engine = ChatEngine::start(ChatEngineConfig {
        data_dir: data.path().to_path_buf(),
        spawner: Arc::new(cascade_chat::provider::process::ProcessSpawner),
        adapters: None,
        publish: Arc::new(|_| {}),
        git: None,
        text_generation: None,
        agent_gateway: None,
    })
    .await
    .unwrap();
    let thread = "live-revert";
    let mut create = serde_json::to_value(create_thread(thread, "claudeAgent", "haiku", &workspace)).unwrap();
    create["runtimeMode"] = json!("full-access");
    engine.dispatch(command(create)).await.unwrap();
    let mut turn = serde_json::to_value(turn_start(thread, "live-1", "Use the Write tool to create chat.txt containing the word hello. Then reply with: done", "queue")).unwrap();
    turn["runtimeMode"] = json!("full-access");
    engine.dispatch(command(turn)).await.unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(180);
    let done = loop {
        let found = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
        if found.activities.iter().any(|a| a.kind == "checkpoint.captured") {
            break found;
        }
        assert!(tokio::time::Instant::now() < deadline, "timed out: {}", serde_json::to_string_pretty(&found).unwrap());
        tokio::time::sleep(Duration::from_millis(250)).await;
    };
    let files: Vec<_> = done.checkpoints[0].files.iter().map(|f| f.path.clone()).collect();
    println!("turn 1 changed {files:?}; chat.txt = {:?}", std::fs::read_to_string(workspace.join("chat.txt")).ok());
    println!("checkpoints: {}", serde_json::to_string(&done.checkpoints).unwrap());
    edit_beside_the_chat(&workspace);

    engine.dispatch(revert_to(thread, 0, "live-revert")).await.unwrap();
    let reverted = wait_for(&engine, thread, "the revert", |t| {
        t.activities.iter().any(|a| a.kind == "checkpoint.revert.succeeded" || a.kind == "checkpoint.revert.failed")
    })
    .await;
    let outcome: Vec<_> = reverted.activities.iter().filter(|a| a.kind.starts_with("checkpoint.revert")).map(|a| (&a.kind, &a.payload)).collect();
    println!("revert: {outcome:?}");
    println!(
        "after: chat.txt exists = {}, README.md = {:?}, notes.txt = {:?}",
        workspace.join("chat.txt").exists(),
        std::fs::read_to_string(workspace.join("README.md")).ok(),
        std::fs::read_to_string(workspace.join("notes.txt")).ok()
    );
    assert!(reverted.activities.iter().any(|a| a.kind == "checkpoint.revert.succeeded"));
    assert!(!workspace.join("chat.txt").exists());
    assert_kept_beside_the_chat(&workspace);
    engine.shutdown().await;
}

// --- generated titles ---

/// A title generator the test answers: each call is handed over with the way to answer it.
#[derive(Clone, Default)]
struct ScriptedTitles {
    calls: Arc<Mutex<Vec<(cascade_chat::text_generation::ThreadTitleGenerationInput, tokio::sync::oneshot::Sender<Result<String, String>>)>>>,
}

impl cascade_chat::text_generation::TextGeneration for ScriptedTitles {
    fn generate_thread_title(
        &self,
        input: cascade_chat::text_generation::ThreadTitleGenerationInput,
    ) -> cascade_chat::text_generation::TextGenerationFuture {
        let (answer, answered) = tokio::sync::oneshot::channel();
        self.calls.lock().unwrap().push((input, answer));
        Box::pin(async move { answered.await.unwrap_or_else(|_| Err("dropped".into())) })
    }
}

impl ScriptedTitles {
    async fn next(&self) -> (cascade_chat::text_generation::ThreadTitleGenerationInput, tokio::sync::oneshot::Sender<Result<String, String>>) {
        let deadline = tokio::time::Instant::now() + WAIT;
        loop {
            if let Some(call) = { let mut calls = self.calls.lock().unwrap(); (!calls.is_empty()).then(|| calls.remove(0)) } {
                return call;
            }
            assert!(tokio::time::Instant::now() < deadline, "no title was asked for");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }
}

async fn start_with_titles(data_dir: &Path, spawner: &ScriptedSpawner, titles: &ScriptedTitles) -> ChatEngine {
    ChatEngine::start(ChatEngineConfig {
        data_dir: data_dir.to_path_buf(),
        spawner: Arc::new(spawner.clone()),
        adapters: None,
        publish: Arc::new(|_| {}),
        git: None,
        text_generation: Some(Arc::new(titles.clone())),
        agent_gateway: None,
    })
    .await
    .unwrap()
}

async fn title_of(engine: &ChatEngine, thread: &str) -> String {
    engine.thread(ThreadId::new(thread)).await.unwrap().unwrap().title
}

#[tokio::test]
async fn the_first_message_gets_a_generated_title_after_its_fallback() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let titles = ScriptedTitles::default();
    let engine = start_with_titles(data.path(), &spawner, &titles).await;
    engine.dispatch(create_thread("t", "claudeAgent", "claude-opus-4-6", workspace.path())).await.unwrap();
    engine.dispatch(turn_start("t", "m1", "hi, what's 2+2", "queue")).await.unwrap();

    let (input, answer) = titles.next().await;
    assert_eq!(input.message, "hi, what's 2+2");
    assert_eq!(input.cwd.as_deref(), Some(workspace.path()));
    assert_eq!(serde_json::to_value(&input.model_selection).unwrap()["provider"], "claudeAgent");
    // The fallback stands while the title is generated.
    assert_eq!(title_of(&engine, "t").await, "hi what's 2+2");
    answer.send(Ok("\"Basic arithmetic question.\"".into())).unwrap();
    wait_for(&engine, "t", "the generated title", |t| t.title == "Basic arithmetic question").await;

    // A second message asks for nothing.
    engine.dispatch(turn_start("t", "m2", "and 3+3?", "queue")).await.unwrap();
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(titles.calls.lock().unwrap().is_empty());
    engine.shutdown().await;
}

#[tokio::test]
async fn a_title_set_while_one_is_generated_is_kept() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let titles = ScriptedTitles::default();
    let engine = start_with_titles(data.path(), &spawner, &titles).await;
    engine.dispatch(create_thread("t", "claudeAgent", "claude-opus-4-6", workspace.path())).await.unwrap();
    engine.dispatch(turn_start("t", "m1", "hi, what's 2+2", "queue")).await.unwrap();
    let (_, answer) = titles.next().await;
    engine
        .dispatch(command(json!({ "type": "thread.meta.update", "commandId": "rename", "threadId": "t", "title": "Mine" })))
        .await
        .unwrap();
    answer.send(Ok("Basic arithmetic question".into())).unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(title_of(&engine, "t").await, "Mine");

    // Nor is a title the person gave before the first message replaced, or even generated.
    engine.dispatch(create_thread("named", "claudeAgent", "claude-opus-4-6", workspace.path())).await.unwrap();
    engine
        .dispatch(command(json!({ "type": "thread.meta.update", "commandId": "rename-2", "threadId": "named", "title": "Named" })))
        .await
        .unwrap();
    engine.dispatch(turn_start("named", "m1", "hello there", "queue")).await.unwrap();
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(titles.calls.lock().unwrap().is_empty());
    assert_eq!(title_of(&engine, "named").await, "Named");
    engine.shutdown().await;
}

#[tokio::test]
async fn a_failed_or_generic_generation_keeps_the_fallback() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let titles = ScriptedTitles::default();
    let engine = start_with_titles(data.path(), &spawner, &titles).await;
    for (thread, answer) in [("failed", Err("claude timed out".to_owned())), ("generic", Ok("New chat".to_owned()))] {
        engine.dispatch(create_thread(thread, "claudeAgent", "claude-opus-4-6", workspace.path())).await.unwrap();
        engine.dispatch(turn_start(thread, "m1", "Fix the flaky build", "queue")).await.unwrap();
        let (_, reply) = titles.next().await;
        reply.send(answer).unwrap();
    }
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(title_of(&engine, "failed").await, "Fix the flaky build");
    assert_eq!(title_of(&engine, "generic").await, "Fix the flaky build");
    engine.shutdown().await;
}

// --- a second message while the first is still being sent ---

/// Git that holds its first command until the test lets it go, and answers every command as
/// outside a repository: the first turn's send waits behind it, as it does behind a slow
/// checkpoint.
#[derive(Clone)]
struct HeldGit {
    release: Arc<tokio::sync::Semaphore>,
}

impl cascade_chat::checkpointing::GitRunner for HeldGit {
    fn run(&self, _cwd: &Path, _args: &[String], _env: &[(String, String)]) -> cascade_chat::checkpointing::git::GitFuture {
        let release = self.release.clone();
        Box::pin(async move {
            release.acquire().await.unwrap().forget();
            Ok(cascade_chat::checkpointing::GitOutput { code: Some(128), stdout: String::new(), stderr: "not a git repository".into() })
        })
    }
}

#[tokio::test]
async fn a_message_sent_while_the_first_turn_is_still_starting_waits_for_it() {
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let git = HeldGit { release: Arc::new(tokio::sync::Semaphore::new(0)) };
    let published: Published = Arc::default();
    let sink = published.clone();
    let engine = ChatEngine::start(ChatEngineConfig {
        data_dir: data.path().to_path_buf(),
        spawner: Arc::new(spawner.clone()),
        adapters: None,
        publish: Arc::new(move |event| sink.lock().unwrap().push(event)),
        git: Some(Arc::new(git.clone())),
        text_generation: None,
        agent_gateway: None,
    })
    .await
    .unwrap();
    let thread = "thread-starting";
    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    engine.dispatch(turn_start(thread, "msg-1", "hello world", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    // The first turn's send is held: no turn is live yet when the second message comes.
    engine.dispatch(turn_start(thread, "msg-2", "hello", "queue")).await.unwrap();

    git.release.add_permits(1_000);
    let first = cli.read_user_message().await;
    assert_eq!(first["message"]["content"][0]["text"], "hello world");
    let running = wait_for(&engine, thread, "the first turn to run", running).await;
    let first_turn = running.session.unwrap().active_turn_id.unwrap();
    // Nothing more goes to the CLI while the first turn runs.
    assert!(timeout(Duration::from_millis(300), cli.read_user_message()).await.is_err(), "the second message went out beside the first");

    cli.write_line(&claude_result("result-first", "success")).await;
    let second = cli.read_user_message().await;
    assert_eq!(second["message"]["content"][0]["text"], "hello");
    cli.write_line(&claude_result("result-second", "success")).await;
    let done = wait_for(&engine, thread, "the second turn's end", |t| {
        turn_completed(t) && t.latest_turn.as_ref().is_some_and(|l| l.turn_id != first_turn)
    })
    .await;
    let completed: Vec<_> = done.activities.iter().filter(|a| a.kind == "turn.completed").map(|a| a.turn_id.clone()).collect();
    assert_eq!(completed.len(), 2, "one turn per message, none closed empty: {completed:?}");
    assert_eq!(completed[0].as_ref(), Some(&first_turn));
    engine.shutdown().await;
}

/// Cascade's agent gateway (Synara's `thread.activity.append` behind `assertCallerTurnActive`):
/// an activity lands only on the turn that runs, once, and a turn that ended takes none.
#[tokio::test]
async fn an_activity_is_appended_only_to_the_running_turn() {
    use cascade_chat::contracts::{base::CommandId, orchestration::OrchestrationThreadActivity};
    let data = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    git_init(workspace.path());
    let spawner = ScriptedSpawner::new();
    let (engine, published) = start(data.path(), &spawner).await;
    let thread = "thread-visual";
    let id = || ThreadId::new(thread);
    let activity = |id: &str, turn: &TurnId| -> OrchestrationThreadActivity {
        serde_json::from_value(json!({
            "id": id, "tone": "info", "kind": "visual.shown", "summary": "Visual: Latency",
            "payload": { "visualId": "vis_0123456789abcdef0123456789abcdef" }, "turnId": turn, "createdAt": T0,
        }))
        .unwrap()
    };

    engine.dispatch(create_thread(thread, "claudeAgent", "haiku", workspace.path())).await.unwrap();
    assert_eq!(engine.running_turn(id()).await.unwrap(), None, "no turn yet");
    assert_eq!(engine.running_turn(ThreadId::new("nowhere")).await.unwrap(), None);
    engine.dispatch(turn_start(thread, "msg-1", "Show a chart.", "queue")).await.unwrap();
    let (mut cli, _exit) = ClaudeCli::spawned(&spawner).await;
    cli.read_user_message().await;
    let running_thread = wait_for(&engine, thread, "the turn to run", |t| {
        running(t) && t.latest_turn.as_ref().is_some_and(|turn| turn.state == OrchestrationLatestTurnState::Running)
    })
    .await;
    let turn = running_thread.latest_turn.unwrap().turn_id;
    assert_eq!(engine.running_turn(id()).await.unwrap(), Some(turn.clone()));

    // Another turn's authority is refused.
    let other = TurnId::new("turn-other");
    let refused = engine.append_turn_activity(id(), other.clone(), CommandId::new("c-0"), activity("a-0", &other)).await;
    assert!(matches!(refused, Err(ChatError::Invalid(message)) if message.contains("no longer active")));

    let before = published_sequences(&published, thread).len();
    engine.append_turn_activity(id(), turn.clone(), CommandId::new("c-1"), activity("a-1", &turn)).await.unwrap();
    // An identical retry is the same row, with no second event.
    engine.append_turn_activity(id(), turn.clone(), CommandId::new("c-1"), activity("a-1", &turn)).await.unwrap();
    assert_eq!(published_sequences(&published, thread).len(), before + 1);
    let shown = engine.thread(id()).await.unwrap().unwrap();
    let rows: Vec<_> = shown.activities.iter().filter(|a| a.kind == "visual.shown").collect();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].turn_id.as_ref(), Some(&turn));

    play_claude_turn(&engine, &mut cli, thread).await;
    assert_eq!(engine.running_turn(id()).await.unwrap(), None, "the turn ended");
    let late = engine.append_turn_activity(id(), turn.clone(), CommandId::new("c-2"), activity("a-2", &turn)).await;
    assert!(matches!(late, Err(ChatError::Invalid(_))), "a turn that ended takes no row");
    let missing = engine.append_turn_activity(ThreadId::new("nowhere"), turn.clone(), CommandId::new("c-3"), activity("a-3", &turn)).await;
    assert!(matches!(missing, Err(ChatError::Invalid(_))));
}
