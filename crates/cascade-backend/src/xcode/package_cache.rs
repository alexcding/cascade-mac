//! Seed a linked worktree from the main checkout before Xcode starts resolving.
//! Only the staged copy is edited. A miss always leaves Xcode free to resolve normally.
use super::{derived_data_name, read_json, resolved_versions, workspace_moves_derived_data};
use crate::cli;
use anyhow::{ensure, Context, Result};
use std::{
    ffi::CString,
    fs,
    future::Future,
    os::unix::ffi::OsStrExt,
    path::{Path, PathBuf},
    pin::Pin,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::Duration,
};

pub(super) fn prepare(
    target: &Path,
    roots: &[PathBuf],
    data: &Path,
) -> Option<Pin<Box<dyn Future<Output = Option<super::Reused>> + Send>>> {
    let derived = roots.first()?.clone();
    let destination = derived.join(derived_data_name(target)?).join("SourcePackages");
    if destination.exists() || workspace_moves_derived_data(target) {
        return None;
    }
    let project = target.to_owned();
    let data = data.to_owned();
    main_document(target)?;
    Some(Box::pin(async move {
        // Made before the worktree's turn came: a query or a warm-up ahead of it may have
        // filled the folder since, and what that one did is the result to keep.
        if destination.exists() {
            return None;
        }
        // Use the same Xcode installation and version stamp as the build settings
        // query. Starting another xcodebuild for each cold worktree costs a launch.
        let mut version = super::xcode_identity();
        if version.ends_with('|') {
            version.clear();
        }
        Some(seed(project, derived, data, version).await.unwrap_or_else(|error| {
                tracing::debug!("Xcode package cache miss: {error}");
                let reason = match error.to_string().as_str() {
                    "edited package" => "edited",
                    "different pins" => "pins",
                    "no package source" => "cold",
                    _ => "invalid",
                };
                (0, reason)
            }))
    }))
}

// Verify both directions of Git's worktree registration. The same relative project
// in an unrelated clone or a directory with the same name is not a cache source.
pub(super) fn main_document(project: &Path) -> Option<PathBuf> {
    let tree = project
        .ancestors()
        .skip(1)
        .find(|dir| dir.join(".git").exists())?;
    let marker = tree.join(".git");
    let link = fs::read_to_string(&marker).ok()?;
    let admin = tree
        .join(link.trim_end().strip_prefix("gitdir: ")?)
        .canonicalize()
        .ok()?;
    let git = admin.parent()?.parent()?;
    if !git.ends_with(".git") || !admin.parent()?.ends_with("worktrees") {
        return None;
    }
    let back = fs::read_to_string(admin.join("gitdir")).ok()?;
    if admin.join(back.trim_end()).canonicalize().ok()? != marker.canonicalize().ok()? {
        return None;
    }
    let main = git.parent()?.join(project.strip_prefix(tree).ok()?);
    (main.canonicalize().ok()? == main && main != project).then_some(main)
}

/// What Finder leaves in a folder someone looked at.
const FINDER: &str = ".DS_Store";

/// A `git status` line for an untracked or ignored file of Finder's, which edits no package.
fn finder_only(line: &str) -> bool {
    line.strip_prefix("? ")
        .or_else(|| line.strip_prefix("! "))
        .is_some_and(|path| Path::new(path.trim_matches('"')).file_name() == Some(FINDER.as_ref()))
}

const STORE: &str = "xcode-package-snapshots-v1";
const LIMIT: u64 = 5 * 1024 * 1024 * 1024;

// Names are scoped to the original checkout, not just a possibly identical lockfile
// in another repository. Snapshots hold sources only, never compiled products.
fn entry(data: &Path, main: &Path, pins: &[u8], version: &str) -> Option<PathBuf> {
    use sha2::{Digest, Sha256};
    if version.trim().is_empty() {
        return None;
    }
    let key = Sha256::new()
        .chain_update(main.as_os_str().as_bytes())
        .chain_update([0])
        .chain_update(version)
        .chain_update([0])
        .chain_update(pins)
        .finalize();
    Some(data.join(STORE).join(format!("{key:x}")))
}

fn bytes(dir: &Path) -> Result<u64> {
    let mut total = 0u64;
    for item in fs::read_dir(dir)? {
        let item = item?;
        let size = if item.file_type()?.is_dir() {
            bytes(&item.path())?
        } else {
            item.metadata()?.len()
        };
        total = total.saturating_add(size);
    }
    Ok(total)
}

fn prune(root: &Path, limit: u64) -> Result<()> {
    if !root.try_exists()? {
        return Ok(());
    }
    ensure!(root.symlink_metadata()?.is_dir());
    let mut entries = Vec::new();
    let mut total = 0u64;
    for item in fs::read_dir(root)? {
        let item = item?;
        let name = item.file_name();
        if name.len() != 64
            || !name.as_bytes().iter().all(u8::is_ascii_hexdigit)
            || !item.file_type()?.is_dir()
        {
            continue;
        }
        let path = item.path();
        let size = fs::read_to_string(path.join("size"))
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(LIMIT + 1);
        total = total.saturating_add(size);
        entries.push((item.metadata()?.modified()?, path, size));
    }
    entries.sort();
    for (_, path, size) in entries {
        if limit > 0 && total <= limit {
            break;
        }
        fs::remove_dir_all(path)?;
        total = total.saturating_sub(size);
    }
    Ok(())
}

pub(crate) fn clear(data: &Path) -> Result<()> {
    prune(&data.join(STORE), 0)
}

fn save(path: &Path, source: &Path, origin: &Path, replace: bool) -> Result<()> {
    let root = path.parent().context("cache root")?;
    fs::create_dir_all(root)?;
    ensure!(root.symlink_metadata()?.is_dir());
    if path.try_exists()? && !replace {
        return Ok(());
    }
    let tmp = tempfile::tempdir_in(root)?;
    let copy = tmp.path().join("SourcePackages");
    clone_directory(source, &copy)?;
    let size = bytes(&copy)?;
    ensure!(size <= LIMIT);
    fs::write(tmp.path().join("size"), size.to_string())?;
    fs::write(tmp.path().join("origin"), origin.as_os_str().as_bytes())?;
    if replace && path.try_exists()? {
        fs::remove_dir_all(path)?;
    }
    fs::rename(tmp.path(), path)?;
    prune(root, LIMIT)
}

struct Snapshot {
    archive: Option<PathBuf>,
    restored: bool,
    /// The saved snapshot did not hold up: this copy of the main checkout's takes its place.
    replaces: bool,
    _temp: tempfile::TempDir,
    stage: PathBuf,
    destination: PathBuf,
    pins: Vec<u8>,
    locks: [PathBuf; 2],
    checkouts: Vec<(PathBuf, String)>,
}

fn c_path(path: &Path) -> Result<CString> {
    Ok(CString::new(path.as_os_str().as_bytes())?)
}

#[cfg(target_os = "macos")]
fn clone_directory(source: &Path, stage: &Path) -> Result<()> {
    let (source, stage) = (c_path(source)?, c_path(stage)?);
    // SAFETY: both paths remain live, nul-terminated strings for this call.
    if unsafe { libc::clonefile(source.as_ptr(), stage.as_ptr(), 0) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(())
}

#[cfg(not(target_os = "macos"))]
fn clone_directory(_: &Path, _: &Path) -> Result<()> {
    anyhow::bail!("requires APFS")
}

/// `live` passes over the saved snapshot for the main checkout's own packages. `used` is set
/// once a saved snapshot is what is being read.
fn stage(
    project: &Path,
    derived: &Path,
    data: &Path,
    version: &str,
    live: bool,
    used: &AtomicBool,
) -> Result<Snapshot> {
    // The data folder can be reached through a link; every path below is compared whole.
    let data = data.canonicalize()?;
    let project = project.canonicalize()?;
    let main = main_document(&project).context("not a linked checkout")?;
    ensure!(!workspace_moves_derived_data(&main));
    let locks = [
        resolved_versions(&main).context("main lockfile")?,
        resolved_versions(&project).context("worktree lockfile")?,
    ];
    let pins = fs::read(&locks[0])?;
    ensure!(pins == fs::read(&locks[1])?, "different pins");
    let archive = entry(&data, &main, &pins, version);
    let derived = derived.canonicalize()?;
    let packages = |doc: &Path| -> Result<PathBuf> {
        Ok(derived
            .join(derived_data_name(doc).context("workspace name")?)
            .join("SourcePackages"))
    };
    let stored = archive.as_ref().filter(|p| !live && p.is_dir());
    used.store(stored.is_some(), Ordering::Relaxed);
    let (source, origin) = if let Some(path) = stored {
        ensure!(
            path.symlink_metadata()?.is_dir()
                && path.parent().unwrap().symlink_metadata()?.is_dir()
        );
        (
            path.join("SourcePackages"),
            PathBuf::from(fs::read_to_string(path.join("origin"))?),
        )
    } else {
        let live = packages(&main)?;
        ensure!(live.is_dir(), "no package source");
        (live.clone(), live)
    };
    let destination = packages(&project)?;
    ensure!(!destination.try_exists()? && source.canonicalize()? == source);

    let temp = tempfile::Builder::new()
        .prefix(".cascade-packages-")
        .tempdir_in(&derived)?;
    let stage = temp.path().join("SourcePackages");
    clone_directory(&source, &stage)?;
    let state = stage.join("workspace-state.json");
    ensure!(state.canonicalize()? == state && super::pins_at(&locks[0], &stage, Some(&origin)));
    let mut manifest = read_json(&state).context("invalid package state")?;
    let deps = manifest["object"]["dependencies"]
        .as_array()
        .context("dependencies")?;
    let lock: serde_json::Value = serde_json::from_slice(&pins)?;
    ensure!(lock["pins"]
        .as_array()
        .is_some_and(|items| items.len() == deps.len()));
    let mut checkouts = Vec::new();
    for dep in deps {
        ensure!(dep["state"]["name"] == "sourceControlCheckout");
        let revision = dep["state"]["checkoutState"]["revision"]
            .as_str()
            .context("revision")?;
        let name = dep["subpath"].as_str().context("checkout")?;
        ensure!(Path::new(name).file_name() == Some(name.as_ref()));
        let checkout = stage.join("checkouts").join(name);
        let git = checkout.join(".git");
        ensure!(checkout.canonicalize()? == checkout && git.symlink_metadata()?.is_dir());
        checkouts.push((checkout, revision.to_owned()));
    }
    let mut found = 0;
    for item in fs::read_dir(stage.join("checkouts"))? {
        found += usize::from(item?.file_name() != FINDER);
    }
    ensure!(!checkouts.is_empty() && found == checkouts.len());
    // Binary frameworks in SwiftPM's state are absolute paths.
    if let Some(items) = manifest["object"]["artifacts"].as_array_mut() {
        for item in items {
            let path = Path::new(item["path"].as_str().context("artifact")?);
            let relative = path.strip_prefix(&origin)?;
            ensure!(stage
                .join(relative)
                .canonicalize()?
                .starts_with(stage.join("artifacts")));
            item["path"] = serde_json::to_value(destination.join(relative))?;
        }
        fs::write(&state, serde_json::to_vec(&manifest)?)?;
    }
    let snapshot = Snapshot {
        restored: stored.is_some(),
        replaces: live,
        archive,
        _temp: temp,
        stage,
        destination,
        pins,
        locks,
        checkouts,
    };
    snapshot.relocate(&origin, &snapshot.stage)?;
    Ok(snapshot)
}

impl Snapshot {
    // Git uses absolute paths to the local bare repositories, including the object
    // alternates. Point those at staging during validation, then at the final copy.
    fn relocate(&self, from: &Path, to: &Path) -> Result<()> {
        let old = format!("{}/repositories/", from.display());
        let new = format!("{}/repositories/", to.display());
        for (dir, _) in &self.checkouts {
            for relative in [".git/config", ".git/objects/info/alternates"] {
                let file = dir.join(relative);
                if relative.ends_with("alternates") && !file.try_exists()? {
                    continue;
                }
                ensure!(file.canonicalize()? == file);
                let text = fs::read_to_string(&file)?;
                if relative.ends_with("alternates") {
                    for line in text.lines() {
                        let tail = line.strip_prefix(&old).context("external Git store")?;
                        let objects = self.stage.join("repositories").join(tail);
                        ensure!(
                            objects.canonicalize()? == objects
                                && objects.starts_with(self.stage.join("repositories"))
                        );
                    }
                }
                if text.contains(&old) {
                    fs::remove_file(&file)?;
                    fs::write(file, text.replace(&old, &new))?;
                }
            }
        }
        Ok(())
    }

    async fn verify(&self) -> Result<()> {
        for (dir, revision) in &self.checkouts {
            let output = cli::run_in(
                "/usr/bin/git",
                [
                    "--no-optional-locks",
                    "-c",
                    "core.fsmonitor=false",
                    "status",
                    "--porcelain=v2",
                    "--branch",
                    "--untracked-files=normal",
                    // APFS clones include ignored files, even Swift sources.
                    "--ignored",
                    "--ignore-submodules=none",
                ],
                Duration::from_secs(5),
                Some(dir),
            )
            .await?;
            ensure!(output
                .lines()
                .any(|line| line.strip_prefix("# branch.oid ") == Some(revision.as_str())));
            ensure!(
                output.lines().all(|line| line.starts_with("# ") || finder_only(line)),
                "edited package"
            );
        }
        Ok(())
    }

    #[cfg(target_os = "macos")]
    fn publish(self) -> Result<()> {
        self.relocate(&self.stage, &self.destination)?;
        // Retain only the verified private copy. Once published, a running
        // worktree can edit it and must never become another session's source.
        if !self.restored {
            if let Some(path) = &self.archive {
                if let Err(error) = save(path, &self.stage, &self.destination, self.replaces) {
                    tracing::debug!("Could not retain package snapshot: {error}");
                }
            }
        }
        for path in &self.locks {
            ensure!(fs::read(path)? == self.pins);
        }
        let parent = self.destination.parent().context("Derived Data")?;
        fs::create_dir_all(parent)?;
        ensure!(parent.canonicalize()? == parent);
        let (from, to) = (c_path(&self.stage)?, c_path(&self.destination)?);
        // SAFETY: both paths are valid C strings. Never replace Xcode's own checkout.
        if unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_EXCL) } != 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        Ok(())
    }

    #[cfg(not(target_os = "macos"))]
    fn publish(self) -> Result<()> {
        anyhow::bail!("requires macOS")
    }
}

async fn seed(
    project: PathBuf,
    derived: PathBuf,
    data: PathBuf,
    version: String,
) -> Result<super::Reused> {
    let used = Arc::new(AtomicBool::new(false));
    let attempt = |live| {
        let (project, derived, data) = (project.clone(), derived.clone(), data.clone());
        seed_from(project, derived, data, version.clone(), live, Arc::clone(&used))
    };
    let first = attempt(false).await;
    if first.is_ok() || !used.load(Ordering::Relaxed) {
        return first;
    }
    // A damaged snapshot must not stand in the way for good. It is replaced only once the main
    // checkout's packages have proved sound.
    match attempt(true).await {
        Ok(reused) => Ok(reused),
        Err(_) => first,
    }
}

async fn seed_from(
    project: PathBuf,
    derived: PathBuf,
    data: PathBuf,
    version: String,
    live: bool,
    used: Arc<AtomicBool>,
) -> Result<super::Reused> {
    let snapshot = tokio::task::spawn_blocking(move || {
        stage(&project, &derived, &data, &version, live, &used)
    })
    .await??;
    let verified = tokio::time::timeout(Duration::from_secs(15), snapshot.verify()).await;
    tokio::task::spawn_blocking(move || {
        verified??;
        let count = snapshot.checkouts.len();
        let restored = snapshot.restored;
        snapshot.publish()?;
        Ok((count, if restored { "snapshot" } else { "main" }))
    })
    .await?
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn pruning_only_removes_owned_snapshots() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join(STORE);
        let keep = root.join("unrelated");
        fs::create_dir_all(&keep).unwrap();
        for name in ["a", "b"] {
            let path = root.join(name.repeat(64));
            fs::create_dir(&path).unwrap();
            fs::write(path.join("size"), "6").unwrap();
        }
        std::os::unix::fs::symlink(&keep, root.join("c".repeat(64))).unwrap();
        prune(&root, 10).unwrap();
        assert_eq!(fs::read_dir(&root).unwrap().count(), 3);
        clear(tmp.path()).unwrap();
        assert!(keep.exists());
        assert_eq!(fs::read_dir(&root).unwrap().count(), 2);
    }

    async fn git(dir: &Path, args: &[&str]) -> String {
        cli::run_in(
            "/usr/bin/git",
            args.iter().copied(),
            Duration::from_secs(15),
            Some(dir),
        )
        .await
        .unwrap()
    }

    #[tokio::test]
    async fn package_clone_is_private_and_relocates_git_and_artifacts() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let base = root.join("main");
        let linked = root.join("linked");
        let derived = root.join("Derived Data");
        let workspace = "Examples/Suite.xcworkspace";
        let lock = "xcshareddata/swiftpm/Package.resolved";
        fs::create_dir_all(base.join(workspace).join("xcshareddata/swiftpm")).unwrap();
        let source = derived
            .join(derived_data_name(&base.join(workspace)).unwrap())
            .join("SourcePackages");
        let repo = source.join("repositories/Lib");
        let checkout = source.join("checkouts/Lib");
        let artifact = source.join("artifacts/Lib.xcframework");
        fs::create_dir_all(&artifact).unwrap();
        fs::create_dir_all(&repo).unwrap();
        for dir in [&repo, &base] {
            git(dir, &["init", "-q"]).await;
            fs::write(dir.join("file"), "original").unwrap();
            fs::write(dir.join(".gitignore"), "Sources/Generated.swift\n").unwrap();
            git(dir, &["add", "."]).await;
            git(
                dir,
                &[
                    "-c",
                    "user.name=Test",
                    "-c",
                    "user.email=test@example.org",
                    "-c",
                    "core.hooksPath=/dev/null",
                    "commit",
                    "--no-gpg-sign",
                    "-qm",
                    "initial",
                ],
            )
            .await;
        }
        git(
            &base,
            &[
                "worktree",
                "add",
                "-q",
                "--detach",
                linked.to_str().unwrap(),
            ],
        )
        .await;
        git(
            &source,
            &[
                "clone",
                "-q",
                "--shared",
                repo.to_str().unwrap(),
                "checkouts/Lib",
            ],
        )
        .await;
        let revision = git(&repo, &["rev-parse", "HEAD"]).await;
        let state = json!({"revision":revision.trim()});
        let pins = json!({"pins":[{"identity":"lib","state":state}]}).to_string();
        fs::write(source.join("workspace-state.json"), json!({"object":{
            "dependencies":[{"packageRef":{"identity":"lib"},"state":{"name":"sourceControlCheckout","checkoutState":state},"subpath":"Lib"}],
            "artifacts":[{"path":artifact}]
        }}).to_string()).unwrap();
        fs::write(base.join(workspace).join(lock), &pins).unwrap();
        let doc = linked.join(workspace);
        fs::create_dir_all(doc.join("xcshareddata/swiftpm")).unwrap();
        let target = derived
            .join(derived_data_name(&linked.join(workspace)).unwrap())
            .join("SourcePackages");
        fs::write(doc.join(lock), "{}").unwrap();
        let attempt = || seed(doc.clone(), derived.clone(), root.clone(), "27C47".into());
        assert!(attempt().await.is_err());
        fs::write(doc.join(lock), &pins).unwrap();
        fs::write(checkout.join("file"), "modified").unwrap();
        assert!(attempt().await.is_err());
        assert!(!target.exists());
        fs::write(checkout.join("file"), "original").unwrap();
        let generated = checkout.join("Sources/Generated.swift");
        fs::create_dir(checkout.join("Sources")).unwrap();
        fs::write(&generated, "let localOnly = true").unwrap();
        assert!(git(&checkout, &["status", "--porcelain"]).await.is_empty());
        assert!(attempt().await.is_err());
        assert!(!target.exists() && !root.join(STORE).exists());
        fs::remove_file(generated).unwrap();
        // Finder looked into the packages: nothing in them changed.
        fs::write(source.join("checkouts/.DS_Store"), "finder").unwrap();
        fs::write(checkout.join(".DS_Store"), "finder").unwrap();
        assert_eq!(attempt().await.unwrap(), (1, "main"));
        fs::write(target.join("checkouts/Lib/file"), "my edit").unwrap();
        assert!(attempt().await.is_err());
        assert_eq!(
            fs::read_to_string(checkout.join("file")).unwrap(),
            "original"
        );
        assert_eq!(
            fs::read_to_string(target.join("checkouts/Lib/file")).unwrap(),
            "my edit"
        );
        // A damaged snapshot gives way to the main checkout's packages and is replaced by them,
        // here with the data folder reached through a link.
        let saved = fs::read_dir(root.join(STORE)).unwrap().next().unwrap().unwrap().path();
        fs::write(saved.join("SourcePackages/workspace-state.json"), "damaged").unwrap();
        fs::remove_dir_all(&target).unwrap();
        let link = root.join("data link");
        std::os::unix::fs::symlink(&root, &link).unwrap();
        let through = || seed(doc.clone(), derived.clone(), link.clone(), "27C47".into());
        assert_eq!(through().await.unwrap(), (1, "main"));
        fs::remove_dir_all(&target).unwrap();
        assert_eq!(through().await.unwrap(), (1, "snapshot"));
        // Work queued behind the one that filled the folder reports nothing of its own.
        let elsewhere = root.join("Other Data");
        let late = prepare(&doc, std::slice::from_ref(&elsewhere), &root).unwrap();
        fs::create_dir_all(elsewhere.join(derived_data_name(&doc).unwrap()).join("SourcePackages")).unwrap();
        assert!(late.await.is_none());
        fs::remove_dir_all(source).unwrap();
        fs::remove_dir_all(&target).unwrap();
        assert!(
            seed(doc.clone(), derived.clone(), root.clone(), "other".into())
                .await
                .is_err()
        );
        assert_eq!(attempt().await.unwrap(), (1, "snapshot"));
        assert_eq!(
            fs::read_to_string(target.join("checkouts/Lib/file")).unwrap(),
            "original"
        );
        clear(&root).unwrap();
        assert_eq!(fs::read_dir(root.join(STORE)).unwrap().count(), 0);
        assert!(super::super::pins_checked_out(&doc.join(lock), &target));
        git(&target.join("checkouts/Lib"), &["fsck", "--no-dangling"]).await;
    }
}
