//! Files tabs keep navigation state only. Every tab uses the workspace's
//! file index and revision-checked document buffers, including unsaved edits.
use super::*;

#[derive(Default)]
pub struct Files {
    pub tree_size: documents::TreeSize,
    pub filter: TextEdit,
    pub expanded: documents::outline::Expansion,
    pub path: Option<String>,
}

impl Model {
    pub fn files_tab(&self) -> Option<&Files> {
        self.web()?.files.as_deref()
    }
    pub fn panel_visible(&self) -> bool {
        self.web().is_none_or(|tab| tab.files.is_some())
    }
    pub fn active_panel(&self) -> Panel {
        match self.files_tab() {
            Some(f) if f.path.is_some() => Panel::Editor,
            Some(_) => Panel::Files,
            None => self.work.panel,
        }
    }
    pub fn file_filter_mut(&mut self) -> &mut TextEdit {
        if self.changed_files() {
            return &mut self.work.changes.filter;
        }
        let tab = self
            .browser
            .workspaces
            .get_mut(&self.page)
            .and_then(|tabs| {
                tabs.list
                    .iter_mut()
                    .find(|tab| Some(tab.id) == tabs.selected)
            })
            .and_then(|tab| tab.files.as_deref_mut());
        match tab {
            Some(f) => &mut f.filter,
            None => &mut self.work.filter,
        }
    }
    pub(super) fn new_files_tab(&mut self) -> Effects<Effect> {
        // The built-in inspector may itself be showing Files. Promote it
        // before opening a second explorer so it keeps the original path.
        if matches!(self.work.panel, Panel::Files | Panel::Editor) {
            let previous = self.web().map(|tab| tab.id);
            self.browser.add(self.page.clone(), None);
            let tabs = self.browser.workspaces.get_mut(&self.page).unwrap();
            let mut first = tabs.list.pop().unwrap();
            first.title = tr("Files").into();
            first.files = Some(Box::new(Files {
                tree_size: self.work.tree_size,
                expanded: std::mem::take(&mut self.work.expanded),
                filter: std::mem::take(&mut self.work.filter),
                path: (self.work.panel == Panel::Editor).then(|| self.work.doc.filename.clone()),
            }));
            tabs.list.insert(0, first);
            tabs.selected = previous;
            self.work.panel = Panel::Changes;
        }
        if !self.web().is_some_and(Tab::replaceable) {
            self.browser.add(self.page.clone(), None);
        }
        let tab = self.web_mut().unwrap();
        tab.files = Some(Box::default());
        tab.title = tr("Files").into();
        self.reduce(Action::Open(Panel::Files))
    }
    pub fn resume_files_tab(&mut self) -> Effects<Effect> {
        let Some(files) = self.files_tab() else {
            return Effects::none();
        };
        match files.path.clone() {
            Some(path) => self.reduce(Action::File(path)),
            None => self.reduce(Action::Open(Panel::Files)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn files_tabs_keep_independent_trees_but_one_dirty_buffer_per_path() {
        let mut s = State::new();
        preview::files_tabs(&mut s);
        let m = &mut s.model;
        let first = m.tabs().unwrap().list[0].id;
        let second = m.web().unwrap().id;
        assert_ne!(first, second);
        *m.file_filter_mut() = TextEdit::new("test");
        m.browse(Command::Select(first));
        assert_eq!(m.active_panel(), Panel::Editor);
        assert_eq!(m.work.doc.filename, "QuietHours.swift");
        assert!(m.files_tab().unwrap().expanded.is_empty());
        assert_eq!(m.file_filter_mut().text, "");
        m.work.doc.replace_text("draft one");
        m.browse(Command::Select(second));
        assert_eq!(m.file_filter_mut().text, "test");
        assert!(m.files_tab().unwrap().expanded.contains("Tests/"));
        m.reduce(Action::File("Tests/Second.swift".into()));
        m.work.doc.replace_text("draft two");
        m.work.doc.revision = "r2".into();
        m.browse(Command::Select(first));
        assert_eq!(m.work.doc.text(), "draft one");
        m.reduce(Action::File("Tests/Second.swift".into()));
        assert_eq!(m.work.doc.text(), "draft two");
        m.work.doc.replace_text("shared changes");
        m.browse(Command::Close);
        assert_eq!(m.web().unwrap().id, second);
        assert_eq!(m.work.doc.text(), "shared changes");
        assert!(m.work.modified("QuietHours.swift"));
        assert!(m.work.modified("Tests/Second.swift"));
        m.browse(Command::Visit("github.com".into()));
        assert!(m.web().unwrap().url.is_empty());
    }

    #[test]
    fn files_reopen_in_their_own_session_and_only_restore_empty_trees_from_disk() {
        let mut s = State::new();
        preview::files_tabs(&mut s);
        let m = &mut s.model;
        let page = m.page.clone();
        let id = m.tabs().unwrap().list[0].id;
        m.browse(Command::Select(id));
        m.reduce(Action::Select(Page::Dashboard));
        assert!(m.files_tab().is_none());
        m.reduce(Action::Select(page.clone()));
        assert_eq!(m.work.doc.filename, "QuietHours.swift");
        let dir = tempfile::tempdir().unwrap();
        m.browser.save(dir.path(), true).unwrap();
        let mut restored = Browser::default();
        restored.restore(dir.path()).unwrap();
        let tabs = &restored.workspaces[&page];
        assert_eq!(tabs.list.len(), 2);
        assert_eq!(tabs.selected, Some(tabs.list[0].id));
        assert!(
            tabs.list
                .iter()
                .all(|t| t.files.as_ref().is_some_and(|f| f.path.is_none()) && !t.asleep)
        );
    }
}
