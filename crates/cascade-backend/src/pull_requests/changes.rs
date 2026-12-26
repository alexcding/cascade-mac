//! What the Changes tab of an open pull request asks for: GitHub's "Files changed" page, read and written through `gh`. The
//! app draws it (`crates/cascade-chat-view/src/review.rs`) and sends each method with the pull request it has open.
//!
//! - `pullRequests.changes`: the patch, of the whole pull request or of a range of its commits, with its files, commits and
//!   review threads.
//! - `pullRequests.contents`: files as the pull request leaves them, for the lines around a change, and `pullRequests.blob`,
//!   one picture.
//! - `pullRequests.upload`: a picture or a video put in a comment, which answers with its address.
//! - `pullRequests.write`: one thing done to it. It answers with the threads as they are after.
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde::Deserialize;
use serde_json::{json, Value};

use super::{items, text, TIMEOUT};
use crate::cli;

/// Pages of 100 read of a pull request's files, and of its threads.
pub(super) const PAGE_LIMIT: usize = 10;
/// Synara's `PULL_REQUEST_DIFF_MAX_BYTES`.
const DIFF_MAX_BYTES: usize = 8 * 1024 * 1024;
const CONTENTS_LIMIT: usize = 60;
const BLOB_MAX_BYTES: usize = 10 * 1024 * 1024;

/// What is told of anything somebody wrote.
pub(super) const SAID: &str = "id databaseId url body createdAt lastEditedAt isMinimized minimizedReason viewerDidAuthor viewerCanUpdate viewerCanDelete viewerCanMinimize viewerCanReact authorAssociation author{__typename login avatarUrl(size:64) ... on User{databaseId}} reactionGroups{content viewerHasReacted reactors(first:10){totalCount nodes{... on User{login}}}}";
/// The reactions of comments in threads, read apart (`reacted`).
const REACTED: &str = "query($ids:[ID!]!){nodes(ids:$ids){... on PullRequestReviewComment{id reactionGroups{content viewerHasReacted reactors(first:10){totalCount nodes{... on User{login}}}}}}}";
/// What is left of the hour's allowance.
pub(super) const LEFT: &str = "rateLimit{remaining limit resetAt}";
const THREAD: &str = "id isResolved isOutdated path line startLine diffSide startDiffSide subjectType viewerCanReply viewerCanResolve viewerCanUnresolve resolvedBy{login} top:comments(first:1){nodes{diffHunk pullRequestReview{id}}}";
const FILES: &str = "files(first:100,after:$after){nodes{path changeType viewerViewedState} pageInfo{hasNextPage endCursor}}";
const HEAD: &str = "id url state headRefName baseRefName baseRefOid headRefOid isCrossRepository maintainerCanModify headRepository{nameWithOwner} author{login} viewerLatestReview{state commit{oid}} commits(last:100){totalCount nodes{commit{oid abbreviatedOid messageHeadline committedDate author{name user{login}} parents(first:1){nodes{oid}}}}}";

/// The review not sent yet and a page of threads. GitHub prices a query by all it could answer, so who reacted is not asked
/// for here: for each of 100 comments in each of 100 threads that alone is 100 points of the hour's 5,000.
fn conversation() -> String {
    let said = SAID.split(" reactionGroups{").next().unwrap_or(SAID);
    format!("reviews(states:PENDING,first:5){{nodes{{id viewerDidAuthor comments{{totalCount}}}}}} reviewThreads(first:100,after:$threads){{nodes{{{THREAD} comments(first:100){{nodes{{{said} reactionGroups{{content createdAt viewerHasReacted}} pullRequestReview{{state}}}}}}}} pageInfo{{hasNextPage endCursor}}}}")
}

/// Over stdin: argv is visible in process listings.
pub(super) async fn ask(query: &str, variables: Value) -> Result<Value> {
    let body = json!({ "query": query, "variables": variables }).to_string();
    let answer = cli::run_with_input("gh", ["api", "graphql", "--input", "-"], body.as_bytes(), TIMEOUT, None).await;
    let answer = match answer {
        Ok(answer) => answer,
        Err(error) => {
            let told = error.to_string();
            if let Some(scope) = scope(&told) {
                bail!("GitHub's CLI has not been given leave to do this. Run `gh auth refresh -s {scope}` in a terminal, then try again.");
            }
            return Err(if told.to_ascii_lowercase().contains("rate limit") { let words = limited(&told).await; error.context(words) } else { error });
        }
    };
    let answer: Value = serde_json::from_str(&answer)?;
    if let Some(error) = items(&answer["errors"]).find_map(|error| text(&error["message"])) {
        bail!("GitHub: {error}");
    }
    Ok(answer["data"].clone())
}

/// What a spent allowance is told as: with the time it starts again, which GitHub charges nothing to be asked.
async fn limited(error: &str) -> String {
    if error.to_ascii_lowercase().contains("secondary") {
        return "GitHub's rate limit: too much was asked of it at once. Try again in a few minutes.".into();
    }
    let reset = cli::run("gh", ["api", "rate_limit", "--jq", ".resources.graphql.reset"], TIMEOUT).await.ok();
    let reset = reset.and_then(|at| chrono::DateTime::from_timestamp(at.trim().parse().ok()?, 0));
    match reset {
        Some(at) => format!("GitHub's rate limit for `gh` is used up until {}.", at.with_timezone(&chrono::Local).format("%H:%M")),
        None => "GitHub's rate limit for `gh` is used up. It starts again within the hour.".into(),
    }
}

/// How many seconds nothing should be read again by itself, from an answer's `LEFT`: under a fifth of the hour's allowance
/// is kept for what a person asks for, as the sync engine keeps it (`poller.rs` `Budget`).
pub(super) fn rest_of(left: &Value) -> Option<i64> {
    let (remaining, limit) = (left["remaining"].as_u64()?, left["limit"].as_u64()?);
    let reset = chrono::DateTime::parse_from_rfc3339(left["resetAt"].as_str()?).ok()?;
    let wait = (reset.with_timezone(&chrono::Utc) - chrono::Utc::now()).num_seconds();
    (remaining * 5 < limit && wait > 0).then_some(wait)
}

/// The scope a sign-in lacks, as GitHub names it when it refuses.
fn scope(error: &str) -> Option<&str> {
    let scope = error.split("requires one of the following scopes: ['").nth(1)?.split('\'').next()?;
    (!scope.is_empty() && scope.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b':' | b'_'))).then_some(scope)
}

pub(super) async fn rest(method: &str, path: &str, body: Value) -> Result<Value> {
    let answer = cli::run_with_input("gh", ["api", "--method", method, path, "--input", "-"], body.to_string().as_bytes(), TIMEOUT, None).await?;
    Ok(serde_json::from_str(&answer).unwrap_or(Value::Null))
}

pub(super) fn place(repo: &str, number: u64) -> Result<Value> {
    let (owner, name) = repo.split_once('/').ok_or_else(|| anyhow!("invalid repo {repo:?}"))?;
    Ok(json!({ "owner": owner, "repo": name, "number": number }))
}
pub(super) fn with(mut place: Value, more: Value) -> Value {
    if let (Some(place), Value::Object(more)) = (place.as_object_mut(), more) {
        place.extend(more);
    }
    place
}

/// A commit's name, as the app was told it: nothing else goes into an address.
pub(super) fn oid(value: Option<&str>) -> Result<Option<&str>> {
    match value {
        Some(oid) if oid.len() >= 7 && oid.len() <= 64 && oid.bytes().all(|b| b.is_ascii_hexdigit()) => Ok(Some(oid)),
        None => Ok(None),
        _ => bail!("That is no commit."),
    }
}

/// A path as one part of an address after another.
fn encoded(path: &str) -> String {
    let mut out = String::with_capacity(path.len());
    for byte in path.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' | b'/' => out.push(byte as char),
            _ => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Range {
    /// The commit before the first one shown, none for the pull request's base.
    base: Option<String>,
    head: Option<String>,
}

pub(super) async fn changes(repo: &str, number: u64, params: Value) -> Result<Value> {
    let range: Range = serde_json::from_value(params)?;
    let (patch, read) = tokio::join!(patch(repo, number, &range), read(repo, number));
    let (patch, truncated) = patch?;
    let mut read = read?;
    read["patch"] = json!(patch);
    read["truncated"] = json!(truncated);
    Ok(read)
}

async fn patch(repo: &str, number: u64, range: &Range) -> Result<(String, bool)> {
    let (base, head) = (oid(range.base.as_deref())?, oid(range.head.as_deref())?);
    let of_all = number.to_string();
    let Some(head) = head else {
        // Not `--patch`: that is a patch per commit, which lists a file once for each commit
        // that touched it and counts lines since rewritten.
        return printed(&["pr", "diff", &of_all, "--repo", repo, "--color", "never"]).await;
    };
    let base = match base {
        Some(base) => base.to_owned(),
        None => {
            // From where the branch began, wherever its base has gone since.
            let answer = ask("query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){baseRefOid}}}", place(repo, number)?).await?;
            oid(answer["repository"]["pullRequest"]["baseRefOid"].as_str())?.context("The pull request has no base.")?.to_owned()
        }
    };
    let path = format!("repos/{repo}/compare/{base}...{head}");
    printed(&["api", &path, "-H", "Accept: application/vnd.github.diff"]).await
}

/// The patch a command prints, and whether it was cut for being too long.
async fn printed(args: &[&str]) -> Result<(String, bool)> {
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
    Ok((String::from_utf8_lossy(&patch).into_owned(), truncated))
}

/// Everything about the changes but their lines.
async fn read(repo: &str, number: u64) -> Result<Value> {
    let query = format!("query($owner:String!,$repo:String!,$number:Int!,$after:String,$threads:String){{viewer{{login avatarUrl(size:64)}} repository(owner:$owner,name:$repo){{viewerPermission pullRequest(number:$number){{{HEAD} {FILES} {}}}}} {LEFT}}}", conversation());
    let answer = ask(&query, place(repo, number)?).await?;
    let mut pull = answer["repository"]["pullRequest"].clone();
    if pull.is_null() {
        bail!("GitHub has no such pull request.");
    }
    let mut files = pull["files"]["nodes"].as_array().cloned().unwrap_or_default();
    let mut page = pull["files"]["pageInfo"].clone();
    for _ in 1..PAGE_LIMIT {
        if page["hasNextPage"] != true {
            break;
        }
        let query = format!("query($owner:String!,$repo:String!,$number:Int!,$after:String){{repository(owner:$owner,name:$repo){{pullRequest(number:$number){{{FILES}}}}}}}");
        let more = ask(&query, with(place(repo, number)?, json!({ "after": page["endCursor"] }))).await?;
        let more = &more["repository"]["pullRequest"]["files"];
        files.extend(items(&more["nodes"]).cloned());
        page = more["pageInfo"].clone();
    }
    let said = conversation_of(repo, number, &pull).await?;
    pull["files"] = json!(files);
    pull["commits"] = json!(items(&pull["commits"]["nodes"]).map(|node| node["commit"].clone()).collect::<Vec<_>>());
    if let Some(pull) = pull.as_object_mut() {
        pull.remove("reviews");
        pull.remove("reviewThreads");
    }
    let mut out = json!({ "pull": pull, "rest": rest_of(&answer["rateLimit"]), "viewer": answer["viewer"], "canWrite": matches!(answer["repository"]["viewerPermission"].as_str(), Some("ADMIN" | "MAINTAIN" | "WRITE")) });
    if let (Some(out), Value::Object(said)) = (out.as_object_mut(), said) {
        out.extend(said);
    }
    Ok(out)
}

/// The person's review that is not submitted yet.
fn pending_of(pull: &Value) -> Option<Value> {
    let review = items(&pull["reviews"]["nodes"]).find(|review| review["viewerDidAuthor"] == true)?;
    Some(json!({ "id": review["id"], "count": review["comments"]["totalCount"] }))
}

/// The threads and the person's own review not sent yet, from an answer that has their first page.
pub(super) async fn conversation_of(repo: &str, number: u64, pull: &Value) -> Result<Value> {
    let pending = pending_of(pull);
    let mut threads = pull["reviewThreads"]["nodes"].as_array().cloned().unwrap_or_default();
    let mut page = pull["reviewThreads"]["pageInfo"].clone();
    for _ in 1..PAGE_LIMIT {
        if page["hasNextPage"] != true {
            break;
        }
        let more = conversation_page(repo, number, &page["endCursor"]).await?;
        threads.extend(items(&more["reviewThreads"]["nodes"]).cloned());
        page = more["reviewThreads"]["pageInfo"].clone();
    }
    for thread in &mut threads {
        thread["comments"] = thread["comments"]["nodes"].take();
        // The lines it was begun on, and the review it was begun in.
        if let Some(top) = thread.as_object_mut().and_then(|thread| thread.remove("top")) {
            thread["diffHunk"] = top["nodes"][0]["diffHunk"].clone();
            thread["review"] = top["nodes"][0]["pullRequestReview"]["id"].clone();
        }
    }
    reacted(&mut threads).await?;
    Ok(json!({ "threads": threads, "pending": pending }))
}

/// Fills in who reacted, for the comments somebody did react to: one point for each hundred of them.
async fn reacted(threads: &mut [Value]) -> Result<()> {
    let mut comments: Vec<&mut Value> = threads.iter_mut().filter_map(|thread| thread["comments"].as_array_mut()).flatten()
        .filter(|comment| items(&comment["reactionGroups"]).any(|group| !group["createdAt"].is_null())).collect();
    for some in comments.chunks_mut(100) {
        let ids: Vec<Value> = some.iter().map(|comment| comment["id"].clone()).collect();
        let answer = ask(REACTED, json!({ "ids": ids })).await?;
        for comment in some {
            if let Some(read) = items(&answer["nodes"]).find(|read| read["id"] == comment["id"]) {
                comment["reactionGroups"] = read["reactionGroups"].clone();
            }
        }
    }
    Ok(())
}

pub(super) async fn conversation_page(repo: &str, number: u64, after: &Value) -> Result<Value> {
    let query = format!("query($owner:String!,$repo:String!,$number:Int!,$threads:String){{repository(owner:$owner,name:$repo){{pullRequest(number:$number){{{}}}}}}}", conversation());
    let answer = ask(&query, with(place(repo, number)?, json!({ "threads": after }))).await?;
    Ok(answer["repository"]["pullRequest"].clone())
}

// MARK: Files

#[derive(Deserialize)]
struct Contents {
    head: String,
    paths: Vec<String>,
}

/// Files' text at a commit, by path; one that is no text, is gone or is too large for GitHub to give is left out.
pub(super) async fn contents(repo: &str, params: Value) -> Result<Value> {
    let asked: Contents = serde_json::from_value(params)?;
    let head = oid(Some(&asked.head))?.unwrap_or_default();
    let paths: Vec<_> = asked.paths.iter().take(CONTENTS_LIMIT).collect();
    if paths.is_empty() {
        return Ok(json!({ "files": {} }));
    }
    let (owner, name) = repo.split_once('/').ok_or_else(|| anyhow!("invalid repo {repo:?}"))?;
    let mut variables = json!({ "owner": owner, "repo": name });
    let (mut names, mut fields) = (String::new(), String::new());
    for (at, path) in paths.iter().enumerate() {
        names.push_str(&format!(",$p{at}:String!"));
        fields.push_str(&format!(" f{at}:object(expression:$p{at}){{... on Blob{{text isTruncated isBinary}}}}"));
        variables[format!("p{at}")] = json!(format!("{head}:{path}"));
    }
    let query = format!("query($owner:String!,$repo:String!{names}){{repository(owner:$owner,name:$repo){{{fields}}}}}");
    let answer = ask(&query, variables).await?;
    let mut files = serde_json::Map::new();
    for (at, path) in paths.iter().enumerate() {
        let blob = &answer["repository"][format!("f{at}")];
        if let (Some(text), false) = (blob["text"].as_str(), blob["isTruncated"] == true || blob["isBinary"] == true) {
            files.insert((*path).clone(), json!(text));
        }
    }
    Ok(json!({ "files": files }))
}

#[derive(Deserialize)]
struct Blob {
    head: String,
    path: String,
}

/// A picture among the changes.
pub(super) async fn blob(repo: &str, params: Value) -> Result<Value> {
    let asked: Blob = serde_json::from_value(params)?;
    let head = oid(Some(&asked.head))?.unwrap_or_default();
    let path = format!("repos/{repo}/contents/{}?ref={head}", encoded(&asked.path));
    // Not its raw form: `gh` reads that as text, and fails on a picture's bytes.
    let read = async |path: String| -> Result<Value> {
        let out = cli::run_raw("gh", ["api", path.as_str()], Duration::from_secs(60), None, &[]).await?;
        serde_json::from_slice(&out).context("GitHub's answer could not be read")
    };
    let mut file = read(path).await?;
    if file["size"].as_u64().is_none_or(|size| size as usize > BLOB_MAX_BYTES) {
        bail!("This file is too large to show.");
    }
    // Over a megabyte the contents are left out, and the blob has them.
    if file["encoding"] != "base64" {
        let sha = oid(file["sha"].as_str())?.context("GitHub has no such file")?;
        file = read(format!("repos/{repo}/git/blobs/{sha}")).await?;
    }
    Ok(json!({ "base64": text(&file["content"]).unwrap_or("").replace('\n', "") }))
}

/// What GitHub takes in a comment, by a name's ending.
const UPLOADS: [(&str, &str); 9] = [("png", "image/png"), ("jpg", "image/jpeg"), ("jpeg", "image/jpeg"), ("gif", "image/gif"), ("webp", "image/webp"), ("svg", "image/svg+xml"),
    ("mp4", "video/mp4"), ("mov", "video/quicktime"), ("webm", "video/webm")];

#[derive(Deserialize)]
struct Upload {
    path: std::path::PathBuf,
    name: String,
}

/// Uploads a file to be shown in a comment, as `gh pr comment --attach` does and with the same sign-in, but with nothing said
/// yet: its address goes into what is being written. Only those who may push to the repository can.
pub(super) async fn upload(repo: &str, params: Value) -> Result<Value> {
    let Upload { path, name } = serde_json::from_value(params)?;
    let ending = name.rsplit_once('.').map(|(_, ending)| ending.to_ascii_lowercase()).unwrap_or_default();
    let Some((_, kind)) = UPLOADS.iter().find(|(known, _)| *known == ending) else {
        bail!("{name} cannot be added: GitHub takes PNG, JPEG, GIF, WebP and SVG pictures, and MP4, MOV and WebM videos.");
    };
    let (most, what) = if kind.starts_with("video/") { (100, "videos") } else { (10, "pictures") };
    let file = std::fs::metadata(&path).ok().filter(|file| path.is_absolute() && file.is_file()).with_context(|| format!("{name} could not be read."))?;
    if file.len() > most * 1024 * 1024 {
        bail!("{name} is too large: GitHub takes {what} of up to {most} MB.");
    }
    let id = cli::run("gh", ["api", &format!("repos/{repo}"), "--jq", ".id"], TIMEOUT).await?;
    let to = url::Url::parse_with_params("https://uploads.github.com/user-attachments/assets", [("name", name.as_str()), ("content_type", kind), ("repository_id", id.trim())])?;
    // From the file, not over stdin: GitHub wants its length first.
    let args = ["api", to.as_str(), "-X", "POST", "-H", "Content-Type: application/octet-stream", "--input", path.to_str().with_context(|| format!("{name} could not be read."))?];
    let said = cli::run("gh", args, Duration::from_secs(300)).await.map_err(|error| {
        // It says that there is no such thing to those who may not write.
        if error.to_string().contains("HTTP 404") { anyhow!("Adding files needs write access to this repository.") } else { error }
    })?;
    let said: Value = serde_json::from_str(&said).context("GitHub's answer could not be read")?;
    let at = text(&said["url"]).filter(|at| at.starts_with("https://github.com/")).with_context(|| format!("{name} was not taken by GitHub."))?;
    Ok(json!({ "url": at }))
}

// MARK: Writing

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase", rename_all_fields = "camelCase")]
enum Write {
    /// A comment on lines, or on a whole file with no `line`: at once, or in a review sent later (`review`).
    Comment {
        pull: String,
        head: String,
        path: String,
        body: String,
        line: Option<u64>,
        side: Option<String>,
        start_line: Option<u64>,
        start_side: Option<String>,
        review: bool,
    },
    /// An answer in a thread. In a review not sent yet, `review` names it, and the answer goes with it.
    Reply { thread: String, comment: u64, body: String, review: Option<String> },
    /// The first answer of a new review.
    StartReply { pull: String, thread: String, body: String },
    Edit { comment: String, body: String },
    Delete { comment: String },
    React { comment: String, content: String, on: bool },
    Resolve { thread: String, on: bool },
    Hide { comment: String, reason: Option<String> },
    Viewed { pull: String, path: String, on: bool },
    Submit { pull: String, review: Option<String>, head: String, event: String, body: String },
    Discard { review: String },
    Apply { pull: String, head: String, repository: String, branch: String, headline: String, message: String, suggestions: Vec<Suggestion> },
}

/// Lines of a file taken for others, as a comment suggests.
#[derive(Deserialize, Clone)]
struct Suggestion {
    path: String,
    start: usize,
    end: usize,
    lines: Vec<String>,
}

pub(super) fn said(body: &str) -> Result<&str> {
    if body.trim().is_empty() {
        bail!("Comment cannot be empty");
    }
    Ok(body)
}
fn side(value: Option<&str>) -> &'static str {
    if value == Some("LEFT") { "LEFT" } else { "RIGHT" }
}

pub(super) async fn write(repo: &str, number: u64, params: Value) -> Result<Value> {
    match serde_json::from_value(params)? {
        Write::Comment { pull, head, path, body, line, side: at, start_line, start_side, review } => {
            let body = said(&body)?;
            let first = start_line.filter(|start| Some(*start) != line || side(start_side.as_deref()) != side(at.as_deref()));
            if review {
                let mut input = json!({ "pullRequestId": pull, "path": path, "body": body, "subjectType": if line.is_some() { "LINE" } else { "FILE" } });
                if let Some(line) = line {
                    input = with(input, json!({ "line": line, "side": side(at.as_deref()) }));
                }
                if let (Some(first), Some(_)) = (first, line) {
                    input = with(input, json!({ "startLine": first, "startSide": side(start_side.as_deref()) }));
                }
                // For lines that are not in the diff GitHub says nothing is wrong, and makes no thread.
                let query = "mutation($input:AddPullRequestReviewThreadInput!){addPullRequestReviewThread(input:$input){thread{id}}}";
                if ask(query, json!({ "input": input })).await?["addPullRequestReviewThread"]["thread"].is_null() {
                    // The review it began for it is left with nothing in it, and would refuse the next comment.
                    let page = conversation_page(repo, number, &Value::Null).await.unwrap_or_default();
                    if let Some(left) = pending_of(&page).filter(|review| review["count"] == 0) {
                        _ = mutate("deletePullRequestReview", "DeletePullRequestReviewInput", json!({ "pullRequestReviewId": left["id"] })).await;
                    }
                    bail!("GitHub takes no comment there: the lines are not part of the diff. Comment on the file instead.");
                }
            } else {
                let mut input = json!({ "body": body, "commit_id": oid(Some(&head))?, "path": path });
                input = match line {
                    Some(line) => with(input, json!({ "line": line, "side": side(at.as_deref()) })),
                    None => with(input, json!({ "subject_type": "file" })),
                };
                if let (Some(first), Some(_)) = (first, line) {
                    input = with(input, json!({ "start_line": first, "start_side": side(start_side.as_deref()) }));
                }
                rest("POST", &format!("repos/{repo}/pulls/{number}/comments"), input).await?;
            }
        }
        Write::Reply { thread, comment, body, review } => {
            let body = said(&body)?;
            match review {
                Some(review) => mutate("addPullRequestReviewThreadReply", "AddPullRequestReviewThreadReplyInput",
                                       json!({ "pullRequestReviewThreadId": thread, "pullRequestReviewId": review, "body": body })).await?,
                // The other way would leave it in a review of its own, not sent.
                None => { rest("POST", &format!("repos/{repo}/pulls/{number}/comments/{comment}/replies"), json!({ "body": body })).await?; }
            }
        }
        Write::StartReply { pull, thread, body } => {
            let body = said(&body)?;
            let query = "mutation($input:AddPullRequestReviewInput!){addPullRequestReview(input:$input){pullRequestReview{id}}}";
            let made = ask(query, json!({ "input": { "pullRequestId": pull } })).await?;
            let review = made["addPullRequestReview"]["pullRequestReview"]["id"].clone();
            let replied = mutate("addPullRequestReviewThreadReply", "AddPullRequestReviewThreadReplyInput",
                                 json!({ "pullRequestReviewThreadId": thread, "pullRequestReviewId": review, "body": body })).await;
            if let Err(error) = replied {
                // The review begun for it has nothing in it, and would stand in the way of the next.
                _ = mutate("deletePullRequestReview", "DeletePullRequestReviewInput", json!({ "pullRequestReviewId": review })).await;
                return Err(error);
            }
        }
        Write::Edit { comment, body } => {
            mutate("updatePullRequestReviewComment", "UpdatePullRequestReviewCommentInput", json!({ "pullRequestReviewCommentId": comment, "body": said(&body)? })).await?;
        }
        Write::Delete { comment } => mutate("deletePullRequestReviewComment", "DeletePullRequestReviewCommentInput", json!({ "id": comment })).await?,
        Write::React { comment, content, on } => {
            let (name, kind) = if on { ("addReaction", "AddReactionInput") } else { ("removeReaction", "RemoveReactionInput") };
            mutate(name, kind, json!({ "subjectId": comment, "content": content })).await?;
        }
        Write::Resolve { thread, on } => {
            let (name, kind) = if on { ("resolveReviewThread", "ResolveReviewThreadInput") } else { ("unresolveReviewThread", "UnresolveReviewThreadInput") };
            mutate(name, kind, json!({ "threadId": thread })).await?;
        }
        Write::Hide { comment, reason } => match reason {
            Some(reason) => mutate("minimizeComment", "MinimizeCommentInput", json!({ "subjectId": comment, "classifier": reason })).await?,
            None => mutate("unminimizeComment", "UnminimizeCommentInput", json!({ "subjectId": comment })).await?,
        },
        Write::Viewed { pull, path, on } => {
            let (name, kind) = if on { ("markFileAsViewed", "MarkFileAsViewedInput") } else { ("unmarkFileAsViewed", "UnmarkFileAsViewedInput") };
            mutate(name, kind, json!({ "pullRequestId": pull, "path": path })).await?;
            // Nothing is said by it.
            return Ok(json!({}));
        }
        Write::Submit { pull, review, head, event, body } => {
            if !matches!(event.as_str(), "COMMENT" | "APPROVE" | "REQUEST_CHANGES") {
                bail!("Unknown review: {event}");
            }
            let mut input = json!({ "event": event });
            if !body.trim().is_empty() {
                input["body"] = json!(body);
            }
            match review {
                Some(review) => mutate("submitPullRequestReview", "SubmitPullRequestReviewInput", with(input, json!({ "pullRequestReviewId": review }))).await?,
                None => mutate("addPullRequestReview", "AddPullRequestReviewInput", with(input, json!({ "pullRequestId": pull, "commitOID": oid(Some(&head))? }))).await?,
            }
        }
        Write::Discard { review } => mutate("deletePullRequestReview", "DeletePullRequestReviewInput", json!({ "pullRequestReviewId": review })).await?,
        Write::Apply { pull, head, repository, branch, headline, message, suggestions } => {
            apply(repo, number, Commit { pull, head, repository, branch, headline, message }, suggestions).await?;
        }
    }
    // It is done: a failure to read what came of it is not one of doing it, which would have it sent twice.
    let said = async { conversation_of(repo, number, &conversation_page(repo, number, &Value::Null).await?).await };
    Ok(said.await.unwrap_or_else(|error| {
        tracing::warn!("pull request {number}: written, but not read again: {error:#}");
        json!({ "unread": true })
    }))
}

pub(super) async fn mutate(name: &str, kind: &str, input: Value) -> Result<()> {
    ask(&format!("mutation($input:{kind}!){{{name}(input:$input){{clientMutationId}}}}"), json!({ "input": input })).await?;
    Ok(())
}

struct Commit { pull: String, head: String, repository: String, branch: String, headline: String, message: String }

/// Commits suggestions to the pull request's branch, all of them in one commit, on the commit they were read at and no other.
async fn apply(repo: &str, number: u64, commit: Commit, suggestions: Vec<Suggestion>) -> Result<()> {
    // Where it goes is the pull request's own branch, whatever the app names.
    let answer = ask("query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){id headRefName headRefOid headRepository{nameWithOwner}}}}", place(repo, number)?).await?;
    let now = &answer["repository"]["pullRequest"];
    if now["id"] != json!(commit.pull) || now["headRefName"] != json!(commit.branch) || now["headRepository"]["nameWithOwner"] != json!(commit.repository) {
        bail!("The pull request has changed. Refresh and try again.");
    }
    if now["headRefOid"] != json!(commit.head) {
        bail!("The pull request has been updated since these changes were read. Refresh and try again.");
    }
    let mut paths: Vec<String> = suggestions.iter().map(|s| s.path.clone()).collect();
    paths.sort();
    paths.dedup();
    let read = contents(&commit.repository, json!({ "head": commit.head, "paths": paths })).await?;
    let mut additions = Vec::new();
    for path in &paths {
        let text = read["files"][path].as_str().with_context(|| format!("{path} could not be read."))?;
        let of: Vec<_> = suggestions.iter().filter(|s| s.path == *path).cloned().collect();
        additions.push(json!({ "path": path, "contents": STANDARD.encode(replaced(text, of)?) }));
    }
    if additions.is_empty() {
        bail!("There is no suggestion to commit.");
    }
    let input = json!({ "branch": { "repositoryNameWithOwner": commit.repository, "branchName": commit.branch }, "expectedHeadOid": commit.head,
                        "message": { "headline": commit.headline, "body": commit.message }, "fileChanges": { "additions": additions } });
    mutate("createCommitOnBranch", "CreateCommitOnBranchInput", input).await
}

/// A file with lines taken for others; its line endings and the rest of it stand.
fn replaced(text: &str, mut suggestions: Vec<Suggestion>) -> Result<String> {
    suggestions.sort_by_key(|s| s.start);
    if suggestions.windows(2).any(|pair| pair[1].start <= pair[0].end) {
        bail!("Two suggestions change the same lines.");
    }
    let mut lines: Vec<&str> = text.split_inclusive('\n').collect();
    let ending = if lines.first().is_some_and(|line| line.ends_with("\r\n")) { "\r\n" } else { "\n" };
    let last = lines.len();
    let made: Vec<(usize, usize, Vec<String>)> = suggestions.into_iter().map(|s| {
        if s.start == 0 || s.end < s.start || s.end > last {
            bail!("A suggestion is for lines the file does not have.");
        }
        let open = s.end == last && !text.ends_with('\n');
        let count = s.lines.len();
        let new = s.lines.into_iter().enumerate().map(|(at, line)| if open && at + 1 == count { line } else { line + ending }).collect();
        Ok((s.start - 1, s.end, new))
    }).collect::<Result<_>>()?;
    for (start, end, new) in made.iter().rev() {
        lines.splice(*start..*end, new.iter().map(String::as_str));
    }
    Ok(lines.concat())
}

#[cfg(test)]
pub(super) mod tests {
    use std::sync::Arc;

    use super::*;

    pub(in crate::pull_requests) fn script(answers: Vec<(&'static str, Value)>) -> Arc<cli::ScriptedRunner> {
        let sent = std::sync::Mutex::new(answers);
        Arc::new(cli::ScriptedRunner::new().on("gh", move |args| {
            let line = args.iter().map(|arg| arg.to_string_lossy()).collect::<Vec<_>>().join(" ");
            let mut sent = sent.lock().unwrap();
            let at = sent.iter().position(|(part, _)| line.contains(part))?;
            let (_, answer) = sent.remove(at);
            Some(Ok(answer.as_str().map(str::to_owned).unwrap_or_else(|| answer.to_string()).into_bytes()))
        }))
    }
    pub(in crate::pull_requests) fn inputs(runner: &cli::ScriptedRunner) -> Vec<(String, Value)> {
        runner.asked.lock().unwrap().iter().map(|asked| {
            let line = asked.args.iter().map(|arg| arg.to_string_lossy()).collect::<Vec<_>>().join(" ");
            (line, asked.input.as_deref().and_then(|input| serde_json::from_slice(input).ok()).unwrap_or(Value::Null))
        }).collect()
    }
    fn threads() -> Value {
        json!({ "data": { "repository": { "pullRequest": {
            "reviews": { "nodes": [{ "id": "R1", "viewerDidAuthor": true, "comments": { "totalCount": 2 } }] },
            "reviewThreads": { "nodes": [{ "id": "T1", "comments": { "nodes": [{ "id": "C1" }] } }], "pageInfo": { "hasNextPage": false } } } } } })
    }

    #[test]
    fn a_scope_the_sign_in_lacks_is_named() {
        let said = "gh: Your token has not been granted the required scopes to execute this query. The 'updateSubscription' field requires one of the following scopes: ['notifications'], but your token has only been granted the: ['repo'] scopes.";
        assert_eq!(scope(said), Some("notifications"));
        assert_eq!(scope("gh: Not Found"), None);
    }

    #[tokio::test]
    async fn a_comment_goes_at_once_or_into_a_review() {
        let comment = |review: bool, start: u64| json!({ "op": "comment", "pull": "P", "head": "abcdef1234", "path": "a.rs", "body": "Hm", "line": 9,
            "side": "RIGHT", "startLine": start, "startSide": "RIGHT", "review": review });
        let runner = script(vec![("pulls/7/comments", json!({})), ("graphql", threads())]);
        let answer = cli::scoped(runner.clone(), write("o/r", 7, comment(false, 9))).await.unwrap();
        assert_eq!(answer, json!({ "threads": [{ "id": "T1", "comments": [{ "id": "C1" }] }], "pending": { "id": "R1", "count": 2 } }));
        let asked = inputs(&runner);
        assert_eq!(asked[0].1, json!({ "body": "Hm", "commit_id": "abcdef1234", "path": "a.rs", "line": 9, "side": "RIGHT" }), "one line has no start");
        let runner = script(vec![("graphql", json!({ "data": { "addPullRequestReviewThread": { "thread": { "id": "T9" } } } })), ("graphql", threads())]);
        cli::scoped(runner.clone(), write("o/r", 7, comment(true, 6))).await.unwrap();
        let asked = inputs(&runner);
        assert!(asked[0].1["query"].as_str().unwrap().contains("addPullRequestReviewThread"));
        assert_eq!(asked[0].1["variables"]["input"]["startLine"], 6);
        // Nothing of what is written is in a process listing.
        assert!(asked.iter().all(|(line, _)| !line.contains("Hm")));
        assert!(write("o/r", 7, json!({ "op": "edit", "comment": "C1", "body": "  " })).await.is_err());
    }

    #[tokio::test]
    async fn a_range_is_named_by_commits_alone() {
        for bad in ["main", "abcdef1/../..", "abc"] {
            assert!(changes("o/r", 7, json!({ "base": bad, "head": "abcdef1234" })).await.is_err(), "{bad}");
        }
        let read = json!({ "data": { "viewer": { "login": "me" }, "repository": { "viewerPermission": "READ", "pullRequest": { "id": "P",
            "files": { "nodes": [{ "path": "a" }], "pageInfo": { "hasNextPage": false } }, "commits": { "nodes": [{ "commit": { "oid": "1" } }] },
            "reviews": { "nodes": [] }, "reviewThreads": { "nodes": [], "pageInfo": {} } } } } });
        let runner = script(vec![("compare/1234567...abcdef1234", json!("diff --git a/a b/a\n")), ("graphql", read)]);
        let answer = cli::scoped(runner, changes("o/r", 7, json!({ "base": "1234567", "head": "abcdef1234" }))).await.unwrap();
        assert_eq!(answer["patch"], "diff --git a/a b/a\n");
        assert_eq!((&answer["canWrite"], &answer["pending"]), (&json!(false), &Value::Null));
        assert_eq!((&answer["pull"]["commits"], &answer["pull"]["files"]), (&json!([{ "oid": "1" }]), &json!([{ "path": "a" }])));
    }

    #[test]
    fn a_suggestion_takes_its_lines_and_leaves_the_rest() {
        let of = |start, end, lines: &[&str]| Suggestion { path: "a".into(), start, end, lines: lines.iter().map(|l| l.to_string()).collect() };
        assert_eq!(replaced("1\n2\n3\n", vec![of(3, 3, &[]), of(1, 1, &["a", "b"])]).unwrap(), "a\nb\n2\n");
        assert_eq!(replaced("1\r\n2", vec![of(2, 2, &["x", "y"])]).unwrap(), "1\r\nx\r\ny");
        assert!(replaced("1\n2\n", vec![of(1, 2, &["a"]), of(2, 2, &["b"])]).is_err());
        assert!(replaced("1\n", vec![of(2, 2, &["a"])]).is_err());
    }

    #[tokio::test]
    async fn suggestions_are_committed_only_on_what_was_read() {
        let ask = json!({ "op": "apply", "pull": "P", "head": "abcdef1234", "repository": "o/r", "branch": "fix", "headline": "Update a", "message": "",
            "suggestions": [{ "path": "a", "start": 1, "end": 1, "lines": ["x"] }] });
        let now = |head: &str| json!({ "data": { "repository": { "pullRequest": { "id": "P", "headRefName": "fix", "headRefOid": head, "headRepository": { "nameWithOwner": "o/r" } } } } });
        let runner = script(vec![("graphql", now("0000000000"))]);
        let error = cli::scoped(runner.clone(), write("o/r", 7, ask.clone())).await.unwrap_err().to_string();
        assert!(error.contains("updated since"), "{error}");
        assert_eq!(inputs(&runner).len(), 1);
        let file = json!({ "data": { "repository": { "f0": { "text": "1\n2\n", "isTruncated": false, "isBinary": false } } } });
        let runner = script(vec![("graphql", now("abcdef1234")), ("graphql", file), ("graphql", json!({ "data": {} })), ("graphql", threads())]);
        cli::scoped(runner.clone(), write("o/r", 7, ask)).await.unwrap();
        let input = &inputs(&runner)[2].1["variables"]["input"];
        assert_eq!(input["fileChanges"]["additions"][0]["contents"], STANDARD.encode("x\n2\n"));
        assert_eq!(input["expectedHeadOid"], "abcdef1234");
    }

    /// Each thing GitHub's page can do to a review, and what GitHub is sent for it.
    #[tokio::test]
    async fn each_thing_done_is_one_mutation() {
        let cases = [
            (json!({ "op": "reply", "thread": "T1", "comment": 5, "body": "Hi", "review": "R1" }), "addPullRequestReviewThreadReply", json!({ "pullRequestReviewThreadId": "T1", "pullRequestReviewId": "R1", "body": "Hi" })),
            (json!({ "op": "edit", "comment": "C1", "body": "Hi" }), "updatePullRequestReviewComment", json!({ "pullRequestReviewCommentId": "C1", "body": "Hi" })),
            (json!({ "op": "delete", "comment": "C1" }), "deletePullRequestReviewComment", json!({ "id": "C1" })),
            (json!({ "op": "react", "comment": "C1", "content": "HEART", "on": true }), "addReaction", json!({ "subjectId": "C1", "content": "HEART" })),
            (json!({ "op": "react", "comment": "C1", "content": "HEART", "on": false }), "removeReaction", json!({ "subjectId": "C1", "content": "HEART" })),
            (json!({ "op": "resolve", "thread": "T1", "on": true }), "resolveReviewThread", json!({ "threadId": "T1" })),
            (json!({ "op": "resolve", "thread": "T1", "on": false }), "unresolveReviewThread", json!({ "threadId": "T1" })),
            (json!({ "op": "hide", "comment": "C1", "reason": "SPAM" }), "minimizeComment", json!({ "subjectId": "C1", "classifier": "SPAM" })),
            (json!({ "op": "hide", "comment": "C1", "reason": null }), "unminimizeComment", json!({ "subjectId": "C1" })),
            (json!({ "op": "submit", "pull": "P", "review": "R1", "head": "abcdef1234", "event": "APPROVE", "body": " " }), "submitPullRequestReview", json!({ "pullRequestReviewId": "R1", "event": "APPROVE" })),
            (json!({ "op": "submit", "pull": "P", "review": null, "head": "abcdef1234", "event": "REQUEST_CHANGES", "body": "No" }), "addPullRequestReview", json!({ "pullRequestId": "P", "commitOID": "abcdef1234", "event": "REQUEST_CHANGES", "body": "No" })),
            (json!({ "op": "discard", "review": "R1" }), "deletePullRequestReview", json!({ "pullRequestReviewId": "R1" })),
        ];
        for (ask, name, input) in cases {
            let runner = script(vec![("graphql", json!({ "data": {} })), ("graphql", threads())]);
            let answer = cli::scoped(runner.clone(), write("o/r", 7, ask.clone())).await.unwrap();
            assert_eq!(answer["threads"][0]["id"], "T1", "{ask} answers with the threads");
            let asked = inputs(&runner);
            assert!(asked[0].1["query"].as_str().unwrap().contains(&format!("{{{name}(input:$input)")), "{ask}");
            assert_eq!(asked[0].1["variables"]["input"], input, "{ask}");
            assert_eq!(asked.len(), 2);
        }
        assert!(write("o/r", 7, json!({ "op": "submit", "pull": "P", "review": null, "head": "abcdef1234", "event": "MERGE", "body": "" })).await.is_err());
        assert!(write("o/r", 7, json!({ "op": "merge" })).await.is_err());
    }

    #[tokio::test]
    async fn a_file_is_viewed_and_nothing_more_is_read() {
        for (on, name) in [(true, "markFileAsViewed"), (false, "unmarkFileAsViewed")] {
            let runner = script(vec![("graphql", json!({ "data": {} }))]);
            assert_eq!(cli::scoped(runner.clone(), write("o/r", 7, json!({ "op": "viewed", "pull": "P", "path": "a b.rs", "on": on }))).await.unwrap(), json!({}));
            let asked = inputs(&runner);
            assert!(asked[0].1["query"].as_str().unwrap().contains(&format!("{{{name}(")));
            assert_eq!(asked[0].1["variables"]["input"], json!({ "pullRequestId": "P", "path": "a b.rs" }));
        }
    }

    #[tokio::test]
    async fn a_reply_goes_at_once_or_begins_a_review() {
        let runner = script(vec![("pulls/7/comments/5/replies", json!({})), ("graphql", threads())]);
        cli::scoped(runner.clone(), write("o/r", 7, json!({ "op": "reply", "thread": "T1", "comment": 5, "body": "Hi", "review": null }))).await.unwrap();
        assert_eq!(inputs(&runner)[0].1, json!({ "body": "Hi" }));
        let made = json!({ "data": { "addPullRequestReview": { "pullRequestReview": { "id": "R9" } } } });
        let runner = script(vec![("graphql", made), ("graphql", json!({ "data": {} })), ("graphql", threads())]);
        cli::scoped(runner.clone(), write("o/r", 7, json!({ "op": "startReply", "pull": "P", "thread": "T1", "body": "Hi" }))).await.unwrap();
        let asked = inputs(&runner);
        assert_eq!(asked[0].1["variables"]["input"], json!({ "pullRequestId": "P" }), "a review with no event is not sent");
        assert_eq!(asked[1].1["variables"]["input"], json!({ "pullRequestReviewThreadId": "T1", "pullRequestReviewId": "R9", "body": "Hi" }));
    }

    #[tokio::test]
    async fn a_comment_is_for_a_file_a_line_or_lines_of_two_sides() {
        let ask = |more: Value| with(json!({ "op": "comment", "pull": "P", "head": "abcdef1234", "path": "a.rs", "body": "Hm", "review": false }), more);
        let cases = [
            (ask(json!({})), json!({ "subject_type": "file" })),
            (ask(json!({ "line": 4, "side": "LEFT", "startLine": 4, "startSide": "LEFT" })), json!({ "line": 4, "side": "LEFT" })),
            (ask(json!({ "line": 4, "side": "RIGHT", "startLine": 4, "startSide": "LEFT" })), json!({ "line": 4, "side": "RIGHT", "start_line": 4, "start_side": "LEFT" })),
        ];
        for (ask, said) in cases {
            let runner = script(vec![("pulls/7/comments", json!({})), ("graphql", threads())]);
            cli::scoped(runner.clone(), write("o/r", 7, ask)).await.unwrap();
            assert_eq!(inputs(&runner)[0].1, with(json!({ "body": "Hm", "commit_id": "abcdef1234", "path": "a.rs" }), said));
        }
        let runner = script(vec![("graphql", json!({ "data": { "addPullRequestReviewThread": { "thread": { "id": "T9" } } } })), ("graphql", threads())]);
        cli::scoped(runner.clone(), write("o/r", 7, with(ask(json!({})), json!({ "review": true })))).await.unwrap();
        assert_eq!(inputs(&runner)[0].1["variables"]["input"], json!({ "pullRequestId": "P", "path": "a.rs", "body": "Hm", "subjectType": "FILE" }));
    }

    #[tokio::test]
    async fn what_github_refuses_is_told_in_its_words() {
        let runner = script(vec![("graphql", json!({ "data": null, "errors": [{ "message": "Can not approve your own pull request" }] }))]);
        let error = cli::scoped(runner, write("o/r", 7, json!({ "op": "submit", "pull": "P", "review": null, "head": "abcdef1234", "event": "APPROVE", "body": "" }))).await.unwrap_err();
        assert_eq!(error.to_string(), "GitHub: Can not approve your own pull request");
        let runner = script(vec![("graphql", json!({ "data": { "viewer": {}, "repository": { "pullRequest": null } } }))]);
        assert!(cli::scoped(runner, read("o/r", 7)).await.is_err());
    }

    #[tokio::test]
    async fn who_reacted_is_asked_only_where_somebody_did() {
        let group = |at: Value| json!([{ "content": "HEART", "createdAt": at, "viewerHasReacted": false }]);
        let pull = json!({ "reviewThreads": { "nodes": [{ "id": "T", "comments": { "nodes": [{ "id": "C1", "reactionGroups": group(Value::Null) }, { "id": "C2", "reactionGroups": group(json!("2026-12-01T00:00:00Z")) }] } }] } });
        let full = json!([{ "content": "HEART", "viewerHasReacted": true, "reactors": { "totalCount": 2, "nodes": [{ "login": "ana" }] } }]);
        let runner = script(vec![("graphql", json!({ "data": { "nodes": [{ "id": "C2", "reactionGroups": full }] } }))]);
        let said = cli::scoped(runner.clone(), conversation_of("o/r", 7, &pull)).await.unwrap();
        assert_eq!(inputs(&runner)[0].1["variables"]["ids"], json!(["C2"]));
        assert_eq!(said["threads"][0]["comments"][1]["reactionGroups"], full);
        // None reacted to is one call fewer.
        let quiet = json!({ "reviewThreads": { "nodes": [{ "id": "T", "comments": { "nodes": [{ "id": "C1", "reactionGroups": group(Value::Null) }] } }] } });
        let runner = script(vec![]);
        cli::scoped(runner.clone(), conversation_of("o/r", 7, &quiet)).await.unwrap();
        assert!(inputs(&runner).is_empty());
    }

    /// GitHub's price of a query is a hundredth of the lists it could have to open. A list in a list in a list is thousands.
    #[tokio::test]
    async fn no_read_opens_a_list_for_each_comment_of_each_thread() {
        let runner = Arc::new(cli::ScriptedRunner::new().on("gh", |_| Some(Ok(b"{}".to_vec()))));
        _ = cli::scoped(runner.clone(), read("o/r", 7)).await;
        _ = cli::scoped(runner.clone(), conversation_page("o/r", 7, &Value::Null)).await;
        for (_, body) in inputs(&runner) {
            let (query, mut lists, mut most) = (body["query"].as_str().unwrap(), Vec::new(), 0);
            // How many lists GitHub opens for what stands at each depth: the `first` of every list around it.
            let mut times = 1usize;
            for part in query.split_inclusive(['{', '}']) {
                if part.ends_with('{') {
                    let own = part.split("first:").nth(1).or_else(|| part.split("last:").nth(1)).and_then(|rest| rest.split(|c: char| !c.is_ascii_digit()).next()?.parse::<usize>().ok());
                    if own.is_some() { most += times }
                    lists.push(times);
                    times *= own.unwrap_or(1);
                } else { times = lists.pop().unwrap() }
            }
            assert!(most < 1000, "{most} lists: {query}");
        }
    }

    #[tokio::test]
    async fn a_spent_allowance_is_told_with_when_it_starts_again() {
        let refused = |said: &'static str| Arc::new(cli::ScriptedRunner::new().on("gh", move |args| Some(if args[1] == "rate_limit" { Ok(b"1766762760\n".to_vec()) } else { Err(said.into()) })));
        let error = cli::scoped(refused("gh: API rate limit exceeded for user ID 1."), read("o/r", 7)).await.unwrap_err();
        let at = chrono::DateTime::from_timestamp(1_766_762_760, 0).unwrap().with_timezone(&chrono::Local).format("%H:%M");
        assert_eq!(error.to_string(), format!("GitHub's rate limit for `gh` is used up until {at}."));
        assert_eq!(super::super::unavailable(&error), Some("rate-limited"));
        let error = cli::scoped(refused("gh: You have exceeded a secondary rate limit."), read("o/r", 7)).await.unwrap_err();
        assert!(error.to_string().contains("a few minutes"));
        // Under a fifth of it left, nothing is read again unasked until it starts again.
        let left = |remaining: u64, minutes: i64| json!({ "remaining": remaining, "limit": 5000, "resetAt": (chrono::Utc::now() + chrono::Duration::minutes(minutes)).to_rfc3339() });
        assert_eq!((rest_of(&left(1000, 10)), rest_of(&left(999, -1)), rest_of(&Value::Null)), (None, None, None));
        assert!((590..=600).contains(&rest_of(&left(999, 10)).unwrap()));
    }

    #[tokio::test]
    async fn every_page_of_files_and_threads_is_read() {
        let pull = |body: Value| json!({ "data": { "viewer": { "login": "me" }, "repository": { "viewerPermission": "WRITE", "pullRequest": body } } });
        let files = |name: &str, next: bool| json!({ "nodes": [{ "path": name }], "pageInfo": { "hasNextPage": next, "endCursor": "F" } });
        let talk = |name: &str, next: bool| json!({ "nodes": [{ "id": name, "comments": { "nodes": [] } }], "pageInfo": { "hasNextPage": next, "endCursor": "T" } });
        // Another's review not sent yet is none of this person's.
        let reviews = json!({ "nodes": [{ "id": "theirs", "viewerDidAuthor": false, "comments": { "totalCount": 3 } }] });
        let runner = script(vec![("graphql", pull(json!({ "id": "P", "commits": { "nodes": [] }, "files": files("a", true), "reviews": reviews, "reviewThreads": talk("T1", true) }))),
            ("graphql", pull(json!({ "files": files("b", false) }))), ("graphql", pull(json!({ "reviewThreads": talk("T2", false) })))]);
        let answer = cli::scoped(runner.clone(), read("o/r", 7)).await.unwrap();
        assert_eq!(answer["pull"]["files"], json!([{ "path": "a" }, { "path": "b" }]));
        assert_eq!(answer["threads"], json!([{ "id": "T1", "comments": [] }, { "id": "T2", "comments": [] }]));
        assert_eq!((&answer["pending"], &answer["canWrite"]), (&Value::Null, &json!(true)));
        let asked = inputs(&runner);
        assert_eq!((&asked[1].1["variables"]["after"], &asked[2].1["variables"]["threads"]), (&json!("F"), &json!("T")));
    }

    #[tokio::test]
    async fn a_range_from_the_first_commit_begins_at_the_base() {
        let runner = script(vec![("graphql", json!({ "data": { "repository": { "pullRequest": { "baseRefOid": "1111111" } } } })), ("compare/1111111...abcdef1234", json!("diff"))]);
        let range = Range { base: None, head: Some("abcdef1234".into()) };
        assert_eq!(cli::scoped(runner, patch("o/r", 7, &range)).await.unwrap(), ("diff".into(), false));
    }

    #[tokio::test]
    async fn only_whole_text_is_given_for_hidden_lines() {
        let blob = |text: Value, cut: bool, binary: bool| json!({ "text": text, "isTruncated": cut, "isBinary": binary });
        let answer = json!({ "data": { "repository": { "f0": blob(json!("a\n"), false, false), "f1": blob(json!("b"), true, false), "f2": blob(Value::Null, false, true), "f3": null } } });
        let runner = script(vec![("graphql", answer)]);
        let read = cli::scoped(runner.clone(), contents("o/r", json!({ "head": "abcdef1234", "paths": ["a", "cut", "picture", "gone"] }))).await.unwrap();
        assert_eq!(read, json!({ "files": { "a": "a\n" } }));
        assert_eq!(inputs(&runner)[0].1["variables"]["p1"], "abcdef1234:cut");
        assert_eq!(contents("o/r", json!({ "head": "abcdef1234", "paths": [] })).await.unwrap(), json!({ "files": {} }));
        assert!(contents("o/r", json!({ "head": "main", "paths": ["a"] })).await.is_err());
    }

    #[tokio::test]
    async fn a_picture_is_read_however_large_up_to_a_limit() {
        let ask = || json!({ "head": "abcdef1234", "path": "a b/ü.png" });
        let runner = script(vec![("contents/a%20b/%C3%BC.png?ref=abcdef1234", json!({ "size": 3, "encoding": "base64", "content": "AA\nEC\n" }))]);
        assert_eq!(cli::scoped(runner, blob("o/r", ask())).await.unwrap(), json!({ "base64": "AAEC" }));
        let large = |size: usize| json!({ "size": size, "encoding": "none", "content": "", "sha": "2222222" });
        let runner = script(vec![("contents/", large(2_000_000)), ("git/blobs/2222222", json!({ "content": "AAEC" }))]);
        assert_eq!(cli::scoped(runner, blob("o/r", ask())).await.unwrap(), json!({ "base64": "AAEC" }));
        let runner = script(vec![("contents/", large(BLOB_MAX_BYTES + 1))]);
        assert!(cli::scoped(runner, blob("o/r", ask())).await.is_err());
        // A folder answers with a list.
        let runner = script(vec![("contents/", json!([]))]);
        assert!(cli::scoped(runner, blob("o/r", ask())).await.is_err());
    }

    #[tokio::test]
    async fn a_file_is_uploaded_for_a_comment() {
        let folder = tempfile::tempdir().unwrap();
        let file = |name: &str, size: u64| { let path = folder.path().join(name); std::fs::File::create(&path).unwrap().set_len(size).unwrap(); json!({ "path": path, "name": name }) };
        let shot = file("a shot.PNG", 3);
        let runner = script(vec![("uploads.github.com", json!({ "url": "https://github.com/user-attachments/assets/1" })), ("repos/o/r", json!("42\n"))]);
        assert_eq!(cli::scoped(runner.clone(), upload("o/r", shot.clone())).await.unwrap(), json!({ "url": "https://github.com/user-attachments/assets/1" }));
        let sent = &inputs(&runner)[1].0;
        assert!(sent.contains("assets?name=a+shot.PNG&content_type=image%2Fpng&repository_id=42 -X POST") && sent.ends_with(shot["path"].as_str().unwrap()), "{sent}");
        // Not a word is asked of GitHub for what it would not take.
        for (params, why) in [(file("notes.txt", 3), "cannot be added"), (file("big.png", 10 * 1024 * 1024 + 1), "up to 10 MB"), (file("big.mp4", 100 * 1024 * 1024 + 1), "up to 100 MB"),
                              (json!({ "path": folder.path().join("gone.png"), "name": "gone.png" }), "could not be read"), (json!({ "path": folder.path(), "name": "folder.png" }), "could not be read")] {
            let runner = script(vec![]);
            let error = cli::scoped(runner.clone(), upload("o/r", params)).await.unwrap_err().to_string();
            assert!(error.contains(why) && runner.asked.lock().unwrap().is_empty(), "{error}");
        }
    }

    #[tokio::test]
    async fn nothing_written_is_lost_or_sent_twice() {
        // GitHub answers with no thread, and no error, for lines outside the diff.
        let comment = json!({ "op": "comment", "pull": "P", "head": "abcdef1234", "path": "a.rs", "body": "Hm", "line": 900, "side": "RIGHT", "review": true });
        // The empty review it leaves goes too: a comment made at once is refused beside one.
        let left = json!({ "data": { "repository": { "pullRequest": { "reviews": { "nodes": [{ "id": "R8", "viewerDidAuthor": true, "comments": { "totalCount": 0 } }] } } } } });
        let runner = script(vec![("graphql", json!({ "data": { "addPullRequestReviewThread": { "thread": null } } })), ("graphql", left), ("graphql", json!({ "data": {} }))]);
        assert!(cli::scoped(runner.clone(), write("o/r", 7, comment)).await.unwrap_err().to_string().contains("not part of the diff"));
        assert_eq!(inputs(&runner)[2].1["variables"]["input"], json!({ "pullRequestReviewId": "R8" }));
        // Sent, though what came of it could not be read.
        let runner = script(vec![("graphql", json!({ "data": {} })), ("graphql", json!({ "errors": [{ "message": "rate limit" }] }))]);
        assert_eq!(cli::scoped(runner, write("o/r", 7, json!({ "op": "edit", "comment": "C1", "body": "Hi" }))).await.unwrap(), json!({ "unread": true }));
        // A review begun for a reply that was refused goes with it.
        let made = json!({ "data": { "addPullRequestReview": { "pullRequestReview": { "id": "R9" } } } });
        let runner = script(vec![("graphql", made), ("graphql", json!({ "errors": [{ "message": "No" }] })), ("graphql", json!({ "data": {} }))]);
        assert!(cli::scoped(runner.clone(), write("o/r", 7, json!({ "op": "startReply", "pull": "P", "thread": "T1", "body": "Hi" }))).await.is_err());
        let asked = inputs(&runner);
        assert!(asked[2].1["query"].as_str().unwrap().contains("deletePullRequestReview"));
        assert_eq!(asked[2].1["variables"]["input"], json!({ "pullRequestReviewId": "R9" }));
    }
}
