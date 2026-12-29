//! A session kept the same on every screen that shows it (docs/CHAT-SYNC.md). Loro does the syncing; here is what is synced
//! and who may write it.
//!
//! The Mac a session runs on has its `Owner`, and every screen, that Mac's own included, a `Client`. A client says what it
//! has (`Client::have`), and is answered with what is new (`Owner::answer`). It is two documents, since each is sent in its own
//! way: the state (what the agent does and asks, the draft) and the log (the latest page). The owner alone writes in them: what
//! is done on a screen, typing in the draft too, is asked of that Mac, and comes back as the state it made.
//!
//! Both are kept in a file (`save`, `open`, `file`), so that a screen shows a session at once, and has only what is new to ask for.
use std::fmt;

pub mod file;
mod history;
mod screen;

pub use history::Page;
pub use screen::Screen;

use loro::{ExportMode, Frontiers, LoroDoc, LoroMap, LoroValue, ValueOrContainer, VersionVector};
use serde_json::{Map, Value};

/// How many changes of a document are kept at least for a client that was away, and twice as many at most. One from before
/// them is sent the document whole.
const PAST: usize = 250;
/// From what size on changes are held against the document whole, and the shorter sent.
const LARGE: usize = 16 * 1024;

/// What a saved copy begins with. Another version's is not opened, and made anew.
const SAVED: &[u8] = b"cascade-sync 2";

const STATE: &str = "state";
const LOG: &str = "log";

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
    told: Map<String, Value>,
    items: Vec<Value>,
}

impl Default for Owner {
    fn default() -> Self {
        Self { table: name(), state: Written::new(), log: Written::new(), told: Map::new(), items: Vec::new() }
    }
}

impl Owner {
    /// It as it is now, for `open`.
    pub fn save(&self) -> Vec<u8> {
        pack(&[SAVED, self.table.as_bytes(), &whole(&self.state.doc), &whole(&self.log.doc)])
    }

    /// What was saved, or nothing when that cannot be read. It goes on under the same name, so a client that has all of it is sent
    /// nothing. It writes as another than the one that saved, whose last changes may not be in the file: one with those is
    /// known by them (`answer`).
    pub fn open(saved: &[u8]) -> Option<Self> {
        let [version, table, state, log] = unpack(saved)?;
        if version != SAVED || table.is_empty() {
            return None;
        }
        let of = |bytes: &[u8]| merged(&LoroDoc::new(), 2, bytes, false).ok()?.doc;
        let written = |bytes: &[u8]| Some(Written { doc: of(bytes)?, ..Written::new() });
        let (state, log) = (written(state)?, written(log)?);
        let Value::Object(told) = json(state.doc.get_map(STATE).get_deep_value()) else { return None };
        let Value::Array(items) = json(log.doc.get_list(LOG).get_deep_value()) else { return None };
        Some(Self { table: String::from_utf8(table.to_vec()).ok()?, state, log, told, items })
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

    /// The state, as it was last set.
    pub fn state(&self) -> &Map<String, Value> {
        &self.told
    }

    /// The latest page, as it was last set.
    pub fn log(&self) -> &[Value] {
        &self.items
    }

    /// What a client that has `have` (`Client::have`) lacks, or nothing when it lacks nothing.
    pub fn answer(&mut self, have: &[u8]) -> Option<Vec<u8>> {
        let mut have = unpack::<3>(have).filter(|[table, ..]| *table == self.table.as_bytes());
        // It has what this owner never wrote: this one was opened from a file older than that. They are other documents by now.
        let ahead = |doc: &LoroDoc, have: &[u8]| VersionVector::decode(have).is_ok_and(|have| !doc.oplog_vv().includes_vv(&have));
        if have.is_some_and(|have| ahead(&self.state.doc, have[1]) || ahead(&self.log.doc, have[2])) {
            self.table = name();
            have = None;
        }
        let of = |doc: &LoroDoc, at: usize| Part::of(doc, have.map(|have| have[at]));
        let (state, log) = (of(&self.state.doc, 1), of(&self.log.doc, 2));
        let parts = [state.pack(), log.pack()];
        if have.is_some() && parts.iter().all(|(kind, _)| *kind == 0) {
            return None;
        }
        let kinds = parts.map(|(kind, _)| kind);
        Some(pack(&[self.table.as_bytes(), &kinds, parts[0].1, parts[1].1]))
    }
}

/// What an answer changed.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Told {
    pub state: bool,
    pub log: bool,
    /// The older pages are not shown: the conversation went on too far, or is another (`Client::apart`).
    pub history: bool,
}

/// One screen's copy of a session.
#[derive(Default)]
pub struct Client {
    /// The owner's, or empty with nothing of it yet, and after what could not be used.
    table: Vec<u8>,
    state: LoroDoc,
    log: LoroDoc,
    history: history::History,
}

impl Client {
    /// Its log, for `open`. Not the state: a prompt out of a file may be answered long since, so that is always asked for.
    pub fn save(&self) -> Vec<u8> {
        pack(&[SAVED, &self.table, &whole(&self.log)])
    }

    /// What was saved, or nothing when that cannot be read.
    pub fn open(saved: &[u8]) -> Option<Self> {
        let [version, table, log] = unpack(saved)?;
        let of = |bytes: &[u8]| merged(&LoroDoc::new(), 2, bytes, false).ok()?.doc;
        (version == SAVED).then_some(())?;
        Some(Self { table: table.to_vec(), log: of(log)?, ..Self::default() })
    }

    /// What it has, for the owner to answer with the rest.
    pub fn have(&self) -> Vec<u8> {
        if self.table.is_empty() {
            return Vec::new();
        }
        pack(&[&self.table, &self.state.oplog_vv().encode(), &self.log.oplog_vv().encode()])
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
        let [table, kinds, state, log] = unpack(answer).ok_or(Refused)?;
        let &[state_kind, log_kind] = kinds else { return Err(Refused) };
        let same = self.table == table;
        // Changes to documents it does not have, from an owner that has since ended or before a mistake.
        if !same && [state_kind, log_kind].iter().any(|kind| *kind != 2) {
            return Err(Refused);
        }
        let state = merged(&self.state, state_kind, state, same)?;
        let log = merged(&self.log, log_kind, log, same)?;
        let mut told = Told { state: state.changed, log: log.changed, history: false };
        self.state = state.doc.unwrap_or_else(|| std::mem::take(&mut self.state));
        self.log = log.doc.unwrap_or_else(|| std::mem::take(&mut self.log));
        self.table = table.to_vec();
        if told.log && self.history.reading() && !self.history.slid(shown, &self.latest()) {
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

    /// More came at once than the latest page holds, so what was shown before is not joined to it. It is again once the pages asked
    /// for (`older`) come to it.
    pub fn apart(&self) -> bool {
        self.history.apart()
    }

    /// It is too far, or of another conversation: the latest page alone is shown, without the pages read to look for it.
    pub fn let_go(&mut self) {
        self.history.let_go();
    }

    /// What the owner tells of items that are no longer in its latest page: a step that ended since (`History::ended`).
    pub(crate) fn ended(&mut self, late: &Map<String, Value>) -> bool {
        self.history.ended(late)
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
