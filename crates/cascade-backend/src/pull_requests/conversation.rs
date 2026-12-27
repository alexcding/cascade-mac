//! What the Summary tab of an open pull request asks for: GitHub's "Conversation" page, read and written through `gh`. The
//! app draws it (`crates/cascade-chat-view/src/review/talk.rs`), in the same view as the changes (`changes.rs`).
//!
//! - `pullRequests.conversation`: the description, all that happened, the review threads, the merge box and the side.
//! - `pullRequests.description`: the description alone, which GitHub answers in half the time: it is shown while the rest is read.
//! - `pullRequests.options`: what a menu of the side offers: labels, people or milestones.
//! - `pullRequests.pictures`: where the pictures of one comment are read from. GitHub signs their addresses for a few minutes.
//! - `pullRequests.write`, for the ops here (`does`): one thing done. The app reads the conversation again after it.
use super::changes::{ask, conversation_of, conversation_page, mutate, oid, place, rest, said, rest_of, with, LEFT, PAGE_LIMIT, SAID};
use super::*;

const WHO: &str = "{__typename login avatarUrl(size:64)}";
/// What GitHub's page tells of, by the names of its event types. Mentions and subscriptions are in none of it.
const TOLD: &str = "ISSUE_COMMENT,PULL_REQUEST_REVIEW,PULL_REQUEST_COMMIT,HEAD_REF_FORCE_PUSHED_EVENT,BASE_REF_FORCE_PUSHED_EVENT,BASE_REF_CHANGED_EVENT,AUTOMATIC_BASE_CHANGE_SUCCEEDED_EVENT,HEAD_REF_DELETED_EVENT,HEAD_REF_RESTORED_EVENT,CLOSED_EVENT,REOPENED_EVENT,MERGED_EVENT,RENAMED_TITLE_EVENT,LABELED_EVENT,UNLABELED_EVENT,ASSIGNED_EVENT,UNASSIGNED_EVENT,REVIEW_REQUESTED_EVENT,REVIEW_REQUEST_REMOVED_EVENT,REVIEW_DISMISSED_EVENT,READY_FOR_REVIEW_EVENT,CONVERT_TO_DRAFT_EVENT,MILESTONED_EVENT,DEMILESTONED_EVENT,LOCKED_EVENT,UNLOCKED_EVENT,CROSS_REFERENCED_EVENT,REFERENCED_EVENT,CONNECTED_EVENT,DISCONNECTED_EVENT,AUTO_MERGE_ENABLED_EVENT,AUTO_MERGE_DISABLED_EVENT,AUTO_SQUASH_ENABLED_EVENT,AUTO_REBASE_ENABLED_EVENT,ADDED_TO_MERGE_QUEUE_EVENT,REMOVED_FROM_MERGE_QUEUE_EVENT,COMMENT_DELETED_EVENT,DEPLOYED_EVENT,ADDED_TO_STACK_EVENT,REMOVED_FROM_STACK_EVENT";
const CHECKS: &str = "statusCheckRollup{state contexts(first:100){totalCount nodes{__typename ... on CheckRun{name title status conclusion detailsUrl startedAt completedAt isRequired(pullRequestNumber:$number) checkSuite{app{name} workflowRun{event workflow{name}}}} ... on StatusContext{context state description targetUrl isRequired(pullRequestNumber:$number)}}}}";

/// The fields each event is told by. `at` stands for its actor and time, `issue` for another issue or pull request.
fn timeline() -> String {
    let at = format!("actor{WHO} createdAt");
    let issue = "{__typename ... on Issue{number title url state stateReason repository{nameWithOwner}} ... on PullRequest{number title url state isDraft repository{nameWithOwner}}}";
    let person = "{__typename ... on User{login} ... on Bot{login} ... on Mannequin{login} ... on Organization{login}}";
    let reviewer = "{__typename ... on User{login} ... on Bot{login} ... on Mannequin{login} ... on Team{login:combinedSlug}}";
    let oid = "{oid abbreviatedOid}";
    let events = [
        ("HeadRefForcePushedEvent", format!("beforeCommit{oid} afterCommit{oid}")), ("BaseRefForcePushedEvent", format!("beforeCommit{oid} afterCommit{oid}")),
        ("BaseRefChangedEvent", "previousRefName currentRefName".into()), ("AutomaticBaseChangeSucceededEvent", "previousRefName:oldBase currentRefName:newBase".into()),
        ("HeadRefDeletedEvent", "headRefName".into()), ("HeadRefRestoredEvent", String::new()), ("ClosedEvent", String::new()), ("ReopenedEvent", String::new()),
        ("MergedEvent", "url mergeRefName commit{oid abbreviatedOid url}".into()), ("RenamedTitleEvent", "previousTitle currentTitle".into()),
        ("LabeledEvent", "label{name color}".into()), ("UnlabeledEvent", "label{name color}".into()),
        ("AssignedEvent", format!("subject:assignee{person}")), ("UnassignedEvent", format!("subject:assignee{person}")),
        ("ReviewRequestedEvent", format!("subject:requestedReviewer{reviewer}")), ("ReviewRequestRemovedEvent", format!("subject:requestedReviewer{reviewer}")),
        ("ReviewDismissedEvent", "dismissalMessage review{author{login} url}".into()), ("ReadyForReviewEvent", String::new()), ("ConvertToDraftEvent", String::new()),
        ("MilestonedEvent", "milestoneTitle".into()), ("DemilestonedEvent", "milestoneTitle".into()), ("LockedEvent", "lockReason".into()), ("UnlockedEvent", String::new()),
        ("CrossReferencedEvent", format!("source{issue}")), ("ReferencedEvent", "commit{oid abbreviatedOid messageHeadline url}".into()),
        ("ConnectedEvent", format!("source:subject{issue}")), ("DisconnectedEvent", format!("source:subject{issue}")),
        ("AutoMergeEnabledEvent", String::new()), ("AutoMergeDisabledEvent", String::new()), ("AutoSquashEnabledEvent", String::new()), ("AutoRebaseEnabledEvent", String::new()),
        ("AddedToMergeQueueEvent", String::new()), ("RemovedFromMergeQueueEvent", "reason".into()), ("CommentDeletedEvent", "deletedCommentAuthor{login}".into()),
        ("DeployedEvent", "deployment{environment latestStatus{state environmentUrl}}".into()), ("AddedToStackEvent", String::new()), ("RemovedFromStackEvent", String::new()),
    ];
    let events: String = events.iter().map(|(name, fields)| format!(" ... on {name}{{{at} {fields}}}")).collect();
    format!("timelineItems(first:100,after:$after,itemTypes:[{TOLD}]){{nodes{{__typename ... on Node{{id}} ... on IssueComment{{{SAID}}} ... on PullRequestReview{{{SAID} state submittedAt}} ... on PullRequestCommit{{commit{{oid abbreviatedOid messageHeadline messageBody committedDate url author{{name avatarUrl(size:64) user{{login}}}} statusCheckRollup{{state}}}}}}{events}}} pageInfo{{hasNextPage endCursor}}}}")
}

/// The pull request's own comment, its description, with what stands over it. A pull request has not every field a comment has.
fn opening() -> String {
    format!("id databaseId url number title body state isDraft createdAt lastEditedAt author{WHO} authorAssociation headRefName baseRefName headRefOid viewerCanUpdate viewerCanReact viewerDidAuthor \
        reactionGroups{{content viewerHasReacted reactors(first:10){{totalCount nodes{{... on User{{login}}}}}}}}")
}

fn head() -> String {
    let opening = opening();
    let texts: String = ["MERGE", "SQUASH"].iter().map(|way| {
        let name = way.to_lowercase();
        format!(" {name}Headline:viewerMergeHeadlineText(mergeType:{way}) {name}Body:viewerMergeBodyText(mergeType:{way})")
    }).collect();
    format!("{opening} mergedAt closedAt locked activeLockReason mergedBy{WHO} baseRefOid isCrossRepository maintainerCanModify headRepository{{nameWithOwner}} headRef{{id}} \
        mergeable mergeStateStatus reviewDecision viewerCanClose viewerCanReopen viewerCanUpdateBranch viewerCanEnableAutoMerge viewerCanDisableAutoMerge viewerCanMergeAsAdmin viewerCanDeleteHeadRef viewerCanSubscribe viewerSubscription \
        isMergeQueueEnabled isInMergeQueue mergeQueueEntry{{position}} autoMergeRequest{{mergeMethod enabledBy{{login}}}} \
        viewerLatestReview{{state commit{{oid}}}} assignees(first:20){{nodes{{id login avatarUrl(size:64)}}}} labels(first:50){{nodes{{id name color description}}}} milestone{{id title url}} \
        reviewRequests(first:30){{nodes{{requestedReviewer{{__typename ... on User{{login avatarUrl(size:64)}} ... on Bot{{login avatarUrl(size:64)}} ... on Mannequin{{login avatarUrl(size:64)}} ... on Team{{login:combinedSlug avatarUrl(size:64)}}}}}}}} \
        latestReviews(first:30){{nodes{{state author{WHO}}}}} latestOpinionatedReviews(first:30){{nodes{{state author{WHO}}}}} closingIssuesReferences(first:20){{nodes{{number title url state stateReason repository{{nameWithOwner}}}}}} \
        participants(first:30){{totalCount nodes{{login avatarUrl(size:64)}}}} tip:commits(last:1){{nodes{{commit{{oid {CHECKS}}}}}}}{texts}")
}

/// The description by itself, as the conversation has it.
pub(super) async fn description(repo: &str, number: u64) -> Result<Value> {
    let query = format!("query($owner:String!,$repo:String!,$number:Int!){{repository(owner:$owner,name:$repo){{pullRequest(number:$number){{{}}}}}}}", opening());
    let answer = ask(&query, place(repo, number)?).await?;
    let pull = &answer["repository"]["pullRequest"];
    if pull.is_null() {
        bail!("GitHub has no such pull request.");
    }
    Ok(json!({ "pull": pull }))
}

/// All that happened, and whether there is more than is read.
async fn told(repo: &str, number: u64) -> Result<(Vec<Value>, bool)> {
    let query = format!("query($owner:String!,$repo:String!,$number:Int!,$after:String){{repository(owner:$owner,name:$repo){{pullRequest(number:$number){{{}}}}}}}", timeline());
    let (mut told, mut after) = (Vec::new(), Value::Null);
    for _ in 0..PAGE_LIMIT {
        let answer = ask(&query, with(place(repo, number)?, json!({ "after": after }))).await?;
        let page = &answer["repository"]["pullRequest"]["timelineItems"];
        told.extend(items(&page["nodes"]).cloned());
        if page["pageInfo"]["hasNextPage"] != true {
            return Ok((told, false));
        }
        after = page["pageInfo"]["endCursor"].clone();
    }
    Ok((told, true))
}

/// Asked for in parts, side by side: GitHub works through one query field by field, so all of it in one took a third longer.
pub(super) async fn conversation(repo: &str, number: u64) -> Result<Value> {
    let query = format!("query($owner:String!,$repo:String!,$number:Int!){{viewer{{login avatarUrl(size:64)}} repository(owner:$owner,name:$repo){{viewerPermission viewerDefaultMergeMethod mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed autoMergeAllowed pullRequest(number:$number){{{}}}}} {LEFT}}}", head());
    let threads = async { conversation_of(repo, number, &conversation_page(repo, number, &Value::Null).await?).await };
    let (answer, told, threads, stack) = tokio::join!(async { ask(&query, place(repo, number)?).await }, told(repo, number), threads, stack(repo, number));
    let (answer, (told, truncated), threads) = (answer?, told?, threads?);
    let repository = &answer["repository"];
    let mut pull = repository["pullRequest"].clone();
    if pull.is_null() {
        bail!("GitHub has no such pull request.");
    }
    let checks = &pull["tip"]["nodes"][0]["commit"]["statusCheckRollup"];
    let checks = json!({ "state": checks["state"], "count": count(&checks["contexts"]["totalCount"]), "all": items(&checks["contexts"]["nodes"]).map(check).collect::<Vec<_>>() });
    if let Some(pull) = pull.as_object_mut() {
        pull.remove("tip");
    }
    let permission = repository["viewerPermission"].as_str().unwrap_or("");
    let ways: Vec<&str> = [("mergeCommitAllowed", "MERGE"), ("squashMergeAllowed", "SQUASH"), ("rebaseMergeAllowed", "REBASE")].iter().filter(|(field, _)| repository[*field] == true).map(|(_, way)| *way).collect();
    let facts = json!({ "pull": pull, "rest": rest_of(&answer["rateLimit"]), "viewer": answer["viewer"], "canWrite": matches!(permission, "ADMIN" | "MAINTAIN" | "WRITE"), "canTriage": matches!(permission, "ADMIN" | "MAINTAIN" | "WRITE" | "TRIAGE"),
                        "ways": ways, "way": repository["viewerDefaultMergeMethod"], "autoMergeAllowed": repository["autoMergeAllowed"], "told": told, "toldTruncated": truncated, "checks": checks,
                        // One that cannot be read is said to be unknown: merging one of a stack merges those under it.
                        "stackUnknown": stack.is_err(), "stack": stack.unwrap_or(Value::Null) });
    Ok(with(facts, threads))
}

/// A check run or a commit status, as one shape.
fn check(raw: &Value) -> Value {
    let run = raw["checkSuite"]["workflowRun"]["workflow"]["name"].as_str().or_else(|| raw["checkSuite"]["app"]["name"].as_str());
    let state = match (raw["status"].as_str(), raw["conclusion"].as_str().or_else(|| raw["state"].as_str())) {
        (Some(status), _) if status != "COMPLETED" => if status == "IN_PROGRESS" { "running" } else { "queued" },
        (_, Some("SUCCESS")) => "good",
        (_, Some("NEUTRAL")) => "neutral",
        (_, Some("SKIPPED")) => "skipped",
        (_, Some("CANCELLED")) => "cancelled",
        (_, Some("PENDING" | "EXPECTED")) => "queued",
        _ => "bad",
    };
    json!({ "name": text(&raw["name"]).or_else(|| text(&raw["context"])), "group": run, "event": raw["checkSuite"]["workflowRun"]["event"], "state": state, "required": raw["isRequired"] == true,
            "words": text(&raw["title"]).or_else(|| text(&raw["description"])), "url": text(&raw["detailsUrl"]).or_else(|| text(&raw["targetUrl"])), "from": time(&raw["startedAt"]), "to": time(&raw["completedAt"]) })
}

#[derive(Deserialize)]
struct Options {
    kind: String,
    #[serde(default)]
    query: String,
}

pub(super) async fn options(repo: &str, params: Value) -> Result<Value> {
    let asked: Options = serde_json::from_value(params)?;
    let fields = match asked.kind.as_str() {
        "labels" => "labels(first:100,query:$query,orderBy:{field:NAME,direction:ASC}){nodes{id name color description}}",
        "people" => "assignableUsers(first:50,query:$query){nodes{id login name avatarUrl(size:64)}}",
        "milestones" => "milestones(first:50,states:OPEN,query:$query,orderBy:{field:DUE_DATE,direction:ASC}){nodes{id name:title}}",
        other => bail!("Unknown options: {other}"),
    };
    let query = format!("query($owner:String!,$repo:String!,$query:String){{repository(owner:$owner,name:$repo){{all:{fields}}}}}");
    let (owner, name) = repo.split_once('/').ok_or_else(|| anyhow!("invalid repo {repo:?}"))?;
    let typed = asked.query.trim();
    let answer = ask(&query, json!({ "owner": owner, "repo": name, "query": (!typed.is_empty()).then_some(typed) })).await?;
    Ok(json!({ "all": answer["repository"]["all"]["nodes"] }))
}

#[derive(Deserialize)]
struct Pictures {
    node: String,
    urls: Vec<String>,
}

/// Where GitHub's own rendering of a comment has each of its pictures: signed, for one a sign-in is needed for, and
/// GitHub's copy of one from elsewhere, so that no other host is ever asked.
pub(super) async fn pictures(repo: &str, params: Value) -> Result<Value> {
    let asked: Pictures = serde_json::from_value(params)?;
    let kinds: String = ["PullRequest", "IssueComment", "PullRequestReview", "PullRequestReviewComment"].iter().map(|kind| format!(" ... on {kind}{{bodyHTML}}")).collect();
    let answer = ask(&format!("query($id:ID!){{node(id:$id){{{kinds}}}}}"), json!({ "id": asked.node })).await?;
    let shown = shown_pictures(answer["node"]["bodyHTML"].as_str().unwrap_or(""));
    let mut found: serde_json::Map<_, _> = asked.urls.iter().filter_map(|url| {
        // An upload is known by its long name, wherever it is served from.
        let name = url.split(['?', '#']).next().and_then(|path| path.rsplit('/').next()).and_then(|name| name.split('.').next()).filter(|name| name.len() >= 16);
        let at = shown.iter().find(|(src, first)| src == url || first.as_deref() == Some(url.as_str())).or_else(|| shown.iter().find(|(src, _)| name.is_some_and(|name| src.contains(name))))?;
        // GitHub's own hosts alone, which need no sign-in for these.
        host(&at.0).ends_with(".githubusercontent.com").then(|| (url.clone(), json!(at.0)))
    }).collect();
    // A file of the repository itself is served to a browser that is signed in, and to `gh`.
    let lead = [format!("https://github.com/{repo}/blob/"), format!("https://github.com/{repo}/raw/"), format!("https://raw.githubusercontent.com/{repo}/")];
    for url in &asked.urls {
        let Some(rest) = lead.iter().find_map(|lead| url.strip_prefix(lead.as_str())) else { continue };
        if let Some(at) = file_at(repo, rest.split(['?', '#']).next().unwrap_or_default()).await {
            found.insert(url.clone(), json!(at));
        }
    }
    Ok(json!({ "at": found }))
}

fn host(url: &str) -> &str {
    url.strip_prefix("https://").and_then(|rest| rest.split(['/', '?', '#']).next()).unwrap_or_default()
}
/// Where a file is read from, named "branch/path": a branch's name may have slashes of its own, so each way to part them is tried.
async fn file_at(repo: &str, named: &str) -> Option<String> {
    let parts: Vec<&str> = named.trim_start_matches("refs/heads/").split('/').collect();
    if parts.iter().any(|part| part.is_empty() || part.contains("..")) {
        return None;
    }
    for at in 1..parts.len().min(5) {
        let path = format!("repos/{repo}/contents/{}?ref={}", parts[at..].join("/"), parts[..at].join("/"));
        let Ok(out) = cli::run_raw("gh", ["api", path.as_str()], Duration::from_secs(20), None, &[]).await else { continue };
        let file: Value = serde_json::from_slice(&out).ok()?;
        return file["download_url"].as_str().map(str::to_string);
    }
    None
}

/// Each picture's address in GitHub's HTML, and the one it was written with where that is another.
fn shown_pictures(html: &str) -> Vec<(String, Option<String>)> {
    let read = |tag: &str, name: &str| {
        let from = tag.find(&format!(" {name}=\""))? + name.len() + 3;
        Some(tag[from..].split('"').next()?.replace("&amp;", "&"))
    };
    html.split("<img").skip(1).filter_map(|rest| {
        let tag = rest.split('>').next()?;
        Some((read(tag, "src")?, read(tag, "data-canonical-src")))
    }).collect()
}

// MARK: Writing

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase", rename_all_fields = "camelCase")]
enum Act {
    Say { pull: String, body: String },
    /// The description, a comment or a review's words, by `kind`.
    Rewrite { kind: Kind, id: String, body: String },
    Erase { id: String },
    Close { pull: String },
    Reopen { pull: String },
    Ready { pull: String },
    Draft { pull: String },
    Merge {
        pull: String,
        head: String,
        way: String,
        headline: Option<String>,
        message: Option<String>,
        /// For one of a stack, each it merges, as the person was shown them.
        #[serde(default)]
        stack: Vec<Layer>,
    },
    AutoMerge { pull: String, head: String, way: String, headline: Option<String>, message: Option<String>, on: bool },
    Queue { pull: String, head: String, on: bool },
    UpdateBranch { pull: String, head: String, way: String },
    DeleteBranch,
    Reviewer { login: String, team: bool, on: bool },
    Assign { login: String, on: bool },
    Label { pull: String, id: String, on: bool },
    Milestone { pull: String, id: Option<String> },
    Subscribe { pull: String, on: bool },
    Lock { pull: String, on: bool, reason: Option<String> },
    Dismiss { review: String, message: String },
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum Kind { Pull, Comment, Review }
/// One of a stack and its last commit.
#[derive(Deserialize, PartialEq)]
struct Layer {
    number: u64,
    head: String,
}

const OPS: [&str; 19] = ["say", "rewrite", "erase", "close", "reopen", "ready", "draft", "merge", "autoMerge", "queue", "updateBranch", "deleteBranch", "reviewer", "assign", "label", "milestone", "subscribe", "lock", "dismiss"];
/// Whether an op is one of these; the others are of the changes.
pub(super) fn does(op: Option<&str>) -> bool {
    op.is_some_and(|op| OPS.contains(&op))
}
/// Whether an op changes what the list shows, and whether it moves the pull request between the open and the closed.
pub(super) fn tells(op: &str) -> (bool, bool) {
    let moved = matches!(op, "close" | "reopen" | "merge" | "queue");
    (moved || !matches!(op, "rewrite" | "subscribe" | "lock" | "deleteBranch"), moved)
}

fn way(way: &str) -> Result<&str> {
    if matches!(way, "MERGE" | "SQUASH" | "REBASE") { Ok(way) } else { bail!("Unknown merge method: {way}") }
}
/// The commit's words, for a merge that makes one.
fn worded(mut input: Value, way: &str, headline: Option<String>, message: Option<String>) -> Value {
    if way != "REBASE" {
        if let Some(headline) = headline.filter(|line| !line.trim().is_empty()) {
            input["commitHeadline"] = json!(headline);
            input["commitBody"] = json!(message.unwrap_or_default());
        }
    }
    input
}
fn login(login: &str) -> Result<&str> {
    let plain = |byte: u8| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'[' | b']');
    if !login.is_empty() && login.bytes().all(plain) { Ok(login) } else { bail!("That is no one's name.") }
}

pub(super) async fn write(app: &AppState, repo: &str, number: u64, params: Value) -> Result<Value> {
    match serde_json::from_value(params)? {
        Act::Say { pull, body } => mutate("addComment", "AddCommentInput", json!({ "subjectId": pull, "body": said(&body)? })).await?,
        Act::Rewrite { kind, id, body } => match kind {
            // A description may be left empty.
            Kind::Pull => mutate("updatePullRequest", "UpdatePullRequestInput", json!({ "pullRequestId": id, "body": body })).await?,
            Kind::Comment => mutate("updateIssueComment", "UpdateIssueCommentInput", json!({ "id": id, "body": said(&body)? })).await?,
            Kind::Review => mutate("updatePullRequestReview", "UpdatePullRequestReviewInput", json!({ "pullRequestReviewId": id, "body": said(&body)? })).await?,
        },
        Act::Erase { id } => mutate("deleteIssueComment", "DeleteIssueCommentInput", json!({ "id": id })).await?,
        Act::Close { pull } => mutate("closePullRequest", "ClosePullRequestInput", json!({ "pullRequestId": pull })).await?,
        Act::Reopen { pull } => mutate("reopenPullRequest", "ReopenPullRequestInput", json!({ "pullRequestId": pull })).await?,
        Act::Ready { pull } => mutate("markPullRequestReadyForReview", "MarkPullRequestReadyForReviewInput", json!({ "pullRequestId": pull })).await?,
        Act::Draft { pull } => mutate("convertPullRequestToDraft", "ConvertPullRequestToDraftInput", json!({ "pullRequestId": pull })).await?,
        Act::Merge { pull, head, way: by, headline, message, stack: shown } => {
            let by = way(&by)?;
            let now = stack(repo, number).await?;
            // That way of merging is told no commit to expect, so they are looked at here.
            let merges: Vec<Layer> = items(&now["entries"]).filter(|entry| entry["position"].as_u64() <= now["position"].as_u64() && entry["state"] != "merged")
                .filter_map(|entry| Some(Layer { number: entry["number"].as_u64()?, head: entry["head"].as_str()?.to_owned() })).collect();
            if merges != shown {
                bail!("The stack has changed since it was shown. Look at it again, then merge.");
            }
            // One of a stack merges those under it too, which only the other way of merging does.
            if !now.is_null() {
                return Ok(json!({ "mergeOutcome": merge(app, repo, number, &by.to_lowercase()).await? }));
            }
            let input = json!({ "pullRequestId": pull, "expectedHeadOid": oid(Some(&head))?, "mergeMethod": by });
            mutate("mergePullRequest", "MergePullRequestInput", worded(input, by, headline, message)).await?;
        }
        Act::AutoMerge { pull, head, way: by, headline, message, on } => {
            if on {
                let by = way(&by)?;
                let input = json!({ "pullRequestId": pull, "expectedHeadOid": oid(Some(&head))?, "mergeMethod": by });
                mutate("enablePullRequestAutoMerge", "EnablePullRequestAutoMergeInput", worded(input, by, headline, message)).await?;
            } else {
                mutate("disablePullRequestAutoMerge", "DisablePullRequestAutoMergeInput", json!({ "pullRequestId": pull })).await?;
            }
        }
        Act::Queue { pull, head, on } => {
            if on {
                mutate("enqueuePullRequest", "EnqueuePullRequestInput", json!({ "pullRequestId": pull, "expectedHeadOid": oid(Some(&head))? })).await?;
            } else {
                mutate("dequeuePullRequest", "DequeuePullRequestInput", json!({ "id": pull })).await?;
            }
        }
        Act::UpdateBranch { pull, head, way } => {
            let way = if way == "REBASE" { "REBASE" } else { "MERGE" };
            mutate("updatePullRequestBranch", "UpdatePullRequestBranchInput", json!({ "pullRequestId": pull, "expectedHeadOid": oid(Some(&head))?, "updateMethod": way })).await?;
        }
        Act::DeleteBranch => {
            // The pull request's own branch, whatever the app names, and never while it is open.
            let answer = ask("query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){state viewerCanDeleteHeadRef headRef{id}}}}", place(repo, number)?).await?;
            let now = &answer["repository"]["pullRequest"];
            if now["state"] == "OPEN" || now["viewerCanDeleteHeadRef"] != true || now["headRef"]["id"].is_null() {
                bail!("This branch cannot be deleted.");
            }
            mutate("deleteRef", "DeleteRefInput", json!({ "refId": now["headRef"]["id"] })).await?;
        }
        Act::Reviewer { login: who, team, on } => {
            // GitHub names a team "owner/team", and takes the second part alone.
            let (field, who) = if team { ("team_reviewers", login(who.rsplit('/').next().unwrap_or_default())?) } else { ("reviewers", login(&who)?) };
            rest(if on { "POST" } else { "DELETE" }, &format!("repos/{repo}/pulls/{number}/requested_reviewers"), json!({ field: [who] })).await?;
        }
        Act::Assign { login: who, on } => {
            rest(if on { "POST" } else { "DELETE" }, &format!("repos/{repo}/issues/{number}/assignees"), json!({ "assignees": [login(&who)?] })).await?;
        }
        Act::Label { pull, id, on } => {
            let (name, kind) = if on { ("addLabelsToLabelable", "AddLabelsToLabelableInput") } else { ("removeLabelsFromLabelable", "RemoveLabelsFromLabelableInput") };
            mutate(name, kind, json!({ "labelableId": pull, "labelIds": [id] })).await?;
        }
        Act::Milestone { pull, id } => mutate("updatePullRequest", "UpdatePullRequestInput", json!({ "pullRequestId": pull, "milestoneId": id })).await?,
        Act::Subscribe { pull, on } => mutate("updateSubscription", "UpdateSubscriptionInput", json!({ "subscribableId": pull, "state": if on { "SUBSCRIBED" } else { "UNSUBSCRIBED" } })).await?,
        Act::Lock { pull, on, reason } => {
            if on {
                mutate("lockLockable", "LockLockableInput", json!({ "lockableId": pull, "lockReason": reason })).await?;
            } else {
                mutate("unlockLockable", "UnlockLockableInput", json!({ "lockableId": pull })).await?;
            }
        }
        Act::Dismiss { review, message } => mutate("dismissPullRequestReview", "DismissPullRequestReviewInput", json!({ "pullRequestReviewId": review, "message": said(&message)? })).await?,
    }
    Ok(json!({}))
}

#[cfg(test)]
mod tests {
    use super::super::changes::tests::{inputs, script};
    use super::*;

    fn app(dir: &std::path::Path) -> AppState {
        AppState::new(crate::Database::open(dir).unwrap(), None)
    }
    fn page(told: Vec<Value>, next: bool) -> Value {
        json!({ "nodes": told, "pageInfo": { "hasNextPage": next, "endCursor": "c1" } })
    }
    fn threads() -> Value {
        json!({ "data": { "repository": { "pullRequest": { "reviews": { "nodes": [] }, "reviewThreads": { "nodes": [{ "id": "T1", "comments": { "nodes": [] },
            "top": { "nodes": [{ "diffHunk": "@@ -1 +1 @@\n+a", "pullRequestReview": { "id": "R1" } }] } }], "pageInfo": { "hasNextPage": false } } } } } })
    }

    #[tokio::test]
    async fn a_conversation_is_all_that_happened_and_where_it_stands() {
        let first = json!({ "data": { "viewer": { "login": "me" }, "repository": { "viewerPermission": "TRIAGE", "viewerDefaultMergeMethod": "SQUASH", "mergeCommitAllowed": false, "squashMergeAllowed": true, "rebaseMergeAllowed": true, "autoMergeAllowed": true,
            "pullRequest": { "id": "P", "tip": { "nodes": [{ "commit": { "statusCheckRollup": { "state": "FAILURE", "contexts": { "totalCount": 3, "nodes": [
                { "__typename": "CheckRun", "name": "test", "status": "COMPLETED", "conclusion": "FAILURE", "isRequired": true, "detailsUrl": "https://x/1", "checkSuite": { "app": { "name": "GitHub Actions" }, "workflowRun": { "event": "push", "workflow": { "name": "CI" } } } },
                { "__typename": "CheckRun", "name": "lint", "status": "IN_PROGRESS", "startedAt": "0001-01-01T00:00:00Z" },
                { "__typename": "StatusContext", "context": "deploy", "state": "SUCCESS", "description": "Done", "targetUrl": "https://x/3" }] } } } }] } } } } });
        let begun = json!({ "data": { "repository": { "pullRequest": { "timelineItems": page(vec![json!({ "id": "C1" })], true) } } } });
        let more = json!({ "data": { "repository": { "pullRequest": { "timelineItems": page(vec![json!({ "id": "C2" })], false) } } } });
        // What happened, with its further pages, and the threads are asked for beside the head.
        let runner = script(vec![("stackEntry", json!({ "data": { "repository": { "pullRequest": { "stackEntry": { "position": 1 }, "stack": { "number": 3, "size": 1, "baseRefName": "main",
            "entries": { "nodes": [{ "position": 1, "pullRequest": { "number": 7, "title": "One", "state": "OPEN" } }] } } } } } })), ("graphql", first), ("graphql", begun), ("graphql", more), ("graphql", threads())]);
        let said = cli::scoped(runner, conversation("o/r", 7)).await.unwrap();
        assert_eq!((&said["told"], &said["toldTruncated"]), (&json!([{ "id": "C1" }, { "id": "C2" }]), &json!(false)));
        assert_eq!((&said["ways"], &said["way"], &said["canWrite"], &said["canTriage"]), (&json!(["SQUASH", "REBASE"]), &json!("SQUASH"), &json!(false), &json!(true)));
        assert_eq!((&said["threads"][0]["diffHunk"], &said["threads"][0]["review"]), (&json!("@@ -1 +1 @@\n+a"), &json!("R1")));
        assert_eq!((&said["stackUnknown"], &said["stack"]["position"], &said["stack"]["entries"][0]["number"]), (&json!(false), &json!(1), &json!(7)));
        let checks = &said["checks"];
        assert_eq!((&checks["state"], &checks["count"]), (&json!("FAILURE"), &json!(3)));
        assert_eq!(checks["all"][0], json!({ "name": "test", "group": "CI", "event": "push", "state": "bad", "required": true, "words": null, "url": "https://x/1", "from": null, "to": null }));
        assert_eq!((&checks["all"][1]["state"], &checks["all"][1]["from"]), (&json!("running"), &Value::Null));
        assert_eq!((&checks["all"][2]["name"], &checks["all"][2]["state"], &checks["all"][2]["words"]), (&json!("deploy"), &json!("good"), &json!("Done")));
        assert!(said["pull"]["tip"].is_null());
    }

    #[tokio::test]
    async fn a_description_is_asked_for_by_itself() {
        let runner = script(vec![("graphql", json!({ "data": { "repository": { "pullRequest": { "id": "P", "body": "Why" } } } })), ("graphql", json!({ "data": { "repository": { "pullRequest": null } } }))]);
        let (said, gone) = cli::scoped(runner.clone(), async { (description("o/r", 7).await, description("o/r", 8).await) }).await;
        assert_eq!(said.unwrap(), json!({ "pull": { "id": "P", "body": "Why" } }));
        assert!(gone.is_err());
        let query = inputs(&runner)[0].1["query"].as_str().unwrap().to_owned();
        assert!(query.contains(&opening()) && !query.contains("isMinimized") && !query.contains("timelineItems") && !query.contains("statusCheckRollup"));
    }

    #[tokio::test]
    async fn pictures_are_read_from_githubs_hosts() {
        let html = r#"<p><a href="x"><img width="9" src="https://private-user-images.githubusercontent.com/1/2-af1d5a16-8556-4bd3.png?jwt=a&amp;b=c" alt="s"></a>
            <img src="https://camo.githubusercontent.com/0a/0b" data-canonical-src="https://example.com/a.png"></p>"#;
        let runner = script(vec![("graphql", json!({ "data": { "node": { "bodyHTML": html } } }))]);
        let urls = ["https://github.com/user-attachments/assets/af1d5a16-8556-4bd3", "https://example.com/a.png", "https://example.com/b.png"];
        let said = cli::scoped(runner, pictures("o/r", json!({ "node": "C1", "urls": urls }))).await.unwrap();
        assert_eq!(said["at"], json!({ (urls[0]): "https://private-user-images.githubusercontent.com/1/2-af1d5a16-8556-4bd3.png?jwt=a&b=c", (urls[1]): "https://camo.githubusercontent.com/0a/0b" }));
    }

    #[tokio::test]
    async fn a_picture_in_the_repository_is_found_on_its_branch() {
        let url = "https://github.com/o/r/blob/feat/new/docs/a.png?raw=true";
        let runner = std::sync::Arc::new(cli::ScriptedRunner::new().on("gh", |args| {
            let line = args.iter().map(|arg| arg.to_string_lossy()).collect::<Vec<_>>().join(" ");
            if line.contains("graphql") { return Some(Ok(json!({ "data": { "node": { "bodyHTML": "" } } }).to_string().into_bytes())) }
            line.ends_with("contents/docs/a.png?ref=feat/new").then(|| Ok(br#"{"download_url":"https://raw.githubusercontent.com/o/r/feat/new/docs/a.png?token=T"}"#.to_vec()))
        }));
        let away = "https://github.com/other/r/blob/main/a.png";
        let said = cli::scoped(runner.clone(), pictures("o/r", json!({ "node": "C1", "urls": [url, away, "https://github.com/o/r/blob/main/../../x/a.png"] }))).await.unwrap();
        assert_eq!(said["at"], json!({ (url): "https://raw.githubusercontent.com/o/r/feat/new/docs/a.png?token=T" }));
        assert_eq!(runner.asked.lock().unwrap().len(), 3);
    }

    #[tokio::test]
    async fn a_menu_offers_what_the_repository_has() {
        let runner = script(vec![("graphql", json!({ "data": { "repository": { "all": { "nodes": [{ "id": "L", "name": "bug" }] } } } }))]);
        let said = cli::scoped(runner.clone(), options("o/r", json!({ "kind": "labels", "query": " bu " }))).await.unwrap();
        assert_eq!(said, json!({ "all": [{ "id": "L", "name": "bug" }] }));
        assert_eq!(inputs(&runner)[0].1["variables"]["query"], "bu");
        assert!(options("o/r", json!({ "kind": "secrets" })).await.is_err());
    }

    /// Each thing GitHub's page can do, and what GitHub is sent for it.
    #[tokio::test]
    async fn each_thing_done_is_one_change() {
        let dir = tempfile::tempdir().unwrap();
        let app = app(dir.path());
        let head = "abcdef1234";
        for (ask, name, input) in [
            (json!({ "op": "say", "pull": "P", "body": "Hi" }), "addComment", json!({ "subjectId": "P", "body": "Hi" })),
            (json!({ "op": "rewrite", "kind": "pull", "id": "P", "body": "" }), "updatePullRequest", json!({ "pullRequestId": "P", "body": "" })),
            (json!({ "op": "rewrite", "kind": "comment", "id": "C", "body": "Hi" }), "updateIssueComment", json!({ "id": "C", "body": "Hi" })),
            (json!({ "op": "rewrite", "kind": "review", "id": "R", "body": "Hi" }), "updatePullRequestReview", json!({ "pullRequestReviewId": "R", "body": "Hi" })),
            (json!({ "op": "erase", "id": "C" }), "deleteIssueComment", json!({ "id": "C" })),
            (json!({ "op": "close", "pull": "P" }), "closePullRequest", json!({ "pullRequestId": "P" })),
            (json!({ "op": "reopen", "pull": "P" }), "reopenPullRequest", json!({ "pullRequestId": "P" })),
            (json!({ "op": "ready", "pull": "P" }), "markPullRequestReadyForReview", json!({ "pullRequestId": "P" })),
            (json!({ "op": "draft", "pull": "P" }), "convertPullRequestToDraft", json!({ "pullRequestId": "P" })),
            (json!({ "op": "autoMerge", "pull": "P", "head": head, "way": "SQUASH", "headline": "T", "message": "B", "on": true }), "enablePullRequestAutoMerge",
             json!({ "pullRequestId": "P", "expectedHeadOid": head, "mergeMethod": "SQUASH", "commitHeadline": "T", "commitBody": "B" })),
            (json!({ "op": "autoMerge", "pull": "P", "head": head, "way": "SQUASH", "on": false }), "disablePullRequestAutoMerge", json!({ "pullRequestId": "P" })),
            (json!({ "op": "queue", "pull": "P", "head": head, "on": true }), "enqueuePullRequest", json!({ "pullRequestId": "P", "expectedHeadOid": head })),
            (json!({ "op": "queue", "pull": "P", "head": head, "on": false }), "dequeuePullRequest", json!({ "id": "P" })),
            (json!({ "op": "updateBranch", "pull": "P", "head": head, "way": "REBASE" }), "updatePullRequestBranch", json!({ "pullRequestId": "P", "expectedHeadOid": head, "updateMethod": "REBASE" })),
            (json!({ "op": "label", "pull": "P", "id": "L", "on": true }), "addLabelsToLabelable", json!({ "labelableId": "P", "labelIds": ["L"] })),
            (json!({ "op": "label", "pull": "P", "id": "L", "on": false }), "removeLabelsFromLabelable", json!({ "labelableId": "P", "labelIds": ["L"] })),
            (json!({ "op": "milestone", "pull": "P", "id": null }), "updatePullRequest", json!({ "pullRequestId": "P", "milestoneId": null })),
            (json!({ "op": "subscribe", "pull": "P", "on": false }), "updateSubscription", json!({ "subscribableId": "P", "state": "UNSUBSCRIBED" })),
            (json!({ "op": "lock", "pull": "P", "on": true, "reason": "SPAM" }), "lockLockable", json!({ "lockableId": "P", "lockReason": "SPAM" })),
            (json!({ "op": "lock", "pull": "P", "on": false }), "unlockLockable", json!({ "lockableId": "P" })),
            (json!({ "op": "dismiss", "review": "R", "message": "Old" }), "dismissPullRequestReview", json!({ "pullRequestReviewId": "R", "message": "Old" })),
        ] {
            assert!(does(ask["op"].as_str()), "{ask}");
            let runner = script(vec![("graphql", json!({ "data": {} }))]);
            assert_eq!(cli::scoped(runner.clone(), write(&app, "o/r", 7, ask)).await.unwrap(), json!({}));
            let asked = inputs(&runner);
            assert!(asked.len() == 1 && asked[0].1["query"].as_str().unwrap().contains(&format!("{{{name}(")), "{name}");
            assert_eq!(asked[0].1["variables"]["input"], input, "{name}");
        }
        for (ask, line, input) in [
            (json!({ "op": "reviewer", "login": "ann", "team": false, "on": true }), "--method POST repos/o/r/pulls/7/requested_reviewers", json!({ "reviewers": ["ann"] })),
            (json!({ "op": "reviewer", "login": "o/core", "team": true, "on": false }), "--method DELETE repos/o/r/pulls/7/requested_reviewers", json!({ "team_reviewers": ["core"] })),
            (json!({ "op": "assign", "login": "ann", "on": false }), "--method DELETE repos/o/r/issues/7/assignees", json!({ "assignees": ["ann"] })),
        ] {
            let runner = script(vec![("api", json!({}))]);
            cli::scoped(runner.clone(), write(&app, "o/r", 7, ask)).await.unwrap();
            let asked = inputs(&runner);
            assert!(asked[0].0.contains(line), "{}", asked[0].0);
            assert_eq!(asked[0].1, input);
        }
        for bad in [json!({ "op": "say", "pull": "P", "body": " " }), json!({ "op": "assign", "login": "a/../b", "on": true }), json!({ "op": "updateBranch", "pull": "P", "head": "main", "way": "MERGE" }),
                    json!({ "op": "autoMerge", "pull": "P", "head": head, "way": "FORCE", "on": true })] {
            assert!(cli::scoped(script(vec![]), write(&app, "o/r", 7, bad.clone())).await.is_err(), "{bad}");
        }
    }

    #[tokio::test]
    async fn a_merge_is_of_the_commit_that_was_read() {
        let dir = tempfile::tempdir().unwrap();
        let app = app(dir.path());
        let ask = |way: &str| json!({ "op": "merge", "pull": "P", "head": "abcdef1234", "way": way, "headline": "Title (#7)", "message": "Body" });
        let alone = json!({ "data": { "repository": { "pullRequest": { "stack": null, "stackEntry": null } } } });
        for (way, words) in [("SQUASH", true), ("REBASE", false)] {
            let runner = script(vec![("graphql", alone.clone()), ("graphql", json!({ "data": {} }))]);
            cli::scoped(runner.clone(), write(&app, "o/r", 7, ask(way))).await.unwrap();
            let input = &inputs(&runner)[1].1["variables"]["input"];
            assert_eq!((&input["expectedHeadOid"], &input["mergeMethod"]), (&json!("abcdef1234"), &json!(way)));
            assert_eq!(input["commitHeadline"] == "Title (#7)", words);
        }
        // A stack is merged as it was shown, or not at all.
        let layer = |position: u64, state: &str| json!({ "position": position, "pullRequest": { "number": position + 5, "state": state, "headRefOid": format!("head{position}") } });
        let stacked = json!({ "data": { "repository": { "pullRequest": { "stackEntry": { "position": 2 }, "stack": { "number": 1, "size": 3, "baseRefName": "main", "entries": { "nodes": [layer(1, "OPEN"), layer(2, "OPEN"), layer(3, "OPEN")] } } } } } });
        for (shown, merges) in [(json!([{ "number": 6, "head": "head1" }, { "number": 7, "head": "head2" }]), true), (json!([{ "number": 6, "head": "older" }, { "number": 7, "head": "head2" }]), false), (json!([]), false)] {
            let runner = script(vec![("stackEntry", stacked.clone()), ("stackEntry", stacked.clone()), ("mergeCommitAllowed", json!({ "mergeCommitAllowed": true, "squashMergeAllowed": true, "rebaseMergeAllowed": true })), ("merge-async", json!({ "status": "merged" }))]);
            let answer = cli::scoped(runner.clone(), write(&app, "o/r", 7, with(ask("SQUASH"), json!({ "stack": shown })))).await;
            assert_eq!((answer.is_ok(), inputs(&runner).iter().any(|(line, _)| line.contains("merge-async"))), (merges, merges), "{shown}: {answer:?}");
        }
        // One that cannot be read is not merged.
        let runner = script(vec![("graphql", json!({ "errors": [{ "message": "No" }] }))]);
        assert!(cli::scoped(runner.clone(), write(&app, "o/r", 7, ask("MERGE"))).await.is_err());
        assert_eq!(inputs(&runner).len(), 1);
    }

    #[tokio::test]
    async fn only_a_finished_pull_requests_own_branch_is_deleted() {
        let dir = tempfile::tempdir().unwrap();
        let app = app(dir.path());
        let now = |state: &str| json!({ "data": { "repository": { "pullRequest": { "state": state, "viewerCanDeleteHeadRef": true, "headRef": { "id": "REF" } } } } });
        let runner = script(vec![("graphql", now("OPEN"))]);
        assert!(cli::scoped(runner.clone(), write(&app, "o/r", 7, json!({ "op": "deleteBranch" }))).await.is_err());
        assert_eq!(inputs(&runner).len(), 1);
        let runner = script(vec![("graphql", now("MERGED")), ("graphql", json!({ "data": {} }))]);
        cli::scoped(runner.clone(), write(&app, "o/r", 7, json!({ "op": "deleteBranch" }))).await.unwrap();
        assert_eq!(inputs(&runner)[1].1["variables"]["input"], json!({ "refId": "REF" }));
    }
}
