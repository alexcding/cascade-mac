//! Multi-step session changes. A signalled PTY can still be writing files.
//! Never start a destructive request or the next CLI until the old one exits.
use super::*;
use cascade_backend::{RemovalPlan, Session};

#[derive(serde::Deserialize)]
pub struct Preview {
    pub plan: RemovalPlan,
    pub holders: Vec<Holder>,
}
#[derive(serde::Deserialize)]
pub struct Holder {
    pub command: String,
    pub pid: u32,
}

enum Change {
    PeerHandoff(Value),
    Remove(Box<RemovalPlan>, Option<Page>),
    Continue {
        id: String,
        from: String,
        to: Agent,
        was_live: bool,
    },
}
pub struct Stopping {
    change: Change,
    pages: Vec<Page>,
    deadline: f64,
}

impl Agent {
    pub fn alternative(cli: &str) -> Option<Self> {
        if cli == Self::Codex.cli() {
            Some(Self::Claude)
        } else if cli == Self::Claude.cli() {
            Some(Self::Codex)
        } else {
            None
        }
    }
}

impl Model {
    pub fn busy_agent(&self, id: &str) -> bool {
        let page = Page::Task(id.into());
        (self.page == page && self.work.working)
            || self.library.activity.get(&page).is_some_and(|a| {
                matches!(
                    a.status,
                    sidebar::Status::Working | sidebar::Status::Waiting
                )
            })
    }
    fn successor(&self, plan: &RemovalPlan) -> Option<Page> {
        let task = self.task()?;
        if !plan.tasks.contains_key(&task.id) {
            return None;
        }
        let rows = sidebar::shortcut_ids(self);
        let i = rows.iter().position(|id| *id == task.id)?;
        rows[i + 1..]
            .iter()
            .chain(rows[..i].iter().rev())
            .find(|id| {
                !plan.tasks.contains_key(*id)
                    && self
                        .library
                        .tasks
                        .iter()
                        .any(|t| &t.id == *id && t.project_id == task.project_id)
            })
            .cloned()
            .map(Page::Task)
    }
}

impl State {
    pub fn change_agent(&mut self, id: String, to: Agent, tx: &mut Tx) {
        let Some(task) = self.model.library.tasks.iter().find(|t| t.id == id) else {
            return;
        };
        let page = Page::Task(id.clone());
        let was_live = self.shells.get(&page).is_some_and(|sh| sh.ended.is_none());
        self.stop_for(
            Change::Continue {
                id,
                from: task.cli.clone(),
                to,
                was_live,
            },
            vec![page],
            tx,
        );
    }
    pub fn check_removal(&mut self, checked: Preview, tx: &mut Tx) {
        let Some(original) = self.model.form.removal.take() else {
            return;
        };
        if self.model.form.sheet != Sheet::RemoveTask
            || original.plan != checked.plan
            || self.model.work.dirty_file().is_some()
        {
            self.model.error =
                "The worktree, tasks or chats changed. Close this dialog and review removal again."
                    .into();
            return;
        }
        self.model.form.removal = Some(original);
        self.remove_plan(checked.plan, tx)
    }
    pub fn remove_plan(&mut self, plan: RemovalPlan, tx: &mut Tx) {
        if self.model.browser.workspaces.iter().any(|(page, tabs)| {
            let affected = match page {
                Page::Task(id) => plan.tasks.contains_key(id),
                Page::Chat(id) => plan.pane_chats.contains(id),
                _ => false,
            };
            affected
                && tabs.list.iter().any(|tab| {
                    self.web_views
                        .shells
                        .get(&tab.id)
                        .is_some_and(|sh| sh.ended.is_none())
                })
        }) {
            self.model.error =
                "Close the terminal tabs in this worktree before removing it.".into();
            self.removal_done(Some(self.model.error.clone()));
            return;
        }
        let next = self.model.successor(&plan);
        let pages = plan
            .tasks
            .keys()
            .cloned()
            .map(Page::Task)
            .chain(plan.pane_chats.iter().cloned().map(Page::Chat))
            .collect();
        self.stop_for(Change::Remove(Box::new(plan), next), pages, tx);
    }
    pub fn stop_for_peer(&mut self, e: Value, page: Page, tx: &mut Tx) {
        self.stop_for(Change::PeerHandoff(e), vec![page], tx)
    }
    fn stop_for(&mut self, change: Change, pages: Vec<Page>, tx: &mut Tx) {
        self.model.error.clear();
        self.model.requests.busy = true;
        self.model
            .requests
            .pending
            .retain(|r, _| !matches!(r, Read::Launch(..)));
        for page in &pages {
            if let Some(shell) = self.shells.get(page).filter(|sh| sh.ended.is_none()) {
                shell.stop()
            }
        }
        let now = tx.clock();
        let deadline = now + 10.;
        self.stopping = Some(Stopping {
            change,
            pages,
            deadline,
        });
        if !self.finish_stopping(now, tx) {
            tx.wake_at(deadline)
        }
    }
    pub fn finish_stopping(&mut self, now: f64, tx: &mut Tx) -> bool {
        let Some(stop) = &self.stopping else {
            return false;
        };
        if stop
            .pages
            .iter()
            .any(|p| self.shells.get(p).is_some_and(|shell| shell.disconnected))
        {
            let failed = self.stopping.take().unwrap();
            self.model.requests.busy = false;
            self.model.error =
                "Could not confirm the terminal stopped. Reattach before trying again.".into();
            if let Change::PeerHandoff(e) = failed.change {
                self.reject_handoff(&e);
            } else {
                self.removal_done(Some(self.model.error.clone()));
            }
            self.sync_menu();
            return true;
        }
        if stop
            .pages
            .iter()
            .any(|p| self.shells.get(p).is_some_and(|sh| sh.ended.is_none()))
        {
            if now < stop.deadline {
                return false;
            }
            let failed = self.stopping.take().unwrap();
            self.model.requests.busy = false;
            self.model.error =
                "The terminal is still running. Check it before trying again.".into();
            if let Change::PeerHandoff(e) = failed.change {
                self.reject_handoff(&e);
            } else {
                self.removal_done(Some(self.model.error.clone()));
            }
            self.sync_menu();
            return true;
        }
        let stop = self.stopping.take().unwrap();
        for page in stop.pages {
            self.shells.remove(&page);
        }
        self.model.requests.busy = false;
        match stop.change {
            Change::PeerHandoff(e) => self.incoming(e),
            Change::Remove(plan, next) => {
                let path = format!("/api/tasks/{}/removal", plan.id);
                let body = json!(&*plan);
                self.post(Write::Remove(plan, next), &path, body);
            }
            Change::Continue {
                id,
                from,
                to,
                was_live,
            } => {
                let path = format!("/api/tasks/{id}/continue");
                self.post(
                    Write::Continue(id, was_live),
                    &path,
                    json!({"from":from,"cli":to.cli()}),
                )
            }
        }
        tx.instant();
        true
    }
    pub fn restore_agent(&mut self, id: &str, tx: &mut Tx) {
        self.act(Action::Select(Page::Task(id.into())), tx);
        self.act(Action::Terminal(true), tx);
        self.launch_existing();
    }
    pub fn continued(&mut self, moved: Session, tx: &mut Tx) {
        let id = moved.id.clone();
        self.install_agent(moved);
        self.restore_agent(&id, tx);
        self.read(Read::Tasks, false);
    }
    pub fn install_agent(&mut self, moved: Session) {
        let id = moved.id.clone();
        let page = Page::Task(id.clone());
        let m = &mut self.model;
        m.requests.pending.remove(&Read::Tasks);
        m.requests.pending.remove(&Read::Latest);
        m.library.activity.remove(&page);
        if let Some(task) = m.library.tasks.iter_mut().find(|t| t.id == id) {
            *task = moved
        } else {
            m.library.tasks.push(moved)
        }
        if m.page == page {
            m.requests.pending.remove(&Read::Thread);
            m.work.working = false;
            m.work.revision.clear();
            m.work.sequence = 0;
            m.work.approval = None;
            self.output = Output::default();
            self.chat.set(vec![], true);
        }
    }
    pub fn removed(&mut self, plan: RemovalPlan, next: Option<Page>, tx: &mut Tx) {
        let removed = |page: &Page| match page {
            Page::Task(id) => plan.tasks.contains_key(id),
            Page::Chat(id) => plan.pane_chats.contains(id),
            _ => false,
        };
        let m = &mut self.model;
        m.requests
            .pending
            .retain(|r, _| !matches!(r, Read::Tasks | Read::Chats | Read::Latest));
        m.library.activity.retain(|p, _| !removed(p));
        m.library.wanted.retain(|p| !removed(p));
        m.library.tasks.retain(|t| !plan.tasks.contains_key(&t.id));
        m.library
            .chats
            .retain(|c| !plan.pane_chats.contains(field(c, "id")));
        m.drafts.retain(|p, _| !removed(p));
        m.images.retain(|p, _| !removed(p));
        let before = m.prefs.sidebar.pinned.len();
        m.prefs.sidebar.pinned.retain(|p| {
            p.peer.is_some() || p.kind != sidebar::Kind::Task || !plan.tasks.contains_key(&p.id)
        });
        let pins_changed = before != m.prefs.sidebar.pinned.len();
        let project = m.form.return_project.take();
        if removed(&m.page) {
            m.work.draft = TextEdit::default();
            let next = next
                .filter(|p| matches!(p,Page::Task(id) if m.library.tasks.iter().any(|t|&t.id==id)));
            self.act(Action::Select(next.unwrap_or(Page::Dashboard)), tx)
        } else {
            self.act(Action::Show(Sheet::Closed), tx)
        }
        if pins_changed {
            self.save_preferences()
        }
        if let Some(id) = project {
            self.act(Action::RemoveProject(id), tx)
        }
        self.read(Read::Tasks, false);
        self.read(Read::Chats, false);
    }

    pub fn project_deleted(&mut self, id: String, tx: &mut Tx) {
        let m = &mut self.model;
        m.requests.pending.retain(|r, _| {
            !matches!(
                r,
                Read::Dashboard | Read::Chats | Read::Tasks | Read::Latest
            )
        });
        m.library.projects.retain(|p| p.info.id != id);
        if m.dashboard_project == id {
            m.dashboard_project.clear()
        }
        m.prefs.tickets.assignee.remove(&id);
        m.prefs
            .sidebar
            .pinned
            .retain(|p| p.peer.is_some() || p.kind != sidebar::Kind::Project || p.id != id);
        let leave = matches!(&m.page, Page::Board(p) if *p==id)
            || matches!(&m.page,Page::Review(p) if p.project==id)
            || m.thread().is_some_and(|v| v["projectId"] == id);
        if leave {
            self.act(Action::Select(Page::Dashboard), tx)
        } else {
            self.act(Action::Show(Sheet::Closed), tx)
        }
        self.save_preferences();
        self.read(Read::Dashboard, false);
        self.read(Read::Tasks, false);
        self.read(Read::Chats, false);
    }
}
