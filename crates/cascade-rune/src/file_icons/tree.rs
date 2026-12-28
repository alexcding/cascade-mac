//! The worktree list and breadcrumb use system file-type icons. Only ask
//! Rune for types currently in the viewport. Never open the user's files
//! or resolve paths from a remote listing to render an icon.
use super::*;
use std::{collections::BTreeSet, path::Path};

const FOLDER: &str = "/";
fn kind(path: &str) -> String {
    if path.ends_with('/') {
        return FOLDER.into();
    }
    Path::new(path)
        .extension()
        .and_then(|e| e.to_str())
        .filter(|ext| {
            ext.len() <= 40
                && ext
                    .chars()
                    .all(|c| c.is_alphanumeric() || "_-+".contains(c))
        })
        .unwrap_or("")
        .to_ascii_lowercase()
}

#[derive(Default)]
pub struct FileTypes {
    pub revision: u64,
    visible: [BTreeSet<String>; 2],
    cache: HashMap<String, Option<rune::Pixels>>,
    loading: bool,
}
impl FileTypes {
    pub fn get(&self, path: &str) -> Option<&rune::Pixels> {
        self.cache.get(&kind(path))?.as_ref()
    }
    fn missing(&self) -> Vec<String> {
        self.visible[0]
            .union(&self.visible[1])
            .filter(|k| !self.cache.contains_key(*k))
            .cloned()
            .collect()
    }
}

// A directory with an ordinary name represents the generic folder. A
// synthetic path beneath it gets a type icon even for a deleted file.
fn load(parent: &Path, extension: &str) -> Option<rune::Pixels> {
    let path = if extension == FOLDER {
        parent.to_owned()
    } else {
        parent.join("Document").with_extension(extension)
    };
    let (w, h, rgba) = rune::image::app_icon_rgba(&path, 32).ok()?;
    Some(rune::Pixels::from_rgba(w, h, rgba))
}

impl State {
    pub fn visible_types(
        &mut self,
        card: bool,
        rows: &[documents::outline::Item],
        range: std::ops::Range<usize>,
    ) -> bool {
        if !cfg!(target_os = "macos") || self.menu_handle.is_none() {
            return false;
        }
        let files = self.model.listing();
        self.model.icons.tree.visible[card as usize] = range
            .filter_map(|i| rows.get(i))
            .map(|row| kind(row.path(files)))
            .collect();
        self.decode_types();
        false
    }
    fn decode_types(&mut self) {
        let tree = &mut self.model.icons.tree;
        if tree.loading {
            return;
        }
        let keys = tree.missing();
        if keys.is_empty() {
            return;
        }
        let Some(handle) = self.menu_handle.clone() else {
            return;
        };
        tree.loading = true;
        std::thread::spawn(move || {
            let dir = tempfile::tempdir().ok();
            let loaded = keys
                .into_iter()
                .map(|key| {
                    let icon = dir.as_ref().and_then(|d| load(d.path(), &key));
                    (key, icon)
                })
                .collect::<Vec<_>>();
            handle.update(move |s, tx| {
                let tree = &mut s.model.icons.tree;
                tree.loading = false;
                tree.cache.extend(loaded);
                if tree.cache.len() > 96 {
                    tree.cache
                        .retain(|key, _| tree.visible.iter().any(|types| types.contains(key)));
                }
                tree.revision = tree.revision.wrapping_add(1);
                s.decode_types();
                tx.instant()
            });
        });
    }
}

#[cfg(all(test, target_os = "macos"))]
#[test]
fn tree_uses_rune_system_icons_without_opening_worktree_paths() {
    assert_eq!(kind("Sources/Project/"), FOLDER);
    assert_eq!(kind("a/Button.Swift"), "swift");
    assert_eq!(kind("a/.gitignore"), "");
    assert_eq!(kind("Project.md/secret"), "");
    let dir = tempfile::tempdir().unwrap();
    for ext in [FOLDER, "swift", "png", ""] {
        assert!(load(dir.path(), ext).is_some(), "{ext}");
    }
    assert_eq!(dir.path().read_dir().unwrap().count(), 0);
}
