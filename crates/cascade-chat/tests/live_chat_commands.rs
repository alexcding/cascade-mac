//! Live: what a chat does with a model picked in its box and with the `/` commands the CLIs know, against the real
//! `claude` and `codex`. Run with `cargo test --test live_chat_commands -- --ignored --nocapture --test-threads 1`,
//! with `CASCADE_LIVE_DIR` a scratch folder to make the git workspaces in. Each case prints what the chat showed.

use std::{path::Path, sync::Arc, time::Duration};

use cascade_chat::{
    contracts::{
        base::ThreadId,
        orchestration::{ClientThreadCommand, OrchestrationLatestTurnState, OrchestrationSessionStatus, OrchestrationThread},
    },
    ChatEngine, ChatEngineConfig,
};
use serde_json::{json, Value};

const T0: &str = "2026-12-31T10:00:00.000Z";

fn command(value: Value) -> ClientThreadCommand {
    serde_json::from_value(value).unwrap()
}

async fn engine(data: &Path) -> ChatEngine {
    ChatEngine::start(ChatEngineConfig {
        data_dir: data.to_path_buf(),
        spawner: Arc::new(cascade_chat::provider::process::ProcessSpawner),
        adapters: None,
        publish: Arc::new(|_| {}),
        git: None,
        text_generation: None,
        agent_gateway: None,
    })
    .await
    .unwrap()
}

fn workspace(name: &str) -> std::path::PathBuf {
    let parent = std::env::var("CASCADE_LIVE_DIR").expect("CASCADE_LIVE_DIR");
    let dir = Path::new(&parent).join(format!("{name}-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    std::process::Command::new("git").arg("init").arg("-q").current_dir(&dir).status().unwrap();
    std::fs::write(dir.join("README.md"), "hello\n").unwrap();
    dir
}

fn selection(provider: &str, model: &str) -> Value {
    json!({ "provider": provider, "model": model })
}

async fn create(engine: &ChatEngine, thread: &str, provider: &str, model: &str, cwd: &Path) {
    engine
        .dispatch(command(json!({
            "type": "thread.create", "commandId": format!("create-{thread}"), "threadId": thread, "projectId": "project-1",
            "title": "Live", "modelSelection": selection(provider, model), "runtimeMode": "full-access",
            "branch": null, "worktreePath": cwd.to_string_lossy(), "createdAt": T0,
        })))
        .await
        .unwrap();
}

/// A turn as the app sends one: with the box's model.
async fn send(engine: &ChatEngine, thread: &str, id: &str, text: &str, model: Option<Value>) -> Result<(), String> {
    let mut turn = json!({
        "type": "thread.turn.start", "commandId": format!("turn-{id}"), "threadId": thread,
        "message": { "messageId": id, "role": "user", "text": text, "attachments": [] },
        "dispatchMode": "queue", "runtimeMode": "full-access", "interactionMode": "default", "createdAt": T0,
    });
    if let Some(model) = model {
        turn["modelSelection"] = model;
    }
    engine.dispatch(command(turn)).await.map(|_| ()).map_err(|e| format!("{e:#}"))
}

async fn pick(engine: &ChatEngine, thread: &str, model: Value) -> Result<(), String> {
    engine
        .dispatch(command(json!({
            "type": "thread.meta.update", "commandId": format!("meta-{}", uuid()), "threadId": thread, "modelSelection": model, "createdAt": T0,
        })))
        .await
        .map(|_| ())
        .map_err(|e| format!("{e:#}"))
}

fn uuid() -> String {
    format!("{:x}", std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos())
}

fn settled(thread: &OrchestrationThread, turns: usize) -> bool {
    let done = thread.messages.iter().filter(|m| json!(m.role) == "assistant" && !m.streaming).count() >= turns
        || thread.activities.iter().filter(|a| a.kind.contains("failed") || a.kind.contains("error")).count() > 0;
    done && thread.latest_turn.as_ref().is_some_and(|t| t.state != OrchestrationLatestTurnState::Running)
        && thread.session.as_ref().is_some_and(|s| s.status != OrchestrationSessionStatus::Running)
}

async fn wait(engine: &ChatEngine, thread: &str, done: impl Fn(&OrchestrationThread) -> bool) -> OrchestrationThread {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(240);
    loop {
        let found = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
        if done(&found) {
            return found;
        }
        assert!(tokio::time::Instant::now() < deadline, "timed out: {}", serde_json::to_string_pretty(&found).unwrap());
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
}

fn report(label: &str, thread: &OrchestrationThread) {
    println!("\n=== {label}");
    println!("selection: {}", json!(thread.model_selection));
    println!("session: {:?}", thread.session.as_ref().map(|s| (s.status, s.provider_name.clone(), s.last_error.clone())));
    for message in &thread.messages {
        println!("  {}: {}", json!(message.role), message.text.chars().take(400).collect::<String>().replace('\n', " ⏎ "));
    }
    for activity in &thread.activities {
        println!("  · {} | {} | {}", activity.kind, activity.summary, activity.payload.to_string().chars().take(300).collect::<String>());
    }
}

/// The models Claude's transcript says answered, in order.
fn claude_models(cwd: &Path) -> Vec<String> {
    let home = std::env::var("HOME").unwrap();
    let folder = Path::new(&home).join(".claude/projects").join(cwd.to_string_lossy().replace(['/', '.'], "-"));
    let mut found = Vec::new();
    for entry in std::fs::read_dir(&folder).into_iter().flatten().flatten() {
        for line in std::fs::read_to_string(entry.path()).unwrap_or_default().lines() {
            let Ok(value) = serde_json::from_str::<Value>(line) else { continue };
            if let Some(model) = value["message"]["model"].as_str() {
                if found.last().map(String::as_str) != Some(model) {
                    found.push(model.to_owned());
                }
            }
        }
    }
    found
}

#[tokio::test]
#[ignore]
async fn live_claude_model_switches() {
    let data = tempfile::tempdir().unwrap();
    let engine = engine(data.path()).await;
    let cwd = workspace("claude-switch");
    let thread = "claude-switch";
    create(&engine, thread, "claudeAgent", "haiku", &cwd).await;
    send(&engine, thread, "m1", "Reply with the word one.", Some(selection("claudeAgent", "haiku"))).await.unwrap();
    wait(&engine, thread, |t| settled(t, 1)).await;
    // Picked in the box between turns.
    println!("pick sonnet: {:?}", pick(&engine, thread, selection("claudeAgent", "sonnet")).await);
    send(&engine, thread, "m2", "Reply with the word two.", Some(selection("claudeAgent", "sonnet"))).await.unwrap();
    wait(&engine, thread, |t| settled(t, 2)).await;
    // Picked while a turn runs.
    send(&engine, thread, "m3", "Count from 1 to 40, one number per line.", Some(selection("claudeAgent", "sonnet"))).await.unwrap();
    wait(&engine, thread, |t| t.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Running)).await;
    println!("pick haiku mid-turn: {:?}", pick(&engine, thread, selection("claudeAgent", "haiku")).await);
    send(&engine, thread, "m4", "Reply with the word four.", Some(selection("claudeAgent", "haiku"))).await.unwrap();
    let done = wait(&engine, thread, |t| settled(t, 4)).await;
    report("claude switches", &done);
    println!("claude models answering: {:?}", claude_models(&cwd));
    // Another agent picked in the same chat.
    println!("pick codex: {:?}", pick(&engine, thread, selection("codex", "gpt-6-luna")).await);
    println!("send after codex pick: {:?}", send(&engine, thread, "m5", "Reply with the word five.", Some(selection("codex", "gpt-6-luna"))).await);
    tokio::time::sleep(Duration::from_secs(8)).await;
    report("claude → codex", &engine.thread(ThreadId::new(thread)).await.unwrap().unwrap());
    engine.shutdown().await;
}

#[tokio::test]
#[ignore]
async fn live_codex_model_switches() {
    let data = tempfile::tempdir().unwrap();
    let engine = engine(data.path()).await;
    let cwd = workspace("codex-switch");
    let thread = "codex-switch";
    let luna = || json!({ "provider": "codex", "model": "gpt-6-luna", "options": { "reasoningEffort": "low" } });
    let sol = || json!({ "provider": "codex", "model": "gpt-6-sol", "options": { "reasoningEffort": "low" } });
    create(&engine, thread, "codex", "gpt-6-luna", &cwd).await;
    send(&engine, thread, "m1", "Reply with the word one.", Some(luna())).await.unwrap();
    wait(&engine, thread, |t| settled(t, 1)).await;
    println!("pick sol: {:?}", pick(&engine, thread, sol()).await);
    send(&engine, thread, "m2", "Reply with the word two.", Some(sol())).await.unwrap();
    wait(&engine, thread, |t| settled(t, 2)).await;
    send(&engine, thread, "m3", "Count from 1 to 40, one number per line.", Some(sol())).await.unwrap();
    wait(&engine, thread, |t| t.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Running)).await;
    println!("pick luna mid-turn: {:?}", pick(&engine, thread, luna()).await);
    send(&engine, thread, "m4", "Reply with the word four.", Some(luna())).await.unwrap();
    let done = wait(&engine, thread, |t| settled(t, 4)).await;
    report("codex switches", &done);
    engine.shutdown().await;
}

/// What each CLI does with a `/` command sent as a message.
#[tokio::test]
#[ignore]
async fn live_slash_commands_as_messages() {
    let data = tempfile::tempdir().unwrap();
    let engine = engine(data.path()).await;
    let only: Option<String> = std::env::var("CASCADE_LIVE_ONLY").ok();
    let cases: &[(&str, &str, &[&str])] = &[
        ("claudeAgent", "haiku", &["/model sonnet", "/context", "/cost", "/usage", "/effort low", "/fast", "/mcp", "/rename Live", "/status", "/help", "/clear", "/permissions"]),
        ("codex", "gpt-6-luna", &["/model", "/status", "/diff", "/mcp", "/approvals"]),
    ];
    for (provider, model, commands) in cases {
        for (index, text) in commands.iter().enumerate() {
            if only.as_deref().is_some_and(|only| !text.contains(only)) {
                continue;
            }
            let thread = format!("slash-{provider}-{index}");
            let cwd = workspace(&thread);
            create(&engine, &thread, provider, model, &cwd).await;
            send(&engine, &thread, "m1", text, Some(selection(provider, model))).await.unwrap();
            // A command the bridge refuses (`/clear`, which the app turns into a new chat first) leaves the session in error.
            let done = wait(&engine, &thread, |t| {
                settled(t, 1)
                    || t.session.as_ref().is_some_and(|s| {
                        s.status == OrchestrationSessionStatus::Error || s.status == OrchestrationSessionStatus::Ready && t.latest_turn.is_some()
                    })
            })
            .await;
            report(&format!("{provider} {text}"), &done);
        }
    }
    engine.shutdown().await;
}

/// Another agent's model picked in a started chat: refused there, and the app goes on in a fork with that agent, which is told
/// what was said.
#[tokio::test]
#[ignore]
async fn live_another_agent_goes_on_in_a_fork() {
    let data = tempfile::tempdir().unwrap();
    let engine = engine(data.path()).await;
    let cwd = workspace("handoff");
    let source = "handoff-claude";
    create(&engine, source, "claudeAgent", "haiku", &cwd).await;
    send(&engine, source, "m1", "Remember the word PELICAN. Reply with: ok", Some(selection("claudeAgent", "haiku"))).await.unwrap();
    let done = wait(&engine, source, |t| settled(t, 1)).await;
    println!("pick codex in the Claude chat: {:?}", pick(&engine, source, selection("codex", "gpt-6-luna")).await);
    let messages: Vec<Value> = done
        .messages
        .iter()
        .filter(|m| !m.streaming)
        .map(|m| json!({ "messageId": m.id, "role": m.role, "text": m.text, "streaming": false, "source": "native",
            "createdAt": m.created_at, "updatedAt": m.updated_at }))
        .collect();
    let fork = "handoff-codex";
    engine
        .dispatch(command(json!({
            "type": "thread.fork.create", "commandId": "fork-1", "threadId": fork, "sourceThreadId": source, "projectId": "project-1",
            "title": "Live", "modelSelection": { "provider": "codex", "model": "gpt-6-luna", "options": { "reasoningEffort": "low" } },
            "runtimeMode": "full-access", "interactionMode": "default", "importedMessages": messages, "envMode": "local",
            "branch": null, "worktreePath": cwd.to_string_lossy(), "createdAt": T0,
        })))
        .await
        .unwrap();
    // A command the bridge runs goes bare, recap or not, and the recap waits for the next message.
    std::fs::write(cwd.join("math.py"), "def add(a, b):\n    return a - b\n").unwrap();
    send(&engine, fork, "f0", "/review", None).await.unwrap();
    let reviewed = wait(&engine, fork, |t| settled(t, 2)).await;
    report("codex /review first in the fork", &reviewed);
    send(&engine, fork, "f1", "What word did I ask you to remember? Reply with that word only.", None).await.unwrap();
    let done = wait(&engine, fork, |t| settled(t, 3)).await;
    report("handoff to codex", &done);
    engine.shutdown().await;
}

/// Codex's own review, as `/review` asks for it, and `@path` in a message to each CLI.
#[tokio::test]
#[ignore]
async fn live_review_and_mentions() {
    let data = tempfile::tempdir().unwrap();
    let engine = engine(data.path()).await;
    let cwd = workspace("review");
    std::fs::write(cwd.join("notes.txt"), "The secret word is MARMOT.\n").unwrap();
    std::fs::write(cwd.join("math.py"), "def add(a, b):\n    return a - b\n").unwrap();
    let thread = "review-codex";
    create(&engine, thread, "codex", "gpt-6-luna", &cwd).await;
    engine
        .dispatch(command(json!({
            "type": "thread.turn.start", "commandId": "turn-r1", "threadId": thread,
            // Typed as in the box: the ACP bridge runs it as Codex's own review.
            "message": { "messageId": "r1", "role": "user", "text": "/review look only at math.py", "attachments": [] },
            "modelSelection": { "provider": "codex", "model": "gpt-6-luna", "options": { "reasoningEffort": "low" } },
            "dispatchMode": "queue", "runtimeMode": "full-access", "interactionMode": "default", "createdAt": T0,
        })))
        .await
        .unwrap();
    let done = wait(&engine, thread, |t| settled(t, 1)).await;
    report("codex review", &done);
    for (provider, model) in [("claudeAgent", "haiku"), ("codex", "gpt-6-luna")] {
        let thread = format!("mention-{provider}");
        create(&engine, &thread, provider, model, &cwd).await;
        send(&engine, &thread, "m1", "What is the secret word in @notes.txt? Reply with the word only.", Some(selection(provider, model))).await.unwrap();
        let done = wait(&engine, &thread, |t| settled(t, 1)).await;
        report(&format!("{provider} @notes.txt"), &done);
    }
    engine.shutdown().await;
}

/// A message queued behind a long turn, then steered: it goes into that turn, which answers it, and no turn of its own follows.
async fn steer_queued(provider: &str, model: &str) {
    let data = tempfile::tempdir().unwrap();
    let engine = engine(data.path()).await;
    let cwd = workspace(&format!("steer-{provider}"));
    let thread = format!("steer-{provider}");
    create(&engine, &thread, provider, model, &cwd).await;
    send(&engine, &thread, "m1", "Run the shell command `sleep 25`, then reply with the word DONE.", Some(selection(provider, model))).await.unwrap();
    wait(&engine, &thread, |t| t.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Running && s.active_turn_id.is_some())).await;
    send(&engine, &thread, "m2", "Also say the word ORCA in your reply.", Some(selection(provider, model))).await.unwrap();
    let queued = engine.thread(ThreadId::new(&thread)).await.unwrap().unwrap();
    println!("m2 before steer: startsNewTurn {:?}", queued.messages.iter().find(|m| m.id.as_str() == "m2").and_then(|m| m.starts_new_turn));
    tokio::time::sleep(Duration::from_secs(3)).await;
    engine
        .dispatch(command(json!({ "type": "thread.turn.steer", "commandId": "steer-m2", "threadId": thread, "messageId": "m2", "createdAt": T0 })))
        .await
        .unwrap();
    let done = wait(&engine, &thread, |t| settled(t, 1)).await;
    tokio::time::sleep(Duration::from_secs(5)).await;
    let done = engine.thread(ThreadId::new(&thread)).await.unwrap().unwrap_or(done);
    report(&format!("{provider} steer"), &done);
    let m2 = done.messages.iter().find(|m| m.id.as_str() == "m2").unwrap();
    assert_eq!(m2.starts_new_turn, Some(false), "steered into the turn at work");
    let said: String = done.messages.iter().filter(|m| json!(m.role) == "assistant").map(|m| m.text.clone()).collect();
    assert!(said.contains("ORCA"), "the turn answered the steer: {said}");
    assert_eq!(done.checkpoints.len().max(1), 1, "no turn of its own followed");
    engine.shutdown().await;
}

#[tokio::test]
#[ignore]
async fn live_claude_steers_a_queued_message() {
    steer_queued("claudeAgent", "haiku").await;
}

#[tokio::test]
#[ignore]
async fn live_codex_steers_a_queued_message() {
    steer_queued("codex", "gpt-6-luna").await;
}

/// A Stop with a message queued, as the chat does it for each agent (`AgentDriver.stopGivesBackQueued`): Codex's takes the
/// queue back first, so the stopped turn's end starts nothing; Claude's lets the queued message run next, as its CLI does.
async fn stop_with_queue(provider: &str, model: &str, takes_back: bool) {
    let data = tempfile::tempdir().unwrap();
    let engine = engine(data.path()).await;
    let cwd = workspace(&format!("stop-{provider}"));
    let thread = format!("stop-{provider}");
    create(&engine, &thread, provider, model, &cwd).await;
    send(&engine, &thread, "m1", "Run the shell command `sleep 25`, then reply with the word DONE.", Some(selection(provider, model))).await.unwrap();
    wait(&engine, &thread, |t| t.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Running && s.active_turn_id.is_some())).await;
    send(&engine, &thread, "m2", "Reply with only the word OTTER.", Some(selection(provider, model))).await.unwrap();
    wait(&engine, &thread, |t| t.queued_message_ids.iter().any(|id| id.as_str() == "m2")).await;
    tokio::time::sleep(Duration::from_secs(3)).await;
    if takes_back {
        engine
            .dispatch(command(json!({ "type": "thread.turn.unqueue", "commandId": "take-back", "threadId": thread, "createdAt": T0 })))
            .await
            .unwrap();
    }
    engine
        .dispatch(command(json!({ "type": "thread.turn.interrupt", "commandId": "stop", "threadId": thread, "createdAt": T0 })))
        .await
        .unwrap();
    let said = |t: &OrchestrationThread| t.messages.iter().filter(|m| json!(m.role) == "assistant").map(|m| m.text.clone()).collect::<String>();
    if takes_back {
        tokio::time::sleep(Duration::from_secs(20)).await;
        let done = engine.thread(ThreadId::new(&thread)).await.unwrap().unwrap();
        report(&format!("{provider} stop, queue taken back"), &done);
        assert!(!done.messages.iter().any(|m| m.id.as_str() == "m2"), "taken out of the conversation");
        assert!(done.queued_message_ids.is_empty());
        assert!(!said(&done).contains("OTTER"), "nothing ran after the Stop");
        assert_ne!(done.session.as_ref().map(|s| s.status), Some(OrchestrationSessionStatus::Running));
    } else {
        let done = wait(&engine, &thread, |t| said(t).contains("OTTER") && settled(t, 1)).await;
        report(&format!("{provider} stop, queue goes on"), &done);
        assert!(done.queued_message_ids.is_empty());
    }
    engine.shutdown().await;
}

#[tokio::test]
#[ignore]
async fn live_claude_stop_lets_the_queue_go_on() {
    stop_with_queue("claudeAgent", "haiku", false).await;
}

#[tokio::test]
#[ignore]
async fn live_codex_stop_takes_the_queue_back() {
    stop_with_queue("codex", "gpt-6-luna", true).await;
}
