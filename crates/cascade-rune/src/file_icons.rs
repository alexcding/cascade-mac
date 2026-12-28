//! One selected file theme per window. Keep the manifest and a small set of
//! decoded glyphs shared by previews, document tabs and attachment chips.
use super::*;
use library::{Choice, Library, Theme};
use std::{path::PathBuf, sync::Arc};
mod library;
mod tree;

pub const SAMPLES: [&str; 12] = [
    "Package.swift",
    "main.rs",
    "index.ts",
    "App.tsx",
    "package.json",
    "Cargo.toml",
    "README.md",
    "Dockerfile",
    ".gitignore",
    "Info.plist",
    "styles.css",
    "icon.png",
];

#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    Prepare,
    Choose(String),
    Install,
    Remove,
}

#[derive(Default)]
pub struct Icons {
    pub tree: tree::FileTypes,
    pub choices: Vec<Choice>,
    pub link: TextEdit,
    pub working: Option<&'static str>,
    pub error: String,
    failed_link: String,
    theme: Option<Arc<Theme>>,
    // A negative entry means this icon cannot be decoded. The ordinary
    // document symbol remains in place without a retry on every refresh.
    pixels: HashMap<PathBuf, Option<rune::Pixels>>,
    loading: bool,
}
impl Icons {
    pub fn problem(&self) -> &str {
        if self.failed_link == self.link.text {
            &self.error
        } else {
            ""
        }
    }
    pub fn get(&self, name: &str, light: bool) -> Option<&rune::Pixels> {
        let path = self.theme.as_ref()?.icon(name, light)?;
        self.pixels.get(path)?.as_ref()
    }
}
impl Model {
    pub fn icon_id(&self) -> &str {
        self.prefs
            .file_icon_theme
            .as_deref()
            .unwrap_or(library::DEFAULT)
    }
}
fn bundled() -> PathBuf {
    if let Ok(exe) = std::env::current_exe()
        && let Some(macos) = exe.parent()
        && macos.ends_with("MacOS")
        && let Some(contents) = macos.parent()
    {
        return contents.join("Resources/DefaultIconTheme.vsix");
    }
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../macos/Resources/DefaultIconTheme.vsix")
}

struct Selection {
    id: String,
    choices: Vec<Choice>,
    theme: Option<Arc<Theme>>,
    error: String,
}
impl Library {
    fn change(&self, cmd: &Command, selected: &str, text: &str) -> anyhow::Result<Selection> {
        let mut id = selected.to_owned();
        let mut error = String::new();
        match cmd {
            Command::Prepare => {
                if let Err(e) = self.prepare(&bundled()) {
                    error = trf("Could not prepare bundled icons. %@", &[&e])
                }
            }
            Command::Choose(next) => id = next.clone(),
            Command::Remove => {
                self.remove(selected)?;
                id.clear()
            }
            Command::Install => {
                let installed = self.download(text)?;
                if !installed.iter().any(|c| c.id == id) {
                    id = installed[0].id.clone()
                }
            }
        }
        let choices = self.choices()?;
        let theme = if id.is_empty() {
            None
        } else if let Some(choice) = choices.iter().find(|c| c.id == id) {
            match self.theme(choice) {
                Ok(t) => Some(Arc::new(t)),
                Err(e) => {
                    error = e.to_string();
                    None
                }
            }
        } else {
            if error.is_empty() {
                error = "The selected file icon theme is not installed.".into()
            }
            None
        };
        Ok(Selection {
            id,
            choices,
            theme,
            error,
        })
    }
}
impl State {
    pub fn change_icons(&mut self, cmd: Command) {
        let Some(handle) = self.menu_handle.clone() else {
            return;
        };
        let m = &mut self.model;
        if self.preview || m.icons.working.is_some() {
            return;
        }
        let selected = m.icon_id().to_owned();
        let link = m.icons.link.text.clone();
        if !matches!(cmd, Command::Prepare) && !m.in_settings(Section::Editor) {
            return;
        }
        m.icons.working = Some(match &cmd {
            Command::Prepare => "Preparing icons…",
            Command::Choose(id) if id.is_empty() || m.icons.choices.iter().any(|c| &c.id == id) => {
                "Loading icons…"
            }
            Command::Install if !link.trim().is_empty() => "Installing…",
            Command::Remove if m.icons.choices.iter().any(|c| c.id == selected) => {
                "Removing theme…"
            }
            _ => return,
        });
        m.icons.error.clear();
        std::thread::spawn(move || {
            let library = Library(api::data_dir().join("IconThemes"));
            let result = library.change(&cmd, &selected, &link);
            handle.update(move |s, tx| {
                s.finish_icons(cmd, link, result);
                tx.instant()
            });
        });
    }
    fn finish_icons(&mut self, cmd: Command, link: String, result: anyhow::Result<Selection>) {
        let m = &mut self.model;
        let icons = &mut m.icons;
        icons.working = None;
        icons.failed_link = link.clone();
        match result {
            Ok(loaded) => {
                icons.theme = loaded.theme;
                icons.pixels.clear();
                icons.loading = false;
                icons.choices = loaded.choices;
                if cmd == Command::Install && icons.link.text == link {
                    icons.link = TextEdit::default();
                    icons.failed_link.clear()
                }
                icons.error = loaded.error;
                if cmd != Command::Prepare {
                    m.prefs.file_icon_theme = Some(loaded.id);
                    self.save_preferences();
                }
                self.sync_icons()
            }
            Err(e) => icons.error = format!("{e:#}"),
        }
    }

    // Collect a bounded batch on navigation or a data change, never in the
    // view builder. A second change during decoding is folded into the next batch.
    pub fn sync_icons(&mut self) {
        let m = &self.model;
        if m.icons.loading || m.icons.working.is_some() {
            return;
        }
        let (Some(theme), Some(handle)) = (&m.icons.theme, &self.menu_handle) else {
            return;
        };
        let theme = theme.clone();
        let mut need = std::collections::HashSet::new();
        let mut add = |name: &str| {
            if let Some(path) = theme.icon(name, !self.dark) {
                need.insert(path);
            }
        };
        if m.in_settings(Section::Editor) {
            for name in SAMPLES {
                add(name)
            }
        }
        if m.page.workspace() {
            if !m.inspector_hidden()
                && m.panel_visible()
                && matches!(m.active_panel(), Panel::Editor | Panel::Files)
            {
                let start = m
                    .work
                    .open_files
                    .iter()
                    .position(|p| *p == m.work.doc.filename)
                    .unwrap_or_default()
                    .saturating_sub(16);
                for name in m.work.open_files.iter().skip(start).take(32) {
                    add(name)
                }
            }
            let pane = m
                .pane_chat()
                .and_then(|d| m.images.get(&Page::Chat(d.id.clone())));
            for image in m.images().iter().chain(pane.into_iter().flatten()) {
                if image.thumbnail.is_none()
                    && let Some(name) = image.path.file_name().and_then(|s| s.to_str())
                {
                    add(name)
                }
            }
        }
        let paths = need
            .iter()
            .filter(|p| !m.icons.pixels.contains_key(**p))
            .map(|p| p.to_path_buf())
            .collect::<Vec<_>>();
        if paths.is_empty() {
            return;
        }
        let handle = handle.clone();
        let icons = &mut self.model.icons;
        if icons.pixels.len() + paths.len() > 96 {
            icons.pixels.retain(|p, _| need.contains(p.as_path()))
        }
        icons.loading = true;
        std::thread::spawn(move || {
            let decoded = paths
                .into_iter()
                .map(|path| {
                    let icon = theme.render(&path);
                    (path, icon)
                })
                .collect::<Vec<_>>();
            handle.update(move |s, tx| {
                let icons = &mut s.model.icons;
                if icons
                    .theme
                    .as_ref()
                    .is_some_and(|current| Arc::ptr_eq(current, &theme))
                {
                    icons.pixels.extend(decoded);
                    icons.loading = false;
                    s.sync_icons();
                    tx.instant()
                }
            });
        });
    }
}

// Headless scenes never install into the user's library. Resolve both
// palettes before the first frame so snapshots need no background worker.
pub fn preview(s: &mut State) {
    preview::dashboard(s);
    let tmp = tempfile::tempdir().expect("temporary preview profile");
    let library = Library(tmp.path().join("IconThemes"));
    let selection = library
        .change(&Command::Prepare, library::DEFAULT, "")
        .expect("load bundled file icon preview");
    s.finish_icons(Command::Prepare, String::new(), Ok(selection));
    let icons = &mut s.model.icons;
    if let Some(theme) = &icons.theme {
        for name in SAMPLES {
            for light in [true, false] {
                if let Some(path) = theme.icon(name, light) {
                    icons
                        .pixels
                        .entry(path.to_owned())
                        .or_insert_with(|| theme.render(path));
                }
            }
        }
    }
    s.act(Action::Preferences(Section::Editor), &mut Tx::default());
}

#[test]
fn failed_install_preserves_active_icons_and_removal_survives_relaunch() {
    let tmp = tempfile::tempdir().unwrap();
    let library = Library(tmp.path().join("IconThemes"));
    let mut s = State::new();
    preview::dashboard(&mut s);
    let apply = |s: &mut State, cmd: Command, link: &str| {
        let result = library.change(&cmd, s.model.icon_id(), link);
        s.model.icons.working = Some("working");
        s.finish_icons(cmd, link.to_owned(), result);
        assert!(s.model.icons.working.is_none());
    };
    apply(&mut s, Command::Prepare, "");
    assert_eq!(s.model.icon_id(), library::DEFAULT);
    assert!(s.model.icons.theme.is_some());
    apply(&mut s, Command::Choose(String::new()), "");
    assert!(s.model.icons.theme.is_none());
    apply(&mut s, Command::Choose(library::DEFAULT.into()), "");
    let previous = s.model.icons.theme.clone().unwrap();
    s.model.icons.link = editor("invalid".into());
    apply(&mut s, Command::Install, "invalid");
    assert!(!s.model.icons.problem().is_empty());
    assert!(Arc::ptr_eq(
        &previous,
        s.model.icons.theme.as_ref().unwrap()
    ));
    s.model.icons.link = editor("edited".into());
    assert!(s.model.icons.problem().is_empty());
    apply(&mut s, Command::Remove, "");
    s.model.prefs.save(tmp.path()).unwrap();
    s.model.prefs = settings::Preferences::load(tmp.path()).unwrap();
    apply(&mut s, Command::Prepare, "");
    assert!(s.model.icon_id().is_empty());
    assert!(s.model.icons.choices.is_empty());
    assert!(s.model.icons.theme.is_none());
}
