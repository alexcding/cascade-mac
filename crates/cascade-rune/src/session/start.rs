//! The New Session composer owns its catalogs. A new conversation takes an
//! immutable copy of the prompt and verified launch options across creation.
use super::*;
use menu::Preset;
pub mod link;

#[derive(Default)]
pub struct Chooser {
    pub open: bool,
    pub starred: bool,
    pub filter: TextEdit,
    pub highlighted: Option<usize>,
    pub dragging: Option<usize>,
    catalogs: HashMap<Agent, Vec<Value>>,
}

impl Chooser {
    pub fn reset_search(&mut self) {
        self.filter = TextEdit::default();
        self.highlighted = None;
        self.dragging = None;
    }
}

impl Form {
    pub fn catalog(&self, agent: Agent) -> &[Value] {
        match self.sheet {
            Sheet::Task => self
                .chooser
                .catalogs
                .get(&agent)
                .map(Vec::as_slice)
                .unwrap_or_default(),
            Sheet::Chat if self.agent != agent => &[],
            _ => &self.models,
        }
    }

    pub fn set_catalog(&mut self, agent: Agent, rows: Vec<Value>) {
        if self.sheet != Sheet::Task || agent == Agent::Shell {
            return;
        }
        let rows = rows
            .into_iter()
            .filter_map(|mut row| {
                if !models::token(field(&row, "id")) || !models::token(field(&row, "alias")) {
                    return None;
                }
                row["slug"] = row["id"].clone();
                Some(row)
            })
            .collect();
        self.chooser.catalogs.insert(agent, rows);
    }
}

impl Agent {
    pub fn for_provider(provider: &str) -> Option<Self> {
        [Self::Claude, Self::Codex]
            .into_iter()
            .find(|a| a.provider() == provider)
    }
}

impl Model {
    pub fn load_start_models(&self, effects: &mut rune::machine::Effects<Effect>) {
        let f = &self.form;
        if f.sheet != Sheet::Task {
            return;
        }
        for agent in [Agent::Claude, Agent::Codex] {
            let current = f.agent == agent
                && (f.chooser.open || self.prefs.launch_choices.contains_key(agent.cli()));
            let starred = f.chooser.open
                && f.chooser.starred
                && self
                    .prefs
                    .presets
                    .iter()
                    .any(|p| p.provider == agent.provider());
            let read = Read::StartModels(agent);
            if (current || starred)
                && f.catalog(agent).is_empty()
                && !self.requests.pending.contains_key(&read)
            {
                effects.push(Effect::Read(read, false));
            }
        }
    }
    pub fn waiting_for_launch(&self) -> bool {
        let agent = self.form.agent;
        self.form.sheet == Sheet::Task
            && self.prefs.launch_choices.contains_key(agent.cli())
            && self
                .requests
                .pending
                .contains_key(&Read::StartModels(agent))
    }

    pub fn start_selection(&self, agent: Agent) -> Option<Preset> {
        let f = &self.form;
        if agent == Agent::Shell {
            return None;
        }
        if f.sheet == Sheet::Chat {
            if f.agent != agent || f.model.text.is_empty() {
                return None;
            }
            return Some(
                f.picker_selection
                    .clone()
                    .filter(|p| p.slug == f.model.text)
                    .unwrap_or_else(|| Preset::new(agent.provider(), f.model.text.trim())),
            );
        }
        let saved = self.prefs.launch_choices.get(agent.cli())?;
        if saved.provider != agent.provider() {
            return None;
        }
        let row = f.catalog(agent).iter().find(|v| saved.matches_model(v))?;
        let mut choice = Preset::new(agent.provider(), field(row, "id")).with_effort(&saved.effort);
        if !choice.listed(row) || !models::token(&choice.effort) {
            choice.effort.clear();
        }
        Some(choice)
    }
    pub fn choose_start(
        &mut self,
        agent: Agent,
        choice: Option<Preset>,
        explicit_effort: bool,
    ) -> bool {
        let current = self.start_selection(agent);
        let f = &mut self.form;
        if !f.start() || !f.chooser.open || (agent != f.agent && !f.chooser.starred) {
            return false;
        }
        if let Some(p) = &choice
            && (agent.provider() != p.provider
                || !f.catalog(agent).iter().any(|v| p.listed(v))
                || (!p.effort.is_empty() && !models::token(&p.effort)))
        {
            return false;
        }
        // Picking a new model with a ladder leaves its effort control available.
        let keep_open = explicit_effort
            || !f.chooser.starred
                && choice.as_ref().map(|p| &p.slug) != current.as_ref().map(|p| &p.slug)
                && choice.as_ref().is_some_and(|p| {
                    f.catalog(agent)
                        .iter()
                        .any(|v| p.listed(v) && menu::efforts(v).next().is_some())
                });
        if f.sheet == Sheet::Chat {
            let Some(p) = choice else {
                return false;
            };
            f.model = TextEdit::new(p.slug.clone());
            f.picker_selection = Some(p);
            f.chooser.open = keep_open;
            return false;
        }
        f.agent = agent;
        f.chooser.open = keep_open;
        if let Some(p) = choice {
            self.prefs.launch_choices.insert(agent.cli().into(), p);
        } else {
            self.prefs.launch_choices.remove(agent.cli());
        }
        true
    }

    pub fn task_launch(&self) -> Launch {
        let agent = self.form.agent;
        let choice = self.start_selection(agent).and_then(|p| {
            let row = self
                .form
                .catalog(agent)
                .iter()
                .find(|v| v["id"] == p.slug)?;
            Some((field(row, "alias").to_owned(), p.effort))
        });
        Launch {
            agent,
            prompt: if self.form.names_branch() {
                String::new()
            } else {
                self.form.task_message()
            },
            choice,
        }
    }
}

pub struct Launch {
    agent: Agent,
    prompt: String,
    choice: Option<(String, String)>,
}
impl Launch {
    pub fn append(&self, agent: Agent, cmd: &mut CommandBuilder) {
        if agent != self.agent || agent == Agent::Shell {
            return;
        }
        if let Some((alias, level)) = &self.choice {
            match agent {
                Agent::Claude => {
                    cmd.args(["--model", alias]);
                    if !level.is_empty() {
                        cmd.args(["--effort", level]);
                    }
                }
                Agent::Codex => {
                    cmd.args(["-m", alias]);
                    if !level.is_empty() {
                        cmd.args(["-c", &format!("model_reasoning_effort=\"{level}\"")]);
                    }
                }
                Agent::Shell => return,
            }
        }
        if !self.prompt.is_empty() {
            cmd.args(["--", &self.prompt]);
        }
    }
    pub(super) fn plain(agent: Agent, prompt: &str) -> Self {
        Self {
            agent,
            prompt: prompt.into(),
            choice: None,
        }
    }
}

#[cfg(test)]
mod tests;
