use super::*;
#[derive(Deserialize)]
pub(in crate::remote::input) struct Send {
    target: Destination,
    recording: Uuid,
    line: String,
    shared: bool,
}
pub(super) struct Pending {
    owner: String,
    id: Uuid,
    target: Destination,
    pub(super) surface: (Uuid, u64),
    agent: Agent,
    exact: String,
    shared: Option<Stamp>,
    pub(super) until: f64,
}
impl State {
    pub(in crate::remote::input) fn edit_recording(
        &mut self,
        owner: &str,
        edit: Edit,
        reply: Reply,
        tx: &mut Tx,
    ) -> bool {
        let Some(tag) = edit
            .recording
            .and_then(|id| self.host.input.dictation.find(owner, id))
        else {
            let _ = reply.send(Err(EXPIRED.into()));
            return false;
        };
        let rec = &self.host.input.dictation.live[&tag];
        if rec.target != edit.target
            || !rec.valid(self)
            || rec.until <= tx.clock()
            || (edit.consume && !rec.finished)
        {
            let _ = reply.send(Err(EXPIRED.into()));
            return false;
        }
        if rec.shared.is_some() {
            self.keep_line(&edit.target, rec.surface.0, tx);
        }
        let rec = self.host.input.dictation.live.get_mut(&tag).unwrap();
        let mut changed = false;
        if rec.editable()
            && edit.previous.as_ref() == Some(&rec.text.text)
            && let Some(replacement) = edit.replacement
            && replacement != rec.text.text
        {
            if !valid_text(&replacement) {
                let _ = reply.send(Err(CHANGED.into()));
                return false;
            }
            rec.text = TextEdit::new(replacement);
            changed = true;
        }
        let mut answer = rec.text.text.clone();
        if edit.consume {
            let rec = self.close_mic(tag, EXPIRED).unwrap();
            if rec.wants_send
                && rec.failure.is_none()
                && let Some(agent) = rec.agent
            {
                self.host.input.dictation.pending.insert(
                    rec.target.page(),
                    Pending {
                        owner: rec.owner,
                        id: rec.id,
                        target: rec.target,
                        surface: rec.surface,
                        agent,
                        exact: answer.clone(),
                        shared: rec.shared,
                        until: tx.clock() + 30.,
                    },
                );
            }
            if edit.include_review {
                let mut value = json!({"text":answer,"needsReview":rec.failure.is_some()});
                if let Some(error) = rec.failure {
                    value["failure"] = Value::String(error)
                }
                answer = value.to_string();
            }
            self.host.input.dictation.schedule(tx);
            changed = true;
        }
        let _ = reply.send(Ok(answer));
        changed
    }
    pub(in crate::remote::input) fn deliver_recording(
        &mut self,
        owner: &str,
        send: Send,
        reply: Reply,
        tx: &mut Tx,
    ) -> bool {
        let page = send.target.page();
        let Some(pending) = self.host.input.dictation.pending.get(&page).filter(|p| {
            p.owner == owner
                && p.id == send.recording
                && p.target == send.target
                && p.target.mode == Mode::Terminal
                && p.shared.is_some() == send.shared
                && p.until > tx.clock()
        }) else {
            let _ = reply.send(Err(EXPIRED.into()));
            return false;
        };
        let matches = send
            .target
            .resolve(self)
            .is_some_and(|sh| sh.stamp() == pending.surface && sh.delivery.is_none())
            && pending.shared.is_none_or(|version| {
                self.host.input.lines.get(&page).is_some_and(|line| {
                    line.until > tx.clock() && session::draft_stamp(&line.text) == version
                })
            })
            && send.line == pending.exact
            && valid_text(&send.line)
            && !send.line.trim().is_empty();
        // Consume before any asynchronous operation, including foreground verification.
        let pending = self.host.input.dictation.pending.remove(&page).unwrap();
        self.host.input.dictation.schedule(tx);
        let Some((agent, working)) = self
            .line_driver(&page, &send.target.run, false)
            .filter(|(agent, _)| matches && *agent == pending.agent)
        else {
            let _ = reply.send(Err(CHANGED.into()));
            return false;
        };
        self.shells.get_mut(&page).unwrap().submit_line(
            agent,
            working,
            &send.line,
            pending.shared,
            Some(reply),
        )
    }
}
