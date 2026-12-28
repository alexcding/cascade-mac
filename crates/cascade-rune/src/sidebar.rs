//! Sidebar projection shared by the view and session shortcuts.
use super::*;
use std::cmp::Reverse;
use std::collections::{BTreeSet, HashSet};

#[derive(Default, Clone, Copy, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub enum Sort {
    #[default]
    Manual,
    Active,
    Created,
}

#[derive(Default, Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct Options {
    pub flat_projects: bool,
    pub flat_chats: bool,
    pub sort: Sort,
    pub by_activity: bool,
    pub only: BTreeSet<String>,
    pub agent: Option<Agent>,
    pub days: Option<u32>,
    pub hide_empty: bool,
    pub two_lines: bool,
    pub folded: BTreeSet<String>,
    pub pinned: Vec<Pin>,
    projects: Vec<String>,
    sessions: HashMap<String, Vec<String>>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Position {
    pub project: String,
    pub session: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize)]
pub enum Kind {
    Project,
    Task,
    Chat,
}
#[derive(Clone, Debug, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize)]
pub struct Pin {
    pub peer: Option<String>,
    pub kind: Kind,
    pub id: String,
}
impl Pin {
    pub fn project(peer: Option<&str>, id: &str) -> Self {
        Self {
            peer: peer.map(str::to_owned),
            kind: Kind::Project,
            id: id.into(),
        }
    }
    pub fn row(page: &Page) -> Option<Self> {
        let (kind, id) = match page {
            Page::Task(id) | Page::RemoteTask(_, id) => (Kind::Task, id),
            Page::Chat(id) | Page::RemoteChat(_, id) => (Kind::Chat, id),
            _ => return None,
        };
        Some(Self {
            peer: page.peer().map(str::to_owned),
            kind,
            id: id.clone(),
        })
    }
}
impl Options {
    pub fn toggle_pin(&mut self, pin: Pin) {
        if self.pinned.contains(&pin) {
            self.pinned.retain(|p| p != &pin);
        } else {
            if pin.peer.is_none() {
                self.folded.remove("pinned");
            }
            self.pinned.push(pin);
        }
    }
    pub fn move_pin(&mut self, from: &Pin, to: &Pin) -> bool {
        if from == to || from.peer != to.peer {
            return false;
        }
        let at = |pin: &Pin| self.pinned.iter().position(|p| p == pin);
        let (Some(i), Some(j)) = (at(from), at(to)) else {
            return false;
        };
        let pin = self.pinned.remove(i);
        self.pinned.insert(j, pin);
        true
    }
}
fn apply_order<T>(rows: &mut [T], order: &[String], id: impl Fn(&T) -> &str) {
    if order.is_empty() {
        return;
    }
    let rank: HashMap<_, _> = order
        .iter()
        .enumerate()
        .map(|(i, k)| (k.as_str(), i))
        .collect();
    rows.sort_by_key(|r| rank.get(id(r)).copied().unwrap_or(usize::MAX));
}

impl Options {
    pub fn accepts(&self, from: &Position, to: &Position) -> bool {
        if self.flat_projects {
            return false;
        }
        match &from.session {
            Some(_) => self.sort == Sort::Manual && from.project == to.project && from != to,
            None => !self.by_activity && from.project != to.project,
        }
    }
    pub fn reorder(&mut self, lib: &Library, from: Position, to: Position) -> bool {
        if !self.accepts(&from, &to) {
            return false;
        }
        let (order, mut ids, source, target) = if let Some(id) = from.session {
            let ids: Vec<_> = lib
                .tasks
                .iter()
                .filter(|t| t.project_id == from.project)
                .map(|t| t.id.clone())
                .collect();
            (
                self.sessions.entry(from.project).or_default(),
                ids,
                id,
                to.session,
            )
        } else {
            let ids = lib.projects.iter().map(|p| p.info.id.clone()).collect();
            (&mut self.projects, ids, from.project, Some(to.project))
        };
        apply_order(&mut ids, order, |s| s);
        let Some(start) = ids.iter().position(|id| *id == source) else {
            return false;
        };
        let end = match target {
            Some(target) => {
                let Some(end) = ids.iter().position(|id| *id == target) else {
                    return false;
                };
                end
            }
            None => 0,
        };
        if start == end {
            return false;
        }
        let item = ids.remove(start);
        ids.insert(end, item);
        *order = ids;
        true
    }

    pub fn filtering(&self) -> bool {
        !self.only.is_empty() || self.agent.is_some() || self.days.is_some()
    }
    fn allows(&self, id: &str) -> bool {
        self.only.is_empty() || self.only.contains(id)
    }
    pub fn choose(&mut self, key: &str) {
        match key {
            "group-projects" => self.flat_projects = !self.flat_projects,
            "group-chats" => self.flat_chats = !self.flat_chats,
            "sort-manual" => self.sort = Sort::Manual,
            "sort-active" => self.sort = Sort::Active,
            "sort-created" => self.sort = Sort::Created,
            "projects-manual" => self.by_activity = false,
            "projects-last" => self.by_activity = true,
            "all-projects" => self.only.clear(),
            "all-agents" => self.agent = None,
            "codex" => self.agent = Some(Agent::Codex),
            "claude" => self.agent = Some(Agent::Claude),
            "clear" => {
                self.only.clear();
                self.agent = None;
                self.days = None;
            }
            "empty" => self.hide_empty = !self.hide_empty,
            "single" => self.two_lines = false,
            "double" => self.two_lines = true,
            _ => {
                if let Some(id) = key.strip_prefix("project:") {
                    if !self.only.remove(id) {
                        self.only.insert(id.into());
                    }
                } else if let Some(days) = key.strip_prefix("days:") {
                    self.days = days.parse().ok().filter(|d| *d > 0)
                }
            }
        }
    }
    fn sort(&self, rows: &mut [Entry]) {
        match self.sort {
            Sort::Manual => {}
            Sort::Active => rows.sort_by_key(|r| (r.began.is_none(), r.began, Reverse(r.active))),
            Sort::Created => rows.sort_by_key(|r| Reverse(r.created)),
        }
    }
}

#[derive(Default, Clone, Copy, PartialEq, Debug)]
pub enum Status {
    #[default]
    Idle,
    Working,
    Waiting,
    Done,
}

#[derive(Default)]
pub struct Activity {
    pub status: Status,
    began: Option<i64>,
    pub last: i64,
    // The sorting clock survives attention changes. The preview clock
    // belongs to one turn, including its permission pauses.
    turn_start: Option<i64>,
    asking: String,
    said_at: i64,
    pub said: String,
}
impl Activity {
    pub fn begin_turn(&mut self, now: i64) {
        self.set(Status::Working, now);
        self.turn_start = Some(now);
        self.last = now;
    }
    pub fn ask(&mut self, text: &str) {
        self.asking = text
            .trim()
            .lines()
            .next()
            .unwrap_or_default()
            .chars()
            .take(200)
            .collect();
    }
    pub fn preview(&self, session: bool) -> &str {
        match self.status {
            Status::Waiting => &self.asking,
            Status::Working
                if session
                    && !self
                        .turn_start
                        .is_some_and(|start| self.said_at > 0 && self.said_at >= start - 2) =>
            {
                ""
            }
            _ => &self.said,
        }
    }
    pub fn message(&mut self, text: &str, at: i64) {
        if at >= self.said_at {
            self.said = text
                .trim()
                .lines()
                .next()
                .unwrap_or_default()
                .chars()
                .take(200)
                .collect();
            self.said_at = at;
            self.last = self.last.max(at);
        }
    }
    pub fn read_message(&mut self, thread: &Value) {
        if let Some(msg) = list(&thread["messages"]).iter().rev().find(|msg| {
            matches!(field(msg, "role"), "assistant" | "user")
                && !field(msg, "text").trim().is_empty()
        }) {
            self.message(field(msg, "text"), timestamp(field(msg, "createdAt")));
        }
    }

    // Waiting, working and unread completion occupy one place. Keep it for five
    // minutes after going idle, even when a turn restarts within that interval.
    pub fn set(&mut self, status: Status, now: i64) {
        if self.status == status {
            return;
        }
        if status != Status::Idle && self.place(now).is_none() {
            self.began = Some(now)
        }
        if !matches!(status, Status::Waiting | Status::Working) {
            self.turn_start = None;
        } else if self.turn_start.is_none() {
            self.turn_start = Some(now);
        }
        self.asking.clear();
        self.status = status;
        self.last = now;
    }
    fn place(&self, now: i64) -> Option<i64> {
        self.began
            .filter(|_| self.status != Status::Idle || now - self.last < 300)
    }
}
pub fn now() -> i64 {
    chrono::Utc::now().timestamp()
}
pub fn timestamp(s: &str) -> i64 {
    chrono::DateTime::parse_from_rfc3339(s)
        .map(|d| d.timestamp())
        .unwrap_or_default()
}
pub fn chat_status(c: &Value) -> Status {
    if c["hasPendingApprovals"] == true || c["hasPendingUserInput"] == true {
        Status::Waiting
    } else if c["latestTurn"]["state"] == "running"
        || matches!(field(&c["session"], "status"), "running" | "starting")
    {
        Status::Working
    } else {
        Status::Idle
    }
}
impl Library {
    pub fn visible_chats(&self) -> impl Iterator<Item = &Value> {
        let worktrees: HashSet<_> = self
            .tasks
            .iter()
            .map(|t| t.worktree.as_str())
            .filter(|p| !p.is_empty())
            .map(std::path::Path::new)
            .collect();
        self.chats.iter().filter(move |c| {
            field(c, "parentThreadId").is_empty()
                && !worktrees.contains(std::path::Path::new(field(c, "worktreePath")))
        })
    }
    pub fn search_request(&self, q: &str) -> Value {
        let sessions: Vec<_> = self
            .tasks
            .iter()
            .filter(|t| !t.cli.is_empty() && !t.worktree.is_empty())
            .map(session_reference)
            .collect();
        let chats: Vec<_> = self.visible_chats().map(|c| field(c, "id")).collect();
        json!({"q":q,"sessions":sessions,"chats":chats})
    }

    pub fn working_previews(&self) -> impl Iterator<Item = Page> + '_ {
        let working = |key: &Page| {
            self.activity
                .get(key)
                .is_some_and(|a| a.status == Status::Working)
        };
        self.tasks
            .iter()
            .filter(|t| !t.cli.is_empty() && !t.worktree.is_empty())
            .map(|t| Page::Task(t.id.clone()))
            .filter(working)
            .chain(
                self.visible_chats()
                    .map(|c| Page::Chat(field(c, "id").into()))
                    .filter(working),
            )
    }
    // Batch only changed conversations. The endpoint reads the last message
    // directly and never loads all the chat/terminal views.
    pub fn latest_request(&mut self) -> Option<Value> {
        let wanted = std::mem::take(&mut self.wanted);
        let sessions: Vec<_> = self
            .tasks
            .iter()
            .filter(|t| {
                !t.cli.is_empty()
                    && !t.worktree.is_empty()
                    && wanted.contains(&Page::Task(t.id.clone()))
            })
            .map(session_reference)
            .collect();
        let chats: Vec<_> = self
            .visible_chats()
            .map(|c| field(c, "id"))
            .filter(|id| wanted.contains(&Page::Chat(id.to_string())))
            .collect();
        (!sessions.is_empty() || !chats.is_empty())
            .then(|| json!({"sessions":sessions,"chats":chats}))
    }
    pub fn receive_latest(&mut self, v: &Value) {
        let sessions: HashSet<_> = self.tasks.iter().map(|t| t.id.as_str()).collect();
        let chats: HashSet<_> = self.chats.iter().map(|c| field(c, "id")).collect();
        for row in list(&v["latest"]) {
            let id = field(row, "id");
            let key = match field(row, "kind") {
                "session" if sessions.contains(id) => Page::Task(id.into()),
                "chat" if chats.contains(id) => Page::Chat(id.into()),
                _ => continue,
            };
            self.activity
                .entry(key)
                .or_default()
                .message(field(row, "text"), timestamp(field(row, "at")));
        }
    }

    pub fn sync_chat_activity(&mut self, now: i64) {
        for chat in &self.chats {
            let status = chat_status(chat);
            let key = Page::Chat(field(chat, "id").into());
            if status != Status::Idle || self.activity.contains_key(&key) {
                self.activity.entry(key).or_default().set(status, now);
            }
        }
    }
}

pub struct Entry<'a> {
    pub cli: &'a str,
    pub page: Page,
    pub title: String,
    pub subtitle: &'a str,
    pub forked: bool,
    pub status: Status,
    pub said: &'a str,
    pub last: i64,
    created: i64,
    active: i64,
    began: Option<i64>,
}
impl Entry<'_> {
    pub fn age(&self, now: i64) -> String {
        age(self.last, now)
    }
}
pub fn age(last: i64, now: i64) -> String {
    if last == 0 {
        return String::new();
    }
    let s = now - last;
    for (unit, suffix) in [(604800, "w"), (86400, "d"), (3600, "h"), (60, "m")] {
        if s >= unit {
            return format!("{}{suffix}", s / unit);
        }
    }
    "now".into()
}
pub enum Heading<'a> {
    Project(&'a Project),
    Chats,
    Loose,
    Orphans,
}
pub struct Group<'a> {
    pub pin: Option<Pin>,
    pub heading: Heading<'a>,
    pub rows: Vec<Entry<'a>>,
}
pub fn listing(m: &Model, now: i64) -> Vec<Group<'_>> {
    project_rows(&m.library, &m.prefs.sidebar, &m.page, now, false, None)
}
/// Session keys include collapsed children. They still obey the selected filters.
pub fn shortcut_ids(m: &Model) -> Vec<String> {
    project_rows(&m.library, &m.prefs.sidebar, &m.page, now(), true, None)
        .into_iter()
        .flat_map(|g| g.rows)
        .filter_map(|r| {
            if let Page::Task(id) = r.page {
                Some(id)
            } else {
                None
            }
        })
        .collect()
}
pub fn peer_rows<'a>(m: &Model, peer: &str, library: &'a Library, now: i64) -> Vec<Group<'a>> {
    let opts = Options {
        pinned: m
            .prefs
            .sidebar
            .pinned
            .iter()
            .filter(|pin| pin.peer.as_deref() == Some(peer))
            .cloned()
            .collect(),
        sort: m.prefs.sidebar.sort,
        by_activity: m.prefs.sidebar.by_activity,
        flat_projects: m.prefs.sidebar.flat_projects,
        flat_chats: m.prefs.sidebar.flat_chats,
        hide_empty: m.prefs.sidebar.hide_empty,
        agent: m.prefs.sidebar.agent,
        days: m.prefs.sidebar.days,
        ..Default::default()
    };
    let current = match &m.page {
        Page::RemoteTask(p, id) if p == peer => Page::Task(id.clone()),
        Page::RemoteChat(p, id) if p == peer => Page::Chat(id.clone()),
        _ => Page::Dashboard,
    };
    let mut groups = project_rows(library, &opts, &current, now, false, Some(peer));
    for group in &mut groups {
        for row in &mut group.rows {
            row.page = match std::mem::take(&mut row.page) {
                Page::Task(id) => Page::RemoteTask(peer.into(), id),
                Page::Chat(id) => Page::RemoteChat(peer.into(), id),
                _ => unreachable!(),
            }
        }
    }
    groups
}
fn project_rows<'a>(
    lib: &'a Library,
    opts: &Options,
    current: &Page,
    now: i64,
    shortcuts: bool,
    peer: Option<&str>,
) -> Vec<Group<'a>> {
    let since = opts.days.map(|days| now - i64::from(days) * 86400);
    let mut groups = Vec::new();
    // Individually pinned sessions leave their folders, even pinned folders.
    let pins: HashMap<_, _> = opts
        .pinned
        .iter()
        .filter(|p| p.peer.as_deref() == peer)
        .map(|p| ((p.kind, p.id.as_str()), p))
        .collect();
    let mut pinned = HashMap::new();
    let mut loose = Vec::new();
    let mut orphans = Vec::new();
    let mut folders: HashMap<_, _> = lib
        .projects
        .iter()
        .map(|p| (p.info.id.as_str(), (p, 0, Vec::new())))
        .collect();
    let listed = |r: &Entry, id: &str, cli: &str| {
        &r.page == current
            || (opts.allows(id)
                && opts.agent.is_none_or(|a| a.cli() == cli)
                && since.is_none_or(|cut| r.active >= cut))
    };
    let entry = |page: Page, title: String, created: i64, turn: i64, fallback: Status| {
        let activity = lib.activity.get(&page);
        let status = activity.map_or(fallback, |a| a.status);
        let last = turn.max(activity.map_or(0, |a| a.last));
        let active = if matches!(status, Status::Working | Status::Waiting) {
            now
        } else {
            last.max(created)
        };
        let began = activity
            .and_then(|a| a.place(now))
            .or_else(|| (status != Status::Idle).then_some(last));
        let session = matches!(page, Page::Task(_));
        Entry {
            cli: "",
            page,
            title,
            subtitle: "",
            forked: false,
            status,
            said: activity.map_or("", |a| a.preview(session)),
            last,
            created,
            active,
            began,
        }
    };
    for task in &lib.tasks {
        let id = task.project_id.as_str();
        let mut r = entry(
            Page::Task(task.id.clone()),
            task.label(),
            timestamp(&task.created_at),
            0,
            Status::Idle,
        );
        r.cli = &task.cli;
        r.forked = !task.forked_from.is_empty();
        if let Some(&pin) = pins.get(&(Kind::Task, task.id.as_str())) {
            if let Some((p, _, _)) = folders.get(id) {
                r.subtitle = &p.info.name
            }
            pinned.insert(
                pin,
                Group {
                    pin: Some(pin.clone()),
                    heading: Heading::Loose,
                    rows: vec![r],
                },
            );
            continue;
        }
        let pinned_project = pins.contains_key(&(Kind::Project, id));
        let show = listed(&r, id, &task.cli)
            || pinned_project
                && opts.agent.is_none_or(|a| a.cli() == task.cli)
                && since.is_none_or(|cut| r.active >= cut);
        if let Some((p, last, rows)) = folders.get_mut(id) {
            *last = (*last).max(r.active);
            if show {
                if opts.flat_projects && !pinned_project {
                    r.subtitle = &p.info.name;
                    loose.push(r)
                } else {
                    rows.push(r)
                }
            }
        } else if show {
            orphans.push(r)
        }
    }
    let tasks_open = shortcuts || !opts.folded.contains("tasks");
    for &pin in pins.values().filter(|p| p.kind == Kind::Project) {
        if let Some((p, _, mut rows)) = folders.remove(pin.id.as_str()) {
            if let Some(order) = opts.sessions.get(&pin.id) {
                apply_order(&mut rows, order, |r| {
                    if let Page::Task(id) = &r.page { id } else { "" }
                });
            }
            opts.sort(&mut rows);
            pinned.insert(
                pin,
                Group {
                    pin: Some(pin.clone()),
                    heading: Heading::Project(p),
                    rows,
                },
            );
        }
    }
    if tasks_open || !pins.is_empty() {
        if tasks_open && !opts.flat_projects {
            let mut ordered: Vec<_> = lib
                .projects
                .iter()
                .filter_map(|p| folders.remove(p.info.id.as_str()))
                .collect();
            apply_order(&mut ordered, &opts.projects, |(p, _, _)| p.info.id.as_str());
            if opts.by_activity {
                ordered.sort_by_key(|(_, last, _)| Reverse(*last))
            }
            for (p, _, mut rows) in ordered {
                if rows.is_empty()
                    && (!opts.allows(&p.info.id)
                        || opts.hide_empty
                        || opts.agent.is_some()
                        || opts.days.is_some())
                {
                    continue;
                }
                if let Some(order) = opts.sessions.get(&p.info.id) {
                    apply_order(&mut rows, order, |r| {
                        if let Page::Task(id) = &r.page { id } else { "" }
                    });
                }
                opts.sort(&mut rows);
                groups.push(Group {
                    pin: None,
                    heading: Heading::Project(p),
                    rows,
                });
            }
        }
        let mut chats = Vec::new();
        if !shortcuts {
            for c in lib.visible_chats() {
                let turn = &c["latestTurn"];
                let last = ["completedAt", "startedAt", "requestedAt"]
                    .iter()
                    .find_map(|k| turn[*k].as_str())
                    .map(timestamp)
                    .unwrap_or_default();
                let provider = field(&c["modelSelection"], "provider");
                let cli = if provider == Agent::Claude.provider() {
                    Agent::Claude.cli()
                } else {
                    provider
                };
                let mut r = entry(
                    Page::Chat(field(c, "id").into()),
                    chat_title(c),
                    timestamp(field(c, "createdAt")),
                    last,
                    chat_status(c),
                );
                r.cli = cli;
                if let Some(&pin) = pins.get(&(Kind::Chat, field(c, "id"))) {
                    pinned.insert(
                        pin,
                        Group {
                            pin: Some(pin.clone()),
                            heading: Heading::Loose,
                            rows: vec![r],
                        },
                    );
                } else if tasks_open && listed(&r, "chats", cli) {
                    if opts.flat_chats {
                        loose.push(r)
                    } else {
                        chats.push(r)
                    }
                }
            }
        }
        for (heading, mut rows) in [(Heading::Loose, loose), (Heading::Chats, chats)] {
            if tasks_open && !rows.is_empty() {
                opts.sort(&mut rows);
                groups.push(Group {
                    pin: None,
                    heading,
                    rows,
                })
            }
        }
    }
    if !orphans.is_empty() {
        opts.sort(&mut orphans);
        groups.push(Group {
            pin: None,
            heading: Heading::Orphans,
            rows: orphans,
        })
    }
    if !pinned.is_empty() {
        groups.splice(
            0..0,
            opts.pinned.iter().filter_map(|pin| pinned.remove(pin)),
        );
    }
    groups
}

fn session_reference(t: &cascade_backend::Session) -> Value {
    json!({"id":t.id,"cli":t.cli,"worktree":t.worktree,"conversation":t.session_id})
}
