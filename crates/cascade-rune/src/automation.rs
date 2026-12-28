//! Edit local drafts. The backend owns the node catalog, validation and dry runs.
use super::*;
use rune::machine::Effects;
pub mod library;

#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    Edit(usize),
    Open(String),
    Schedule(bool),
    Back,
    Revert,
    Discard(String),
    Mode(String, bool),
    AskDelete(String),
    ConfirmDelete,
    Keep,
    Resume,
    New,
    Template(usize),
    Cancel,
    Trigger(String),
    Project(String),
    Add(&'static str, usize),
    Remove(usize),
    Move(usize, usize),
    Set(String, String),
    Samples,
    Dry(usize),
    Run(String, Value),
    StopRun(String, String),
    Save(bool),
    Trace(usize),
    ShowRuns(bool),
    ExpandRun(i64),
}
#[derive(Default)]
pub struct Automation {
    pub catalog: Value,
    pub draft: Option<Draft>,
    pub history: Option<Value>,
    pub aside: Vec<Draft>,
    pub deleting: Option<Value>,
}
pub struct Draft {
    pub key: String,
    pub base: Value,
    pub data: Value,
    pub fields: Vec<Param>,
    pub samples: Option<Value>,
    pub result: Option<Value>,
    pub preview_sample: Option<Value>,
    pub runs: Option<library::Runs>,
}
pub struct Param {
    pub key: String,
    pub label: String,
    pub kind: String,
    pub edit: TextEdit,
    pub options: Vec<(String, String)>,
    original: String,
}
pub fn node<'a>(catalog: &'a Value, section: &str, kind: &str) -> Option<&'a Value> {
    list(&catalog[section]).iter().find(|v| v["type"] == kind)
}
impl Draft {
    pub fn new(mut data: Value, m: &Model) -> Self {
        for key in ["lastRun", "nextRun"] {
            if let Some(obj) = data.as_object_mut() {
                obj.remove(key);
            }
        }
        if data["kind"] == "schedule" && field(&data, "id").is_empty() {
            let s = &mut data["schedule"];
            for (key, value) in library::scheduled(false)["schedule"].as_object().unwrap() {
                if s[key].is_null() {
                    s[key] = value.clone();
                }
            }
            if field(s, "cli").is_empty() {
                s["cli"] = json!(if m.prefs.agent == Agent::Claude {
                    Agent::Claude.cli()
                } else {
                    Agent::Codex.cli()
                })
            }
            if field(s, "project").is_empty()
                && let Some(p) = m.library.projects.first()
            {
                s["project"] = json!(p.info.id)
            }
        }
        let mut draft = Self {
            key: if field(&data, "id").is_empty() {
                format!("new:{}", uuid::Uuid::new_v4())
            } else {
                field(&data, "id").into()
            },
            base: data.clone(),
            data,
            fields: vec![],
            samples: None,
            result: None,
            preview_sample: None,
            runs: None,
        };
        draft.rebuild(m);
        draft
    }
    pub fn saved(&self, library: &Library) -> bool {
        !self.dirty() && self.current(library)
    }
    pub fn worker<'a>(&'a self, lib: &'a Library) -> Option<&'a Value> {
        let id = field(&self.base, "id");
        self.result
            .iter()
            .chain(self.runs.iter().flat_map(|r| &r.items))
            .chain(&lib.runs)
            .find(|v| {
                !id.is_empty()
                    && v["automationId"] == id
                    && v["status"] == "running"
                    && !field(v, "eventKey").is_empty()
            })
    }
    pub fn schedule(&self) -> bool {
        self.data["kind"] == "schedule"
    }
    pub fn supports_live(&self) -> bool {
        !self.schedule()
            || self.data["schedule"]["acpCheck"].is_null()
            || self.fields.iter().all(|p| match p.key.as_str() {
                "/schedule/session" => p.edit.text == "fresh",
                "/schedule/workspace" => p.edit.text == "new",
                _ => true,
            })
    }
    fn add(&mut self, path: &str, spec: &Value) {
        let key = format!("{path}/{}", field(spec, "key"));
        if self.fields.iter().any(|p| p.key == key) {
            return;
        }
        let kind = field(spec, "kind");
        let raw = self
            .data
            .pointer(&key)
            .filter(|v| !v.is_null())
            .unwrap_or(&spec["default"]);
        let text = match raw {
            Value::Null => {
                if kind == "bool" {
                    "false".into()
                } else {
                    String::new()
                }
            }
            Value::String(s) => s.to_string(),
            Value::Array(rows) => rows
                .iter()
                .map(|x| {
                    x.as_str()
                        .map(str::to_owned)
                        .unwrap_or_else(|| x.to_string())
                })
                .collect::<Vec<_>>()
                .join(", "),
            v => v.to_string(),
        };
        let options = list(&spec["options"])
            .iter()
            .map(|o| (field(o, "value").into(), tr(field(o, "label")).into()))
            .collect();
        self.fields.push(Param {
            key,
            kind: kind.into(),
            label: tr(field(spec, "label")).into(),
            edit: TextEdit::new(&text),
            original: text,
            options,
        })
    }
    fn rebuild(&mut self, m: &Model) {
        self.fields.clear();
        self.add("", &json!({"key":"name","label":"Name","kind":"text"}));
        if self.schedule() {
            for (key, label, kind, values) in [
                ("project", "Project", "enum", ""),
                ("cli", "Agent", "enum", "codex claude"),
                ("prompt", "Prompt", "template", ""),
                (
                    "repeat",
                    "Repeat",
                    "enum",
                    "daily weekdays weekly hours cron",
                ),
                ("time", "Local time (HH:MM)", "text", ""),
                ("days", "Weekdays (1–7)", "days", ""),
                ("everyHours", "Interval in hours", "number", ""),
                ("cron", "Cron expression", "text", ""),
                ("workspace", "Workspace", "enum", "new worktree"),
                ("branch", "Branch", "text", ""),
                ("session", "Session", "enum", "fresh reuse"),
                ("graceMinutes", "Grace period in minutes", "number", ""),
                ("precheck", "Precheck", "script", ""),
                ("precheckTimeout", "Timeout in seconds", "number", ""),
                ("acpCheck", "Test command", "script", ""),
            ] {
                if key == "acpCheck" && self.data["schedule"][key].is_null() {
                    continue;
                }
                self.add("/schedule", &json!({"key":key,"label":label,"kind":kind}));
                let p = self.fields.last_mut().unwrap();
                p.options = if key == "project" {
                    m.library
                        .projects
                        .iter()
                        .map(|p| (p.info.id.clone(), p.info.name.clone()))
                        .collect()
                } else {
                    values
                        .split_whitespace()
                        .map(|v| {
                            (
                                v.into(),
                                tr(match v {
                                    "codex" => "Codex",
                                    "claude" => "Claude Code",
                                    "weekdays" => "Weekdays",
                                    "weekly" => "Weekly",
                                    "hours" => "Hourly",
                                    "daily" => "Daily",
                                    "cron" => "Cron",
                                    _ => v,
                                })
                                .into(),
                            )
                        })
                        .collect()
                };
            }
            return;
        }
        let catalog = &m.automation.catalog;
        for kind in list(&self.data["trigger"]["types"]).to_vec() {
            if let Some(spec) = node(catalog, "triggers", kind.as_str().unwrap_or_default()) {
                for param in list(&spec["params"]) {
                    self.add("/trigger/params", param)
                }
            }
        }
        for i in 0..list(&self.data["steps"]).len() {
            let step = &self.data["steps"][i];
            let section = if step["kind"] == "filter" {
                "filters"
            } else {
                "actions"
            };
            if let Some(spec) = node(catalog, section, field(step, "type")) {
                for param in list(&spec["params"]) {
                    self.add(&format!("/steps/{i}/params"), param)
                }
            }
            if section == "actions" {
                self.add(
                    &format!("/steps/{i}"),
                    &json!({"key":"continueOnError","label":"Continue on error","kind":"bool"}),
                )
            }
        }
    }
    pub fn materialize(&self) -> Result<Value, String> {
        let mut result = self.data.clone();
        for p in &self.fields {
            let text = &p.edit.text;
            if *text == p.original && (result.pointer(&p.key).is_some() || text.is_empty()) {
                continue;
            }
            let error = || trf("Enter a valid number for %@.", &[&p.label]);
            let parts = || text.split(',').map(str::trim).filter(|s| !s.is_empty());
            let value = match p.kind.as_str() {
                "list" => json!(parts().collect::<Vec<_>>()),
                "days" => json!(
                    parts()
                        .map(str::parse::<u8>)
                        .collect::<Result<Vec<_>, _>>()
                        .map_err(|_| error())?
                ),
                "bool" => json!(text == "true"),
                "number" if text.trim().is_empty() => Value::Null,
                "number" => json!(text.trim().parse::<i64>().map_err(|_| error())?),
                _ => json!(text),
            };
            let (path, key) = p.key.rsplit_once('/').unwrap();
            let parent = result.pointer_mut(path).ok_or("This step has changed.")?;
            if value.is_null() {
                if let Some(map) = parent.as_object_mut() {
                    map.remove(key);
                }
            } else {
                parent[key] = value
            }
        }
        Ok(result)
    }
    pub fn sample_url(&self) -> String {
        let trigger = &self.data["trigger"];
        let ids = list(&trigger["projects"])
            .iter()
            .filter_map(Value::as_str)
            .collect::<Vec<_>>()
            .join(",");
        let jira = trigger["types"][0]
            .as_str()
            .is_some_and(|s| s.starts_with("jira."));
        let jql = self
            .fields
            .iter()
            .find(|p| p.key == "/trigger/params/jql")
            .map(|p| p.edit.text.trim())
            .unwrap_or_default();
        api::query(
            "/api/automations/samples",
            &[
                ("projects", &ids),
                ("kind", if jira { "jira" } else { "pr" }),
                ("jql", if jira { jql } else { "" }),
            ],
        )
    }
}
fn toggle(array: &mut Value, id: String) {
    if array.is_null() {
        *array = json!([])
    }
    if let Some(items) = array.as_array_mut() {
        if let Some(i) = items.iter().position(|v| *v == id) {
            items.remove(i);
        } else {
            items.push(json!(id))
        }
    }
}
impl Model {
    pub fn automate(&mut self, cmd: Command) -> Effects<Effect> {
        let mut effects = Effects::none();
        if self.page != Page::Automation || self.requests.busy {
            return effects;
        }
        self.error.clear();
        if let Err(error) = self.edit_pipeline(cmd, &mut effects) {
            self.error = error
        }
        effects
    }
    fn edit_pipeline(&mut self, cmd: Command, effects: &mut Effects<Effect>) -> Result<(), String> {
        use Command::*;
        if self.manage_automations(&cmd, effects)? {
            return Ok(());
        }
        let ui = &mut self.automation;
        if matches!(cmd, Cancel) {
            ui.draft = None;
            ui.history = None;
            self.requests.pending.remove(&Read::Samples);
            return Ok(());
        }
        if ui.draft.is_none() {
            let data = match cmd {
                Edit(i) => self
                    .library
                    .automations
                    .get(i)
                    .cloned()
                    .ok_or("Reload automations.")?,
                New => {
                    json!({"name":"New automation","mode":"off","kind":"event","trigger":{"types":["pr.opened"],"projects":[],"params":{}},"steps":[]})
                }
                Schedule(project) => library::scheduled(project),
                Template(i) => {
                    let template = list(&ui.catalog["templates"])
                        .get(i)
                        .ok_or("Template unavailable.")?;
                    let mut data = template["automation"].clone();
                    if !data.is_object() {
                        return Err("Template unavailable.".into());
                    }
                    data["id"] = json!("");
                    data["mode"] = json!("off");
                    if !field(template, "name").is_empty() {
                        data["name"] = template["name"].clone();
                    }
                    data
                }
                Trace(i) => {
                    ui.history = self.library.runs.get(i).cloned();
                    return Ok(());
                }
                _ => return Ok(()),
            };
            if field(&data, "id").is_empty() && self.automation_filter == 1 {
                self.automation_filter = 2;
            }
            self.automation.draft = Some(Draft::new(data, self));
            return Ok(());
        }
        let d = ui.draft.as_mut().unwrap();
        if let Run(id, sample) = &cmd {
            if !d.saved(&self.library)
                || d.base["id"] != *id
                || !d.supports_live()
                || d.worker(&self.library).is_some()
            {
                return Err("Reopen the saved automation and check for active runs.".into());
            }
            if d.schedule() {
                if !sample.is_null() {
                    return Err("Choose the saved schedule.".into());
                }
            } else if d.result.is_none()
                || d.preview_sample.as_ref() != Some(sample)
                || sample.is_null()
            {
                return Err("Preview the selected sample again.".into());
            }
            d.result = None;
            d.preview_sample = None;
            effects.push(Effect::Pipeline(
                WriteKind::Run,
                json!({"id":id,"sample":sample}),
            ));
            return Ok(());
        }
        if let StopRun(id, key) = &cmd {
            if d.base["id"] != *id
                || d.worker(&self.library)
                    .is_none_or(|v| v["eventKey"] != *key)
            {
                return Err("That run is no longer active.".into());
            }
            effects.push(Effect::Pipeline(
                WriteKind::Stop,
                json!({"id":id,"key":key}),
            ));
            return Ok(());
        }
        if let Set(key, value) = cmd {
            if let Some(p) = d.fields.iter_mut().find(|p| p.key == key) {
                p.edit = TextEdit::new(&value);
                d.result = None;
            }
            return Ok(());
        }
        let mut data = d.materialize()?;
        let catalog = &ui.catalog;
        match cmd {
            Trigger(kind) if node(catalog, "triggers", &kind).is_some() => {
                toggle(&mut data["trigger"]["types"], kind)
            }
            Project(id) => toggle(&mut data["trigger"]["projects"], id),
            Add(section, i) => {
                let spec = list(&catalog[section]).get(i).ok_or("Unknown step.")?;
                let step = json!({"type":spec["type"],"kind":spec["kind"],"params":{}});
                data["steps"]
                    .as_array_mut()
                    .ok_or("Missing steps.")?
                    .push(step);
            }
            Move(i, j) => {
                if let Some(steps) = data["steps"].as_array_mut()
                    && i < steps.len()
                    && j < steps.len()
                {
                    steps.swap(i, j)
                }
            }
            Remove(i) => {
                if let Some(steps) = data["steps"].as_array_mut()
                    && i < steps.len()
                {
                    steps.remove(i);
                }
            }
            Samples if !d.schedule() => {
                d.result = None;
                d.samples = None;
                effects.push(Effect::Read(Read::Samples, false));
                return Ok(());
            }
            Dry(i) if !d.schedule() => {
                let sample = d
                    .samples
                    .as_ref()
                    .and_then(|v| list(v).get(i))
                    .ok_or("Choose a sample.")?;
                d.result = None;
                d.preview_sample = Some(sample.clone());
                effects.push(Effect::Pipeline(
                    WriteKind::Dry,
                    json!({"automation":data,"sample":sample}),
                ));
                return Ok(());
            }
            Save(live) => {
                if !d.current(&self.library) {
                    return Err(library::CHANGED.into());
                }
                if d.needs_test() {
                    return Err("Enter a test command for this project automation.".into());
                }
                if live && !d.supports_live() {
                    return Err(
                        "Choose a fresh session in a new worktree before enabling this schedule."
                            .into(),
                    );
                }
                data["mode"] = json!(if live { "live" } else { "off" });
                let method = if field(&data, "id").is_empty() {
                    WriteKind::Create
                } else {
                    WriteKind::Update
                };
                effects.push(Effect::Pipeline(method, data));
                return Ok(());
            }
            _ => return Ok(()),
        }
        self.requests.pending.remove(&Read::Samples);
        let mut d = self.automation.draft.take().unwrap();
        d.data = data;
        d.samples = None;
        d.result = None;
        d.rebuild(self);
        self.automation.draft = Some(d);
        Ok(())
    }
}
#[derive(Clone, Debug, PartialEq)]
pub enum WriteKind {
    Create,
    Update,
    Mode,
    Resume,
    Delete(String),
    Dry,
    Run,
    Stop,
}
impl State {
    pub fn pipeline(&mut self, kind: WriteKind, data: Value) {
        use WriteKind::*;
        let path = match &kind {
            Run | Stop => {
                let op = if kind == Run { "run" } else { "stop" };
                let id = field(&data, "id");
                let body = if kind == Run {
                    json!({"sample":data["sample"]})
                } else {
                    json!({"key":data["key"]})
                };
                return self.post(
                    Write::Pipeline(kind),
                    &format!("/api/automations/{id}/{op}"),
                    body,
                );
            }
            Dry => "/api/automations/dry-run".into(),
            Create => "/api/automations".into(),
            Delete(id) => format!("/api/automations/{id}"),
            Resume => "/api/automations/settings".into(),
            Mode | Update => format!("/api/automations/{}", field(&data, "id")),
        };
        self.post(Write::Pipeline(kind), &path, data)
    }
}

// Pin a launch to the terminal that was present before the task lookup.
// A replacement must never inherit another session's pending submission.
enum Origin {
    Pipeline { automation: String, key: String },
    Review(Box<cascade_backend::Session>),
}
pub struct Launch {
    origin: Origin,
    fresh: bool,
    before: Option<(uuid::Uuid, u64)>,
    delivery: Option<mpsc::Receiver<bool>>,
    recover: Option<(Agent, String)>,
    cleanup: Option<Cleanup>,
}

impl Launch {
    pub fn review(before: Option<(uuid::Uuid, u64)>, session: &cascade_backend::Session) -> Self {
        Self {
            origin: Origin::Review(Box::new(session.clone())),
            before,
            fresh: false,
            cleanup: None,
            delivery: None,
            recover: None,
        }
    }
}
fn schedule_command(task: &cascade_backend::Session, prompt: &str) -> portable_pty::CommandBuilder {
    let mut cmd = session::launch(&task.worktree, Some(task), prompt);
    if !task.session_id.is_empty() {
        cmd.args(["--", prompt]);
    }
    cmd
}
impl State {
    pub fn scheduled(&mut self, e: Value) {
        let id = field(&e, "taskId").to_owned();
        let page = Page::Task(id.clone());
        let automation = field(&e, "automationId");
        let key = field(&e, "key");
        if automation.is_empty() || key.is_empty() {
            return;
        }
        let launch = Launch {
            origin: Origin::Pipeline {
                automation: automation.into(),
                key: key.into(),
            },
            fresh: e["fresh"] == true,
            before: self.shells.get(&page).map(session::Terminal::stamp),
            delivery: None,
            recover: None,
            cleanup: Cleanup::from_event(&e),
        };
        let prompt = field(&e, "prompt");
        if id.is_empty()
            || !e["fresh"].is_boolean()
            || prompt.trim().is_empty()
            || prompt.contains('\0')
        {
            self.report_launch(launch, Some("Missing session or prompt."));
            return;
        }
        self.issue(api::Request {
            method: "GET",
            path: "/api/tasks".into(),
            body: Value::Null,
            target: Target::Scheduled {
                launch,
                id,
                prompt: prompt.into(),
            },
        })
    }
    pub fn available_for_agent_input(&self, id: &str, page: &Page) -> bool {
        self.stopping.is_none()
            && !self.model.busy_agent(id)
            && !self
                .model
                .drafts
                .get(page)
                .is_some_and(|d| !d.text.is_empty())
            && (self.model.page != *page
                || (self.model.work.draft.text.is_empty()
                    && self.choices.shown.is_none()
                    && !self.choices.waiting()
                    && self.switching.is_none()))
            && !self
                .model
                .agent_prompt
                .as_ref()
                .is_some_and(|p| self.shells.get(page).is_some_and(|s| s.run == p.run))
    }
    pub fn launch_schedule(
        &mut self,
        mut launch: Launch,
        id: String,
        prompt: String,
        answer: Result<Value, String>,
    ) {
        let page = Page::Task(id.clone());
        let task = answer
            .ok()
            .and_then(|v| serde_json::from_value::<Vec<cascade_backend::Session>>(v).ok())
            .and_then(|tasks| tasks.into_iter().find(|t| t.id == id));
        let Some(mut task) = task.filter(|t| {
            t.is_complete()
                && t.fork_from.is_empty()
                && t.worktree != t.workspace
                && Agent::for_cli(&t.cli).is_some()
        }) else {
            self.report_launch(
                launch,
                Some("No matching agent session in a linked worktree."),
            );
            return;
        };
        let agent = Agent::for_cli(&task.cli).unwrap();
        let shell = self.shells.get(&page);
        let known = self.model.library.tasks.iter().find(|t| t.id == id);
        if self.launching.contains_key(&page)
            || matches!(&launch.origin,Origin::Review(expected) if expected.as_ref()!=&task || known!=Some(expected.as_ref()))
            || !self.available_for_agent_input(&id, &page)
            || shell.map(session::Terminal::stamp) != launch.before
            || (shell.is_some() || !task.session_id.is_empty() && launch.fresh) && known.is_none()
            || known.is_some_and(|t| {
                t.cli != task.cli
                    || t.project_id != task.project_id
                    || t.worktree != task.worktree
                    || t.session_id != task.session_id
            })
            || shell.is_some_and(|s| s.disconnected)
        {
            self.report_launch(
                launch,
                Some("The session changed, is busy or has unsent input."),
            );
            return;
        }
        if shell.is_some_and(|s| s.ended.is_none()) {
            if !launch.fresh {
                launch.delivery = self
                    .shells
                    .get_mut(&page)
                    .unwrap()
                    .scheduled_prompt(agent, &prompt);
            }
            if launch.delivery.is_none() {
                self.report_launch(
                    launch,
                    Some("Cannot confirm an idle agent in this terminal."),
                );
                return;
            }
        } else {
            if self.wake.get().is_none() {
                self.report_launch(launch, Some("The window is unavailable."));
                return;
            }
            let replacing = (launch.fresh && !task.session_id.is_empty())
                .then(|| std::mem::take(&mut task.session_id));
            self.start_terminal(page.clone(), schedule_command(&task, &prompt), None);
            let started = self.shells.get_mut(&page).unwrap();
            started.replacing = replacing;
            launch.before = Some(started.stamp());
            if !launch.fresh {
                launch.recover = Some((agent, prompt));
            }
            self.read(Read::Tasks, false);
        }
        self.launching.insert(page, launch);
    }
    fn report_launch(&mut self, launch: Launch, error: Option<&str>) {
        let Origin::Pipeline { automation, key } = launch.origin else {
            if let Some(message) = error {
                self.model.error = message.into();
            }
            return;
        };
        let detail = error.unwrap_or_default();
        self.issue(api::Request {
            method: "POST",
            path: format!("/api/automations/{automation}/launch"),
            target: launch
                .cleanup
                .filter(|_| error.is_none())
                .map_or(Target::Hook, Target::Reported),
            body: json!({"key":key,"ok":error.is_none(),"detail":detail}),
        });
    }
    pub fn settle_launches(&mut self) {
        if self.launching.is_empty() {
            return;
        }
        for (page, mut launch) in std::mem::take(&mut self.launching) {
            let ok = if let Some(ack) = &launch.delivery {
                match ack.try_recv() {
                    Ok(ok) => ok,
                    Err(mpsc::TryRecvError::Empty) => {
                        self.launching.insert(page, launch);
                        continue;
                    }
                    Err(_) => false,
                }
            } else {
                match self.shells.get(&page) {
                    Some(t)
                        if t.ended.is_none()
                            && launch.before.is_some_and(|(mount, _)| t.mount == mount) =>
                    {
                        if t.pid.is_none() {
                            self.launching.insert(page, launch);
                            continue;
                        }
                        let recovered = t.recovered;
                        if recovered
                            && Some(t.stamp()) == launch.before
                            && let Some((agent, prompt)) = launch.recover.take()
                            && let Page::Task(id) = &page
                            && self.available_for_agent_input(id, &page)
                            && let Some(rx) = self
                                .shells
                                .get_mut(&page)
                                .unwrap()
                                .scheduled_prompt(agent, &prompt)
                        {
                            launch.delivery = Some(rx);
                            self.launching.insert(page, launch);
                            continue;
                        }
                        !recovered
                    }
                    _ => false,
                }
            };
            self.report_launch(
                launch,
                (!ok).then_some(
                    "Agent launch or prompt delivery failed. Check the terminal before retrying.",
                ),
            );
        }
    }
}

#[test]
fn scheduled_resume_is_literal_and_keeps_cli_permissions() {
    for (agent, flag) in [(Agent::Claude, "--resume"), (Agent::Codex, "resume")] {
        let task = cascade_backend::Session {
            cli: agent.cli().into(),
            worktree: "/tmp".into(),
            session_id: "conversation".into(),
            ..Default::default()
        };
        let text = "--help \n$(echo hello)";
        let cmd = schedule_command(&task, text);
        let argv = cmd
            .get_argv()
            .iter()
            .map(|a| a.to_str().unwrap())
            .collect::<Vec<_>>();
        assert!(argv.ends_with(&[agent.cli(), flag, "conversation", "--", text]));
    }
}

pub struct Cleanup {
    pub automation: String,
    pub current: String,
    pub candidates: Vec<String>,
}
impl Cleanup {
    fn from_event(e: &Value) -> Option<Self> {
        let current = field(e, "taskId");
        let candidates: Vec<_> = list(&e["prune"])
            .iter()
            .filter_map(Value::as_str)
            .filter(|id| !id.is_empty() && *id != current)
            .take(3)
            .map(str::to_owned)
            .collect();
        (!candidates.is_empty()).then(|| Self {
            automation: field(e, "automationId").into(),
            current: current.into(),
            candidates,
        })
    }
}
impl State {
    pub fn unused_run(&self, task: &cascade_backend::Session) -> bool {
        let m = &self.model;
        let page = Page::Task(task.id.clone());
        m.library.tasks.iter().any(|known| known == task)
            && m.page != page
            && !m.requests.busy
            && m.form.sheet == Sheet::Closed
            && self.available_for_agent_input(&task.id, &page)
            && !self.shells.contains_key(&page)
            && !self.launching.contains_key(&page)
            && !m.images.contains_key(&page)
            && !m
                .browser
                .workspaces
                .get(&page)
                .is_some_and(|tabs| !tabs.list.is_empty())
            && !m
                .requests
                .pending
                .keys()
                .any(|r| matches!(r,Read::Launch(id,_) if id==&task.id))
            && !m
                .prefs
                .sidebar
                .pinned
                .contains(&sidebar::Pin::row(&page).unwrap())
            && self.product.root != task.worktree
    }
}
#[test]
fn cleanup_requires_settlement_and_an_unused_session() {
    let mut s = State::new();
    let task = cascade_backend::Session {
        id: "prior".into(),
        worktree: "/prior".into(),
        ..Default::default()
    };
    s.model.library.tasks.push(task.clone());
    let page = Page::Task(task.id.clone());
    assert!(s.unused_run(&task));
    s.model.page = page.clone();
    assert!(!s.unused_run(&task));
    s.model.page = Page::Dashboard;
    s.model.drafts.insert(page.clone(), TextEdit::new("unsent"));
    assert!(!s.unused_run(&task));
    s.model.drafts.clear();
    s.model
        .prefs
        .sidebar
        .pinned
        .push(sidebar::Pin::row(&page).unwrap());
    assert!(!s.unused_run(&task));
    let (api, requests) = api::test_client();
    s.api = Some(api);
    for ok in [false, true] {
        let cleanup = Cleanup::from_event(
            &json!({"taskId":"current","automationId":"scheduled","prune":["prior","current"]}),
        )
        .unwrap();
        assert_eq!(cleanup.candidates, ["prior"]);
        s.reply(
            Target::Reported(cleanup),
            Ok(json!({"ok":ok})),
            &mut Tx::default(),
        );
        assert_eq!(requests.try_recv().is_ok(), ok);
    }
}

#[test]
fn fresh_worktree_only_accepts_one_replacement_from_the_new_process() {
    let mut s = State::new();
    let task = cascade_backend::Session {
        id: "old".into(),
        cli: Agent::Codex.cli().into(),
        session_id: "before".into(),
        ..Default::default()
    };
    let page = Page::Task(task.id.clone());
    let mut terminal = session::Terminal::fixture(b"");
    terminal.run = "current".into();
    terminal.replacing = Some(task.session_id.clone());
    s.shells.insert(page.clone(), terminal);
    s.model.library.tasks.push(task);
    let (api, requests) = api::test_client();
    s.api = Some(api);
    let event = |run: &str, session: &str| json!({"type":"agent-session","runId":run,"sessionId":session,"cli":"codex"});
    s.hook(&event("current", "recovered"));
    assert!(requests.try_recv().is_err());
    s.shells.get_mut(&page).unwrap().recovered = false;
    s.hook(&event("prior", "wrong"));
    assert!(requests.try_recv().is_err());
    s.hook(&event("current", "after"));
    let r = requests.try_recv().unwrap();
    assert_eq!(r.path, "/api/tasks/old");
    assert_eq!(r.body["sessionId"], "after");
    s.hook(&event("current", "late"));
    assert!(requests.try_recv().is_err());
}
