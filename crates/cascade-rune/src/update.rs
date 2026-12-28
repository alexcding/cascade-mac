//! Run effects returned by the feature reducers and route asynchronous replies.
use super::*;

impl Model {
    fn zoom_target(&self, delta: i8, focus: Option<&str>, web_focused: bool) -> Action {
        use Action::*;
        if self.form.sheet == Sheet::Settings {
            return if self.settings.section == Section::Terminal {
                TerminalSize(delta)
            } else {
                Zoom(delta)
            };
        }
        let pane = !self.inspector_hidden();
        let pane_only = self.work.maximized || (self.compact() && self.work.compact_pane);
        if pane {
            if let Some(tab) = self.web().filter(|t| t.files.is_none()) {
                if tab.shell
                    && (pane_only || focus.is_some_and(|k| k == format!("pane-shell-{}", tab.id)))
                {
                    return TerminalSize(delta);
                }
                if tab.chat.is_some() && (pane_only || focus == Some("pane-draft")) {
                    return ChatZoom(delta);
                }
                if !tab.shell
                    && tab.chat.is_none()
                    && !tab.asleep
                    && !tab.url.is_empty()
                    && (web_focused
                        || pane_only
                        || !(self.page.workspace() || self.page.peer().is_some()))
                {
                    return Web(browser::Command::Zoom(delta));
                }
            } else if pane_only
                || focus.is_some_and(|k| k.starts_with("editor-") || k == "find-file")
            {
                return Zoom(delta);
            }
        }
        if self.page.workspace() || self.page.peer().is_some() {
            if self.work.terminal {
                TerminalSize(delta)
            } else {
                ChatZoom(delta)
            }
        } else {
            Zoom(delta)
        }
    }
}

impl State {
    pub fn act(&mut self, a: Action, tx: &mut Tx) {
        let a = if let Action::Zoom(delta) = a {
            #[cfg(target_os = "macos")]
            let web_focused = self
                .model
                .web()
                .and_then(|t| self.web_views.live.get(&t.id))
                .is_some_and(|p| p.focused());
            #[cfg(not(target_os = "macos"))]
            let web_focused = false;
            self.model.zoom_target(delta, tx.focused(), web_focused)
        } else {
            a
        };
        self.voice_tasks.person_acted();
        if matches!(a, Action::Voice(voice::Command::DismissReport)) {
            self.voice_tasks.reports.pop_front();
            return;
        }
        if let Action::Voice(voice::Command::StopTasks(number)) = a {
            self.voice_tasks.stop(number);
            self.follow_up(tx);
            self.sync_menu();
            tx.instant();
            return;
        }
        if let Action::Voice(cmd) = a
            && self.call.is_some()
        {
            self.control_call(cmd);
            self.sync_menu();
            tx.instant();
            return;
        }
        if self.voice.listening()
            && let Action::Voice(cmd) = a
        {
            self.voice_command(cmd, tx);
            return;
        }
        match &a {
            Action::Send if self.staging_image(&self.model.work.draft) => return,
            Action::Pane(_, pane::Command::Send)
                if self
                    .model
                    .pane_chat()
                    .is_some_and(|c| self.staging_image(&c.text)) =>
            {
                return;
            }
            _ => {}
        }
        if let Some(target) = self.voice.composer() {
            if let Action::Voice(cmd) = a {
                self.voice_command(cmd, tx);
                self.sync_menu();
                tx.instant();
                return;
            }
            match (&a, target) {
                (Action::Send, voice::Composer::Main)
                | (Action::Submit, voice::Composer::Start) => return,
                (Action::Pane(id, pane::Command::Send), voice::Composer::Pane(active))
                    if *id == active =>
                {
                    return;
                }
                _ => {}
            }
        }
        if self.review_dirty()
            && matches!(
                a,
                Action::Select(_)
                    | Action::Inbox(pulls::Command::Query)
                    | Action::ShowPulls(_)
                    | Action::OpenConversation(_)
                    | Action::NewTaskFor(_)
                    | Action::Continue(..)
                    | Action::RemoveProject(_)
                    | Action::RemoveTask(_)
                    | Action::Fork(_)
                    | Action::EditProject(_)
                    | Action::Show(Sheet::Task | Sheet::Chat | Sheet::Project)
            )
        {
            self.model.error =
                "Finish the pending review action or cancel your edits before leaving.".into();
            return;
        }
        // A delayed list response must never send a prompt after the user navigates away.
        if matches!(
            a,
            Action::Select(_)
                | Action::OpenConversation(_)
                | Action::Continue(..)
                | Action::RemoveProject(_)
                | Action::RemoveTask(_)
                | Action::Fork(_)
                | Action::NewTaskFor(_)
                | Action::EditProject(_)
                | Action::Show(_)
        ) && !self.model.requests.busy
            && let Some((id, prompt)) = self.created.take()
            && !prompt.is_empty()
        {
            self.model
                .drafts
                .insert(Page::Chat(id), TextEdit::new(prompt));
        }
        self.release_hidden_prompt();
        // A tab action can itself open the simulator. Only retire an existing viewer.
        let close_view = self.viewer.is_some()
            && matches!(
                a,
                Action::Inspector | Action::Open(_) | Action::File(_) | Action::Web(_)
            );
        let share = matches!(a, Action::ToggleSharePages | Action::PageControl(_));
        let pages = matches!(a, Action::Web(_));
        let picker_changed = matches!(
            a,
            Action::Select(_)
                | Action::OpenConversation(_)
                | Action::Terminal(_)
                | Action::Show(_)
                | Action::Permission(..)
        );
        if picker_changed {
            self.held_model = None;
        }
        if self.preview_preset(&a) {
            return;
        }
        let selecting = matches!(a, Action::Select(_) | Action::OpenConversation(_));
        let choosing = self.model.form.chooser.open;
        let changing_tab = choosing && matches!(a, Action::Agent(_) | Action::StarredModels);
        let switch = matches!(
            a,
            Action::SetupPage(_)
                | Action::Integration(_)
                | Action::CodexYolo(_)
                | Action::Fetch
                | Action::Thicker
                | Action::ToggleVoiceButton
                | Action::ToggleLiveVoice
                | Action::ToggleVoiceOtherApps
                | Action::ToggleVoicePointer
                | Action::ToggleVoiceSpeaker
                | Action::ToggleVoiceFollowups
                | Action::ToggleVoicePictures
                | Action::ToggleFastVoice
                | Action::Screen(viewer::Control::Toggle)
                | Action::Document(documents::Command::Show | documents::Command::Close)
        );
        let moving_rows = matches!(
            a,
            Action::Fold(_)
                | Action::TogglePin(_)
                | Action::MovePin(..)
                | Action::Reorder(..)
                | Action::SidebarOption(_)
        );
        let refresh_task_link = matches!(
            a,
            Action::Show(Sheet::Task) | Action::ChooseProject(_) | Action::NewTaskFor(_)
        );
        let moving_thumb = self.model.form.start()
            && matches!(a, Action::Show(Sheet::Task | Sheet::Chat))
            || matches!(a, Action::Inbox(pulls::Command::Tab(_)));
        if matches!(
            a,
            Action::Inbox(
                pulls::Command::Scope(_)
                    | pulls::Command::Project(_)
                    | pulls::Command::Label(_)
                    | pulls::Command::Clear
                    | pulls::Command::Sort(_)
                    | pulls::Command::Tab(_)
                    | pulls::Command::Query
            ) | Action::ShowPulls(_)
        ) {
            tx.scroll_to_instant("pull-items", 0., 0.);
        }
        let sleep_changed = matches!(a, Action::ToggleKeepAwake);
        let was_remote = self.model.in_settings(Section::Remote);
        let was_monitoring = self.resources_active();
        let covered = self.model.form.sheet != Sheet::Closed;
        let followups_changed = matches!(a, Action::ToggleVoiceFollowups);
        let speaker_changed = matches!(a, Action::ToggleVoiceSpeaker);
        let desktop_changed = matches!(a, Action::ToggleVoiceOtherApps);
        #[cfg(target_os = "macos")]
        let refresh_privacy = !self.model.in_settings(Section::Voice)
            || desktop_changed
            || matches!(a, Action::ToggleVoicePictures);
        let was_voice = self.model.form.sheet == Sheet::Voice;
        let mut refreshed = false;
        for effect in self.model.reduce(a) {
            match effect {
                Effect::FileIcons(cmd) => self.change_icons(cmd),
                Effect::Product(c) => self.product_control(c, tx),
                Effect::Document(c) => self.document_command(c, tx),
                Effect::Screen(c) => self.viewer_control(c, tx),
                Effect::Voice(c) => self.voice_command(c, tx),
                Effect::CliEdit(menu) => self.edit_choice(menu, tx),
                Effect::CliChoice(menu, target) => self.pick_choice(menu, target, tx),
                Effect::Permission(body) => self.send_permission(body),
                Effect::Pipeline(kind, data) => self.pipeline(kind, data),
                Effect::Manage(op) => self.manage(op),
                Effect::Pane(tab, cmd) => self.pane_command(tab, cmd, tx),
                Effect::Web(id, cmd) => self.web_command(id, cmd, tx),
                Effect::LaunchGit(path) => self.open_git_client(path),
                Effect::Desktop(cmd) => self.desktop(cmd),
                Effect::ApplyPreset(preset) => self.set_chat_model(&preset),
                Effect::SavePreferences => self.save_preferences(),
                Effect::Ticket(c) => self.ticket_command(c, tx),
                Effect::Viewed(pull) if self.api.is_some() => self.issue(api::Request {
                    target: Target::Hook,
                    method: "POST",
                    path: "/api/prs/viewed".into(),
                    body: json!({"repo":pull.repo,"number":pull.number}),
                }),
                Effect::Viewed(_) => {}
                Effect::Compact if self.model.task().is_some() => {
                    self.agent_line(Some("/compact"), tx)
                }
                Effect::Compact => {
                    if let Some(chat) = self.model.thread() {
                        self.post(Write::Answer(field(chat,"id").into()),"/api/chat/rpc",json!({"method":"provider.compactThread","params":{"threadId":chat["id"]}}))
                    }
                }
                Effect::ReloadTickets => self.read_tickets(Reason::Refresh),
                Effect::Schedule => self.schedule(tx),
                Effect::ScheduleSearch => {
                    if self.api.is_some() {
                        let due = tx.clock() + 0.15;
                        self.model.form.search_due = Some(due);
                        tx.wake_at_key(wakes::SEARCH, due);
                    }
                }
                Effect::RevealChange(loose, index) => {
                    self.diff.reveal(loose, index);
                    self.diff.changed(tx)
                }
                Effect::ReviewTab(summary) => {
                    self.review.show(summary);
                    self.review.changed(tx)
                }
                Effect::Pin(pull, pinned) => self.pin_pull(pull, pinned),
                Effect::InboxRead(why) => self.read_pulls(why),
                Effect::ReviewRefresh => {
                    self.review.refresh();
                    self.review.changed(tx)
                }
                Effect::Read(r, _) if self.preview && self.api.is_none() => {
                    preview::read(&mut self.model, r)
                }
                Effect::Refresh
                    if self.preview
                        && self.api.is_none()
                        && matches!(self.model.page, Page::Board(_)) =>
                {
                    preview::read(&mut self.model, Read::Ticket(Feed::Board))
                }
                Effect::Read(r, look) => self.read(r, look),
                Effect::Refresh => {
                    refreshed = true;
                    self.refresh(true);
                    self.schedule(tx)
                }
                Effect::PeerFolder(cmd) => self.peer_folder(cmd, tx),
                Effect::ReloadPeer(id) => self.peer_all(&id),
                Effect::Reset => {
                    self.detach_relay();
                    self.output = Output::default();
                    self.chat.set(vec![], true);
                    self.diff.clear();
                    while self.interactions.try_recv().is_ok() {}
                    self.switch_review(tx);
                }
                Effect::Fork(id) => {
                    self.post(Write::Fork, &format!("/api/tasks/{id}/fork"), json!({}))
                }
                Effect::Continue(id, to) => self.change_agent(id, to, tx),
                Effect::StartShell if self.model.page.peer().is_some() => self.connect_relay(),
                Effect::StartShell => self.launch_existing(),
                Effect::OpenShell => self.open_shell(),
                Effect::Scheme => tx.set_color_scheme(self.model.scheme),
                Effect::Submit if self.model.form.sheet == Sheet::Clear => {
                    self.agent_line(Some("/clear"), tx)
                }
                Effect::Submit if self.model.form.sheet == Sheet::Peer => self.ask_peer(tx),
                Effect::Submit
                    if self.model.form.sheet == Sheet::PickModel && self.model.task().is_some() =>
                {
                    self.start_model_switch(self.model.picked_model(), tx)
                }
                Effect::Submit if self.model.form.sheet == Sheet::Task => self.submit_task(tx),
                Effect::Submit => self.submit(),
                Effect::CommitAndPush => self.commit(true),
                Effect::Push => self.push(),
                Effect::Save => {
                    self.save_file(self.model.work.doc.filename.clone());
                }
                Effect::PreviewImages(start) => self.preview_images(start),
                Effect::Pick(picker) => composer::show(&self.model, picker, tx),
                Effect::Send if matches!(self.model.page, Page::Task(_) | Page::RemoteTask(..)) => {
                    self.agent_line(None, tx)
                }
                Effect::Stop if matches!(self.model.page, Page::Task(_) | Page::RemoteTask(..)) => {
                    self.interrupt_agent()
                }
                Effect::ChatReply(side, key, reply) => self.chat_reply(side, key, reply),
                Effect::Choose(_) | Effect::Send | Effect::Stop => self.command(effect),
            }
        }
        if refresh_task_link {
            self.sync_task_link(tx);
        }
        self.release_hidden_prompt();
        if changing_tab {
            tx.scroll_to_instant("models", 0., 0.);
            tx.focus_when_shown("model-search", false);
        } else if self.model.form.start() && choosing != self.model.form.chooser.open {
            tx.focus_when_shown(
                if choosing {
                    "start-field"
                } else {
                    "model-search"
                },
                false,
            );
        }
        if picker_changed {
            self.advance_model(tx.clock(), false, tx);
            self.refresh_choices(tx.clock(), true, tx);
        }
        if self.model.form.sheet != Sheet::Voice && was_voice && !self.voice.listening() {
            self.cancel_voice()
        }
        if !self.voice.matches_page(&self.model.page) {
            self.cancel_voice();
            self.sync_menu();
        }
        if followups_changed && !self.model.prefs.voice_followups {
            self.voice_tasks.disable_followups();
            self.follow_up(tx);
        }
        if speaker_changed && let Some(call) = &self.call {
            call.quiet(self.model.prefs.quiet_voice);
        }
        if desktop_changed {
            self.end_call();
            #[cfg(target_os = "macos")]
            if !self.preview && self.model.prefs.voice_other_apps {
                cascade_media::control::trusted(true);
            }
        }
        if self.model.prefs.disable_voice_pictures
            && let Some(call) = self.call.as_mut()
        {
            call.revoke();
        }
        #[cfg(target_os = "macos")]
        if refresh_privacy && self.model.in_settings(Section::Voice) {
            self.refresh_voice_permissions();
        }
        if self.model.form.sheet != Sheet::Closed {
            if self.voice.listening() {
                self.cancel_voice();
                self.sync_menu();
            }
            self.mute_call(true);
        }
        if self.viewer.is_some()
            && (close_view || selecting || self.model.form.sheet != Sheet::Closed)
        {
            self.close_viewer()
        }
        if selecting {
            self.open_agent_device(tx)
        }
        if self.model.form.sheet != Sheet::Documents {
            self.quit_after_save = false
        }
        if share {
            self.invalidate_page_sharing();
        }
        if share || pages && self.model.prefs.share_pages {
            self.report_host()
        }
        if sleep_changed {
            self.follow_host();
        }
        if was_remote != self.model.in_settings(Section::Remote) {
            if was_remote {
                self.leave_remote();
                tx.cancel_wake(wakes::PAIRING);
            }
            self.follow_discovery();
        }
        // Pause recurring page reads behind sheets. Resume with a look only
        // when the last sheet closes, unless navigation already refreshed.
        if covered != (self.model.form.sheet != Sheet::Closed) && !refreshed {
            if self.watching() {
                self.refresh(true)
            }
            self.schedule(tx)
        }
        if self.resources_active() != was_monitoring {
            self.attend_resources(tx);
        }
        if selecting {
            self.read_agent_status();
        }
        if selecting
            && let Some(a) = self.model.library.activity.get_mut(&self.model.page)
            && a.status == sidebar::Status::Done
        {
            a.set(sidebar::Status::Idle, sidebar::now());
            self.report_host();
        }
        self.sync_pane(tx);
        self.schedule_file_filter(tx);
        self.sync_icons();
        self.schedule_latest(tx);
        #[cfg(target_os = "macos")]
        self.schedule_sleep(tx);
        self.sync_menu();
        // The native outline animates structural changes. Keep typing, navigation,
        // resizing and data reads instantaneous.
        if switch {
            tx.animated();
            tx.motion(rune::tok::motion::SNAPPY);
        } else if moving_rows {
            tx.animated();
            tx.motion_curve(rune::Curve::tween(0.25, rune::Easing::EASE_IN_OUT));
        } else if moving_thumb {
            tx.animated();
            tx.motion(rune::Spring::new(0.22, 0.));
        } else {
            tx.instant()
        }
    }
    pub fn absolute(&self, relative: &str) -> String {
        std::path::Path::new(self.model.folder())
            .join(relative)
            .to_string_lossy()
            .into_owned()
    }
    pub fn reload(&mut self, look: bool) {
        for kind in [
            Read::Config,
            Read::Tasks,
            Read::Chats,
            Read::Profile,
            Read::Upstreams,
        ] {
            self.read(kind, false)
        }
        if self.model.page != Page::Dashboard {
            self.read(Read::Dashboard, false)
        }
        if self.tray.is_some() {
            self.read(Read::Tray, false)
        }
        self.refresh(look)
    }
    pub fn refresh(&mut self, look: bool) {
        if look && self.model.page == Page::Dashboard && self.watching() {
            self.read(Read::Usage, false)
        }
        match self.model.page {
            Page::Dashboard => {
                self.read(Read::Dashboard, look && self.watching());
                self.read_tickets(if look { Reason::Look } else { Reason::Echo });
            }
            Page::Board(_) | Page::Tickets => {
                self.read_tickets(if look { Reason::Look } else { Reason::Echo })
            }
            Page::Automation => {
                if self.model.automation.catalog.is_null() {
                    self.read(Read::Catalog, false)
                }
                self.read(Read::Automations, false);
                self.read(Read::Forwarders, false);
                if let Some(d) = self
                    .model
                    .automation
                    .draft
                    .as_ref()
                    .filter(|d| d.runs.is_some())
                {
                    self.read(Read::RunHistory(d.key.clone()), false);
                } else {
                    self.read(Read::Runs, false)
                }
            }
            Page::Pulls | Page::Review(_) => {
                self.read_pulls(if look { Reason::Look } else { Reason::Echo })
            }
            _ => {
                self.warm_ide();
                if !self.model.work.terminal {
                    self.read(Read::Thread, false)
                }
                let panel = self.model.active_panel();
                if !self.model.folder().is_empty()
                    && !self.model.inspector_hidden()
                    && self.model.panel_visible()
                    && panel != Panel::Editor
                {
                    self.read(panel.read(), false)
                }
            }
        }
    }
    pub fn event(&mut self, e: Value, tx: &mut Tx) -> bool {
        let reminder = self.voice_event(&e, tx);
        if reminder {
            self.follow_up(tx);
        }
        if self.resources_active()
            && matches!(
                field(&e, "type"),
                "sync" | "jira-sync" | "activity" | "config" | "reload"
            )
        {
            self.read(Read::Database, false)
        }
        if self.readiness_event(&e, tx) {
            return true;
        }
        // Echoes must never start another upstream sync.
        match field(&e, "type") {
            "sync" if e["scope"] == "github-profile" => self.read(Read::Profile, false),
            "sync"
                if e["scope"] == "tickets"
                    && matches!(self.model.page, Page::Tickets | Page::Dashboard) =>
            {
                self.read_tickets(Reason::Echo)
            }
            "jira-sync" if matches!(&self.model.page,Page::Board(id) if e["id"]==format!("board:{id}")) => {
                self.read_tickets(Reason::Echo)
            }
            "sync" if e["scope"] == "usage" => self.read(Read::Usage, false),
            "sync" if e["scope"].is_null() || e["scope"] == "prs" => {
                self.read(Read::Dashboard, false);
                self.read_pulls(Reason::Echo);
                if self.tray.is_some() || self.model.form.sheet == Sheet::Tray {
                    self.read(Read::Tray, false)
                }
            }
            "remote-host" => self.read(Read::Remote, false),
            "remote-pairing" if self.model.settings.pairing.is_some() => {
                self.read(Read::Pairing, false)
            }
            "remote-clients" if self.model.in_settings(Section::Remote) => {
                self.read(Read::Clients, false)
            }
            "remote" if e["relayed"]["type"] == "session-command-done" => {
                return self.command_event(&e, tx);
            }
            "remote" => self.peer_event(&e),
            "remote-command" if !field(&e, "key").is_empty() => {
                self.incoming(e);
                #[cfg(target_os = "macos")]
                self.expire_shared_frames(tx);
            }
            "remote-peer" => {
                let mut peers = self.model.settings.peers.clone();
                if let Some(peer) = peers
                    .as_array_mut()
                    .and_then(|rows| rows.iter_mut().find(|p| p["id"] == e["peer"]))
                {
                    peer["reach"] = e["reach"].clone();
                    self.peers_received(peers, tx);
                }
                self.read(Read::Peers, false)
            }
            "remote-peers" => self.read(Read::Peers, false),
            "reviews" => self.read(Read::Tray, false),
            "terminal-open-url" => {
                let url = field(&e, "url");
                if !field(&e, "runId").is_empty()
                    && (url.starts_with("https://") || url.starts_with("http://"))
                    && let Some((page, _)) = self
                        .shells
                        .iter()
                        .find(|(_, sh)| sh.run == field(&e, "runId") && sh.ended.is_none())
                {
                    if self.model.page == *page && self.model.form.sheet == Sheet::Closed {
                        self.act(Action::Web(browser::Command::Link(url.into())), tx);
                    } else if self.model.prefs.external_links || !cfg!(target_os = "macos") {
                        let _ = tx.open_url(url);
                    } else {
                        // Nobody clicked it: it waits in its session's panel.
                        let page = page.clone();
                        self.model.browser.add_waiting(page, url.into());
                    }
                    return true;
                }
            }
            "agent-session"
            | "agent-permission"
            | "agent-permission-done"
            | "agent-turn-start"
            | "agent-turn-done" => {
                self.hook(&e);
                if e["type"] == "agent-turn-done"
                    && !field(&e, "runId").is_empty()
                    && self
                        .shells
                        .get(&self.model.page)
                        .is_some_and(|sh| sh.run == e["runId"])
                {
                    self.read_agent_status();
                }
                self.report_host();
                self.schedule_latest(tx);
                return true;
            }
            "automation-launch" => self.scheduled(e),
            "tasks" => self.read(Read::Tasks, false),
            "chat-thread" if matches!(&self.model.page,Page::Chat(id) if e["threadId"]==*id) => {
                self.read(Read::Thread, false)
            }
            "chat-thread"
                if self
                    .pane
                    .thread
                    .as_ref()
                    .is_some_and(|id| e["threadId"] == *id) =>
            {
                self.read(Read::PaneDetail, false)
            }
            "chat-shell" => {
                self.model
                    .library
                    .wanted
                    .insert(Page::Chat(field(&e["shell"], "id").into()));
                self.read(Read::Chats, false);
            }
            "chat-removed" => self.read(Read::Chats, false),
            "config" => self.read(Read::Config, false),
            "activity" => {
                if let Some(notice) = self.model.settings.desktop.activity(
                    &e["event"],
                    self.model.prefs.desktop.activity && !(self.focused && self.visible),
                ) {
                    self.deliver(vec![notice], false);
                }
                if self.model.in_settings(Section::Activity) {
                    self.read(Read::Logs, false)
                }
            }
            "automations" if self.model.page == Page::Automation => self.refresh(false),
            "reload" => self.reload(false),
            _ => {}
        }
        reminder
    }
    fn set_chat_model(&mut self, preset: &menu::Preset) {
        if let Some(thread) = self.model.thread() {
            let mut selection = thread["modelSelection"].clone();
            preset.update_chat(&mut selection);
            self.dispatch(Write::UpdateChat,json!({"type":"thread.meta.update","threadId":thread["id"],"modelSelection":selection}))
        }
    }
    fn push(&mut self) {
        self.post(
            Write::Push,
            "/api/git/push",
            json!({"path":self.model.folder()}),
        )
    }
    fn commit(&mut self, push: bool) {
        let f = &self.model.form;
        if self
            .model
            .requests
            .pending
            .contains_key(&Read::CommitStatus)
        {
            return;
        }
        let message = f.name.text.trim();
        self.post(Write::Commit(push),"/api/git/commit",json!({
            "path":self.model.folder(),"message":if message.is_empty(){"Update working changes"}else{message},
            "includeUntracked":f.include_untracked
        }))
    }
    fn submit(&mut self) {
        let f = &self.model.form;
        if f.chooser.open {
            return;
        }
        let name = f.name.text.trim();
        if !f.complete() {
            self.model.error = "Complete the required fields first.".into();
            return;
        }
        match f.sheet {
            Sheet::RemoveProject=>{
                let id=&f.project;
                if self.model.library.projects.iter().any(|p|p.info.id==*id && p.info.name==f.name.text)
                    && !self.model.requests.pending.contains_key(&Read::Tasks)
                    && !self.model.library.tasks.iter().any(|t|t.project_id==*id){
                    self.post(Write::DeleteProject(id.clone()),&format!("/api/projects/{id}?requireEmpty=true"),Value::Null)
                }else{self.model.error="The project changed. Review the project and its sessions again.".into()}
            },
            Sheet::RemoveTask=>if let Some(preview)=&f.removal{
                self.post(Write::CheckRemoval,&format!("/api/tasks/{}/removal?check=1",preview.plan.id),Value::Null)
            },
            Sheet::Rename=>match &f.target{
                Some(Page::RemoteTask(p,id)) if self.model.online(p)&&self.model.remote_task(p,id).is_some()=>self.post(Write::RenameRemote(p.clone()),&format!("/api/remote/peers/{p}/session-command"),json!({"op":"rename","task":id,"args":{"name":name}})),
                Some(Page::Task(id))=>self.post(Write::RenameTask,&format!("/api/tasks/{id}"),json!({"name":name})),
                Some(Page::Chat(id))=>self.dispatch(Write::UpdateChat,json!({"type":"thread.meta.update","threadId":id,"title":name})),
                _=>{}
            },
            Sheet::DeleteChat=>if let Some(Page::Chat(id))=&f.target{
                self.dispatch(Write::DeleteChat(id.clone()),json!({"type":"thread.delete","threadId":id}))
            },
            Sheet::Project if f.peer.is_some()=>{}
            Sheet::Project => {
                if self.model.requests.pending.keys().any(|r|matches!(r,Read::Setup(..))){return}
                let path=f.folder();
                if !f.create_folder && f.detected_path!=path {
                    self.read(Read::Detect(path,true),false);
                    return
                }
                let mut body=f.project_fields();
                body["ideCmd"]=json!(f.command.text.trim());
                if f.editing {
                    body["forwardWebhooks"]=json!(f.forward_webhooks);
                    body["boardEnabled"]=json!(f.board_enabled);
                    body["issuesEnabled"]=json!(f.issues_enabled);
                    body["ideTarget"]=json!(f.ide_target.text.trim());
                    body["worktreeSetup"]=json!(f.worktree_setup.text);
                    body["worktreeInclude"]=json!(f.worktree_include.text);
                    self.post(Write::EditProject,&format!("/api/projects/{}",f.project),body)
                }else{self.post(Write::Project,"/api/projects",body)}
            }
            Sheet::Chat => {
                let id=uuid::Uuid::new_v4().to_string();
                let folder=self.model.library.projects.iter().find(|p|p.info.id==f.project).map(|p|p.info.workspace.as_str());
                let mut selection=json!({"provider":f.agent.provider(),"model":f.model.text.trim()});
                if let Some(pick)=self.model.start_selection(f.agent){pick.update_chat(&mut selection);}
                self.dispatch(Write::Chat(id.clone()),json!({
                    "type":"thread.create","threadId":id,"projectId":if folder.is_some(){&f.project}else{"cascade-standalone"},
                    "title":"New thread","modelSelection":selection,
                    "runtimeMode":"approval-required","interactionMode":"default","envMode":"local",
                    "branch":null,"worktreePath":null,"workingDirectory":folder
                }))
            }
            Sheet::PickModel => {
                self.set_chat_model(&self.model.picked_model())
            }
            Sheet::Commit => self.commit(false),
            Sheet::Discard => self.post(Write::Discard,"/api/git/discard",json!({
                "path":self.model.folder(),"selection":f.preview["selection"],"revision":f.preview["revision"],"mode":"apply"
            })),
            Sheet::Settings => {
                let draft=&self.model.settings.draft;
                if let Some(error)=draft.error(){self.model.error=error.into();return}
                if self.model.settings.loaded && draft.dirty(){
                    let patch=draft.patch();
                    if self.preview {self.model.settings.draft.saved(&patch)}
                    else {self.post(Write::Config(patch.clone()),"/api/config",patch)}
                }
            },
            Sheet::Task|Sheet::Welcome|Sheet::Clear|Sheet::Documents|Sheet::Product|Sheet::Voice|Sheet::Peer|Sheet::Closed|Sheet::Search|Sheet::Tray|Sheet::Account => {}
        }
    }
    fn command(&mut self, effect: Effect) {
        let Some(thread) = self.model.thread() else {
            return;
        };
        let id = field(thread, "id").to_string();
        let (kind, mut cmd) = match effect {
            Effect::Choose(choice) => (
                Write::UpdateChat,
                match choice {
                    Choice::Plan(plan) => {
                        json!({"type":"thread.interaction-mode.set","interactionMode":if plan{"plan"}else{"default"}})
                    }
                    Choice::FullAccess(full) => {
                        json!({"type":"thread.runtime-mode.set","runtimeMode":if full{"full-access"}else{"approval-required"}})
                    }
                },
            ),
            Effect::Send => {
                let draft = &self.model.work.draft.text;
                if (draft.trim().is_empty() && self.model.images().is_empty())
                    || self.model.work.approval.is_some()
                {
                    return;
                }
                (Write::Send(id.clone(), draft.clone()), turn(thread, draft))
            }
            Effect::Stop => (
                Write::Answer(id.clone()),
                json!({"type":"thread.turn.interrupt","requestedBy":"user"}),
            ),
            _ => return,
        };
        cmd["threadId"] = json!(id);
        if matches!(kind, Write::Send(..)) && !self.model.images().is_empty() {
            self.send_with_images(cmd)
        } else {
            self.dispatch(kind, cmd)
        }
    }
    /// Rune only needs a frame when this reply changes visible state.
    pub fn reply(&mut self, target: Target, result: Result<Value, String>, tx: &mut Tx) -> bool {
        let result = match target {
            Target::Reported(cleanup) => {
                if result.is_ok_and(|v| v["ok"] == true) {
                    self.issue(api::Request {
                        target: Target::Prune(cleanup),
                        path: String::new(),
                        method: "",
                        body: Value::Null,
                    });
                }
                return false;
            }
            Target::Completions(query) => {
                self.complete_input(*query, result);
                return false;
            }
            Target::Spoken(clip) => return self.transcribed(clip.tag, result, tx),
            Target::InputWork(_)
            | Target::Prune(_)
            | Target::Preferences(_)
            | Target::CheckImages(..) => return false,
            Target::TaskPage(id) => return self.task_link_reply(id, result, tx),
            Target::Suggestions(place, id) => return self.suggestions_reply(place, id, result),
            Target::Product(id) => {
                let active = self.product.active();
                let mut changed = self.product_reply(id, result, tx);
                if active && !self.product.active() {
                    changed |= self.voice_run_ended();
                    self.follow_up(tx);
                }
                self.sync_menu();
                return changed;
            }
            #[cfg(target_os = "macos")]
            Target::Video(_) => return false, // Delivered directly through the frame mailbox.
            Target::Frame(r) => {
                let frame = result.and_then(|v| r.decode(v));
                return self.frame_ready(r, frame, tx);
            }
            Target::VoiceWake(id) => return self.wake_reply(id, result, tx),
            Target::Voice(a) => return self.voice_reply(a, result, tx),
            Target::ScreenAnswer(id) => return self.screen_answer(id, result, tx.clock()),
            Target::Call(id) => return self.call_answer(id, result),
            Target::Hangup => return false,
            Target::Search(a, _) => return self.reply(Target::Read(Read::Search, a), result, tx),
            Target::Read(r, attempt) => {
                if !self.model.requests.complete(&r, attempt) {
                    return false;
                }
                if matches!(r, Read::AgentStatus(_) | Read::LogCategories) && result.is_err() {
                    return false;
                }
                if matches!(r, Read::Relay(_)) && result.is_err() {
                    self.detach_relay()
                }
                if matches!(r, Read::History | Read::OlderHistory) {
                    self.history_received(r, result, tx);
                    return true;
                }
                if let Read::Conversation(task, cli, _, handoff) = r {
                    // An answer that did not come is no reason to drop a conversation.
                    let exists = result.map_or(true, |v| v["exists"] != false);
                    self.conversation_checked(&task, &cli, handoff, exists);
                    tx.instant();
                    return true;
                }
                if matches!(r, Read::Upstreams | Read::Warmup(_)) {
                    self.readiness_received(&r, result);
                    tx.instant();
                    return true;
                }
                if let Read::Peer(id, part) = r {
                    self.peer_received(id, part, result, tx);
                    tx.instant();
                    return true;
                }
                if r == Read::Database {
                    let read =
                        result.and_then(|v| self.loaded(r, v, tx).map_err(|e| e.to_string()));
                    self.database_received(read.err(), tx);
                    tx.instant();
                    return true;
                }
                let refresh_logs = r == Read::Logs
                    && std::mem::take(&mut self.model.settings.activity.pending_refresh);
                let again = r == Read::Thread && std::mem::take(&mut self.model.work.again);
                // A transcript poll normally returns only a revision. Complete the
                // attempt and honor queued reads without waking the renderer.
                let unchanged = r == Read::Thread
                    && matches!(self.model.page, Page::Task(_) | Page::RemoteTask(..))
                    && result.as_ref().is_ok_and(|v| v["snapshot"].is_null());
                let report = matches!(r, Read::Tasks | Read::Remote | Read::Latest);
                let files = r == Read::Files;
                let result = result.and_then(|v| self.loaded(r, v, tx).map_err(|e| e.to_string()));
                if files {
                    // The tree says so itself, with Retry. A file opened outside
                    // a checkout has no listing, and that is not an error.
                    self.model.work.files_failed = result.is_err();
                }
                let result = if files { Ok(()) } else { result };
                if report && result.is_ok() {
                    self.report_host()
                }
                if refresh_logs && self.model.in_settings(Section::Activity) {
                    self.read(Read::Logs, false);
                }
                if again {
                    self.read(Read::Thread, false)
                }
                if unchanged && result.is_ok() {
                    return false;
                }
                result
            }
            Target::Scheduled { launch, id, prompt } => {
                self.launch_schedule(launch, id, prompt, result);
                return true;
            }
            Target::HostModels(request) => {
                self.control_models(*request, result, tx);
                return true;
            }
            Target::Incoming(event) => {
                self.incoming_result(event, result, tx);
                return true;
            }
            Target::PeerCommand(a) => {
                self.command_accepted(a, result, tx);
                tx.instant();
                return true;
            }
            Target::HostStatus => {
                self.host.in_flight = false;
                if result.is_err() {
                    self.host.last = Value::Null
                }
                if std::mem::take(&mut self.host.dirty) {
                    self.report_host()
                }
                if result.is_ok() {
                    return false;
                }
                result.map(|_| ())
            }
            Target::HostDaemon => {
                if result.is_ok() {
                    return false;
                }
                self.host.daemon = None;
                result.map(|_| ())
            }
            Target::Hook if result.is_ok() => return false,
            Target::Hook => result.map(|_| ()),
            Target::Inbox(window, id) => {
                let result = result.and_then(|v| {
                    serde_json::from_value::<pulls::Listing>(v)
                        .map(pulls::Listing::indexed)
                        .map_err(|e| e.to_string())
                });
                return self.inbox_received(window, id, result);
            }
            Target::Pin(pin) => return self.pin_received(pin, result),
            Target::ReviewChange(visit, change) => {
                return self.review_changed(visit, change, result, tx);
            }
            Target::ReviewAgent {
                visit,
                id,
                prompt,
                launch,
            } => {
                self.review_agent_received(visit, id, prompt, launch, result, tx);
                return true;
            }
            Target::Review(visit, target) => {
                if self.visit != Some(visit) {
                    return false;
                }
                self.review_reply(visit, target, result, tx);
                return true;
            }
            Target::Write(w) => {
                self.model.requests.busy = false;
                if matches!(w, Write::Remove(..)) {
                    self.removal_done(result.as_ref().err().cloned())
                }
                if result.is_err() {
                    match &w {
                        Write::Board(project, Some(key))
                            if self.model.page == Page::Board(project.clone()) =>
                        {
                            self.model.tickets.board.reject(key)
                        }
                        Write::DeleteProject(_) => {
                            self.model.form.checked_project = false;
                            self.read(Read::Tasks, false)
                        }
                        Write::Save(path, stamp) => {
                            self.model.work.saved(path, *stamp, None);
                            self.model.work.saves.clear();
                        }
                        Write::Continue(id, true) => self.restore_agent(id, tx),
                        Write::CheckRemoval | Write::Remove(..) => {
                            self.model.form.removal = None;
                            self.read(Read::Tasks, false);
                            self.read(Read::Chats, false);
                        }
                        _ => {}
                    }
                }
                result.and_then(|v| self.written(w, v, tx).map_err(|e| e.to_string()))
            }
        };
        if let Err(error) = result {
            self.model.error = error
        }
        self.sync_pane(tx);
        self.schedule_file_filter(tx);
        self.sync_icons();
        self.schedule_latest(tx);
        #[cfg(target_os = "macos")]
        self.schedule_sleep(tx);
        self.sync_menu();
        tx.instant();
        true
    }
    fn loaded(&mut self, r: Read, mut v: Value, tx: &mut Tx) -> serde_json::Result<()> {
        let m = &mut self.model;
        match r {
            Read::Ticket(feed) => {
                m.tickets.reduce(feed, v);
                if feed == Feed::Site
                    && matches!(m.page, Page::Tickets | Page::Dashboard)
                    && m.tickets.site.as_ref().is_some_and(|s| !s.is_empty())
                    && self.watching()
                {
                    self.ticket(Feed::Jira, Reason::Look)
                }
            }
            Read::Tray => {
                // Keep only pending rows, releasing the full tray snapshot's allocation.
                let mut reviews: Vec<Value> = serde_json::from_value(v)?;
                reviews.retain(tray::pending);
                reviews.shrink_to_fit();
                let notices = m.settings.desktop.reviews(&reviews);
                m.library.reviews = reviews;
                self.deliver(notices, true);
                self.update_tray()
            }
            Read::Usage => {
                m.library.usage = v;
                self.update_tray()
            }
            Read::Dashboard => {
                m.library.projects = serde_json::from_value(v)?;
            }
            Read::Search => {
                if m.form.sheet == Sheet::Search {
                    for (i, v) in list(&v["hits"]).iter().enumerate() {
                        let id = field(v, "id").to_owned();
                        let page = match field(v, "kind") {
                            "session" => Page::Task(id),
                            "chat" => Page::Chat(id),
                            _ => continue,
                        };
                        m.form
                            .hits
                            .entry(page)
                            .or_insert_with(|| (i, field(v, "snippet").into()));
                    }
                }
            }
            Read::Removal(id) => {
                let preview: lifecycle::Preview = serde_json::from_value(v)?;
                if m.form.sheet == Sheet::RemoveTask
                    && preview.plan.id == id
                    && m.form.target == Some(Page::Task(id))
                {
                    m.form.removal = Some(Box::new(preview))
                }
            }
            Read::EditorTarget(id) => {
                if m.task().is_some_and(|t| t.id == id) {
                    self.open_editor(field(&v, "path").to_owned())
                }
            }
            Read::SuggestName(id, previous, save) => {
                let name = field(&v, "name").trim();
                let page = Page::Task(id.clone());
                if !name.is_empty() && !m.requests.busy {
                    if save
                        && m.form.sheet == Sheet::Closed
                        && m.page == page
                        && m.task().is_some_and(|t| t.name == previous)
                    {
                        self.post(
                            Write::RenameTask,
                            &format!("/api/tasks/{id}"),
                            json!({"name":name}),
                        )
                    } else if !save
                        && m.form.sheet == Sheet::Rename
                        && m.form.target.as_ref() == Some(&page)
                        && m.form.name.text == previous
                    {
                        m.form.name = TextEdit::new(name)
                    }
                }
            }
            Read::Launch(id, cli) => {
                if m.task().is_some_and(|t| t.id == id && t.cli == cli) && !m.requests.busy {
                    self.launch_with(v["prompt"].as_str().map(Into::into));
                }
            }
            Read::Latest => m.library.receive_latest(&v),
            Read::Tasks => {
                m.library.tasks = serde_json::from_value(v)?;
                m.refresh_chat_tabs();
                if m.form.sheet == Sheet::RemoveProject {
                    m.form.checked_project = true
                }
                self.web_views.prune(
                    &mut m.browser,
                    |p| !matches!(p,Page::Task(id) if !m.library.tasks.iter().any(|t|t.id==*id)),
                );
                m.library.wanted.extend(
                    m.library
                        .tasks
                        .iter()
                        .filter(|t| !t.cli.is_empty() && !t.worktree.is_empty())
                        .map(|t| Page::Task(t.id.clone())),
                );
            }
            Read::Chats => {
                m.library.chats = serde_json::from_value(v)?;
                m.refresh_chat_tabs();
                self.web_views.prune(
                    &mut m.browser,
                    |p| !matches!(p,Page::Chat(id) if !m.library.chats.iter().any(|c|c["id"]==*id)),
                );
                m.library.sync_chat_activity(sidebar::now());
                m.library.wanted.extend(
                    m.library
                        .chats
                        .iter()
                        .map(|c| Page::Chat(field(c, "id").into()))
                        .filter(|key| !m.library.activity.contains_key(key)),
                );
                if let Some((id, prompt)) = self.created.take() {
                    if !m.library.chats.iter().any(|c| c["id"] == id) {
                        m.drafts.insert(Page::Chat(id), TextEdit::new(prompt));
                        m.error = "The new chat is not in the list yet. Refresh to open it.".into();
                        return Ok(());
                    }
                    self.act(Action::Select(Page::Chat(id.clone())), tx);
                    if self.model.page == Page::Chat(id)
                        && (!prompt.is_empty() || !self.model.images().is_empty())
                    {
                        self.model.work.draft = TextEdit::new(prompt);
                        self.act(Action::Send, tx)
                    }
                }
            }
            Read::Profile => {
                m.library.account = v["profile"]["name"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .unwrap_or(field(&v["profile"], "login"))
                    .into()
            }
            Read::Catalog => m.automation.catalog = v,
            Read::Samples => {
                if let Some(d) = m.automation.draft.as_mut() {
                    d.samples = Some(v)
                }
            }
            Read::Automations => m.library.automations = serde_json::from_value(v)?,
            Read::LogCategories => m
                .settings
                .activity
                .set_categories(serde_json::from_value(v)?),
            Read::Logs => {
                m.library.logs = serde_json::from_value::<Vec<Value>>(v)?
                    .into_iter()
                    .take(settings::activity::LIMIT)
                    .map(settings::activity::Entry::new)
                    .collect();
                m.settings.activity.loaded = true;
            }
            Read::RunHistory(id) => {
                if let Some(d) = m.automation.draft.as_mut().filter(|d| d.key == id)
                    && let Some(runs) = d.runs.as_mut()
                {
                    runs.replace(&id, serde_json::from_value(v)?);
                    if let Some(trace) = d.result.as_mut()
                        && matches!(field(trace, "status"), "running" | "launching")
                        && let Some(update) = runs
                            .items
                            .iter()
                            .find(|r| r["eventKey"] == trace["eventKey"])
                    {
                        *trace = update.clone();
                    }
                }
            }
            Read::Runs => {
                m.library.runs = serde_json::from_value(v)?;
                if let Some(trace) = m.automation.draft.as_mut().and_then(|d| d.result.as_mut())
                    && matches!(field(trace, "status"), "running" | "launching")
                    && let Some(updated) = m.library.runs.iter().find(|r| {
                        r["eventKey"] == trace["eventKey"]
                            && r["automationId"] == trace["automationId"]
                    })
                {
                    *trace = updated.clone()
                }
            }
            Read::Database => {
                // /api/db also returns configuration, which can include credentials.
                let projects: Vec<_> = list(&v["projects"])
                    .iter()
                    .map(|p| json!({"id":p["id"],"name":p["name"],"repo":p["repo"]}))
                    .collect();
                m.settings.database = json!({"counts":v["counts"],"projects":projects,"snapshots":v["snapshots"],"jiraSnapshots":v["jiraSnapshots"],"ghStats":v["ghStats"]});
            }
            Read::Sounds => m.settings.desktop.sounds = v,
            Read::Tools => m.settings.tools = v,
            Read::Forwarders => m.settings.forwarders = v,
            Read::Worktrees => {
                m.settings.worktrees = v;
                m.settings.sizes = Value::Null;
                m.requests.pending.remove(&Read::Sizes);
                if m.in_settings(Section::Worktrees) {
                    self.read(Read::Sizes, false)
                }
            }
            Read::Sizes => m.settings.sizes = v,
            Read::Relay(side) => self.relay_received(side, v),
            Read::Peer(..) => unreachable!(),
            Read::Peers => self.peers_received(v, tx),
            Read::Hooks => m.settings.hooks = v,
            Read::Pairing => {
                if v["open"] != true {
                    m.settings.pairing = None
                } else if let Some(pairing) = &mut m.settings.pairing {
                    pairing.attempts = v["attemptsLeft"].as_u64();
                    if let Some(seconds) = v["seconds"].as_u64() {
                        pairing.expires = pairing.expires.min(tx.clock() + seconds as f64);
                        pairing.tick(tx.clock(), tx);
                    }
                }
            }
            Read::Remote => {
                let was_enabled = m.settings.remote["enabled"] == true;
                m.settings.remote = v;
                if m.settings.remote["enabled"] != true {
                    m.settings.pairing = None;
                    m.settings.page_control = false;
                    if was_enabled {
                        self.retire_inputs(tx);
                    }
                    self.invalidate_page_sharing();
                }
                self.follow_host();
            }
            Read::Clients => m.settings.clients = v,
            Read::Config => {
                m.settings.draft.receive(&v);
                m.settings.loaded = true;
                m.interval = field(&v, "poll_interval")
                    .parse::<u64>()
                    .unwrap_or(60)
                    .clamp(15, 86400);
                self.schedule(tx)
            }
            Read::CommitStatus => {
                m.form.preview = json!({"branch":v["branch"],"ahead":v["ahead"],"behind":v["behind"],
                    "tracked":!field(&v,"diff").is_empty(),"untracked":list(&v["untracked"]).len()})
            }
            Read::Setup(path, rel, original) => {
                let f = &mut m.form;
                if f.sheet == Sheet::Project
                    && f.editing
                    && f.folder() == path
                    && f.worktree_setup.text == original
                {
                    let prefix = if v["executable"] == true { "" } else { "sh " };
                    let script = if rel
                        .chars()
                        .all(|c| c.is_alphanumeric() || "._-/".contains(c))
                    {
                        format!("./{rel}")
                    } else {
                        format!("'./{}'", rel.replace(char::from(39), r"'\''"))
                    };
                    f.worktree_setup = editor(format!("{prefix}{script}"));
                    m.error = if v["tracked"] == false {
                        trf("%@ is untracked. Commit it or include it under Copy ignored files.", &[&rel])
                    } else {
                        String::new()
                    };
                }
            }
            Read::Detect(path, save) => {
                if m.form.sheet != Sheet::Project
                    || m.form.peer.is_some()
                    || path != m.form.folder()
                    || m.form.create_folder
                {
                    return Ok(());
                }
                let f = &mut m.form;
                f.apply_detection(path, save, &v);
                if save && f.complete() {
                    self.submit()
                }
            }
            Read::Branches | Read::FetchBranches => {
                if r == Read::FetchBranches {
                    if v["fetched"] != true || !v["references"]["branches"].is_array() {
                        return Ok(());
                    }
                    // A local read started before the fetch can finish after it.
                    m.requests.pending.remove(&Read::Branches);
                    v = v["references"].take();
                }
                let branches = list(&v["branches"]);
                m.form.remote_branches = branches
                    .iter()
                    .filter(|b| b["remote"] == true)
                    .map(|b| field(b, "name").to_owned())
                    .collect();
                m.form.checkouts = list(&v["worktrees"])
                    .iter()
                    .map(|w| (field(w, "branch").to_owned(), field(w, "path").to_owned()))
                    .collect();
                m.form.branches = branches
                    .iter()
                    .map(|b| field(b, "name").to_owned())
                    .collect();
                if m.form.base.text.is_empty() {
                    let base = v["defaultBranch"]
                        .as_str()
                        .filter(|b| !b.is_empty())
                        .or_else(|| {
                            branches
                                .iter()
                                .find(|b| b["current"] == true)
                                .map(|b| field(b, "name"))
                        })
                        .unwrap_or_default();
                    m.form.base = TextEdit::new(base)
                }
            }
            Read::StartModels(agent) => m
                .form
                .set_catalog(agent, serde_json::from_value(v["models"].take())?),
            Read::AgentStatus(mount) => {
                let id = field(&v, "model");
                if !id.is_empty()
                    && self.switching.is_none()
                    && let Some(sh) = self.shells.get_mut(&m.page)
                    && sh.mount == mount
                    && sh.selected_model.is_none()
                {
                    sh.selected_model = Some(
                        menu::Preset::new(m.model_provider(), id).with_effort(field(&v, "effort")),
                    );
                    if m.form.sheet == Sheet::PickModel && m.form.model.text.is_empty() {
                        m.form.model = TextEdit::new(id);
                        m.form.picker_selection = sh.selected_model.clone();
                    }
                }
            }
            Read::PaneModels => self.pane_models(v),
            Read::PaneDetail => self.pane_detail(v, tx),
            Read::PresetModels(provider) => {
                m.settings.catalogs.insert(
                    provider.to_owned(),
                    serde_json::from_value(v["models"].take())?,
                );
            }
            Read::Models if m.form.sheet == Sheet::PickModel && m.task().is_some() => {
                let models = serde_json::from_value(v["models"].take())?;
                self.terminal_models(models, tx)
            }
            Read::Models => {
                m.form.models = serde_json::from_value(v["models"].take())?;
                if m.form.cycle != 0
                    && m.form.sheet == Sheet::PickModel
                    && let Some(thread) = m.thread()
                {
                    let current = menu::Preset::from_chat(&thread["modelSelection"]);
                    let pick = m.cycle_preset(Some(&current));
                    m.form.cycle = 0;
                    if let Some(pick) = pick {
                        self.set_chat_model(&pick);
                    }
                } else if m.form.model.text.is_empty()
                    && let Some(first) = m.form.models.first()
                {
                    m.form.model = TextEdit::new(field(first, "slug"))
                }
            }
            Read::Thread => {
                if matches!(m.page, Page::Task(_) | Page::RemoteTask(..)) {
                    m.work.revision = field(&v, "revision").into();
                    v = v["snapshot"].take()
                }
                if v["thread"].is_object() && self.output.read_value(&v) {
                    if m.page.peer().is_none() {
                        m.library
                            .activity
                            .entry(m.page.clone())
                            .or_default()
                            .read_message(&v["thread"]);
                    }
                    let fresh = m.work.sequence == 0;
                    m.work.sequence = v["snapshotSequence"].as_u64().unwrap_or_default();
                    if matches!(m.page, Page::Chat(_)) {
                        chat_request::Request::refresh(&mut m.work.approval, &v["thread"]);
                    }
                    let working = matches!(
                        field(&v["thread"]["session"], "status"),
                        "running" | "starting" | "connecting"
                    );
                    let finished = m.work.working && !working;
                    m.work.working = working;
                    self.show_chat(fresh);
                    if fresh {
                        tx.scroll_to_bottom_instant("chat")
                    }
                    tx.wake_at(tx.clock());
                    if finished
                        && self.model.page.peer().is_none()
                        && self.model.panel_visible()
                        && self.model.active_panel() == Panel::Changes
                        && !self.model.inspector_hidden()
                    {
                        self.read(Read::Changes, false)
                    }
                }
            }
            Read::Changes => self.show_diff(v, tx),
            Read::History | Read::OlderHistory | Read::Commit | Read::Conversation(..) => {}
            Read::Upstreams | Read::Warmup(_) => {}
            Read::Commands(agent) => {
                if Agent::for_provider(m.model_provider()) == Some(agent) {
                    m.work.commands = Some((agent, serde_json::from_value(v["commands"].take())?));
                }
            }
            Read::Files => {
                m.list_files(documents::outline::Listing::decode(v)?);
            }
            Read::File => {
                let d = &mut m.work.doc;
                if d.dirty() {
                    return Ok(());
                }
                d.load(
                    field(&v, "content"),
                    field(&v, "revision"),
                    v["readOnly"] == true,
                );
            }
        }
        Ok(())
    }
    fn written(&mut self, w: Write, mut v: Value, tx: &mut Tx) -> serde_json::Result<()> {
        match w {
            Write::Pipeline(kind @ (automation::WriteKind::Run | automation::WriteKind::Stop)) => {
                if kind == automation::WriteKind::Run
                    && let Some(d) = self.model.automation.draft.as_mut()
                {
                    d.result = Some(v)
                }
                self.model.requests.pending.remove(&Read::Runs);
                self.read(Read::Runs, false)
            }
            Write::Pipeline(automation::WriteKind::Dry) => {
                if let Some(d) = self.model.automation.draft.as_mut() {
                    d.result = Some(v)
                }
            }
            Write::Pipeline(automation::WriteKind::Resume) => {
                self.model.requests.pending.remove(&Read::Forwarders);
                self.model.settings.forwarders = v;
            }
            Write::Pipeline(kind) => {
                self.model.saved_automation(kind, v);
                self.model.requests.pending.remove(&Read::Automations);
                self.read(Read::Automations, false)
            }
            Write::Manage(op) => self.managed(op, v, tx),
            Write::Upload(upload) => self.uploaded(*upload, v),
            Write::PaneSource(start) => self.create_pane(start, field(&v, "conversationId")),
            Write::PaneCreated(start) => self.created_pane(*start, tx),
            Write::PaneChanged => self.read(Read::Chats, false),
            Write::Send(id, text) => {
                if let Some(d) = self.model.pane_chat_mut().filter(|d| d.id == id) {
                    if d.text.text == text {
                        d.text = TextEdit::default()
                    }
                    self.read(Read::PaneDetail, false)
                }
                let page = Page::Chat(id);
                self.model.images.remove(&page);
                if self
                    .model
                    .drafts
                    .get(&page)
                    .is_some_and(|draft| draft.text == text)
                {
                    self.model.drafts.remove(&page);
                }
                if self.model.page == page {
                    if self.model.work.draft.text == text {
                        self.model.work.draft = TextEdit::default()
                    }
                    self.read(Read::Thread, false)
                }
            }
            Write::Respond(key) => {
                for req in [&mut self.pane.approval, &mut self.model.work.approval]
                    .into_iter()
                    .flatten()
                {
                    if req.key == key {
                        req.submitted = true;
                    }
                }
                if self.pane.thread.as_ref() == Some(&key.thread) {
                    self.read(Read::PaneDetail, false)
                }
                if self.model.page == Page::Chat(key.thread) {
                    self.read(Read::Thread, false)
                }
            }
            Write::Answer(id) => {
                if self.pane.thread.as_ref() == Some(&id) {
                    self.read(Read::PaneDetail, false)
                }
                if self.model.page == Page::Chat(id) {
                    self.read(Read::Thread, false)
                }
            }
            Write::Save(path, stamp) => {
                self.model
                    .work
                    .saved(&path, stamp, Some(field(&v, "revision")));
                self.next_save(tx);
            }
            Write::Board(project, _) => {
                if self.model.page == Page::Board(project) {
                    self.ticket(Feed::Board, Reason::Refresh)
                }
            }
            Write::CheckRemoval => self.check_removal(serde_json::from_value(v)?, tx),
            Write::Remove(plan, next) => self.removed(*plan, next, tx),
            Write::Continue(id, _) => {
                let moved: cascade_backend::Session = serde_json::from_value(v["task"].take())?;
                if moved.id == id {
                    self.continued(moved, tx)
                }
            }
            Write::Fork | Write::Task(_) => {
                let fork = matches!(w, Write::Fork);
                let warning = field(&v, "warning").to_owned();
                let task: cascade_backend::Session =
                    serde_json::from_value(if fork { v["task"].take() } else { v })?;
                let id = task.id.clone();
                self.model.library.tasks.retain(|t| t.id != id);
                self.model.library.tasks.insert(0, task);
                let launch = if let Write::Task(launch) = w {
                    Some(launch)
                } else {
                    None
                };
                let page = Page::Task(id);
                let images = if launch.is_some() {
                    self.model.form.take_start_images()
                } else {
                    Vec::new()
                };
                self.creating = true;
                self.act(Action::Select(page.clone()), tx);
                self.creating = false;
                self.spawn_session(launch.as_deref(), None);
                self.retain_launch_images(&page, images);
                if !warning.is_empty() {
                    self.model.error = warning
                }
            }
            Write::Chat(id) => {
                let images = self.model.form.take_start_images();
                if !images.is_empty() {
                    self.model.images.insert(Page::Chat(id.clone()), images);
                }
                self.created = Some((id, self.model.form.name.text.trim().into()));
                self.model.form = Form::default();
                self.read(Read::Chats, false)
            }
            Write::UpdateChat => {
                self.act(Action::Show(Sheet::Closed), tx);
                self.read(Read::Chats, false)
            }
            Write::DeleteProject(id) => self.project_deleted(id, tx),
            Write::EditProject => {
                self.act(Action::Show(Sheet::Closed), tx);
                self.read(Read::Dashboard, false)
            }
            Write::RenameRemote(id) => {
                self.act(Action::Show(Sheet::Closed), tx);
                self.peer_part(&id, remote::Part::Tasks)
            }
            Write::RenameTask => {
                if self.model.form.sheet == Sheet::Rename {
                    self.act(Action::Show(Sheet::Closed), tx);
                }
                self.read(Read::Tasks, false)
            }
            Write::DeleteChat(id) => {
                self.model
                    .prefs
                    .sidebar
                    .pinned
                    .retain(|p| p.peer.is_some() || p.kind != sidebar::Kind::Chat || p.id != id);
                self.save_preferences();
                let page = Page::Chat(id.clone());
                self.model.library.chats.retain(|c| c["id"] != id);
                self.model.images.remove(&page);
                self.model.library.activity.remove(&page);
                self.model.drafts.remove(&page);
                if self.model.page == page {
                    self.act(Action::Select(Page::Dashboard), tx)
                } else {
                    self.act(Action::Show(Sheet::Closed), tx)
                }
                self.read(Read::Chats, false)
            }
            Write::Project => {
                let id = field(&v, "id").to_owned();
                if let Ok(project) = serde_json::from_value::<Project>(v) {
                    self.model.library.projects.retain(|p| p.info.id != id);
                    self.model.library.projects.push(project);
                }
                self.read(Read::Dashboard, false);
                if self.model.form.parent.is_some() {
                    self.act(Action::Show(Sheet::Closed), tx)
                } else {
                    self.act(Action::Show(Sheet::Task), tx)
                }
                self.act(Action::ChooseProject(id), tx)
            }
            Write::Preview => {
                self.act(Action::Show(Sheet::Discard), tx);
                self.model.form.preview = v;
            }
            Write::Commit(push) => {
                self.model.form.committed = field(&v, "hash").into();
                self.model.form.preview = Value::Null;
                self.read(Read::Changes, false);
                if push {
                    self.push()
                } else {
                    self.read(Read::CommitStatus, false)
                }
            }
            Write::Push | Write::Discard => {
                self.act(Action::Show(Sheet::Closed), tx);
                self.act(Action::Open(Panel::Changes), tx)
            }
            Write::Config(patch) => {
                self.model.settings.draft.saved(&patch);
                if patch.get("automation_forward_webhooks").is_some()
                    && self.model.in_settings(Section::Integrations)
                {
                    self.model.requests.pending.remove(&Read::Forwarders);
                    self.read(Read::Forwarders, false);
                }
                self.read(Read::Config, false)
            }
        }
        Ok(())
    }
    pub fn show_chat(&mut self, fresh: bool) {
        render_chat(&mut self.chat, &self.output, fresh)
    }
}

pub(super) fn render_chat(view: &mut Chat, output: &Output, fresh: bool) {
    view.set(
        output.items(|ms| {
            chrono::DateTime::from_timestamp_millis(ms as i64)
                .map(|t| {
                    t.with_timezone(&chrono::Local)
                        .format("%-I:%M %p")
                        .to_string()
                })
                .unwrap_or_default()
        }),
        fresh,
    );
}

pub(super) fn turn(thread: &Value, draft: &str) -> Value {
    json!({"type":"thread.turn.start","message":{"messageId":uuid::Uuid::new_v4().to_string(),"role":"user","text":draft,"attachments":[]},"modelSelection":thread["modelSelection"],"dispatchMode":"queue","interactionMode":thread["interactionMode"].as_str().unwrap_or("default"),"runtimeMode":thread["runtimeMode"].as_str().unwrap_or("approval-required")})
}

#[test]
fn zoom_routes_to_the_focused_surface_without_changing_other_sizes() {
    use Action::*;
    let mut m = crate::model::Model::new();
    m.page = Page::Task("test".into());
    m.work.hidden = false;
    m.work.terminal = true;
    let editor = m.code_size;
    m.reduce(m.zoom_target(1, None, false));
    assert_eq!(m.prefs.terminal_size(), 14);
    m.work.terminal = false;
    m.reduce(m.zoom_target(1, Some("composer"), false));
    assert_eq!(m.prefs.chat_body(), 15.4);
    assert_eq!(m.code_size, editor);
    m.reduce(m.zoom_target(-1, Some("editor-test.rs"), false));
    assert_eq!(m.code_size, editor - 1);
    m.browse(browser::Command::Link("https://example.org/".into()));
    assert!(matches!(
        m.zoom_target(1, None, true),
        Web(browser::Command::Zoom(1))
    ));
    assert!(matches!(m.zoom_target(1, None, false), ChatZoom(1)));
    m.work.maximized = true;
    assert!(matches!(
        m.zoom_target(0, None, false),
        Web(browser::Command::Zoom(0))
    ));
    m.form.sheet = Sheet::Settings;
    m.settings.section = Section::Terminal;
    assert!(matches!(m.zoom_target(0, None, true), TerminalSize(0)));
    m.settings.section = Section::Editor;
    assert!(matches!(m.zoom_target(0, None, true), Zoom(0)));
    for (delta, body) in [(127, 42.), (-127, 7.), (0, 14.)] {
        m.reduce(ChatZoom(delta));
        assert_eq!(m.prefs.chat_body(), body);
    }
}
