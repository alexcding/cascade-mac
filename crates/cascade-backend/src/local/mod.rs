//! What the app asks of the checkout on disk: files, the IDE, worktrees, git and patches. One
//! module per concern; the parent holds what they share and re-exports their handlers, so the
//! router still names `local::diff`, `local::create_worktree` and the rest.

use std::{
    collections::HashMap,
    fs,
    os::unix::{
        ffi::OsStringExt,
        fs::{MetadataExt, PermissionsExt},
    },
    path::{Path, PathBuf},
    time::Duration,
};

use axum::{
    extract::{Query, State},
    http::{HeaderMap, StatusCode},
    Json,
};
use regex::Regex;
use serde::Deserialize;
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::{cli, error::ApiError, worktrees, AppState};

type ApiResult<T> = Result<Json<T>, ApiError>;
const MAX_FILE_BYTES: u64 = 5 * 1024 * 1024;
const MAX_DIFF_BYTES: usize = 8 * 1024 * 1024;

#[derive(Default, Deserialize)]
pub struct LocalQuery {
    path: Option<String>,
    rel: Option<String>,
    kind: Option<String>,
    branch: Option<String>,
    key: Option<String>,
    strict: Option<String>,
    limit: Option<usize>,
    skip: Option<usize>,
    #[serde(rename = "ref")]
    reference: Option<String>,
    #[serde(rename = "aheadOnly")]
    ahead_only: Option<String>,
    base: Option<String>,
    sha: Option<String>,
    q: Option<String>,
    all: Option<String>,
    fetch: Option<String>,
}

pub(crate) fn foreign_origin(headers: &HeaderMap) -> bool {
    let Some(raw) = headers.get("origin").and_then(|v| v.to_str().ok()) else {
        return false;
    };
    let Ok(url) = url::Url::parse(raw) else {
        return true;
    };
    !matches!(
        url.host_str(),
        Some("localhost" | "127.0.0.1" | "::1" | "[::1]")
    )
}

pub(crate) fn resolve_path(raw: &str) -> PathBuf {
    let mut value = raw.to_owned();
    if let Some(rest) = value.strip_prefix("file://") {
        value = percent_decode(rest);
    }
    if value == "~" || value.starts_with("~/") {
        if let Some(home) = std::env::var_os("HOME") {
            value = PathBuf::from(home)
                .join(value.trim_start_matches('~').trim_start_matches('/'))
                .to_string_lossy()
                .into_owned();
        }
    }
    let path = PathBuf::from(value);
    if path.is_absolute() {
        path
    } else {
        std::env::current_dir().unwrap_or_default().join(path)
    }
}

fn percent_decode(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' && index + 2 < bytes.len() {
            let hex = |byte: u8| match byte {
                b'0'..=b'9' => Some(byte - b'0'),
                b'a'..=b'f' => Some(byte - b'a' + 10),
                b'A'..=b'F' => Some(byte - b'A' + 10),
                _ => None,
            };
            if let (Some(high), Some(low)) = (hex(bytes[index + 1]), hex(bytes[index + 2])) {
                out.push((high << 4) | low);
                index += 3;
                continue;
            }
        }
        out.push(bytes[index]);
        index += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// `--no-optional-locks`: a read such as `git diff` or `git status` may otherwise refresh the index
/// and take `index.lock` to write it back. The Changes pane reads as the worktree changes, so without
/// it a commit made in a terminal meanwhile could find the lock held.
pub(crate) async fn git(dir: &str, args: Vec<String>, timeout: u64) -> anyhow::Result<String> {
    let mut all = vec!["--no-optional-locks".into(), "-C".into(), dir.into()];
    all.extend(args);
    cli::run("git", all, Duration::from_secs(timeout)).await
}

/// A patch is written git's usual way, whatever the person's own settings make of it: what reads one, the diff on screen
/// and a Discard, goes by `a/` and `b/` and by the space before a line that did not change, a blank one's too.
const PLAIN_PATCH: [&str; 10] = [
    "-c", "diff.suppressBlankEmpty=false", "-c", "diff.noprefix=false", "-c", "diff.mnemonicPrefix=false",
    "-c", "diff.srcPrefix=a/", "-c", "diff.dstPrefix=b/",
];

/// A patch as git printed it. `git` trims what it reads, and a trim takes the blank lines, the
/// spaces and the CR off a patch's end, which are its last file's.
async fn git_patch(dir: &str, args: &[&str]) -> anyhow::Result<String> {
    let all = ["--no-optional-locks", "-C", dir].into_iter().chain(PLAIN_PATCH).chain(args.iter().copied());
    let printed = cli::run_raw("git", all, Duration::from_secs(30), None, &[]).await?;
    Ok(String::from_utf8_lossy(&printed).into_owned())
}

/// The working tree's changes, against the last commit or, before there is one, the index. The
/// page shows this patch and a Discard is checked against it, so both read it here.
async fn working_patch(dir: &str) -> anyhow::Result<String> {
    match git_patch(dir, &["diff", "HEAD", "--no-color", "--no-ext-diff"]).await {
        Ok(patch) => Ok(patch),
        Err(_) => git_patch(dir, &["diff", "--no-color", "--no-ext-diff"]).await,
    }
}

/// What `/diff` shows in a chat, as Codex's terminal does: the working tree's changes, then each
/// file git does not track yet as a new one (the first 50 of them). Refused past `MAX_DIFF_BYTES`,
/// as the Changes view refuses it, and outside a git checkout.
pub(crate) async fn working_diff(dir: &str) -> anyhow::Result<String> {
    let top = cli::run_raw("git", ["--no-optional-locks", "-C", dir, "rev-parse", "--show-toplevel"], Duration::from_secs(15), None, &[]).await;
    let top = top.ok().map(|out| String::from_utf8_lossy(&out).trim().to_string()).filter(|top| !top.is_empty());
    let Some(top) = top else { anyhow::bail!("This folder is not a git checkout.") };
    // From the checkout's top, as the tracked changes are: a new file outside a chat's subfolder is shown too.
    let dir = top.as_str();
    let mut patch = working_patch(dir).await?;
    // NUL-separated: a name git would quote (`"caf\303\251.txt"`) is the file's own.
    let untracked = cli::run_raw("git", ["--no-optional-locks", "-C", dir, "ls-files", "-z", "--others", "--exclude-standard"], Duration::from_secs(15), None, &[]).await?;
    for file in untracked.split(|byte| *byte == 0).filter(|name| !name.is_empty()).take(50) {
        if patch.len() > MAX_DIFF_BYTES {
            break;
        }
        let file = String::from_utf8_lossy(file);
        // Read whole by git: one too large is not read at all.
        let size = std::fs::metadata(std::path::Path::new(dir).join(file.as_ref())).map(|m| m.len()).unwrap_or(0);
        anyhow::ensure!(size as usize <= MAX_DIFF_BYTES, "These changes are too large to show here.");
        let args = ["--no-optional-locks", "-C", dir].into_iter().chain(PLAIN_PATCH)
            .chain(["diff", "--no-index", "--no-color", "--no-ext-diff", "--", "/dev/null", &file]);
        // `--no-index` says there are differences by its exit code.
        if let Ok(added) = cli::output_of("git", args, Duration::from_secs(15), None, &[], None, &[1]).await {
            patch.push_str(&String::from_utf8_lossy(&added));
        }
    }
    anyhow::ensure!(patch.len() <= MAX_DIFF_BYTES, "These changes are too large to show here.");
    Ok(patch)
}

/// The request named something that is not there or cannot be used as asked: a branch name, a
/// base, a checkout, or an operation git refused. Its message is git's own words when it has them.
fn unprocessable(message: impl Into<String>) -> ApiError {
    ApiError::status(StatusCode::UNPROCESSABLE_ENTITY, message)
}

mod files;
mod git;
mod holders;
mod ide;
mod patch;
mod worktree;

pub(crate) use files::*;
pub(crate) use git::*;
pub(crate) use ide::*;
pub(crate) use patch::*;
pub(crate) use worktree::*;

#[cfg(test)]
mod working_diff_tests {
    use super::working_diff;

    /// A new file whose name git would quote is shown; a folder git does not keep is refused in words.
    #[tokio::test]
    async fn untracked_files_with_any_name_are_shown() {
        let repo = tempfile::tempdir().unwrap();
        let dir = repo.path().to_str().unwrap();
        let git = |args: &[&str]| std::process::Command::new("git").arg("-C").arg(dir).args(args).output().unwrap();
        git(&["init", "-q"]);
        std::fs::write(repo.path().join("café 说明.txt"), "new\n").unwrap();
        std::fs::write(repo.path().join("plain.txt"), "plain\n").unwrap();
        let patch = working_diff(dir).await.unwrap();
        assert!(patch.contains("+new") && patch.contains("+plain"), "{patch}");
        // From a subfolder, a new file outside it is shown too.
        std::fs::create_dir(repo.path().join("app")).unwrap();
        std::fs::write(repo.path().join("app/inside.txt"), "inside\n").unwrap();
        let patch = working_diff(repo.path().join("app").to_str().unwrap()).await.unwrap();
        assert!(patch.contains("+plain") && patch.contains("+inside"), "{patch}");

        let plain = tempfile::tempdir().unwrap();
        let refused = working_diff(plain.path().to_str().unwrap()).await.unwrap_err();
        assert_eq!(refused.to_string(), "This folder is not a git checkout.");
    }
}
