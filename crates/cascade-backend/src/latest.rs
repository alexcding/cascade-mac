//! What was last said in each session and chat, and when: the second line of their rows in the
//! app's sidebar. A session's is read off the end of the transcript its CLI writes, a chat's from
//! the chat engine's messages, so both are there after a relaunch and for a stopped session.

use std::path::{Path, PathBuf};

use axum::{extract::State, Json};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::{
    agents::{conversation_in, one_line, transcript_path, Agent},
    search::SessionRef,
    AppState,
};

#[derive(Deserialize)]
pub struct LatestRequest {
    #[serde(default)]
    sessions: Vec<SessionRef>,
    #[serde(default)]
    chats: Vec<String>,
}

/// `POST /api/latest` `{sessions, chats}` → `{"latest": [{kind: "chat"|"session", id, text, at}]}`,
/// `at` an ISO time or null. One nothing was said in yet is left out.
pub async fn latest(State(app): State<AppState>, Json(request): Json<LatestRequest>) -> Json<Value> {
    let said = |kind: &str, id: &str, text: &str, at: Value| {
        let text = one_line(text);
        (!text.is_empty()).then(|| json!({"kind": kind, "id": id, "text": text, "at": at}))
    };
    let mut latest: Vec<Value> = tokio::task::spawn_blocking(move || {
        let Some(home) = crate::agents::home() else { return Vec::new() };
        let read = |session: &SessionRef| {
            let (agent, path) = transcript_of(&home, session)?;
            let (text, at) = crate::agents::transcript_latest(&path, agent, &session.worktree)?;
            said("session", &session.id, &text, at)
        };
        request.sessions.iter().filter_map(read).collect()
    })
    .await
    .unwrap_or_default();
    if let Some(engine) = app.chat.engine().filter(|_| !request.chats.is_empty()) {
        match engine.latest_messages(request.chats).await {
            Ok(messages) => latest.extend(messages.into_iter().filter_map(|(id, text, at)| said("chat", &id, &text, json!(at)))),
            Err(error) => tracing::warn!("latest: the chats could not be read: {error}"),
        }
    }
    Json(json!({"latest": latest}))
}

/// The transcript of the session's own conversation once the app knows it, never the worktree's newest: a chat
/// in the same worktree and an agent's subagents write theirs beside it. Until then, the newest.
fn transcript_of(home: &Path, session: &SessionRef) -> Option<(Agent, PathBuf)> {
    match session.conversation.as_deref().filter(|id| !id.is_empty()) {
        Some(id) => {
            let agent = Agent::of(&session.cli)?;
            Some((agent, conversation_in(home, agent, &session.worktree, id)?))
        }
        None => transcript_path(home, &session.cli, &session.worktree, None),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agents::transcript_latest;

    #[test]
    fn a_message_is_told_on_one_line_without_its_markdown() {
        assert_eq!(one_line("## Done\n\n- **All** `48` tests pass\n```\nx * y\n```\n"), "Done All 48 tests pass x * y");
        assert_eq!(one_line(" \n"), "");
        assert_eq!(one_line(&"好".repeat(500)).chars().count(), 200);
    }

    // A pane's chat or a subagent in the same worktree writes a newer file, which is not the session's.
    #[test]
    fn a_codex_sessions_transcript_is_its_own_conversations() {
        let home = tempfile::tempdir().unwrap();
        let day = home.path().join(".codex/sessions/2026/12/24");
        std::fs::create_dir_all(&day).unwrap();
        let write = |id: &str| {
            let path = day.join(format!("rollout-2026-12-24T10-00-00-{id}.jsonl"));
            std::fs::write(&path, json!({"type":"session_meta","payload":{"id":id,"cwd":"/w"}}).to_string() + "\n").unwrap();
            path
        };
        let own = write("own");
        write("other");
        let session = |conversation: Option<&str>| SessionRef {
            id: "s".into(), cli: "codex".into(), worktree: "/w".into(), conversation: conversation.map(Into::into),
        };
        assert_eq!(transcript_of(home.path(), &session(Some("own"))).unwrap().1, own);
        assert!(transcript_of(home.path(), &session(Some("gone"))).is_none(), "no other stands in for it");
        assert!(transcript_of(home.path(), &session(None)).is_some());
    }

    // The last text said, by either side, past the tool calls after it, however long they are.
    #[test]
    fn a_sessions_latest_is_the_last_thing_said() {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("t.jsonl");
        let user = |content: Value, at: &str| json!({"type":"user","uuid":at,"timestamp":at,"message":{"role":"user","content":content}}).to_string() + "\n";
        let agent = |content: Value, at: &str| json!({"type":"assistant","uuid":at,"timestamp":at,"message":{"role":"assistant","content":content}}).to_string() + "\n";
        std::fs::write(&path, "").unwrap();
        assert_eq!(transcript_latest(&path, Agent::Claude, "/w"), None, "nothing said yet");
        let asked = user(json!("fix it"), "2026-10-01T10:00:00Z");
        std::fs::write(&path, &asked).unwrap();
        assert_eq!(transcript_latest(&path, Agent::Claude, "/w"), Some(("fix it".into(), json!("2026-10-01T10:00:00Z"))));
        let said = agent(json!([{"type":"text","text":"Looking."}]), "2026-10-01T10:01:00Z");
        let call = agent(json!([{"type":"tool_use","id":"t","name":"Bash","input":{"command":"ls"}}]), "2026-10-01T10:02:00Z");
        let output = user(json!([{"type":"tool_result","tool_use_id":"t","content":"x".repeat(600_000)}]), "2026-10-01T10:03:00Z");
        std::fs::write(&path, format!("{asked}{said}{call}{output}")).unwrap();
        assert_eq!(transcript_latest(&path, Agent::Claude, "/w").unwrap().0, "Looking.");
    }
}
