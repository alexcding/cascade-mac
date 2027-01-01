use std::{convert::Infallible, path::PathBuf, time::Duration};

use axum::{
    extract::{Path, Query, State},
    response::{
        sse::{Event, KeepAlive},
        IntoResponse, Sse,
    },
    Json,
};
use futures_util::{Stream, StreamExt};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use tokio_stream::wrappers::BroadcastStream;

use crate::{error::ApiError, AppState};
use crate::{Project, Session};

type ApiResult<T> = Result<Json<T>, ApiError>;

pub async fn health(State(state): State<AppState>) -> impl IntoResponse {
    Json(json!({
        "service": "cascade",
        "protocol": 1,
        "pid": std::process::id(),
        "instanceId": state.instance_id,
        "runtime": "rust",
    }))
}

pub async fn get_config(State(state): State<AppState>) -> ApiResult<Value> {
    let mut config = state.db.config().await?;
    // Read-only session count. The settings draft saves only editable keys.
    config["xcode_packages_reused"] = json!(state.warmup.reused_packages().to_string());
    config["xcode_package_result"] = json!(state.warmup.package_result());
    Ok(Json(config))
}

pub async fn clear_xcode_cache(
    headers: axum::http::HeaderMap,
    State(state): State<AppState>,
    Json(_): Json<Value>,
) -> ApiResult<Value> {
    if crate::local::foreign_origin(&headers) {
        return Err(ApiError::forbidden("forbidden"));
    }
    let data = state.db.data_dir.clone();
    tokio::task::spawn_blocking(move || crate::xcode::package_cache::clear(&data))
        .await.map_err(ApiError::internal)?.map_err(ApiError::internal)?;
    Ok(Json(json!({"ok":true})))
}

pub async fn set_config(
    State(state): State<AppState>,
    Json(body): Json<Value>,
) -> ApiResult<Value> {
    let object = body
        .as_object()
        .ok_or_else(|| ApiError::bad_request("JSON object required"))?;
    state.db.set_config(object).await?;
    if object.get(crate::automation::PAUSED).is_some_and(|v| v == true || v == "true") {
        state.worker_stops.cancel_matching(None);
    }
    for key in object.keys() {
        if let Some(id) = key.strip_prefix("board_query_") {
            state.poller.invalidate(id).await;
            state.db.invalidate_snapshots(id).await?;
        }
    }
    state.publish(crate::Event::Config);
    Ok(Json(json!({ "ok": true })))
}

pub async fn sounds() -> ApiResult<Value> {
    let mut result = Vec::new();
    let mut dirs = vec![PathBuf::from("/System/Library/Sounds")];
    if let Some(home) = std::env::var_os("HOME") {
        dirs.push(PathBuf::from(home).join("Library/Sounds"));
    }
    for dir in dirs {
        let Ok(entries) = std::fs::read_dir(dir) else {
            continue;
        };
        let mut paths = entries
            .filter_map(Result::ok)
            .map(|entry| entry.path())
            .collect::<Vec<_>>();
        paths.sort();
        for path in paths {
            let Some(extension) = path
                .extension()
                .and_then(|v| v.to_str())
                .map(str::to_ascii_lowercase)
            else {
                continue;
            };
            if !["aif", "aiff", "wav", "caf", "m4a", "mp3"].contains(&extension.as_str()) {
                continue;
            }
            let Some(stem) = path.file_stem().and_then(|v| v.to_str()) else {
                continue;
            };
            result.push(json!({ "name": stem, "path": path.to_string_lossy() }));
        }
    }
    Ok(Json(Value::Array(result)))
}

pub async fn get_tasks(State(state): State<AppState>) -> ApiResult<Vec<Session>> {
    Ok(Json(state.db.tasks().await?))
}

pub async fn upsert_task(
    State(state): State<AppState>,
    Json(body): Json<Value>,
) -> ApiResult<Value> {
    const REQUIRED: &str = "id, projectId, workspace, worktree required";
    let session: Session =
        serde_json::from_value(body).map_err(|_| ApiError::bad_request(REQUIRED))?;
    if !state.db.upsert_task(&session).await? {
        return Err(ApiError::bad_request(REQUIRED));
    }
    state.publish(crate::Event::Tasks);
    Ok(Json(json!({ "ok": true })))
}

#[derive(Default, Deserialize)]
pub struct DeleteTaskQuery {
    id: Option<String>,
}

pub async fn delete_task(
    State(state): State<AppState>,
    Query(query): Query<DeleteTaskQuery>,
) -> ApiResult<Value> {
    let mut took = crate::took::Took::new();
    if let Some(id) = query.id {
        // Read before it goes; a read that fails only keeps the chats and the simulator.
        let task = state.db.task(&id).await.ok().flatten();
        crate::handoff::forget(&state, &id).await;
        state.db.delete_task(&id).await?;
        state.remote.forget_session(&state.db.data_dir, &id).await;
        took.step("record");
        let (worktree, made_sim) = task.map(|task| (task.worktree, task.made_sim)).unwrap_or_default();
        // A pane's chats are the worktree's, so they go once no session works there.
        if !worktree.is_empty() {
            crate::chat::delete_worktree_chats(&state, &worktree).await;
            took.step("chats");
            // So is whatever its Simulator pane watched (Synara `handleThreadRemoved`).
            crate::device::service::owner_removed(&state, &worktree).await;
            took.step("simulator");
        }
        discard_simulators(&state, vec![made_sim]).await;
    }
    state.publish(crate::Event::Tasks);
    Ok(Json(json!({ "ok": true, "took": took.told() })))
}

/// Deletes the simulators made for sessions that are gone, behind the answer since a shutdown takes
/// a while. One another session has chosen to run on stays.
async fn discard_simulators(state: &AppState, made: Vec<String>) {
    let made: Vec<_> = made.into_iter().filter(|sim| !sim.is_empty()).collect();
    if made.is_empty() {
        return;
    }
    let Ok(tasks) = state.db.tasks().await else {
        return;
    };
    for sim in made {
        if !tasks.iter().any(|task| task.run_sim == sim) {
            tokio::spawn(crate::xcode::discard_simulator(state.clone(), sim));
        }
    }
}

pub async fn patch_task(
    State(state): State<AppState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResult<Value> {
    let patch = body.as_object().ok_or_else(|| {
        ApiError::bad_request("Only string session metadata fields may be updated")
    })?;
    const ALLOWED: &[&str] = &[
        "title",
        "kind",
        "url",
        "jiraKey",
        "cli",
        "sessionId",
        "runScheme",
        "runSim",
        "name",
        "forkFrom",
    ];
    if patch.is_empty()
        || patch
            .iter()
            .any(|(key, value)| !ALLOWED.contains(&key.as_str()) || !value.is_string())
    {
        return Err(ApiError::bad_request(
            "Only string session metadata fields may be updated",
        ));
    }
    if let Some(cli) = patch.get("cli").and_then(Value::as_str) {
        if !crate::agents::Agent::allowed_cli(cli) {
            return Err(ApiError::bad_request("Unsupported agent"));
        }
    }
    // The agent moves to another conversation (`/clear`): a handoff the one it leaves took in is
    // told, so the next launch does not give it again.
    if patch.contains_key("sessionId") {
        crate::handoff::settle(&state, &id).await;
    }
    if !state.db.patch_task(&id, patch).await? {
        return Err(ApiError::not_found("Session not found"));
    }
    state.publish(crate::Event::Tasks);
    Ok(Json(json!({ "ok": true })))
}

/// The session's conversation as chat turns, with the CLI's hook install beside it (`hooks`):
/// without it the chat cannot tell a working agent from one at its prompt, and without the
/// current permission hook approvals stay in the terminal.
/// The session's conversation as chat turns; with `format=thread`, as a read-only chat thread
/// (`chat::thread_of_transcript`).
pub async fn agent_transcript(
    State(app): State<AppState>,
    Query(query): Query<crate::agents::TranscriptQuery>,
) -> Json<Value> {
    if query.format.as_deref() == Some("thread") {
        return Json(crate::chat::transcript_thread(&app, query).await);
    }
    let found = tokio::task::spawn_blocking(move || {
        let (agent, mut found) = crate::agents::transcript(&query)?;
        found["hooks"] = json!(crate::integrations::hook_status_for(agent));
        Some((agent, found))
    })
    .await
    .ok()
    .flatten();
    Json(found.map(|(_, found)| found).unwrap_or_else(|| json!({"revision": "", "turns": []})))
}

pub async fn get_projects(State(state): State<AppState>) -> ApiResult<Vec<Project>> {
    Ok(Json(state.db.projects().await?))
}

pub async fn get_project(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> ApiResult<Project> {
    state
        .db
        .project(&id).await?
        .map(Json)
        .ok_or_else(|| ApiError::not_found("Not found"))
}

pub async fn create_project(
    State(state): State<AppState>,
    Json(body): Json<Value>,
) -> ApiResult<Project> {
    let patch = sanitize_project_patch(&body)?;
    if patch
        .get("name")
        .and_then(Value::as_str)
        .is_none_or(str::is_empty)
    {
        return Err(ApiError::bad_request("name required"));
    }
    let mut patch = patch;
    let workspace = patch.get("workspace").and_then(Value::as_str).unwrap_or_default().to_owned();
    let cloned = body.get("cloneRepo").and_then(Value::as_str).map(str::trim).filter(|repo| !repo.is_empty());
    if let Some(repo) = cloned {
        clone_project(repo, &workspace).await?;
        // What it was cloned from is its repository, whatever was typed for it.
        if let Some(repo) = crate::github::remote_repo(&workspace).await {
            patch.insert("repo".into(), Value::String(repo));
        }
    } else if body.get("createFolder") == Some(&Value::Bool(true)) {
        make_project_folder(&workspace).await?;
    } else {
        ensure_git(&workspace, &body).await?;
    }
    let project = match state.db.add_project(&patch).await {
        Ok(project) => project,
        Err(error) => {
            // The clone was made for this project alone.
            if cloned.is_some() {
                let made = std::path::PathBuf::from(&workspace);
                let _ = tokio::task::spawn_blocking(move || std::fs::remove_dir_all(made)).await;
            }
            return Err(error.into());
        }
    };
    state.publish(crate::Event::Sync { scope: None, project_id: Some(project.id.clone()) });
    Ok(Json(project))
}

/// Makes a new project's folder (`createFolder`), always a git repository with a first commit, so a
/// session can start in it at once. Only a folder that is not there yet is made, in one that is: what
/// a folder already holds is never taken for new. A failure leaves nothing behind.
async fn make_project_folder(workspace: &str) -> Result<(), ApiError> {
    let refused = |message: String| ApiError::status(axum::http::StatusCode::UNPROCESSABLE_ENTITY, message);
    let folder = std::path::Path::new(workspace);
    let (true, Some(name), Some(parent)) = (folder.is_absolute(), folder.file_name(), folder.parent()) else {
        return Err(ApiError::bad_request("Choose where to create the project folder."));
    };
    let made = folder.to_owned();
    let created = tokio::task::spawn_blocking(move || std::fs::create_dir(made)).await;
    created.unwrap_or_else(|error| Err(std::io::Error::other(error))).map_err(|error| {
        refused(match error.kind() {
            std::io::ErrorKind::AlreadyExists => format!(
                "\u{201c}{}\u{201d} is already in that folder. To use it, choose Existing Folder.",
                name.to_string_lossy()
            ),
            std::io::ErrorKind::NotFound => format!("The folder {} doesn\u{2019}t exist.", parent.display()),
            _ => format!("The project folder couldn\u{2019}t be created: {error}"),
        })
    })?;
    if let Err(error) = crate::local::init_git(workspace).await {
        // `init_git` took its `.git` away, so the folder goes only if nothing else came into it.
        let made = folder.to_owned();
        let _ = tokio::task::spawn_blocking(move || std::fs::remove_dir(made)).await;
        return Err(refused(error));
    }
    Ok(())
}

/// Where `git clone` reads `repo` from: an address as typed (`https://…`, `git@host:…`), or a GitHub
/// `owner/repo` (or its page's address) over HTTPS, which `gh auth setup-git` signs in. None for
/// anything else, an option a command would read included.
pub(crate) fn clone_url(repo: &str) -> Option<String> {
    let repo = repo.trim();
    if repo.is_empty() || repo.starts_with('-') || repo.chars().any(char::is_whitespace) {
        return None;
    }
    // SSH's short form, `user@host:path`, as git reads it: a colon before any slash, with a user before the host.
    let scp = repo.split_once(':').is_some_and(|(before, _)| !before.contains('/') && before.split_once('@').is_some_and(|(u, h)| !u.is_empty() && !h.is_empty()));
    let address = repo.contains("://") || scp;
    // GitHub's own host, exactly: a host whose name only holds it is another's.
    let host = repo.split_once("://").map_or(repo, |(_, rest)| rest);
    let host = host.rsplit_once('@').filter(|(user, _)| !user.contains('/')).map_or(host, |(_, rest)| rest);
    let host = host.split(['/', ':']).next().unwrap_or_default().to_ascii_lowercase();
    if address && host != "github.com" && host != "www.github.com" {
        return Some(repo.to_owned());
    }
    // SSH stays SSH: its keys sign in, not `gh`.
    if repo.starts_with("ssh://") {
        return Some(repo.to_owned());
    }
    if scp {
        return crate::github::parse_repo(repo).map(|_| repo.to_owned());
    }
    crate::github::parse_repo(repo).map(|name| format!("https://github.com/{name}.git"))
}

/// Clones `repo` into `workspace`, a folder not there yet in one that is (New Project's Clone
/// Repository). Git asks nothing on a terminal nobody sees: a sign-in it lacks fails the clone. A
/// repository with no commit is given its first, as a session starts from one. A failure leaves no
/// folder behind.
async fn clone_project(repo: &str, workspace: &str) -> Result<(), ApiError> {
    let refused = |message: String| ApiError::status(axum::http::StatusCode::UNPROCESSABLE_ENTITY, message);
    let url = clone_url(repo).ok_or_else(|| ApiError::bad_request("Enter a repository as owner/repo, or its address."))?;
    let folder = std::path::Path::new(workspace);
    let (true, Some(name), Some(parent)) = (folder.is_absolute(), folder.file_name(), folder.parent()) else {
        return Err(ApiError::bad_request("Choose where to clone the repository."));
    };
    // Claimed first, so that two clones into one folder cannot take each other's away: only what this made is removed.
    let made = folder.to_owned();
    let created = tokio::task::spawn_blocking(move || std::fs::create_dir(made)).await;
    created.unwrap_or_else(|error| Err(std::io::Error::other(error))).map_err(|error| {
        refused(match error.kind() {
            std::io::ErrorKind::AlreadyExists => format!(
                "\u{201c}{}\u{201d} is already in that folder. To use it, choose Existing Folder.",
                name.to_string_lossy()
            ),
            std::io::ErrorKind::NotFound => format!("The folder {} doesn\u{2019}t exist.", parent.display()),
            _ => format!("The project folder couldn\u{2019}t be created: {error}"),
        })
    })?;
    let remove = || {
        let made = folder.to_owned();
        tokio::task::spawn_blocking(move || std::fs::remove_dir_all(made))
    };
    let cloned = crate::cli::run_in_env(
        "git",
        ["clone", "--quiet", "--", url.as_str(), workspace],
        std::time::Duration::from_secs(30 * 60),
        None,
        &[("GIT_TERMINAL_PROMPT", "0")],
    )
    .await;
    if let Err(error) = cloned {
        let _ = remove().await;
        return Err(refused(format!("{url} couldn\u{2019}t be cloned: {}", crate::local::error_line(&error.to_string()))));
    }
    if !crate::local::is_git(workspace).await {
        if let Err(error) = crate::local::init_git(workspace).await {
            let _ = remove().await;
            return Err(refused(error));
        }
    }
    Ok(())
}

/// Sessions run in worktrees, so a project folder must be a git repository. One that is not is made
/// one only when asked (`initGit`); a folder that is not there yet is left to be chosen.
async fn ensure_git(workspace: &str, body: &Value) -> Result<(), ApiError> {
    if !std::path::Path::new(workspace).is_dir() || crate::local::is_git(workspace).await {
        return Ok(());
    }
    if body.get("initGit") != Some(&Value::Bool(true)) {
        return Err(ApiError::status(
            axum::http::StatusCode::UNPROCESSABLE_ENTITY,
            "The project folder isn\u{2019}t a git repository.",
        ));
    }
    crate::local::init_git(workspace)
        .await
        .map_err(|error| ApiError::status(axum::http::StatusCode::UNPROCESSABLE_ENTITY, error))
}

pub async fn update_project(
    State(state): State<AppState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResult<Project> {
    let mut patch = sanitize_project_patch(&body)?;
    // A project moved to another folder is held to what a new one is; one left where it is is not
    // asked again, so a project made before the rule still saves. A project gone sets up nothing.
    if let Some(workspace) = patch.get("workspace").and_then(Value::as_str) {
        let current = state.db.project(&id).await?.ok_or_else(|| ApiError::not_found("Not found"))?.workspace;
        if workspace != current {
            ensure_git(workspace, &body).await?;
        }
    }
    // A session's own simulator goes with the session, so it is never a project's default. Its
    // scheme still is, the first time: the app seeds again while the project has no simulator, and
    // that seed must not move the default scheme. A scheme picked in a session's menu does, and is
    // sent by itself, so it passes here.
    if let Some(sim) = patch.get("runSim").and_then(Value::as_str).filter(|sim| !sim.is_empty()) {
        if state.db.tasks().await?.iter().any(|task| task.made_sim == sim) {
            patch.remove("runSim");
            let project = state.db.project(&id).await?;
            if project.is_some_and(|project| !project.run_scheme.is_empty()) {
                patch.remove("runScheme");
            }
        }
    }
    let project = state
        .db
        .update_project(&id, &patch).await?
        .ok_or_else(|| ApiError::not_found("Not found"))?;
    if !patch
        .keys()
        .all(|key| key == "runScheme" || key == "runSim")
    {
        state.poller.invalidate(&id).await;
        state.db.invalidate_snapshots(&id).await?;
        state.publish(crate::Event::Sync { scope: None, project_id: Some(id.to_string()) });
    }
    Ok(Json(project))
}

pub async fn delete_project(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> ApiResult<Value> {
    state.poller.invalidate(&id).await;
    let made: Vec<_> = state.db.tasks().await?.into_iter()
        .filter(|task| task.project_id == id)
        .map(|task| (task.id, task.made_sim))
        .collect();
    state.db.delete_project(&id).await?;
    let (sessions, made): (Vec<_>, Vec<_>) = made.into_iter().unzip();
    for session in sessions {
        state.remote.forget_session(&state.db.data_dir, &session).await;
    }
    crate::chat::delete_project_chats(&state, &id).await;
    discard_simulators(&state, made).await;
    state.publish(crate::Event::Sync { scope: None, project_id: Some(id.to_string()) });
    Ok(Json(json!({ "ok": true })))
}

#[derive(Default, Deserialize)]
pub struct PathQuery {
    path: Option<String>,
    url: Option<String>,
    refresh: Option<String>,
}

pub async fn detect_repo(Query(query): Query<PathQuery>) -> ApiResult<Value> {
    // Trimmed as a project's workspace is saved, so the folder asked about is the one stored.
    let path = query
        .path
        .map(|path| path.trim().to_owned())
        .ok_or_else(|| ApiError::bad_request("path required"))?;
    let root = std::path::PathBuf::from(&path);
    let ide = tokio::task::spawn_blocking(move || crate::local::detect_ide(&root))
        .await
        .unwrap_or_default();
    // A folder not made yet is left to be chosen, as creating the project leaves it.
    let folder = std::path::Path::new(&path).is_dir();
    let (repo, git) = tokio::join!(crate::github::remote_repo(&path), async {
        !folder || crate::local::is_git(&path).await
    });
    Ok(Json(json!({ "repo": repo.unwrap_or_default(), "ide": ide, "git": git })))
}
pub async fn lookup_pr(Query(query): Query<PathQuery>) -> ApiResult<Value> {
    Ok(Json(match query.url {
        Some(url) => crate::github::lookup_pr(&url).await.unwrap_or(Value::Null),
        None => Value::Null,
    }))
}

#[derive(Default, Deserialize)]
pub struct PollQuery {
    scope: Option<String>,
}

pub async fn poll(
    State(app): State<AppState>,
    Query(query): Query<PollQuery>,
) -> ApiResult<Value> {
    let (prs, jira) = poll_targets(query.scope.as_deref());
    if prs {
        app.identity.invalidate();
        app.poller.sync_all(&app).await;
    }
    if jira {
        app.poller.sync_all_jira(&app).await;
    }
    Ok(Json(json!({"ok":true})))
}

/// Which syncs a poll runs, as (pull requests, Jira): `prs` or `jira` narrows it to one, and no
/// scope (or any other value) runs both, as a poll always did.
fn poll_targets(scope: Option<&str>) -> (bool, bool) {
    let scope = scope.unwrap_or_default();
    (scope != "jira", scope != "prs")
}

/// The services that are failing, by name, each with the seconds until a background sync may
/// ask it again; one that answers is not listed. What the `upstream` event says changed.
pub async fn upstreams(State(app): State<AppState>) -> ApiResult<Value> {
    let mut failing = serde_json::Map::new();
    for (upstream, retry_in) in app.poller.unreachable().await {
        failing.insert(upstream.name().into(), json!({ "retryIn": retry_in }));
    }
    Ok(Json(Value::Object(failing)))
}

pub async fn project_board(
    State(app): State<AppState>,
    Path(id): Path<String>,
    Query(query): Query<PathQuery>,
) -> ApiResult<Value> {
    let project = app
        .db
        .project(&id).await?
        .ok_or_else(|| ApiError::not_found("Not found"))?;
    let key = format!("board:{id}");
    if query.refresh.is_some() {
        app.poller.sync_board(&app, &project).await
    } else if app.db.jira_snapshot(&key).await?.as_ref().is_none_or(|snapshot| {
        snapshot["lastSynced"]
            .as_str()
            .and_then(|v| chrono::DateTime::parse_from_rfc3339(v).ok())
            .is_none_or(|time| {
                (chrono::Utc::now() - time.with_timezone(&chrono::Utc)).num_seconds() > 90
            })
    }) {
        let copy = app.clone();
        tokio::spawn(async move {
            let poller = copy.poller.clone();
            poller.sync_stale_board(&copy, &project).await;
        });
    }
    Ok(Json(app.db.jira_snapshot(&key).await?.unwrap_or_else(||json!({"items":[],"jql":"","lastSynced":null,"error":null,"sprint":null,"query":"","columns":null}))))
}

/// An issue search over `repos`, or with `allProjects` over every project repo that lists its
/// issues: `#123` or `123` looks one issue up in each repo, anything else is a GitHub search.
/// With `allProjects` and no such repo, the result is empty rather than an error. It is live,
/// unless the body says `kept`: My Tickets' searches are answered from the last answer stored,
/// searched again behind it for someone looking (`look`), and searched now for a refresh
/// someone asked for (`fresh`; `kept::answer`).
pub async fn issues_search(
    State(app): State<AppState>,
    Json(body): Json<Value>,
) -> ApiResult<Value> {
    let query = body.get("query").and_then(Value::as_str).unwrap_or("").trim();
    if query.is_empty() {
        return Err(ApiError::bad_request("query is required"));
    }
    let all_projects = body.get("allProjects").and_then(Value::as_bool).unwrap_or(false);
    let mut repos: Vec<String> = if all_projects {
        app.db
            .projects().await?
            .iter()
            .filter(|project| crate::issues::lists_issues(project))
            .map(|project| project.repo.to_ascii_lowercase())
            .collect()
    } else {
        body.get("repos")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .filter_map(crate::github::parse_repo)
            .map(|repo| repo.to_ascii_lowercase())
            .collect()
    };
    // GitHub repo names ignore case, so `Owner/Repo` and `owner/repo` are searched once.
    repos.sort();
    repos.dedup();
    if repos.is_empty() {
        if all_projects {
            return Ok(Json(json!({"items":[],"jql":query,"lastSynced":null,"error":null})));
        }
        return Err(ApiError::bad_request("repos is required"));
    }
    let limit = body
        .get("limit")
        .and_then(Value::as_u64)
        .unwrap_or(50)
        .clamp(1, 200) as usize;
    if !kept(&body) {
        return Ok(Json(search_issues(app, repos, query.to_owned(), limit).await.map_err(ApiError::internal)?));
    }
    let id = format!("kept:issues:{limit}:{}:{query}", repos.join(","));
    let pace = Duration::from_secs(crate::poller::jira_poll_interval(&app).await);
    let query = query.to_owned();
    let state = app.clone();
    let search = move || search_issues(state, repos, query, limit);
    let answer = crate::kept::answer(&app, id, read(&body), pace, crate::github::fault, search).await;
    Ok(Json(answer.map_err(ApiError::internal)?))
}

/// Whether a search is one the backend keeps the answer to.
fn kept(body: &Value) -> bool {
    body.get("kept").and_then(Value::as_bool).unwrap_or(false)
}

/// Why a kept search is read: `fresh` for a refresh someone asked for, `look` for someone
/// looking, and neither for the app's echo of a change the backend reported.
fn read(body: &Value) -> crate::kept::Read {
    let says = |key: &str| body.get(key).and_then(Value::as_bool).unwrap_or(false);
    if says("fresh") {
        crate::kept::Read::Now
    } else if says("look") {
        crate::kept::Read::Look
    } else {
        crate::kept::Read::Echo
    }
}

async fn search_issues(app: AppState, repos: Vec<String>, query: String, limit: usize) -> anyhow::Result<Value> {
    let mut items = crate::issues::search_repos(&repos, &query, limit).await?;
    let login = app.cached_login().await;
    crate::issues::mark_mine(&mut items, login.as_deref());
    // Without a login nothing can be marked the user's: say so rather than show all as others'.
    let warning = login
        .is_none()
        .then_some("GitHub didn’t say who is signed in, so no issue could be marked yours. Run gh auth login.");
    Ok(json!({"items":items,"jql":query,"lastSynced":crate::domain::now(),"error":null,"warning":warning}))
}

pub async fn issue_lookup(Query(query): Query<PathQuery>) -> ApiResult<Value> {
    Ok(Json(match query.url {
        Some(url) => crate::issues::lookup(&url).await.unwrap_or(Value::Null),
        None => Value::Null,
    }))
}

/// A Jira search: live, unless the body says `kept`, as `issues_search`.
pub async fn jira_search(
    State(app): State<AppState>,
    Json(body): Json<Value>,
) -> ApiResult<Value> {
    let jql = body.get("jql").and_then(Value::as_str).unwrap_or("").trim().to_owned();
    if jql.is_empty() {
        return Err(ApiError::bad_request("jql is required"));
    }
    let limit = body
        .get("limit")
        .and_then(Value::as_u64)
        .unwrap_or(50)
        .clamp(1, 200) as usize;
    if !kept(&body) {
        return Ok(Json(search_jira(jql, limit).await.map_err(ApiError::internal)?));
    }
    let id = format!("kept:jira:{limit}:{jql}");
    let pace = Duration::from_secs(crate::poller::jira_poll_interval(&app).await);
    let search = move || search_jira(jql, limit);
    let answer = crate::kept::answer(&app, id, read(&body), pace, crate::jira::fault, search).await;
    Ok(Json(answer.map_err(ApiError::internal)?))
}

async fn search_jira(jql: String, limit: usize) -> anyhow::Result<Value> {
    let items = crate::jira::search_jira(&jql, limit).await?;
    Ok(json!({"items":items,"jql":jql,"lastSynced":crate::domain::now(),"error":null}))
}
pub async fn jira_transition(
    State(app): State<AppState>,
    Path(key): Path<String>,
    Json(body): Json<Value>,
) -> ApiResult<Value> {
    let transition = body.get("transition").and_then(Value::as_str).unwrap_or("");
    crate::jira::transition(&key, transition)
        .await
        .map_err(ApiError::internal)?;
    let payload = json!({"key":key,"transition":transition,"trigger":"manual"});
    app.record("jira_transitioned", payload).await;
    Ok(Json(json!({"ok":true})))
}
pub async fn jira_assign(
    State(app): State<AppState>,
    Path(key): Path<String>,
    Json(body): Json<Value>,
) -> ApiResult<Value> {
    let assignee = body
        .get("assignee")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim();
    crate::jira::assign(&key, assignee)
        .await
        .map_err(ApiError::internal)?;
    let payload = json!({"key":key,"assignee":if assignee.is_empty(){"(unassigned)"}else{assignee},"trigger":"manual"});
    app.record("jira_assigned", payload).await;
    Ok(Json(json!({"ok":true})))
}

/// How old a snapshot as a read saw it is, for `sync_behind`; none for one never synced, and
/// for one stamped in the future (the clock was set back), which is no stamp to go by.
pub(crate) fn age(snapshot: &crate::PrSnapshot) -> Option<Duration> {
    chrono::Utc::now().signed_duration_since(snapshot.synced_at()?).to_std().ok()
}

/// A read of pull request snapshots says whether someone is looking (`?look=1`). The app reads
/// the same snapshots for two reasons: because someone looks at them (a screen opened, the app
/// came to the front, the tray opened, a screen kept in view for another interval), and because
/// the backend just said a sync changed them. Only the first may start a sync. The second is
/// the echo of one, and an echo that could start a sync is a loop waiting for syncs slow enough
/// to close it; told apart by the app, which knows why it reads, no timing has to guess.
#[derive(Default, Deserialize)]
pub struct LookQuery {
    look: Option<String>,
}

/// Serve the cached identity immediately, including before the first sync.
pub async fn github_profile(State(app): State<AppState>, Query(look): Query<LookQuery>) -> Json<Value> {
    if look.look.is_some() {
        app.poller.look_at_profile(&app);
    }
    Json(json!({"profile": app.identity.profile()}))
}

/// Syncs behind a look the pull requests it showed, each project with its snapshot's age: the
/// read has answered from the snapshots already, and the app hears a `sync` for each project
/// synced. The engine keeps the pace (`Poller::sync_stale`), a second short of the poll
/// interval so that a look an interval after the last one finds a sync due; most looks start
/// nothing.
fn sync_behind(state: &AppState, look: &LookQuery, shown: Vec<(Project, Option<Duration>)>) {
    if look.look.is_some() {
        sync_shown(state, shown);
    }
}

/// `sync_behind`, for a read known to be a look.
pub(crate) fn sync_shown(state: &AppState, shown: Vec<(Project, Option<Duration>)>) {
    if shown.is_empty() {
        return;
    }
    let app = state.clone();
    let runner = crate::cli::inherited();
    tokio::spawn(async move {
        let poller = app.poller.clone();
        let sync = async {
            let pace = Duration::from_secs(crate::poller::poll_interval(&app).await - 1);
            poller.sync_stale(&app, shown, pace).await
        };
        match runner {
            Some(runner) => crate::cli::scoped(runner, sync).await,
            None => sync.await,
        }
    });
}

/// Every project's open pull requests in one list, as stored, with what the tray needs of a
/// review beside each; a look syncs behind itself the snapshots due one, as the dashboard's
/// does, so opening the tray is enough to refresh it.
pub async fn prs_tray(
    State(state): State<AppState>,
    Query(look): Query<LookQuery>,
) -> ApiResult<Value> {
    let mut items = Vec::new();
    let mut shown = Vec::new();
    for project in state.db.projects().await? {
        let snapshot = state
            .db
            .pr_snapshot(&project.id, "open", None).await?
            .unwrap_or_default();
        shown.push((project.clone(), age(&snapshot)));
        for mut pr in snapshot.prs {
            let Some(object) = pr.as_object_mut() else {
                continue;
            };
            object.insert("projectId".into(), json!(project.id));
            object.insert("projectName".into(), json!(project.name));
            if object.get("category").and_then(Value::as_str) == Some("review") {
                let repo = object.get("repo").and_then(Value::as_str).unwrap_or("");
                let number = object
                    .get("number")
                    .and_then(Value::as_i64)
                    .unwrap_or_default();
                let stored = state.db.review_state(&format!("{repo}#{number}")).await?;
                let requested = object
                    .get("requestedAt")
                    .and_then(Value::as_str)
                    .map(str::to_owned)
                    .or_else(|| stored.as_ref().and_then(|(requested, _)| requested.clone()));
                let viewed = stored.and_then(|(_, viewed)| viewed);
                let pending = requested.is_none() || viewed.is_none() || requested > viewed;
                object.insert(
                    "requestedAt".into(),
                    requested.map(Value::String).unwrap_or(Value::Null),
                );
                object.insert(
                    "viewedAt".into(),
                    viewed.map(Value::String).unwrap_or(Value::Null),
                );
                object.insert("reviewPending".into(), Value::Bool(pending));
            }
            items.push(pr);
        }
    }
    sync_behind(&state, &look, shown);
    Ok(Json(Value::Array(items)))
}

pub async fn pr_viewed(State(state): State<AppState>, Json(body): Json<Value>) -> ApiResult<Value> {
    let repo = body
        .get("repo")
        .and_then(Value::as_str)
        .filter(|v| !v.is_empty())
        .ok_or_else(|| ApiError::bad_request("repo and number required"))?;
    let number = body
        .get("number")
        .and_then(Value::as_i64)
        .ok_or_else(|| ApiError::bad_request("repo and number required"))?;
    state.db.mark_review_viewed(&format!("{repo}#{number}")).await?;
    state.publish(crate::Event::Reviews);
    Ok(Json(json!({ "ok": true })))
}

/// Every project's pull request snapshot, as stored; behind a look, the ones due a sync are
/// synced in the background, together (`sync_behind`), and the app hears a `sync` for each.
pub async fn dashboard(
    State(state): State<AppState>,
    Query(look): Query<LookQuery>,
) -> ApiResult<Value> {
    let mut result = Vec::new();
    let mut shown = Vec::new();
    for project in state.db.projects().await? {
        let snapshot = state
            .db
            .pr_snapshot(&project.id, "open", None).await?
            .unwrap_or_default();
        shown.push((project.clone(), age(&snapshot)));
        // The project's own fields, with its snapshot beside them: one row of the dashboard.
        let mut row = project.to_value();
        let object = row.as_object_mut().expect("a project serializes to an object");
        object.insert("prs".into(), Value::Array(snapshot.prs));
        object.insert("lastSynced".into(), json!(snapshot.last_synced));
        object.insert("syncError".into(), json!(snapshot.error));
        result.push(row);
    }
    sync_behind(&state, &look, shown);
    Ok(Json(Value::Array(result)))
}

#[derive(Default, Deserialize)]
pub struct LogsQuery {
    category: Option<String>,
    level: Option<String>,
    limit: Option<i64>,
}

pub async fn get_logs(
    State(state): State<AppState>,
    Query(query): Query<LogsQuery>,
) -> ApiResult<Vec<Value>> {
    Ok(Json(state.db.query_logs(
        query.category.as_deref(),
        query.level.as_deref(),
        query.limit.unwrap_or(200),
    ).await?))
}
pub async fn log_categories(State(state): State<AppState>) -> ApiResult<Vec<String>> {
    Ok(Json(state.db.log_categories().await?))
}
pub async fn clear_logs(
    State(state): State<AppState>,
    Json(body): Json<Value>,
) -> ApiResult<Value> {
    state
        .db
        .clear_logs(body.get("category").and_then(Value::as_str)).await?;
    Ok(Json(json!({ "ok": true })))
}

pub async fn inspect_db(State(state): State<AppState>) -> ApiResult<Value> {
    let config = state.db.config().await?;
    let projects = state.db.projects().await?;
    let links = state.db.links().await?;
    let snapshots: Map<String, Value> = state
        .db
        .all_pr_snapshots().await?
        .into_iter()
        .map(|(id, snapshot)| {
            let summary = json!({"open": snapshot.prs.len(), "lastSynced": snapshot.last_synced, "error": snapshot.error});
            (id, summary)
        })
        .collect();
    let jira = summarize_snapshots(state.db.all_jira_snapshots().await?, "tickets");
    Ok(Json(json!({
        "config": config, "projects": projects,
        "counts": { "projects": projects.len(), "links": links.len(), "events": state.db.event_count().await? },
        "ghStats": { "calls":0,"errors":0,"totalMs":0,"maxMs":0,"slowest":null,"inflight":0,"coalesced":0,"avgMs":0 },
        "snapshots": snapshots, "jiraSnapshots": jira,
    })))
}

pub async fn stream(
    State(state): State<AppState>,
) -> Sse<impl Stream<Item = Result<Event, Infallible>>> {
    let initial = futures_util::stream::once(async {
        Ok(Event::default()
            .comment("connected")
            .retry(Duration::from_secs(1)))
    });
    let events = BroadcastStream::new(state.events.subscribe()).filter_map(|message| async move {
        match message {
            Ok(value) => Some(Ok(Event::default().data(value.to_string()))),
            // The subscriber lagged and missed events; a reload has it refetch rather than stay stale.
            Err(_) => Some(Ok(Event::default().data(
                crate::Event::lagged(),
            ))),
        }
    });
    Sse::new(initial.chain(events)).keep_alive(KeepAlive::new().interval(Duration::from_secs(15)))
}

fn sanitize_project_patch(body: &Value) -> Result<Map<String, Value>, ApiError> {
    let body = body
        .as_object()
        .ok_or_else(|| ApiError::bad_request("JSON object required"))?;
    let mut patch = Map::new();
    for key in [
        "name",
        "workspace",
        "ide",
        "ideCmd",
        "runScheme",
        "runSim",
    ] {
        if let Some(value) = body.get(key) {
            let trimmed = value.as_str().map(str::trim).unwrap_or_default();
            if key == "name" && trimmed.is_empty() {
                return Err(ApiError::bad_request("name required"));
            }
            patch.insert(key.into(), Value::String(trimmed.into()));
        }
    }
    // An SF Symbol name, such as "hammer.fill"; empty is the folder.
    if let Some(value) = body.get("icon") {
        let icon = value
            .as_str()
            .map(str::trim)
            .ok_or_else(|| ApiError::bad_request("icon must be an SF Symbol name"))?;
        if icon.len() > 100
            || !icon.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.')
        {
            return Err(ApiError::bad_request("icon must be an SF Symbol name"));
        }
        patch.insert("icon".into(), Value::String(icon.into()));
    }
    if let Some(value) = body.get("jiraProjectKey") {
        patch.insert(
            "jiraProjectKey".into(),
            Value::String(value.as_str().unwrap_or_default().trim().to_uppercase()),
        );
    }
    // Scripts and patterns are kept as typed: their whitespace and line breaks are content.
    for key in ["worktreeSetup", "worktreeInclude"] {
        if let Some(value) = body.get(key) {
            patch.insert(key.into(), Value::String(value.as_str().unwrap_or_default().into()));
        }
    }
    if let Some(value) = body.get("ideTarget") {
        let rel = value
            .as_str()
            .unwrap_or_default()
            .trim()
            .trim_start_matches('/');
        if rel.split('/').any(|piece| piece == "..") {
            return Err(ApiError::bad_request(
                "IDE target must stay inside the checkout",
            ));
        }
        patch.insert("ideTarget".into(), Value::String(rel.into()));
    }
    if let Some(value) = body.get("forwardWebhooks") {
        let forward = value
            .as_bool()
            .ok_or_else(|| ApiError::bad_request("forwardWebhooks must be true or false"))?;
        patch.insert("forwardWebhooks".into(), Value::Bool(forward));
    }
    if let Some(value) = body.get("issuesEnabled") {
        let enabled = value
            .as_bool()
            .ok_or_else(|| ApiError::bad_request("issuesEnabled must be true or false"))?;
        patch.insert("issuesEnabled".into(), Value::Bool(enabled));
    }
    if let Some(value) = body.get("boardEnabled") {
        let enabled = value
            .as_bool()
            .ok_or_else(|| ApiError::bad_request("boardEnabled must be true or false"))?;
        patch.insert("boardEnabled".into(), Value::Bool(enabled));
    }
    if let Some(value) = body.get("repo") {
        let raw = value.as_str().unwrap_or_default().trim();
        let repo = if raw.is_empty() {
            String::new()
        } else {
            crate::github::parse_repo(raw).ok_or_else(|| {
                ApiError::bad_request("Invalid repo — use owner/repo or a GitHub URL")
            })?
        };
        patch.insert("repo".into(), Value::String(repo));
    }
    Ok(patch)
}

/// Each Jira snapshot as its item count under `count_key`, its stamp and its error.
fn summarize_snapshots(value: Value, count_key: &str) -> Value {
    let mut out = Map::new();
    for (id, snapshot) in value.as_object().into_iter().flatten() {
        let count = snapshot
            .get("items")
            .and_then(Value::as_array)
            .map(Vec::len)
            .unwrap_or(0);
        out.insert(
            id.clone(),
            json!({count_key:count,"lastSynced":snapshot["lastSynced"],"error":snapshot["error"]}),
        );
    }
    Value::Object(out)
}

#[cfg(test)]
mod tests {
    use super::{clone_url, poll_targets, sanitize_project_patch};
    use serde_json::json;

    #[test]
    fn a_clone_reads_github_names_and_addresses() {
        assert_eq!(clone_url("acme/app").as_deref(), Some("https://github.com/acme/app.git"));
        assert_eq!(clone_url(" https://github.com/acme/app ").as_deref(), Some("https://github.com/acme/app.git"));
        assert_eq!(clone_url("git@github.com:acme/app.git").as_deref(), Some("git@github.com:acme/app.git"));
        assert_eq!(clone_url("https://gitlab.com/acme/app.git").as_deref(), Some("https://gitlab.com/acme/app.git"));
        assert_eq!(clone_url("ssh://git@github.com/acme/app.git").as_deref(), Some("ssh://git@github.com/acme/app.git"));
        assert_eq!(clone_url("https://enterprise-github.com/team/app").as_deref(), Some("https://enterprise-github.com/team/app"));
        assert_eq!(clone_url("https://github.com.evil.io/team/app").as_deref(), Some("https://github.com.evil.io/team/app"));
        assert_eq!(clone_url("deploy@git.example.com:team/app.git").as_deref(), Some("deploy@git.example.com:team/app.git"));
        for bad in ["", "acme", "-acme/app", "--upload-pack=x", "acme/app extra", "git@github.com:nothing"] {
            assert_eq!(clone_url(bad), None, "{bad}");
        }
    }

    #[test]
    fn a_project_icon_must_be_a_symbol_name() {
        let patch = sanitize_project_patch(&json!({"icon": " hammer.fill "})).unwrap();
        assert_eq!(patch["icon"], "hammer.fill");
        assert_eq!(sanitize_project_patch(&json!({"icon": ""})).unwrap()["icon"], "");
        for bad in ["../etc", "Hammer", "a b", &"a".repeat(101)] {
            assert!(sanitize_project_patch(&json!({"icon": bad})).is_err(), "{bad}");
        }
        for bad in [json!(null), json!(42), json!(["hammer"])] {
            assert!(sanitize_project_patch(&json!({"icon": bad})).is_err(), "{bad}");
        }
    }

    #[test]
    fn poll_scope_narrows_to_one_sync_and_defaults_to_both() {
        assert_eq!(poll_targets(Some("prs")), (true, false));
        assert_eq!(poll_targets(Some("jira")), (false, true));
        assert_eq!(poll_targets(None), (true, true));
        assert_eq!(poll_targets(Some("")), (true, true));
    }
}
