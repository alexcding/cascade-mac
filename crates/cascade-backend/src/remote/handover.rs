//! Handing a session over to a paired Mac: its branch and its work, uncommitted changes included,
//! go to a new session in a project of that Mac's with the same repository, whose agent is told
//! what was said here (`handoff::recap`). Only the session moves, never a project.
//!
//! The work goes as a git bundle, straight from this backend to that one, in pieces each well
//! within what the listener takes in one request: no push to GitHub, nothing through the app.
//! The bundle holds one reference, `refs/cascade/handover/<id>/work`: a commit of the working tree
//! as it stands, made in an index of its own so the person's own index is not touched, whose parent
//! is the branch's last commit. What that Mac's repository already has is left out (`basis`), so a
//! bundle is about the size of the work. There the branch is made from the parent, a session made
//! on it, and `work` laid over its worktree as uncommitted changes. (The parent is not a reference
//! of its own: one that Mac already has would be left out of the bundle, git saying nothing.)
//!
//! The session here is not removed: its agent was stopped by the app before it asked, and the
//! person removes it when they are done with it.

use std::{
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};

use axum::{
    extract::{Path as UrlPath, Query, State},
    http::{HeaderMap, Method, StatusCode},
    response::{IntoResponse, Response},
    Extension, Json,
};
use base64::Engine;
use serde::Deserialize;
use serde_json::{json, Value};

use super::{links, listener::Client};
use crate::{cli, error::ApiError, handoff, local, AppState};

/// What one piece carries: base64 makes it a third larger, and the listener takes a megabyte.
const PIECE: usize = 512 * 1024;
/// The most a bundle may be.
const MOST: u64 = 200 * 1024 * 1024;
/// How many of that Mac's references are offered as what it has.
const TIPS: usize = 2000;
/// A bundle never adopted is deleted when another comes, a day on.
const STALE: Duration = Duration::from_secs(24 * 60 * 60);

fn refs(id: &str) -> String {
    format!("refs/cascade/handover/{id}")
}

fn refused(message: impl Into<String>) -> ApiError {
    ApiError::status(StatusCode::UNPROCESSABLE_ENTITY, message)
}

// MARK: This Mac, handing over

#[derive(Deserialize)]
pub struct Send {
    task: String,
    /// The project on the paired Mac the session goes to.
    project: String,
}

/// `POST /api/remote/peers/{id}/handover {task, project}`: hands the session over to the paired
/// Mac, and answers what it answered, `{task, branch, warning?}`: the new session there, which its
/// app has yet to start.
pub async fn send(State(state): State<AppState>, headers: HeaderMap, UrlPath(peer): UrlPath<String>, Json(body): Json<Send>) -> Response {
    if let Err(error) = super::routes::local_only(&headers) {
        return error.into_response();
    }
    match hand_over(&state, &peer, body).await {
        Ok((status, answer)) => (status, Json(answer)).into_response(),
        Err(error) => error.into_response(),
    }
}

async fn hand_over(state: &AppState, peer: &str, body: Send) -> Result<(StatusCode, Value), ApiError> {
    let task = state.db.task(&body.task).await?.ok_or_else(|| ApiError::not_found("Session not found"))?;
    if !Path::new(&task.worktree).is_dir() {
        return Err(refused("The session's worktree is gone."));
    }
    let id = uuid::Uuid::new_v4().to_string();
    let recap = handoff::recap(state, &task, &super::routes::host_name(), &id).await?;
    let query = url::form_urlencoded::Serializer::new(String::new()).append_pair("project", &body.project).finish();
    let (status, basis) = ask(state, peer, Method::GET, &format!("/api/handover/basis?{query}"), None).await?;
    if status == StatusCode::NOT_FOUND && basis["error"] == "Not found" {
        return Err(refused("Update Cascade on the other Mac to hand sessions over to it."));
    }
    if !status.is_success() {
        return Ok((status, basis));
    }
    let tips: Vec<String> = basis["tips"].as_array().into_iter().flatten().filter_map(Value::as_str).map(str::to_owned).collect();
    let out = state.db.data_dir.join("handovers").join("out");
    std::fs::create_dir_all(&out).map_err(|error| ApiError::internal(format!("The handover could not be prepared: {error}")))?;
    let file = out.join(format!("{id}.bundle"));
    let packed = pack(&task.worktree, &id, &tips, &file).await;
    let sent = match packed {
        Ok(branch) => {
            let branch = if branch.is_empty() { task.branch.clone() } else { branch };
            match upload(state, peer, &id, &file).await {
                Ok(()) => {
                    let adopt = json!({
                        "id": id, "project": body.project, "branch": branch, "cli": task.cli, "name": task.name,
                        "handoff": recap.unwrap_or_default(),
                        // The page it was started from goes with it; a plain session's own address is this Mac's.
                        "url": if task.url.starts_with("http") { task.url.as_str() } else { "" }, "title": task.title, "kind": task.kind, "jiraKey": task.jira_key,
                    });
                    adopt_there(state, peer, &adopt).await
                }
                Err(error) => Err(error),
            }
        }
        Err(error) => Err(refused(error)),
    };
    let _ = std::fs::remove_file(&file);
    let (status, answer) = sent?;
    if status.is_success() {
        super::log(state, "info", "handover_sent", json!({ "peer": super::short(peer), "task": task.id, "to": answer["task"] }));
    }
    Ok((status, answer))
}

/// Asks the paired Mac to take the work in, and waits for its answer. The other Mac finishes it
/// whether or not this one waits, and keeps its answer by the handover's id: an answer lost on the
/// way is asked for again, never taken for a failure, which would leave a session there nobody here
/// knows of and bring the agent back here.
async fn adopt_there(state: &AppState, peer: &str, adopt: &Value) -> Result<(StatusCode, Value), ApiError> {
    let until = tokio::time::Instant::now() + Duration::from_secs(30 * 60);
    loop {
        match links::forward(state, peer, Method::POST, "/api/handover/adopt", Some(adopt)).await {
            // Still being taken in.
            Ok(Some((StatusCode::ACCEPTED, _))) | Err(_) if tokio::time::Instant::now() < until => tokio::time::sleep(Duration::from_secs(3)).await,
            Ok(Some(answer)) => return Ok(answer),
            Ok(None) => return Err(ApiError::not_found("No such Mac")),
            Err(error) => return Err(ApiError::status(StatusCode::BAD_GATEWAY, format!("{error:#}"))),
        }
    }
}

/// Asks the paired Mac; one that could not be reached is this Mac's failure to say.
async fn ask(state: &AppState, peer: &str, method: Method, path: &str, body: Option<&Value>) -> Result<(StatusCode, Value), ApiError> {
    match links::forward(state, peer, method, path, body).await {
        Ok(Some(answer)) => Ok(answer),
        Ok(None) => Err(ApiError::not_found("No such Mac")),
        Err(error) => Err(ApiError::status(StatusCode::BAD_GATEWAY, format!("{error:#}"))),
    }
}

/// Sends the bundle in pieces. A piece whose answer was lost is sent again: the other Mac takes one
/// it already has as had.
async fn upload(state: &AppState, peer: &str, id: &str, file: &Path) -> Result<(), ApiError> {
    let path = file.to_owned();
    let bytes = tokio::task::spawn_blocking(move || std::fs::read(path)).await.map_err(ApiError::internal)?.map_err(|error| ApiError::internal(format!("The handover could not be read: {error}")))?;
    let size = bytes.len();
    let mut offset = 0;
    loop {
        let end = (offset + PIECE).min(size);
        let piece = json!({
            "id": id, "offset": offset, "size": size,
            "data": base64::engine::general_purpose::STANDARD.encode(&bytes[offset..end]),
        });
        let mut tries = 0;
        loop {
            tries += 1;
            match ask(state, peer, Method::POST, "/api/handover/piece", Some(&piece)).await {
                Ok((status, _)) if status.is_success() => break,
                Ok((status, answer)) if status != StatusCode::BAD_GATEWAY || tries >= 3 => {
                    let said = answer["error"].as_str().unwrap_or("The other Mac refused the work.").to_owned();
                    return Err(ApiError::status(status, said));
                }
                Err(error) if tries >= 3 => return Err(error),
                _ => tokio::time::sleep(Duration::from_secs(1)).await,
            }
        }
        offset = end;
        if offset >= size {
            return Ok(());
        }
    }
}

/// Writes the bundle of the worktree's branch and its work to `out`, leaving out what the other Mac
/// said it has, and answers the branch's name ("" for a detached HEAD). Leaves nothing behind in
/// the repository.
pub(crate) async fn pack(worktree: &str, id: &str, tips: &[String], out: &Path) -> Result<String, String> {
    let marks = refs(id);
    let index = out.with_extension("index");
    let packed = pack_into(worktree, &marks, &index, tips, out).await;
    let _ = local::git(worktree, vec!["update-ref".into(), "-d".into(), format!("{marks}/work")], 15).await;
    let _ = std::fs::remove_file(&index);
    if packed.is_err() {
        let _ = std::fs::remove_file(out);
    }
    packed
}

async fn pack_into(worktree: &str, marks: &str, index: &Path, tips: &[String], out: &Path) -> Result<String, String> {
    let git = |args: &[&str]| local::git(worktree, args.iter().map(|arg| arg.to_string()).collect(), 120);
    let failed = |error: anyhow::Error| local::error_line(&error.to_string());
    // Midway, HEAD is only part of the branch and a conflict would go as a change.
    for (state, doing) in [("rebase-merge", "a rebase"), ("rebase-apply", "a rebase"), ("MERGE_HEAD", "a merge"), ("CHERRY_PICK_HEAD", "a cherry-pick"), ("REVERT_HEAD", "a revert")] {
        let path = git(&["rev-parse", "--git-path", state]).await.map_err(failed)?;
        if Path::new(worktree).join(path).exists() {
            return Err(format!("The session is in the middle of {doing}. Finish or abort it, then hand the session over."));
        }
    }
    let head = git(&["rev-parse", "--verify", "HEAD"]).await.map_err(|_| "The session's branch has no commit yet.".to_owned())?;
    let branch = git(&["symbolic-ref", "-q", "--short", "HEAD"]).await.unwrap_or_default();
    // The working tree as it stands, in an index of its own: the person's staged changes stay staged.
    let own = git(&["rev-parse", "--git-path", "index"]).await.map_err(failed)?;
    let own = Path::new(worktree).join(own);
    let index_path = index.to_string_lossy().into_owned();
    let env = [("GIT_INDEX_FILE", index_path.as_str())];
    let with_index = |args: Vec<&str>| {
        let all: Vec<String> = ["--no-optional-locks", "-C", worktree].into_iter().chain(args).map(str::to_owned).collect();
        async move { cli::run_in_env("git", all, Duration::from_secs(300), None, &env).await }
    };
    if std::fs::copy(&own, index).is_err() {
        with_index(vec!["read-tree", "HEAD"]).await.map_err(failed)?;
    }
    with_index(vec!["add", "-A"]).await.map_err(failed)?;
    let tree = with_index(vec!["write-tree"]).await.map_err(failed)?;
    // A carrier, never a commit on the branch: who made it does not matter, and no hook or signature is asked for.
    let work = git(&["-c", "user.name=Cascade", "-c", "user.email=cascade@localhost", "commit-tree", &tree, "-p", &head, "-m", "Cascade handover"])
        .await
        .map_err(failed)?;
    git(&["update-ref", &format!("{marks}/work"), &work]).await.map_err(failed)?;
    // Of what the other Mac has, what this one has too: the bundle is built on those.
    let asked: String = tips.iter().filter(|tip| is_object_name(tip)).take(TIPS).map(|tip| format!("{tip}^{{commit}}\n")).collect();
    let known = if asked.is_empty() {
        String::new()
    } else {
        cli::run_with_input("git", ["-C", worktree, "cat-file", "--batch-check"], asked.as_bytes(), Duration::from_secs(60), None)
            .await
            .map_err(failed)?
    };
    let mut revs = format!("{marks}/work\n");
    for line in known.lines().filter(|line| !line.ends_with(" missing")) {
        if let Some(sha) = line.split(' ').next().filter(|sha| is_object_name(sha)) {
            revs.push_str(&format!("^{sha}\n"));
        }
    }
    let target = out.to_string_lossy().into_owned();
    cli::run_with_input("git", ["-C", worktree, "bundle", "create", "-q", &target, "--stdin"], revs.as_bytes(), Duration::from_secs(600), None)
        .await
        .map_err(failed)?;
    let size = std::fs::metadata(out).map(|meta| meta.len()).unwrap_or(0);
    if size > MOST {
        return Err(format!("The work is {} MB, more than the {} MB a handover takes.", size / 1_000_000, MOST / 1_000_000));
    }
    Ok(branch)
}

fn is_object_name(text: &str) -> bool {
    matches!(text.len(), 40 | 64) && text.bytes().all(|b| b.is_ascii_hexdigit())
}

// MARK: The paired Mac, taking it over

#[derive(Deserialize)]
pub(super) struct Basis {
    project: String,
}

/// `GET /api/handover/basis?project=`: the commits the project's repository here has at the tips of
/// its branches, its own and origin's, newest first, for a bundle to be built on.
pub(super) async fn basis(State(state): State<AppState>, Query(asked): Query<Basis>) -> Result<Json<Value>, ApiError> {
    let project = state.db.project(&asked.project).await?.ok_or_else(|| ApiError::not_found("No such project on this Mac"))?;
    if project.workspace.is_empty() || !local::is_git(&project.workspace).await {
        return Err(refused(format!("{} on this Mac has no git repository to take the session into.", project.name)));
    }
    let listed = local::git(
        &project.workspace,
        ["for-each-ref", "--sort=-committerdate", "--format=%(objectname)", "refs/heads", "refs/remotes"].map(str::to_owned).to_vec(),
        30,
    )
    .await
    .unwrap_or_default();
    let mut tips: Vec<&str> = Vec::new();
    for tip in listed.lines().filter(|tip| is_object_name(tip)) {
        if !tips.contains(&tip) {
            tips.push(tip);
        }
        if tips.len() >= TIPS {
            break;
        }
    }
    Ok(Json(json!({ "tips": tips })))
}

#[derive(Deserialize)]
pub(super) struct Piece {
    id: String,
    offset: u64,
    size: u64,
    data: String,
}

/// Where a paired Mac's bundle is kept until it is adopted: under that Mac, by the handover's id.
fn incoming(state: &AppState, client: &str, id: &str) -> Result<PathBuf, ApiError> {
    let id = uuid::Uuid::parse_str(id).map_err(|_| ApiError::bad_request("A handover id"))?;
    let client: String = client.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').take(80).collect();
    if client.is_empty() {
        return Err(ApiError::bad_request("A paired Mac"));
    }
    Ok(state.db.data_dir.join("handovers").join("in").join(client).join(format!("{id}.bundle")))
}

/// `POST /api/handover/piece {id, offset, size, data}`: the next piece of a bundle. One already had
/// is taken as had; one that does not follow on is refused.
pub(super) async fn piece(State(state): State<AppState>, Extension(Client(client)): Extension<Client>, Json(piece): Json<Piece>) -> Result<Json<Value>, ApiError> {
    if piece.size > MOST {
        return Err(refused("The work is larger than a handover takes."));
    }
    let data = base64::engine::general_purpose::STANDARD.decode(piece.data.as_bytes()).map_err(|_| ApiError::bad_request("A piece of the work"))?;
    let file = incoming(&state, &client, &piece.id)?;
    let sizes = file.with_extension("size");
    tokio::task::spawn_blocking(move || -> Result<(), ApiError> {
        use std::io::Write;
        let lost = || ApiError::conflict("The work came out of order. Hand the session over again.");
        let end = piece.offset.checked_add(data.len() as u64).filter(|end| *end <= piece.size).ok_or_else(|| ApiError::bad_request("A piece past the work's end"))?;
        if piece.offset == 0 && !file.exists() {
            if let Some(parent) = file.parent().and_then(Path::parent) {
                forget_stale(parent);
            }
            std::fs::create_dir_all(file.parent().expect("a folder")).map_err(ApiError::internal)?;
            std::fs::write(&sizes, piece.size.to_string()).map_err(ApiError::internal)?;
            std::fs::write(&file, b"").map_err(ApiError::internal)?;
        }
        let expected: u64 = std::fs::read_to_string(&sizes).ok().and_then(|size| size.trim().parse().ok()).ok_or_else(lost)?;
        if expected != piece.size {
            return Err(lost());
        }
        let had = std::fs::metadata(&file).map(|meta| meta.len()).map_err(|_| lost())?;
        if end <= had {
            return Ok(());
        }
        if piece.offset != had {
            return Err(lost());
        }
        std::fs::OpenOptions::new().append(true).open(&file).and_then(|mut open| open.write_all(&data)).map_err(ApiError::internal)?;
        Ok(())
    })
    .await
    .map_err(ApiError::internal)??;
    Ok(Json(json!({ "ok": true })))
}

/// Deletes what paired Macs sent and never had adopted, a day on.
fn forget_stale(root: &Path) {
    let Ok(clients) = std::fs::read_dir(root) else { return };
    for client in clients.flatten() {
        let Ok(files) = std::fs::read_dir(client.path()) else { continue };
        for file in files.flatten() {
            let old = file.metadata().and_then(|meta| meta.modified()).ok().and_then(|at| SystemTime::now().duration_since(at).ok());
            if old.is_some_and(|old| old > STALE) {
                let _ = std::fs::remove_file(file.path());
            }
        }
    }
}

#[derive(Deserialize, Default)]
pub(super) struct Adopt {
    id: String,
    project: String,
    branch: String,
    #[serde(default)]
    cli: String,
    #[serde(default)]
    name: String,
    /// What the agent is told of the session so far; empty when nothing was said.
    #[serde(default)]
    handoff: String,
    /// The page it was started from, a pull request's, an issue's or a ticket's; empty for none.
    #[serde(default)]
    url: String,
    #[serde(default)]
    title: String,
    #[serde(default)]
    kind: String,
    #[serde(default, rename = "jiraKey")]
    jira_key: String,
}

/// `POST /api/handover/adopt`: takes a whole bundle in: the branch made from it (under another name
/// when one here is taken), a session on it, its work laid over the worktree, and the handoff kept
/// for the agent's first launch. `{task, branch, warning?}`; the app here starts it when asked.
pub(super) async fn adopt(State(state): State<AppState>, Extension(Client(client)): Extension<Client>, Json(body): Json<Adopt>) -> Result<Response, ApiError> {
    let file = incoming(&state, &client, &body.id)?;
    // Asked again when an answer was lost: the one given, or that it is still being taken in.
    let (answered, taking) = (file.with_extension("answer"), file.with_extension("taking"));
    if let Some((status, answer)) = std::fs::read_to_string(&answered).ok().and_then(|text| serde_json::from_str::<(u16, Value)>(&text).ok()) {
        return Ok((StatusCode::from_u16(status).unwrap_or(StatusCode::OK), Json(answer)).into_response());
    }
    std::fs::create_dir_all(file.parent().expect("a folder")).map_err(ApiError::internal)?;
    match std::fs::OpenOptions::new().write(true).create_new(true).open(&taking) {
        Ok(_) => {}
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => return Ok((StatusCode::ACCEPTED, Json(json!({ "taking": true }))).into_response()),
        Err(error) => return Err(ApiError::internal(error)),
    }
    // Finished even if the asking Mac stops waiting: a session half made is worse than one it does not hear of.
    let done = tokio::spawn(async move {
        let adopted = take_in(&state, &file, &body).await;
        let _ = std::fs::remove_file(&file);
        let _ = std::fs::remove_file(file.with_extension("size"));
        let (status, answer) = match adopted {
            Ok(answer) => {
                super::log(&state, "info", "handover_adopted", json!({ "client": super::short(&client), "task": answer["task"], "branch": answer["branch"] }));
                state.publish(crate::Event::Tasks);
                (StatusCode::OK, answer)
            }
            Err(error) => (error.code(), json!({ "error": error.to_string() })),
        };
        // Kept for an ask that comes again; gone with what else was sent, a day on (`forget_stale`).
        let _ = std::fs::write(&answered, json!([status.as_u16(), answer]).to_string());
        let _ = std::fs::remove_file(&taking);
        (status, answer)
    });
    let (status, answer) = done.await.map_err(|error| ApiError::internal(error.to_string()))?;
    Ok((status, Json(answer)).into_response())
}

async fn take_in(state: &AppState, file: &Path, body: &Adopt) -> Result<Value, ApiError> {
    if !crate::agents::Agent::allowed_cli(&body.cli) {
        return Err(ApiError::bad_request("Unsupported agent"));
    }
    let project = state.db.project(&body.project).await?.ok_or_else(|| ApiError::not_found("No such project on this Mac"))?;
    let workspace = project.workspace.clone();
    if workspace.is_empty() || !local::is_git(&workspace).await {
        return Err(refused(format!("{} on this Mac has no git repository to take the session into.", project.name)));
    }
    let expected: Option<u64> = std::fs::read_to_string(file.with_extension("size")).ok().and_then(|size| size.trim().parse().ok());
    let had = std::fs::metadata(file).map(|meta| meta.len()).ok();
    if expected.is_none() || expected != had {
        return Err(ApiError::conflict("The work did not all arrive. Hand the session over again."));
    }
    let git = |args: Vec<String>, timeout: u64| local::git(&workspace, args, timeout);
    let bundle = file.to_string_lossy().into_owned();
    let marks = refs(&body.id);
    let verify = || git(vec!["bundle".into(), "verify".into(), "-q".into(), bundle.clone()], 120);
    if verify().await.is_err() {
        // Built on commits this checkout has not fetched yet: fetched once, as a pull would.
        let _ = cli::run_in_env("git", ["-C", workspace.as_str(), "fetch", "--quiet", "origin"], Duration::from_secs(90), None, &[("GIT_TERMINAL_PROMPT", "0")]).await;
        verify().await.map_err(|_| refused("This Mac's copy of the repository lacks commits the work is built on. Fetch it here and try again."))?;
    }
    let spec = |name: &str| format!("+{marks}/{name}:{marks}/{name}");
    git(vec!["fetch".into(), "--quiet".into(), "--no-tags".into(), bundle.clone(), spec("work")], 300)
        .await
        .map_err(|error| refused(format!("The work could not be taken in: {}", local::error_line(&error.to_string()))))?;
    let adopted = settle(state, &project, &marks, body).await;
    // Work that could not be laid over the worktree is kept, for the person to take.
    if !matches!(&adopted, Ok(answer) if answer["warning"].is_string()) {
        let _ = git(vec!["update-ref".into(), "-d".into(), format!("{marks}/work")], 15).await;
    }
    adopted
}

async fn settle(state: &AppState, project: &crate::Project, marks: &str, body: &Adopt) -> Result<Value, ApiError> {
    let workspace = project.workspace.as_str();
    let git = |args: &[&str]| local::git(workspace, args.iter().map(|arg| arg.to_string()).collect(), 60);
    let work = git(&["rev-parse", "--verify", &format!("{marks}/work^{{commit}}")]).await.map_err(|_| refused("The work holds no changes."))?;
    let head = git(&["rev-parse", "--verify", &format!("{work}^1")]).await.map_err(|_| refused("The work holds no branch."))?;
    // The branch keeps its name unless one here is taken: by other commits, or by a worktree.
    let wanted = Some(local::branch_name(&body.branch)).filter(|name| !name.is_empty()).unwrap_or_else(|| "handover".into());
    let held: Vec<String> = local::list_worktrees(workspace).await.into_iter().map(|tree| tree.branch).collect();
    let mut branch = None;
    for n in 1..=50 {
        let name = if n == 1 { wanted.clone() } else { format!("{wanted}-{n}") };
        match git(&["rev-parse", "--verify", "-q", &format!("refs/heads/{name}")]).await {
            Err(_) => {
                git(&["branch", &name, &head]).await.map_err(|error| refused(format!("The branch could not be made: {}", local::error_line(&error.to_string()))))?;
                crate::worktrees::mark_created(workspace, &name).await;
                branch = Some(name);
                break;
            }
            Ok(at) if at == head && !held.contains(&name) => {
                branch = Some(name);
                break;
            }
            // An older copy of the branch, checked out nowhere, is brought up to it: a push then goes where it went before.
            Ok(at) if !held.contains(&name) && git(&["merge-base", "--is-ancestor", &at, &head]).await.is_ok() => {
                git(&["update-ref", &format!("refs/heads/{name}"), &head, &at])
                    .await
                    .map_err(|error| refused(format!("The branch could not be brought up to date: {}", local::error_line(&error.to_string()))))?;
                branch = Some(name);
                break;
            }
            Ok(_) => continue,
        }
    }
    let branch = branch.ok_or_else(|| refused(format!("Every name for {wanted} is taken on this Mac.")))?;
    // Its setup script is held back (prechecked: deferred) until the work is laid over, or the two would write the same files at once.
    let made = crate::sessions::create(state, crate::sessions::NewSession::on_branch(&project.id, &branch, false, "", &body.cli).from_page(&body.url, &body.title, &body.kind, &body.jira_key), Some(project)).await?;
    let name = body.name.trim();
    if !name.is_empty() && name.chars().count() <= 200 {
        let patch = json!({ "name": name });
        let _ = state.db.patch_task(&made.id, patch.as_object().expect("an object")).await;
    }
    let mut answer = json!({ "task": made.id, "branch": branch });
    let laid = lay_over(&made.worktree, &work).await;
    if let Err(error) = &laid {
        answer["warning"] = json!(format!(
            "The session is on {branch}, but its uncommitted changes could not be restored ({error}). They are kept as {marks}/work."
        ));
    }
    if !body.handoff.trim().is_empty() && crate::agents::Agent::of(&body.cli).is_some() {
        let mut recap = body.handoff.clone();
        if laid.is_err() {
            // Told as it is: the agent must not take the changes for there.
            recap.push_str(&format!(
                "\n\nCorrection: the uncommitted changes could not be laid over this folder, so it holds only the branch's commits. \
                 They are in this repository as {marks}/work (a commit whose parent is the branch's last commit): \
                 `git restore --source={marks}/work --worktree -- .` brings them back. Ask before you redo them.\n"
            ));
        }
        let told = handoff::file(state, &body.id);
        if handoff::write_private(&told, &recap).is_ok() {
            // What was said on the other Mac is the session's first stay; its agent here, the second, is told it at launch.
            let earlier = handoff::Stay { seq: 1, cli: body.cli.clone(), told: true, content: handoff::brought(&recap), ..handoff::Stay::default() };
            let opened = handoff::Stay { seq: 2, cli: body.cli.clone(), handoff: body.id.clone(), ..handoff::Stay::default() };
            if state.db.open_stay(&made.id, earlier).await.is_err() || state.db.open_stay(&made.id, opened).await.is_err() {
                let _ = std::fs::remove_file(&told);
            }
        }
    }
    crate::worktrees::spawn_setup(state, workspace, Path::new(&made.worktree), &branch).await;
    Ok(answer)
}

/// Lays commit `work` over a fresh worktree as uncommitted changes: files changed, added and taken
/// away, nothing staged.
pub(crate) async fn lay_over(worktree: &str, work: &str) -> Result<(), String> {
    let git = |args: &[&str]| local::git(worktree, args.iter().map(|arg| arg.to_string()).collect(), 300);
    let failed = |error: anyhow::Error| local::error_line(&error.to_string());
    git(&["read-tree", "-m", "-u", "HEAD", work]).await.map_err(failed)?;
    git(&["reset", "-q"]).await.map_err(failed)?;
    Ok(())
}

#[cfg(test)]
mod tests;
