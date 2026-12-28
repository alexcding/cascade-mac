//! A draft belongs to the Start page. The files survive switching between
//! Project and Chat. Results from a picker opened on an old page do not.
use super::*;
use rune::machine::Attempt;

pub struct First {
    pub(super) id: Attempt,
    pub(super) images: Vec<Image>,
    staging: bool,
}

impl First {
    pub fn remove(&mut self, path: &std::path::Path) {
        self.images.retain(|img| img.path != path);
    }
    pub fn new(id: Attempt, last: Option<Box<Self>>) -> Box<Self> {
        let images = last.map(|d| d.images).unwrap_or_default();
        Box::new(Self {
            id,
            images,
            staging: false,
        })
    }
}

impl Form {
    pub fn start_images(&self) -> &[Image] {
        self.first.as_ref().map_or(&[], |f| &f.images)
    }
    pub fn take_start_images(&mut self) -> Vec<Image> {
        self.first
            .as_mut()
            .map(|f| std::mem::take(&mut f.images))
            .unwrap_or_default()
    }
    pub fn staging(&self) -> bool {
        self.first.as_ref().is_some_and(|f| f.staging)
    }
    pub fn attachable(&self) -> bool {
        self.start() && self.agent != Agent::Shell && !self.staging()
    }
    pub fn task_message(&self) -> String {
        let mut prompt = self.name.text.trim().to_owned();
        if !self.start_images().is_empty() {
            if !prompt.is_empty() {
                prompt.push(' ');
            }
            let paths = self.start_images().iter().map(|i| i.path.clone()).collect();
            prompt.push_str(&mentions(paths));
        }
        prompt
    }
}

#[derive(Clone)]
struct Source {
    id: Attempt,
    project: String,
    agent: Agent,
}
impl Source {
    fn current(m: &Model) -> Option<Self> {
        let f = &m.form;
        if m.requests.busy || !f.attachable() {
            return None;
        }
        Some(Self {
            id: f.first.as_ref()?.id,
            project: f.project.clone(),
            agent: f.agent,
        })
    }
    fn valid(&self, m: &Model) -> bool {
        m.form.first.as_ref().is_some_and(|f| f.id == self.id)
            && m.form.project == self.project
            && m.form.agent == self.agent
            && !m.requests.busy
            && m.form.start()
    }
}

pub fn menu(m: &Model, tx: &mut Tx) {
    let Some(source) = Source::current(m) else {
        return;
    };
    let menu = PopupMenu::new()
        .item(PopupItem::new("images", "Attach Images…").symbol("photo"))
        .item(PopupItem::new("paste", "Paste Image").symbol("doc.on.clipboard"))
        .item(PopupItem::new("paths", "Mention Files or Folders…").symbol("paperclip"));
    tx.popup_menu(menu, "start-attach", move |s: &mut State, pick, tx| {
        if !source.valid(&s.model) || !s.model.form.attachable() {
            return;
        }
        let options = match pick {
            Some("paste") => {
                paste(s, tx);
                return;
            }
            Some("images") => {
                FileDialogOptions::new().filter("Images", &["png", "jpg", "jpeg", "gif", "webp"])
            }
            Some("paths") => FileDialogOptions::new().allow_directories(true),
            _ => return,
        };
        let mention = pick == Some("paths");
        tx.open_files(options, move |s: &mut State, result, tx| {
            if !source.valid(&s.model) || !s.model.form.attachable() {
                return;
            }
            match result {
                Ok(Some(paths)) if mention => insert(s, paths, tx),
                Ok(Some(paths)) => drop_files(s, &paths, tx),
                Err(e) => s.model.error = e.to_string(),
                _ => {}
            }
        });
    });
}

fn insert(s: &mut State, paths: Vec<PathBuf>, tx: &mut Tx) {
    let draft = &mut s.model.form.name;
    let (a, b) = draft.range();
    let text = format!(
        "{}{}{}",
        if draft.text[..a].ends_with(|c: char| !c.is_whitespace()) {
            " "
        } else {
            ""
        },
        mentions(paths),
        if draft.text[b..].starts_with(char::is_whitespace) {
            ""
        } else {
            " "
        }
    );
    draft.insert(&text);
    s.edit_task(tx);
    tx.focus_when_shown("start-field", false);
}

pub fn drop_files(s: &mut State, paths: &[PathBuf], tx: &mut Tx) {
    if !s.model.form.attachable() || s.model.requests.busy {
        return;
    }
    let (images, files): (Vec<_>, Vec<_>) = paths.iter().cloned().partition(|p| image_path(p));
    if !files.is_empty() {
        insert(s, files, tx);
    }
    if !images.is_empty() {
        attach(s, images, None, tx);
    }
}

fn attach(s: &mut State, images: Vec<PathBuf>, file: Option<tempfile::TempPath>, tx: &mut Tx) {
    s.edit_task(tx);
    let Some(f) = s.model.form.first.as_mut() else {
        return;
    };
    let start = f.images.len();
    add(&mut f.images, images, &mut s.model.error);
    if let Some(image) = f.images.get_mut(start) {
        image.clipboard = file;
        let id = f.id;
        s.preview_selection(Selection::Start(id), start);
    }
    tx.focus_when_shown("start-field", false);
}

fn finish(
    s: &mut State,
    source: &Source,
    result: std::io::Result<tempfile::TempPath>,
    tx: &mut Tx,
) {
    if let Some(f) = &mut s.model.form.first
        && f.id == source.id
    {
        f.staging = false;
    }
    if !source.valid(&s.model) {
        return;
    }
    match result {
        Ok(file) => attach(s, vec![file.to_path_buf()], Some(file), tx),
        Err(e) => s.model.error = e.to_string(),
    }
}

pub fn paste(s: &mut State, tx: &mut Tx) {
    let Some(source) = Source::current(&s.model) else {
        return;
    };
    s.model.form.first.as_mut().unwrap().staging = true;
    s.edit_task(tx);
    tx.read_clipboard_format("image/png", move |s: &mut State, data, tx| {
        let Some(bytes) = data else {
            finish(
                s,
                &source,
                Err(std::io::Error::other(
                    "Copy an image before choosing Paste Image.",
                )),
                tx,
            );
            return;
        };
        if !source.valid(&s.model) {
            finish(
                s,
                &source,
                Err(std::io::Error::other("The composer changed.")),
                tx,
            );
            return;
        }
        write_png(s, source, bytes, tx)
    });
}

pub(super) fn paste_png(s: &mut State, bytes: Vec<u8>, tx: &mut Tx) {
    let Some(source) = Source::current(&s.model) else {
        return;
    };
    s.model.form.first.as_mut().unwrap().staging = true;
    s.edit_task(tx);
    write_png(s, source, bytes, tx)
}

fn write_png(s: &mut State, source: Source, bytes: Vec<u8>, tx: &mut Tx) {
    if let Some(handle) = s.menu_handle.clone() {
        std::thread::spawn(move || {
            let file = clipboard_file(&bytes);
            handle.update(move |s, tx| finish(s, &source, file, tx))
        });
    } else {
        finish(s, &source, clipboard_file(&bytes), tx);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn start(sheet: Sheet) -> (State, Tx) {
        let mut s = State::new();
        preview::dashboard(&mut s);
        let mut tx = Tx::default();
        s.act(Action::Show(sheet), &mut tx);
        s.model.form.agent = Agent::Codex;
        s.model.form.model = TextEdit::new("gpt-5.5");
        (s, tx)
    }

    fn png() -> tempfile::TempPath {
        use base64::{Engine as _, engine::general_purpose::STANDARD};
        let bytes=STANDARD.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=").unwrap();
        clipboard_file(&bytes).unwrap()
    }

    #[test]
    fn mode_switch_preserves_files_and_retires_a_pending_clipboard_result() {
        let (mut s, mut tx) = start(Sheet::Task);
        let first = png();
        let path = first.to_path_buf();
        let source = Source::current(&s.model).unwrap();
        finish(&mut s, &source, Ok(first), &mut tx);
        s.model.form.first.as_mut().unwrap().staging = true;
        assert!(!s.model.form.complete());
        s.act(Action::Show(Sheet::Chat), &mut tx);
        assert!(!s.model.form.staging());
        let late = png();
        let stale = late.to_path_buf();
        finish(&mut s, &source, Ok(late), &mut tx);
        assert!(!stale.exists());
        assert_eq!(s.model.form.start_images().len(), 1);
        assert!(path.exists());
        s.act(Action::RemoveFirstImage(path.clone()), &mut tx);
        assert!(s.model.form.start_images().is_empty());
        assert!(!path.exists());
    }

    #[test]
    fn first_cli_prompt_carries_quoted_images_and_inserted_paths_without_changing_branch() {
        let (mut s, mut tx) = start(Sheet::Task);
        let image = png();
        let path = image.to_path_buf();
        s.model.form.name = TextEdit::new("Compare tiles");
        s.model.form.name.set_caret(8);
        drop_files(
            &mut s,
            &["/tmp/old maps".into(), path.clone(), path.clone()],
            &mut tx,
        );
        assert_eq!(s.model.form.name.text, "Compare @\"/tmp/old maps\" tiles");
        assert_eq!(s.model.form.start_images().len(), 1);
        let prompt = s.model.form.task_message();
        assert!(prompt.ends_with(&mentions(vec![path.clone()])));
        assert!(!s.model.form.task_branch().contains("pasted"));
        let mut cmd = portable_pty::CommandBuilder::new("dummy");
        s.model.task_launch().append(Agent::Codex, &mut cmd);
        assert_eq!(cmd.get_argv().last().unwrap().to_string_lossy(), prompt);
        let (api, rx) = api::test_client();
        s.api = Some(api);
        s.act(Action::Submit, &mut tx);
        let req = rx.try_recv().unwrap();
        assert!(matches!(&req.target,Target::CheckImages(Write::Task(_),files) if files==&[path]));
        assert_eq!(req.path, "/api/sessions");
    }

    #[test]
    fn image_only_first_chat_uploads_before_turn_and_retries_in_the_same_thread() {
        let (mut s, mut tx) = start(Sheet::Chat);
        let source = Source::current(&s.model).unwrap();
        let file = png();
        let path = file.to_path_buf();
        finish(&mut s, &source, Ok(file), &mut tx);
        let (api, rx) = api::test_client();
        s.api = Some(api);
        s.preview = false;
        s.act(Action::Submit, &mut tx);
        let Target::CheckImages(Write::Chat(id), images) = rx.try_recv().unwrap().target else {
            panic!("new thread must check files")
        };
        check_images(&images).unwrap();
        assert_eq!(images, std::slice::from_ref(&path));
        s.reply(
            Target::Write(Write::Chat(id.clone())),
            Ok(json!({})),
            &mut tx,
        );
        let threads = rx.try_recv().unwrap();
        s.reply(
            threads.target,
            Ok(json!([{"id":id,"title":"New thread"}])),
            &mut tx,
        );
        let upload = rx
            .try_iter()
            .find(|r| matches!(r.target, Target::Write(Write::Upload(_))))
            .expect("upload on image-only first turn");
        assert!(path.exists());
        s.reply(upload.target, Err("No space".into()), &mut tx);
        assert_eq!(s.model.page, Page::Chat(id.clone()));
        assert_eq!(s.model.images().len(), 1);
        s.act(Action::Send, &mut tx);
        let retry = rx.try_recv().unwrap();
        assert!(matches!(&retry.target,Target::Write(Write::Upload(u)) if u.thread==id));
        s.reply(
            retry.target,
            Ok(json!({"id":"test","type":"image"})),
            &mut tx,
        );
        let send = rx.try_recv().unwrap();
        let command = &send.body["params"]["command"];
        assert_eq!(command["type"], "thread.turn.start");
        assert_eq!(command["threadId"], id);
        assert_eq!(command["message"]["text"], "");
        assert_eq!(command["message"]["attachments"][0]["id"], "test");
        s.reply(send.target, Ok(json!({})), &mut tx);
        assert!(!path.exists());
    }

    #[test]
    fn staged_shell_and_invalid_files_cannot_create_empty_conversations() {
        let (mut s, mut tx) = start(Sheet::Task);
        let source = Source::current(&s.model).unwrap();
        let file = png();
        let path = file.to_path_buf();
        std::fs::write(&path, b"text").unwrap();
        finish(&mut s, &source, Ok(file), &mut tx);
        assert!(check_images(std::slice::from_ref(&path)).is_err());
        let (api, rx) = api::test_client();
        s.api = Some(api);
        s.model.form.agent = Agent::Shell;
        s.act(Action::Submit, &mut tx);
        assert!(rx.try_recv().is_err());
        s.model.form.agent = Agent::Claude;
        s.model.form.first.as_mut().unwrap().staging = true;
        s.act(Action::Submit, &mut tx);
        assert!(rx.try_recv().is_err());
        s.act(Action::Show(Sheet::Closed), &mut tx);
        assert!(!path.exists());
    }
}
