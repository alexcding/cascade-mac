//! Handle files and screenshots on the focused Rune field. Ordinary text
//! goes through Rune's editor so selection, IME and Undo work as usual.
use super::*;

impl Composer {
    fn tab(self) -> Option<u64> {
        match self {
            Self::Pane(tab) => Some(tab),
            _ => None,
        }
    }

    pub fn paste(
        self,
        edit: &TextEdit,
    ) -> impl Fn(&mut State, &rune::ClipboardContent, &mut Tx) -> bool + 'static {
        let model = edit.model_id();
        move |s, data, tx| {
            if self
                .draft_in(&s.model)
                .is_none_or(|d| d.model_id() != model)
            {
                // A paired terminal only accepts text.
                return !data.files().is_empty();
            }
            if !data.files().is_empty() {
                match self {
                    Self::Start => first::drop_files(s, data.files(), tx),
                    _ => drop_files(s, data.files(), self.tab(), tx),
                }
                return true;
            }
            if !data.text().is_empty() {
                return false;
            }
            let Some(image) = data.image() else {
                return false;
            };
            if image.png().len() as u64 > MAX_BYTES {
                s.model.error = "The pasted image exceeds the 10 MB limit.".into();
                return true;
            }
            let page = match self {
                Self::Start => {
                    first::paste_png(s, image.png().to_vec(), tx);
                    return true;
                }
                Self::Main => s.model.page.clone(),
                Self::Pane(_) => {
                    let Some(d) = s.model.pane_chat() else {
                        return true;
                    };
                    Page::Chat(d.id.clone())
                }
            };
            if s.can_paste_image(&page, self.tab()) {
                Pending::start(s, page, self, model).received(s, Some(image.png().to_vec()));
            }
            true
        }
    }
}

pub fn paste_image(s: &mut State, page: Page, tab: Option<u64>, tx: &mut Tx) {
    let composer = tab.map_or(Composer::Main, Composer::Pane);
    let Some(model) = composer.draft_in(&s.model).map(TextEdit::model_id) else {
        return;
    };
    let pending = Pending::start(s, page, composer, model);
    tx.focus_when_shown(composer.key(), false);
    tx.read_clipboard_format("image/png", move |s: &mut State, data, _| {
        pending.received(s, data)
    })
}

// Never send a message without the screenshot just pasted, or attach a
// delayed receipt to another draft, even if it reuses the same field key.
struct Pending {
    page: Page,
    composer: Composer,
    model: u64,
}

impl Pending {
    fn start(s: &mut State, page: Page, composer: Composer, model: u64) -> Self {
        *s.staging_images.entry(model).or_default() += 1;
        Self {
            page,
            composer,
            model,
        }
    }

    fn current(&self, s: &State) -> bool {
        s.can_paste_image(&self.page, self.composer.tab())
            && self
                .composer
                .draft_in(&s.model)
                .is_some_and(|d| d.model_id() == self.model)
    }

    fn received(self, s: &mut State, data: Option<Vec<u8>>) {
        let Some(bytes) = data.filter(|_| self.current(s)) else {
            self.finish(
                s,
                Err(std::io::Error::other(
                    "Copy an image before choosing Paste Image.",
                )),
            );
            return;
        };
        if let Some(handle) = s.menu_handle.clone() {
            std::thread::spawn(move || {
                let result = clipboard_file(&bytes);
                handle.update(move |s, _| self.finish(s, result))
            });
        } else {
            self.finish(s, clipboard_file(&bytes))
        }
    }

    fn finish(self, s: &mut State, result: std::io::Result<tempfile::TempPath>) {
        if let Some(n) = s.staging_images.get_mut(&self.model) {
            *n -= 1;
            if *n == 0 {
                s.staging_images.remove(&self.model);
            }
        }
        if !self.current(s) {
            return;
        }
        match result {
            Ok(file) => s.attach_clipboard_image(self.page, file),
            Err(error) => s.model.error = error.to_string(),
        }
    }
}

impl State {
    pub fn staging_image(&self, edit: &TextEdit) -> bool {
        self.staging_images.contains_key(&edit.model_id())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rune::{ClipboardContent, ClipboardImage};

    fn shot() -> ClipboardImage {
        ClipboardImage::from_rgba(1, 1, &[1, 2, 3, 255]).unwrap()
    }

    #[test]
    fn fields_handle_file_urls_first_then_text_then_screenshots() {
        for place in [Composer::Main, Composer::Start, Composer::Pane(1)] {
            let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
            rt.update(|s, tx| {
                match place {
                    Composer::Main => preview::workspace(s),
                    Composer::Start => {
                        preview::dashboard(s);
                        s.act(Action::Show(Sheet::Task), tx);
                        s.model.form.agent = Agent::Codex;
                    }
                    Composer::Pane(_) => preview::pane_thread(s),
                }
                tx.focus_when_shown(place.key(), false);
            });
            rt.frame(0.);
            rt.frame(0.1);
            rt.click(place.key());
            rt.frame(0.);
            rt.paste_content(ClipboardContent::new("a caption").with_image(shot()));
            rt.frame(0.);
            assert_eq!(
                place.draft_in(&rt.state.model).unwrap().text,
                "a caption",
                "{place:?}"
            );
            rt.paste_content(ClipboardContent::new("").with_image(shot()));
            rt.frame(0.);
            rt.paste_content(
                ClipboardContent::new("File icon")
                    .with_files(["/tmp/test.rs".into(), "/tmp/test.png".into()])
                    .with_image(shot()),
            );
            rt.frame(0.);
            let m = &rt.state.model;
            let text = &place.draft_in(m).unwrap().text;
            assert!(
                text.contains("@/tmp/test.rs") && !text.contains("File icon"),
                "{place:?} {text}"
            );
            let images = match place {
                Composer::Main => m.images(),
                Composer::Start => m.form.start_images(),
                Composer::Pane(_) => &m.images[&Page::Chat("tests".into())],
            };
            assert_eq!(images.len(), 2, "{place:?}");
            assert_eq!(std::fs::read(&images[0].path).unwrap(), shot().png());
            assert_eq!(images[1].path, std::path::Path::new("/tmp/test.png"));
            assert!(rt.state.staging_images.is_empty());
        }
    }

    #[test]
    fn clipboard_result_cannot_cross_an_editor_replacement() {
        let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
        rt.update(|s, tx| {
            preview::workspace(s);
            s.model.work.draft = TextEdit::new("original");
            paste_image(s, s.model.page.clone(), None, tx);
            assert!(s.staging_image(&s.model.work.draft));
            s.act(Action::Send, tx);
            assert!(!s.model.requests.busy);
            s.model.work.draft = TextEdit::new("new");
            assert!(!s.staging_image(&s.model.work.draft));
        });
        let pending = rt.take_clipboard_read_requests();
        assert_eq!(pending.len(), 1);
        assert!(rt.complete_clipboard_format_read(pending[0].id, Some(shot().png().to_vec())));
        rt.frame(0.);
        assert!(rt.state.staging_images.is_empty());
        assert!(rt.state.model.images().is_empty());
        assert_eq!(rt.state.model.work.draft.text, "new");
        assert!(rt.state.model.error.is_empty());
    }
}
