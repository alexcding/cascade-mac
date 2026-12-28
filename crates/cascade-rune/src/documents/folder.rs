//! A breadcrumb owns a temporary tree. Opening and closing it never changes
//! the search or disclosures of the Files tab beneath it.
use super::*;
use rune::machine::Attempt;
use std::collections::HashSet;
#[derive(Clone, Copy, Default)]
pub struct TreeSize {
    pub hidden: bool,
    pub width: Option<f32>,
}
impl TreeSize {
    pub fn fit(&self, width: f32) -> f32 {
        if self.hidden || width < 260. {
            return 0.;
        }
        self.width
            .unwrap_or(240.)
            .clamp(120., (width - 140.).min(400.))
    }
}
pub struct FolderCard {
    pub entry: String,
    pub folder: String,
    pub open: HashSet<String>,
    pub version: Attempt,
    page: Page,
    tab: Option<u64>,
    selected: String,
}
#[derive(Clone, Debug)]
pub enum Crumb {
    At(String),
    Tree,
    Resize(f32),
    Reload,
    Toggle(Attempt, String),
    Pick(Attempt, String),
    Close,
}
impl Model {
    pub fn tree_size(&self) -> TreeSize {
        self.files_tab()
            .map_or(self.work.tree_size, |f| f.tree_size)
    }
    pub fn shown_path(&self) -> &str {
        if self.active_panel() == Panel::Editor {
            &self.work.doc.filename
        } else {
            ""
        }
    }
    pub fn folder_card(&self) -> Option<&FolderCard> {
        self.work.folder_card.as_ref().filter(|card| {
            self.page == card.page
                && self.panel_visible()
                && self.web().map(|tab| tab.id) == card.tab
                && self.shown_path() == card.selected
                && matches!(self.active_panel(), Panel::Editor | Panel::Files)
        })
    }
    pub(crate) fn crumb(&mut self, cmd: Crumb) -> rune::machine::Effects<Effect> {
        let mut effects = rune::machine::Effects::none();
        match cmd {
            Crumb::Tree | Crumb::Resize(_) => {
                self.work.folder_card = None;
                let mut tree = self.tree_size();
                match cmd {
                    Crumb::Resize(w) => tree.width = Some(w.clamp(120., 400.)),
                    _ => tree.hidden = !tree.hidden,
                }
                if let Some(tab) = self.web_mut().and_then(|t| t.files.as_mut()) {
                    tab.tree_size = tree
                } else {
                    self.work.tree_size = tree
                }
                if !tree.hidden
                    && matches!(cmd, Crumb::Tree)
                    && self.work.files.is_empty()
                    && !self.requests.pending.contains_key(&Read::Files)
                {
                    effects.push(Effect::Read(Read::Files, false))
                }
            }
            Crumb::Reload => effects.push(Effect::Read(Read::Files, false)),
            Crumb::Close => self.work.folder_card = None,
            Crumb::At(entry) => {
                let selected = self.shown_path().to_string();
                if !entry.is_empty()
                    && entry != selected
                    && (!entry.ends_with('/') || !selected.starts_with(&entry))
                {
                    return effects;
                }
                if self.folder_card().is_some_and(|c| c.entry == entry) {
                    self.work.folder_card = None;
                    return effects;
                }
                let folder = entry
                    .trim_end_matches('/')
                    .rfind('/')
                    .map_or("", |i| &entry[..=i])
                    .to_owned();
                let open = selected
                    .match_indices('/')
                    .map(|(i, _)| selected[..=i].to_string())
                    .collect();
                self.work.folder_card = Some(FolderCard {
                    entry,
                    folder,
                    open,
                    version: self.requests.serial.next(),
                    page: self.page.clone(),
                    tab: self.web().map(|t| t.id),
                    selected,
                });
                if self.work.files.is_empty() && !self.requests.pending.contains_key(&Read::Files) {
                    effects.push(Effect::Read(Read::Files, false))
                }
            }
            Crumb::Toggle(version, path) => {
                if !self.folder_card().is_some_and(|c| {
                    c.version == version && path.starts_with(&c.folder) && path.ends_with('/')
                }) {
                    return effects;
                }
                let card = self.work.folder_card.as_mut().unwrap();
                if !card.open.remove(&path) {
                    card.open.insert(path);
                }
                card.version = self.requests.serial.next();
            }
            Crumb::Pick(version, path) => {
                if self
                    .folder_card()
                    .is_some_and(|c| c.version == version && path.starts_with(&c.folder))
                    && self.work.files.contains(&path)
                    && !self.work.files_failed
                {
                    self.work.folder_card = None;
                    return self.reduce(Action::File(path));
                }
            }
        }
        effects
    }
}
