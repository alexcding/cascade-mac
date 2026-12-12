//! A session's name: what the sidebar calls it. Without one the sidebar falls back to the
//! worktree's folder, the branch slug cut from the first prompt (`fix-the-login-crash-on-ios`).
//!
//! - A session started from a page takes the page's own title at once: a pull request's number
//!   and title (`#482 Fix login crash`), an issue's or a Jira ticket's title as the app already
//!   wrote it (`#12 …`, `PROJ-123 …`). No model is asked.
//! - A session started from a typed prompt is named by a model in the background, a few seconds
//!   after it starts (Synara's first-turn thread title, `ProviderCommandReactor.ts`, with a prompt
//!   of its own: one title for the whole task, never a list of steps).
//!
//! Either way the name is written only while the session has none, so a rename made meanwhile
//! wins, and a session removed meanwhile is not brought back.
//!
//! - The Rename prompt's Generate asks for one on demand, from what the session is about by now
//!   (`suggest`): its page or first prompt, the agent's conversation so far, its branch and its
//!   commits and changed files. The session's own CLI writes it, as the background name is
//!   written; it is handed back unsaved, for the person to keep, edit or cancel.

use cascade_chat::text_generation::{
    is_usable_generated_thread_title, limit_section, sanitize_generated_thread_title,
};

use std::{path::Path, time::Duration};

use axum::{
    extract::{Path as UrlPath, State},
    Json,
};
use serde_json::{json, Value};

use crate::{
    chat::titles,
    cli,
    error::ApiError,
    AppState, Event, Session,
};

type ApiResult<T> = Result<Json<T>, ApiError>;

/// The prompt a typed task is named with. Synara's thread-title prompt asks for a summary of the
/// request, which for a task of several steps reads as a list of them ("Redesign cancel button,
/// move recording time"); a session is one piece of work, and is named as one.
pub(crate) fn session_name_prompt(message: &str) -> String {
    [
        "You name coding sessions. Each session is one task a developer asked an AI agent to do.",
        "Return a JSON object with key: title.",
        "Respond with only the JSON object, no prose and no code fences.",
        "Rules:",
        "- Write a real title for the whole task, as a good pull request or issue title would be: 3-6 words naming its main goal.",
        "- Never list several steps or tasks. No commas, semicolons, slashes, ampersands or dashes; do not join two tasks with \"and\".",
        "- When the message asks for several things, name the goal they share, not the first step.",
        "- Be specific: keep distinguishing identifiers from the message (PR/issue numbers, branch, file, feature or product names, error codes).",
        "- Fix spelling mistakes from the message, but never add details the message does not say.",
        "- Sentence case: capitalize the first word and proper nouns only. No quotes, markdown, emoji or trailing punctuation.",
        "- Never a generic title such as Session, Task, Chat or Update.",
        "",
        "User message:",
        &limit_section(message.trim(), 8_000),
    ]
    .join("\n")
}

/// The prompt a running session is renamed with: what it is about by now, of which `context` is
/// what Cascade knows (`session_context`).
pub(crate) fn rename_prompt(context: &str) -> String {
    [
        "You name coding sessions. Each session is one task a developer is doing with an AI agent.",
        "Name this session for what it is about now, from its context below: the work its conversation and changes show, not only how it started.",
        "Return a JSON object with key: title.",
        "Respond with only the JSON object, no prose and no code fences.",
        "Rules:",
        "- Write a real title for the whole task, as a good pull request title would be: 3-6 words naming its main goal.",
        "- Never list several steps or tasks. No commas, semicolons, slashes, ampersands or dashes; do not join two tasks with \"and\".",
        "- Be specific: keep distinguishing identifiers (PR/issue numbers, file, feature or product names, error codes).",
        "- Fix spelling mistakes, but never add details the context does not say.",
        "- Sentence case: capitalize the first word and proper nouns only. No quotes, markdown, emoji or trailing punctuation.",
        "- Never a generic title such as Session, Task, Chat or Update.",
        "",
        "Session context:",
        &limit_section(context.trim(), 12_000),
    ]
    .join("\n")
}

/// How long the git reads behind a generated name may take.
const GIT_TIMEOUT: Duration = Duration::from_secs(5);
/// The most of the person's messages a generated name reads, the latest kept.
const MESSAGES: usize = 12;

/// What a session is about, as text for `rename_prompt`: its page or first prompt, the person's
/// messages to its agent, its branch, the commits on it no remote has and the files it changed.
/// Whatever cannot be read is left out.
pub(crate) async fn session_context(session: &Session) -> String {
    let mut parts = Vec::new();
    if !session.title.trim().is_empty() {
        parts.push(format!("Started from: {}", limit_section(session.title.trim(), 1_000)));
    }
    if !session.url.trim().is_empty() && !session.url.starts_with("session:") {
        parts.push(format!("Page: {}", session.url.trim()));
    }
    if !session.branch.trim().is_empty() {
        parts.push(format!("Branch: {}", session.branch.trim()));
    }
    let messages = conversation_messages(session).await;
    if !messages.is_empty() {
        parts.push(format!("The developer's messages to the agent, oldest first:\n{}", messages.join("\n")));
    }
    let worktree = Path::new(&session.worktree);
    if worktree.is_dir() {
        // The commits no remote has, which are the branch's own only where there is a remote:
        // without one they are the whole history, which says nothing of this session.
        let remotes = cli::run_in("git", ["remote"], GIT_TIMEOUT, Some(worktree)).await.unwrap_or_default();
        if !remotes.trim().is_empty() {
            if let Ok(log) = cli::run_in("git", ["log", "--format=%s", "-n", "15", "HEAD", "--not", "--remotes"], GIT_TIMEOUT, Some(worktree)).await {
                if !log.trim().is_empty() {
                    parts.push(format!("Commits on the branch:\n{}", log.trim()));
                }
            }
        }
        if let Ok(status) = cli::run_in("git", ["status", "--short", "--untracked-files=normal"], GIT_TIMEOUT, Some(worktree)).await {
            let files: Vec<&str> = status.lines().take(40).collect();
            if !files.is_empty() {
                parts.push(format!("Uncommitted changes:\n{}", files.join("\n")));
            }
        }
    }
    parts.join("\n\n")
}

/// The person's messages in the session's agent conversation, the latest `MESSAGES`, each cut short.
/// Only the conversation the session names: without its ID the worktree's newest would be read,
/// which may be another one's (a chat's in the same folder).
async fn conversation_messages(session: &Session) -> Vec<String> {
    if session.session_id.trim().is_empty() {
        return Vec::new();
    }
    let query = json!({ "cli": session.cli, "worktree": session.worktree, "session": session.session_id });
    let Ok(query) = serde_json::from_value::<crate::agents::TranscriptQuery>(query) else { return Vec::new() };
    let found = tokio::task::spawn_blocking(move || crate::agents::transcript(&query)).await.ok().flatten();
    let Some((_, found)) = found else { return Vec::new() };
    let mut messages: Vec<String> = found["turns"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|turn| turn["role"] == "user")
        .filter_map(|turn| {
            let text: Vec<&str> = turn["blocks"]
                .as_array()?
                .iter()
                .filter(|block| block["type"] == "text")
                .filter_map(|block| block["text"].as_str())
                .collect();
            let text = text.join(" ");
            let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
            (!text.is_empty()).then(|| format!("- {}", limit_section(&text, 600)))
        })
        .collect();
    let skip = messages.len().saturating_sub(MESSAGES);
    messages.drain(..skip);
    messages
}

/// `POST /api/tasks/{id}/name`: a name for the session from what it is about now, written by its
/// own CLI, not saved: `{"name"}`. The Rename prompt's Generate puts it in the field.
pub async fn suggest(State(app): State<AppState>, UrlPath(id): UrlPath<String>) -> ApiResult<Value> {
    let session = app.db.task(&id).await?.ok_or_else(|| ApiError::not_found("Session not found"))?;
    let context = session_context(&session).await;
    if context.trim().is_empty() {
        return Err(ApiError::bad_request("This session has nothing yet to name it by."));
    }
    let raw = titles::title_by(titles::TitleCli::of_session(&session.cli), &rename_prompt(&context))
        .await
        .map_err(|error| ApiError::status(axum::http::StatusCode::BAD_GATEWAY, format!("The agent's CLI could not name the session: {error}")))?;
    let name = tidy_session_name(&raw)
        .ok_or_else(|| ApiError::status(axum::http::StatusCode::BAD_GATEWAY, format!("The agent's CLI gave no usable name: {raw:?}")))?;
    Ok(Json(json!({ "name": name })))
}

/// Words a title does not end on.
const DANGLING: [&str; 12] = ["and", "or", "for", "with", "to", "of", "the", "a", "an", "in", "on", "from"];

/// What the model answered, as a name: one title, not a list. A clause after a comma or a
/// semicolon is dropped (the model was told not to write one), list marks become spaces, and the
/// rest is held to six words and sixty characters. None when nothing usable is left.
pub(crate) fn tidy_session_name(raw: &str) -> Option<String> {
    let unlisted: String = first_clause(raw.trim())
        .chars()
        .map(|c| if matches!(c, '/' | '&' | '|' | '—' | '–') { ' ' } else { c })
        .collect();
    let unlisted = unlisted.replace(" - ", " ");
    let name = sanitize_generated_thread_title(&unlisted);
    let mut words: Vec<&str> = name.split_whitespace().collect();
    // Past sixty characters the title was cut mid-word and marked "...": the cut word goes.
    if name.ends_with("...") && words.len() > 1 {
        words.pop();
    }
    let name = words.join(" ");
    let mut words: Vec<&str> = name.trim_end_matches(['.', '!', '?', ':', '-']).split_whitespace().collect();
    // Six words cut from seven can end on a joint ("… incomplete work and").
    while words.len() > 1 && DANGLING.contains(&words[words.len() - 1].to_lowercase().as_str()) {
        words.pop();
    }
    let name = words.join(" ");
    (is_usable_generated_thread_title(&name) && !matches!(name.to_lowercase().as_str(), "task" | "update" | "new task"))
        .then_some(name)
}

/// The text before the first semicolon, or the first comma that is not inside a number
/// (`10,000`).
fn first_clause(text: &str) -> &str {
    let chars: Vec<(usize, char)> = text.char_indices().collect();
    for (index, &(at, c)) in chars.iter().enumerate() {
        let in_number = c == ','
            && index > 0
            && chars[index - 1].1.is_ascii_digit()
            && chars.get(index + 1).is_some_and(|(_, next)| next.is_ascii_digit());
        if c == ';' || (c == ',' && !in_number) {
            return &text[..at];
        }
    }
    text
}

/// A page session's name from what the page was resolved to: a pull request's number and title,
/// an issue's or a ticket's title as the app wrote it. None for a session from a typed prompt.
pub(crate) fn page_name(kind: &str, url: &str, title: &str) -> Option<String> {
    let title = title.trim();
    match kind {
        "github" => {
            let number = pull_request_number(url)?;
            Some(if title.is_empty() { format!("#{number}") } else { format!("#{number} {title}") })
        }
        "issue" | "jira" => (!title.is_empty()).then(|| title.to_owned()),
        _ => None,
    }
}

/// `482` in `https://github.com/owner/repo/pull/482` (and `/pull/482/files`).
fn pull_request_number(url: &str) -> Option<u64> {
    let mut segments = url.split(['/', '?', '#']);
    segments.by_ref().find(|segment| *segment == "pull")?;
    segments.next()?.parse().ok()
}

/// Names the session from its typed prompt in the background, and tells the app when it did.
/// A test's scripted runner goes with the task.
pub(crate) fn name_in_background(app: AppState, id: String, prompt: String, agent: String) {
    let runner = cli::inherited();
    tokio::spawn(async move {
        let work = name_from_prompt(app, id, prompt, agent);
        match runner {
            Some(runner) => cli::scoped(runner, work).await,
            None => work.await,
        }
    });
}

async fn name_from_prompt(app: AppState, id: String, prompt: String, agent: String) {
    let raw = match titles::title_by(titles::TitleCli::of_session(&agent), &session_name_prompt(&prompt)).await {
        Ok(raw) => raw,
        Err(error) => {
            tracing::info!(session = %id, "session left on its branch name: {error}");
            return;
        }
    };
    let Some(name) = tidy_session_name(&raw) else {
        tracing::info!(session = %id, "session left on its branch name: no usable title in {raw:?}");
        return;
    };
    match app.db.name_task_if_unnamed(&id, &name).await {
        Ok(true) => app.publish(Event::Tasks),
        Ok(false) => {}
        Err(error) => tracing::warn!(session = %id, "could not save the session's name: {error}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_name_is_one_title_not_a_list() {
        assert_eq!(tidy_session_name("Redesign cancel button, move recording time").as_deref(), Some("Redesign cancel button"));
        assert_eq!(tidy_session_name("Fix login; add tests").as_deref(), Some("Fix login"));
        assert_eq!(tidy_session_name("Pull main & Synara release").as_deref(), Some("Pull main Synara release"));
        assert_eq!(tidy_session_name("Audit features - find flaws").as_deref(), Some("Audit features find flaws"));
        assert_eq!(tidy_session_name("\"Protect app from decoding.\"").as_deref(), Some("Protect app from decoding"));
        // A number keeps its thousands separator.
        assert_eq!(tidy_session_name("Raise 10,000 row export limit").as_deref(), Some("Raise 10,000 row export limit"));
        // Cut at sixty characters: the word the cut went through goes, with no stray "...".
        assert_eq!(
            tidy_session_name("Internationalization infrastructure reorganization documentation implementation verification").as_deref(),
            Some("Internationalization infrastructure reorganization")
        );
        // Seven words are cut to six, and the joint the cut leaves goes too.
        assert_eq!(tidy_session_name("Review features for incomplete work and flaws").as_deref(), Some("Review features for incomplete work"));
    }

    #[test]
    fn nothing_usable_is_no_name() {
        for raw in ["", "   ", "Session", "new thread", "Task", ", leading comma"] {
            assert_eq!(tidy_session_name(raw), None, "{raw:?}");
        }
    }

    #[test]
    fn a_page_names_its_session() {
        assert_eq!(page_name("github", "https://github.com/o/r/pull/482", "Fix login crash").as_deref(), Some("#482 Fix login crash"));
        assert_eq!(page_name("github", "https://github.com/o/r/pull/7/files", "").as_deref(), Some("#7"));
        assert_eq!(page_name("github", "https://github.com/o/r/issues/7", "Odd"), None);
        assert_eq!(page_name("issue", "https://github.com/o/r/issues/12", "#12 Sidebar scroll").as_deref(), Some("#12 Sidebar scroll"));
        assert_eq!(page_name("jira", "https://x.atlassian.net/browse/P-1", "P-1 Export CSV").as_deref(), Some("P-1 Export CSV"));
        assert_eq!(page_name("session", "session:abc", "fix the thing"), None);
    }

    use std::sync::Arc;

    use axum::{body::Body, http::Request};
    use tower::ServiceExt;

    async fn ask(router: axum::Router, id: &str) -> (u16, Value) {
        let request = Request::post(format!("/api/tasks/{id}/name")).body(Body::empty()).unwrap();
        let response = router.oneshot(request).await.unwrap();
        let code = response.status().as_u16();
        let bytes = http_body_util::BodyExt::collect(response.into_body()).await.unwrap().to_bytes();
        (code, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
    }

    #[tokio::test]
    async fn generate_names_a_session_from_what_it_is_about_and_saves_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let worktree = dir.path().join("fix-login");
        std::fs::create_dir_all(&worktree).unwrap();
        let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
        let session = Session {
            id: "s1".into(), project_id: "p".into(), workspace: "/w".into(),
            worktree: worktree.to_string_lossy().into_owned(), branch: "fix-login".into(),
            title: "fix the login".into(), cli: "claude".into(), ..Default::default()
        };
        assert!(app.db.upsert_task(&session).await.unwrap());
        let envelope = json!({ "type": "result", "is_error": false, "structured_output": { "title": "Keep iOS login alive after resume" } }).to_string();
        let runner = Arc::new(
            cli::ScriptedRunner::new()
                .on("git", |args| {
                    let args: Vec<String> = args.iter().map(|arg| arg.to_string_lossy().into_owned()).collect();
                    match args[0].as_str() {
                        "remote" => Some(Ok(b"origin\n".to_vec())),
                        "log" => Some(Ok(b"Refresh the token on resume\nAdd a login test\n".to_vec())),
                        "status" => Some(Ok(b" M Sources/Auth/Session.swift\n".to_vec())),
                        _ => None,
                    }
                })
                .on("claude", move |_| Some(Ok(envelope.clone().into_bytes()))),
        );
        let scripted: Arc<dyn cli::CommandRunner> = runner.clone();

        let (code, body) = cli::scoped(scripted, ask(crate::build_app(app.clone()), "s1")).await;

        assert_eq!(code, 200, "{body}");
        assert_eq!(body["name"], "Keep iOS login alive after resume");
        assert_eq!(app.db.task("s1").await.unwrap().unwrap().name, "", "only Rename saves it");
        let asked = runner.asked.lock().unwrap().clone();
        let call = asked.iter().find(|call| call.program == "claude").expect("its own CLI was asked");
        let prompt = String::from_utf8(call.input.clone().unwrap()).unwrap();
        assert!(prompt.starts_with("You name coding sessions."), "{prompt}");
        for part in ["Started from: fix the login", "Branch: fix-login", "Refresh the token on resume", "M Sources/Auth/Session.swift"] {
            assert!(prompt.contains(part), "{part} in {prompt}");
        }
    }

    #[tokio::test]
    async fn generate_answers_with_why_it_could_not() {
        let dir = tempfile::tempdir().unwrap();
        let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
        let router = crate::build_app(app.clone());
        let runner: Arc<dyn cli::CommandRunner> = Arc::new(cli::ScriptedRunner::new());

        let (code, _) = cli::scoped(runner.clone(), ask(router.clone(), "missing")).await;
        assert_eq!(code, 404);

        // Nothing to name it by: no page or prompt, no branch, no folder.
        let bare = Session { id: "bare".into(), project_id: "p".into(), workspace: "/w".into(), worktree: "/nowhere/at/all".into(), cli: "claude".into(), ..Default::default() };
        assert!(app.db.upsert_task(&bare).await.unwrap());
        let (code, body) = cli::scoped(runner.clone(), ask(router.clone(), "bare")).await;
        assert_eq!(code, 400, "{body}");

        // A CLI that cannot answer is said, not taken for a name.
        let named = Session { title: "fix the login".into(), ..bare.clone() };
        let named = Session { id: "named".into(), ..named };
        assert!(app.db.upsert_task(&named).await.unwrap());
        let failing: Arc<dyn cli::CommandRunner> = Arc::new(
            cli::ScriptedRunner::new().on("claude", |_| Some(Err(cli::Failed::from("not signed in")))).on("codex", |_| Some(Err(cli::Failed::from("not installed")))),
        );
        let (code, body) = cli::scoped(failing, ask(router, "named")).await;
        assert_eq!(code, 502, "{body}");
        assert!(body["error"].as_str().unwrap().contains("could not name"), "{body}");
    }

    #[tokio::test]
    async fn a_repo_with_no_remote_gives_no_commits_and_an_unknown_conversation_no_messages() {
        let dir = tempfile::tempdir().unwrap();
        let session = Session {
            worktree: dir.path().to_string_lossy().into_owned(), branch: "local".into(), cli: "claude".into(), ..Default::default()
        };
        let runner: Arc<dyn cli::CommandRunner> = Arc::new(cli::ScriptedRunner::new().on("git", |args| {
            match args[0].to_string_lossy().as_ref() {
                "remote" => Some(Ok(Vec::new())),
                "log" => Some(Ok(b"Initial import of the whole history\n".to_vec())),
                "status" => Some(Ok(Vec::new())),
                _ => None,
            }
        }));

        let context = cli::scoped(runner, session_context(&session)).await;

        assert_eq!(context, "Branch: local", "only what is the session's own: {context}");
    }

    #[test]
    fn the_rename_prompt_names_the_work_now_from_its_context() {
        let prompt = rename_prompt("Branch: fix-login");
        assert!(prompt.contains("for what it is about now"));
        assert!(prompt.ends_with("Session context:\nBranch: fix-login"));
    }

    #[test]
    fn the_prompt_asks_for_one_title_and_carries_the_message() {
        let prompt = session_name_prompt("  pull latest mian  ");
        assert!(prompt.starts_with("You name coding sessions."));
        assert!(prompt.contains("Never list several steps"));
        assert!(prompt.ends_with("User message:\npull latest mian"));
    }
}
