use super::*;

impl Inputs {
    pub(crate) fn finish_line(&mut self, page: &Page, stamp: Option<(u64, u64)>, ok: bool) -> bool {
        let Some(line) = self
            .lines
            .get_mut(page)
            .filter(|l| Some(session::draft_stamp(&l.text)) == stamp)
        else {
            return false;
        };
        if ok {
            line.text = TextEdit::default();
            line.error = None;
        } else {
            line.error = Some("Could not confirm delivery. Check Terminal before retrying.".into())
        }
        true
    }
}

impl State {
    pub fn shared_line_edit(&mut self, mount: Uuid, model: u64) -> Option<&mut TextEdit> {
        if self.mobile_recording(true).is_some() {
            return None;
        }
        let line = self.shared_line()?;
        if line.mount != mount || line.text.model_id() != model {
            return None;
        }
        let line = self.host.input.lines.get_mut(&self.model.page)?;
        Some(&mut line.text)
    }

    pub(super) fn line_driver(&self, page: &Page, run: &str, local: bool) -> Option<(Agent, bool)> {
        if self.model.requests.busy
            || self.stopping.is_some()
            || self.switching.as_ref().is_some_and(|c| c.uses(page))
            || self
                .model
                .agent_prompt
                .as_ref()
                .is_some_and(|p| p.run == run)
            || self
                .model
                .library
                .activity
                .get(page)
                .is_some_and(|a| a.status == sidebar::Status::Waiting)
            || (*page == self.model.page
                && (self.choices.shown.is_some() || self.choices.waiting()))
        {
            return None;
        }
        let Page::Task(id) = page else {
            return None;
        };
        let task = self.model.library.tasks.iter().find(|t| t.id == *id)?;
        let agent = Agent::for_cli(&task.cli)
            .or_else(|| (local && task.cli == Agent::Shell.cli()).then_some(Agent::Shell))?;
        Some((agent, self.model.busy_agent(id)))
    }
    pub fn send_line(&mut self, mount: Uuid, model: u64, tx: &mut Tx) {
        let Some(line) = self.shared_line() else {
            return;
        };
        if self.mobile_recording(true).is_some()
            || line.mount != mount
            || line.text.model_id() != model
            || line.until <= tx.clock()
            || !self.model.work.terminal
            || self.model.form.sheet != Sheet::Closed
            || line.text.text.trim().is_empty()
        {
            return;
        }
        let page = &self.model.page;
        let driver = self.line_driver(page, &line.run, true);
        let line = self.host.input.lines.get_mut(page).unwrap();
        let shell = self.shells.get_mut(page).unwrap();
        if shell.delivery.is_some() {
            return;
        }
        let sent = valid_text(&line.text.text)
            && driver.is_some_and(|(agent, working)| {
                shell.submit_line(
                    agent,
                    working,
                    &line.text.text,
                    Some(session::draft_stamp(&line.text)),
                    None,
                )
            });
        line.error = (!sent).then(|| "Check the terminal prompt before sending.".into());
    }
}
