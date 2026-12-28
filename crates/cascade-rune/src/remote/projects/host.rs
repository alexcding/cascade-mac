//! Project commands are delivered by the existing paired-client allowlist.
//! All access to a host folder happens here, off the event loop. Clients
//! receive directory names, never files or the contents of project scripts.
use super::*;
use std::path::{Path, PathBuf};

pub(in crate::remote) struct Listing {
    key: String,
    result: mpsc::Receiver<Result<Value, String>>,
}
fn visible_folder(path: &Path) -> bool {
    let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
        return false;
    };
    if name.starts_with('.') || name.chars().any(char::is_control) {
        return false;
    }
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or_default();
    if [
        "app",
        "bundle",
        "framework",
        "pkg",
        "plugin",
        "appex",
        "xcodeproj",
        "xcworkspace",
        "playground",
        "xcarchive",
        "photoslibrary",
        "rtfd",
        "pages",
        "numbers",
        "key",
    ]
    .iter()
    .any(|p| ext.eq_ignore_ascii_case(p))
    {
        return false;
    }
    if path.is_symlink() {
        return std::fs::canonicalize(path).is_ok_and(|resolved| visible_folder(&resolved));
    }
    path.is_dir()
}
fn listing(home: &Path, offered: Vec<PathBuf>, path: Option<&str>) -> Result<Value, String> {
    let path = if let Some(path) = path {
        let raw = expand(path, home.to_str().unwrap_or_default());
        if !valid_path(&raw) {
            return Err("Choose an absolute folder path on this Mac.".into());
        }
        PathBuf::from(raw)
    } else {
        offered
            .into_iter()
            .chain([home.join("Developer")])
            .find(|dir| dir.is_absolute() && dir.is_dir())
            .unwrap_or_else(|| home.into())
    };
    let entries =
        std::fs::read_dir(&path).map_err(|e| trf("Could not open that folder. %@", &[&e]))?;
    let mut names = vec![];
    for entry in entries.flatten() {
        if visible_folder(&entry.path())
            && let Ok(name) = entry.file_name().into_string()
        {
            names.push(name)
        }
    }
    names.sort_by_cached_key(|s| s.to_lowercase());
    Ok(json!({"path":path, "home":home, "parent":path.parent(), "folders":names}))
}
impl State {
    pub(in crate::remote) fn host_folders(&mut self, key: &str, args: &Value) {
        if self.host.incoming.listing.is_some() {
            self.answer_host(key, Err("Another folder is opening. Try again.".into()));
            return;
        }
        let Some(home) = std::env::home_dir() else {
            return self.answer_host(key, Err("This Mac’s home folder isn’t available.".into()));
        };
        let asked = args["path"].as_str().map(str::to_owned);
        let offered = self
            .model
            .library
            .projects
            .iter()
            .rev()
            .filter_map(|p| Path::new(&p.info.workspace).parent().map(Path::to_path_buf))
            .collect();
        let (done, result) = mpsc::channel();
        let wake = self.wake.get().cloned();
        std::thread::spawn(move || {
            let _ = done.send(listing(&home, offered, asked.as_deref()));
            if let Some(wake) = wake {
                wake()
            }
        });
        self.host.incoming.listing = Some(Listing {
            key: key.into(),
            result,
        });
    }
    pub(in crate::remote) fn settle_folder(&mut self) {
        let Some(listing) = self.host.incoming.listing.take() else {
            return;
        };
        let result = match listing.result.try_recv() {
            Ok(result) => result,
            Err(mpsc::TryRecvError::Empty) => {
                self.host.incoming.listing = Some(listing);
                return;
            }
            _ => Err("The folder couldn’t be opened.".into()),
        };
        if self.model.settings.remote["enabled"] == true {
            self.answer_host(&listing.key, result)
        } else {
            self.answer_host(&listing.key, Err("Remote access is off.".into()))
        }
    }
}

#[test]
fn folder_listing_offers_a_sibling_and_never_returns_file_or_package_contents() {
    let dir = tempfile::tempdir().unwrap();
    for name in [
        "Developer",
        "beta",
        "Alpha",
        ".hidden",
        "Secret.app",
        "Project.xcodeproj",
    ] {
        std::fs::create_dir(dir.path().join(name)).unwrap();
    }
    std::fs::write(dir.path().join("token"), b"private").unwrap();
    let root = dir.path();
    let data = listing(root, vec![], Some("~")).unwrap();
    assert_eq!(data["folders"], json!(["Alpha", "beta", "Developer"]));
    assert_eq!(data["home"], json!(root));
    let offered = listing(root, vec![root.join("missing"), root.join("beta")], None).unwrap();
    assert_eq!(offered["path"], json!(root.join("beta")));
    assert_eq!(offered["parent"], json!(root));
    let fallback = listing(root, vec![], None).unwrap();
    assert_eq!(fallback["path"], json!(root.join("Developer")));
    assert!(listing(root, vec![], Some("relative")).is_err());
    assert!(listing(root, vec![], Some("~/../other")).is_err());
}
