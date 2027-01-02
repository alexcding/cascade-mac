//! What GitHub's "Files changed" page does, done to the page here with a mouse and keys, and what the app is asked for.
//! No window is shown, and nothing is asked of GitHub: what the page tells the app is kept, and each test answers it.
use super::*;
use crate::native::{Page as NativePage, pointer};
use rune::{Env, Runtime};
use std::cell::RefCell;
struct Bounds([f32; 4]);
impl Bounds {
    fn center(&self) -> Point {
        let [x, y, w, h] = self.0;
        Point { x: x + w / 2., y: y + h / 2. }
    }
    fn top(&self) -> f32 {
        self.0[1]
    }
    fn bottom(&self) -> f32 {
        self.top() + self.0[3]
    }
    fn left(&self) -> f32 {
        self.0[0]
    }
}
fn point(x: f32, y: f32) -> Point {
    Point { x, y }
}
impl std::ops::Add for Point {
    type Output = Self;
    fn add(self, o: Self) -> Self {
        point(self.x + o.x, self.y + o.y)
    }
}
const PATCH: &str = "diff --git a/src/a.swift b/src/a.swift\n--- a/src/a.swift\n+++ b/src/a.swift\n@@ -30,4 +30,4 @@ struct A {\n one\n-old\n+new\n three\n four\n@@ -80,2 +80,3 @@\n x\n+y\n z\ndiff --git a/src/b.rs b/src/b.rs\nnew file mode 100644\n--- /dev/null\n+++ b/src/b.rs\n@@ -0,0 +1,2 @@\n+fn b() {\n+}\ndiff --git a/src/old.md b/src/old.md\ndeleted file mode 100644\n--- a/src/old.md\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone\ndiff --git a/src/p.png b/src/p.png\nnew file mode 100644\nBinary files /dev/null and b/src/p.png differ\ndiff --git a/package.json b/package.json\n--- a/package.json\n+++ b/package.json\n@@ -1 +1 @@\n-{}\n+{ }\n";
const A: &str = "src/a.swift";
const PNG: &[u8] = &[0x89, b'P', b'N', b'G', 13, 10, 26, 10];

type Asked = Rc<RefCell<Vec<Value>>>;
struct Page {
    rt: Runtime<Review>,
    asked: Asked,
}

fn commit(n: usize) -> Value {
    json!({ "oid": format!("oid{n}"), "abbreviatedOid": format!("abb{n}"), "messageHeadline": format!("Commit {n}"), "committedDate": "2026-12-20T10:00:00Z", "author": { "name": "Ann" }, "parents": { "nodes": [{ "oid": format!("oid{}", n - 1) }] } })
}
fn comment(id: &str, body: &str) -> Value {
    json!({ "id": id, "databaseId": 7, "url": format!("https://github.com/o/r/pull/1#{id}"), "body": body, "createdAt": "2026-12-20T10:00:00Z", "viewerCanUpdate": true, "viewerCanDelete": true, "viewerCanMinimize": true, "viewerCanReact": true,
        "author": { "__typename": "User", "login": "bob", "avatarUrl": "https://avatars.githubusercontent.com/u/2" }, "pullRequestReview": { "state": "COMMENTED" }, "reactionGroups": [{ "content": "HEART", "viewerHasReacted": true, "reactors": { "totalCount": 2 } }] })
}
fn thread(id: &str, line: usize, comments: Vec<Value>) -> Value {
    json!({ "id": id, "path": A, "line": line, "diffSide": "RIGHT", "subjectType": "LINE", "viewerCanReply": true, "viewerCanResolve": true, "comments": comments })
}
fn changes(threads: Vec<Value>) -> Value {
    json!({ "pull": { "id": "PR", "url": "https://github.com/o/r/pull/1", "state": "OPEN", "headRefName": "topic", "baseRefOid": "oid0", "headRefOid": "oid3", "headRepository": { "nameWithOwner": "o/r" }, "author": { "login": "ann" },
        "viewerLatestReview": { "state": "COMMENTED", "commit": { "oid": "oid1" } }, "commits": [commit(1), commit(2), commit(3)], "files": [{ "path": A, "viewerViewedState": "UNVIEWED" }] },
        "viewer": { "login": "me", "avatarUrl": "https://avatars.githubusercontent.com/u/1" }, "canWrite": true, "threads": threads, "pending": null, "patch": PATCH, "truncated": false })
}
fn with(mut to: Value, path: &str, value: Value) -> Value {
    *to.pointer_mut(path).unwrap_or_else(|| panic!("{path}")) = value;
    to
}

impl Page {
    fn bare(prefs: &str) -> Self {
        let asked: Asked = Default::default();
        let told = asked.clone();
        let mut state = Review::new(false, prefs, move |v| told.borrow_mut().push(v), Arc::new(|| {}));
        state.resize((1340., 1600.));
        state.refresh();
        state.prepare();
        let rt = Runtime::new(state, <Review as NativePage>::view, (1340., 1600.), Env::default());
        let mut p = Self { rt, asked };
        p.draw();
        p
    }
    fn change(&mut self, f: impl FnOnce(&mut Review)) {
        self.rt.update(|s, tx| {
            f(s);
            s.changed(tx)
        })
    }
    fn resize(&mut self, w: f32, h: f32) {
        self.rt.set_viewport((w, h), 1.);
        self.change(|p| p.resize((w, h)))
    }
    fn draw(&mut self) {
        Review::tick(&mut self.rt);
        for _ in 0..4 {
            self.rt.frame(1. / 60.);
        }
    }
    fn wait(&mut self, seconds: u64) {
        self.change(|s| {
            for t in [&mut s.ahead_at, &mut s.flash_until, &mut s.later].into_iter().flatten() {
                *t -= std::time::Duration::from_secs(seconds)
            }
        });
        self.draw()
    }
    fn over(prefs: &str, data: Value) -> Self {
        let mut it = Self::bare(prefs);
        it.answer("pullRequests.changes", data);
        it
    }
    fn new(threads: Vec<Value>) -> Self {
        Self::over("", changes(threads))
    }
    /// Answers the last call of a method.
    fn answer(&mut self, method: &str, with: Value) {
        let id = self.last(method)["id"].as_u64().unwrap();
        self.reply(id, true, &with.to_string())
    }
    fn fail(&mut self, method: &str, said: &str) {
        let id = self.last(method)["id"].as_u64().unwrap();
        self.reply(id, false, said)
    }
    fn reply(&mut self, id: u64, good: bool, said: &str) {
        let said = said.to_string();
        self.change(|page| page.reply(id, good, &said));
        self.draw()
    }
    fn last(&self, method: &str) -> Value {
        self.asked.borrow().iter().rev().find(|a| a["method"] == method).cloned().unwrap_or_else(|| panic!("never asked {method}"))
    }
    fn times(&self, method: &str) -> usize {
        self.asked.borrow().iter().filter(|a| a["method"] == method).count()
    }
    fn written(&self) -> Value {
        self.last("pullRequests.write")["params"].clone()
    }
    fn told(&self, kind: &str) -> Option<Value> {
        self.asked.borrow().iter().rev().find(|a| a["type"] == kind).cloned()
    }

    fn at(&mut self, name: &str) -> Option<Bounds> {
        self.rt.presented(name).map(|(r, _)| Bounds(r))
    }
    fn shows(&mut self, name: &str) -> bool {
        self.at(name).is_some()
    }
    fn click(&mut self, name: &str) {
        let at = self.at(name).unwrap_or_else(|| panic!("{name} is not there"));
        self.click_at(at.center())
    }
    fn event(&mut self, phase: u8, p: Point) {
        pointer(&mut self.rt, phase, p.x, p.y, 0., 0.)
    }
    fn click_at(&mut self, p: Point) {
        self.event(1, p);
        self.event(0, p);
        self.event(2, p);
        self.draw()
    }
    fn key(&mut self, key: &str) {
        Review::keyboard(&mut self.rt, key);
        self.draw()
    }
    fn write(&mut self, text: &str) {
        self.key(&format!("commit:{text}"))
    }
    fn read<T>(&self, f: impl FnOnce(&Review, ()) -> T) -> T {
        f(&self.rt.state, ())
    }
    fn row(&mut self, path: &str, nth: usize) -> Point {
        let h = self.at(&format!("hunk/{path}/0")).unwrap();
        point(h.left() + if nth == 1 { 24. } else { 64. }, h.bottom() + 24. * nth as f32 + 12.)
    }
    fn pick(&mut self, from: usize, to: usize) {
        let (a, b) = (self.row(A, from), self.row(A, to));
        self.event(1, a);
        self.draw();
        self.event(0, a);
        self.event(1, b);
        self.draw();
        self.event(2, b);
        self.draw()
    }
    fn shown(&self) -> Vec<String> {
        self.rt.state.files.iter().filter(|f| self.rt.state.taken(f)).map(|f| f.path.clone()).collect()
    }
    fn copied(&self) -> String {
        self.told("copy").unwrap()["text"].as_str().unwrap().into()
    }
}
fn dropped(p: &mut Page, on: &str, paths: &[&str]) {
    let at = p.at(on).unwrap().center();
    assert!(Review::files(&mut p.rt, at.x, at.y, paths.iter().map(Into::into).collect()));
    p.draw()
}
fn words(p: &mut Page) -> String {
    p.read(|page, _| page.editors[0].text.edit.text.to_string())
}
const AT: &str = "https://github.com/user-attachments/assets/1";

#[test]
fn files_dropped_on_a_box_are_uploaded_into_its_words() {
    let mut p = Page::new(vec![]);
    p.pick(1, 1);
    p.write("See ");
    dropped(&mut p, "box-1", &["/x/a [1].png", "/x/b.mov"]);
    assert_eq!(words(&mut p), "See ![Uploading a  1 .png…]()\n![Uploading b.mov…]()");
    let asked: Vec<Value> = p.asked.borrow().iter().filter(|a| a["method"] == "pullRequests.upload").cloned().collect();
    assert_eq!(asked[0]["params"], json!({ "path": "/x/a [1].png", "name": "a [1].png" }));
    // What is written meanwhile stays, and nothing is sent without its files.
    p.write(" here");
    p.key("cmd-enter");
    assert_eq!(p.times("pullRequests.write"), 0);
    p.reply(asked[1]["id"].as_u64().unwrap(), true, &json!({ "url": AT }).to_string());
    assert_eq!(words(&mut p), format!("See ![Uploading a  1 .png…]()\n{AT} here"), "a video's address stands alone");
    p.reply(asked[0]["id"].as_u64().unwrap(), true, &json!({ "url": AT }).to_string());
    assert_eq!(words(&mut p), format!("See ![a  1]({AT})\n{AT} here"));
    p.write("!");
    assert!(words(&mut p).ends_with(" here!"), "the caret stays where it was");
    p.key("cmd-enter");
    assert_eq!(p.times("pullRequests.write"), 1);
}
#[test]
fn a_picture_is_pasted_and_words_are_too() {
    let mut p = Page::new(vec![]);
    p.pick(1, 1);
    p.key("paste:Hm. ");
    assert_eq!((words(&mut p).as_str(), p.times("pullRequests.upload")), ("Hm. ", 0));
    let folder = std::env::temp_dir().join(format!("rune-attach-{}", std::process::id()));
    std::fs::create_dir_all(&folder).unwrap();
    let image = folder.join("image.png");
    std::fs::write(&image, PNG).unwrap();
    assert!(Review::files(&mut p.rt, -1., -1., vec![image.clone()]));
    let path = p.last("pullRequests.upload")["params"]["path"].as_str().unwrap().to_string();
    assert_eq!(
        (p.last("pullRequests.upload")["params"]["name"].as_str(), std::fs::read(&path).unwrap().as_slice()),
        (Some("image.png"), PNG)
    );
    p.answer("pullRequests.upload", json!({ "url": AT }));
    assert_eq!(words(&mut p), format!("Hm. ![image]({AT})"));
    std::fs::remove_file(image).unwrap();
    std::fs::remove_dir(folder).unwrap();
    assert!(p.read(|page, _| page.pictures.contains_key(AT)), "Preview shows it at once");
}
#[test]
fn a_file_github_refuses_leaves_no_mark_and_says_why() {
    let mut p = Page::new(vec![]);
    p.pick(1, 1);
    p.click("files-1");
    p.answer("files.pick", json!({ "paths": ["/x/notes.txt"] }));
    assert_eq!(p.last("pullRequests.upload")["params"]["name"], "notes.txt");
    p.fail("pullRequests.upload", "notes.txt cannot be added");
    assert!(p.read(|page, _| page.editors[0].text.edit.text.is_empty()
        && page.editors[0].uploading == 0
        && page.editors[0].error.as_deref() == Some("notes.txt cannot be added")));
    // Closed without picking.
    p.click("files-1");
    p.answer("files.pick", json!({ "paths": [] }));
    assert_eq!(p.times("pullRequests.upload"), 1);
}
#[test]
fn those_who_may_not_write_add_no_files() {
    let mut p = Page::over("", with(changes(vec![]), "/canWrite", json!(false)));
    p.pick(1, 1);
    assert!(!p.shows("files-1"));
    dropped(&mut p, "box-1", &["/x/a.png"]);
    assert!(
        p.times("pullRequests.upload") == 0
            && p.read(|page, _| page.editors[0].error.as_deref().is_some_and(|e| e.contains("write access")))
    );
}

// MARK: The files

#[test]
fn files_are_listed_and_drawn_in_the_trees_order() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello")])]);
    assert_eq!(p.shown(), [A, "src/b.rs", "src/old.md", "src/p.png", "package.json"]);
    for file in p.shown() {
        assert!(p.shows(&format!("leaf/{file}")), "{file}")
    }
    p.click("folder/src");
    assert!(!p.shows("leaf/src/a.swift") && p.shows("leaf/package.json"));
    assert_eq!(p.shown().len(), 5, "a folder shut in the tree hides no diff");
    p.click("folder/src");
    p.click("tree");
    assert!(!p.shows("leaf/package.json"));
    assert_eq!(p.told("prefs").unwrap()["prefs"]["tree"], false);
}
#[test]
fn a_pull_request_that_cannot_be_read_says_so_and_is_tried_again() {
    let mut p = Page::bare("");
    p.fail("pullRequests.changes", "No network");
    assert_eq!(p.read(|page, _| page.failed.clone()).as_deref(), Some("No network"));
    p.click("again");
    assert_eq!(p.times("pullRequests.changes"), 2);
    p.answer("pullRequests.changes", changes(vec![]));
    assert!(p.shows("leaf/package.json"));
}
#[test]
fn a_file_is_marked_as_viewed_and_folds() {
    let mut p = Page::new(vec![]);
    p.click("viewed/src/a.swift");
    assert_eq!(p.written(), json!({ "op": "viewed", "pull": "PR", "path": A, "on": true }));
    assert!(p.read(|page, _| page.viewed.contains(A) && page.folded.contains(A)));
    assert!(!p.shows("hunk/src/a.swift/0"));
    // GitHub would not have it: back as it was.
    p.fail("pullRequests.write", "Nope");
    assert!(p.read(|page, _| !page.viewed.contains(A) && !page.folded.contains(A) && page.error.as_deref() == Some("Nope")));
    p.click("unsay");
    p.click("viewed/src/a.swift");
    p.answer("pullRequests.write", json!({}));
    p.click("viewed/src/a.swift");
    assert_eq!(p.written()["on"], false);
    assert!(p.shows("hunk/src/a.swift/0"));
}
#[test]
fn a_file_viewed_while_the_changes_are_read_again_stays_viewed() {
    let mut p = Page::new(vec![]);
    p.change(|page| page.visit(false));
    p.click("viewed/src/a.swift");
    p.answer("pullRequests.write", json!({}));
    // Asked for before the mark was made, so without it.
    p.answer("pullRequests.changes", changes(vec![]));
    assert!(p.read(|page, _| page.viewed.contains(A) && page.folded.contains(A)));
    // One asked for since is right about it, whatever it says.
    p.change(|page| page.visit(false));
    p.answer("pullRequests.changes", changes(vec![]));
    assert!(p.read(|page, _| !page.viewed.contains(A) && !page.folded.contains(A)));
}
#[test]
fn files_viewed_on_github_start_folded_and_open_when_they_change() {
    let mut p = Page::over("", with(changes(vec![]), "/pull/files/0/viewerViewedState", json!("VIEWED")));
    assert!(p.read(|page, _| page.folded.contains(A)));
    p.change(|page| page.refresh());
    p.answer("pullRequests.changes", with(changes(vec![]), "/pull/files/0/viewerViewedState", json!("DISMISSED")));
    assert!(p.read(|page, _| !page.folded.contains(A) && !page.viewed.contains(A)));
}
#[test]
fn the_patch_scrolls_in_a_short_window() {
    let mut p = Page::new(vec![]);
    p.resize(1340., 320.);
    p.draw();
    let before = p.at(&format!("hunk/{A}/0")).unwrap().top();
    p.rt.wheel_xy(800., 200., 0., -20.);
    p.draw();
    assert!(p.at(&format!("hunk/{A}/0")).unwrap().top() < before);
}

#[test]
fn the_working_changes_and_a_commit_are_each_shown_where_they_were_left() {
    let mut p = Page::new(vec![]);
    p.resize(1340., 320.);
    p.draw();
    for _ in 0..4 {
        p.rt.wheel_xy(800., 200., 0., -40.);
        p.draw();
    }
    let read = |p: &Page| p.rt.scroll_offset_f64("patch").unwrap().1 as f32;
    let pushed = read(&p);
    assert!(pushed > 0.);
    // As the app's host does, the place is told with each change.
    let show = |p: &mut Page, head: &str, local: bool| {
        let y = read(p);
        p.change(|page| {
            page.scrolled(y);
            page.refresh()
        });
        let mut answer = with(changes(vec![]), "/pull/headRefOid", json!(head));
        answer["local"] = json!(local);
        p.answer("pullRequests.changes", answer);
    };
    // A pull request pushed to is read on where it was.
    show(&mut p, "oid4", false);
    assert_eq!(read(&p), pushed);
    // The Code view's (a page of its own, never a pull request's): a commit, then the working changes.
    show(&mut p, "oid3", true);
    for _ in 0..4 {
        p.rt.wheel_xy(800., 200., 0., -40.);
        p.draw();
    }
    let left = read(&p);
    assert!(left > 0.);
    show(&mut p, "WORKTREE-1", true);
    assert_eq!(read(&p), 0.);
    // The working changes change: they stay where they are read.
    p.rt.wheel_xy(800., 200., 0., -20.);
    p.draw();
    let worktree = read(&p);
    show(&mut p, "WORKTREE-2", true);
    assert_eq!(read(&p), worktree);
    show(&mut p, "oid3", true);
    assert_eq!(read(&p), left);
    show(&mut p, "WORKTREE-3", true);
    assert_eq!(read(&p), worktree);
}

#[test]
fn a_file_folds_and_all_of_them() {
    let mut p = Page::new(vec![]);
    p.click("fold/src/a.swift");
    assert!(!p.shows("hunk/src/a.swift/0"));
    p.click("fold/src/a.swift");
    assert!(p.shows("hunk/src/a.swift/0"));
    p.click("more/src/a.swift");
    p.click("shut-all");
    assert_eq!(p.read(|page, _| page.folded.len()), 5);
    p.click("more/src/a.swift");
    p.click("open-all");
    assert_eq!(p.read(|page, _| page.folded.len()), 0);
}
#[test]
fn a_files_menu_goes_to_github() {
    let mut p = Page::new(vec![]);
    for (item, url) in [
        ("view", "https://github.com/o/r/blob/oid3/src/a.swift"),
        ("edit", "https://github.com/o/r/edit/topic/src/a.swift"),
        ("delete", "https://github.com/o/r/delete/topic/src/a.swift"),
    ] {
        p.click("more/src/a.swift");
        p.click(item);
        assert_eq!(p.told("open").unwrap()["url"], url);
        assert!(p.read(|page, _| page.menu.is_none()));
    }
    p.click("copy/src/a.swift");
    assert_eq!(p.copied(), A);
    // A file that is gone has no page.
    p.click("more/src/old.md");
    assert!(!p.shows("view") && !p.shows("edit") && p.shows("shut-all"));
}
#[test]
fn a_file_with_no_lines_to_show_says_why_and_loads() {
    let mut p = Page::new(vec![]);
    assert!(!p.shows("hunk/src/old.md/0"));
    p.click("load/src/old.md");
    assert!(p.shows("hunk/src/old.md/0") && !p.shows("load/src/old.md"));
}
#[test]
fn pictures_are_asked_for_once() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello"), comment("D", "Again")])]);
    let keys = |p: &Page| {
        p.asked.borrow().iter().filter(|a| a["type"] == "picture").map(|a| a["key"].as_str().unwrap().to_string()).collect::<Vec<_>>()
    };
    let all = ["https://avatars.githubusercontent.com/u/1", "https://avatars.githubusercontent.com/u/2", "oid3:src/p.png"];
    assert_eq!(keys(&p), all);
    p.change(|page| {
        page.picture("oid3:src/p.png", PNG);
        page.picture("https://avatars.githubusercontent.com/u/2", b"")
    });
    p.draw();
    assert!(p.read(
        |page, _| page.pictures["oid3:src/p.png"].is_some() && page.missing.contains("https://avatars.githubusercontent.com/u/2")
    ));
    assert_eq!(keys(&p), all);
}

// MARK: Hidden lines

fn whole() -> Value {
    let lines: Vec<String> = (1..=100)
        .map(|n| match n {
            30 => "one".into(),
            31 => "new".into(),
            32 => "three".into(),
            33 => "four".into(),
            80 => "x".into(),
            81 => "y".into(),
            82 => "z".into(),
            n => format!("line {n}"),
        })
        .collect();
    json!({ "files": { A: lines.join("\n") + "\n" } })
}
#[test]
fn hidden_lines_are_shown_twenty_at_a_time_and_all_at_once() {
    let mut p = Page::new(vec![]);
    let lines = |p: &mut Page| {
        p.read(|page, _| {
            page.files[page.at[A]]
                .shown
                .source_lines()
                .filter(|(at, _)| at.side() == DiffSide::Modified)
                .map(|(at, _)| at.line())
                .collect::<Vec<_>>()
        })
    };
    p.click("fold-up/src/a.swift/30");
    assert_eq!(p.last("pullRequests.contents")["params"], json!({ "head": "oid3", "paths": [A] }));
    p.answer("pullRequests.contents", whole());
    assert_eq!(lines(&mut p)[0], 10);
    p.click("fold-down/src/a.swift/80");
    assert!(lines(&mut p).contains(&53) && !lines(&mut p).contains(&54));
    p.click("fold-up/src/a.swift/80");
    assert!(lines(&mut p).contains(&60) && !lines(&mut p).contains(&59));
    // Twenty or fewer are one press.
    p.click("unfold/src/a.swift/80");
    assert!(lines(&mut p).contains(&56));
    p.click("all/src/a.swift");
    assert_eq!(lines(&mut p), (1..=100).collect::<Vec<_>>());
    p.click("all/src/a.swift");
    assert_eq!(lines(&mut p), [30, 31, 32, 33, 80, 81, 82]);
    assert_eq!(p.times("pullRequests.contents"), 1, "a file is read once");
}
#[test]
fn a_comment_on_a_hidden_line_brings_the_line_out() {
    let mut p = Page::new(vec![thread("T", 50, vec![comment("C", "Up here")])]);
    p.answer("pullRequests.contents", whole());
    assert!(p.read(|page, _| page.files[page.at[A]].line(false, 50) == Some("line 50")));
    assert!(p.shows("h/T"));
}

// MARK: Writing

#[test]
fn a_line_is_commented_on() {
    let mut p = Page::new(vec![]);
    p.pick(2, 2);
    p.write("Nice line");
    assert_eq!(p.told("writing").unwrap()["on"], true);
    p.click("Comment-1");
    assert_eq!(
        p.written(),
        json!({ "op": "comment", "pull": "PR", "head": "oid3", "path": A, "body": "Nice line", "line": 31, "side": "RIGHT", "startLine": 31, "startSide": "RIGHT", "review": false })
    );
    assert!(p.read(|page, _| page.editors[0].sending));
    p.answer("pullRequests.write", json!({ "threads": [thread("T", 31, vec![comment("C", "Nice line")])], "pending": null }));
    assert!(p.read(|page, _| page.editors.is_empty()) && p.shows("h/T"));
    assert_eq!(p.told("writing").unwrap()["on"], false);
}
#[test]
fn lines_are_picked_in_either_direction_and_over_both_sides() {
    // Rows: one 30, -old 31, +new 31, three 32, four 33.
    for (from, to, said) in [
        (3, 4, json!([32, "RIGHT", 33, "RIGHT"])),
        (4, 3, json!([32, "RIGHT", 33, "RIGHT"])),
        (1, 2, json!([31, "LEFT", 31, "RIGHT"])),
        (2, 1, json!([31, "LEFT", 31, "RIGHT"])),
        (1, 1, json!([31, "LEFT", 31, "LEFT"])),
    ] {
        let mut p = Page::new(vec![]);
        p.pick(from, to);
        p.write("x");
        p.key("cmd-enter");
        let w = p.written();
        assert_eq!(json!([w["startLine"], w["startSide"], w["line"], w["side"]]), said, "{from} to {to}");
    }
}
#[test]
fn a_comment_starts_a_review_and_the_next_joins_it() {
    let mut p = Page::new(vec![]);
    p.pick(0, 0);
    p.write("First");
    p.click("Start a review-1");
    assert_eq!(p.written()["review"], true);
    p.answer("pullRequests.write", json!({ "threads": [], "pending": { "id": "R", "count": 1 } }));
    p.pick(0, 0);
    assert!(p.shows("Add review comment-2") && !p.shows("Comment-2") && !p.shows("Start a review-2"));
    p.write("Second");
    p.key("cmd-enter");
    assert_eq!((p.written()["body"].clone(), p.written()["review"].clone()), (json!("Second"), json!(true)));
}
#[test]
fn an_empty_comment_is_not_sent_and_one_that_failed_is_kept() {
    let mut p = Page::new(vec![]);
    p.pick(0, 0);
    p.write("  ");
    p.click("Comment-1");
    p.key("cmd-enter");
    assert_eq!(p.times("pullRequests.write"), 0);
    p.write("x");
    p.click("Comment-1");
    p.click("Comment-1");
    assert_eq!(p.times("pullRequests.write"), 1, "once, however often it is pressed");
    p.fail("pullRequests.write", "Offline");
    assert!(p.read(|page, _| page.editors[0].error.as_deref() == Some("Offline")
        && !page.editors[0].sending
        && page.editors[0].text.edit.text.contains('x')
        && page.error.is_none()));
    p.click("Comment-1");
    assert_eq!(p.times("pullRequests.write"), 2);
}
#[test]
fn escape_and_cancel_put_a_comment_away() {
    let mut p = Page::new(vec![]);
    p.pick(0, 0);
    p.key("escape");
    assert!(p.read(|page, _| page.editors.is_empty()));
    p.pick(0, 0);
    p.write("Words");
    p.key("escape");
    assert_eq!(p.read(|page, _| page.editors.len()), 1, "Escape throws no words away");
    p.click("Cancel-2");
    assert!(p.read(|page, _| page.editors.is_empty()));
}
#[test]
fn a_file_is_commented_on() {
    let mut p = Page::new(vec![]);
    p.click("say/src/a.swift");
    p.write("All of it");
    p.key("cmd-enter");
    let w = p.written();
    assert_eq!((&w["op"], &w["path"], &w["line"]), (&json!("comment"), &json!(A), &Value::Null));
    let mut on_file = thread("T", 0, vec![comment("C", "All of it")]);
    on_file["line"] = Value::Null;
    on_file["subjectType"] = json!("FILE");
    p.answer("pullRequests.write", json!({ "threads": [on_file], "pending": null }));
    assert!(p.shows("h/T"));
}
#[test]
fn the_boxs_tools_mark_what_is_selected() {
    let mut p = Page::new(vec![]);
    let text = |p: &mut Page| p.read(|page, _| page.editors[0].text.edit.text.to_string());
    p.pick(0, 0);
    p.write("word");
    p.key("cmd-a");
    p.click("bold-1");
    assert_eq!(text(&mut p), "**word**");
    p.key("cmd-a");
    p.click("quote-1");
    assert_eq!(text(&mut p), "> **word**");
    p.click("Preview-1");
    assert!(p.read(|page, _| page.editors[0].preview.is_some()));
    p.click("Write-1");
    assert!(p.read(|page, _| page.editors[0].preview.is_none()));
    p.click("suggestion-1");
    assert_eq!(text(&mut p), "> **word**\n```suggestion\none\n```\n");
}

// MARK: Threads

#[test]
fn a_thread_is_replied_to() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.click("r/T");
    p.write("Hi");
    p.click("Reply-1");
    assert_eq!(p.written(), json!({ "op": "reply", "thread": "T", "comment": 7, "body": "Hi", "review": null }));
    p.answer(
        "pullRequests.write",
        json!({ "threads": [thread("T", 31, vec![comment("C", "Hello"), comment("D", "Hi")])], "pending": null }),
    );
    p.click("r/T");
    p.write("More");
    p.click("Start a review-2");
    assert_eq!(p.written(), json!({ "op": "startReply", "pull": "PR", "thread": "T", "body": "More" }));
    p.answer(
        "pullRequests.write",
        json!({ "threads": [thread("T", 31, vec![comment("C", "Hello")])], "pending": { "id": "R", "count": 1 } }),
    );
    p.click("r/T");
    p.write("Joins");
    p.click("Add review reply-3");
    assert_eq!(p.written()["review"], "R");
}
#[test]
fn a_comment_is_edited_quoted_and_deleted() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.click("more/C");
    p.click("link");
    assert_eq!(p.copied(), "https://github.com/o/r/pull/1#C");
    p.click("more/C");
    p.click("quote");
    assert_eq!(p.read(|page, _| page.editors[0].text.edit.text.to_string()), "> Hello\n\n");
    p.click("Cancel-1");
    p.click("more/C");
    p.click("edit");
    p.key("cmd-a");
    p.write("Hello there");
    p.click("Update comment-2");
    assert_eq!(p.written(), json!({ "op": "edit", "comment": "C", "body": "Hello there" }));
    p.answer("pullRequests.write", json!({ "threads": [thread("T", 31, vec![comment("C", "Hello there")])], "pending": null }));
    p.click("more/C");
    p.click("delete");
    assert_eq!(p.written()["op"], "edit", "asked again before it goes");
    p.click("delete");
    assert_eq!(p.written(), json!({ "op": "delete", "comment": "C" }));
    p.answer("pullRequests.write", json!({ "threads": [], "pending": null }));
    assert!(!p.shows("h/T"));
}
#[test]
fn a_comments_menu_offers_what_github_allows() {
    let mut said = comment("C", "Hello");
    for can in ["viewerCanUpdate", "viewerCanDelete", "viewerCanMinimize", "viewerCanReact"] {
        said[can] = json!(false)
    }
    let mut only = thread("T", 31, vec![said]);
    for can in ["viewerCanReply", "viewerCanResolve"] {
        only[can] = json!(false)
    }
    let mut p = Page::new(vec![only]);
    p.click("more/C");
    assert!(p.shows("link"));
    for not in ["quote", "edit", "hide", "delete", "smile/C", "r/T", "s/T"] {
        assert!(!p.shows(not), "{not}")
    }
}
#[test]
fn a_comment_is_hidden_for_a_reason_and_shown_again() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.click("more/C");
    p.click("hide");
    p.click("OFF_TOPIC");
    assert_eq!(p.written(), json!({ "op": "hide", "comment": "C", "reason": "OFF_TOPIC" }));
    let mut hidden = comment("C", "Hello");
    hidden["isMinimized"] = json!(true);
    hidden["minimizedReason"] = json!("off-topic");
    p.answer("pullRequests.write", json!({ "threads": [thread("T", 31, vec![hidden])], "pending": null }));
    p.click("show/C");
    assert!(!p.shows("show/C"));
    p.click("more/C");
    p.click("show");
    assert_eq!(p.written(), json!({ "op": "hide", "comment": "C", "reason": null }));
}
#[test]
fn a_comment_is_reacted_to() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.click("x/C/HEART");
    assert_eq!(p.written(), json!({ "op": "react", "comment": "C", "content": "HEART", "on": false }));
    p.click("smile/C");
    p.click("ROCKET");
    assert_eq!(p.written(), json!({ "op": "react", "comment": "C", "content": "ROCKET", "on": true }));
}
#[test]
fn a_thread_is_resolved_folds_and_is_opened_again() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.click("s/T");
    assert_eq!(p.written(), json!({ "op": "resolve", "thread": "T", "on": true }));
    let mut done = thread("T", 31, vec![comment("C", "Hello")]);
    done["isResolved"] = json!(true);
    done["viewerCanUnresolve"] = json!(true);
    done["resolvedBy"] = json!({ "login": "me" });
    p.answer("pullRequests.write", json!({ "threads": [done], "pending": null }));
    assert!(!p.shows("h/T") && p.shows("m/T"), "a resolved thread is a mark on its line");
    p.click("m/T");
    p.click("s/T");
    assert_eq!(p.written()["on"], false);
}
#[test]
fn comments_are_minimized_and_opened_one_by_one() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello")]), thread("U", 33, vec![comment("D", "Other")])]);
    p.click("h/T");
    assert!(!p.shows("h/T") && p.shows("m/T") && p.shows("h/U"));
    p.click("m/T");
    p.click("gear");
    p.click("minimize");
    assert!(p.shows("m/T") && p.shows("m/U") && !p.shows("h/T"));
    p.key("i");
    assert!(p.shows("h/T") && p.shows("h/U"));
    assert_eq!(p.told("prefs").unwrap()["prefs"]["minimized"], false);
}
#[test]
fn an_outdated_thread_is_not_in_the_diff() {
    let mut old = thread("T", 31, vec![comment("C", "Hello")]);
    old["isOutdated"] = json!(true);
    let mut p = Page::new(vec![old]);
    assert!(!p.shows("h/T") && !p.shows("m/T"));
}

// MARK: The review

#[test]
fn a_review_is_submitted() {
    let mut p = Page::new(vec![]);
    p.click("submit");
    p.click("send");
    assert_eq!(p.times("pullRequests.write"), 0, "a comment needs words");
    p.click("REQUEST_CHANGES");
    p.click("send");
    assert_eq!(p.times("pullRequests.write"), 0, "so does a request");
    p.click("APPROVE");
    p.click("send");
    assert_eq!(p.written(), json!({ "op": "submit", "pull": "PR", "review": null, "head": "oid3", "event": "APPROVE", "body": "" }));
    p.answer("pullRequests.write", json!({ "threads": [], "pending": null }));
    assert!(p.read(|page, _| page.menu.is_none() && page.editors.is_empty() && page.verdict == "COMMENT"));
}
#[test]
fn a_review_with_pending_comments_is_submitted_without_words_or_discarded() {
    let mut p = Page::over("", with(changes(vec![]), "/pending", json!({ "id": "R", "count": 2 })));
    p.key("cmd-enter");
    p.click("send");
    assert_eq!(p.written(), json!({ "op": "submit", "pull": "PR", "review": "R", "head": "oid3", "event": "COMMENT", "body": "" }));
    p.fail("pullRequests.write", "Offline");
    assert!(p.read(|page, _| page.menu == Some(Menu::Submit) && page.error.is_some()));
    p.click("discard");
    assert_eq!(p.written()["op"], "submit", "its comments are gone for good: asked twice");
    p.wait(6);
    p.draw();
    p.click("discard");
    assert_eq!(p.written()["op"], "submit", "a while later it asks anew");
    p.click("discard");
    assert_eq!(p.written(), json!({ "op": "discard", "review": "R" }));
    p.answer("pullRequests.write", json!({ "threads": [], "pending": null }));
    assert!(p.read(|page, _| page.pending.is_none() && page.menu.is_none()));
}
#[test]
fn an_author_only_comments_on_their_own() {
    let mut p = Page::over("", with(changes(vec![]), "/viewer/login", json!("ann")));
    p.click("submit");
    p.click("APPROVE");
    p.click("REQUEST_CHANGES");
    assert_eq!(p.read(|page, _| page.verdict), "COMMENT");
    p.write("Fine");
    p.key("escape");
    assert!(p.read(|page, _| page.menu.is_none()));
    p.click("submit");
    p.click("send");
    assert_eq!(
        (p.written()["event"].clone(), p.written()["body"].clone()),
        (json!("COMMENT"), json!("Fine")),
        "what was written waited"
    );
}
#[test]
fn a_closed_pull_request_takes_no_review() {
    let mut p = Page::over("", with(changes(vec![]), "/pull/state", json!("MERGED")));
    assert!(!p.shows("submit"));
    p.pick(0, 0);
    assert!(p.read(|page, _| page.editors.is_empty() && page.error.is_some()));
}

// MARK: Suggestions

const FIX: &str = "Try\n```suggestion\nbetter\nstill\n```\nok?";
#[test]
fn a_suggestion_is_committed() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", FIX)])]);
    p.click("a/C/1");
    p.click("commit");
    assert_eq!(
        p.written(),
        json!({ "op": "apply", "pull": "PR", "head": "oid3", "repository": "o/r", "branch": "topic", "headline": "Update a.swift", "message": "Suggested by @bob", "suggestions": [{ "path": A, "start": 31, "end": 31, "lines": ["better", "still"] }] })
    );
    p.answer("pullRequests.write", json!({ "threads": [thread("T", 31, vec![comment("C", FIX)])], "pending": null }));
    assert_eq!(p.written(), json!({ "op": "resolve", "thread": "T", "on": true }));
    assert_eq!(p.times("pullRequests.changes"), 2, "there is a commit more");
}
#[test]
fn suggestions_are_committed_as_a_batch() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", FIX), comment("D", FIX)]), thread("U", 33, vec![comment("E", FIX)])]);
    p.click("b/C/1");
    p.click("b/D/1");
    assert!(p.read(|page, _| page.batch.len() == 1 && page.error.is_some()), "two for the same line cannot both be");
    p.click("unsay");
    assert!(!p.shows("a/E/1"), "with a batch begun, each is added to it");
    p.click("b/E/1");
    assert_eq!(p.told("writing").unwrap()["on"], true, "a batch is not let go with its page");
    p.click("batch");
    p.click("commit");
    let w = p.written();
    assert_eq!(
        (w["headline"].as_str(), w["suggestions"].as_array().map(Vec::len)),
        (Some("Apply suggestions from code review"), Some(2))
    );
    p.fail("pullRequests.write", "Moved on");
    p.click("drop");
    assert!(p.read(|page, _| page.batch.is_empty()));
    assert_eq!(p.told("writing").unwrap()["on"], false);
}
#[test]
fn an_older_read_of_the_changes_does_not_take_a_newers_place() {
    let mut p = Page::new(vec![]);
    let read = |p: &mut Page| {
        p.change(|page| page.load());
        p.last("pullRequests.changes")["id"].as_u64().unwrap()
    };
    let (old, new) = (read(&mut p), read(&mut p));
    p.reply(new, true, &with(changes(vec![]), "/pull/headRefOid", json!("oid9")).to_string());
    p.reply(old, true, &changes(vec![]).to_string());
    assert!(p.read(|page, _| page.head() == "oid9" && !page.loading));
}
#[test]
fn a_suggestion_that_cannot_be_committed_offers_no_button() {
    let one = || thread("T", 31, vec![comment("C", FIX)]);
    let resolved = {
        let mut t = one();
        t["isResolved"] = json!(true);
        t
    };
    let left = {
        let mut t = one();
        t["diffSide"] = json!("LEFT");
        t
    };
    let pending = {
        let mut t = one();
        t["comments"][0]["pullRequestReview"]["state"] = json!("PENDING");
        t
    };
    let cases = [
        ("resolved", changes(vec![resolved])),
        ("on a deleted line", changes(vec![left])),
        ("pending", changes(vec![pending])),
        ("closed", with(changes(vec![one()]), "/pull/state", json!("CLOSED"))),
        ("not theirs to write", with(changes(vec![one()]), "/canWrite", json!(false))),
        (
            "a fork that lets no one in",
            with(changes(vec![one()]), "/pull", {
                let mut pull = changes(vec![])["pull"].clone();
                pull["isCrossRepository"] = json!(true);
                pull
            }),
        ),
    ];
    for (why, data) in cases {
        let mut p = Page::over("", data);
        if p.shows("m/T") {
            p.click("m/T")
        }
        assert!(p.shows("h/T") && !p.shows("a/C/1") && !p.shows("b/C/1"), "{why}");
    }
}

// MARK: Commits

#[test]
fn commits_are_chosen_from_the_menu() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.click("commits");
    p.click("commit-1");
    assert_eq!(p.times("pullRequests.changes"), 1, "read once the menu is shut");
    p.key("escape");
    assert_eq!(p.last("pullRequests.changes")["params"], json!({ "head": "oid2", "base": "oid1" }));
    p.answer("pullRequests.changes", changes(vec![thread("T", 31, vec![comment("C", "Hello")])]));
    assert!(!p.shows("h/T"), "its line is of a later commit");
    p.click("viewed/src/a.swift");
    assert_eq!(p.times("pullRequests.write"), 0, "files are viewed whole");
    p.key("c");
    p.click("since");
    assert_eq!(p.last("pullRequests.changes")["params"], json!({ "head": "oid3", "base": "oid1" }));
    p.answer("pullRequests.changes", changes(vec![thread("T", 31, vec![comment("C", "Hello")])]));
    assert!(p.shows("h/T"));
    p.key("c");
    p.click("all");
    assert_eq!(p.last("pullRequests.changes")["params"], json!({}));
}
#[test]
fn commits_are_stepped_through() {
    let mut p = Page::new(vec![]);
    let shown = |p: &Page| p.last("pullRequests.changes")["params"]["head"].clone();
    p.key("p");
    assert_eq!(p.times("pullRequests.changes"), 1);
    p.key("n");
    assert_eq!(shown(&p), "oid1");
    p.answer("pullRequests.changes", changes(vec![]));
    p.key("n");
    assert_eq!(shown(&p), "oid2");
    // An answer for the commit before says nothing of this one.
    let count = p.times("pullRequests.changes");
    p.key("p");
    assert_eq!((shown(&p), p.times("pullRequests.changes")), (json!("oid1"), count + 1));
}
#[test]
fn since_the_last_review_is_offered_only_when_there_is_something() {
    for review in [Value::Null, json!({ "state": "APPROVED", "commit": { "oid": "oid3" } })] {
        let mut p = Page::over("", with(changes(vec![]), "/pull/viewerLatestReview", review));
        p.click("commits");
        p.click("since");
        assert_eq!(p.times("pullRequests.changes"), 1);
    }
}

// MARK: Filters, layout and keys

#[test]
fn files_are_filtered() {
    let mut p = Page::new(vec![]);
    p.key("t");
    p.write("A.SW");
    assert_eq!(p.shown(), [A]);
    p.key("cmd-a");
    p.write("nothing");
    assert!(p.shown().is_empty());
    p.key("cmd-a");
    p.key("backspace");
    p.key("escape");
    p.click("filter");
    p.click("kind-3");
    assert_eq!(p.shown(), ["src/b.rs"]);
    p.click("kind-3");
    p.click("deleted");
    assert!(!p.shown().contains(&"src/old.md".into()));
    p.click("manifests");
    assert_eq!(p.shown(), ["package.json"]);
    p.click("clear");
    assert_eq!(p.shown().len(), 5);
    p.click("viewed");
    p.key("escape");
    p.click("viewed/src/a.swift");
    assert!(!p.shown().contains(&A.into()), "a file viewed goes when viewed files are left out");
}
#[test]
fn the_layout_is_chosen_and_kept() {
    let mut p = Page::new(vec![]);
    for (item, key) in [("split", "split"), ("compact", "compact")] {
        p.click("gear");
        p.click(item);
        assert_eq!(p.told("prefs").unwrap()["prefs"][key], true, "{item}");
    }
    p.click("gear");
    p.click("space");
    p.click("hide");
    let kept = p.told("prefs").unwrap()["prefs"].clone();
    assert_eq!(kept["space"], true);
    assert!(!p.shows("hunk/package.json/0"), "white space was all that changed");
    let mut q = Page::over(&kept.to_string(), changes(vec![]));
    assert!(q.read(|page, _| page.prefs.split
        && page.prefs.compact
        && page.prefs.space
        && page.sheet.rows.iter().any(|(_, _, r)| matches!(r, Part::Line(_, _, Some(_))))));
    assert!(!q.shows("hunk/package.json/0"));
}
#[test]
fn files_are_stepped_through() {
    let mut p = Page::new(vec![]);
    p.resize(1340., 260.);
    p.draw();
    let top = |p: &mut Page| p.read(|page, _| page.top.as_ref().and_then(|path| page.at.get(path).copied()));
    p.key("j");
    assert_eq!(top(&mut p), Some(1));
    p.key("j");
    assert_eq!(top(&mut p), Some(2));
    p.key("k");
    assert_eq!(top(&mut p), Some(1));
    p.click("leaf/src/a.swift");
    assert_eq!(top(&mut p), Some(0));
}
#[test]
fn a_lines_menu_copies_links_and_suggests() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello")])]);
    let menu = |p: &mut Page, nth: usize| {
        let at = p.row(A, nth) + point(px(60.), px(0.));
        p.event(5, at);
        p.event(6, at);
        p.draw()
    };
    menu(&mut p, 2);
    p.click("copy");
    assert_eq!(p.copied(), "new");
    menu(&mut p, 2);
    p.click("link");
    // SHA-256 of "src/a.swift", as GitHub names a file.
    assert_eq!(p.copied(), format!("https://github.com/o/r/pull/1/files#diff-{}R31", HASH));
    menu(&mut p, 1);
    assert!(!p.shows("suggest"), "nothing is suggested for a deleted line");
    p.key("escape");
    menu(&mut p, 2);
    p.click("threads");
    assert!(!p.shows("h/T"));
    menu(&mut p, 2);
    p.click("suggest");
    assert_eq!(p.read(|page, _| page.editors[0].text.edit.text.to_string()), "```suggestion\nnew\n```\n");
}
const HASH: &str = "f4b249a097a4444386589d94a706163c6cce7c3b8030d5da4739268563ed7e29";
#[test]
fn keys_are_words_while_something_is_written() {
    let mut p = Page::new(vec![]);
    p.pick(0, 0);
    p.write("injctp");
    assert_eq!(p.read(|page, _| page.editors[0].text.edit.text.to_string()), "injctp");
    assert!(p.read(|page, _| page.menu.is_none() && page.range.is_none() && !page.prefs.minimized));
}

// MARK: What stays

#[test]
fn a_new_commit_leaves_what_is_written() {
    let mut p = Page::new(vec![]);
    p.pick(2, 2);
    p.write("Half a thought");
    p.change(|page| page.refresh());
    let moved = with(with(changes(vec![]), "/pull/headRefOid", json!("oid4")), "/patch", json!(PATCH.replace("+new\n", "")));
    p.answer("pullRequests.changes", moved);
    assert_eq!(p.read(|page, _| page.editors[0].text.edit.text.to_string()), "Half a thought");
    assert!(p.shows("Comment-1"), "its box is with the file, its line being gone");
    p.change(|page| page.refresh());
    p.fail("pullRequests.changes", "Offline");
    assert!(p.read(|page, _| page.data.is_some() && page.error.as_deref() == Some("Offline")), "what was read stays");
}
#[test]
fn a_comment_whose_lines_changed_waits_to_be_placed_again() {
    let mut p = Page::new(vec![]);
    p.pick(2, 2);
    p.write("About this line");
    p.change(|page| page.refresh());
    p.answer(
        "pullRequests.changes",
        with(with(changes(vec![]), "/pull/headRefOid", json!("oid4")), "/patch", json!(PATCH.replace("+new\n", "+other\n"))),
    );
    let id = p.read(|page, _| page.editors[0].id);
    p.change(|page| page.send(id, false));
    assert_eq!(p.times("pullRequests.write"), 0, "it would land on a line nobody wrote about");
    p.pick(2, 2);
    assert_eq!(
        p.read(|page, _| (page.editors.len(), page.editors[0].text.edit.text.to_string())),
        (1, "About this line".into()),
        "moved, not begun again"
    );
    p.change(|page| page.send(id, false));
    assert_eq!((p.written()["head"].clone(), p.written()["body"].clone()), (json!("oid4"), json!("About this line")));
}
#[test]
fn what_is_written_stays_in_sight_when_its_place_is_gone() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.click("r/T");
    p.write("My answer");
    let mut outdated = thread("T", 31, vec![comment("C", "Hello")]);
    outdated["isOutdated"] = json!(true);
    assert!(!p.shows("adrift"));
    p.change(|page| page.refresh());
    p.answer("pullRequests.changes", changes(vec![outdated]));
    assert!(p.shows("adrift"), "over the diff, its thread being outdated");
    let id = p.read(|page, _| page.editors[0].id);
    p.change(|page| page.send(id, false));
    assert_eq!((p.written()["op"].clone(), p.written()["body"].clone()), (json!("reply"), json!("My answer")));
}
#[test]
fn among_some_commits_only_lines_github_can_place_are_commented_on() {
    let mut p = Page::new(vec![]);
    p.pick(2, 2);
    p.write("Hm");
    let why = |p: &mut Page, range, review| p.read(|page, _| page.why_not(&page.editors[0], review).is_some() && page.range == range);
    assert!(!why(&mut p, None, true));
    p.change(|page| (page.range, page.seen) = (Some((0, 1)), Some((0, 1))));
    assert!(why(&mut p, Some((0, 1)), true), "a review is of the latest commit");
    assert!(!why(&mut p, Some((0, 1)), false), "a comment names its commit");
    p.change(|page| page.seen = None);
    assert!(why(&mut p, Some((0, 1)), false), "the commits chosen are not read yet");
}
#[test]
fn edit_chosen_twice_keeps_the_words_once() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello")])]);
    for _ in 0..2 {
        p.change(|page| page.start(Place::Edit("C".into()), "Hello"))
    }
    assert_eq!(p.read(|page, _| page.editors[0].text.edit.text.to_string()), "Hello");
}
#[test]
fn what_was_sent_but_not_read_again_is_said() {
    let mut p = Page::new(vec![]);
    p.pick(2, 2);
    p.write("Sent");
    let id = p.read(|page, _| page.editors[0].id);
    p.change(|page| page.send(id, false));
    p.answer("pullRequests.write", json!({ "unread": true }));
    assert!(
        p.read(|page, _| page.editors.is_empty() && page.error.as_deref().is_some_and(|e| e.starts_with("It was sent"))),
        "sent once, and not kept to be sent again"
    );
}
#[test]
fn its_colours_follow_the_app() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.change(|page| page.look(true, "Menlo"));
    p.draw();
    assert!(p.read(|page, _| page.hub.dark && page.family.as_ref() == "Menlo"));
    assert!(p.shows("h/T"));
}

// MARK: Where an address leads

#[test]
fn an_address_leads_to_its_file_line_or_comment() {
    let mut p = Page::bare("{\"minimized\":true}");
    let last = "src/b.rs".to_string();
    p.resize(1340., 200.);
    // Before the changes are read, it waits for them.
    p.change(|page| page.go(&format!("diff-{}", hashed(&last))));
    let mut said = comment("C", "Hello");
    said["databaseId"] = json!(77);
    p.answer("pullRequests.changes", changes(vec![thread("T", 31, vec![said])]));
    let top = |p: &mut Page| p.read(|page, _| page.top.clone());
    p.draw();
    assert_eq!(top(&mut p).as_deref(), Some(last.as_str()));
    p.change(|page| page.go("discussion_r77"));
    p.draw();
    assert_eq!(top(&mut p).as_deref(), Some(A));
    assert!(p.shows("h/T"), "its comment is opened");
    for nothing in ["", "diff-", "diff-zz", "r99", "issuecomment-1"] {
        p.change(|page| page.go(nothing))
    }
    assert_eq!(top(&mut p).as_deref(), Some("src/a.swift"));
}
#[test]
fn the_page_is_read_again_by_its_key_even_while_writing() {
    let mut p = Page::new(vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.key("cmd-r");
    assert_eq!(p.times("pullRequests.changes"), 2);
    p.key("cmd-r");
    assert_eq!(p.times("pullRequests.changes"), 2, "not while it is being read");
}
#[test]
fn a_review_is_written_and_sent_with_keys_alone() {
    let mut p = Page::new(vec![]);
    p.key("cmd-enter");
    p.write("Fine");
    p.key("escape");
    assert!(p.read(|page, _| page.menu.is_none()));
    p.key("cmd-enter");
    p.write(" by me");
    p.key("cmd-enter");
    assert_eq!(
        p.written(),
        json!({ "op": "submit", "pull": "PR", "review": null, "head": "oid3", "event": "COMMENT", "body": "Fine by me" })
    );
}

mod talk;
