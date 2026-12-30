#![forbid(unsafe_code)]
mod api;
mod automation;
mod browser;
mod chat_request;
mod composer;
mod pane;
use composer::{Choice, Picker};
mod desktop;
mod documents;
mod file_icons;
mod git_client;
mod menu;
mod product;
mod pulls;
mod remote;
mod resources;
mod settings;
mod tray;
mod viewer;
mod voice;
mod wakes;
use settings::Section;
mod review;
mod themes;
mod tickets;
use tickets::{Feed, Reason};
mod lifecycle;
mod locale;
mod model;
mod outside;
mod preview;
mod readiness;
mod session;
mod sidebar;
mod ui;
mod update;
use api::{Client, Read, Target, Write};
use cascade_chat_view::{
    Metrics, Output,
    diff::DiffPage,
    native::Page as NativePage,
    rune_chat::{Chat, ChatHost},
};
use model::*;
use rune::{App, AppSpec, TextEdit, Tx};
use serde_json::{Value, json};
use locale::{said, tr, trf};
use std::{collections::HashMap, sync::mpsc};

fn field<'a>(v: &'a Value, k: &str) -> &'a str {
    v[k].as_str().unwrap_or_default()
}
fn list(v: &Value) -> &[Value] {
    v.as_array().map(Vec::as_slice).unwrap_or_default()
}

enum Interaction {
    #[cfg(target_os = "macos")]
    Captured {
        key: String,
        page: Page,
        tab: u64,
        generation: u64,
        result: Option<Value>,
    },
    LaunchError(String),
    Review(rune::machine::Attempt, Value),
    Chat(u8, String),
    Pane(u8, String),
    Diff(Value),
}

/// Runtime resources stay outside the model. All panels live in one Rune tree.
struct State {
    model: Model,
    switch_keys: bool,
    held_model: Option<(session::models::Recipient, menu::Preset)>,
    switching: Option<session::models::Switch>,
    choices: session::choices::Picker,
    staging_images: HashMap<u64, usize>,
    voice: voice::Voice,
    voice_tasks: voice::Tasks,
    call: Option<voice::Call>,
    quit_after_save: bool,
    product: product::Product,
    viewer: Option<viewer::Viewer>,
    /// Simulators agents drove, by working folder, until their session is shown.
    agent_devices: HashMap<String, String>,
    waiting_link: Option<String>,
    /// What `cascade-control` was last told is on screen.
    controls: Vec<outside::Control>,
    web_views: browser::Views,
    resources: resources::Monitor,
    preferences: settings::Persistence,
    menu_handle: Option<rune::AppHandle<State>>,
    tray: Option<rune::Tray>,
    last_menu: Option<menu::Availability>,
    can_check_updates: bool,
    api: Option<Client>,
    chat: Chat,
    pane: pane::Conversation,
    output: Output,
    diff: DiffPage,
    interactions: mpsc::Receiver<Interaction>,
    shells: HashMap<Page, session::Terminal>,
    host: remote::Host,
    remote_terminal: Option<session::Terminal>,
    peer_deliveries: HashMap<Page, session::Delivery>,
    relay_paths: [Option<std::path::PathBuf>; 2],
    launching: HashMap<Page, automation::Launch>,
    /// A session just made is opened, and starts with what it was given rather than by itself.
    creating: bool,
    stopping: Option<lifecycle::Stopping>,
    wake: std::rc::Rc<std::cell::OnceCell<rune::Waker>>,
    next_feedback: f64,
    send: mpsc::Sender<Interaction>,
    review: Box<cascade_chat_view::review::Review>,
    header: review::header::Header,
    visit: Option<rune::machine::Attempt>,
    #[cfg(target_os = "macos")]
    pictures: Option<cascade_media::Pictures>,
    dark: bool,
    focused: bool,
    visible: bool,
    next_read: Option<f64>,
    latest_due: Option<f64>,
    working_due: Option<f64>,
    next_transcript: Option<f64>,
    preview: bool,
    created: Option<(String, String)>,
}
impl ChatHost<true> for State {
    fn chat(&self) -> &Chat {
        &self.pane.view
    }
    fn chat_mut(&mut self) -> &mut Chat {
        &mut self.pane.view
    }
}
impl ChatHost for State {
    fn chat(&self) -> &Chat {
        &self.chat
    }
    fn chat_mut(&mut self) -> &mut Chat {
        &mut self.chat
    }
}
impl AsRef<DiffPage> for State {
    fn as_ref(&self) -> &DiffPage {
        &self.diff
    }
}
impl AsMut<DiffPage> for State {
    fn as_mut(&mut self) -> &mut DiffPage {
        &mut self.diff
    }
}

impl State {
    fn new() -> Self {
        let (send, interactions) = mpsc::channel();
        let chat = send.clone();
        let wake = std::rc::Rc::new(std::cell::OnceCell::<rune::Waker>::new());
        let chat_wake = wake.clone();
        let diff_wake = wake.clone();
        Self {
            model: Model::new(),
            voice: Default::default(),
            voice_tasks: Default::default(),
            call: None,
            quit_after_save: false,
            product: Default::default(),
            viewer: None,
            agent_devices: Default::default(),
            waiting_link: None,
            controls: vec![],
            web_views: Default::default(),
            resources: Default::default(),
            preferences: Default::default(),
            menu_handle: None,
            tray: None,
            last_menu: None,
            can_check_updates: false,
            api: None,
            pane: pane::Conversation::new(send.clone(), wake.clone()),
            chat: Chat::new(Metrics::MAC, move |kind, value| {
                let _ = chat.send(Interaction::Chat(kind, value.into()));
                if let Some(w) = chat_wake.get() {
                    w()
                }
            }),
            send: send.clone(),
            diff: DiffPage::new(false, 0xffffff, move |v| {
                if v["type"] != "files" {
                    let _ = send.send(Interaction::Diff(v));
                    if let Some(w) = diff_wake.get() {
                        w()
                    }
                }
            }),
            output: Output::default(),
            interactions,
            switch_keys: false,
            held_model: None,
            switching: None,
            choices: Default::default(),
            staging_images: HashMap::new(),
            shells: HashMap::new(),
            host: Default::default(),
            remote_terminal: None,
            peer_deliveries: HashMap::new(),
            relay_paths: Default::default(),
            launching: HashMap::new(),
            creating: false,
            stopping: None,
            wake,
            next_feedback: 0.,
            review: Box::new(NativePage::blank()),
            header: Default::default(),
            visit: None,
            #[cfg(target_os = "macos")]
            pictures: None,
            dark: false,
            focused: true,
            visible: true,
            next_read: None,
            latest_due: None,
            working_due: None,
            next_transcript: None,
            preview: false,
            created: None,
        }
    }
    fn watching(&self) -> bool {
        self.focused
            && self.visible
            && self.model.connected
            && self.model.form.sheet == Sheet::Closed
    }
    fn schedule_latest(&mut self, tx: &mut Tx) {
        if !self.watching() || self.model.hide_sidebar {
            if self.latest_due.take().is_some() {
                tx.cancel_wake(wakes::LATEST);
            }
            if self.working_due.take().is_some() {
                tx.cancel_wake(wakes::WORKING);
            }
            return;
        }
        // Reuse the existing preview request, wake only for a visible second
        // line, and keep progress events from continually resetting its clock.
        if !self.model.prefs.sidebar.two_lines {
            self.working_due = None;
        } else if self.working_due.is_none()
            && self
                .model
                .library
                .activity
                .values()
                .any(|a| a.status == sidebar::Status::Working)
            && self.model.library.working_previews().next().is_some()
        {
            let due = tx.clock() + 4.;
            self.working_due = Some(due);
            tx.wake_at_key(wakes::WORKING, due);
        }
        if !self.model.library.wanted.is_empty()
            && self.latest_due.is_none()
            && !self.model.requests.pending.contains_key(&Read::Latest)
        {
            let due = tx.clock() + 0.2;
            self.latest_due = Some(due);
            tx.wake_at_key(wakes::LATEST, due);
        }
    }
    fn schedule(&mut self, tx: &mut Tx) {
        self.schedule_latest(tx);
        self.next_read = (self.watching() && self.model.page.snapshots())
            .then(|| tx.clock() + self.model.interval as f64);
        self.next_transcript = (self.watching()
            && !self.model.work.terminal
            && (self.model.task().is_some_and(|t| !t.cli.is_empty()) || matches!(&self.model.page,Page::RemoteTask(p,id) if self.model.online(p)&&self.model.remote_task(p,id).is_some_and(|t|!t.cli.is_empty()))))
        .then(|| tx.clock() + 1.);
        for (key, due) in [
            (wakes::SNAPSHOT, self.next_read),
            (wakes::THREAD, self.next_transcript),
        ] {
            if let Some(due) = due {
                tx.wake_at_key(key, due)
            } else {
                tx.cancel_wake(key)
            }
        }
    }
    fn attention(&mut self, tx: &mut Tx) {
        self.poll_viewer(tx);
        self.attend_resources(tx);
        if self.watching() {
            self.refresh(true);
            self.attend_review(tx)
        }
        self.schedule(tx)
    }
    fn poll(&mut self, now: f64, tx: &mut Tx) -> bool {
        #[cfg(target_os = "macos")]
        self.poll_sleep(now, tx);
        #[cfg(target_os = "macos")]
        self.expire_shared_frames(tx);
        self.poll_file_filter(now);
        let background_changed =
            self.poll_preferences(now, tx) | self.poll_task_link(now) | self.expire_inputs(tx);
        if self.model.form.search_due.is_some_and(|due| due <= now) {
            self.model.form.search_due = None;
            self.read(Read::Search, false);
        }
        if self.working_due.is_some_and(|due| due <= now) {
            self.working_due = None;
            if self.watching() && !self.model.hide_sidebar && self.model.prefs.sidebar.two_lines {
                let pages = self.model.library.working_previews().collect::<Vec<_>>();
                if !pages.is_empty() {
                    self.model.library.wanted.extend(pages);
                    if !self.model.requests.pending.contains_key(&Read::Latest) {
                        self.latest_due = Some(now);
                    }
                    let due = now + 4.;
                    self.working_due = Some(due);
                    tx.wake_at_key(wakes::WORKING, due);
                }
            }
        }
        if self.latest_due.is_some_and(|due| due <= now) {
            self.latest_due = None;
            if self.watching() && !self.model.hide_sidebar {
                self.read(Read::Latest, false);
            }
        }
        if self.next_read.is_some_and(|t| now >= t)
            || self.next_transcript.is_some_and(|t| now >= t)
        {
            if self.watching() {
                if self.model.page.tickets() {
                    self.read_tickets(Reason::Look)
                } else if self.model.page.pulls() {
                    self.read_pulls(Reason::Look);
                    self.attend_review(tx);
                } else if self.model.page.snapshots() {
                    self.read(Read::Dashboard, true)
                } else {
                    self.read(Read::Thread, false)
                }
            }
            self.schedule(tx)
        }
        self.poll_resources(now, tx);
        self.open_waiting_link(tx);
        self.poll_viewer(tx);
        let active = self.product.active();
        let mut changed = background_changed
            | self.poll_product(tx)
            | self.chat.poll_pair(&mut self.pane.view)
            | self.command_timeout(now);
        changed |= self.voice_tasks.timers(now, tx);
        if active && !self.product.active() {
            changed |= self.voice_run_ended()
        }
        if !self.voice_tasks.open.is_empty() {
            changed |= self.follow_up(tx)
        }
        if active != self.product.active() {
            self.sync_menu()
        }
        if self.retire_dictation() {
            self.sync_menu();
            changed = true;
        }
        if self.voice.until.is_some_and(|t| now >= t) {
            self.voice_command(voice::Command::Finish, tx);
            changed = true;
        }
        changed |= self.poll_call(now);
        #[cfg(target_os = "macos")]
        {
            changed |= self.poll_downloads(now, tx);
        }
        if let Some(pairing) = &mut self.model.settings.pairing {
            if pairing.expires <= now {
                self.model.settings.pairing = None;
                changed = true;
            } else {
                changed |= pairing.tick(now, tx);
            }
        }
        if self.visit.is_some() {
            changed |= self.header.tick(now);
            changed |= self.review.poll_deadlines(tx)
        }
        if self.visible && !self.model.work.terminal {
            changed |= self.chat.poll_feedback(now, &mut self.next_feedback, tx);
        }
        if self.visible && self.pane.thread.is_some() {
            changed |= self
                .pane
                .view
                .poll_feedback(now, &mut self.pane.feedback, tx)
        }
        while let Ok(i) = self.interactions.try_recv() {
            changed = true;
            match i {
                #[cfg(target_os = "macos")]
                Interaction::Captured {
                    key,
                    page,
                    tab,
                    generation,
                    result,
                } => self.finish_capture(key, page, tab, generation, result),
                Interaction::LaunchError(error) => self.model.error = error,
                Interaction::Review(visit, msg) => self.review_message(visit, msg, tx),
                Interaction::Chat(0, key) => {
                    self.output.toggle(&key);
                    self.show_chat(false)
                }
                Interaction::Pane(0, key) => {
                    self.pane.output.toggle(&key);
                    self.pane.render(false);
                }
                Interaction::Chat(1, url) | Interaction::Pane(1, url)
                    if url.starts_with("https://") || url.starts_with("http://") =>
                {
                    self.act(Action::Web(browser::Command::Link(url)), tx);
                }
                Interaction::Chat(4, value) | Interaction::Pane(4, value) => {
                    tx.copy(value);
                    tx.wake_at(now + 1.21)
                }
                Interaction::Diff(v) if v["type"] == "open" => {
                    self.act(Action::File(field(&v, "path").into()), tx)
                }
                Interaction::Diff(mut v) if v["type"] == "discard" => {
                    v["path"] = json!(self.model.folder());
                    v["mode"] = json!("preview");
                    self.post(Write::Preview, "/api/git/discard", v)
                }
                _ => {}
            }
        }
        let mut switch_changed = false;
        let mut screen_changed = false;
        let mut report = false;
        for (page, shell) in &mut self.shells {
            let before = (shell.pid, shell.service);
            changed |= shell.poll_delivery(page, &mut self.model, &mut self.host.input);
            if shell.poll() {
                report |= before != (shell.pid, shell.service);
                switch_changed |= self.switching.as_ref().is_some_and(|s| s.uses(page));
                screen_changed |= self.model.page == *page;
                changed |= self.model.page == *page && self.model.work.terminal;
                if shell.ended.is_some()
                    && let Some(a) = self.model.library.activity.get_mut(page)
                {
                    a.set(sidebar::Status::Idle, sidebar::now());
                    changed = true;
                }
            }
        }
        let selected = self.model.web().map(|t| t.id);
        for (id, shell) in &mut self.web_views.shells {
            if shell.poll() && Some(*id) == selected && !self.model.inspector_hidden() {
                changed = true
            }
        }
        if let Some(shell) = &mut self.remote_terminal {
            screen_changed |= shell.poll();
            changed |= screen_changed;
        }
        self.peer_deliveries.retain(|page, delivery| {
            if let Some(ok) = delivery.result() {
                changed |= delivery.finish(page, &mut self.model, ok);
                false
            } else {
                true
            }
        });
        if report {
            if screen_changed {
                self.read_agent_status();
            }
            self.sync_menu();
            self.report_host()
        }
        let switched = self.advance_model(now, switch_changed, tx);
        changed |= switched
            | self.refresh_choices(
                now,
                switched || (screen_changed && !self.model.work.terminal),
                tx,
            );
        self.settle_incoming(tx);
        self.settle_launches();
        changed | self.release_hidden_prompt() | self.finish_stopping(now, tx)
    }
    fn close(&mut self, tx: &mut Tx) -> bool {
        if self.review_dirty() {
            self.model.error =
                "Finish the pending review action or cancel your edits before closing.".into();
            return false;
        }
        if self.model.work.dirty_file().is_some() || self.model.requests.busy {
            self.model.error =
                "Finish the current operation and save or revert edits before closing.".into();
            if let Some(path) = self.model.work.dirty_file().map(str::to_owned) {
                self.act(Action::File(path), tx);
                self.model.error = "Save or revert the file before closing.".into()
            }
            false
        } else {
            true
        }
    }
}

// Respect the first relevant language in macOS's ordered BCP 47 list.
// Japanese and Korean should keep their system-selected glyphs.
#[cfg(any(test, target_os = "macos"))]
fn han_family(languages: &[String]) -> Option<&'static str> {
    for tag in languages {
        let tag = tag.to_ascii_lowercase();
        let mut parts = tag.split(['-', '_']);
        match parts.next()? {
            "ja" | "ko" => return None,
            "zh" | "yue" => {
                let mut family = if tag.starts_with("yue") {
                    "PingFang HK"
                } else {
                    "PingFang SC"
                };
                for part in parts {
                    match part {
                        "hans" => return Some("PingFang SC"),
                        "hk" | "mo" => return Some("PingFang HK"),
                        "hant" | "tw" => family = "PingFang TC",
                        _ if part.len() == 1 => break,
                        _ => {}
                    }
                }
                return Some(family);
            }
            _ => {}
        }
    }
    Some("PingFang SC")
}

fn app() -> App<State> {
    // The first layout can queue the system fallback before a script-only
    // override finishes loading. Include the public face in both slots so
    // Rune maps PingFang instead of copying the private 59 MiB collection.
    #[cfg(target_os = "macos")]
    let han = han_family(&rune::system_languages());
    // Run a standalone, backend-free window with the same scene used in snapshots.
    let live_preview = match std::env::var("CASCADE_RUNE_PREVIEW").as_deref() {
        Ok("terminal-switch") if cfg!(debug_assertions) => {
            Some(preview::terminals as fn(&mut State))
        }
        Ok("workspace") if cfg!(debug_assertions) => Some(preview::workspace as fn(&mut State)),
        _ => None,
    };
    let size = (1000., 680.);
    let spec = AppSpec {
        setup: Some(|s: &mut State, w| {
            let _ = s.wake.set(w.clone());
            s.chat.setup_media(w.clone());
            s.pane.view.setup_pane(&s.chat, w)
        }),
        poll: Some(State::poll),
        scenes: if cfg!(feature = "previews") {
            &[
                ("workspace", preview::workspace),
                ("task-link", session::start::link::preview_link),
                ("task-branch", session::start::link::preview_branch),
                ("terminal-switch", preview::terminals),
                ("discard", preview::discard),
                ("removal", preview::removal),
                ("statuses", preview::statuses),
                ("previews", preview::previews),
                ("pinned", preview::pinned),
                ("shortcuts-held", preview::held),
                ("git-client", preview::git_client),
                ("icon-settings", file_icons::preview),
                ("search-results", preview::search_results),
                ("dashboard", preview::dashboard),
                ("native-reference", preview::native_reference),
                ("ticket-list", preview::ticket_list),
                ("attachments", preview::attachments),
                ("project-removal", preview::project_removal),
                ("peer-handoff", preview::peer_handoff),
                ("cli-picker", preview::cli_picker),
                ("cli-search", preview::cli_search),
                ("cli-text", preview::cli_text),
                ("pane-terminal", preview::pane_terminal),
                ("pane-chat", preview::pane_chat),
                ("pane-thread", preview::pane_thread),
                ("pane-approval", preview::pane_approval),
                ("pane-question", preview::pane_question),
                ("welcome", preview::welcome),
                ("paired", preview::paired),
                ("devices", preview::devices),
                ("documents", preview::documents),
                ("find-file", preview::find_file),
                ("clear", preview::clear),
                ("task-reply", preview::task_reply),
                ("task-commands", preview::task_commands),
                ("task-files", preview::task_files),
                ("model-switcher", preview::switcher),
                ("preset-settings", preview::preset_settings),
                ("session-quick", preview::quick),
                ("product", preview::product),
                ("paired-create", preview::paired_create),
                ("paired-remove", preview::paired_remove),
                ("voice-result", preview::voice_result),
                ("build-output", preview::build_output),
                ("dictating", voice::dictating),
                ("voice", preview::voice),
                ("voice-reminders", preview::reminders),
                #[cfg(target_os = "macos")]
                ("voice-privacy", preview::voice_privacy),
                ("live-call", preview::call),
                ("screen-sharing", preview::sharing),
                ("files-tabs", preview::files_tabs),
                ("worktree", preview::worktree),
                ("folder-card", preview::folder_card),
                ("replace-file", preview::replace_file),
                ("dirty-editor", preview::dirty_editor),
                ("web-chooser", preview::web_chooser),
                ("web-empty", preview::web_empty),
                ("web-tabs", preview::web_tabs),
                ("web-favorites", preview::web_favorites),
                ("web-search", preview::web_search),
                ("downloads", preview::downloads),
                #[cfg(target_os = "macos")]
                ("web-prompt", preview::web_prompt),
                ("paired-terminal", preview::paired_terminal),
                ("paired-tabs", preview::paired_tabs),
                ("allowances", preview::allowances),
                ("paired-transcript", preview::paired_transcript),
                ("review", preview::review),
                ("pairing", preview::pairing),
                ("automation-list", preview::automation_list),
                ("automation-templates", preview::automation_templates),
                ("automation-schedule", preview::automation_schedule),
                ("automation-project", preview::automation_project),
                ("automation-history", preview::automation_history),
                ("automation", preview::automation),
            ]
        } else {
            &[]
        },
        // Inter, as Mochis has it. The system font and PingFang draw what Inter has no glyph for.
        #[cfg(target_os = "macos")]
        fonts: &[include_bytes!("../fonts/Inter.ttf")],
        #[cfg(target_os = "macos")]
        families: match han {
            Some("PingFang SC") => ("Inter, system-ui, PingFang SC", "ui-monospace, PingFang SC"),
            Some("PingFang TC") => ("Inter, system-ui, PingFang TC", "ui-monospace, PingFang TC"),
            Some("PingFang HK") => ("Inter, system-ui, PingFang HK", "ui-monospace, PingFang HK"),
            _ => ("Inter, system-ui", "ui-monospace"),
        },
        ..AppSpec::new("Cascade", size, State::new, ui::view)
    };
    let app = App::new(spec)
        .titlebar(rune::Titlebar::new(52.).traffic_lights(19., 19.))
        .window_options(rune::WindowOptions::default().min_size((760., 480.)))
        .font_smoothing(cascade_chat_view::MAC_FONT_SMOOTHING)
        .release_gpu_when_minimized(std::time::Duration::from_secs(10))
        .standard_menus()
        .on_modifiers(|s, mods, tx| {
            let primary = mods.cmd
                && !mods.alt
                && !mods.shift
                && if cfg!(target_os = "macos") {
                    !mods.ctrl
                } else {
                    !mods.logo
                };
            s.switch_keys = mods.cmd || mods.ctrl || mods.alt || mods.shift || mods.logo;
            let released = !s.switch_keys && s.held_model.is_some();
            if released {
                s.release_model(tx)
            }
            if released || s.model.shortcut_hints != primary {
                s.model.shortcut_hints = primary;
                tx.instant()
            } else {
                tx.live_only()
            }
        })
        .on_focus(|s, v, tx| {
            if !v {
                s.model.shortcut_hints = false;
                s.switch_keys = false;
                s.held_model = None;
            }
            if !v {
                s.pause_voice()
            }
            s.focused = v;
            if v && s.model.in_settings(Section::General) {
                s.desktop(desktop::Command::Refresh);
            }
            #[cfg(target_os = "macos")]
            if v {
                s.refresh_voice_permissions();
            }
            s.attention(tx)
        })
        .on_visibility(|s, v, tx| {
            if !v {
                s.end_call();
                s.pause_voice()
            }
            s.visible = v;
            if s.model.in_settings(Section::Remote) {
                s.follow_discovery();
            }
            #[cfg(target_os = "macos")]
            s.check_web_dialog();
            s.release_hidden_prompt();
            s.attention(tx)
        })
        // Closing only hides the window: agents, terminals and automations go on, and what is
        // typed or unsaved is there when the Dock, the menu bar or a notification brings it back.
        .keep_running()
        .on_close_request(|s, _| {
            s.close_viewer();
            s.cancel_voice();
            rune::CloseResponse::Close
        })
        .on_quit_request(|s, tx| {
            // Whatever keeps the app from quitting is asked in the window, which may be hidden.
            if (s.review_dirty() || s.model.work.dirty_file().is_some() || s.model.requests.busy)
                && let Some(handle) = &s.menu_handle
            {
                handle.open()
            }
            if s.model.work.dirty_file().is_some()
                && !s.model.requests.busy
                && s.model.form.sheet == Sheet::Closed
            {
                s.quit_after_save = true;
                s.act(Action::Show(Sheet::Documents), tx);
                return rune::QuitResponse::Defer;
            }
            if s.close(tx) {
                s.close_viewer();
                s.cancel_voice();
                rune::QuitResponse::Quit
            } else {
                rune::QuitResponse::Defer
            }
        })
        // A menu or programmatic quit can skip window-close callbacks.
        // This application owns one backend and its terminals for its lifetime.
        .on_quit(|s, _| {
            s.end_call();
            if !s.preview
                && s.api.is_some()
                && let Err(error) = s.finish_history(&api::data_dir())
            {
                eprintln!("Could not save browsing history. {error}");
            }
            if !s.preview
                && s.api.is_some()
                && let Err(error) = s
                    .model
                    .browser
                    .save(&api::data_dir(), s.model.prefs.restore_tabs)
            {
                eprintln!("Could not save browser tabs. {error}");
            }
            s.close_viewer();
            s.cancel_voice();
            s.product = Default::default();
            s.remote_terminal = None;
            let workers: Vec<_> = s
                .shells
                .drain()
                .map(|(_, shell)| shell)
                .chain(s.web_views.shells.drain().map(|(_, shell)| shell))
                .filter_map(session::Terminal::shutdown)
                .collect();
            for worker in workers {
                let _ = worker.join();
            }
            if let Some(api) = s.api.take() {
                api.stop();
                // The worker has drained. No old save can race the final edit.
                if let Err(e) = s.finish_preferences(&api::data_dir()) {
                    eprintln!("Could not save preferences. {e}");
                }
            }
        });
    // Resolve Han fallback before the first window layout, including restored PTYs.
    #[cfg(target_os = "macos")]
    let app = if let Some(face) = han {
        app.script_fallback(*b"Hani", face)
    } else {
        app
    };
    let handle = app.handle();
    app.on_ready(move |_| {
        let target = handle.clone();
        handle.update(move |s, tx| {
            if let Some(scene) = live_preview
                && !s.preview
            {
                scene(s);
                s.act(Action::Scheme(rune::ColorScheme::Dark), tx);
            }
            s.menu_handle = Some(target.clone());
            if !s.preview && s.api.is_none() {
                s.load_preferences(tx);
                if s.model.prefs.block_ads {
                    s.act(Action::Web(browser::Command::BlockAds(true)), tx)
                }
                s.tray = tray::install(target.clone());
                #[cfg(all(target_os = "macos", feature = "sparkle"))]
                {
                    let menus = target.clone();
                    cascade_updater::start(move |available| {
                        menus.update(move |s, _| {
                            s.can_check_updates = available;
                            s.sync_menu();
                        });
                    });
                }
                s.api = Some(Client::start(target));
                #[cfg(unix)]
                std::thread::spawn(outside::install_tool);
                if cfg!(debug_assertions)
                    && std::env::var("CASCADE_RUNE_SETTINGS").as_deref() == Ok("system")
                {
                    s.act(Action::Preferences(Section::System), tx)
                }
            }
            s.sync_menu();
            tx.instant();
        });
    })
}
fn main() {
    #[cfg(target_os = "macos")]
    locale::load();
    let app = app();
    desktop::install(app.handle());
    app.run()
}
#[cfg(test)]
mod tests;
