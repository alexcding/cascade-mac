//! Window state and pure transitions. The reducer never touches the host, router or clock.
use super::*;
use rune::machine::{Attempt, Effects, Seq};
use std::collections::{HashMap, HashSet};
use std::path::Path;

#[derive(Clone, Debug, Default, PartialEq, Eq, Hash)]
pub enum Page {
    #[default]
    Dashboard,
    Pulls,
    Review(review::Pull),
    Tickets,
    Board(String),
    Automation,
    Task(String),
    Chat(String),
    RemoteTask(String, String),
    RemoteChat(String, String),
}
impl Page {
    pub fn workspace(&self) -> bool {
        matches!(self, Self::Task(_) | Self::Chat(_))
    }
    pub fn tickets(&self) -> bool {
        matches!(self, Self::Tickets | Self::Board(_))
    }
    pub fn pulls(&self) -> bool {
        matches!(self, Self::Pulls | Self::Review(_))
    }
    pub fn snapshots(&self) -> bool {
        self.tickets() || self.pulls() || matches!(self, Self::Dashboard)
    }
}
#[derive(Clone, Copy, PartialEq, Debug, Default)]
pub enum Panel {
    #[default]
    Changes,
    History,
    Files,
    Editor,
}
#[derive(
    Clone, Copy, PartialEq, Eq, Hash, Debug, Default, serde::Serialize, serde::Deserialize,
)]
pub enum Agent {
    #[default]
    Codex,
    Claude,
    Shell,
}
impl Agent {
    pub fn cli(self) -> &'static str {
        match self {
            Self::Codex => "codex",
            Self::Claude => "claude",
            Self::Shell => "",
        }
    }
    pub fn provider(self) -> &'static str {
        match self {
            Self::Claude => "claudeAgent",
            _ => self.cli(),
        }
    }
}
#[derive(Clone, Copy, PartialEq, Default, Debug)]
pub enum Sheet {
    Welcome,
    Clear,
    Documents,
    Product,
    Voice,
    Peer,
    #[default]
    Closed,
    Search,
    Tray,
    Project,
    Account,
    Rename,
    DeleteChat,
    RemoveProject,
    RemoveTask,
    Task,
    Chat,
    PickModel,
    Settings,
    Commit,
    Discard,
}
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum AccountItem {
    Settings,
    Mobile,
}

#[derive(Default)]
pub struct Form {
    pub first: Option<Box<composer::first::First>>,
    pub lookup: Option<Box<session::start::link::Lookup>>,
    pub pull: Option<review::agent::TaskLink>,
    pub setup_page: u8,
    pub peer: Option<remote::commands::Dialog>,
    pub account_item: Option<AccountItem>,
    pub parent: Option<Box<Form>>,
    pub target: Option<Page>,
    pub return_project: Option<String>,
    pub checked_project: bool,
    pub removal: Option<Box<lifecycle::Preview>>,
    pub editing: bool,
    pub forward_webhooks: bool,
    pub board_enabled: bool,
    pub issues_enabled: bool,
    pub ide_target: TextEdit,
    pub worktree_setup: TextEdit,
    pub worktree_include: TextEdit,
    pub create_folder: bool,
    pub location: TextEdit,
    pub detected_path: String,
    pub needs_git: bool,
    pub init_git: bool,
    pub icon_query: TextEdit,
    pub picking_icon: bool,
    pub cycle: isize,
    pub model_target: Option<session::models::Recipient>,
    pub apply_model: Option<menu::Preset>,
    pub picker_selection: Option<menu::Preset>,
    pub icon: String,
    pub ide: String,
    pub command: TextEdit,
    pub scope: usize,
    pub highlighted: Option<Page>,
    pub search_guard: Option<cascade_backend::ffi::SearchGuard>,
    pub search_due: Option<f64>,
    pub hits: HashMap<Page, (usize, String)>,
    pub include_untracked: bool,
    pub committed: String,
    pub branches: Vec<String>,
    pub remote_branches: HashSet<String>,
    pub checkouts: HashMap<String, String>,
    pub chooser: session::start::Chooser,
    pub branch_picker: bool,
    pub branch_filter: TextEdit,
    pub existing: bool,
    pub work_branch: String,
    pub sheet: Sheet,
    pub project: String,
    pub agent: Agent,
    pub name: TextEdit,
    pub path: TextEdit,
    pub repo: TextEdit,
    pub jira: TextEdit,
    pub base: TextEdit,
    pub model: TextEdit,
    pub models: Vec<Value>,
    pub preview: Value,
}
impl Form {
    pub fn project_page(&self) -> bool {
        self.sheet == Sheet::Project && self.editing && self.parent.is_none()
    }
    pub fn start(&self) -> bool {
        matches!(self.sheet, Sheet::Task | Sheet::Chat)
    }
    pub fn folder(&self) -> String {
        if let Some(project) = self.peer_project() {
            if self.create_folder {
                let parent = project.expand(&self.location.text);
                if !remote::projects::valid_path(&parent) {
                    return String::new();
                }
                return format!("{}/{}", parent.trim_end_matches('/'), self.name.text.trim());
            }
            return project.expand(&self.path.text);
        }
        if self.create_folder {
            Path::new(self.location.text.trim())
                .join(self.name.text.trim())
                .to_string_lossy()
                .into_owned()
        } else {
            self.path.text.trim().to_owned()
        }
    }
    pub fn complete(&self) -> bool {
        if self.start()
            && (self.staging() || self.agent == Agent::Shell && !self.start_images().is_empty())
        {
            return false;
        }
        let named = !self.name.text.trim().is_empty();
        match self.sheet {
            Sheet::Welcome => false,
            Sheet::Clear => true,
            Sheet::Peer => self.peer.as_ref().is_some_and(|p| p.wait.is_none()),
            Sheet::Project => {
                if let Some(p) = self.peer_project() {
                    return named
                        && !p.browsing
                        && self.peer.as_ref().is_some_and(|d| d.wait.is_none())
                        && remote::projects::valid_path(&self.folder())
                        && if self.create_folder {
                            !self.name.text.contains('/')
                        } else {
                            !self.needs_git || self.init_git
                        };
                }
                named
                    && (if self.create_folder {
                        Path::new(self.location.text.trim()).is_absolute()
                            && !self.name.text.contains(std::path::is_separator)
                            && Path::new(self.name.text.trim()).file_name().is_some()
                            && !matches!(self.name.text.trim(), "." | "..")
                    } else {
                        Path::new(self.path.text.trim()).is_absolute()
                            && (!self.needs_git || self.init_git)
                    })
            }
            Sheet::Rename => {
                named || matches!(self.target, Some(Page::Task(_) | Page::RemoteTask(..)))
            }
            Sheet::RemoveProject => self.checked_project,
            Sheet::RemoveTask => self.removal.is_some(),
            Sheet::DeleteChat => matches!(self.target, Some(Page::Chat(_))),
            Sheet::Task => {
                !self.project.is_empty()
                    && (!self.uses_existing() || !self.work_branch.is_empty())
                    && self.lookup.as_ref().is_none_or(|link| link.actionable())
            }
            Sheet::Chat | Sheet::PickModel => !self.model.text.trim().is_empty(),
            Sheet::Commit => {
                self.committed.is_empty()
                    && (self.preview["tracked"] == true
                        || self.include_untracked
                            && self.preview["untracked"].as_u64().unwrap_or(0) > 0)
            }
            Sheet::Settings => true,
            Sheet::Discard => true,
            Sheet::Documents
            | Sheet::Product
            | Sheet::Voice
            | Sheet::Account
            | Sheet::Search
            | Sheet::Closed
            | Sheet::Tray => false,
        }
    }
}
#[derive(serde::Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct Project {
    #[serde(flatten)]
    pub info: cascade_backend::Project,
    #[serde(default)]
    pub prs: Vec<Value>,
    pub sync_error: Option<String>,
    pub last_synced: Option<String>,
}
#[derive(Default)]
pub struct Library {
    pub projects: Vec<Project>,
    pub tasks: Vec<cascade_backend::Session>,
    pub chats: Vec<Value>,
    pub automations: Vec<Value>,
    pub runs: Vec<Value>,
    pub logs: Vec<settings::activity::Entry>,
    pub reviews: Vec<Value>,
    pub account: String,
    pub usage: Value,
    pub activity: HashMap<Page, sidebar::Activity>,
    pub wanted: HashSet<Page>,
}
#[derive(Default)]
pub struct Document {
    pub filename: String,
    pub revision: String,
    pub buffer: Option<Box<cascade_chat_view::editor::Editor>>,
    pub height: f32,
}
#[derive(Default)]
pub struct Workspace {
    pub terminal: bool,
    pub terminal_area: (f32, f32),
    pub panel: Panel,
    pub maximized: bool,
    pub hidden: bool,
    pub compact_pane: bool,
    pub history: documents::history::History,
    pub changes: documents::changes::Changes,
    pub files: documents::outline::Listing,
    pub files_truncated: bool,
    pub files_failed: bool,
    pub tree_size: documents::TreeSize,
    pub commands: Option<(Agent, Vec<Value>)>,
    pub expanded: documents::outline::Expansion,
    pub files_version: Attempt,
    pub filter: TextEdit,
    pub doc: Document,
    pub open_files: Vec<String>,
    pub(super) edits: HashMap<String, Document>,
    pub saves: std::collections::VecDeque<String>,
    pub find: TextEdit,
    pub finding: bool,
    pub finder: documents::Finder,
    pub folder_card: Option<documents::FolderCard>,
    pub draft: TextEdit,
    pub sequence: u64,
    pub revision: String,
    pub again: bool,
    pub approval: Option<Box<chat_request::Request>>,
    pub working: bool,
}
#[derive(Default)]
pub struct Requests {
    pub serial: Seq,
    pub pending: HashMap<Read, Attempt>,
    pub busy: bool,
}
#[derive(Default)]
pub struct Model {
    pub suggestions: composer::suggestions::Menus,
    pub icons: file_icons::Icons,
    pub browser: browser::Browser,
    pub prefs: settings::Preferences,
    pub settings: settings::Settings,
    pub page: Page,
    pub library: Library,
    pub warmups: HashMap<String, readiness::Warmup>,
    pub github_down: bool,
    pub macs: HashMap<String, remote::Machine>,
    pub tickets: tickets::Tickets,
    pub form: Form,
    pub work: Workspace,
    pub agent_prompt: Option<session::prompt::Prompt>,
    pub images: HashMap<Page, Vec<composer::Image>>,
    pub drafts: HashMap<Page, TextEdit>,
    pub requests: Requests,
    pub inbox: pulls::Inbox,
    pub automation_filter: usize,
    pub automation: automation::Automation,
    pub automation_query: TextEdit,
    pub session_board: bool,
    pub dashboard_project: String,
    pub hide_sidebar: bool,
    pub shortcut_hints: bool,
    pub narrow: bool,
    pub sidebar: f32,
    pub pane: f32,
    pub code_size: u8,
    pub scheme: rune::ColorScheme,
    pub error: String,
    pub connected: bool,
    pub interval: u64,
}

#[derive(Clone, Debug)]
pub enum Action {
    Log(settings::activity::Command),
    FileIcons(file_icons::Command),
    Ticket(tickets::Command),
    SetupPage(u8),
    Document(documents::Command),
    Product(product::Control),
    Screen(viewer::Control),
    Voice(voice::Command),
    Peer(String, String, remote::Op),
    ConnectPeer(String),
    PeerFolder(remote::projects::Command),
    ReloadPeer(String),
    Pipeline(automation::Command),
    ToggleDirectory(usize, String),
    Changes(documents::changes::Command),
    History(documents::history::Command),
    Breadcrumb(documents::Crumb),
    CliChoice(std::sync::Arc<session::choices::Menu>, Option<usize>),
    CliEdit(std::sync::Arc<session::choices::Menu>),
    Permission(String, &'static str),
    AnswerOption(String, usize, usize),
    Manage(settings::Operation),
    Pane(u64, pane::Command),
    Web(browser::Command),
    Preferences(Section),
    SettingsSidebar,
    ResizeSettings(f32),
    DefaultAgent(Agent),
    GitClient(String),
    SaveGitCommand,
    RevertGitCommand,
    OpenGitClient(String),
    UsageAgent(Agent),
    Location(String),
    WorktreeRoot(String),
    Fetch,
    Integration(settings::Integration),
    Desktop(desktop::Command),
    RevealJiraToken,
    CodexYolo(bool),
    RevertSettings,
    FontFace(bool, String),
    PickTheme(themes::Surface, bool, String),
    PreviewDark(bool),
    EditBinding(settings::bindings::Edit),
    TerminalStrength(u8, bool),
    TerminalSize(i8),
    FontSize {
        terminal: bool,
        size: u8,
        done: bool,
    },
    Thicker,
    ToggleVoiceButton,
    ToggleFastVoice,
    ToggleLiveVoice,
    ToggleVoiceOtherApps,
    ToggleVoicePointer,
    ToggleVoiceSpeaker,
    ToggleVoiceFollowups,
    ToggleVoicePictures,
    ToggleRecovery,
    ToggleSharePages,
    PageControl(bool),
    ToggleKeepAwake,
    PairEntry(settings::PairTarget),
    Bind(String, String),
    ResetKey(String),
    ResetKeys,
    TogglePreset(menu::Preset),
    MovePreset(menu::Preset, isize),
    EditPreset(menu::Preset, menu::Preset),
    ApplyPreset(menu::Preset),
    ModelEffort(menu::Preset, String),
    StartPicker(bool),
    StarredModels,
    StartChoice(Agent, Option<menu::Preset>),
    StartEffort(Agent, menu::Preset),
    CycleModel(isize),
    Compact,

    ReviewTab(bool),
    Select(Page),
    Fold(String),
    SidebarOption(String),
    TogglePin(sidebar::Pin),
    MovePin(sidebar::Pin, sidebar::Pin),
    Reorder(sidebar::Position, sidebar::Position),
    NewTaskFor(String),
    EditProject(String),
    Rename(Page),
    SuggestName(String, bool),
    OpenEditor,
    DeleteChat(String),
    RemoveProject(String),
    RemoveTask(String),
    Continue(String, Agent),
    Sidebar,
    WindowWidth(f32),
    Inspector,
    Maximize,
    Terminal(bool),
    Zoom(i8),
    ChatZoom(i8),
    Resize(bool, f32),
    Show(Sheet),
    ChooseProject(String),
    BranchPicker(bool),
    BranchMode,
    ChooseBase(String),
    FolderMode(bool),
    DetectFolder(bool),
    ShowPulls(pulls::Tab),
    Inbox(pulls::Command),
    AutomationFilter(usize),
    SessionBoard(bool),
    DashboardProject(String),
    IconPicker(bool),
    ProjectIcon(String),
    Editor(String),
    GitInit,
    ProjectWebhooks,
    ProjectBoard,
    ProjectIssues,
    Fork(String),
    IncludeUntracked,
    Scope(usize),
    Highlight(Page),
    QueryChanged,
    OpenConversation(Page),
    CommitAndPush,
    Push,
    RefreshCommit,
    Agent(Agent),
    Model(String),
    Folder(String),
    Open(Panel),
    File(String),
    CloseDocument,
    Revert,
    Refresh,
    DismissError,
    Scheme(rune::ColorScheme),
    Submit,
    Send,
    Stop,
    Save,
    ChatReply(bool, chat_request::Key, chat_request::Reply),
    AttachImages(Vec<std::path::PathBuf>),
    RemoveImage(std::path::PathBuf),
    RemoveFirstImage(std::path::PathBuf),
    Mention(String),
    Pick(Picker),
    Choose(Choice),
    StartShell,
}
#[derive(Debug, PartialEq)]
pub enum Effect {
    RevealChange(bool, usize),
    FileIcons(file_icons::Command),
    PreviewImages(usize),
    Ticket(tickets::Command),
    Document(documents::Command),
    Product(product::Control),
    Screen(viewer::Control),
    Voice(voice::Command),
    PeerFolder(remote::projects::Command),
    ReloadPeer(String),
    Pipeline(automation::WriteKind, Value),
    CliChoice(std::sync::Arc<session::choices::Menu>, Option<usize>),
    CliEdit(std::sync::Arc<session::choices::Menu>),
    Permission(Value),
    Manage(settings::Operation),
    Pane(u64, pane::Command),
    Web(u64, browser::Command),
    ScheduleSearch,
    Continue(String, Agent),
    Fork(String),
    Desktop(desktop::Command),
    ApplyPreset(menu::Preset),
    SavePreferences,
    LaunchGit(String),
    Compact,
    CommitAndPush,
    Push,
    ReloadTickets,
    ReviewTab(bool),
    ReviewRefresh,
    InboxRead(Reason),
    Pin(review::Pull, bool),
    Viewed(review::Pull),
    Schedule,
    Read(Read, bool),
    Reset,
    Refresh,
    Submit,
    Send,
    Stop,
    Save,
    ChatReply(bool, chat_request::Key, chat_request::Reply),
    Scheme,
    Pick(Picker),
    Choose(Choice),
    /// A session came on screen: its terminal is started, or attached to if it still runs.
    OpenShell,
    StartShell,
}
impl Workspace {
    pub fn dirty_file(&self) -> Option<&str> {
        if self.doc.dirty() {
            return Some(&self.doc.filename);
        }
        self.open_files
            .iter()
            .find(|path| self.edits.contains_key(*path))
            .map(String::as_str)
    }
    pub fn modified(&self, path: &str) -> bool {
        if self.doc.filename == path {
            self.doc.dirty()
        } else {
            self.edits.contains_key(path)
        }
    }
    // Clean buffers are re-read on return, so a CLI can edit files behind us
    // without filling memory with stale copies. Dirty buffers retain their revision.
    pub(super) fn activate(&mut self, path: String) {
        if self.doc.filename == path {
            return;
        }
        if self.doc.dirty() {
            if let Some(b) = self.doc.buffer.as_mut() {
                b.release_layout();
            }
            self.edits
                .insert(self.doc.filename.clone(), std::mem::take(&mut self.doc));
        }
        if !self.open_files.contains(&path) {
            self.open_files.push(path.clone())
        }
        self.doc = self.edits.remove(&path).unwrap_or_else(|| Document {
            filename: path,
            ..Default::default()
        });
    }
}
impl Model {
    // MainWindowMetrics in MainSplitViewController.swift. Dividers overlay the columns.
    pub const MIN_SPLIT: f32 = 360. + 320.;
    pub const MIN_THREE: f32 = 230. + Self::MIN_SPLIT;
    pub fn compact(&self) -> bool {
        self.narrow && !self.hide_sidebar
    }
    pub fn inspector_hidden(&self) -> bool {
        self.work.hidden || self.compact() && !self.work.compact_pane && !self.work.maximized
    }

    pub fn new() -> Self {
        Self {
            sidebar: 250.,
            pane: 492.,
            code_size: 12,
            interval: 60,
            ..Default::default()
        }
    }
    pub fn branch_owner(&self, name: &str) -> Option<&cascade_backend::Session> {
        let path = self.form.checkouts.get(name);
        self.library.tasks.iter().find(|t| {
            t.project_id == self.form.project
                && (t.branch == name
                    || path
                        .is_some_and(|p| !p.is_empty() && Path::new(p) == Path::new(&t.worktree)))
        })
    }
    pub fn task_project(&self) -> Option<&cascade_backend::Project> {
        let task = self.task()?;
        self.library
            .projects
            .iter()
            .find(|p| p.info.id == task.project_id)
            .map(|p| &p.info)
    }
    pub fn naming(&self, id: &str) -> bool {
        self.requests
            .pending
            .keys()
            .any(|r| matches!(r,Read::SuggestName(task,..) if task==id))
    }
    pub fn task(&self) -> Option<&cascade_backend::Session> {
        let Page::Task(id) = &self.page else {
            return None;
        };
        self.library.tasks.iter().find(|t| &t.id == id)
    }
    pub fn thread(&self) -> Option<&Value> {
        let Page::Chat(id) = &self.page else {
            return None;
        };
        self.library.chats.iter().find(|t| t["id"] == *id)
    }
    pub fn folder(&self) -> &str {
        if let Some(t) = self.task() {
            return &t.worktree;
        }
        self.thread()
            .and_then(|c| {
                c["worktreePath"]
                    .as_str()
                    .or(c["workingDirectory"].as_str())
            })
            .unwrap_or("")
    }
    pub fn title(&self) -> String {
        match self.page {
            Page::Review(ref p) => format!("{}  #{}", p.repo, p.number),
            Page::Dashboard | Page::Board(_) | Page::Tickets => tr("Dashboard").into(),
            Page::Pulls => tr("Pull Requests").into(),
            Page::Automation => tr("Automations").into(),
            Page::RemoteTask(..) | Page::RemoteChat(..) => self.remote_title(),
            Page::Chat(_) => self
                .thread()
                .map(chat_title)
                .unwrap_or_else(|| tr("New Chat").into()),
            Page::Task(_) => self.task().map(|t| t.label()).unwrap_or_default(),
        }
    }
    pub fn reduce(&mut self, action: Action) -> Effects<Effect> {
        if !matches!(action, Action::Breadcrumb(_)) {
            self.work.folder_card = None;
        }
        let activity =
            self.form.sheet == Sheet::Settings && self.settings.section == Section::Activity;
        let effects = self.step(action);
        if self.settings.draft.token.is_revealed() && !self.in_settings(Section::Integrations) {
            self.settings.draft.token.set_revealed(false);
        }
        if activity
            && (self.form.sheet != Sheet::Settings || self.settings.section != Section::Activity)
        {
            self.requests.pending.remove(&Read::Logs);
            self.requests.pending.remove(&Read::LogCategories);
            self.settings.activity.confirmation = None;
            self.settings.activity.pending_refresh = false;
            self.settings.activity.loaded = false;
            self.library.logs = Vec::new();
        }
        effects
    }

    fn step(&mut self, action: Action) -> Effects<Effect> {
        use Action::*;
        let mut effects = Effects::none();
        if self.requests.busy && !matches!(action, DismissError | Resize(..) | WindowWidth(_)) {
            return effects;
        }
        match action {
            FileIcons(cmd) => effects.push(Effect::FileIcons(cmd)),
            Ticket(c) => effects.push(Effect::Ticket(c)),
            SetupPage(page) if self.form.sheet == Sheet::Welcome && page <= 3 => {
                self.form.setup_page = page;
                self.error.clear();
                if page == 1 {
                    effects.push(Effect::Read(Read::Tools, false))
                }
                if page == 2 {
                    effects.push(Effect::Read(Read::Hooks, false))
                }
            }
            SetupPage(_) => {}
            Document(c) => effects.push(Effect::Document(c)),
            Product(c) => effects.push(Effect::Product(c)),
            Screen(c) => effects.push(Effect::Screen(c)),
            Voice(c) => effects.push(Effect::Voice(c)),
            Pane(tab, command) => effects.push(Effect::Pane(tab, command)),
            Web(command) => return self.browse(command),
            AnswerOption(id, i, j) => {
                if let Some(p) = self.agent_prompt.as_mut().filter(|p| p.id == id) {
                    p.pick(i, j)
                }
            }
            CliEdit(menu) => effects.push(Effect::CliEdit(menu)),
            CliChoice(menu, target) => effects.push(Effect::CliChoice(menu, target)),
            Permission(id, choice) => {
                if let Some(p) = self
                    .agent_prompt
                    .as_ref()
                    .filter(|p| p.id == id && p.page == self.page && p.permits(choice))
                {
                    effects.push(Effect::Permission(p.answer(choice)));
                    self.agent_prompt = None;
                }
            }
            Manage(op) => effects.push(Effect::Manage(op)),
            Log(cmd) => return self.log_command(cmd),
            Show(Sheet::Closed)
                if self.in_settings(Section::Activity)
                    && self.settings.activity.confirmation.is_some() =>
            {
                return self.log_command(settings::activity::Command::Cancel);
            }
            Preferences(section) => {
                self.browser.cleared_notice = None;
                if self.form.sheet != Sheet::Settings {
                    self.settings.section = section;
                    return self.reduce(Show(Sheet::Settings));
                }
                self.settings.preview_dark = None;
                if section == Section::General {
                    effects.push(Effect::Desktop(desktop::Command::Refresh))
                }
                if section == Section::Shortcuts {
                    for agent in [self::Agent::Claude, self::Agent::Codex] {
                        if !self.settings.catalogs.contains_key(agent.provider()) {
                            effects.push(Effect::Read(Read::PresetModels(agent.provider()), false))
                        }
                    }
                }
                if section == Section::Terminal {
                    self.settings.bindings.load(&self.prefs.terminal_bindings);
                }
                self.settings.section = section;
                self.error.clear();
                if let Some(read) = section.read() {
                    effects.push(Effect::Read(read, false))
                }
                if section == Section::Remote {
                    effects.push(Effect::Read(Read::Clients, false));
                    effects.push(Effect::Read(Read::Peers, false))
                } else if section == Section::Integrations {
                    effects.push(Effect::Read(Read::Forwarders, false));
                    effects.push(Effect::Read(Read::Hooks, false))
                }
            }
            SettingsSidebar => self.settings.sidebar_hidden = !self.settings.sidebar_hidden,
            ResizeSettings(width) => self.settings.sidebar_width = Some(width.clamp(170., 240.)),
            UsageAgent(agent) => {
                self.prefs.usage_agent = agent;
                effects.push(Effect::SavePreferences)
            }
            GitClient(id) if git_client::name(&id).is_some() => {
                self.prefs.git_client = id;
                self.error.clear();
                effects.push(Effect::SavePreferences)
            }
            GitClient(_) => {}
            SaveGitCommand if self.form.sheet == Sheet::Settings => {
                let draft = &self.form.command.text;
                if !draft.trim().is_empty()
                    && let Err(error) = git_client::tokenize(draft)
                {
                    self.error = error.into();
                    return effects;
                }
                self.error.clear();
                self.prefs.git_command = draft.clone();
                effects.push(Effect::SavePreferences)
            }
            SaveGitCommand => {}
            RevertGitCommand => {
                self.form.command = TextEdit::new(&self.prefs.git_command);
                self.error.clear()
            }
            OpenGitClient(id) => {
                if let Some(task) = self.library.tasks.iter().find(|t| t.id == id) {
                    effects.push(Effect::LaunchGit(task.worktree.clone()))
                }
            }
            DefaultAgent(agent) => {
                self.prefs.agent = agent;
                effects.push(Effect::SavePreferences)
            }
            Location(value) => self.settings.draft.location = value,
            WorktreeRoot(root) => self.settings.draft.root = TextEdit::new(root),
            CodexYolo(enabled) => {
                if self.in_settings(Section::Integrations) && self.prefs.codex_yolo != enabled {
                    self.prefs.codex_yolo = enabled;
                    effects.push(Effect::SavePreferences);
                }
            }
            Desktop(cmd) => {
                if self.in_settings(Section::General) {
                    self.desktop_command(cmd, &mut effects);
                }
            }
            RevealJiraToken => {
                if self.in_settings(Section::Integrations) {
                    let token = &mut self.settings.draft.token;
                    token.set_revealed(!token.is_revealed());
                }
            }
            Integration(control) => {
                if self.settings.loaded
                    && !self.requests.busy
                    && self.in_settings(Section::Integrations)
                {
                    let d = &mut self.settings.draft;
                    let setting = match control {
                        settings::Integration::Webhooks => &mut d.webhooks,
                        settings::Integration::CodexAcp => &mut d.codex_acp,
                        settings::Integration::ClaudeAcp => &mut d.claude_acp,
                    };
                    *setting = !*setting;
                }
            }
            Fetch => self.settings.draft.fetch = !self.settings.draft.fetch,
            RevertSettings => {
                self.settings.draft.revert();
                self.error.clear()
            }
            EditBinding(change) => {
                if self.in_settings(Section::Terminal)
                    && self
                        .settings
                        .bindings
                        .edit(change, &mut self.prefs.terminal_bindings)
                {
                    effects.push(Effect::SavePreferences)
                }
            }
            PreviewDark(dark) => self.settings.preview_dark = Some(dark),
            PickTheme(surface, dark, name) => {
                if self.prefs.select_theme(surface, dark, name) {
                    effects.push(Effect::SavePreferences)
                }
            }
            FontFace(terminal, name) => {
                if settings::code_fonts().contains(&name) {
                    if terminal {
                        self.prefs.terminal_face = name
                    } else {
                        self.prefs.editor_face = name
                    }
                    effects.push(Effect::SavePreferences)
                }
            }
            TerminalStrength(value, done) => {
                self.prefs.terminal_strength = Some(value);
                self.prefs.terminal_weight = None;
                if done {
                    effects.push(Effect::SavePreferences)
                }
            }
            FontSize {
                terminal,
                size,
                done,
            } => {
                let size = size.clamp(9, 20);
                if terminal {
                    self.prefs.terminal_size = Some(size);
                } else {
                    self.code_size = size;
                    self.prefs.editor_size = Some(size);
                }
                if done {
                    effects.push(Effect::SavePreferences)
                }
            }
            TerminalSize(delta) => {
                self.prefs.terminal_size = Some(if delta == 0 {
                    13
                } else {
                    self.prefs
                        .terminal_size()
                        .saturating_add_signed(delta)
                        .clamp(9, 20)
                });
                effects.push(Effect::SavePreferences)
            }
            ToggleKeepAwake => {
                if self.in_settings(Section::Remote) && self.settings.remote["enabled"] == true {
                    self.prefs.keep_awake ^= true;
                    effects.push(Effect::SavePreferences);
                }
            }
            PairEntry(target) => {
                if self.in_settings(Section::Remote) {
                    self.settings.pair_entry(target);
                }
            }
            PageControl(on) => {
                self.settings.page_control = on
                    && self.in_settings(Section::Remote)
                    && self.prefs.share_pages
                    && self.settings.remote["enabled"] == true;
            }
            ToggleSharePages => {
                self.settings.page_control = false;
                self.prefs.share_pages ^= true;
                effects.push(Effect::SavePreferences)
            }
            ToggleRecovery => {
                self.prefs.local_pty ^= true;
                effects.push(Effect::SavePreferences)
            }
            Thicker => {
                self.prefs.thick = Some(!self.prefs.thick());
                effects.push(Effect::SavePreferences)
            }
            ToggleVoiceButton => {
                self.prefs.hide_voice_button ^= true;
                effects.push(Effect::SavePreferences)
            }
            ToggleLiveVoice => {
                self.prefs.live_voice ^= true;
                effects.push(Effect::SavePreferences)
            }
            ToggleVoiceOtherApps => {
                self.prefs.voice_other_apps ^= true;
                effects.push(Effect::SavePreferences)
            }
            ToggleVoiceSpeaker => {
                self.prefs.quiet_voice ^= true;
                if self.prefs.quiet_voice {
                    self.prefs.hide_voice_captions = false;
                }
                effects.push(Effect::SavePreferences)
            }
            ToggleVoicePointer => {
                self.prefs.voice_pointer ^= true;
                effects.push(Effect::SavePreferences)
            }
            ToggleVoiceFollowups => {
                self.prefs.voice_followups ^= true;
                effects.push(Effect::SavePreferences)
            }
            ToggleVoicePictures => {
                self.prefs.disable_voice_pictures ^= true;
                effects.push(Effect::SavePreferences)
            }
            ToggleFastVoice => {
                self.prefs.fast_voice ^= true;
                effects.push(Effect::SavePreferences)
            }
            Bind(title, key) => {
                if self.bind_key(title, Some(key)) {
                    effects.push(Effect::SavePreferences)
                }
            }
            ResetKey(title) => {
                if self.bind_key(title, None) {
                    effects.push(Effect::SavePreferences)
                }
            }
            TogglePreset(preset) => {
                if self.toggle_preset(preset) {
                    effects.push(Effect::SavePreferences)
                }
            }
            EditPreset(old, new) => {
                if self.edit_preset(old, new) {
                    effects.push(Effect::SavePreferences)
                }
            }
            MovePreset(preset, delta) => {
                if self.move_preset(preset, delta) {
                    effects.push(Effect::SavePreferences)
                }
            }
            ApplyPreset(preset) => {
                if self.form.sheet == Sheet::Closed
                    && !self.work.working
                    && self.prefs.presets.contains(&preset)
                    && self.model_provider() == preset.provider
                {
                    if self.task().is_some() {
                        let pending = self.reduce(Show(Sheet::PickModel));
                        self.form.apply_model = Some(preset);
                        return pending;
                    }
                    effects.push(Effect::ApplyPreset(preset));
                }
            }
            ResetKeys => {
                self.error.clear();
                self.prefs.shortcuts.clear();
                self.settings.recorders.clear();
                effects.push(Effect::SavePreferences)
            }
            ModelEffort(preset, level) => {
                let base = menu::Preset::new(&preset.provider, &preset.slug);
                let choice = base.clone().with_effort(&level);
                if self.form.sheet == Sheet::PickModel
                    && self.model_provider() == choice.provider
                    && self.form.models.iter().any(|v| choice.listed(v))
                {
                    if self
                        .form
                        .picker_selection
                        .as_ref()
                        .is_some_and(|p| p.slug == choice.slug)
                    {
                        self.form.picker_selection = Some(choice);
                    }
                    self.prefs.model_efforts.insert(base.title(), level);
                    effects.push(Effect::SavePreferences);
                }
            }
            CycleModel(delta) => {
                if self.form.sheet == Sheet::Closed && !self.model_provider().is_empty() {
                    let pending = self.reduce(Show(Sheet::PickModel));
                    self.form.cycle = delta;
                    return pending;
                }
            }
            Compact => effects.push(Effect::Compact),
            ReviewTab(summary) => effects.push(Effect::ReviewTab(summary)),
            TogglePin(pin) => {
                self.prefs.sidebar.toggle_pin(pin);
                effects.push(Effect::SavePreferences)
            }
            MovePin(from, to) => {
                if self.prefs.sidebar.move_pin(&from, &to) {
                    effects.push(Effect::SavePreferences)
                }
            }
            Reorder(from, to) => {
                if self.prefs.sidebar.reorder(&self.library, from, to) {
                    effects.push(Effect::SavePreferences)
                }
            }
            SidebarOption(key) => {
                self.prefs.sidebar.choose(&key);
                effects.push(Effect::SavePreferences)
            }
            NewTaskFor(id) => {
                if self.work.dirty_file().is_some() {
                    return self.reduce(Show(Sheet::Task));
                }
                let open = self.reduce(Show(Sheet::Task));
                self.form.project = id;
                return open;
            }
            Breadcrumb(cmd) => return self.crumb(cmd),
            ToggleDirectory(start, path) => self.toggle_directory(start, path),
            Changes(cmd) => return self.change_tree(cmd),
            History(cmd) => return self.change_history(cmd),
            EditProject(id) => {
                if self.work.dirty_file().is_some() {
                    return self.reduce(Show(Sheet::Project));
                }
                let Some(index) = self.library.projects.iter().position(|p| p.info.id == id) else {
                    return effects;
                };
                let open = self.reduce(Show(Sheet::Project));
                let p = &self.library.projects[index].info;
                let f = &mut self.form;
                f.editing = true;
                f.forward_webhooks = p.forward_webhooks;
                f.board_enabled = p.board_enabled;
                f.issues_enabled = p.issues_enabled;
                f.ide_target = TextEdit::new(&p.ide_target);
                f.worktree_setup = editor(p.worktree_setup.clone());
                f.worktree_include = editor(p.worktree_include.clone());
                f.project = id;
                f.name = TextEdit::new(&p.name);
                f.path = TextEdit::new(&p.workspace);
                f.detected_path = p.workspace.clone();
                f.repo = TextEdit::new(&p.repo);
                f.jira = TextEdit::new(&p.jira_project_key);
                f.icon = p.icon.clone();
                f.ide = p.ide.clone();
                f.command = TextEdit::new(&p.ide_cmd);
                return open;
            }
            OpenEditor => {
                if let Some(task) = self.task()
                    && self.form.sheet == Sheet::Closed
                    && !task.worktree.is_empty()
                    && self.task_project().is_some_and(|p| !p.ide.is_empty())
                {
                    let read = Read::EditorTarget(task.id.clone());
                    if !self.requests.pending.contains_key(&read) {
                        effects.push(Effect::Read(read, false))
                    }
                }
            }
            SuggestName(id, save) => {
                if !self.naming(&id)
                    && let Some(task) = self.library.tasks.iter().find(|t| t.id == id)
                {
                    let target = Page::Task(id.clone());
                    let previous =
                        if save && self.form.sheet == Sheet::Closed && self.page == target {
                            task.name.clone()
                        } else if !save
                            && self.form.sheet == Sheet::Rename
                            && self.form.target.as_ref() == Some(&target)
                        {
                            self.form.name.text.to_string()
                        } else {
                            return effects;
                        };
                    self.error.clear();
                    effects.push(Effect::Read(Read::SuggestName(id, previous, save), false));
                }
            }
            Rename(page) => {
                let title = match &page {
                    Page::RemoteTask(p, id) => self.remote_task(p, id).map(|t| t.label()),
                    Page::Task(id) => self
                        .library
                        .tasks
                        .iter()
                        .find(|t| t.id == *id)
                        .map(|t| t.label()),
                    Page::Chat(id) => self
                        .library
                        .chats
                        .iter()
                        .find(|c| c["id"] == *id)
                        .map(chat_title),
                    _ => None,
                };
                if let Some(name) = title {
                    let open = self.reduce(Show(Sheet::Rename));
                    self.form.target = Some(page);
                    self.form.name = TextEdit::new(name);
                    return open;
                }
            }
            RemoveProject(id) => {
                if self.work.dirty_file().is_some() {
                    self.error = "Save or revert changes before deleting a project.".into();
                    return effects;
                }
                if let Some(p) = self.library.projects.iter().find(|p| p.info.id == id) {
                    let name = p.info.name.clone();
                    let mut open = self.reduce(Show(Sheet::RemoveProject));
                    self.form.project = id;
                    self.form.name = TextEdit::new(name);
                    self.requests.pending.remove(&Read::Tasks);
                    open.push(Effect::Read(Read::Tasks, false));
                    return open;
                }
            }
            RemoveTask(id) => {
                if self.work.dirty_file().is_some() {
                    self.error = "Save or revert the file before removing a task.".into();
                    return effects;
                }
                if self.library.tasks.iter().any(|t| t.id == id) {
                    let project = (self.form.sheet == Sheet::RemoveProject)
                        .then(|| self.form.project.clone());
                    let mut open = self.reduce(Show(Sheet::RemoveTask));
                    self.form.return_project = project;
                    self.form.target = Some(Page::Task(id.clone()));
                    open.push(Effect::Read(Read::Removal(id), false));
                    return open;
                }
            }
            Continue(id, to) => {
                if self.work.dirty_file().is_some() {
                    self.error = "Save or revert the file before switching agents.".into()
                } else if self.busy_agent(&id) {
                    self.error="The agent is working or waiting for input. Finish the turn before switching.".into()
                } else if self
                    .library
                    .tasks
                    .iter()
                    .any(|t| t.id == id && crate::model::Agent::alternative(&t.cli) == Some(to))
                {
                    effects.push(Effect::Continue(id, to))
                } else {
                    self.error = "The task or its agent changed. Open its menu again.".into()
                }
            }
            DeleteChat(id) => {
                if self.work.dirty_file().is_some() {
                    self.error = "Save or revert the file before deleting a chat.".into();
                    return effects;
                }
                if let Some(c) = self.library.chats.iter().find(|c| c["id"] == id) {
                    let title = chat_title(c);
                    let open = self.reduce(Show(Sheet::DeleteChat));
                    self.form.target = Some(Page::Chat(id));
                    self.form.name = TextEdit::new(title);
                    return open;
                }
            }
            Peer(peer, id, op) => {
                if !self.online(&peer)
                    || self.work.dirty_file().is_some()
                    || op == remote::Op::Remove
                {
                    return effects;
                }
                if op == remote::Op::Project {
                    let mut open = self.reduce(Show(Sheet::Project));
                    self.form.peer = Some(remote::commands::Dialog::new(peer, id, op));
                    open.push(Effect::PeerFolder(remote::projects::Command::Offer));
                    return open;
                }
                let mut open = self.reduce(Show(Sheet::Peer));
                self.form.peer = Some(remote::commands::Dialog::new(peer, id, op));
                self.form.agent = if self.prefs.agent == crate::model::Agent::Shell {
                    crate::model::Agent::Codex
                } else {
                    self.prefs.agent
                };
                if op == remote::Op::Preview {
                    open.push(Effect::Submit)
                }
                return open;
            }
            PeerFolder(cmd) => effects.push(Effect::PeerFolder(cmd)),
            ReloadPeer(id) => effects.push(Effect::ReloadPeer(id)),
            ConnectPeer(id) => {
                if self.peer(&id).is_some() {
                    effects.push(Effect::Read(Read::Peer(id, remote::Part::Connect), false))
                }
            }
            Select(page) => {
                if page.peer().is_some_and(|p| !self.online(p)) {
                    return effects;
                }
                if self.work.dirty_file().is_some() {
                    self.error = "Save or revert the file before switching tasks.".into();
                    return effects;
                }
                self.requests.pending.retain(|r, _| !r.form());
                if self.form.sheet == Sheet::Tray
                    && let Page::Review(pull) = &page
                {
                    effects.push(Effect::Viewed(pull.clone()))
                }
                self.form = Form::default();
                self.error.clear();
                if page.workspace() {
                    let before = self.prefs.sidebar.folded.len();
                    let folder = match &page {
                        Page::Task(id) => self
                            .library
                            .tasks
                            .iter()
                            .find(|t| t.id == *id)
                            .map(|t| sidebar::Pin::project(None, &t.project_id)),
                        _ => None,
                    };
                    let pin = sidebar::Pin::row(&page);
                    let pinned = self
                        .prefs
                        .sidebar
                        .pinned
                        .iter()
                        .any(|p| Some(p) == pin.as_ref() || Some(p) == folder.as_ref());
                    self.prefs
                        .sidebar
                        .folded
                        .remove(if pinned { "pinned" } else { "tasks" });
                    match &page {
                        Page::Task(id) => {
                            if let Some(task) = self.library.tasks.iter().find(|t| t.id == *id) {
                                self.prefs.sidebar.folded.remove(&task.project_id);
                                self.prefs.sidebar.folded.remove("orphans");
                            }
                        }
                        Page::Chat(_) => {
                            self.prefs.sidebar.folded.remove("chats");
                        }
                        _ => {}
                    }
                    if self.prefs.sidebar.folded.len() != before {
                        effects.push(Effect::SavePreferences)
                    }
                }
                if self.page == page {
                    return effects;
                }
                self.requests.pending.retain(|r, _| !r.scoped());
                if !self.work.draft.text.is_empty() {
                    self.drafts
                        .insert(self.page.clone(), std::mem::take(&mut self.work.draft));
                }
                self.tickets.results.remove(&Feed::Board);
                self.tickets.board = Default::default();
                self.page = page;
                self.work = Workspace {
                    terminal: self.task().is_some(),
                    draft: self.drafts.remove(&self.page).unwrap_or_default(),
                    ..Default::default()
                };
                effects.push(Effect::Reset);
                // Refresh reads a visible tree. A selected document needs its own read.
                if let Some(path) = self.files_tab().and_then(|f| f.path.clone())
                    && !self.folder().is_empty()
                {
                    effects.extend(self.reduce(File(path)));
                }
                effects.push(Effect::Refresh);
                if self.paired_agent().is_some() {
                    effects.push(Effect::StartShell);
                } else {
                    effects.push(Effect::OpenShell);
                }
            }
            Fold(id) => {
                if !self.prefs.sidebar.folded.remove(&id) {
                    self.prefs.sidebar.folded.insert(id);
                }
                effects.push(Effect::SavePreferences);
            }
            Sidebar => {
                let hidden = self.inspector_hidden();
                self.hide_sidebar = !self.hide_sidebar;
                if hidden
                    && !self.inspector_hidden()
                    && self.page.workspace()
                    && self.panel_visible()
                    && self.active_panel() != Panel::Editor
                {
                    effects.push(Effect::Read(self.active_panel().read(), false))
                }
            }
            Resize(side, w) => {
                if side {
                    self.sidebar = w.clamp(230., 420.)
                } else {
                    self.pane = w.max(320.)
                }
            }
            WindowWidth(width) => {
                let hidden = self.inspector_hidden();
                self.narrow = width < Self::MIN_THREE;
                if !self.narrow {
                    self.work.compact_pane = false
                }
                if hidden
                    && !self.inspector_hidden()
                    && self.page.workspace()
                    && self.panel_visible()
                    && self.active_panel() != Panel::Editor
                {
                    effects.push(Effect::Read(self.active_panel().read(), false))
                }
            }
            Inspector => {
                let show = self.inspector_hidden();
                self.work.compact_pane = self.compact() && show;
                self.work.maximized = false;
                self.work.hidden = !show;
                if !self.work.hidden && self.panel_visible() && self.active_panel() != Panel::Editor
                {
                    effects.push(Effect::Read(self.active_panel().read(), false))
                }
            }
            Maximize if self.compact() => {
                self.work.maximized = false;
                self.work.compact_pane = false
            }
            Maximize => self.work.maximized = !self.work.maximized,
            ChatZoom(delta) => {
                self.prefs.chat_zoom = if delta == 0 {
                    0
                } else {
                    self.prefs.chat_zoom.saturating_add(delta).clamp(-5, 20)
                };
                effects.push(Effect::SavePreferences)
            }
            Zoom(delta) => {
                self.code_size = if delta == 0 {
                    12
                } else {
                    self.code_size.saturating_add_signed(delta).clamp(9, 20)
                };
                self.prefs.editor_size = Some(self.code_size);
                effects.push(Effect::SavePreferences)
            }
            Terminal(t)
                if matches!(self.page, Page::RemoteChat(..))
                    || self.page.peer().is_some() && self.work.terminal == t => {}
            Terminal(terminal) => {
                self.work.terminal = terminal;
                if self.page.peer().is_some() {
                    self.requests.pending.remove(&Read::Thread);
                    self.work.again = false;
                    effects.push(Effect::StartShell)
                } else if terminal {
                    effects.push(Effect::OpenShell)
                }
                effects.push(Effect::Schedule);
                if !terminal {
                    effects.push(Effect::Read(Read::Thread, false))
                }
            }
            Show(Sheet::Task | Sheet::Project | Sheet::Chat)
                if self.work.dirty_file().is_some() =>
            {
                let path = self.work.dirty_file().unwrap().to_owned();
                self.work.activate(path);
                self.error = "Save or revert the open file first.".into();
                return self.reduce(Open(Panel::Editor));
            }
            Show(sheet) => {
                self.browser.cleared_notice = None;
                if sheet == Sheet::Closed
                    && let Some(id) = self.form.return_project.take()
                    && self.library.projects.iter().any(|p| p.info.id == id)
                {
                    return self.reduce(RemoveProject(id));
                }
                self.requests.pending.retain(|r, _| !r.form());
                if sheet == Sheet::Closed
                    && let Some(parent) = self.form.parent.take()
                {
                    self.form = *parent;
                    self.error.clear();
                    if self.form.sheet == Sheet::Chat && self.form.models.is_empty() {
                        effects.push(Effect::Read(Read::Models, false))
                    }
                    if self.form.sheet == Sheet::Task {
                        self.load_start_models(&mut effects);
                        effects.push(Effect::Read(Read::Branches, false))
                    }
                    return effects;
                }
                let parent = if (self.in_settings(Section::Integrations) && sheet == Sheet::Welcome)
                    || self.form.start()
                        && matches!(
                            sheet,
                            Sheet::Project
                                | Sheet::Search
                                | Sheet::Settings
                                | Sheet::Tray
                                | Sheet::Account
                                | Sheet::Rename
                                | Sheet::RemoveTask
                                | Sheet::DeleteChat
                        ) {
                    Some(Box::new(std::mem::take(&mut self.form)))
                } else {
                    None
                };
                let project = self
                    .task()
                    .map(|t| &t.project_id)
                    .or_else(|| self.library.projects.first().map(|p| &p.info.id))
                    .cloned()
                    .unwrap_or_default();
                let project = if self.form.start() {
                    self.form.project.clone()
                } else {
                    project
                };
                let first = matches!(sheet, Sheet::Task | Sheet::Chat).then(|| {
                    composer::first::First::new(self.requests.serial.next(), self.form.first.take())
                });
                let prompt = if self.form.start() && matches!(sheet, Sheet::Task | Sheet::Chat) {
                    std::mem::take(&mut self.form.name)
                } else {
                    TextEdit::default()
                };
                self.form = Form {
                    name: prompt,
                    first,
                    parent,
                    include_untracked: true,
                    sheet,
                    project: if sheet == Sheet::Chat {
                        String::new()
                    } else {
                        project
                    },
                    ..Form::default()
                };
                if sheet == Sheet::Account {
                    effects.push(Effect::Read(Read::Profile, true));
                    effects.push(Effect::Read(Read::Usage, false));
                }
                if sheet == Sheet::Task {
                    self.form.agent = self.prefs.agent;
                    self.load_start_models(&mut effects);
                }
                if sheet == Sheet::PickModel
                    && let Some(c) = self.thread()
                {
                    let current = menu::Preset::from_chat(&c["modelSelection"]);
                    self.form.model = TextEdit::new(current.slug.clone());
                    self.form.picker_selection = Some(current);
                }
                if matches!(sheet, Sheet::Chat | Sheet::PickModel) {
                    effects.push(Effect::Read(Read::Models, false))
                }
                if sheet == Sheet::Task {
                    if self.form.project.is_empty()
                        && let Some(p) = self.library.projects.first()
                    {
                        self.form.project = p.info.id.clone()
                    }
                    effects.push(Effect::Read(Read::Branches, false))
                }
                if sheet == Sheet::Commit {
                    self.form.name = editor(String::new());
                    effects.push(Effect::Read(Read::CommitStatus, false))
                }
                if sheet == Sheet::Tray {
                    effects.push(Effect::Read(Read::Tray, true));
                    effects.push(Effect::Read(Read::Usage, false));
                }
                if sheet == Sheet::Settings {
                    self.form.command = TextEdit::new(&self.prefs.git_command);
                    return self.reduce(Preferences(self.settings.section));
                }
                self.error.clear();
            }
            ChooseProject(id) => {
                if self.form.project != id {
                    self.form.pull = None;
                    self.form.lookup = None;
                }
                self.form.project = id;
                self.form.base = TextEdit::default();
                self.form.branches.clear();
                self.form.remote_branches.clear();
                self.form.checkouts.clear();
                self.form.work_branch.clear();
                self.form.existing = false;
                self.requests.pending.remove(&Read::FetchBranches);
                if self.form.sheet == Sheet::Task {
                    effects.push(Effect::Read(Read::Branches, false))
                }
            }
            BranchPicker(open) if self.form.sheet == Sheet::Task => {
                self.form.branch_picker = open;
                self.form.branch_filter = TextEdit::default();
                if open {
                    effects.push(Effect::Read(Read::FetchBranches, false))
                }
            }
            BranchPicker(_) => {}
            BranchMode if self.form.lookup.is_some() => {}
            BranchMode => {
                self.form.pull = None;
                self.form.existing = !self.form.existing;
            }
            ChooseBase(branch) => {
                if self.form.sheet != Sheet::Task || !self.form.branches.contains(&branch) {
                    return effects;
                }
                if self.form.uses_existing() {
                    if self.branch_owner(&branch).is_some() {
                        return effects;
                    }
                    if self.form.work_branch != branch {
                        self.form.pull = None;
                    }
                    self.form.work_branch = branch;
                } else {
                    self.form.base = TextEdit::new(branch)
                }
                self.form.branch_picker = false;
                self.error.clear();
            }
            FolderMode(create) => {
                self.form.create_folder = create;
                self.requests
                    .pending
                    .retain(|r, _| !matches!(r, Read::Detect(..)));
            }
            DetectFolder(save)
                if self.form.peer_project().is_some() && !self.form.create_folder =>
            {
                effects.push(Effect::PeerFolder(remote::projects::Command::Detect(save)))
            }
            DetectFolder(save) => {
                if !self.form.create_folder
                    && self.form.sheet == Sheet::Project
                    && Path::new(self.form.path.text.trim()).is_absolute()
                {
                    effects.push(Effect::Read(Read::Detect(self.form.folder(), save), false))
                }
            }
            ShowPulls(tab) => return self.show_pulls(tab),
            Inbox(command) => return self.change_inbox(command),
            Pipeline(cmd) => return self.automate(cmd),
            AutomationFilter(i) => self.automation_filter = i,
            SessionBoard(value) => self.session_board = value,
            DashboardProject(id) => {
                self.dashboard_project = id.clone();
                if matches!(self.page, Page::Board(_)) {
                    if self
                        .library
                        .projects
                        .iter()
                        .any(|p| p.info.id == id && p.info.board_enabled && p.has_jira())
                    {
                        return self.reduce(Select(Page::Board(id)));
                    }
                    return self.reduce(Select(Page::Dashboard));
                }
            }
            IconPicker(open) => {
                self.form.icon_query = TextEdit::default();
                self.form.scope = 0;
                self.form.picking_icon = open
            }
            ProjectIcon(icon) => {
                self.form.icon = icon;
                self.form.picking_icon = false
            }
            Editor(ide) => self.form.ide = ide,
            ProjectWebhooks => self.form.forward_webhooks = !self.form.forward_webhooks,
            ProjectBoard => self.form.board_enabled = !self.form.board_enabled,
            ProjectIssues => self.form.issues_enabled = !self.form.issues_enabled,
            Fork(id) => {
                if self.work.dirty_file().is_some() {
                    self.error = "Save or revert the file before forking a task.".into()
                } else if self
                    .library
                    .tasks
                    .iter()
                    .any(|t| t.id == id && !t.cli.is_empty())
                {
                    effects.push(Effect::Fork(id))
                }
            }
            GitInit => self.form.init_git = !self.form.init_git,
            Scope(scope) => {
                self.form.scope = scope;
                self.form.highlighted = None;
            }
            QueryChanged => {
                self.error.clear();
                self.form.highlighted = None;
                self.form.hits.clear();
                self.form.search_guard = None;
                self.form.search_due = None;
                self.requests.pending.remove(&Read::Search);
                if self.form.sheet == Sheet::Search && !self.form.name.text.trim().is_empty() {
                    effects.push(Effect::ScheduleSearch)
                }
            }
            OpenConversation(page) => {
                let already_here = self.page == page;
                let mut pending = self.reduce(Select(page.clone()));
                if self.page == page && self.error.is_empty() && self.work.terminal {
                    self.work.terminal = false;
                    if already_here {
                        pending.push(Effect::Read(Read::Thread, false));
                        pending.push(Effect::Schedule);
                    }
                }
                return pending;
            }
            Highlight(page) => self.form.highlighted = Some(page),
            IncludeUntracked => self.form.include_untracked = !self.form.include_untracked,
            RefreshCommit => {
                self.form.preview = Value::Null;
                self.error.clear();
                effects.push(Effect::Read(Read::CommitStatus, false))
            }
            CommitAndPush if self.form.sheet == Sheet::Commit && self.form.complete() => {
                effects.push(Effect::CommitAndPush)
            }
            Push if self.form.sheet == Sheet::Commit
                && (self.form.preview["ahead"].as_u64().unwrap_or(0) > 0
                    || !self.form.committed.is_empty()) =>
            {
                effects.push(Effect::Push)
            }
            CommitAndPush | Push => {}
            StartPicker(open) if self.form.start() => {
                self.form.chooser.open = open;
                self.form.chooser.reset_search();
                self.form.chooser.starred = open
                    && self.prefs.presets.iter().any(|p| {
                        self.form.sheet == Sheet::Task || self.form.agent.provider() == p.provider
                    });
                if open {
                    self.load_start_models(&mut effects);
                }
            }
            StarredModels if self.form.chooser.open => {
                self.form.chooser.starred = true;
                self.form.chooser.reset_search();
                self.load_start_models(&mut effects);
            }
            StartPicker(_) | StarredModels => {}
            StartChoice(agent, pick) => {
                if self.choose_start(agent, pick, false) {
                    effects.push(Effect::SavePreferences);
                }
            }
            StartEffort(agent, pick) => {
                if self.choose_start(agent, Some(pick), true) {
                    effects.push(Effect::SavePreferences);
                }
            }
            Agent(agent) => {
                if self.form.sheet == Sheet::Chat && agent == crate::model::Agent::Shell {
                    return effects;
                }
                self.form.chooser.reset_search();
                self.form.chooser.starred = false;
                if self.form.chooser.open
                    && self.form.agent == agent
                    && !self.form.catalog(agent).is_empty()
                {
                    return effects;
                }
                self.form.agent = agent;
                self.form.picker_selection = None;
                self.load_start_models(&mut effects);
                self.form.model = TextEdit::default();
                self.form.models.clear();
                if self.form.sheet == Sheet::Chat {
                    effects.push(Effect::Read(Read::Models, false))
                }
            }
            Model(name) => self.form.model = TextEdit::new(name),
            Folder(path) => {
                if self.form.sheet == Sheet::Project {
                    if !self.form.create_folder && self.form.name.text.is_empty() {
                        self.form.name = TextEdit::new(
                            Path::new(&path)
                                .file_name()
                                .and_then(|s| s.to_str())
                                .unwrap_or_default(),
                        );
                    }
                    if self.form.create_folder {
                        self.form.location = TextEdit::new(path)
                    } else {
                        self.requests
                            .pending
                            .retain(|r, _| !matches!(r, Read::Detect(..)));
                        self.form.detected_path.clear();
                        self.form.repo = TextEdit::default();
                        self.form.path = TextEdit::new(path);
                        self.form.init_git = false;
                        self.form.needs_git = false;
                        return self.reduce(DetectFolder(false));
                    }
                }
            }
            File(path) => {
                if self.shown_path() != path {
                    self.editor_expansion().reveal(&path);
                }
                self.work.activate(path);
                self.error.clear();
                return self.reduce(Open(Panel::Editor));
            }
            CloseDocument => {
                if self.work.doc.dirty() {
                    self.error = "Save or revert your edits before closing this file.".into();
                    return effects;
                }
                let closing = std::mem::take(&mut self.work.doc);
                self.error.clear();
                if let Some(index) = self
                    .work
                    .open_files
                    .iter()
                    .position(|name| *name == closing.filename)
                {
                    self.work.open_files.remove(index);
                    if let Some(next) = self
                        .work
                        .open_files
                        .get(index)
                        .or_else(|| self.work.open_files.last())
                    {
                        return self.reduce(File(next.clone()));
                    }
                }
                return self.reduce(Open(Panel::Files));
            }
            Revert => self.work.doc.revert(),
            Open(panel) => {
                let path = (panel == Panel::Editor).then(|| self.work.doc.filename.clone());
                if matches!(panel, Panel::Files | Panel::Editor)
                    && let Some(files) = self.web_mut().and_then(|t| t.files.as_deref_mut())
                {
                    files.path = path;
                } else {
                    if let Some(tabs) = self.browser.workspaces.get_mut(&self.page) {
                        tabs.selected = None;
                    }
                    self.work.panel = panel;
                }
                self.work.hidden = false;
                self.work.compact_pane = self.compact();
                self.requests.pending.retain(|r, _| !r.panel());
                if panel != Panel::Editor || self.work.doc.revision.is_empty() {
                    effects.push(Effect::Read(panel.read(), false))
                }
                if panel == Panel::Editor
                    && self.work.files.is_empty()
                    && !self.tree_size().hidden
                    && !self.requests.pending.contains_key(&Read::Files)
                    && !self.folder().is_empty()
                {
                    effects.push(Effect::Read(Read::Files, false))
                }
            }
            Refresh if self.page.pulls() => {
                if !self.refreshing_pulls() {
                    self.error.clear();
                    effects.push(Effect::InboxRead(Reason::Refresh));
                    if matches!(self.page, Page::Review(_)) {
                        effects.push(Effect::ReviewRefresh)
                    }
                }
            }
            Refresh if self.page.tickets() => {
                self.error.clear();
                effects.push(Effect::ReloadTickets)
            }
            Refresh => {
                self.error.clear();
                effects.push(Effect::Refresh)
            }
            DismissError => self.error.clear(),
            Scheme(s) => {
                self.scheme = s;
                self.prefs.appearance = match s {
                    rune::ColorScheme::Dark => "Dark",
                    rune::ColorScheme::Light => "Light",
                    _ => "System",
                }
                .into();
                effects.push(Effect::SavePreferences);
                effects.push(Effect::Scheme)
            }
            Submit if self.form.peer_project().is_some() => {
                effects.push(Effect::PeerFolder(remote::projects::Command::Save))
            }
            Submit => effects.push(Effect::Submit),
            StartShell => effects.push(Effect::StartShell),
            Pick(picker) => effects.push(Effect::Pick(picker)),
            Choose(choice) => effects.push(Effect::Choose(choice)),
            AttachImages(paths) => {
                let start = self.images().len();
                self.add_images(paths);
                if self.images().len() > start {
                    effects.push(Effect::PreviewImages(start));
                }
            }
            RemoveFirstImage(path) => {
                if let Some(first) = &mut self.form.first {
                    first.remove(&path);
                }
            }
            RemoveImage(path) => {
                if !self.requests.busy
                    && let Some(images) = self.images.get_mut(&self.page)
                {
                    images.retain(|i| i.path != path);
                    if images.is_empty() {
                        self.images.remove(&self.page);
                    }
                }
            }
            Mention(paths) => {
                let draft = &mut self.work.draft;
                if !draft.text.is_empty() && !draft.text.ends_with(char::is_whitespace) {
                    draft.insert(" ")
                }
                draft.insert(&paths);
                draft.insert(" ");
            }
            Send => effects.push(Effect::Send),
            Save => {
                if self.work.doc.dirty() {
                    effects.push(Effect::Save)
                }
            }
            Stop => effects.push(Effect::Stop),
            ChatReply(side, key, reply) => effects.push(Effect::ChatReply(side, key, reply)),
        }
        effects
    }
}
impl Panel {
    pub fn read(self) -> Read {
        match self {
            Self::Changes => Read::Changes,
            Self::History => Read::History,
            Self::Files => Read::Files,
            Self::Editor => Read::File,
        }
    }
}
impl Read {
    fn panel(&self) -> bool {
        matches!(
            self,
            Self::Changes | Self::History | Self::OlderHistory | Self::Commit | Self::Files | Self::File
        )
    }
    pub fn form(&self) -> bool {
        matches!(
            self,
            Self::Database
                | Self::LogCategories
                | Self::Logs
                | Self::Sounds
                | Self::Tools
                | Self::Forwarders
                | Self::Worktrees
                | Self::Sizes
                | Self::Pairing
                | Self::Hooks
                | Self::Clients
                | Self::FetchBranches
                | Self::Branches
                | Self::StartModels(_)
                | Self::PresetModels(_)
                | Self::Models
                | Self::Search
                | Self::SuggestName(..)
                | Self::Removal(_)
                | Self::Detect(..)
                | Self::Setup(..)
                | Self::CommitStatus
        )
    }
    fn scoped(&self) -> bool {
        self.panel()
            || self.form()
            || matches!(
                self,
                Self::Relay(_)
                    | Self::Thread
                    | Self::Commands(_)
                    | Self::AgentStatus(_)
                    | Self::PaneDetail
                    | Self::PaneModels
                    | Self::Ticket(_)
                    | Self::EditorTarget(_)
                    | Self::Launch(..)
                    | Self::Conversation(..)
            )
    }
}
pub fn editor(text: String) -> TextEdit {
    let mut edit = TextEdit::new(text).with_return_inserts_newline(true);
    edit.set_single_line(false);
    edit
}
pub fn chat_title(v: &Value) -> String {
    match field(v, "title") {
        "" | "New thread" => tr("New Chat").to_string(),
        s => s.to_string(),
    }
}

impl Requests {
    pub fn begin(&mut self, kind: Read) -> Attempt {
        let attempt = self.serial.next();
        self.pending.insert(kind, attempt);
        attempt
    }
    pub fn complete(&mut self, kind: &Read, attempt: Attempt) -> bool {
        if self.pending.get(kind) != Some(&attempt) {
            return false;
        }
        self.pending.remove(kind);
        true
    }
}

// Follow ProjectSessionStart's word boundary and collision rules.
impl Form {
    pub fn task_branch(&self) -> String {
        if self.uses_existing() {
            return self.work_branch.clone();
        }
        let task = self.name.text.trim();
        if self.names_branch() && self.branches.iter().any(|b| b == task) {
            return task.to_owned();
        }
        if self.agent == Agent::Shell && !task.is_empty() {
            return task.split_whitespace().collect::<Vec<_>>().join("-");
        }
        let lower = task.to_ascii_lowercase();
        let mut base = String::new();
        for word in lower
            .split(|c: char| !c.is_ascii_alphanumeric())
            .filter(|w| !w.is_empty())
        {
            if base.is_empty() {
                base.push_str(&word[..word.len().min(40)])
            } else if base.len() + 1 + word.len() <= 40 {
                base.push('-');
                base.push_str(word)
            } else {
                break;
            }
        }
        if base.is_empty() {
            base.push_str("session")
        }
        let mut branch = base.clone();
        let mut n = 2;
        while self.branches.contains(&branch) {
            branch = format!("{base}-{n}");
            n += 1
        }
        branch
    }
}
