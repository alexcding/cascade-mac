//! The native pickers are scoped to the chat that opened them.
use super::*;
mod clipboard;
pub use clipboard::paste_image;
pub mod first;
pub mod suggestions;
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Composer {
    Main,
    Start,
    Pane(u64),
}

impl Composer {
    pub fn key(self) -> &'static str {
        match self {
            Self::Main => "draft",
            Self::Start => "start-field",
            Self::Pane(_) => "pane-draft",
        }
    }
}

use rune::{FileDialogOptions, PopupItem, PopupMenu};
use std::path::PathBuf;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Picker {
    Add,
    Permission,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Choice {
    Plan(bool),
    FullAccess(bool),
}

pub fn show(m: &Model, picker: Picker, tx: &mut Tx) {
    let Some(thread) = m
        .thread()
        .or_else(|| m.task_composer().then_some(&Value::Null))
    else {
        return;
    };
    let page = m.page.clone();
    let plan = thread["interactionMode"] == "plan";
    let full = thread["runtimeMode"] == "full-access";
    let (menu, anchor) = match picker {
        Picker::Add if m.task_composer() => (
            PopupMenu::new()
                .item(PopupItem::new("images", "Attach Images…").symbol("photo"))
                .item(PopupItem::new("paste-image", "Paste Image").symbol("doc.on.clipboard"))
                .item(PopupItem::new("paths", "Mention Files or Folders…").symbol("paperclip")),
            "attach",
        ),
        Picker::Add => (
            PopupMenu::new()
                .item(PopupItem::new("images", "Attach Images…").symbol("photo"))
                .item(PopupItem::new("paste-image", "Paste Image").symbol("doc.on.clipboard"))
                .item(PopupItem::new("paths", "Mention Files or Folders…").symbol("paperclip"))
                .separator()
                .item(
                    PopupItem::new("plan", "Plan mode")
                        .symbol("checklist")
                        .checked(plan),
                ),
            "attach",
        ),
        Picker::Permission => (
            PopupMenu::new()
                .item(
                    PopupItem::new("ask", "Ask first")
                        .symbol("hand.raised")
                        .checked(!full),
                )
                .item(
                    PopupItem::new("full", "Full access without approval")
                        .symbol("exclamationmark.shield")
                        .checked(full),
                ),
            "permission",
        ),
    };
    tx.popup_menu(menu, anchor, move |s: &mut State, pick, tx| {
        if s.model.page != page || s.model.requests.busy {
            return;
        }
        match pick {
            Some("plan") => s.act(Action::Choose(Choice::Plan(!plan)), tx),
            Some("ask") if full => s.act(Action::Choose(Choice::FullAccess(false)), tx),
            Some("full") if !full => s.act(Action::Choose(Choice::FullAccess(true)), tx),
            Some("paste-image") => paste_image(s, page, None, tx),
            Some("images") => tx.open_files(
                FileDialogOptions::new().filter("Images", &["png", "jpg", "jpeg", "gif", "webp"]),
                move |s: &mut State, result, tx| {
                    if s.model.page != page {
                        return;
                    }
                    match result {
                        Ok(Some(paths)) => s.act(Action::AttachImages(paths), tx),
                        Err(e) => s.model.error = e.to_string(),
                        _ => {}
                    }
                    tx.focus_when_shown("draft", false)
                },
            ),
            Some("paths") => tx.open_files(
                FileDialogOptions::new().allow_directories(true),
                move |s: &mut State, result, tx| {
                    if s.model.page != page {
                        return;
                    }
                    match result {
                        Ok(Some(paths)) => s.act(Action::Mention(mentions(paths)), tx),
                        Err(e) => s.model.error = e.to_string(),
                        _ => {}
                    }
                    tx.focus_when_shown("draft", false)
                },
            ),
            _ => {}
        }
    });
}

pub(crate) fn mentions(paths: Vec<PathBuf>) -> String {
    paths
        .iter()
        .map(|p| {
            let path = p.to_string_lossy();
            if path
                .chars()
                .any(|c| c.is_whitespace() || "()@\"'`$\\".contains(c))
            {
                format!("@\"{}\"", path.replace('\\', "\\\\").replace('"', "\\\""))
            } else {
                format!("@{path}")
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

#[test]
fn quoted_mentions_match_chat_syntax() {
    assert_eq!(
        mentions(vec!["/foo".into(), "/a b/c".into(), "/abc\"x".into()]),
        r#"@/foo @"/a b/c" @"/abc\"x""#
    )
}

// Keep paths and small previews. A failed dispatch can reuse images already
// saved to this thread. A pasted image lives only as long as its draft.
pub struct Image {
    pub path: PathBuf,
    saved: Option<Value>,
    pub thumbnail: Option<rune::Pixels>,
    pub(crate) clipboard: Option<tempfile::TempPath>,
    #[cfg(target_os = "macos")]
    id: uuid::Uuid,
}
pub struct Upload {
    pub thread: String,
    pub path: PathBuf,
    pub command: Value,
}
const MAX_IMAGES: usize = 20;
const MAX_BYTES: u64 = 10 * 1024 * 1024;
fn open_image(
    path: &std::path::Path,
) -> std::io::Result<(std::io::BufReader<std::fs::File>, u64, &'static str)> {
    use std::fs::File;
    use std::io::{BufRead, BufReader};
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    let too_large = || std::io::Error::other(trf("%@ exceeds the 10 MB image limit.", &[&name]));
    if !path.symlink_metadata()?.is_file() {
        return Err(std::io::Error::other("Choose a regular image file."));
    }
    let file = File::open(path)?;
    let length = file.metadata()?.len();
    if length > MAX_BYTES {
        return Err(too_large());
    }
    let mut reader = BufReader::new(file);
    let header = reader.fill_buf()?;
    let mime = if header.starts_with(b"\x89PNG\r\n\x1a\n") {
        "image/png"
    } else if header.starts_with(b"\xff\xd8\xff") {
        "image/jpeg"
    } else if header.starts_with(b"GIF89a") || header.starts_with(b"GIF87a") {
        "image/gif"
    } else if header.starts_with(b"RIFF") && header.get(8..12) == Some(b"WEBP") {
        "image/webp"
    } else {
        return Err(std::io::Error::other(trf("Choose a PNG, JPEG, GIF or WebP image instead of %@.", &[&name])));
    };

    Ok((reader, length, mime))
}
pub fn check_images(paths: &[PathBuf]) -> std::io::Result<()> {
    for path in paths {
        open_image(path)?;
    }
    Ok(())
}
impl Upload {
    /// Called by the API worker. Stream the file into the JSON body so there
    /// is only one large allocation, regardless of how many files were chosen.
    pub fn encode(&self) -> std::io::Result<Vec<u8>> {
        use base64::{engine::general_purpose::STANDARD, write::EncoderWriter};
        use std::io::Read;
        let name = self.path.file_name().unwrap_or_default().to_string_lossy();
        let (reader, length, mime) = open_image(&self.path)?;
        let too_large = || std::io::Error::other(trf("%@ exceeds the 10 MB image limit.", &[&name]));
        let mut body = Vec::with_capacity(512 + length.div_ceil(3) as usize * 4);
        body.extend_from_slice(br#"{"method":"attachments.save","params":{"threadId":"#);
        serde_json::to_writer(&mut body, &self.thread)?;
        body.extend_from_slice(br#","name":"#);
        serde_json::to_writer(&mut body, &name)?;
        body.extend_from_slice(br#","mimeType":"#);
        serde_json::to_writer(&mut body, mime)?;
        body.extend_from_slice(br#","dataBase64":""#);
        let mut writer = EncoderWriter::new(&mut body, &STANDARD);
        if std::io::copy(&mut reader.take(MAX_BYTES + 1), &mut writer)? > MAX_BYTES {
            return Err(too_large());
        }
        writer.finish()?;
        drop(writer);
        body.extend_from_slice(br#""}}"#);
        Ok(body)
    }
}
impl Model {
    pub fn task_composer(&self) -> bool {
        !self.work.terminal
            && self.agent_prompt.is_none()
            && self
                .task()
                .is_some_and(|t| Agent::for_cli(&t.cli).is_some())
    }
    pub fn images(&self) -> &[Image] {
        self.images.get(&self.page).map_or(&[], Vec::as_slice)
    }
    pub fn add_images(&mut self, paths: Vec<PathBuf>) {
        if self.requests.busy || (self.thread().is_none() && !self.task_composer()) {
            return;
        }
        self.add_images_for(self.page.clone(), paths);
    }
    pub fn add_images_for(&mut self, page: Page, paths: Vec<PathBuf>) {
        let images = self.images.entry(page).or_default();
        add(images, paths, &mut self.error);
    }
}
fn add(images: &mut Vec<Image>, paths: Vec<PathBuf>, error: &mut String) {
    for path in paths {
        if images.iter().any(|i| i.path == path) {
            continue;
        }
        if images.len() >= MAX_IMAGES {
            *error = "A message can include up to 20 images.".into();
            break;
        }
        images.push(Image {
            path,
            saved: None,
            thumbnail: None,
            clipboard: None,
            #[cfg(target_os = "macos")]
            id: uuid::Uuid::new_v4(),
        })
    }
}
fn image_path(path: &std::path::Path) -> bool {
    path.extension()
        .and_then(|s| s.to_str())
        .is_some_and(|ext| {
            matches!(
                ext.to_ascii_lowercase().as_str(),
                "jpg" | "jpeg" | "png" | "gif" | "webp"
            )
        })
}

#[derive(Clone)]
enum Selection {
    Start(rune::machine::Attempt),
    Thread(Page),
}
impl Selection {
    fn images<'a>(&self, m: &'a mut Model) -> Option<&'a mut Vec<Image>> {
        match self {
            Self::Thread(p) => m.images.get_mut(p),
            Self::Start(id) => m
                .form
                .first
                .as_mut()
                .filter(|f| f.id == *id)
                .map(|f| &mut f.images),
        }
    }
}
impl State {
    pub fn send_with_images(&mut self, mut command: Value) {
        let id = field(&command, "threadId").to_owned();
        let mut saved = vec![];
        if let Some(images) = self.model.images.get(&Page::Chat(id.clone())) {
            for image in images {
                if let Some(v) = &image.saved {
                    saved.push(v.clone())
                } else {
                    let upload = Upload {
                        thread: id,
                        path: image.path.clone(),
                        command,
                    };
                    return self.post(
                        Write::Upload(Box::new(upload)),
                        "/api/chat/rpc",
                        Value::Null,
                    );
                }
            }
        }
        let draft = field(&command["message"], "text").to_owned();
        command["message"]["attachments"] = Value::Array(saved);
        self.dispatch(Write::Send(id, draft), command)
    }
    pub fn uploaded(&mut self, upload: Upload, result: Value) {
        let page = Page::Chat(upload.thread);
        let Some(image) = self
            .model
            .images
            .get_mut(&page)
            .and_then(|images| images.iter_mut().find(|i| i.path == upload.path))
        else {
            return;
        };
        if result["type"] != "image" || field(&result, "id").is_empty() {
            self.model.error = "The chat service could not save this image.".into();
            return;
        }
        image.saved = Some(result);
        self.send_with_images(upload.command)
    }
}

fn clipboard_file(bytes: &[u8]) -> std::io::Result<tempfile::TempPath> {
    use std::io::{Error, Write};
    if bytes.len() as u64 > MAX_BYTES {
        return Err(Error::other("The pasted image exceeds the 10 MB limit."));
    }
    if !bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        return Err(Error::other("The clipboard did not contain a PNG image."));
    }
    let mut file = tempfile::Builder::new()
        .prefix("Pasted image ")
        .suffix(".png")
        .tempfile()?;
    file.write_all(bytes)?;
    Ok(file.into_temp_path())
}

#[cfg(target_os = "macos")]
fn thumbnail(path: &std::path::Path) -> Option<cascade_media::Frame> {
    use std::io::Read;
    let meta = path.symlink_metadata().ok()?;
    if !meta.is_file() || meta.len() > MAX_BYTES {
        return None;
    }
    let mut bytes = Vec::with_capacity(meta.len() as usize);
    std::fs::File::open(path)
        .ok()?
        .take(MAX_BYTES + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.len() as u64 > MAX_BYTES {
        return None;
    }
    cascade_media::thumbnail(&bytes)
}

impl State {
    fn can_paste_image(&self, page: &Page, tab: Option<u64>) -> bool {
        let m = &self.model;
        if m.requests.busy || m.form.sheet != Sheet::Closed {
            return false;
        }
        match tab {
            None => {
                m.page == *page
                    && !m.work.terminal
                    && self.mobile_recording(false).is_none()
                    && (m.thread().is_some() || (m.task_composer() && self.choices.shown.is_none()))
                    && m.work.approval.is_none()
            }
            Some(id) => {
                self.viewer.is_none()
                    && !m.inspector_hidden()
                    && self.pane.approval.is_none()
                    && m.web().is_some_and(|t| t.id == id)
                    && m.pane_chat().is_some_and(|d| {
                        matches!(page,Page::Chat(thread) if *thread==d.id)
                            && (!d.bound || m.pane_shell().is_some())
                    })
            }
        }
    }
    fn attach_clipboard_image(&mut self, page: Page, file: tempfile::TempPath) {
        let start = self.model.images.get(&page).map_or(0, Vec::len);
        self.model
            .add_images_for(page.clone(), vec![file.to_path_buf()]);
        if let Some(image) = self
            .model
            .images
            .get_mut(&page)
            .and_then(|v| v.get_mut(start))
        {
            image.clipboard = Some(file);
            self.preview_images_for(page, start)
        }
    }
    pub fn preview_images(&self, start: usize) {
        self.preview_images_for(self.model.page.clone(), start)
    }
    pub fn preview_images_for(&self, page: Page, start: usize) {
        self.preview_selection(Selection::Thread(page), start)
    }
    #[cfg(not(target_os = "macos"))]
    fn preview_selection(&self, _page: Selection, _start: usize) {}
    #[cfg(target_os = "macos")]
    fn preview_selection(&self, page: Selection, start: usize) {
        let Some(handle) = self.menu_handle.clone() else {
            return;
        };
        let images = match &page {
            Selection::Thread(p) => self.model.images.get(p),
            Selection::Start(id) => self
                .model
                .form
                .first
                .as_ref()
                .filter(|f| f.id == *id)
                .map(|f| &f.images),
        };
        let files: Vec<_> = images
            .into_iter()
            .flatten()
            .skip(start)
            .map(|i| (i.id, i.path.clone()))
            .collect();
        // Process a selection serially to bound peak decode memory.
        std::thread::spawn(move || {
            for (id, path) in files {
                if let Some(frame) = thumbnail(&path) {
                    let page = page.clone();
                    handle.update(move |s, _| {
                        if let Some(image) = page
                            .images(&mut s.model)
                            .and_then(|images| images.iter_mut().find(|i| i.id == id))
                        {
                            image.thumbnail = Some(rune::Pixels::from_rgba(
                                frame.width,
                                frame.height,
                                frame.pixels,
                            ))
                        }
                    });
                }
            }
        });
    }
}

#[test]
fn pasted_image_is_scoped_to_its_draft() {
    use base64::{Engine, engine::general_purpose::STANDARD};
    let mut s = State::new();
    preview::workspace(&mut s);
    assert!(!s.can_paste_image(&Page::Dashboard, None));
    assert!(s.can_paste_image(&s.model.page, None));
    assert!(clipboard_file(b"plain text").is_err());
    let png=STANDARD.decode("iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAACXBIWXMAAAABAAAAAQBPJcTWAAAAF0lEQVR4nGP8x0AaYCFR/aiGUQ1DSAMAaw8BPJLkRBUAAAAASUVORK5CYII=").unwrap();
    let file = clipboard_file(&png).unwrap();
    let path = file.to_path_buf();
    s.attach_clipboard_image(s.model.page.clone(), file);
    assert_eq!(s.model.images()[0].path, path);
    assert_eq!(std::fs::read(&path).unwrap(), png);
    #[cfg(target_os = "macos")]
    {
        let frame = thumbnail(&path).unwrap();
        assert!(frame.width <= 64 && frame.height <= 64 && frame.pixels[0] > 200);
    }
    s.act(Action::RemoveImage(path.clone()), &mut Tx::default());
    assert!(!path.exists());
    let mut s = State::new();
    preview::pane_thread(&mut s);
    let page = Page::Chat("tests".into());
    assert!(s.can_paste_image(&page, Some(1)));
    let image = clipboard_file(&png).unwrap();
    let pasted = image.to_path_buf();
    s.attach_clipboard_image(page.clone(), image);
    assert_eq!(s.model.images[&page][0].path, pasted);
    assert!(s.model.images().is_empty());
    s.act(Action::Web(browser::Command::NewChat), &mut Tx::default());
    assert!(!s.can_paste_image(&page, Some(1)));
    drop(s);
    assert!(!pasted.exists());
}

pub fn drop_files(s: &mut State, paths: &[PathBuf], tab: Option<u64>, tx: &mut Tx) {
    let page = match tab {
        Some(_) => {
            let Some(d) = s.model.pane_chat() else { return };
            Page::Chat(d.id.clone())
        }
        None => s.model.page.clone(),
    };
    if !s.can_paste_image(&page, tab) {
        return;
    }
    let (images, files): (Vec<_>, Vec<_>) = paths.iter().cloned().partition(|p| image_path(p));
    if !images.is_empty() {
        s.act(
            match tab {
                Some(id) => Action::Pane(id, pane::Command::Attach(images)),
                None => Action::AttachImages(images),
            },
            tx,
        );
    }
    if !files.is_empty() {
        let text = mentions(files);
        s.act(
            match tab {
                Some(id) => Action::Pane(id, pane::Command::Mention(text)),
                None => Action::Mention(text),
            },
            tx,
        );
    }
    tx.focus_when_shown(if tab.is_some() { "pane-draft" } else { "draft" }, false)
}
