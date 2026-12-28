//! A paired device shares a session draft, never reads the screen via this
//! channel. A draft write has no PTY side effects. Only explicit Send can
//! consume the matching draft, after a second check on the PTY worker.
use super::*;
use cascade_backend::ffi::{CascadeBackend, DictationReply as Reply};
use serde::Deserialize;
use uuid::Uuid;
mod files;
mod line;
mod speech;
pub use speech::{Recording, Transcription};
mod suggestions;
pub use files::Uploads;
pub use suggestions::Completions;

const GONE: &str = "The session or terminal changed. Reopen the session.";
const CHANGED: &str = "The draft changed or is in use. Review it on the Mac before sending.";
const DRAFT_BYTES: usize = 64 * 1024;
type Answer = Result<String, String>;
fn valid_text(text: &str) -> bool {
    text.len() <= DRAFT_BYTES && !text.contains('\0')
}

#[derive(Clone, Copy, Deserialize, PartialEq, Eq, Debug)]
#[serde(rename_all = "lowercase")]
enum Mode {
    Chat,
    Terminal,
}
#[derive(Clone, Deserialize, PartialEq, Eq, Debug)]
struct Destination {
    task: String,
    run: String,
    mode: Mode,
}
impl Destination {
    fn page(&self) -> Page {
        Page::Task(self.task.clone())
    }
    fn resolve<'a>(&self, s: &'a State) -> Option<&'a session::Terminal> {
        if !s.input_enabled()
            || self.run.is_empty()
            || !s.model.library.tasks.iter().any(|t| t.id == self.task)
        {
            return None;
        }
        s.shells.get(&self.page()).filter(|sh| {
            sh.run == self.run
                && sh.service.is_some()
                && sh.pid.is_some()
                && sh.ended.is_none()
                && !sh.disconnected
        })
    }
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Edit {
    target: Destination,
    recording: Option<Uuid>,
    #[serde(default)]
    consume: bool,
    #[serde(default)]
    include_review: bool,
    previous: Option<String>,
    replacement: Option<String>,
    #[serde(default)]
    share_terminal: bool,
}
#[derive(Deserialize)]
struct SendChat {
    target: Destination,
    text: String,
    #[serde(default)]
    files: Vec<String>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum Message {
    Input(Edit),
    Frame(speech::Frame),
    Delivery(speech::Send),
    Chat(SendChat),
    File(files::Piece),
    Compose(suggestions::Query),
}

#[derive(Default)]
pub struct Inputs {
    dictation: speech::Dictation,
    lines: HashMap<Page, SharedLine>,
    epoch: u64,
}
pub struct SharedLine {
    run: String,
    pub text: TextEdit,
    pub error: Option<String>,
    mount: Uuid,
    until: f64,
}
struct Submission {
    from: String,
    chat: SendChat,
    mount: Uuid,
    version: Option<(u64, u64)>,
    epoch: u64,
    reply: Reply,
}
pub struct Work(Job);
enum Job {
    File(String, files::Piece, Reply),
    Attach(Submission),
    Decode(speech::audio::Decode),
    Mux(speech::audio::Mux),
    Forget(Uuid),
    Reset,
}
#[derive(Default)]
pub struct Worker {
    files: Uploads,
    audio: speech::audio::Streams,
}
impl Work {
    pub fn run(self, worker: &mut Worker, out: rune::AppHandle<State>) {
        match self.0 {
            Job::Reset => *worker = Worker::default(),
            Job::Forget(tag) => worker.audio.close(tag),
            Job::Decode(work) => worker.audio.decode(work, out),
            Job::Mux(work) => work.run(out),
            Job::File(client, piece, reply) => {
                if !reply.is_closed() {
                    let _ = reply.send(worker.files.take(&client, piece));
                }
            }
            Job::Attach(request) => {
                if request.reply.is_closed() {
                    return;
                }
                match worker.files.resolve(&request.from, &request.chat.files) {
                    Err(e) => {
                        let _ = request.reply.send(Err(e));
                    }
                    Ok(attachments) => out.update_if(move |s, _| {
                        s.send_shared(request, attachments);
                        false
                    }),
                }
            }
        }
    }
}

pub fn register(backend: &CascadeBackend, window: rune::AppHandle<State>) {
    backend.session_input(move |owner, bytes, reply| {
        let Ok(msg) = serde_json::from_slice::<Message>(bytes) else {
            let _ = reply.send(Err("Invalid session input.".into()));
            return;
        };
        let owner = owner.to_owned();
        window.update_if(move |s, tx| s.paired_input(owner, msg, reply, tx));
    });
}

impl Model {
    fn local_draft(&self, page: &Page) -> Option<&TextEdit> {
        if *page == self.page {
            Some(&self.work.draft)
        } else {
            self.drafts.get(page)
        }
    }
    fn edit_local_draft(&mut self, page: &Page) -> &mut TextEdit {
        if *page == self.page {
            &mut self.work.draft
        } else {
            self.drafts.entry(page.clone()).or_default()
        }
    }
}
impl State {
    fn input_enabled(&self) -> bool {
        self.model.settings.remote["enabled"] == true
    }
    fn input_work(&mut self, job: Job) {
        self.issue(api::Request {
            target: Target::InputWork(Box::new(Work(job))),
            path: String::new(),
            method: "",
            body: Value::Null,
        });
    }
    pub fn retire_inputs(&mut self, tx: &mut Tx) {
        let epoch = self.host.input.epoch.wrapping_add(1);
        self.host.input = Inputs {
            epoch,
            ..Default::default()
        };
        tx.cancel_wake(wakes::PAIRED_INPUT);
        tx.cancel_wake(wakes::DICTATION);
        if self.api.is_some() {
            self.input_work(Job::Reset)
        }
    }
    pub fn shared_line(&self) -> Option<&SharedLine> {
        self.host.input.lines.get(&self.model.page).filter(|line| {
            self.input_enabled()
                && self.shells.get(&self.model.page).is_some_and(|sh| {
                    sh.run == line.run
                        && sh.mount == line.mount
                        && !sh.disconnected
                        && sh.ended.is_none()
                })
        })
    }
    pub fn expire_inputs(&mut self, tx: &mut Tx) -> bool {
        self.expire_dictation(tx) | self.expire_lines(tx)
    }
    fn expire_lines(&mut self, tx: &mut Tx) -> bool {
        let now = tx.clock();
        let lines = &mut self.host.input.lines;
        if lines.is_empty() {
            return false;
        }
        let old = lines.len();
        let mut next = f64::INFINITY;
        lines.retain(|page, line| {
            let keep = line.until > now
                && self.shells.get(page).is_some_and(|sh| {
                    sh.run == line.run
                        && sh.mount == line.mount
                        && !sh.disconnected
                        && sh.ended.is_none()
                });
            if keep {
                next = next.min(line.until)
            }
            keep
        });
        if old == lines.len() {
            return false;
        }
        // keep_line already arms the earliest line. Only a removal changes
        // that deadline here. Infinity cancels Rune's last keyed wake.
        tx.wake_at_key(wakes::PAIRED_INPUT, next);
        true
    }
    fn paired_input(&mut self, from: String, msg: Message, reply: Reply, tx: &mut Tx) -> bool {
        if reply.is_closed() {
            return false;
        }
        if !self.input_enabled() || from.is_empty() {
            let _ = reply.send(Err(GONE.into()));
            return false;
        }
        match msg {
            Message::Frame(frame) => return self.listen_frame(from, frame, reply, tx),
            Message::Delivery(send) => return self.deliver_recording(&from, send, reply, tx),
            Message::Input(edit) if edit.recording.is_some() => {
                return self.edit_recording(&from, edit, reply, tx);
            }
            Message::Input(edit) => {
                let before = self.shared_line().is_some();
                let target = edit.target.page();
                let show = target == self.model.page;
                let old = self.model.local_draft(&target).map(session::draft_stamp);
                let result = self.edit_input(edit, tx);
                let changed = result.is_ok()
                    && show
                    && (before != self.shared_line().is_some()
                        || self.shared_line().is_some()
                        || old != self.model.local_draft(&target).map(session::draft_stamp));
                let _ = reply.send(result);
                return changed;
            }
            Message::Compose(query) => self.compose_input(query, reply),
            Message::File(piece) => self.input_work(Job::File(from, piece, reply)),
            Message::Chat(chat) => {
                let Some(sh) = chat.target.resolve(self) else {
                    let _ = reply.send(Err(GONE.into()));
                    return false;
                };
                let version = self
                    .model
                    .local_draft(&chat.target.page())
                    .map(session::draft_stamp);
                let req = Submission {
                    from,
                    chat,
                    mount: sh.mount,
                    version,
                    epoch: self.host.input.epoch,
                    reply,
                };
                if req.chat.files.is_empty() {
                    self.send_shared(req, vec![])
                } else {
                    self.input_work(Job::Attach(req))
                }
            }
        }
        false
    }
    fn keep_line(&mut self, target: &Destination, mount: Uuid, tx: &mut Tx) -> &mut SharedLine {
        let page = target.page();
        let until = tx.clock() + 10.;
        let lines = &mut self.host.input.lines;
        let make = || SharedLine {
            run: target.run.clone(),
            text: TextEdit::default(),
            error: None,
            mount,
            until,
        };
        let line = lines.entry(page).or_insert_with(make);
        if line.run != target.run || line.mount != mount || line.until <= tx.clock() {
            *line = make()
        }
        line.until = until;
        let next = lines.values().map(|l| l.until).fold(until, f64::min);
        tx.wake_at_key(wakes::PAIRED_INPUT, next);
        lines.get_mut(&target.page()).unwrap()
    }
    fn edit_input(&mut self, edit: Edit, tx: &mut Tx) -> Answer {
        let mount = edit.target.resolve(self).ok_or(GONE)?.mount;
        let page = edit.target.page();
        let input = match edit.target.mode {
            Mode::Chat => self.model.edit_local_draft(&page),
            Mode::Terminal => {
                if !edit.share_terminal {
                    return Err("Terminal draft sharing is off.".into());
                }
                &mut self.keep_line(&edit.target, mount, tx).text
            }
        };
        if let Some(new) = edit.replacement
            && edit.previous.as_ref() == Some(&input.text)
            && new != input.text
        {
            if !valid_text(&new) {
                return Err("Draft is too large or contains invalid text.".into());
            }
            *input = TextEdit::new(new);
        }
        Ok(input.text.clone())
    }
    fn send_shared(&mut self, req: Submission, attachments: Vec<files::Attachment>) {
        let Submission {
            chat,
            reply,
            mount,
            version,
            epoch,
            ..
        } = req;
        let page = chat.target.page();
        let draft = self.model.local_draft(&page);
        if epoch != self.host.input.epoch
            || chat.target.mode != Mode::Chat
            || self.host.input.dictation.busy(&chat.target)
            || !valid_text(&chat.text)
            || (chat.text.trim().is_empty() && attachments.is_empty())
            || draft.map(session::draft_stamp) != version
            || draft.map_or("", |d| &d.text) != chat.text
            || chat.target.resolve(self).is_none_or(|sh| sh.mount != mount)
            || self.model.requests.busy
            || self.stopping.is_some()
            || self.switching.as_ref().is_some_and(|c| c.uses(&page))
            || self.model.images.get(&page).is_some_and(|v| !v.is_empty())
            || self
                .model
                .agent_prompt
                .as_ref()
                .is_some_and(|p| p.run == chat.target.run)
            || self
                .model
                .library
                .activity
                .get(&page)
                .is_some_and(|a| a.status == sidebar::Status::Waiting)
        {
            let _ = reply.send(Err(CHANGED.into()));
            return;
        }
        let Some(agent) = self
            .model
            .library
            .tasks
            .iter()
            .find(|t| t.id == chat.target.task)
            .and_then(|t| Agent::for_cli(&t.cli))
        else {
            let _ = reply.send(Err(GONE.into()));
            return;
        };
        let busy = self.model.busy_agent(&chat.target.task);
        let paths = attachments
            .iter()
            .map(|a| a.path.clone())
            .collect::<Vec<_>>();
        let sh = self.shells.get_mut(&page).unwrap();
        if sh.delivery.is_some() || reply.is_closed() {
            let _ = reply.send(Err(CHANGED.into()));
            return;
        }
        sh.share_message(agent, busy, chat.text, &paths, version, reply);
        if sh.delivery.is_some() {
            sh.shared_files
                .extend(attachments.into_iter().map(|a| a.directory));
            if sh.shared_files.len() > files::COUNT {
                sh.shared_files
                    .drain(..sh.shared_files.len() - files::COUNT);
            }
        }
    }
}

#[cfg(test)]
mod tests;
