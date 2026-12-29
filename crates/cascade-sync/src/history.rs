//! What a screen shows of a conversation before the latest page: older pages, each asked for as the reader comes near it. They
//! are in memory alone, and go when the reader is back at the end. No other screen hears where this one is.
use std::collections::HashSet;

use serde_json::Value;

#[derive(Default)]
pub(crate) struct History {
    /// Someone reads further up than the end.
    reading: bool,
    rows: Vec<Value>,
    /// Where the page before begins, once one was read.
    cursor: Option<String>,
    /// There is nothing before what is here.
    begins: bool,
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

    /// The latest page went from `before` to `now`: what slid out of it stays with a reader who is further up. Whether it did, which
    /// it cannot when the two have nothing in common.
    pub(crate) fn slid(&mut self, before: Vec<Value>, now: &[Value]) -> bool {
        let there: HashSet<&str> = now.iter().map(id).collect();
        let Some(joins) = before.iter().position(|item| there.contains(id(item))) else {
            return before.is_empty();
        };
        self.rows.extend(before.into_iter().take(joins));
        true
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
        let new: Vec<Value> = items.into_iter().take(joins.unwrap_or(usize::MAX)).collect();
        let added = new.len();
        self.rows.splice(0..0, new);
        self.cursor = Some(cursor.to_owned());
        self.begins = page["earlier"] != true;
        Page::Added(added)
    }
}
