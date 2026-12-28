//! A single call outlives navigation, independently of the one-shot recorder.
//! Callbacks carry the call UUID. A late answer can only stop its own call.
use super::*;
use uuid::Uuid;
#[cfg(target_os = "macos")]
mod desktop;
mod screen;
pub use screen::Sharing;

#[derive(Clone, Copy, PartialEq)]
enum Phase {
    Offering,
    Waiting,
    Connecting,
    Connected,
}

pub struct Call {
    id: Uuid,
    phase: Phase,
    deadline: f64,
    pub muted: bool,
    pub(super) desktop: bool,
    pub caption: String,
    turn: Option<Turn>,
    share: Option<Box<screen::Share>>,
    #[cfg(target_os = "macos")]
    peer: Option<cascade_media::voice::Peer>,
}

struct Turn {
    #[cfg(target_os = "macos")]
    desktop: Option<desktop::Desktop>,
    user: String,
    page: Page,
    started: f64,
    phrase: Option<String>,
    item: Option<String>,
    handled: bool,
    selection: Option<Uuid>,
}

impl Call {
    fn new(now: f64) -> Self {
        Self {
            id: Uuid::new_v4(),
            phase: Phase::Offering,
            deadline: now + 45.,
            muted: false,
            desktop: false,
            caption: String::new(),
            turn: None,
            share: None,
            #[cfg(target_os = "macos")]
            peer: None,
        }
    }
    #[cfg(target_os = "macos")]
    fn report(&self, item: &str, response: &str) {
        let frame = json!({"type":"delegation.context.append","channel":"speakable",
            "delegation_item_id":item,"content":[{"type":"input_text","text":response}]});
        if let Some(peer) = &self.peer {
            peer.send(frame.to_string().as_bytes());
        }
    }
    pub fn quiet(&self, quiet: bool) {
        #[cfg(target_os = "macos")]
        if let Some(peer) = &self.peer {
            peer.quiet(quiet)
        }
        #[cfg(not(target_os = "macos"))]
        let _ = quiet;
    }
    pub fn connected(&self) -> bool {
        self.phase == Phase::Connected
    }

    // The transcript and delegation can arrive in either order. Only the user's
    // own transcript can request an action. Ignore model-generated instructions.
    fn receive(&mut self, event: &Value, now: f64, page: &Page) -> Option<(String, String)> {
        if !self.connected() {
            return None;
        }
        let turn = &event["turn"];
        let id = field(turn, "id");
        let text = field(turn, "transcript").trim();
        let role = field(turn, "role");
        match field(event, "type") {
            "turn.done" if role == "assistant" => {
                if !text.is_empty() && text.len() <= 16_384 {
                    self.caption = text.to_owned();
                }
                return None;
            }
            _ if self.muted => return None,
            "turn.created" if role == "user" && !id.is_empty() => {
                if self.turn.as_ref().is_none_or(|t| t.user != id) {
                    self.discard_question();
                    self.turn = Some(Turn {
                        #[cfg(target_os = "macos")]
                        desktop: self
                            .desktop
                            .then(|| desktop::Desktop::capture(&self.caption)),
                        selection: self.selection(),
                        user: id.into(),
                        page: page.clone(),
                        started: now,
                        phrase: None,
                        item: None,
                        handled: false,
                    });
                }
                return None;
            }
            "turn.done" if role == "user" => {
                let t = self.turn.as_mut()?;
                if id != t.user || t.phrase.is_some() || text.is_empty() || text.len() > 16_384 {
                    return None;
                }
                t.phrase = Some(text.to_owned());
                // Revocation never waits for the assistant to delegate the turn.
                if screen::route(text) == screen::Route::Stop {
                    self.revoke()
                }
            }
            "delegation.created" => {
                let t = self.turn.as_mut()?;
                let item = &event["item"];
                if item["type"] != "delegation"
                    || item["target"] != "client"
                    || field(item, "user_bidi_turn_id") != t.user
                    || t.item.is_some()
                    || field(item, "id").is_empty()
                {
                    return None;
                }
                t.item = Some(field(item, "id").to_owned());
            }
            _ => return None,
        }
        let t = self.turn.as_mut()?;
        if t.handled || now - t.started >= 45. || &t.page != page {
            return None;
        }
        let result = (t.item.clone()?, t.phrase.clone()?);
        t.handled = true;
        Some(result)
    }
}

impl State {
    pub fn mute_call(&mut self, muted: bool) {
        if let Some(call) = &mut self.call {
            if call.muted == muted {
                return;
            }
            call.discard_question();
            call.muted = muted;
            call.turn = None;
            #[cfg(target_os = "macos")]
            if let Some(peer) = &call.peer {
                peer.mute(muted || !call.connected());
            }
        }
    }
    fn stop_remote_call(&mut self, id: Uuid) {
        if self.api.is_some() {
            self.issue(api::Request {
                target: Target::Hangup,
                method: "POST",
                path: "/api/voice/call".into(),
                body: json!({"id":id.to_string()}),
            });
        }
    }
    pub fn end_call(&mut self) {
        if let Some(call) = self.call.take() {
            let id = call.id;
            let offered = call.phase != Phase::Offering;
            drop(call);
            if offered {
                self.stop_remote_call(id);
            }
            self.sync_menu();
        }
    }
    pub fn control_call(&mut self, cmd: Command) {
        match cmd {
            Command::Toggle | Command::Cancel => self.end_call(),
            Command::Share => self.share_screen(),
            Command::Captions if !self.model.prefs.quiet_voice => {
                self.model.prefs.hide_voice_captions ^= true;
                self.save_preferences();
            }
            Command::Mute
                if self.focused && self.visible && self.model.form.sheet == Sheet::Closed =>
            {
                if let Some(call) = &self.call {
                    self.mute_call(!call.muted);
                }
            }
            _ => {}
        }
    }
    pub fn poll_call(&mut self, now: f64) -> bool {
        #[cfg(target_os = "macos")]
        if let Some(desktop) = self
            .call
            .as_mut()
            .and_then(|c| c.turn.as_mut())
            .and_then(|t| t.desktop.as_mut())
        {
            desktop.expire(now);
        }
        if self
            .call
            .as_mut()
            .is_some_and(|call| call.expire_question(now))
        {
            return true;
        }
        if self
            .call
            .as_ref()
            .is_some_and(|c| !c.connected() && now >= c.deadline)
        {
            self.end_call();
            self.model.error = "Codex did not connect in time.".into();
            return true;
        }
        false
    }
    pub(super) fn start_call(&mut self, tx: &mut Tx) {
        if self.preview
            || self.api.is_none()
            || !self.focused
            || !self.visible
            || self.call.is_some()
            || self.voice.until.is_some()
            || self.voice.pending.is_some()
        {
            return;
        }
        #[cfg(target_os = "macos")]
        {
            let Some(window) = self.menu_handle.clone() else {
                return;
            };
            match cascade_media::microphone_access() {
                1 => (),
                0 => {
                    self.voice.note = "Allow microphone access, then start the call again.".into();
                    cascade_media::request_microphone(|_| {});
                    return;
                }
                _ => {
                    self.model.error =
                        "Allow the bundled app to use the microphone in System Settings.".into();
                    return;
                }
            }
            let mut call = Call::new(tx.clock());
            if self.model.prefs.voice_other_apps {
                if !cascade_media::control::trusted(false) {
                    self.model.error="Allow Cascade in System Settings → Accessibility or turn off Control other apps in Voice settings.".into();
                    return;
                }
                call.desktop = true;
            }
            let id = call.id;
            let Some(peer) = cascade_media::voice::Peer::new(move |event| {
                window.update_if(move |s, tx| s.voice_peer_event(id, event, tx));
            }) else {
                self.model.error = "Live calls need the macOS build with WebRTC.".into();
                return;
            };
            call.peer = Some(peer);
            call.quiet(self.model.prefs.quiet_voice);
            tx.wake_at(call.deadline);
            self.act(Action::Show(Sheet::Closed), tx);
            self.call = Some(call);
            self.sync_menu();
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = tx;
            self.model.error = "Live audio is unavailable on this system.".into();
        }
    }
    fn send_offer(&mut self, id: Uuid, offer: String) {
        let Some(call) = self
            .call
            .as_mut()
            .filter(|c| c.id == id && c.phase == Phase::Offering)
        else {
            return;
        };
        if !offer.starts_with("v=0") || offer.len() > 65536 {
            self.end_call();
            self.model.error = "Could not start live audio.".into();
            return;
        }
        call.phase = Phase::Waiting;
        let navigation = !call.desktop;
        self.issue(api::Request {
            target: Target::Call(id),
            method: "POST",
            path: "/api/voice/call".into(),
            body: json!({"id":id.to_string(),"offer":offer,"control":true,"navigation":navigation}),
        });
    }
    pub fn call_answer(&mut self, id: Uuid, result: Result<Value, String>) -> bool {
        let Some(call) = self.call.as_mut().filter(|c| c.id == id) else {
            // The original Stop may have reached the backend before the offer.
            if result.is_ok() {
                self.stop_remote_call(id);
            }
            return false;
        };
        if call.phase != Phase::Waiting {
            return false;
        }
        if let Ok(v) = &result {
            let sdp = field(v, "sdp");
            #[cfg(target_os = "macos")]
            if sdp.starts_with("v=0")
                && sdp.len() <= 65536
                && call.peer.as_ref().is_some_and(|p| p.answer(sdp))
            {
                call.phase = Phase::Connecting;
                return false;
            }
            #[cfg(not(target_os = "macos"))]
            let _ = sdp;
        }
        self.end_call();
        self.model.error = result
            .err()
            .unwrap_or_else(|| "Codex returned an invalid voice response.".into());
        true
    }
    #[cfg(target_os = "macos")]
    fn voice_peer_event(
        &mut self,
        id: Uuid,
        event: cascade_media::voice::Event,
        tx: &mut Tx,
    ) -> bool {
        use cascade_media::voice::Event;
        let Some(call) = self.call.as_mut().filter(|c| c.id == id) else {
            return false;
        };
        match event {
            Event::Offer(sdp) => self.send_offer(id, sdp),
            Event::Open if call.phase == Phase::Connecting => {
                call.phase = Phase::Connected;
                call.muted |=
                    !self.focused || !self.visible || self.model.form.sheet != Sheet::Closed;
                if let Some(peer) = &call.peer {
                    peer.mute(call.muted);
                }
            }
            Event::Open => return false,
            Event::Message(bytes) => {
                let Ok(event) = serde_json::from_slice::<Value>(&bytes) else {
                    return false;
                };
                if event["type"] != "error" {
                    let sharing = call.sharing();
                    let is_caption =
                        event["type"] == "turn.done" && event["turn"]["role"] == "assistant";
                    let Some((item, text)) = call.receive(&event, tx.clock(), &self.model.page)
                    else {
                        return is_caption || call.sharing() != sharing;
                    };
                    if self.desktop_command(id, &item, &text) {
                        return true;
                    }
                    let response = match screen::route(&text) {
                        screen::Route::Inspect => self.ask_screen(tx),
                        screen::Route::Stop => "Sharing stopped.",
                        screen::Route::Other => self.live_navigation(&text, tx),
                    };
                    if let Some(call) = &self.call {
                        call.report(&item, response)
                    }
                    return true;
                }
                self.end_call();
                self.model.error = "Codex ended the voice call.".into();
            }
            Event::Closed => {
                self.end_call();
                self.model.error = "Voice call disconnected.".into();
            }
        }
        true
    }
}

impl State {
    fn live_navigation(&mut self, phrase: &str, tx: &mut Tx) -> &'static str {
        let m = &self.model;
        if !self.focused
            || !self.visible
            || m.form.sheet != Sheet::Closed
            || m.requests.busy
            || m.work.dirty_file().is_some()
            || self.viewer.is_some()
        {
            return "The window is busy. No action was taken.";
        }
        let phrase = phrase.trim();
        let lower = phrase.to_lowercase();
        let name = lower.trim_end_matches(['.', '!', '。', '！']);
        let action = if let Some(text) = phrase
            .get(..8)
            .filter(|s| s.eq_ignore_ascii_case("dictate "))
            .map(|_| &phrase[8..])
            .or_else(|| phrase.strip_prefix("听写"))
        {
            if !m.page.workspace() || m.work.working {
                return "Open a local chat first.";
            }
            let Some(action) = self.dictation(text) else {
                return "No text to insert.";
            };
            self.act(action, tx);
            return "Added the text to the draft for review.";
        } else {
            let Some(target) = ["open ", "show ", "switch to ", "打开", "切换到"]
                .iter()
                .find_map(|prefix| name.strip_prefix(prefix))
            else {
                return "Say open followed by a session name or tool, or dictate followed by draft text.";
            };
            match target.trim() {
                "dashboard" | "仪表盘" => Action::Select(Page::Dashboard),
                "files" | "文件" if !m.folder().is_empty() => Action::Open(Panel::Files),
                "changes" | "更改" if !m.folder().is_empty() => Action::Open(Panel::Changes),
                "terminal" | "终端" if m.task().is_some() => Action::Terminal(true),
                "chat" | "聊天" if m.page.workspace() => Action::Terminal(false),
                name => {
                    let name = name.strip_prefix("session ").unwrap_or(name);
                    let mut tasks = m
                        .library
                        .tasks
                        .iter()
                        .filter(|t| t.label().to_lowercase() == name);
                    let Some(task) = tasks.next() else {
                        return "No matching session or tool.";
                    };
                    if tasks.next().is_some() {
                        return "More than one session has that name.";
                    }
                    Action::Select(Page::Task(task.id.clone()))
                }
            }
        };
        self.act(action, tx);
        if self.model.error.is_empty() {
            "Opened."
        } else {
            "Could not open that in this window."
        }
    }
}

pub fn fixture() -> Call {
    let mut call = Call::new(0.);
    call.phase = Phase::Connected;
    call.caption = "Which session would you like to open?".into();
    call
}

#[cfg(test)]
mod tests;
