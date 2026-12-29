//! A session kept the same on every screen that shows it (docs/CHAT-SYNC.md). Loro does the syncing; here is what is synced
//! and who may write it.
//!
//! The Mac a session runs on has its `Owner`, and every screen, that Mac's own included, a `Client`. A client says what it
//! has (`Client::have`), and is answered with what is new (`Owner::answer`). It is three documents, since each is written and
//! sent in its own way: the state (what the agent does and asks), the log (the latest page), and the draft, the one thing a
//! client writes.
//!
//! Both are kept in a file (`save`, `open`, `file`), so that a screen shows a session at once, and has only what is new to ask for.
use std::fmt;

pub mod file;
mod history;

pub use history::Page;

use loro::{ExportMode, Frontiers, LoroDoc, LoroMap, LoroValue, UpdateOptions, ValueOrContainer, VersionVector};
use serde_json::{Map, Value};

/// How many changes of a document are kept at least for a client that was away, and twice as many at most. One from before
/// them is sent the document whole.
const PAST: usize = 250;
/// From what size on changes are held against the document whole, and the shorter sent.
const LARGE: usize = 16 * 1024;
/// The longest draft edit taken from a client.
const EDIT: usize = 1024 * 1024;

/// What a saved copy begins with. Another version's is not opened, and made anew.
const SAVED: &[u8] = b"cascade-sync 1";

const STATE: &str = "state";
const LOG: &str = "log";
const DRAFT: &str = "draft";

/// What was sent cannot be used. The one who sent it is asked again, from nothing.
#[derive(Debug, PartialEq, Eq)]
pub struct Refused;

impl fmt::Display for Refused {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("what was sent is not of this session's document")
    }
}

impl std::error::Error for Refused {}

/// A document one side alone writes.
struct Written {
    doc: LoroDoc,
    /// How many were made since `middle`, and what the document was then: its past goes back at least to there.
    changes: usize,
    middle: Frontiers,
}

impl Written {
    fn new() -> Self {
        Self { doc: LoroDoc::new(), changes: 0, middle: Frontiers::default() }
    }

    /// Ends a change, and lets what was before `middle` go once there is enough after it.
    fn commit(&mut self) {
        self.doc.commit();
        self.changes += 1;
        if self.changes < PAST {
            return;
        }
        let now = self.doc.oplog_frontiers();
        if !self.middle.is_empty() {
            let fresh = LoroDoc::new();
            let kept = self.doc.export(ExportMode::shallow_snapshot(&self.middle)).unwrap_or_default();
            // Still the same writer: a new name each time would make every version longer.
            if fresh.import(&kept).is_ok_and(|told| told.pending.is_none()) && fresh.set_peer_id(self.doc.peer_id()).is_ok() {
                self.doc = fresh;
            }
        }
        self.middle = now;
        self.changes = 0;
    }
}

/// A document as it is now, without its past.
fn whole(doc: &LoroDoc) -> Vec<u8> {
    doc.export(ExportMode::shallow_snapshot(&doc.oplog_frontiers())).unwrap_or_default()
}

/// What a client is sent of one document.
enum Part {
    Same,
    Changes(Vec<u8>),
    Whole(Vec<u8>),
}

impl Part {
    fn of(doc: &LoroDoc, have: Option<&[u8]>) -> Self {
        let Some(have) = have.and_then(|have| VersionVector::decode(have).ok()) else { return Self::Whole(whole(doc)) };
        if have == doc.oplog_vv() {
            return Self::Same;
        }
        // Loro would answer a client from before the past that is kept with changes it cannot use, and say nothing of it.
        if !have.includes_vv(&doc.shallow_since_vv().to_vv()) {
            return Self::Whole(whole(doc));
        }
        let Ok(changes) = doc.export(ExportMode::updates(&have)) else { return Self::Whole(whole(doc)) };
        if changes.len() > LARGE {
            let whole = whole(doc);
            if whole.len() < changes.len() {
                return Self::Whole(whole);
            }
        }
        Self::Changes(changes)
    }

    fn pack(&self) -> (u8, &[u8]) {
        match self {
            Self::Same => (0, &[]),
            Self::Changes(bytes) => (1, bytes),
            Self::Whole(bytes) => (2, bytes),
        }
    }
}

/// The session as its own Mac has it, which alone says how it is.
pub struct Owner {
    /// Names these documents. A client that has others starts anew.
    table: String,
    state: Written,
    log: Written,
    draft: LoroDoc,
    told: Map<String, Value>,
    items: Vec<Value>,
}

impl Owner {
    /// With `draft`, what was typed and not sent.
    pub fn new(draft: &str) -> Self {
        let owner = Self { table: name(), state: Written::new(), log: Written::new(), draft: LoroDoc::new(), told: Map::new(), items: Vec::new() };
        type_in(&owner.draft, draft);
        owner
    }

    /// It as it is now, for `open`.
    pub fn save(&self) -> Vec<u8> {
        let draft = self.draft.export(ExportMode::Snapshot).unwrap_or_default();
        pack(&[SAVED, self.table.as_bytes(), &whole(&self.state.doc), &whole(&self.log.doc), &draft])
    }

    /// What was saved, or nothing when that cannot be read. It goes on under the same name, so a client that has all of it is sent
    /// nothing. It writes as another than the one that saved, whose last changes may not be in the file: one with those is
    /// known by them (`answer`).
    pub fn open(saved: &[u8]) -> Option<Self> {
        let [version, table, state, log, draft] = unpack(saved)?;
        if version != SAVED || table.is_empty() {
            return None;
        }
        let of = |bytes: &[u8]| merged(&LoroDoc::new(), 2, bytes, false).ok()?.doc;
        let written = |bytes: &[u8]| Some(Written { doc: of(bytes)?, ..Written::new() });
        let (state, log) = (written(state)?, written(log)?);
        let Value::Object(told) = json(state.doc.get_map(STATE).get_deep_value()) else { return None };
        let Value::Array(items) = json(log.doc.get_list(LOG).get_deep_value()) else { return None };
        Some(Self { table: String::from_utf8(table.to_vec()).ok()?, state, log, draft: of(draft)?, told, items })
    }

    /// The session's state now, each of its parts under its name. Whether it is another than before.
    pub fn set_state(&mut self, now: Map<String, Value>) -> bool {
        if self.told == now {
            return false;
        }
        let map = self.state.doc.get_map(STATE);
        let (mut old, mut new) = (self.told.clone(), now.clone());
        // A part made of fields is told by those that changed.
        for (key, part) in &now {
            let Value::Object(fields) = part else { continue };
            let within = match (old.get(key), map.get(key)) {
                (Some(Value::Object(_)), Some(ValueOrContainer::Container(loro::Container::Map(within)))) => within,
                _ => map.insert_container(key, LoroMap::new()).expect("a map of its own document"),
            };
            let had = match old.remove(key) {
                Some(Value::Object(had)) => had,
                _ => Map::new(),
            };
            change(&within, &had, fields);
            new.remove(key);
        }
        change(&map, &old, &new);
        self.state.commit();
        self.told = now;
        true
    }

    /// The latest page now, each item with an `id` of its own, in order. Whether it is another than before.
    pub fn set_log(&mut self, now: Vec<Value>) -> bool {
        if self.items == now {
            return false;
        }
        let list = self.log.doc.get_list(LOG);
        let mut had = std::mem::take(&mut self.items);
        for at in (0..had.len()).rev() {
            if !now.iter().any(|item| item["id"] == had[at]["id"]) {
                list.delete(at, 1).expect("an item that was there");
                had.remove(at);
            }
        }
        for (at, item) in now.iter().enumerate() {
            // One that moved is taken out where it was, and is new here.
            while had.get(at).is_some_and(|old| old["id"] != item["id"]) && had[at..].iter().any(|old| old["id"] == item["id"]) {
                list.delete(at, 1).expect("an item that was there");
                had.remove(at);
            }
            let empty = Map::new();
            let fields = item.as_object().unwrap_or(&empty);
            match had.get(at) {
                Some(old) if old["id"] == item["id"] => {
                    if let Some(ValueOrContainer::Container(loro::Container::Map(map))) = list.get(at) {
                        change(&map, old.as_object().unwrap_or(&empty), fields);
                    }
                    had[at] = item.clone();
                }
                _ => {
                    let map = list.insert_container(at, LoroMap::new()).expect("a place in the list");
                    change(&map, &empty, fields);
                    had.insert(at, item.clone());
                }
            }
        }
        // Left over only when two of them had one name.
        if had.len() > now.len() {
            list.delete(now.len(), had.len() - now.len()).expect("items that were there");
        }
        self.log.commit();
        self.items = now;
        true
    }

    pub fn draft(&self) -> String {
        self.draft.get_text(DRAFT).to_string()
    }

    /// The draft is `text` by this Mac's own doing: sent, or put back.
    pub fn set_draft(&mut self, text: &str) {
        type_in(&self.draft, text);
    }

    /// What a client typed (`Client::typing`). Whether it changed anything.
    pub fn typed(&mut self, bytes: &[u8]) -> Result<bool, Refused> {
        let [table, edit] = unpack(bytes).ok_or(Refused)?;
        if table != self.table.as_bytes() || edit.len() > EDIT {
            return Err(Refused);
        }
        let before = self.draft.oplog_vv();
        match self.draft.import(edit) {
            Ok(told) if told.pending.is_none() => Ok(self.draft.oplog_vv() != before),
            _ => Err(Refused),
        }
    }

    /// What a client that has `have` (`Client::have`) lacks, or nothing when it lacks nothing.
    pub fn answer(&mut self, have: &[u8]) -> Option<Vec<u8>> {
        let mut have = unpack::<5>(have).filter(|[table, ..]| *table == self.table.as_bytes());
        // It has what this owner never wrote: this one was opened from a file older than that. They are other documents by now.
        let ahead = |doc: &LoroDoc, have: &[u8]| VersionVector::decode(have).is_ok_and(|have| !doc.oplog_vv().includes_vv(&have));
        if have.is_some_and(|have| ahead(&self.state.doc, have[1]) || ahead(&self.log.doc, have[2])) {
            self.table = name();
            have = None;
        }
        let of = |doc: &LoroDoc, at: usize| Part::of(doc, have.map(|have| have[at]));
        let (state, log) = (of(&self.state.doc, 1), of(&self.log.doc, 2));
        // The draft keeps its past, so a client is never behind it, and what a client has beyond it was typed there.
        let draft = match have.and_then(|have| VersionVector::decode(have[3]).ok()) {
            Some(have) if have.includes_vv(&self.draft.oplog_vv()) => Part::Same,
            Some(have) => self.draft.export(ExportMode::updates(&have)).map_or(Part::Same, Part::Changes),
            None => self.draft.export(ExportMode::Snapshot).map_or(Part::Same, Part::Whole),
        };
        let parts = [state.pack(), log.pack(), draft.pack()];
        let heard = self.draft.oplog_vv();
        // Also told by itself: that what it typed has come.
        let knows = have.and_then(|have| VersionVector::decode(have[4]).ok()).is_some_and(|known| known == heard);
        if knows && parts.iter().all(|(kind, _)| *kind == 0) {
            return None;
        }
        let kinds = parts.map(|(kind, _)| kind);
        Some(pack(&[self.table.as_bytes(), &kinds, parts[0].1, parts[1].1, parts[2].1, &heard.encode()]))
    }
}

/// What an answer changed.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Told {
    pub state: bool,
    pub log: bool,
    pub draft: bool,
    /// The older pages were let go: the conversation went on too far, or is another.
    pub history: bool,
}

/// One screen's copy of a session.
pub struct Client {
    /// The owner's, or empty with nothing of it yet, and after what could not be used.
    table: Vec<u8>,
    state: LoroDoc,
    log: LoroDoc,
    draft: LoroDoc,
    /// What the owner has of the draft.
    heard: VersionVector,
    history: history::History,
}

impl Default for Client {
    fn default() -> Self {
        Self { table: Vec::new(), state: LoroDoc::new(), log: LoroDoc::new(), draft: LoroDoc::new(), heard: VersionVector::default(), history: Default::default() }
    }
}

impl Client {
    /// Its log and draft, for `open`, with what was typed and has not come to the owner. Not the state: a prompt out of a file
    /// may be answered long since, so that is always asked for.
    pub fn save(&self) -> Vec<u8> {
        let draft = self.draft.export(ExportMode::Snapshot).unwrap_or_default();
        pack(&[SAVED, &self.table, &whole(&self.log), &draft, &self.heard.encode()])
    }

    /// What was saved, or nothing when that cannot be read.
    pub fn open(saved: &[u8]) -> Option<Self> {
        let [version, table, log, draft, heard] = unpack(saved)?;
        let of = |bytes: &[u8]| merged(&LoroDoc::new(), 2, bytes, false).ok()?.doc;
        (version == SAVED).then_some(())?;
        Some(Self { table: table.to_vec(), state: LoroDoc::new(), log: of(log)?, draft: of(draft)?, heard: VersionVector::decode(heard).ok()?, history: Default::default() })
    }

    /// What it has, for the owner to answer with the rest.
    pub fn have(&self) -> Vec<u8> {
        if self.table.is_empty() {
            return Vec::new();
        }
        pack(&[&self.table, &self.state.oplog_vv().encode(), &self.log.oplog_vv().encode(), &self.draft.oplog_vv().encode(), &self.heard.encode()])
    }

    /// Takes an answer, late or twice too. One it cannot use shows nothing wrong, and is mended by the next, which is whole.
    pub fn take(&mut self, answer: &[u8]) -> Result<Told, Refused> {
        let taken = self.merge(answer);
        if taken.is_err() {
            self.table.clear();
        }
        taken
    }

    fn merge(&mut self, answer: &[u8]) -> Result<Told, Refused> {
        let shown = if self.history.reading() { self.latest() } else { Vec::new() };
        let [table, kinds, state, log, draft, heard] = unpack(answer).ok_or(Refused)?;
        let &[state_kind, log_kind, draft_kind] = kinds else { return Err(Refused) };
        let heard = VersionVector::decode(heard).map_err(|_| Refused)?;
        let same = self.table == table;
        // Changes to documents it does not have, from an owner that has since ended or before a mistake.
        if !same && [state_kind, log_kind, draft_kind].iter().any(|kind| *kind != 2) {
            return Err(Refused);
        }
        let state = merged(&self.state, state_kind, state, same)?;
        let log = merged(&self.log, log_kind, log, same)?;
        // What was typed here and is not with the owner is typed again into a draft that is another.
        let mine = (!same && !self.heard.includes_vv(&self.draft.oplog_vv())).then(|| self.draft());
        let draft = merged(&self.draft, draft_kind, draft, same)?;
        let mut told = Told { state: state.changed, log: log.changed, draft: draft.changed, history: false };
        self.state = state.doc.unwrap_or_else(|| std::mem::take(&mut self.state));
        self.log = log.doc.unwrap_or_else(|| std::mem::take(&mut self.log));
        self.draft = draft.doc.unwrap_or_else(|| std::mem::take(&mut self.draft));
        if same { self.heard.merge(&heard) } else { self.heard = heard }
        self.table = table.to_vec();
        if let Some(mine) = mine {
            type_in(&self.draft, &mine);
        }
        if told.log && self.history.reading() && !self.history.slid(shown, &self.latest()) {
            self.history.clear();
            told.history = true;
        }
        Ok(told)
    }

    pub fn state(&self) -> Value {
        json(self.state.get_map(STATE).get_deep_value())
    }

    fn latest(&self) -> Vec<Value> {
        match self.log() {
            Value::Array(items) => items,
            _ => Vec::new(),
        }
    }

    /// The reader left the end: nothing that is shown goes until they are back (`show_latest`), and older pages may be asked for.
    pub fn read_back(&mut self) {
        self.history.read_back();
    }

    /// The reader is back at the end, or sent a message: only the latest page is kept.
    pub fn show_latest(&mut self) {
        self.history.clear();
    }

    /// What to ask the page before with, or nothing at the conversation's beginning and for one who is at its end.
    pub fn older(&self) -> Option<&str> {
        self.history.wants()
    }

    /// The answer to the question for the page before, with what it was asked with.
    pub fn take_page(&mut self, asked: &str, mut page: Value) -> Page {
        let latest = self.latest();
        self.history.add(asked, &mut page, &latest)
    }

    /// All there is to show: the older pages, then the latest.
    pub fn items(&self) -> Vec<Value> {
        self.history.items().cloned().chain(self.latest()).collect()
    }

    /// The latest page.
    pub fn log(&self) -> Value {
        json(self.log.get_list(LOG).get_deep_value())
    }

    pub fn draft(&self) -> String {
        self.draft.get_text(DRAFT).to_string()
    }

    /// The draft is `text` on this screen now. It shows here at once, and goes to the owner with `typing`.
    pub fn set_draft(&mut self, text: &str) {
        type_in(&self.draft, text);
    }

    /// What was typed here that the owner is not known to have, or nothing. It may be sent any number of times.
    pub fn typing(&self) -> Option<Vec<u8>> {
        if self.table.is_empty() || self.heard.includes_vv(&self.draft.oplog_vv()) {
            return None;
        }
        let edit = self.draft.export(ExportMode::updates(&self.heard)).ok()?;
        Some(pack(&[&self.table, &edit]))
    }
}

struct Merged {
    /// Another document than the one there was.
    doc: Option<LoroDoc>,
    changed: bool,
}

fn merged(doc: &LoroDoc, kind: u8, bytes: &[u8], same: bool) -> Result<Merged, Refused> {
    let import = |doc: &LoroDoc| doc.import(bytes).ok().filter(|told| told.pending.is_none()).ok_or(Refused);
    match kind {
        0 => Ok(Merged { doc: None, changed: false }),
        1 => {
            let before = doc.oplog_vv();
            import(doc)?;
            Ok(Merged { doc: None, changed: doc.oplog_vv() != before })
        }
        2 => {
            let fresh = LoroDoc::new();
            import(&fresh)?;
            // An older one, come late.
            if same && doc.oplog_vv().includes_vv(&fresh.oplog_vv()) {
                return Ok(Merged { doc: None, changed: false });
            }
            Ok(Merged { doc: Some(fresh), changed: true })
        }
        _ => Err(Refused),
    }
}

/// Makes `map`, which holds `old`, hold `new`, writing only what differs.
fn change(map: &LoroMap, old: &Map<String, Value>, new: &Map<String, Value>) {
    for key in old.keys().filter(|key| !new.contains_key(*key)) {
        map.delete(key).expect("a map of its own document");
    }
    for (key, value) in new.iter().filter(|(key, value)| old.get(*key) != Some(value)) {
        map.insert(key, exact(value)).expect("a map of its own document");
    }
}

/// Makes the draft `text` by the edits between them, so that two who type at once both keep what they typed.
fn type_in(doc: &LoroDoc, text: &str) {
    let draft = doc.get_text(DRAFT);
    let quick = UpdateOptions { timeout_ms: Some(20.0), ..Default::default() };
    // Two long texts with little in common: by its lines, which takes no time.
    if draft.update(text, quick).is_err() {
        draft.update_by_line(text, UpdateOptions::default()).expect("no time is set");
    }
    doc.commit();
}

/// A value as it is kept in a document. Loro has no order for the fields of an object, and its whole numbers end where `i64` does:
/// what has either is kept as it is written in JSON, which no one here has bytes for otherwise.
fn exact(value: &Value) -> LoroValue {
    match value {
        Value::Null => LoroValue::Null,
        Value::Bool(is) => (*is).into(),
        Value::String(text) => text.as_str().into(),
        Value::Number(number) if number.is_f64() => number.as_f64().unwrap_or_default().into(),
        _ => value.as_i64().map_or_else(|| value.to_string().into_bytes().into(), LoroValue::from),
    }
}

fn json(value: LoroValue) -> Value {
    match value {
        LoroValue::Map(fields) => fields.iter().map(|(key, value)| (key.to_string(), json(value.clone()))).collect::<Map<_, _>>().into(),
        LoroValue::List(items) => items.iter().cloned().map(json).collect(),
        LoroValue::Binary(written) => serde_json::from_slice(&written).unwrap_or_default(),
        other => other.into(),
    }
}

/// One no other owner has.
fn name() -> String {
    format!("{:016x}", LoroDoc::new().peer_id())
}

/// Each piece after its length.
fn pack(pieces: &[&[u8]]) -> Vec<u8> {
    let mut packed = Vec::with_capacity(pieces.iter().map(|piece| piece.len() + 4).sum());
    for piece in pieces {
        packed.extend((piece.len() as u32).to_le_bytes());
        packed.extend_from_slice(piece);
    }
    packed
}

fn unpack<const N: usize>(mut bytes: &[u8]) -> Option<[&[u8]; N]> {
    let mut pieces = [&[][..]; N];
    for piece in &mut pieces {
        let (size, rest) = bytes.split_first_chunk::<4>()?;
        (*piece, bytes) = rest.split_at_checked(u32::from_le_bytes(*size) as usize)?;
    }
    bytes.is_empty().then_some(pieces)
}

#[cfg(test)]
mod tests;
