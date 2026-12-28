//! Ticket snapshots are independent of the GitHub PR feed. An echo only reads stored results.
use super::*;
pub mod board;
pub mod table;
use session::context::Links;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Feed {
    Site,
    Jira,
    Assigned,
    Others,
    Board,
}
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Reason {
    Echo,
    Look,
    Refresh,
}
#[derive(Default)]
pub struct Tickets {
    pub board: board::Board,
    pub others: bool,
    pub filter: String,
    pub query: TextEdit,
    pub searching: bool,
    pub site: Option<String>,
    pub results: HashMap<Feed, Value>,
}
impl Tickets {
    pub fn reduce(&mut self, feed: Feed, value: Value) {
        if feed == Feed::Site {
            self.site = Some(field(&value, "baseUrl").into());
        } else {
            if feed == Feed::Board {
                self.board.receive(&value);
            }
            self.results.insert(feed, value);
        }
    }
    pub fn reads(&self, page: &Page, reason: Reason) -> Vec<Feed> {
        let mut reads = vec![];
        if self.site.is_none() && reason != Reason::Echo {
            reads.push(Feed::Site)
        }
        match page {
            Page::Tickets | Page::Dashboard => {
                reads.push(Feed::Assigned);
                if *page == Page::Tickets {
                    reads.push(Feed::Others)
                }
                if self.site.as_ref().is_some_and(|s| !s.is_empty()) {
                    reads.push(Feed::Jira)
                }
            }
            Page::Board(_) => reads.push(Feed::Board),
            _ => return vec![],
        }
        reads
    }
}
impl State {
    pub fn read_tickets(&mut self, reason: Reason) {
        if reason != Reason::Echo && !self.watching() {
            return;
        }
        for feed in self.model.tickets.reads(&self.model.page, reason) {
            self.ticket(feed, reason)
        }
    }
    pub fn ticket(&mut self, feed: Feed, reason: Reason) {
        if self.api.is_none() {
            return;
        }
        let mut body =
            json!({"kept":true,"look":reason==Reason::Look,"fresh":reason==Reason::Refresh});
        let path = match feed {
            Feed::Site => {
                body = Value::Null;
                "/api/jira/site".into()
            }
            Feed::Jira => {
                body["jql"] = json!(
                    "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC"
                );
                "/api/jira/search".into()
            }
            Feed::Assigned | Feed::Others => {
                body["allProjects"] = json!(true);
                body["limit"] = json!(if feed == Feed::Assigned { 200 } else { 100 });
                body["query"] = json!(if feed == Feed::Assigned {
                    "is:open assignee:@me sort:updated-desc"
                } else {
                    "is:open -assignee:@me sort:updated-desc"
                });
                "/api/issues/search".into()
            }
            Feed::Board => {
                let Page::Board(id) = &self.model.page else {
                    return;
                };
                let query = match reason {
                    Reason::Refresh => "?refresh=1",
                    Reason::Look => "",
                    Reason::Echo => "?echo=1",
                };
                body = Value::Null;
                format!("/api/projects/{id}/board{query}")
            }
        };
        self.start_read(Read::Ticket(feed), path, body)
    }
}

/// A row's identity includes its owner. GitHub issue numbers are repository-local.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Row {
    pub project: String,
    pub repo: String,
    pub key: String,
}
impl Row {
    pub fn jira(&self) -> bool {
        self.repo.is_empty()
    }
    pub fn matches(&self, item: &Value) -> bool {
        self.key == item["key"] && self.repo.eq_ignore_ascii_case(field(item, "repo"))
    }
    pub fn owner(m: &Model, item: &Value) -> Option<Self> {
        let key = field(item, "key");
        let repo = field(item, "repo");
        if key.is_empty() {
            return None;
        }
        let selected = if let Page::Board(id) = &m.page {
            id
        } else {
            &m.dashboard_project
        };
        let project = m
            .library
            .projects
            .iter()
            .filter(|p| p.owns_ticket(item))
            .min_by_key(|p| &p.info.id != selected)?;
        Some(Self {
            project: project.info.id.clone(),
            key: key.to_owned(),
            repo: repo.to_owned(),
        })
    }
    pub fn url(&self, m: &Model, v: &Value) -> Option<String> {
        let raw = if self.jira() {
            format!(
                "{}/browse/{}",
                m.tickets.site.as_deref()?.trim_end_matches('/'),
                self.key
            )
        } else {
            field(v, "url").to_owned()
        };
        let u = url::Url::parse(&raw).ok()?;
        (u.has_host() && matches!(u.scheme(), "https" | "http")).then_some(raw)
    }
    fn identity(&self) -> String {
        if self.jira() {
            self.key.clone()
        } else {
            format!("{}{}", self.repo, self.key)
        }
    }
    pub fn linked<'a>(&self, m: &'a Model, item: &Value) -> Option<&'a cascade_backend::Session> {
        let url = self.url(m, item).unwrap_or_default();
        m.session_for_page(&self.project, &url, "", &self.identity())
    }
    pub fn pull(&self, m: &Model) -> Option<review::Pull> {
        Links::new(m).pull(&self.project, &self.identity())
    }
    pub fn lookup<'a>(&self, m: &'a Model) -> Option<&'a Value> {
        let feeds: &[Feed] = match &m.page {
            Page::Board(id) if id == &self.project => &[Feed::Board],
            Page::Tickets => &[Feed::Jira, Feed::Assigned, Feed::Others],
            _ => return None,
        };
        feeds
            .iter()
            .filter_map(|f| m.tickets.results.get(f))
            .flat_map(|v| list(&v["items"]))
            .find(|v| self.matches(v) && Self::owner(m, v).as_ref() == Some(self))
    }
}
#[derive(Default, Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct Options {
    pub columns: Vec<String>,
    pub widths: HashMap<String, u16>,
    pub sort: String,
    pub descending: bool,
    pub assignee: HashMap<String, String>,
}
pub const STAGES: &[(&str, &str)] = &[
    ("", "All"),
    ("blocked", "Blocked"),
    ("urgent", "Urgent"),
    ("toDo", "To do"),
    ("inProgress", "In progress"),
    ("pendingRelease", "Release"),
];
#[derive(Debug, Clone, PartialEq)]
pub enum Command {
    Author(bool),
    Search(bool),
    Filter(String),
    Column(String),
    MoveColumn(String, String),
    ResizeColumn(String, u16),
    Sort(String),
    Assignee(String),
    ApplyBoardQuery,
    Open(Row),
    Move(Row, String),
    Assign(Row, String),
}
pub fn in_stage(v: &Value, stage: &str) -> bool {
    match stage {
        "" => true,
        "urgent" => v["level"] == "urgent",
        other => v["stage"] == other,
    }
}
pub fn statuses(data: &Value) -> Vec<(String, String)> {
    let mut choices = Vec::new();
    for x in list(&data["columns"])
        .iter()
        .flat_map(|v| list(&v["statuses"]))
        .chain(list(&data["items"]))
    {
        let (id, name) = if x["status"].is_string() {
            (field(x, "statusId"), field(x, "status"))
        } else {
            (field(x, "id"), field(x, "name"))
        };
        if !name.is_empty() && !choices.iter().any(|(_, n)| n == name) {
            choices.push((id.to_owned(), name.to_owned()))
        }
    }
    choices
}
pub fn people(data: &Value) -> std::collections::BTreeMap<String, String> {
    list(&data["items"])
        .iter()
        .filter_map(|x| {
            let id = field(x, "assigneeId");
            (!id.is_empty()).then(|| {
                (
                    id.to_owned(),
                    x["assignee"]
                        .as_str()
                        .filter(|x| !x.is_empty())
                        .unwrap_or(id)
                        .to_owned(),
                )
            })
        })
        .collect()
}
impl State {
    pub fn ticket_command(&mut self, c: Command, tx: &mut Tx) {
        use Command::*;
        let m = &mut self.model;
        let prefs = &mut m.prefs.tickets;
        match c {
            Search(show) => {
                m.tickets.searching = show;
                if show {
                    tx.focus("ticket-search", false)
                } else {
                    m.tickets.query = TextEdit::default()
                }
                return;
            }
            Author(others) => {
                m.tickets.others = others;
                return;
            }
            Filter(stage) => {
                if !STAGES.iter().any(|(k, _)| *k == stage) {
                    return;
                }
                m.tickets.filter = stage;
                return;
            }
            Sort(key) => {
                if prefs.sort == key {
                    prefs.descending = !prefs.descending
                } else {
                    prefs.sort = key;
                    prefs.descending = false
                }
            }
            Column(key) => prefs.toggle(&key),
            MoveColumn(from, to) => prefs.move_column(&from, &to),
            ResizeColumn(key, width) => prefs.resize(&key, width),
            ApplyBoardQuery => {
                let Page::Board(id) = &m.page else {
                    return;
                };
                if m.requests.busy || !m.tickets.results.contains_key(&Feed::Board) {
                    return;
                }
                let Some(clause) = m.tickets.board.apply() else {
                    return;
                };
                let project = id.clone();
                if self.preview && self.api.is_none() {
                    if let Some(snapshot) = m.tickets.results.get_mut(&Feed::Board) {
                        snapshot["query"] = json!(clause);
                        m.tickets.board.receive(snapshot);
                    }
                } else {
                    self.post(
                        Write::Board(project.clone(), None),
                        "/api/config",
                        json!({format!("board_query_{project}"):clause}),
                    );
                }
                return;
            }
            Assignee(id) => {
                if let Page::Board(project) = &m.page {
                    prefs.assignee.insert(project.clone(), id);
                }
            }
            Open(row) => {
                let Some(item) = row.lookup(m) else { return };
                if let Some(session) = row.linked(m, item) {
                    let id = session.id.clone();
                    return self.act(Action::Select(Page::Task(id)), tx);
                }
                let Some(url) = row.url(m, item) else {
                    m.error = "A ticket address is required to create a task.".into();
                    return;
                };
                let summary = field(item, "summary").to_owned();
                self.open_ticket_task(&row, url, &summary, tx);
                return;
            }
            Move(ref row, ref value) | Assign(ref row, ref value) => {
                if !matches!(m.page, Page::Board(_))
                    || !row.jira()
                    || row.lookup(m).is_none()
                    || !row
                        .key
                        .bytes()
                        .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
                {
                    return;
                }
                let Some(board) = m.tickets.results.get(&Feed::Board) else {
                    return;
                };
                let (op, body) = match &c {
                    Move(..) if statuses(board).iter().any(|(_, name)| name == value) => {
                        ("transition", json!({"transition":value}))
                    }
                    Assign(..) if value.is_empty() || people(board).contains_key(value) => {
                        ("assign", json!({"assignee":value}))
                    }
                    _ => {
                        m.error = "The board changed. Choose a current status or assignee.".into();
                        return;
                    }
                };
                let path = format!("/api/jira/{}/{op}", row.key);
                let project = row.project.clone();
                if self.preview || m.requests.busy {
                    return;
                }
                let moved = if matches!(c, Move(..)) {
                    if row
                        .lookup(m)
                        .is_some_and(|v| m.tickets.board.status(v).0 == value)
                    {
                        return;
                    }
                    let status_id = statuses(board)
                        .into_iter()
                        .find(|(_, name)| name == value)
                        .map(|(id, _)| id)
                        .unwrap_or_default();
                    m.tickets.board.moved(&row.key, value, status_id);
                    Some(row.key.clone())
                } else {
                    None
                };
                self.post(Write::Board(project, moved), &path, body);
                return;
            }
        }
        self.save_preferences()
    }
}
