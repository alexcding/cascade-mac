//! What GitHub's "Conversation" page does, done to the Summary tab.
use super::super::told::*;
use super::*;
// The changes have a comment and a thread of their own, which are the same here.
use core::prelude::v1::test;

const REPO: &str = "https://github.com/o/r";

fn told(kind: &str, id: &str, more: Value) -> Value {
    let mut it = json!({ "__typename": kind, "id": id, "createdAt": "2026-12-20T10:00:00Z", "actor": { "login": "bob" } });
    it.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
    it
}
fn words(kind: &str, id: &str, body: &str, more: Value) -> Value {
    let mut it = told(kind, id, comment(id, body));
    it.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
    it
}
fn talk(all: Vec<Value>) -> Value {
    let mut pull = json!({ "id": "PR", "databaseId": 1, "url": "https://github.com/o/r/pull/1", "title": "A title", "body": "What it does", "state": "OPEN", "isDraft": false, "createdAt": "2026-12-20T10:00:00Z", "author": { "login": "ann" }, "headRefName": "topic", "baseRefName": "main", "headRefOid": "oid3",
        "reviewRequests": { "nodes": [] }, "assignees": { "nodes": [] }, "labels": { "nodes": [] }, "participants": { "totalCount": 1, "nodes": [{ "login": "ann" }] } });
    let may = json!({ "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "viewerCanUpdate": true, "viewerCanReact": true, "viewerCanClose": true, "viewerCanSubscribe": true, "viewerSubscription": "SUBSCRIBED", "mergedAt": null, "milestone": null,
        "mergeHeadline": "Merge pull request #1 from o/topic", "mergeBody": "A title", "squashHeadline": "A title (#1)", "squashBody": "* one\n* two" });
    pull.as_object_mut().unwrap().extend(may.as_object().unwrap().clone());
    json!({ "viewer": { "login": "me", "avatarUrl": "https://avatars.githubusercontent.com/u/1" }, "canWrite": true, "canTriage": true, "ways": ["MERGE", "SQUASH", "REBASE"], "way": "MERGE", "told": all, "threads": [], "pending": null,
        "checks": { "state": null, "count": 0, "all": [] }, "pull": pull })
}
fn read(value: Value) -> Talk { serde_json::from_value(bare(value)).unwrap() }
fn pull(more: Value) -> Value { let mut t = talk(vec![]); t["pull"].as_object_mut().unwrap().extend(more.as_object().unwrap().clone()); t }

impl Page {
    fn summary(cx: &mut TestAppContext, data: Value) -> Self {
        let mut it = Self::bare(cx, "");
        it.asked.borrow_mut().clear();
        it.page.update(it.cx, |page, cx| { page.data = None; page.loading = false; page.show(true, cx) });
        it.answer("pullRequests.conversation", data);
        it.cx.simulate_resize(size(px(1340.), px(3000.)));
        it.draw();
        it
    }
    /// Answers what was written, and gives the conversation that is read after it.
    fn done(&mut self, then: Value) { self.answer("pullRequests.write", json!({})); self.answer("pullRequests.conversation", then) }
    fn wait(&mut self, seconds: u64) { self.cx.executor().advance_clock(std::time::Duration::from_secs(seconds)); self.draw() }
}

// MARK: Its words

#[test]
fn githubs_markdown_is_read_as_the_kits() {
    for (from, to) in [
        ("one\ntwo", "one  \ntwo  \n"), ("a <!-- gone --> b", "a  b  \n"), ("<!-- a\nb -->c", "\nc  \n"), ("```\n<b>@me #1\n```", "```\n<b>@me #1\n```\n"),
        ("<b>x</b> <em>y</em> <kbd>k</kbd>", "**x** *y* `k`  \n"), ("Vec<T> a < b", "Vec<T> a < b  \n"), ("<img width=\"300\" alt=\"A [b]\" src=\"https://x/a.png?a=1&amp;b=2\" />", "![A b](https://x/a.png?a=1&b=2#width=300)  \n"),
        ("<a href=\"https://x/y\">go @me</a>", "[go @me](https://x/y)  \n"), ("hi @ann, see #12.", "hi [@ann](https://github.com/ann), see [#12](https://github.com/o/r/issues/12).  \n"),
        ("a@b.com `@me` \\#1 #12a @a/b", "a@b.com `@me` \\#1 #12a @a/b  \n"), ("[see #1](https://x/@me)", "[see #1](https://x/@me)  \n"), (":rocket: :nothing: 10:30:20", "🚀 :nothing: 10:30:20  \n"),
        ("https://github.com/o/r/pull/3 https://github.com/a/b/issues/4", "[#3](https://github.com/o/r/pull/3) [a/b#4](https://github.com/a/b/issues/4)  \n"), ("https://x/#1", "https://x/#1  \n"), ("``a ` @b`` é @é", "``a ` @b`` é @é  \n"),
    ] { assert_eq!(clean(from, REPO), to, "{from}") }
}
#[test]
fn what_is_folded_is_taken_out_whole() {
    let body = "before\n<details open>\n<summary>One <b>two</b></summary>\n\nin <details><summary>deep</summary>x</details>\n</details> after\n```\n<details>\n```";
    assert_eq!(pieces(body), [Piece::Text("before\n".into()), Piece::Fold("One <b>two</b>".into(), "\n\nin <details><summary>deep</summary>x</details>\n".into()), Piece::Text(" after\n```\n<details>\n```\n".into())]);
    assert_eq!(plain("One <b>two</b> `x`"), "One two x");
    assert_eq!(pieces("<details><summary>never shut\ntext"), [Piece::Text("<details><summary>never shut\ntext\n".into())]);
    assert_eq!(pieces("```md\n```suggestion\nx\n```"), [Piece::Text("```md\n```suggestion\nx\n```\n".into())], "one in code is code");
}
#[test]
fn task_boxes_are_counted_where_they_are() {
    let body = "- [ ] a\n```\n- [ ] code\n```\n1. [x] b\n> - [ ] c\nno [ ] d";
    assert_eq!(toggled(body, 1, false).unwrap(), body.replace("1. [x]", "1. [ ]"));
    assert_eq!(toggled(body, 2, true).unwrap(), body.replace("> - [ ]", "> - [x]"));
    assert_eq!(toggled(body, 3, true), None);
    // As a template has them: what is commented out is not seen, nor counted.
    let body = "<!--\n- [ ] example\n```\n--> \n<!-- a --> - [ ] one\n- [ ] two <!-- and\n- [ ] gone -->\n- [ ] three";
    for (n, (from, to)) in [("- [ ] one", "- [x] one"), ("- [ ] two", "- [x] two"), ("- [ ] three", "- [x] three")].into_iter().enumerate() { assert_eq!(toggled(body, n, true).unwrap(), body.replace(from, to)) }
    assert_eq!(boxes_before(&clean(body, REPO), usize::MAX), 3);
}
#[test]
fn pictures_are_found_in_words_and_not_in_code() {
    assert_eq!(pictures(&clean("![a](https://x/a.png \"t\") ![b](https://x/a.png) <img src='https://x/c' width=50%>\n```\n![d](https://x/d)\n```\n![e](http://x/e)", REPO)), ["https://x/a.png", "https://x/c"]);
}
#[test]
fn each_thing_that_happened_has_githubs_words() {
    let say = |all: Vec<Value>| {
        let talk = read(talk(all));
        let (icon, _, bits) = sentence(&talk.told.iter().collect::<Vec<_>>());
        let text: Vec<String> = bits.into_iter().map(|bit| match bit { Bit::Text(t) | Bit::Strong(t) | Bit::Branch(t) | Bit::Struck(t) | Bit::Sha(t, _) | Bit::Link(t, _) => t, Bit::Chip(l) => l.name, Bit::Issue(n, title, ..) => format!("{title} #{n}") }).collect();
        (icon, text.join(" "))
    };
    let label = |kind: &str, name: &str| told(kind, name, json!({ "label": { "name": name, "color": "ff0000" } }));
    let to = |kind: &str, name: &str| told(kind, name, json!({ "subject": { "login": name } }));
    let issue = json!({ "source": { "__typename": "Issue", "number": 4, "title": "Broken", "url": "u", "repository": { "nameWithOwner": "o/r" } } });
    for (all, icon, words) in [
        (vec![label("LabeledEvent", "bug"), label("LabeledEvent", "ui"), label("UnlabeledEvent", "old")], "tag", "bob added the bug ui labels and removed the old label"),
        (vec![to("AssignedEvent", "bob")], "person", "bob self-assigned this"), (vec![to("AssignedEvent", "ann"), to("AssignedEvent", "cat")], "person", "bob assigned ann and cat"),
        (vec![to("ReviewRequestedEvent", "ann")], "eye", "bob requested a review from ann"), (vec![to("ReviewRequestRemovedEvent", "ann")], "eye", "bob removed the request for review from ann"),
        (vec![told("ClosedEvent", "a", json!({}))], "git-pull-request-closed", "bob closed this"), (vec![told("ReopenedEvent", "a", json!({}))], "git-pull-request", "bob reopened this"),
        (vec![told("MergedEvent", "a", json!({ "mergeRefName": "main", "commit": { "abbreviatedOid": "abc" } }))], "git-merge", "bob merged commit abc into main"),
        (vec![told("RenamedTitleEvent", "a", json!({ "previousTitle": "Old", "currentTitle": "New" }))], "pencil", "bob changed the title Old New"),
        (vec![told("HeadRefForcePushedEvent", "a", json!({ "beforeCommit": { "abbreviatedOid": "abc" }, "afterCommit": { "abbreviatedOid": "def" } }))], "repo-push", "bob force-pushed the branch from abc to def"),
        (vec![told("BaseRefChangedEvent", "a", json!({ "previousRefName": "main", "currentRefName": "dev" }))], "git-branch", "bob changed the base branch from main to dev"),
        (vec![told("HeadRefDeletedEvent", "a", json!({ "headRefName": "topic" }))], "git-branch", "bob deleted the topic branch"),
        (vec![told("ReviewDismissedEvent", "a", json!({ "dismissalMessage": "Old", "review": { "author": { "login": "ann" } } }))], "x", "bob dismissed ann ’s stale review"),
        (vec![told("ConvertToDraftEvent", "a", json!({}))], "git-pull-request-draft", "bob marked this pull request as draft"), (vec![told("ReadyForReviewEvent", "a", json!({}))], "eye", "bob marked this pull request as ready for review"),
        (vec![told("LockedEvent", "a", json!({ "lockReason": "OFF_TOPIC" }))], "lock", "bob locked as off-topic and limited conversation to collaborators"),
        (vec![told("CrossReferencedEvent", "a", issue.clone())], "cross-reference", "bob mentioned this pull request in issue Broken #4"),
        (vec![told("ConnectedEvent", "a", issue)], "cross-reference", "bob linked an issue that may be closed by this pull request Broken #4"),
        (vec![told("MilestonedEvent", "a", json!({ "milestoneTitle": "v1" }))], "milestone", "bob added this to the v1 milestone"), (vec![told("AutoSquashEnabledEvent", "a", json!({}))], "git-merge", "bob enabled auto-merge (squash)"),
        (vec![told("DeployedEvent", "a", json!({ "deployment": { "environment": "production", "latestStatus": null } }))], "rocket", "bob deployed to production"), (vec![told("SomethingNewEvent", "a", json!({}))], "dot-fill", "bob updated this pull request"),
        (vec![with(told("ClosedEvent", "a", json!({})), "/actor", Value::Null)], "git-pull-request-closed", "ghost closed this"),
    ] { assert_eq!(say(all), (icon, words.to_string())) }
}
#[test]
fn rows_gather_what_goes_together() {
    let label = |id: &str, at: &str, who: &str| told("LabeledEvent", id, json!({ "createdAt": at, "actor": { "login": who } }));
    let mut data = talk(vec![told("PullRequestCommit", "1", json!({ "commit": { "oid": "a" } })), told("PullRequestCommit", "2", json!({ "commit": { "oid": "b" } })), words("IssueComment", "C", "Hi", json!({})),
        label("L1", "2026-12-20T10:00:00Z", "bob"), label("L2", "2026-12-20T10:00:09Z", "bob"), label("L3", "2026-12-20T10:00:10Z", "ann"), label("L4", "2026-12-22T10:00:00Z", "ann"),
        words("PullRequestReview", "R0", "", json!({ "state": "COMMENTED" })), words("PullRequestReview", "R1", "", json!({ "state": "APPROVED" })), words("PullRequestReview", "R2", "", json!({ "state": "COMMENTED" }))]);
    data["threads"] = json!([{ "id": "T", "review": "R2" }]);
    let data = read(data);
    assert_eq!(rows(&data, false), [Entry::Body, Entry::Commits(vec![0, 1]), Entry::Said(2), Entry::Event(vec![3, 4]), Entry::Event(vec![5]), Entry::Event(vec![6]), Entry::Review(8), Entry::Review(9), Entry::Merge, Entry::Say]);
    assert_eq!(rows(&data, true).last(), Some(&Entry::Side));
}
#[test]
fn a_merge_stands_as_github_says() {
    for (more, stand, plain, forced) in [
        (json!({}), Stand::Ready, true, true), (json!({ "mergeStateStatus": "UNSTABLE" }), Stand::Ready, true, true), (json!({ "isDraft": true }), Stand::Draft, false, false), (json!({ "mergeable": "CONFLICTING", "mergeStateStatus": "DIRTY" }), Stand::Conflicts, false, false),
        (json!({ "mergeable": "UNKNOWN", "mergeStateStatus": "UNKNOWN" }), Stand::Checking, false, false), (json!({ "mergeStateStatus": "BLOCKED" }), Stand::Blocked, false, true), (json!({ "mergeStateStatus": "BEHIND" }), Stand::Behind, false, true),
        (json!({ "isInMergeQueue": true }), Stand::Queued, false, false), (json!({ "state": "MERGED" }), Stand::Merged, false, false), (json!({ "state": "CLOSED" }), Stand::Closed, false, false),
    ] {
        let mut data = pull(more);
        data["pull"]["viewerCanMergeAsAdmin"] = json!(true);
        let data = read(data);
        assert_eq!((data.stand(), data.may_merge(false), data.may_merge(true)), (stand, plain, forced));
    }
    let mut data = pull(json!({ "mergeStateStatus": "BLOCKED" }));
    assert!(!read(data.clone()).may_merge(true), "no word of an administrator's");
    (data["ways"], data["way"]) = (json!(["SQUASH", "REBASE"]), json!("MERGE"));
    let data = read(data);
    assert_eq!((data.way_of(None), data.way_of(Some("REBASE")), data.way_of(Some("MERGE"))), ("SQUASH", "REBASE", "SQUASH"));
}
#[test]
fn checks_are_summed_up() {
    let sum = |states: &[&str], count: usize| { let c = Checks { count, all: states.iter().map(|s| Check { state: s.to_string(), ..Default::default() }).collect(), ..Default::default() }; let (title, words, tone) = summed(&c); (title, words, tone) };
    assert_eq!(sum(&["good", "good", "skipped"], 3), ("All checks have passed", "1 skipped and 2 successful checks".into(), Tone::Good));
    assert_eq!(sum(&["bad", "good", "running"], 3), ("Some checks were not successful", "1 failing, 1 in progress and 1 successful checks".into(), Tone::Bad));
    assert_eq!(sum(&["bad"], 1), ("All checks have failed", "1 failing check".into(), Tone::Bad));
    assert_eq!(sum(&["queued"], 200), ("Some checks haven’t completed yet", "1 queued checks (the first 1 of 200)".into(), Tone::Plain));
    assert_eq!((took("2026-12-20T10:00:00Z", "2026-12-20T10:02:05Z").as_deref(), took("", "")), (Some("2m 5s"), None));
}
#[test]
fn a_thread_shows_the_end_of_its_hunk() {
    let mut t = Thread { diff_hunk: "@@ -10,5 +10,6 @@ fn a\n one\n-two\n+2\n+3\n four\n+five\n\\ No newline at end of file".into(), line: Some(14), ..Default::default() };
    let shown = |t: &Thread| hunk(t).into_iter().map(|l| (l.kind as char, l.old, l.new, l.text)).collect::<Vec<_>>();
    assert_eq!(shown(&t), [('+', None, Some(11), "2".to_string()), ('+', None, Some(12), "3".into()), (' ', Some(12), Some(13), "four".into()), ('+', None, Some(14), "five".into())]);
    t.start_line = Some(10);
    assert_eq!(shown(&t).len(), 5, "all the lines it is about, where the hunk has them: {:?}", shown(&t));
    t.diff_hunk = String::new();
    assert!(hunk(&t).is_empty());
}
#[test]
fn reviewers_are_told_once_with_their_verdict() {
    let ann = |state: &str| json!({ "state": state, "author": { "login": "cat" } });
    let data = read(pull(json!({ "reviewRequests": { "nodes": [{ "requestedReviewer": { "login": "dan" } }, { "requestedReviewer": null }] }, "latestOpinionatedReviews": { "nodes": [ann("APPROVED"), { "state": "APPROVED", "author": { "login": "dan" } }] },
        "latestReviews": { "nodes": [ann("COMMENTED"), { "state": "COMMENTED", "author": { "login": "ann" } }] } })));
    assert_eq!(data.reviewers().iter().map(|(p, s)| (p.login.as_str(), s.as_str())).collect::<Vec<_>>(), [("dan", ""), ("cat", "APPROVED")], "asked again is waited for, and the author reviews nothing");
}

// MARK: The page

#[gpui::test]
fn the_summary_is_read_first_and_the_changes_after_it(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, talk(vec![words("IssueComment", "C1", "Hello", json!({})), told("ClosedEvent", "E1", json!({}))]));
    for row in ["row/body", "row/C1", "row/E1", "row/merge", "row/say", "side"] { assert!(p.shows(row), "{row}") }
    assert_eq!(p.times("pullRequests.changes"), 0);
    p.wait(1);
    assert_eq!(p.times("pullRequests.changes"), 1);
    p.answer("pullRequests.changes", changes(vec![]));
    p.page.update(p.cx, |page, cx| page.show(false, cx));
    p.draw();
    assert!(p.shows("leaf/package.json") && !p.shows("row/body"));
    p.page.update(p.cx, |page, cx| page.show(true, cx));
    p.draw();
    assert!(p.shows("row/body"));
    assert_eq!((p.times("pullRequests.conversation"), p.times("pullRequests.changes")), (1, 1), "neither is read again at once");
}
#[gpui::test]
fn what_is_old_is_read_again_unless_githubs_allowance_is_low(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, talk(vec![]));
    let old = |p: &mut Page| { let past = std::time::Instant::now().checked_sub(std::time::Duration::from_secs(31)).unwrap(); p.page.update(p.cx, |page, cx| { page.talked = Some(past); page.show(true, cx) }) };
    old(&mut p);
    assert_eq!(p.times("pullRequests.conversation"), 2);
    // Little is left of the hour: what is shown stands, until the person asks.
    let mut low = talk(vec![]);
    low["rest"] = json!(600);
    p.answer("pullRequests.conversation", low);
    old(&mut p);
    assert_eq!(p.times("pullRequests.conversation"), 2);
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    assert_eq!(p.times("pullRequests.conversation"), 3);
    p.answer("pullRequests.conversation", talk(vec![]));
    old(&mut p);
    assert_eq!(p.times("pullRequests.conversation"), 4, "there is enough again");
}
#[gpui::test]
fn a_spent_allowance_is_let_be(cx: &mut TestAppContext) {
    let mut p = Page::bare(cx, "");
    p.page.update(p.cx, |page, cx| page.show(true, cx));
    p.fail("pullRequests.conversation", "GitHub's rate limit for `gh` is used up until 16:26.");
    p.page.update(p.cx, |page, cx| page.show(true, cx));
    assert_eq!(p.times("pullRequests.conversation"), 1, "a look asks nothing more");
    p.click("again");
    assert_eq!(p.times("pullRequests.conversation"), 2);
}
#[gpui::test]
fn a_summary_that_cannot_be_read_says_so(cx: &mut TestAppContext) {
    let mut p = Page::bare(cx, "");
    p.page.update(p.cx, |page, cx| page.show(true, cx));
    p.fail("pullRequests.conversation", "No network");
    assert_eq!(p.read(|page, _| page.talk_failed.clone()).as_deref(), Some("No network"));
    p.click("again");
    p.answer("pullRequests.conversation", talk(vec![]));
    assert!(p.shows("row/body"));
}
#[gpui::test]
fn a_comment_is_sent_and_shown(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, talk(vec![]));
    let id = p.read(|page, _| page.editors.iter().find(|e| e.place == Place::Say).unwrap().id);
    p.click("say");
    assert_eq!(p.times("pullRequests.write"), 0, "nothing to send");
    let field = p.read(|page, _| page.editors[0].text.clone());
    p.cx.update(|window, cx| field.update(cx, |s, cx| s.focus(window, cx)));
    p.write("Nice");
    assert_eq!(p.told("writing").unwrap()["on"], true);
    p.key("cmd-enter");
    assert_eq!(p.written(), json!({ "op": "say", "pull": "PR", "body": "Nice" }));
    p.fail("pullRequests.write", "No");
    assert!(p.read(|page, cx| page.editors.iter().any(|e| e.id == id && e.error.as_deref() == Some("No") && e.text.read(cx).value() == "Nice")), "kept to try again");
    p.click("say");
    p.done(talk(vec![words("IssueComment", "C1", "Nice", json!({}))]));
    assert!(p.shows("row/C1"));
    assert!(p.read(|page, cx| page.editors.iter().all(|e| e.id != id && e.text.read(cx).value().is_empty())), "a new empty box");
}
#[gpui::test]
fn closing_says_what_is_written_first(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, talk(vec![]));
    let field = p.read(|page, _| page.editors[0].text.clone());
    p.cx.update(|window, cx| field.update(cx, |s, cx| s.focus(window, cx)));
    p.write("Bye");
    p.click("close-pull");
    assert_eq!(p.written(), json!({ "op": "say", "pull": "PR", "body": "Bye" }));
    p.answer("pullRequests.write", json!({}));
    assert_eq!(p.written(), json!({ "op": "close", "pull": "PR" }));
    p.done(pull(json!({ "state": "CLOSED", "viewerCanReopen": true, "viewerCanDeleteHeadRef": true })));
    p.click("close-pull");
    assert_eq!(p.written()["op"], "reopen");
    p.answer("pullRequests.write", json!({}));
    p.click("delete-branch"); p.click("delete-branch");
    assert_eq!(p.written(), json!({ "op": "deleteBranch" }));
}
#[gpui::test]
fn comments_are_edited_deleted_hidden_quoted_and_reacted_to(cx: &mut TestAppContext) {
    let data = || talk(vec![words("IssueComment", "C1", "One\ntwo", json!({}))]);
    let mut p = Page::summary(cx, data());
    p.click("more/C1"); p.click("edit");
    p.key("cmd-down"); p.write("!");
    p.key("cmd-enter");
    assert_eq!(p.written(), json!({ "op": "rewrite", "kind": "comment", "id": "C1", "body": "One\ntwo!" }));
    p.done(data());
    p.click("more/C1"); p.click("delete");
    assert_eq!(p.times("pullRequests.write"), 1, "asked twice");
    p.click("delete");
    assert_eq!(p.written(), json!({ "op": "erase", "id": "C1" }));
    p.done(data());
    p.click("more/C1"); p.click("hide"); p.click("OUTDATED");
    assert_eq!(p.written(), json!({ "op": "hide", "comment": "C1", "reason": "OUTDATED" }));
    p.done(talk(vec![words("IssueComment", "C1", "One", json!({ "isMinimized": true, "minimizedReason": "outdated" }))]));
    assert!(!p.shows("smile/C1"));
    p.click("show/C1");
    p.click("smile/C1"); p.click("ROCKET");
    assert_eq!(p.written(), json!({ "op": "react", "comment": "C1", "content": "ROCKET", "on": true }));
    p.done(data());
    p.click("more/C1"); p.click("quote");
    assert_eq!(p.read(|page, cx| page.editors.iter().find(|e| e.place == Place::Say).unwrap().text.read(cx).value().to_string()), "> One\n> two\n\n");
}
#[gpui::test]
fn a_description_is_rewritten_and_may_be_empty(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, talk(vec![]));
    p.click("more/PR");
    assert!(!p.shows("delete") && !p.shows("hide"));
    p.click("edit"); p.key("cmd-a"); p.key("backspace"); p.key("cmd-enter");
    assert_eq!(p.written(), json!({ "op": "rewrite", "kind": "pull", "id": "PR", "body": "" }));
}
#[gpui::test]
fn a_task_box_rewrites_the_words_it_is_in(cx: &mut TestAppContext) {
    let body = "<!-- x -->\n- [ ] a\n\n<details><summary>s</summary>\n\n- [ ] b\n- [x] c\n</details>\n";
    let mut p = Page::summary(cx, pull(json!({ "body": body })));
    let press = |p: &mut Page, key: &str, nth: usize, on: bool| {
        let key = key.to_string();
        let at = p.read(|page, _| { let text = &page.texts[&key].0; text.match_indices("- [").nth(nth).unwrap().0 + 2 });
        p.page.update(p.cx, |page, cx| page.check(Whose::Pull, "PR", &key, at, on, cx));
        p.draw();
    };
    press(&mut p, "PR/0", 0, true);
    let first = body.replace("[ ] a", "[x] a");
    assert_eq!(p.written(), json!({ "op": "rewrite", "kind": "pull", "id": "PR", "body": first }));
    press(&mut p, "PR/1/0", 1, false);
    assert_eq!(p.written()["body"], first.replace("[x] c", "[ ] c"), "with the one before, though GitHub has not answered");
}
#[gpui::test]
fn what_is_folded_opens(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, pull(json!({ "body": "<details><summary>More</summary>\n\n<details><summary>Deep</summary>x</details></details>" })));
    assert!(!p.shows("fold/PR/0/0"));
    p.click("fold/PR/0");
    assert!(p.shows("fold/PR/0/0"));
    p.click("fold/PR/0");
    assert!(!p.shows("fold/PR/0/0"));
}
#[gpui::test]
fn a_merge_is_asked_about_and_has_githubs_words(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, talk(vec![]));
    p.click("merge");
    assert_eq!(p.times("pullRequests.write"), 0);
    p.click("no-merge");
    p.click("way"); p.click("way-squash");
    p.click("merge");
    assert_eq!(p.read(|page, cx| page.title.read(cx).value().to_string()), "A title (#1)");
    p.click("confirm");
    assert_eq!(p.written(), json!({ "op": "merge", "pull": "PR", "head": "oid3", "way": "SQUASH", "headline": "A title (#1)", "message": "* one\n* two" }));
    p.click("confirm");
    assert_eq!(p.times("pullRequests.write"), 1, "sent once");
    p.fail("pullRequests.write", "Head branch was modified");
    assert!(p.read(|page, _| page.merging.is_some() && page.error.is_some()));
    p.click("confirm");
    p.done(pull(json!({ "state": "MERGED", "viewerCanDeleteHeadRef": true })));
    assert!(p.shows("delete-branch") && !p.shows("merge") && !p.shows("confirm") && !p.shows("close-pull"));
}
#[gpui::test]
fn a_rebase_has_no_words_of_its_own(cx: &mut TestAppContext) {
    let mut data = talk(vec![]);
    data["way"] = json!("REBASE");
    let mut p = Page::summary(cx, data);
    p.click("merge"); p.click("confirm");
    assert_eq!(p.written(), json!({ "op": "merge", "pull": "PR", "head": "oid3", "way": "REBASE" }));
}
#[gpui::test]
fn a_merge_that_is_blocked_waits_or_is_forced(cx: &mut TestAppContext) {
    let blocked = |more: Value| { let mut t = pull(json!({ "mergeStateStatus": "BLOCKED", "reviewDecision": "REVIEW_REQUIRED" })); t["pull"].as_object_mut().unwrap().extend(more.as_object().unwrap().clone()); t };
    let mut p = Page::summary(cx, blocked(json!({})));
    p.click("merge");
    assert!(!p.shows("confirm") && !p.shows("force"));
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    p.answer("pullRequests.conversation", blocked(json!({ "viewerCanMergeAsAdmin": true, "viewerCanEnableAutoMerge": true })));
    p.click("merge"); p.click("confirm");
    assert_eq!((p.written()["op"].clone(), p.written()["on"].clone()), (json!("autoMerge"), json!(true)));
    p.done(blocked(json!({ "viewerCanMergeAsAdmin": true, "viewerCanDisableAutoMerge": true, "autoMergeRequest": { "mergeMethod": "MERGE", "enabledBy": { "login": "me" } } })));
    p.click("no-auto");
    assert_eq!(p.written()["on"], false);
    p.done(blocked(json!({ "viewerCanMergeAsAdmin": true })));
    p.click("force"); p.click("merge"); p.click("confirm");
    assert_eq!(p.written()["op"], "merge");
}
fn stacked(second: Value, position: usize) -> Value {
    let layer = |n: usize, more: Value| { let mut l = json!({ "position": n, "number": n + 10, "head": format!("head{n}"), "title": format!("Layer {n}"), "url": format!("https://github.com/o/r/pull/{}", n + 10), "state": "open", "isDraft": false, "mergeability": "mergeable", "mergeStateStatus": "CLEAN" }); l.as_object_mut().unwrap().extend(more.as_object().unwrap().clone()); l };
    let mut data = talk(vec![told("AddedToStackEvent", "S", json!({}))]);
    data["stack"] = json!({ "number": 1, "size": 3, "position": position, "baseBranch": "main", "entries": [layer(1, json!({ "state": "merged" })), layer(2, second), layer(3, json!({}))] });
    data
}
#[test]
fn a_stack_merges_what_is_under_and_waits_for_it() {
    let numbers = |data: Value| read(data).stack.unwrap().merges().iter().map(|l| l.number).collect::<Vec<_>>();
    assert_eq!((numbers(stacked(json!({}), 3)), numbers(stacked(json!({}), 2))), (vec![12, 13], vec![12]));
    for (second, why) in [(json!({}), None), (json!({ "isDraft": true }), Some("#12 is still a draft.")), (json!({ "state": "closed" }), Some("#12 is closed without being merged.")), (json!({ "mergeStateStatus": "BLOCKED" }), Some("#12 is not ready to merge.")), (json!({ "mergeability": "conflicting" }), Some("#12 is not ready to merge."))] {
        let data = read(stacked(second.clone(), 3));
        assert_eq!((data.stack.as_ref().unwrap().blocker().as_deref(), data.may_merge(false)), (why, why.is_none()));
        assert_eq!(read(stacked(second, 1)).stack.unwrap().blocker(), None, "what is over it keeps nothing back");
    }
    let mut data = talk(vec![]);
    data["stackUnknown"] = json!(true);
    assert!(!read(data).may_merge(true));
}
#[gpui::test]
fn a_stack_is_listed_and_merged_as_one(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, stacked(json!({}), 3));
    assert!(p.shows("row/S"));
    let at = |p: &mut Page, n: usize| p.at(&format!("layer-{n}")).unwrap().top();
    assert!(at(&mut p, 13) < at(&mut p, 12) && at(&mut p, 12) < at(&mut p, 11), "the last is on top");
    p.click("layer-13");
    assert!(p.told("pull").is_none(), "this one is open");
    p.click("layer-12");
    assert_eq!(p.told("pull").unwrap()["number"], 12);
    p.click("merge"); p.click("confirm");
    assert_eq!(p.written(), json!({ "op": "merge", "pull": "PR", "head": "oid3", "way": "MERGE", "stack": [{ "number": 12, "head": "head2" }, { "number": 13, "head": "head3" }] }), "GitHub words it");
    p.done(stacked(json!({ "isDraft": true }), 3));
    p.click("merge");
    assert!(!p.shows("confirm"));
}
#[gpui::test]
fn a_threads_lines_are_coloured_behind_it_and_only_once(cx: &mut TestAppContext) {
    let on = |id: &str, line: &str| { let mut t = thread(id, 30, vec![comment(id, "Why?")]); t["diffHunk"] = json!(format!("@@ -30,1 +30,2 @@\n one\n+{line}")); t };
    let with = |threads: Vec<Value>| { let mut data = talk(vec![]); data["threads"] = json!(threads); data };
    let lit = |p: &mut Page, id: &str| p.read(|page, _| page.hunks[id].clone());
    let coloured = |lit: &Lit| lit.iter().any(|(_, styles)| !styles.is_empty());
    let mut p = Page::summary(cx, talk(vec![]));
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    let (id, said) = (p.last("pullRequests.conversation")["id"].as_u64().unwrap(), with(vec![on("T", "let one = 1")]).to_string());
    // The answer is taken with the lines plain: reading a language's rules is not waited for.
    p.page.update(p.cx, |page, cx| { page.reply(id, true, &said, cx); assert!(!page.hunks["T"].is_empty() && !coloured(&page.hunks["T"])) });
    p.draw();
    let first = lit(&mut p, "T");
    assert!(coloured(&first));
    // Read again, one is as it was, one says something else and one is new.
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    p.answer("pullRequests.conversation", with(vec![on("T", "let one = 1"), on("U", "let two = 2")]));
    assert!(Rc::ptr_eq(&first, &lit(&mut p, "T")) && coloured(&lit(&mut p, "U")));
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    p.answer("pullRequests.conversation", with(vec![on("T", "let three = 3")]));
    let now = lit(&mut p, "T");
    assert!(coloured(&now) && now.last().unwrap().0.text == "let three = 3");
    // Another look colours them anew.
    p.page.update(p.cx, |page, cx| page.look(true, "", cx));
    p.draw();
    assert!(coloured(&lit(&mut p, "T")) && lit(&mut p, "T") != now);
}
#[gpui::test]
fn a_merge_is_of_what_was_there_when_it_was_begun(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, talk(vec![]));
    p.click("merge");
    assert!(p.shows("confirm") && !p.shows("merge-these"));
    // Someone pushes while the words are written, and the page is read again.
    let moved = pull(json!({ "headRefOid": "oid4" }));
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    p.answer("pullRequests.conversation", moved);
    p.click("confirm");
    assert_eq!(p.times("pullRequests.write"), 0, "nobody has looked at those");
    p.click("merge-these"); p.click("confirm");
    assert_eq!((&p.written()["op"], &p.written()["head"]), (&json!("merge"), &json!("oid4")));
}
#[gpui::test]
fn what_is_under_keeps_a_stack_out_of_the_queue_too(cx: &mut TestAppContext) {
    let with = |mut data: Value, more: Value| { data["pull"].as_object_mut().unwrap().extend(more.as_object().unwrap().clone()); data };
    let queue = json!({ "isMergeQueueEnabled": true });
    let mut p = Page::summary(cx, with(stacked(json!({ "isDraft": true }), 3), queue.clone()));
    p.click("merge");
    assert!(!p.shows("confirm") && p.times("pullRequests.write") == 0);
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    p.answer("pullRequests.conversation", with(stacked(json!({}), 3), queue));
    p.click("merge"); p.click("confirm");
    assert_eq!((&p.written()["op"], p.written()["stack"].as_array().unwrap().len()), (&json!("merge"), 2), "it goes with those under it");
    // Nor is a stack set to merge by itself.
    let data = read(with(stacked(json!({}), 3), json!({ "mergeStateStatus": "BLOCKED", "viewerCanEnableAutoMerge": true })));
    assert!(!data.may_merge(false) && !data.may_queue());
}
#[gpui::test]
fn a_closed_pull_requests_branch_is_deleted_only_when_asked_twice(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, pull(json!({ "state": "CLOSED", "viewerCanDeleteHeadRef": true })));
    p.click("delete-branch");
    assert_eq!(p.times("pullRequests.write"), 0);
    p.click("delete-branch");
    assert_eq!(p.written()["op"], "deleteBranch");
}
#[gpui::test]
fn those_who_cannot_write_are_offered_no_merge(cx: &mut TestAppContext) {
    let mut data = pull(json!({ "viewerCanClose": false, "locked": true }));
    (data["canWrite"], data["canTriage"]) = (json!(false), json!(false));
    let mut p = Page::summary(cx, data);
    for gone in ["merge", "close-pull", "say", "lock", "pick/label", "pick/reviewer", "draft"] { assert!(!p.shows(gone), "{gone}") }
}
#[gpui::test]
fn drafts_branches_behind_and_queues_have_their_buttons(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, pull(json!({ "isDraft": true })));
    assert!(!p.shows("merge") && !p.shows("draft"));
    p.click("ready");
    assert_eq!(p.written(), json!({ "op": "ready", "pull": "PR" }));
    p.done(pull(json!({ "mergeStateStatus": "BEHIND", "viewerCanUpdateBranch": true })));
    p.click("draft");
    assert_eq!(p.written()["op"], "draft");
    p.answer("pullRequests.write", json!({}));
    p.click("update-way"); p.click("by-rebase");
    assert_eq!(p.written(), json!({ "op": "updateBranch", "pull": "PR", "head": "oid3", "way": "REBASE" }));
    p.done(pull(json!({ "isMergeQueueEnabled": true, "mergeStateStatus": "BLOCKED" })));
    let read = p.times("pullRequests.conversation");
    p.wait(4);
    assert_eq!(p.times("pullRequests.conversation"), read + 1, "GitHub makes the commit a little later");
    p.answer("pullRequests.conversation", pull(json!({ "isMergeQueueEnabled": true, "mergeStateStatus": "BLOCKED" })));
    p.click("merge");
    assert_eq!(p.written(), json!({ "op": "queue", "pull": "PR", "head": "oid3", "on": true }));
    p.done(pull(json!({ "isInMergeQueue": true, "mergeQueueEntry": { "position": 2 } })));
    p.click("unqueue");
    assert_eq!(p.written()["on"], false);
}
#[gpui::test]
fn whether_it_can_merge_is_asked_again_until_github_knows(cx: &mut TestAppContext) {
    let checking = || pull(json!({ "mergeable": "UNKNOWN", "mergeStateStatus": "UNKNOWN" }));
    let mut p = Page::summary(cx, checking());
    for n in 2..=7 { p.wait(3); assert_eq!(p.times("pullRequests.conversation"), n); p.answer("pullRequests.conversation", checking()) }
    p.wait(30);
    assert_eq!(p.times("pullRequests.conversation"), 7, "and not for ever");
}
#[gpui::test]
fn checks_are_listed_and_lead_to_their_pages(cx: &mut TestAppContext) {
    let mut data = talk(vec![]);
    data["checks"] = json!({ "state": "FAILURE", "count": 2, "all": [{ "name": "lint", "state": "good", "url": "https://x/1" }, { "name": "test", "state": "bad", "required": true, "url": "https://x/2" }] });
    let mut p = Page::summary(cx, data.clone());
    assert!(p.at("check-1").unwrap().top() < p.at("check-0").unwrap().top(), "what failed is first");
    p.click("check-1");
    assert_eq!(p.told("open").unwrap()["url"], "https://x/2");
    p.click("checks");
    assert!(!p.shows("check-1"));
    (data["checks"]["state"], data["checks"]["all"][1]["state"]) = (json!("SUCCESS"), json!("good"));
    let mut p = Page::summary(cx, data);
    assert!(!p.shows("check-0"), "all good is folded");
}
#[gpui::test]
fn the_side_changes_who_and_what_it_is_with(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, talk(vec![]));
    p.click("pick/label");
    assert_eq!(p.last("pullRequests.options")["params"], json!({ "kind": "labels", "query": "" }));
    p.answer("pullRequests.options", json!({ "all": [{ "id": "L1", "name": "bug", "color": "d73a4a", "description": null }] }));
    p.click("label/L1");
    assert_eq!(p.written(), json!({ "op": "label", "pull": "PR", "id": "L1", "on": true }));
    assert!(p.read(|page, _| page.turned["label/L1"] && page.menu.is_some()), "ticked at once, and the menu stays");
    p.fail("pullRequests.write", "No");
    assert!(p.read(|page, _| page.turned.is_empty()));
    p.write("do");
    assert_eq!(p.last("pullRequests.options")["params"]["query"], "do");
    p.key("escape");
    p.click("pick/reviewer");
    p.answer("pullRequests.options", json!({ "all": [{ "id": "1", "login": "ann" }, { "id": "2", "login": "cat" }] }));
    assert!(!p.shows("reviewer/ann"), "not its author");
    p.click("reviewer/cat");
    assert_eq!(p.written(), json!({ "op": "reviewer", "login": "cat", "team": false, "on": true }));
    p.done(pull(json!({ "latestOpinionatedReviews": { "nodes": [{ "state": "APPROVED", "author": { "login": "cat" } }] }, "milestone": { "id": "M1", "title": "v1" } })));
    p.key("escape");
    p.click("again/cat");
    assert_eq!(p.written()["login"], "cat");
    p.answer("pullRequests.write", json!({}));
    p.click("pick/milestone");
    p.answer("pullRequests.options", json!({ "all": [{ "id": "M1", "name": "v1" }] }));
    p.click("milestone/M1");
    assert_eq!(p.written(), json!({ "op": "milestone", "pull": "PR", "id": null }), "the one it has is taken off");
    p.answer("pullRequests.write", json!({}));
    p.click("assign-me");
    assert_eq!(p.written(), json!({ "op": "assign", "login": "me", "on": true }));
    p.answer("pullRequests.write", json!({}));
    p.click("subscribe");
    assert_eq!(p.written(), json!({ "op": "subscribe", "pull": "PR", "on": false }));
    p.answer("pullRequests.write", json!({}));
    p.click("lock"); p.click("Spam");
    assert_eq!(p.written(), json!({ "op": "lock", "pull": "PR", "on": true, "reason": "SPAM" }));
}
#[gpui::test]
fn a_reviews_threads_are_answered_and_resolved_here(cx: &mut TestAppContext) {
    let data = |resolved: bool| {
        let mut t = talk(vec![words("PullRequestReview", "R1", "Look", json!({ "state": "CHANGES_REQUESTED", "submittedAt": "2026-12-20T10:00:00Z", "databaseId": 50 }))]);
        t["threads"] = json!([with(thread("T", 31, vec![comment("C", "Hello")]), "/id", json!("T"))]);
        (t["threads"][0]["review"], t["threads"][0]["diffHunk"], t["threads"][0]["isResolved"], t["threads"][0]["viewerCanUnresolve"]) = (json!("R1"), json!("@@ -30,1 +30,2 @@\n one\n+new"), json!(resolved), json!(resolved));
        t
    };
    let mut p = Page::summary(cx, data(false));
    assert!(p.shows("thread/T") && p.shows("lines/T"));
    p.click("r/T"); p.write("Sure"); p.click("Reply-2");
    assert_eq!(p.written(), json!({ "op": "reply", "thread": "T", "comment": 7, "body": "Sure", "review": null }));
    p.done(data(false));
    p.click("s/T");
    assert_eq!(p.written(), json!({ "op": "resolve", "thread": "T", "on": true }));
    p.done(data(true));
    assert!(p.shows("thread/T") && !p.shows("lines/T"), "resolved is folded");
    p.click("unfold/T");
    assert!(p.shows("lines/T"));
    p.click("more/R1"); p.click("dismiss");
    p.write("Done since"); p.click("do-dismiss");
    assert_eq!(p.written(), json!({ "op": "dismiss", "review": "R1", "message": "Done since" }));
}
#[gpui::test]
fn what_is_written_in_a_thread_is_in_both_tabs(cx: &mut TestAppContext) {
    let mut data = talk(vec![words("PullRequestReview", "R1", "", json!({ "state": "COMMENTED" }))]);
    let mut one = thread("T", 31, vec![comment("C", "Hello")]);
    one["review"] = json!("R1");
    data["threads"] = json!([one]);
    let mut p = Page::summary(cx, data);
    p.wait(1);
    p.answer("pullRequests.changes", changes(vec![one]));
    p.click("r/T"); p.write("Half");
    p.page.update(p.cx, |page, cx| page.show(false, cx));
    p.draw();
    assert!(p.read(|page, cx| page.editors.iter().any(|e| e.place == Place::Reply("T".into()) && e.text.read(cx).value() == "Half")));
    assert!(p.shows("Reply-2") && !p.shows("adrift"));
}
#[gpui::test]
fn links_of_this_pull_request_stay_in_it(cx: &mut TestAppContext) {
    let mut data = talk(vec![words("IssueComment", "C1", "Hi", json!({ "databaseId": 90 })), told("PullRequestCommit", "K", json!({ "commit": { "oid": "oid2", "abbreviatedOid": "abb2", "messageHeadline": "Two" } }))]);
    data["threads"] = json!([]);
    let mut p = Page::summary(cx, data);
    p.wait(1);
    p.answer("pullRequests.changes", changes(vec![]));
    let follow = |p: &mut Page, url: &str| { let url = url.to_string(); p.page.update(p.cx, |page, cx| page.follow(&url, cx)); p.draw() };
    follow(&mut p, "https://github.com/o/r/pull/1#issuecomment-90");
    assert_eq!(p.read(|page, _| page.lit.clone()).as_deref(), Some("C1"));
    follow(&mut p, "https://github.com/o/r/pull/10");
    assert_eq!(p.told("open").unwrap()["url"], "https://github.com/o/r/pull/10", "another's opens in the browser");
    assert!(p.told("tab").is_none());
    follow(&mut p, "https://github.com/o/r/pull/1/files");
    assert_eq!(p.told("tab").unwrap()["tab"], "changes");
    follow(&mut p, "https://github.com/o/r/pull/1");
    assert_eq!(p.told("tab").unwrap()["tab"], "summary");
    p.click("commit/oid2");
    assert!(p.read(|page, _| page.tab == Tab::Files && page.range == Some((1, 1))));
}
#[gpui::test]
fn pictures_are_asked_for_by_whose_they_are(cx: &mut TestAppContext) {
    let url = "https://github.com/user-attachments/assets/1";
    let mut p = Page::summary(cx, pull(json!({ "body": format!("![a]({url}) ![b](https://x/b.png)") })));
    assert_eq!(p.last("pullRequests.pictures")["params"], json!({ "node": "PR", "urls": [url, "https://x/b.png"] }));
    p.answer("pullRequests.pictures", json!({ "at": { (url): "https://private-user-images.githubusercontent.com/1?jwt=a" } }));
    let asked = p.asked.borrow().iter().filter(|a| a["type"] == "picture" && !a["url"].is_null()).cloned().collect::<Vec<_>>();
    assert_eq!(asked, [json!({ "type": "picture", "key": url, "url": "https://private-user-images.githubusercontent.com/1?jwt=a" })]);
    p.page.update(p.cx, |page, cx| page.picture(url, PNG, cx));
    assert!(p.read(|page, _| page.shots.read().unwrap().contains_key(url)));
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    p.answer("pullRequests.conversation", pull(json!({ "body": format!("![a]({url})") })));
    assert_eq!(p.times("pullRequests.pictures"), 1);
}
#[gpui::test]
fn what_was_done_meanwhile_is_not_undone_by_an_older_read(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, talk(vec![]));
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    let old = p.last("pullRequests.conversation")["id"].as_u64().unwrap();
    p.click("draft");
    p.done(pull(json!({ "isDraft": true })));
    p.reply(old, true, &talk(vec![]).to_string());
    assert!(p.read(|page, _| page.talk.as_ref().unwrap().pull.is_draft));
}
#[gpui::test]
fn new_commits_bring_the_changes_up_to_date(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, talk(vec![]));
    p.wait(1);
    p.answer("pullRequests.changes", changes(vec![]));
    p.page.update(p.cx, |page, cx| page.read_talk(cx));
    p.answer("pullRequests.conversation", pull(json!({ "headRefOid": "oid4" })));
    assert_eq!(p.times("pullRequests.changes"), 2);
}
#[gpui::test]
fn a_narrow_page_has_its_side_at_the_end(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, talk(vec![]));
    p.cx.simulate_resize(size(px(600.), px(3000.)));
    p.draw();
    assert!(!p.shows("side") && p.shows("row/side") && p.shows("pick/label"));
}
/// It ended the app: a chat's view had made what the button over a block of code reads, and a pull request's had not.
#[gpui::test]
fn code_is_drawn_with_no_chat_opened_before(cx: &mut TestAppContext) {
    let code = "Try\n```rust\nfn a() {}\n```\n";
    let mut p = Page::summary(cx, with(talk(vec![words("IssueComment", "C1", code, json!({}))]), "/pull/body", json!(code)));
    assert!(p.shows("row/body") && p.shows("row/C1"));
    p.wait(1);
    p.answer("pullRequests.changes", changes(vec![thread("T1", 31, vec![comment("c1", code)])]));
    p.page.update(p.cx, |page, cx| page.show(false, cx));
    p.draw();
}
#[gpui::test]
fn the_description_is_shown_before_the_rest_has_come(cx: &mut TestAppContext) {
    let mut p = Page::bare(cx, "");
    p.page.update(p.cx, |page, cx| { page.data = None; page.loading = false; page.show(true, cx) });
    p.answer("pullRequests.description", json!({ "pull": pull(json!({ "body": "Why" }))["pull"] }));
    assert!(p.shows("row/body") && p.shows("row/wait") && !p.shows("row/merge") && !p.shows("row/say"));
    p.answer("pullRequests.conversation", pull(json!({ "body": "Why, edited since" })));
    assert!(p.shows("row/body") && p.shows("row/merge") && !p.shows("row/wait"));
    assert_eq!(p.read(|page, _| page.talk.as_ref().unwrap().pull.said.body.clone()), "Why, edited since");
    // Read again, all of it comes at once over what is there.
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    assert_eq!(p.times("pullRequests.description"), 1);
}
#[gpui::test]
fn a_description_that_comes_late_or_alone_is_not_the_conversation(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, pull(json!({ "body": "New" })));
    p.answer("pullRequests.description", json!({ "pull": pull(json!({ "body": "Old" }))["pull"] }));
    assert_eq!(p.read(|page, _| page.talk.as_ref().unwrap().pull.said.body.clone()), "New");
    let mut p = Page::bare(p.cx, "");
    p.page.update(p.cx, |page, cx| page.show(true, cx));
    p.answer("pullRequests.description", json!({ "pull": pull(json!({}))["pull"] }));
    p.fail("pullRequests.conversation", "No network");
    assert!(p.shows("again") && !p.shows("row/body"));
}
#[gpui::test]
fn each_visit_reads_again_over_what_is_shown(cx: &mut TestAppContext) {
    let mut p = Page::summary(cx, talk(vec![]));
    p.page.update(p.cx, |page, cx| page.show(true, cx));
    assert_eq!(p.times("pullRequests.conversation"), 1, "a look at what is new asks nothing");
    p.page.update(p.cx, |page, cx| page.visit(true, cx));
    p.draw();
    assert_eq!(p.times("pullRequests.conversation"), 2);
    assert!(p.shows("row/body") && p.shows("row/merge"), "what was there stays meanwhile");
    // The same visit told twice is read once.
    p.page.update(p.cx, |page, cx| page.visit(true, cx));
    assert_eq!(p.times("pullRequests.conversation"), 2);
}
#[gpui::test]
fn with_the_description_alone_nothing_is_offered_that_cannot_be_done(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.page.update(p.cx, |page, cx| page.read_talk(cx));
    p.answer("pullRequests.description", json!({ "pull": pull(json!({}))["pull"] }));
    assert!(p.read(|page, _| page.unread() && page.talk.is_some()));
    // Whether files may be added is known from the changes.
    p.pick(1, 1);
    dropped(&mut p, "box-1", &["/x/a.png"]);
    assert_eq!(p.times("pullRequests.upload"), 1);
    p.page.update(p.cx, |page, cx| page.show(true, cx));
    p.draw();
    p.click("more/PR");
    assert!(p.shows("link") && !p.shows("quote"), "the box it is quoted in is not there yet");
}
#[gpui::test]
fn the_first_conversation_is_taken_though_a_file_was_viewed_meanwhile(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.page.update(p.cx, |page, cx| page.read_talk(cx));
    p.answer("pullRequests.description", json!({ "pull": pull(json!({}))["pull"] }));
    p.click("viewed/src/a.swift");
    p.answer("pullRequests.write", json!({}));
    p.answer("pullRequests.conversation", talk(vec![]));
    assert!(p.read(|page, _| !page.unread()));
}
#[gpui::test]
fn a_commit_pressed_in_the_summary_is_read_once(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.page.update(p.cx, |page, cx| page.show(true, cx));
    p.answer("pullRequests.conversation", talk(vec![]));
    let oid = p.read(|page, _| page.data.as_ref().unwrap().pull.commits[0].oid.clone());
    p.page.update(p.cx, |page, cx| page.show_commit(&oid, cx));
    p.draw();
    assert_eq!(p.times("pullRequests.changes"), 2, "the first read, and the commit's");
    assert_eq!(p.last("pullRequests.changes")["params"]["head"], json!(oid));
    assert_eq!(p.told("tab").unwrap()["tab"], "changes");
}
