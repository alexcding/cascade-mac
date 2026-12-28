//! Model changes are conversations with a particular live PTY. Re-check its
//! identity and the CLI's screen before every key, including after catalog I/O.
use super::*;
use std::collections::VecDeque;
mod paired;
pub(crate) use paired::{Control, ModelRequest};

impl Model {
    pub fn model_provider(&self) -> &str {
        if let Some(thread) = self.thread() {
            return field(&thread["modelSelection"], "provider");
        }
        self.task()
            .and_then(|t| Agent::for_cli(&t.cli))
            .map(Agent::provider)
            .unwrap_or_default()
    }
}
impl Agent {
    pub fn for_cli(cli: &str) -> Option<Self> {
        [Self::Claude, Self::Codex]
            .into_iter()
            .find(|a| a.cli() == cli)
    }
}
#[derive(PartialEq)]
pub struct Recipient {
    pub agent: Agent,
    page: Page,
    mount: uuid::Uuid,
    run: String,
    pid: u32,
    input: u64,
}

enum Step {
    Pick {
        heading: String,
        number: usize,
        label: String,
    },
    Claude {
        effort: Option<String>,
        previous: String,
    },
    ConfirmEffort(String),
    ConfirmCodex(String),
}
pub struct Switch {
    remote: Option<String>,
    recipient: Recipient,
    preset: menu::Preset,
    name: String,
    steps: VecDeque<Step>,
    deadline: f64,
}

pub(super) fn token(text: &str) -> bool {
    !text.is_empty()
        && !text.starts_with('-')
        && text
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_./:[]".contains(&b))
}
fn last_reply(rows: &[String]) -> &str {
    let Some(i) = rows.iter().rposition(|r| r.trim() == "❯") else {
        return "";
    };
    rows[..i.saturating_sub(1)]
        .iter()
        .rev()
        .map(|r| r.trim())
        .find(|r| !r.is_empty())
        .unwrap_or_default()
}
fn plan(
    agent: Agent,
    models: &[Value],
    slug: &str,
    chosen: &str,
    rows: &[String],
) -> Result<(String, VecDeque<Step>), &'static str> {
    let Some(index) = models
        .iter()
        .position(|m| m["id"] == slug && !slug.is_empty())
    else {
        return Err("That model isn’t in this CLI’s catalog.");
    };
    let model = &models[index];
    let levels = list(&model["efforts"]);
    let mut steps = VecDeque::new();
    if !chosen.is_empty() && !levels.iter().any(|l| l["id"] == chosen) {
        return Err("Choose an available effort for this model.");
    }
    match agent {
        Agent::Claude => {
            let alias = field(model, "alias");
            if !token(alias) || (!chosen.is_empty() && !token(chosen)) {
                return Err("Invalid model or effort alias.");
            }
            let effort = (!levels.is_empty())
                .then(|| if chosen.is_empty() { "auto" } else { chosen }.to_owned());
            steps.push_back(Step::Claude {
                effort,
                previous: last_reply(rows).into(),
            });
            Ok((format!("/model {alias}\r"), steps))
        }
        Agent::Codex => {
            let name = field(model, "name");
            let effort = if chosen.is_empty() {
                field(model, "defaultEffort")
            } else {
                chosen
            };
            let advanced = |v: &&Value| matches!(field(v, "id"), "max" | "ultra");
            let (deep, ordinary): (Vec<_>, Vec<_>) = levels.iter().partition(advanced);
            let deeper = matches!(effort, "max" | "ultra");
            let options = if deeper { &deep } else { &ordinary };
            let Some(pos) = options
                .iter()
                .position(|l| l["id"] == effort && !effort.is_empty())
            else {
                return Err("Choose a reasoning level for this model.");
            };
            if index >= 9 || pos >= 9 || (deeper && ordinary.len() >= 9) || name.is_empty() {
                return Err("This choice requires the picker in Terminal.");
            }
            steps.push_back(Step::Pick {
                heading: "Select Model and Effort".into(),
                number: index + 1,
                label: name.into(),
            });
            let heading = trf("Select Reasoning Level for %@", &[&name]);
            if deeper {
                steps.push_back(Step::Pick {
                    heading: heading.clone(),
                    number: ordinary.len() + 1,
                    label: "More reasoning".into(),
                });
            }
            steps.push_back(Step::Pick {
                heading,
                number: pos + 1,
                label: field(options[pos], "name").into(),
            });
            steps.push_back(Step::ConfirmCodex(effort.to_owned()));
            Ok(("/model\r".into(), steps))
        }
        Agent::Shell => Err("Choose an agent session."),
    }
}

impl State {
    // Hold repeated shortcuts over the terminal until the last modifier is
    // released. Only the final choice is allowed to request the CLI catalog.
    pub fn preview_preset(&mut self, action: &Action) -> bool {
        if !self.switch_keys
            || !self.model.work.terminal
            || self.model.form.sheet != Sheet::Closed
            || !matches!(action, Action::CycleModel(_) | Action::ApplyPreset(_))
        {
            return false;
        }
        if self.switching.is_some() {
            return true;
        }
        let Some(recipient) = self.model_recipient() else {
            return false;
        };
        let presets: Vec<_> = self
            .model
            .prefs
            .presets
            .iter()
            .filter(|p| p.provider == recipient.agent.provider())
            .collect();
        let pick = match action {
            Action::ApplyPreset(p) if presets.contains(&p) => p,
            Action::CycleModel(delta) if !presets.is_empty() => {
                let current = self
                    .held_model
                    .as_ref()
                    .filter(|(r, _)| r == &recipient)
                    .map(|(_, p)| p)
                    .or(self.shells[&recipient.page].selected_model.as_ref());
                menu::Preset::step(&presets, current, *delta).unwrap()
            }
            _ => return false,
        };
        self.held_model = Some((recipient, pick.clone()));
        true
    }
    pub fn release_model(&mut self, tx: &mut Tx) {
        let Some((recipient, pick)) = self.held_model.take() else {
            return;
        };
        if self.model_recipient().as_ref() != Some(&recipient) || !self.model.work.terminal {
            self.model.error =
                "The agent changed or is busy. Choose the model again when ready.".into();
        } else if self.shells[&recipient.page]
            .selected_model
            .as_ref()
            .and_then(|p| p.active(self.model.prefs.presets.iter()))
            != Some(&pick)
        {
            self.act(Action::ApplyPreset(pick), tx);
        }
    }
    // The status endpoint reads the latest recorded turn. Query on attachment
    // and after a turn, never on a frame or an interval. A local choice wins
    // until a newer turn supplies a fresh report.
    pub fn read_agent_status(&mut self) {
        if self.api.is_none() || self.switching.is_some() || self.model.model_provider().is_empty()
        {
            return;
        }
        let Some(sh) = self.shells.get(&self.model.page) else {
            return;
        };
        let read = Read::AgentStatus(sh.mount);
        if sh.pid.is_some()
            && sh.selected_model.is_none()
            && !self.model.folder().is_empty()
            && !self.model.requests.pending.contains_key(&read)
        {
            self.read(read, false)
        }
    }
    pub fn model_recipient(&self) -> Option<Recipient> {
        let agent = self.task_agent()?;
        let page = &self.model.page;
        let sh = self.shells.get(page)?;
        Some(Recipient {
            agent,
            page: page.clone(),
            mount: sh.mount,
            run: sh.run.clone(),
            pid: sh.pid?,
            input: sh.input_revision,
        })
    }

    pub fn terminal_models(&mut self, models: Vec<Value>, tx: &mut Tx) {
        let f = &mut self.model.form;
        // Preserve catalog order even when the shortcut order is different.
        f.models = models
            .into_iter()
            .map(|mut v| {
                if v.is_object() {
                    v["slug"] = v["id"].clone();
                }
                v
            })
            .collect();
        if f.models.is_empty() {
            self.model.error = "This CLI returned no models. Check Terminal and try again.".into();
            return;
        }
        let pick = if let Some(preset) = f.apply_model.take() {
            preset
        } else if f.cycle != 0 {
            let current = self
                .shells
                .get(&self.model.page)
                .and_then(|sh| sh.selected_model.as_ref());
            let pick = self.model.cycle_preset(current);
            self.model.form.cycle = 0;
            let Some(pick) = pick else { return };
            pick
        } else {
            return;
        };
        self.model.form.model = TextEdit::new(pick.slug.clone());
        self.start_model_switch(pick, tx)
    }
    pub fn start_model_switch(&mut self, preset: menu::Preset, tx: &mut Tx) {
        let f = &self.model.form;
        if f.sheet != Sheet::PickModel || self.switching.is_some() {
            return;
        }
        let Some(recipient) = self
            .model_recipient()
            .filter(|r| Some(r) == f.model_target.as_ref())
        else {
            self.model.error =
                "The session changed or is busy. Reopen Choose Model when it’s ready.".into();
            return;
        };
        if preset.slug != f.model.text || preset.provider != recipient.agent.provider() {
            return;
        }
        match self.prepare_switch(recipient, &f.models, preset, None, tx.clock()) {
            Ok(change) => self.begin_switch(change, tx),
            Err(reason) => self.model.error = reason.into(),
        }
    }
    fn prepare_switch(
        &self,
        recipient: Recipient,
        models: &[Value],
        mut preset: menu::Preset,
        remote: Option<String>,
        now: f64,
    ) -> Result<Switch, &'static str> {
        let shell = &self.shells[&recipient.page];
        let screen = shell.parser.screen();
        let rows: Vec<_> = screen.rows(0, screen.size().1).collect();
        if screen.scrollback() != 0
            || !recipient.agent.empty_prompt(&rows)
            || shell.delivery.is_some()
            || (recipient.page == self.model.page && self.choices.waiting())
        {
            return Err(
                "Could not confirm an empty agent prompt. Check Terminal before switching.",
            );
        }
        let (line, steps) = plan(recipient.agent, models, &preset.slug, &preset.effort, &rows)?;
        let model = models.iter().find(|v| v["id"] == preset.slug).unwrap();
        let name = field(model, "name").to_owned();
        if preset.effort.is_empty() {
            preset.effort = field(model, "defaultEffort").to_owned()
        }
        if !shell.agent_keys(recipient.agent, line.into_bytes()) {
            return Err("The terminal closed before switching.");
        }
        Ok(Switch {
            recipient,
            preset,
            name,
            steps,
            deadline: now + 5.,
            remote,
        })
    }
    fn begin_switch(&mut self, change: Switch, tx: &mut Tx) {
        // A partial switch may already have changed the model even if the
        // effort picker never appears. Don't keep displaying the old one.
        self.model
            .requests
            .pending
            .remove(&Read::AgentStatus(change.recipient.mount));
        self.shells
            .get_mut(&change.recipient.page)
            .unwrap()
            .selected_model = None;
        if change.remote.is_none() {
            self.act(Action::Show(Sheet::Closed), tx);
        }
        tx.wake_at(change.deadline);
        self.switching = Some(change);
        self.sync_menu()
    }
    pub fn advance_model(&mut self, now: f64, changed: bool, tx: &mut Tx) -> bool {
        const FAILED: &str = "Model change unconfirmed. Check the model and effort in Terminal.";
        let Some(mut s) = self.switching.take() else {
            return false;
        };
        let remote = s.remote.is_some();
        let page = &s.recipient.page;
        let matching = if remote {
            self.host_model_recipient(page).as_ref() == Some(&s.recipient)
        } else if self.model.form.sheet != Sheet::Closed || self.model.page != *page {
            self.sync_menu();
            return true;
        } else {
            self.model_recipient().as_ref() == Some(&s.recipient)
        };
        let outcome = if now >= s.deadline || !matching {
            Err(FAILED)
        } else if changed {
            let sh = self.shells.get_mut(page).unwrap();
            let screen = sh.parser.screen();
            let rows: Vec<_> = screen.rows(0, screen.size().1).collect();
            if screen.scrollback() != 0 {
                Err(FAILED)
            } else if let Some(bytes) = s.next(&rows) {
                if !bytes.is_empty() && !sh.agent_keys(s.recipient.agent, bytes) {
                    Err("Terminal closed during the model change.")
                } else if s.steps.is_empty() {
                    sh.selected_model = Some(s.preset.clone());
                    Ok(Value::Null)
                } else {
                    s.deadline = now + 5.;
                    tx.wake_at(s.deadline);
                    self.switching = Some(s);
                    return false;
                }
            } else {
                self.switching = Some(s);
                return false;
            }
        } else {
            self.switching = Some(s);
            return false;
        };
        if let Some(key) = s.remote {
            self.answer_host(&key, outcome.map_err(String::from));
        } else if let Err(reason) = outcome {
            self.model.error = reason.into()
        }
        self.sync_menu();
        true
    }
}

impl Switch {
    pub fn uses(&self, page: &Page) -> bool {
        &self.recipient.page == page
    }
    fn next(&mut self, rows: &[String]) -> Option<Vec<u8>> {
        let r = &self.recipient;
        let mut keys = Vec::new();
        match self.steps.front()? {
            Step::Pick {
                heading,
                number,
                label,
            } => {
                let menu = choices::Menu::read(r.page.clone(), r.pid, r.run.clone(), rows, true)?;
                if menu.title != *heading || label.is_empty() {
                    return None;
                }
                let text = menu
                    .items
                    .get(number - 1)?
                    .strip_prefix(&format!("{number}. "))?;
                let rest = text.strip_prefix(label)?;
                if !(rest.is_empty()
                    || rest.starts_with("  ")
                    || rest.starts_with(" (")
                    || rest.starts_with('…'))
                {
                    return None;
                }
                keys.push(b'0' + *number as u8);
            }
            Step::ConfirmCodex(effort) => {
                if !r.agent.empty_prompt(rows) {
                    return None;
                }
                let idx = rows.iter().rposition(|row| row.starts_with('›'))?;
                if !rows[idx + 1..].iter().any(|l| {
                    let text = l.trim();
                    [&self.name, &self.preset.slug].iter().any(|model| {
                        text.strip_prefix(model.as_str())
                            .and_then(|s| s.strip_prefix(' '))
                            .and_then(|s| s.split_whitespace().next())
                            .is_some_and(|level| level.eq_ignore_ascii_case(effort))
                    })
                }) {
                    return None;
                }
            }
            Step::Claude { effort, previous } => {
                let reply = last_reply(rows);
                let name = reply
                    .trim_start_matches(['⎿', ' '])
                    .strip_prefix("Set model to ")?;
                if !r.agent.empty_prompt(rows)
                    || reply == previous
                    || ![&self.name, &self.preset.slug].iter().any(|model| {
                        !model.is_empty()
                            && name
                                .strip_prefix(model.as_str())
                                .is_some_and(|rest| rest.is_empty() || rest.starts_with(" ("))
                    })
                {
                    return None;
                }
                if let Some(level) = effort {
                    keys = format!("/effort {level}\r").into_bytes();
                    self.steps.push_back(Step::ConfirmEffort(level.clone()));
                }
            }
            Step::ConfirmEffort(level) => {
                let reply = last_reply(rows).trim_start_matches(['⎿', ' ']);
                if !r.agent.empty_prompt(rows)
                    || !reply
                        .strip_prefix("Set effort to ")
                        .and_then(|s| s.split_whitespace().next())
                        .is_some_and(|reported| reported.eq_ignore_ascii_case(level))
                {
                    return None;
                }
            }
        }
        self.steps.pop_front();
        Some(keys)
    }
}

#[cfg(test)]
mod tests;
