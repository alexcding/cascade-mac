//! One immutable file index per listing. File rows are indices and directory
//! rows carry the end of their subtree, so a collapsed branch costs one step.
//! The breadcrumb and the worktree tree share the index, not their disclosures.
use super::*;
use std::{cmp::Ordering, collections::HashSet, ops::Deref, sync::Arc};
const MATCH_LIMIT: usize = 500;

#[derive(Default)]
pub struct Listing {
    paths: Arc<[String]>,
    full: Outline,
    filtered: Option<(String, Outline)>,
    waiting: Option<Filter>,
}
impl Deref for Listing {
    type Target = [String];
    fn deref(&self) -> &Self::Target {
        &self.paths
    }
}
impl From<Vec<String>> for Listing {
    fn from(paths: Vec<String>) -> Self {
        let full = Outline::build(&paths, "");
        Self {
            paths: paths.into(),
            full,
            filtered: None,
            waiting: None,
        }
    }
}
#[cfg(test)]
impl FromIterator<String> for Listing {
    fn from_iter<T: IntoIterator<Item = String>>(files: T) -> Self {
        files.into_iter().collect::<Vec<_>>().into()
    }
}

#[derive(Default)]
pub struct Expansion {
    open: HashSet<String>,
    closed_matches: HashSet<String>,
}
impl Expansion {
    pub fn reveal(&mut self, path: &str) {
        for (i, _) in path.match_indices('/') {
            self.open.insert(path[..=i].to_owned());
        }
    }
    fn set(&mut self, path: &str, start: usize, searching: bool, default_open: bool) {
        let set = if searching {
            &mut self.closed_matches
        } else {
            &mut self.open
        };
        let Some(chain) = path.get(start..) else {
            return;
        };
        let folders = chain.match_indices('/').map(|(i, _)| &path[..=start + i]);
        let open = if default_open {
            !folders.clone().any(|key| set.contains(key))
        } else {
            folders.clone().all(|key| set.contains(key))
        };
        for key in folders {
            if open == default_open {
                set.insert(key.to_owned());
            } else {
                set.remove(key);
            }
        }
    }
    pub fn changed(&mut self) {
        self.closed_matches.clear()
    }
    #[cfg(test)]
    pub fn contains(&self, key: &str) -> bool {
        self.open.contains(key)
    }
    #[cfg(test)]
    pub fn is_empty(&self) -> bool {
        self.open.is_empty()
    }
}
pub enum Item {
    Folder {
        path: String,
        start: usize,
        depth: usize,
        open: bool,
    },
    File(usize, usize),
}
impl Item {
    pub fn path<'a>(&'a self, files: &'a [String]) -> &'a str {
        match self {
            Item::Folder { path, .. } => path,
            Item::File(i, _) => &files[*i],
        }
    }
}
#[derive(Clone)]
enum Entry {
    Folder(String, usize),
    File(usize),
}
#[derive(Default, Clone)]
struct Outline {
    entries: Vec<Entry>,
    limited: bool,
}

// Compare decimal runs without parsing a possibly enormous integer. Exact
// spelling breaks case and leading-zero ties, keeping directory groups intact.
fn natural(left: &str, right: &str) -> Ordering {
    let (mut x, mut y) = (left.as_bytes(), right.as_bytes());
    while let ([a, rest_x @ ..], [b, rest_y @ ..]) = (x, y) {
        let cmp = if a.is_ascii_digit() && b.is_ascii_digit() {
            let digits = |s: &[u8]| s.iter().take_while(|b| b.is_ascii_digit()).count();
            let (n, m) = (digits(x), digits(y));
            let (part_x, part_y) = (&x[..n], &y[..m]);
            x = &x[n..];
            y = &y[m..];
            let part_x = &part_x[part_x.iter().take_while(|b| **b == b'0').count()..];
            let part_y = &part_y[part_y.iter().take_while(|b| **b == b'0').count()..];
            part_x
                .len()
                .cmp(&part_y.len())
                .then_with(|| part_x.cmp(part_y))
        } else {
            x = rest_x;
            y = rest_y;
            a.to_ascii_lowercase().cmp(&b.to_ascii_lowercase())
        };
        if !cmp.is_eq() {
            return cmp;
        }
    }
    x.len().cmp(&y.len()).then_with(|| left.cmp(right))
}
fn path_cmp(mut a: &str, mut b: &str) -> Ordering {
    loop {
        match (a.split_once('/'), b.split_once('/')) {
            (Some((x, rest_a)), Some((y, rest_b))) if x == y => {
                a = rest_a;
                b = rest_b;
            }
            (Some((x, _)), Some((y, _))) => return natural(x, y),
            (Some(_), None) => return Ordering::Less,
            (None, Some(_)) => return Ordering::Greater,
            (None, None) => return natural(a, b),
        }
    }
}

impl Outline {
    fn build(paths: &[String], query: &str) -> Self {
        Self::matching(paths, query, MATCH_LIMIT)
    }
    fn matching(paths: &[String], query: &str, limit: usize) -> Self {
        let needle = query.to_lowercase();
        let mut ordered = if needle.is_empty() {
            (0..paths.len()).collect::<Vec<_>>()
        } else {
            paths
                .iter()
                .enumerate()
                .filter(|(_, path)| path.to_lowercase().contains(&needle))
                .take(limit + 1)
                .map(|(i, _)| i)
                .collect()
        };
        let limited = !needle.is_empty() && ordered.len() > limit;
        if limited {
            ordered.truncate(limit);
        }
        ordered.sort_unstable_by(|&a, &b| path_cmp(&paths[a], &paths[b]));
        let mut entries: Vec<Entry> = Vec::with_capacity(ordered.len());
        let mut stack: Vec<(usize, &str)> = vec![];
        for index in ordered {
            let file = paths[index].as_str();
            while stack.last().is_some_and(|(_, dir)| !file.starts_with(dir)) {
                let (i, _) = stack.pop().unwrap();
                let end = entries.len();
                if let Entry::Folder(_, e) = &mut entries[i] {
                    *e = end;
                }
            }
            let prefix = stack.last().map_or(0, |(_, dir)| dir.len());
            for (index, _) in file[prefix..].match_indices('/') {
                let path = &file[..=prefix + index];
                stack.push((entries.len(), path));
                entries.push(Entry::Folder(path.into(), 0));
            }
            entries.push(Entry::File(index));
        }
        let end = entries.len();
        for (i, _) in stack {
            if let Entry::Folder(_, e) = &mut entries[i] {
                *e = end
            }
        }
        Self { entries, limited }
    }

    fn rows(&self, root: &str, merge: bool, open: impl Fn(&str) -> bool) -> Vec<Item> {
        let (mut i, end) = if root.is_empty() {
            (0, self.entries.len())
        } else {
            let Some(range) = self
                .entries
                .iter()
                .enumerate()
                .find_map(|(at, node)| match node {
                    Entry::Folder(path, end) if path == root => Some((at + 1, *end)),
                    _ => None,
                })
            else {
                return vec![];
            };
            range
        };
        let mut rows = vec![];
        let mut parents = vec![];
        while i < end {
            while parents.last() == Some(&i) {
                parents.pop();
            }
            let depth = parents.len();
            match &self.entries[i] {
                Entry::File(index) => {
                    rows.push(Item::File(*index, depth));
                    i += 1;
                }
                Entry::Folder(first, stop) => {
                    let start = first[..first.len() - 1].rfind('/').map_or(0, |j| j + 1);
                    let mut path = first;
                    let mut expanded = open(first);
                    while merge
                        && let Some(Entry::Folder(next, next_end)) = self.entries.get(i + 1)
                        && next_end == stop
                    {
                        i += 1;
                        path = next;
                        expanded &= open(next);
                    }
                    rows.push(Item::Folder {
                        path: path.clone(),
                        start,
                        depth,
                        open: expanded,
                    });
                    if expanded {
                        parents.push(*stop);
                        i += 1;
                    } else {
                        i = *stop;
                    }
                }
            }
        }
        rows
    }
}
impl Listing {
    pub fn decode(mut v: Value) -> serde_json::Result<(Self, bool)> {
        let names = serde_json::from_value::<Vec<String>>(v["files"].take())?;
        Ok((Self::from(names), v["truncated"] == true))
    }
    pub fn folder_rows(&self, dir: &str, open: &HashSet<String>) -> Vec<Item> {
        self.full.rows(dir, false, |name| open.contains(name))
    }
}

impl Model {
    pub fn file_filter(&self) -> &TextEdit {
        if self.changed_files() {
            return &self.work.changes.filter;
        }
        self.files_tab().map_or(&self.work.filter, |f| &f.filter)
    }
    fn expansion(&self) -> &Expansion {
        if self.changed_files() {
            return &self.work.changes.expanded;
        }
        self.files_tab()
            .map_or(&self.work.expanded, |f| &f.expanded)
    }
    pub fn expansion_mut(&mut self) -> &mut Expansion {
        if self.changed_files() {
            return &mut self.work.changes.expanded;
        }
        self.editor_expansion()
    }
    pub fn editor_expansion(&mut self) -> &mut Expansion {
        if self.files_tab().is_some() {
            &mut self.web_mut().unwrap().files.as_mut().unwrap().expanded
        } else {
            &mut self.work.expanded
        }
    }
    pub fn toggle_directory(&mut self, start: usize, path: String) {
        let filtering = !self.file_filter().text.trim().is_empty();
        let initial = filtering || self.changed_files();
        self.expansion_mut().set(&path, start, filtering, initial);
        self.work.files_version = self.requests.serial.next();
    }

    fn file_outline(&self) -> Option<std::borrow::Cow<'_, Outline>> {
        let query = self.file_filter().text.trim();
        let files = self.listing();
        if query.is_empty() {
            return Some(std::borrow::Cow::Borrowed(&files.full));
        }
        if let Some((_, hits)) = files.filtered.as_ref().filter(|(text, _)| text == query) {
            return Some(std::borrow::Cow::Borrowed(hits));
        }
        if files.waiting.is_some() {
            return None;
        }
        // A scene with no event host can also supply the initial filter.
        let limit = if self.changed_files() {
            files.len()
        } else {
            MATCH_LIMIT
        };
        Some(std::borrow::Cow::Owned(Outline::matching(
            files, query, limit,
        )))
    }

    pub fn file_rows(&self) -> Option<(Vec<Item>, bool)> {
        let outline = self.file_outline()?;
        let set = self.expansion();
        let searching = !self.file_filter().text.trim().is_empty();
        let default_open = self.changed_files();
        Some((
            outline.rows("", true, |path| {
                if searching {
                    !set.closed_matches.contains(path)
                } else {
                    default_open != set.open.contains(path)
                }
            }),
            outline.limited,
        ))
    }

    pub fn first_file(&self) -> Option<usize> {
        self.file_outline()?.entries.iter().find_map(|e| match e {
            Entry::File(n) => Some(*n),
            _ => None,
        })
    }
}

struct Filter {
    stamp: (u64, u64),
    due: Option<f64>,
    submit: bool,
}
impl Model {
    pub fn list_files(&mut self, (listing, truncated): (Listing, bool)) {
        self.work.files_failed = false;
        self.work.files_truncated = truncated;
        if self.work.files.paths != listing.paths {
            self.work.files = listing;
            self.work.files_version = self.requests.serial.next();
        }
    }
}
impl State {
    pub fn receive_files(
        &mut self,
        attempt: rune::machine::Attempt,
        result: Result<(Listing, bool), String>,
        tx: &mut Tx,
    ) -> bool {
        let listing = match result {
            Ok(files) => files,
            Err(error) => return self.reply(Target::Read(Read::Files, attempt), Err(error), tx),
        };
        if !self.model.requests.complete(&Read::Files, attempt) {
            return false;
        }
        self.model.list_files(listing);
        self.schedule_file_filter(tx);
        tx.instant();
        true
    }

    pub fn schedule_file_filter(&mut self, tx: &mut Tx) {
        let m = &mut self.model;
        let files = &m.work.files;
        let query = m.file_filter();
        let text = query.text.trim();
        if !matches!(m.active_panel(), Panel::Files | Panel::Editor)
            || !m.panel_visible()
            || m.inspector_hidden()
            || text.is_empty()
            || files.is_empty()
            || files.filtered.as_ref().is_some_and(|(q, _)| q == text)
        {
            if m.work.files.waiting.take().is_some() {
                tx.cancel_wake(wakes::FILE_FILTER);
            }
            return;
        }
        let stamp = session::draft_stamp(query);
        if files.waiting.as_ref().is_some_and(|old| old.stamp == stamp) {
            return;
        }
        if self.menu_handle.is_none() {
            let cache = (text.to_owned(), Outline::build(files, text));
            m.work.files.filtered = Some(cache);
        } else {
            let due = tx.clock() + 0.06;
            m.work.files.waiting = Some(Filter {
                stamp,
                due: Some(due),
                submit: false,
            });
            tx.wake_at_key(wakes::FILE_FILTER, due);
        }
    }

    pub fn poll_file_filter(&mut self, now: f64) {
        let m = &mut self.model;
        let Some(job) = m.work.files.waiting.as_mut() else {
            return;
        };
        if !job.due.is_some_and(|due| now >= due) {
            return;
        }
        job.due = None;
        let stamp = job.stamp;
        let Some(handle) = self.menu_handle.clone() else {
            return;
        };
        let names = m.work.files.paths.clone();
        let query = m.file_filter().text.trim().to_owned();
        std::thread::spawn(move || {
            let result = Outline::build(&names, &query);
            handle.update_if(move |s, tx| {
                let m = &mut s.model;
                if !Arc::ptr_eq(&names, &m.work.files.paths)
                    || m.work
                        .files
                        .waiting
                        .as_ref()
                        .is_none_or(|r| r.stamp != stamp)
                    || session::draft_stamp(m.file_filter()) != stamp
                {
                    return false;
                }
                let submit = m.work.files.waiting.take().unwrap().submit;
                m.work.files.filtered = Some((query, result));
                m.work.files_version = m.requests.serial.next();
                if submit {
                    s.submit_file(tx);
                }
                tx.instant();
                true
            });
        });
    }

    pub fn submit_file(&mut self, tx: &mut Tx) {
        if !self.model.changed_files() && self.model.work.files_failed {
            return;
        }
        if !self.model.changed_files()
            && let Some(job) = self.model.work.files.waiting.as_mut()
        {
            job.submit = true;
            return;
        }
        if let Some(index) = self.model.first_file() {
            let key = self.model.file_key(index).into_owned();
            self.act(self.model.choose_file(index), tx);
            tx.scroll_into_view_in("files", key)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn folder_chains_open_as_one_and_filtered_disclosures_are_temporary() {
        let mut s = State::new();
        preview::workspace(&mut s);
        let m = &mut s.model;
        m.reduce(Action::Open(Panel::Files));
        m.work.files = [
            "Z.swift",
            "p/App/z.swift",
            "p/App/Folder10/b.swift",
            "p/App/Folder2/c.swift",
            "p/App/Folder2/b20.swift",
            "p/App/Folder2/b3.swift",
            "a.swift",
        ]
        .into_iter()
        .map(String::from)
        .collect();
        fn shown(m: &Model) -> Vec<String> {
            m.file_rows()
                .unwrap()
                .0
                .iter()
                .map(|r| r.path(&m.work.files).to_string())
                .collect()
        }
        assert_eq!(shown(m), ["p/App/", "a.swift", "Z.swift"]);
        assert_eq!(
            m.listing()[m.first_file().unwrap()],
            "p/App/Folder2/b3.swift"
        );
        m.toggle_directory(0, "p/App/".into());
        assert_eq!(
            shown(m),
            [
                "p/App/",
                "p/App/Folder2/",
                "p/App/Folder10/",
                "p/App/z.swift",
                "a.swift",
                "Z.swift"
            ]
        );
        assert!(m.expansion().contains("p/") && m.expansion().contains("p/App/"));
        *m.file_filter_mut() = TextEdit::new("foldER2");
        assert_eq!(
            shown(m),
            [
                "p/App/Folder2/",
                "p/App/Folder2/b3.swift",
                "p/App/Folder2/b20.swift",
                "p/App/Folder2/c.swift"
            ]
        );
        m.toggle_directory(0, "p/App/Folder2/".into());
        assert_eq!(shown(m), ["p/App/Folder2/"]);
        m.expansion_mut().changed();
        *m.file_filter_mut() = TextEdit::new("");
        assert_eq!(shown(m).len(), 6);
        assert!(!m.expansion().contains("p/App/Folder2/"));
        m.reduce(Action::File("p/App/Folder2/c.swift".into()));
        assert_eq!(shown(m).len(), 9);
        m.toggle_directory("p/App/".len(), "p/App/Folder2/".into());
        assert_eq!(shown(m).len(), 6);
        assert!(m.expansion().contains("p/App/"));
        assert!(!m.expansion().contains("p/App/Folder2/"));
    }

    #[test]
    fn repeated_listings_keep_the_index_and_retired_replies_do_not_replace_it() {
        let mut s = State::new();
        let mut tx = Tx::default();
        preview::workspace(&mut s);
        let old = s.model.requests.begin(Read::Files);
        let now = s.model.requests.begin(Read::Files);
        let files = || Listing::decode(json!({"files":["Test.swift"]})).unwrap();
        assert!(s.receive_files(now, Ok(files()), &mut tx));
        let names = s.model.work.files.paths.clone();
        assert!(!s.receive_files(old, Ok((Listing::default(), false)), &mut tx));
        let later = s.model.requests.begin(Read::Files);
        assert!(s.receive_files(later, Ok(files()), &mut tx));
        assert!(Arc::ptr_eq(&names, &s.model.work.files.paths));
    }

    #[test]
    fn nested_filters_limit_file_count_not_directory_count() {
        let list: Listing = (0..1_001).map(|i| format!("d{i}/f{i}.rs")).collect();
        let filter = Outline::build(&list, ".rs");
        assert!(filter.limited);
        assert_eq!(filter.rows("", true, |_| true).len(), 1000);
        let rows = list.folder_rows("d9/", &HashSet::default());
        assert_eq!(rows[0].path(&list), "d9/f9.rs");
    }
}
