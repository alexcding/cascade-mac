//! Literal file search. Highlight only the first 2,000 matches, but search
//! and replace over the whole document, including text beyond that limit.
use super::*;
use regex::{Regex, RegexBuilder};
use std::{
    cell::{Ref, RefCell},
    ops::Range,
};
const MAX_MARKS: usize = 2_000;
const MAX_SIZE: usize = 5 * 1024 * 1024;

#[derive(Default)]
pub struct Finder {
    pub replace: TextEdit,
    pub replacing: bool,
    pub exact: bool,
    pub words: bool,
    cache: RefCell<Option<Matches>>,
}
#[derive(PartialEq)]
struct Key {
    doc: (u64, u64),
    query: (u64, u64),
    exact: bool,
    words: bool,
}
pub struct Matches {
    key: Key,
    regex: Regex,
    pub marks: Vec<Range<usize>>,
    pub many: bool,
}
impl Matches {
    pub fn position(&self, current: (usize, usize)) -> String {
        let count = self.marks.len();
        if count == 0 {
            return "No matches".into();
        }
        let total = if self.many {
            format!("{count}+")
        } else {
            format!("{count}")
        };
        if let Ok(index) = self
            .marks
            .binary_search_by_key(&current, |r| (r.start, r.end))
        {
            format!("{} of {total}", index + 1)
        } else {
            total
        }
    }
}
impl Finder {
    pub fn matches(&self, doc: &TextEdit, query: &TextEdit) -> Option<Ref<'_, Matches>> {
        if query.text.is_empty() {
            return None;
        }
        let key = Key {
            doc: session::draft_stamp(doc),
            query: session::draft_stamp(query),
            exact: self.exact,
            words: self.words,
        };
        let ready = self.cache.borrow().as_ref().is_some_and(|c| c.key == key);
        if !ready {
            let mut pattern = regex::escape(&query.text);
            if self.words {
                pattern = format!(r"\b{pattern}\b");
            }
            let regex = RegexBuilder::new(&pattern)
                .case_insensitive(!self.exact)
                .build()
                .ok()?;
            let mut found = regex.find_iter(&doc.text);
            let marks = found.by_ref().take(MAX_MARKS).map(|v| v.range()).collect();
            let many = found.next().is_some();
            drop(found);
            self.cache.replace(Some(Matches {
                key,
                regex,
                marks,
                many,
            }));
        }
        Some(Ref::map(self.cache.borrow(), |v| v.as_ref().unwrap()))
    }
    pub fn clear_matches(&self) {
        self.cache.replace(None);
    }
}
impl Workspace {
    pub fn search_file(&mut self, back: bool) -> bool {
        self.select_match(back, false)
    }
    pub(super) fn select_match(&mut self, back: bool, incremental: bool) -> bool {
        let Some(doc) = self.doc.edit_mut() else {
            return false;
        };
        let Some(found) = self.finder.matches(doc, &self.find) else {
            return false;
        };
        let (a, b) = doc.range();
        let at = if back {
            let matches = found.regex.find_iter(&doc.text);
            matches
                .take_while(|m| m.end() <= a)
                .last()
                .or_else(|| found.regex.find_iter(&doc.text).last())
        } else {
            found
                .regex
                .find_at(&doc.text, if incremental { a } else { b })
                .or_else(|| found.regex.find(&doc.text))
        };
        if let Some(m) = at {
            doc.set_selection(m.start(), m.end());
            true
        } else {
            false
        }
    }
    pub(super) fn replace_matches(&mut self, all: bool) -> Result<bool, &'static str> {
        if !self.doc.writable() {
            return Err("This file is read-only.");
        }
        let doc = self.doc.edit_mut().unwrap();
        let Some(found) = self.finder.matches(doc, &self.find) else {
            return Ok(false);
        };
        let value = &self.finder.replace.text;
        let (a, b) = doc.range();
        if !all {
            let selected = found
                .regex
                .find_at(&doc.text, a)
                .is_some_and(|m| m.range() == (a..b));
            if !selected {
                return Ok(false);
            }
            if doc.text.len() - (b - a) + value.len() > MAX_SIZE {
                return Err("Replacement would exceed the 5 MB file limit.");
            }
            doc.break_history_group();
            doc.insert(value);
            doc.break_history_group();
            return Ok(true);
        }
        if found.marks.is_empty() {
            return Ok(false);
        }
        let mut result = String::with_capacity(doc.text.len().min(MAX_SIZE));
        let mut end = 0;
        let mut caret = a;
        for m in found.regex.find_iter(&doc.text) {
            if result.len() + m.start() - end + value.len() > MAX_SIZE {
                return Err("Replacement would exceed the 5 MB file limit.");
            }
            result.push_str(&doc.text[end..m.start()]);
            result.push_str(value);
            if m.start() <= a {
                caret = result.len() + a.saturating_sub(m.end())
            }
            end = m.end();
        }
        if result.len() + doc.text.len() - end > MAX_SIZE {
            return Err("Replacement would exceed the 5 MB file limit.");
        }
        result.push_str(&doc.text[end..]);
        doc.break_history_group();
        doc.replace_text_recorded(result);
        doc.set_caret(caret);
        doc.break_history_group();
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn whole_words_and_literal_replacements_keep_unicode_and_undo_together() {
        let mut w = Workspace::default();
        let original = "A ππ π Π\nπ and $0.";
        w.doc.load(original, "1", false);
        w.find = TextEdit::new("π");
        w.finder.replace = TextEdit::new("🦀$1");
        w.finder.words = true;
        assert!(w.search_file(false));
        assert_eq!(w.doc.edit().unwrap().range(), (7, 9));
        w.finder.exact = true;
        assert!(w.replace_matches(true).unwrap());
        assert_eq!(w.doc.text(), "A ππ 🦀$1 Π\n🦀$1 and $0.");
        w.doc.edit_mut().unwrap().undo();
        assert_eq!(w.doc.text(), original);
        assert!(!w.doc.dirty());
        w.finder.exact = false;
        assert!(w.replace_matches(true).unwrap());
        assert_eq!(w.doc.text(), "A ππ 🦀$1 🦀$1\n🦀$1 and $0.");
    }
    #[test]
    fn match_limit_does_not_limit_replacement_and_expansion_is_atomic() {
        let mut w = Workspace::default();
        w.doc.load(&"x".repeat(5001), "r", false);
        w.find = TextEdit::new("x");
        {
            let results = w.finder.matches(w.doc.edit().unwrap(), &w.find).unwrap();
            assert!(results.many);
            assert_eq!(results.marks.len(), MAX_MARKS);
        }
        w.finder.replace = TextEdit::new("b".repeat(1100));
        assert!(w.replace_matches(true).is_err() && !w.doc.dirty());
        w.finder.replace = TextEdit::new("a");
        assert!(w.replace_matches(true).unwrap());
        assert_eq!(w.doc.text(), "a".repeat(5001));
        assert!(!w.search_file(false));
        w.doc.load("X", "r", true);
        assert!(w.search_file(false));
        assert!(w.replace_matches(false).is_err());
        assert_eq!(w.doc.text(), "X");
    }
}
