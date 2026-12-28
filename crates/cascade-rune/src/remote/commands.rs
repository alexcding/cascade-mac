//! The host may publish completion before its HTTP acceptance reaches us.
//! Keep the wait and its early answers on the sheet that initiated the action.
use super::*;
use rune::machine::Attempt;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Op {
    Project,
    Create,
    Start,
    Fork,
    Preview,
    Remove,
    Interrupt,
    Handoff(Agent),
}
impl Op {
    pub fn title(self) -> &'static str {
        match self {
            Self::Project => tr("New Project"),
            Self::Create => tr("New Task"),
            Self::Start => tr("Start Agent"),
            Self::Fork => tr("Fork Task"),
            Self::Preview | Self::Remove => tr("Remove Task"),
            Self::Interrupt => tr("Stop Turn"),
            Self::Handoff(Agent::Claude) => tr("Continue in Claude"),
            Self::Handoff(Agent::Codex) => tr("Continue in Codex"),
            Self::Handoff(Agent::Shell) => tr("Continue"),
        }
    }
    fn name(self) -> &'static str {
        match self {
            Self::Project => "create-project",
            Self::Create => "create",
            Self::Start => "start",
            Self::Fork => "fork",
            Self::Preview => "removal",
            Self::Remove => "remove",
            Self::Interrupt => "interrupt",
            Self::Handoff(_) => "handoff",
        }
    }
}
pub struct Dialog {
    pub peer: String,
    pub id: String,
    pub op: Op,
    pub project: Option<Box<projects::ProjectForm>>,
    pub wait: Option<Wait>,
}
pub struct Wait {
    attempt: Attempt,
    key: Option<String>,
    early: Vec<Value>,
    until: f64,
}
impl Dialog {
    pub fn new(peer: String, id: String, op: Op) -> Self {
        Self {
            peer,
            id,
            op,
            project: (op == Op::Project).then(Default::default),
            wait: None,
        }
    }
}
impl State {
    pub fn ask_peer(&mut self, tx: &mut Tx) {
        let m = &mut self.model;
        let Some(d) = &m.form.peer else { return };
        if d.op == Op::Project || d.wait.is_some() || !m.online(&d.peer) {
            return;
        }
        let Some(mac) = m.macs.get(&d.peer) else {
            return;
        };
        let mut body = json!({"op":d.op.name()});
        if d.op == Op::Create {
            if !mac.library.projects.iter().any(|p| p.info.id == d.id)
                || m.form.agent == Agent::Shell
            {
                return;
            }
            body["project"] = json!(d.id);
            body["args"] = json!({"branch":if m.form.base.text.trim().is_empty(){m.form.task_branch()}else{m.form.base.text.trim().to_owned()},"cli":m.form.agent.cli(),"prompt":m.form.name.text.trim()});
        } else {
            if m.remote_task(&d.peer, &d.id).is_none() {
                m.error = "This task is no longer available.".into();
                return;
            }
            body["task"] = json!(d.id);
            if let Op::Handoff(to) = d.op {
                let task = m.remote_task(&d.peer, &d.id).unwrap();
                let status = &mac.status[d.id.as_str()];
                if Agent::alternative(&task.cli) != Some(to)
                    || status["busy"] == true
                    || status["waiting"] == true
                {
                    m.error =
                        "Check the current agent and finish its turn before switching.".into();
                    return;
                }
                body["args"] = json!({"from":task.cli,"cli":to.cli()});
            }
            if d.op == Op::Interrupt {
                let status = &mac.status[d.id.as_str()];
                if status["busy"] != true
                    || field(status, "runId").is_empty()
                    || session::asking(status)
                {
                    m.error = "Check the running agent on the paired Mac.".into();
                    return;
                }
                body["args"] = json!({"runId":status["runId"]});
            }
            if d.op == Op::Remove {
                let ids = &m.form.preview["sessions"];
                if !list(ids).iter().any(|id| id == &d.id) {
                    return;
                }
                body["args"] = json!({"sessions":ids});
            }
        }
        let peer = d.peer.clone();
        self.send_peer_command(peer, body, tx)
    }
    pub(super) fn send_peer_command(&mut self, peer: String, body: Value, tx: &mut Tx) {
        let m = &mut self.model;
        let Some(d) = m
            .form
            .peer
            .as_ref()
            .filter(|d| d.peer == peer && d.wait.is_none())
        else {
            return;
        };
        let path = format!("/api/remote/peers/{peer}/session-command");
        let attempt = m.requests.serial.next();
        let until = tx.clock() + if d.op == Op::Start { 40. } else { 180. };
        m.form.peer.as_mut().unwrap().wait = Some(Wait {
            attempt,
            key: None,
            early: vec![],
            until,
        });
        m.error.clear();
        tx.wake_at(until);
        self.issue(api::Request {
            target: Target::PeerCommand(attempt),
            method: "POST",
            path,
            body,
        });
    }
    pub fn command_accepted(
        &mut self,
        attempt: Attempt,
        result: Result<Value, String>,
        tx: &mut Tx,
    ) {
        let Some(wait) = self
            .model
            .form
            .peer
            .as_mut()
            .and_then(|d| d.wait.as_mut())
            .filter(|w| w.attempt == attempt)
        else {
            return;
        };
        match result {
            Ok(v) if !field(&v, "key").is_empty() => {
                let key = field(&v, "key");
                wait.key = Some(key.into());
                if let Some(e) = std::mem::take(&mut wait.early)
                    .into_iter()
                    .find(|e| e["key"] == key)
                {
                    self.command_done(e, tx)
                }
            }
            Ok(v) if v["done"] == true => {
                self.command_done(json!({"ok":true,"data":v["data"]}), tx)
            }
            Err(e) if self.model.form.peer_project().is_some() => self.project_reply(Err(e), tx),
            other => self.command_failed(
                other
                    .err()
                    .unwrap_or_else(|| "Unexpected response from the other Mac.".into()),
            ),
        }
    }
    pub fn command_event(&mut self, e: &Value, tx: &mut Tx) -> bool {
        let Some(wait) = self
            .model
            .form
            .peer
            .as_mut()
            .filter(|d| d.peer == e["peer"])
            .and_then(|d| d.wait.as_mut())
        else {
            return false;
        };
        let reply = &e["relayed"];
        match &wait.key {
            None if wait.early.len() < 16 => wait.early.push(reply.clone()),
            Some(key) if key == &reply["key"] => {
                self.command_done(reply.clone(), tx);
                return true;
            }
            _ => {}
        }
        false
    }
    pub fn command_timeout(&mut self, now: f64) -> bool {
        if self
            .model
            .form
            .peer
            .as_ref()
            .and_then(|d| d.wait.as_ref())
            .is_some_and(|w| now >= w.until)
        {
            self.command_failed(
                "The other Mac did not answer. Check its tasks before retrying.".into(),
            );
            return true;
        }
        false
    }
    fn command_failed(&mut self, message: String) {
        if let Some(d) = &mut self.model.form.peer {
            d.wait = None;
            if d.op == Op::Remove {
                d.op = Op::Preview;
                self.model.form.preview = Value::Null
            }
        }
        self.model.error = message;
    }
    fn command_done(&mut self, mut e: Value, tx: &mut Tx) {
        if self.model.form.peer_project().is_some() {
            let result = if e["ok"] == true {
                Ok(e["data"].take())
            } else {
                Err(e["error"]
                    .as_str()
                    .unwrap_or("The paired Mac could not open this project.")
                    .to_owned())
            };
            return self.project_reply(result, tx);
        }
        if e["ok"] != true {
            self.command_failed(
                e["error"]
                    .as_str()
                    .unwrap_or("The other Mac could not complete this action.")
                    .into(),
            );
            return;
        }
        let d = self.model.form.peer.as_mut().unwrap();
        let data = &e["data"];
        if d.op == Op::Preview {
            if !list(&data["sessions"]).iter().any(|v| v == &d.id)
                || !data["removesWorktree"].is_boolean()
            {
                self.command_failed("Could not verify the remote removal plan.".into());
                return;
            }
            self.model.form.preview = data.clone();
            d.op = Op::Remove;
            d.wait = None;
            return;
        }
        let peer = d.peer.clone();
        let id = match d.op {
            Op::Start | Op::Handoff(_) => Some(d.id.clone()),
            Op::Create | Op::Fork => data["task"].as_str().map(str::to_owned),
            _ => None,
        };
        self.act(Action::Show(Sheet::Closed), tx);
        if let Some(id) = id {
            if self.model.remote_task(&peer, &id).is_some() {
                self.act(Action::Select(Page::RemoteTask(peer.clone(), id)), tx);
            } else if let Some(mac) = self.model.macs.get_mut(&peer) {
                mac.open = Some((id, self.model.page.clone()))
            }
        }
        self.peer_all(&peer);
        if !field(data, "warning").is_empty() {
            self.model.error = field(data, "warning").into()
        }
    }
}

struct ForegroundCheck {
    event: Value,
    page: Page,
    stamp: (uuid::Uuid, u64),
    ack: mpsc::Receiver<bool>,
}
#[derive(Default)]
pub struct Incoming {
    pub(super) listing: Option<projects::host::Listing>,
    checking: Option<ForegroundCheck>,
    pub removal: Option<String>,
    // Retain only short-lived plans actually shown to a paired client.
    plans: HashMap<String, (cascade_backend::RemovalPlan, f64)>,
    pub starting: HashMap<Page, (Vec<String>, Value)>,
}
impl State {
    pub(crate) fn answer_host(&mut self, key: &str, outcome: Result<Value, String>) {
        let body = match outcome {
            Ok(v) => json!({"key":key,"ok":true,"data":v}),
            Err(e) => json!({"key":key,"ok":false,"error":e}),
        };
        self.issue(api::Request {
            target: Target::Hook,
            method: "POST",
            path: "/api/remote/command-result".into(),
            body,
        })
    }
    pub fn incoming(&mut self, e: Value) {
        let op = field(&e, "op");
        let id = field(&e, "task");
        let key = field(&e, "key");
        let a = &e["args"];
        let page = Page::Task(id.into());
        let known = self.model.library.tasks.iter().any(|t| t.id == id)
            && id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
        if self.model.settings.remote["enabled"] != true
            || self.model.requests.busy
            || self.stopping.is_some()
        {
            return self.answer_host(
                key,
                Err("The host Mac is unavailable or changing another task.".into()),
            );
        }
        #[cfg(target_os = "macos")]
        if op == "browser-frame" && known {
            return self.share_tab(key, id, a);
        }
        let (method, path, body) = match op {
            "folders" => return self.host_folders(key, a),
            "detect" if projects::valid_path(field(a, "path")) => (
                "GET",
                api::query("/api/detect-repo", &[("path", field(a, "path"))]),
                Value::Null,
            ),
            "create-project" => match projects::fields(a) {
                Ok(body) => ("POST", "/api/projects".into(), body),
                Err(err) => return self.answer_host(key, Err(err)),
            },
            "handoff" if known => {
                let from = field(a, "from");
                let to = field(a, "cli");
                let matches = self
                    .model
                    .library
                    .tasks
                    .iter()
                    .any(|t| t.id == id && t.cli == from && t.is_complete());
                if !matches
                    || Agent::alternative(from).is_none_or(|agent| agent.cli() != to)
                    || !self.available_for_agent_input(id, &page)
                    || self.launching.contains_key(&page)
                    || self
                        .model
                        .requests
                        .pending
                        .keys()
                        .any(|r| matches!(r,Read::Launch(task,_) if task==id))
                    || self.shells.get(&page).is_some_and(|sh| sh.disconnected)
                    || self.host.incoming.starting.contains_key(&page)
                    || self.model.work.dirty_file().is_some()
                    || self.model.form.sheet != Sheet::Closed
                {
                    return self.reject_handoff(&e);
                }
                if let Some(sh) = self.shells.get(&page).filter(|sh| sh.ended.is_none()) {
                    let Some(ack) =
                        Agent::for_cli(from).and_then(|agent| sh.check_agent(agent, None))
                    else {
                        return self.reject_handoff(&e);
                    };
                    self.host.incoming.checking = Some(ForegroundCheck {
                        event: e,
                        page,
                        stamp: sh.stamp(),
                        ack,
                    });
                    self.model.requests.busy = true;
                    return;
                }
                self.model.requests.busy = true;
                (
                    "POST",
                    format!("/api/tasks/{id}/continue"),
                    json!({"from":from,"cli":to}),
                )
            }
            "start" if known => ("GET", format!("/api/tasks/{id}/handoff"), Value::Null),
            "removal" | "remove" if known => {
                ("GET", format!("/api/tasks/{id}/removal"), Value::Null)
            }
            "fork" if known => ("POST", format!("/api/tasks/{id}/fork"), json!({})),
            "create"
                if self
                    .model
                    .library
                    .projects
                    .iter()
                    .any(|p| p.info.id == e["project"])
                    && Agent::alternative(field(a, "cli")).is_some() =>
            {
                let title: String = field(a, "prompt")
                    .lines()
                    .next()
                    .unwrap_or_default()
                    .chars()
                    .take(80)
                    .collect();
                (
                    "POST",
                    "/api/sessions".into(),
                    json!({"projectId":e["project"],"branch":a["branch"],"createBranch":true,"base":"","cli":a["cli"],"title":title}),
                )
            }
            "interrupt" | "agent-prompt" | "switch-model" if known => {
                return self.control_agent(key, &page, op, a);
            }
            _ => {
                return self.answer_host(
                    key,
                    Err("This action is unavailable for this task on the host Mac.".into()),
                );
            }
        };
        self.issue(api::Request {
            target: Target::Incoming(e),
            method,
            path,
            body,
        })
    }
    pub fn incoming_result(&mut self, e: Value, result: Result<Value, String>, tx: &mut Tx) {
        let key = field(&e, "key");
        let op = field(&e, "op");
        let id = field(&e, "task");
        if op == "handoff" {
            self.model.requests.busy = false
        }
        let mut v = match result {
            Ok(v) => v,
            Err(err) => return self.answer_host(key, Err(err)),
        };
        if self.model.settings.remote["enabled"] != true || self.model.requests.busy {
            return self.answer_host(
                key,
                Err("The host is no longer available. Check the task list.".into()),
            );
        }
        if op == "detect" {
            return self.answer_host(key, Ok(v));
        }
        if op == "create-project" {
            self.read(Read::Dashboard, false);
            return self.answer_host(key, Ok(v));
        }
        if op == "handoff" {
            let task = serde_json::from_value::<cascade_backend::Session>(v["task"].take()).ok();
            let Some(task) =
                task.filter(|t| t.id == id && t.cli == e["args"]["cli"] && t.is_complete())
            else {
                self.read(Read::Tasks, false);
                return self
                    .answer_host(key, Err("Check the updated task on the host Mac.".into()));
            };
            self.install_agent(task);
            self.shells.remove(&Page::Task(id.into()));
            // Reload the pending handoff without selecting another window or task.
            self.incoming(json!({"key":key,"task":id,"op":"start","switchedTo":e["args"]["cli"]}));
            return;
        }
        if matches!(op, "removal" | "remove") {
            let Ok(preview) = serde_json::from_value::<lifecycle::Preview>(v) else {
                return self.answer_host(key, Err("Invalid removal plan.".into()));
            };
            let plan = preview.plan;
            if plan.id != id || !plan.tasks.contains_key(id) {
                return self.answer_host(key, Err("Removal target changed.".into()));
            }
            let now = tx.clock();
            self.host.incoming.plans.retain(|_, (_, t)| now < *t);
            let ids: Vec<_> = plan.tasks.keys().cloned().collect();
            if op == "removal" {
                let holders: Vec<_> = preview
                    .holders
                    .iter()
                    .map(|h| format!("{} ({})", h.command, h.pid))
                    .collect();
                let answer = json!({"sessions":ids,"removesWorktree":plan.linked.is_some(),"holders":holders,"paneChats":plan.pane_chats.len()});
                self.host
                    .incoming
                    .plans
                    .insert(id.into(), (plan, now + 180.));
                return self.answer_host(key, Ok(answer));
            }
            let mut got: Vec<String> =
                serde_json::from_value(e["args"]["sessions"].clone()).unwrap_or_default();
            got.sort();
            if got != ids
                || self
                    .host
                    .incoming
                    .plans
                    .remove(id)
                    .is_none_or(|(before, _)| before != plan)
                || self.model.work.dirty_file().is_some()
                || self.model.form.sheet != Sheet::Closed
                || self.review_dirty()
            {
                return self.answer_host(
                    key,
                    Err("The removal plan or host window changed. Review the task again.".into()),
                );
            }
            self.host.incoming.removal = Some(key.into());
            self.remove_plan(plan, tx);
            return;
        }
        let task = if op == "start" {
            self.model
                .library
                .tasks
                .iter()
                .find(|t| t.id == id)
                .cloned()
        } else {
            serde_json::from_value(if op == "fork" {
                v["task"].take()
            } else {
                v.clone()
            })
            .ok()
        };
        let Some(task) = task.filter(|t| t.is_complete() && Agent::alternative(&t.cli).is_some())
        else {
            return self.answer_host(key, Err("The agent session is no longer available.".into()));
        };
        if op == "start" && e["switchedTo"].as_str().is_some_and(|cli| task.cli != cli) {
            return self.answer_host(key, Err("The session changed agents again.".into()));
        }
        let page = Page::Task(task.id.clone());
        let data = json!({"task":task.id,"warning":v["warning"]});
        if let Some((keys, _)) = self.host.incoming.starting.get_mut(&page) {
            keys.push(key.into());
            return;
        }
        if self.shells.get(&page).is_some_and(|s| s.pid.is_some()) {
            return self.answer_host(key, Ok(data));
        }
        if self.wake.get().is_none() || self.shells.get(&page).is_some_and(|s| s.ended.is_none()) {
            return self.answer_host(key, Err("The terminal is still starting.".into()));
        }
        let prompt = if op == "create" {
            field(&e["args"], "prompt")
        } else {
            ""
        };
        let handoff = if op == "start" {
            v["prompt"].as_str().map(Into::into)
        } else {
            None
        };
        let cmd = session::launch(&task.worktree, Some(&task), prompt);
        if op != "start" {
            self.model.library.tasks.retain(|t| t.id != task.id);
            self.model.library.tasks.insert(0, task);
            self.read(Read::Tasks, false)
        }
        self.host
            .incoming
            .starting
            .insert(page.clone(), (vec![key.into()], data));
        self.start_terminal(page, cmd, handoff)
    }
    pub fn reject_handoff(&mut self, e: &Value) {
        self.answer_host(field(e,"key"),Err("Could not verify the idle agent on the host. Check the terminal and any drafts before switching.".into()));
    }
    fn settle_foreground(&mut self, tx: &mut Tx) {
        let Some(check) = self.host.incoming.checking.take() else {
            return;
        };
        let verified = match check.ack.try_recv() {
            Err(mpsc::TryRecvError::Empty) => {
                self.host.incoming.checking = Some(check);
                return;
            }
            result => result == Ok(true),
        };
        self.model.requests.busy = false;
        let from = field(&check.event["args"], "from");
        let id = field(&check.event, "task");
        if verified
            && self.model.settings.remote["enabled"] == true
            && self.model.form.sheet == Sheet::Closed
            && self.model.work.dirty_file().is_none()
            && self.available_for_agent_input(id, &check.page)
            && !self.launching.contains_key(&check.page)
            && self
                .model
                .library
                .tasks
                .iter()
                .any(|t| t.id == id && t.cli == from)
            && let Some(shell) = self.shells.get(&check.page)
            && shell.stamp() == check.stamp
            && Agent::for_cli(from).is_some_and(|a| shell.idle_agent(a))
        {
            self.stop_for_peer(check.event, check.page, tx);
        } else {
            self.reject_handoff(&check.event);
        }
    }
    pub fn settle_incoming(&mut self, tx: &mut Tx) {
        self.settle_folder();
        self.check_controls();
        self.settle_foreground(tx);
        if self.host.incoming.starting.is_empty() {
            return;
        }
        for (page, (keys, data)) in std::mem::take(&mut self.host.incoming.starting) {
            match self.shells.get(&page) {
                Some(sh) if sh.pid.is_some() => {
                    for key in keys {
                        self.answer_host(&key, Ok(data.clone()))
                    }
                }
                Some(sh) if sh.ended.is_none() => {
                    self.host.incoming.starting.insert(page, (keys, data));
                }
                _ => {
                    for key in keys {
                        self.answer_host(
                            &key,
                            Err("Could not start this agent on the host.".into()),
                        )
                    }
                }
            }
        }
    }
    pub fn removal_done(&mut self, error: Option<String>) {
        if let Some(key) = self.host.incoming.removal.take() {
            self.answer_host(
                &key,
                match error {
                    Some(e) => Err(e),
                    None => Ok(Value::Null),
                },
            )
        }
    }
}

impl State {
    pub fn shared_tabs(&self, page: &Page) -> Vec<Value> {
        if !self.model.prefs.share_pages {
            return Vec::new();
        }
        self.model
            .browser
            .workspaces
            .get(page)
            .into_iter()
            .flat_map(|w| &w.list)
            .filter(|t| !t.asleep && !t.url.is_empty() && self.web_views.slot(t.id).is_some())
            .map(|t| json!({"id":t.id.to_string(),"title":t.label(),"kind":"page"}))
            .collect()
    }
}
