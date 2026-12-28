//! A peer's identifiers, snapshots and activity are scoped to that Mac. No
//! peer-supplied path is resolved by local Git, the editor or the PTY launcher.
use super::*;
pub mod commands;
mod discovery;
pub mod input;
pub mod projects;
#[cfg(target_os = "macos")]
mod sharing;
pub use commands::Op;
pub use discovery::Nearby;
use std::collections::HashSet;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Part {
    Tasks,
    Projects,
    Chats,
    Status,
    Connect,
}
impl Part {
    const ALL: [Self; 4] = [Self::Tasks, Self::Projects, Self::Chats, Self::Status];
    pub fn request(self, peer: &str) -> (String, Value) {
        let (suffix, body) = match self {
            Self::Tasks => ("tasks", Value::Null),
            Self::Projects => ("projects", Value::Null),
            Self::Status => ("session-status", Value::Null),
            Self::Chats => ("chat/rpc", json!({"method":"chat.listThreads","params":{}})),
            Self::Connect => ("connect", json!({})),
        };
        (format!("/api/remote/peers/{peer}/{suffix}"), body)
    }
}
#[derive(Default)]
pub struct Machine {
    pub library: Library,
    open: Option<(String, Page)>,
    pub status: Value,
    pub errors: HashMap<Part, String>,
    again: HashSet<Part>,
}
impl Machine {
    fn update(&mut self, part: Part, v: Value) -> serde_json::Result<()> {
        match part {
            Part::Tasks => {
                self.library.tasks = serde_json::from_value(v)?;
                self.library.tasks.retain(|t| !t.id.is_empty());
            }
            Part::Projects => {
                self.library.projects = list(&v)
                    .iter()
                    .map(|p| Project {
                        info: cascade_backend::Project {
                            id: field(p, "id").into(),
                            name: field(p, "name").into(),
                            icon: field(p, "icon").into(),
                            ..Default::default()
                        },
                        ..Default::default()
                    })
                    .collect();
            }
            Part::Chats => {
                self.library.chats = serde_json::from_value(v)?;
                self.library.chats.retain(|c| {
                    !field(c, "id").is_empty()
                        && field(c, "worktreePath").is_empty()
                        && field(c, "parentThreadId").is_empty()
                        && c["subagent"] != true
                });
                self.library
                    .chats
                    .sort_by(|a, b| field(b, "createdAt").cmp(field(a, "createdAt")));
            }
            Part::Status => self.status = v,
            Part::Connect => {}
        }
        if matches!(part, Part::Tasks | Part::Status) {
            use sidebar::Status;
            let states = &self.status;
            self.library
                .activity
                .retain(|key, _| matches!(key,Page::Task(id) if states.get(id).is_some()));
            for task in &self.library.tasks {
                let Some(s) = states.get(&task.id) else {
                    continue;
                };
                let status = if s["needsInput"] == true {
                    Status::Waiting
                } else if s["busy"] == true {
                    Status::Working
                } else if s["done"] == true {
                    Status::Done
                } else {
                    Status::Idle
                };
                let activity = self
                    .library
                    .activity
                    .entry(Page::Task(task.id.clone()))
                    .or_default();
                let time = s["active"].as_f64().unwrap_or_default() as i64;
                activity.set(status, time);
                if status == Status::Waiting {
                    activity.ask(field(s, "said"));
                } else if !field(s, "said").is_empty() {
                    activity.message(field(s, "said"), time)
                }
            }
        }
        Ok(())
    }
}
impl Page {
    pub fn peer(&self) -> Option<&str> {
        match self {
            Self::RemoteTask(p, _) | Self::RemoteChat(p, _) => Some(p),
            _ => None,
        }
    }
}
impl Model {
    pub fn peer(&self, id: &str) -> Option<&Value> {
        list(&self.settings.peers).iter().find(|p| p["id"] == id)
    }
    pub fn online(&self, id: &str) -> bool {
        self.peer(id).is_some_and(|p| p["reach"] == "online")
    }
    pub fn remote_task(&self, p: &str, id: &str) -> Option<&cascade_backend::Session> {
        self.macs.get(p)?.library.tasks.iter().find(|t| t.id == id)
    }
    pub fn paired_agent(&self) -> Option<(Agent, &Value)> {
        let Page::RemoteTask(peer, id) = &self.page else {
            return None;
        };
        if !self.online(peer) {
            return None;
        }
        let task = self.remote_task(peer, id)?;
        let status = &self.macs[peer].status[id.as_str()];
        let agent = Agent::for_cli(&task.cli)?;
        if status["live"] != true || status["cli"].as_str().is_some_and(|cli| cli != task.cli) {
            return None;
        }
        Some((agent, status))
    }
    fn relay_identity(&self) -> Option<(Agent, String)> {
        self.paired_agent()
            .map(|(agent, status)| (agent, field(status, "runId").into()))
    }
    pub fn remote_title(&self) -> String {
        let Some(peer) = self.page.peer() else {
            return String::new();
        };
        let name = self
            .peer(peer)
            .map(|p| field(p, "name"))
            .unwrap_or_default();
        let title = match &self.page {
            Page::RemoteTask(p, id) => self.remote_task(p, id).map(|t| t.label()),
            Page::RemoteChat(p, id) => self
                .macs
                .get(p)
                .and_then(|mac| mac.library.chats.iter().find(|c| c["id"] == *id))
                .map(chat_title),
            _ => None,
        };
        format!("{} · {name}", title.unwrap_or_default())
    }
}
impl State {
    pub fn detach_relay(&mut self) {
        self.model
            .requests
            .pending
            .retain(|k, _| !matches!(k, Read::Relay(_)));
        self.remote_terminal = None;
        self.choices = Default::default();
        self.relay_paths = Default::default();
    }
    pub fn connect_relay(&mut self) {
        let attached = self
            .remote_terminal
            .as_ref()
            .is_some_and(|term| term.ended.is_none());
        if attached
            || self
                .model
                .requests
                .pending
                .keys()
                .any(|k| matches!(k, Read::Relay(_)))
        {
            return;
        }
        self.detach_relay();
        if !self.model.work.terminal && self.model.paired_agent().is_none() {
            return;
        }
        #[cfg(target_os = "macos")]
        for side in [false, true] {
            self.read(Read::Relay(side), false)
        }
        #[cfg(not(target_os = "macos"))]
        {
            self.model.error = "This platform does not support the terminal relay.".into()
        }
    }
    pub fn relay_received(&mut self, side: bool, v: Value) {
        let Page::RemoteTask(peer, key) = &self.model.page else {
            return;
        };
        if (!self.model.work.terminal && self.model.paired_agent().is_none())
            || !self.model.online(peer)
        {
            return;
        }
        let path = std::path::PathBuf::from(field(&v, "socket"));
        if !path.is_absolute() || path.extension().is_none_or(|e| e != "sock") {
            self.detach_relay();
            self.model.error = "Invalid terminal relay address.".into();
            return;
        }
        self.relay_paths[side as usize] = Some(path);
        #[cfg(target_os = "macos")]
        if self.relay_paths.iter().all(Option::is_some)
            && let Some(wake) = self.wake.get()
        {
            let paths = std::mem::take(&mut self.relay_paths).map(Option::unwrap);
            self.remote_terminal = Some(session::daemon::remote(paths, key.clone(), wake.clone()));
        }
    }
    pub fn peer_part(&mut self, id: &str, part: Part) {
        let read = Read::Peer(id.into(), part);
        if !self.model.online(id) && part != Part::Connect {
            return;
        }
        let Some(mac) = self.model.macs.get_mut(id) else {
            return;
        };
        if self.model.requests.pending.contains_key(&read) {
            if part != Part::Connect {
                mac.again.insert(part);
            }
        } else {
            self.read(read, false)
        }
    }
    pub fn peer_all(&mut self, id: &str) {
        for part in Part::ALL {
            self.peer_part(id, part)
        }
    }
    pub fn peers_received(&mut self, mut peers: Value, tx: &mut Tx) {
        let Some(rows) = peers.as_array_mut() else {
            return;
        };
        let mut ids = HashSet::new();
        rows.retain(|p| {
            let id = field(p, "id");
            !id.is_empty()
                && id
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
                && ids.insert(id.to_owned())
        });
        let before = self.model.prefs.sidebar.pinned.len();
        self.model
            .prefs
            .sidebar
            .pinned
            .retain(|p| p.peer.as_ref().is_none_or(|id| ids.contains(id)));
        if self.model.prefs.sidebar.pinned.len() != before {
            self.save_preferences()
        }
        let mut online = HashSet::new();
        let mut newly_online = vec![];
        for peer in rows {
            let id = field(peer, "id");
            if peer["reach"] == "online" {
                online.insert(id.to_owned());
                if !self.model.online(id) {
                    newly_online.push(id.to_owned())
                }
            }
            let mac = self.model.macs.entry(id.into()).or_default();
            if peer["reach"] != "online" {
                mac.again.clear();
                mac.open = None;
                mac.library = Library::default();
                mac.status = Value::Null;
                mac.errors.retain(|k, _| *k == Part::Connect);
            } else {
                mac.errors.remove(&Part::Connect);
            }
        }
        if self
            .model
            .form
            .peer
            .as_ref()
            .is_some_and(|d| !online.contains(&d.peer))
        {
            self.model.form = Form::default();
            self.model.error =
                "The paired Mac disconnected. Check its tasks when it reconnects.".into()
        }
        self.model.settings.peers = peers;
        self.model.macs.retain(|id, _| ids.contains(id));
        self.model.requests.pending.retain(|r, _| match r {
            Read::Peer(id, Part::Connect) => ids.contains(id),
            Read::Peer(id, _) => online.contains(id),
            _ => true,
        });
        if self
            .model
            .form
            .target
            .as_ref()
            .and_then(Page::peer)
            .is_some_and(|p| !online.contains(p))
        {
            self.model.form = Form::default();
        }
        if self.model.page.peer().is_some_and(|p| !online.contains(p)) {
            self.leave_peer(tx)
        }
        self.retry_peers();
        for peer in newly_online {
            self.peer_all(&peer)
        }
    }
    fn leave_peer(&mut self, tx: &mut Tx) {
        self.model.requests.pending.remove(&Read::Thread);
        self.detach_relay();
        self.output = Output::default();
        self.chat.set(vec![], true);
        // A peer can disappear behind Settings or during a write. Keep the
        // unrelated sheet, draft and pending write intact when that happens.
        if !self.model.work.draft.text.is_empty() {
            self.model.drafts.insert(
                self.model.page.clone(),
                std::mem::take(&mut self.model.work.draft),
            );
        }
        self.model.page = Page::Dashboard;
        self.model.work = Workspace::default();
        if self.model.form.sheet == Sheet::Closed {
            self.refresh(true)
        }
        self.schedule(tx);
        self.sync_menu();
    }
    pub fn peer_received(
        &mut self,
        id: String,
        part: Part,
        result: Result<Value, String>,
        tx: &mut Tx,
    ) {
        let previous = self.model.relay_identity();
        let Some(mac) = self.model.macs.get_mut(&id) else {
            return;
        };
        let result = result.and_then(|v| mac.update(part, v).map_err(|e| e.to_string()));
        let again = mac.again.remove(&part);
        let mut gone = false;
        match result {
            Err(error) => {
                mac.errors.insert(part, error);
            }
            Ok(()) => {
                mac.errors.remove(&part);
                gone = match &self.model.page {
                    Page::RemoteTask(p, k) if p == &id && part == Part::Tasks => {
                        !mac.library.tasks.iter().any(|t| &t.id == k)
                    }
                    Page::RemoteChat(p, k) if p == &id && part == Part::Chats => {
                        !mac.library.chats.iter().any(|c| c["id"] == *k)
                    }
                    _ => false,
                }
            }
        }
        if part == Part::Tasks
            && !again
            && let Some((key, from)) = mac.open.take()
            && self.model.page == from
            && self.model.form.sheet == Sheet::Closed
            && mac.library.tasks.iter().any(|t| t.id == key)
        {
            self.act(Action::Select(Page::RemoteTask(id.clone(), key)), tx);
            gone = false;
        }
        if part == Part::Status && !again {
            self.viewer_status(&id, tx);
        }
        if gone && !again {
            self.leave_peer(tx)
        } else if !again
            && matches!(part, Part::Tasks | Part::Status)
            && self.model.page.peer() == Some(&id)
            && previous != self.model.relay_identity()
        {
            self.detach_relay();
            self.connect_relay();
        }
        if again {
            self.peer_part(&id, part)
        }
        if part == Part::Connect {
            self.read(Read::Peers, false)
        }
    }
    pub fn peer_event(&mut self, e: &Value) {
        let id = field(e, "peer");
        if !self.model.online(id) {
            return;
        }
        let event = &e["relayed"];
        match field(event, "type") {
            "tasks" | "sync" | "reload" => self.peer_all(id),
            "session-status" => self.peer_part(id, Part::Status),
            "chat-shell" | "chat-removed" => self.peer_part(id, Part::Chats),
            "chat-thread"
                if matches!(&self.model.page,Page::RemoteChat(p,k) if p==id && event["threadId"]==*k)
                    && self.watching() =>
            {
                self.read(Read::Thread, false)
            }
            _ => {}
        }
    }
}

// Serialize reports so an older response can never replace a newer status.
// Only local sessions are advertised, never sessions learned from another Mac.
#[derive(Default)]
pub struct Host {
    discovery: discovery::Discovery,
    pub share_generation: u64,
    #[cfg(target_os = "macos")]
    pub sharing: sharing::Sharing,
    pub incoming: commands::Incoming,
    pub input: input::Inputs,
    pub controls: HashMap<Page, session::models::Control>,
    pub daemon: Option<u32>,
    pub last: Value,
    pub in_flight: bool,
    pub dirty: bool,
}
impl State {
    pub fn invalidate_page_sharing(&mut self) {
        self.host.share_generation = self.host.share_generation.wrapping_add(1);
        #[cfg(target_os = "macos")]
        {
            self.restore_unwatched_zoom(true);
            self.host.sharing = Default::default();
        }
    }
    pub fn report_host(&mut self) {
        use sidebar::Status;
        if self.api.is_none() || self.preview || self.model.settings.remote["enabled"] != true {
            self.host.last = Value::Null;
            self.host.daemon = None;
            return;
        }
        #[cfg(target_os = "macos")]
        if let Some(pid) = self.shells.values().find_map(|sh| sh.service)
            && self.host.daemon != Some(pid)
        {
            self.host.daemon = Some(pid);
            self.issue(api::Request {
                target: Target::HostDaemon,
                method: "POST",
                path: "/api/remote/terminal-daemon".into(),
                body: json!({"socket":session::daemon::socket(&api::data_dir())}),
            });
        }
        if self.host.in_flight {
            self.host.dirty = true;
            return;
        }
        let mut sessions = serde_json::Map::new();
        for task in &self.model.library.tasks {
            let page = Page::Task(task.id.clone());
            let shell = self
                .shells
                .get(&page)
                .filter(|s| s.pid.is_some() && s.ended.is_none());
            let activity = self.model.library.activity.get(&page);
            let status = activity.map_or(Status::Idle, |a| a.status);
            let waiting = status == Status::Waiting
                || self
                    .model
                    .agent_prompt
                    .as_ref()
                    .is_some_and(|p| shell.is_some_and(|sh| p.run == sh.run));
            let busy =
                status == Status::Working || (self.model.page == page && self.model.work.working);
            let agent = Agent::for_cli(&task.cli);
            let idle = !busy
                && !waiting
                && shell
                    .zip(agent)
                    .is_some_and(|(sh, agent)| sh.idle_agent(agent));
            sessions.insert(
                task.id.clone(),
                json!({
                    "tabs":self.shared_tabs(&page),"live":shell.is_some(),"busy":busy,
                    "needsInput":waiting,"asking":waiting,"done":status==Status::Done,
                    "idle":idle,"promptCheck":agent.is_some() && shell.is_some_and(|sh|sh.service.is_some()),"cli":task.cli,"conversation":task.session_id,
                    "runId":shell.map(|s|&s.run),"said":activity.map(|a|a.preview(true)),
                    "active":activity.map(|a|a.last).filter(|t|*t>0)
                }),
            );
        }
        let body = json!({"sessions":sessions});
        if self.host.last == body {
            return;
        }
        self.host.last = body.clone();
        self.host.in_flight = true;
        self.issue(api::Request {
            target: Target::HostStatus,
            method: "POST",
            path: "/api/remote/session-status".into(),
            body,
        });
    }
}
