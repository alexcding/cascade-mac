//! Reminders wake on events already arriving in Cascade. Only tasks created
//! with follow-ups enabled may ask Codex to update themselves.
mod followup;
use super::*;
use followup::{Follow, Pending};
use uuid::Uuid;

const MAX_TASKS: usize = 8;
const EVENTS: [(&str, &str); 5] = [
    ("agent_finished", "Agent finished"),
    ("agent_permission", "Agent asks"),
    ("run_finished", "Run ended"),
    ("activity", "Activity"),
    ("time", "Timer"),
];

#[derive(Default)]
pub struct Tasks {
    pub open: Vec<Reminder>,
    next: u64,
    pending: Option<Pending>,
    navigation: Option<followup::Navigation>,
    worker_until: Option<f64>,
    pub reports: std::collections::VecDeque<String>,
    // The backend may publish the task changes after returning a command early.
    generation: Option<Uuid>,
    running: std::collections::HashSet<String>,
}

pub struct Reminder {
    pub number: u64,
    pub title: String,
    pub note: String,
    kinds: Vec<&'static str>,
    session: String,
    filter: String,
    due: Option<f64>,
    pub fired: bool,
    follow: Option<Follow>,
}

impl Reminder {
    fn fire(&mut self, kind: &'static str) {
        self.due = None;
        self.fired = true;
        if let Some(f) = &mut self.follow {
            f.trigger = Some(kind)
        }
    }
    pub fn following(&self) -> bool {
        self.follow.as_ref().is_some_and(|f| f.trigger.is_some())
    }
    pub fn label(&self) -> String {
        if self.following() {
            return tr("Following up…").into();
        }
        if self.fired {
            return tr("Ready").into();
        }
        EVENTS
            .iter()
            .filter(|(kind, _)| self.kinds.contains(kind))
            .map(|(_, title)| tr(title))
            .collect::<Vec<_>>()
            .join(", ")
    }
}

impl Tasks {
    pub fn person_acted(&mut self) {
        self.navigation = None
    }
    pub fn stop(&mut self, number: Option<u64>) {
        self.person_acted();
        self.generation = None;
        if self
            .pending
            .as_ref()
            .is_some_and(|p| number.is_none_or(|n| n == p.number))
        {
            self.pending = None
        }
        if number.is_none() {
            self.reports.clear()
        }
        self.open.retain(|t| number.is_some_and(|n| n != t.number));
        if self.open.is_empty() {
            self.running.clear()
        }
    }

    pub(super) fn begin(&mut self) -> (Uuid, Vec<Value>) {
        let id = Uuid::new_v4();
        self.generation = Some(id);
        let tasks=self.open.iter().map(|t|json!({"id":format!("t{}",t.number),"name":format!("{} ({})",t.title,t.label())})).collect();
        (id, tasks)
    }

    pub(super) fn awaiting(&self) -> bool {
        self.generation.is_some()
    }
    pub(super) fn cancel(&mut self) {
        self.generation = None
    }

    fn apply(&mut self, changes: &Value, now: f64, model: &Model) -> bool {
        let mut changed = false;
        for v in list(changes).iter().take(MAX_TASKS) {
            let id = field(v, "id")
                .strip_prefix('t')
                .and_then(|s| s.parse::<u64>().ok());
            let index = self.open.iter().position(|t| Some(t.number) == id);
            let kinds: Vec<_> = EVENTS
                .iter()
                .filter(|(kind, _)| list(&v["wake"]).iter().any(|k| k == kind))
                .map(|(kind, _)| *kind)
                .collect();
            let session = field(v, "session");
            let title = field(v, "title").trim();
            if !session.is_empty() && !model.library.tasks.iter().any(|t| t.id == session) {
                continue;
            }
            let reminder = match field(v, "op") {
                "open" if !title.is_empty() && !kinds.is_empty() && self.open.len() < MAX_TASKS => {
                    self.next += 1;
                    self.open.push(Reminder {
                        number: self.next,
                        title: title.chars().take(240).collect(),
                        note: String::new(),
                        kinds: vec![],
                        session: String::new(),
                        filter: String::new(),
                        due: None,
                        fired: false,
                        follow: model.prefs.voice_followups.then(Follow::default),
                    });
                    self.open.last_mut().unwrap()
                }
                "done" if let Some(i) = index => {
                    self.open.remove(i);
                    changed = true;
                    continue;
                }
                "note" if let Some(i) = index => &mut self.open[i],
                _ => continue,
            };
            let note = field(v, "note").trim();
            if !note.is_empty() {
                reminder.note = note.chars().take(240).collect()
            }
            if !kinds.is_empty() {
                reminder.session = session.into();
                reminder.filter = field(v, "match").trim().to_lowercase();
                reminder.due = kinds
                    .contains(&"time")
                    .then(|| now + 60. * v["minutes"].as_f64().unwrap_or(1.).clamp(1., 1440.));
                if let Some(f) = &mut reminder.follow {
                    f.trigger = None;
                    f.interval = reminder.due.map(|due| due - now);
                }
                reminder.kinds = kinds;
                reminder.fired = false;
            }
            changed = true;
        }
        if self
            .pending
            .as_ref()
            .is_some_and(|p| !self.open.iter().any(|t| t.number == p.number && t.fired))
        {
            self.pending = None;
        }
        if self.open.is_empty() {
            self.running.clear()
        }
        changed
    }
    fn wake(&mut self, kind: &'static str, session: &str, text: &str) -> bool {
        let mut changed = false;
        for t in &mut self.open {
            if t.fired || !t.kinds.contains(&kind) {
                continue;
            }
            if kind != "activity" && !t.session.is_empty() && t.session != session {
                continue;
            }
            if !t.filter.is_empty() && !text.to_lowercase().contains(&t.filter) {
                continue;
            }
            t.fire(kind);
            changed = true;
        }
        changed
    }
    pub fn timers(&mut self, now: f64, tx: &mut Tx) -> bool {
        let mut changed = false;
        for t in &mut self.open {
            if let Some(due) = t.due
                && now >= due
            {
                t.fire("time");
                changed = true;
            }
        }
        if changed {
            self.schedule(tx)
        }
        changed
    }
    fn schedule(&self, tx: &mut Tx) {
        if let Some(due) = self
            .open
            .iter()
            .filter_map(|t| t.due)
            .min_by(f64::total_cmp)
        {
            tx.wake_at_key(crate::wakes::REMINDERS, due)
        } else {
            tx.cancel_wake(crate::wakes::REMINDERS)
        }
    }
}
impl State {
    pub(crate) fn apply_tasks(&mut self, changes: &Value, tx: &mut Tx) -> bool {
        if !self.voice_tasks.apply(changes, tx.clock(), &self.model) {
            return false;
        }
        self.voice_tasks.schedule(tx);
        self.follow_up(tx);
        self.sync_menu();
        true
    }
    pub fn voice_run_ended(&mut self) -> bool {
        if self.voice_tasks.open.is_empty() {
            return false;
        }
        let task = self
            .model
            .library
            .tasks
            .iter()
            .find(|t| t.worktree == self.product.root);
        let id = task.map_or("", |t| &t.id);
        self.voice_tasks
            .wake("run_finished", id, &self.product.status)
    }
    pub fn voice_event(&mut self, e: &Value, tx: &mut Tx) -> bool {
        if e["type"] == "voice-tasks" {
            if let Some(p) = self.voice_tasks.pending.as_ref()
                && e["args"]["listening_id"] == p.id.to_string()
            {
                return self.wake_changes(&e["args"]["tasks"], tx);
            }
            let Some(id) = self.voice_tasks.generation else {
                return false;
            };
            if e["args"]["listening_id"] != id.to_string() {
                return false;
            }
            self.voice_tasks.generation = None;
            return self.apply_tasks(&e["args"]["tasks"], tx);
        }
        if self.voice_tasks.open.is_empty() {
            return false;
        }
        match field(e, "type") {
            "activity" => self
                .voice_tasks
                .wake("activity", "", &e["event"].to_string()),
            "agent-permission" | "agent-turn-done" => {
                let run = field(e, "runId");
                if run.is_empty() {
                    return false;
                }
                let Some(id) = self.shells.iter().find_map(|(page, sh)| match page {
                    Page::Task(id) if sh.run == run && sh.ended.is_none() => Some(id),
                    _ => None,
                }) else {
                    return false;
                };
                let Some(task) = self.model.library.tasks.iter().find(|t| t.id == *id) else {
                    return false;
                };
                if e["cli"].as_str().is_some_and(|cli| cli != task.cli) {
                    return false;
                }
                let kind = if e["type"] == "agent-permission" {
                    "agent_permission"
                } else {
                    "agent_finished"
                };
                self.voice_tasks.wake(
                    kind,
                    id,
                    &format!("{} {}", task.label(), field(&e["request"], "tool")),
                )
            }
            "chat-thread" => {
                let id = field(e, "threadId");
                if id.is_empty() {
                    return false;
                }
                let mut changed = false;
                for event in list(&e["events"]) {
                    if event["type"] != "thread.session-set" {
                        continue;
                    }
                    match field(&event["payload"]["session"], "status") {
                        "running" | "starting" => {
                            self.voice_tasks.running.insert(id.into());
                        }
                        "" => {}
                        _ if self.voice_tasks.running.remove(id) => {
                            let title = self
                                .model
                                .library
                                .chats
                                .iter()
                                .find(|c| c["id"] == id)
                                .map(chat_title)
                                .unwrap_or_default();
                            changed |= self.voice_tasks.wake("agent_finished", "", &title);
                        }
                        _ => {}
                    }
                }
                changed
            }
            _ => false,
        }
    }
}

#[cfg(test)]
mod tests;
