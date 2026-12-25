use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use crate::Project;
use serde_json::{Map, Value};

/// A pipeline: one trigger, then an ordered chain of filters and actions. Stored as JSON so a
/// later canvas editor can add branching step kinds without touching the table.
#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Automation {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub mode: Mode,
    /// What starts it: an event its trigger names, or a time its schedule names.
    #[serde(default)]
    pub kind: Kind,
    /// A scheduled automation's prompt, agent, place and times; unused by an event pipeline.
    #[serde(default)]
    pub schedule: Schedule,
    /// When the pipeline last left `off`. Events that happened before it never fire, so turning
    /// a pipeline on does not act on every PR that already matched.
    #[serde(default)]
    pub armed_at: Option<String>,
    #[serde(default)]
    pub trigger: Trigger,
    #[serde(default)]
    pub steps: Vec<Step>,
    #[serde(default)]
    pub position: i64,
    #[serde(default)]
    pub created_at: String,
    #[serde(default)]
    pub updated_at: String,
}

impl Automation {
    /// Project automations share the scheduler but always validate in an isolated worker.
    /// Older terminal schedules have no test command.
    pub fn is_project_run(&self) -> bool {
        self.kind == Kind::Schedule && self.schedule.acp_check.is_some()
    }
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    /// Dry runs are how a pipeline is tried before it is switched on.
    #[default]
    Off,
    Live,
}

impl Mode {
    pub fn as_str(self) -> &'static str {
        match self {
            Mode::Off => "off",
            Mode::Live => "live",
        }
    }
    pub fn parse(value: &str) -> Self {
        match value {
            "live" => Mode::Live,
            _ => Mode::Off,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    /// A pipeline: a GitHub or Jira event, filters, then actions.
    #[default]
    Event,
    /// An agent started with a prompt at the times a schedule names.
    Schedule,
}

impl Kind {
    pub fn as_str(self) -> &'static str {
        match self {
            Kind::Event => "event",
            Kind::Schedule => "schedule",
        }
    }
    pub fn parse(value: &str) -> Self {
        match value {
            "schedule" => Kind::Schedule,
            _ => Kind::Event,
        }
    }
}

/// Where a scheduled run's agent works.
#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Workspace {
    /// A new branch and worktree for every run.
    #[default]
    New,
    /// The worktree of one chosen branch, every run.
    Worktree,
}

/// Whether a run continues the last run's conversation.
#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum SessionMode {
    #[default]
    Fresh,
    /// The session the last run started, its conversation resumed with the prompt.
    Reuse,
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Repeat {
    Daily,
    #[default]
    Weekdays,
    /// On `days`, at `time`.
    Weekly,
    /// Every `every_hours` hours, counted from `time`.
    Hours,
    /// A five-field cron expression, in local time.
    Cron,
}

/// A scheduled automation: what the agent is told, where it runs, and when.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Schedule {
    pub prompt: String,
    /// The agent CLI; empty is the app's default agent.
    pub cli: String,
    /// The project ID the run belongs to.
    pub project: String,
    pub workspace: Workspace,
    /// The branch whose worktree a `Worktree` run uses.
    pub branch: String,
    pub session: SessionMode,
    pub repeat: Repeat,
    /// Local time of day, `HH:MM`.
    pub time: String,
    /// ISO weekdays for `Weekly`: 1 is Monday, 7 Sunday.
    pub days: Vec<u8>,
    pub every_hours: u32,
    pub cron: String,
    /// How late a run missed while the Mac slept or the app was closed may still start.
    pub grace_minutes: i64,
    /// A zsh script run in the project folder first: a non-zero exit skips the run, and what it
    /// prints is given to the agent under the prompt.
    pub precheck: String,
    pub precheck_timeout: u64,
    /// Set only for a headless ACP run. The person supplies the check, never the worker.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub acp_check: Option<String>,
}

impl Default for Schedule {
    fn default() -> Self {
        Schedule {
            prompt: String::new(),
            cli: String::new(),
            project: String::new(),
            workspace: Workspace::New,
            branch: String::new(),
            session: SessionMode::Fresh,
            repeat: Repeat::Weekdays,
            time: "09:00".into(),
            days: vec![1],
            every_hours: 1,
            cron: String::new(),
            grace_minutes: 12 * 60,
            precheck: String::new(),
            precheck_timeout: 60,
            acp_check: None,
        }
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Trigger {
    /// Any of these event kinds starts a run.
    #[serde(default)]
    pub types: Vec<String>,
    /// Project IDs a PR event must belong to; empty means every project.
    #[serde(default)]
    pub projects: Vec<String>,
    #[serde(default)]
    pub params: Map<String, Value>,
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum StepKind {
    #[default]
    Filter,
    Action,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
pub struct Step {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub kind: StepKind,
    #[serde(rename = "type", default)]
    pub node: String,
    #[serde(default)]
    pub params: Map<String, Value>,
    /// An action whose failure is recorded but does not stop the actions after it.
    #[serde(rename = "continueOnError", default)]
    pub continue_on_error: bool,
}

impl Step {
    pub fn text(&self, key: &str) -> &str {
        self.params.get(key).and_then(Value::as_str).unwrap_or("").trim()
    }
    pub fn flag(&self, key: &str) -> bool {
        self.params.get(key).and_then(Value::as_bool).unwrap_or(false)
    }
    pub fn number(&self, key: &str) -> Option<i64> {
        match self.params.get(key) {
            Some(Value::Number(n)) => n.as_i64(),
            Some(Value::String(s)) => s.trim().parse().ok(),
            _ => None,
        }
    }
    /// Where a Fix Version step takes its version from: `next` (the project's next unreleased
    /// version) or `template`. A step with no choice and a template names the template.
    pub fn version_source(&self) -> &str {
        match self.text("source") {
            "" if !self.text("template").is_empty() => "template",
            "" => "next",
            other => other,
        }
    }
    /// A list param, accepting either a JSON array or a comma/newline separated string.
    pub fn list(&self, key: &str) -> Vec<String> {
        list_value(self.params.get(key))
    }
}

pub fn list_value(value: Option<&Value>) -> Vec<String> {
    let items: Vec<String> = match value {
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_owned)
            .collect(),
        Some(Value::String(text)) => text.split([',', '\n']).map(str::to_owned).collect(),
        _ => Vec::new(),
    };
    items
        .into_iter()
        .map(|v| v.trim().to_owned())
        .filter(|v| !v.is_empty())
        .collect()
}

/// Something that happened, which pipelines may react to.
#[derive(Clone, Debug)]
pub struct Event {
    pub kind: String,
    /// Stable identity for the ledger: the same key never fires the same pipeline twice.
    pub key: String,
    pub at: DateTime<Utc>,
    /// The project the event belongs to; none for a Jira ticket no project claims.
    pub project: Option<Project>,
    pub pr: Option<Value>,
    pub ticket: Option<Value>,
}

impl Event {
    pub fn repo(&self) -> &str {
        self.pr
            .as_ref()
            .and_then(|pr| pr["repo"].as_str())
            .filter(|v| !v.is_empty())
            .or_else(|| self.project.as_ref().map(|project| project.repo.as_str()))
            .unwrap_or("")
    }
    pub fn subject(&self) -> String {
        if let Some(pr) = &self.pr {
            format!(
                "{}#{} {}",
                self.repo(),
                pr["number"].as_i64().unwrap_or(0),
                pr["title"].as_str().unwrap_or("")
            )
        } else if let Some(ticket) = &self.ticket {
            format!(
                "{} {}",
                ticket["key"].as_str().unwrap_or(""),
                ticket["summary"].as_str().unwrap_or("")
            )
        } else {
            self.kind.clone()
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RunMode {
    Dry,
    Live,
}

impl RunMode {
    pub fn as_str(self) -> &'static str {
        match self {
            RunMode::Dry => "dry",
            RunMode::Live => "live",
        }
    }
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StepResult {
    pub step_id: String,
    pub node: String,
    pub label: String,
    /// `passed`, `failed` (a filter stopped the chain), `planned`, `done`, `error`, `skipped`.
    pub status: String,
    pub detail: String,
    pub commands: Vec<String>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Trace {
    pub automation_id: String,
    pub automation_name: String,
    pub event_kind: String,
    pub event_key: String,
    pub subject: String,
    pub mode: String,
    pub trigger_matched: bool,
    pub trigger_detail: String,
    /// `completed`, `filtered`, `error`, `limited`; a scheduled run is `launching` until the app answers.
    pub status: String,
    pub steps: Vec<StepResult>,
    pub started_at: String,
    pub finished_at: String,
}
