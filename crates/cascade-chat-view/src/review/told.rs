//! What the Summary tab shows, without its drawing: the conversation as the backend tells it (`pull_requests/conversation.rs`),
//! its rows, what each thing that happened is called, how a merge stands, and GitHub's own Markdown made ready for the kit's.
use super::data::*;
use serde::Deserialize;
use serde_json::Value;

#[derive(Deserialize, Default, Clone, PartialEq, Debug)]
#[serde(rename_all = "camelCase", default)]
pub struct Label { pub id: String, pub name: String, pub color: String, pub description: String }
#[derive(Deserialize, Default, Clone, PartialEq, Debug)]
#[serde(rename_all = "camelCase", default)]
pub struct Milestone { pub id: String, pub title: String, pub url: String }
/// An issue or another pull request.
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Issue { #[serde(rename = "__typename")] pub kind: String, pub number: u64, pub title: String, pub url: String, pub state: String, pub state_reason: String, pub is_draft: bool, pub repository: Repository }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Asked { pub requested_reviewer: Option<Person> }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Verdict { pub state: String, pub author: Option<Person> }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct AutoMerge { pub merge_method: String, pub enabled_by: Option<Person> }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(default)]
pub struct Queued { pub position: usize }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Brief {
    #[serde(flatten)] pub said: Comment,
    pub title: String, pub state: String, pub is_draft: bool, pub merged_at: String, pub closed_at: String, pub locked: bool, pub merged_by: Option<Person>, pub head_ref_name: String, pub base_ref_name: String, pub head_ref_oid: String,
    pub is_cross_repository: bool, pub head_repository: Option<Repository>, pub mergeable: String, pub merge_state_status: String, pub review_decision: String, pub viewer_can_close: bool, pub viewer_can_reopen: bool,
    pub viewer_can_update_branch: bool, pub viewer_can_enable_auto_merge: bool, pub viewer_can_disable_auto_merge: bool, pub viewer_can_merge_as_admin: bool, pub viewer_can_delete_head_ref: bool, pub viewer_can_subscribe: bool,
    pub viewer_subscription: String, pub is_merge_queue_enabled: bool, pub is_in_merge_queue: bool, pub merge_queue_entry: Option<Queued>, pub auto_merge_request: Option<AutoMerge>, pub assignees: Many<Person>, pub labels: Many<Label>,
    pub milestone: Option<Milestone>, pub review_requests: Many<Asked>, pub latest_reviews: Many<Verdict>, pub latest_opinionated_reviews: Many<Verdict>, pub closing_issues_references: Many<Issue>, pub participants: Many<Person>,
    pub merge_headline: String, pub merge_body: String, pub squash_headline: String, pub squash_body: String,
}
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(default)]
pub struct Check { pub name: String, pub group: String, pub event: String, pub state: String, pub required: bool, pub words: String, pub url: String, pub from: String, pub to: String }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(default)]
pub struct Checks { pub state: String, pub count: usize, pub all: Vec<Check> }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Dismissed { pub author: Option<Person>, pub url: String }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Rolled { pub state: String, pub environment_url: String }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Deployment { pub environment: String, pub latest_status: Rolled }
/// One thing that happened, of any kind: each fills the fields it has.
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Event {
    #[serde(rename = "__typename")] pub kind: String, #[serde(flatten)] pub said: Comment, pub state: String, pub submitted_at: String, pub commit: Commit, pub actor: Option<Person>, pub label: Label, pub subject: Option<Person>, pub source: Issue,
    pub previous_ref_name: String, pub current_ref_name: String, pub head_ref_name: String, pub previous_title: String, pub current_title: String, pub merge_ref_name: String, pub milestone_title: String, pub lock_reason: String, pub reason: String,
    pub dismissal_message: String, pub review: Dismissed, pub deployment: Deployment, pub deleted_comment_author: Option<Person>, pub before_commit: Commit, pub after_commit: Commit,
}
#[derive(Deserialize, Default, Clone)]
#[serde(rename_all = "camelCase", default)]
pub struct Talk {
    /// Only the description is here yet; the rest is being read.
    #[serde(skip)] pub brief: bool,
    /// Seconds for which GitHub's allowance is too low to read again unasked.
    pub rest: u64,
    pub pull: Brief, pub viewer: Person, pub can_write: bool, pub can_triage: bool, pub ways: Vec<String>, pub way: String, pub told: Vec<Event>, pub told_truncated: bool, pub checks: Checks, pub threads: Vec<Thread>, pub pending: Option<Pending>, pub stack: Option<Stack>, pub stack_unknown: bool,
}
/// Pull requests built one on another, the first on `base_branch`.
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Stack { pub size: usize, pub position: usize, pub base_branch: String, pub entries: Vec<Layer> }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Layer { pub position: usize, pub number: u64, pub head: String, pub title: String, pub url: String, pub state: String, pub is_draft: bool, pub mergeability: String, pub merge_state_status: String }
impl Stack {
    /// What merging this one merges: itself and all under it that are not merged yet.
    pub fn merges(&self) -> Vec<&Layer> { self.entries.iter().filter(|l| l.position <= self.position && l.state != "merged").collect() }
    /// Why one under it keeps it from being merged.
    pub fn blocker(&self) -> Option<String> {
        self.merges().into_iter().filter(|l| l.position < self.position).find_map(|l| {
            let why = if l.state == "closed" { "is closed without being merged" } else if l.is_draft { "is still a draft" }
                else if l.mergeability == "conflicting" || ["BLOCKED", "DIRTY"].contains(&l.merge_state_status.as_str()) { "is not ready to merge" } else { return None };
            Some(format!("#{} {why}.", l.number))
        })
    }
}
/// Without what is null, which each type has its own word for.
pub fn bare(value: Value) -> Value {
    match value {
        Value::Object(all) => Value::Object(all.into_iter().filter(|(_, v)| !v.is_null()).map(|(k, v)| (k, bare(v))).collect()),
        Value::Array(all) => Value::Array(all.into_iter().map(bare).collect()),
        other => other,
    }
}

// MARK: Rows

#[derive(Clone, PartialEq, Debug)]
pub enum Entry { Body, Said(usize), Review(usize), Commits(Vec<usize>), Event(Vec<usize>), Merge, Say, Side, Wait }
impl Entry {
    /// What it is, whatever its place.
    pub fn key(&self, talk: &Talk) -> String {
        match self {
            Self::Body => "body".into(), Self::Merge => "merge".into(), Self::Say => "say".into(), Self::Side => "side".into(), Self::Wait => "wait".into(),
            Self::Said(ix) | Self::Review(ix) => talk.told[*ix].said.id.clone(),
            Self::Commits(all) | Self::Event(all) => all.iter().map(|ix| talk.told[*ix].said.id.as_str()).collect::<Vec<_>>().join("+"),
        }
    }
}
/// Events told in one line: of the same person, one after another, and of kinds that go together.
fn together(a: &Event, b: &Event) -> bool {
    let kin = |kind: &str| match kind { "LabeledEvent" | "UnlabeledEvent" => 1, "ReviewRequestedEvent" => 2, "ReviewRequestRemovedEvent" => 3, "AssignedEvent" => 4, "UnassignedEvent" => 5, _ => 0 };
    kin(&a.kind) > 0 && kin(&a.kind) == kin(&b.kind) && a.actor.as_ref().map(|p| &p.login) == b.actor.as_ref().map(|p| &p.login) && span(&a.said.created_at, &b.said.created_at).is_some_and(|s| s < 3600)
}
pub fn rows(talk: &Talk, narrow: bool) -> Vec<Entry> {
    if talk.brief { return vec![Entry::Body, Entry::Wait] }
    let mut out = vec![Entry::Body];
    for (ix, event) in talk.told.iter().enumerate() {
        match event.kind.as_str() {
            "IssueComment" => out.push(Entry::Said(ix)),
            // One that only answered in other threads is told by them.
            "PullRequestReview" => if event.state != "COMMENTED" || !event.said.body.trim().is_empty() || talk.threads.iter().any(|t| t.review == event.said.id) { out.push(Entry::Review(ix)) },
            "PullRequestCommit" => match out.last_mut() { Some(Entry::Commits(all)) => all.push(ix), _ => out.push(Entry::Commits(vec![ix])) },
            _ => match out.last_mut() { Some(Entry::Event(all)) if together(&talk.told[all[0]], event) => all.push(ix), _ => out.push(Entry::Event(vec![ix])) },
        }
    }
    out.extend([Entry::Merge, Entry::Say]);
    if narrow { out.push(Entry::Side) }
    out
}

// MARK: What happened

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Tone { Plain, Good, Bad, Done }
#[derive(Clone, PartialEq, Debug)]
pub enum Bit { Text(String), Strong(String), Struck(String), Branch(String), Sha(String, String), Chip(Label), Issue(u64, String, String, String), Link(String, String) }

/// An event's icon, its colour and its words, in GitHub's.
pub fn sentence(events: &[&Event]) -> (&'static str, Tone, Vec<Bit>) {
    use Bit::*;
    let Some(e) = events.first() else { return ("comment", Tone::Plain, Vec::new()) };
    let t = |words: &str| Text(words.into());
    let name = |p: &Option<Person>| Strong(p.as_ref().map_or("ghost".into(), |p| p.login.clone()));
    let sha = |c: &Commit| Sha(c.abbreviated_oid.clone(), c.url.clone());
    let issue = |i: &super::told::Issue| Issue(i.number, i.title.clone(), i.url.clone(), i.repository.name_with_owner.clone());
    let people = |lead: &str| { let mut out = vec![Text(lead.into())]; for (n, e) in events.iter().enumerate() { if n > 0 { out.push(Text(if n + 1 == events.len() { "and".into() } else { ",".into() })) } out.push(name(&e.subject)) } out };
    let own = |e: &Event| e.actor.is_some() && e.actor.as_ref().map(|p| &p.login) == e.subject.as_ref().map(|p| &p.login);
    let what = if e.source.kind == "PullRequest" { "a pull request" } else { "an issue" };
    let (icon, tone, words) = match e.kind.as_str() {
        "HeadRefForcePushedEvent" => ("repo-push", Tone::Plain, vec![t("force-pushed the branch from"), sha(&e.before_commit), t("to"), sha(&e.after_commit)]),
        "BaseRefForcePushedEvent" => ("repo-push", Tone::Plain, vec![t("force-pushed the base branch from"), sha(&e.before_commit), t("to"), sha(&e.after_commit)]),
        "BaseRefChangedEvent" => ("git-branch", Tone::Plain, vec![t("changed the base branch from"), Branch(e.previous_ref_name.clone()), t("to"), Branch(e.current_ref_name.clone())]),
        "AutomaticBaseChangeSucceededEvent" => ("git-branch", Tone::Plain, vec![t("automatically changed the base branch from"), Branch(e.previous_ref_name.clone()), t("to"), Branch(e.current_ref_name.clone())]),
        "HeadRefDeletedEvent" => ("git-branch", Tone::Plain, vec![t("deleted the"), Branch(e.head_ref_name.clone()), t("branch")]),
        "HeadRefRestoredEvent" => ("git-branch", Tone::Plain, vec![t("restored the head branch")]),
        "ClosedEvent" => ("git-pull-request-closed", Tone::Bad, vec![t("closed this")]),
        "ReopenedEvent" => ("git-pull-request", Tone::Good, vec![t("reopened this")]),
        "MergedEvent" => ("git-merge", Tone::Done, vec![t("merged commit"), sha(&e.commit), t("into"), Branch(e.merge_ref_name.clone())]),
        "RenamedTitleEvent" => ("pencil", Tone::Plain, vec![t("changed the title"), Struck(e.previous_title.clone()), Strong(e.current_title.clone())]),
        "LabeledEvent" | "UnlabeledEvent" => {
            let some = |kind: &str, lead: &str| {
                let chips: Vec<Bit> = events.iter().filter(|e| e.kind == kind).map(|e| Chip(e.label.clone())).collect();
                let end = if chips.len() == 1 { "label" } else { "labels" };
                (!chips.is_empty()).then(|| [vec![Text(lead.into())], chips, vec![Text(end.into())]].concat())
            };
            let (added, removed) = (some("LabeledEvent", "added the"), some("UnlabeledEvent", "removed the"));
            let and = added.is_some() && removed.is_some();
            ("tag", Tone::Plain, [added.unwrap_or_default(), if and { vec![t("and")] } else { vec![] }, removed.unwrap_or_default()].concat())
        }
        "AssignedEvent" => ("person", Tone::Plain, if events.len() == 1 && own(e) { vec![t("self-assigned this")] } else { people("assigned") }),
        "UnassignedEvent" => ("person", Tone::Plain, if events.len() == 1 && own(e) { vec![t("removed their assignment")] } else { people("unassigned") }),
        "ReviewRequestedEvent" => ("eye", Tone::Plain, if events.len() == 1 && own(e) { vec![t("self-requested a review")] } else { people("requested a review from") }),
        "ReviewRequestRemovedEvent" => ("eye", Tone::Plain, if events.len() == 1 && own(e) { vec![t("removed their request for review")] } else { people("removed the request for review from") }),
        "ReviewDismissedEvent" => ("x", Tone::Plain, vec![t("dismissed"), name(&e.review.author), Link("’s stale review".into(), e.review.url.clone())]),
        "ReadyForReviewEvent" => ("eye", Tone::Plain, vec![t("marked this pull request as ready for review")]),
        "ConvertToDraftEvent" => ("git-pull-request-draft", Tone::Plain, vec![t("marked this pull request as draft")]),
        "AddedToStackEvent" => ("versions", Tone::Plain, vec![t("added this pull request to a stack")]),
        "RemovedFromStackEvent" => ("versions", Tone::Plain, vec![t("removed this pull request from a stack")]),
        "MilestonedEvent" => ("milestone", Tone::Plain, vec![t("added this to the"), Strong(e.milestone_title.clone()), t("milestone")]),
        "DemilestonedEvent" => ("milestone", Tone::Plain, vec![t("removed this from the"), Strong(e.milestone_title.clone()), t("milestone")]),
        "LockedEvent" => ("lock", Tone::Plain, if e.lock_reason.is_empty() { vec![t("locked and limited conversation to collaborators")] } else { vec![t("locked as"), Strong(e.lock_reason.to_lowercase().replace('_', "-")), t("and limited conversation to collaborators")] }),
        "UnlockedEvent" => ("unlock", Tone::Plain, vec![t("unlocked this conversation")]),
        "CrossReferencedEvent" => ("cross-reference", Tone::Plain, vec![t(if e.source.kind == "PullRequest" { "mentioned this pull request in" } else { "mentioned this pull request in issue" }), issue(&e.source)]),
        "ReferencedEvent" => ("git-commit", Tone::Plain, vec![t("added a commit that referenced this pull request"), Link(e.commit.message_headline.clone(), e.commit.url.clone()), sha(&e.commit)]),
        "ConnectedEvent" => ("cross-reference", Tone::Plain, vec![t(&format!("linked {what} that may be closed by this pull request")), issue(&e.source)]),
        "DisconnectedEvent" => ("cross-reference", Tone::Plain, vec![t(&format!("removed a link to {what}")), issue(&e.source)]),
        "AutoMergeEnabledEvent" => ("git-merge", Tone::Plain, vec![t("enabled auto-merge")]),
        "AutoSquashEnabledEvent" => ("git-merge", Tone::Plain, vec![t("enabled auto-merge (squash)")]),
        "AutoRebaseEnabledEvent" => ("git-merge", Tone::Plain, vec![t("enabled auto-merge (rebase)")]),
        "AutoMergeDisabledEvent" => ("git-merge", Tone::Plain, vec![t("disabled auto-merge")]),
        "AddedToMergeQueueEvent" => ("git-merge", Tone::Plain, vec![t("added this pull request to the merge queue")]),
        "RemovedFromMergeQueueEvent" => ("git-merge", Tone::Plain, vec![t(&if e.reason.is_empty() { "removed this pull request from the merge queue".into() } else { format!("removed this pull request from the merge queue: {}", e.reason.to_lowercase().replace('_', " ")) })]),
        "CommentDeletedEvent" => ("trash", Tone::Plain, vec![t("deleted a comment from"), name(&e.deleted_comment_author)]),
        "DeployedEvent" => {
            let mut words = vec![t("deployed to"), Strong(e.deployment.environment.clone())];
            if !e.deployment.latest_status.environment_url.is_empty() { words.push(Link("View deployment".into(), e.deployment.latest_status.environment_url.clone())) }
            ("rocket", Tone::Plain, words)
        }
        _ => ("dot-fill", Tone::Plain, vec![t("updated this pull request")]),
    };
    (icon, tone, [vec![name(&e.actor)], words].concat())
}
/// What a review came to, and its icon.
pub fn verdict(state: &str) -> (&'static str, Tone, &'static str) {
    match state {
        "APPROVED" => ("check", Tone::Good, "approved these changes"),
        "CHANGES_REQUESTED" => ("file-diff", Tone::Bad, "requested changes"),
        "DISMISSED" => ("eye", Tone::Plain, "left a review, which was dismissed"),
        "PENDING" => ("eye", Tone::Plain, "started a review"),
        _ => ("eye", Tone::Plain, "reviewed"),
    }
}

// MARK: Merging

/// How a merge stands: which of GitHub's words the merge box has.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Stand { Merged, Closed, Queued, Draft, Checking, Conflicts, Blocked, Behind, Ready }
impl Talk {
    pub fn stand(&self) -> Stand {
        let p = &self.pull;
        match (p.state.as_str(), p.mergeable.as_str(), p.merge_state_status.as_str()) {
            ("MERGED", ..) => Stand::Merged, ("CLOSED", ..) => Stand::Closed,
            _ if p.is_in_merge_queue => Stand::Queued, _ if p.is_draft => Stand::Draft,
            (_, "CONFLICTING", _) | (_, _, "DIRTY") => Stand::Conflicts,
            (_, "UNKNOWN" | "", _) | (_, _, "UNKNOWN") => Stand::Checking,
            (_, _, "BLOCKED") => Stand::Blocked, (_, _, "BEHIND") => Stand::Behind,
            _ => Stand::Ready,
        }
    }
    /// The way of merging a press goes by: the one chosen, else the reader's last on GitHub, else the first there is.
    pub fn way_of<'a>(&'a self, chosen: Option<&'a str>) -> &'a str {
        let there = |way: &str| self.ways.iter().any(|w| w == way);
        chosen.filter(|w| there(w)).or(Some(self.way.as_str()).filter(|w| there(w))).or(self.ways.first().map(String::as_str)).unwrap_or("MERGE")
    }
    /// Whether the merge button may be pressed; `force` is an administrator's word that the rules may be passed over.
    /// Nothing under it keeps it from being merged, and what is under it is known.
    pub fn clear(&self) -> bool { !self.stack_unknown && self.stack.as_ref().is_none_or(|s| s.blocker().is_none()) }
    /// Whether it can be put into the branch's merge queue, where GitHub has it wait for what it needs.
    pub fn may_queue(&self) -> bool { self.can_write && self.pull.is_merge_queue_enabled && self.clear() && matches!(self.stand(), Stand::Ready | Stand::Blocked | Stand::Behind) }
    /// What a merge is of: each pull request it merges and its last commit.
    pub fn commits(&self) -> Vec<(u64, String)> {
        match &self.stack { Some(stack) => stack.merges().iter().map(|l| (l.number, l.head.clone())).collect(), None => vec![(0, self.pull.head_ref_oid.clone())] }
    }
    pub fn may_merge(&self, force: bool) -> bool { self.can_write && self.clear() && !self.ways.is_empty() && (self.stand() == Stand::Ready || (force && self.pull.viewer_can_merge_as_admin && matches!(self.stand(), Stand::Blocked | Stand::Behind))) }
    /// Everyone asked for a review or who gave one, each once, with how theirs stands: "" while it is waited for.
    pub fn reviewers(&self) -> Vec<(Person, String)> {
        let mut out: Vec<(Person, String)> = self.pull.review_requests.nodes.iter().filter_map(|r| Some((r.requested_reviewer.clone()?, String::new()))).collect();
        let own = self.pull.said.who();
        // A verdict stands over a comment made after it.
        for v in self.pull.latest_opinionated_reviews.nodes.iter().chain(&self.pull.latest_reviews.nodes) {
            let Some(who) = v.author.as_ref().filter(|w| w.login != own && v.state != "PENDING") else { continue };
            if !out.iter().any(|(p, _)| p.login == who.login) { out.push((who.clone(), v.state.clone())) }
        }
        out
    }
}
/// The checks in GitHub's words: a title, how many of each, and whether they are good, bad or neither yet.
pub fn summed(checks: &Checks) -> (&'static str, String, Tone) {
    let n = |state: &str| checks.all.iter().filter(|c| c.state == state).count();
    let (bad, off, running, queued, skipped, neutral, good) = (n("bad"), n("cancelled"), n("running"), n("queued"), n("skipped"), n("neutral"), n("good"));
    let parts: Vec<String> = [(off, "cancelled"), (bad, "failing"), (running, "in progress"), (queued, "queued"), (neutral, "neutral"), (skipped, "skipped"), (good, "successful")].iter().filter(|(n, _)| *n > 0).map(|(n, word)| format!("{n} {word}")).collect();
    let total = parts.len();
    let mut words = parts.join(", ");
    if let Some(at) = words.rfind(", ").filter(|_| total > 1) { words.replace_range(at..at + 2, " and ") }
    let words = format!("{words} check{}", if checks.count.max(checks.all.len()) == 1 { "" } else { "s" });
    let words = if checks.count > checks.all.len() { format!("{words} (the first {} of {})", checks.all.len(), checks.count) } else { words };
    if bad + off > 0 { (if good + neutral + skipped + running + queued == 0 { "All checks have failed" } else { "Some checks were not successful" }, words, Tone::Bad) }
    else if running + queued > 0 { ("Some checks haven’t completed yet", words, Tone::Plain) }
    else { ("All checks have passed", words, Tone::Good) }
}
/// How long a check took.
pub fn took(from: &str, to: &str) -> Option<String> {
    let s = span(from, to)?;
    Some(match s { 0..60 => format!("{s}s"), 60..3600 => format!("{}m {}s", s / 60, s % 60), _ => format!("{}h {}m", s / 3600, s % 3600 / 60) })
}

// MARK: The lines a comment is on

/// A line of a thread's hunk: its kind, its number on each side, and its words.
#[derive(Clone, PartialEq, Debug)]
pub struct Line { pub kind: u8, pub old: Option<usize>, pub new: Option<usize>, pub text: String }
/// The end of the hunk a thread was begun on, which its last line ends: all lines it is about, or four.
pub fn hunk(thread: &Thread) -> Vec<Line> {
    let mut lines = thread.diff_hunk.lines();
    let Some((mut old, mut new)) = lines.next().filter(|l| l.starts_with("@@")).map(starts) else { return Vec::new() };
    let mut out = Vec::new();
    for line in lines {
        let (kind, text) = match line.as_bytes().first() { Some(k @ (b'+' | b'-' | b' ')) => (*k, line[1..].to_string()), Some(b'\\') => continue, _ => (b' ', line.to_string()) };
        out.push(Line { kind, old: (kind != b'+').then_some(old), new: (kind != b'-').then_some(new), text });
        old += (kind != b'+') as usize;
        new += (kind != b'-') as usize;
    }
    let about = match (thread.start_line, thread.line) { (Some(a), Some(b)) if b >= a => b - a + 1, _ => 1 };
    let keep = about.max(4).min(out.len());
    out.split_off(out.len() - keep)
}

// MARK: Markdown

const EMOJI: &[(&str, &str)] = &[("+1", "👍"), ("-1", "👎"), ("tada", "🎉"), ("rocket", "🚀"), ("eyes", "👀"), ("heart", "❤️"), ("warning", "⚠️"), ("white_check_mark", "✅"), ("heavy_check_mark", "✔️"), ("x", "❌"), ("bug", "🐛"), ("sparkles", "✨"), ("memo", "📝"),
    ("fire", "🔥"), ("bulb", "💡"), ("lock", "🔒"), ("construction", "🚧"), ("recycle", "♻️"), ("arrow_up", "⬆️"), ("arrow_down", "⬇️"), ("point_up", "☝️"), ("point_right", "👉"), ("robot", "🤖"), ("information_source", "ℹ️"), ("red_circle", "🔴"), ("green_circle", "🟢"),
    ("yellow_circle", "🟡"), ("large_blue_circle", "🔵"), ("smile", "😄"), ("thinking", "🤔"), ("pray", "🙏"), ("clap", "👏"), ("100", "💯"), ("zap", "⚡"), ("package", "📦"), ("hourglass", "⌛"), ("question", "❓"), ("exclamation", "❗"), ("link", "🔗"), ("mag", "🔍"), ("wrench", "🔧"), ("ship", "🚢")];

/// The run of a fence's marks a line begins with.
fn marks(line: &str) -> (u8, usize) {
    let mark = line.bytes().next().unwrap_or(0);
    if mark == b'`' || mark == b'~' { (mark, line.bytes().take_while(|b| *b == mark).count()) } else { (0, 0) }
}
/// Follows a line into or out of a fence, and says whether it is code or a fence's own.
fn fenced(line: &str, fence: &mut Option<(u8, usize)>) -> bool {
    let line = line.trim_start().trim_start_matches("> ").trim_start();
    let (mark, n) = marks(line);
    match *fence {
        Some((m, least)) => { if mark == m && n >= least && line[n..].trim().is_empty() { *fence = None } true }
        None if n >= 3 && !(mark == b'`' && line[n..].contains('`')) => { *fence = Some((mark, n)); true }
        None => false,
    }
}
/// GitHub's Markdown as the kit's reads it: its HTML as Markdown or gone, a line's end as one, and people, issues and addresses of
/// GitHub's as links. `repo` is the repository's address.
pub fn clean(text: &str, repo: &str) -> String {
    let (mut out, mut fence, mut hidden, mut links) = (String::new(), None, false, Vec::new());
    for line in text.lines() {
        if !hidden && fenced(line, &mut fence) { out.push_str(line); out.push('\n'); continue }
        let made = inline(line, &mut hidden, &mut links, repo);
        let made = made.trim_end();
        out.push_str(made);
        out.push_str(if made.trim().is_empty() { "\n" } else { "  \n" });
    }
    out
}
fn inline(line: &str, hidden: &mut bool, links: &mut Vec<String>, repo: &str) -> String {
    let (mut out, mut at, mut depth) = (String::new(), 0, 0usize);
    let take = |from: usize, f: &dyn Fn(char) -> bool| line[from..].find(|c| !f(c)).map_or(line.len(), |n| from + n);
    while at < line.len() {
        let rest = &line[at..];
        if *hidden { match rest.find("-->") { Some(n) => { at += n + 3; *hidden = false } None => break } continue }
        let first = rest.chars().next().unwrap();
        let edge = at == 0 || line[..at].ends_with(|c: char| c.is_whitespace() || c == '(');
        match first {
            '\\' if rest.len() > 1 => { let n = 1 + rest[1..].chars().next().unwrap().len_utf8(); out.push_str(&rest[..n]); at += n; continue }
            '`' => {
                let (_, n) = marks(rest);
                // Code to its end, or marks that open nothing.
                let mut end = n;
                while let Some(next) = rest[end..].find('`') { let (_, m) = marks(&rest[end + next..]); end += next + m; if m == n { break } }
                let whole = end > n && rest[..end].ends_with(&rest[..n]) && !rest[..end - n].ends_with('`');
                let to = if whole { end } else { n };
                out.push_str(&rest[..to]);
                at += to;
                continue
            }
            '<' => {
                if rest.starts_with("<!--") { *hidden = true; at += 4; continue }
                if (rest.starts_with("<http") || rest.starts_with("<mailto:")) && let Some(end) = rest.find('>') { out.push_str(&rest[..=end]); at += end + 1; continue }
                if let Some((made, n)) = tag(rest, links) { out.push_str(&made); at += n; continue }
            }
            '[' => depth += 1,
            ']' => {
                depth = depth.saturating_sub(1);
                if rest.starts_with("](") {
                    let mut open = 0;
                    let end = rest[1..].find(|c| { if c == '(' { open += 1 } else if c == ')' { open -= 1 } open == 0 });
                    if let Some(end) = end { out.push_str(&rest[..end + 2]); at += end + 2; continue }
                }
            }
            'h' if depth == 0 && edge && links.is_empty() && (rest.starts_with("https://") || rest.starts_with("http://")) => {
                let end = take(at, &|c| !c.is_whitespace() && !matches!(c, '<' | ')' | '|'));
                let url = &line[at..end];
                out.push_str(&short(url, repo).map_or(url.to_string(), |name| format!("[{name}]({url})")));
                at = end;
                continue
            }
            '#' | '@' if depth == 0 && edge && !repo.is_empty() && links.is_empty() => {
                let end = take(at + 1, &|c| if first == '#' { c.is_ascii_digit() } else { c.is_ascii_alphanumeric() || c == '-' });
                let (name, next) = (&line[at + 1..end], line[end..].chars().next());
                if !name.is_empty() && name.len() < 40 && !next.is_some_and(|c| c.is_alphanumeric() || matches!(c, '_' | '/' | '@')) {
                    let url = if first == '#' { format!("{repo}/issues/{name}") } else { format!("https://github.com/{name}") };
                    out.push_str(&format!("[{first}{name}]({url})"));
                    at = end;
                    continue
                }
            }
            ':' => if let Some(end) = rest[1..].find(':') && let Some((name, glyph)) = EMOJI.iter().find(|(name, _)| *name == &rest[1..=end]) { out.push_str(glyph); at += name.len() + 2; continue },
            _ => {}
        }
        out.push(first);
        at += first.len_utf8();
    }
    out
}
/// An issue's or a pull request's address as GitHub writes it.
fn short(url: &str, repo: &str) -> Option<String> {
    let rest = url.strip_prefix("https://github.com/")?;
    let parts: Vec<&str> = rest.split('/').collect();
    let [owner, name, "pull" | "issues", number] = parts[..] else { return None };
    if number.is_empty() || !number.bytes().all(|b| b.is_ascii_digit()) { return None }
    Some(if repo.ends_with(&format!("/{owner}/{name}")) { format!("#{number}") } else { format!("{owner}/{name}#{number}") })
}
/// A tag's Markdown and its length; none for what is no tag GitHub shows.
fn tag(rest: &str, links: &mut Vec<String>) -> Option<(String, usize)> {
    let close = rest.starts_with("</");
    let from = 1 + close as usize;
    let end = from + rest[from..].find(|c: char| !c.is_ascii_alphanumeric()).unwrap_or(rest.len() - from);
    let name = rest[from..end].to_ascii_lowercase();
    if name.is_empty() || !rest[end..].starts_with(|c: char| c.is_whitespace() || matches!(c, '/' | '>')) { return None }
    let mut quote = None;
    let stop = rest[end..].find(|c| { match (quote, c) { (None, '"' | '\'') => quote = Some(c), (Some(q), c) if q == c => quote = None, _ => {} } c == '>' && quote.is_none() })? + end;
    let held = &rest[end..stop];
    let attr = |want: &str| {
        let lower = held.to_ascii_lowercase();
        let at = lower.match_indices(&format!("{want}=")).find(|(at, _)| lower[..*at].ends_with(char::is_whitespace))?.0 + want.len() + 1;
        let value = &held[at..];
        Some(match value.chars().next()? { q @ ('"' | '\'') => value[1..].split(q).next()?, _ => value.split_whitespace().next()? }.replace("&amp;", "&"))
    };
    let made = match (name.as_str(), close) {
        ("br", _) => "  \n".into(),
        ("hr", _) => "\n\n---\n\n".into(),
        ("img", _) => {
            let width = attr("width").map(|w| w.trim_end_matches("px").to_string()).filter(|w| w.trim_end_matches('%').parse::<f32>().is_ok_and(|n| n > 0.)).map(|w| format!("#width={w}")).unwrap_or_default();
            attr("src").map(|src| format!("![{}]({src}{width})", attr("alt").unwrap_or_default().replace(['[', ']'], ""))).unwrap_or_default()
        }
        ("video", false) => attr("src").map(|src| format!("[Video]({src})")).unwrap_or_default(),
        ("a", false) => { let to = attr("href"); links.push(to.clone().unwrap_or_default()); if to.is_some() { "[".into() } else { String::new() } }
        ("a", true) => match links.pop() { Some(to) if !to.is_empty() => format!("]({to})"), _ => String::new() },
        ("b" | "strong", _) => "**".into(), ("i" | "em", _) => "*".into(), ("del" | "s" | "strike", _) => "~~".into(), ("code" | "kbd" | "tt" | "samp", _) => "`".into(),
        ("h1" | "h2" | "h3" | "h4" | "h5" | "h6", false) => format!("\n{} ", "#".repeat((name.as_bytes()[1] - b'0') as usize)),
        ("h1" | "h2" | "h3" | "h4" | "h5" | "h6", true) | ("p" | "blockquote" | "ul" | "ol" | "tr", true) => "\n\n".into(),
        ("li", false) => "\n- ".into(), ("td" | "th", true) => " ".into(),
        ("p" | "div" | "span" | "sub" | "sup" | "ins" | "u" | "center" | "picture" | "source" | "section" | "blockquote" | "ul" | "ol" | "li" | "table" | "thead" | "tbody" | "tr" | "td" | "th" | "video" | "small" | "font" | "details" | "summary" | "q" | "var" | "mark" | "g" | "figure" | "figcaption", _) => String::new(),
        _ => return None,
    };
    Some((made, stop + 1))
}
/// The part of a text that a `<details>` at its start folds: its title, its words and its length.
pub fn folded(text: &str) -> Option<(String, String, usize)> {
    let lower = text.to_ascii_lowercase();
    let (mut depth, mut at) = (0usize, 0);
    let end = loop {
        let open = lower[at..].find("<details").map(|n| at + n);
        let close = lower[at..].find("</details>").map(|n| at + n)?;
        if let Some(open) = open.filter(|open| *open < close) { depth += 1; at = open + 8 } else { depth = depth.checked_sub(1)?; at = close + 10; if depth == 0 { break close } }
    };
    let from = text.find('>')? + 1;
    let (title, inner) = match lower.get(from..end)?.find("<summary") {
        Some(open) => {
            let words = from + open + text[from + open..end].find('>')? + 1;
            let stop = words + lower[words..end].find("</summary>")?;
            (text[words..stop].trim().to_string(), &text[stop + 10..end])
        }
        None => ("Details".into(), text.get(from..end)?),
    };
    Some((title, inner.to_string(), end + 10))
}
/// The addresses of a text's pictures, in the Markdown `clean` makes.
pub fn pictures(text: &str) -> Vec<String> {
    let mut fence = None;
    let mut out: Vec<String> = Vec::new();
    for line in text.lines() {
        if fenced(line, &mut fence) { continue }
        for part in line.split("![").skip(1) {
            let Some(url) = part.find("](").and_then(|at| part[at + 2..].split([')', ' ']).next()) else { continue };
            let url = address(url);
            if url.starts_with("https://") && !out.iter().any(|had| had == url) { out.push(url.into()) }
        }
    }
    out
}
/// A picture's address without the width `clean` tells after it.
pub fn address(url: &str) -> &str { url.split("#width=").next().unwrap_or(url) }
/// Where the marks of a text's task boxes are, a fence's lines and what is commented out left out, as `clean` leaves them.
fn boxes(text: &str) -> Vec<usize> {
    let (mut fence, mut hidden, mut at, mut out) = (None, false, 0, Vec::new());
    for line in text.split_inclusive('\n') {
        if hidden || !fenced(line, &mut fence) {
            // What is shown of the line begins after a comment that ends in it.
            let mut shown = line;
            loop {
                if hidden { match shown.find("-->") { Some(n) => { shown = &shown[n + 3..]; hidden = false } None => { shown = ""; break } } }
                match shown.trim_start().strip_prefix("<!--") { Some(rest) => { shown = rest; hidden = true } None => break }
            }
            inline(shown, &mut hidden, &mut Vec::new(), "");
            let bare = shown.trim_start_matches([' ', '\t', '>']);
            let mark = bare.strip_prefix(['-', '*', '+']).or_else(|| bare.trim_start_matches(|c: char| c.is_ascii_digit()).strip_prefix(['.', ')']).filter(|_| bare.starts_with(|c: char| c.is_ascii_digit())));
            if let Some(rest) = mark.map(str::trim_start).filter(|r| ["[ ] ", "[x] ", "[X] "].iter().any(|b| r.starts_with(b))) { out.push(at + line.len() - rest.len() + 1) }
        }
        at += line.len();
    }
    out
}
/// How many task boxes a text has before a place in it.
pub fn boxes_before(text: &str, at: usize) -> usize { boxes(text).iter().filter(|b| **b < at).count() }
/// A body with its nth task box on or off.
pub fn toggled(body: &str, nth: usize, on: bool) -> Option<String> {
    let at = *boxes(body).get(nth)?;
    let mut out = body.to_string();
    out.replace_range(at..at + 1, if on { "x" } else { " " });
    Some(out)
}
/// A title without its marks and tags.
pub fn plain(text: &str) -> String {
    let made: Vec<String> = text.lines().map(|line| inline(line, &mut false, &mut Vec::new(), "")).collect();
    made.join(" ").replace(['*', '`', '#'], "").split_whitespace().collect::<Vec<_>>().join(" ")
}
