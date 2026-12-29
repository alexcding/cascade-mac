//! One probe per agent CLI. The app's footer asks two things of whichever CLI a session runs:
//! what it could switch to, and what it is running right now. Each CLI answers from its own
//! records, so nothing here infers a model's context window: Claude Code reports it to its status
//! line, and Codex writes it into its session file.

mod claude;
mod codex;
mod commands;
pub mod permission;
pub mod prompt;
pub mod statusline;
pub(crate) mod transcript;
pub(crate) mod usage;

use axum::{extract::Query, Json};
use serde_json::{json, Value};
use std::{
    fs,
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
};

/// What a CLI has to be able to tell the app: each CLI is one adapter (`claude.rs`, `codex.rs`)
/// implementing it, and `Agent` picks the adapter. `catalog` and `reported_commands` may run the
/// CLI, so they are async; the rest only read files, and run on the blocking pool.
pub trait AgentProbe {
    /// What the app may count on from the CLI, so that it never needs to know which one it has.
    const PROFILE: Profile;
    /// How the CLI takes Cascade's hooks.
    const HOOKS: Hooks;
    /// It keeps each conversation in a file its id names, found without a search. One that does
    /// not has its newest transcript searched for, which is slow, so the search is kept a while.
    const NAMES_CONVERSATION_FILES: bool = false;
    /// `{"models":[{"id","alias","name","efforts":[{"id","name"}],"defaultEffort"}]}`. `alias` is
    /// what the CLI accepts when asked to switch; `id` is what `status` reports back.
    async fn catalog(home: &Path) -> Value;
    /// `{"model","effort","tokens","window","percent"}`, each null when the CLI has not said.
    fn status(home: &Path, worktree: &str, task: &str) -> Option<Value>;
    /// The file the conversation in `worktree` is written to: `conversation`, when the app knows it
    /// and the CLI keeps conversations by id, or the newest.
    fn transcript_file(home: &Path, worktree: &str, conversation: Option<&str>) -> Option<PathBuf>;
    /// Whether the CLI can still resume conversation `id`; None when the app does not read its
    /// storage, and takes it at its word.
    fn has_conversation(_home: &Path, _id: &str) -> Option<bool> {
        None
    }
    /// What a fork of the conversation in `worktree` resumes from, in the form the app's driver
    /// hands the CLI: `conversation`, when the app knows it, or the worktree's newest. None when
    /// there is nothing on disk to fork, and the fork starts a new conversation.
    fn fork_source(home: &Path, worktree: &str, conversation: Option<&str>) -> Option<String>;
    /// Conversation `id`'s own transcript, held for `worktree` exactly: none when it is not on
    /// disk there (filed for another folder, or only the worktree's newest). What a chat that
    /// starts with a session's knowledge reads and forks (`chat::knowledge`).
    fn conversation_in_worktree(home: &Path, worktree: &str, id: &str) -> Option<PathBuf>;
    /// What the transcript at `path` continues but does not hold, oldest first and at most the last
    /// `window` bytes of it: a fork some CLIs write as a pointer into the file it was forked from.
    fn inherited_transcript(_path: &Path, _window: u64) -> String {
        String::new()
    }
    /// The slash commands the CLI reports itself, ahead of those found on disk.
    async fn reported_commands() -> Value {
        Value::Null
    }
    /// What one of its tools does, in the kinds the app draws every CLI's tools by: `run`, `read`,
    /// `edit`, `patch`, `create`, `search`, `fetch`, `web`, `delegate`, `plan` or `other`.
    fn tool_kind(name: &str) -> &'static str;
    /// The file a tool call would change and both sides of the change, from the call's input: the
    /// path, what is there, and what would be.
    fn tool_change(_name: &str, _input: &Value) -> Option<(String, String, String)> {
        None
    }
    /// What its `PermissionRequest` hook asks, from the hook's payload, as the app's chat view draws it
    /// (`prompt::Prompt`). A CLI that asks only yes or no keeps the default.
    fn prompt(_payload: &Value) -> prompt::Prompt {
        prompt::approval()
    }
    /// The hook's output for the person's reply to `prompt`, in the CLI's own schema; None when
    /// the reply cannot be one, and the CLI then asks in its terminal.
    fn hook_reply(_payload: &Value, prompt: &prompt::Prompt, reply: &prompt::Reply) -> Option<Value> {
        prompt::plain_reply(prompt, reply)
    }
    /// Its terminal shows its own prompt while the hook waits, so the hook may go on waiting with
    /// nothing in the app showing it. A CLI whose terminal waits on the hook to ask keeps false,
    /// and its prompt goes back to the terminal when nothing shows it.
    fn asks_beside_hook() -> bool {
        false
    }
    /// What the `PermissionRequest` of `payload` asked was turned down in the terminal, which no hook tells of: read
    /// from what the CLI's own transcript has got since it was `from` bytes long.
    fn declined(_payload: &Value, _from: u64) -> bool {
        false
    }
    /// Its Stop hook's payload says the turn ended with work it set going in the background still
    /// running: the agent is not done, and takes up what that work reports in a turn of its own.
    fn works_on(_stop: &Value) -> bool {
        false
    }
    /// What its Stop hook's payload says of subagents left at work: Some(false) when it lists the
    /// work still running and none of it can be an agent, so no subagent can still run; Some(true)
    /// when some of it may be one; None when the payload lists nothing. Its subagent hooks say which
    /// run (`integrations::Subagents`); this clears one whose stop was never heard.
    fn may_run_agents(_stop: &Value) -> Option<bool> {
        None
    }
    /// The last 30 days of its use (`agents::usage::daily`), or None when it cannot be read.
    async fn usage() -> Option<Value> {
        None
    }
    /// Its plan's allowance windows, `{"session","weekly","scoped"}`, or None when unknown.
    async fn limits() -> Option<Value> {
        None
    }
}

/// What the app may count on from a CLI. It travels with the CLI's transcript, and the app acts on
/// it rather than on the CLI's name.
#[derive(serde::Serialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Profile {
    /// The name sessions, hooks and requests carry.
    pub id: &'static str,
    /// The executable the CLI runs as.
    pub command: &'static str,
    /// It keeps a message typed while it works and takes it in, mid-turn or after, so the chat may
    /// type one then.
    pub queues_mid_turn: bool,
    /// The key that leaves a command typed while it works in its own queue, to run once the turn
    /// ends.
    pub queue_key: &'static str,
    /// The provider the chat engine (`cascade-chat`, Synara's `ProviderKind`) drives it as. The
    /// backend's own: the terminal's chat does not need it.
    #[serde(skip)]
    pub chat_provider: &'static str,
    /// What the chat's provider list calls it.
    #[serde(skip)]
    pub display_name: &'static str,
    /// The prompt that compacts its conversation, when a prompt can (`provider.compactThread`).
    #[serde(skip)]
    pub compact_prompt: Option<&'static str>,
    /// The one that does when its chat is driven over ACP, for a CLI that has none of its own.
    #[serde(skip)]
    pub acp_compact_prompt: Option<&'static str>,
}

/// How a CLI takes Cascade's hooks (`integrations`).
#[derive(Clone, Copy, Debug)]
pub struct Hooks {
    /// Its hooks file, from the home directory.
    pub file: &'static str,
    /// What that file holds with nothing in it.
    pub empty: &'static str,
    /// It says when its conversation changes under a running agent (`SessionStart`).
    pub reports_sessions: bool,
    /// A run of it nested in one of the agent's tools fires hooks too, so each hook answers only
    /// for the terminal's own agent (`FOREGROUND_GUARD`).
    pub foreground_only: bool,
    /// Each entry names the tools it applies to.
    pub matches_tools: bool,
    /// The hooks it fires as a tool call or a subagent starts and ends, by its own event names:
    /// the call the Dashboard shows, a prompt answered in the terminal, and a turn's last subagent
    /// (`integrations::tool_event`). Installed in the background, so only for a CLI that really runs an `async` hook without waiting on it.
    pub tool_events: &'static [&'static str],
}

/// A CLI Cascade runs agents in: the one place that tells them apart by name. Callers take
/// `Agent::of(cli)` and ask it, and never compare names themselves.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum Agent {
    Claude,
    Codex,
}

impl Agent {
    pub const ALL: [Agent; 2] = [Agent::Claude, Agent::Codex];

    pub fn of(cli: &str) -> Option<Agent> {
        Self::ALL.into_iter().find(|agent| agent.profile().id == cli)
    }

    /// The CLI the chat engine drives as `provider` (Synara's `ProviderKind`, `claudeAgent`).
    pub fn of_chat_provider(provider: &str) -> Option<Agent> {
        Self::ALL.into_iter().find(|agent| agent.profile().chat_provider == provider)
    }

    /// Whether a session may name `cli`: no agent at all, a plain shell, or one the registry
    /// knows. Creating a session and patching one apply the same rule.
    pub fn allowed_cli(cli: &str) -> bool {
        cli.is_empty() || Self::of(cli).is_some()
    }

    /// Optional ACP executables for headless automation only.
    pub(crate) fn acp_program(self) -> &'static str {
        match self {
            Agent::Claude => "claude-agent-acp",
            Agent::Codex => "codex-acp",
        }
    }

    /// What `acp_program` is told of the person's own CLI. The app's `codex-acp` brings no Codex with it.
    pub(crate) fn acp_env(self) -> Vec<(String, String)> {
        match self {
            Agent::Claude => vec![],
            Agent::Codex => vec![("CODEX_PATH".into(), self.profile().command.into())],
        }
    }

    pub fn profile(self) -> Profile {
        match self {
            Agent::Claude => claude::Claude::PROFILE,
            Agent::Codex => codex::Codex::PROFILE,
        }
    }

    pub(crate) async fn catalog(self, home: &Path) -> Value {
        match self {
            Agent::Claude => claude::Claude::catalog(home).await,
            Agent::Codex => codex::Codex::catalog(home).await,
        }
    }

    fn status(self, home: &Path, worktree: &str, task: &str) -> Option<Value> {
        match self {
            Agent::Claude => claude::Claude::status(home, worktree, task),
            Agent::Codex => codex::Codex::status(home, worktree, task),
        }
    }

    pub fn hooks(self) -> Hooks {
        match self {
            Agent::Claude => claude::Claude::HOOKS,
            Agent::Codex => codex::Codex::HOOKS,
        }
    }

    fn names_conversation_files(self) -> bool {
        match self {
            Agent::Claude => claude::Claude::NAMES_CONVERSATION_FILES,
            Agent::Codex => codex::Codex::NAMES_CONVERSATION_FILES,
        }
    }

    fn transcript_file(self, home: &Path, worktree: &str, conversation: Option<&str>) -> Option<PathBuf> {
        match self {
            Agent::Claude => claude::Claude::transcript_file(home, worktree, conversation),
            Agent::Codex => codex::Codex::transcript_file(home, worktree, conversation),
        }
    }

    fn has_conversation(self, home: &Path, id: &str) -> Option<bool> {
        match self {
            Agent::Claude => claude::Claude::has_conversation(home, id),
            Agent::Codex => codex::Codex::has_conversation(home, id),
        }
    }

    /// The worktree's newest conversation of the agent's own that is not in `except`.
    fn newest_conversation(self, home: &Path, worktree: &str, except: &std::collections::HashSet<String>) -> Option<String> {
        match self {
            Agent::Claude => claude::newest_conversation(home, worktree, except),
            Agent::Codex => codex::newest_conversation(home, worktree, except),
        }
    }

    /// A shell tool's command as a person reads it: Codex runs its shell from small scripts, whose
    /// commands these are.
    pub(crate) fn shell_command(self, command: &str) -> String {
        match self {
            Agent::Claude => command.to_owned(),
            Agent::Codex => codex::script_commands(command).unwrap_or_else(|| command.to_owned()),
        }
    }

    fn fork_source(self, home: &Path, worktree: &str, conversation: Option<&str>) -> Option<String> {
        match self {
            Agent::Claude => claude::Claude::fork_source(home, worktree, conversation),
            Agent::Codex => codex::Codex::fork_source(home, worktree, conversation),
        }
    }

    fn inherited_transcript(self, path: &Path, window: u64) -> String {
        match self {
            Agent::Claude => claude::Claude::inherited_transcript(path, window),
            Agent::Codex => codex::Codex::inherited_transcript(path, window),
        }
    }

    fn conversation_in_worktree(self, home: &Path, worktree: &str, id: &str) -> Option<PathBuf> {
        match self {
            Agent::Claude => claude::Claude::conversation_in_worktree(home, worktree, id),
            Agent::Codex => codex::Codex::conversation_in_worktree(home, worktree, id),
        }
    }

    pub fn tool_kind(self, name: &str) -> &'static str {
        match self {
            Agent::Claude => claude::Claude::tool_kind(name),
            Agent::Codex => codex::Codex::tool_kind(name),
        }
    }

    pub fn tool_change(self, name: &str, input: &Value) -> Option<(String, String, String)> {
        match self {
            Agent::Claude => claude::Claude::tool_change(name, input),
            Agent::Codex => codex::Codex::tool_change(name, input),
        }
    }

    pub fn prompt(self, payload: &Value) -> prompt::Prompt {
        match self {
            Agent::Claude => claude::Claude::prompt(payload),
            Agent::Codex => codex::Codex::prompt(payload),
        }
    }

    pub fn asks_beside_hook(self) -> bool {
        match self {
            Agent::Claude => claude::Claude::asks_beside_hook(),
            Agent::Codex => codex::Codex::asks_beside_hook(),
        }
    }

    pub fn declined(self, payload: &Value, from: u64) -> bool {
        match self {
            Agent::Claude => claude::Claude::declined(payload, from),
            Agent::Codex => codex::Codex::declined(payload, from),
        }
    }

    pub fn hook_reply(self, payload: &Value, prompt: &prompt::Prompt, reply: &prompt::Reply) -> Option<Value> {
        match self {
            Agent::Claude => claude::Claude::hook_reply(payload, prompt, reply),
            Agent::Codex => codex::Codex::hook_reply(payload, prompt, reply),
        }
    }

    pub fn works_on(self, stop: &Value) -> bool {
        match self {
            Agent::Claude => claude::Claude::works_on(stop),
            Agent::Codex => codex::Codex::works_on(stop),
        }
    }

    pub fn may_run_agents(self, stop: &Value) -> Option<bool> {
        match self {
            Agent::Claude => claude::Claude::may_run_agents(stop),
            Agent::Codex => codex::Codex::may_run_agents(stop),
        }
    }

    pub async fn usage(self) -> Option<Value> {
        match self {
            Agent::Claude => claude::Claude::usage().await,
            Agent::Codex => codex::Codex::usage().await,
        }
    }

    pub async fn limits(self) -> Option<Value> {
        match self {
            Agent::Claude => claude::Claude::limits().await,
            Agent::Codex => codex::Codex::limits().await,
        }
    }

    async fn reported_commands(self) -> Value {
        match self {
            Agent::Claude => claude::Claude::reported_commands().await,
            Agent::Codex => codex::Codex::reported_commands().await,
        }
    }
}

/// Asks Claude Code for its models and commands in the background at start, so the first model
/// menu or `/` list finds the answer waiting rather than waits for it.
pub fn warm() {
    tokio::spawn(claude::initialize());
}

#[derive(serde::Deserialize)]
pub struct CatalogQuery {
    cli: String,
}

#[derive(serde::Deserialize)]
pub struct StatusQuery {
    cli: String,
    worktree: String,
    #[serde(default)]
    task: String,
}

pub async fn catalog(Query(query): Query<CatalogQuery>) -> Json<Value> {
    Json(json!({ "models": models(&query.cli).await }))
}

#[derive(serde::Deserialize)]
pub struct ConversationQuery {
    cli: String,
    id: String,
}

/// `{"exists":bool}`: whether the CLI can still resume this conversation. An id the app reserved
/// at launch names nothing until the first prompt writes it to disk, and resuming it fails hard.
/// A CLI whose storage the app does not read is taken at its word.
pub async fn conversation(Query(query): Query<ConversationQuery>) -> Json<Value> {
    let exists = tokio::task::spawn_blocking(move || {
        let (Some(agent), Some(home)) = (Agent::of(&query.cli), home()) else { return true };
        agent.has_conversation(&home, &query.id).unwrap_or(true)
    })
    .await
    .unwrap_or(true);
    Json(json!({"exists":exists}))
}

pub async fn status(Query(query): Query<StatusQuery>) -> Json<Value> {
    Json(status_of(query.cli, query.worktree, query.task).await)
}

/// What a session's agent runs on and how full its conversation is, or null while it has said nothing of either.
pub(crate) async fn status_of(cli: String, worktree: String, task: String) -> Value {
    tokio::task::spawn_blocking(move || {
        let home = home()?;
        // Both become parts of file names, so neither may carry a way out of its directory.
        if !worktree.starts_with('/') || !is_name(&task) {
            return None;
        }
        Agent::of(&cli)?.status(&home, &worktree, &task)
    })
    .await
    .ok()
    .flatten()
    .unwrap_or(Value::Null)
}

/// The models `cli` can switch to.
pub(crate) async fn models(cli: &str) -> Value {
    match (home(), Agent::of(cli)) {
        (Some(home), Some(agent)) => agent.catalog(&home).await["models"].take(),
        _ => json!([]),
    }
}

#[derive(serde::Deserialize)]
pub struct TranscriptQuery {
    cli: String,
    worktree: String,
    /// The revision the caller has: the turns are left out when it is still current. With
    /// `format=thread` it is the thread's revision, `{transcript revision}:{approvals changed}`.
    #[serde(default)]
    since: Option<String>,
    /// The conversation the agent is in, when the app knows it.
    #[serde(default)]
    session: Option<String>,
    /// `thread`: the conversation as a read-only chat-engine thread (`chat::transcript`).
    #[serde(default)]
    pub format: Option<String>,
    /// The terminal the agent runs in: a tool approval it waits on shows in the thread.
    #[serde(default, rename = "runId")]
    pub run_id: Option<String>,
    /// The thread id the page shows the conversation under; one of its own when absent.
    #[serde(default, rename = "threadId")]
    pub thread_id: Option<String>,
    #[serde(default, rename = "projectId")]
    pub project_id: Option<String>,
    /// With `format=thread`, for a reader that shows a conversation from its end: only the last so many of
    /// the person's messages with what came of them, or so many before `from`. All of it without either.
    #[serde(default)]
    pub last: Option<usize>,
    /// The turn the reader's part starts at, as it was told: its part stays the same one as the chat goes on.
    #[serde(default)]
    pub from: Option<String>,
    /// With `last` and no `from`: further back than that, until there are so many lines to read (`first_ask`).
    #[serde(default)]
    pub lines: Option<usize>,
    /// With `format=thread`: the page of history that ends here, by itself (`transcript::page`), or the latest when empty.
    #[serde(default)]
    pub before: Option<String>,
    /// With `format=thread`: a short row for each call (`chat::steps`), for a reader that asks for what is in one as it is opened.
    #[serde(default)]
    pub brief: bool,
    /// And that: one call alone, by its id, `{status, data}` with all there is of it, or null.
    #[serde(default)]
    pub step: Option<String>,
}

/// What is sent at most of a conversation the reader has no part of yet, or whose part is not in it any more.
const PAGE: usize = 20;

/// The one of `asks`, where the person's messages are, that a first read starts at: the last `last` of them, or further back
/// while what comes of those has fewer than `lines` lines. A window opened on it is full at once, and what is older goes over it
/// unseen. `text`: the lines said from one message up to another.
pub(crate) fn first_ask(asks: &[usize], end: usize, last: usize, lines: usize, text: impl Fn(std::ops::Range<usize>) -> usize) -> usize {
    let mut first = asks.len().saturating_sub(if last == 0 { PAGE } else { last });
    let most = asks.len().saturating_sub(PAGE);
    let Some(start) = asks.get(first) else { return first };
    let mut said = if first > most && lines > 0 { text(*start..end) } else { lines };
    while first > most && said < lines {
        first -= 1;
        said += text(asks[first]..asks[first + 1]);
    }
    first
}

/// About the lines a message takes in a chat, with the room round it.
pub(crate) fn lines_of(text: &str) -> usize {
    2 + text.lines().map(|line| line.len() / 100 + 1).sum::<usize>()
}

/// The part of a conversation a reader is sent: it starts at a message of the person's, or at the very first turn.
#[derive(Debug, PartialEq)]
pub struct Part {
    pub start: usize,
    /// The turn it is known by when it is asked for again.
    pub from: String,
    /// There is more of the conversation before it.
    pub earlier: bool,
    /// It is all that was asked for.
    pub full: bool,
}

impl TranscriptQuery {
    pub fn worktree(&self) -> &str {
        &self.worktree
    }

    /// The part of `turns` the reader asked for: nothing when they asked for no part. `whole`: they are all of the
    /// conversation, and not its end, whose first turns may be torn.
    pub fn part(&self, turns: &[Value], whole: bool) -> Option<Part> {
        if self.last.is_none() && self.from.is_none() {
            return None;
        }
        let asks: Vec<usize> = (0..turns.len()).filter(|at| turns[*at]["role"] == "user" && turns[*at]["id"].is_string()).collect();
        let last = self.last.unwrap_or(0);
        let had = self.from.as_deref().and_then(|from| asks.iter().position(|at| turns[*at]["id"] == from));
        let first = match had {
            Some(had) => had.saturating_sub(last),
            None => first_ask(&asks, turns.len(), last, self.lines.unwrap_or(0), |part| {
                let blocks = turns[part].iter().filter_map(|turn| turn["blocks"].as_array()).flatten();
                blocks.filter(|block| block["type"] == "text").filter_map(|block| block["text"].as_str()).map(lines_of).sum()
            }),
        };
        let start = asks.get(first).copied()?;
        Some(Part {
            start: if first == 0 && whole { 0 } else { start },
            from: turns[start]["id"].as_str()?.to_owned(),
            earlier: first > 0 || !whole,
            full: had.is_some_and(|had| had >= last),
        })
    }

    /// The transcript revision in a thread's `since`, when the approvals have not changed since
    /// (`changed`, the milliseconds the thread revision ends with): only then may the transcript
    /// alone decide that nothing did.
    fn thread_since(&self, changed: i64) -> Option<&str> {
        let (revision, at) = self.since.as_deref()?.rsplit_once(':')?;
        (at == changed.to_string() && !revision.is_empty()).then_some(revision)
    }
}

/// The session's conversation as chat turns, for the chat view over its terminal, and which
/// agent it is. `agent` in the value is the CLI's `Profile`, which the chat goes by instead of
/// the CLI's name. Reads the CLI's files: call it off the runtime.
pub fn transcript(query: &TranscriptQuery) -> Option<(Agent, Value)> {
    transcript_in(&home()?, query, None)
}

/// The transcript of the session's agent conversation in `worktree`, for the sidebar's Search.
/// Looks through the CLI's files: call it off the runtime.
pub(crate) fn transcript_path(home: &Path, cli: &str, worktree: &str, conversation: Option<&str>) -> Option<(Agent, PathBuf)> {
    if !worktree.starts_with('/') {
        return None;
    }
    let agent = Agent::of(cli)?;
    let conversation = conversation.filter(|id| !id.is_empty() && is_name(id));
    Some((agent, transcript::path(home, agent, worktree, conversation)?))
}

/// The messages in whole transcript lines (`transcript::messages`).
pub(crate) fn transcript_messages(agent: Agent, worktree: &str, lines: &str) -> Vec<String> {
    transcript::messages(agent, worktree, lines)
}

pub(crate) use transcript::one_line;

/// The last thing said in a transcript, and when (`transcript::latest`).
pub(crate) fn transcript_latest(path: &Path, agent: Agent, worktree: &str) -> Option<(String, Value)> {
    transcript::latest(path, agent, worktree)
}

/// `transcript` under `home`. With `format=thread`, `changed` is when the terminal's waiting
/// approvals last changed: a `since` naming it and the transcript's current revision answers
/// `{"revision"}` alone, as an unchanged plain read does.
pub(crate) fn transcript_in(home: &Path, query: &TranscriptQuery, changed: Option<i64>) -> Option<(Agent, Value)> {
    if !query.worktree.starts_with('/') {
        return None;
    }
    let agent = Agent::of(&query.cli)?;
    let conversation = query.session.as_deref().filter(|id| !id.is_empty() && is_name(id));
    let detailed = query.format.as_deref() == Some("thread");
    if let Some(before) = query.before.as_deref().filter(|_| detailed) {
        let path = transcript::path(home, agent, &query.worktree, conversation);
        let page = path.and_then(|path| transcript::page::read(&path, agent, &query.worktree, Some(before).filter(|before| !before.is_empty())));
        return Some((agent, transcript::page::told(page)));
    }
    if let Some(step) = query.step.as_deref().filter(|_| detailed) {
        let path = transcript::path(home, agent, &query.worktree, conversation);
        return Some((agent, transcript::page::told(path.and_then(|path| transcript::page::step(&path, agent, &query.worktree, step)))));
    }
    let since = match detailed {
        // One that has an older revision has the thread all the same, which a first read has not.
        // Nor is what is over a part it has, once that is not in the end (`enough`).
        true => query.since.as_deref().or(query.from.as_deref()).filter(|had| !had.is_empty()).map(|_| changed.and_then(|changed| query.thread_since(changed)).unwrap_or_default()),
        false => query.since.as_deref(),
    };
    let pick = |turns: &[Value], whole: bool| query.part(turns, whole);
    let pick: Option<transcript::Pick> = if detailed { Some(&pick) } else { None };
    let mut found = transcript::read_part(home, agent, &query.worktree, since, conversation, detailed, pick, query.from.is_some());
    found["agent"] = json!(agent.profile());
    Some((agent, found))
}

#[derive(serde::Deserialize)]
pub struct CommandsQuery {
    cli: String,
    worktree: String,
}

/// The slash commands the CLI offers in this worktree, for the chat's `/` suggestions.
pub async fn commands(Query(query): Query<CommandsQuery>) -> Json<Value> {
    let Some(agent) = Agent::of(&query.cli) else {
        return Json(json!({"commands": []}));
    };
    Json(commands_in(agent, PathBuf::from(query.worktree)).await)
}

/// `{"commands":[…]}` the CLI offers in `worktree`, which must be absolute: what the terminal's
/// chat and the chat engine's composer both suggest after `/`.
pub(crate) async fn commands_in(agent: Agent, worktree: PathBuf) -> Value {
    let reported = agent.reported_commands().await;
    let found = tokio::task::spawn_blocking(move || {
        let home = home()?;
        if !worktree.is_absolute() {
            return None;
        }
        Some(commands::list(&home, agent, &worktree, &reported))
    })
    .await
    .ok()
    .flatten();
    found.unwrap_or_else(|| json!({"commands": []}))
}

#[cfg(test)]
thread_local! {
    /// The home folder of a test that goes through a route, on its own thread.
    pub(crate) static TEST_HOME: std::cell::RefCell<Option<PathBuf>> = const { std::cell::RefCell::new(None) };
}

pub(crate) fn home() -> Option<PathBuf> {
    #[cfg(test)]
    if let Some(home) = TEST_HOME.with_borrow(Clone::clone) {
        return Some(home);
    }
    std::env::var_os("HOME").map(PathBuf::from)
}

/// What a fork of `cli`'s conversation in `worktree` resumes from (`AgentProbe::fork_source`).
pub(crate) fn fork_source(cli: &str, worktree: &str, conversation: &str) -> Option<String> {
    let (agent, home) = (Agent::of(cli)?, home()?);
    if !worktree.starts_with('/') {
        return None;
    }
    let conversation = Some(conversation).filter(|id| !id.is_empty() && is_name(id));
    agent.fork_source(&home, worktree, conversation)
}

/// The transcript of conversation `conversation`, which `agent` holds in `worktree` exactly
/// (`AgentProbe::conversation_in_worktree`), that a new chat can start from (`chat::knowledge`).
/// None for an id that is not a name, a worktree that is not absolute, or a conversation not on
/// disk there: no other conversation stands in for it.
pub(crate) fn conversation_in(home: &Path, agent: Agent, worktree: &str, conversation: &str) -> Option<PathBuf> {
    if !worktree.starts_with('/') || conversation.is_empty() || !is_name(conversation) {
        return None;
    }
    agent.conversation_in_worktree(home, worktree, conversation)
}

/// The conversation a session's agent is in, and its transcript: `conversation` when the app knows
/// it, else the worktree's newest that is none of `chats`' (a pane's chat works in the same
/// folder). None when there is none on disk.
pub(crate) fn current_conversation(
    home: &Path,
    agent: Agent,
    worktree: &str,
    conversation: &str,
    chats: &std::collections::HashSet<String>,
) -> Option<(String, PathBuf)> {
    let id = if conversation.is_empty() {
        agent.newest_conversation(home, worktree, chats)?
    } else {
        conversation.to_owned()
    };
    if chats.contains(&id) {
        return None;
    }
    let path = conversation_in(home, agent, worktree, &id)?;
    Some((id, path))
}

fn is_name(value: &str) -> bool {
    value
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '-')
}

/// The end of a session file. They run to tens of megabytes, and the latest turn is at the end.
fn tail(path: &Path) -> Option<String> {
    window_before(path, u64::MAX, 512 * 1024)
}

/// The `window` bytes of a file that end at `end`, or at its own end when that comes first.
fn window_before(path: &Path, end: u64, window: u64) -> Option<String> {
    let mut file = fs::File::open(path).ok()?;
    let start = file.metadata().ok()?.len().min(end).saturating_sub(window);
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut bytes = Vec::new();
    // With no `end` before it, to the file's own, what is written meanwhile included.
    file.take(end - start).read_to_end(&mut bytes).ok()?;
    Some(String::from_utf8(bytes).unwrap_or_else(|broken| String::from_utf8_lossy(broken.as_bytes()).into_owned()))
}

/// Gives `each` the lines of a file from byte `start` to byte `end`, or its own end when that comes first, and
/// whether the line is whole, which the last may not be. Answers where the last whole one ends. One line is held at
/// a time: an open chat reads megabytes of its transcript every second, and malloc keeps a buffer for them all
/// on each thread that made one.
fn lines_in(path: &Path, start: u64, end: u64, mut each: impl FnMut(&str, bool)) -> Option<u64> {
    /// What the buffer keeps after a line longer than most: a picture's runs to megabytes.
    const KEPT: usize = 256 * 1024;
    let mut file = fs::File::open(path).ok()?;
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut file = BufReader::with_capacity(64 * 1024, file.take(end.saturating_sub(start)));
    let (mut line, mut read) = (Vec::new(), start);
    while let Ok(bytes @ 1..) = file.read_until(b'\n', &mut line) {
        let whole = line.pop_if(|last| *last == b'\n').is_some();
        if whole {
            read += bytes as u64;
            line.pop_if(|last| *last == b'\r');
        }
        each(&String::from_utf8_lossy(&line), whole);
        // The rest of it may be written by now. Read on from here, that would pass for a line of its own, and both be lost.
        if !whole {
            break;
        }
        line.clear();
        line.shrink_to(KEPT);
    }
    Some(read)
}

fn newest_jsonl(directory: &Path) -> Option<PathBuf> {
    fs::read_dir(directory)
        .ok()?
        .filter_map(Result::ok)
        .filter(|entry| entry.path().extension().is_some_and(|e| e == "jsonl"))
        .max_by_key(|entry| entry.metadata().and_then(|m| m.modified()).ok())
        .map(|entry| entry.path())
}

fn percent(tokens: u64, window: Option<u64>) -> Value {
    match window {
        Some(window) if window > 0 => json!((tokens as f64 / window as f64 * 100.0).min(100.0)),
        _ => Value::Null,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_file_is_read_a_line_at_a_time_and_says_where_the_last_whole_one_ends() {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("t.jsonl");
        // One line longer than any buffer, and one that is still being written.
        let long = "x".repeat(700 * 1024);
        fs::write(&path, format!("one\r\n\n{long}\nh\u{e9}llo\nhalf")).unwrap();
        let read = |start, end| {
            let mut lines = Vec::new();
            let at = lines_in(&path, start, end, |line, whole| lines.push((line.to_owned(), whole))).unwrap();
            (lines, at)
        };
        let whole = |line: &str| (line.to_owned(), true);
        let half = 6 + long.len() as u64 + 1 + 7;
        assert_eq!(read(0, u64::MAX), (vec![whole("one"), whole(""), whole(&long), whole("h\u{e9}llo"), ("half".into(), false)], half));
        assert_eq!(read(half, u64::MAX), (vec![("half".into(), false)], half));
        // An end inside a line leaves that line for the next read, which starts where it does.
        assert_eq!(read(0, 100), (vec![whole("one"), whole(""), ("x".repeat(94), false)], 6));
        assert_eq!(read(6, half).1, half);
        assert!(lines_in(&folder.path().join("gone"), 0, 1, |_, _| {}).is_none());
    }

    #[test]
    fn a_line_finished_while_it_is_read_is_left_for_the_next_read() {
        use std::io::Write;
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("t.jsonl");
        fs::write(&path, "one\nha").unwrap();
        let mut file = fs::OpenOptions::new().append(true).open(&path).unwrap();
        let mut told = Vec::new();
        let at = lines_in(&path, 0, u64::MAX, |line, whole| {
            told.push((line.to_owned(), whole));
            if !whole {
                file.write_all(b"lf\ntwo\n").unwrap();
            }
        });
        assert_eq!((at, told), (Some(4), vec![("one".into(), true), ("ha".into(), false)]));
        let mut rest = Vec::new();
        lines_in(&path, 4, u64::MAX, |line, _| rest.push(line.to_owned()));
        assert_eq!(rest, ["half", "two"]);
    }

    #[test]
    fn each_cli_is_found_by_the_name_it_carries_and_no_other() {
        for agent in Agent::ALL {
            assert_eq!(Agent::of(agent.profile().id), Some(agent));
        }
        assert_eq!(Agent::of(""), None);
        assert_eq!(Agent::of("gemini"), None);
    }

    /// The app starts sessions in the CLIs `SessionAgent` lists; each but the plain shell must be
    /// one this registry knows, or every request for it answers empty. Asserted against the Swift
    /// source, as `route_contract` asserts `Routes.swift`.
    #[test]
    fn every_cli_the_native_app_starts_is_known_here() {
        let swift = include_str!("../../../../macos/Services/Workspace/SessionOperations.swift");
        let cases = swift
            .split("enum SessionAgent")
            .nth(1)
            .and_then(|body| body.lines().map(str::trim).find(|line| line.starts_with("case ")))
            .expect("SessionAgent's cases");
        // `case shell = "", claude, codex`: each a name, or a name and its raw value.
        let names: Vec<&str> = cases["case ".len()..]
            .split(',')
            .map(|case| match case.split_once('=') {
                Some((_, raw)) => raw.trim().trim_matches('"'),
                None => case.trim(),
            })
            .filter(|name| !name.is_empty())
            .collect();
        assert!(names.len() >= 2, "parsed too few CLIs: {names:?}");
        let unknown: Vec<_> = names.iter().filter(|name| Agent::of(name).is_none()).collect();
        assert!(unknown.is_empty(), "the native app starts CLIs this backend does not know: {unknown:?}");
    }

    #[test]
    fn every_adapters_empty_hooks_file_is_json() {
        for agent in Agent::ALL {
            let empty: Value = serde_json::from_str(agent.hooks().empty).expect(agent.profile().id);
            assert!(empty.is_object(), "{}", agent.profile().id);
        }
    }

    #[test]
    fn a_profile_is_what_the_app_reads() {
        assert_eq!(json!(Agent::Claude.profile()), json!({"id": "claude", "command": "claude", "queuesMidTurn": true, "queueKey": "\r"}));
        assert_eq!(json!(Agent::Codex.profile()), json!({"id": "codex", "command": "codex", "queuesMidTurn": true, "queueKey": "\t"}));
    }
}
