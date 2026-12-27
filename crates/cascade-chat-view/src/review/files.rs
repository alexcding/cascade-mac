//! Pictures and videos put in what is written: dropped on its box, pasted or picked. Each is uploaded as GitHub's own page does,
//! with words in its place until its address comes.
use super::*;
use std::path::PathBuf;

/// What GitHub shows as a player: its address stands alone.
fn is_video(name: &str) -> bool { matches!(data::extension(name).as_str(), ".mp4" | ".mov" | ".webm") }
/// The files on the clipboard, or its picture when there are no words beside it, which are what was meant then. A picture is
/// written to a file first, with the name it goes by.
fn pasted(item: &ClipboardItem) -> Vec<(PathBuf, String)> {
    let paths: Vec<PathBuf> = item.entries().iter().filter_map(|e| match e { ClipboardEntry::ExternalPaths(paths) => Some(paths.paths().to_vec()), _ => None }).flatten().collect();
    if !paths.is_empty() { return paths.into_iter().map(named).collect() }
    if item.text().is_some_and(|text| !text.trim().is_empty()) { return Vec::new() }
    let Some(image) = item.entries().iter().find_map(|e| match e { ClipboardEntry::Image(image) => Some(image), _ => None }) else { return Vec::new() };
    let kind = image.format.extension();
    static MADE: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
    let path = std::env::temp_dir().join(format!("{PASTED}{}-{}.{kind}", std::process::id(), MADE.fetch_add(1, std::sync::atomic::Ordering::Relaxed)));
    if std::fs::write(&path, &image.bytes).is_err() { return Vec::new() }
    vec![(path, format!("image.{kind}"))]
}
const PASTED: &str = "cascade-pasted-";
fn named(path: PathBuf) -> (PathBuf, String) { let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(); (path, name) }

impl Review {
    pub(super) fn drops(me: &Me, id: usize) -> impl Fn(&ExternalPaths, &mut Window, &mut App) + 'static {
        let me = me.clone();
        move |paths, window, cx| { let files = paths.paths().iter().cloned().map(named).collect(); _ = me.update(cx, |p, cx| p.add_files(id, files, window, cx)) }
    }
    /// Whether what was pasted is files, which are taken; words go on into the box.
    pub(super) fn pastes(me: &Me, id: usize) -> impl Fn(&ClipboardItem, &mut Window, &mut App) -> bool + 'static {
        let me = me.clone();
        move |item, window, cx| {
            let files = pasted(item);
            if files.is_empty() { return false }
            // The box is still at work on the paste.
            let me = me.clone();
            window.defer(cx, move |window, cx| _ = me.update(cx, |p, cx| p.add_files(id, files, window, cx)));
            true
        }
    }
    /// Has the app ask for files.
    pub(super) fn pick_files(&mut self, id: usize, window: &mut Window) {
        let root = window.window_handle();
        self.call("files.pick", json!({}), move |_, answer, cx| {
            let paths: Vec<PathBuf> = answer.ok().and_then(|said| serde_json::from_value(said["paths"].clone()).ok()).unwrap_or_default();
            Self::in_window(root, cx, move |p, window, cx| p.add_files(id, paths.into_iter().map(named).collect(), window, cx))
        });
    }
    /// An answer comes with no window, which a box's words are changed in.
    fn in_window(root: AnyWindowHandle, cx: &mut Context<Self>, then: impl FnOnce(&mut Self, &mut Window, &mut Context<Self>) + 'static) {
        let me = cx.entity().downgrade();
        cx.defer(move |cx| _ = root.update(cx, |_, window, cx| me.update(cx, |p, cx| then(p, window, cx))))
    }

    fn may_add(&self) -> bool { self.talk.as_ref().filter(|t| !t.brief).map(|t| t.can_write).or(self.data.as_ref().map(|d| d.can_write)).unwrap_or(false) }
    fn add_files(&mut self, id: usize, files: Vec<(PathBuf, String)>, window: &mut Window, cx: &mut Context<Self>) {
        let may = self.may_add();
        let Some(editor) = self.editors.iter_mut().find(|e| e.id == id && !e.sending) else { return };
        if files.is_empty() { return }
        cx.notify();
        if !may { editor.error = Some("Adding files needs write access to this repository.".into()); return }
        (editor.error, editor.preview) = (None, None);
        editor.uploading += files.len();
        let field = editor.text.clone();
        let (all, range) = (field.read(cx).value().to_string(), field.read(cx).selected_range());
        let mut marks: Vec<String> = Vec::new();
        for (_, name) in &files {
            // One mark for each, though two have one name.
            let mark = (1..).map(|n| if n == 1 { format!("![Uploading {}…]()", plain(name)) } else { format!("![Uploading {} ({n})…]()", plain(name)) }).find(|mark| !all.contains(mark.as_str()) && !marks.contains(mark)).unwrap_or_default();
            marks.push(mark);
        }
        let made = marks.join("\n");
        let caret = range.start + made.len();
        self.set_words(id, format!("{}{made}{}", &all[..range.start], &all[range.end..]), caret..caret, window, cx);
        let root = window.window_handle();
        for ((path, name), mark) in files.into_iter().zip(marks) {
            self.call("pullRequests.upload", json!({ "path": path, "name": name }), move |_, answer, cx| {
                let answer = answer.and_then(|said| said["url"].as_str().map(str::to_string).ok_or_else(|| format!("{name} was not taken by GitHub.")));
                Self::in_window(root, cx, move |p, window, cx| p.added(id, &path, &name, &mark, answer, window, cx))
            });
        }
    }
    /// A file is there, or is not: its address takes the place of its mark, wherever that is by now.
    fn added(&mut self, id: usize, path: &std::path::Path, name: &str, mark: &str, answer: std::result::Result<String, String>, window: &mut Window, cx: &mut Context<Self>) {
        // Shown as it is here, without asking GitHub for it.
        if let (Ok(url), false) = (&answer, is_video(name)) && let Ok(bytes) = std::fs::read(path) { self.picture(url, &bytes, cx) }
        if path.file_name().is_some_and(|n| n.to_string_lossy().starts_with(PASTED)) { _ = std::fs::remove_file(path); }
        cx.notify();
        let Some(editor) = self.editors.iter_mut().find(|e| e.id == id) else { return };
        editor.uploading = editor.uploading.saturating_sub(1);
        let link = match answer {
            Ok(url) if is_video(name) => url,
            Ok(url) => format!("![{}]({url})", plain(name.rsplit_once('.').map_or(name, |(stem, _)| stem))),
            Err(said) => { editor.error = Some(said); String::new() }
        };
        let (field, previewed) = (editor.text.clone(), editor.preview.is_some());
        let (all, range) = (field.read(cx).value().to_string(), field.read(cx).selected_range());
        // Deleted meanwhile: it is not wanted.
        let Some(at) = all.find(mark) else { return };
        let moved = |caret: usize| if caret <= at { caret } else { at + link.len() + caret.saturating_sub(at + mark.len()) };
        self.set_words(id, format!("{}{link}{}", &all[..at], &all[at + mark.len()..]), moved(range.start)..moved(range.end), window, cx);
        if previewed { self.show_preview(id, true, cx) }
    }
    fn set_words(&mut self, id: usize, words: String, caret: std::ops::Range<usize>, window: &mut Window, cx: &mut Context<Self>) {
        let Some(editor) = self.editors.iter().find(|e| e.id == id) else { return };
        editor.empty.set(words.trim().is_empty());
        editor.text.update(cx, |s, cx| { s.set_value(words, window, cx); s.set_selected_range(caret, cx) });
    }
    /// What stands at the foot of a box that files can be put in.
    pub(super) fn files_foot(&self, me: &Me, editor: &Editor) -> Option<impl IntoElement + use<>> {
        let (h, id) = (&self.hub, editor.id);
        self.may_add().then(|| div().called(("files", id)).flex().items_center().gap(px(6.)).h(px(28.)).px(px(10.)).text_size(px(12.)).text_color(h.muted).child(oct("paperclip", 14., h.muted))
            .child(if editor.uploading > 0 { "Uploading your files…" } else { "Paste, drop, or click to add files" })
            .when(editor.uploading == 0 && !editor.sending, |d| d.cursor_pointer().hover(|s| s.text_color(h.fg)).on_click(on(me, move |p, w, _| p.pick_files(id, w)))))
    }
}
/// A name with nothing in it that would end the words of a link.
fn plain(name: &str) -> String { name.replace(['[', ']', '\\', '\n'], " ").trim().to_string() }
