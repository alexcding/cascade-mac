//! Preferences owned by this client live separately from the backend config draft.
//! Only keys changed in the draft are posted, including when a sync arrives mid-edit.
use super::*;
pub mod activity;
pub mod bindings;
mod management;
mod persistence;
pub use management::{Operation, PairTarget, Pairing};
pub use persistence::Persistence;
use rune::ColorScheme;
use std::{fs, path::Path};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Section {
    #[default]
    General,
    Browser,
    Worktrees,
    Terminal,
    Editor,
    Integrations,
    Voice,
    Shortcuts,
    Remote,
    System,
    Activity,
}
impl Section {
    pub const ALL: [(Self, &'static str, &'static str, &'static str); 11] = [
        (Self::General, "General", "gear", "general"),
        (Self::Browser, "Browser", "globe", "browser"),
        (Self::Worktrees, "Worktrees", "branch", "worktrees"),
        (Self::Terminal, "Terminal", "tool-terminal", "terminal"),
        (Self::Editor, "Text Editor", "file-text", "editor"),
        (Self::Integrations, "Integrations", "puzzle", "integrations"),
        (Self::Voice, "Voice", "audio-lines", "voice"),
        (Self::Shortcuts, "Shortcuts", "keyboard", "shortcuts"),
        (Self::Remote, "Remote", "display", "remote"),
        (Self::System, "System", "cpu", "system"),
        (Self::Activity, "Activity", "clock", "activity"),
    ];
    pub fn read(self) -> Option<Read> {
        match self {
            Self::General => Some(Read::Sounds),
            Self::Worktrees => Some(Read::Worktrees),
            Self::Integrations => Some(Read::Tools),
            Self::Remote => Some(Read::Remote),
            Self::Activity => Some(Read::Logs),
            Self::System => Some(Read::Database),
            _ => None,
        }
    }
}
#[derive(serde::Serialize, serde::Deserialize, Default, Clone, Debug, PartialEq)]
#[serde(default)]
pub struct Preferences {
    pub tickets: tickets::Options,
    pub pulls: pulls::Options,
    pub block_ads: bool,
    pub external_links: bool,
    pub restore_tabs: bool,
    pub remember_history: bool,
    pub sleep_tabs: bool,
    pub review: Value,
    pub share_pages: bool,
    pub keep_awake: bool,
    pub bookmarks: Vec<String>,
    pub bookmark_titles: HashMap<String, String>,
    pub sidebar: sidebar::Options,
    pub appearance: String,
    pub git_client: String,
    pub git_command: String,
    pub agent: Agent,
    pub usage_agent: Agent,
    pub terminal_face: String,
    pub editor_face: String,
    pub editor_theme: themes::Pair,
    pub terminal_theme: themes::Pair,
    pub file_icon_theme: Option<String>,
    pub terminal_bindings: bindings::Bindings,
    pub terminal_weight: Option<u16>,
    pub terminal_size: Option<u8>,
    pub thick: Option<bool>,
    pub terminal_strength: Option<u8>,
    pub desktop: desktop::Preferences,
    pub hide_voice_button: bool,
    pub fast_voice: bool,
    pub live_voice: bool,
    pub voice_other_apps: bool,
    pub voice_pointer: bool,
    pub quiet_voice: bool,
    pub voice_followups: bool,
    pub disable_voice_pictures: bool,
    pub hide_voice_captions: bool,
    pub local_pty: bool,
    pub codex_yolo: bool,
    pub editor_size: Option<u8>,
    /// Tenths above or below the default chat scale. Both chat columns share it.
    pub chat_zoom: i8,
    pub presets: Vec<menu::Preset>,
    pub launch_choices: HashMap<String, menu::Preset>,
    #[serde(rename = "picker_efforts")]
    pub model_efforts: HashMap<String, String>,
    #[serde(rename = "model_efforts", skip_serializing)]
    previous_efforts: HashMap<String, String>,
    pub shortcuts: HashMap<String, String>,
}
impl Preferences {
    /// A new profile opens the Live call panel first, like the Mac client.
    /// Opening this panel never starts recording. Existing profiles keep
    /// their saved choice, including profiles predating this setting.
    pub fn first_run() -> Self {
        Self {
            live_voice: true,
            ..Self::default()
        }
    }
    pub fn chat_body(&self) -> f32 {
        14. * (10 + self.chat_zoom.clamp(-5, 20)) as f32 / 10.
    }
    pub fn terminal_size(&self) -> u8 {
        self.terminal_size.unwrap_or(13).clamp(9, 20)
    }
    pub fn load(dir: &Path) -> std::io::Result<Self> {
        match fs::read(dir.join("preferences.json")) {
            Ok(bytes) => {
                let mut prefs: Self = serde_json::from_slice(&bytes)?;
                // Earlier builds shared one effort between the picker and every
                // shortcut for that model. Move its binding only once.
                let previous = std::mem::take(&mut prefs.previous_efforts);
                for preset in &mut prefs.presets {
                    let old = preset.title();
                    if preset.effort.is_empty()
                        && let Some(level) = previous.get(&old)
                    {
                        preset.effort = level.clone();
                        if let Some(key) = prefs.shortcuts.remove(&old) {
                            prefs.shortcuts.insert(preset.title(), key);
                        }
                    }
                }
                prefs.model_efforts.extend(previous);
                Ok(prefs)
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Self::first_run()),
            Err(e) => Err(e),
        }
    }
    pub fn save(&self, dir: &Path) -> std::io::Result<()> {
        fs::create_dir_all(dir)?;
        use std::io::Write;
        let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
        tmp.write_all(&serde_json::to_vec_pretty(self)?)?;
        tmp.persist(dir.join("preferences.json"))?;
        Ok(())
    }
}
impl State {
    pub fn load_preferences(&mut self, tx: &mut Tx) {
        match Preferences::load(&api::data_dir()) {
            Ok(p) => {
                let m = &mut self.model;
                m.code_size = p.editor_size.unwrap_or(12).clamp(9, 20);
                m.scheme = match p.appearance.as_str() {
                    "Dark" => ColorScheme::Dark,
                    "Light" => ColorScheme::Light,
                    _ => ColorScheme::System,
                };
                if p.restore_tabs
                    && let Err(e) = m.browser.restore(&api::data_dir())
                {
                    m.error = trf("Could not restore workspace tabs. %@", &[&e]);
                }
                if p.remember_history
                    && let Err(e) = m.browser.restore_history(&api::data_dir())
                {
                    m.error = trf("Could not restore browsing history. %@", &[&e]);
                }
                self.preferences.tray_agent = p.usage_agent;
                m.prefs = p;
                tx.set_color_scheme(m.scheme);
            }
            Err(e) => self.model.error = trf("Could not open preferences. %@", &[&e]),
        }
    }
}
#[derive(Default)]
pub struct Settings {
    pub activity: activity::Activity,
    pub desktop: desktop::Status,
    pub section: Section,
    pub sidebar_hidden: bool,
    pub sidebar_width: Option<f32>,
    pub bindings: bindings::Rows,
    pub preview_dark: Option<bool>,
    pub draft: Draft,
    pub loaded: bool,
    pub database: Value,
    pub tools: Value,
    pub forwarders: Value,
    pub worktrees: Value,
    pub remote: Value,
    /// Separate, session-only consent for paired viewers to operate task pages.
    pub page_control: bool,
    pub clients: Value,
    pub sizes: Value,
    pub peers: Value,
    pub hooks: Value,
    pub pairing: Option<Pairing>,
    pub nearby: Vec<remote::Nearby>,
    pub discovery_error: bool,
    /// Closed, manual address, or a chosen nearby Mac.
    pub pair_target: Option<PairTarget>,
    pub address: TextEdit,
    pub code: TextEdit,
    pub query: TextEdit,
    pub catalogs: HashMap<String, Vec<Value>>,
    pub recorders: HashMap<String, rune_kit::ShortcutRecorderState>,
}
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Integration {
    Webhooks,
    CodexAcp,
    ClaudeAcp,
}
pub struct Draft {
    pub webhooks: bool,
    pub codex_acp: bool,
    pub claude_acp: bool,
    pub poll: TextEdit,
    pub jira_poll: TextEdit,
    pub site: TextEdit,
    pub token: TextEdit,
    pub location: String,
    pub root: TextEdit,
    pub include: TextEdit,
    pub fetch: bool,
    original: Value,
}
impl Default for Draft {
    fn default() -> Self {
        Self::new(&Value::Null)
    }
}
impl Draft {
    pub fn new(data: &Value) -> Self {
        let enabled = |k: &str, default: bool| {
            data[k]
                .as_bool()
                .or_else(|| data[k].as_str()?.parse().ok())
                .unwrap_or(default)
        };
        let mut draft = Self {
            webhooks: enabled("automation_forward_webhooks", true),
            codex_acp: enabled("chat_acp_codex", false),
            claude_acp: enabled("chat_acp_claude", false),
            poll: TextEdit::new(data["poll_interval"].as_str().unwrap_or("60")),
            jira_poll: TextEdit::new(data["jira_poll_interval"].as_str().unwrap_or("120")),
            site: TextEdit::new(field(data, "jira_base_url")),
            token: TextEdit::new(field(data, "jira_api_token")).secure(),
            location: data["worktree_location"]
                .as_str()
                .unwrap_or("cascade")
                .into(),
            root: TextEdit::new(field(data, "worktree_root")),
            include: editor(data["worktree_include"].as_str().unwrap_or(".env*").into()),
            fetch: data["worktree_fetch"] == "true" || data["worktree_fetch"] == true,
            original: Value::Null,
        };
        draft.original = draft.values();
        draft
    }
    fn values(&self) -> Value {
        json!({"automation_forward_webhooks":self.webhooks.to_string(),
        "chat_acp_codex":self.codex_acp.to_string(),"chat_acp_claude":self.claude_acp.to_string(),
        "poll_interval":self.poll.text.trim(),"jira_poll_interval":self.jira_poll.text.trim(),
        "jira_base_url":self.site.text.trim(),"jira_api_token":self.token.text.trim(),
        "worktree_location":self.location,"worktree_root":self.root.text.trim(),
        "worktree_include":self.include.text,"worktree_fetch":self.fetch.to_string()})
    }
    pub fn patch(&self) -> Value {
        let mut patch = self.values();
        patch
            .as_object_mut()
            .unwrap()
            .retain(|k, v| self.original[k] != *v);
        patch
    }
    pub fn dirty(&self) -> bool {
        self.values() != self.original
    }
    pub fn revert(&mut self) {
        *self = Self::new(&self.original)
    }
    pub fn receive(&mut self, config: &Value) {
        let changes = self.patch();
        let mut fresh = Self::new(config);
        if changes.as_object().is_some_and(|p| !p.is_empty()) {
            let mut merged = fresh.original.clone();
            for (k, v) in changes.as_object().unwrap() {
                merged[k] = v.clone()
            }
            let original = fresh.original;
            fresh = Self::new(&merged);
            fresh.original = original;
        }
        *self = fresh;
    }
    pub fn saved(&mut self, patch: &Value) {
        if let Some(values) = patch.as_object() {
            for (k, v) in values {
                self.original[k] = v.clone()
            }
        }
    }
    pub fn error(&self) -> Option<&'static str> {
        if !matches!(self.poll.text.trim().parse::<u64>(), Ok(15..=86400)) {
            return Some("PR polling must be between 15 and 86400 seconds.");
        }
        if !matches!(self.jira_poll.text.trim().parse::<u64>(), Ok(30..=86400)) {
            return Some("Jira polling must be between 30 and 86400 seconds.");
        }
        let site = self.site.text.trim();
        if !site.is_empty()
            && !url::Url::parse(site).is_ok_and(|u| {
                matches!(u.scheme(), "http" | "https")
                    && u.host().is_some()
                    && u.username().is_empty()
                    && u.password().is_none()
                    && u.query().is_none()
                    && u.fragment().is_none()
            })
        {
            return Some(
                "Enter a Jira HTTP or HTTPS site URL without credentials, query, or fragment.",
            );
        }
        let root = self.root.text.trim();
        if self.location == "custom"
            && !(Path::new(root).is_absolute() || root == "~" || root.starts_with("~/"))
        {
            return Some("Choose a folder for new worktrees.");
        }
        None
    }
}

// Rune accepts static family names. Cache only the bounded list of installed
// family names, never font bytes, user input or per-window font databases.
pub fn code_fonts() -> &'static [String] {
    static FAMILIES: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();
    FAMILIES.get_or_init(|| {
        let mut fonts = vec!["Default".to_owned(), "System Mono".to_owned()];
        #[cfg(target_os = "macos")]
        {
            use core_text::{
                font_collection,
                font_descriptor::{SymbolicTraitAccessors, TraitAccessors},
            };
            if let Some(descriptors) = font_collection::create_for_all_families().get_descriptors()
            {
                let mut names = std::collections::BTreeSet::new();
                for font in descriptors.iter() {
                    if font.traits().symbolic_traits().is_monospace() {
                        let name = font.family_name();
                        if !name.is_empty() && !name.starts_with('.') && !name.contains(',') {
                            names.insert(name);
                        }
                    }
                }
                fonts.extend(names)
            }
        }
        fonts
    })
}
impl Preferences {
    pub fn face(&self, terminal: bool) -> &str {
        let name = if terminal {
            &self.terminal_face
        } else {
            &self.editor_face
        };
        if name.is_empty() { "Default" } else { name }
    }
    pub fn code_family(&self, terminal: bool) -> rune::Family {
        match self.face(terminal) {
            "Default" => rune::Family::Mono,
            "System Mono" => rune::Family::SystemMono,
            name => code_fonts()
                .iter()
                .find(|n| *n == name)
                .map_or(rune::Family::Mono, |n| rune::Family::Named(n)),
        }
    }
    pub fn thick(&self) -> bool {
        self.thick.unwrap_or(true)
    }
    pub fn strength(&self) -> u8 {
        // Older Rune profiles stored a font weight directly.
        self.terminal_strength.unwrap_or_else(|| {
            let w = self.terminal_weight.unwrap_or(400).clamp(400, 700);
            10 + (((w - 400) as f32) * 245. / 300.).round() as u8
        })
    }
    pub fn terminal_weight(&self) -> f32 {
        if self.thick() {
            400. + f32::from(self.strength().saturating_sub(10)) * 300. / 245.
        } else {
            400.
        }
    }
}

// Only commands from the built-in tool catalog can be copied. Never execute them.
#[derive(Clone, Copy)]
pub struct Tool {
    pub title: &'static str,
    pub guide: &'static str,
    install: Option<&'static str>,
    login: Option<&'static str>,
}
impl Tool {
    pub fn command(self, installed: bool) -> Option<(&'static str, &'static str)> {
        if !installed && let Some(cmd) = self.install {
            return Some((tr("Copy Install Command"), cmd));
        }
        self.login.map(|cmd| (tr("Copy Login Command"), cmd))
    }
}
pub fn tool(key: &str) -> Option<Tool> {
    let (title, guide, install, login) = match key {
        "gh" => (
            "GitHub CLI",
            "https://cli.github.com",
            None,
            Some("gh auth login"),
        ),
        "acli" => (
            "Atlassian CLI",
            "https://developer.atlassian.com/cloud/acli/guides/install-macos/",
            None,
            Some("acli jira auth login"),
        ),
        "codex" => ("Codex", "https://github.com/openai/codex", None, None),
        "claude" => (
            "Claude Code",
            "https://docs.claude.com/en/docs/claude-code/setup",
            None,
            None,
        ),
        "ghWebhook" => (
            "gh webhook extension",
            "https://github.com/cli/gh-webhook",
            Some("gh extension install cli/gh-webhook"),
            None,
        ),
        "codexAcp" => (
            "codex-acp",
            "https://github.com/agentclientprotocol/codex-acp",
            Some("npm install -g @agentclientprotocol/codex-acp@2.18.0"),
            None,
        ),
        "claudeAcp" => (
            "claude-agent-acp",
            "https://github.com/agentclientprotocol/claude-agent-acp",
            Some("npm install -g @agentclientprotocol/claude-agent-acp@0.119.2"),
            None,
        ),
        _ => return None,
    };
    Some(Tool {
        title,
        guide,
        install,
        login,
    })
}
