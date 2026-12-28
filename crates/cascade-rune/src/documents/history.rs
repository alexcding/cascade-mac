//! The branch's own commits, then the history it grew from, with one commit's
//! diff below. Paging never joins two different versions of the list.
use super::*;
use cascade_chat_view::diff;
use rune::machine::{Attempt, Effects};
use serde::Deserialize;

pub const PAGE: usize = 200;
const CHANGED: &str =
    "History changed while loading older commits. Refresh history to continue.";

#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    Select(String),
    Searched,
    Refresh,
    Older,
    Retry,
    Message,
    Split(f32),
}
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Commit {
    pub sha: String,
    pub short: String,
    pub author: String,
    pub email: String,
    pub date: String,
    pub subject: String,
}
impl Commit {
    pub fn initials(&self) -> String {
        self.author
            .split_whitespace()
            .take(2)
            .filter_map(|w| w.chars().next())
            .flat_map(char::to_uppercase)
            .collect()
    }
    pub fn about(&self) -> String {
        format!(
            "{} · {} · {}",
            self.author,
            date(&self.date, "%b %-d, %Y"),
            self.short
        )
    }
    fn matches(&self, query: &str) -> bool {
        [&self.sha, &self.subject, &self.author, &self.email]
            .iter()
            .any(|s| s.to_lowercase().contains(query))
    }
}
fn date(raw: &str, format: &str) -> String {
    chrono::DateTime::parse_from_rfc3339(raw)
        .map(|d| d.with_timezone(&chrono::Local).format(format).to_string())
        .unwrap_or_else(|_| raw.to_owned())
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Page {
    commits: Vec<Commit>,
    #[serde(default)]
    branch: Option<String>,
    #[serde(default)]
    base: Option<String>,
    #[serde(default)]
    history_revision: Option<String>,
    #[serde(default)]
    older: Option<bool>,
}
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Detail {
    pub sha: String,
    pub author: String,
    pub author_email: String,
    pub author_date: String,
    pub message: String,
}
impl Detail {
    pub fn subject(&self) -> &str {
        self.message.lines().next().unwrap_or_default()
    }
    pub fn long(&self) -> bool {
        self.message.trim_end() != self.subject().trim_end()
    }
    pub fn about(&self) -> String {
        let when = date(&self.author_date, "%b %-d, %Y at %-I:%M %p");
        [&self.author, &self.author_email, &when]
            .into_iter()
            .filter(|s| !s.is_empty())
            .cloned()
            .collect::<Vec<_>>()
            .join(" · ")
    }
}
#[derive(Default)]
pub struct History {
    pub commits: Vec<Commit>,
    pub search: TextEdit,
    pub selected: String,
    /// The commit whose patch the shared diff is drawing.
    pub detail: Option<Detail>,
    pub error: String,
    pub detail_error: String,
    pub message: bool,
    pub more: bool,
    pub split: Option<f32>,
    branch: String,
    base: String,
    next: usize,
    /// Where the next page of the history before the branch starts.
    older: Option<usize>,
    branch_revision: Option<String>,
    older_revision: Option<String>,
    fresh: bool,
}
impl History {
    pub fn rows(&self) -> Vec<usize> {
        let query = self.search.text.trim().to_lowercase();
        (0..self.commits.len())
            .filter(|&i| query.is_empty() || self.commits[i].matches(&query))
            .collect()
    }
    fn listed(&self, sha: &str) -> bool {
        self.rows().iter().any(|&i| self.commits[i].sha == sha)
    }
    pub fn heading(&self) -> String {
        if !self.base.is_empty() && self.older_revision.is_none() {
            trf("Commits ahead of %@", &[&self.base])
        } else if self.branch.is_empty() {
            "Commit history".into()
        } else {
            trf("History of %@", &[&self.branch])
        }
    }
    pub fn empty(&self) -> String {
        if !self.search.text.trim().is_empty() {
            "No loaded commits match this search.".into()
        } else if self.base.is_empty() {
            "No commits on this branch yet.".into()
        } else {
            trf("No commits ahead of %@.", &[&self.base])
        }
    }
    /// The arguments of the next page. `None` for older starts at the top.
    pub fn query(&self, older: bool) -> (bool, usize) {
        match (older, self.older) {
            (false, _) => (true, 0),
            (true, None) => (true, self.next),
            (true, Some(at)) => (false, at),
        }
    }
    /// Takes one page. True asks for the page after it, since this one held
    /// nothing that was not listed already.
    fn receive(&mut self, more: bool, v: Value) -> Result<bool, String> {
        let page: Page = serde_json::from_value(v).map_err(|e| e.to_string())?;
        let valid = |s: &str| {
            matches!(s.len(), 40 | 64)
                && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
        };
        if !page.commits.iter().all(|c| valid(&c.sha)) {
            return Err("The backend returned invalid commit history.".into());
        }
        let older = more.then_some(self.older).flatten();
        let begins = !more || older == Some(0);
        let held = if older.is_some() {
            &self.older_revision
        } else {
            &self.branch_revision
        };
        if !begins && (held.is_none() || *held != page.history_revision) {
            self.more = false;
            return Err(CHANGED.into());
        }
        let count = page.commits.len();
        let full = count == PAGE;
        let mut seen: std::collections::HashSet<String> = if more {
            self.commits.iter().map(|c| c.sha.clone()).collect()
        } else {
            Default::default()
        };
        let mut added: Vec<_> = page
            .commits
            .into_iter()
            .filter(|c| seen.insert(c.sha.clone()))
            .collect();
        let fresh = !more && std::mem::take(&mut self.fresh);
        self.error.clear();
        if !more
            && !fresh
            && page.history_revision.is_some()
            && page.history_revision == self.branch_revision
            && (self.next > count || self.older_revision.is_some())
        {
            // Coming back keeps the older pages while the branch is unchanged.
            return Ok(false);
        }
        self.branch = page.branch.filter(|b| b != "HEAD").unwrap_or_default();
        if let Some(at) = older {
            let none = added.is_empty();
            self.commits.append(&mut added);
            self.older = Some(at + count);
            self.older_revision = page.history_revision;
            self.more = full;
            return Ok(none && full);
        }
        self.base = page.base.unwrap_or_default();
        self.branch_revision = page.history_revision;
        let none = added.is_empty();
        if more {
            self.commits.append(&mut added);
            self.next += count;
        } else {
            self.commits = added;
            self.next = count;
            self.older_revision = None;
        }
        if !self.base.is_empty() && !full {
            self.more = page.older != Some(false);
            self.older = self.more.then_some(0);
        } else {
            self.older = None;
            self.more = full && !none;
        }
        Ok(false)
    }
}

impl Model {
    /// The branch the session's pull request goes into, else the repository's own.
    pub fn history_base(&self) -> &str {
        let Some(url) = self.task().map(|t| t.url.as_str()).filter(|u| !u.is_empty()) else {
            return "";
        };
        self.library
            .projects
            .iter()
            .flat_map(|p| &p.prs)
            .find(|pr| pr["url"] == url)
            .map_or("", |pr| field(pr, "baseRefName"))
    }
    pub fn change_history(&mut self, cmd: Command) -> Effects<Effect> {
        let mut effects = Effects::none();
        if self.active_panel() != Panel::History || self.inspector_hidden() {
            return effects;
        }
        let pending = |m: &Self, r| m.requests.pending.contains_key(&r);
        match cmd {
            Command::Split(h) => self.work.history.split = Some(h),
            Command::Message => self.work.history.message = !self.work.history.message,
            Command::Select(sha) => {
                if self.work.history.commits.iter().any(|c| c.sha == sha) {
                    self.work.history.selected = sha;
                    self.work.history.detail_error.clear();
                    effects.push(Effect::Read(Read::Commit, false));
                }
            }
            Command::Retry => {
                let sha = self.work.history.selected.clone();
                return self.change_history(Command::Select(sha));
            }
            Command::Searched => return self.settle_history(),
            Command::Refresh => {
                self.work.history.fresh = true;
                self.work.history.error.clear();
                self.requests.pending.remove(&Read::OlderHistory);
                effects.push(Effect::Read(Read::History, false));
            }
            Command::Older => {
                if self.work.history.more
                    && !pending(self, Read::History)
                    && !pending(self, Read::OlderHistory)
                {
                    self.work.history.error.clear();
                    effects.push(Effect::Read(Read::OlderHistory, false));
                }
            }
        }
        effects
    }
    /// Keeps the chosen commit while it is listed, else takes the first that is.
    fn settle_history(&mut self) -> Effects<Effect> {
        let h = &mut self.work.history;
        if h.listed(&h.selected) {
            if h.detail.as_ref().is_some_and(|d| d.sha == h.selected)
                || self.requests.pending.contains_key(&Read::Commit)
                || !h.detail_error.is_empty()
            {
                return Effects::none();
            }
            let sha = h.selected.clone();
            return self.change_history(Command::Select(sha));
        }
        match h.rows().first().map(|&i| h.commits[i].sha.clone()) {
            Some(sha) => self.change_history(Command::Select(sha)),
            None => {
                self.requests.pending.remove(&Read::Commit);
                h.selected.clear();
                h.detail = None;
                h.detail_error.clear();
                Effects::none()
            }
        }
    }
}

/// Splits a commit's answer off the window's thread.
pub fn parse(mut v: Value) -> Result<(Detail, diff::Read), String> {
    let detail: Detail =
        serde_json::from_value(v["meta"].take()).map_err(|_| "Could not read this commit.")?;
    if !v["diff"].is_string() {
        return Err("Could not read this commit.".into());
    }
    Ok((detail, changes::read_patch(v, false)?))
}

impl State {
    pub fn history_received(&mut self, kind: Read, result: Result<Value, String>, tx: &mut Tx) {
        let older = kind == Read::OlderHistory;
        match result.and_then(|v| self.model.work.history.receive(older, v)) {
            Ok(true) => self.read(Read::OlderHistory, false),
            Ok(false) => self.settle_history(tx),
            Err(error) => {
                self.model.work.history.fresh = false;
                self.model.work.history.error = error
            }
        }
        tx.instant();
    }
    fn settle_history(&mut self, tx: &mut Tx) {
        self.act(Action::History(Command::Searched), tx)
    }
    pub fn receive_commit(
        &mut self,
        attempt: Attempt,
        result: Result<(Detail, diff::Read), String>,
        tx: &mut Tx,
    ) -> bool {
        if !self.model.requests.complete(&Read::Commit, attempt) {
            return false;
        }
        let h = &mut self.model.work.history;
        match result {
            Ok((detail, _)) if detail.sha != h.selected => {
                h.detail_error = "The backend returned a different commit.".into()
            }
            Ok((detail, read)) => {
                h.detail_error.clear();
                if h.detail.as_ref().is_none_or(|d| d.sha != detail.sha) {
                    h.message = false
                }
                h.detail = Some(detail);
                self.diff.show_embedded(read);
                self.diff.changed(tx)
            }
            Err(error) => h.detail_error = error,
        }
        tx.instant();
        true
    }
}

/// The preview's branch: two commits, the first one chosen.
pub fn sample() -> History {
    let mut h = History::default();
    let commit = |n: usize, subject: &str, author: &str| {
        json!({"sha":format!("{n:040x}"),"short":format!("{n:07x}"),"author":author,
            "email":"sam@example.org","date":"2026-06-01T10:00:00Z","subject":subject})
    };
    let _ = h.receive(
        false,
        json!({"branch":"quiet-hours","base":"main","older":true,"historyRevision":"demo","commits":[
            commit(0xabc, "Handle overnight alerts", "Sam Lee"),
            commit(0xdef, "Add quiet hours to settings", "Robin Park")]}),
    );
    h.selected = h.commits[0].sha.clone();
    h.detail = Some(Detail {
        sha: h.selected.clone(),
        author: "Sam Lee".into(),
        author_email: "sam@example.org".into(),
        author_date: "2026-06-01T10:00:00Z".into(),
        message: "Handle overnight alerts\n\nQuiet hours can cross midnight.".into(),
    });
    h
}

#[cfg(test)]
mod tests {
    use super::*;
    fn commit(n: usize) -> Value {
        json!({"sha":format!("{n:040x}"),"short":format!("{n:07x}"),"author":"Sam Lee",
            "email":"sam@example.org","date":"2026-06-01T10:00:00Z","subject":format!("Change {n}")})
    }
    fn page(range: std::ops::Range<usize>, rev: &str, base: Option<&str>) -> Value {
        json!({"commits":range.map(commit).collect::<Vec<_>>(),"branch":"topic",
            "base":base,"historyRevision":rev,"older":base.map(|_| true)})
    }
    #[test]
    fn older_pages_follow_the_branch_and_skip_what_is_listed() {
        let mut h = History::default();
        assert_eq!(h.query(false), (true, 0));
        assert_eq!(h.receive(false, page(0..3, "b", Some("main"))), Ok(false));
        assert_eq!(h.heading(), "Commits ahead of main");
        assert_eq!(h.query(true), (false, 0));
        assert_eq!(h.receive(true, page(0..PAGE, "o", None)), Ok(false));
        assert_eq!(h.commits.len(), PAGE);
        assert_eq!(h.heading(), "History of topic");
        assert_eq!(h.query(true), (false, PAGE));
        // Coming back keeps them, and a refresh starts over.
        assert_eq!(h.receive(false, page(0..3, "b", Some("main"))), Ok(false));
        assert_eq!(h.commits.len(), PAGE);
        h.fresh = true;
        assert_eq!(h.receive(false, page(0..3, "b", Some("main"))), Ok(false));
        assert_eq!(h.commits.len(), 3);
        assert!(h.more);
    }
    #[test]
    fn a_page_of_repeats_asks_for_the_next_and_another_list_is_refused() {
        let mut h = History::default();
        h.receive(false, page(0..PAGE, "b", Some("main"))).unwrap();
        assert_eq!(h.query(true), (true, PAGE));
        h.receive(true, page(PAGE..PAGE + 5, "b", Some("main"))).unwrap();
        assert_eq!(h.query(true), (false, 0));
        assert_eq!(h.receive(true, page(0..PAGE, "o", None)), Ok(true));
        assert_eq!(h.query(true), (false, PAGE));
        assert!(h.receive(true, page(PAGE..PAGE * 2, "moved", None)).is_err());
        assert_eq!(h.commits.len(), PAGE + 5);
        assert!(!h.more);
        let mut bad = commit(1);
        bad["sha"] = json!("--output=x");
        assert!(h.receive(false, json!({"commits":[bad]})).is_err());
    }
    fn detail(n: usize, message: &str) -> Value {
        json!({"meta":{"sha":format!("{n:040x}"),"author":"Sam Lee","authorEmail":"sam@example.org",
            "authorDate":"2026-06-01T10:00:00Z","message":message},
            "diff":"diff --git a/a.rs b/a.rs\n--- a/a.rs\n+++ b/a.rs\n@@ -1 +1 @@\n-old\n+new\n"})
    }
    #[test]
    fn search_moves_the_choice_and_a_late_commit_is_dropped() {
        let mut rt = app().headless_runtime((1160., 640.), rune::Env::new(false, 1.));
        rt.update(|s, tx| {
            preview::workspace(s);
            s.act(Action::Open(Panel::History), tx);
            s.model.work.history = History::default();
            s.history_received(Read::History, Ok(page(0..4, "b", Some("main"))), tx);
        });
        rt.frame(0.1);
        assert_eq!(rt.state.model.work.history.selected, format!("{:040x}", 0));
        rt.click(&format!("commit-{:040x}", 2));
        rt.update(|s, tx| {
            let old = s.model.requests.begin(Read::Commit);
            let now = s.model.requests.begin(Read::Commit);
            assert!(!s.receive_commit(old, parse(detail(0, "Late")), tx));
            assert!(s.receive_commit(now, parse(detail(2, "Change 2\n\nWhy it changed")), tx));
        });
        rt.frame(0.2);
        assert!(rt.find("commit-message-body").is_none());
        rt.click("toggle-commit-message");
        rt.frame(0.3);
        assert!(rt.find("commit-message-body").is_some());
        rt.click("history-search");
        rt.paste("change 3");
        rt.frame(0.4);
        let h = &rt.state.model.work.history;
        assert_eq!(h.rows(), [3]);
        assert_eq!(h.selected, format!("{:040x}", 3));
        rt.paste("nothing like it");
        rt.frame(0.5);
        assert!(rt.state.model.work.history.selected.is_empty());
        assert!(rt.find("history-empty").is_some());
        assert!(rt.find("load-older").is_some());
    }
}
