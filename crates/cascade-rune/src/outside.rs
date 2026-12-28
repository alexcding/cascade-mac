//! Asked from outside the window: `cascade://` links, and `cascade-control`, which
//! may only move about and change what is shown. It never sends, runs or closes.
use super::*;
use std::time::{Duration, Instant};

/// The page a link names. Everything unexpected is refused rather than tidied.
fn link(url: &str) -> Option<Page> {
    let rest = ["cascade://app/", "cascade-rune://app/"]
        .iter()
        .find_map(|p| url.strip_prefix(p))
        .filter(|_| url.len() <= 2048)?;
    let parts: Vec<_> = rest.split('/').collect();
    let valid = |s: &&str| {
        !s.is_empty()
            && s.len() <= 256
            && !matches!(*s, "." | "..")
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-._~".contains(&b))
    };
    if !parts.iter().all(valid) {
        return None;
    }
    Some(match parts[..] {
        ["overview" | "terminal"] => Page::Dashboard,
        ["pull-requests"] => Page::Pulls,
        ["automation"] => Page::Automation,
        ["sessions", id] => Page::Task(id.into()),
        ["chats", id] => Page::Chat(id.into()),
        ["projects", id]
        | ["projects", id, "board" | "prs" | "workflows" | "tickets" | "settings"] => {
            Page::Board(id.into())
        }
        _ => return None,
    })
}
/// Something on screen to press or type into.
#[derive(Clone, Debug, Default, serde::Deserialize)]
pub struct Control {
    role: String,
    key: String,
    label: String,
    value: String,
    secret: bool,
    within: String,
    window: String,
    x: i32,
    y: i32,
}
impl Control {
    fn field(&self) -> bool {
        matches!(self.role.as_str(), "AXTextField" | "AXTextArea" | "AXComboBox")
    }
    /// Whether only the person may work it: it answers a prompt, changes something that
    /// cannot be taken back, or gives away more than what is on screen.
    fn persons(&self) -> bool {
        const WORDS: &str = " allow approve accept confirm grant trust delete remove discard trash \
            revoke uninstall install erase force reset always yes ok okay continue proceed agree \
            overwrite replace decline merge push commit publish revert rebase quit clear run build \
            stop send submit answer start restart close reopen share pair voice call microphone listen record dictate ";
        let said = |s: &str| {
            s.to_lowercase()
                .split(|c: char| !c.is_alphanumeric())
                .any(|w| !w.is_empty() && WORDS.split_whitespace().any(|x| x == w))
        };
        let place = format!("{} {}", self.key, self.within).to_lowercase();
        self.secret
            || self.label.trim().is_empty() && !self.field()
            || said(&self.label)
            || said(&self.key)
            || locale::english(&self.label).is_some_and(said)
            || ["dialog", "sheet", "request", "prompt", "permission", "terminal", "shell", "cli-", "voice", "call"]
                .iter()
                .any(|w| place.contains(w))
    }
    fn listed(&self, i: usize) -> Value {
        let kind = self.role.trim_start_matches("AX").to_lowercase();
        let mut v = json!({"id":format!("e{}",i+1),"kind":kind,"label":self.label,
            "at":format!("x {} y {}",self.x,self.y)});
        if !self.value.is_empty() {
            v["value"] = json!(self.value.chars().take(200).collect::<String>())
        }
        if !self.window.is_empty() {
            v["window"] = json!(self.window)
        }
        v
    }
}
#[derive(Clone, Debug)]
enum Step {
    Press(usize),
    Type(usize, String),
    Session(String),
    NextSession(isize),
    Tab(u64),
    Act(Box<Action>),
    Visit(String),
}
const COMMANDS: [(&str, &str); 13] = [
    ("overview", "Dashboard"),
    ("activity", "Activity"),
    ("sidebar", "Toggle Sidebar"),
    ("refresh", "Refresh"),
    ("newTab", "New Tab"),
    ("nextPage", "Next Tab"),
    ("previousPage", "Previous Tab"),
    ("back", "Back"),
    ("forward", "Forward"),
    ("reloadPage", "Reload Page"),
    ("toggleChat", "Switch Terminal / Chat"),
    ("nextSession", "Next Session"),
    ("previousSession", "Previous Session"),
];
const TOOLS: [&str; 5] = ["changes", "files", "terminal", "chat", "simulator"];

impl State {
    fn command_allowed(&self, id: &str) -> bool {
        let a = menu::Availability::from(&self.model);
        match id {
            "newTab" => a.folder,
            "nextPage" | "previousPage" => a.tabs,
            "back" => a.back,
            "forward" => a.forward,
            "reloadPage" => a.web,
            "toggleChat" => self.model.task().is_some(),
            "nextSession" | "previousSession" => a.sessions > 0,
            _ => true,
        }
    }
    fn tools(&self) -> Vec<&'static str> {
        let m = &self.model;
        TOOLS
            .into_iter()
            .filter(|t| match *t {
                "terminal" | "simulator" => m.task().is_some(),
                "chat" => m.page.workspace(),
                _ => !m.folder().is_empty(),
            })
            .collect()
    }
    fn look(&self) -> Value {
        let m = &self.model;
        let named = |id: String, name: String| json!({"id":id,"name":name});
        json!({
            "ok":true,
            "current":m.task().map(|t|&t.id),
            "sessions":m.library.tasks.iter().map(|t|named(t.id.clone(),t.label())).collect::<Vec<_>>(),
            "tabs":m.tabs().map(|t|t.list.iter().map(|t|named(t.id.to_string(),t.label())).collect::<Vec<_>>()).unwrap_or_default(),
            "tools":self.tools(),
            "commands":COMMANDS.iter().filter(|(id,_)|self.command_allowed(id)).map(|(id,name)|named((*id).into(),(*name).into())).collect::<Vec<_>>(),
            "elements":self.controls.iter().enumerate().filter(|(_,c)|!c.persons()).map(|(i,c)|c.listed(i)).collect::<Vec<_>>(),
        })
    }
    fn steps(&self, actions: &Value) -> Result<Vec<Step>, String> {
        let rows = actions
            .as_array()
            .filter(|a| !a.is_empty())
            .ok_or("actions must be a list of {action, target, text, submit}")?;
        let mut steps = vec![];
        let mut i = 0;
        while let Some(x) = rows.get(i) {
            let target = field(x, "target");
            let url = rows.get(i + 1).filter(|n| {
                target == "newTab"
                    && n["action"] == "type"
                    && field(n, "target").is_empty()
                    && n["submit"] == true
            });
            let step = match (field(x, "action"), target) {
                // How `cascade-control open` asks for a page.
                ("command", "newTab") if url.is_some() => {
                    i += 1;
                    let url = field(url.unwrap(), "text");
                    if !url.starts_with("https://") && !url.starts_with("http://") {
                        return Err(format!("action {}: not a web address", i + 1));
                    }
                    Step::Visit(url.into())
                }
                ("session", id) if self.model.library.tasks.iter().any(|t| t.id == id) => {
                    Step::Session(id.into())
                }
                ("next_session", _) | ("command", "nextSession") => Step::NextSession(1),
                ("previous_session", _) | ("command", "previousSession") => Step::NextSession(-1),
                ("tab", id) if id.parse::<u64>().is_ok() => Step::Tab(id.parse().unwrap()),
                ("next_tab", _) => Step::Act(Box::new(Action::Web(browser::Command::Cycle(1)))),
                ("previous_tab", _) => {
                    Step::Act(Box::new(Action::Web(browser::Command::Cycle(-1))))
                }
                ("tool", tool) if TOOLS.contains(&tool) => Step::Act(Box::new(match tool {
                    "changes" => Action::Open(Panel::Changes),
                    "files" => Action::Open(Panel::Files),
                    "simulator" => Action::Screen(viewer::Control::Toggle),
                    _ => Action::Terminal(tool == "terminal"),
                })),
                ("command", id) if COMMANDS.iter().any(|c| c.0 == id) => {
                    use browser::Command as Web;
                    Step::Act(Box::new(match id {
                        "overview" => Action::Select(Page::Dashboard),
                        "activity" => Action::Preferences(Section::Activity),
                        "sidebar" => Action::Sidebar,
                        "refresh" => Action::Refresh,
                        "newTab" => Action::Web(Web::New),
                        "nextPage" => Action::Web(Web::Cycle(1)),
                        "previousPage" => Action::Web(Web::Cycle(-1)),
                        "back" => Action::Web(Web::Back),
                        "forward" => Action::Web(Web::Forward),
                        "reloadPage" => Action::Web(Web::Reload),
                        _ => Action::Terminal(!self.model.work.terminal),
                    }))
                }
                ("press" | "type", id) if self.control_at(id).is_some() => {
                    let (at, c) = self.control_at(id).unwrap();
                    if c.persons() {
                        return Err(format!("action {}: only the person can work that", i + 1));
                    }
                    match (field(x, "action"), c.field()) {
                        ("type", true) if x["submit"] == true => {
                            return Err(format!("action {}: only the person can submit that", i + 1));
                        }
                        ("type", true) => Step::Type(at, field(x, "text").into()),
                        ("press", _) => Step::Press(at),
                        _ => return Err(format!("action {}: nothing can be typed there", i + 1)),
                    }
                }
                ("press" | "type" | "menu" | "command", _) => {
                    return Err(format!("action {}: only the person can do that here", i + 1));
                }
                (action, target) => {
                    return Err(format!(
                        "action {} ({action} {target}) is not one Cascade knows",
                        i + 1
                    ));
                }
            };
            steps.push(step);
            i += 1;
        }
        Ok(steps)
    }
    fn control_at(&self, id: &str) -> Option<(usize, &Control)> {
        let i = id.strip_prefix('e')?.parse::<usize>().ok()?.checked_sub(1)?;
        Some((i, self.controls.get(i)?))
    }
    /// Why nothing may move on its own now: something open here is the person's.
    fn held(&self) -> Option<&'static str> {
        let m = &self.model;
        (m.form.sheet != Sheet::Closed && m.form.sheet != Sheet::Settings
            || m.requests.busy
            || m.work.dirty_file().is_some()
            || self.review_dirty())
        .then_some("the window is busy: nothing was done; try again later")
    }
    fn step(&mut self, step: Step, tx: &mut Tx) -> Result<(), String> {
        if let Some(why) = self.held() {
            return Err(why.into());
        }
        let action = match step {
            // Worked between the window’s turns, once this says it may be.
            Step::Press(_) | Step::Type(..) => return Ok(()),
            Step::Session(id) => Action::Select(Page::Task(id)),
            Step::NextSession(by) => {
                let rows = sidebar::shortcut_ids(&self.model);
                let at = self
                    .model
                    .task()
                    .and_then(|t| rows.iter().position(|id| *id == t.id));
                let next = match at {
                    Some(i) => (i as isize + by).rem_euclid(rows.len() as isize) as usize,
                    None if by < 0 => rows.len().saturating_sub(1),
                    None => 0,
                };
                Action::Select(Page::Task(rows.get(next).ok_or("no session")?.clone()))
            }
            Step::Tab(id) => {
                let known = self.model.tabs().is_some_and(|t| t.list.iter().any(|t| t.id == id));
                if !known {
                    return Err("no such tab in the pane on screen".into());
                }
                Action::Web(browser::Command::Select(id))
            }
            Step::Visit(url) => {
                if !self.command_allowed("newTab") {
                    return Err("no session is on screen".into());
                }
                self.act(Action::Web(browser::Command::New), tx);
                Action::Web(browser::Command::Visit(url))
            }
            Step::Act(action) => {
                let needs = match &*action {
                    Action::Open(_) => Some("files"),
                    Action::Screen(_) => Some("simulator"),
                    Action::Terminal(v) => Some(if *v { "terminal" } else { "chat" }),
                    _ => None,
                };
                let opened = self.viewer.is_some() && needs == Some("simulator");
                if needs.is_some_and(|n| !self.tools().contains(&n)) {
                    return Err("no session is on screen".into());
                }
                if opened {
                    return Ok(());
                }
                *action
            }
        };
        self.model.error.clear();
        self.act(action, tx);
        if self.model.error.is_empty() {
            Ok(())
        } else {
            Err(self.model.error.clone())
        }
    }
    fn control_answer(&mut self, key: &str, result: Value) {
        self.issue(api::Request {
            method: "POST",
            path: "/api/control/result".into(),
            body: json!({"key":key,"result":result}),
            target: Target::Hook,
        })
    }
    /// A `control` event. Its work is done off the main thread: the window’s controls are read
    /// between its turns, and `do` waits for a pause in the person’s use of the Mac.
    pub fn control(&mut self, e: &Value) {
        let key = field(e, "key").to_owned();
        if key.is_empty() || self.preview {
            return;
        }
        let failed = |error: String| json!({"ok":false,"done":0,"error":error});
        let op = field(e, "op");
        let steps = match op {
            "look" => vec![],
            "do" => match self.steps(&e["args"]) {
                Ok(steps) => steps,
                Err(error) => return self.control_answer(&key, failed(error)),
            },
            op => {
                let error = format!("Cascade Rune has no {op}");
                return self.control_answer(&key, json!({"ok":true,"log":error,"tree":error}));
            }
        };
        let Some(handle) = self.menu_handle.clone() else {
            let answer = if op == "look" { self.look() } else { failed("no window".into()) };
            return self.control_answer(&key, answer);
        };
        let (again, look) = (key.clone(), op == "look");
        let work = move || {
            if look {
                let controls = controls();
                handle.update_if(move |s, _| {
                    s.controls = controls;
                    let seen = s.look();
                    s.control_answer(&key, seen);
                    false
                });
                return;
            }
            let answer = work_through(&handle, steps);
            handle.update_if(move |s, _| {
                s.control_answer(&key, answer);
                false
            });
        };
        let thread = std::thread::Builder::new().name("cascade-control".into());
        if thread.spawn(work).is_err() {
            self.control_answer(&again, failed("Cascade is busy".into()))
        }
    }
    #[cfg(test)]
    fn run_steps(&mut self, steps: Vec<Step>, tx: &mut Tx) -> Value {
        for (i, step) in steps.iter().cloned().enumerate() {
            if let Err(error) = self.step(step, tx) {
                return json!({"ok":false,"done":i,"error":format!("action {}: {error}",i+1)});
            }
        }
        json!({"ok":true,"done":steps.len()})
    }
    /// A link clicked in another app. One heard before the lists are read waits for them.
    pub fn open_link(&mut self, url: &str, tx: &mut Tx) {
        let new = ["cascade://app/new-session", "cascade-rune://app/new-session"].contains(&url);
        let page = link(url);
        if page.is_none() && !new {
            self.model.error = "This Cascade link is not valid.".into();
            return;
        }
        if !self.model.connected || self.model.library.projects.is_empty() && page.is_some() {
            self.waiting_link = Some(url.into());
            return;
        }
        if self.held().is_some() {
            self.model.error = "Finish what is open, then open the link again.".into();
            return;
        }
        let Some(page) = page else {
            return self.act(Action::Show(Sheet::Task), tx);
        };
        let m = &self.model;
        let missing = match &page {
            Page::Task(id) if !m.library.tasks.iter().any(|t| t.id == *id) => "session",
            Page::Chat(id) if !m.library.chats.iter().any(|c| c["id"] == *id) => "chat",
            Page::Board(id) if !m.library.projects.iter().any(|p| p.info.id == *id) => "project",
            _ => "",
        };
        if missing.is_empty() {
            if self.model.form.sheet == Sheet::Settings {
                self.act(Action::Show(Sheet::Closed), tx);
            }
            self.act(Action::Select(page), tx)
        } else {
            self.model.error = format!("The linked {missing} is no longer available.")
        }
    }
    /// Called once the lists have been read.
    pub fn open_waiting_link(&mut self, tx: &mut Tx) {
        let settled = [Read::Dashboard, Read::Tasks, Read::Chats]
            .iter()
            .all(|r| !self.model.requests.pending.contains_key(r));
        if settled
            && self.model.connected
            && let Some(url) = self.waiting_link.take()
        {
            self.open_link(&url, tx)
        }
    }
}
/// Each step in turn, a moment apart, until one fails or the person takes over.
fn work_through(handle: &rune::AppHandle<State>, steps: Vec<Step>) -> Value {
    let end = Instant::now() + Duration::from_secs(12);
    while idle() < 2. && Instant::now() < end {
        std::thread::sleep(Duration::from_millis(100));
    }
    let failed = |done: usize, error: String| json!({"ok":false,"done":done,"error":error});
    if idle() < 2. {
        let error = "the person is using the Mac: nothing was done; try again later";
        return failed(0, error.into());
    }
    let began = Instant::now();
    let count = steps.len();
    for (i, step) in steps.into_iter().enumerate() {
        if i > 0 {
            std::thread::sleep(Duration::from_millis(250));
        }
        if idle() < began.elapsed().as_secs_f64() {
            return failed(i, format!("the person took over: stopped before action {}", i + 1));
        }
        let (send, reply) = mpsc::channel();
        let next = step.clone();
        handle.update_if(move |s, tx| {
            let target = match &next {
                Step::Press(at) | Step::Type(at, _) => s.controls.get(*at).map(|c| c.label.clone()),
                _ => None,
            };
            let _ = send.send(s.step(next, tx).map(|_| target));
            tx.instant();
            true
        });
        let result = match reply.recv_timeout(Duration::from_secs(5)) {
            Err(_) => Err("Cascade is busy".into()),
            Ok(Err(error)) => Err(error),
            Ok(Ok(target)) => match (step, target) {
                (Step::Press(at), Some(label)) => worked(at, &label, None),
                (Step::Type(at, words), Some(label)) => worked(at, &label, Some(&words)),
                _ => Ok(()),
            },
        };
        if let Err(error) = result {
            return failed(i, format!("action {}: {error}", i + 1));
        }
    }
    json!({"ok":true,"done":count})
}
#[cfg(target_os = "macos")]
fn worked(at: usize, label: &str, words: Option<&str>) -> Result<(), String> {
    if cascade_media::outside::work(at, label, words) {
        Ok(())
    } else {
        Err("that is no longer on screen: look again".into())
    }
}
#[cfg(not(target_os = "macos"))]
fn worked(_: usize, _: &str, _: Option<&str>) -> Result<(), String> {
    Err("not available on this system".into())
}
#[cfg(target_os = "macos")]
fn controls() -> Vec<Control> {
    // The tree is made once something asks for it, and is there a frame or two later.
    for _ in 0..8 {
        let found: Vec<Control> =
            serde_json::from_str(&cascade_media::outside::elements()).unwrap_or_default();
        if !found.is_empty() {
            return found;
        }
        std::thread::sleep(Duration::from_millis(250));
    }
    vec![]
}
#[cfg(not(target_os = "macos"))]
fn controls() -> Vec<Control> {
    vec![]
}
#[cfg(target_os = "macos")]
fn idle() -> f64 {
    cascade_media::outside::idle()
}
#[cfg(not(target_os = "macos"))]
fn idle() -> f64 {
    f64::MAX
}
/// Puts `cascade-control` on the terminals' PATH where the Mac app has not. Its copy is never replaced.
#[cfg(unix)]
pub fn install_tool() {
    let Some(source) = std::env::current_exe()
        .ok()
        .and_then(|p| Some(p.parent()?.parent()?.join("Resources/cascade-control")))
    else {
        return;
    };
    let (Ok(script), Some(home)) = (std::fs::read(source), std::env::home_dir()) else {
        return;
    };
    let folder = home.join(".cascade/bin");
    if let Err(error) = write_tool(&folder, &script) {
        eprintln!("Could not install cascade-control. {error}")
    }
}
#[cfg(unix)]
fn write_tool(folder: &std::path::Path, script: &[u8]) -> std::io::Result<()> {
    use std::{io::Write, os::unix::fs::OpenOptionsExt};
    std::fs::create_dir_all(folder)?;
    let mut options = std::fs::OpenOptions::new();
    match options
        .write(true)
        .create_new(true)
        .mode(0o755)
        .open(folder.join("cascade-control"))
    {
        Ok(mut file) => file.write_all(script),
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => Ok(()),
        Err(e) => Err(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ready() -> (State, mpsc::Receiver<api::Request>, Tx) {
        let mut s = State::new();
        preview::dashboard(&mut s);
        s.preview = false;
        let task = &mut s.model.library.tasks[0];
        task.id = "task-1".into();
        task.worktree = "/work/one".into();
        s.model.connected = true;
        let (client, requests) = api::test_client();
        s.api = Some(client);
        (s, requests, Tx::default())
    }
    fn answer(requests: &mpsc::Receiver<api::Request>) -> Value {
        let ask = requests.try_iter().find(|r| r.path == "/api/control/result");
        ask.unwrap().body["result"].clone()
    }
    #[test]
    fn opening_a_session_starts_its_terminal_once() {
        let (mut s, requests, mut tx) = ready();
        s.model.library.tasks[0].cli = "claude".into();
        let page = Page::Task("task-1".into());
        let asked = |requests: &mpsc::Receiver<api::Request>| {
            requests.try_iter().filter(|r| r.path.ends_with("/task-1/handoff")).count()
        };
        // Nothing starts before the window is up, nor for a session being made.
        s.act(Action::Select(page.clone()), &mut tx);
        assert_eq!(asked(&requests), 0);
        let _ = s.wake.set(std::sync::Arc::new(|| {}));
        s.act(Action::Select(Page::Dashboard), &mut tx);
        s.creating = true;
        s.act(Action::Select(page.clone()), &mut tx);
        s.creating = false;
        assert_eq!(asked(&requests), 0);
        s.act(Action::Select(Page::Dashboard), &mut tx);
        s.act(Action::Select(page.clone()), &mut tx);
        s.act(Action::Terminal(true), &mut tx);
        assert_eq!(asked(&requests), 1);
        // One that ended keeps its last lines until Start is pressed.
        s.act(Action::Select(Page::Dashboard), &mut tx);
        let mut over = session::Terminal::spawn(
            portable_pty::CommandBuilder::new("/usr/bin/true"),
            std::sync::Arc::new(|| {}),
            None,
        );
        over.ended = Some("Process finished".into());
        s.shells.insert(page.clone(), over);
        s.act(Action::Select(page), &mut tx);
        assert_eq!(asked(&requests), 0);
        s.act(Action::StartShell, &mut tx);
        assert_eq!(asked(&requests), 1);
    }
    #[test]
    fn a_link_a_hidden_session_opens_waits_in_its_panel() {
        let mut s = State::new();
        let page = Page::Task("hidden".into());
        s.model.browser.add_waiting(page.clone(), "https://example.org/".into());
        let tabs = &s.model.browser.workspaces[&page];
        assert_eq!(tabs.list.len(), 1);
        assert!(tabs.list[0].asleep && tabs.list[0].url == "https://example.org/");
        assert_eq!(s.model.page, Page::Dashboard);
        let mut submit = Control { role: "button".into(), label: "Submit".into(), ..Default::default() };
        assert!(submit.persons());
        submit.label = "Yellow".into();
        submit.within = "chat-request-7".into();
        assert!(submit.persons());
    }
    #[test]
    fn links_name_one_page_and_nothing_else() {
        assert_eq!(link("cascade://app/overview"), Some(Page::Dashboard));
        assert_eq!(link("cascade-rune://app/sessions/a-1"), Some(Page::Task("a-1".into())));
        assert_eq!(link("cascade://app/projects/p/board"), Some(Page::Board("p".into())));
        for bad in [
            "cascade://app/",
            "cascade://other/overview",
            "cascade://app/sessions/",
            "cascade://app/sessions/../x",
            "cascade://app/sessions/a%2Fb",
            "cascade://app/overview?x=1",
            "cascade://app/projects/p/other",
            "https://app/overview",
        ] {
            assert_eq!(link(bad), None, "{bad}");
        }
    }
    #[test]
    fn a_link_opens_its_session_and_waits_for_the_lists() {
        let (mut s, _requests, mut tx) = ready();
        let id = s.model.library.tasks[0].id.clone();
        s.model.connected = false;
        s.open_link(&format!("cascade://app/sessions/{id}"), &mut tx);
        assert_eq!(s.model.page, Page::Dashboard);
        s.model.connected = true;
        s.model.requests.pending.clear();
        s.open_waiting_link(&mut tx);
        assert_eq!(s.model.page, Page::Task(id));
        s.open_link("cascade://app/sessions/gone", &mut tx);
        assert!(s.model.error.contains("no longer available"));
    }
    #[test]
    fn control_looks_moves_about_and_refuses_the_rest() {
        let (mut s, requests, mut tx) = ready();
        s.event(json!({"type":"control","key":"k","op":"look","args":null}), &mut tx);
        let seen = answer(&requests);
        let id = field(&seen["sessions"][0], "id").to_owned();
        assert!(!id.is_empty() && seen["current"].is_null());
        for bad in [
            json!([{"action":"press","target":"e1"}]),
            json!([{"action":"type","target":"","text":"rm","submit":true}]),
            json!([{"action":"command","target":"runProject"}]),
            json!([{"action":"command","target":"closePage"}]),
            json!([{"action":"session","target":"nope"}]),
            json!([]),
        ] {
            s.event(json!({"type":"control","key":"k","op":"do","args":bad}), &mut tx);
            assert_eq!(answer(&requests)["ok"], false);
        }
        let steps = s
            .steps(&json!([{"action":"session","target":id},{"action":"tool","target":"files"}]))
            .unwrap();
        assert_eq!(s.run_steps(steps, &mut tx), json!({"ok":true,"done":2}));
        assert_eq!(s.model.page, Page::Task(id));
        assert_eq!(s.model.active_panel(), Panel::Files);
        let open = s
            .steps(&json!([{"action":"command","target":"newTab"},{"action":"type","target":"","text":"https://example.org/","submit":true}]))
            .unwrap();
        assert_eq!(s.run_steps(open, &mut tx)["ok"], true);
        assert_eq!(s.model.web().unwrap().url, "https://example.org/");
        s.act(Action::Show(Sheet::Task), &mut tx);
        let steps = s.steps(&json!([{"action":"next_session"}])).unwrap();
        assert_eq!(s.run_steps(steps, &mut tx)["ok"], false);
    }
    #[test]
    fn only_harmless_controls_are_offered() {
        let (mut s, _requests, _tx) = ready();
        let c = |role: &str, key: &str, label: &str, within: &str| Control {
            role: role.into(),
            key: key.into(),
            label: label.into(),
            within: within.into(),
            ..Default::default()
        };
        s.controls = vec![
            c("AXButton", "board", "Board", ""),
            c("AXTextField", "filter", "Search", ""),
            c("AXButton", "x", "Delete Project", ""),
            c("AXButton", "ok", "Fine", "sheet-Commit"),
            c("AXTextArea", "terminal", "Terminal", ""),
            c("AXButton", "y", "", ""),
            c("AXButton", "composer-send", "Go", ""),
        ];
        let look = s.look();
        let ids: Vec<_> = list(&look["elements"]).iter().map(|e| field(e, "id")).collect();
        assert_eq!(ids, ["e1", "e2"]);
        let ask = |action: &str, id: &str, submit: bool| {
            s.steps(&json!([{"action":action,"target":id,"text":"a","submit":submit}]))
        };
        assert!(ask("press", "e1", false).is_ok() && ask("type", "e2", false).is_ok());
        assert!(ask("type", "e1", false).is_err() && ask("type", "e2", true).is_err());
        for id in ["e3", "e4", "e5", "e6", "e7", "e0", "e8", "x"] {
            assert!(ask("press", id, false).is_err(), "{id}");
        }
    }
    #[cfg(unix)]
    #[test]
    fn an_installed_tool_is_never_replaced() {
        let dir = tempfile::tempdir().unwrap();
        let bin = dir.path().join("bin");
        write_tool(&bin, b"one").unwrap();
        write_tool(&bin, b"two").unwrap();
        assert_eq!(std::fs::read(bin.join("cascade-control")).unwrap(), b"one");
    }
}
