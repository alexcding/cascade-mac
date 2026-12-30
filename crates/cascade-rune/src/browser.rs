//! Rune owns tabs, navigation commands and address editing. Only live web
//! documents have a platform view. A blank tab never starts a web engine.
use super::*;
use rune::machine::Effects;
use url::Url;
#[cfg(target_os = "macos")]
pub(crate) mod dialogs;
mod files;
mod history;
#[cfg(target_os = "macos")]
mod sleep;

#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    New,
    NewPage,
    Tool(Tool),
    /// The pane's icon for a kind: back to its tab shown last, or the first one opened.
    Kind(Kind),
    ToggleFavorites,
    RemoveBookmark(String),
    Link(String),
    Visit(String),
    Submit,
    Select(u64),
    Cycle(isize),
    Close,
    Reload,
    Stop,
    Back,
    Forward,
    External,
    Bookmark,
    DismissDownload(u64),
    RevealDownload(u64),
    Mute(u64),
    MoveTab(u64, u64),
    Zoom(i8),
    Find,
    Match(bool),
    ExternalLinks,
    ForgetBookmarks,
    Sleep,
    Resume,
    Focus,
    ClearData,
    ClearHistory,
    RememberHistory,
    RestoreTabs,
    SleepTabs,
    BlockAds(bool),
    NewChat,
    Shell,
    EndShell(u64),
    RestartShell(u64),
}
/// What the pane shows, one icon each, as the native pane's strip has them.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Kind {
    Diff,
    Files,
    Terminal,
    Page,
    Chat,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Tool {
    Diff,
    Files,
    Page,
    Terminal,
    Chat,
    Simulator,
}

impl Tool {
    pub fn available(self, m: &Model) -> bool {
        if !m.page.workspace() {
            return false;
        }
        match self {
            Self::Page => true,
            Self::Chat => m.task().is_some() && !m.folder().is_empty(),
            Self::Simulator => {
                m.task_project().is_some_and(|p| p.ide == "xcode")
                    || m.task().is_some_and(|t| !t.run_sim.is_empty())
            }
            _ => !m.folder().is_empty(),
        }
    }
}

#[derive(Clone, PartialEq)]
pub struct Download {
    pub id: u64,
    pub path: std::path::PathBuf,
    pub percent: Option<u8>,
    pub error: Option<String>,
}
#[derive(Default)]
pub struct Tab {
    pub downloads: Vec<Download>,
    pub choosing_tool: bool,
    pub show_all_favorites: bool,
    pub files: Option<Box<files::Files>>,
    pub shell: bool,
    pub chat: Option<Box<pane::Draft>>,
    pub id: u64,
    pub url: String,
    pub title: String,
    pub back: bool,
    pub forward: bool,
    pub playing_audio: bool,
    pub muted: bool,
    pub loading: bool,
    pub error: String,
    pub address: TextEdit,
    pub highlight: Option<usize>,
    pub find: Option<TextEdit>,
    pub zoom: i8,
    pub opener: Option<u64>,
    pub asleep: bool,
    pub auto_sleep: bool,
}
impl Tab {
    pub fn kind(&self) -> Kind {
        if self.files.is_some() {
            Kind::Files
        } else if self.shell {
            Kind::Terminal
        } else if self.chat.is_some() {
            Kind::Chat
        } else {
            Kind::Page
        }
    }
    fn replaceable(&self) -> bool {
        !self.shell
            && self.files.is_none()
            && self.chat.is_none()
            && self.url.is_empty()
            && self.opener.is_none()
            && self.address.text.is_empty()
            && self.downloads.is_empty()
            && !self.loading
            && self.error.is_empty()
    }
    pub fn chooser(&self) -> bool {
        self.choosing_tool && self.replaceable()
    }
    pub fn downloading(&self) -> bool {
        self.downloads.iter().any(|d| d.percent.is_some())
    }
    pub fn can_sleep(&self, siblings: &[Tab]) -> bool {
        !self.shell
            && self.files.is_none()
            && self.chat.is_none()
            && !self.playing_audio
            && !self.loading
            && !self.asleep
            && !self.downloading()
            && !self.url.is_empty()
            && self.opener.is_none()
            && !siblings.iter().any(|t| t.opener == Some(self.id))
    }
    pub fn label(&self) -> String {
        if self.shell || self.files.is_some() || self.chat.is_some() {
            return self.title.clone();
        }
        Url::parse(&self.url)
            .ok()
            .and_then(|u| u.host_str().map(str::to_owned))
            .unwrap_or_else(|| tr("New Tab").into())
    }
}
#[derive(Default)]
pub struct Tabs {
    pub list: Vec<Tab>,
    pub selected: Option<u64>,
    pub(crate) visits: Vec<(String, String)>,
    /// The tab each kind showed last, so its icon goes back to it.
    pub(crate) shown: Vec<(Kind, u64)>,
}
impl Tabs {
    fn move_tab(&mut self, from: u64, to: u64) {
        let index = |id| self.list.iter().position(|t| t.id == id);
        if let (Some(i), Some(j)) = (index(from), index(to))
            && i != j
        {
            let tab = self.list.remove(i);
            self.list.insert(j, tab);
        }
    }
    fn remember(&mut self, id: u64) {
        let Some(tab) = self.list.iter().find(|t| t.id == id) else {
            return;
        };
        if tab.loading || !tab.error.is_empty() || tab.opener.is_some() || !restorable(&tab.url) {
            return;
        }
        let previous = self
            .visits
            .iter()
            .position(|(url, _)| url == &tab.url)
            .map(|i| self.visits.remove(i).1);
        let title = if tab.title.trim().is_empty() {
            previous.unwrap_or_default()
        } else {
            tab.title.chars().take(512).collect()
        };
        self.visits.insert(0, (tab.url.clone(), title));
        self.visits.truncate(history::LIMIT);
    }
    fn remove(&mut self, id: u64) {
        let Some(i) = self.list.iter().position(|t| t.id == id) else {
            return;
        };
        let closing = self.list.remove(i);
        if self.selected == Some(id) {
            self.selected = closing
                .opener
                .filter(|id| self.list.iter().any(|t| t.id == *id))
                .or_else(|| self.list.get(i).or(self.list.last()).map(|t| t.id));
        }
    }
}
#[derive(Default)]
pub struct Browser {
    pub workspaces: HashMap<Page, Tabs>,
    next: u64,
    pub clearing: bool,
    pub cleared_notice: Option<&'static str>,
    pub changing_blocker: bool,
    pub blocker_error: String,
}
impl Browser {
    fn add(&mut self, key: Page, opener: Option<u64>) -> u64 {
        self.next += 1;
        let id = self.next;
        let tabs = self.workspaces.entry(key).or_default();
        tabs.list.push(Tab {
            id,
            opener,
            ..Default::default()
        });
        if opener.is_none() || tabs.selected == opener {
            tabs.selected = Some(id)
        }
        id
    }
    /// A tab that loads once someone looks at it.
    pub fn add_waiting(&mut self, key: Page, url: String) {
        let id = self.add(key.clone(), None);
        let tab = self.workspaces.get_mut(&key).unwrap().list.last_mut().unwrap();
        debug_assert_eq!(tab.id, id);
        tab.asleep = true;
        tab.address = TextEdit::new(&url);
        tab.url = url;
    }
}
fn address(input: &str) -> Option<String> {
    let text = input.trim();
    if text.is_empty() || text.chars().any(char::is_control) {
        return None;
    }
    let host = text.split(['/', '?', '#']).next()?;
    let local = host.split(':').next().is_some_and(|name| {
        name.eq_ignore_ascii_case("localhost")
            || name
                .parse::<std::net::Ipv4Addr>()
                .is_ok_and(|ip| ip.is_loopback())
    }) || host == "[::1]"
        || host.starts_with("[::1]:");
    let resource = if text.contains("://") {
        Url::parse(text).ok()?
    } else if !text.contains(char::is_whitespace) && (local || host.contains('.')) {
        Url::parse(&format!(
            "{}://{text}",
            if local { "http" } else { "https" }
        ))
        .ok()?
    } else if text.starts_with('/') || Url::parse(text).is_ok() || text.contains('@') {
        return None;
    } else {
        Url::parse_with_params("https://www.google.com/search", &[("q", text)]).ok()?
    };
    (matches!(resource.scheme(), "http" | "https")
        && resource.has_host()
        && resource.username().is_empty()
        && resource.password().is_none())
    .then(|| resource.into())
}
impl Model {
    // Do not send incomplete addresses or private browsing history to a
    // search service. Only Return or an explicit selection navigates.
    pub fn suggestions(&self, tab: &Tab) -> Vec<(&'static str, String, String)> {
        let text = tab.address.text.trim();
        if text.is_empty() || text == tab.url || tab.asleep || tab.find.is_some() {
            return vec![];
        }
        let needle = text.to_lowercase();
        let mut rows = vec![];
        if let Some(url) = address(text)
            && url.starts_with("https://www.google.com/search?")
        {
            rows.push(("magnifying-glass", text.to_owned(), url));
        }
        let marks = self
            .prefs
            .bookmarks
            .iter()
            .filter(|url| {
                url.to_lowercase().contains(&needle)
                    || self
                        .prefs
                        .bookmark_titles
                        .get(*url)
                        .is_some_and(|title| title.to_lowercase().contains(&needle))
            })
            .take(3);
        rows.extend(marks.map(|url| {
            (
                "star",
                self.prefs.bookmark_titles.get(url).unwrap_or(url).clone(),
                url.clone(),
            )
        }));
        if let Some(tabs) = self.tabs() {
            let visits = tabs
                .visits
                .iter()
                .filter(|(url, title)| {
                    !self.prefs.bookmarks.contains(url)
                        && (url.to_lowercase().contains(&needle)
                            || title.to_lowercase().contains(&needle))
                })
                .take(4);
            rows.extend(visits.map(|(url, title)| {
                (
                    "history",
                    if title.is_empty() {
                        url.clone()
                    } else {
                        title.clone()
                    },
                    url.clone(),
                )
            }));
        }
        rows
    }
    pub fn tabs(&self) -> Option<&Tabs> {
        self.browser.workspaces.get(&self.page)
    }
    pub fn web(&self) -> Option<&Tab> {
        let tabs = self.tabs()?;
        tabs.list.iter().find(|t| Some(t.id) == tabs.selected)
    }
    pub fn web_mut(&mut self) -> Option<&mut Tab> {
        let tabs = self.browser.workspaces.get_mut(&self.page)?;
        tabs.list.iter_mut().find(|t| Some(t.id) == tabs.selected)
    }
    pub fn browse(&mut self, command: Command) -> Effects<Effect> {
        use Command::*;
        let mut effects = Effects::none();
        match command {
            MoveTab(from, to) => {
                if let Some(tabs) = self.browser.workspaces.get_mut(&self.page) {
                    tabs.move_tab(from, to);
                }
                return effects;
            }
            Mute(id) => {
                if let Some(tab) = self
                    .browser
                    .workspaces
                    .get_mut(&self.page)
                    .and_then(|tabs| tabs.list.iter_mut().find(|tab| tab.id == id))
                    && !tab.asleep
                    && (tab.playing_audio || tab.muted)
                {
                    tab.muted = !tab.muted;
                    effects.push(Effect::Web(id, command));
                }
                return effects;
            }
            RemoveBookmark(url) => {
                let before = self.prefs.bookmarks.len();
                self.prefs.bookmarks.retain(|link| link != &url);
                if before != self.prefs.bookmarks.len() {
                    self.prefs.bookmark_titles.remove(&url);
                    effects.push(Effect::SavePreferences);
                }
                return effects;
            }
            RememberHistory => {
                self.prefs.remember_history ^= true;
                if !self.prefs.remember_history {
                    effects.push(Effect::Web(0, ClearHistory));
                }
                effects.push(Effect::SavePreferences);
                return effects;
            }
            ClearHistory => {
                if self.prefs.remember_history {
                    effects.push(Effect::Web(0, ClearHistory));
                }
                for tabs in self.browser.workspaces.values_mut() {
                    tabs.visits.clear();
                    for tab in &mut tabs.list {
                        tab.highlight = None;
                    }
                }
                self.browser.cleared_notice = Some("Browsing history cleared.");
                return effects;
            }
            ClearData => {
                if !self.browser.clearing
                    && self.browser.workspaces.values().all(|w| {
                        w.list
                            .iter()
                            .all(|tab| tab.url.is_empty() && tab.opener.is_none())
                    })
                {
                    self.browser.cleared_notice = None;
                    self.browser.clearing = true;
                    effects.push(Effect::Web(0, ClearData));
                }
                return effects;
            }
            BlockAds(value) => {
                if cfg!(target_os = "macos") && !self.browser.changing_blocker {
                    self.browser.changing_blocker = true;
                    self.browser.blocker_error.clear();
                    effects.push(Effect::Web(0, BlockAds(value)));
                }
                return effects;
            }
            SleepTabs => {
                self.prefs.sleep_tabs ^= true;
                effects.push(Effect::SavePreferences);
                return effects;
            }
            RestoreTabs => {
                self.prefs.restore_tabs ^= true;
                effects.push(Effect::SavePreferences);
                return effects;
            }
            ExternalLinks | ForgetBookmarks => {
                if matches!(command, ExternalLinks) {
                    self.prefs.external_links ^= true
                } else {
                    self.prefs.bookmarks.clear();
                    self.prefs.bookmark_titles.clear()
                }
                effects.push(Effect::SavePreferences);
                return effects;
            }
            _ if self.browser.clearing => return effects,
            Link(ref value)
                if self.prefs.external_links
                    || !self.page.workspace()
                    || !cfg!(target_os = "macos") =>
            {
                if let Some(url) = address(value) {
                    effects.push(Effect::Web(0, Visit(url)))
                }
                return effects;
            }
            NewChat if self.task().is_none() || self.folder().is_empty() => return effects,
            _ if !self.page.workspace() => return effects,
            _ => {}
        }
        if matches!(
            command,
            NewChat | Shell | New | Link(_) | Select(_) | Cycle(_)
        ) {
            self.work.hidden = false;
            self.work.compact_pane = self.compact();
        }
        match command {
            Kind(kind) => {
                use crate::browser::Kind as K;
                if let Some(tabs) = self.browser.workspaces.get_mut(&self.page)
                    && let Some(now) = tabs.selected.and_then(|id| tabs.list.iter().find(|t| t.id == id))
                {
                    let (was, id) = (now.kind(), now.id);
                    tabs.shown.retain(|(k, _)| *k != was);
                    tabs.shown.push((was, id));
                }
                if kind == K::Diff {
                    if matches!(self.work.panel, Panel::Files | Panel::Editor) {
                        self.work.panel = Panel::Changes;
                    }
                    return self.browse(Select(0));
                }
                if kind == K::Files
                    && self.web().is_none()
                    && matches!(self.work.panel, Panel::Files | Panel::Editor)
                    && !self.tabs().is_some_and(|tabs| tabs.list.iter().any(|t| t.files.is_some()))
                {
                    return effects;
                }
                let last = self.tabs().and_then(|tabs| {
                    let mine = |id: &u64| tabs.list.iter().any(|t| t.id == *id && t.kind() == kind);
                    let before = tabs.shown.iter().find(|(k, _)| *k == kind).map(|(_, id)| *id);
                    tabs.selected
                        .filter(mine)
                        .or(before.filter(mine))
                        .or_else(|| tabs.list.iter().rev().find(|t| t.kind() == kind).map(|t| t.id))
                });
                if let Some(id) = last {
                    return self.browse(Select(id));
                }
                return self.browse(Tool(match kind {
                    K::Files => crate::browser::Tool::Files,
                    K::Terminal => crate::browser::Tool::Terminal,
                    K::Chat => crate::browser::Tool::Chat,
                    _ => crate::browser::Tool::Page,
                }));
            }
            Tool(tool) => {
                if !tool.available(self) {
                    return effects;
                }
                use crate::browser::Tool as Choice;
                match tool {
                    Choice::Files => return self.new_files_tab(),
                    Choice::Page => return self.browse(NewPage),
                    Choice::Chat => return self.browse(NewChat),
                    Choice::Terminal => return self.browse(Shell),
                    _ => {}
                }
                if let Some(tab) = self.web().filter(|t| t.replaceable()) {
                    let id = tab.id;
                    self.browser
                        .workspaces
                        .get_mut(&self.page)
                        .unwrap()
                        .remove(id);
                }
                return self.reduce(match tool {
                    Choice::Diff => Action::Open(Panel::Changes),
                    Choice::Simulator => Action::Screen(viewer::Control::Toggle),
                    _ => unreachable!(),
                });
            }
            NewPage => {
                self.work.hidden = false;
                self.work.compact_pane = self.compact();
                if !self.web().is_some_and(Tab::replaceable) {
                    self.browser.add(self.page.clone(), None);
                }
                return self.browse(Focus);
            }
            NewChat | Shell => {
                if self.folder().is_empty() {
                    return effects;
                }
                let blank = self.web().filter(|tab| tab.replaceable()).map(|tab| tab.id);
                let id = blank.unwrap_or_else(|| self.browser.add(self.page.clone(), None));
                if command == NewChat {
                    let agent = pane::agent_for(self.task().unwrap()).unwrap_or_default();
                    let tab = self.web_mut().unwrap();
                    tab.chat = Some(Box::new(pane::Draft::new(agent)));
                    tab.title = tr("New Chat").into();
                    return effects;
                }
                let tab = self.web_mut().unwrap();
                tab.shell = true;
                tab.title = trf("Terminal %@", &[&id]);
                effects.push(Effect::Web(id, Shell))
            }
            New | Link(_) => {
                self.browser.add(self.page.clone(), None);
                if let Link(value) = command {
                    return self.browse(Visit(value));
                }
                if self.folder().is_empty() {
                    return self.browse(Focus);
                }
                self.web_mut().unwrap().choosing_tool = true;
            }
            Select(id) => {
                if id == 0 {
                    if self.folder().is_empty() {
                        return effects;
                    }
                    if let Some(tabs) = self.browser.workspaces.get_mut(&self.page) {
                        tabs.selected = None
                    }
                    return self.reduce(Action::Open(self.work.panel));
                }
                if let Some(tabs) = self.browser.workspaces.get_mut(&self.page)
                    && tabs.list.iter().any(|t| t.id == id)
                {
                    tabs.selected = Some(id);
                    return self.resume_files_tab();
                }
            }
            Cycle(step) => {
                if let Some(tabs) = self.tabs() {
                    let i = tabs
                        .list
                        .iter()
                        .position(|t| Some(t.id) == tabs.selected)
                        .map_or(0, |i| i + 1);
                    let first = usize::from(self.folder().is_empty());
                    let len = tabs.list.len() + 1 - first;
                    if len == 0 {
                        return effects;
                    }
                    let next = first
                        + (i as isize + step - first as isize).rem_euclid(len as isize) as usize;
                    return self.browse(Select(if next == 0 { 0 } else { tabs.list[next - 1].id }));
                }
            }
            _ => {
                if command == Sleep
                    && !self.web().is_some_and(|tab| {
                        self.tabs().is_some_and(|tabs| tab.can_sleep(&tabs.list))
                    })
                {
                    return effects;
                }
                let Some(tab) = self
                    .browser
                    .workspaces
                    .get_mut(&self.page)
                    .and_then(|tabs| tabs.list.iter_mut().find(|t| Some(t.id) == tabs.selected))
                else {
                    return effects;
                };
                let id = tab.id;
                if tab.files.is_some() && command != Close {
                    return effects;
                }
                if let Some(chat) = &mut tab.chat {
                    if command != Close {
                        return effects;
                    }
                    if !chat.bound
                        && (!chat.text.text.is_empty()
                            || self.images.contains_key(&Page::Chat(chat.id.clone())))
                    {
                        self.error =
                            "Clear the unsent message or start the chat before closing this tab."
                                .into();
                        return effects;
                    }
                    if chat.bound && !chat.text.text.is_empty() {
                        let key = Page::Chat(chat.id.clone());
                        let draft = std::mem::take(&mut chat.text);
                        self.drafts.insert(key, draft);
                    }
                } else if tab.shell {
                    match command {
                        Close => {
                            effects.push(Effect::Web(id, Close));
                            return effects;
                        }
                        EndShell(key) if key == id => {}
                        RestartShell(key) if key == id => {
                            effects.push(Effect::Web(id, command));
                            return effects;
                        }
                        _ => return effects,
                    }
                } else if matches!(command, EndShell(_) | RestartShell(_)) {
                    return effects;
                }
                match command {
                    Close | EndShell(_) => {
                        self.browser
                            .workspaces
                            .get_mut(&self.page)
                            .unwrap()
                            .remove(id);
                        effects.push(Effect::Web(id, command));
                        if self.files_tab().is_some() {
                            effects.extend(self.resume_files_tab());
                        } else if self.web().is_none()
                            && !self.folder().is_empty()
                            && self.work.panel != Panel::Editor
                        {
                            effects.push(Effect::Read(self.work.panel.read(), false))
                        }
                    }
                    DismissDownload(key) => {
                        if let Some(index) = tab.downloads.iter().position(|d| d.id == key) {
                            tab.downloads.remove(index);
                            effects.push(Effect::Web(id, command));
                        }
                    }
                    RevealDownload(key) => {
                        if tab
                            .downloads
                            .iter()
                            .any(|d| d.id == key && d.percent.is_none() && d.error.is_none())
                        {
                            effects.push(Effect::Web(id, command))
                        }
                    }
                    Bookmark => {
                        let url = tab.url.clone();
                        if !url.is_empty() {
                            let links = &mut self.prefs.bookmarks;
                            if links.contains(&url) {
                                links.retain(|x| x != &url);
                                self.prefs.bookmark_titles.remove(&url);
                            } else {
                                if !tab.title.trim().is_empty() {
                                    self.prefs
                                        .bookmark_titles
                                        .insert(url.clone(), tab.title.clone());
                                }
                                links.push(url)
                            }
                            effects.push(Effect::SavePreferences)
                        }
                    }
                    ToggleFavorites => tab.show_all_favorites ^= true,
                    Focus => {
                        tab.choosing_tool = false;
                        tab.address.set_selection(0, tab.address.text.len());
                        effects.push(Effect::Web(id, Focus))
                    }
                    Sleep => {
                        tab.asleep = true;
                        tab.find = None;
                        effects.push(Effect::Web(id, Sleep))
                    }
                    Resume | Reload if tab.asleep => {
                        tab.asleep = false;
                        tab.auto_sleep = false;
                        tab.loading = true;
                        tab.error.clear();
                        effects.push(Effect::Web(id, Resume))
                    }
                    Resume => {}
                    Submit => {
                        let text = tab.address.text.clone();
                        return self.browse(Visit(text));
                    }
                    Visit(value) => {
                        tab.choosing_tool = false;
                        let Some(url) = address(&value) else {
                            tab.error =
                                "Enter an HTTP or HTTPS address without credentials.".into();
                            return effects;
                        };
                        tab.asleep = false;
                        tab.auto_sleep = false;
                        tab.highlight = None;
                        tab.address = TextEdit::new(&url);
                        if tab.url != url {
                            tab.title.clear();
                        }
                        tab.url = url.clone();
                        tab.error.clear();
                        tab.loading = true;
                        effects.push(Effect::Web(id, Visit(url)));
                    }
                    Find => {
                        tab.find = if tab.find.is_some() {
                            None
                        } else {
                            Some(TextEdit::default())
                        };
                        effects.push(Effect::Web(id, Find))
                    }
                    Zoom(delta) => {
                        tab.zoom = if delta == 0 {
                            0
                        } else {
                            (tab.zoom + delta).clamp(-5, 15)
                        };
                        effects.push(Effect::Web(id, Zoom(tab.zoom)));
                    }
                    Reload | Back | Forward | Stop | External | Match(_) => {
                        tab.error.clear();
                        effects.push(Effect::Web(id, command))
                    }
                    _ => unreachable!(),
                }
            }
        }
        effects
    }
}
#[derive(Default)]
pub struct Views {
    erasing: Option<std::thread::JoinHandle<()>>,
    #[cfg(target_os = "macos")]
    pub dialog: Option<dialogs::Pending>,
    #[cfg(target_os = "macos")]
    transfer_due: Option<f64>,
    pub shells: HashMap<u64, session::Terminal>,
    #[cfg(target_os = "macos")]
    sleeper: sleep::Sleeper,
    #[cfg(target_os = "macos")]
    extensions: Option<cascade_webkit::Extensions>,
    #[cfg(target_os = "macos")]
    pub(super) live: HashMap<u64, cascade_webkit::Page>,
    #[cfg(target_os = "macos")]
    sleeping: HashMap<u64, cascade_webkit::History>,
}
impl Views {
    #[cfg(target_os = "macos")]
    fn extensions(&mut self) -> Option<&cascade_webkit::Extensions> {
        if self.extensions.is_none() {
            self.extensions = cascade_webkit::Extensions::new()
        }
        self.extensions.as_ref()
    }
    pub fn prune(&mut self, browser: &mut Browser, keep: impl Fn(&Page) -> bool) {
        browser.workspaces.retain(|page, tabs| {
            if keep(page) {
                return true;
            }
            for tab in &tabs.list {
                if let Some(shell) = self.shells.remove(&tab.id) {
                    shell.stop()
                }
                #[cfg(target_os = "macos")]
                {
                    self.live.remove(&tab.id);
                    self.sleeping.remove(&tab.id);
                }
            }
            false
        })
    }
    pub fn slot(&self, id: u64) -> Option<&rune::NativeView> {
        #[cfg(target_os = "macos")]
        return self.live.get(&id).map(|p| &p.slot);
        #[cfg(not(target_os = "macos"))]
        {
            let _ = id;
            None
        }
    }
}
impl State {
    #[cfg(target_os = "macos")]
    pub fn blocker_result(&mut self, enable: bool, result: Result<(), &str>) {
        self.model.browser.changing_blocker = false;
        match result {
            Ok(()) => {
                self.model.prefs.block_ads = enable;
                self.save_preferences()
            }
            Err(msg) => self.model.browser.blocker_error = msg.into(),
        }
    }
    pub fn web_command(&mut self, id: u64, command: Command, tx: &mut Tx) {
        use Command::*;
        if command == ClearHistory {
            self.erase_history();
            return;
        }
        if matches!(command, Shell | RestartShell(_)) {
            if self
                .web_views
                .shells
                .get(&id)
                .is_some_and(|sh| sh.ended.is_none())
            {
                return;
            }
            let shell = if self.preview {
                session::Terminal::fixture(
                    b"$ git status\r\nOn branch quiet-hours\r\nWorking tree clean\r\n$ ",
                )
            } else if let Some(wake) = self.wake.get() {
                session::Terminal::spawn(
                    session::launch(self.model.folder(), None, ""),
                    wake.clone(),
                    None,
                )
            } else {
                return;
            };
            self.web_views.shells.insert(id, shell);
            tx.focus_when_shown(format!("pane-shell-{id}"), false);
            return;
        }
        if command == Close
            && let Some(shell) = self.web_views.shells.get(&id)
        {
            if shell.ended.is_none() {
                tx.popup_menu(
                    rune::PopupMenu::new()
                        .item(rune::PopupItem::new("cancel", "Cancel"))
                        .item(rune::PopupItem::new("end", "Stop Shell and Close Tab")),
                    "web-close",
                    move |s: &mut State, pick, tx| {
                        if pick == Some("end") {
                            s.act(Action::Web(EndShell(id)), tx)
                        }
                    },
                );
            } else {
                self.act(Action::Web(EndShell(id)), tx)
            }
            return;
        }
        if let EndShell(key) = command {
            if let Some(shell) = self.web_views.shells.remove(&key) {
                shell.stop()
            }
            return;
        }
        if let Visit(url) = &command
            && (id == 0 || !cfg!(target_os = "macos"))
        {
            let _ = tx.open_url(url);
            return;
        }
        if matches!(command, New | Focus) {
            tx.focus_when_shown("web-address", false);
            return;
        }
        #[cfg(target_os = "macos")]
        {
            if let BlockAds(enable) = command {
                if let Some(handle) = self.menu_handle.clone().filter(|_| !self.preview)
                    && let Some(host) = self.web_views.extensions()
                {
                    host.set(enable, move |result| {
                        handle.update(move |s, tx| {
                            s.blocker_result(enable, result);
                            tx.instant()
                        })
                    });
                } else {
                    self.blocker_result(enable, Err("Web extensions require a macOS window."))
                }
                return;
            }
            if matches!(command, ClearData) {
                if let Some(handle) = self.menu_handle.clone().filter(|_| !self.preview) {
                    self.web_views.sleeping.clear();
                    cascade_webkit::clear_data(move || {
                        handle.update(|s, tx| {
                            s.model.browser.clearing = false;
                            s.model.browser.cleared_notice = Some("Cookies and site data cleared.");
                            tx.instant()
                        })
                    });
                } else {
                    self.model.browser.clearing = false;
                }
                return;
            }
            if let Mute(_) = command {
                if let Some(tab) = self
                    .model
                    .tabs()
                    .and_then(|tabs| tabs.list.iter().find(|tab| tab.id == id))
                    && let Some(view) = self.web_views.live.get(&id)
                {
                    view.mute(tab.muted);
                }
                return;
            }
            if let DismissDownload(key) = command {
                if let Some(view) = self.web_views.live.get(&id) {
                    view.dismiss_download(key);
                }
                return;
            }
            if let RevealDownload(key) = command {
                if let Some(item) = self.model.web().filter(|tab| tab.id == id).and_then(|tab| {
                    tab.downloads
                        .iter()
                        .find(|d| d.id == key && d.percent.is_none() && d.error.is_none())
                }) && let Err(error) = tx.reveal_path(&item.path)
                {
                    self.model.error = error.to_string();
                }
                return;
            }
            if matches!(command, Sleep) {
                if self
                    .web_views
                    .live
                    .get(&id)
                    .is_some_and(|p| p.downloads().iter().any(|d| d.running()))
                {
                    if let Some(tab) = self.model.web_mut().filter(|tab| tab.id == id) {
                        tab.asleep = false;
                    }
                    return;
                }
                if let Some(page) = self.web_views.live.remove(&id)
                    && let Some(history) = page.history()
                {
                    self.web_views.sleeping.insert(id, history);
                }
                return;
            }
            if matches!(command, Close) {
                self.web_views.sleeping.remove(&id);
                self.web_views.live.remove(&id);
                return;
            }
            let Some(tab) = self.model.web_mut().filter(|t| t.id == id) else {
                return;
            };
            if matches!(command, External) {
                if let Some(url) = address(&tab.url) {
                    let _ = tx.open_url(&url);
                }
                return;
            }
            if matches!(command, Find) && tab.find.is_some() {
                tx.focus_when_shown("web-find", false);
                return;
            }
            if matches!(command, Visit(_) | Resume) {
                let url = &tab.url;
                if self.preview || self.menu_handle.is_none() {
                    tab.loading = false;
                    return;
                }
                if !self.web_views.live.contains_key(&id) {
                    let Some(host) = self.web_views.extensions() else {
                        tab.error = "Cannot attach WebKit to this window.".into();
                        tab.loading = false;
                        return;
                    };
                    let handle = self.menu_handle.clone().unwrap();
                    let Some(page) = cascade_webkit::Page::new(
                        host,
                        std::rc::Rc::new(move || handle.update_if(|s, tx| s.poll_web(tx))),
                    ) else {
                        tab.error = "Cannot attach the browser to this window.".into();
                        tab.loading = false;
                        return;
                    };
                    self.web_views.live.insert(id, page);
                }
                let view = &self.web_views.live[&id];
                if tab.muted {
                    view.mute(true);
                }
                view.zoom(1. + f64::from(tab.zoom) / 10.);
                if let Some(history) = self.web_views.sleeping.remove(&id)
                    && matches!(command, Resume)
                    && view.restore(history)
                {
                    return;
                }
                if !view.load(url) {
                    tab.error = "Cannot open this address.".into();
                    tab.loading = false
                }
                return;
            }
            let Some(view) = self.web_views.live.get(&id) else {
                return;
            };
            match command {
                Reload if view.status().0.is_empty() => {
                    view.load(&tab.url);
                }
                Reload => view.reload(),
                Stop => view.stop(),
                Back => view.back(),
                Forward => view.forward(),
                Zoom(n) => view.zoom(1. + f64::from(n) / 10.),
                Find => view.find("", false),
                Match(back) => {
                    if let Some(q) = &tab.find {
                        view.find(&q.text, back)
                    }
                }
                _ => {}
            }
        }
    }
    #[cfg(target_os = "macos")]
    pub fn poll_web(&mut self, tx: &mut Tx) -> bool {
        use cascade_webkit::Event;
        if self.web_views.live.is_empty() {
            return false;
        }
        let mut events = vec![];
        for (&id, view) in &self.web_views.live {
            events.extend(view.events().into_iter().map(|e| (id, e)));
        }
        if events.is_empty() {
            return false;
        }
        for (id, event) in events {
            if let Event::Dialog(request) = event {
                self.show_web_dialog(id, request, tx);
                continue;
            }
            if let Event::ReadyToSleep(token, storage) = event {
                self.finish_sleep(id, token, storage);
                continue;
            }
            let Some((key, tabs)) = self
                .model
                .browser
                .workspaces
                .iter_mut()
                .find(|(_, tabs)| tabs.list.iter().any(|t| t.id == id))
            else {
                continue;
            };
            let tab = tabs.list.iter_mut().find(|t| t.id == id).unwrap();
            match event {
                Event::ReadyToSleep(..) | Event::Dialog(_) => unreachable!(),
                Event::Navigating => {
                    self.web_views.dialog.take_if(|d| d.tab == id);
                    tab.error.clear();
                }
                Event::Changed => {
                    let Some(view) = self.web_views.live.get(&id) else {
                        continue;
                    };
                    tab.downloads = read_downloads(view);
                    self.web_views.sleeper.invalidate(id);
                    let (url, title, back, forward, loading) = view.status();
                    // Audio, download and title notifications after Clear History
                    // must not put an already open page back into suggestions.
                    let navigated = tab.loading || tab.url != url;
                    if url.starts_with("https://") || url.starts_with("http://") {
                        if tab.address.text == tab.url && tab.url != url {
                            tab.address = TextEdit::new(&url)
                        }
                        tab.url = url;
                    }
                    if loading && !tab.loading {
                        tab.error.clear()
                    }
                    if tab.muted && tab.loading && !loading {
                        view.mute(true);
                    }
                    tab.playing_audio = view.playing_audio();
                    tab.title = title;
                    tab.back = back;
                    tab.forward = forward;
                    tab.loading = loading;
                    if !loading && navigated {
                        tabs.remember(id);
                    }
                }
                Event::Error(e) => {
                    self.web_views.dialog.take_if(|d| d.tab == id);
                    tab.error = e;
                    tab.loading = false
                }
                Event::Popup(page) => {
                    let key = key.clone();
                    let child = self.model.browser.add(key, Some(id));
                    self.web_views.live.insert(child, *page);
                    // A popup can finish loading before its opener's event is drained.
                    if let Some(handle) = &self.menu_handle {
                        handle.update_if(|s, tx| s.poll_web(tx))
                    }
                }
                Event::Closed => {
                    tabs.remove(id);
                    self.web_views.live.remove(&id);
                }
            }
        }
        self.sync_pane(tx);
        self.schedule_sleep(tx);
        self.sync_menu();
        true
    }
}

// Only bound thread IDs and ordinary workspace links survive a clean quit. Never
// serialize WebKit state, redirects with query tokens, fragments or popups.
#[derive(serde::Serialize, serde::Deserialize)]
struct SavedTab {
    task: bool,
    key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    thread: Option<String>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    url: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    files: bool,
    selected: bool,
}
fn restorable(raw: &str) -> bool {
    let Ok(url) = Url::parse(raw) else {
        return false;
    };
    matches!(url.scheme(), "https" | "http")
        && url.has_host()
        && url.username().is_empty()
        && url.password().is_none()
        && url.query().is_none()
        && url.fragment().is_none()
        && !url.path().to_ascii_lowercase().split('/').any(|part| {
            matches!(
                part,
                "signin" | "login" | "auth" | "oauth" | "callback" | "logout"
            )
        })
}
impl Browser {
    pub fn save(&self, dir: &std::path::Path, enabled: bool) -> std::io::Result<()> {
        let file = dir.join("rune-tabs.json");
        if !enabled {
            return match std::fs::remove_file(file) {
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
                other => other,
            };
        }
        let mut saved = vec![];
        for (page, tabs) in &self.workspaces {
            let (task, key) = match page {
                Page::Task(id) => (true, id),
                Page::Chat(id) => (false, id),
                _ => continue,
            };
            for tab in &tabs.list {
                let thread = tab
                    .chat
                    .as_ref()
                    .filter(|d| task && d.bound)
                    .map(|d| d.id.clone());
                if tab.opener.is_none()
                    && (tab.files.is_some() || thread.is_some() || restorable(&tab.url))
                {
                    saved.push(SavedTab {
                        task,
                        key: key.clone(),
                        url: if thread.is_some() {
                            String::new()
                        } else {
                            tab.url.clone()
                        },
                        thread,
                        files: tab.files.is_some(),
                        selected: tabs.selected == Some(tab.id),
                    });
                }
            }
        }
        let tmp = dir.join("rune-tabs.json.tmp");
        std::fs::write(&tmp, serde_json::to_vec(&saved)?)?;
        std::fs::rename(tmp, file)
    }
    pub fn restore(&mut self, dir: &std::path::Path) -> std::io::Result<()> {
        let bytes = match std::fs::read(dir.join("rune-tabs.json")) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            other => other?,
        };
        for saved in serde_json::from_slice::<Vec<SavedTab>>(&bytes)? {
            if saved.files && (saved.thread.is_some() || !saved.url.is_empty()) {
                continue;
            }
            let chat = match saved.thread {
                Some(id) if saved.task && saved.url.is_empty() && !id.is_empty() => {
                    Some(Box::new(pane::Draft::restored(id)))
                }
                None if saved.files || restorable(&saved.url) => None,
                _ => continue,
            };
            let key = if saved.task {
                Page::Task(saved.key)
            } else {
                Page::Chat(saved.key)
            };
            self.next += 1;
            let tabs = self.workspaces.entry(key).or_default();
            if let Some(chat) = &chat
                && tabs
                    .list
                    .iter()
                    .any(|tab| tab.chat.as_ref().is_some_and(|d| d.id == chat.id))
            {
                continue;
            }
            tabs.list.push(Tab {
                id: self.next,
                asleep: chat.is_none() && !saved.files,
                files: saved.files.then(Box::default),
                title: if saved.files {
                    tr("Files").into()
                } else if chat.is_some() {
                    tr("Chat").into()
                } else {
                    String::new()
                },
                chat,
                address: TextEdit::new(&saved.url),
                url: saved.url,
                ..Default::default()
            });
            if saved.selected {
                tabs.selected = Some(self.next)
            }
        }
        Ok(())
    }
}

#[cfg(target_os = "macos")]
fn read_downloads(page: &cascade_webkit::Page) -> Vec<Download> {
    page.downloads()
        .iter()
        .map(|d| Download {
            id: d.id,
            path: d.path.clone(),
            percent: d.fraction().map(|n| (n * 100.) as u8),
            error: d.error.clone(),
        })
        .collect()
}

#[cfg(target_os = "macos")]
impl State {
    pub fn poll_downloads(&mut self, now: f64, tx: &mut Tx) -> bool {
        if !self.visible
            || self.model.inspector_hidden()
            || self.model.form.sheet != Sheet::Closed
            || !self.model.web().is_some_and(Tab::downloading)
        {
            self.web_views.transfer_due = None;
            return false;
        }
        if self.web_views.transfer_due.is_some_and(|at| at > now) {
            return false;
        }
        let Some(tab) = self.model.web_mut() else {
            return false;
        };
        let Some(page) = self.web_views.live.get(&tab.id) else {
            return false;
        };
        let items = read_downloads(page);
        let changed = items != tab.downloads;
        if changed {
            tab.downloads = items;
        }
        if tab.downloading() {
            self.web_views.transfer_due = Some(now + 0.3);
            tx.wake_at(now + 0.3);
        }
        changed
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Command::*;
    #[test]
    fn navigation_only_accepts_web_addresses_and_explicit_search_text() {
        for bad in [
            "",
            "file:///tmp/key",
            "javascript:alert(1)",
            "data:text/html,x",
            "https://user:pw@host/",
            "/Users/name",
            "https://host\nfile",
        ] {
            assert_eq!(address(bad), None, "{bad}");
        }
        for (typed, expected) in [
            ("github.com/login", "https://github.com/login"),
            ("localhost:8080", "http://localhost:8080/"),
            ("two words", "https://www.google.com/search?q=two+words"),
        ] {
            assert_eq!(address(typed).as_deref(), Some(expected));
        }
    }
    #[test]
    fn sound_is_scoped_to_the_tab_and_playing_tabs_stay_awake() {
        let mut s = State::new();
        preview::workspace(&mut s);
        let m = &mut s.model;
        m.browse(New);
        let tab = m.web_mut().unwrap();
        tab.url = "https://example.org/".into();
        tab.playing_audio = true;
        let first = tab.id;
        m.browse(Sleep);
        assert!(!m.web().unwrap().asleep);
        assert!(
            matches!(m.browse(Mute(first)), rune::machine::Effects::One(Effect::Web(id, Mute(_))) if id == first)
        );
        m.web_mut().unwrap().playing_audio = false;
        m.browse(New);
        assert!(m.browse(Mute(m.web().unwrap().id)).is_empty());
        assert!(!m.web().unwrap().muted);
        let second = m.web().unwrap().id;
        m.browse(Mute(first));
        assert_eq!(m.web().unwrap().id, second);
        // No playback after unmuting: a stale second click has no target.
        assert!(m.browse(Mute(first)).is_empty());
        m.browse(Select(first));
        assert!(!m.web().unwrap().muted);
        m.web_mut().unwrap().playing_audio = true;
        m.browse(Select(second));
        m.browse(Mute(first));
        assert_eq!(m.web().unwrap().id, second);
        m.browse(Select(first));
        assert!(m.web().unwrap().muted);
    }
    #[test]
    fn neither_side_of_a_login_popup_can_sleep_until_the_popup_closes() {
        let mut s = State::new();
        preview::workspace(&mut s);
        let m = &mut s.model;
        m.browse(New);
        let parent = m.web().unwrap().id;
        m.web_mut().unwrap().url = "https://example.org/".into();
        let child = m.browser.add(m.page.clone(), Some(parent));
        m.web_mut().unwrap().url = "https://example.org/auth".into();
        for id in [child, parent, child] {
            m.browse(Select(id));
            m.browse(Sleep);
            assert!(!m.web().unwrap().asleep);
        }
        m.browse(Close);
        assert_eq!(m.web().unwrap().id, parent);
        m.browse(Sleep);
        assert!(m.web().unwrap().asleep);
    }
    #[test]
    fn tabs_remain_scoped_and_drop_auth_redirects_on_restore() {
        let mut s = State::new();
        preview::workspace(&mut s);
        let m = &mut s.model;
        let origin = m.page.clone();
        m.browse(New);
        m.browse(Visit("https://github.com/alice/project".into()));
        let first = m.web().unwrap().id;
        m.browse(New);
        m.browse(Visit("https://example.org/callback?code=private".into()));
        m.browse(Cycle(-1));
        assert_eq!(m.web().unwrap().id, first);
        m.browse(Bookmark);
        assert_eq!(m.prefs.bookmarks, ["https://github.com/alice/project"]);
        m.browse(Bookmark);
        assert!(m.prefs.bookmarks.is_empty());
        m.reduce(Action::Select(Page::Dashboard));
        assert!(m.web().is_none());
        m.reduce(Action::Select(origin.clone()));
        assert_eq!(m.web().unwrap().id, first);
        let dir = tempfile::tempdir().unwrap();
        m.browser.save(dir.path(), true).unwrap();
        let mut restored = Browser::default();
        restored.restore(dir.path()).unwrap();
        let tabs = &restored.workspaces[&origin];
        assert_eq!(tabs.list.len(), 1);
        assert!(tabs.list[0].asleep);
        assert_eq!(tabs.selected, Some(tabs.list[0].id));
        assert_eq!(tabs.list[0].url, "https://github.com/alice/project");
        restored.save(dir.path(), false).unwrap();
        assert!(!dir.path().join("rune-tabs.json").exists());
        m.browse(Close);
        assert_ne!(m.web().unwrap().id, first);
        m.browse(Close);
        assert!(m.web().is_none());
    }
    #[test]
    fn browser_toolbar_resizes_and_closing_preserves_the_workspace() {
        for scale in [1., 2.] {
            let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(scale == 2., scale));
            rt.update(|s, _| preview::workspace(s));
            rt.frame(0.);
            rt.click("kind-page");
            rt.frame(0.);
            assert!(rt.find("web-address").is_some());
            assert!(rt.native_views().is_empty());
            rt.update(|s, tx| {
                for _ in 0..8 {
                    s.act(Action::Web(New), tx)
                }
                s.act(Action::Web(Visit("https://example.org/".into())), tx);
                s.act(Action::Web(Find), tx);
                s.model.web_mut().unwrap().playing_audio = true;
            });
            for w in [910., 909., 760., 1420., 1000.] {
                rt.set_viewport((w, 540.), scale);
                for _ in 0..3 {
                    rt.frame(0.016);
                }
                rt.update(|s, tx| {
                    if s.model.inspector_hidden() {
                        s.act(Action::Inspector, tx)
                    }
                });
                for _ in 0..3 {
                    rt.frame(0.016);
                }
                for key in [
                    "web-close",
                    "new-tab",
                    "web-address",
                    "web-find",
                    "mute-tab",
                    "web-bookmark",
                    if w == 909. { "tab-1" } else { "tab-list" },
                    "hide-pane",
                ] {
                    let rect = rt
                        .elements()
                        .into_iter()
                        .find(|e| e.path.rsplit('/').next() == Some(key))
                        .unwrap_or_else(|| panic!("missing {key} at {w}"))
                        .rect;
                    assert!(
                        rect[0] >= 0. && rect[2] > 0. && rect[0] + rect[2] <= w + 0.5,
                        "{key} {rect:?} at {w}"
                    );
                }
            }
            rt.click("mute-tab");
            rt.frame(0.);
            assert!(rt.state.model.web().unwrap().muted);
            rt.update(|s, tx| {
                s.act(Action::Web(Sleep), tx);
                assert!(!s.model.web().unwrap().asleep);
                s.model.web_mut().unwrap().playing_audio = false;
                s.act(Action::Web(Sleep), tx);
            });
            rt.frame(0.);
            assert!(rt.find("web-resume").is_some());
            rt.click("web-resume");
            rt.frame(0.);
            assert!(!rt.state.model.web().unwrap().asleep);
            rt.click("web-close");
            rt.frame(0.);
            assert_eq!(rt.state.model.tabs().unwrap().list.len(), 8);
            assert_eq!(rt.state.model.work.panel, Panel::Changes);
        }
    }
}

#[test]
fn browsing_suggestions_omit_auth_redirects_and_other_workspaces() {
    let mut s = State::new();
    preview::web_search(&mut s);
    let m = &mut s.model;
    let tabs = m.browser.workspaces.get_mut(&m.page).unwrap();
    let id = tabs.selected.unwrap();
    for url in [
        "https://git.example.org/atlas",
        "https://git.example.org/auth",
        "https://git.example.org/?code=private",
        "https://github.com/",
    ] {
        tabs.list[0].url = url.into();
        tabs.remember(id);
    }
    let items = m.suggestions(m.web().unwrap());
    assert_eq!(items.len(), 4);
    assert_eq!(items[3].2, "https://git.example.org/atlas");
    m.reduce(Action::Select(Page::Task("Saved routes".into())));
    m.browse(Command::New);
    m.web_mut().unwrap().address = TextEdit::new("git");
    assert_eq!(m.suggestions(m.web().unwrap()).len(), 3);
    m.browse(Command::ClearData);
    assert!(!m.browser.clearing);
}

#[test]
fn clearing_suggestions_preserves_live_pages_bookmarks_and_website_data() {
    let mut s = State::new();
    preview::web_search(&mut s);
    let m = &mut s.model;
    let page = m.page.clone();
    let marks = m.prefs.bookmarks.clone();
    let tabs = m.browser.workspaces.get_mut(&page).unwrap();
    let id = tabs.selected.unwrap();
    tabs.list[0].url = "https://git.example.org/atlas".into();
    tabs.remember(id);
    m.reduce(Action::Select(Page::Task("Saved routes".into())));
    m.browse(Command::New);
    let tabs = m.browser.workspaces.get_mut(&m.page).unwrap();
    tabs.list[0].url = "https://git.example.org/maps".into();
    tabs.remember(tabs.selected.unwrap());
    assert!(m.browser.workspaces.values().all(|t| t.visits.len() == 1));
    // Only a Web effect can reach the WebKit store or close a page.
    assert!(m.browse(Command::ClearHistory).is_empty());
    assert!(m.browser.workspaces.values().all(|t| t.visits.is_empty()));
    assert_eq!(m.prefs.bookmarks, marks);
    assert_eq!(m.browser.workspaces[&page].selected, Some(id));
    assert_eq!(
        m.browser.workspaces[&page].list[0].url,
        "https://git.example.org/atlas"
    );
    assert_eq!(m.web().unwrap().url, "https://git.example.org/maps");
    assert!(!m.browser.clearing);
}
