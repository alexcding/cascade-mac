//! Keep the router, event subscription and runtime lifetime off the window thread.
use super::*;
use cascade_backend::ffi::CascadeBackend;
use std::{path::PathBuf, sync::mpsc, thread};

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Read {
    Search,
    Removal(String),
    Launch(String, String),
    /// Task, CLI, conversation and the handoff its launch waits with.
    Conversation(String, String, String, Option<String>),
    SuggestName(String, String, bool),
    EditorTarget(String),
    Ticket(Feed),
    Dashboard,
    Usage,
    Tray,
    Latest,
    Tasks,
    Chats,
    Config,
    Database,
    Sounds,
    PresetModels(&'static str),
    Tools,
    Forwarders,
    Worktrees,
    Sizes,
    Peers,
    Peer(String, remote::Part),
    Relay(bool),
    Pairing,
    Hooks,
    Remote,
    Clients,
    Profile,
    Automations,
    Catalog,
    Samples,
    Runs,
    RunHistory(String),
    LogCategories,
    Logs,
    Thread,
    Commands(Agent),
    PaneModels,
    PaneDetail,
    Changes,
    Upstreams,
    Warmup(String),
    History,
    OlderHistory,
    Commit,
    Files,
    File,
    Models,
    StartModels(Agent),
    AgentStatus(uuid::Uuid),
    Branches,
    FetchBranches,
    Detect(String, bool),
    Setup(String, String, String),
    CommitStatus,
}

pub enum Write {
    Board(String, Option<String>),
    RenameRemote(String),
    Pipeline(automation::WriteKind),
    Manage(settings::Operation),
    CheckRemoval,
    Remove(Box<cascade_backend::RemovalPlan>, Option<Page>),
    Continue(String, bool),
    Project,
    EditProject,
    DeleteProject(String),
    RenameTask,
    Fork,
    DeleteChat(String),
    Task(Box<session::start::Launch>),
    Chat(String),
    UpdateChat,
    PaneSource(Box<pane::Start>),
    PaneCreated(Box<pane::Start>),
    PaneChanged,
    Upload(Box<composer::Upload>),
    Send(String, String),
    Respond(chat_request::Key),
    Answer(String),
    Save(String, (u64, u64)),
    Commit(bool),
    Push,
    Preview,
    Discard,
    Config(Value),
}

pub enum Target {
    Search(rune::machine::Attempt, cascade_backend::ffi::SearchToken),
    Product(rune::machine::Attempt),
    Frame(viewer::Flight),
    #[cfg(target_os = "macos")]
    Video(viewer::video::Request),
    Voice(rune::machine::Attempt),
    VoiceWake(uuid::Uuid),
    Call(uuid::Uuid),
    ScreenAnswer(uuid::Uuid),
    Hangup,
    Incoming(Value),
    InputWork(Box<remote::input::Work>),
    Spoken(Box<remote::input::Transcription>),
    Completions(Box<remote::input::Completions>),
    HostModels(Box<session::models::ModelRequest>),
    PeerCommand(rune::machine::Attempt),
    HostStatus,
    HostDaemon,
    Scheduled {
        launch: automation::Launch,
        id: String,
        prompt: String,
    },
    Hook,
    Reported(automation::Cleanup),
    Prune(automation::Cleanup),
    Preferences(Box<settings::Preferences>),
    TaskPage(rune::machine::Attempt),
    Suggestions(composer::Composer, rune::machine::Attempt),
    CheckImages(Write, Vec<PathBuf>),
    Review(rune::machine::Attempt, review::Response),
    ReviewChange(rune::machine::Attempt, review::header::Change),
    ReviewAgent {
        visit: rune::machine::Attempt,
        id: String,
        prompt: String,
        launch: automation::Launch,
    },
    Inbox(pulls::Window, rune::machine::Attempt),
    Pin(pulls::Pin),
    Read(Read, rune::machine::Attempt),
    Write(Write),
}

pub struct Request {
    pub target: Target,
    pub method: &'static str,
    pub path: String,
    pub body: Value,
}

pub fn query(path: &str, args: &[(&str, &str)]) -> String {
    format!(
        "{path}?{}",
        url::form_urlencoded::Serializer::new(String::new())
            .extend_pairs(args)
            .finish()
    )
}

pub(super) fn rpc(method: &str, params: Value) -> (String, Value) {
    (
        "/api/chat/rpc".into(),
        json!({"method":method,"params":params}),
    )
}

impl State {
    pub fn read(&mut self, kind: Read, look: bool) {
        use Read::*;
        if self.api.is_none() {
            return;
        }
        if kind == Database {
            if !self.resources_active() || !self.model.connected {
                return;
            }
            if self.model.requests.pending.contains_key(&Database) {
                self.resources.database_pending = true;
                return;
            }
            self.resources.database_due = None;
        }
        if kind == Logs {
            if self.model.requests.pending.contains_key(&Logs) {
                self.model.settings.activity.pending_refresh = true;
                return;
            }
            if !self.model.requests.pending.contains_key(&LogCategories) {
                self.read(LogCategories, false);
            }
        }
        if kind == Changes && self.model.work.history.detail.take().is_some() {
            // The page is shared, and it is still drawing a commit.
            self.diff.clear();
        }
        let root = self.model.folder();
        let get = |path: &str| (path.to_owned(), Value::Null);
        let local = |path: &str| get(&query(path, &[("path", root)]));
        let (path, body) = match kind {
            Ticket(feed) => {
                return self.ticket(feed, if look { Reason::Look } else { Reason::Echo });
            }
            Tray => get(if look {
                "/api/prs/tray?look=1"
            } else {
                "/api/prs/tray"
            }),
            Usage => get("/api/usage"),
            Dashboard => get(if look {
                "/api/dashboard?look=1"
            } else {
                "/api/dashboard"
            }),
            Profile => get(if look {
                "/api/github/profile?look=1"
            } else {
                "/api/github/profile"
            }),
            Latest => {
                let Some(body) = self.model.library.latest_request() else {
                    return;
                };
                ("/api/latest".into(), body)
            }
            Search => {
                let q = self.model.form.name.text.trim();
                if q.is_empty() || self.model.form.sheet != Sheet::Search {
                    return;
                }
                ("/api/search".into(), self.model.library.search_request(q))
            }
            Removal(ref id) => get(&format!("/api/tasks/{id}/removal")),
            SuggestName(ref id, ..) => (format!("/api/tasks/{id}/name"), json!({})),
            EditorTarget(ref id) => {
                let Some(task) = self.model.task().filter(|task| task.id == *id) else {
                    return;
                };
                let Some(project) = self.model.task_project() else {
                    return;
                };
                get(&query(
                    "/api/launch-target",
                    &[
                        ("path", &task.worktree),
                        ("rel", &project.ide_target),
                        ("kind", if project.ide == "xcode" { "xcode" } else { "" }),
                    ],
                ))
            }
            Upstreams => get("/api/upstreams"),
            Warmup(_) => return self.warm_ide(),
            Conversation(_, ref cli, ref id, _) => {
                get(&query("/api/agent/conversation", &[("cli", cli), ("id", id)]))
            }
            Launch(ref id, _) => get(&format!("/api/tasks/{id}/handoff")),
            Tasks => get("/api/tasks"),
            Config => get("/api/config"),
            Database => get("/api/db"),
            Sounds => get("/api/sounds"),
            Tools => get("/api/cli-tools"),
            Forwarders => get("/api/automations/settings"),
            Sizes => {
                let paths: Vec<_> = list(&self.model.settings.worktrees)
                    .iter()
                    .filter(|w| self.model.unused(w))
                    .map(|w| field(w, "path"))
                    .collect();
                if paths.is_empty() {
                    return;
                }
                ("/api/worktrees/shared/sizes".into(), json!({"paths":paths}))
            }
            Hooks => get("/api/agent-hooks"),
            Relay(_) => {
                let Page::RemoteTask(p, _) = &self.model.page else {
                    return;
                };
                if !self.model.online(p)
                    || (!self.model.work.terminal && self.model.paired_agent().is_none())
                {
                    return;
                }
                (format!("/api/remote/peers/{p}/terminal"), json!({}))
            }
            Peer(ref p, part) => {
                if self.model.peer(p).is_none() {
                    return;
                }
                let (path, mut body) = part.request(p);
                if part == remote::Part::Connect
                    && self.model.in_settings(Section::Remote)
                    && let Some(mac) = self.model.settings.nearby.iter().find(|mac| mac.id == *p)
                {
                    body["address"] = json!(mac.address);
                }
                (path, body)
            }
            Peers => get("/api/remote/peers"),
            Pairing => get("/api/remote/pairing"),
            Worktrees => get("/api/worktrees/shared"),
            Remote => get("/api/remote"),
            Clients => get("/api/remote/clients"),
            Catalog => get("/api/automations/catalog"),
            Samples => {
                let Some(d) = &self.model.automation.draft else {
                    return;
                };
                get(&d.sample_url())
            }
            Automations => get("/api/automations"),
            Runs => get("/api/automations/runs"),
            RunHistory(ref id) => get(&query("/api/automations/runs", &[("automation", id)])),
            LogCategories => get("/api/logs/categories"),
            Logs => get(&self.model.settings.activity.path()),
            Chats => rpc("chat.listThreads", json!({})),
            CommitStatus => local("/api/diff"),
            Detect(..) | Setup(..) if self.model.form.peer.is_some() => return,
            Setup(ref path, ref rel, _) => {
                get(&query("/api/git/tracked", &[("path", path), ("rel", rel)]))
            }
            Detect(ref path, _) => get(&query("/api/detect-repo", &[("path", path)])),
            Branches | FetchBranches => {
                let Some(p) = self
                    .model
                    .library
                    .projects
                    .iter()
                    .find(|p| p.info.id == self.model.form.project)
                else {
                    return;
                };
                if p.info.workspace.is_empty() {
                    return;
                }
                let mut args = vec![("path", p.info.workspace.as_str())];
                if kind == FetchBranches {
                    args.push(("fetch", "1"))
                }
                get(&query("/api/git/refs", &args))
            }
            PaneModels => {
                let Some(chat) = self.model.pane_chat() else {
                    return;
                };
                rpc(
                    "provider.listModels",
                    json!({"provider":chat.agent.provider(),"cwd":self.model.folder()}),
                )
            }
            PaneDetail => {
                let Some(id) = self.pane.thread.as_deref() else {
                    return;
                };
                if self.model.requests.pending.contains_key(&PaneDetail) {
                    self.pane.again = true;
                    return;
                }
                rpc(
                    "orchestration.getThreadDetailSnapshot",
                    json!({"threadId":id,"sinceSequence":self.pane.sequence}),
                )
            }
            PresetModels(provider) => rpc("provider.listModels", json!({"provider":provider})),
            StartModels(agent) => get(&query("/api/agent/catalog", &[("cli", agent.cli())])),
            AgentStatus(_) => {
                let Some(task) = self.model.task() else {
                    return;
                };
                get(&query(
                    "/api/agent/status",
                    &[("cli", &task.cli), ("task", &task.id), ("worktree", root)],
                ))
            }
            Models if self.model.form.sheet == Sheet::PickModel && self.model.task().is_some() => {
                let Some(recipient) = self.model_recipient() else {
                    self.model.error = "Wait for the agent’s prompt or open Terminal.".into();
                    return;
                };
                let path = query("/api/agent/catalog", &[("cli", recipient.agent.cli())]);
                self.model.form.model_target = Some(recipient);
                if let Some(current) = &self.shells[&self.model.page].selected_model {
                    self.model.form.model = TextEdit::new(current.slug.clone());
                    self.model.form.picker_selection = Some(current.clone());
                }
                get(&path)
            }
            Models => rpc(
                "provider.listModels",
                json!({"provider":if self.model.form.sheet==Sheet::PickModel{
                    self.model.thread().map(|c|field(&c["modelSelection"],"provider")).unwrap_or_default()
                } else {self.model.form.agent.provider()}}),
            ),
            Thread => {
                if self.model.requests.pending.contains_key(&Thread) {
                    self.model.work.again = true;
                    return;
                }
                match &self.model.page {
                    Page::RemoteTask(p, id)
                        if self.model.online(p)
                            && self
                                .model
                                .remote_task(p, id)
                                .is_some_and(|t| !t.cli.is_empty()) =>
                    {
                        get(&query(
                            &format!("/api/remote/peers/{p}/session-transcript"),
                            &[
                                ("task", id),
                                ("format", "thread"),
                                ("since", &self.model.work.revision),
                            ],
                        ))
                    }
                    Page::RemoteChat(p, id) if self.model.online(p) => (
                        format!("/api/remote/peers/{p}/chat/rpc"),
                        json!({"method":"orchestration.getThreadDetailSnapshot","params":{"threadId":id,"sinceSequence":self.model.work.sequence}}),
                    ),
                    Page::Chat(id) => rpc(
                        "orchestration.getThreadDetailSnapshot",
                        json!({"threadId":id,"sinceSequence":self.model.work.sequence}),
                    ),
                    Page::Task(_) => {
                        let Some(t) = self.model.task().filter(|t| !t.cli.is_empty()) else {
                            return;
                        };
                        get(&query(
                            "/api/agent/transcript",
                            &[
                                ("cli", &t.cli),
                                ("worktree", &t.worktree),
                                ("session", &t.session_id),
                                ("format", "thread"),
                                ("since", &self.model.work.revision),
                            ],
                        ))
                    }
                    _ => return,
                }
            }
            Commands(agent) => get(&query(
                "/api/agent/commands",
                &[("cli", agent.cli()), ("worktree", root)],
            )),
            Changes => local("/api/diff"),
            History | OlderHistory => {
                let (ahead, skip) = self.model.work.history.query(kind == OlderHistory);
                get(&query(
                    "/api/git/log",
                    &[
                        ("path", root),
                        ("limit", &documents::history::PAGE.to_string()),
                        ("skip", &skip.to_string()),
                        ("aheadOnly", if ahead { "1" } else { "0" }),
                        ("base", if ahead { self.model.history_base() } else { "" }),
                        ("ref", if ahead { "" } else { "HEAD" }),
                    ],
                ))
            }
            Commit => get(&query(
                "/api/git/show",
                &[("path", root), ("sha", &self.model.work.history.selected)],
            )),
            Files => get(&query("/api/files", &[("path", root), ("all", "1")])),
            File => get(&query(
                "/api/file",
                &[("path", &self.absolute(&self.model.work.doc.filename))],
            )),
        };
        self.start_read(kind, path, body)
    }
    pub fn start_read(&mut self, kind: Read, path: String, body: Value) {
        let serial = self.model.requests.begin(kind.clone());
        let target = if kind == Read::Search {
            let token = cascade_backend::ffi::SearchToken::new();
            self.model.form.search_guard = Some(token.clone().drop_guard());
            Target::Search(serial, token)
        } else {
            Target::Read(kind, serial)
        };
        self.issue(Request {
            target,
            method: if body.is_null() { "GET" } else { "POST" },
            path,
            body,
        });
    }
    pub fn dispatch(&mut self, action: Write, mut command: Value) {
        command["commandId"] = json!(uuid::Uuid::new_v4().to_string());
        command["createdAt"] =
            json!(chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true));
        let (path, body) = rpc("orchestration.dispatchCommand", json!({"command":command}));
        self.post(action, &path, body)
    }
    pub fn post(&mut self, action: Write, path: &str, body: Value) {
        if self.model.requests.busy {
            return;
        }
        self.model.requests.busy = true;
        self.model.error.clear();
        self.issue(Request {
            method: match action {
                Write::EditProject | Write::Save(..) => "PUT",
                Write::DeleteProject(_) => "DELETE",
                Write::RenameTask => "PATCH",
                Write::CheckRemoval => "GET",
                Write::Pipeline(
                    automation::WriteKind::Update
                    | automation::WriteKind::Mode
                    | automation::WriteKind::Resume,
                ) => "PUT",
                Write::Pipeline(automation::WriteKind::Delete(_)) => "DELETE",
                Write::Manage(ref op) if op.delete() => "DELETE",
                _ => "POST",
            },
            target: if matches!(action, Write::Chat(_) | Write::Task(_))
                && !self.model.form.start_images().is_empty()
            {
                Target::CheckImages(
                    action,
                    self.model
                        .form
                        .start_images()
                        .iter()
                        .map(|image| image.path.clone())
                        .collect(),
                )
            } else {
                Target::Write(action)
            },
            path: path.into(),
            body,
        });
    }
    pub fn issue(&mut self, req: Request) {
        if !self
            .api
            .as_ref()
            .is_some_and(|api| api.sender.send(req).is_ok())
        {
            self.model.requests.busy = false;
            self.model.error = "The backend is offline.".into()
        }
    }
}

pub fn data_dir() -> PathBuf {
    std::env::var_os("CASCADE_DATA_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            #[cfg(target_os = "macos")]
            let base = std::env::home_dir()
                .expect("home directory")
                .join("Library/Application Support");
            #[cfg(windows)]
            let base =
                PathBuf::from(std::env::var_os("LOCALAPPDATA").expect("local application data"));
            #[cfg(not(any(windows, target_os = "macos")))]
            let base = std::env::var_os("XDG_DATA_HOME")
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
                .unwrap_or_else(|| {
                    std::env::home_dir()
                        .expect("home directory")
                        .join(".local/share")
                });
            base.join("Cascade Rune")
        })
}

/// Apart from the Mac app's, whose database this one does not share.
pub const WORKTREES: &str = "~/.cascade/rune-worktrees";

pub struct Client {
    sender: mpsc::Sender<Request>,
    worker: thread::JoinHandle<()>,
}

impl Client {
    pub fn start(window: rune::AppHandle<State>) -> Self {
        let (sender, requests) = mpsc::channel::<Request>();
        let worker = thread::spawn(move || {
            let dir = data_dir();
            let first_launch =
                !dir.join("cascade.db").exists() && !dir.join("preferences.json").exists();
            cascade_backend::set_default_root(WORKTREES);
            let backend = match CascadeBackend::open(dir.clone()) {
                Ok(b) => b,
                Err(e) => {
                    window.update(move |s, _| s.model.error = format!("{e:#}"));
                    return;
                }
            };
            let mut input = remote::input::Worker::default();
            remote::input::register(&backend, window.clone());
            let events = window.clone();
            backend.listen(move |e| events.update_if(move |s, tx| s.event(e, tx)));
            #[cfg(target_os = "macos")]
            let recovered = session::daemon::existing(&data_dir());
            window.update(move |s, tx| {
                #[cfg(target_os = "macos")]
                session::daemon::restore(s, recovered);
                s.model.connected = true;
                if s.model.in_settings(Section::Remote) {
                    s.follow_discovery();
                }
                if s.resources_active() {
                    s.attend_resources(tx);
                }
                s.change_icons(file_icons::Command::Prepare);
                if first_launch
                    && s.model.form.sheet == Sheet::Closed
                    && s.model.page == Page::Dashboard
                    && s.menu_handle.is_some()
                {
                    s.act(Action::Show(Sheet::Welcome), tx)
                }
                s.read(Read::Peers, false);
                s.read(Read::Remote, false);
                s.reload(true);
                s.schedule(tx);
                tx.instant();
            });
            for mut request in requests {
                let out = window.clone();
                if let Target::InputWork(job) = request.target {
                    job.run(&mut input, out);
                    continue;
                }
                if let Target::CheckImages(action, paths) = request.target {
                    if let Err(e) = composer::check_images(&paths) {
                        out.update_if(move |s, tx| {
                            s.reply(Target::Write(action), Err(e.to_string()), tx)
                        });
                        continue;
                    }
                    request.target = Target::Write(action);
                }
                #[cfg(target_os = "macos")]
                if let Target::Video(r) = request.target {
                    r.start(&backend, out);
                    continue;
                }
                if let Target::Preferences(snapshot) = request.target {
                    let result = snapshot.save(&dir);
                    out.update_if(move |s, _| s.preferences_saved(result));
                    continue;
                }
                if let Target::Prune(r) = request.target {
                    #[cfg(target_os = "macos")]
                    backend.prune_runs(r.automation, r.current, r.candidates, move |task| {
                        if !session::daemon::unused(&task) {
                            return false;
                        }
                        let (tx, rx) = mpsc::channel();
                        out.update_if(move |s, _| {
                            let _ = tx.send(s.unused_run(&task));
                            false
                        });
                        rx.recv_timeout(std::time::Duration::from_secs(2))
                            .unwrap_or(false)
                    });
                    #[cfg(not(target_os = "macos"))]
                    let _ = r;
                    continue;
                }
                let is_rpc = request.path.ends_with("/chat/rpc");
                let bytes = if let Target::Write(Write::Upload(ref upload)) = request.target {
                    match upload.encode() {
                        Ok(body) => body,
                        Err(e) => {
                            out.update_if(move |s, tx| {
                                s.reply(request.target, Err(e.to_string()), tx)
                            });
                            continue;
                        }
                    }
                } else if request.body.is_null() {
                    vec![]
                } else {
                    request.body.to_string().into_bytes()
                };
                if let Target::Search(attempt, token) = request.target {
                    if !token.is_cancelled() {
                        backend.search(bytes, token, move |status, bytes| {
                            if status != 499 {
                                let result = decode(status, &bytes, false);
                                out.update_if(move |s, tx| {
                                    s.reply(Target::Read(Read::Search, attempt), result, tx)
                                });
                            }
                        })
                    }
                    continue;
                }
                backend.request(request.method, request.path, bytes, move |status, bytes| {
                    if let Target::Inbox(window, id) = request.target {
                        let result = pulls::decode(status, &bytes);
                        out.update_if(move |s, _| s.inbox_received(window, id, result));
                        return;
                    }
                    let result = decode(status, &bytes, is_rpc);
                    match request.target {
                        Target::Read(Read::Commit, attempt) => {
                            let result = result.and_then(documents::history::parse);
                            out.update_if(move |s, tx| s.receive_commit(attempt, result, tx))
                        }
                        Target::Read(kind @ Read::Changes, attempt) => {
                            let result = result.and_then(documents::changes::parse);
                            out.update_if(move |s, tx| s.receive_diff(kind, attempt, result, tx))
                        }
                        Target::Read(Read::Files, attempt) => {
                            // The router callback is off the UI thread. Build the folder
                            // index here before handing the listing to the window.
                            let files = result.and_then(|v| {
                                documents::outline::Listing::decode(v).map_err(|e| e.to_string())
                            });
                            out.update_if(move |s, tx| s.receive_files(attempt, files, tx))
                        }
                        Target::Frame(r) => {
                            let frame = result.and_then(|v| r.decode(v));
                            out.update_if(move |s, tx| s.frame_ready(r, frame, tx))
                        }
                        target => out.update_if(move |s, tx| s.reply(target, result, tx)),
                    }
                });
            }
            backend.shutdown();
        });
        Self { sender, worker }
    }
    pub fn save_preferences(&self, prefs: &settings::Preferences) -> bool {
        self.sender
            .send(Request {
                target: Target::Preferences(Box::new(prefs.clone())),
                path: String::new(),
                method: "",
                body: Value::Null,
            })
            .is_ok()
    }
    pub fn stop(self) {
        drop(self.sender);
        let _ = self.worker.join();
    }
}

pub(super) fn decode(status: i32, bytes: &[u8], rpc: bool) -> Result<Value, String> {
    if status == 204 {
        return Ok(Value::Null);
    }
    let mut v: Value =
        serde_json::from_slice(bytes).map_err(|_| String::from_utf8_lossy(bytes).to_string())?;
    if !(200..300).contains(&status) || rpc && !v["error"].is_null() {
        return Err(v["error"]["message"]
            .as_str()
            .or(v["error"].as_str())
            .unwrap_or("Request failed")
            .to_string());
    }
    Ok(if rpc { v["result"].take() } else { v })
}

#[cfg(test)]
pub fn test_client() -> (Client, mpsc::Receiver<Request>) {
    let (sender, rx) = mpsc::channel();
    (
        Client {
            sender,
            worker: thread::spawn(|| {}),
        },
        rx,
    )
}
