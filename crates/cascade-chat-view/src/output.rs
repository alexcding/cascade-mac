//! What an agent did, as the chat view's items: a thread as the backend gives it (`{snapshotSequence, thread}`), read in order
//! and laid out as Alma lays out a coding agent's chat (`src/ios-native/Alma/Agents/AgentChatItems.swift`): a run of tool calls
//! and thinking between two messages is one quiet line that says what it did, the run at work keeps its latest steps in view,
//! and a finished turn ends in a line with how long it worked and what it changed. The same for a terminal's session, a chat of
//! our own and the iPhone, with no page and no script.
use crate::item::{Changed, Item, Kind, Part, State, clock};
use serde_json::Value;
use std::collections::{HashMap, HashSet, VecDeque};

/// What the ids of this file's steps begin with: only these stand along a line.
pub(crate) const OURS: &str = "~";
/// And of a message on its way: the thread's own takes its place.
pub(crate) const SENDING: &str = "sending:";
/// How many of the latest steps show while they run (Alma's `liveTail`).
const TAIL: usize = 4;
/// The most of what a tool was given or gave back that is shown.
const LIMIT: usize = 6_000;
/// The room under a row, and under a step of an opened run.
const GAP: f32 = 14.;
const STEP: f32 = 6.;
/// A turn shorter than this says nothing of how long it worked.
const WORKED: f64 = 10_000.;

#[derive(Clone, Debug, PartialEq)]
struct Tool { name: String, input: Value, result: Option<String>, failed: bool, done: bool, stopped: bool, /* A subagent's own chat. */ thread: Option<String>,
    /// The thread has its row alone, and what is in it is asked for once it is opened (`Output::wants`): the call's id, and the lines
    /// its edits added and took out, by file.
    more: Option<String>, counts: Vec<(String, u32, u32)> }
/// What an opened call shows: a title, text, a note, and whether it says why it failed.
type Shown = (Option<String>, String, Option<String>, bool);
/// What is in a call that was opened. It is here alone, for as long as that is open.
#[derive(Clone, Debug, PartialEq)]
enum Inside {
    /// Asked for; `late` once that takes long enough to say so.
    Asked { late: bool },
    /// `done`: the call was over by then, and there is no more to come.
    Here { boxes: Vec<Shown>, done: bool, /* Asked for again, as it ended. */ again: bool, failed: bool },
    Failed,
}
#[derive(Clone, Debug, PartialEq)]
enum What {
    /// `sending`: typed or on its way, and not in the thread yet. `joins`: it went into the turn at work.
    /// `queued`: it waits in the chat's queue (the thread's `queuedMessageIds`); `lost`: left there with nothing to wait for
    /// (`strandedMessageIds`).
    User { text: String, files: Vec<String>, sending: bool, joins: bool, queued: bool, lost: bool },
    Words { text: String, live: bool },
    Thought(String),
    Tool(Tool),
    Failure(String),
    Divider(String),
    Plan(String),
    /// A question the person answered.
    Answered(String),
}
#[derive(Clone, Debug, PartialEq)]
struct Event { id: String, at: f64, turn: Option<String>, what: What }
impl Event {
    fn step(&self) -> bool { matches!(self.what, What::Tool(_)) }
    fn runs(&self) -> bool { matches!(self.what, What::Tool(_) | What::Thought(_)) }
    /// What opens it. A subagent's row names its chat, which an app that shows chats opens in place of the boxes.
    fn key(&self) -> &str { match &self.what { What::Tool(Tool { thread: Some(chat), .. }) => chat, _ => &self.id } }
}

/// A message on its way, which the thread does not have yet: it shows at once, until the thread has it.
#[derive(Clone, Debug, PartialEq, serde::Deserialize)]
pub struct Sent { pub id: String, pub text: String, #[serde(default)] pub had: Option<usize>,
    /// The names of the files with it, which its agent writes as `[Image #1]` or their paths.
    #[serde(default)] pub files: Vec<String> }
/// One of those, and how many of the same words the thread had when it was sent: with more, it is there.
struct Pending { sent: Sent, had: usize, there: bool }

/// A conversation, with what the reader opened in it.
#[derive(Default)]
pub struct Output { id: String, pub(crate) earlier: usize, events: Vec<Event>, changes: HashMap<String, Changed>, working: Option<f64>, waits: Option<&'static str>, folder: String, pending: Vec<Pending>, opened: HashSet<String>, inside: HashMap<String, Inside> }

fn text<'a>(v: &'a Value, key: &str) -> &'a str { v[key].as_str().unwrap_or_default() }

/// Milliseconds since 1970 of `2026-10-05T17:48:37.577Z`, as every time here is written.
fn time(v: &Value) -> Option<f64> {
    let s = v.as_str()?;
    let n = |r: std::ops::Range<usize>| s.get(r)?.parse::<i64>().ok();
    let (y, m, d) = (n(0..4)?, n(5..7)?, n(8..10)?);
    // Days from the civil date (Howard Hinnant's).
    let (y, m9) = (if m <= 2 { y - 1 } else { y }, (m + 9) % 12);
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + (153 * m9 + 2) / 5 + d - 1 - 719_468;
    let rest = s.get(19..)?;
    let digits = rest.strip_prefix('.').map(|r| r.bytes().take_while(u8::is_ascii_digit).count()).unwrap_or(0);
    let part = if digits > 0 { format!("0.{}", &rest[1..1 + digits]).parse::<f64>().unwrap_or(0.) * 1000. } else { 0. };
    let zone = match rest.get(if digits > 0 { 1 + digits } else { 0 }..)? {
        z if z.len() >= 6 && z.starts_with(['+', '-']) => (z[1..3].parse::<i64>().ok()? * 60 + z[4..6].parse::<i64>().ok()?) * if z.starts_with('-') { -1 } else { 1 },
        _ => 0,
    };
    Some(((days * 86_400 + n(11..13)? * 3600 + n(14..16)? * 60 + n(17..19)? - zone * 60) * 1000) as f64 + part)
}

/// What the key of a row that asks again for a call begins with.
const AGAIN: &str = "again:";

/// Never within a character.
fn clip(s: &str) -> String {
    match s.char_indices().nth(LIMIT) { Some((at, _)) => format!("{}\n…", &s[..at]), None => s.into() }
}
fn one_line(s: &str) -> String { s.split_whitespace().collect::<Vec<_>>().join(" ") }

/// A tool's result as words: text, or a list of blocks with some in them.
fn words(v: &Value) -> Option<String> {
    match v {
        Value::String(s) => Some(s.clone()),
        Value::Array(all) => Some(all.iter().filter_map(|b| b.as_str().or(b["text"].as_str())).collect::<Vec<_>>().join("\n")),
        Value::Object(o) => ["content", "output", "stdout", "aggregated_output", "aggregatedOutput", "text"].iter().find_map(|k| o.get(*k)).and_then(words),
        _ => None,
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Sort { Command, Edit, Read, Search, Web, Agent, Other }
const SORTS: [Sort; 7] = [Sort::Command, Sort::Edit, Sort::Read, Sort::Search, Sort::Web, Sort::Agent, Sort::Other];

impl Tool {
    /// An activity's payload, of the chat `chat`; `summary` names one that has no name.
    fn of(p: &Value, summary: &str, chat: &str) -> Self {
        let data = &p["data"];
        let number = |v: &Value| v.as_u64().unwrap_or(0) as u32;
        Self {
            name: [data["toolName"].as_str(), p["title"].as_str(), Some(summary)].into_iter().flatten().find(|n| !n.is_empty()).unwrap_or("Tool").to_string(),
            input: [&data["input"], &data["item"]].into_iter().find(|v| v.as_object().is_some_and(|o| !o.is_empty())).cloned().unwrap_or(Value::Null),
            result: [&data["result"], &data["rawOutput"], &data["output"], &data["item"]].into_iter().find_map(words).filter(|r| !r.is_empty()),
            failed: text(p, "status") == "failed" || data["result"]["is_error"] == true,
            done: matches!(text(p, "status"), "completed" | "failed" | "declined"),
            stopped: false,
            thread: data["receiverThreadId"].as_str().or(data["item"]["receiverThreadIds"][0].as_str()).filter(|c| !c.is_empty()).map(|c| format!("subagent:{chat}:{c}")),
            more: data["toolCallId"].as_str().filter(|_| data["more"] == true).map(String::from),
            counts: data["edits"].as_array().into_iter().flatten().map(|e| (text(e, "path").to_string(), number(&e["added"]), number(&e["removed"]))).collect(),
        }
    }
    fn plain(&self) -> &str {
        let n = self.name.trim();
        ["default_api:", "functions.", "mcp_tools_"].iter().find_map(|p| n.strip_prefix(p)).unwrap_or(n)
    }
    /// Alma's `AgentStepsSummary.kind`.
    fn sort(&self) -> Sort {
        match self.plain().to_lowercase().as_str() {
            "bash" | "bashoutput" | "killshell" | "shell" | "exec_command" | "local_shell" | "run_command" | "write_stdin" | "terminal" | "command run" => Sort::Command,
            "edit" | "multiedit" | "write" | "notebookedit" | "apply_patch" | "edit_file" | "write_file" | "file change" => Sort::Edit,
            "read" | "view" | "read_file" | "view_file" | "view_image" | "list_dir" => Sort::Read,
            "grep" | "glob" | "ls" | "find" | "search" | "grep_search" | "search_files" | "ripgrep" | "toolsearch" => Sort::Search,
            "webfetch" | "websearch" | "web_search" | "fetch_url" | "web search" => Sort::Web,
            "task" | "agent" | "subagent" | "spawn_agent" => Sort::Agent,
            _ => Sort::Other,
        }
    }
    fn icon(&self) -> &'static str {
        match self.sort() {
            Sort::Command => "tool-terminal", Sort::Edit => "tool-pencil", Sort::Read => "tool-file-read", Sort::Search => "tool-search",
            Sort::Web => "tool-globe", Sort::Agent => "tool-bot",
            Sort::Other => if self.name.starts_with("mcp__") { "tool-mcp" } else { "tool-tool-call" },
        }
    }
    /// `mcp__linear__get_issue` is "Get issue".
    fn title(&self) -> String {
        let n = self.plain();
        let n = if n.starts_with("mcp__") { n.rsplit("__").next().filter(|s| !s.is_empty()).unwrap_or(n) } else { n };
        let n = if n.contains(['_', '-']) { one_line(&n.replace(['_', '-'], " ")) } else { n.to_string() };
        let mut c = n.chars();
        c.next().map(|a| a.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default()
    }
    fn path(&self) -> Option<&str> { ["file_path", "path", "notebook_path", "TargetFile"].iter().find_map(|k| self.input[*k].as_str()).filter(|p| !p.is_empty()) }
    fn command(&self) -> Option<String> {
        ["command", "cmd"].iter().find_map(|k| match &self.input[*k] {
            Value::String(s) => Some(s.clone()),
            Value::Array(all) => Some(all.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" ")),
            _ => None,
        }).filter(|c| !c.trim().is_empty())
    }
    /// What it is about, in a line.
    fn about(&self, folder: &str) -> String {
        if let Some(says) = self.input["description"].as_str().filter(|s| !s.trim().is_empty()) { return one_line(says) }
        if let Some(command) = self.command() { return one_line(&command) }
        if let Some(path) = self.path() { return path.strip_prefix(folder).filter(|_| !folder.is_empty()).and_then(|p| if folder.ends_with('/') { Some(p) } else { p.strip_prefix('/') }).filter(|p| !p.is_empty()).unwrap_or(path).to_string() }
        ["pattern", "query", "url", "prompt", "subject", "skill"].iter().find_map(|k| self.input[*k].as_str()).map(|s| one_line(s).chars().take(200).collect()).unwrap_or_default()
    }
    /// The two sides of each change it makes, by file.
    fn edits(&self) -> Vec<(String, String, String)> {
        if self.sort() != Sort::Edit { return vec![] }
        let path = self.path().unwrap_or_default().to_string();
        let side = |v: &Value, k: &str| v[k].as_str().unwrap_or_default().to_string();
        if let Some(all) = self.input["edits"].as_array() { return all.iter().map(|e| (e["file_path"].as_str().unwrap_or(&path).to_string(), side(e, "old_string"), side(e, "new_string"))).collect() }
        if self.input["new_string"].is_string() { return vec![(path, side(&self.input, "old_string"), side(&self.input, "new_string"))] }
        if self.input["content"].is_string() { return vec![(path, String::new(), side(&self.input, "content"))] }
        vec![]
    }
    /// The lines each file's edits added and took out.
    fn counts(&self) -> Vec<(String, u32, u32)> {
        if self.more.is_some() { return if self.sort() == Sort::Edit { self.counts.clone() } else { vec![] } }
        self.edits().into_iter().map(|(path, old, new)| { let (_, added, removed) = diff(&old, &new); (path, added, removed) }).collect()
    }
    /// What it was given and gave back.
    fn boxes(&self) -> Vec<Shown> {
        let edits = self.edits();
        let mut boxes: Vec<Shown> = vec![];
        if edits.is_empty() {
            match self.command() {
                Some(command) => boxes.push((None, format!("$ {command}"), None, false)),
                None if self.input.as_object().is_some_and(|o| !o.is_empty()) => boxes.push((None, serde_json::to_string_pretty(&self.input).unwrap_or_default(), None, false)),
                None => {}
            }
        }
        for (path, old, new) in &edits { boxes.push((Some(path.clone()).filter(|p| !p.is_empty()), diff(old, new).0, None, false)) }
        // What an edit gives back only says it was made.
        if let Some(result) = self.result.as_ref().filter(|r| !r.trim().is_empty() && (edits.is_empty() || self.failed)) { boxes.push((None, result.clone(), None, self.failed)) }
        for b in &mut boxes { b.1 = clip(&b.1) }
        boxes
    }
    fn state(&self) -> State { if !self.done { if self.stopped { State::None } else { State::Runs } } else if self.failed { State::Failed } else { State::Done } }
}

/// The lines of a change, those on both sides at its start and its end left out: `(a line of the diff, …)`, what was added, what was taken out.
fn diff(old: &str, new: &str) -> (String, u32, u32) {
    let (a, b): (Vec<_>, Vec<_>) = (old.lines().collect(), new.lines().collect());
    let head = a.iter().zip(&b).take_while(|(a, b)| a == b).count();
    let tail = a[head..].iter().rev().zip(b[head..].iter().rev()).take_while(|(a, b)| a == b).count();
    let (gone, come) = (&a[head..a.len() - tail], &b[head..b.len() - tail]);
    let before = a[head.saturating_sub(2)..head].iter().map(|l| format!("  {l}"));
    let after = a[a.len() - tail..].iter().take(2).map(|l| format!("  {l}"));
    let lines: Vec<String> = before.chain(gone.iter().map(|l| format!("- {l}"))).chain(come.iter().map(|l| format!("+ {l}"))).chain(after).collect();
    (lines.join("\n"), come.len() as u32, gone.len() as u32)
}

/// What a run of tool calls did, in a line; a file edited twice counts once (Alma's `AgentStepsSummary.summary`).
fn summary(tools: &[&Tool]) -> String {
    let mut files = HashSet::new();
    let mut count = |s: Sort| tools.iter().filter(|t| t.sort() == s && (s != Sort::Edit || t.path().is_none_or(|p| files.insert(p.to_string())))).count();
    let line = SORTS.iter().filter_map(|&s| {
        let n = count(s);
        let many = |one: &str, some: &str| if n == 1 { one.to_string() } else { some.replace('#', &n.to_string()) };
        (n > 0).then(|| match s {
            Sort::Command => many("ran 1 command", "ran # commands"),
            Sort::Edit => many("edited 1 file", "edited # files"),
            Sort::Read => many("read 1 file", "read # files"),
            Sort::Search => many("searched once", "searched # times"),
            Sort::Web => many("looked up 1 page", "looked up # pages"),
            Sort::Agent => many("ran 1 subagent", "ran # subagents"),
            Sort::Other => {
                let names: Vec<String> = tools.iter().filter(|t| t.sort() == Sort::Other).map(|t| t.title()).collect();
                if names[0].is_empty() || names.iter().any(|x| *x != names[0]) { many("1 other step", "# other steps") } else if n == 1 { names[0].clone() } else { format!("{} ×{n}", names[0]) }
            }
        })
    }).collect::<Vec<_>>().join(", ");
    let mut c = line.chars();
    c.next().map(|a| a.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default()
}

impl Output {
    /// Reads the thread again; false for what is none. Another conversation's opens with nothing opened in it.
    pub fn read(&mut self, json: &str) -> bool {
        let Ok(all) = serde_json::from_str::<Value>(json) else { return false };
        let thread = if all["thread"].is_object() { &all["thread"] } else { &all };
        let Some(id) = thread["id"].as_str() else { return false };
        if self.id != id {
            // Nameless until its first message is there: that one is still on its way.
            let pending = if self.id.is_empty() { std::mem::take(&mut self.pending) } else { vec![] };
            *self = Self { id: id.into(), pending, ..Self::default() }
        }
        // Older messages that now come before the first there was are no arrival, whatever they say.
        let first = self.events.iter().find(|e| matches!(e.what, What::User { .. } | What::Words { .. })).map(|e| e.id.clone());
        self.earlier = all["earlierSaid"].as_array().map_or(0, Vec::len);
        self.take(thread);
        let older = first.and_then(|id| self.events.iter().position(|e| e.id == id)).unwrap_or(0);
        for i in 0..self.pending.len() { self.pending[i].had += Self::says(&self.events[..older], &self.pending[i].sent) }
        for i in 0..self.pending.len() { self.pending[i].there |= self.said(&self.pending[i].sent) > self.pending[i].had }
        true
    }
    /// The messages on their way now.
    pub fn sending(&mut self, all: Vec<Sent>) {
        let mut were = std::mem::take(&mut self.pending);
        for sent in all {
            let had = self.said(&sent) + self.pending.iter().filter(|p| !p.there && one_line(&p.sent.text) == one_line(&sent.text)).count();
            self.pending.push(match were.iter().position(|p| p.sent.id == sent.id) { Some(i) => were.swap_remove(i), None => {
                let had = sent.had.unwrap_or(had);
                Pending { there: self.said(&sent) > had, sent, had }
            } });
        }
    }
    /// How often the person said what `sent` does.
    fn said(&self, sent: &Sent) -> usize { Self::says(&self.events, sent) }
    fn says(events: &[Event], sent: &Sent) -> usize {
        let text = one_line(&sent.text);
        let with = |t: &str| sent.files.iter().all(|f| t.contains(f.as_str()) || t.contains("[Image #")) && t.contains(&text);
        events.iter().filter(|e| matches!(&e.what, What::User { text: t, .. } if one_line(t) == text || !sent.files.is_empty() && with(&one_line(t)))).count()
    }
    /// Opens what `key` names, or closes it.
    pub fn toggle(&mut self, key: &str) {
        if let Some(call) = key.strip_prefix(AGAIN) {
            // What was read of it before it ended stays while the rest is asked for.
            if let Some(Inside::Here { again, failed, .. }) = self.inside.get_mut(call) { (*again, *failed) = (false, false) } else { self.inside.remove(call); }
            return;
        }
        if !self.opened.remove(key) { self.opened.insert(key.into()); return }
        // What was in it goes with it.
        for e in &self.events { if let What::Tool(Tool { more: Some(call), .. }) = &e.what { if e.key() == key { self.inside.remove(call); } } }
    }
    /// The next call that was opened and is not here, which is then asked for: until it is `told`. One that ended since is asked for once more.
    pub fn wants(&mut self) -> Option<String> {
        let (opened, inside) = (&self.opened, &self.inside);
        let call = self.events.iter().find_map(|e| match &e.what {
            What::Tool(t @ Tool { more: Some(call), .. }) if opened.contains(e.key()) && match inside.get(call) {
                None => true,
                Some(Inside::Here { done, again, .. }) => t.done && !done && !again,
                Some(_) => false,
            } => Some(call.clone()),
            _ => None,
        })?;
        match self.inside.get_mut(&call) { Some(Inside::Here { again, .. }) => *again = true, _ => { self.inside.insert(call.clone(), Inside::Asked { late: false }); } }
        Some(call)
    }
    /// It is still not here. Whether that is to be shown.
    pub fn late(&mut self, call: &str) -> bool {
        match self.inside.get_mut(call) { Some(Inside::Asked { late }) => !std::mem::replace(late, true), _ => false }
    }
    /// What is in a call, `{status, data}` as a thread's activity has them, or nothing when that could not be had. Whether anything
    /// changed: one that was closed meanwhile wants it no more.
    pub fn told(&mut self, call: &str, json: &str) -> bool {
        let Some(inside) = self.inside.get_mut(call) else { return false };
        let Some(p) = serde_json::from_str::<Value>(json).ok().filter(|p| p["data"].is_object()) else {
            // What was there before it ended still is.
            if let Inside::Here { failed, .. } = inside { *failed = true } else { *inside = Inside::Failed }
            return true;
        };
        let mut t = Tool::of(&p, "", &self.id);
        t.more = None;
        // Once more is enough, whatever that says.
        let again = matches!(inside, Inside::Here { .. });
        *inside = Inside::Here { boxes: t.boxes(), done: t.done, again, failed: false };
        true
    }

    fn take(&mut self, thread: &Value) {
        let list = |k: &str| thread[k].as_array().map(Vec::as_slice).unwrap_or_default();
        let session = &thread["session"];
        let runs = matches!(text(session, "status"), "running" | "starting" | "connecting");
        let turn = &thread["latestTurn"];
        let current = session["activeTurnId"].as_str().or(turn["turnId"].as_str()).filter(|_| runs);
        let mut events: Vec<(f64, u64, Event)> = vec![];
        // The messages that have a turn of their own, and whether it is still to come.
        let mut own: HashMap<String, bool> = HashMap::new();
        let mut last = 0.;
        // Sent while the turn at work already was: it waits for that turn to end.
        let asked = time(&turn["requestedAt"]).filter(|_| current.is_some() && turn["completedAt"].is_null());
        let queue: HashSet<&str> = list("queuedMessageIds").iter().filter_map(Value::as_str).collect();
        let stranded: HashSet<&str> = list("strandedMessageIds").iter().filter_map(Value::as_str).collect();
        for m in list("messages") {
            let at = time(&m["createdAt"]).unwrap_or(last);
            last = at;
            let said = text(m, "text").to_string();
            let what = match text(m, "role") {
                "user" => {
                    let files = m["attachments"].as_array().into_iter().flatten().filter_map(|f| f["name"].as_str().or(f["type"].as_str())).map(String::from).collect();
                    let lost = stranded.contains(text(m, "id"));
                    let queued = queue.contains(text(m, "id")) || lost;
                    let waits = queued || m["startsNewTurn"] == true && asked.is_some_and(|asked| at > asked);
                    // One still in the queue has no turn yet: it is drawn at the end, past every answer.
                    if m["startsNewTurn"] == true && !queued { own.insert(text(m, "id").to_string(), waits); }
                    What::User { text: said, files, sending: false, joins: waits || m["startsNewTurn"] == false, queued, lost }
                }
                "assistant" if !said.trim().is_empty() => What::Words { text: said, live: m["streaming"] == true },
                _ => continue,
            };
            events.push((at, 0, Event { id: text(m, "id").into(), at, turn: m["turnId"].as_str().map(String::from), what }));
        }
        let mut calls: HashMap<String, usize> = HashMap::new();
        let mut waits: Vec<(String, &'static str)> = vec![];
        for a in list("activities") {
            let (kind, p) = (text(a, "kind"), &a["payload"]);
            let at = time(&a["createdAt"]).unwrap_or(last);
            let turn = a["turnId"].as_str().map(String::from);
            let order = a["sequence"].as_u64().unwrap_or(u64::MAX);
            let mut add = |id: String, what: What| events.push((at, order, Event { id, at, turn: turn.clone(), what }));
            let id = || text(a, "id").to_string();
            match kind {
                _ if text(p, "itemType") == "reasoning" || kind.starts_with("reasoning") => {
                    let said = p["detail"].as_str().or(p["text"].as_str()).unwrap_or_default().trim();
                    if !said.is_empty() { add(format!("{OURS}{}", id()), What::Thought(said.into())) }
                }
                "tool.started" | "tool.updated" | "tool.completed" => {
                    let data = &p["data"];
                    let call = ["toolCallId", "callId", "itemId"].iter().find_map(|k| data[*k].as_str()).or(p["itemId"].as_str()).map(String::from).unwrap_or_else(id);
                    let new = Tool::of(p, text(a, "summary"), &self.id);
                    let ended = kind == "tool.completed" || new.done;
                    match calls.get(&call) {
                        Some(&ix) => if let What::Tool(t) = &mut events[ix].2.what {
                            if !new.input.is_null() { t.input = new.input }
                            if new.result.is_some() { t.result = new.result }
                            if new.thread.is_some() { t.thread = new.thread }
                            if new.more.is_some() { (t.more, t.counts) = (new.more, new.counts) }
                            t.failed |= new.failed;
                            t.done |= ended;
                        },
                        None => {
                            calls.insert(call.clone(), events.len());
                            events.push((at, order, Event { id: format!("{OURS}tool:{call}"), at, turn, what: What::Tool(Tool { done: ended, ..new }) }));
                        }
                    }
                }
                "approval.requested" => waits.push((text(p, "requestId").into(), "Waiting for your approval")),
                "user-input.requested" => waits.push((text(p, "requestId").into(), "Waiting for your answer")),
                "approval.resolved" => waits.retain(|w| w.0 != text(p, "requestId")),
                // An answer nobody was there to take; one that may be given again waits on.
                "provider.approval.respond.failed" | "provider.user-input.respond.failed" if text(p, "settlementStatus") != "retryable" => waits.retain(|w| w.0 != text(p, "requestId")),
                "user-input.resolved" => {
                    waits.retain(|w| w.0 != text(p, "requestId"));
                    let said: Vec<String> = p["answers"].as_object().into_iter().flatten().filter_map(|(_, v)| words(v)).filter(|s| !s.is_empty()).map(|s| s.replace('\n', ", ")).collect();
                    if !said.is_empty() { add(id(), What::Answered(said.join("\n"))) }
                }
                "runtime.error" | "provider.turn.start.failed" => add(id(), What::Failure(p["message"].as_str().or(p["detail"].as_str()).or(a["summary"].as_str()).unwrap_or_default().into())),
                "provider.handoff" => add(id(), What::Divider(text(a, "summary").into())),
                "context-compaction" => add(id(), What::Divider(text(a, "summary").into())),
                _ => {}
            }
        }
        for p in list("proposedPlans") {
            let at = time(&p["createdAt"]).unwrap_or(last);
            events.push((at, u64::MAX, Event { id: text(p, "id").into(), at, turn: p["turnId"].as_str().map(String::from), what: What::Plan(text(p, "planMarkdown").into()) }));
        }
        // A call left open by a turn that is over runs no more.
        for (_, _, e) in &mut events { if let What::Tool(t) = &mut e.what { t.stopped = !t.done && (current.is_none() || e.turn.as_deref() != current) } }
        events.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));
        let (held, said): (Vec<_>, Vec<_>) = events.into_iter().map(|e| e.2).partition(|e| matches!(e.what, What::User { queued: true, .. }));
        self.events = in_turns(said, &own, current);
        self.events.extend(held);
        // A turn on its way counts from when it was asked for, or from the end of the last one, which is still the thread's latest.
        let over = time(&turn["completedAt"]);
        let asked = || self.events.iter().filter(|e| matches!(e.what, What::User { .. })).map(|e| e.at).chain(over).reduce(f64::max);
        let begun = if over.is_none() { time(&turn["startedAt"]).or(time(&turn["requestedAt"])) } else { None };
        self.working = runs.then(|| begun.or_else(asked).or(self.events.last().map(|e| e.at)).unwrap_or(0.));
        self.waits = waits.last().map(|w| w.1);
        self.folder = text(thread, "worktreePath").into();
        self.changes = list("checkpoints").iter().filter_map(|c| {
            let files = c["files"].as_array().filter(|f| !f.is_empty())?;
            let sum = |k: &str| files.iter().map(|f| f[k].as_u64().unwrap_or(0) as u32).sum();
            let turn = c["turnId"].as_str()?;
            Some((turn.to_string(), Changed { files: files.len() as u32, added: sum("additions"), removed: sum("deletions"), review: Some(format!("review:{turn}")) }))
        }).collect();
    }

    /// The conversation's items; `day` writes a time of day.
    pub fn items(&self, day: impl Fn(f64) -> String) -> Vec<Item> {
        let folder = self.folder.as_str();
        let sent = self.pending.iter().filter(|p| !p.there).map(|p| Event {
            id: format!("{SENDING}{}", p.sent.id), at: f64::MAX, turn: None, what: What::User { queued: false, lost: false, text: p.sent.text.clone(), files: p.sent.files.clone(), sending: true, joins: self.working.is_some() },
        });
        let events: Vec<Event> = self.events.iter().cloned().chain(sent).collect();
        // A message held in the queue, drawn at the end, closes the turn before it too, but begins none.
        let opens = |e: &Event| matches!(e.what, What::User { joins: false, .. });
        let starts = |e: &Event| opens(e) || matches!(e.what, What::User { queued: true, .. });
        let mut out: Vec<Item> = vec![];
        let put = |out: &mut Vec<Item>, id: String, gap: f32, kind: Kind| out.push(Item { id, gap, kind });
        // The turn at work is the last one; its last run keeps its steps in view.
        let begins = events.iter().rposition(|e| opens(e) && e.at < f64::MAX).unwrap_or(0);
        let held = self.working.and_then(|_| (begins..events.len()).rev().find(|&i| events[i].step())).map(|mut i| { while i > begins && events[i - 1].runs() { i -= 1 } i });
        let (mut from, mut said, mut end, mut reply) = (None::<f64>, Vec::<String>::new(), None::<f64>, None::<String>);
        let (mut turn, mut first) = (None::<String>, 0usize);
        let mut i = 0;
        loop {
            // A turn is over where the next begins, or where the conversation ends with nobody at work.
            let over = match events.get(i) { Some(e) => starts(e), None => self.working.is_none() };
            if over {
                if let Some(id) = reply.take() {
                    let worked = from.zip(end).map(|(a, b)| b - a).filter(|w| *w >= WORKED).map(clock);
                    let changed = turn.as_ref().and_then(|t| self.changes.get(t)).cloned().or_else(|| changed(&events[first..i]));
                    if let Some(last) = out.last_mut() { last.gap = last.gap.min(6.) }
                    put(&mut out, format!("{id}:foot"), 12., Kind::Foot { copy: Some(said.join("\n\n")), time: end.map(&day), worked, changed });
                }
                // One that waited is worked on from where the turn before it ended.
                (from, end, turn, first) = (events.get(i).map(|e| if e.at < f64::MAX { e.at.max(end.unwrap_or(0.)) } else { e.at }), None, None, i);
                said.clear();
            }
            let Some(e) = events.get(i) else { break };
            if turn.is_none() { turn = e.turn.clone() }
            if e.at < f64::MAX && !starts(e) { end = Some(e.at) }
            if e.runs() {
                let to = i + events[i..].iter().take_while(|e| e.runs()).count();
                self.run(&events[i..to], i.checked_sub(1).map(|p| events[p].at.max(from.unwrap_or(0.))), events.get(to), held == Some(i), folder, &mut out);
                if let Some(last) = events[i..to].last() { end = Some(last.at) }
                i = to;
                continue;
            }
            match &e.what {
                What::User { text, files, sending, queued, lost, .. } => put(&mut out, e.id.clone(), 16., Kind::User {
                    text: text.clone(), files: files.clone(), extras: 0, copy: Some(text.clone()), time: (!sending).then(|| day(e.at)), queued: *queued, lost: *lost,
                }),
                What::Words { text, live } => {
                    put(&mut out, e.id.clone(), GAP, Kind::Text { text: text.clone(), live: *live, muted: false, inset: 0 });
                    said.push(text.clone());
                    reply = Some(e.id.clone());
                }
                What::Failure(text) => put(&mut out, e.id.clone(), GAP, Kind::Banner { title: "The agent stopped".into(), text: text.clone() }),
                What::Divider(text) => put(&mut out, e.id.clone(), GAP, Kind::Divider { text: text.clone() }),
                What::Plan(text) => put(&mut out, e.id.clone(), 16., Kind::Plan { text: text.clone() }),
                What::Answered(text) => put(&mut out, e.id.clone(), GAP, Kind::Note { text: format!("You answered: {text}") }),
                What::Tool(_) | What::Thought(_) => unreachable!("in a run"),
            }
            i += 1;
        }
        // One line at the end while it works, whatever else moves.
        if let Some(since) = self.working {
            let (words, moves) = match self.waits { Some(w) => (w.to_string(), false), None => ("Working for ".to_string(), true) };
            put(&mut out, "working".into(), 4., Kind::Working { text: words, since: moves.then_some(since) });
        }
        out
    }

    /// A run of steps: `before` is when what stands over it was said, `next` what comes after.
    fn run(&self, all: &[Event], before: Option<f64>, next: Option<&Event>, held: bool, folder: &str, out: &mut Vec<Item>) {
        let tools: Vec<&Tool> = all.iter().filter_map(|e| if let What::Tool(t) = &e.what { Some(t) } else { None }).collect();
        if tools.is_empty() {
            // Thinking alone is a line of its own each.
            for (n, e) in all.iter().enumerate() { self.thought(e, if n == 0 { before } else { Some(all[n - 1].at) }, false, GAP, 0, out) }
            return;
        }
        let key = format!("run:{}", all[0].id);
        let open = self.opened.contains(&key);
        let live = held || tools.iter().any(|t| t.state() == State::Runs);
        let done: Vec<&Tool> = if live { tools.iter().copied().filter(|t| t.done).collect() } else { tools.clone() };
        let mut says = if done.is_empty() { "Working…".to_string() } else { summary(&done) };
        if !live && all.iter().any(|e| matches!(e.what, What::Thought(_))) { says = format!("Thought · {says}") }
        let mut parts = vec![Part::of(says)];
        let until = next.filter(|e| matches!(e.what, What::Words { .. })).or(all.last()).map(|e| e.at);
        if let (false, Some(took)) = (live, before.zip(until).map(|(a, b)| b - a).filter(|t| (1_000. ..=43_200_000.).contains(t))) { parts.push(Part { faint: true, ..Part::of(format!("  {}", clock(took))) }) }
        let state = if live { State::Runs } else if tools.iter().any(|t| t.failed) { State::Failed } else { State::None };
        let shown = if open { all } else if live { &all[all.len().saturating_sub(TAIL)..] } else { &[] };
        out.push(Item { id: key.clone(), gap: if shown.is_empty() { GAP } else { STEP }, kind: Kind::Line {
            parts, icon: None, inset: 0, toggle: Some(key), open, chevron: true, shimmer: false, added: 0, removed: 0, state,
        } });
        let skipped = all.len() - shown.len();
        for (n, e) in shown.iter().enumerate() {
            let at = skipped + n;
            match &e.what {
                What::Tool(t) => self.tool(e, t, folder, out),
                _ => self.thought(e, if at == 0 { before } else { Some(all[at - 1].at) }, true, STEP, 1, out),
            }
        }
        if let (false, Some(last)) = (shown.is_empty(), out.last_mut()) { last.gap = GAP }
    }

    fn thought(&self, e: &Event, before: Option<f64>, begins_open: bool, gap: f32, inset: u8, out: &mut Vec<Item>) {
        let What::Thought(text) = &e.what else { return };
        // One in an opened run shows at once, and its key closes it.
        let open = self.opened.contains(&e.id) != begins_open;
        let took = before.map(|b| e.at - b).filter(|t| *t > 0. && *t < 3_600_000.).map(|t| format!("Thought for {}", clock(t.max(1_000.)))).unwrap_or_else(|| "Thought".into());
        out.push(Item { id: e.id.clone(), gap: if open { 4. } else { gap }, kind: Kind::Line {
            parts: vec![Part::of(took)], icon: None, inset, toggle: Some(e.id.clone()), open, chevron: true, shimmer: false, added: 0, removed: 0, state: State::None,
        } });
        if open { out.push(Item { id: format!("{}:text", e.id), gap, kind: Kind::Thought { text: clip(text), inset } }) }
    }

    fn tool(&self, e: &Event, t: &Tool, folder: &str, out: &mut Vec<Item>) {
        let counts = t.counts();
        let boxes = if t.more.is_some() { vec![] } else { t.boxes() };
        let opens = t.more.is_some() || !boxes.is_empty();
        let key = e.key().to_string();
        let open = self.opened.contains(&key) && opens;
        let about = t.about(folder);
        let mut parts = vec![Part { strong: true, ..Part::of(t.title()) }];
        if !about.is_empty() { parts.push(Part::of(format!("  {about}"))) }
        out.push(Item { id: e.id.clone(), gap: STEP, kind: Kind::Line {
            parts, icon: Some(t.icon().into()), inset: 1, toggle: (t.thread.is_some() || opens).then_some(key), open, chevron: false, shimmer: false, added: counts.iter().map(|c| c.1).sum(), removed: counts.iter().map(|c| c.2).sum(), state: t.state(),
        } });
        if !open { return }
        let wait = |text: &str, state: State, toggle: Option<String>| Item { id: format!("{}:wait", e.id), gap: STEP, kind: Kind::Line {
            parts: vec![Part::of(text)], icon: None, inset: 2, toggle, open: false, chevron: false, shimmer: false, added: 0, removed: 0, state,
        } };
        let mut again = None;
        let boxes = match t.more.as_ref().map(|call| (call, self.inside.get(call))) {
            None => boxes,
            Some((call, Some(Inside::Here { boxes, failed, .. }))) if !boxes.is_empty() => { again = failed.then_some(call); boxes.clone() }
            Some((_, Some(Inside::Here { failed: false, .. }))) => return out.push(wait("Nothing more to show", State::None, None)),
            Some((_, Some(Inside::Asked { late: true }))) => return out.push(wait("Loading…", State::Runs, None)),
            Some((call, Some(Inside::Failed | Inside::Here { .. }))) => { again = Some(call); vec![] }
            // Most are here before anyone would read that they are on their way.
            Some((_, None | Some(Inside::Asked { late: false }))) => return,
        };
        for (n, (title, text, note, failed)) in boxes.into_iter().enumerate() {
            out.push(Item { id: format!("{}:{n}", e.id), gap: STEP, kind: Kind::Detail { title, text, note, failed, inset: 2 } })
        }
        if let Some(call) = again { out.push(wait("Couldn’t load this. Try again", State::Failed, Some(format!("{AGAIN}{call}")))) }
    }
}

/// In time's order, but for a message sent while a turn was at work and answered in one of its own (`own`: whether that is
/// still to come): it stands after the turn it waited for, not in the middle of it. `current` is the turn at work.
fn in_turns(events: Vec<Event>, own: &HashMap<String, bool>, current: Option<&str>) -> Vec<Event> {
    if own.is_empty() { return events }
    let mut ends: HashMap<&str, usize> = HashMap::new();
    for (i, e) in events.iter().enumerate() { if let Some(t) = &e.turn { ends.insert(t, i); } }
    // Two sent in a row are answered in a row; but if one is then left with no answer, the first had none.
    let order = |in_a_row: bool| {
        let (mut out, mut waiting, mut turn, mut owed) = (Vec::with_capacity(events.len()), VecDeque::new(), None::<&str>, false);
        for (i, e) in events.iter().enumerate() {
            let next = e.turn.as_deref().filter(|t| Some(*t) != turn);
            if let Some(&to_come) = own.get(&e.id) {
                if to_come || (owed && in_a_row) || turn.is_some_and(|t| ends[t] > i) || !waiting.is_empty() { waiting.push_back(i); continue }
                owed = true;
            } else if let Some(next) = next {
                if !owed && turn.is_some() { out.extend(waiting.pop_front()) }
                (turn, owed) = (Some(next), false);
            } else if matches!(e.what, What::Failure(_)) {
                owed = false;
            }
            out.push(i);
        }
        // One may be the turn's at work, which has said nothing yet.
        let next = current.is_some_and(|c| !ends.contains_key(c)) as usize;
        let left = waiting.iter().filter(|&&i| !own[&events[i].id]).count() > next;
        out.extend(waiting);
        (out, left)
    };
    let (mut out, left) = order(true);
    if left { out = order(false).0 }
    let mut events: Vec<Option<Event>> = events.into_iter().map(Some).collect();
    out.into_iter().filter_map(|i| events[i].take()).collect()
}

/// What a turn's edits changed, where no checkpoint of it says.
fn changed(events: &[Event]) -> Option<Changed> {
    let mut files = HashSet::new();
    let mut all = Changed { files: 0, added: 0, removed: 0, review: None };
    for e in events {
        let What::Tool(t) = &e.what else { continue };
        if !t.done || t.failed { continue }
        for (path, added, removed) in t.counts() {
            files.insert(path);
            all.added += added;
            all.removed += removed;
        }
    }
    all.files = files.len() as u32;
    (all.files > 0).then_some(all)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn tool(call: &str, at: &str, name: &str, input: Value, done: bool) -> Value {
        json!({"id": format!("a-{call}"), "kind": if done { "tool.completed" } else { "tool.started" }, "turnId": "one", "createdAt": at,
            "payload": {"itemType": "command_execution", "status": if done { "completed" } else { "inProgress" }, "data": {"toolCallId": call, "toolName": name, "input": input}}})
    }
    fn thread(runs: bool, said: &[&str]) -> String {
        let users = said.iter().enumerate().map(|(n, t)| json!({"id": format!("u{n}"), "role": "user", "text": t, "createdAt": format!("2026-10-05T10:00:0{n}.000Z")}));
        let reply = json!({"id": "a", "role": "assistant", "text": "It **passes**.", "turnId": "one", "streaming": runs, "createdAt": "2026-10-05T10:00:50.000Z"});
        json!({"snapshotSequence": 1, "thread": {"id": "t", "worktreePath": "/work/app", "messages": users.chain([reply]).collect::<Vec<_>>(),
            "latestTurn": {"turnId": "one", "startedAt": "2026-10-05T10:00:00.000Z"}, "session": {"status": if runs { "running" } else { "ready" }, "activeTurnId": if runs { json!("one") } else { Value::Null }},
            "activities": [tool("c", "2026-10-05T10:00:10.000Z", "Bash", json!({"command": "npm test"}), true),
                tool("e", "2026-10-05T10:00:20.000Z", "Edit", json!({"file_path": "/work/app/src/a.rs", "old_string": "one\ntwo", "new_string": "one\nthree\nfour"}), !runs)],
            "checkpoints": []}}).to_string()
    }
    fn ids(o: &Output) -> Vec<String> { o.items(|_| "10:00".into()).into_iter().map(|i| i.id).collect() }
    fn line(i: &Item) -> String { match &i.kind { Kind::Line { parts, .. } => parts.iter().map(|p| p.text.as_str()).collect(), _ => String::new() } }

    #[test]
    fn a_finished_turn_folds_its_work_to_a_line() {
        let mut o = Output::default();
        assert!(!o.read("{}") && !o.read("no"));
        assert!(o.read(&thread(false, &["Run it"])));
        let items = o.items(|_| "10:00".into());
        assert_eq!(ids(&o), ["u0", "run:~tool:c", "a", "a:foot"]);
        assert!(line(&items[1]).starts_with("Ran 1 command, edited 1 file"), "{}", line(&items[1]));
        let Kind::Foot { copy, worked, changed, .. } = &items[3].kind else { panic!() };
        assert_eq!((copy.as_deref(), worked.as_deref()), (Some("It **passes**."), Some("50s")));
        assert_eq!(changed, &Some(Changed { files: 1, added: 2, removed: 1, review: None }));
        o.toggle("run:~tool:c");
        assert_eq!(ids(&o), ["u0", "run:~tool:c", "~tool:c", "~tool:e", "a", "a:foot"]);
        assert_eq!(line(&o.items(|_| String::new())[3]), "Edit  src/a.rs");
        o.toggle("~tool:c");
        assert!(ids(&o).contains(&"~tool:c:0".into()));
        // The same conversation read again keeps what was opened.
        o.read(&thread(false, &["Run it"]));
        assert_eq!(ids(&o).len(), 7);
    }

    /// Chats of our own: `sent` are messages by when, `did` the turns' words by when and whose.
    fn chat(sent: &[(&str, u32)], did: &[(&str, u32, &str)], now: Option<(&str, u32)>) -> Vec<String> {
        let at = |s: u32| format!("2026-10-05T10:00:{s:02}.000Z");
        let messages: Vec<Value> = sent.iter().map(|(id, s)| json!({"id": id, "role": "user", "text": id, "startsNewTurn": true, "createdAt": at(*s)}))
            .chain(did.iter().map(|(id, s, turn)| json!({"id": id, "role": "assistant", "text": id, "turnId": turn, "createdAt": at(*s)}))).collect();
        let mut o = Output::default();
        o.read(&json!({"thread": {"id": "t", "messages": messages, "activities": [], "session": {"status": if now.is_some() { "running" } else { "ready" }, "activeTurnId": now.map(|n| n.0)},
            "latestTurn": now.map(|n| json!({"turnId": n.0, "requestedAt": at(n.1), "startedAt": at(n.1), "completedAt": null}))}}).to_string());
        ids(&o)
    }

    #[test]
    fn a_message_sent_mid_turn_stands_after_that_turn() {
        // Waiting, then at work, then answered.
        assert_eq!(chat(&[("u", 1), ("v", 5)], &[("a", 3, "A"), ("b", 9, "A")], Some(("A", 1))), ["u", "a", "b", "v", "working"]);
        assert_eq!(chat(&[("u", 1), ("v", 5)], &[("a", 3, "A"), ("b", 9, "A")], Some(("B", 10))), ["u", "a", "b", "b:foot", "v", "working"]);
        let done = ["u", "a", "b", "b:foot", "v", "c", "c:foot"];
        assert_eq!(chat(&[("u", 1), ("v", 5)], &[("a", 3, "A"), ("b", 9, "A"), ("c", 12, "B")], None), done);
        // Two waited, and each has its own answer.
        assert_eq!(chat(&[("u", 1), ("v", 5), ("w", 6)], &[("a", 3, "A"), ("b", 9, "A"), ("c", 12, "B"), ("d", 15, "C")], None), ["u", "a", "b", "b:foot", "v", "c", "c:foot", "w", "d", "d:foot"]);
        // Sent before the first turn said anything.
        assert_eq!(chat(&[("u", 1), ("v", 2)], &[("a", 3, "A")], Some(("A", 1))), ["u", "a", "v", "working"]);
        assert_eq!(chat(&[("u", 1), ("v", 2)], &[("a", 3, "A"), ("b", 9, "B")], None), ["u", "a", "a:foot", "v", "b", "b:foot"]);
        // The first was stopped before it said anything: the answer is the second's.
        assert_eq!(chat(&[("u", 1), ("v", 5)], &[("a", 8, "B")], None), ["u", "v", "a", "a:foot"]);
        assert_eq!(chat(&[("u", 1), ("v", 5)], &[("a", 8, "B")], Some(("B", 6))), ["u", "v", "a", "working"]);
        // And so while the next has not said anything either.
        assert_eq!(chat(&[("u", 1), ("v", 5), ("w", 20)], &[("a", 8, "B")], Some(("C", 21))), ["u", "v", "a", "a:foot", "w", "working"]);
        // One of two that waited is at work, and has said nothing.
        assert_eq!(chat(&[("u", 1), ("v", 5), ("w", 6)], &[("a", 3, "A"), ("b", 9, "A")], Some(("B", 5))), ["u", "a", "b", "b:foot", "v", "w", "working"]);
    }

    /// A message the thread has as queued is shown so, with Steer while a turn is at work, and as lost, to send, with none.
    #[test]
    fn a_waiting_message_is_queued() {
        let at = |s: u32| format!("2026-10-05T10:00:{s:02}.000Z");
        let queued = |status: &str, listed: &[&str], stranded: &[&str]| {
            let mut o = Output::default();
            o.read(&json!({"thread": {"id": "t", "activities": [], "session": {"status": status, "activeTurnId": "A"}, "queuedMessageIds": listed, "strandedMessageIds": stranded,
                "messages": [{"id": "u", "role": "user", "text": "u", "startsNewTurn": true, "createdAt": at(1)}, {"id": "v", "role": "user", "text": "v", "startsNewTurn": true, "createdAt": at(5)}],
                "latestTurn": {"turnId": "A", "requestedAt": at(1), "startedAt": at(1), "completedAt": null}}}).to_string());
            o.items(|_| String::new()).into_iter().filter_map(|i| match i.kind { Kind::User { queued, lost, .. } => Some((i.id, queued, lost)), _ => None }).collect::<Vec<_>>()
        };
        let row = |id: &str, queued: bool, lost: bool| (id.to_string(), queued, lost);
        assert_eq!(queued("running", &["v"], &[]), [row("u", false, false), row("v", true, false)]);
        // Steered, or its turn asked for: the thread no longer has it queued.
        assert_eq!(queued("running", &[], &[]), [row("u", false, false), row("v", false, false)]);
        // Left when the agent stopped or the app quit: it waits for nothing, and goes when sent, another turn at work or not.
        assert_eq!(queued("stopped", &[], &["v"]), [row("u", false, false), row("v", true, true)]);
        assert_eq!(queued("running", &[], &["v"]), [row("u", false, false), row("v", true, true)]);
    }

    /// A message left Not sent takes no answer's place: what was sent after it is answered under it, and it stays at the end.
    #[test]
    fn a_message_not_sent_stays_at_the_end() {
        let at = |s: u32| format!("2026-10-05T10:00:{s:02}.000Z");
        let mut o = Output::default();
        o.read(&json!({"thread": {"id": "t", "activities": [], "session": {"status": "ready"}, "strandedMessageIds": ["v"],
            "messages": [
                {"id": "u", "role": "user", "text": "u", "startsNewTurn": true, "createdAt": at(1)},
                {"id": "a", "role": "assistant", "text": "a", "turnId": "A", "createdAt": at(2)},
                {"id": "v", "role": "user", "text": "v", "startsNewTurn": true, "createdAt": at(3)},
                {"id": "w", "role": "user", "text": "w", "startsNewTurn": true, "createdAt": at(10)},
                {"id": "b", "role": "assistant", "text": "b", "turnId": "B", "createdAt": at(11)}],
            "latestTurn": {"turnId": "B", "requestedAt": at(10), "startedAt": at(10), "completedAt": at(12)}}}).to_string());
        let ids: Vec<&str> = o.items(|_| String::new()).into_iter().filter_map(|i| match i.kind {
            Kind::User { text, .. } | Kind::Text { text, .. } => Some(if text == "v" { "v" } else if text == "w" { "w" } else if text == "u" { "u" } else if text == "a" { "a" } else { "b" }),
            Kind::Foot { .. } => Some("foot"),
            _ => None,
        }).collect();
        // Each answer's foot is under it, not under the message left.
        assert_eq!(ids, ["u", "a", "foot", "w", "b", "foot", "v"]);
    }

    #[test]
    fn a_file_is_named_from_the_chats_folder_and_no_other() {
        let about = |path: &str, folder: &str| Tool { name: "Read".into(), input: json!({"file_path": path}), result: None, failed: false, done: true, stopped: false, thread: None, more: None, counts: vec![] }.about(folder);
        assert_eq!(about("/work/app/src/a.rs", "/work/app"), "src/a.rs");
        assert_eq!(about("/work/app-2/a.rs", "/work/app"), "/work/app-2/a.rs");
        assert_eq!(about("/Users/x/a.rs", ""), "/Users/x/a.rs");
    }

    #[test]
    fn a_turn_on_its_way_does_not_count_from_the_last() {
        let since = |completed: Value, status: &str| {
            let mut o = Output::default();
            o.read(&json!({"thread": {"id": "t", "messages": [{"id": "u", "role": "user", "text": "u", "createdAt": "2026-10-05T10:00:01.000Z"}, {"id": "v", "role": "user", "text": "v", "createdAt": "2026-10-05T11:00:00.000Z"}],
                "activities": [], "session": {"status": status, "activeTurnId": null}, "latestTurn": {"turnId": "A", "startedAt": "2026-10-05T10:00:02.000Z", "completedAt": completed}}}).to_string());
            o.working
        };
        let at = |s: &str| time(&json!(s));
        assert_eq!(since(json!("2026-10-05T10:00:09.000Z"), "starting"), at("2026-10-05T11:00:00.000Z"));
        // Sent while the last one was at work: from the end of that.
        assert_eq!(since(json!("2026-10-05T11:30:00.000Z"), "starting"), at("2026-10-05T11:30:00.000Z"));
        assert_eq!(since(Value::Null, "running"), at("2026-10-05T10:00:02.000Z"));
    }

    #[test]
    fn a_request_nobody_can_answer_is_waited_for_no_more() {
        let waits = |more: Value| {
            let mut o = Output::default();
            let asked = json!({"id": "q", "kind": "approval.requested", "createdAt": "2026-10-05T10:00:01.000Z", "payload": {"requestId": "r"}});
            o.read(&json!({"thread": {"id": "t", "messages": [], "activities": [asked, more], "session": {"status": "running", "activeTurnId": "A"}}}).to_string());
            o.items(|_| String::new()).iter().any(|i| matches!(&i.kind, Kind::Working { text, .. } if text.starts_with("Waiting")))
        };
        let failed = |status: Value| json!({"id": "f", "kind": "provider.approval.respond.failed", "createdAt": "2026-10-05T10:00:02.000Z", "payload": {"requestId": "r", "settlementStatus": status}});
        assert!(waits(Value::Null) && waits(failed(json!("retryable"))));
        assert!(!waits(failed(json!("uncertain"))) && !waits(failed(Value::Null)));
    }

    #[test]
    fn a_subagents_row_names_its_chat() {
        let mut o = Output::default();
        let call = |kind: &str, input: Value| json!({"id": kind, "kind": kind, "turnId": "A", "createdAt": "2026-10-05T10:00:01.000Z",
            "payload": {"data": {"toolCallId": "c", "toolName": "Agent", "receiverThreadId": "c", "input": input}}});
        o.read(&json!({"thread": {"id": "t", "messages": [], "session": {"status": "running", "activeTurnId": "A"}, "activities": [call("tool.started", json!({}))]}}).to_string());
        let key = |o: &Output| o.items(|_| String::new()).iter().find_map(|i| match &i.kind { Kind::Line { toggle: Some(k), .. } if k.starts_with("subagent:") => Some(k.clone()), _ => None });
        assert_eq!(key(&o).as_deref(), Some("subagent:t:c"));
        // Where no chat is opened by it, it opens its boxes as any other call does.
        o.read(&json!({"thread": {"id": "t", "messages": [], "session": {"status": "running", "activeTurnId": "A"}, "activities": [call("tool.updated", json!({"prompt": "Look"}))]}}).to_string());
        let before = o.items(|_| String::new()).len();
        o.toggle("subagent:t:c");
        assert_eq!(o.items(|_| String::new()).len(), before + 1);
    }

    /// A call as a row alone, which is how a session's thread has it (`cascade-backend`'s `chat/steps.rs`).
    fn short(call: &str, name: &str, input: Value, edits: Value, status: &str) -> Value {
        json!({"id": format!("tool:{call}"), "kind": if status == "inProgress" { "tool.started" } else { "tool.completed" }, "turnId": "A", "createdAt": "2026-10-05T10:00:01.000Z",
            "payload": {"itemType": "x", "status": status, "data": {"toolCallId": call, "toolName": name, "input": input, "more": true, "edits": edits}}})
    }
    fn with(o: &mut Output, runs: bool, all: Vec<Value>) {
        assert!(o.read(&json!({"thread": {"id": "t", "messages": [], "activities": all, "session": {"status": if runs { "running" } else { "ready" }, "activeTurnId": "A"}, "latestTurn": {"turnId": "A"}}}).to_string()));
    }
    fn shows(o: &Output, id: &str) -> Vec<String> {
        o.items(|_| String::new()).iter().filter(|i| i.id.starts_with(&format!("~tool:{id}:"))).map(|i| match &i.kind { Kind::Detail { text, .. } => text.clone(), _ => line(i) }).collect()
    }

    #[test]
    fn what_is_in_a_step_is_asked_for_as_it_is_opened() {
        let mut o = Output::default();
        let all = || vec![short("a", "Bash", json!({"description": "Run the tests"}), Value::Null, "completed"), short("b", "Edit", json!({"file_path": "/x/a.rs"}), json!([{"path": "/x/a.rs", "added": 3, "removed": 1}]), "completed")];
        with(&mut o, false, all());
        assert_eq!(o.wants(), None);
        o.toggle("run:~tool:a");
        assert_eq!(o.wants(), None, "its row is there with nothing asked for");
        let items = o.items(|_| String::new());
        assert_eq!(line(&items[1]), "Bash  Run the tests");
        assert!(matches!(&items[2].kind, Kind::Line { added: 3, removed: 1, toggle: Some(_), state: State::Done, .. }));

        o.toggle("~tool:a");
        assert_eq!((o.wants().as_deref(), o.wants()), (Some("a"), None), "once");
        assert!(shows(&o, "a").is_empty());
        assert!(o.late("a") && !o.late("a") && !o.late("b"));
        assert_eq!(shows(&o, "a"), ["Loading…"]);
        // The thread read again asks for nothing twice.
        with(&mut o, false, all());
        assert_eq!(o.wants(), None);
        assert!(o.told("a", &json!({"status": "completed", "data": {"toolCallId": "a", "toolName": "Bash", "input": {"command": "npm test"}, "result": {"content": "x".repeat(9_000)}}}).to_string()));
        let said = shows(&o, "a");
        assert_eq!((said[0].as_str(), said[1].chars().count()), ("$ npm test", LIMIT + 2));
        assert!(!o.late("a"));

        // Closed, it is let go; opened again, asked for again.
        o.toggle("~tool:a");
        assert!(o.inside.is_empty() && shows(&o, "a").is_empty());
        o.toggle("~tool:a");
        assert_eq!(o.wants().as_deref(), Some("a"));
        // What comes for one that was closed meanwhile is not kept.
        o.toggle("~tool:a");
        assert!(!o.told("a", r#"{"data":{}}"#) && o.inside.is_empty());
    }

    #[test]
    fn a_step_that_could_not_be_had_is_asked_for_again_by_its_row() {
        let mut o = Output::default();
        with(&mut o, false, vec![short("a", "Bash", json!({"description": "Run"}), Value::Null, "completed")]);
        for key in ["run:~tool:a", "~tool:a"] { o.toggle(key) }
        assert_eq!(o.wants().as_deref(), Some("a"));
        assert!(o.told("a", ""));
        assert_eq!(shows(&o, "a"), ["Couldn’t load this. Try again"]);
        assert_eq!(o.wants(), None, "not by itself");
        let key = o.items(|_| String::new()).into_iter().find_map(|i| match i.kind { Kind::Line { toggle: Some(k), .. } if k.starts_with(AGAIN) => Some(k), _ => None }).unwrap();
        o.toggle(&key);
        assert_eq!(o.wants().as_deref(), Some("a"));
        assert!(o.told("a", r#"{"status":"completed","data":{"toolName":"Bash"}}"#));
        assert_eq!(shows(&o, "a"), ["Nothing more to show"]);
    }

    #[test]
    fn a_step_opened_at_work_is_asked_for_once_more_as_it_ends() {
        let row = |status: &str| vec![short("a", "Bash", json!({"description": "Run"}), Value::Null, status)];
        let given = |status: &str, more: Value| { let mut p = json!({"status": status, "data": {"toolName": "Bash", "input": {"command": "ls"}}}); p["data"]["result"] = more; p.to_string() };
        let mut o = Output::default();
        with(&mut o, true, row("inProgress"));
        o.toggle("~tool:a");
        assert_eq!(o.wants().as_deref(), Some("a"));
        assert!(o.told("a", &given("inProgress", Value::Null)));
        with(&mut o, true, row("inProgress"));
        assert_eq!((o.wants(), shows(&o, "a")), (None, vec!["$ ls".to_string()]));
        with(&mut o, false, row("completed"));
        o.toggle("run:~tool:a");
        assert_eq!((o.wants().as_deref(), o.wants()), (Some("a"), None));
        assert_eq!(shows(&o, "a"), ["$ ls"], "it stays while the rest is on its way");
        assert!(o.told("a", ""));
        assert_eq!((shows(&o, "a"), o.wants()), (vec!["$ ls".to_string(), "Couldn’t load this. Try again".into()], None), "or does not come");
        o.toggle("again:a");
        assert_eq!((shows(&o, "a"), o.wants().as_deref()), (vec!["$ ls".to_string()], Some("a")));
        assert!(o.told("a", &given("completed", json!({"content": "a file"}))));
        assert_eq!((shows(&o, "a"), o.wants()), (vec!["$ ls".to_string(), "a file".into()], None));

        // It ended while it was read: what was read is from before, and is asked for once more, not for ever.
        for _ in 0..2 { o.toggle("~tool:a") }
        assert_eq!(o.wants().as_deref(), Some("a"));
        assert!(o.told("a", &given("inProgress", Value::Null)));
        assert_eq!(o.wants().as_deref(), Some("a"));
        assert!(o.told("a", &given("inProgress", Value::Null)));
        assert_eq!(o.wants(), None);
    }

    #[test]
    fn a_turn_at_work_shows_its_steps_and_ends_in_a_moving_line() {
        let mut o = Output::default();
        o.read(&thread(true, &["Run it"]));
        let items = o.items(|_| String::new());
        assert_eq!(ids(&o), ["u0", "run:~tool:c", "~tool:c", "~tool:e", "a", "working"]);
        assert!(items[4].live() && items[5].moves());
        assert!(matches!(items[3].kind, Kind::Line { state: State::Runs, .. }));
    }

    #[test]
    fn a_message_sent_shows_until_the_thread_has_it() {
        let sent = |id: &str| Sent { id: id.into(), text: "Again".into(), had: None, files: vec![] };
        let mut o = Output::default();
        o.read(&thread(false, &["Again"]));
        // The same words said before are not it.
        o.sending(vec![sent("1"), sent("2")]);
        assert_eq!(ids(&o)[3..], ["a:foot", "sending:1", "sending:2"]);
        o.read(&thread(false, &["Again", "Again"]));
        assert_eq!(ids(&o).last().unwrap(), "sending:2");
        o.sending(vec![sent("1"), sent("2")]);
        assert_eq!(ids(&o).last().unwrap(), "sending:2");
        o.read(&thread(false, &["Again", "Again", "Again"]));
        assert!(!ids(&o).iter().any(|i| i.starts_with(SENDING)));
        // The first of a chat, there by the time the chat is first read.
        let mut o = Output::default();
        o.read(&thread(false, &["Again"]));
        o.sending(vec![Sent { had: Some(0), ..sent("1") }]);
        assert!(!ids(&o).iter().any(|i| i.starts_with(SENDING)));
        // Sent into one with nothing in it, which has no name yet.
        let mut o = Output::default();
        assert!(o.read(r#"{"id":""}"#));
        o.sending(vec![Sent { had: Some(0), ..sent("1") }]);
        assert_eq!(ids(&o), ["sending:1"]);
        o.read(&thread(false, &["Hello"]));
        assert_eq!(ids(&o).last().unwrap(), "sending:1");
        o.read(&thread(false, &["Hello", "Again"]));
        assert!(!ids(&o).iter().any(|i| i.starts_with(SENDING)));
    }

    #[test]
    fn older_messages_with_the_same_words_are_not_the_one_sent() {
        let page = |said: &[(&str, &str)]| {
            let messages: Vec<Value> = said.iter().map(|(id, text)| json!({"id": id, "role": "user", "text": text, "createdAt": format!("2026-10-05T10:00:0{id}.000Z")})).collect();
            json!({"thread": {"id": "t", "messages": messages, "activities": [], "session": {"status": "ready"}}}).to_string()
        };
        let waits = |o: &Output| ids(o).iter().any(|i| i.starts_with(SENDING));
        let mut o = Output::default();
        o.read(&page(&[("5", "Again")]));
        o.sending(vec![Sent { id: "s".into(), text: "Again".into(), had: None, files: vec![] }]);
        o.read(&page(&[("3", "Again"), ("4", "Again"), ("5", "Again")]));
        assert!(waits(&o));
        // More of them, in the read that has the message too.
        o.read(&page(&[("1", "Again"), ("3", "Again"), ("4", "Again"), ("5", "Again")]));
        assert!(waits(&o));
        o.read(&page(&[("0", "Again"), ("1", "Again"), ("3", "Again"), ("4", "Again"), ("5", "Again"), ("6", "Again")]));
        assert!(!waits(&o));
    }

    #[test]
    fn a_message_with_files_is_there_as_its_agent_writes_it() {
        let sent = |text: &str| vec![Sent { id: "1".into(), text: text.into(), had: None, files: vec!["Photo.jpg".into(), "Report.pdf".into()] }];
        let gone = |text: &str, said: &str| {
            let mut o = Output::default();
            o.read(&thread(false, &["Look at these"]));
            o.sending(sent(text));
            assert_eq!(ids(&o).last().unwrap(), "sending:1");
            o.read(&thread(false, &["Look at these", said]));
            !ids(&o).iter().any(|i| i.starts_with(SENDING))
        };
        assert!(gone("Look at these", "[Image #1] /tmp/1/Report.pdf Look at these"));
        assert!(gone("", "[Image #1] /tmp/1/Report.pdf"));
        assert!(!gone("Look at these", "[Image #1] Something else"));
        assert!(!gone("", "Something else"));
    }

    #[test]
    fn reads_the_times_of_a_thread() {
        assert_eq!(time(&json!("1970-01-02T00:00:01.250Z")), Some(86_401_250.));
        assert_eq!(time(&json!("2026-10-05T12:00:00+02:00")), time(&json!("2026-10-05T10:00:00Z")));
        assert_eq!(time(&json!("later")), None);
    }
}
