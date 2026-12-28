//! A worktree may have many chat tabs. Only the visible tab owns a transcript.
//! Requests are retired when its tab, worktree, agent or thread changes.
use super::*;
use std::path::Path;

#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    Provider(Agent),
    Attach(Vec<std::path::PathBuf>),
    Remove(std::path::PathBuf),
    Mention(String),
    Model(String),
    Open(String),
    Send,
    Stop,
    Plan(bool),
    Access(bool),
    Retry,
}
pub struct Draft {
    pub id: String,
    pub bound: bool,
    pub agent: Agent,
    pub model: String,
    pub text: TextEdit,
}
impl Draft {
    pub fn restored(id: String) -> Self {
        Self {
            id,
            bound: true,
            agent: Agent::default(),
            model: String::new(),
            text: TextEdit::default(),
        }
    }
    pub fn new(agent: Agent) -> Self {
        Self {
            id: uuid::Uuid::new_v4().to_string(),
            bound: false,
            agent,
            model: String::new(),
            text: TextEdit::default(),
        }
    }
}
pub fn agent_for(task: &cascade_backend::Session) -> Option<Agent> {
    [Agent::Codex, Agent::Claude]
        .into_iter()
        .find(|a| a.cli() == task.cli)
}
fn agent_of(shell: &Value) -> Option<Agent> {
    [Agent::Codex, Agent::Claude]
        .into_iter()
        .find(|a| a.provider() == field(&shell["modelSelection"], "provider"))
}
fn belongs(shell: &Value, folder: &str) -> bool {
    !folder.is_empty() && Path::new(field(shell, "worktreePath")) == Path::new(folder)
}
impl Model {
    // Either snapshot can arrive first at launch. Resolve only from the
    // current task and shell, never from presentation data saved on disk.
    pub fn refresh_chat_tabs(&mut self) {
        for (page, tabs) in &mut self.browser.workspaces {
            let Page::Task(owner) = page else { continue };
            let Some(task) = self.library.tasks.iter().find(|t| &t.id == owner) else {
                continue;
            };
            for tab in &mut tabs.list {
                let Some(d) = tab.chat.as_mut().filter(|d| d.bound) else {
                    continue;
                };
                let Some(shell) = self
                    .library
                    .chats
                    .iter()
                    .find(|c| c["id"] == d.id && belongs(c, &task.worktree))
                else {
                    tab.title = tr("Chat").into();
                    continue;
                };
                if let Some(agent) = agent_of(shell) {
                    d.agent = agent;
                    d.model = field(&shell["modelSelection"], "model").into();
                    tab.title = chat_title(shell);
                }
            }
        }
    }
    pub fn pane_chat(&self) -> Option<&Draft> {
        self.web()?.chat.as_deref()
    }
    pub fn pane_chat_mut(&mut self) -> Option<&mut Draft> {
        self.web_mut()?.chat.as_deref_mut()
    }
    pub fn pane_shell(&self) -> Option<&Value> {
        let chat = self.pane_chat()?;
        self.library.chats.iter().find(|c| {
            chat.bound
                && c["id"] == chat.id
                && belongs(c, self.folder())
                && agent_of(c) == Some(chat.agent)
        })
    }
    pub fn available_chats(&self) -> Vec<&Value> {
        let Some(task) = self.task() else {
            return vec![];
        };
        let mut chats = self
            .library
            .chats
            .iter()
            .filter(|c| {
                belongs(c, &task.worktree)
                    && !field(c, "id").is_empty()
                    && field(c, "parentThreadId").is_empty()
                    && !self.tabs().is_some_and(|tabs| {
                        tabs.list
                            .iter()
                            .any(|t| t.chat.as_ref().is_some_and(|d| d.bound && c["id"] == d.id))
                    })
            })
            .collect::<Vec<_>>();
        chats.sort_by(|a, b| field(b, "updatedAt").cmp(field(a, "updatedAt")));
        chats
    }
    fn bind(&mut self, id: &str) -> bool {
        let Some(shell) = self.available_chats().into_iter().find(|c| c["id"] == id) else {
            return false;
        };
        let Some(agent) = agent_of(shell) else {
            return false;
        };
        let model = field(&shell["modelSelection"], "model").to_owned();
        let title = chat_title(shell);
        let text = self
            .drafts
            .remove(&Page::Chat(id.into()))
            .unwrap_or_default();
        let Some(tab) = self.web_mut() else {
            return false;
        };
        tab.title = title;
        tab.chat = Some(Box::new(Draft {
            id: id.into(),
            bound: true,
            agent,
            model,
            text,
        }));
        true
    }
}
pub struct Conversation {
    pub view: Chat,
    pub output: Output,
    pub feedback: f64,
    active: Option<(u64, Agent, String)>,
    pub thread: Option<String>,
    pub sequence: u64,
    pub again: bool,
    pub approval: Option<Box<chat_request::Request>>,
    pub working: bool,
    pub models: Vec<String>,
    pub loaded: bool,
}
impl Conversation {
    pub fn new(
        send: mpsc::Sender<Interaction>,
        wake: std::rc::Rc<std::cell::OnceCell<rune::Waker>>,
    ) -> Self {
        let view = Chat::new(Metrics::MAC, move |kind, text| {
            let _ = send.send(Interaction::Pane(kind, text.into()));
            if let Some(wake) = wake.get() {
                wake()
            }
        });
        Self {
            view,
            output: Output::default(),
            feedback: 0.,
            active: None,
            thread: None,
            sequence: 0,
            again: false,
            approval: None,
            working: false,
            models: vec![],
            loaded: false,
        }
    }
    pub fn render(&mut self, fresh: bool) {
        update::render_chat(&mut self.view, &self.output, fresh)
    }
}
pub struct Start {
    tab: u64,
    owner: Page,
    folder: String,
    project: String,
    source: Option<Agent>,
    session: String,
    id: String,
    agent: Agent,
    model: String,
    prompt: String,
}
impl Start {
    fn same_session(&self, m: &Model) -> bool {
        m.task().is_some_and(|t| {
            t.session_id == self.session
                && agent_for(t) == self.source
                && t.project_id == self.project
        })
    }
    fn current(&self, m: &Model) -> bool {
        m.page == self.owner
            && m.folder() == self.folder
            && m.web().is_some_and(|tab| tab.id == self.tab)
            && m.pane_chat().is_some_and(|d| {
                !d.bound && d.id == self.id && d.agent == self.agent && d.model == self.model
            })
    }
}
impl State {
    pub fn sync_pane(&mut self, tx: &mut Tx) {
        #[cfg(target_os = "macos")]
        self.check_web_dialog();
        let m = &self.model;
        let pane = m.web().filter(|t| {
            t.chat.is_some() && !m.inspector_hidden() && m.task().is_some() && self.viewer.is_none()
        });
        if pane.is_none() && self.pane.active.is_none() {
            return;
        }
        let next = pane.and_then(|t| {
            let d = t.chat.as_ref()?;
            let path = m.folder();
            if path.is_empty() || (d.bound && m.pane_shell().is_none()) {
                return None;
            }
            Some((t.id, d.agent, path))
        });
        let thread = next.and_then(|_| m.pane_chat().filter(|c| c.bound).map(|c| c.id.as_str()));
        if next
            == self
                .pane
                .active
                .as_ref()
                .map(|(id, a, path)| (*id, *a, path.as_str()))
            && thread == self.pane.thread.as_deref()
        {
            return;
        }
        let p = &mut self.pane;
        p.active = next.map(|(id, agent, path)| (id, agent, path.into()));
        p.thread = thread.map(str::to_owned);
        p.models.clear();
        p.output = Output::default();
        p.view.set(vec![], true);
        p.sequence = 0;
        p.loaded = false;
        p.again = false;
        p.working = false;
        p.approval = None;
        self.model.requests.pending.remove(&Read::PaneModels);
        self.model.requests.pending.remove(&Read::PaneDetail);
        if p.active.is_some() {
            tx.focus_when_shown("pane-draft", false);
            let bound = p.thread.is_some();
            if self.preview && self.api.is_none() {
                self.pane_models(json!({"models":[{"slug":"GPT-5.5"},{"slug":"GPT-5.4"}]}));
                self.pane.loaded = true;
                return;
            }
            if bound {
                self.read(Read::PaneDetail, false)
            }
            self.read(Read::PaneModels, false)
        }
    }
    pub fn pane_models(&mut self, v: Value) {
        let Some(d) = self.model.pane_chat_mut() else {
            return;
        };
        self.pane.models = list(&v["models"])
            .iter()
            .map(|v| field(v, "slug"))
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .collect();
        if !d.bound && !self.pane.models.contains(&d.model) {
            d.model = self.pane.models.first().cloned().unwrap_or_default()
        }
    }
    pub fn pane_detail(&mut self, v: Value, tx: &mut Tx) {
        if let Some(id) = &self.pane.thread
            && v["thread"]["id"] == *id
            && self.pane.output.read_value(&v)
        {
            let p = &mut self.pane;
            let fresh = !p.loaded;
            p.loaded = true;
            p.sequence = v["snapshotSequence"].as_u64().unwrap_or_default();
            chat_request::Request::refresh(&mut p.approval, &v["thread"]);
            p.working = matches!(
                field(&v["thread"]["session"], "status"),
                "running" | "starting" | "connecting"
            );
            p.render(fresh);
            if fresh {
                tx.scroll_to_bottom_instant("pane-transcript")
            }
            tx.wake_at(tx.clock());
        }
        if std::mem::take(&mut self.pane.again) {
            self.read(Read::PaneDetail, false)
        }
    }
    pub fn pane_command(&mut self, tab: u64, cmd: Command, tx: &mut Tx) {
        use Command::*;
        let m = &self.model;
        if m.inspector_hidden()
            || self.viewer.is_some()
            || m.web().is_none_or(|t| t.id != tab)
            || m.form.sheet != Sheet::Closed
        {
            return;
        }
        let (Some(d), Some(task)) = (m.pane_chat(), m.task()) else {
            return;
        };
        if task.worktree.is_empty() {
            return;
        }
        let key = Page::Chat(d.id.clone());
        let images = m.images.get(&key).map_or(0, Vec::len);
        match cmd {
            Attach(paths) => {
                if !paths.is_empty() {
                    self.model.add_images_for(key.clone(), paths);
                    self.preview_images_for(key, images);
                }
                return;
            }
            Remove(path) => {
                if let Some(images) = self.model.images.get_mut(&key) {
                    images.retain(|i| i.path != path);
                    if images.is_empty() {
                        self.model.images.remove(&key);
                    }
                }
                return;
            }
            Mention(text) => {
                let edit = &mut self.model.pane_chat_mut().unwrap().text;
                if !edit.text.is_empty() && !edit.text.ends_with(char::is_whitespace) {
                    edit.insert(" ");
                }
                edit.insert(&text);
                edit.insert(" ");
                return;
            }
            _ => {}
        }
        if matches!(cmd, Retry) {
            self.pane.active = None;
            self.read(Read::Chats, false);
            return;
        }
        if !d.bound {
            match cmd {
                Provider(agent) if agent != Agent::Shell && agent != d.agent => {
                    let d = self.model.pane_chat_mut().unwrap();
                    d.agent = agent;
                    d.model.clear();
                }
                Model(slug) if self.pane.models.contains(&slug) => {
                    self.model.pane_chat_mut().unwrap().model = slug
                }
                Open(id) if d.text.text.is_empty() && images == 0 => {
                    self.model.bind(&id);
                }
                Send if !d.model.is_empty() && self.pane.models.contains(&d.model) => {
                    let start = Box::new(Start {
                        tab,
                        owner: m.page.clone(),
                        folder: task.worktree.clone(),
                        project: task.project_id.clone(),
                        source: agent_for(task),
                        session: task.session_id.clone(),
                        id: d.id.clone(),
                        agent: d.agent,
                        model: d.model.clone(),
                        prompt: d.text.text.clone(),
                    });
                    if let Some(source) = start.source.filter(|_| !start.session.is_empty()) {
                        let body = json!({"method":"chat.sessionKnowledge","params":{"provider":source.provider(),"worktree":start.folder,"conversationId":start.session}});
                        self.post(Write::PaneSource(start), "/api/chat/rpc", body)
                    } else {
                        self.create_pane(start, "")
                    }
                }
                _ => {}
            }
            return;
        }
        let Some(shell) = m.pane_shell() else {
            return;
        };
        if self.pane.thread.as_ref() != Some(&d.id) {
            return;
        }
        let id = d.id.clone();
        let (kind, mut command) = match cmd {
            Model(slug) if self.pane.models.contains(&slug) => {
                let mut selection = shell["modelSelection"].clone();
                selection["model"] = json!(slug);
                (
                    Write::PaneChanged,
                    json!({"type":"thread.meta.update","modelSelection":selection}),
                )
            }
            Plan(plan) => (
                Write::PaneChanged,
                json!({"type":"thread.interaction-mode.set","interactionMode":if plan{"plan"}else{"default"}}),
            ),
            Access(full) => (
                Write::PaneChanged,
                json!({"type":"thread.runtime-mode.set","runtimeMode":if full{"full-access"}else{"approval-required"}}),
            ),
            Send if self.pane.approval.is_none()
                && self.pane.loaded
                && (!d.text.text.trim().is_empty() || images > 0) =>
            {
                tx.focus_when_shown("pane-draft", false);
                (
                    Write::Send(id.clone(), d.text.text.clone()),
                    update::turn(shell, &d.text.text),
                )
            }
            Stop if self.pane.working => (
                Write::Answer(id.clone()),
                json!({"type":"thread.turn.interrupt","requestedBy":"user"}),
            ),
            _ => return,
        };
        command["threadId"] = json!(id);
        if matches!(kind, Write::Send(..)) && images > 0 {
            self.send_with_images(command)
        } else {
            self.dispatch(kind, command)
        }
    }
    pub fn create_pane(&mut self, start: Box<Start>, conversation: &str) {
        if !start.current(&self.model) || !start.same_session(&self.model) {
            self.model.error =
                "The session changed. Review the draft before starting the chat.".into();
            return;
        }
        let mut command = json!({"type":"thread.create","threadId":start.id,"projectId":start.project,"title":"New thread",
            "modelSelection":{"provider":start.agent.provider(),"model":start.model},
            "runtimeMode":"approval-required","interactionMode":"default","envMode":"local",
            "branch":null,"worktreePath":start.folder,"workingDirectory":start.folder});
        if !conversation.is_empty()
            && let Some(source) = start.source
        {
            command["knowledgeSource"] =
                json!({"provider":source.provider(),"conversationId":conversation});
        }
        self.dispatch(Write::PaneCreated(start), command)
    }
    pub fn created_pane(&mut self, start: Start, tx: &mut Tx) {
        if start.current(&self.model) {
            let d = self.model.pane_chat_mut().unwrap();
            d.bound = true;
            let send = d.text.text == start.prompt
                && start.same_session(&self.model)
                && self.viewer.is_none()
                && (!start.prompt.trim().is_empty()
                    || self
                        .model
                        .images
                        .contains_key(&Page::Chat(start.id.clone())))
                && !self.model.inspector_hidden()
                && self.model.form.sheet == Sheet::Closed;
            // A shell broadcast may precede the create reply. Never duplicate or
            // overwrite a more recent shell with our initial values.
            if !self.model.library.chats.iter().any(|c| c["id"] == start.id) {
                self.model.library.chats.push(json!({"id":start.id,"projectId":start.project,"title":"New thread",
                    "modelSelection":{"provider":start.agent.provider(),"model":start.model},
                    "worktreePath":start.folder,"workingDirectory":start.folder,"runtimeMode":"approval-required","interactionMode":"default"}));
            }
            self.sync_pane(tx);
            if send && let Some(shell) = self.model.pane_shell() {
                let mut cmd = update::turn(shell, &start.prompt);
                cmd["threadId"] = json!(start.id);
                self.send_with_images(cmd)
            }
        }
        self.read(Read::Chats, false)
    }
}
