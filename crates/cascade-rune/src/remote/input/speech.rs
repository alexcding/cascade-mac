//! Paired dictation uses one private stream per client. A stream may publish a
//! preview and return a transcript. Only a separate, one-shot delivery can type.
use super::*;
use std::collections::VecDeque;
use std::sync::Arc;
pub(super) mod audio;
mod delivery;
mod recognition;

type Stamp = (u64, u64);
const EXPIRED: &str = "The recording ended. Start again.";
const ORDER: &str = "Out-of-order dictation audio. Start again.";
const SILENCE: &str = "No speech was detected. Try again.";

#[derive(Deserialize, Clone, Copy, PartialEq)]
enum Stage {
    #[serde(rename = "startAAC")]
    Start,
    #[serde(rename = "audio")]
    Audio,
    #[serde(rename = "finish")]
    Finish,
    #[serde(rename = "cancel")]
    Cancel,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Frame {
    id: Uuid,
    sequence: u64,
    action: Stage,
    target: Option<Destination>,
    #[serde(default)]
    packets: Vec<String>,
    share_terminal: Option<bool>,
    wants_send: Option<bool>,
}

#[derive(Default)]
pub(super) struct Dictation {
    // Indexed by a local token. Reusing a peer ID never reuses a previous job.
    live: HashMap<Uuid, Recording>,
    pending: HashMap<Page, delivery::Pending>,
}
impl Dictation {
    pub(super) fn busy(&self, target: &Destination) -> bool {
        self.live.values().any(|r| r.target == *target)
    }
    fn find(&self, owner: &str, id: Uuid) -> Option<Uuid> {
        self.live
            .iter()
            .find_map(|(k, r)| (r.owner == owner && r.id == id).then_some(*k))
    }
    fn schedule(&self, tx: &mut Tx) {
        let next = self
            .live
            .values()
            .map(|r| r.retry.unwrap_or(r.until).min(r.until))
            .chain(self.pending.values().map(|p| p.until))
            .reduce(f64::min);
        match next {
            Some(time) => tx.wake_at_key(wakes::DICTATION, time),
            None => tx.cancel_wake(wakes::DICTATION),
        }
    }
}
pub struct Recording {
    owner: String,
    id: Uuid,
    target: Destination,
    surface: (Uuid, u64),
    agent: Option<Agent>,
    shared: Option<Stamp>,
    seq: u64,
    until: f64,
    decoding: bool,
    finishing: bool,
    finished: bool,
    wants_send: bool,
    finish: Option<Reply>,
    queue: VecDeque<Vec<Vec<u8>>>,
    writing: Option<Arc<Vec<Vec<u8>>>>,
    failures: u8,
    retry: Option<f64>,
    failure: Option<String>,
    missing: bool,
    heard: bool,
    pub text: TextEdit,
}
impl Recording {
    pub fn editable(&self) -> bool {
        !self.finishing
    }
    pub fn key(&self) -> Uuid {
        self.id
    }
    fn valid(&self, s: &State) -> bool {
        self.target
            .resolve(s)
            .is_some_and(|sh| sh.mount == self.surface.0)
    }
}

pub struct Transcription {
    pub tag: Uuid,
    // Keep the authorized temporary file alive only through the backend request.
    _audio: tempfile::TempPath,
}
pub(super) use delivery::Send;
impl State {
    pub fn mobile_recording(&self, terminal: bool) -> Option<&Recording> {
        let page = &self.model.page;
        self.host.input.dictation.live.values().find(|rec| {
            rec.target.page() == *page
                && (rec.target.mode == Mode::Terminal) == terminal
                && rec.valid(self)
        })
    }
    pub fn mobile_edit(&mut self, terminal: bool, id: Uuid, model: u64) -> Option<&mut TextEdit> {
        let rec = self.mobile_recording(terminal)?;
        if !rec.editable() || rec.id != id || rec.text.model_id() != model {
            return None;
        }
        self.host
            .input
            .dictation
            .live
            .values_mut()
            .find(|r| r.text.model_id() == model)
            .map(|r| &mut r.text)
    }
    fn close_mic(&mut self, tag: Uuid, why: &str) -> Option<Recording> {
        let mut rec = self.host.input.dictation.live.remove(&tag)?;
        if let Some(reply) = rec.finish.take() {
            let _ = reply.send(Err(why.into()));
        }
        if self.api.is_some() {
            self.input_work(Job::Forget(tag));
        }
        Some(rec)
    }
    fn open_mic(&mut self, owner: String, frame: Frame, tx: &mut Tx) -> Answer {
        if frame.sequence != 0 || !frame.packets.is_empty() {
            return Err("Invalid dictation start.".into());
        }
        let target = frame.target.ok_or(GONE)?;
        let shell = target.resolve(self).ok_or(GONE)?;
        let surface = shell.stamp();
        let agent = if target.mode == Mode::Terminal && shell.delivery.is_none() {
            self.line_driver(&target.page(), &target.run, false)
                .filter(|(a, working)| shell.can_receive(*a, *working))
                .map(|v| v.0)
        } else {
            None
        };
        let mut replace = None;
        for (tag, r) in &self.host.input.dictation.live {
            if r.owner == owner {
                if r.id == frame.id {
                    return Err("Dictation already started.".into());
                }
                replace = Some(*tag)
            } else if r.target == target {
                return Err("Another device is dictating here.".into());
            }
        }
        if let Some(old) = replace {
            self.close_mic(old, EXPIRED);
        }
        if self.host.input.dictation.live.len() >= 4 {
            return Err("The Mac is busy transcribing.".into());
        }
        let shared = (target.mode == Mode::Terminal && frame.share_terminal == Some(true))
            .then(|| session::draft_stamp(&self.keep_line(&target, surface.0, tx).text));
        let dictation = &mut self.host.input.dictation;
        dictation.pending.remove(&target.page());
        dictation.live.insert(
            Uuid::new_v4(),
            Recording {
                owner,
                id: frame.id,
                target,
                surface,
                agent,
                shared,
                seq: 0,
                until: tx.clock() + 30.,
                decoding: false,
                finishing: false,
                finished: false,
                wants_send: false,
                finish: None,
                queue: VecDeque::new(),
                writing: None,
                failures: 0,
                retry: None,
                failure: None,
                missing: false,
                heard: false,
                text: TextEdit::default(),
            },
        );
        dictation.schedule(tx);
        Ok(String::new())
    }
    pub(super) fn listen_frame(
        &mut self,
        owner: String,
        frame: Frame,
        reply: Reply,
        tx: &mut Tx,
    ) -> bool {
        if frame.action == Stage::Start {
            let result = self.open_mic(owner, frame, tx);
            let changed = result.is_ok();
            let _ = reply.send(result);
            return changed;
        }
        let Some(tag) = self.host.input.dictation.find(&owner, frame.id) else {
            let _ = reply.send(Err(EXPIRED.into()));
            return false;
        };
        let rec = &self.host.input.dictation.live[&tag];
        if frame.action == Stage::Cancel
            || !rec.valid(self)
            || rec.until <= tx.clock()
            || frame.target.as_ref() != Some(&rec.target)
        {
            self.close_mic(tag, EXPIRED);
            self.host.input.dictation.schedule(tx);
            let _ = reply.send(if frame.action == Stage::Cancel {
                Ok(String::new())
            } else {
                Err(EXPIRED.into())
            });
            return true;
        }
        if rec.decoding
            || rec.finishing
            || rec.seq + 1 != frame.sequence
            || frame.packets.len() > 16
            || (frame.action == Stage::Audio && frame.packets.is_empty())
        {
            let _ = reply.send(Err(ORDER.into()));
            return false;
        }
        let finish = frame.action == Stage::Finish;
        let rec = self.host.input.dictation.live.get_mut(&tag).unwrap();
        rec.decoding = true;
        rec.seq += 1;
        rec.finishing = finish;
        rec.wants_send = finish && frame.wants_send == Some(true);
        rec.until = tx.clock() + if finish { 55. } else { 30. };
        if finish && rec.retry.is_some() {
            rec.retry = Some(tx.clock());
        }
        self.host.input.dictation.schedule(tx);
        self.input_work(Job::Decode(audio::Decode {
            tag,
            packets: frame.packets,
            finish,
            reply,
        }));
        finish
    }
}

#[cfg(test)]
mod tests;
