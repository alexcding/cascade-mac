//! One recording belongs to the draft, target and selection that started it.
use super::*;

impl Composer {
    fn draft(self, s: &State) -> Option<(&TextEdit, &str)> {
        let m = &s.model;
        match self {
            Self::Start if m.form.start() && !m.form.chooser.open && !m.form.branch_picker => {
                Some((&m.form.name, &m.form.project))
            }
            Self::Main
                if m.form.sheet == Sheet::Closed
                    && m.page.workspace()
                    && !m.work.terminal
                    && (m.inspector_hidden() || !(m.work.maximized || m.compact()))
                    && m.agent_prompt.is_none()
                    && m.work.approval.is_none()
                    && s.choices.shown.is_none()
                    && (m.thread().is_some() || m.task().is_some()) =>
            {
                Some((&m.work.draft, ""))
            }
            Self::Pane(id)
                if m.form.sheet == Sheet::Closed
                    && !m.inspector_hidden()
                    && s.pane.approval.is_none()
                    && m.web()?.id == id =>
            {
                let d = m.pane_chat()?;
                Some((&d.text, &d.id))
            }
            _ => None,
        }
    }
}

pub(super) struct Inline {
    target: Composer,
    page: Page,
    sheet: Sheet,
    owner: String,
    text: String,
    selection: (usize, usize),
}
impl Inline {
    fn capture(s: &State, target: Composer) -> Option<Self> {
        let (edit, owner) = target.draft(s)?;
        Some(Self {
            target,
            page: s.model.page.clone(),
            sheet: s.model.form.sheet,
            owner: owner.into(),
            text: edit.text.clone(),
            selection: edit.range(),
        })
    }
    fn valid(&self, s: &State) -> bool {
        self.page == s.model.page
            && self.sheet == s.model.form.sheet
            && self.target.draft(s).is_some_and(|(edit, owner)| {
                self.owner == owner && self.text == edit.text && self.selection == edit.range()
            })
    }
}

impl Voice {
    pub fn composer(&self) -> Option<Composer> {
        self.inline.as_ref().map(|d| d.target)
    }
}

impl State {
    pub fn retire_dictation(&mut self) -> bool {
        if self.voice.inline.as_ref().is_some_and(|d| !d.valid(self)) {
            self.cancel_voice();
            return true;
        }
        false
    }
    pub(super) fn start_dictation(&mut self, target: Composer, tx: &mut Tx) {
        if !self.focused
            || !self.visible
            || self.preview
            || self.api.is_none()
            || self.model.requests.busy
            || self.call.is_some()
            || self.voice.until.is_some()
            || self.voice.pending.is_some()
        {
            return;
        }
        let Some(inline) = Inline::capture(self, target) else {
            return;
        };
        self.voice = Voice {
            inline: Some(inline),
            dictate: true,
            ..Voice::default()
        };
        self.record_voice(tx);
        if self.voice.file.is_none() {
            self.cancel_voice()
        }
    }
    pub(super) fn insert_dictation(&mut self, result: Result<Value, String>, tx: &mut Tx) {
        let Some(inline) = self.voice.inline.take() else {
            return;
        };
        self.cancel_voice();
        if !inline.valid(self) {
            return;
        }
        let text = match result {
            Ok(v) => field(&v, "text").trim().to_owned(),
            Err(e) => {
                self.model.error = e;
                return;
            }
        };
        if text.is_empty() {
            self.model.error = "No speech detected. Try dictating again.".into();
            return;
        }
        let draft = match inline.target {
            Composer::Main => &mut self.model.work.draft,
            Composer::Start => &mut self.model.form.name,
            Composer::Pane(_) => {
                let Some(d) = self.model.pane_chat_mut() else {
                    return;
                };
                &mut d.text
            }
        };
        let (a, b) = draft.range();
        let mut insertion = String::new();
        if draft.text[..a].ends_with(|c: char| !c.is_whitespace()) {
            insertion.push(' ');
        }
        insertion.push_str(&text);
        let caret = a + insertion.len();
        if draft.text[b..].starts_with(|c: char| {
            !c.is_whitespace() && !c.is_ascii_punctuation() && !"，。！？、：；”’）】".contains(c)
        }) {
            insertion.push(' ');
        }
        draft.insert(&insertion);
        draft.set_caret(caret);
        if matches!(inline.target, Composer::Start) {
            self.edit_task(tx);
        }
        tx.focus_when_shown(inline.target.key(), false);
    }
}

pub fn dictating(s: &mut State) {
    preview::workspace(s);
    s.model.work.hidden = true;
    s.voice.inline = Inline::capture(s, Composer::Main);
    s.voice.until = Some(60.);
    s.voice.dictate = true;
}

#[cfg(test)]
mod tests {
    use super::*;
    fn pending(s: &mut State, target: Composer) -> Attempt {
        let a = s.model.requests.serial.next();
        s.voice = Voice {
            inline: Some(Inline::capture(s, target).unwrap()),
            dictate: true,
            pending: Some((a, s.model.page.clone())),
            ..Voice::default()
        };
        a
    }
    #[test]
    fn transcription_preserves_unicode_caret_and_never_submits_or_changes_a_new_draft() {
        let mut s = State::new();
        preview::workspace(&mut s);
        let mut tx = Tx::default();
        let (client, rx) = api::test_client();
        s.api = Some(client);
        let m = &mut s.model;
        m.work.draft = TextEdit::new("Résumé 明天。");
        m.work
            .draft
            .set_selection("Résumé ".len(), "Résumé 明天".len());
        let a = pending(&mut s, Composer::Main);
        s.act(Action::Send, &mut tx);
        assert!(rx.try_recv().is_err());
        assert!(s.voice_reply(a, Ok(json!({"text":"今天"})), &mut tx));
        assert_eq!(s.model.work.draft.text, "Résumé 今天。");
        assert_eq!(s.model.work.draft.focus, "Résumé 今天".len());
        assert!(rx.try_recv().is_err());
        let a = pending(&mut s, Composer::Main);
        s.model.work.draft.insert("!");
        s.voice_reply(a, Ok(json!({"text":"old"})), &mut tx);
        assert_eq!(s.model.work.draft.text, "Résumé 今天!。");
        let a = pending(&mut s, Composer::Main);
        s.act(Action::Select(Page::Task("Saved routes".into())), &mut tx);
        assert!(!s.voice_reply(a, Ok(json!({"text":"late"})), &mut tx));
        assert!(!s.model.work.draft.text.contains("late"));
    }

    #[test]
    fn dictation_belongs_to_one_pane_thread_or_start_form() {
        let mut s = State::new();
        let mut tx = Tx::default();
        preview::pane_chat(&mut s);
        let target = Composer::Pane(s.model.web().unwrap().id);
        let a = pending(&mut s, target);
        assert!(s.voice_reply(a, Ok(json!({"text":"Test this"})), &mut tx));
        assert_eq!(s.model.pane_chat().unwrap().text.text, "Test this");
        assert!(s.model.work.draft.text.is_empty());
        let a = pending(&mut s, target);
        s.model.pane_chat_mut().unwrap().id = "different".into();
        s.voice_reply(a, Ok(json!({"text":"wrong tab"})), &mut tx);
        assert_eq!(s.model.pane_chat().unwrap().text.text, "Test this");
        for sheet in [Sheet::Task, Sheet::Chat] {
            s.act(Action::Show(sheet), &mut tx);
            s.model.form.name = TextEdit::new("Before after");
            s.model.form.name.set_caret(7);
            let a = pending(&mut s, Composer::Start);
            s.voice_reply(a, Ok(json!({"text":"and"})), &mut tx);
            assert_eq!(s.model.form.name.text, "Before and after");
            assert_eq!(s.model.form.name.focus, 10);
            assert_eq!(s.model.form.sheet, sheet);
            let a = pending(&mut s, Composer::Start);
            s.model.form.project.push_str("changed");
            s.voice_reply(a, Ok(json!({"text":"unrelated"})), &mut tx);
            assert_eq!(s.model.form.name.text, "Before and after");
        }
    }
    #[test]
    fn inline_strip_cancels_while_busy_and_restores_the_microphone() {
        for size in [(760., 480.), (1000., 680.)] {
            let mut rt = app().headless_runtime(size, rune::Env::new(false, 1.));
            rt.update(|s, _| {
                dictating(s);
                s.model.requests.busy = true;
            });
            rt.frame(0.);
            assert!(rt.find("dictation-finish").is_some());
            assert!(rt.find("send").is_none());
            rt.click("dictation-cancel");
            rt.frame(0.1);
            assert!(rt.state.voice.composer().is_none());
            assert!(rt.find("draft-mic").is_some());
            rt.update(|s, _| {
                pending(s, Composer::Main);
            });
            rt.frame(0.2);
            assert!(rt.find("dictation-finish").is_none());
            assert!(rt.find("dictation-cancel").is_some());
        }
    }
}
