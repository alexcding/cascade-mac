//! Sequential revision-checked saves. A conflict stops the sequence and keeps
//! every unsaved buffer. The editor can still change while its PUT is in flight.
use super::*;
pub mod changes;
pub mod history;
mod find;
mod folder;
pub mod outline;
use crate::model::Document;
use cascade_chat_view::editor::{Editor, Look};
pub use find::Finder;
pub use folder::{Crumb, FolderCard, TreeSize};
impl Document {
    pub fn load(&mut self, text: &str, revision: &str, read_only: bool) {
        self.revision = revision.into();
        self.buffer = Some(Box::new(Editor::new(
            text,
            &self.filename,
            read_only,
            Look::default(),
            || {},
        )));
    }
    pub fn writable(&self) -> bool {
        !self.revision.is_empty() && self.buffer.as_ref().is_some_and(|b| b.writable())
    }
    pub fn dirty(&self) -> bool {
        self.buffer.as_ref().is_some_and(|b| b.dirty())
    }
    pub fn revert(&mut self) {
        if let Some(b) = self.buffer.as_mut() {
            b.revert()
        }
    }
    pub fn edit(&self) -> Option<&TextEdit> {
        self.buffer.as_ref().map(|b| b.input())
    }
    pub fn edit_mut(&mut self) -> Option<&mut TextEdit> {
        self.buffer.as_mut().map(|b| b.input_mut())
    }
    #[cfg(test)]
    pub fn text(&self) -> &str {
        self.buffer.as_ref().map_or("", |b| b.text())
    }
    pub fn replace_text(&mut self, text: &str) {
        if self.buffer.is_none() {
            self.buffer = Some(Box::new(Editor::new(
                "",
                &self.filename,
                false,
                Look::default(),
                || {},
            )));
        }
        if let Some(b) = self.buffer.as_mut().filter(|b| b.writable()) {
            b.input_mut().replace_text_recorded(text);
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Command {
    Show,
    ShowReplace,
    ToggleReplace,
    UseSelection,
    Case,
    Words,
    Update,
    Replace,
    ReplaceAll,
    Next,
    Previous,
    Close,
    SaveAll,
    DiscardAll,
}
pub fn field_key(page: &Page, filename: &str) -> String {
    format!("editor-{page:?}-{filename}")
        .replace('%', "%25")
        .replace('/', "%2F")
}
pub fn viewport(page: &Page, filename: &str) -> String {
    format!("{}/scroll-scroll-area/scroll", field_key(page, filename))
}
impl Workspace {
    fn buffer_at(&mut self, path: &str) -> Option<&mut Document> {
        if self.doc.filename == path {
            Some(&mut self.doc)
        } else {
            self.edits.get_mut(path)
        }
    }
    pub fn saved(&mut self, path: &str, (id, revision): (u64, u64), new_revision: Option<&str>) {
        let Some(d) = self.buffer_at(path) else {
            return;
        };
        let Some(b) = d.buffer.as_mut().filter(|b| b.input().model_id() == id) else {
            return;
        };
        let Some(value) = new_revision else {
            b.cancel_submit(revision);
            return;
        };
        d.revision = value.into();
        let dirty = b.acknowledge(revision);
        if !dirty && self.doc.filename != path {
            self.edits.remove(path);
        }
    }
}
impl State {
    pub fn document_command(&mut self, c: Command, tx: &mut Tx) {
        use Command::*;
        if self.model.active_panel() == Panel::History {
            if c == Show {
                tx.focus_when_shown("history-search", false)
            }
            return;
        }
        let w = &mut self.model.work;
        match c {
            Show | ShowReplace | UseSelection => {
                if w.doc.filename.is_empty() {
                    return;
                }
                if c != UseSelection {
                    w.finding = true
                }
                if c == ShowReplace {
                    w.finder.replacing = w.doc.writable();
                }
                if let Some(input) = w.doc.edit().filter(|e| !e.selected().is_empty()) {
                    w.find = TextEdit::new(input.selected());
                }
                if c != UseSelection {
                    tx.focus_when_shown("find-file", false)
                }
            }
            ToggleReplace => {
                w.finder.replacing = !w.finder.replacing && w.doc.writable();
            }
            Close => {
                w.finding = false;
                w.finder.replacing = false;
                w.finder.clear_matches();
                tx.focus(field_key(&self.model.page, &w.doc.filename), false);
            }
            Replace | ReplaceAll => {
                if !w.finding || !w.finder.replacing {
                    return;
                }
                match w.replace_matches(c == ReplaceAll) {
                    Err(e) => self.model.error = e.into(),
                    Ok(_) if c == Replace => self.document_command(Next, tx),
                    Ok(true) => self.model.error.clear(),
                    Ok(false) => self.model.error = "No match in this file.".into(),
                }
            }
            Next | Previous | Case | Words | Update => {
                if c == Case {
                    w.finder.exact = !w.finder.exact;
                }
                if c == Words {
                    w.finder.words = !w.finder.words;
                }
                let incremental = !matches!(c, Next | Previous);
                let found = if incremental {
                    w.select_match(false, true)
                } else {
                    w.search_file(c == Previous)
                };
                if found {
                    self.model.error.clear();
                    let editor = field_key(&self.model.page, &w.doc.filename);
                    if !incremental {
                        tx.focus(editor, false);
                    }
                    // Use the editor's shaped position. A long wrapped line
                    // occupies several visual rows, even in the same file.
                    if let Some(b) = &w.doc.buffer
                        && let Some((y, top)) = b.bounds_for_byte(b.input().range().0)
                    {
                        let line = (self.model.code_size as f32 * 1.4).round();
                        if y < top + line || y > top + w.doc.height - 3. * line {
                            tx.scroll_to_instant(
                                viewport(&self.model.page, &w.doc.filename),
                                0.,
                                (y - (w.doc.height - line) / 2.).max(0.),
                            );
                        }
                    }
                } else if !incremental {
                    self.model.error = "No match in this file.".into()
                } else if self.model.error == "No match in this file." {
                    self.model.error.clear()
                }
            }
            SaveAll => {
                w.saves = w
                    .open_files
                    .iter()
                    .filter(|p| w.modified(p))
                    .cloned()
                    .collect();
                self.next_save(tx)
            }
            DiscardAll if self.model.form.sheet == Sheet::Documents => {
                w.edits.clear();
                w.doc.revert();
                self.documents_done(tx);
            }
            DiscardAll => {}
        }
    }
    fn documents_done(&mut self, tx: &mut Tx) {
        let quit = std::mem::take(&mut self.quit_after_save);
        self.act(Action::Show(Sheet::Closed), tx);
        if quit {
            tx.quit()
        }
    }
    pub fn save_file(&mut self, path: String) {
        if self.model.requests.busy {
            return;
        }
        let absolute = self.absolute(&path);
        let Some(doc) = self.model.work.buffer_at(&path) else {
            return;
        };
        if !doc.writable() {
            self.model.work.saves.clear();
            self.model.error = trf("Cannot save %@ without a writable revision.", &[&path]);
            return;
        }
        let buffer = doc.buffer.as_mut().unwrap();
        let stamp = session::draft_stamp(buffer.input());
        let body = json!({"path":absolute,"revision":doc.revision,"content":buffer.submit()});
        self.post(Write::Save(path, stamp), "/api/file", body);
    }
    pub fn next_save(&mut self, tx: &mut Tx) {
        let w = &mut self.model.work;
        while let Some(path) = w.saves.pop_front() {
            if !w.modified(&path) {
                continue;
            }
            self.save_file(path);
            return;
        }
        if self.model.form.sheet == Sheet::Documents && w.dirty_file().is_none() {
            self.documents_done(tx)
        }
    }
}

#[test]
fn repeated_find_keeps_distant_matches_visible_after_resize_and_session_change() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
    rt.update(|s, _| preview::find_file(s));
    rt.frame(0.);
    for (size, scale) in [((1000., 680.), 1.), ((760., 480.), 2.)] {
        rt.set_viewport(size, scale);
        rt.update(|s, tx| {
            if scale == 2. {
                s.model
                    .library
                    .tasks
                    .iter_mut()
                    .find(|task| task.id == "Saved routes")
                    .unwrap()
                    .worktree = "/preview/other".into();
                s.act(Action::Select(Page::Task("Saved routes".into())), tx);
                assert_eq!(s.model.page, Page::Task("Saved routes".into()));
                s.act(Action::File("QuietHours.swift".into()), tx);
                s.model.work.maximized = true;
                s.act(Action::Document(Command::Show), tx);
            }
            let w = &mut s.model.work;
            let filler = format!("// {}\n", "世界 / quiet hours ".repeat(8)).repeat(90);
            let original = format!(
                "// marker {scale}\n{filler}// marker {scale}\n{filler}// marker {scale}\n"
            );
            w.doc.load(&original, "test", false);
            w.find = TextEdit::new(format!("marker {scale}"));
        });
        rt.frame(0.);
        for (command, index) in [
            (Command::Next, 0),
            (Command::Next, 1),
            (Command::Next, 2),
            (Command::Next, 0),
            (Command::Previous, 2),
            (Command::Previous, 1),
        ] {
            rt.update(|s, tx| s.act(Action::Document(command), tx));
            for _ in 0..4 {
                rt.frame(0.016);
            }
            let w = &rt.state.model.work;
            let start = w
                .doc
                .text()
                .match_indices(&w.find.text)
                .nth(index)
                .unwrap()
                .0;
            let elements = rt.elements();
            let input = elements
                .iter()
                .find(|e| {
                    !e.exiting
                        && e.edit_range.is_some()
                        && e.path
                            .contains(&field_key(&rt.state.model.page, &w.doc.filename))
                })
                .expect("current editor");
            assert_eq!(
                input.edit_range,
                Some([start, start + w.find.text.len()]),
                "{command:?} {index} at {size:?}"
            );
            let key = viewport(&rt.state.model.page, &w.doc.filename);
            let [_, top, _, height] = elements
                .iter()
                .find(|e| !e.exiting && e.path.ends_with(&key))
                .unwrap()
                .rect;
            let [_, y, _, h] = input.caret.expect("focused editor caret");
            assert!(
                y >= top - 0.5 && y + h <= top + height + 0.5,
                "{command:?} match {index} at {size:?}: caret {y}..{} outside {top}..{}",
                y + h,
                top + height
            );
        }
    }
}

#[test]
fn hidden_file_keeps_later_edits_when_its_earlier_version_is_saved() {
    let mut s = State::new();
    preview::workspace(&mut s);
    let mut tx = Tx::default();
    s.act(Action::File("Example.rs".into()), &mut tx);
    s.model.work.doc.load("a\r\nb\r\n", "base", false);
    s.model.work.doc.replace_text("a\nc\n");
    let (client, calls) = api::test_client();
    s.api = Some(client);
    s.act(Action::Save, &mut tx);
    let first = calls.try_recv().unwrap();
    assert_eq!(first.body["content"], "a\r\nc\r\n");
    s.model.work.doc.replace_text("later\n");
    s.model.work.activate("two.rs".into());
    s.reply(first.target, Ok(json!({"revision":"next"})), &mut tx);
    let doc = &s.model.work.edits["Example.rs"];
    assert_eq!(doc.text(), "later\n");
    assert_eq!(doc.buffer.as_ref().unwrap().saved(), "a\nc\n");
    assert!(doc.dirty());
    s.model.work.activate("Example.rs".into());
    s.act(Action::Save, &mut tx);
    let second = calls.try_recv().unwrap();
    assert_eq!(second.body["revision"], "next");
    assert_eq!(second.body["content"], "later\r\n");
    s.reply(second.target, Ok(json!({"revision":"end"})), &mut tx);
    assert!(!s.model.work.doc.dirty());
}

#[test]
fn line_comments_and_revert_share_the_undo_history_of_the_file() {
    let mut d = Document {
        filename: "main.rs".into(),
        ..Default::default()
    };
    d.load(
        "fn main() {\n    let a = 1;\n    let b = 2;\n}\n",
        "r",
        false,
    );
    let b = d.buffer.as_mut().unwrap();
    b.input_mut().set_selection(12, 42);
    b.toggle_comment();
    assert!(b.text().contains("    // let a") && b.text().contains("    // let b"));
    b.input_mut().undo();
    assert!(!b.dirty());
    b.input_mut().redo();
    assert!(b.dirty());
    d.revert();
    assert!(!d.dirty());
    d.edit_mut().unwrap().undo();
    assert!(d.dirty());
}
