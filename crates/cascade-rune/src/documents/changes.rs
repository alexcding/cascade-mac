//! The changed-file tree points at the exact file indices in the shared
//! Rune diff. Tracked and untracked files have separate index spaces.
use super::outline::{Expansion, Listing};
use super::*;
use cascade_chat_view::diff;
use rune::machine::{Attempt, Effects};

#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    Tree,
    Resize(f32),
    Pick(Attempt, usize),
}
#[derive(Default)]
pub struct Changes {
    pub listing: Listing,
    pub filter: TextEdit,
    pub expanded: Expansion,
    pub tree: TreeSize,
    pub selected: Option<usize>,
    index: Vec<Source>,
}
#[derive(Clone, Copy)]
struct Source {
    untracked: bool,
    index: usize,
    deleted: bool,
}
impl Changes {
    fn replace(&mut self, read: &diff::Read) {
        let mut paths = Vec::new();
        let mut source = Vec::new();
        let selected = self
            .selected
            .and_then(|i| Some((self.listing.get(i)?, self.index.get(i)?.untracked)));
        self.selected = None;
        for (path, status, index) in read.entries() {
            if path.is_empty() || path.len() > 4096 {
                continue;
            }
            if selected.is_some_and(|(old, loose)| path == old && loose == status.is_none()) {
                self.selected = Some(paths.len());
            }
            paths.push(path.to_owned());
            source.push(Source {
                untracked: status.is_none(),
                index,
                deleted: status == Some(diff::Status::Deleted),
            });
        }
        if paths.as_slice() != &*self.listing {
            self.listing = paths.into()
        }
        self.index = source;
    }
    pub fn deleted(&self, i: usize) -> bool {
        self.index.get(i).is_some_and(|f| f.deleted)
    }
    pub fn width(&self, w: f32) -> f32 {
        if self.tree.hidden || w < 320. {
            return 0.;
        }
        self.tree
            .width
            .unwrap_or(240.)
            .clamp(120., (w - 200.).min(400.))
    }
}

impl Model {
    pub fn changed_files(&self) -> bool {
        self.active_panel() == Panel::Changes && self.panel_visible()
    }
    pub fn listing(&self) -> &Listing {
        if self.changed_files() {
            &self.work.changes.listing
        } else {
            &self.work.files
        }
    }
    pub fn file_selected(&self, index: usize) -> bool {
        if self.changed_files() {
            self.work.changes.selected == Some(index)
        } else {
            self.work
                .files
                .get(index)
                .is_some_and(|p| p == self.shown_path())
        }
    }
    pub fn choose_file(&self, index: usize) -> Action {
        if self.changed_files() {
            Action::Changes(Command::Pick(self.work.files_version, index))
        } else {
            Action::File(self.work.files[index].clone())
        }
    }
    pub fn file_key(&self, index: usize) -> std::borrow::Cow<'_, str> {
        if self.changed_files() {
            std::borrow::Cow::Owned(format!("changed-{index}"))
        } else {
            std::borrow::Cow::Borrowed(&self.work.files[index])
        }
    }
    pub fn change_tree(&mut self, cmd: Command) -> Effects<Effect> {
        let mut effects = Effects::none();
        if !self.changed_files() || self.inspector_hidden() {
            return effects;
        }
        let changes = &mut self.work.changes;
        match cmd {
            Command::Tree => changes.tree.hidden = !changes.tree.hidden,
            Command::Resize(w) => changes.tree.width = Some(w.clamp(120., 400.)),
            Command::Pick(version, i) => {
                if version == self.work.files_version
                    && let Some(file) = changes.index.get(i)
                {
                    changes.selected = Some(i);
                    effects.push(Effect::RevealChange(file.untracked, file.index));
                }
            }
        }
        effects
    }
}

pub fn parse(v: Value) -> Result<diff::Read, String> {
    read_patch(v, true)
}
pub(super) fn read_patch(mut v: Value, links: bool) -> Result<diff::Read, String> {
    if !v.is_object() {
        return Err("Could not read this patch.".into());
    }
    v["fileLinks"] = json!(links);
    v["labels"] = json!({"openFile":tr("Open File"),"empty":tr("No changes"),"emptyCommit":tr("No changes in this commit"),"untracked":tr("Untracked files"),"discard":tr("Discard…"),"binary":tr("Binary file"),"large":tr("Diff too large"),"moreFiles":tr("Additional files"),"moreUntracked":tr("Additional untracked files")});
    diff::read_value(v).ok_or_else(|| "Could not read this patch.".into())
}
impl State {
    pub fn receive_diff(
        &mut self,
        kind: Read,
        attempt: Attempt,
        result: Result<diff::Read, String>,
        tx: &mut Tx,
    ) -> bool {
        let read = match result {
            Ok(read) => read,
            Err(error) => return self.reply(Target::Read(kind, attempt), Err(error), tx),
        };
        if !self.model.requests.complete(&kind, attempt) {
            return false;
        }
        self.display_diff(read, tx);
        true
    }
    pub fn show_diff(&mut self, v: Value, tx: &mut Tx) {
        match parse(v) {
            Ok(read) => self.display_diff(read, tx),
            Err(error) => self.model.error = error,
        }
    }
    fn display_diff(&mut self, read: diff::Read, tx: &mut Tx) {
        if self.model.active_panel() == Panel::Changes {
            self.model.work.changes.replace(&read);
            self.model.work.files_version = self.model.requests.serial.next();
        }
        self.model.work.history.detail = None;
        self.diff.show_embedded(read);
        self.diff.changed(tx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const ONE: &str = "diff --git a/src/one.rs b/src/one.rs\n--- a/src/one.rs\n+++ b/src/one.rs\n@@ -1 +1 @@\n-hello\n+world\n";
    const TWO: &str = "diff --git a/src/two.rs b/src/two.rs\ndeleted file mode 100644\n--- a/src/two.rs\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone\n";

    #[test]
    fn refresh_preserves_selection_by_name_and_old_clicks_cannot_choose_another_file() {
        let mut s = State::new();
        let mut tx = Tx::default();
        preview::workspace(&mut s);
        s.model.work.compact_pane = true;
        let load =
            |patch: String| json!({"diff":patch,"untracked":["src/one.rs"],"revision":"now"});
        s.show_diff(load(format!("{ONE}{TWO}")), &mut tx);
        assert_eq!(s.model.listing().len(), 3);
        assert!(s.model.work.changes.deleted(1));
        let old = s.model.choose_file(1);
        let check = |m: &mut Model, index, untracked, expected| {
            let effects = m
                .reduce(m.choose_file(index))
                .into_iter()
                .collect::<Vec<_>>();
            assert_eq!(effects, [Effect::RevealChange(untracked, expected)]);
        };
        check(&mut s.model, 2, true, 0);
        assert!(s.model.file_selected(2));
        assert!(!s.model.file_selected(0));
        check(&mut s.model, 1, false, 1);
        s.show_diff(load(format!("{TWO}{ONE}")), &mut tx);
        assert!(s.model.file_selected(0));
        assert!(s.model.reduce(old).into_iter().next().is_none());
        check(&mut s.model, 0, false, 0);
        s.show_diff(load(ONE.into()), &mut tx);
        assert_eq!(s.model.work.changes.selected, None);
    }
    #[test]
    fn changes_and_files_keep_their_own_filter_rows_and_editor() {
        let mut rt = app().headless_runtime((1160., 640.), rune::Env::new(false, 1.));
        rt.update(|s, _| preview::workspace(s));
        rt.frame(0.);
        rt.click("changed-1");
        rt.frame(0.1);
        assert!(rt.state.model.file_selected(1));
        rt.click("Tests/");
        rt.frame(0.1);
        assert!(rt.find("changed-1").is_none());
        rt.click("filter");
        rt.paste("QuietHoursTests");
        rt.frame(0.1);
        assert!(rt.find("changed-1").is_some());
        assert!(rt.find("changed-0").is_none());
        rt.update(|s, tx| s.act(Action::Open(Panel::Files), tx));
        rt.frame(0.1);
        assert!(rt.state.model.file_filter().text.is_empty());
        rt.click("QuietHours.swift");
        rt.frame(0.1);
        rt.update(|s, tx| {
            s.model.work.doc.replace_text("unsaved");
            s.act(Action::Open(Panel::Changes), tx);
        });
        rt.frame(0.1);
        assert_eq!(rt.state.model.file_filter().text, "QuietHoursTests");
        rt.click("changed-1");
        rt.frame(0.1);
        assert_eq!(rt.state.model.work.doc.text(), "unsaved");
        assert!(rt.state.model.work.doc.dirty());
        assert_eq!(rt.state.model.active_panel(), Panel::Changes);
    }
}
