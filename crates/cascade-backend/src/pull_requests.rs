//! `POST /api/pull-requests/rpc {method, params}`: what the Pull Requests page asks for. The page
//! is Synara's own (`macos/web/chat`, the pull requests entry), so each method takes Synara's input
//! and answers in the shape of its contract (`packages/contracts/src/pullRequests.ts`,
//! `githubInbox.ts`), ported from `pullRequests/pullRequestOperations.ts` and
//! `git/Layers/GitHubCli.ts`. Pull requests only: Synara lists issues beside them, Cascade does not.
//!
//! The list is read from the snapshots the sync engine keeps, as every other screen's is, and a
//! look syncs behind it what has gone stale. One pull request's page is the exception to "no `gh`
//! in a request handler": its description, checks, comments, commits and diff are in no snapshot,
//! so opening one asks GitHub for that one, and an action on one runs `gh` as the person's click.

use std::{
    collections::{hash_map::Entry, HashMap},
    sync::Mutex,
    time::{Duration, Instant},
};

use anyhow::{anyhow, bail, Context, Result};
use axum::{extract::State, http::HeaderMap, response::{IntoResponse, Response}, Json};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::{cli, error::ApiError, github, AppState, PrSnapshot, Project};

const TIMEOUT: Duration = Duration::from_secs(30);
/// Synara's `PULL_REQUEST_DIFF_MAX_BYTES`.
const DIFF_MAX_BYTES: usize = 8 * 1024 * 1024;
const REVIEW_THREAD_PAGE_LIMIT: usize = 5;
const REVIEW_COMMENT_LIMIT: usize = 20;
const MERGE_POLL_LIMIT: usize = 300;
/// How long a repository's allowed merge methods are taken as read.
const CAPABILITIES_KEPT: Duration = Duration::from_secs(600);
/// The two closed windows, which the page shows as one list.
const CLOSED_SCOPES: [&str; 2] = ["merged", "closed"];

const DETAIL_FIELDS: &str = "number,title,body,url,author,state,isDraft,mergeable,mergeStateStatus,additions,deletions,changedFiles,headRefName,baseRefName,reviewDecision,reviewRequests,reviews,comments,statusCheckRollup,commits,labels,maintainerCanModify,createdAt,updatedAt,mergedAt,closedAt";

const REVIEW_THREADS_QUERY: &str = "query($owner:String!,$repo:String!,$number:Int!,$after:String){repository(owner:$owner,name:$repo){pullRequest(number:$number){reviewThreads(first:50,after:$after){nodes{isResolved comments(first:1){nodes{id body path url createdAt author{login}}}} pageInfo{hasNextPage endCursor}}}}}";

const STACK_QUERY: &str = "query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){stackEntry{position} stack{number size baseRefName entries(first:100){totalCount nodes{position pullRequest{number title url headRefName baseRefName state isDraft mergedAt mergeable mergeStateStatus}}}}}}}";

/// Each repository's merge settings, kept a while: they rarely change, and every page opened asks.
#[derive(Default)]
pub struct Capabilities(Mutex<HashMap<String, (Instant, Value)>>);

#[derive(Deserialize)]
pub struct RpcBody {
    method: String,
    #[serde(default)]
    params: Value,
}

#[derive(Deserialize)]
struct ListInput {
    state: String,
    #[serde(default, rename = "forceRefresh")]
    force_refresh: bool,
    /// Cascade's own: whether someone is looking, or the page reads again because a sync said so
    /// (`routes::LookQuery`).
    #[serde(default)]
    look: bool,
}

/// Which pull request a method is about, with what the ones that change it carry.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Target {
    project_id: String,
    repository: String,
    number: u64,
    #[serde(default)]
    action: String,
    #[serde(default)]
    merge_method: Option<String>,
    #[serde(default)]
    body: String,
    #[serde(default)]
    title: String,
    #[serde(default)]
    is_pinned: bool,
}

pub async fn rpc(State(app): State<AppState>, headers: HeaderMap, Json(request): Json<RpcBody>) -> Response {
    // As the device's and the chat's: a web page rebinding its name to loopback must not merge.
    if crate::local::foreign_origin(&headers) {
        return ApiError::forbidden("forbidden").into_response();
    }
    match answer(&app, &request.method, request.params).await {
        Ok(value) => Json(value).into_response(),
        Err(error) => {
            let mut told = json!({ "message": error.to_string() });
            if let Some(code) = unavailable(&error) {
                told["code"] = json!(code);
            }
            (axum::http::StatusCode::BAD_GATEWAY, Json(json!({ "error": told }))).into_response()
        }
    }
}

/// Synara's `PullRequestsUnavailableError` reason, when `gh` itself is what is missing.
fn unavailable(error: &anyhow::Error) -> Option<&'static str> {
    match cli::Failure::of(error) {
        Some(cli::Failure::Start) => Some("gh-not-installed"),
        Some(cli::Failure::Exited(Some(4))) => Some("gh-not-authenticated"),
        Some(cli::Failure::Exited(_)) if error.to_string().to_ascii_lowercase().contains("rate limit") => Some("rate-limited"),
        _ => None,
    }
}

async fn answer(app: &AppState, method: &str, params: Value) -> Result<Value> {
    if method == "githubInbox.list" {
        return list(app, serde_json::from_value(params)?).await;
    }
    let target: Target = serde_json::from_value(params)?;
    let project = app
        .db
        .project(&target.project_id)
        .await?
        .ok_or_else(|| anyhow!("That project is not here any more."))?;
    // The page names the repository; only the project's own is ever asked for or changed.
    if project.repo.is_empty() || !project.repo.eq_ignore_ascii_case(&target.repository) {
        bail!("{} is not this project's repository.", target.repository);
    }
    match method {
        "pullRequests.detail" => detail(app, &project, target.number).await,
        "pullRequests.diff" => diff(&project.repo, target.number).await,
        "pullRequests.action" => {
            let outcome = act(app, &project.repo, &target).await;
            // Synced whether or not it worked, as Synara drops its caches: GitHub may have done it.
            let moved = matches!(target.action.as_str(), "merge" | "close" | "reopen");
            resync(app, &project, moved).await;
            Ok(changed(&project, target.number, outcome?))
        }
        "pullRequests.comment" => {
            let body = target.body.trim();
            if body.is_empty() {
                bail!("A comment needs some text.");
            }
            // Over stdin: argv is visible in process listings.
            let number = target.number.to_string();
            let args = ["pr", "comment", number.as_str(), "--repo", project.repo.as_str(), "--body-file", "-"];
            cli::run_with_input("gh", args, body.as_bytes(), TIMEOUT, None).await?;
            resync(app, &project, false).await;
            Ok(changed(&project, target.number, None))
        }
        "pullRequests.editTitle" => {
            let title = target.title.trim();
            if title.is_empty() || title.chars().count() > 256 {
                bail!("A title is 1 to 256 characters.");
            }
            let path = format!("repos/{}/pulls/{}", project.repo, target.number);
            let args = ["api", "--method", "PATCH", path.as_str(), "--input", "-"];
            cli::run_with_input("gh", args, json!({ "title": title }).to_string().as_bytes(), TIMEOUT, None).await?;
            resync(app, &project, false).await;
            Ok(changed(&project, target.number, None))
        }
        "pullRequests.setPinned" => {
            app.db.set_pr_pinned(&project.id, target.number, target.is_pinned).await?;
            Ok(json!({ "projectId": project.id, "repository": project.repo, "number": target.number, "isPinned": target.is_pinned }))
        }
        _ => bail!("Unknown method: {method}"),
    }
}

fn changed(project: &Project, number: u64, outcome: Option<&str>) -> Value {
    json!({ "projectId": project.id, "repository": project.repo, "number": number,
            "workspaceRoot": workspace(project), "mergeOutcome": outcome })
}

/// Synara's contract has no project without a folder; the page only shows it back.
fn workspace(project: &Project) -> &str {
    if project.workspace.is_empty() { "/" } else { &project.workspace }
}

/// The project's snapshot after a change made here, so the list read next has it; the closed
/// windows too when the pull request `moved` between them.
async fn resync(app: &AppState, project: &Project, moved: bool) {
    // A sync already running may have read GitHub before the change: it writes nothing, and the
    // one below is not turned away for it.
    app.poller.invalidate(&project.id).await;
    let closed = async {
        if moved {
            sync_closed(app, project).await;
        }
    };
    tokio::join!(app.poller.sync_project(app, project.clone()), closed);
}

async fn sync_closed(app: &AppState, project: &Project) {
    let [merged, closed] = CLOSED_SCOPES;
    tokio::join!(
        app.poller.sync_pr_scope_now(app, project.clone(), merged),
        app.poller.sync_pr_scope_now(app, project.clone(), closed),
    );
}

// MARK: The list

async fn list(app: &AppState, input: ListInput) -> Result<Value> {
    let open = input.state != "closed";
    let projects: Vec<Project> = app.db.projects().await?.into_iter().filter(|p| !p.repo.is_empty()).collect();
    if input.force_refresh {
        github::forget_login();
        if open {
            app.poller.sync_all(app).await;
        } else {
            futures_util::future::join_all(projects.iter().map(|project| sync_closed(app, project))).await;
        }
    } else if !open && input.look {
        // A closed window is kept only once somebody has asked for it: the first look waits for it.
        let mut never = Vec::new();
        for project in &projects {
            if closed_snapshots(app, project).await?.iter().any(Option::is_none) {
                never.push(sync_closed(app, project));
            }
        }
        futures_util::future::join_all(never).await;
    }

    let viewer = github::cached_login().await;
    let pins = app.db.pr_pins().await?;
    let (mut items, mut errors, mut batches) = (Vec::new(), Vec::new(), Vec::new());
    let mut stale = Vec::new();
    let mut shown = Vec::new();
    let mut asked = 0;
    // Two projects may be on one repository: a pull request is listed once, with both as contexts.
    let mut listed: HashMap<(String, u64), usize> = HashMap::new();
    for project in &projects {
        let snapshots = if open {
            vec![app.db.pr_snapshot(&project.id, "open", None).await?]
        } else {
            closed_snapshots(app, project).await?
        };
        if open {
            shown.push((project.clone(), snapshots[0].as_ref().and_then(crate::routes::age)));
        } else if snapshots.iter().flatten().any(|snapshot| snapshot.is_stale(60)) {
            stale.push(project.clone());
        }
        let mut truncated = false;
        for snapshot in snapshots.iter().flatten() {
            truncated |= !open && snapshot.prs.len() >= crate::poller::SCOPE_WINDOW;
            for pr in &snapshot.prs {
                let number = pr["number"].as_u64().unwrap_or(0);
                let pinned = pins.contains(&(project.id.clone(), number));
                let Some(item) = entry(pr, project, viewer.as_deref(), pinned) else { continue };
                // The page is the person's own work: what they opened, are assigned or are asked to
                // review. What is only their teammates' is GitHub's to list.
                if item["viewerInvolvement"]["involved"] != true {
                    continue;
                }
                match listed.entry((project.repo.to_ascii_lowercase(), number)) {
                    Entry::Occupied(at) => {
                        let first: &mut Value = &mut items[*at.get()];
                        if pinned {
                            first["isPinned"] = json!(true);
                        }
                        if let Some(contexts) = first["projectContexts"].as_array_mut() {
                            contexts.extend(crate::pull_requests::items(&item["projectContexts"]).cloned());
                        }
                    }
                    Entry::Vacant(at) => {
                        at.insert(items.len());
                        asked += usize::from(item["viewerReviewRequested"] == true);
                        items.push(item);
                    }
                }
            }
        }
        // A closed window still missing here was asked for and never came: not an empty list.
        let missing = (!open && snapshots.iter().any(Option::is_none)).then_some("GitHub did not answer. Refresh to try again.");
        if let Some(message) = snapshots.iter().flatten().find_map(|snapshot| snapshot.error.as_deref()).or(missing) {
            errors.push(json!({ "projectId": project.id, "projectTitle": title(project), "repository": project.repo,
                "message": message, "reason": "unavailable", "retryAt": null,
                "showingCachedData": snapshots.iter().flatten().any(|snapshot| !snapshot.prs.is_empty()) }));
        }
        let fetched = snapshots.iter().flatten().filter_map(|snapshot| snapshot.last_synced.as_deref()).min();
        batches.push(json!({ "repository": project.repo, "projectIds": [project.id],
            "truncatedPullRequests": truncated, "truncatedIssues": false,
            "fetchedAt": fetched.map_or_else(crate::domain::now, str::to_owned) }));
    }
    if input.look && !input.force_refresh {
        if open {
            crate::routes::sync_shown(app, shown);
        } else {
            for project in stale {
                let app = app.clone();
                tokio::spawn(async move {
                    for state in CLOSED_SCOPES {
                        app.poller.sync_pr_scope(&app, project.clone(), state).await;
                    }
                });
            }
        }
    }
    Ok(json!({ "viewer": viewer, "items": items, "errors": errors, "repositoryBatches": batches, "rateLimit": null,
               "reviewRequestedCount": asked, "reviewRequestedCountIncomplete": false }))
}

async fn closed_snapshots(app: &AppState, project: &Project) -> Result<Vec<Option<PrSnapshot>>> {
    let identity = crate::db::project_identity(project);
    let mut snapshots = Vec::new();
    for state in CLOSED_SCOPES {
        snapshots.push(app.db.pr_snapshot(&project.id, state, Some(&identity)).await?);
    }
    Ok(snapshots)
}

fn title(project: &Project) -> &str {
    if project.name.is_empty() { &project.repo } else { &project.name }
}

/// A snapshot's pull request as Synara's `PullRequestListEntry`. "Review requested" is the review
/// orbit (`awaitingMyReview`); that or being assigned is what the Dashboard counts as waiting on the person.
fn entry(pr: &Value, project: &Project, viewer: Option<&str>, pinned: bool) -> Option<Value> {
    let number = pr["number"].as_u64().filter(|n| *n > 0)?;
    let mut assignees = actors(&pr["assignees"]);
    let is_viewer = |actor: &Value| {
        viewer.is_some_and(|me| actor["login"].as_str().is_some_and(|login| login.eq_ignore_ascii_case(me)))
    };
    let author = actor(&pr["author"]);
    // The snapshot knew who was signed in when it was taken, should `gh` not say now.
    let authored = is_viewer(&author) || pr["category"] == "mine";
    let awaiting = pr["awaitingMyReview"] == true;
    // Asked to review it or named on it, it is in their hands: the page tells the two as one. Their
    // own is theirs already, assigned to themselves or not, and the page reads the names for itself.
    if authored {
        assignees.retain(|person| !is_viewer(person));
    }
    let assigned = !authored && (awaiting || pr["assignedToMe"] == true || assignees.iter().any(is_viewer));
    Some(json!({
        "kind": "pullRequest", "projectId": project.id, "projectTitle": title(project), "repository": project.repo,
        "number": number, "title": text(&pr["title"]).unwrap_or("Untitled"), "url": pr["url"], "author": author,
        "headBranch": pr["headRefName"], "baseBranch": pr["baseRefName"], "state": state(pr),
        "isDraft": pr["isDraft"] == true, "additions": count(&pr["additions"]), "deletions": count(&pr["deletions"]),
        "createdAt": pr["createdAt"], "updatedAt": pr["updatedAt"], "reviewDecision": text(&pr["reviewDecision"]),
        "viewerReviewRequested": awaiting, "isPinned": pinned,
        "projectContexts": [{ "projectId": project.id, "projectTitle": title(project), "isPinned": pinned }],
        "mergeability": mergeability(pr), "stack": null, "labels": labels(&pr["labels"]),
        "commentCount": count(&pr["commentCount"]), "assignees": assignees,
        "viewerInvolvement": { "authored": authored, "assigned": assigned, "involved": authored || assigned },
    }))
}

// MARK: One pull request

async fn detail(app: &AppState, project: &Project, number: u64) -> Result<Value> {
    let repo = project.repo.as_str();
    let reference = number.to_string();
    let (raw, capabilities, threads, stack) = tokio::join!(
        cli::run("gh", ["pr", "view", &reference, "--repo", repo, "--json", DETAIL_FIELDS], TIMEOUT),
        capabilities(app, repo),
        review_comments(repo, number),
        stack(repo, number),
    );
    let raw: Value = serde_json::from_str(&raw?).context("gh pr view did not answer in JSON")?;
    let (threads, truncated, incomplete) = match threads {
        Ok((comments, truncated)) => (comments, truncated, false),
        Err(_) => (Vec::new(), false, true),
    };
    let mut detail = normalized(&raw, threads);
    let more = json!({
        "projectId": project.id, "projectTitle": title(project), "workspaceRoot": workspace(project), "repository": repo,
        "commentsTruncated": truncated, "commentsIncomplete": incomplete, "mergeCapabilities": capabilities?,
        "stackMetadataIncomplete": stack.is_err(), "stack": stack.unwrap_or(Value::Null),
    });
    if let (Some(detail), Value::Object(more)) = (detail.as_object_mut(), more) {
        detail.extend(more);
    }
    Ok(detail)
}

/// Synara's `normalizePullRequestDetail`, with the unresolved review comments among the others.
fn normalized(raw: &Value, review_comments: Vec<Value>) -> Value {
    let mut reviewers: Vec<Value> = Vec::new();
    for person in items(&raw["reviewRequests"]).chain(items(&raw["reviews"]).map(|review| &review["author"])) {
        let person = actor(person);
        let same = |other: &Value| {
            other["login"].as_str().map(str::to_lowercase) == person["login"].as_str().map(str::to_lowercase)
        };
        if !person.is_null() && !reviewers.iter().any(same) {
            reviewers.push(person);
        }
    }
    let mut comments = review_comments;
    for (index, comment) in items(&raw["comments"]).enumerate() {
        let Some(created) = text(&comment["createdAt"]) else { continue };
        comments.push(json!({
            "id": text(&comment["id"]).map_or_else(|| format!("issue-comment-{index}-{created}"), str::to_owned),
            "kind": "issue-comment", "author": actor(&comment["author"]), "body": comment["body"].as_str().unwrap_or(""),
            "createdAt": created, "updatedAt": text(&comment["updatedAt"]), "url": text(&comment["url"]),
            "path": null, "reviewState": null,
        }));
    }
    for (index, review) in items(&raw["reviews"]).enumerate() {
        let Some(created) = text(&review["submittedAt"]).or_else(|| text(&review["updatedAt"])) else { continue };
        comments.push(json!({
            "id": text(&review["id"]).map_or_else(|| format!("review-{index}-{created}"), str::to_owned),
            "kind": "review", "author": actor(&review["author"]), "body": review["body"].as_str().unwrap_or(""),
            "createdAt": created, "updatedAt": text(&review["updatedAt"]), "url": text(&review["url"]),
            "path": null, "reviewState": text(&review["state"]),
        }));
    }
    for comment in &mut comments {
        if comment["createdAt"].is_null() {
            comment["createdAt"] = raw["updatedAt"].clone();
        }
    }
    comments.sort_by(|left, right| left["createdAt"].as_str().cmp(&right["createdAt"].as_str()));
    let checks: Vec<Value> = items(&raw["statusCheckRollup"])
        .filter_map(|check| {
            let name = text(&check["name"]).or_else(|| text(&check["context"]))?;
            Some(json!({
                "name": name, "status": check_status(check), "description": text(&check["description"]),
                "url": text(&check["detailsUrl"]).or_else(|| text(&check["targetUrl"])),
                "startedAt": time(&check["startedAt"]), "completedAt": time(&check["completedAt"]),
            }))
        })
        .collect();
    let commits: Vec<Value> = items(&raw["commits"])
        .map(|commit| {
            json!({ "oid": commit["oid"], "messageHeadline": commit["messageHeadline"].as_str().unwrap_or("").trim(),
                    "messageBody": commit["messageBody"].as_str().unwrap_or(""), "committedDate": commit["committedDate"],
                    "authors": items(&commit["authors"]).filter_map(commit_author).collect::<Vec<_>>() })
        })
        .collect();
    json!({
        "number": raw["number"], "title": text(&raw["title"]).unwrap_or("Untitled"), "body": raw["body"].as_str().unwrap_or(""),
        "url": raw["url"], "author": actor(&raw["author"]), "state": state(raw), "isDraft": raw["isDraft"] == true,
        "mergeable": text(&raw["mergeable"]), "mergeability": mergeability(raw),
        "mergeStateStatus": text(&raw["mergeStateStatus"]), "reviewDecision": text(&raw["reviewDecision"]),
        "additions": count(&raw["additions"]), "deletions": count(&raw["deletions"]), "changedFiles": count(&raw["changedFiles"]),
        "headBranch": raw["headRefName"], "baseBranch": raw["baseRefName"],
        "createdAt": raw["createdAt"], "updatedAt": raw["updatedAt"],
        "mergedAt": text(&raw["mergedAt"]), "closedAt": text(&raw["closedAt"]),
        "maintainerCanModify": raw["maintainerCanModify"] == true, "reviewers": reviewers, "labels": labels(&raw["labels"]),
        "checks": checks, "comments": comments, "commits": commits,
    })
}

async fn capabilities(app: &AppState, repo: &str) -> Result<Value> {
    let key = repo.to_ascii_lowercase();
    if let Some((at, kept)) = app.capabilities.0.lock().unwrap().get(&key) {
        if at.elapsed() < CAPABILITIES_KEPT {
            return Ok(kept.clone());
        }
    }
    let fields = "mergeCommitAllowed,squashMergeAllowed,rebaseMergeAllowed,deleteBranchOnMerge";
    let raw: Value = serde_json::from_str(&cli::run("gh", ["repo", "view", repo, "--json", fields], TIMEOUT).await?)?;
    let value = json!({ "merge": raw["mergeCommitAllowed"] == true, "squash": raw["squashMergeAllowed"] == true,
                        "rebase": raw["rebaseMergeAllowed"] == true, "deleteBranchOnMerge": raw["deleteBranchOnMerge"] == true });
    app.capabilities.0.lock().unwrap().insert(key, (Instant::now(), value.clone()));
    Ok(value)
}

async fn graphql(query: &str, repo: &str, number: u64, after: Option<&str>) -> Result<Value> {
    let (owner, name) = repo.split_once('/').ok_or_else(|| anyhow!("invalid repo {repo:?}"))?;
    // `-f` keeps a repository named `123` a string; only the number is typed (`-F`).
    let mut args = vec!["api".to_owned(), "graphql".into(), "-f".into(), format!("query={query}"),
                        "-f".into(), format!("owner={owner}"), "-f".into(), format!("repo={name}"),
                        "-F".into(), format!("number={number}")];
    if let Some(after) = after {
        args.extend(["-f".into(), format!("after={after}")]);
    }
    let answer: Value = serde_json::from_str(&cli::run("gh", &args, TIMEOUT).await?)?;
    if let Some(error) = items(&answer["errors"]).find_map(|error| text(&error["message"])) {
        bail!("GitHub: {error}");
    }
    Ok(answer["data"]["repository"]["pullRequest"].clone())
}

/// The first comment of each unresolved review thread, and whether there are more than are given.
async fn review_comments(repo: &str, number: u64) -> Result<(Vec<Value>, bool)> {
    let mut comments = Vec::new();
    let mut after: Option<String> = None;
    for page in 1.. {
        let answer = graphql(REVIEW_THREADS_QUERY, repo, number, after.as_deref()).await?;
        let threads = &answer["reviewThreads"];
        for thread in items(&threads["nodes"]).filter(|thread| thread["isResolved"] != true) {
            let Some(root) = items(&thread["comments"]["nodes"]).find(|node| !node.is_null()) else { continue };
            comments.push(json!({
                "id": root["id"], "kind": "review-comment", "author": actor(&root["author"]),
                "body": root["body"].as_str().unwrap_or(""), "createdAt": text(&root["createdAt"]), "updatedAt": null,
                "url": text(&root["url"]), "path": text(&root["path"]), "reviewState": null,
            }));
        }
        let more = threads["pageInfo"]["hasNextPage"] == true;
        after = text(&threads["pageInfo"]["endCursor"]).map(str::to_owned);
        if comments.len() > REVIEW_COMMENT_LIMIT {
            comments.truncate(REVIEW_COMMENT_LIMIT);
            return Ok((comments, true));
        }
        if !more || after.is_none() || page == REVIEW_THREAD_PAGE_LIMIT || comments.len() == REVIEW_COMMENT_LIMIT {
            return Ok((comments, more));
        }
    }
    unreachable!("the page limit ends the loop")
}

/// The stack a pull request is part of, null for one in none; an answer that does not add up is
/// an error, as merging one merges those under it.
async fn stack(repo: &str, number: u64) -> Result<Value> {
    let answer = graphql(STACK_QUERY, repo, number, None).await?;
    let (stack, position) = (&answer["stack"], answer["stackEntry"]["position"].as_u64());
    if stack.is_null() && position.is_none() {
        return Ok(Value::Null);
    }
    let mut entries: Vec<Value> = items(&stack["entries"]["nodes"])
        .filter(|entry| !entry["pullRequest"].is_null())
        .map(|entry| {
            let pr = &entry["pullRequest"];
            json!({ "position": entry["position"], "number": pr["number"], "title": pr["title"], "url": pr["url"],
                    "headBranch": pr["headRefName"], "baseBranch": pr["baseRefName"], "state": state(pr),
                    "isDraft": pr["isDraft"] == true, "mergeability": mergeability(pr),
                    "mergeStateStatus": text(&pr["mergeStateStatus"]) })
        })
        .collect();
    entries.sort_by_key(|entry| entry["position"].as_u64());
    let size = stack["size"].as_u64().unwrap_or(0);
    let ordered = entries.iter().enumerate().all(|(index, entry)| entry["position"].as_u64() == Some(index as u64 + 1));
    let own = position.and_then(|position| entries.get(position.checked_sub(1)? as usize));
    if entries.len() as u64 != size || !ordered || own.and_then(|entry| entry["number"].as_u64()) != Some(number) {
        bail!("GitHub returned a partial or inconsistent pull request stack.");
    }
    Ok(json!({ "number": stack["number"], "size": size, "position": position, "baseBranch": stack["baseRefName"], "entries": entries }))
}

async fn diff(repo: &str, number: u64) -> Result<Value> {
    let number = number.to_string();
    // Not Synara's `--patch`: that is a patch per commit, which lists a file once for each commit
    // that touched it and counts lines since rewritten.
    let args = ["pr", "diff", number.as_str(), "--repo", repo, "--color", "never"];
    let mut patch = cli::run_raw("gh", args, Duration::from_secs(60), None, &[]).await.map_err(|error| {
        if error.to_string().contains("HTTP 406") {
            anyhow!("This pull request is too large for GitHub to give its changes. Read them on GitHub.")
        } else {
            error
        }
    })?;
    let truncated = patch.len() > DIFF_MAX_BYTES;
    if truncated {
        // At a line's end, so the last one is not cut inside a character.
        let end = patch[..DIFF_MAX_BYTES].iter().rposition(|byte| *byte == b'\n').map_or(DIFF_MAX_BYTES, |at| at + 1);
        patch.truncate(end);
    }
    Ok(json!({ "patch": String::from_utf8_lossy(&patch), "truncated": truncated }))
}

// MARK: Actions

/// Does what a button asks; answers how a merge ended.
async fn act(app: &AppState, repo: &str, target: &Target) -> Result<Option<&'static str>> {
    let number = target.number.to_string();
    let args: Vec<&str> = match target.action.as_str() {
        "merge" => return merge(app, repo, target).await.map(Some),
        "ready" => vec!["pr", "ready", &number, "--repo", repo],
        "draft" => vec!["pr", "ready", &number, "--repo", repo, "--undo"],
        "close" => vec!["pr", "close", &number, "--repo", repo],
        "reopen" => vec!["pr", "reopen", &number, "--repo", repo],
        "approve" => vec!["pr", "review", &number, "--repo", repo, "--approve"],
        other => bail!("Unknown action: {other}"),
    };
    cli::run("gh", args, TIMEOUT).await?;
    Ok(None)
}

async fn merge(app: &AppState, repo: &str, target: &Target) -> Result<&'static str> {
    let method = target.merge_method.as_deref().unwrap_or("merge");
    if !matches!(method, "merge" | "squash" | "rebase") {
        bail!("Unknown merge method: {method}");
    }
    if capabilities(app, repo).await?[method] != true {
        bail!("The repository does not allow the {method} merge method.");
    }
    // A stack that cannot be read is not merged: merging one of it merges those under it too.
    stack(repo, target.number).await?;
    let endpoint = format!("repos/{repo}/pulls/{}/merge-async", target.number);
    let ask = json!({ "merge_method": method, "merge_action": "default" }).to_string();
    // A merge already under way answers 409 with its id, and one that cannot be 400 with why:
    // `gh` exits 1 for both and prints the answer.
    let submitted = cli::run_accepting("gh", ["api", "--method", "PUT", &endpoint, "--input", "-"], Some(ask.as_bytes()), TIMEOUT, &[1]).await?;
    let mut result: Value = serde_json::from_str(&submitted).unwrap_or(Value::Null);
    if result["status"] == "404" || result["message"] == "Not Found" {
        // A repository without the asynchronous merge: the plain one.
        let number = target.number.to_string();
        cli::run("gh", ["pr", "merge", &number, "--repo", repo, &format!("--{method}")], Duration::from_secs(60)).await?;
        return Ok("merged");
    }
    for _ in 0..=MERGE_POLL_LIMIT {
        match result["status"].as_str() {
            Some("merged") => return Ok("merged"),
            Some("enqueued") => return Ok("enqueued"),
            Some("pending") => {}
            _ => {
                let why = text(&result["details"]["message"]).or_else(|| text(&result["message"]));
                bail!("{}", why.unwrap_or("GitHub could not merge the pull request."));
            }
        }
        let id = text(&result["details"]["uuid"]).ok_or_else(|| anyhow!("GitHub returned a pending merge without an identifier."))?;
        let poll = format!("{endpoint}/{id}");
        tokio::time::sleep(Duration::from_secs(1)).await;
        result = serde_json::from_str(&cli::run("gh", ["api", &poll], TIMEOUT).await?)?;
    }
    bail!("GitHub's merge did not finish within five minutes.")
}

// MARK: Shapes

fn items(value: &Value) -> impl Iterator<Item = &Value> {
    value.as_array().into_iter().flatten()
}

fn text(value: &Value) -> Option<&str> {
    value.as_str().map(str::trim).filter(|text| !text.is_empty())
}

/// A check's time; `gh` writes a check that has not started as the year one.
fn time(value: &Value) -> Option<&str> {
    text(value).filter(|time| !time.starts_with("0001-"))
}

fn count(value: &Value) -> u64 {
    value.as_u64().unwrap_or(0)
}

fn labels(value: &Value) -> Vec<Value> {
    items(value)
        .filter_map(|label| Some(json!({ "name": text(&label["name"])?, "color": text(&label["color"]) })))
        .collect()
}

/// Synara's `PullRequestActor`, null for nobody. A picture only for a person's own login: a team's
/// name could be somebody else's, and an app (`app/dependabot`) has none by it.
fn actor(value: &Value) -> Value {
    let own = text(&value["login"]);
    let Some(login) = own.or_else(|| text(&value["slug"])) else { return Value::Null };
    json!({ "login": login, "name": text(&value["name"]), "avatarUrl": own.and_then(avatar), "url": text(&value["url"]) })
}

fn actors(value: &Value) -> Vec<Value> {
    items(value).map(actor).filter(|actor| !actor.is_null()).collect()
}

fn avatar(login: &str) -> Option<String> {
    let plain = login.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_');
    plain.then(|| format!("https://avatars.githubusercontent.com/{login}?size=64"))
}

fn commit_author(value: &Value) -> Option<Value> {
    let (login, name) = (text(&value["login"]), text(&value["name"]));
    if login.is_none() && name.is_none() {
        return None;
    }
    let picture = login.and_then(avatar);
    let url = picture.is_some().then(|| format!("https://github.com/{}", login.unwrap_or_default()));
    Some(json!({ "login": login, "name": name, "avatarUrl": picture, "url": url }))
}

fn state(pr: &Value) -> &'static str {
    if text(&pr["mergedAt"]).is_some() || pr["state"] == "MERGED" {
        "merged"
    } else if pr["state"] == "CLOSED" {
        "closed"
    } else {
        "open"
    }
}

fn mergeability(pr: &Value) -> &'static str {
    match pr["mergeable"].as_str() {
        Some("MERGEABLE") => "mergeable",
        Some("CONFLICTING") => "conflicting",
        _ => "unknown",
    }
}

/// Synara's `normalizeCheckStatus`: a commit status has a `state`, a check run a `status` and,
/// once done, a `conclusion`.
fn check_status(check: &Value) -> &'static str {
    if let Some(state) = text(&check["state"]) {
        return match state {
            "SUCCESS" => "success",
            "FAILURE" | "ERROR" => "failure",
            _ => "pending",
        };
    }
    if text(&check["status"]).is_some_and(|status| status != "COMPLETED") {
        return "pending";
    }
    match check["conclusion"].as_str() {
        Some("SUCCESS") => "success",
        Some("FAILURE" | "TIMED_OUT" | "ACTION_REQUIRED" | "STARTUP_FAILURE") => "failure",
        Some("SKIPPED") => "skipped",
        Some("CANCELLED") => "cancelled",
        Some("NEUTRAL" | "STALE") => "neutral",
        _ => "pending",
    }
}

#[cfg(test)]
mod tests {
    use std::{ffi::OsString, path::Path, sync::Arc};

    use super::*;

    async fn app_with_project(dir: &Path) -> (AppState, Project) {
        let app = AppState::new(crate::Database::open(dir).unwrap(), None);
        let mut fields = serde_json::Map::new();
        fields.insert("name".into(), json!("P"));
        fields.insert("repo".into(), json!("owner/repo"));
        fields.insert("workspace".into(), json!("/tmp/none"));
        let project = app.db.add_project(&fields).await.unwrap();
        (app, project)
    }

    fn line(args: &[OsString]) -> String {
        args.iter().map(|arg| arg.to_string_lossy()).collect::<Vec<_>>().join(" ")
    }

    fn asked(runner: &cli::ScriptedRunner) -> Vec<String> {
        runner.asked.lock().unwrap().iter().map(|asked| line(&asked.args)).collect()
    }

    fn target(project: &Project, more: Value) -> Value {
        let mut target = json!({ "projectId": project.id, "repository": project.repo, "number": 7 });
        target.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        target
    }

    /// The list is what the person opened, is assigned or is asked to review, and nobody else's.
    #[tokio::test]
    async fn the_list_is_only_what_involves_the_person() {
        let project = Project { id: "p".into(), repo: "owner/repo".into(), ..Default::default() };
        let pr = |number: u64, more: Value| {
            let mut pr = json!({ "number": number, "author": { "login": "ann" }, "category": "other", "awaitingMyReview": false, "assignees": [] });
            pr.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
            pr
        };
        let involved = |pr: Value, me: Option<&str>| entry(&pr, &project, me, false).unwrap()["viewerInvolvement"]["involved"] == true;
        assert!(involved(pr(1, json!({ "author": { "login": "Me" } })), Some("me")));
        assert!(involved(pr(2, json!({ "assignees": [{ "login": "me" }] })), Some("me")));
        assert!(involved(pr(3, json!({ "awaitingMyReview": true })), None));
        assert!(involved(pr(4, json!({ "category": "mine" })), None), "known when the snapshot was taken");
        assert!(involved(pr(3, json!({ "assignedToMe": true })), None));
        assert!(!involved(pr(5, json!({ "assignees": [{ "login": "bob" }] })), Some("me")));
        let own = entry(&pr(8, json!({ "author": { "login": "me" }, "assignees": [{ "login": "me" }, { "login": "bob" }] })), &project, Some("me"), false).unwrap();
        assert_eq!(own["viewerInvolvement"], json!({ "authored": true, "assigned": false, "involved": true }), "their own is not also assigned");
        assert_eq!(own["assignees"].as_array().unwrap().len(), 1, "nor read as such from its names");

        let dir = tempfile::tempdir().unwrap();
        let (app, project) = app_with_project(dir.path()).await;
        let prs = vec![pr(4, json!({ "category": "mine" })), pr(5, json!({})), pr(6, json!({ "awaitingMyReview": true }))];
        app.db.set_pr_snapshot(&project.id, &PrSnapshot::taken(prs, None)).await.unwrap();
        // Pinned or not: a pin puts a pull request first, it does not make it theirs.
        app.db.set_pr_pinned(&project.id, 5, true).await.unwrap();
        let runner = Arc::new(cli::ScriptedRunner::new());
        let list = cli::scoped(runner, answer(&app, "githubInbox.list", json!({ "state": "open" }))).await.unwrap();
        let numbers: Vec<_> = items(&list["items"]).map(|item| item["number"].as_u64().unwrap()).collect();
        assert_eq!(numbers, [4, 6]);
    }

    /// The list comes from the snapshot, in Synara's shape, and a plain read asks `gh` for nothing.
    #[tokio::test]
    async fn the_list_is_the_snapshot_and_costs_no_gh_call() {
        let dir = tempfile::tempdir().unwrap();
        let (app, project) = app_with_project(dir.path()).await;
        let pr = json!({ "number": 7, "title": "Fix it", "url": "https://github.com/owner/repo/pull/7", "state": "OPEN",
            "author": { "login": "ann" }, "headRefName": "fix", "baseRefName": "main", "isDraft": false,
            "createdAt": "2026-12-01T10:00:00Z", "updatedAt": "2026-12-02T10:00:00Z", "additions": 3, "deletions": 1,
            "mergeable": "CONFLICTING", "reviewDecision": "", "awaitingMyReview": true, "commentCount": 2,
            "labels": [{ "name": "bug", "color": "ff0000" }], "assignees": [{ "login": "bob", "name": "Bob" }] });
        app.db.set_pr_snapshot(&project.id, &PrSnapshot::taken(vec![pr], None)).await.unwrap();
        app.db.set_pr_pinned(&project.id, 7, true).await.unwrap();
        let runner = Arc::new(cli::ScriptedRunner::new());
        let list = cli::scoped(runner.clone(), answer(&app, "githubInbox.list", json!({ "state": "open" }))).await.unwrap();
        assert!(asked(&runner).is_empty());
        let item = &list["items"][0];
        assert_eq!(item["kind"], "pullRequest");
        assert_eq!(item["mergeability"], "conflicting");
        assert_eq!(item["reviewDecision"], Value::Null);
        assert_eq!(item["viewerReviewRequested"], true);
        assert_eq!(item["viewerInvolvement"]["assigned"], true, "a review asked for is theirs to do");
        assert_eq!(item["isPinned"], true);
        assert_eq!(item["commentCount"], 2);
        assert_eq!(item["author"]["avatarUrl"], "https://avatars.githubusercontent.com/ann?size=64");
        assert_eq!(item["assignees"][0]["login"], "bob");
        assert_eq!(list["reviewRequestedCount"], 1);
        // Closed ones nobody has asked for yet are not fetched for a read that is no look.
        let closed = cli::scoped(runner.clone(), answer(&app, "githubInbox.list", json!({ "state": "closed" }))).await.unwrap();
        assert_eq!(closed["items"], json!([]));
        assert_eq!(closed["errors"].as_array().unwrap().len(), 1, "never fetched is not empty");
        assert!(asked(&runner).is_empty());
    }

    /// One pull request, from `gh`'s answers: checks and comments in Synara's words, in order, with
    /// what could not be read marked as such rather than failing the page.
    #[tokio::test]
    async fn a_detail_is_put_together_from_ghs_answers() {
        let dir = tempfile::tempdir().unwrap();
        let (app, project) = app_with_project(dir.path()).await;
        let runner = Arc::new(cli::ScriptedRunner::new().on("gh", |args| {
            let line = line(args);
            if line.starts_with("pr view 7 --repo owner/repo") {
                Some(Ok(json!({ "number": 7, "title": "Fix it", "body": "Why", "url": "https://github.com/owner/repo/pull/7",
                    "author": { "login": "ann" }, "state": "OPEN", "headRefName": "fix", "baseRefName": "main",
                    "createdAt": "2026-12-01T10:00:00Z", "updatedAt": "2026-12-02T10:00:00Z", "mergeable": "MERGEABLE",
                    "reviewRequests": [{ "slug": "team", "name": "Team" }],
                    "reviews": [{ "id": "R", "author": { "login": "bob" }, "state": "APPROVED", "body": "", "submittedAt": "2026-12-01T12:00:00Z" }],
                    "comments": [{ "id": "C", "author": { "login": "ann" }, "body": "hi", "createdAt": "2026-12-01T11:00:00Z" }],
                    "statusCheckRollup": [
                        { "name": "build", "status": "COMPLETED", "conclusion": "TIMED_OUT", "detailsUrl": "https://ci" },
                        { "name": "test", "status": "IN_PROGRESS", "conclusion": "", "completedAt": "0001-01-01T00:00:00Z" },
                        { "context": "lint", "state": "SUCCESS", "targetUrl": "https://lint" }],
                    "commits": [{ "oid": "abc", "messageHeadline": "Fix", "messageBody": "", "committedDate": "2026-12-01T09:00:00Z",
                        "authors": [{ "login": "", "name": "Ann" }, { "login": "", "name": "" }] }] }).to_string().into_bytes()))
            } else if line.starts_with("repo view") {
                Some(Ok(br#"{"mergeCommitAllowed":false,"squashMergeAllowed":true,"rebaseMergeAllowed":false,"deleteBranchOnMerge":true}"#.to_vec()))
            } else if line.contains("reviewThreads") {
                Some(Ok(json!({ "data": { "repository": { "pullRequest": { "reviewThreads": { "pageInfo": { "hasNextPage": false }, "nodes": [
                    { "isResolved": true, "comments": { "nodes": [{ "id": "old" }] } },
                    { "isResolved": false, "comments": { "nodes": [{ "id": "T", "body": "why?", "path": "a.rs",
                        "createdAt": "2026-12-01T10:30:00Z", "author": { "login": "bob" } }] } }] } } } } }).to_string().into_bytes()))
            } else {
                Some(Err("the stack cannot be read".into()))
            }
        }));
        let detail = cli::scoped(runner, answer(&app, "pullRequests.detail", target(&project, json!({})))).await.unwrap();
        let checks: Vec<_> = items(&detail["checks"]).map(|c| (c["name"].as_str().unwrap(), c["status"].as_str().unwrap())).collect();
        assert_eq!(checks, [("build", "failure"), ("test", "pending"), ("lint", "success")]);
        assert_eq!(detail["checks"][1]["completedAt"], Value::Null);
        let kinds: Vec<_> = items(&detail["comments"]).map(|c| c["kind"].as_str().unwrap()).collect();
        assert_eq!(kinds, ["review-comment", "issue-comment", "review"]);
        assert_eq!(items(&detail["reviewers"]).map(|r| r["login"].as_str().unwrap()).collect::<Vec<_>>(), ["team", "bob"]);
        assert_eq!(detail["reviewers"][0]["avatarUrl"], Value::Null);
        assert_eq!(detail["commits"][0]["authors"].as_array().unwrap().len(), 1);
        assert_eq!(detail["mergeCapabilities"], json!({ "merge": false, "squash": true, "rebase": false, "deleteBranchOnMerge": true }));
        assert_eq!((&detail["stack"], &detail["stackMetadataIncomplete"]), (&Value::Null, &json!(true)));
        assert_eq!(detail["commentsIncomplete"], false);
    }

    /// One pull request of a repository two projects share is one entry, counted once.
    #[tokio::test]
    async fn projects_on_one_repository_share_an_entry() {
        let dir = tempfile::tempdir().unwrap();
        let (app, first) = app_with_project(dir.path()).await;
        let mut fields = serde_json::Map::new();
        fields.insert("name".into(), json!("Q"));
        fields.insert("repo".into(), json!("Owner/Repo"));
        fields.insert("workspace".into(), json!("/tmp/other"));
        let second = app.db.add_project(&fields).await.unwrap();
        for project in [&first, &second] {
            let pr = json!({ "number": 7, "title": "t", "url": "u", "state": "OPEN", "awaitingMyReview": true });
            app.db.set_pr_snapshot(&project.id, &PrSnapshot::taken(vec![pr], None)).await.unwrap();
        }
        let runner = Arc::new(cli::ScriptedRunner::new());
        let list = cli::scoped(runner, answer(&app, "githubInbox.list", json!({ "state": "open" }))).await.unwrap();
        assert_eq!(list["items"].as_array().unwrap().len(), 1);
        assert_eq!(list["items"][0]["projectContexts"].as_array().unwrap().len(), 2);
        assert_eq!(list["reviewRequestedCount"], 1);
    }

    /// Nothing is asked of, or done to, a repository that is not the project's.
    #[tokio::test]
    async fn only_the_projects_own_repository_is_touched() {
        let dir = tempfile::tempdir().unwrap();
        let (app, project) = app_with_project(dir.path()).await;
        let runner = Arc::new(cli::ScriptedRunner::new());
        let params = json!({ "projectId": project.id, "repository": "someone/else", "number": 7, "action": "merge", "mergeMethod": "squash" });
        assert!(cli::scoped(runner.clone(), answer(&app, "pullRequests.action", params)).await.is_err());
        assert!(asked(&runner).is_empty());
    }

    fn mergeable(answer: &'static str) -> Arc<cli::ScriptedRunner> {
        Arc::new(cli::ScriptedRunner::new().on("gh", move |args| {
            let line = line(args);
            Some(if line.starts_with("repo view") {
                Ok(br#"{"mergeCommitAllowed":false,"squashMergeAllowed":true}"#.to_vec())
            } else if line.contains("stackEntry") {
                Ok(br#"{"data":{"repository":{"pullRequest":{"stackEntry":null,"stack":null}}}}"#.to_vec())
            } else if line.contains("merge-async") {
                Ok(answer.as_bytes().to_vec())
            } else if line.starts_with("pr merge") {
                Ok(Vec::new())
            } else {
                Err("not asked for here".into())
            })
        }))
    }

    async fn merged_with(answer: &'static str, method: &str) -> (Result<&'static str>, Vec<String>) {
        let dir = tempfile::tempdir().unwrap();
        let (app, project) = app_with_project(dir.path()).await;
        let runner = mergeable(answer);
        let params = serde_json::from_value(target(&project, json!({ "action": "merge", "mergeMethod": method }))).unwrap();
        let outcome = cli::scoped(runner.clone(), merge(&app, &project.repo, &params)).await;
        (outcome, asked(&runner))
    }

    #[tokio::test]
    async fn a_merge_says_how_it_ended() {
        assert_eq!(merged_with(r#"{"status":"merged"}"#, "squash").await.0.unwrap(), "merged");
        assert_eq!(merged_with(r#"{"status":"enqueued"}"#, "squash").await.0.unwrap(), "enqueued");
        let refused = merged_with(r#"{"status":"failed","details":{"message":"Not up to date"}}"#, "squash").await.0;
        assert_eq!(refused.unwrap_err().to_string(), "Not up to date");
    }

    /// A repository without the asynchronous merge is merged the plain way, by the method asked for.
    #[tokio::test]
    async fn a_merge_falls_back_to_the_plain_one() {
        let (outcome, asked) = merged_with(r#"{"message":"Not Found","status":"404"}"#, "squash").await;
        assert_eq!(outcome.unwrap(), "merged");
        assert_eq!(asked.last().unwrap(), "pr merge 7 --repo owner/repo --squash");
    }

    #[tokio::test]
    async fn a_method_the_repository_does_not_allow_is_not_tried() {
        let (outcome, asked) = merged_with("{}", "merge").await;
        assert!(outcome.is_err());
        assert!(asked.iter().all(|line| line.starts_with("repo view")), "{asked:?}");
    }

    /// The changes are the pull request's as a whole, not a patch for each of its commits.
    #[tokio::test]
    async fn a_diff_is_the_whole_change() {
        let runner = Arc::new(cli::ScriptedRunner::new().on("gh", |_| Some(Ok(b"diff --git a/a b/a\n".to_vec()))));
        let answer = cli::scoped(runner.clone(), diff("owner/repo", 7)).await.unwrap();
        assert_eq!(answer, json!({ "patch": "diff --git a/a b/a\n", "truncated": false }));
        assert_eq!(asked(&runner), ["pr diff 7 --repo owner/repo --color never"]);
    }

    /// What a person writes goes over stdin, where no process listing shows it.
    #[tokio::test]
    async fn a_comment_is_not_in_the_arguments() {
        let dir = tempfile::tempdir().unwrap();
        let (app, project) = app_with_project(dir.path()).await;
        let runner = Arc::new(cli::ScriptedRunner::new().on("gh", |args| line(args).starts_with("pr comment").then(|| Ok(Vec::new()))));
        let params = target(&project, json!({ "body": " Looks good \n" }));
        cli::scoped(runner.clone(), answer(&app, "pullRequests.comment", params)).await.unwrap();
        let asked = runner.asked.lock().unwrap();
        assert_eq!(line(&asked[0].args), "pr comment 7 --repo owner/repo --body-file -");
        assert_eq!(asked[0].input.as_deref(), Some(b"Looks good".as_slice()));
    }

    /// A stack that does not add up is an error: merging one of it merges those under it.
    #[tokio::test]
    async fn a_partial_stack_is_refused() {
        let entry = |position: u64, number: u64| json!({ "position": position, "pullRequest": { "number": number, "title": "t", "url": "u",
            "headRefName": "h", "baseRefName": "b", "state": "OPEN", "mergeable": "MERGEABLE" } });
        let answer = |size: u64| json!({ "data": { "repository": { "pullRequest": { "stackEntry": { "position": 2 },
            "stack": { "number": 1, "size": size, "baseRefName": "main", "entries": { "nodes": [entry(2, 7), entry(1, 6)] } } } } } }).to_string();
        for (size, whole) in [(2, true), (3, false)] {
            let answer = answer(size);
            let runner = Arc::new(cli::ScriptedRunner::new().on("gh", move |_| Some(Ok(answer.clone().into_bytes()))));
            let stack = cli::scoped(runner, stack("owner/repo", 7)).await;
            assert_eq!(stack.is_ok(), whole);
            if let Ok(stack) = stack {
                assert_eq!(stack["entries"][0]["number"], 6);
            }
        }
    }
}
