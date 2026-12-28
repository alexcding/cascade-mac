//! One favorite identifies a provider, a model and an optional effort. The
//! picker's last choice is independent of shortcuts for saved combinations.
use super::*;

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize, PartialEq, Eq)]
pub struct Preset {
    pub provider: String,
    pub slug: String,
    #[serde(default)]
    pub effort: String,
}

// Local agent catalogs and provider.listModels describe the same ladder with
// different field names. Keep that conversion out of the two pickers.
pub fn efforts(model: &Value) -> impl Iterator<Item = (&str, &str)> {
    let (rows, id, label) = if model["efforts"].is_array() {
        (list(&model["efforts"]), "id", "name")
    } else {
        (list(&model["supportedReasoningEfforts"]), "value", "label")
    };
    rows.iter().filter_map(move |v| {
        let level = field(v, id);
        (!level.is_empty()).then(|| {
            (
                level,
                v[label].as_str().filter(|s| !s.is_empty()).unwrap_or(level),
            )
        })
    })
}

impl Preset {
    pub fn new(provider: &str, slug: &str) -> Self {
        Self {
            provider: provider.into(),
            slug: slug.into(),
            effort: String::new(),
        }
    }
    pub fn with_effort(mut self, level: &str) -> Self {
        self.effort = level.into();
        self
    }
    pub fn matches_model(&self, model: &Value) -> bool {
        !self.slug.is_empty() && (model["slug"] == self.slug || model["alias"] == self.slug)
    }
    pub fn listed(&self, model: &Value) -> bool {
        !self.slug.is_empty()
            && model["slug"] == self.slug
            && (self.effort.is_empty() || efforts(model).any(|(id, _)| id == self.effort))
    }
    pub fn title(&self) -> String {
        let agent = if self.provider == Agent::Claude.provider() {
            "Claude"
        } else {
            "Codex"
        };
        let mut title = format!("{agent} Model · {}", self.slug);
        if !self.effort.is_empty() {
            title.push_str(" · ");
            title.push_str(&self.effort)
        }
        title
    }
    pub fn display(&self) -> String {
        if self.effort.is_empty() {
            self.slug.clone()
        } else {
            format!("{} {}", self.slug, self.effort)
        }
    }
    fn effort_key(&self) -> &'static str {
        if self.provider == Agent::Claude.provider() {
            "effort"
        } else {
            "reasoningEffort"
        }
    }
    pub fn from_chat(selection: &Value) -> Self {
        let mut p = Self::new(field(selection, "provider"), field(selection, "model"));
        p.effort = field(&selection["options"], p.effort_key()).into();
        p
    }
    pub fn update_chat(&self, selection: &mut Value) {
        selection["model"] = json!(self.slug);
        if self.effort.is_empty() {
            if let Some(options) = selection.get_mut("options").and_then(Value::as_object_mut) {
                options.remove(self.effort_key());
            }
        } else {
            selection["options"][self.effort_key()] = json!(self.effort);
        }
    }
    // An exact effort wins. Default stands for any level the user hasn't
    // given its own preset, even when Default comes first in the list.
    pub fn active<'a>(&self, choices: impl Iterator<Item = &'a Self>) -> Option<&'a Self> {
        let mut default = None;
        for p in choices.filter(|p| p.provider == self.provider && p.slug == self.slug) {
            if p.effort == self.effort {
                return Some(p);
            }
            if p.effort.is_empty() {
                default = Some(p)
            }
        }
        default
    }
    pub fn step<'a>(order: &[&'a Self], current: Option<&Self>, delta: isize) -> Option<&'a Self> {
        let first = order.first()?;
        let Some(index) = current
            .and_then(|c| c.active(order.iter().copied()))
            .and_then(|active| order.iter().position(|p| *p == active))
        else {
            return Some(first);
        };
        Some(order[(index as isize + delta).rem_euclid(order.len() as isize) as usize])
    }
}

impl Model {
    // The selected row begins at the effort reported by this conversation.
    // An obsolete remembered effort must never apply behind a Default label.
    pub fn picker_preset(&self, row: &Value) -> Preset {
        let slug = field(row, "slug");
        let mut preset = Preset::new(self.model_provider(), slug);
        if let Some(current) = self
            .form
            .picker_selection
            .as_ref()
            .filter(|p| p.slug == slug)
        {
            preset.effort.clone_from(&current.effort);
        } else if let Some(level) = self.prefs.model_efforts.get(&preset.title()) {
            preset.effort.clone_from(level);
        }
        if !preset.listed(row) {
            preset.effort.clear();
        }
        preset
    }
    pub fn picked_model(&self) -> Preset {
        let slug = self.form.model.text.trim();
        self.form
            .models
            .iter()
            .find(|v| v["slug"] == slug)
            .map(|v| self.picker_preset(v))
            .unwrap_or_else(|| Preset::new(self.model_provider(), slug))
    }
    pub fn cycle_preset(&self, current: Option<&Preset>) -> Option<Preset> {
        let provider = self.model_provider();
        let catalog = &self.form.models;
        let order: Vec<_> = self
            .prefs
            .presets
            .iter()
            .filter(|p| p.provider == provider && catalog.iter().any(|v| p.listed(v)))
            .collect();
        if !order.is_empty() {
            return Preset::step(&order, current, self.form.cycle).cloned();
        }
        let defaults: Vec<_> = catalog
            .iter()
            .filter(|v| !field(v, "slug").is_empty())
            .take(if self.task().is_some() { 2 } else { usize::MAX })
            .map(|v| Preset::new(provider, field(v, "slug")))
            .collect();
        Preset::step(
            &defaults.iter().collect::<Vec<_>>(),
            current,
            self.form.cycle,
        )
        .cloned()
    }

    pub fn edit_preset(&mut self, old: Preset, new: Preset) -> bool {
        if !self.in_settings(Section::Shortcuts)
            || old.provider != new.provider
            || old == new
            || !self
                .settings
                .catalogs
                .get(&old.provider)
                .is_some_and(|models| models.iter().any(|v| new.listed(v)))
        {
            return false;
        }
        let Some(i) = self.prefs.presets.iter().position(|p| *p == old) else {
            return false;
        };
        if self.prefs.presets.contains(&new) {
            self.error = "That model and effort are already saved.".into();
            return false;
        }
        self.error.clear();
        if let Some(key) = self.prefs.shortcuts.remove(&old.title()) {
            self.prefs.shortcuts.insert(new.title(), key);
        }
        self.settings.recorders.remove(&old.title());
        self.prefs.presets[i] = new;
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn old_effort_and_binding_migrate_once() {
        let dir = tempfile::tempdir().unwrap();
        let base = Preset::new("codex", "astra");
        let high = base.clone().with_effort("high");
        let data = json!({"presets":[{"slug":"astra","provider":"codex"}],
            "shortcuts":{(base.title()):"cmd+shift+8","Dashboard":"cmd+shift+9"},
            "model_efforts":{(base.title()):"high"}});
        std::fs::write(dir.path().join("preferences.json"), data.to_string()).unwrap();
        let mut prefs = settings::Preferences::load(dir.path()).unwrap();
        assert_eq!(prefs.presets, std::slice::from_ref(&high));
        assert!(!prefs.shortcuts.contains_key(&base.title()));
        assert_eq!(prefs.shortcuts[&high.title()], "cmd+shift+8");
        assert_eq!(prefs.shortcuts["Dashboard"], "cmd+shift+9");
        prefs.presets.push(base.clone());
        prefs.shortcuts.insert(base.title(), "cmd+shift+7".into());
        prefs.save(dir.path()).unwrap();
        let restored = settings::Preferences::load(dir.path()).unwrap();
        assert_eq!(prefs, restored);
    }
    #[test]
    fn exact_effort_precedes_default_and_cycles_wrap() {
        let base = Preset::new("codex", "astra");
        let low = base.clone().with_effort("low");
        let high = base.clone().with_effort("high");
        let other = base.clone().with_effort("medium");
        let order = [&base, &low, &high];
        assert_eq!(Preset::step(&order, Some(&high), 1), Some(&base));
        assert_eq!(Preset::step(&order, Some(&other), -1), Some(&high));
        assert_eq!(Preset::step(&order, Some(&other), 1), Some(&low));
        assert_eq!(Preset::step(&order, None, -1), Some(&base));
    }
    #[test]
    fn both_chat_providers_use_their_own_options_and_preserve_other_traits() {
        for (provider, key) in [("codex", "reasoningEffort"), ("claudeAgent", "effort")] {
            let mut s = State::new();
            preview::workspace(&mut s);
            let id = s.model.thread().unwrap()["id"].clone();
            let thread = s
                .model
                .library
                .chats
                .iter_mut()
                .find(|c| c["id"] == id)
                .unwrap();
            thread["modelSelection"] = json!({"provider":provider,"model":"astra","options":{"fastMode":true,(key):"low"}});
            let base = Preset::new(provider, "astra");
            let low = base.clone().with_effort("low");
            let high = base.clone().with_effort("high");
            s.model.prefs.presets = vec![base.clone(), low, high.clone()];
            let (client, requests) = api::test_client();
            s.api = Some(client);
            let tx = &mut Tx::default();
            s.act(Action::CycleModel(1), tx);
            let read = requests.try_recv().unwrap();
            s.reply(read.target,Ok(json!({"models":[{"slug":"astra","supportedReasoningEfforts":[{"value":"low"},{"value":"high"}]}]})),tx);
            let write = requests.try_recv().unwrap();
            let mut selection = write.body["params"]["command"]["modelSelection"].clone();
            assert_eq!(Preset::from_chat(&selection), high);
            assert_eq!(selection["options"], json!({"fastMode":true,(key):"high"}));
            base.update_chat(&mut selection);
            assert_eq!(selection["options"], json!({"fastMode":true}));
        }
    }
    #[test]
    fn one_model_can_have_two_shortcuts_and_edits_retain_the_binding() {
        for size in [(760., 480.), (1000., 680.)] {
            let mut rt = app().headless_runtime(size, rune::Env::new(true, 1.));
            rt.update(|s, _| preview::preset_settings(s));
            rt.frame(0.);
            let base = Preset::new("codex", "GPT-5.5");
            let low = base.clone().with_effort("low");
            let high = base.clone().with_effort("high");
            let medium = base.clone().with_effort("medium");
            let key = "cmd+shift+8".parse::<rune::Shortcut>().unwrap().to_string();
            rt.update(|s, tx| {
                assert!(s.model.bind_key(low.title(), Some("cmd+shift+8".into())));
                assert!(!s.model.edit_preset(high.clone(), low.clone()));
                assert!(
                    !s.model
                        .edit_preset(high.clone(), base.clone().with_effort("missing"))
                );
                tx.scroll_center_in_instant("preferences-Shortcuts", "preset-effort-codex-1");
            });
            rt.frame(0.);
            rt.click("preset-effort-codex-1");
            rt.frame(0.);
            rt.resolve_popup(Some("medium")).unwrap();
            rt.frame(0.);
            let prefs = &rt.state.model.prefs;
            assert_eq!(prefs.presets, [low.clone(), medium.clone()]);
            assert_eq!(prefs.shortcuts[&medium.title()], "cmd+shift+9");
            assert_eq!(prefs.shortcuts[&low.title()], key);
            assert!(!prefs.shortcuts.contains_key(&high.title()));
            rt.click("preset-model-codex-1");
            rt.frame(0.);
            rt.resolve_popup(Some("GPT-5.4")).unwrap();
            rt.frame(0.);
            let different = Preset::new("codex", "GPT-5.4");
            assert_eq!(rt.state.model.prefs.presets[1], different);
            assert_eq!(
                rt.state.model.prefs.shortcuts[&different.title()],
                "cmd+shift+9"
            );
            rt.click("preset-remove-codex-1");
            rt.frame(0.);
            assert_eq!(rt.state.model.prefs.presets, std::slice::from_ref(&low));
            assert_eq!(rt.state.model.prefs.shortcuts[&low.title()], key);
            assert!(
                !rt.state
                    .model
                    .prefs
                    .shortcuts
                    .contains_key(&different.title())
            );
            rt.click("preset-add-codex");
            rt.frame(0.);
            rt.resolve_popup(Some("effort-0-high")).unwrap();
            rt.frame(0.);
            assert_eq!(rt.state.model.prefs.presets, [low, high]);
        }
    }

    #[test]
    fn picker_stars_the_visible_effort_independently_in_chat_and_terminal() {
        for task in [true, false] {
            let mut rt = app().headless_runtime((760., 480.), rune::Env::new(false, 1.));
            rt.update(|s, _| {
                if task {
                    preview::task_reply(s)
                } else {
                    preview::workspace(s)
                }
            });
            rt.frame(0.);
            rt.click("model-picker");
            rt.frame(0.);
            for level in ["low", "high", "low", ""] {
                rt.click("model-effort-0");
                rt.frame(0.);
                rt.resolve_popup(Some(level)).unwrap();
                rt.frame(0.);
                rt.click("model-star-0");
                rt.frame(0.);
            }
            let slug = if task { "GPT-6.3 Astra" } else { "GPT-5.5" };
            let base = Preset::new("codex", slug);
            assert_eq!(
                rt.state.model.prefs.presets,
                [base.clone().with_effort("high"), base]
            );
        }
    }
}
