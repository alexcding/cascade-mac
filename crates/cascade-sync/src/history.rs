//! What a screen shows of a conversation before the latest page: older pages, each asked for as the reader comes near it. They
//! are in memory alone, and go when the reader is back at the end. No other screen hears where this one is.
use std::collections::HashSet;

use serde_json::{Map, Value};

#[derive(Default)]
pub(crate) struct History {
    /// Someone reads further up than the end.
    reading: bool,
    rows: Vec<Value>,
    /// Where the page before begins, once one was read.
    cursor: Option<String>,
    /// There is nothing before what is here.
    begins: bool,
    /// What was shown before the conversation went on by more than a page while nobody looked, until the pages read back to it.
    apart: Option<Box<History>>,
}

/// What came of a page (`Client::take_page`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Page {
    /// So many items came before those there were. None, when all of them were here: the one before is asked for next.
    Added(usize),
    /// It is no longer wanted: the reader is back at the end, or it came twice.
    Late,
    /// It is of another conversation, or does not join what is here. The history is let go, and the reader is at the latest page.
    Gone,
}

fn id(item: &Value) -> &str {
    item["id"].as_str().unwrap_or_default()
}

impl History {
    pub(crate) fn read_back(&mut self) {
        self.reading = true;
    }

    pub(crate) fn reading(&self) -> bool {
        self.reading
    }

    pub(crate) fn clear(&mut self) {
        *self = Self::default();
    }

    pub(crate) fn wants(&self) -> Option<&str> {
        (self.reading && !self.begins).then(|| self.cursor.as_deref().unwrap_or_default())
    }

    pub(crate) fn items(&self) -> impl Iterator<Item = &Value> {
        self.rows.iter()
    }

    /// The pages read since do not come to what was shown before.
    pub(crate) fn apart(&self) -> bool {
        self.apart.is_some()
    }

    pub(crate) fn let_go(&mut self) {
        *self = Self { reading: self.reading, ..Self::default() };
    }

    /// The latest page went from `before` to `now`: what slid out of it stays with a reader who is further up. Whether it did, which
    /// it cannot when the two have nothing in common: all there was is then kept `apart`.
    pub(crate) fn slid(&mut self, before: Vec<Value>, now: &[Value]) -> bool {
        let there: HashSet<&str> = now.iter().map(id).collect();
        let Some(joins) = before.iter().position(|item| there.contains(id(item))) else {
            if !before.is_empty() {
                let mut old = std::mem::take(self);
                old.rows.extend(before);
                self.reading = old.reading;
                self.apart = old.apart.take().or_else(|| Some(Box::new(old)));
                return false;
            }
            return true;
        };
        self.rows.extend(before.into_iter().take(joins));
        // One that had slid out is back on it, once what was asked after it is answered.
        self.rows.retain(|item| !there.contains(id(item)));
        true
    }

    /// Items that changed after they slid out of the latest page, by their `id`. Whether any was here, as it was before.
    pub(crate) fn ended(&mut self, late: &Map<String, Value>) -> bool {
        let mut changed = false;
        for item in &mut self.rows {
            if let Some(now) = late.get(id(item)).filter(|now| *now != item) {
                *item = now.clone();
                changed = true;
            }
        }
        changed
    }

    /// A page as it was answered, `{items, before, earlier}` or `{gone}`, to the question with `asked`.
    pub(crate) fn add(&mut self, asked: &str, page: &mut Value, latest: &[Value]) -> Page {
        if self.wants() != Some(asked) {
            return Page::Late;
        }
        let (Value::Array(items), Some(cursor)) = (page["items"].take(), page["before"].as_str()) else {
            self.clear();
            return Page::Gone;
        };
        let here: HashSet<&str> = self.items().chain(latest).map(id).collect();
        // The first is the file's end, where there may be more by now than the latest page here has: only what is before that.
        let joins = items.iter().position(|item| here.contains(id(item)));
        if joins.is_none() && asked.is_empty() && !here.is_empty() {
            self.clear();
            return Page::Gone;
        }
        let mut new: Vec<Value> = items.into_iter().take(joins.unwrap_or(usize::MAX)).collect();
        self.cursor = Some(cursor.to_owned());
        self.begins = page["earlier"] != true;
        let meets = self.apart.as_ref().and_then(|old| new.iter().enumerate().find_map(|(at, item)| Some((at, old.rows.iter().position(|had| id(had) == id(item))?))));
        if let Some((at, place)) = meets {
            let old = self.apart.take().map(|old| *old).unwrap_or_default();
            // Otherwise the page goes back as far as all there was.
            if place > 0 {
                new = old.rows.into_iter().take(place).chain(new.into_iter().skip(at)).collect();
                (self.cursor, self.begins) = (old.cursor, old.begins);
            }
        }
        let added = new.len();
        self.rows.splice(0..0, new);
        Page::Added(added)
    }
}
