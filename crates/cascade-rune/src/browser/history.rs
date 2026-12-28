//! Optional recent pages, independent of open tabs and WebKit data.
//! Write once at clean quit. Clear or opt out removes the last snapshot now.
use super::*;
use std::{fs, io, path::Path};

const FILE: &str = "rune-history.json";
pub(super) const LIMIT: usize = 100;

#[derive(serde::Serialize, serde::Deserialize)]
struct Recent {
    task: bool,
    key: String,
    visits: Vec<(String, String)>,
}

fn erase(dir: &Path) -> io::Result<()> {
    match fs::remove_file(dir.join(FILE)) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        result => result,
    }
}

impl Browser {
    pub fn restore_history(&mut self, dir: &Path) -> io::Result<()> {
        let file = match fs::File::open(dir.join(FILE)) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
            result => result?,
        };
        for entry in serde_json::from_reader::<_, Vec<Recent>>(io::BufReader::new(file))? {
            let page = if entry.task {
                Page::Task(entry.key)
            } else {
                Page::Chat(entry.key)
            };
            let visits = entry
                .visits
                .into_iter()
                .filter(|(url, _)| restorable(url))
                .take(LIMIT)
                .collect::<Vec<_>>();
            if !visits.is_empty() {
                self.workspaces.entry(page).or_default().visits = visits;
            }
        }
        Ok(())
    }

    pub fn save_history(&self, dir: &Path, enabled: bool) -> io::Result<()> {
        if !enabled {
            return erase(dir);
        }
        let mut entries = Vec::new();
        for (page, tabs) in &self.workspaces {
            let (task, key) = match page {
                Page::Task(id) => (true, id),
                Page::Chat(id) => (false, id),
                _ => continue,
            };
            let visits: Vec<_> = tabs
                .visits
                .iter()
                .filter(|(url, _)| restorable(url))
                .take(LIMIT)
                .cloned()
                .collect();
            if !visits.is_empty() {
                entries.push(Recent {
                    task,
                    key: key.clone(),
                    visits,
                });
            }
        }
        if entries.is_empty() {
            return erase(dir);
        }
        let mut file = tempfile::NamedTempFile::new_in(dir)?;
        let mut writer = io::BufWriter::new(&mut file);
        serde_json::to_writer(&mut writer, &entries)?;
        io::Write::flush(&mut writer)?;
        drop(writer);
        file.persist(dir.join(FILE))?;
        Ok(())
    }
}

impl State {
    pub(super) fn erase_history(&mut self) {
        let Some(handle) = self.menu_handle.clone().filter(|_| !self.preview) else {
            return;
        };
        // Nothing else writes this file until quit. One pending removal covers
        // repeated requests, including a quick off/on toggle.
        if self
            .web_views
            .erasing
            .as_ref()
            .is_some_and(|worker| !worker.is_finished())
        {
            return;
        }
        self.web_views.erasing = Some(std::thread::spawn(move || {
            if let Err(error) = erase(&api::data_dir()) {
                handle.update(move |s, tx| {
                    s.model.browser.cleared_notice = None;
                    s.model.error = trf("Could not delete saved browsing history. %@", &[&error]);
                    tx.instant()
                });
            }
        }));
    }
    pub fn finish_history(&mut self, dir: &Path) -> io::Result<()> {
        if let Some(worker) = self.web_views.erasing.take() {
            let _ = worker.join();
        }
        self.model
            .browser
            .save_history(dir, self.model.prefs.remember_history)
    }
}

#[test]
fn recent_pages_survive_only_by_choice_without_creating_tabs() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let mut browser = Browser::default();
    for (page, url) in [
        (Page::Chat("a".into()), "https://example.org/chat"),
        (Page::Task("a".into()), "https://example.org/task"),
    ] {
        browser.workspaces.entry(page).or_default().visits = vec![
            (url.into(), "Route map".into()),
            ("https://example.org/auth".into(), "Private".into()),
            ("https://example.org/?code=secret".into(), "Callback".into()),
        ];
    }
    browser.save_history(root, true).unwrap();
    let contents = fs::read_to_string(root.join(FILE)).unwrap();
    assert!(!contents.contains("Private") && !contents.contains("secret"));
    let mut restored = Browser::default();
    restored.restore_history(root).unwrap();
    assert_eq!(restored.workspaces.len(), 2);
    for (page, tabs) in &restored.workspaces {
        assert!(tabs.list.is_empty() && tabs.selected.is_none());
        assert_eq!(tabs.visits.len(), 1);
        let expected = if matches!(page, Page::Task(_)) {
            "/task"
        } else {
            "/chat"
        };
        assert!(tabs.visits[0].0.ends_with(expected));
        assert_eq!(tabs.visits[0].1, "Route map");
    }
    restored.save_history(root, false).unwrap();
    assert!(!root.join(FILE).exists());
}
