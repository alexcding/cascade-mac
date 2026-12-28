//! The Pull Requests column is a projection of githubInbox.list. The backend
//! owns viewer involvement, deduplication, snapshot freshness and pin storage.
//! Open and historical lists have separate lifetimes. Closed includes merged.
use super::*;
use rune::machine::{Attempt, Effects};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashSet};

mod transport;
pub use transport::{Pin, Window, decode};

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Tab {
    #[default]
    All,
    Created,
    Assigned,
}
#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Scope {
    #[default]
    Open,
    Closed,
    Merged,
}
impl Scope {
    pub fn id(self) -> &'static str {
        match self {
            Self::Open => "Open",
            Self::Closed => "Closed",
            Self::Merged => "Merged",
        }
    }
    pub fn title(self) -> &'static str {
        match self {
            Self::Open => tr("Open"),
            Self::Closed => tr("Closed"),
            Self::Merged => tr("Merged"),
        }
    }
    fn window(self) -> Window {
        if self == Self::Open {
            Window::Open
        } else {
            Window::History
        }
    }
}
#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Sort {
    #[default]
    Newest,
    Updated,
}
#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct Options {
    pub tab: Tab,
    pub scope: Scope,
    pub sort: Sort,
    pub projects: BTreeSet<String>,
    pub labels: BTreeSet<String>,
}
impl Options {
    pub fn narrowed(&self) -> bool {
        self.scope != Scope::Open || !self.projects.is_empty() || !self.labels.is_empty()
    }
}

#[derive(Debug, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Context {
    pub project_id: String,
    pub project_title: String,
    pub is_pinned: bool,
}
#[derive(Debug, Deserialize, PartialEq)]
struct Involvement {
    authored: bool,
    assigned: bool,
}
#[derive(Debug, Deserialize, PartialEq)]
struct Author {
    login: String,
}
#[derive(Debug, Deserialize, PartialEq)]
struct Label {
    name: String,
}
#[derive(Debug, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Item {
    project_id: String,
    pub repository: String,
    pub number: u64,
    pub title: String,
    pub state: Scope,
    pub is_draft: bool,
    pub mergeability: Option<String>,
    author: Option<Author>,
    head_branch: Option<String>,
    labels: Vec<Label>,
    created_at: Option<String>,
    updated_at: Option<String>,
    viewer_involvement: Involvement,
    pub project_contexts: Vec<Context>,
    #[serde(skip)]
    search: String,
}
impl Item {
    pub fn author(&self) -> Option<&str> {
        self.author.as_ref().map(|a| a.login.as_str())
    }
    pub fn date(&self, sort: Sort) -> &str {
        match sort {
            Sort::Newest => &self.created_at,
            Sort::Updated => &self.updated_at,
        }
        .as_deref()
        .unwrap_or_default()
    }
    pub fn same(&self, p: &review::Pull) -> bool {
        self.number == p.number && self.repository.eq_ignore_ascii_case(&p.repo)
    }
    fn index(&mut self) {
        let mut words = format!(
            "{}\n{}\n{}\n#{}\n{}",
            self.title,
            self.repository,
            self.head_branch.as_deref().unwrap_or_default(),
            self.number,
            self.author().unwrap_or_default()
        );
        for label in &self.labels {
            words.push('\n');
            words.push_str(&label.name);
        }
        self.search = words.to_lowercase();
    }
    fn contexts<'a>(&'a self, selected: &'a BTreeSet<&str>) -> impl Iterator<Item = &'a Context> {
        self.project_contexts
            .iter()
            .filter(move |c| selected.is_empty() || selected.contains(c.project_id.as_str()))
    }
    pub fn place(&self, selected: &BTreeSet<&str>) -> String {
        self.contexts(selected)
            .map(|c| c.project_title.as_str())
            .collect::<Vec<_>>()
            .join(", ")
    }
    pub fn pull(&self, index: usize) -> review::Pull {
        review::Pull {
            project: self.project_contexts[index].project_id.clone(),
            repo: self.repository.clone(),
            number: self.number,
        }
    }
    fn scope(&self, selected: &BTreeSet<&str>, preferred: Option<&str>) -> Option<(usize, bool)> {
        let mut picked = None;
        let mut pinned = false;
        let mut best = 0;
        for (i, c) in self.project_contexts.iter().enumerate() {
            if !selected.is_empty() && !selected.contains(c.project_id.as_str()) {
                continue;
            }
            pinned |= c.is_pinned;
            let rank = if Some(c.project_id.as_str()) == preferred {
                3
            } else if c.project_id == self.project_id {
                2
            } else {
                1
            };
            if rank > best {
                picked = Some(i);
                best = rank;
            }
        }
        picked.map(|i| (i, pinned))
    }
}

#[derive(Debug, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
struct Problem {
    project_id: String,
    message: String,
}
#[derive(Debug, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
struct Batch {
    project_ids: Vec<String>,
    truncated_pull_requests: bool,
}
#[derive(Debug, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Listing {
    pub items: Vec<Item>,
    errors: Vec<Problem>,
    repository_batches: Vec<Batch>,
}
impl Listing {
    pub fn indexed(mut self) -> Self {
        self.items.retain(|item| {
            item.number > 0 && !item.repository.is_empty() && !item.project_contexts.is_empty()
        });
        for item in &mut self.items {
            item.index();
        }
        self
    }
}

#[derive(Default)]
struct Slot {
    listing: Option<Listing>,
    error: Option<String>,
    pending: Option<(Attempt, Reason)>,
    queued: Option<Reason>,
}
#[derive(Default)]
pub struct Inbox {
    slots: [Slot; 2],
    pub query: TextEdit,
    pub width: Option<f32>,
    pub pinning: HashSet<(String, u64)>,
}
#[derive(Debug, Clone)]
pub enum Command {
    Tab(Tab),
    Scope(Scope),
    Sort(Sort),
    Project(String),
    Label(String),
    Clear,
    Query,
    Retry,
    Pin(review::Pull, bool),
    Resize(f32),
}
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Row {
    Heading(&'static str),
    Item {
        index: usize,
        context: usize,
        pinned: bool,
    },
}
#[derive(Default)]
pub struct Visible {
    pub counts: [usize; 3],
    pub rows: Vec<Row>,
    pub warning: String,
}
impl Model {
    fn pulls_slot(&self) -> &Slot {
        &self.inbox.slots[self.prefs.pulls.scope.window() as usize]
    }
    pub fn pull_listing(&self) -> Option<&Listing> {
        self.pulls_slot().listing.as_ref()
    }
    pub fn pull_trouble(&self) -> Option<&str> {
        self.pulls_slot().error.as_deref()
    }
    pub fn refreshing_pulls(&self) -> bool {
        self.inbox.slots.iter().any(|s| {
            matches!(s.pending, Some((_, Reason::Refresh))) || s.queued == Some(Reason::Refresh)
        })
    }
    pub fn pull_projects(&self) -> impl Iterator<Item = &Project> {
        self.library
            .projects
            .iter()
            .filter(|p| !p.info.repo.is_empty())
    }
    pub fn pull_selection(&self) -> BTreeSet<&str> {
        self.pull_projects()
            .filter(|p| self.prefs.pulls.projects.contains(&p.info.id))
            .map(|p| p.info.id.as_str())
            .collect()
    }
    pub fn pulls_filtered(&self) -> bool {
        self.prefs.pulls.narrowed() || !self.inbox.query.text.trim().is_empty()
    }
    pub fn pull_labels(&self) -> BTreeMap<String, (String, usize)> {
        let mut labels = BTreeMap::new();
        let projects = self.pull_selection();
        let options = &self.prefs.pulls;
        if let Some(list) = self.pull_listing() {
            for item in &list.items {
                if (options.scope == Scope::Merged && item.state != Scope::Merged)
                    || item.contexts(&projects).next().is_none()
                {
                    continue;
                }
                let mut seen = HashSet::new();
                for label in &item.labels {
                    let key = label.name.to_lowercase();
                    if seen.insert(key.clone()) {
                        labels
                            .entry(key)
                            .or_insert_with(|| (label.name.clone(), 0))
                            .1 += 1;
                    }
                }
            }
        }
        for label in &options.labels {
            labels
                .entry(label.clone())
                .or_insert_with(|| (label.clone(), 0));
        }
        labels
    }
    pub fn visible_pulls(&self) -> Visible {
        let mut result = Visible::default();
        let Some(list) = self.pull_listing() else {
            return result;
        };
        let projects = self.pull_selection();
        let options = &self.prefs.pulls;
        let query = self.inbox.query.text.trim().to_lowercase();
        let preferred = if let Page::Review(p) = &self.page {
            Some(p.project.as_str())
        } else {
            None
        };
        let mut rows = vec![];
        for (i, item) in list.items.iter().enumerate() {
            if (options.scope == Scope::Merged && item.state != Scope::Merged)
                || (!query.is_empty() && !item.search.contains(&query))
                || (!options.labels.is_empty()
                    && !item
                        .labels
                        .iter()
                        .any(|l| options.labels.contains(&l.name.to_lowercase())))
            {
                continue;
            }
            let Some((context, pinned)) = item.scope(&projects, preferred) else {
                continue;
            };
            let involved = &item.viewer_involvement;
            result.counts[0] += 1;
            result.counts[1] += usize::from(involved.authored);
            result.counts[2] += usize::from(involved.assigned);
            if (options.tab == Tab::Created && !involved.authored)
                || (options.tab == Tab::Assigned && !involved.assigned)
            {
                continue;
            }
            rows.push((i, context, pinned));
        }
        rows.sort_unstable_by(|&(a, _, left), &(b, _, right)| {
            let (a, b) = (&list.items[a], &list.items[b]);
            right
                .cmp(&left)
                .then_with(|| b.date(options.sort).cmp(a.date(options.sort)))
                .then_with(|| b.number.cmp(&a.number))
                .then_with(|| a.repository.cmp(&b.repository))
        });
        let mut pins = false;
        for (index, context, pinned) in rows {
            if pins != pinned {
                result
                    .rows
                    .push(Row::Heading(if pinned { tr("Pinned") } else { tr("All") }));
                pins = pinned;
            }
            result.rows.push(Row::Item {
                index,
                context,
                pinned,
            });
        }
        let listed = |id: &str| projects.is_empty() || projects.contains(id);
        let mut warnings = vec![];
        if self.pull_trouble().is_some() {
            warnings.push(tr("The latest background refresh failed. Showing the last loaded items."));
        }
        if list.errors.iter().any(|p| listed(&p.project_id)) {
            warnings.push(tr("GitHub did not answer for every project. The rest are listed."));
        }
        if !result.rows.is_empty()
            && list
                .repository_batches
                .iter()
                .any(|b| b.truncated_pull_requests && b.project_ids.iter().any(|p| listed(p)))
        {
            warnings.push(tr("Only the latest closed pull requests are listed. GitHub has more."));
        }
        result.warning = warnings.join("\n");
        result
    }
}

fn toggle(items: &mut BTreeSet<String>, value: String) {
    if !items.remove(&value) {
        items.insert(value);
    }
}
impl Model {
    fn named_pull(&self) -> Option<review::Pull> {
        let q = self.inbox.query.text.trim();
        // Accept a number only when it is unambiguous across this snapshot.
        // A URL names a known repository and number in either cached window.
        let item = if let Some(n) = q
            .strip_prefix('#')
            .filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
        {
            let number = n.parse::<u64>().ok()?;
            let mut found = self
                .pull_listing()?
                .items
                .iter()
                .filter(|i| i.number == number);
            let item = found.next()?;
            if found.next().is_some() {
                return None;
            }
            item
        } else {
            if !q.contains('/') || q.chars().any(char::is_whitespace) {
                return None;
            }
            let mut url = if q.contains("://") {
                url::Url::parse(q).ok()?
            } else {
                url::Url::parse(&format!("https://{q}")).ok()?
            };
            // Normalize spelling only. No URL supplied here is navigated.
            if url.scheme() == "http" {
                url.set_scheme("https").ok()?;
            }
            if url.host_str() == Some("www.github.com") {
                url.set_host(Some("github.com")).ok()?;
            }
            let pull = review::Pull::from_url(self, url.as_str())?;
            self.inbox
                .slots
                .iter()
                .filter_map(|s| s.listing.as_ref())
                .flat_map(|l| &l.items)
                .find(|i| i.same(&pull))?
        };
        let (index, _) = item
            .scope(&self.pull_selection(), None)
            .or_else(|| item.scope(&BTreeSet::new(), None))?;
        let pull = item.pull(index);
        self.pull_projects()
            .any(|p| p.info.id == pull.project && p.info.repo.eq_ignore_ascii_case(&pull.repo))
            .then_some(pull)
    }

    pub fn change_inbox(&mut self, command: Command) -> Effects<Effect> {
        let mut effects = Effects::none();
        if !self.page.pulls() {
            return effects;
        }
        let old = self.prefs.pulls.scope.window();
        let options = &mut self.prefs.pulls;
        match command {
            Command::Query => {
                if let Some(pull) = self.named_pull() {
                    self.inbox.query = TextEdit::default();
                    return self.reduce(Action::Select(Page::Review(pull)));
                }
                return effects;
            }
            Command::Retry => {
                effects.push(Effect::InboxRead(Reason::Look));
                return effects;
            }
            Command::Pin(pull, pinned) => {
                effects.push(Effect::Pin(pull, pinned));
                return effects;
            }
            Command::Resize(w) => {
                if w.is_finite() {
                    self.inbox.width = Some(w.max(304.));
                }
                return effects;
            }
            Command::Tab(tab) => options.tab = tab,
            Command::Sort(sort) => options.sort = sort,
            Command::Scope(scope) => options.scope = scope,
            Command::Project(id) => toggle(&mut options.projects, id),
            Command::Label(label) => toggle(&mut options.labels, label.to_lowercase()),
            Command::Clear => {
                self.inbox.query = TextEdit::default();
                options.projects.clear();
                options.labels.clear();
                options.scope = Scope::Open;
            }
        }
        effects.push(Effect::SavePreferences);
        if options.scope.window() != old {
            effects.push(Effect::InboxRead(Reason::Look));
        }
        effects
    }

    pub fn show_pulls(&mut self, tab: Tab) -> Effects<Effect> {
        let options = &mut self.prefs.pulls;
        options.tab = tab;
        options.scope = Scope::Open;
        options.labels.clear();
        options.projects.clear();
        if !self.dashboard_project.is_empty() {
            options.projects.insert(self.dashboard_project.clone());
        }
        self.inbox.query = TextEdit::default();
        let was_list = self.page == Page::Pulls;
        let mut effects = self.reduce(Action::Select(Page::Pulls));
        if was_list {
            effects.push(Effect::InboxRead(Reason::Look));
        }
        effects.push(Effect::SavePreferences);
        effects
    }
}

impl Model {
    pub fn pulls_waiting(&self) -> bool {
        self.pulls_slot().pending.is_some()
    }
    pub fn preview_pulls(&mut self, window: Window, data: Option<Value>) {
        let slot = &mut self.inbox.slots[window as usize];
        if let Some(v) = data {
            slot.listing = Some(serde_json::from_value::<Listing>(v).unwrap().indexed());
            slot.pending = None;
        } else {
            slot.pending = Some((self.requests.serial.next(), Reason::Look));
        }
    }
}

#[cfg(test)]
mod tests;
