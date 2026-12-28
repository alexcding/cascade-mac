//! All composers share one trigger, result format and keyboard behavior.
//! Search through the backend's small, bounded workspace index. Each field
//! permits one in-flight request, even across repeated edits.
use super::*;
use rune::machine::Attempt;
use std::hash::{Hash, Hasher};

pub fn token(draft: &TextEdit) -> Option<(usize, &str)> {
    let (a, b) = draft.range();
    if a != b {
        return None;
    }
    let before = draft.text.get(..a)?;
    let word = before.split_whitespace().next_back()?;
    if !before.ends_with(word) {
        return None;
    }
    let start = a - word.len();
    let file = word.starts_with('@') && !word.contains('"');
    let command = start == 0 && word.starts_with('/') && !word[1..].contains('/');
    (file || command).then_some((start, word))
}

impl Composer {
    fn slot(self) -> usize {
        match self {
            Self::Main => 0,
            Self::Start => 1,
            Self::Pane(_) => 2,
        }
    }
    pub fn draft_in(self, m: &Model) -> Option<&TextEdit> {
        match self {
            Self::Main
                if m.form.sheet == Sheet::Closed
                    && !m.work.terminal
                    && m.work.approval.is_none()
                    && (m.thread().is_some() || m.task_composer()) =>
            {
                Some(&m.work.draft)
            }
            Self::Start if m.form.attachable() && !m.form.chooser.open && !m.form.branch_picker => {
                Some(&m.form.name)
            }
            Self::Pane(id)
                if m.form.sheet == Sheet::Closed && !m.inspector_hidden() && m.web()?.id == id =>
            {
                Some(&m.pane_chat()?.text)
            }
            _ => None,
        }
    }
    pub fn insert(self, s: &mut State, at: usize, word: &str, value: &str, tx: &mut Tx) {
        if s.model.requests.busy || self.draft_in(&s.model).and_then(token) != Some((at, word)) {
            return;
        }
        let edit = match self {
            Self::Start => &mut s.model.form.name,
            Self::Main => &mut s.model.work.draft,
            Self::Pane(_) => &mut s.model.pane_chat_mut().unwrap().text,
        };
        let end = at + word.len();
        let end = end + usize::from(edit.text[end..].starts_with(' '));
        edit.set_selection(at, end);
        edit.insert(value);
        edit.insert(" ");
        s.model.suggestions.reset(self);
        if self == Self::Start {
            s.edit_task(tx);
        }
        tx.focus_when_shown(self.key(), false);
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Query {
    pub place: Composer,
    owner: String,
    pub agent: Agent,
    cwd: String,
    term: Option<String>,
    pub terminal: bool,
}

impl Query {
    pub fn current(m: &Model, place: Composer) -> Option<Self> {
        let (_, word) = token(place.draft_in(m)?)?;
        let files = word.starts_with('@');
        let terminal = place == Composer::Main && m.task().is_some();
        let (owner, agent, cwd) = match place {
            Composer::Main => (
                match &m.page {
                    Page::Task(id) | Page::Chat(id) => id.clone(),
                    _ => return None,
                },
                Agent::for_provider(m.model_provider())?,
                m.folder(),
            ),
            Composer::Start => {
                let f = &m.form;
                let cwd = m
                    .library
                    .projects
                    .iter()
                    .find(|p| p.info.id == f.project)
                    .map(|p| p.info.workspace.as_str())
                    .unwrap_or_default();
                (
                    format!("{}:{}", f.first.as_ref()?.id.0, f.project),
                    f.agent,
                    cwd,
                )
            }
            Composer::Pane(_) => {
                let d = m.pane_chat()?;
                (d.id.clone(), d.agent, m.folder())
            }
        };
        if agent == Agent::Shell || (!files && !terminal && agent != Agent::Claude) {
            return None;
        }
        let cwd = if cwd.is_empty() {
            if files || terminal {
                return None;
            }
            std::env::home_dir()?.to_string_lossy().into_owned()
        } else {
            cwd.to_owned()
        };
        Some(Self {
            place,
            owner,
            agent,
            cwd,
            term: files.then(|| word[1..].to_owned()),
            terminal,
        })
    }
    pub fn files(&self) -> bool {
        self.term.is_some()
    }
    pub fn mount(&self) -> u64 {
        let mut hash = std::hash::DefaultHasher::new();
        self.hash(&mut hash);
        hash.finish()
    }
    fn request(&self, id: Attempt) -> api::Request {
        let (method, args) = match &self.term {
            Some(needle) => (
                "projects.searchEntries",
                json!({"cwd":self.cwd,"query":needle,"limit":60}),
            ),
            None => (
                "provider.listCommands",
                json!({"cwd":self.cwd,"provider":self.agent.provider()}),
            ),
        };
        let (path, body) = api::rpc(method, args);
        api::Request {
            target: Target::Suggestions(self.place, id),
            method: "POST",
            path,
            body,
        }
    }
}

#[derive(Default)]
struct Slot {
    loading: Option<(Attempt, Query)>,
    result: Option<(Query, Vec<Value>)>,
    selection: Option<(u64, usize, String, Option<usize>)>,
}
#[derive(Default)]
pub struct Menus([Option<Box<Slot>>; 3]);
impl Menus {
    fn slot(&mut self, place: Composer) -> &mut Slot {
        self.0[place.slot()].get_or_insert_with(Default::default)
    }
    pub fn reset(&mut self, place: Composer) {
        if let Some(slot) = &mut self.0[place.slot()] {
            slot.selection = None;
            slot.result = None;
        }
    }
    pub fn rows(&self, q: &Query) -> Option<&[Value]> {
        let (query, rows) = self.0[q.place.slot()].as_ref()?.result.as_ref()?;
        (q == query).then_some(rows)
    }
    pub fn select(&mut self, q: &Query, start: usize, word: &str, index: Option<usize>) {
        self.slot(q.place).selection = Some((q.mount(), start, word.to_owned(), index));
    }
    pub fn selected(&self, q: &Query, start: usize, word: &str) -> Option<usize> {
        match self.0[q.place.slot()]
            .as_ref()
            .and_then(|slot| slot.selection.as_ref())
        {
            Some((mount, a, w, i)) if *mount == q.mount() && *a == start && w == word => *i,
            _ => Some(0),
        }
    }
    pub fn fixture(&mut self, q: Query, rows: Vec<Value>) {
        let place = q.place;
        self.slot(place).result = Some((q, rows));
    }
}

impl State {
    pub fn fetch_suggestions(&mut self, q: Query) {
        if self.api.is_none() || Query::current(&self.model, q.place).as_ref() != Some(&q) {
            return;
        }
        if q.terminal && !q.files() {
            let read = Read::Commands(q.agent);
            if !self.model.requests.pending.contains_key(&read) {
                self.read(read, false);
            }
            return;
        }
        let slot = self.model.suggestions.slot(q.place);
        if slot.loading.is_some() {
            return;
        }
        let id = self.model.requests.serial.next();
        let request = q.request(id);
        slot.loading = Some((id, q));
        self.issue(request);
    }

    pub fn suggestions_reply(
        &mut self,
        place: Composer,
        id: Attempt,
        value: Result<Value, String>,
    ) -> bool {
        let slot = self.model.suggestions.slot(place);
        if !matches!(slot.loading,Some((key,_)) if key==id) {
            return false;
        }
        let (_, q) = slot.loading.take().unwrap();
        let Some(current) = Query::current(&self.model, place) else {
            return false;
        };
        if current != q {
            if self.model.suggestions.rows(&current).is_none() {
                self.fetch_suggestions(current);
            }
            return false;
        }
        let kind = if q.files() { "entries" } else { "commands" };
        let mut answer = value.unwrap_or_default();
        let rows = answer[kind]
            .as_array_mut()
            .map(|rows| {
                rows.truncate(if q.files() { 60 } else { 512 });
                std::mem::take(rows)
            })
            .unwrap_or_default();
        self.model.suggestions.slot(place).result = Some((q, rows));
        true
    }
}

#[cfg(test)]
mod tests;
