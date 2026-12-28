//! Unsaved edits live by automation ID. A saved mode change must never
//! publish a draft, even when the user temporarily left the editor.
use super::*;

pub(crate) const CHANGED: &str =
    "This automation changed while you were editing. Revert to its latest version before saving.";

pub(super) fn scheduled(project: bool) -> Value {
    let mut data = json!({
        "kind":"schedule","mode":"off",
        "name": if project {tr("New project automation")} else {tr("New scheduled automation")},
        "schedule":{"workspace":"new","session":"fresh","repeat":"weekdays","time":"09:00",
        "days":[1],"everyHours":1,"cron":"","graceMinutes":720,"precheck":"","precheckTimeout":60,
        "branch":"","prompt":""}
    });
    if project {
        data["schedule"]["acpCheck"] = json!("");
    }
    data
}
fn source(v: &Value) -> Value {
    let mut data = v.clone();
    if let Some(o) = data.as_object_mut() {
        o.remove("lastRun");
        o.remove("nextRun");
    }
    data
}
#[derive(Default)]
pub struct Runs {
    pub items: Vec<Value>,
    pub expanded: std::collections::HashSet<i64>,
}
impl Runs {
    pub fn replace(&mut self, id: &str, mut items: Vec<Value>) {
        items.retain(|v| v["automationId"] == id && v["id"].is_i64());
        self.expanded
            .retain(|seq| items.iter().any(|v| v["id"] == *seq));
        self.items = items;
    }
}
impl Draft {
    pub fn fresh(&self) -> bool {
        field(&self.base, "id").is_empty()
    }
    pub fn current(&self, library: &Library) -> bool {
        self.fresh()
            || library
                .automations
                .iter()
                .find(|v| v["id"] == self.key)
                .is_some_and(|v| source(v) == self.base)
    }
    pub fn dirty(&self) -> bool {
        self.fresh()
            || self.base != self.data
            || self.fields.iter().any(|p| p.edit.text != p.original)
    }
    pub fn needs_test(&self) -> bool {
        self.schedule()
            && self
                .fields
                .iter()
                .any(|p| p.key == "/schedule/acpCheck" && p.edit.text.trim().is_empty())
    }
    pub fn value(&self, path: &str) -> &str {
        self.fields
            .iter()
            .find(|p| p.key == path)
            .map_or("", |p| p.edit.text.as_str())
    }
    pub fn shown(&self, path: &str) -> bool {
        if !self.schedule() {
            return true;
        }
        let repeat = self.value("/schedule/repeat");
        match path {
            "/schedule/time" => matches!(repeat, "daily" | "weekdays" | "weekly" | "hours"),
            "/schedule/days" => repeat == "weekly",
            "/schedule/cron" => repeat == "cron",
            "/schedule/everyHours" => repeat == "hours",
            "/schedule/branch" => self.value("/schedule/workspace") == "worktree",
            "/schedule/session" | "/schedule/workspace" => {
                self.data["schedule"]["acpCheck"].is_null()
            }
            _ => true,
        }
    }
}
impl Model {
    pub(super) fn manage_automations(
        &mut self,
        cmd: &Command,
        effects: &mut Effects<Effect>,
    ) -> Result<bool, String> {
        use Command::*;
        let ui = &mut self.automation;
        let saved = |id: &str| {
            self.library
                .automations
                .iter()
                .find(|v| v["id"] == id && !id.is_empty())
        };
        if ui.deleting.is_some() && !matches!(cmd, Keep | ConfirmDelete) {
            return Ok(true);
        }
        match cmd {
            ShowRuns(show) => {
                let Some(d) = ui.draft.as_mut().filter(|d| !d.fresh()) else {
                    return Ok(true);
                };
                let read = Read::RunHistory(d.key.clone());
                if *show {
                    d.runs.get_or_insert_with(Runs::default);
                    effects.push(Effect::Read(read, false));
                } else {
                    self.requests.pending.remove(&read);
                    d.runs = None;
                }
            }
            ExpandRun(id) => {
                if let Some(runs) = ui.draft.as_mut().and_then(|d| d.runs.as_mut())
                    && runs.items.iter().any(|v| v["id"] == *id)
                    && !runs.expanded.remove(id)
                {
                    runs.expanded.insert(*id);
                }
            }
            Back => {
                self.requests.pending.remove(&Read::Samples);
                ui.history = None;
                self.requests
                    .pending
                    .retain(|r, _| !matches!(r, Read::RunHistory(_)));
                if let Some(mut draft) = ui.draft.take()
                    && draft.dirty()
                {
                    draft.result = None;
                    draft.runs = None;
                    draft.samples = None;
                    draft.preview_sample = None;
                    ui.aside.push(draft);
                }
            }
            Revert => {
                let Some(d) = &ui.draft else { return Ok(true) };
                self.requests
                    .pending
                    .remove(&Read::RunHistory(d.key.clone()));
                let latest = saved(&d.key).cloned();
                self.requests.pending.remove(&Read::Samples);
                self.automation.draft = latest.map(|v| Draft::new(v, self));
            }
            Open(key) if ui.draft.is_none() => {
                ui.history = None;
                if let Some(i) = ui.aside.iter().position(|d| d.key == *key) {
                    ui.draft = Some(ui.aside.remove(i));
                } else {
                    let value = saved(key)
                        .ok_or("This automation is no longer in the list.")?
                        .clone();
                    self.automation.draft = Some(Draft::new(value, self));
                }
            }
            Discard(key) if ui.draft.is_none() => {
                ui.aside.retain(|d| d.key != *key);
            }
            Mode(id, enabled) if ui.draft.is_none() => {
                let mut data =
                    source(saved(id).ok_or("This automation is no longer in the list.")?);
                if (data["mode"] == "live") == *enabled {
                    return Ok(true);
                }
                data["mode"] = json!(if *enabled { "live" } else { "off" });
                effects.push(Effect::Pipeline(WriteKind::Mode, data));
            }
            AskDelete(id) => {
                let item = saved(id).ok_or("This automation is no longer in the list.")?;
                if ui
                    .draft
                    .as_ref()
                    .is_some_and(|d| d.key != *id || !d.current(&self.library))
                {
                    return Err(CHANGED.into());
                }
                ui.deleting = Some(source(item));
            }
            Keep => ui.deleting = None,
            ConfirmDelete => {
                let Some(candidate) = ui.deleting.take() else {
                    return Ok(true);
                };
                let id = field(&candidate, "id");
                if saved(id).is_none_or(|v| source(v) != candidate) {
                    return Err("The automation changed. Check it again before deleting.".into());
                }
                effects.push(Effect::Pipeline(WriteKind::Delete(id.into()), Value::Null));
            }
            Resume if ui.draft.is_none() && self.settings.forwarders["paused"] == true => {
                effects.push(Effect::Pipeline(WriteKind::Resume, json!({"paused":false})));
            }
            _ => return Ok(false),
        }
        Ok(true)
    }

    pub fn saved_automation(&mut self, kind: WriteKind, value: Value) {
        self.requests
            .pending
            .retain(|r, _| !matches!(r, Read::RunHistory(_) | Read::Samples));
        let ui = &mut self.automation;
        let list = &mut self.library.automations;
        if let WriteKind::Delete(id) = kind {
            list.retain(|item| item["id"] != id);
            ui.aside.retain(|d| d.key != id);
            if ui.draft.as_ref().is_some_and(|d| d.key == id) {
                ui.draft = None;
            }
            return;
        }
        let id = field(&value, "id");
        if id.is_empty() {
            self.error = "The server did not return the saved automation.".into();
            return;
        }
        if kind == WriteKind::Mode {
            if let Some(d) = ui.aside.iter_mut().find(|d| d.key == id) {
                // Only rebase a draft still based on the saved version.
                // Preserve invalid, half-entered fields and their editor state.
                if d.current(&self.library) {
                    d.base = source(&value);
                    for k in ["mode", "armedAt", "updatedAt"] {
                        if let Some(v) = value.get(k) {
                            d.data[k] = v.clone();
                        }
                    }
                }
            }
        } else {
            ui.draft = None;
        }
        if self.automation_filter != 0 {
            self.automation_filter = if value["mode"] == "live" { 1 } else { 2 };
        }
        let list = &mut self.library.automations;
        if let Some(item) = list.iter_mut().find(|item| item["id"] == id) {
            *item = value;
        } else {
            list.push(value);
        }
    }
}

pub struct Section<'a> {
    pub name: &'a str,
    pub items: Vec<Item<'a>>,
}
pub struct Item<'a> {
    pub key: &'a str,
    pub title: &'a str,
    pub schedule: bool,
    pub project_run: bool,
    pub summary: String,
    pub project: String,
    pub next: &'a str,
    pub last: &'a Value,
    pub live: bool,
    pub fresh: bool,
    pub edited: bool,
    pub template: Option<usize>,
}

fn when(s: &Value) -> String {
    let time = s["time"].as_str().unwrap_or("09:00");
    match field(s, "repeat") {
        "hours" => match s["everyHours"].as_u64().unwrap_or(1) {
            1 => "Hourly".into(),
            n => trf("Every %@ hours", &[&n]),
        },
        "daily" => trf("Daily at %@", &[&time]),
        "weekly" => {
            let days = list(&s["days"])
                .iter()
                .filter_map(Value::as_u64)
                .filter_map(|n| {
                    ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
                        .get(n.checked_sub(1)? as usize)
                        .copied()
                })
                .collect::<Vec<_>>()
                .join(", ");
            if days.is_empty() {
                trf("Weekly at %@", &[&time])
            } else {
                format!("{days} at {time}")
            }
        }
        "cron" => field(s, "cron").into(),
        _ => trf("Weekdays at %@", &[&time]),
    }
}
impl Model {
    pub fn automation_sections<'a>(&'a self) -> Vec<Section<'a>> {
        let ui = &self.automation;
        let query = self.automation_query.text.trim().to_lowercase();
        let triggers = list(&ui.catalog["triggers"]);
        let mut sections: Vec<Section<'_>> = vec![];
        let mut insert = |group: &'a str, item: Item<'a>| {
            if (!query.is_empty()
                && !item.title.to_lowercase().contains(&query)
                && !item.summary.to_lowercase().contains(&query))
                || item.template.is_none()
                    && matches!((self.automation_filter, item.live), (1, false) | (2, true))
            {
                return;
            }
            if let Some(s) = sections.iter_mut().find(|s| s.name == group) {
                s.items.push(item)
            } else {
                sections.push(Section {
                    name: group,
                    items: vec![item],
                });
            }
        };
        let section = |a: &Value| {
            if a["kind"] == "schedule" {
                return "Scheduled";
            }
            list(&a["trigger"]["types"])
                .first()
                .and_then(Value::as_str)
                .and_then(|ty| node(&ui.catalog, "triggers", ty))
                .and_then(|v| v["group"].as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("Other")
        };
        if self.library.automations.is_empty() && ui.aside.is_empty() {
            for (i, template) in list(&ui.catalog["templates"]).iter().enumerate() {
                let a = &template["automation"];
                insert(
                    section(a),
                    Item {
                        key: field(template, "id"),
                        title: said(template, "name"),
                        schedule: a["kind"] == "schedule",
                        project_run: !a["schedule"]["acpCheck"].is_null(),
                        summary: said(template, "summary").into(),
                        project: String::new(),
                        next: "",
                        last: &Value::Null,
                        live: false,
                        fresh: false,
                        edited: false,
                        template: Some(i),
                    },
                );
            }
        } else {
            let saved = self.library.automations.iter().map(|a| {
                let key = field(a, "id");
                (key, a, ui.aside.iter().find(|d| d.key == key))
            });
            let new = ui
                .aside
                .iter()
                .filter(|d| d.fresh() || !self.library.automations.iter().any(|a| a["id"] == d.key))
                .map(|d| (d.key.as_str(), &d.data, Some(d)));
            for (key, a, draft) in saved.chain(new) {
                let fresh = draft.is_some_and(Draft::fresh);
                let title = if fresh {
                    draft.unwrap().value("/name")
                } else {
                    field(a, "name")
                };
                let schedule = a["kind"] == "schedule";
                let project_name = |id: &str| {
                    self.library
                        .projects
                        .iter()
                        .find(|p| p.info.id == id)
                        .map(|p| p.info.name.as_str())
                };
                let (summary, project) = if schedule {
                    let s = &a["schedule"];
                    (
                        when(s),
                        project_name(field(s, "project")).unwrap_or("—").to_owned(),
                    )
                } else {
                    let trigger = &a["trigger"];
                    let names = list(&trigger["types"])
                        .iter()
                        .filter_map(Value::as_str)
                        .map(|ty| {
                            node(&ui.catalog, "triggers", ty)
                                .and_then(|s| s["label"].as_str())
                                .unwrap_or(ty)
                        })
                        .collect::<Vec<_>>()
                        .join(", ");
                    let ids = list(&trigger["projects"]);
                    let project = if ids.is_empty() {
                        "All projects".into()
                    } else {
                        ids.iter()
                            .filter_map(Value::as_str)
                            .map(|id| project_name(id).unwrap_or(id))
                            .collect::<Vec<_>>()
                            .join(", ")
                    };
                    (names, project)
                };
                insert(
                    section(a),
                    Item {
                        key,
                        title: if title.is_empty() {
                            "Untitled automation"
                        } else {
                            title
                        },
                        schedule,
                        project_run: schedule && !a["schedule"]["acpCheck"].is_null(),
                        summary,
                        project,
                        next: field(a, "nextRun"),
                        last: &a["lastRun"],
                        live: a["mode"] == "live",
                        fresh,
                        edited: draft.is_some() && !fresh,
                        template: None,
                    },
                );
            }
        }
        sections.sort_by_key(|s| {
            if s.name == "Scheduled" {
                0
            } else {
                triggers
                    .iter()
                    .position(|t| t["group"] == s.name)
                    .unwrap_or(triggers.len())
                    + 1
            }
        });
        sections
    }
}

#[cfg(test)]
mod tests;
