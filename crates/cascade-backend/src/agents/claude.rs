use super::{
    newest_jsonl, percent,
    prompt::{self, Choice, Prompt, Question, QuestionOption, Reply},
    tail, AgentProbe, Hooks, Profile,
};
use crate::cli;
use serde_json::{json, Value};
use std::{
    fs,
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

pub struct Claude;

/// Where the app's status line wrapper leaves what Claude Code told it, one file per task.
const STATUS_DIR: &str = "Library/Application Support/Cascade/statusline";

/// The kinds of `background_tasks` that are Claude's own upkeep, never the agent at work.
const UPKEEP: [&str; 2] = ["dream", "memory"];

impl AgentProbe for Claude {
    /// Over `claude -p`'s stream-json. A headless run is sent no pictures, so they have nowhere of their own.
    fn acp() -> (cascade_chat::provider::acp::AcpAgent, Box<dyn cascade_chat::provider::adapter::ProviderAdapter>) {
        (cascade_chat::provider::acp::AcpAgent::Claude, Box::new(cascade_chat::provider::claude::ClaudeAdapter::new(std::env::temp_dir())))
    }

    /// Claude Code keeps what is typed while it works (`queue-operation` in its transcript) and
    /// takes it in mid-turn, as a `queued_command` attachment, or when the turn ends.
    const PROFILE: Profile = Profile {
        id: "claude", command: "claude", queues_mid_turn: true, queue_key: "\r", chat_provider: "claudeAgent",
        display_name: "Claude Code",
        compact_prompt: Some("/compact"),
    };
    /// Checked against Claude Code 2.1.278: it reports `SessionStart` at launch, `/resume` and
    /// `/clear`, and a nested `claude -p` fires the session's hooks from outside the terminal's
    /// foreground job.
    const HOOKS: Hooks = Hooks {
        file: ".claude/settings.json",
        empty: "{}",
        reports_sessions: true,
        foreground_only: true,
        matches_tools: true,
        // Checked against Claude Code 2.1.288: a failed call ends in `PostToolUseFailure`, not
        // `PostToolUse`; a subagent's start and stop carry its `agent_id` and `agent_type`, as do
        // its own calls; and an `async` hook runs in the background.
        tool_events: &["PreToolUse", "PostToolUse", "PostToolUseFailure", "SubagentStart", "SubagentStop"],
    };
    const NAMES_CONVERSATION_FILES: bool = true;

    fn transcript_file(home: &Path, worktree: &str, conversation: Option<&str>) -> Option<PathBuf> {
        match conversation {
            Some(id) => conversation_file(home, worktree, id),
            None => newest_transcript(home, worktree),
        }
    }

    /// The transcript's path, which `--resume` takes as well as an id, and which finds it from
    /// the fork's own directory, where Claude would look for an id under the fork's folder.
    fn fork_source(home: &Path, worktree: &str, conversation: Option<&str>) -> Option<String> {
        let file = match conversation {
            Some(id) => conversation_file(home, worktree, id).or_else(|| filed_anywhere(home, id)),
            None => newest_transcript(home, worktree),
        }?;
        Some(file.to_string_lossy().into_owned())
    }

    /// Only under the worktree's own project folder, where `--resume <id>` run in the worktree
    /// finds it.
    fn conversation_in_worktree(home: &Path, worktree: &str, id: &str) -> Option<PathBuf> {
        conversation_file(home, worktree, id)
    }

    fn has_conversation(home: &Path, id: &str) -> Option<bool> {
        Some(!id.is_empty() && super::is_name(id) && has_conversation(home, id))
    }

    async fn reported_commands() -> Value {
        initialize().await.map(|reply| reply["commands"].clone()).unwrap_or_default()
    }

    async fn usage() -> Option<Value> {
        super::usage::daily(Self::PROFILE.id).await
    }

    async fn limits() -> Option<Value> {
        super::usage::claude_limits().await
    }

    fn tool_kind(name: &str) -> &'static str {
        match name {
            "Bash" => "run",
            "Read" => "read",
            "Edit" | "MultiEdit" | "NotebookEdit" => "edit",
            "Write" => "create",
            "Glob" | "Grep" => "search",
            "WebFetch" => "fetch",
            "WebSearch" => "web",
            "Task" | "Agent" => "delegate",
            "TodoWrite" => "plan",
            _ => "other",
        }
    }

    fn tool_change(name: &str, input: &Value) -> Option<(String, String, String)> {
        let text = |key: &str| input[key].as_str();
        match name {
            "Edit" => text("file_path").map(|path| (path.into(), text("old_string").unwrap_or("").into(), text("new_string").unwrap_or("").into())),
            "MultiEdit" => text("file_path").map(|path| {
                let edits = input["edits"].as_array().map(Vec::as_slice).unwrap_or_default();
                let side = |key: &str| edits.iter().filter_map(|edit| edit[key].as_str()).collect::<Vec<_>>().join("\n⋯\n");
                (path.into(), side("old_string"), side("new_string"))
            }),
            "Write" => text("file_path").map(|path| (path.into(), String::new(), text("content").unwrap_or("").into())),
            "NotebookEdit" => text("notebook_path").map(|path| (path.into(), String::new(), text("new_source").unwrap_or("").into())),
            _ => None,
        }
    }

    /// Claude asks three ways through its hook (Claude Code 2.1.348's hooks reference): a tool
    /// approval, which may carry the rules its own "don't ask again" answer would keep
    /// (`permission_suggestions`); `AskUserQuestion`, the agent's questions; and `ExitPlanMode`,
    /// its plan. The last two are answered only with `updatedInput`: an allow alone does not
    /// answer them.
    fn prompt(payload: &Value) -> Prompt {
        let input = &payload["tool_input"];
        match payload["tool_name"].as_str().unwrap_or_default() {
            "AskUserQuestion" => Prompt {
                kind: "question",
                choices: vec![Choice::allow("answer"), Choice::deny()],
                questions: questions(input),
                plan: None,
            },
            "ExitPlanMode" => Prompt {
                kind: "plan",
                choices: vec![Choice::allow("allow-edits"), Choice::allow("allow"), Choice::deny()],
                questions: Vec::new(),
                plan: Some(input["plan"].as_str().unwrap_or_default().to_owned()),
            },
            _ => {
                let mut prompt = prompt::approval();
                if let Some(detail) = remembered(&payload["permission_suggestions"]) {
                    let session_only = payload["permission_suggestions"].as_array().is_some_and(|suggestions| {
                        suggestions.iter().all(|suggestion| suggestion["destination"] == "session")
                    });
                    let always = Choice { detail: Some(detail), session_only, ..Choice::allow("allow-always") };
                    prompt.choices.insert(1, always);
                }
                prompt
            }
        }
    }

    /// Measured: Claude draws its own prompt as soon as it asks, beside the hook, and takes an
    /// answer there while the hook still waits.
    fn asks_beside_hook() -> bool {
        true
    }

    /// A No, or Esc, stops the turn with no Stop hook, and leaves a line saying so; a No with words to go on by leaves only
    /// the call's failed result, and the turn goes on.
    fn declined(payload: &Value, from: u64) -> bool {
        /// How far back the call itself is looked for: it was written just before it asked.
        const BEFORE: u64 = 1024 * 1024;
        let Some(path) = payload["transcript_path"].as_str() else { return false };
        let start = from.saturating_sub(BEFORE);
        let mut read = Vec::new();
        let Ok(mut file) = fs::File::open(path) else { return false };
        if file.seek(SeekFrom::Start(start)).and_then(|_| file.read_to_end(&mut read)).is_err() {
            return false;
        }
        let (mut at, mut calls) = (start, Vec::new());
        for line in read.split_inclusive(|byte| *byte == b'\n') {
            let since = at >= from;
            at += line.len() as u64;
            let Ok(entry) = serde_json::from_slice::<Value>(line) else { continue };
            for block in entry["message"]["content"].as_array().into_iter().flatten() {
                match block["type"].as_str() {
                    Some("tool_use") if block["name"] == payload["tool_name"] && block["input"] == payload["tool_input"] => {
                        calls.push(block["id"].clone());
                    }
                    Some("tool_result") if since && block["is_error"] == true && calls.contains(&block["tool_use_id"]) => return true,
                    Some("text") if since && entry["type"] == "user"
                        && block["text"].as_str().is_some_and(|text| text.starts_with("[Request interrupted by user")) => return true,
                    _ => {}
                }
            }
        }
        false
    }

    fn hook_reply(payload: &Value, prompt: &Prompt, reply: &Reply) -> Option<Value> {
        let choice = prompt.choices.iter().find(|choice| choice.id == reply.choice)?;
        if choice.role != "allow" {
            return Some(prompt::deny(reply));
        }
        let input = &payload["tool_input"];
        let decision = match (prompt.kind, choice.id) {
            ("question", _) => {
                // Every question answered, or none of it: a partial answer would read to Claude as
                // the person's whole say.
                let answers = answers(&prompt.questions, reply);
                if answers.len() != prompt.questions.len() {
                    return None;
                }
                json!({"behavior": "allow", "updatedInput": {"questions": input["questions"], "answers": answers}})
            }
            ("plan", "allow-edits") => json!({
                "behavior": "allow", "updatedInput": input,
                "updatedPermissions": [{"type": "setMode", "mode": "acceptEdits", "destination": "session"}],
            }),
            ("plan", _) => json!({"behavior": "allow", "updatedInput": input}),
            (_, "allow-always") => json!({"behavior": "allow", "updatedPermissions": payload["permission_suggestions"]}),
            _ => json!({"behavior": "allow"}),
        };
        Some(prompt::decision(decision))
    }

    /// `background_tasks` lists the work still in flight, each with its `type`. Any of it is the
    /// agent still at work: a subagent, or a shell or monitor it set going, whose end Claude takes
    /// up in a turn that fires UserPromptSubmit and Stop again, and that turn's Stop, with nothing
    /// left running, ends it. A shell that never ends, a dev server among them, keeps the agent at
    /// work until it is stopped or the agent quits: chosen, so a shell the agent waits on shows as
    /// work. Claude's own upkeep (`dream`, `memory`) is not the agent at work. Checked against
    /// Claude Code 2.1.286, which names `local_agent` "subagent" and so on there.
    /// A task listed with a status other than `running` is not counted; one with none is.
    fn works_on(stop: &Value) -> bool {
        stop["background_tasks"].as_array().is_some_and(|tasks| {
            tasks.iter().any(|task| {
                let running = task["status"].as_str().is_none_or(|status| status == "running");
                running && !task["type"].as_str().is_some_and(|kind| UPKEEP.contains(&kind))
            })
        })
    }

    /// A turn's own subagents end with it, so only `background_tasks` can hold one at a Stop. A
    /// shell, a monitor or Claude's upkeep cannot be an agent; any other kind may be, whatever this
    /// version spells it.
    fn may_run_agents(stop: &Value) -> Option<bool> {
        const NOT_AGENTS: [&str; 5] = ["shell", "local_bash", "monitor", "monitor_mcp", "mcp_task"];
        let tasks = stop["background_tasks"].as_array()?;
        Some(tasks.iter().any(|task| {
            !task["type"].as_str().is_some_and(|kind| NOT_AGENTS.contains(&kind) || UPKEEP.contains(&kind))
        }))
    }

    async fn catalog(_home: &Path) -> Value {
        let models = initialize().await.map(|reply| models(&reply["models"])).unwrap_or_default();
        json!({ "models": models })
    }

    fn status(home: &Path, worktree: &str, task: &str) -> Option<Value> {
        let turn = last_turn(home, worktree);
        let line = (!task.is_empty())
            .then(|| fs::read_to_string(home.join(STATUS_DIR).join(format!("{task}.json"))).ok())
            .flatten()
            .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
            .or_else(|| session_line(home, worktree));
        if turn.is_none() && line.is_none() {
            return None;
        }
        let turn = turn.unwrap_or(Value::Null);
        // The status line is Claude Code's own account, so it wins. The transcript stands in when
        // a session has no wrapper: tokens, model and effort, but no window to measure against.
        let window = line
            .as_ref()
            .and_then(|v| v.pointer("/context_window/context_window_size")?.as_u64());
        let tokens = line
            .as_ref()
            .and_then(|v| {
                let usage = v.pointer("/context_window/current_usage")?;
                usage.is_object().then(|| input_tokens(usage))
            })
            .unwrap_or_else(|| input_tokens(&turn["message"]["usage"]));
        let model = line
            .as_ref()
            .and_then(|v| v.pointer("/model/id").cloned())
            .unwrap_or_else(|| turn["message"]["model"].clone());
        // Live in the status line, so a `/effort` shows at once; the transcript only learns of
        // it with the next turn. A model with no effort levels reports none.
        let effort = line
            .as_ref()
            .and_then(|v| v.pointer("/effort/level").cloned())
            .unwrap_or_else(|| turn["effort"].clone());
        Some(json!({
            "model": model,
            "effort": effort,
            "tokens": tokens,
            "window": window,
            "percent": percent(tokens, window),
        }))
    }
}

/// Claude files a conversation under the directory it ran in, which a moved worktree changes,
/// so every project is searched rather than the one the session points at today.
///
/// A projects directory that is simply not there is a Claude that has never kept a conversation,
/// so the answer is no. One that cannot be read is unknown, and unknown resumes: reserving an id
/// Claude already owns fails just as hard as a bad resume.
pub(super) fn has_conversation(home: &Path, id: &str) -> bool {
    match filed(home, id) {
        Ok(file) => file.is_some(),
        Err(error) => error.kind() != std::io::ErrorKind::NotFound,
    }
}

/// Conversation `id`'s transcript, wherever Claude filed it: a moved worktree leaves it under the
/// folder it ran in before.
fn filed_anywhere(home: &Path, id: &str) -> Option<PathBuf> {
    filed(home, id).ok().flatten()
}

fn filed(home: &Path, id: &str) -> std::io::Result<Option<PathBuf>> {
    Ok(fs::read_dir(home.join(".claude/projects"))?
        .filter_map(Result::ok)
        .map(|project| project.path().join(format!("{id}.jsonl")))
        .find(|file| file.is_file()))
}

/// A session the app did not launch files its status line under Claude's session id, so it is
/// found by the directory it names: the newest one for this worktree.
fn session_line(home: &Path, worktree: &str) -> Option<Value> {
    fs::read_dir(home.join(STATUS_DIR))
        .ok()?
        .filter_map(Result::ok)
        .filter(|entry| entry.file_name().to_string_lossy().starts_with("session-"))
        .filter_map(|entry| {
            let modified = entry.metadata().and_then(|m| m.modified()).ok()?;
            let value: Value = serde_json::from_str(&fs::read_to_string(entry.path()).ok()?).ok()?;
            (value.pointer("/workspace/project_dir") == Some(&json!(worktree)) || value["cwd"] == worktree)
                .then_some((modified, value))
        })
        .max_by_key(|(modified, _)| *modified)
        .map(|(_, value)| value)
}

/// What the next turn starts from: the last prompt, cached or not. Output only becomes context on
/// the turn after, which is also how Claude Code's own `used_percentage` counts.
fn input_tokens(usage: &Value) -> u64 {
    [
        "input_tokens",
        "cache_creation_input_tokens",
        "cache_read_input_tokens",
    ]
    .iter()
    .filter_map(|key| usage[key].as_u64())
    .sum()
}

/// The worktree's live transcript; `last_turn` says how Claude files them.
pub(super) fn newest_transcript(home: &Path, worktree: &str) -> Option<PathBuf> {
    newest_jsonl(&project_dir(home, worktree))
}

/// The newest of the worktree's conversations that is not in `except`.
pub(super) fn newest_conversation(home: &Path, worktree: &str, except: &std::collections::HashSet<String>) -> Option<String> {
    fs::read_dir(project_dir(home, worktree))
        .ok()?
        .filter_map(Result::ok)
        .filter(|entry| entry.path().extension().is_some_and(|extension| extension == "jsonl"))
        .filter_map(|entry| {
            let id = entry.path().file_stem()?.to_str()?.to_owned();
            Some((entry.metadata().ok()?.modified().ok()?, id))
        })
        .filter(|(_, id)| !except.contains(id))
        .max()
        .map(|(_, id)| id)
}

/// One conversation's transcript, which Claude writes only once its first message is sent: until
/// then there is none, whatever older conversations the worktree has.
pub(super) fn conversation_file(home: &Path, worktree: &str, id: &str) -> Option<PathBuf> {
    let file = project_dir(home, worktree).join(format!("{id}.jsonl"));
    file.is_file().then_some(file)
}

fn project_dir(home: &Path, worktree: &str) -> PathBuf {
    let project: String = worktree
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect();
    home.join(".claude/projects").join(project)
}

/// The last main-thread turn of the worktree's live conversation. Claude files a directory's
/// conversations under its path with everything but letters and digits turned to dashes, which
/// also leaves nothing of the path to climb out with. The newest transcript is the live one: a
/// worktree runs one session, and the id a session was created with goes stale at `/clear`.
fn last_turn(home: &Path, worktree: &str) -> Option<Value> {
    let path = newest_transcript(home, worktree)?;
    let text = tail(&path)?;
    let turn = text.lines().rev().find_map(|line| {
        if !line.contains("\"usage\"") {
            return None;
        }
        let value: Value = serde_json::from_str(line).ok()?;
        (value["type"] == "assistant"
            && value["isSidechain"] != true
            && value.pointer("/message/usage/input_tokens").is_some())
        .then_some(value)
    });
    // A conversation with no turn yet, or one just cleared, holds nothing: a reading of zero.
    Some(turn.unwrap_or(Value::Null))
}

/// What Claude Code answers a headless SDK client's `initialize`: its model picker (`models`) and
/// the slash commands a headless session offers (`commands`), built-ins, skills and plugins alike;
/// the few only its full-screen interface has (`/help`, `/resume`, `/status`) are not among them. Claude
/// Code is asked rather than its files read: the list is its own, and it changes with each release.
/// Served stale while a fresh one is asked for; a failed ask is not retried for a minute.
pub(super) async fn initialize() -> Option<Value> {
    let cached = INITIALIZE.lock().unwrap().clone();
    match cached {
        Some((until, reply)) if Instant::now() < until => reply,
        Some((_, reply @ Some(_))) => {
            tokio::spawn(ask());
            reply
        }
        _ => ask().await,
    }
}

/// The last answer, and until when it stands.
static INITIALIZE: std::sync::Mutex<Option<(Instant, Option<Value>)>> = std::sync::Mutex::new(None);
/// One ask at a time: a caller that waited on another's finds its answer.
static ASKING: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

async fn ask() -> Option<Value> {
    let _asking = ASKING.lock().await;
    if let Some((until, reply)) = INITIALIZE.lock().unwrap().clone() {
        if Instant::now() < until {
            return reply;
        }
    }
    let line = cli::first_line(
        "claude",
        [
            "-p",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--verbose",
            "--no-session-persistence",
            "--strict-mcp-config",
            "--mcp-config",
            r#"{"mcpServers":{}}"#,
            // The person's SessionStart hooks are for their sessions, not for this question.
            "--settings",
            r#"{"disableAllHooks":true}"#,
        ],
        concat!(r#"{"type":"control_request","request_id":"cascade-init","request":{"subtype":"initialize"}}"#, "\n")
            .as_bytes(),
        Duration::from_secs(20),
        is_initialize_reply,
    )
    .await;
    let reply = line.ok().and_then(|line| {
        let value: Value = serde_json::from_str(&line).ok()?;
        (value["response"]["subtype"] == "success").then(|| value["response"]["response"].clone())
    });
    // A failed ask keeps the last answer, and tries again sooner.
    let mut cached = INITIALIZE.lock().unwrap();
    let (stands, kept) = match reply {
        Some(reply) => (600, Some(reply)),
        None => (60, cached.take().and_then(|(_, previous)| previous)),
    };
    *cached = Some((Instant::now() + Duration::from_secs(stands), kept.clone()));
    kept
}

fn is_initialize_reply(line: &str) -> bool {
    serde_json::from_str::<Value>(line)
        .is_ok_and(|v| v["type"] == "control_response" && v["response"]["request_id"] == "cascade-init")
}

/// The picker's rows as the app's catalog. `value` is what `/model` takes and `resolvedModel` what
/// the status line reports; `default` only names another row. Claude Code gives no default effort,
/// so none is chosen for it.
fn models(rows: &Value) -> Vec<Value> {
    let mut seen = std::collections::HashSet::new();
    rows.as_array()
        .into_iter()
        .flatten()
        .filter(|row| row["value"] != "default" && row["disabled"] != true)
        .filter_map(|row| {
            let alias = row["value"].as_str()?;
            let id = row["resolvedModel"].as_str().unwrap_or(alias);
            seen.insert(id.to_string()).then_some(())?;
            let efforts: Vec<Value> = row["supportedEffortLevels"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|level| {
                    let level = level.as_str()?;
                    Some(json!({"id": level, "name": effort_name(level)}))
                })
                .collect();
            Some(json!({
                "id": id,
                "alias": alias,
                "name": row["displayName"].as_str().unwrap_or(alias),
                "efforts": efforts,
                "defaultEffort": null,
            }))
        })
        .collect()
}

fn effort_name(level: &str) -> String {
    match level {
        "xhigh" => "Extra".to_string(),
        _ => {
            let mut letters = level.chars();
            letters.next().map_or_else(String::new, |first| first.to_uppercase().chain(letters).collect())
        }
    }
}

/// `AskUserQuestion`'s questions, each keyed by its place: two may share a header, and an answer
/// keyed by one would be taken for both.
fn questions(input: &Value) -> Vec<Question> {
    let text = |value: &Value, key: &str| value[key].as_str().unwrap_or_default().to_owned();
    input["questions"].as_array().map(Vec::as_slice).unwrap_or_default().iter().enumerate().map(|(index, question)| {
        let header = question["header"].as_str().filter(|header| !header.is_empty());
        Question {
            id: format!("q-{index}"),
            header: header.map_or_else(|| format!("Question {}", index + 1), str::to_owned),
            question: text(question, "question"),
            options: question["options"].as_array().map(Vec::as_slice).unwrap_or_default().iter()
                .map(|option| QuestionOption { label: text(option, "label"), description: text(option, "description") })
                .collect(),
            multi_select: question["multiSelect"].as_bool().unwrap_or(false),
        }
    }).collect()
}

/// The answers as Claude takes them: keyed by each question's text, several labels joined with
/// ", " (Synara's `remapAnswersToClaudeQuestionText`). An empty answer is left out.
fn answers(questions: &[Question], reply: &Reply) -> serde_json::Map<String, Value> {
    questions.iter().filter_map(|question| {
        let answer = match reply.answers.get(&question.id)? {
            Value::String(text) => text.trim().to_owned(),
            Value::Array(labels) => labels.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(", "),
            _ => return None,
        };
        (!answer.is_empty()).then(|| (question.question.clone(), Value::String(answer)))
    }).collect()
}

/// What Claude's "don't ask again" would keep, from the hook's `permission_suggestions`: its rules,
/// a mode, folders it may reach, each with where it is kept. None when there is nothing, or
/// something the card could not say, which it must not keep unseen.
fn remembered(suggestions: &Value) -> Option<String> {
    let suggestions = suggestions.as_array().filter(|list| !list.is_empty())?;
    let mut lines = Vec::new();
    for suggestion in suggestions {
        let kept = match suggestion["destination"].as_str()? {
            "session" => "this session",
            "localSettings" => "this project, on this Mac",
            "projectSettings" => "this project, for everyone",
            "userSettings" => "every project",
            _ => return None,
        };
        let first = lines.len();
        match suggestion["type"].as_str()? {
            "addRules" if suggestion["behavior"] == "allow" => {
                for rule in suggestion["rules"].as_array()? {
                    let tool = rule["toolName"].as_str()?;
                    lines.push(match rule["ruleContent"].as_str() {
                        Some(content) => format!("{tool}({content})"),
                        None => tool.to_owned(),
                    });
                }
            }
            "setMode" => lines.push(format!("Mode: {}", suggestion["mode"].as_str()?)),
            "addDirectories" => {
                for directory in suggestion["directories"].as_array()? {
                    lines.push(directory.as_str()?.to_owned());
                }
            }
            _ => return None,
        }
        for line in &mut lines[first..] {
            line.push_str(&format!(" — {kept}"));
        }
    }
    (!lines.is_empty()).then(|| lines.join("\n"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agents::Agent;

    fn ids(prompt: &Prompt) -> Vec<&str> {
        prompt.choices.iter().map(|choice| choice.id).collect()
    }

    fn decision(output: Option<Value>) -> Value {
        output.expect("an answer")["hookSpecificOutput"]["decision"].clone()
    }

    #[test]
    fn an_approval_offers_what_claude_would_keep() {
        let payload = json!({"tool_name":"Bash","tool_input":{"command":"npm test"},"permission_suggestions":[
            {"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"npm test:*"}],"behavior":"allow","destination":"localSettings"},
            {"type":"addDirectories","directories":["/tmp/x"],"destination":"session"}]});
        let prompt = Claude::prompt(&payload);
        assert_eq!((prompt.kind, ids(&prompt)), ("approval", vec!["allow", "allow-always", "deny"]));
        assert_eq!(prompt.choices[1].detail.as_deref(), Some("Bash(npm test:*) — this project, on this Mac\n/tmp/x — this session"));
        let always = decision(Claude::hook_reply(&payload, &prompt, &Reply::choice("allow-always")));
        assert_eq!(always["updatedPermissions"], payload["permission_suggestions"]);
        let unknown = json!({"tool_name":"Bash","tool_input":{},"permission_suggestions":[{"type":"replaceRules"}]});
        assert_eq!(ids(&Claude::prompt(&unknown)), ["allow", "deny"], "nothing kept that the card cannot say");
        assert_eq!(ids(&Claude::prompt(&json!({"tool_name":"Bash","tool_input":{}}))), ["allow", "deny"]);
    }

    /// What Claude Code 2.1.348's hook sent for each approval it asked here, trimmed of the fields
    /// every hook carries: the card offers "don't ask again" with what Claude would keep.
    #[test]
    fn claudes_own_suggestions_read_as_what_is_kept() {
        let cases = [
            (json!({"tool_name":"Bash","tool_input":{"command":"touch made-by-bash.txt","description":"Create empty file made-by-bash.txt"},
                    "permission_suggestions":[{"type":"addDirectories","directories":["/w"],"destination":"session"},
                                              {"type":"setMode","mode":"acceptEdits","destination":"session"}]}),
             "/w — this session\nMode: acceptEdits — this session"),
            (json!({"tool_name":"Write","tool_input":{"file_path":"/w/notes.txt","content":"hello"},
                    "permission_suggestions":[{"type":"setMode","mode":"acceptEdits","destination":"session"}]}),
             "Mode: acceptEdits — this session"),
            (json!({"tool_name":"Edit","tool_input":{"file_path":"/w/existing.txt","old_string":"one","new_string":"two","replace_all":false},
                    "permission_suggestions":[{"type":"setMode","mode":"acceptEdits","destination":"session"}]}),
             "Mode: acceptEdits — this session"),
            (json!({"agent_id":"a2aa6efea167fcf57","agent_type":"web-fetch","tool_name":"WebFetch",
                    "tool_input":{"url":"https://example.com","prompt":"What is the title?"},
                    "permission_suggestions":[{"type":"addRules","destination":"localSettings","rules":[{"toolName":"WebFetch","ruleContent":"domain:example.com"}],"behavior":"allow"}]}),
             "WebFetch(domain:example.com) — this project, on this Mac"),
            (json!({"tool_name":"Read","tool_input":{"file_path":"/etc/hosts"},"permission_suggestions":[
                    {"type":"addRules","rules":[{"toolName":"Read","ruleContent":"//etc/**"}],"behavior":"allow","destination":"session"},
                    {"type":"addRules","rules":[{"toolName":"Read","ruleContent":"//private/etc/**"}],"behavior":"allow","destination":"session"}]}),
             "Read(//etc/**) — this session\nRead(//private/etc/**) — this session"),
        ];
        for (payload, kept) in cases {
            let prompt = Claude::prompt(&payload);
            assert_eq!(ids(&prompt), ["allow", "allow-always", "deny"], "{payload}");
            assert_eq!(prompt.choices[1].detail.as_deref(), Some(kept));
        }
    }

    /// The question and the plan as Claude Code 2.1.348 asked them in its terminal: the plan names
    /// the file it was kept in, which goes back unchanged.
    #[test]
    fn claudes_own_question_and_plan_read_as_asked() {
        let question = json!({"permission_mode":"auto","tool_name":"AskUserQuestion","tool_input":{"questions":[
            {"question":"Do you prefer red or blue?","header":"Color","options":[{"label":"Red","description":"Choose red"},{"label":"Blue","description":"Choose blue"}],"multiSelect":false}]}});
        let prompt = Claude::prompt(&question);
        assert_eq!((prompt.questions[0].header.as_str(), prompt.questions[0].options.len()), ("Color", 2));
        let mut reply = Reply::choice("answer");
        reply.answers.insert("q-0".into(), json!(["Blue"]));
        assert_eq!(decision(Claude::hook_reply(&question, &prompt, &reply))["updatedInput"]["answers"], json!({"Do you prefer red or blue?":"Blue"}));
        let plan = json!({"permission_mode":"plan","tool_name":"ExitPlanMode","tool_input":{"plan":"# Plan: Add README.md\n","planFilePath":"/h/.claude/plans/p.md"}});
        let prompt = Claude::prompt(&plan);
        assert_eq!(prompt.plan.as_deref(), Some("# Plan: Add README.md\n"));
        assert_eq!(decision(Claude::hook_reply(&plan, &prompt, &Reply::choice("allow")))["updatedInput"], plan["tool_input"]);
    }

    #[test]
    fn a_question_is_answered_by_question_text() {
        let payload = json!({"tool_name":"AskUserQuestion","tool_input":{"questions":[
            {"question":"Which store?","header":"Store","multiSelect":false,"options":[{"label":"SQLite","description":"Local"},{"label":"Postgres","description":""}]},
            {"question":"Which parts?","multiSelect":true,"options":[{"label":"A","description":""},{"label":"B","description":""}]}]}});
        let prompt = Claude::prompt(&payload);
        assert_eq!((prompt.kind, ids(&prompt)), ("question", vec!["answer", "deny"]));
        assert_eq!(prompt.questions.iter().map(|q| q.id.as_str()).collect::<Vec<_>>(), ["q-0", "q-1"]);
        assert_eq!(prompt.questions[0].header, "Store");
        assert!(prompt.questions[1].multi_select);
        let mut reply = Reply::choice("answer");
        reply.answers.insert("q-0".into(), json!("SQLite"));
        assert!(Claude::hook_reply(&payload, &prompt, &reply).is_none(), "one of two answered: the terminal asks");
        reply.answers.insert("q-1".into(), json!(["A", "B"]));
        let answered = decision(Claude::hook_reply(&payload, &prompt, &reply));
        assert_eq!(answered["behavior"], "allow");
        assert_eq!(answered["updatedInput"]["answers"], json!({"Which store?":"SQLite","Which parts?":"A, B"}));
        assert_eq!(answered["updatedInput"]["questions"], payload["tool_input"]["questions"]);
        assert!(Claude::hook_reply(&payload, &prompt, &Reply::choice("answer")).is_none(), "no answers: the terminal asks");
        assert!(Claude::hook_reply(&payload, &prompt, &Reply::choice("allow")).is_none(), "never offered");
    }

    #[test]
    fn a_plan_is_approved_with_its_input() {
        let payload = json!({"tool_name":"ExitPlanMode","tool_input":{"plan":"# Do it"}});
        let prompt = Claude::prompt(&payload);
        assert_eq!((prompt.kind, prompt.plan.as_deref()), ("plan", Some("# Do it")));
        assert_eq!(ids(&prompt), ["allow-edits", "allow", "deny"]);
        let edits = decision(Claude::hook_reply(&payload, &prompt, &Reply::choice("allow-edits")));
        assert_eq!(edits["updatedInput"], payload["tool_input"]);
        assert_eq!(edits["updatedPermissions"][0]["mode"], "acceptEdits");
        let plain = decision(Claude::hook_reply(&payload, &prompt, &Reply::choice("allow")));
        assert!(plain.get("updatedPermissions").is_none() && plain["updatedInput"] == payload["tool_input"]);
        let keep = Reply { choice: "deny".into(), text: Some("Split step 2".into()), ..Reply::default() };
        assert_eq!(decision(Claude::hook_reply(&payload, &prompt, &keep)), json!({"behavior":"deny","message":"Split step 2"}));
    }

    #[test]
    fn a_stop_waits_on_the_work_it_left_running() {
        // As Claude Code 2.1.286 sent them: a background agent with a dev server beside it, then
        // the dev server alone once the agent had reported back.
        let shell = json!({"id":"b6d0ni7b3","type":"shell","status":"running","description":"Sleep in background","command":"sleep 600"});
        let agent = json!({"id":"ab9cf5d81df9f9297","type":"subagent","status":"running","description":"Sleep then report","agent_type":"general-purpose"});
        let stop = |tasks: Value| json!({"hook_event_name":"Stop","stop_hook_active":false,"background_tasks":tasks});
        assert!(Claude::works_on(&stop(json!([shell.clone(), agent]))));
        assert!(Claude::works_on(&stop(json!([shell.clone()]))), "a shell it set going is work too");
        assert!(!Claude::works_on(&stop(json!([]))));
        assert!(!Claude::works_on(&stop(json!([{"type":"dream","status":"running"}]))));
        assert!(!Claude::works_on(&stop(json!([{"type":"shell","status":"completed"}]))), "only work still running");
        // A Claude Code from before the field reads as done, as it always did.
        assert!(!Claude::works_on(&json!({"hook_event_name":"Stop"})));
        assert!(!Agent::Codex.works_on(&stop(json!([agent]))));
        // Whatever a later version calls an agent, only a list of shells and upkeep rules one out.
        assert_eq!(Claude::may_run_agents(&stop(json!([shell]))), Some(false));
        assert_eq!(Claude::may_run_agents(&stop(json!([]))), Some(false));
        assert_eq!(Claude::may_run_agents(&stop(json!([{"type":"local_agent","status":"running"}]))), Some(true));
        assert_eq!(Claude::may_run_agents(&json!({"hook_event_name":"Stop"})), None);
        assert_eq!(Agent::Codex.may_run_agents(&stop(json!([]))), None);
    }

    fn scratch(name: &str) -> std::path::PathBuf {
        let home = std::env::temp_dir().join(format!("cascade-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&home);
        home
    }

    fn turn(side: bool, read: u64) -> String {
        json!({"type":"assistant","isSidechain":side,"effort":"high","message":{"model":"claude-opus-5",
            "usage":{"input_tokens":2,"cache_creation_input_tokens":100,"cache_read_input_tokens":read,"output_tokens":9}}})
        .to_string()
    }

    #[test]
    fn a_conversation_is_found_in_any_project_and_a_reserved_id_is_not() {
        let home = scratch("claude-conversation");
        assert!(!has_conversation(&home, "abc"), "a Claude that never ran has no conversations");
        let project = home.join(".claude/projects/-tmp-moved-since");
        fs::create_dir_all(&project).unwrap();
        fs::write(project.join("abc.jsonl"), "{}").unwrap();
        assert!(has_conversation(&home, "abc"));
        assert!(!has_conversation(&home, "reserved-but-never-prompted"));
        let _ = fs::remove_dir_all(&home);
    }

    #[test]
    fn transcript_alone_gives_tokens_but_no_window() {
        let home = scratch("claude-transcript");
        let project = home.join(".claude/projects/-tmp-demo-worktrees-one");
        fs::create_dir_all(&project).unwrap();
        let lines = [turn(false, 1_000), turn(false, 50_000), turn(true, 7), json!({"type":"user"}).to_string()];
        fs::write(project.join("abc.jsonl"), lines.join("\n")).unwrap();

        let found = Claude::status(&home, "/tmp/demo.worktrees/one", "task-1").unwrap();
        assert_eq!(found["tokens"], 50_102);
        assert_eq!(found["model"], "claude-opus-5");
        assert_eq!(found["effort"], "high");
        assert!(found["window"].is_null() && found["percent"].is_null());
        assert!(Claude::status(&home, "/tmp/missing", "task-1").is_none());
        fs::remove_dir_all(&home).unwrap();
    }

    #[test]
    fn status_line_supplies_the_window() {
        let home = scratch("claude-statusline");
        let project = home.join(".claude/projects/-tmp-demo");
        fs::create_dir_all(&project).unwrap();
        fs::write(project.join("abc.jsonl"), turn(false, 1_000)).unwrap();
        let dir = home.join(STATUS_DIR);
        fs::create_dir_all(&dir).unwrap();
        let line = json!({"model":{"id":"claude-fable-5-1"},"effort":{"level":"low"},"context_window":{"context_window_size":1_000_000,
            "current_usage":{"input_tokens":2,"cache_creation_input_tokens":0,"cache_read_input_tokens":136_780}}});
        fs::write(dir.join("task-1.json"), line.to_string()).unwrap();

        let found = Claude::status(&home, "/tmp/demo", "task-1").unwrap();
        assert_eq!(found["tokens"], 136_782);
        assert_eq!(found["window"], 1_000_000);
        assert_eq!(found["model"], "claude-fable-5-1");
        assert_eq!(found["effort"], "low");
        assert!((found["percent"].as_f64().unwrap() - 13.6782).abs() < 0.001);
        fs::remove_dir_all(&home).unwrap();
    }

    #[test]
    fn a_hand_started_session_is_found_by_its_directory() {
        let home = scratch("claude-session-line");
        let dir = home.join(STATUS_DIR);
        fs::create_dir_all(&dir).unwrap();
        let line = |cwd: &str, size: u64| json!({"cwd":cwd,"model":{"id":"claude-opus-5"},
            "context_window":{"context_window_size":size,"current_usage":null,"total_input_tokens":0}}).to_string();
        fs::write(dir.join("session-aaa.json"), line("/tmp/elsewhere", 200_000)).unwrap();
        fs::write(dir.join("session-bbb.json"), line("/tmp/mine", 1_000_000)).unwrap();

        let found = Claude::status(&home, "/tmp/mine", "task-without-a-file").unwrap();
        assert_eq!(found["window"], 1_000_000);
        assert_eq!(found["model"], "claude-opus-5");
        fs::remove_dir_all(&home).unwrap();
    }

    #[test]
    fn a_conversation_with_no_turn_reads_zero() {
        let home = scratch("claude-fresh");
        let project = home.join(".claude/projects/-tmp-fresh");
        fs::create_dir_all(&project).unwrap();
        fs::write(project.join("new.jsonl"), json!({"type":"user"}).to_string()).unwrap();
        assert_eq!(Claude::status(&home, "/tmp/fresh", "").unwrap()["tokens"], 0);
        fs::remove_dir_all(&home).unwrap();
    }

    #[test]
    fn the_pickers_rows_become_the_catalog() {
        let rows = json!([
            {"value": "default", "resolvedModel": "claude-opus-5-5", "displayName": "Default"},
            {"value": "opus", "resolvedModel": "claude-opus-5-5", "displayName": "Opus 5.5",
             "supportedEffortLevels": ["low", "xhigh", "max", "", "ümlaut"]},
            {"value": "claude-fable-5-1", "resolvedModel": "claude-fable-5-1", "displayName": "Fable 5.1"},
            {"value": "haiku", "resolvedModel": "claude-haiku-4-5-20251001", "displayName": "Haiku 4.5"},
            {"value": "gone", "disabled": true},
        ]);
        let models = models(&rows);
        let ids: Vec<&str> = models.iter().map(|m| m["id"].as_str().unwrap()).collect();
        assert_eq!(ids, ["claude-opus-5-5", "claude-fable-5-1", "claude-haiku-4-5-20251001"]);
        assert_eq!(models[0]["alias"], "opus");
        assert_eq!(models[0]["efforts"][1], json!({"id": "xhigh", "name": "Extra"}));
        assert_eq!(models[0]["efforts"][3]["name"], "");
        assert_eq!(models[0]["efforts"][4]["name"], "Ümlaut");
        assert!(models[0]["defaultEffort"].is_null());
        assert!(models[2]["efforts"].as_array().unwrap().is_empty());
    }

    #[test]
    fn only_the_initialize_answer_is_taken() {
        assert!(is_initialize_reply(r#"{"type":"control_response","response":{"request_id":"cascade-init"}}"#));
        assert!(!is_initialize_reply(r#"{"type":"system","subtype":"init"}"#));
        assert!(!is_initialize_reply(r#"{"type":"control_response","response":{"request_id":"other"}}"#));
    }
}

