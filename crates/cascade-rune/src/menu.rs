//! Native menu items use the same actions as the controls. Reinstall only when
//! command availability changes, never for a frame or a transcript update.
use super::*;
use rune::MenuItem;

pub const VOICE_TITLE: &str = "Toggle Voice Control";
pub const VOICE_KEY: &str = "alt+cmd+v";

#[derive(Clone, PartialEq, Eq)]
pub struct Availability {
    ready: bool,
    updates: bool,
    voice: bool,
    voice_tasks: bool,
    building: bool,
    agent: bool,
    pub folder: bool,
    zoom: bool,
    pane_chat: bool,
    workspace: bool,
    address: bool,
    sleep: bool,
    pub web: bool,
    pub tabs: bool,
    pub back: bool,
    pub forward: bool,
    editor: bool,
    history: bool,
    writable: bool,
    tickets: bool,
    modified: bool,
    chat: bool,
    presets: Vec<Preset>,
    provider: String,
    keys: HashMap<String, String>,
    settings: bool,
    can_start: bool,
    connected: bool,
    pub sessions: usize,
}
impl State {
    pub fn sync_menu(&mut self) {
        self.retire_dictation();
        let Some(handle) = &self.menu_handle else {
            return;
        };
        let mut next = Availability::from(&self.model);
        next.updates = self.can_check_updates;
        next.voice_tasks = !self.voice_tasks.open.is_empty();
        next.voice |=
            self.voice.listening() || self.call.is_some() || self.voice.composer().is_some();
        next.building = self.product.active();
        if self.viewer.is_some() {
            next.address = false;
            next.web = false;
            next.sleep = false;
            next.back = false;
            next.forward = false;
            next.tabs = false;
            next.editor = false;
            next.writable = false;
        }
        next.agent = next.ready && self.switching.is_none() && self.task_agent().is_some();
        if self.last_menu.as_ref() != Some(&next) {
            match handle.set_menu(items(next.clone())) {
                Ok(()) => self.last_menu = Some(next),
                Err(e) => eprintln!("Cannot install Cascade menus: {e:?}"),
            }
        }
    }
}

impl From<&Model> for Availability {
    fn from(m: &Model) -> Self {
        Self {
            building: false,
            updates: false,
            agent: false,
            voice: m.form.sheet == Sheet::Voice,
            voice_tasks: false,
            ready: (m.form.sheet == Sheet::Closed || m.form.start()) && !m.requests.busy,
            pane_chat: m.task().is_some()
                && !m.folder().is_empty()
                && m.form.sheet == Sheet::Closed,
            zoom: if m.form.sheet == Sheet::Settings {
                matches!(m.settings.section, Section::Terminal | Section::Editor)
            } else {
                m.form.sheet == Sheet::Closed
                    && (m.page.workspace()
                        || m.page.peer().is_some()
                        || m.web().is_some()
                        || !m.folder().is_empty())
            },
            folder: !m.form.start() && !m.folder().is_empty(),
            workspace: !m.form.start()
                && (m.page.workspace() || matches!(m.page, Page::RemoteTask(..))),

            address: m
                .web()
                .is_some_and(|t| !t.shell && t.chat.is_none() && t.files.is_none())
                && !m.inspector_hidden(),
            sleep: m
                .web()
                .is_some_and(|t| m.tabs().is_some_and(|tabs| t.can_sleep(&tabs.list)))
                && !m.inspector_hidden(),
            tabs: m.tabs().is_some_and(|t| !t.list.is_empty()),
            web: m.web().is_some_and(|t| !t.asleep && !t.url.is_empty()) && !m.inspector_hidden(),
            back: m.web().is_some_and(|t| !t.asleep && t.back) && !m.inspector_hidden(),
            forward: m.web().is_some_and(|t| !t.asleep && t.forward) && !m.inspector_hidden(),
            modified: m.work.dirty_file().is_some(),
            tickets: m.page == Page::Tickets && m.form.sheet == Sheet::Closed,
            editor: m.panel_visible()
                && m.active_panel() == Panel::Editor
                && !m.inspector_hidden()
                && m.work.doc.buffer.is_some(),
            history: m.panel_visible()
                && m.active_panel() == Panel::History
                && !m.inspector_hidden(),
            writable: m.work.doc.writable(),
            chat: !m.form.start() && !m.work.working && m.thread().is_some(),
            presets: m.prefs.presets.clone(),
            provider: m.model_provider().to_string(),
            keys: m.prefs.shortcuts.clone(),
            settings: m.form.sheet == Sheet::Settings,
            connected: m.connected,
            can_start: m
                .library
                .projects
                .iter()
                .any(|p| !p.info.workspace.is_empty()),
            sessions: if m.prefs.sidebar.filtering() {
                sidebar::shortcut_ids(m).len()
            } else {
                m.library.tasks.len()
            },
        }
    }
}

#[derive(Clone, Copy)]
enum Edit {
    PastePlain,
    Delete,
}

fn edit(_s: &mut State, tx: &mut Tx, action: Edit) {
    #[cfg(target_os = "macos")]
    if let Some(page) = _s
        .model
        .web()
        .and_then(|tab| _s.web_views.live.get(&tab.id))
        .filter(|page| page.focused())
    {
        page.edit(match action {
            Edit::PastePlain => cascade_webkit::Edit::PastePlain,
            Edit::Delete => cascade_webkit::Edit::Delete,
        });
        return;
    }
    // Rune text fields already paste as plain text. Keep these commands
    // away from shell input, shortcut recording and unselected rows.
    if tx.text_focused() {
        match action {
            Edit::PastePlain => tx.request_paste(),
            Edit::Delete => tx.send_key(rune::Key::Delete.into()),
        }
    }
}

fn command(
    keys: &HashMap<String, String>,
    menu: &str,
    title: &str,
    key: &str,
    enabled: bool,
    action: impl Fn(&mut State, &mut Tx) + Send + Sync + 'static,
) -> MenuItem<State> {
    let mut item = MenuItem::with_action(title, action).enabled(enabled);
    if !menu.is_empty() {
        item = item.menu(menu);
    }
    if let Ok(shortcut) = keys.get(title).map(String::as_str).unwrap_or(key).parse() {
        item = item.key_equivalent(shortcut);
    }
    item
}

fn session_key(i: usize) -> (String, String) {
    (
        format!("Show Session {}", i + 1),
        format!("cmd+{}", (i + 1) % 10),
    )
}
pub fn session_hints(m: &Model) -> HashMap<String, String> {
    if !m.shortcut_hints {
        return HashMap::new();
    }
    sidebar::shortcut_ids(m)
        .into_iter()
        .take(10)
        .enumerate()
        .filter_map(|(i, id)| {
            let (title, default) = session_key(i);
            let key = m
                .prefs
                .shortcuts
                .get(&title)
                .unwrap_or(&default)
                .parse::<rune::Shortcut>()
                .ok()?;
            Some((id, key.menu_display()))
        })
        .collect()
}
fn session(s: &mut State, tx: &mut Tx, index: Option<usize>, offset: isize) {
    let m = &s.model;
    let ids = sidebar::shortcut_ids(m);
    if ids.is_empty() {
        return;
    }
    let target = index.unwrap_or_else(|| {
        let current = m.task().and_then(|t| ids.iter().position(|id| id == &t.id));
        match current {
            Some(i) => (i as isize + offset).rem_euclid(ids.len() as isize) as usize,
            None if offset < 0 => ids.len() - 1,
            None => 0,
        }
    });
    if let Some(id) = ids.get(target) {
        s.act(Action::Select(Page::Task(id.clone())), tx)
    }
}

fn guide(_: &mut State, tx: &mut Tx) {
    let bundled = std::env::current_exe()
        .ok()
        .and_then(|exe| Some(exe.parent()?.parent()?.join("Resources/Guide/index.html")));
    let path = bundled.filter(|p| p.is_file()).unwrap_or_else(|| {
        std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../macos/Resources/Cascade.help/Contents/Resources/en.lproj/index.html")
    });
    let _ = tx.open_path(path);
}
pub fn items(a: Availability) -> Vec<MenuItem<State>> {
    build(a, false).into_iter().map(translated).collect()
}
/// Shortcuts are saved under the English titles, so only the menu shown is translated.
/// The names of the menus stay as Rune's own, which it matches its Edit and Window menus by.
/// A command’s title in the app’s language. Shortcuts are kept under its English one.
pub fn shown(title: &str) -> String {
    match title.strip_prefix("Show Session ") {
        Some(n) => trf("Show Session %@", &[&n]),
        None => match title.split_once(" Model · ") {
            Some((agent, model)) => trf("%@ Model · %@", &[&agent, &model]),
            None => tr(title).into(),
        },
    }
}
fn translated(item: MenuItem<State>) -> MenuItem<State> {
    let words = shown(item.title());
    if words == item.title() {
        return item;
    }
    let Some(action) = item.action() else {
        return item;
    };
    let mut next = MenuItem::with_action(words, move |s: &mut State, tx: &mut Tx| action.call(s, tx))
        .id(item.item_id())
        .enabled(item.is_enabled());
    if let rune::MenuLocation::Named(menu) = item.location() {
        next = next.menu(menu);
    }
    if let Some(key) = item.key_equivalent_shortcut() {
        next = next.key_equivalent(key.clone());
    }
    next
}
fn build(a: Availability, catalog: bool) -> Vec<MenuItem<State>> {
    use Action::*;
    use browser::Command as B;
    let keys = &a.keys;
    let act = |menu: &str, title: &str, key: &str, enabled: bool, action: Action| {
        let during_sheet = matches!(
            action,
            Product(product::Control::Stop) | Voice(voice::Command::StopTasks(_))
        ) || (a.voice && matches!(action, Voice(voice::Command::Toggle)));
        command(
            keys,
            menu,
            title,
            key,
            (a.ready || during_sheet) && enabled,
            move |s, tx| s.act(action.clone(), tx),
        )
    };
    let sep = |menu: &str, id: &str| MenuItem::separator().id(id).menu(menu);
    let mut items = vec![
        command(
            keys,
            "",
            "Check for Updates…",
            "",
            a.ready && a.updates,
            |_, _| {
                #[cfg(all(target_os = "macos", feature = "sparkle"))]
                cascade_updater::check();
            },
        ),
        act("", "Settings…", "cmd+comma", true, Show(Sheet::Settings)),
        act(
            "File",
            "New Project…",
            "cmd+p",
            a.connected,
            Show(Sheet::Project),
        ),
        act("File", "New Session…", "", a.can_start, Show(Sheet::Task)),
        act("File", "New Tab", "cmd+t", a.workspace, Web(B::New)),
        act(
            "File",
            "New Chat Tab",
            "",
            a.ready && a.pane_chat,
            Web(B::NewChat),
        ),
        act(
            "File",
            "New Terminal Tab",
            "",
            a.ready && a.folder && a.workspace,
            Web(B::Shell),
        ),
        command(
            keys,
            "File",
            "Open File…",
            "cmd+o",
            a.ready && a.folder,
            |s, tx| {
                s.act(Open(Panel::Files), tx);
                tx.focus_when_shown("filter", false)
            },
        ),
        sep("File", "file-save"),
        act("File", "Save File", "cmd+s", a.editor && a.writable, Save),
        act(
            "File",
            "Save All",
            "shift+cmd+s",
            a.ready && a.modified,
            Document(documents::Command::SaveAll),
        ),
        act(
            "File",
            "Review Unsaved Changes…",
            "",
            a.ready && a.modified,
            Show(Sheet::Documents),
        ),
        command(
            keys,
            "File",
            "Close Tab / Window",
            "cmd+w",
            true,
            |s, tx| {
                if s.model.form.sheet != Sheet::Closed {
                    s.act(Show(Sheet::Closed), tx)
                } else if s.viewer.is_some() {
                    s.act(Screen(viewer::Control::Toggle), tx)
                } else if s.model.web().is_some() && !s.model.inspector_hidden() {
                    s.act(Web(B::Close), tx)
                } else if s.model.work.panel == Panel::Editor && !s.model.inspector_hidden() {
                    s.act(CloseDocument, tx)
                } else if !s.model.folder().is_empty() && !s.model.inspector_hidden() {
                    s.act(Inspector, tx)
                } else {
                    tx.close_window()
                }
            },
        ),
        command(
            keys,
            "Edit",
            "Paste and Match Style",
            "cmd+alt+shift+v",
            true,
            |s, tx| edit(s, tx, Edit::PastePlain),
        ),
        command(keys, "Edit", "Delete", "", true, |s, tx| {
            edit(s, tx, Edit::Delete)
        }),
        sep("Edit", "edit-after-delete"),
        act("Edit", "Open Location…", "cmd+l", a.address, Web(B::Focus)),
        act("View", "Sleep Tab", "", a.sleep, Web(B::Sleep)),
        if a.tickets && !catalog {
            act(
                "Edit",
                "Find in Tickets…",
                "cmd+f",
                a.ready,
                Ticket(tickets::Command::Search(true)),
            )
        } else if a.editor || a.history {
            act(
                "Edit",
                "Find in File…",
                "cmd+f",
                a.ready,
                Document(documents::Command::Show),
            )
        } else {
            act("Edit", "Find in Page…", "cmd+f", a.web, Web(B::Find))
        },
        act(
            "Edit",
            "Find Next",
            "cmd+g",
            a.ready && a.editor,
            Document(documents::Command::Next),
        ),
        act(
            "Edit",
            "Find Previous",
            "",
            a.ready && a.editor,
            Document(documents::Command::Previous),
        ),
        act("View", "Refresh", "cmd+shift+r", a.connected, Refresh),
        act("View", "Reload Page", "alt+cmd+r", a.web, Web(B::Reload)),
        act(
            "View",
            "Reviews & Usage",
            "cmd+shift+u",
            true,
            Show(Sheet::Tray),
        ),
        act(
            "View",
            VOICE_TITLE,
            VOICE_KEY,
            a.connected,
            Voice(voice::Command::Toggle),
        ),
        act(
            "View",
            "Talk to Codex",
            "",
            a.ready && a.connected && !a.voice,
            Voice(voice::Command::Talk),
        ),
        act(
            "View",
            "Stop All Voice Tasks",
            "",
            a.voice_tasks,
            Voice(voice::Command::StopTasks(None)),
        ),
        sep("View", "font"),
        act("View", "Zoom In", "cmd+equal", a.zoom, Zoom(1)),
        act("View", "Zoom Out", "cmd+minus", a.zoom, Zoom(-1)),
        act("View", "Actual Size", "", a.zoom, Zoom(0)),
        sep("View", "zoom"),
        act("View", "Zoom Page In", "", a.web, Web(B::Zoom(1))),
        act("View", "Zoom Page Out", "", a.web, Web(B::Zoom(-1))),
        act("View", "Reset Page Zoom", "", a.web, Web(B::Zoom(0))),
        sep("View", "sidebar"),
        command(
            keys,
            "View",
            "Toggle Sidebar",
            "ctrl+cmd+s",
            a.ready || a.settings,
            |s, tx| {
                s.act(
                    if s.model.form.sheet == Sheet::Settings {
                        SettingsSidebar
                    } else {
                        Sidebar
                    },
                    tx,
                )
            },
        ),
        act(
            "Product",
            "Run",
            "cmd+r",
            a.ready && (a.folder || a.building),
            Product(product::Control::Open),
        ),
        act(
            "Product",
            "Stop",
            "cmd+period",
            a.building,
            Product(product::Control::Stop),
        ),
        sep("Product", "model"),
        act(
            "Product",
            "Choose Model…",
            "",
            a.chat || a.agent,
            Show(Sheet::PickModel),
        ),
        act(
            "Product",
            "Next Model",
            "cmd+d",
            a.chat || a.agent,
            CycleModel(1),
        ),
        act(
            "Product",
            "Previous Model",
            "",
            a.chat || a.agent,
            CycleModel(-1),
        ),
        command(
            keys,
            "Product",
            "Switch Terminal / Chat",
            "cmd+j",
            a.ready && a.workspace,
            |s, tx| s.act(Terminal(!s.model.work.terminal), tx),
        ),
        sep("Product", "conversation"),
        act(
            "Product",
            "Compact Conversation",
            "",
            a.chat || a.agent,
            Compact,
        ),
        act(
            "Product",
            "Clear Conversation…",
            "",
            a.agent,
            Show(Sheet::Clear),
        ),
        act(
            "Go",
            "Dashboard",
            "cmd+shift+h",
            true,
            Select(Page::Dashboard),
        ),
        act("Go", "Terminal", "ctrl+cmd+t", a.workspace, Terminal(true)),
        command(
            keys,
            "Go",
            "Focus Sidebar",
            "alt+cmd+s",
            a.ready,
            |s, tx| {
                if s.model.hide_sidebar {
                    s.act(Sidebar, tx)
                }
                tx.focus_when_shown("nav-Dashboard", true)
            },
        ),
        act("Go", "Activity", "", true, Preferences(Section::Activity)),
        sep("Go", "go-session"),
        command(
            keys,
            "Go",
            "Next Session",
            "cmd+bracketright",
            a.ready && a.sessions > 0,
            |s, tx| session(s, tx, None, 1),
        ),
        command(
            keys,
            "Go",
            "Previous Session",
            "cmd+bracketleft",
            a.ready && a.sessions > 0,
            |s, tx| session(s, tx, None, -1),
        ),
    ];
    if catalog {
        items.push(act(
            "Edit",
            "Find in Tickets…",
            "cmd+f",
            false,
            Ticket(tickets::Command::Search(true)),
        ));
        items.push(if a.editor || a.history {
            act("Edit", "Find in Page…", "cmd+f", false, Web(B::Find))
        } else {
            act(
                "Edit",
                "Find in File…",
                "cmd+f",
                false,
                Document(documents::Command::Show),
            )
        });
    }
    for preset in &a.presets {
        let name = preset.title();
        items.push(act(
            "Product",
            &name,
            "",
            (a.chat || a.agent) && a.provider == preset.provider,
            ApplyPreset(preset.clone()),
        ));
    }
    for i in 0..10 {
        let (title, key) = session_key(i);
        items.push(command(
            keys,
            "Go",
            &title,
            &key,
            a.ready && i < a.sessions,
            move |s, tx| session(s, tx, Some(i), 0),
        ));
    }
    items.extend([
        sep("Go", "go-navigation"),
        act("Go", "Back", "", a.back, Web(B::Back)),
        act("Go", "Forward", "", a.forward, Web(B::Forward)),
        sep("Go", "go-tabs"),
        act("Go", "Next Tab", "", a.tabs, Web(B::Cycle(1))),
        act("Go", "Previous Tab", "", a.tabs, Web(B::Cycle(-1))),
        act(
            "Help",
            "Welcome to Cascade…",
            "",
            a.ready,
            Show(Sheet::Welcome),
        ),
        command(
            keys,
            "Help",
            "Cascade Help",
            "cmd+shift+slash",
            true,
            |_, tx| {
                let _ = tx.open_url("https://github.com/alexcding/cascade-mac#readme");
            },
        ),
        command(
            keys,
            "Help",
            "Detailed User Guide (English)",
            "",
            true,
            guide,
        ),
    ]);
    items
}

pub fn bindings(m: &Model) -> Vec<(String, &'static str, Option<rune::Shortcut>)> {
    let mut rows = vec![];
    for item in catalog(m, false) {
        let title = item.title();
        let group = match title {
            "New Project…" | "New Session…" | "Open File…" | "Save File" | "Close Tab / Window" => {
                "File"
            }
            "Refresh" | "Reviews & Usage" | "Zoom In" | "Zoom Out" | "Actual Size" => "View",
            "Run"
            | "Stop"
            | "Next Model"
            | "Previous Model"
            | "Compact Conversation"
            | "Clear Conversation…"
            | "Switch Terminal / Chat" => "Product",
            "Dashboard" | "Terminal" | "Focus Sidebar" | "Activity" | "Next Session"
            | "Previous Session" | "Find in Tickets…" => "Go",
            s if s.starts_with("Show Session ") => "Go",
            "New Tab" | "Next Tab" | "Previous Tab" => "Tabs",
            "Open Location…" | "Back" | "Forward" | "Reload Page" | "Find in Page…"
            | "Zoom Page In" | "Zoom Page Out" | "Reset Page Zoom" => "Browser",
            "Save All"
            | "Review Unsaved Changes…"
            | "Find in File…"
            | "Find Next"
            | "Find Previous" => "Editor",
            "Talk to Codex"
            | "Stop All Voice Tasks"
            | "Choose Model…"
            | "New Chat Tab"
            | "New Terminal Tab"
            | "Sleep Tab" => "Additional commands",
            _ => continue,
        };
        rows.push((
            title.to_owned(),
            group,
            item.key_equivalent_shortcut().cloned(),
        ))
    }
    rows.sort_by_key(|(_, group, _)| {
        [
            "File",
            "View",
            "Product",
            "Go",
            "Tabs",
            "Browser",
            "Editor",
            "Additional commands",
        ]
        .iter()
        .position(|g| g == group)
    });
    rows
}
pub fn conflicts(m: &Model, title: &str, k: &rune::Shortcut) -> bool {
    let find = |name: &str| matches!(name, "Find in Tickets…" | "Find in File…" | "Find in Page…");
    (cfg!(target_os = "macos") && !k.modifiers().cmd)
        || catalog(m, false).iter().any(|i| {
            i.title() != title
                && !(find(title) && find(i.title()))
                && i.key_equivalent_shortcut() == Some(k)
        })
        || [
            "cmd+backquote",
            "ctrl+cmd+f",
            "cmd+q",
            "cmd+h",
            "cmd+m",
            "cmd+x",
            "cmd+c",
            "cmd+v",
            "cmd+a",
            "cmd+z",
            "cmd+shift+z",
            "cmd+alt+h",
        ]
        .iter()
        .any(|s| s.parse::<rune::Shortcut>().ok().as_ref() == Some(k))
}

// Both Find commands belong to Settings even though only one is in the active Edit menu.
fn catalog(m: &Model, defaults: bool) -> Vec<MenuItem<State>> {
    let mut a = Availability::from(m);
    if defaults {
        a.keys.clear()
    }
    build(a, true)
}

mod presets;
pub use presets::{Preset, efforts};

impl Model {
    pub fn bind_key(&mut self, title: String, proposed: Option<String>) -> bool {
        let defaults = catalog(self, true);
        let Some(item) = defaults.iter().find(|i| i.title() == title) else {
            return false;
        };
        let default = item.key_equivalent_shortcut();
        let target = match proposed.as_deref() {
            None => default.cloned(),
            Some("") => None,
            Some(key) => match key.parse::<rune::Shortcut>() {
                Ok(k) => Some(k),
                Err(_) => return false,
            },
        };
        if let Some(key) = &target
            && conflicts(self, &title, key)
        {
            self.error = trf("%@ is reserved or assigned to another command.", &[&key.menu_display()]);
            return false;
        }
        self.error.clear();
        if proposed.is_none() {
            self.settings.recorders.remove(&title);
        }
        if target.as_ref() == default {
            self.prefs.shortcuts.remove(&title);
        } else {
            self.prefs
                .shortcuts
                .insert(title, target.map(|k| k.to_string()).unwrap_or_default());
        }
        true
    }

    pub fn toggle_preset(&mut self, preset: Preset) -> bool {
        let in_picker = (self.form.sheet == Sheet::PickModel
            && self.model_provider() == preset.provider)
            || (self.form.start()
                && self.form.chooser.open
                && (self.form.agent.provider() == preset.provider || self.form.chooser.starred));
        if !in_picker && !self.in_settings(Section::Shortcuts) {
            return false;
        }
        // In New Task, a model row represents every effort pinned for it.
        // A row on the Starred tab represents just one saved combination.
        if self.form.start()
            && !self.form.chooser.starred
            && let Some(row) = self
                .form
                .catalog(self.form.agent)
                .iter()
                .find(|v| preset.listed(v))
        {
            let before = self.prefs.presets.len();
            self.prefs.presets.retain(|p| {
                if p.provider != preset.provider || !p.matches_model(row) {
                    return true;
                }
                self.prefs.shortcuts.remove(&p.title());
                self.settings.recorders.remove(&p.title());
                false
            });
            if before != self.prefs.presets.len() {
                return true;
            }
        }
        let list = &mut self.prefs.presets;
        if let Some(i) = list.iter().position(|p| p == &preset) {
            list.remove(i);
            self.prefs.shortcuts.remove(&preset.title());
            self.settings.recorders.remove(&preset.title());
        } else {
            let models = if in_picker {
                let Some(agent) = Agent::for_provider(&preset.provider) else {
                    return false;
                };
                self.form.catalog(agent)
            } else if let Some(items) = self.settings.catalogs.get(&preset.provider) {
                items
            } else {
                return false;
            };
            if !models.iter().any(|v| preset.listed(v)) {
                return false;
            }
            list.push(preset);
        }
        true
    }

    pub fn move_preset(&mut self, preset: Preset, delta: isize) -> bool {
        if !self.in_settings(Section::Shortcuts) || !matches!(delta, -1 | 1) {
            return false;
        }
        let list = &mut self.prefs.presets;
        let Some(index) = list.iter().position(|p| p == &preset) else {
            return false;
        };
        let next = if delta < 0 {
            (0..index)
                .rev()
                .find(|&i| list[i].provider == preset.provider)
        } else {
            (index + 1..list.len()).find(|&i| list[i].provider == preset.provider)
        };
        let Some(next) = next else { return false };
        list.swap(index, next);
        true
    }
}

#[test]
fn edit_commands_target_the_focused_field_and_preserve_the_clipboard() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
    let clipboard = rune::clipboard::memory();
    rt.use_clipboard(&clipboard);
    rt.update(|s, tx| {
        preview::web_search(s);
        tx.focus_when_shown("web-address", false);
    });
    rt.frame(0.);
    rt.frame(0.1);
    let invoke = |s: &mut State, tx: &mut Tx, title: &str| {
        let item = items(Availability::from(&s.model))
            .into_iter()
            .find(|x| x.title() == title)
            .unwrap();
        assert!(item.invoke(s, tx));
    };
    rt.update(|s, tx| {
        assert!(tx.text_focused());
        assert!(conflicts(
            &s.model,
            "New Tab",
            &"cmd+alt+shift+v".parse().unwrap()
        ));
        tx.copy("example.org");
        s.model.web_mut().unwrap().address.set_selection(0, 3);
    });
    rt.frame(0.1);
    rt.update(|s, tx| invoke(s, tx, "Delete"));
    rt.frame(0.1);
    assert_eq!(rt.state.model.web().unwrap().address.text, "");
    rt.update(|s, tx| invoke(s, tx, "Paste and Match Style"));
    rt.frame(0.1);
    assert_eq!(rt.state.model.web().unwrap().address.text, "example.org");
}
