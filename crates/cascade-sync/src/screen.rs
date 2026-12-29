//! A screen's copy as the chat view reads it: the thread of a session, `{messages, activities, …}`, out of the synced documents and
//! the older pages the reader went back to. What was shown stays for as long as the screen does, so nothing goes from over a reader
//! as the latest page moves on.
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

use crate::{Client, Page, Refused};

pub struct Screen {
    copy: Client,
    /// The thread but for what was said, as its owner last had it. Null before that is told, and with no conversation.
    thread: Value,
    /// The thread's `id`, which what is saved is shown by.
    id: String,
    /// What the agent asks, as its owner last had it.
    asks: Value,
    /// How the agent is, as its transcript tells. Whether it works is another part, which nothing here is drawn by.
    agent: Value,
    /// What is written and not sent, as the owner tells it. It is no part of what is drawn, so it is told beside every answer.
    draft: Value,
    /// Names what there is to show now. It only grows, over a screen made anew too: it is the time of the change.
    change: u64,
}

impl Default for Screen {
    fn default() -> Self {
        Self::of(Client::default())
    }
}

impl Screen {
    /// Goes on from what a screen saved, or from nothing when that cannot be read.
    pub fn open(saved: &[u8]) -> Self {
        let opened = crate::unpack(saved).and_then(|[id, copy]| {
            let id = String::from_utf8(id.to_vec()).ok()?;
            Some(Self { id, ..Self::of(Client::open(copy)?) })
        });
        opened.unwrap_or_default()
    }

    pub fn save(&self) -> Vec<u8> {
        crate::pack(&[self.id.as_bytes(), &self.copy.save()])
    }

    fn of(mut copy: Client) -> Self {
        copy.read_back();
        let mut screen = Self { copy, thread: Value::Null, id: String::new(), asks: Value::Null, agent: Value::Null, draft: Value::Null, change: 0 };
        screen.changed();
        screen
    }

    fn changed(&mut self) {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |time| time.as_millis() as u64);
        self.change = now.max(self.change + 1);
    }

    pub fn have(&self) -> Vec<u8> {
        self.copy.have()
    }

    /// Takes an owner's answer (`Client::take`).
    pub fn take(&mut self, answer: &[u8]) -> Result<(), Refused> {
        let told = self.copy.take(answer)?;
        // The history was let go, and is still wanted.
        self.copy.read_back();
        let mut state = self.copy.state();
        let (thread, asks, agent) = (state["thread"].take(), state["asks"].take(), state["cli"].take());
        let ended = state["late"].as_object().is_some_and(|late| self.copy.ended(late));
        self.draft = state["draft"].take();
        if let Some(id) = thread["id"].as_str() {
            self.id = id.to_owned();
        }
        if told.log || told.history || ended || thread != self.thread || asks != self.asks || agent != self.agent {
            (self.thread, self.asks, self.agent) = (thread, asks, agent);
            self.changed();
        }
        Ok(())
    }

    /// What to ask the page before with, or nothing when all of the conversation is here.
    pub fn older(&self) -> Option<&str> {
        self.copy.older()
    }

    /// What was shown is further back than the pages here (`Client::apart`): they are read until they come to it, or it is let go.
    pub fn apart(&self) -> bool {
        self.copy.apart()
    }

    pub fn let_go(&mut self) {
        self.copy.let_go();
        self.changed();
    }

    /// Takes that page. Nothing once enough of the conversation came: a message of the person's, which a page may be too short to
    /// reach in a long turn, or that there is no more. Otherwise how much came, which is none for a page that was all here.
    pub fn take_page(&mut self, asked: &str, page: Value) -> Option<usize> {
        let Page::Added(count) = self.copy.take_page(asked, page) else {
            self.copy.read_back();
            self.changed();
            return None;
        };
        if count > 0 {
            self.changed();
        }
        let enough = self.older().is_none() || self.copy.items().iter().take(count).any(|item| item["role"] == "user");
        (!enough).then_some(count)
    }

    /// Of what there is to show now (`read`).
    pub fn revision(&self) -> String {
        self.change.to_string()
    }

    /// `id`: an item's, or that of a turn, which a page kept by an app from before items were synced starts at: its message then.
    pub fn has(&self, id: &str) -> bool {
        self.copy.items().iter().any(|item| item["id"].as_str().is_some_and(|had| had == id || had.strip_prefix("user:") == Some(id)))
    }

    /// It has something of the conversation, saved or not.
    pub fn shows(&self) -> bool {
        !self.copy.items().is_empty()
    }

    /// `{revision, draft, snapshot: {snapshotSequence, thread}, from, earlier, partial, asks, agent}`, or the first two alone when it is `since`.
    /// `partial`: it is what was saved, with nothing of how the session is now, its `agent` null.
    pub fn read(&self, since: Option<&str>) -> Value {
        let revision = self.revision();
        if since == Some(revision.as_str()) {
            return json!({ "revision": revision, "draft": self.draft });
        }
        let saved = self.copy.state().as_object().is_none_or(|state| state.is_empty());
        let items = self.copy.items();
        if if saved { items.is_empty() } else { self.thread.is_null() } {
            return json!({ "revision": revision, "draft": self.draft, "snapshot": null, "asks": self.asks, "agent": self.agent });
        }
        let from = items.first().map(|item| item["id"].clone());
        let (mut messages, mut activities) = (Vec::new(), Vec::new());
        for mut item in items {
            let of = item.as_object_mut().and_then(|fields| fields.remove("of"));
            if of == Some(json!("message")) {
                messages.push(item);
            } else if !saved || item["kind"].as_str().is_none_or(|kind| !kind.ends_with(".requested")) {
                // What was asked when it was saved may be answered long since.
                activities.push(item);
            }
        }
        let mut thread = if saved { json!({ "id": self.id }) } else { self.thread.clone() };
        // Before any page was asked for, the owner knows.
        let earlier = match self.older() {
            Some("") => thread["earlier"] == true,
            older => older.is_some(),
        };
        if let Some(fields) = thread.as_object_mut() {
            fields.remove("earlier");
            fields.insert("messages".into(), messages.into());
            fields.insert("activities".into(), activities.into());
        }
        json!({ "revision": revision, "draft": self.draft, "partial": saved, "from": from, "earlier": earlier, "asks": self.asks, "agent": self.agent, "snapshot": { "snapshotSequence": self.change, "thread": thread } })
    }
}
