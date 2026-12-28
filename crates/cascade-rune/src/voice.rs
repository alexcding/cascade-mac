//! Live calls and one-shot recordings. One-shot results are scoped to the original
//! page. A voice interpretation cannot execute commands or submit a draft.
use super::*;
mod inline;
mod live;
#[cfg(target_os = "macos")]
mod phrases;
mod tasks;
pub use crate::composer::Composer;
pub use inline::dictating;
pub use live::{Call, Sharing, fixture};
use rune::machine::Attempt;
pub use tasks::Tasks;
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Command {
    Toggle,
    EnableFromSettings,
    Record,
    Listen,
    Inline(Composer),
    Talk,
    StartCall,
    Mute,
    Share,
    Captions,
    StopTasks(Option<u64>),
    DismissReport,
    Finish,
    Cancel,
    Dictate(bool),
}
#[derive(Default)]
pub struct Voice {
    pub dictate: bool,
    pub talk: bool,
    pub until: Option<f64>,
    pub pending: Option<(Attempt, Page)>,
    pub note: String,
    #[cfg(target_os = "macos")]
    listener: Option<phrases::Listening>,
    file: Option<Audio>,
    inline: Option<inline::Inline>,
}
impl Voice {
    pub fn matches_page(&self, page: &Page) -> bool {
        #[cfg(target_os = "macos")]
        {
            self.listener.as_ref().is_none_or(|l| &l.page == page)
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = page;
            true
        }
    }
    pub fn listening(&self) -> bool {
        #[cfg(target_os = "macos")]
        {
            self.listener.is_some()
        }
        #[cfg(not(target_os = "macos"))]
        {
            false
        }
    }
}
pub(crate) struct Audio {
    path: std::path::PathBuf,
    #[cfg(target_os = "macos")]
    recorder: Option<cascade_media::Recorder>,
}
impl Drop for Audio {
    fn drop(&mut self) {
        self.finish();
        let _ = std::fs::remove_file(&self.path);
    }
}
impl Audio {
    fn finish(&mut self) {
        #[cfg(target_os = "macos")]
        drop(self.recorder.take());
    }
    #[cfg(target_os = "macos")]
    pub(crate) fn folder() -> Result<std::path::PathBuf, String> {
        use std::os::unix::fs::DirBuilderExt;
        let folder = std::env::temp_dir().join("CascadeVoice");
        std::fs::DirBuilder::new()
            .mode(0o700)
            .recursive(true)
            .create(&folder)
            .map_err(|e| e.to_string())?;
        if folder.is_symlink() {
            return Err("Invalid recording folder.".into());
        }
        Ok(folder)
    }
    #[cfg(target_os = "macos")]
    fn start() -> Result<Self, String> {
        let path = Self::folder()?.join(format!("{}.m4a", uuid::Uuid::new_v4()));
        let mut file = Self {
            path,
            recorder: None,
        };
        file.recorder = Some(cascade_media::Recorder::start(&file.path)?);
        Ok(file)
    }
    #[cfg(not(target_os = "macos"))]
    fn start() -> Result<Self, String> {
        Err("Recording is unavailable on this system.".into())
    }
}
impl State {
    pub fn cancel_voice(&mut self) {
        let old = std::mem::take(&mut self.voice);
        if old.listening() || (!old.dictate && old.pending.is_some()) {
            self.voice_tasks.cancel();
            self.issue(api::Request {
                target: Target::Hook,
                method: "POST",
                path: "/api/voice/stop".into(),
                body: json!({}),
            })
        }
    }
    pub fn pause_voice(&mut self) {
        self.voice_tasks.person_acted();
        if !self
            .call
            .as_ref()
            .is_some_and(|c| c.desktop && c.connected())
        {
            self.mute_call(true);
        } else if let Some(call) = self.call.as_mut() {
            call.discard_question();
        }
        if self.voice.until.is_some() || self.voice.listening() {
            self.cancel_voice();
            self.sync_menu();
            self.voice.note = "Recording discarded when the window lost focus.".into();
        }
    }
    fn record_voice(&mut self, tx: &mut Tx) {
        self.model.error.clear();
        match Audio::start() {
            Err(e) => self.model.error = e,
            Ok(file) => {
                let until = tx.clock() + 60.;
                self.voice.until = Some(until);
                self.voice.file = Some(file);
                tx.wake_at(until);
            }
        }
    }
    pub fn voice_command(&mut self, cmd: Command, tx: &mut Tx) {
        use Command::*;
        if self.voice.listening() && cmd != Finish {
            if matches!(cmd, Cancel | Toggle) {
                self.cancel_voice();
                self.sync_menu();
            }
            return;
        }
        if cmd == EnableFromSettings {
            // Only the labelled switch may start listening from Settings.
            // Opening a sheet, changing a preference or granting permission
            // alone never starts recording.
            if self.preview
                || !self.model.in_settings(Section::Voice)
                || !self.focused
                || !self.visible
                || !self.model.connected
                || self.api.is_none()
                || self.voice.until.is_some()
                || self.voice.pending.is_some()
                || self.voice.inline.is_some()
                || self.call.is_some()
                || self.model.requests.busy
            {
                return;
            }
            #[cfg(target_os = "macos")]
            {
                self.refresh_voice_permissions();
                match self.model.settings.desktop.microphone {
                    desktop::Microphone::Allowed => {}
                    desktop::Microphone::Ask => {
                        if !self.model.settings.desktop.requesting_mic {
                            self.desktop(desktop::Command::AskMicrophone);
                        }
                        self.model.error =
                            "Allow microphone access, then turn on Voice control again.".into();
                        return;
                    }
                    _ => {
                        self.model.error =
                            "Allow Cascade to use the microphone in System Settings.".into();
                        return;
                    }
                }
                self.model.error.clear();
                self.voice.note.clear();
                self.voice.dictate = false;
                self.voice.talk = self.model.prefs.live_voice;
                if self.voice.talk {
                    self.start_call(tx);
                } else {
                    self.listen(tx);
                }
            }
            #[cfg(not(target_os = "macos"))]
            {
                self.model.error = "Voice control is unavailable on this system.".into();
            }
            return;
        }
        if let Inline(target) = cmd {
            return self.start_dictation(target, tx);
        }
        if self.voice.inline.is_some() {
            if self.retire_dictation() {
                return;
            }
            if matches!(cmd, Cancel | Toggle) {
                return self.cancel_voice();
            }
            if cmd != Finish {
                return;
            }
        } else if self.model.form.sheet != Sheet::Voice && !self.voice.listening() {
            if matches!(cmd, Toggle | Talk) {
                self.act(Action::Show(Sheet::Voice), tx);
                self.voice.talk = cmd == Talk || self.model.prefs.live_voice;
            }
            return;
        }
        if matches!(cmd, Cancel | Toggle) {
            return self.act(Action::Show(Sheet::Closed), tx);
        }
        if self.voice.pending.is_some() {
            return;
        }
        self.model.error.clear();
        self.voice.note.clear();
        match cmd {
            #[cfg(target_os = "macos")]
            Listen => self.listen(tx),
            StartCall if self.voice.talk => self.start_call(tx),
            Talk if self.voice.until.is_none() => {
                self.voice.talk = true;
                self.voice.dictate = false;
            }
            Dictate(v) if self.voice.until.is_none() => {
                self.voice.talk = false;
                self.voice.dictate = v && self.model.page.workspace()
            }
            Record
                if !self.voice.talk
                    && self.voice.until.is_none()
                    && self.focused
                    && self.visible
                    && !self.preview =>
            {
                self.record_voice(tx);
            }
            Finish => {
                let Some(file) = self.voice.file.as_mut() else {
                    return;
                };
                self.voice.until = None;
                file.finish();
                let m = &mut self.model;
                let a = m.requests.serial.next();
                self.voice.pending = Some((a, m.page.clone()));
                let (path, body) = if self.voice.dictate {
                    (
                        "transcribe",
                        json!({"audio":file.path,"fast":m.prefs.fast_voice}),
                    )
                } else {
                    let (listening_id, tasks) = self.voice_tasks.begin();
                    let sessions: Vec<_> = m
                        .library
                        .tasks
                        .iter()
                        .map(|t| json!({"id":t.id,"name":t.label()}))
                        .collect();
                    (
                        "intent",
                        json!({"listening_id":listening_id.to_string(),"tasks":tasks,"audio":file.path,"cli":Agent::Codex.cli(),"model":"gpt-6.3-astra","fast":m.prefs.fast_voice,"sessions":sessions,"current":m.task().map(|t|&t.id),"tools":["changes","files","terminal","chat"],"screen":if m.prefs.voice_followups {"Cascade navigation and reminders. On wake, Codex can report progress, update the reminder or mark it done. A task for the current session may also show Files or Changes when explicitly requested. Include the session id and requested tool in that task."} else {"Cascade navigation and local one-time reminders. Reminders display a notice only. Do not promise automatic work."}}),
                    )
                };
                self.issue(api::Request {
                    target: Target::Voice(a),
                    method: "POST",
                    path: format!("/api/voice/{path}"),
                    body,
                });
            }
            _ => {}
        }
    }
    pub fn voice_reply(&mut self, a: Attempt, result: Result<Value, String>, tx: &mut Tx) -> bool {
        if self.voice.pending.as_ref().is_none_or(|(id, _)| *id != a) {
            return false;
        }
        let (_, page) = self.voice.pending.take().unwrap();
        self.voice.file = None;
        if self.voice.inline.is_some() {
            self.insert_dictation(result, tx);
            self.sync_menu();
            return true;
        }
        let listening = self.voice.listening();
        if listening
            && (page != self.model.page
                || !self.focused
                || !self.visible
                || self.model.form.sheet != Sheet::Closed)
        {
            self.cancel_voice();
            self.sync_menu();
            return true;
        }
        if !listening && (self.model.form.sheet != Sheet::Voice || page != self.model.page) {
            return false;
        }
        let v = match result {
            Ok(v) => v,
            Err(e) => {
                if listening {
                    self.cancel_voice();
                    self.sync_menu();
                }
                self.model.error = e;
                return true;
            }
        };
        if !self.voice.dictate
            && self.voice_tasks.awaiting()
            && v["for_app"] == true
            && !list(&v["tasks"]).is_empty()
        {
            self.voice_tasks.cancel();
            if self.apply_tasks(&v["tasks"], tx) {
                self.voice.note = "Voice tasks updated.".into()
            }
        }
        if listening
            && (self.model.requests.busy
                || self.model.work.dirty_file().is_some()
                || self.viewer.is_some()
                || self.review_dirty())
        {
            self.voice.note = "Window busy. Please try again.".into();
            #[cfg(target_os = "macos")]
            if let Some(listener) = &mut self.voice.listener {
                listener.resume(&self.model.page)
            }
            return true;
        }
        let actions = list(&v["actions"]);
        let action = if self.voice.dictate {
            self.dictation(field(&v, "text"))
        } else if v["for_app"] == true && actions.len() == 1 {
            let x = &actions[0];
            let target = field(x, "target");
            match field(x, "action") {
                "session" if self.model.library.tasks.iter().any(|t| t.id == target) => {
                    Some(Action::Select(Page::Task(target.into())))
                }
                "tool" if page.workspace() => match target {
                    "changes" => Some(Action::Open(Panel::Changes)),
                    "files" => Some(Action::Open(Panel::Files)),
                    "terminal" | "chat" => Some(Action::Terminal(target == "terminal")),
                    _ => None,
                },
                "type" | "dictate" => self.dictation(field(x, "text")),
                "say" => {
                    self.voice.note = field(x, "text").into();
                    None
                }
                _ => None,
            }
        } else {
            None
        };
        if let Some(action) = action {
            if !listening {
                self.act(Action::Show(Sheet::Closed), tx);
            }
            #[cfg(target_os = "macos")]
            if let (Some(listener), Action::Select(page)) = (&mut self.voice.listener, &action) {
                listener.page = page.clone()
            }
            self.act(action, tx)
        } else if self.voice.note.is_empty() && !listening {
            self.voice.note =
                tr("Try a single request, such as “open Files” or “show Changes”.").into();
        }
        #[cfg(target_os = "macos")]
        if let Some(listener) = &mut self.voice.listener {
            listener.resume(&self.model.page)
        }
        true
    }
    fn dictation(&mut self, text: &str) -> Option<Action> {
        if text.trim().is_empty() || !self.model.page.workspace() {
            return None;
        }
        let draft = &mut self.model.work.draft;
        if !draft.text.is_empty() && !draft.text.ends_with(char::is_whitespace) {
            draft.insert(" ")
        }
        draft.insert(text.trim());
        Some(Action::Terminal(false))
    }
}
