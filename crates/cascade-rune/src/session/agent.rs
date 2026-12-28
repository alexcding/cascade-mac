//! Sending chat through a terminal checks both the visible prompt and
//! foreground agent. Delivery receipts belong to the draft as it was sent.
use super::*;
mod line;
impl State {
    pub fn task_agent(&self) -> Option<Agent> {
        let task = self.model.task()?;
        if self.model.agent_prompt.is_some() || self.model.busy_agent(&task.id) {
            return None;
        }
        let sh = self.shells.get(&self.model.page)?;
        if sh.pid.is_none() || sh.ended.is_some() || sh.disconnected {
            return None;
        }
        Agent::for_cli(&task.cli)
    }
    pub fn paired_recipient(&self) -> Option<(PeerAgent, &Value)> {
        let (driver, status) = self.model.paired_agent()?;
        let sh = self.remote_terminal.as_ref()?;
        let agent = sh.peer_agent?;
        if !sh.recovered
            || sh.ended.is_some()
            || sh.disconnected
            || driver != agent.agent
            || status["runId"]
                .as_str()
                .is_some_and(|id| !id.is_empty() && id != sh.run)
        {
            return None;
        }
        Some((agent, status))
    }
    fn composer_driver(&self) -> Option<(Agent, bool)> {
        if self.model.agent_prompt.is_some()
            || self.mobile_recording(false).is_some()
            || self.choices.shown.is_some()
            || self.choices.waiting()
        {
            return None;
        }
        match self.model.page {
            Page::RemoteTask(..) => self
                .paired_recipient()
                .filter(|(_, status)| !asking(status))
                .map(|(peer, status)| {
                    (
                        peer.agent,
                        status["busy"] == true || self.model.work.working,
                    )
                }),
            Page::Task(_) => {
                let t = self.model.task()?;
                let sh = self.shells.get(&self.model.page)?;
                if self
                    .model
                    .library
                    .activity
                    .get(&self.model.page)
                    .is_some_and(|a| a.status == sidebar::Status::Waiting)
                    || sh.pid.is_none()
                    || sh.disconnected
                    || sh.ended.is_some()
                {
                    return None;
                }
                Some((Agent::for_cli(&t.cli)?, self.model.busy_agent(&t.id)))
            }
            _ => None,
        }
    }
    pub fn interrupt_agent(&mut self) {
        if self.model.work.terminal
            || self.model.requests.busy
            || self.model.form.sheet != Sheet::Closed
            || self.peer_deliveries.contains_key(&self.model.page)
            || self.switching.is_some()
        {
            return;
        }
        let Some((driver, true)) = self.composer_driver() else {
            return;
        };
        if !self.current_terminal().is_some_and(|sh| {
            sh.delivery.is_none() && sh.working_prompt(driver) && sh.agent_keys(driver, vec![0x1b])
        }) {
            self.model.error = "Could not confirm an active turn. Check Terminal.".into();
        }
    }
    pub fn agent_line(&mut self, command: Option<&str>, tx: &mut Tx) {
        let remote = matches!(self.model.page, Page::RemoteTask(..));
        if remote
            && (command.is_some()
                || self.model.work.terminal
                || self.model.requests.busy
                || self.model.form.sheet != Sheet::Closed
                || self.choices.shown.is_some()
                || self.peer_deliveries.contains_key(&self.model.page)
                || !self.model.images().is_empty())
        {
            return;
        }
        let line = command.unwrap_or(&self.model.work.draft.text);
        let images = if command.is_none() {
            self.model.images()
        } else {
            &[]
        };
        if line.trim().is_empty() && images.is_empty() {
            return;
        }
        if self.switching.is_some() {
            self.model.error = "Wait for the model change to finish.".into();
            return;
        }
        let Some((driver, busy)) = self.composer_driver() else {
            self.model.error = "Wait for the agent’s prompt or open Terminal.".into();
            return;
        };
        let Some(sh) = (if remote {
            self.remote_terminal.as_mut()
        } else {
            self.shells.get_mut(&self.model.page)
        }) else {
            return;
        };
        let screen = sh.parser.screen();
        // Only the actual working prompt permits a mid-turn message.
        // A stale busy flag, a draft or a menu must never receive Tab/Return.
        if sh
            .composer_line(driver)
            .is_none_or(|p| !p.draft.is_empty() || p.working != busy)
            || (busy && command.is_some())
            || line.chars().any(|c| c.is_control() && c != '\n')
            || (line.contains('\n') && !screen.bracketed_paste())
        {
            self.model.error =
                "Could not confirm an empty agent prompt. Check Terminal before sending.".into();
            return;
        }
        if sh.delivery.is_some() {
            return;
        }
        let paths: Vec<_> = images.iter().map(|img| img.path.clone()).collect();
        let Some(paste) =
            message_paste(line, &paths, command.is_none() && screen.bracketed_paste())
        else {
            self.model.error = "Cannot safely paste the selected files into this terminal.".into();
            return;
        };
        // A daemon terminal reserves its writer for the paste and Return,
        // checking the foreground process before each write.
        if remote || sh.service.is_some() {
            let Some(ack) = sh.guarded_input(
                driver,
                AgentInput::Submit(paste, driver.submit_key(busy, line)),
            ) else {
                self.model.error =
                    "The agent is no longer ready. Check Terminal before sending.".into();
                return;
            };
            let delivery = Delivery {
                line: false,
                ack,
                stamp: Some(draft_stamp(&self.model.work.draft)),
                reply: None,
                draft: command.is_none().then(|| line.to_owned()),
                paths,
            };
            if remote {
                // Keep only the receipt while navigating away. The relay
                // and its scrollback can be released immediately.
                self.peer_deliveries
                    .insert(self.model.page.clone(), delivery);
            } else {
                sh.delivery = Some(delivery);
            }
        } else {
            if sh
                .input
                .send(Input::Keys(
                    format!("{paste}{}", driver.submit_key(busy, line)).into_bytes(),
                ))
                .is_err()
            {
                self.model.error = "The terminal closed before sending.".into();
                return;
            }
            if command.is_none() {
                sh.accept(&self.model.page.clone(), &mut self.model, &paths);
                self.model.work.draft = TextEdit::default();
            }
        }
        sh.input_revision = sh.input_revision.wrapping_add(1);
        self.model.error.clear();
        if self.model.form.sheet == Sheet::Clear {
            self.act(Action::Show(Sheet::Closed), tx)
        }
        self.read(Read::Thread, false);
    }
}
impl Terminal {
    pub fn stamp(&self) -> (uuid::Uuid, u64) {
        (self.mount, self.input_revision)
    }
    pub fn agent_keys(&self, agent: Agent, keys: Vec<u8>) -> bool {
        if self.peer_agent.is_some() || self.service.is_some() {
            return self.guarded_input(agent, AgentInput::Keys(keys)).is_some();
        }
        self.pid.is_some() && self.input.send(Input::Keys(keys)).is_ok()
    }
    pub fn idle_agent(&self, agent: Agent) -> bool {
        let screen = self.parser.screen();
        ((self.pid.is_some() && self.service.is_some())
            || self
                .peer_agent
                .is_some_and(|peer| peer.agent == agent && self.recovered))
            && !self.disconnected
            && self.ended.is_none()
            && !self.run.is_empty()
            && screen.scrollback() == 0
            && agent.empty_prompt(&screen.rows(0, screen.size().1).collect::<Vec<_>>())
    }
    pub fn scheduled_prompt(&mut self, agent: Agent, text: &str) -> Option<mpsc::Receiver<bool>> {
        if !self.parser.screen().bracketed_paste()
            || text.trim().is_empty()
            || text.trim_start().starts_with(['/', '!'])
            || text.chars().any(|c| c.is_control() && c != '\n')
        {
            return None;
        }
        let rx = self.check_agent(agent, Some(format!("\x1b[200~{text}\x1b[201~")))?;
        self.input_revision = self.input_revision.wrapping_add(1);
        Some(rx)
    }
    pub fn check_agent(&self, agent: Agent, paste: Option<String>) -> Option<mpsc::Receiver<bool>> {
        if !self.idle_agent(agent) {
            return None;
        }
        self.guarded_input(
            agent,
            paste.map_or(AgentInput::Verify, |text| AgentInput::Submit(text, "\r")),
        )
    }
    pub(super) fn guarded_input(
        &self,
        agent: Agent,
        action: AgentInput,
    ) -> Option<mpsc::Receiver<bool>> {
        #[cfg(not(target_os = "macos"))]
        {
            let _ = (agent, action);
            None
        }
        #[cfg(target_os = "macos")]
        {
            if self.ended.is_some()
                || self.disconnected
                || self.run.is_empty()
                || (self.service.is_none() && self.peer_agent.is_none())
            {
                return None;
            }
            let (ack, rx) = mpsc::channel();
            self.input
                .send(Input::CheckAgent {
                    agent,
                    pid: self.pid.or(self.peer_agent.map(|p| p.group))?,
                    action,
                    ack,
                })
                .ok()?;
            Some(rx)
        }
    }
}

use std::path::PathBuf;
pub fn asking(status: &Value) -> bool {
    ["needsInput", "asking", "waiting"]
        .iter()
        .any(|k| status[*k] == true)
}
pub(crate) fn draft_stamp(edit: &TextEdit) -> (u64, u64) {
    (edit.model_id(), edit.content_revision())
}
pub(crate) struct Delivery {
    line: bool,
    stamp: Option<(u64, u64)>,
    reply: Option<cascade_backend::ffi::DictationReply>,
    ack: mpsc::Receiver<bool>,
    draft: Option<String>,
    paths: Vec<PathBuf>,
}

pub(crate) fn message_paste(line: &str, paths: &[PathBuf], bracketed: bool) -> Option<String> {
    if (!bracketed && !paths.is_empty()) || line.chars().any(|ch| ch.is_control() && ch != '\n') {
        return None;
    }
    let slash = line.starts_with('/');
    let mut files = String::new();
    for path in paths {
        let path = path.to_str()?;
        if path.chars().any(char::is_control) {
            return None;
        }
        let mut escaped = String::new();
        for ch in path.chars() {
            if !ch.is_alphanumeric() && !"/._-".contains(ch) {
                escaped.push('\\');
            }
            escaped.push(ch);
        }
        files.push_str("\x1b[200~");
        if slash {
            files.push(' ')
        }
        files.push_str(&escaped);
        if !slash {
            files.push(' ')
        }
        files.push_str("\x1b[201~");
    }
    let mut text = String::new();
    if !line.is_empty() {
        if bracketed {
            text.push_str("\x1b[200~");
        }
        text.push_str(line);
        if !line.ends_with(char::is_whitespace)
            && line
                .split_whitespace()
                .next_back()
                .is_some_and(|w| w.starts_with('@'))
        {
            text.push(' ')
        }
        if bracketed {
            text.push_str("\x1b[201~");
        }
    }
    Some(if slash { text + &files } else { files + &text })
}

impl Terminal {
    fn accept(&mut self, page: &Page, m: &mut Model, paths: &[PathBuf]) {
        if let Some(images) = m.images.get_mut(page) {
            images.retain_mut(|img| {
                if !paths.contains(&img.path) {
                    return true;
                }
                if let Some(path) = img.clipboard.take() {
                    self.sent_files.push(path);
                }
                false
            });
            if images.is_empty() {
                m.images.remove(page);
            }
        }
    }
    pub(crate) fn share_message(
        &mut self,
        agent: Agent,
        working: bool,
        text: String,
        files: &[PathBuf],
        stamp: Option<(u64, u64)>,
        reply: cascade_backend::ffi::DictationReply,
    ) {
        if !reply.is_closed() {
            if let Some(ack) = self.begin_message(agent, working, &text, files, false) {
                self.delivery = Some(Delivery {
                    line: false,
                    ack,
                    draft: Some(text),
                    paths: vec![],
                    stamp,
                    reply: Some(reply),
                });
                return;
            }
            let _ = reply.send(Err("Check Terminal on the Mac before sending.".into()));
        }
    }
    pub(crate) fn can_receive(&self, agent: Agent, working: bool) -> bool {
        self.composer_line(agent)
            .is_some_and(|p| p.draft.is_empty() && p.working == working)
    }
    fn begin_message(
        &mut self,
        agent: Agent,
        working: bool,
        text: &str,
        files: &[PathBuf],
        local_shell: bool,
    ) -> Option<mpsc::Receiver<bool>> {
        let confirmed = if local_shell && agent == Agent::Shell {
            !working && self.parser.screen().scrollback() == 0 && !text.contains('\n')
        } else {
            self.can_receive(agent, working)
        };
        let bracketed = self.parser.screen().bracketed_paste();
        if !confirmed || self.delivery.is_some() || (!bracketed && text.contains('\n')) {
            return None;
        }
        let paste = message_paste(text, files, bracketed)?;
        let ack = self.guarded_input(
            agent,
            AgentInput::Submit(paste, agent.submit_key(working, text)),
        )?;
        self.input_revision = self.input_revision.wrapping_add(1);
        Some(ack)
    }
    pub(crate) fn submit_line(
        &mut self,
        agent: Agent,
        working: bool,
        text: &str,
        stamp: Option<(u64, u64)>,
        reply: Option<cascade_backend::ffi::DictationReply>,
    ) -> bool {
        let local = reply.is_none();
        if reply.as_ref().is_some_and(|r| r.is_closed()) {
            return false;
        }
        let Some(ack) = self.begin_message(agent, working, text, &[], local) else {
            if let Some(reply) = reply {
                let _ = reply.send(Err("Check Terminal on the Mac before sending.".into()));
            }
            return false;
        };
        self.delivery = Some(Delivery {
            line: true,
            ack,
            draft: None,
            paths: vec![],
            stamp,
            reply,
        });
        true
    }
    pub fn poll_delivery(
        &mut self,
        page: &Page,
        m: &mut Model,
        inputs: &mut remote::input::Inputs,
    ) -> bool {
        let Some(delivery) = self.delivery.as_ref() else {
            return false;
        };
        let Some(ok) = delivery.result() else {
            return false;
        };
        let mut delivery = self.delivery.take().unwrap();
        if delivery.line {
            if let Some(reply) = delivery.reply.take() {
                let _ = reply.send(delivery_result(ok));
            }
            return inputs.finish_line(page, delivery.stamp, ok) && page == &m.page;
        }
        if ok && delivery.draft.is_some() {
            self.accept(page, m, &delivery.paths);
        }
        delivery.finish(page, m, ok)
    }
}

fn delivery_result(ok: bool) -> Result<String, String> {
    if ok {
        Ok(String::new())
    } else {
        Err("Could not confirm delivery. Check Terminal before retrying.".into())
    }
}
impl Delivery {
    pub fn result(&self) -> Option<bool> {
        match self.ack.try_recv() {
            Err(mpsc::TryRecvError::Empty) => None,
            result => Some(result.unwrap_or(false)),
        }
    }
    pub fn finish(&mut self, page: &Page, m: &mut Model, ok: bool) -> bool {
        if let Some(reply) = self.reply.take() {
            let _ = reply.send(delivery_result(ok));
            if !ok {
                return false;
            }
        }
        if !ok {
            m.error = "Could not confirm delivery. Check Terminal before retrying.".into();
            return true;
        }
        if let Some(draft) = self.draft.as_deref() {
            let same = |d: &TextEdit| {
                d.text == draft && self.stamp.is_none_or(|stamp| stamp == draft_stamp(d))
            };
            if page == &m.page {
                if same(&m.work.draft) {
                    m.work.draft = TextEdit::default();
                }
            } else if m.drafts.get(page).is_some_and(same) {
                m.drafts.remove(page);
            }
        }
        page == &m.page
    }
}

#[cfg(test)]
mod tests;
