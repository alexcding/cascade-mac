//! A PTY per opened session, independent of which page is mounted.
use super::*;
use portable_pty::{CommandBuilder, PtySize, native_pty_system};
use rune::{Key, KeyEvent};
use std::{
    io::{Read as _, Write as _},
    thread,
};

mod agent;
pub(crate) use agent::{Delivery, asking, draft_stamp};
pub mod choices;
pub mod context;
#[cfg(target_os = "macos")]
pub mod daemon;
pub mod models;
pub mod prompt;
#[cfg(test)]
mod scrollback_tests;
#[cfg(not(windows))]
mod equip;
pub mod start;

const HISTORY_ROWS: usize = 5_000;

enum AgentInput {
    Verify,
    Submit(String, &'static str),
    Keys(Vec<u8>),
}
enum Input {
    #[cfg(target_os = "macos")]
    CheckAgent {
        agent: Agent,
        pid: u32,
        action: AgentInput,
        ack: mpsc::Sender<bool>,
    },
    Keys(Vec<u8>),
    Resize(PtySize),
    Stop,
    #[cfg(target_os = "macos")]
    Detach,
}
enum Output {
    Started(u32),
    #[cfg(target_os = "macos")]
    Lost(String),
    #[cfg(target_os = "macos")]
    RemoteReady(String, Option<PeerAgent>),
    #[cfg(target_os = "macos")]
    Remote {
        rows: u16,
        cols: u16,
        bytes: Vec<u8>,
    },
    #[cfg(target_os = "macos")]
    Attached {
        recovered: bool,
        id: String,
        pid: u32,
        service: u32,
        rows: u16,
        cols: u16,
        bytes: Vec<u8>,
    },
    Bytes(Vec<u8>),
    Exit(String),
}

// A remote process identifier is only meaningful on its own host. Never
// put one in Terminal.pid or service, which refer to local processes.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PeerAgent {
    pub agent: Agent,
    pub group: u32,
    pub login: bool,
}

pub struct Terminal {
    // Each PTY is a distinct layout and input target, even in a reused tab.
    pub mount: uuid::Uuid,
    input_revision: u64,
    screen_revision: u64,
    pub(crate) delivery: Option<Delivery>,
    pub peer_agent: Option<PeerAgent>,
    // Agents may read pasted paths after Return. Keep only the temporary
    // files, not the decoded previews, for the life of this terminal.
    sent_files: Vec<tempfile::TempPath>,
    pub(crate) shared_files: Vec<std::sync::Arc<tempfile::TempDir>>,
    // A scheduled fresh start in a stopped worktree keeps its prior
    // conversation until this exact launch reports a replacement.
    pub(super) replacing: Option<String>,
    pub selected_model: Option<menu::Preset>,
    pub pid: Option<u32>,
    pub service: Option<u32>,
    pub disconnected: bool,
    pub recovered: bool,
    pub(super) run: String,
    worker: Option<thread::JoinHandle<()>>,
    input: mpsc::Sender<Input>,
    output: mpsc::Receiver<Output>,
    pub parser: vt100::Parser,
    pub ended: Option<String>,
}
impl State {
    /// Opening a session is enough to have its terminal. One that ended stays as it ended, with
    /// its last lines, until Start is pressed.
    pub fn open_shell(&mut self) {
        let page = &self.model.page;
        let page_starts = matches!(page, Page::Task(_)) && self.model.work.terminal;
        if page_starts
            && !self.creating
            && !self.preview
            && self.wake.get().is_some()
            && !self.shells.contains_key(page)
            && !self.launching.contains_key(page)
            && !self.host.incoming.starting.contains_key(page)
        {
            self.launch_existing()
        }
    }
    fn running(&self) -> bool {
        let shell = self.shells.get(&self.model.page);
        shell.is_some_and(|s| s.ended.is_none())
    }
    pub fn launch_existing(&mut self) {
        if let Some(task) = self.model.task().filter(|t| !t.cli.is_empty()) {
            let launch = Read::Launch(task.id.clone(), task.cli.clone());
            if !self.model.requests.pending.contains_key(&launch) {
                self.read(launch, false)
            }
        } else {
            self.spawn_session(None, None)
        }
    }
    pub fn retain_launch_images(&mut self, page: &Page, images: Vec<composer::Image>) {
        if let Some(terminal) = self.shells.get_mut(page) {
            terminal
                .sent_files
                .extend(images.into_iter().filter_map(|image| image.clipboard));
        }
    }
    pub fn spawn_session(
        &mut self,
        launch: Option<&start::Launch>,
        handoff: Option<std::path::PathBuf>,
    ) {
        if !self.model.connected || self.model.folder().is_empty() {
            return;
        }
        self.spawn_named(launch, handoff, false)
    }
    /// `unused`: the saved conversation was never written, so its id names a new one.
    fn spawn_named(
        &mut self,
        launch: Option<&start::Launch>,
        handoff: Option<std::path::PathBuf>,
        unused: bool,
    ) {
        let page = self.model.page.clone();
        if self.running() {
            return;
        }
        let mut task = self.model.task().cloned();
        let mut named = unused;
        // Claude takes the id a conversation will have, so it can be resumed
        // whether or not its hooks are installed. Codex names its own.
        let reserve = task.as_mut().filter(|t| {
            t.cli == Agent::Claude.cli() && t.session_id.is_empty() && t.fork_from.is_empty()
        });
        if let Some(task) = reserve {
            task.session_id = uuid::Uuid::new_v4().to_string();
            named = true;
            self.issue(api::Request {
                method: "PATCH",
                path: format!("/api/tasks/{}", task.id),
                body: json!({"sessionId":task.session_id}),
                target: Target::Hook,
            });
            let (id, session) = (task.id.clone(), task.session_id.clone());
            if let Some(t) = self.model.library.tasks.iter_mut().find(|t| t.id == id) {
                t.session_id = session
            }
        }
        let cmd = launch_terminal(
            self.model.folder(),
            task.as_ref(),
            launch,
            self.model.prefs.codex_yolo,
            named,
        );
        self.start_terminal(page, cmd, handoff)
    }
    /// Starts the page's agent once its handoff is known. A conversation the CLI
    /// no longer has, or never wrote, cannot be resumed or forked, so that is asked first.
    pub fn launch_with(&mut self, handoff: Option<String>) {
        let Some(task) = self.model.task().filter(|_| !self.running()) else {
            return;
        };
        let claude = task.cli == Agent::Claude.cli();
        let conversation = if !task.session_id.is_empty() {
            claude.then(|| task.session_id.clone())
        } else if task.fork_from.is_empty() {
            None
        } else if claude {
            // A Claude fork's source is its transcript, named by the conversation.
            std::path::Path::new(&task.fork_from)
                .file_stem()
                .and_then(|s| s.to_str())
                .map(Into::into)
        } else {
            Some(task.fork_from.clone())
        };
        match conversation {
            Some(id) => self.read(
                Read::Conversation(task.id.clone(), task.cli.clone(), id, handoff),
                false,
            ),
            None => self.spawn_session(None, handoff.map(Into::into)),
        }
    }
    pub fn conversation_checked(
        &mut self,
        task: &str,
        cli: &str,
        handoff: Option<String>,
        exists: bool,
    ) {
        let current = self.model.task().filter(|t| t.id == task && t.cli == cli);
        let Some(current) = current.filter(|_| !self.model.requests.busy && !self.running()) else {
            return;
        };
        let forking = current.session_id.is_empty();
        if !exists && forking {
            // Every launch would fail on a source that is gone. Start afresh.
            self.issue(api::Request {
                method: "PATCH",
                path: format!("/api/tasks/{task}"),
                body: json!({"forkFrom":""}),
                target: Target::Hook,
            });
            if let Some(t) = self.model.library.tasks.iter_mut().find(|t| t.id == task) {
                t.fork_from.clear()
            }
        }
        self.spawn_named(None, handoff.map(Into::into), !exists && !forking)
    }
    pub fn start_terminal(
        &mut self,
        page: Page,
        #[cfg_attr(windows, allow(unused_mut))] mut cmd: CommandBuilder,
        handoff: Option<std::path::PathBuf>,
    ) {
        #[cfg(not(windows))]
        if let Page::Task(id) = &page {
            equip::equip(&mut cmd, id)
        }
        #[cfg(target_os = "macos")]
        if !self.model.prefs.local_pty || self.shells.get(&page).is_some_and(|t| t.disconnected) {
            let shell = daemon::spawn(
                &page,
                cmd,
                self.wake.get().expect("window setup").clone(),
                handoff,
            );
            self.shells.insert(page, shell);
            return;
        }
        self.shells.insert(
            page,
            Terminal::spawn(cmd, self.wake.get().expect("window setup").clone(), handoff),
        );
    }
    /// A hidden chat must never leave an installed hook waiting.
    pub fn hook(&mut self, e: &Value) {
        if field(e, "runId").is_empty() {
            return;
        }
        // A first hook can beat the terminal attach or the task list on startup.
        let pass_unknown = |s: &mut Self| {
            if e["type"] == "agent-permission" && !field(e, "id").is_empty() {
                s.send_permission(json!({"id":e["id"],"decision":"pass"}))
            }
        };
        let done = e["type"] == "agent-permission-done";
        if self.model.agent_prompt.as_ref().is_some_and(|p| {
            p.run == e["runId"]
                && ((done && p.id == e["id"])
                    || matches!(field(e, "type"), "agent-turn-start" | "agent-turn-done"))
        }) {
            self.model.agent_prompt = None;
        }
        let Some((Page::Task(id), sh)) = self
            .shells
            .iter_mut()
            .find(|(_, sh)| sh.run == field(e, "runId") && sh.ended.is_none())
        else {
            pass_unknown(self);
            return;
        };
        let Some(task) = self
            .model
            .library
            .tasks
            .iter()
            .find(|t| &t.id == id && (done || t.cli == field(e, "cli")))
        else {
            pass_unknown(self);
            return;
        };
        use sidebar::Status;
        let id = &task.id;
        let page = Page::Task(id.clone());
        let status = match field(e, "type") {
            "agent-turn-start" | "agent-permission-done" => Some(Status::Working),
            "agent-permission" => Some(Status::Waiting),
            "agent-turn-done" => Some(if page == self.model.page {
                Status::Idle
            } else {
                Status::Done
            }),
            _ => None,
        };
        if let Some(status) = status {
            // A permission or turn can start and end in a single event
            // drain. Invalidate outstanding model input even in that case.
            sh.input_revision = sh.input_revision.wrapping_add(1);
            if e["type"] == "agent-turn-done" {
                self.model
                    .requests
                    .pending
                    .remove(&Read::AgentStatus(sh.mount));
                sh.selected_model = None;
            }
            let a = self.model.library.activity.entry(page.clone()).or_default();
            let now = sidebar::now();
            if e["type"] == "agent-turn-start" {
                a.begin_turn(now);
                self.model.library.wanted.insert(page.clone());
            } else {
                a.set(status, now);
            }
            if status == Status::Waiting {
                a.ask(&prompt::summary(&e["request"]));
            }
            if field(e, "type") == "agent-turn-done" {
                if field(e, "message").is_empty() {
                    self.model.library.wanted.insert(page);
                } else {
                    a.message(field(e, "message"), now)
                }
            }
        }
        let fresh = e["type"] == "agent-session"
            && !sh.recovered
            && !field(e, "sessionId").is_empty()
            && task.session_id != e["sessionId"]
            && sh.replacing.as_ref() == Some(&task.session_id);
        if fresh {
            sh.replacing = None;
        }
        let (method, path, body) = match field(e, "type") {
            "agent-permission"
                if self.model.agent_prompt.is_none()
                    && let Some(prompt) = prompt::Prompt::from_event(e, Page::Task(id.clone()))
                    && self.request_visible(&prompt) =>
            {
                self.model.agent_prompt = Some(prompt);
                return;
            }
            "agent-permission" => (
                "POST",
                "/api/agent/permission".into(),
                json!({"id":e["id"],"decision":"pass"}),
            ),
            "agent-session"
                if !field(e, "sessionId").is_empty()
                    && task.session_id != e["sessionId"]
                    && (task.session_id.is_empty() || e["source"] == "clear" || fresh) =>
            {
                (
                    "PATCH",
                    format!("/api/tasks/{id}"),
                    json!({"sessionId":e["sessionId"],"forkFrom":""}),
                )
            }
            _ => return,
        };
        self.issue(api::Request {
            method,
            path,
            body,
            target: Target::Hook,
        })
    }
    pub fn terminal_for(&mut self, pane: Option<u64>) -> Option<&mut Terminal> {
        if let Some(id) = pane {
            if !self.model.web().is_some_and(|t| t.id == id && t.shell) {
                return None;
            }
            self.web_views.shells.get_mut(&id)
        } else {
            self.current_terminal()
        }
    }
    pub fn current_terminal(&mut self) -> Option<&mut Terminal> {
        if self.model.page.peer().is_some() {
            return self
                .remote_terminal
                .as_mut()
                .filter(|sh| sh.recovered && sh.ended.is_none());
        }
        self.shells.get_mut(&self.model.page)
    }
}
pub(super) fn launch(
    folder: &str,
    task: Option<&cascade_backend::Session>,
    prompt: &str,
) -> CommandBuilder {
    // Automation and paired clients always use the CLI's configured permissions.
    let launch = task
        .and_then(|task| Agent::for_cli(&task.cli))
        .map(|agent| start::Launch::plain(agent, prompt));
    launch_terminal(folder, task, launch.as_ref(), false, false)
}
fn launch_terminal(
    folder: &str,
    task: Option<&cascade_backend::Session>,
    launch: Option<&start::Launch>,
    codex_yolo: bool,
    named: bool,
) -> CommandBuilder {
    let agent = task.filter(|t| Agent::for_cli(&t.cli).is_some());
    #[cfg(windows)]
    let mut cmd = CommandBuilder::new(agent.map_or("cmd.exe", |t| t.cli.as_str()));
    #[cfg(not(windows))]
    let mut cmd = {
        let fallback = if cfg!(target_os = "macos") {
            "/bin/zsh"
        } else {
            "/bin/sh"
        };
        let mut cmd =
            CommandBuilder::new(std::env::var_os("SHELL").unwrap_or_else(|| fallback.into()));
        cmd.arg("-l");
        if let Some(task) = agent {
            // Keep the saved conversation ID and prompt out of shell source.
            // Interactive, or a PATH set in .zshrc alone is missing and the CLI not found.
            cmd.args(["-i", "-c", "exec \"$@\"", "cascade", &task.cli]);
        }
        cmd
    };
    cmd.cwd(folder);
    cmd.env("TERM", "xterm-256color");
    if let Some(task) = agent {
        if !task.session_id.is_empty() {
            cmd.args([
                if task.cli == "codex" {
                    "resume"
                } else if named {
                    "--session-id"
                } else {
                    "--resume"
                },
                &task.session_id,
            ])
        } else if !task.fork_from.is_empty() {
            if task.cli == Agent::Codex.cli() {
                cmd.args(["fork", "-C", folder, &task.fork_from])
            } else {
                cmd.args(["--fork-session", "--resume", &task.fork_from])
            }
        }
        if codex_yolo && task.cli == Agent::Codex.cli() {
            cmd.arg("--yolo");
        }
        if (named || task.session_id.is_empty())
            && task.fork_from.is_empty()
            && let Some(launch) = launch
            && let Some(driver) = Agent::for_cli(&task.cli)
        {
            launch.append(driver, &mut cmd)
        }
    }
    cmd
}
fn handoff_text(data: &std::path::Path, path: &std::path::Path) -> std::io::Result<String> {
    let root = data.join("handoffs").canonicalize()?;
    let file = path.canonicalize()?;
    if file.parent() != Some(root.as_path()) || file.extension().is_none_or(|s| s != "md") {
        return Err(std::io::Error::other("Unexpected handoff path"));
    }
    std::fs::read_to_string(file)
}
fn size(rows: u16, cols: u16) -> PtySize {
    PtySize {
        rows,
        cols,
        pixel_width: 0,
        pixel_height: 0,
    }
}
impl Terminal {
    pub fn shutdown(mut self) -> Option<thread::JoinHandle<()>> {
        self.stop();
        self.worker.take()
    }
    pub fn stop(&self) {
        let _ = self.input.send(Input::Stop);
    }
    pub(super) fn spawn(
        mut cmd: CommandBuilder,
        wake: rune::Waker,
        handoff: Option<std::path::PathBuf>,
    ) -> Self {
        let run = uuid::Uuid::new_v4().to_string();
        cmd.env("CASCADE_PORT_FILE", api::data_dir().join(".server-port"));
        cmd.env("CASCADE_RUN_ID", &run);
        let (input, rx) = mpsc::channel();
        let (tx, output) = mpsc::sync_channel(64);
        let worker = thread::spawn(move || {
            let send = |msg| {
                let _ = tx.send(Output::Exit(msg));
                wake()
            };
            if let Some(path) = handoff {
                // Keep the handoff as a single literal argument, including on resume.
                match handoff_text(&api::data_dir(), &path) {
                    Ok(text) => cmd.args(["--", &text]),
                    Err(e) => return send(format!("Could not load handoff. {e}")),
                }
            }
            let pair = match native_pty_system().openpty(size(32, 96)) {
                Ok(p) => p,
                Err(e) => return send(e.to_string()),
            };
            let mut reader = match pair.master.try_clone_reader() {
                Ok(r) => r,
                Err(e) => return send(e.to_string()),
            };
            let mut writer = match pair.master.take_writer() {
                Ok(w) => w,
                Err(e) => return send(e.to_string()),
            };
            let mut child = match pair.slave.spawn_command(cmd) {
                Ok(c) => c,
                Err(e) => return send(e.to_string()),
            };
            drop(pair.slave);
            if let Some(pid) = child.process_id() {
                let _ = tx.send(Output::Started(pid));
                wake()
            }
            let mut killer = child.clone_killer();
            let output = tx.clone();
            let notify = wake.clone();
            thread::spawn(move || {
                let mut buf = [0; 16384];
                while let Ok(n) = reader.read(&mut buf) {
                    if n == 0 || output.send(Output::Bytes(buf[..n].to_vec())).is_err() {
                        break;
                    }
                    notify();
                }
                let _ = child.wait();
                let _ = output.send(Output::Exit("Process finished".into()));
                notify();
            });
            for event in rx {
                match event {
                    Input::Stop => break,
                    #[cfg(target_os = "macos")]
                    Input::Detach => break,
                    #[cfg(target_os = "macos")]
                    Input::CheckAgent { ack, .. } => {
                        let _ = ack.send(false);
                    }
                    Input::Keys(bytes) => {
                        if writer.write_all(&bytes).is_err() {
                            break;
                        }
                    }
                    Input::Resize(size) => {
                        let _ = pair.master.resize(size);
                    }
                }
            }
            let _ = killer.kill();
        });
        Self {
            run,
            worker: Some(worker),
            ..Self::new(input, output)
        }
    }
    fn new(input: mpsc::Sender<Input>, output: mpsc::Receiver<Output>) -> Self {
        Self {
            mount: uuid::Uuid::new_v4(),
            input_revision: 0,
            screen_revision: 0,
            delivery: None,
            peer_agent: None,
            sent_files: Vec::new(),
            shared_files: Vec::new(),
            replacing: None,
            selected_model: None,
            pid: None,
            service: None,
            disconnected: false,
            recovered: false,
            run: String::new(),
            worker: None,
            input,
            output,
            parser: vt100::Parser::new(32, 96, HISTORY_ROWS),
            ended: None,
        }
    }
    pub fn fixture(bytes: &[u8]) -> Self {
        let mut terminal = Self::new(mpsc::channel().0, mpsc::channel().1);
        terminal.parser.process(bytes);
        terminal.recovered = true;
        terminal
    }
    pub fn poll(&mut self) -> bool {
        let mut changed = false;
        for message in self.output.try_iter().take(64) {
            match message {
                Output::Bytes(bytes) => self.parser.process(&bytes),
                Output::Started(pid) => self.pid = Some(pid),
                #[cfg(target_os = "macos")]
                Output::RemoteReady(run, agent) => {
                    self.run = run;
                    self.peer_agent = agent;
                }
                #[cfg(target_os = "macos")]
                Output::Remote { rows, cols, bytes } => {
                    self.recovered = true;
                    self.parser.screen_mut().set_size(rows, cols);
                    self.parser.process(&bytes)
                }
                #[cfg(target_os = "macos")]
                Output::Lost(error) => {
                    if self.ended.is_none() {
                        self.disconnected = true;
                        self.ended = Some(error);
                        self.pid = None;
                        self.service = None;
                        let _ = self.input.send(Input::Detach);
                    }
                }
                #[cfg(target_os = "macos")]
                Output::Attached {
                    recovered,
                    id,
                    pid,
                    service,
                    rows,
                    cols,
                    bytes,
                } => {
                    self.recovered = recovered;
                    self.service = Some(service);
                    self.run = id;
                    self.pid = Some(pid);
                    let size = self.parser.screen().size();
                    self.parser.screen_mut().set_size(rows, cols);
                    self.parser.process(&bytes);
                    if size != (rows, cols) {
                        self.parser.screen_mut().resize_reflow(size.0, size.1);
                        let _ = self
                            .input
                            .send(Input::Resize(super::session::size(size.0, size.1)));
                    }
                }
                Output::Exit(error) => {
                    self.disconnected = false;
                    self.service = None;
                    #[cfg(target_os = "macos")]
                    let _ = self.input.send(Input::Detach);
                    self.ended = Some(error);
                    self.pid = None
                }
            }
            self.screen_revision = self.screen_revision.wrapping_add(1);
            changed = true;
        }
        changed
    }
    pub fn resize(&mut self, w: f32, h: f32, font: f32, cell: f32) {
        let rows = ((h - 24.) / (font + 5.)).floor().max(2.) as u16;
        let cols = ((w - 32.) / cell).floor().max(12.) as u16;
        if self.parser.screen().size() != (rows, cols) {
            self.parser.screen_mut().resize_reflow(rows, cols);
            let _ = self.input.send(Input::Resize(size(rows, cols)));
        }
    }
    pub fn scroll(&mut self, delta: f32) {
        let to = (self.parser.screen().scrollback() as f32 + delta / 12.)
            .round()
            .max(0.) as usize;
        self.parser.screen_mut().set_scrollback(to)
    }
    fn send(&mut self, bytes: Vec<u8>) {
        self.input_revision = self.input_revision.wrapping_add(1);
        self.parser.screen_mut().set_scrollback(0);
        let _ = self.input.send(Input::Keys(bytes));
    }
    pub fn paste(&mut self, s: &str) {
        let s = s.replace('\x1b', "");
        if self.parser.screen().bracketed_paste() {
            self.send(format!("\x1b[200~{s}\x1b[201~").into_bytes())
        } else {
            self.send(s.into_bytes())
        }
    }
    pub fn key(&mut self, event: &KeyEvent, bound: Option<Vec<u8>>) -> bool {
        if let Some(bytes) = bound {
            self.send(bytes);
            return true;
        }
        if event.mods.cmd {
            return false;
        }
        if let Some(c) = event.control_binding().filter(|c| c.is_ascii()) {
            self.send(vec![c as u8 & 31]);
            return true;
        }
        let bytes = match &event.key {
            Key::Text(t) => t.as_bytes(),
            Key::Enter => b"\r",
            Key::Tab => b"\t",
            Key::Escape => b"\x1b",
            Key::Backspace => b"\x7f",
            Key::Delete => b"\x1b[3~",
            Key::Home => b"\x1b[H",
            Key::End => b"\x1b[F",
            Key::Up => b"\x1b[A",
            Key::Down => b"\x1b[B",
            Key::Right => b"\x1b[C",
            Key::Left => b"\x1b[D",
            _ => return false,
        };
        self.send(bytes.to_vec());
        true
    }
}

#[test]
fn pty_round_trip() {
    let (send, rx) = mpsc::channel();
    let mut terminal = Terminal::spawn(
        CommandBuilder::new("/bin/cat"),
        std::sync::Arc::new(move || {
            let _ = send.send(());
        }),
        None,
    );
    terminal.send(b"hello rune\r".to_vec());
    for _ in 0..5 {
        rx.recv_timeout(std::time::Duration::from_secs(5)).unwrap();
        terminal.poll();
        if terminal
            .parser
            .screen()
            .contents()
            .matches("hello rune")
            .count()
            >= 2
        {
            return;
        }
    }
    panic!("PTY did not echo the input")
}

#[test]
fn fork_launch_uses_the_agent_source_only_until_it_has_its_own_id() {
    for (cli, args) in [
        ("codex", vec!["fork", "-C", "/work tree", "source"]),
        ("claude", vec!["--fork-session", "--resume", "source"]),
    ] {
        let mut task = cascade_backend::Session {
            cli: cli.into(),
            fork_from: "source".into(),
            ..Default::default()
        };
        let argv = |task: &cascade_backend::Session| {
            launch("/work tree", Some(task), "")
                .get_argv()
                .iter()
                .map(|arg| arg.to_string_lossy().into_owned())
                .collect::<Vec<_>>()
        };
        let first = argv(&task);
        assert_eq!(&first[first.len() - args.len()..], args);
        task.session_id = "own".into();
        assert_eq!(argv(&task).last().unwrap(), "own");
    }
}

#[test]
fn continue_waits_for_the_live_pty_exit() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let (send, rx) = mpsc::channel();
    let mut terminal = Terminal::spawn(
        CommandBuilder::new("/bin/cat"),
        std::sync::Arc::new(move || {
            let _ = send.send(());
        }),
        None,
    );
    rx.recv_timeout(std::time::Duration::from_secs(5)).unwrap();
    terminal.poll();
    assert!(terminal.pid.is_some());
    s.shells.insert(Page::Task("Saved routes".into()), terminal);
    s.act(
        Action::Continue("Saved routes".into(), Agent::Claude),
        &mut tx,
    );
    assert!(requests.try_recv().is_err() && s.model.requests.busy);
    while s.stopping.is_some() {
        rx.recv_timeout(std::time::Duration::from_secs(5)).unwrap();
        s.poll(0.1, &mut tx);
    }
    assert_eq!(
        requests.try_recv().unwrap().path,
        "/api/tasks/Saved routes/continue"
    );
}

#[test]
fn terminal_bindings_reach_the_pty_as_exact_bytes() {
    use settings::bindings::{Bindings, Edit, Rows};
    let (input, rx) = mpsc::channel();
    let mut shell = Terminal::new(input, mpsc::channel().1);
    let mut saved = Bindings::default();
    let mut rows = Rows::default();
    rows.load(&saved);
    let mut press = |saved: &Bindings, key, shift, expected: &[u8]| {
        let event = KeyEvent {
            key,
            mods: rune::Mods {
                shift,
                ..rune::Mods::NONE
            },
        };
        assert!(shell.key(&event, saved.bytes(&event)));
        let Input::Keys(sent) = rx.try_recv().unwrap() else {
            panic!("Expected terminal keys")
        };
        assert_eq!(sent, expected)
    };
    press(&saved, Key::Enter, true, b"\x1b\r");
    press(&saved, Key::Backspace, true, b"\x15");
    press(&saved, Key::Enter, false, b"\r");
    rows.edit(Edit::Add, &mut saved);
    rows.entries.last_mut().unwrap().1 = editor(r"shift+enter=text:\xG0".into());
    assert!(!rows.edit(Edit::Commit, &mut saved));
    assert!(rows.error.is_some());
    press(&saved, Key::Enter, true, b"\x1b\r");
    rows.entries.last_mut().unwrap().1 = editor(r"shift+enter=text:é\t\xF0\\\n".into());
    assert!(rows.edit(Edit::Commit, &mut saved));
    press(&saved, Key::Enter, true, b"\xc3\xa9\t\xf0\\\n");
    let ids = rows.entries.iter().map(|r| r.0).collect::<Vec<_>>();
    for id in ids {
        assert!(rows.edit(Edit::Remove(id), &mut saved))
    }
    let saved: Bindings = serde_json::from_value(serde_json::to_value(saved).unwrap()).unwrap();
    press(&saved, Key::Enter, true, b"\r");
}

#[test]
fn unrestricted_codex_is_opt_in_for_local_terminals_only() {
    for (cli, session_id, fork_from, expected) in [
        ("codex", "", "", vec!["--yolo", "--", "--test prompt"]),
        ("codex", "mine", "", vec!["resume", "mine", "--yolo"]),
        (
            "codex",
            "",
            "source",
            vec!["fork", "-C", "/work", "source", "--yolo"],
        ),
        ("claude", "", "", vec!["--", "--test prompt"]),
    ] {
        let task = cascade_backend::Session {
            cli: cli.into(),
            session_id: session_id.into(),
            fork_from: fork_from.into(),
            ..Default::default()
        };
        let default = launch("/work", Some(&task), "--test prompt");
        assert!(!default.get_argv().iter().any(|a| a == "--yolo"));
        let launch = start::Launch::plain(Agent::for_cli(cli).unwrap(), "--test prompt");
        let local = launch_terminal("/work", Some(&task), Some(&launch), true, false);
        let args: Vec<_> = local
            .get_argv()
            .iter()
            .map(|a| a.to_str().unwrap())
            .collect();
        assert!(args.ends_with(&expected));
        assert_eq!(
            args.iter().filter(|a| **a == "--yolo").count(),
            usize::from(cli == "codex")
        );
    }
}
