//! Pictures and videos put in what is written: dropped on its box, pasted or picked. Each is uploaded as GitHub's own page does,
//! with words in its place until its address comes.
use super::*;
use std::path::PathBuf;

/// What GitHub shows as a player: its address stands alone.
fn is_video(name: &str) -> bool {
    matches!(data::extension(name).as_str(), ".mp4" | ".mov" | ".webm")
}
fn named(path: PathBuf) -> (PathBuf, String) {
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    (path, name)
}

impl Review {
    pub(super) fn pick_files(&mut self, id: usize) {
        self.call("files.pick", json!({}), move |p, answer| {
            let paths: Vec<PathBuf> = answer.ok().and_then(|v| serde_json::from_value(v["paths"].clone()).ok()).unwrap_or_default();
            p.attach(id, paths)
        })
    }
    pub(super) fn attach(&mut self, id: usize, paths: Vec<PathBuf>) {
        self.add_files(id, paths.into_iter().map(named).collect())
    }
    fn may_add(&self) -> bool {
        self.talk.as_ref().filter(|t| !t.brief).map(|t| t.can_write).or(self.data.as_ref().map(|d| d.can_write)).unwrap_or(false)
    }
    fn add_files(&mut self, id: usize, files: Vec<(PathBuf, String)>) {
        let may = self.may_add();
        let Some(editor) = self.editors.iter_mut().find(|e| e.id == id && !e.sending) else { return };
        if files.is_empty() {
            return;
        }

        if !may {
            editor.error = Some("Adding files needs write access to this repository.".into());
            return;
        }
        (editor.error, editor.preview) = (None, None);
        editor.uploading += files.len();
        let field = &editor.text;
        let (all, range) = (field.edit.text.to_string(), field.selected_range());
        let mut marks: Vec<String> = Vec::new();
        for (_, name) in &files {
            // One mark for each, though two have one name.
            let mark = (1..)
                .map(|n| {
                    if n == 1 {
                        format!("![Uploading {}…]()", plain(name))
                    } else {
                        format!("![Uploading {} ({n})…]()", plain(name))
                    }
                })
                .find(|mark| !all.contains(mark.as_str()) && !marks.contains(mark))
                .unwrap_or_default();
            marks.push(mark);
        }
        let made = marks.join("\n");
        let caret = range.start + made.len();
        self.set_words(id, format!("{}{made}{}", &all[..range.start], &all[range.end..]), caret..caret);

        for ((path, name), mark) in files.into_iter().zip(marks) {
            self.call("pullRequests.upload", json!({ "path": path, "name": name }), move |p, answer| {
                let answer = answer.and_then(|said| {
                    said["url"].as_str().map(str::to_string).ok_or_else(|| format!("{name} was not taken by GitHub."))
                });
                p.added(id, &path, &name, &mark, answer)
            });
        }
    }
    /// A file is there, or is not: its address takes the place of its mark, wherever that is by now.
    fn added(&mut self, id: usize, path: &std::path::Path, name: &str, mark: &str, answer: std::result::Result<String, String>) {
        // Shown as it is here, without asking GitHub for it.
        if let (Ok(url), false) = (&answer, is_video(name))
            && let Ok(bytes) = std::fs::read(path)
        {
            self.picture(url, &bytes)
        }

        let Some(editor) = self.editors.iter_mut().find(|e| e.id == id) else { return };
        editor.uploading = editor.uploading.saturating_sub(1);
        let link = match answer {
            Ok(url) if is_video(name) => url,
            Ok(url) => format!("![{}]({url})", plain(name.rsplit_once('.').map_or(name, |(stem, _)| stem))),
            Err(said) => {
                editor.error = Some(said);
                String::new()
            }
        };
        let (field, previewed) = (&editor.text, editor.preview.is_some());
        let (all, range) = (field.edit.text.to_string(), field.selected_range());
        // Deleted meanwhile: it is not wanted.
        let Some(at) = all.find(mark) else { return };
        let moved = |caret: usize| if caret <= at { caret } else { at + link.len() + caret.saturating_sub(at + mark.len()) };
        self.set_words(id, format!("{}{link}{}", &all[..at], &all[at + mark.len()..]), moved(range.start)..moved(range.end));
        if previewed {
            self.show_preview(id, true)
        }
    }
    fn set_words(&mut self, id: usize, words: String, caret: std::ops::Range<usize>) {
        let Some(editor) = self.editors.iter_mut().find(|e| e.id == id) else { return };

        editor.text.set(words);
        editor.text.set_selected_range(caret);
    }
    /// What stands at the foot of a box that files can be put in.
    pub(super) fn files_foot(&self, editor: &Editor) -> Option<Card> {
        let (h, id) = (&self.hub, editor.id);
        self.may_add().then(|| {
            div()
                .called(("files", id))
                .horizontal()
                .items_center()
                .gap(6.)
                .h(28.)
                .px(10.)
                .text_size(12.)
                .text_color(h.muted)
                .child(oct("paperclip", 14., h.muted))
                .child(if editor.uploading > 0 { "Uploading your files…" } else { "Paste, drop, or click to add files" })
                .when(editor.uploading == 0 && !editor.sending, |d| {
                    d.cursor_pointer().hover(|s| s.text_color(h.fg)).on_click(action(move |p| p.pick_files(id)))
                })
        })
    }
}
/// A name with nothing in it that would end the words of a link.
fn plain(name: &str) -> String {
    name.replace(['[', ']', '\\', '\n'], " ").trim().to_string()
}
