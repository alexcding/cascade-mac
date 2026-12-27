//! What GitHub's "Files changed" page does, done to the page here with a mouse and keys, and what the app is asked for.
//! No window is shown, and nothing is asked of GitHub: what the page tells the app is kept, and each test answers it.
//! The page finds its elements by name in debug builds alone, so these are run without `--release`.
#![cfg(debug_assertions)]
use super::*;
// GPUI has a `test` of its own, which its attribute would find in its place.
use core::prelude::v1::test;
use gpui_kit::component::Root;
use std::cell::RefCell;

const PATCH: &str = "diff --git a/src/a.swift b/src/a.swift\n--- a/src/a.swift\n+++ b/src/a.swift\n@@ -30,4 +30,4 @@ struct A {\n one\n-old\n+new\n three\n four\n@@ -80,2 +80,3 @@\n x\n+y\n z\ndiff --git a/src/b.rs b/src/b.rs\nnew file mode 100644\n--- /dev/null\n+++ b/src/b.rs\n@@ -0,0 +1,2 @@\n+fn b() {\n+}\ndiff --git a/src/old.md b/src/old.md\ndeleted file mode 100644\n--- a/src/old.md\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone\ndiff --git a/src/p.png b/src/p.png\nnew file mode 100644\nBinary files /dev/null and b/src/p.png differ\ndiff --git a/package.json b/package.json\n--- a/package.json\n+++ b/package.json\n@@ -1 +1 @@\n-{}\n+{ }\n";
const A: &str = "src/a.swift";
const PNG: &[u8] = &[0x89, b'P', b'N', b'G', 13, 10, 26, 10];

type Asked = Rc<RefCell<Vec<Value>>>;
struct Page { page: Entity<Review>, asked: Asked, cx: &'static mut VisualTestContext }

fn commit(n: usize) -> Value { json!({ "oid": format!("oid{n}"), "abbreviatedOid": format!("abb{n}"), "messageHeadline": format!("Commit {n}"), "committedDate": "2026-12-20T10:00:00Z", "author": { "name": "Ann" }, "parents": { "nodes": [{ "oid": format!("oid{}", n - 1) }] } }) }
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
fn with(mut to: Value, path: &str, value: Value) -> Value { *to.pointer_mut(path).unwrap_or_else(|| panic!("{path}")) = value; to }

impl Page {
    fn bare(cx: &mut TestAppContext, prefs: &str) -> Self {
        // As the app has it when no chat was opened yet: nothing of a chat's (`install`) is there.
        cx.update(gpui_kit::component::init);
        let asked: Asked = Default::default();
        let (told, prefs, mut page) = (asked.clone(), prefs.to_string(), None);
        let (_, cx) = cx.add_window_view(|window, cx| {
            let review = cx.new(|cx| Review::new(false, &prefs, move |said| told.borrow_mut().push(said), window, cx));
            page = Some(review.clone());
            Root::new(review, window, cx)
        });
        // SAFETY: the context is leaked by `add_window_view`, and lives as long as the test.
        let cx = unsafe { &mut *(cx as *mut VisualTestContext) };
        cx.simulate_resize(size(px(1340.), px(1600.)));
        let mut it = Self { page: page.unwrap(), asked, cx };
        it.page.update(it.cx, |page, cx| page.refresh(cx));
        it.draw();
        it
    }
    fn over(cx: &mut TestAppContext, prefs: &str, data: Value) -> Self {
        let mut it = Self::bare(cx, prefs);
        it.answer("pullRequests.changes", data);
        it
    }
    fn new(cx: &mut TestAppContext, threads: Vec<Value>) -> Self { Self::over(cx, "", changes(threads)) }
    fn draw(&mut self) { self.cx.run_until_parked(); self.cx.update(|window, cx| { let drawn = window.draw(cx); drawn.clear(cx) }); self.cx.run_until_parked() }
    /// Answers the last call of a method.
    fn answer(&mut self, method: &str, with: Value) { let id = self.last(method)["id"].as_u64().unwrap(); self.reply(id, true, &with.to_string()) }
    fn fail(&mut self, method: &str, said: &str) { let id = self.last(method)["id"].as_u64().unwrap(); self.reply(id, false, said) }
    fn reply(&mut self, id: u64, good: bool, said: &str) { let said = said.to_string(); self.page.update(self.cx, |page, cx| page.reply(id, good, &said, cx)); self.draw() }
    fn last(&self, method: &str) -> Value { self.asked.borrow().iter().rev().find(|a| a["method"] == method).cloned().unwrap_or_else(|| panic!("never asked {method}")) }
    fn times(&self, method: &str) -> usize { self.asked.borrow().iter().filter(|a| a["method"] == method).count() }
    fn written(&self) -> Value { self.last("pullRequests.write")["params"].clone() }
    fn told(&self, kind: &str) -> Option<Value> { self.asked.borrow().iter().rev().find(|a| a["type"] == kind).cloned() }
    fn at(&mut self, name: &str) -> Option<Bounds<Pixels>> { self.cx.debug_bounds(Box::leak(name.to_string().into_boxed_str())) }
    fn shows(&mut self, name: &str) -> bool { self.at(name).is_some() }
    fn click(&mut self, name: &str) { let at = self.at(name).unwrap_or_else(|| panic!("{name} is not there")); self.click_at(at.center()) }
    fn click_at(&mut self, at: Point<Pixels>) { self.cx.simulate_mouse_move(at, None, Modifiers::default()); self.cx.simulate_click(at, Modifiers::default()); self.draw() }
    fn key(&mut self, key: &str) { self.cx.simulate_keystrokes(key); self.draw() }
    fn write(&mut self, text: &str) { self.cx.simulate_input(text); self.draw() }
    fn read<T>(&mut self, f: impl FnOnce(&Review, &App) -> T) -> T { self.page.read_with(self.cx, f) }
    /// The place of a row under a file's first hunk, where its "+" is.
    fn row(&mut self, path: &str, nth: usize) -> Point<Pixels> { let hunk = self.at(&format!("hunk/{path}/0")).unwrap(); point(hunk.left() + px(80.), hunk.bottom() + px(24. * nth as f32 + 12.)) }
    /// Presses the "+" of a row, and lets go over another.
    fn pick(&mut self, from: usize, to: usize) {
        let (from, to) = (self.row(A, from), self.row(A, to));
        self.cx.simulate_mouse_move(from, None, Modifiers::default());
        self.draw();
        self.cx.simulate_mouse_down(from, MouseButton::Left, Modifiers::default());
        self.cx.simulate_mouse_move(to + point(px(30.), px(0.)), MouseButton::Left, Modifiers::default());
        self.draw();
        self.cx.simulate_mouse_up(to + point(px(30.), px(0.)), MouseButton::Left, Modifiers::default());
        self.draw()
    }
    /// A pick of one row, written on and sent with a button.
    fn shown(&mut self) -> Vec<String> { self.read(|page, cx| page.state.read(cx).files().iter().map(|f| f.path().to_string()).collect()) }
    fn copied(&mut self) -> String { self.cx.read_from_clipboard().and_then(|c| c.text()).unwrap_or_default() }
}

// MARK: Files put in a comment

fn dropped(p: &mut Page, on: &str, paths: &[&str]) {
    let position = p.at(on).unwrap().center();
    p.cx.simulate_mouse_move(position, None, Modifiers::default());
    p.cx.simulate_event(FileDropEvent::Entered { position, paths: ExternalPaths(paths.iter().map(std::path::PathBuf::from).collect()) });
    p.draw();
    p.cx.simulate_event(FileDropEvent::Submit { position });
    p.draw()
}
fn words(p: &mut Page) -> String { p.read(|page, cx| page.editors[0].text.read(cx).value().to_string()) }
const AT: &str = "https://github.com/user-attachments/assets/1";

#[gpui::test]
fn files_dropped_on_a_box_are_uploaded_into_its_words(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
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
#[gpui::test]
fn a_picture_is_pasted_and_words_are_too(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.pick(1, 1);
    p.cx.write_to_clipboard(ClipboardItem::new_string("Hm. ".into()));
    p.key("cmd-v");
    assert_eq!((words(&mut p).as_str(), p.times("pullRequests.upload")), ("Hm. ", 0));
    p.cx.write_to_clipboard(ClipboardItem::new_image(&Image::from_bytes(ImageFormat::Png, PNG.to_vec())));
    p.key("cmd-v");
    let path = p.last("pullRequests.upload")["params"]["path"].as_str().unwrap().to_string();
    assert_eq!((p.last("pullRequests.upload")["params"]["name"].as_str(), std::fs::read(&path).unwrap().as_slice()), (Some("image.png"), PNG));
    p.answer("pullRequests.upload", json!({ "url": AT }));
    assert_eq!(words(&mut p), format!("Hm. ![image]({AT})"));
    assert!(!std::path::Path::new(&path).exists(), "what was made for it goes");
    assert!(p.read(|page, _| page.shots.read().unwrap().contains_key(AT)), "Preview shows it at once");
}
#[gpui::test]
fn a_file_github_refuses_leaves_no_mark_and_says_why(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.pick(1, 1);
    p.click("files-1");
    p.answer("files.pick", json!({ "paths": ["/x/notes.txt"] }));
    assert_eq!(p.last("pullRequests.upload")["params"]["name"], "notes.txt");
    p.fail("pullRequests.upload", "notes.txt cannot be added");
    assert!(p.read(|page, cx| page.editors[0].text.read(cx).value().is_empty() && page.editors[0].uploading == 0 && page.editors[0].error.as_deref() == Some("notes.txt cannot be added")));
    // Closed without picking.
    p.click("files-1");
    p.answer("files.pick", json!({ "paths": [] }));
    assert_eq!(p.times("pullRequests.upload"), 1);
}
#[gpui::test]
fn those_who_may_not_write_add_no_files(cx: &mut TestAppContext) {
    let mut p = Page::over(cx, "", with(changes(vec![]), "/canWrite", json!(false)));
    p.pick(1, 1);
    assert!(!p.shows("files-1"));
    dropped(&mut p, "box-1", &["/x/a.png"]);
    assert!(p.times("pullRequests.upload") == 0 && p.read(|page, _| page.editors[0].error.as_deref().is_some_and(|e| e.contains("write access"))));
}

// MARK: The files

#[gpui::test]
fn files_are_listed_and_drawn_in_the_trees_order(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello")])]);
    assert_eq!(p.shown(), [A, "src/b.rs", "src/old.md", "src/p.png", "package.json"]);
    for file in p.shown() { assert!(p.shows(&format!("leaf/{file}")), "{file}") }
    p.click("folder/src");
    assert!(!p.shows("leaf/src/a.swift") && p.shows("leaf/package.json"));
    assert_eq!(p.shown().len(), 5, "a folder shut in the tree hides no diff");
    p.click("folder/src");
    p.click("tree");
    assert!(!p.shows("leaf/package.json"));
    assert_eq!(p.told("prefs").unwrap()["prefs"]["tree"], false);
}
#[gpui::test]
fn a_pull_request_that_cannot_be_read_says_so_and_is_tried_again(cx: &mut TestAppContext) {
    let mut p = Page::bare(cx, "");
    p.fail("pullRequests.changes", "No network");
    assert_eq!(p.read(|page, _| page.failed.clone()).as_deref(), Some("No network"));
    p.click("again");
    assert_eq!(p.times("pullRequests.changes"), 2);
    p.answer("pullRequests.changes", changes(vec![]));
    assert!(p.shows("leaf/package.json"));
}
#[gpui::test]
fn a_file_is_marked_as_viewed_and_folds(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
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
#[gpui::test]
fn a_file_viewed_while_the_changes_are_read_again_stays_viewed(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.page.update(p.cx, |page, cx| page.visit(false, cx));
    p.click("viewed/src/a.swift");
    p.answer("pullRequests.write", json!({}));
    // Asked for before the mark was made, so without it.
    p.answer("pullRequests.changes", changes(vec![]));
    assert!(p.read(|page, _| page.viewed.contains(A) && page.folded.contains(A)));
    // One asked for since is right about it, whatever it says.
    p.page.update(p.cx, |page, cx| page.visit(false, cx));
    p.answer("pullRequests.changes", changes(vec![]));
    assert!(p.read(|page, _| !page.viewed.contains(A) && !page.folded.contains(A)));
}
#[gpui::test]
fn files_viewed_on_github_start_folded_and_open_when_they_change(cx: &mut TestAppContext) {
    let mut p = Page::over(cx, "", with(changes(vec![]), "/pull/files/0/viewerViewedState", json!("VIEWED")));
    assert!(p.read(|page, _| page.folded.contains(A)));
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    p.answer("pullRequests.changes", with(changes(vec![]), "/pull/files/0/viewerViewedState", json!("DISMISSED")));
    assert!(p.read(|page, _| !page.folded.contains(A) && !page.viewed.contains(A)));
}
#[gpui::test]
fn the_scroll_bar_shows_once_the_person_scrolls(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    // As on a Mac with a trackpad.
    p.cx.update(|_, cx| gpui_kit::component::Theme::set_scrollbar_mode(gpui_kit::component::scroll::ScrollbarMode::Scrolling, cx));
    p.cx.simulate_resize(size(px(1340.), px(320.)));
    p.draw();
    // It was shown always until then, and fades by the clock.
    std::thread::sleep(std::time::Duration::from_millis(600));
    p.page.update(p.cx, |_, cx| cx.notify());
    p.cx.update(|window, _| window.refresh());
    p.draw();
    let top = |p: &mut Page| p.at(&format!("hunk/{A}/0")).map(|b| b.top());
    // A bar that is not shown leaves a press on its track alone. The pointer is not moved there, which shows it too.
    let press = |p: &mut Page| { p.cx.simulate_click(point(px(1340. - 6.), px(300.)), Modifiers::default()); p.draw() };
    let before = top(&mut p);
    assert!(before.is_some());
    press(&mut p);
    assert_eq!(top(&mut p), before);
    p.cx.simulate_event(gpui::ScrollEvent { position: point(px(800.), px(200.)), delta: gpui::ScrollDelta::Pixels(point(px(0.), px(-20.))), ..Default::default() });
    p.draw();
    let scrolled = top(&mut p);
    assert_ne!(scrolled, before);
    press(&mut p);
    assert_ne!(top(&mut p), scrolled, "the bar is there, and takes the press");
}

#[gpui::test]
fn a_file_folds_and_all_of_them(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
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
#[gpui::test]
fn a_files_menu_goes_to_github(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    for (item, url) in [("view", "https://github.com/o/r/blob/oid3/src/a.swift"), ("edit", "https://github.com/o/r/edit/topic/src/a.swift"), ("delete", "https://github.com/o/r/delete/topic/src/a.swift")] {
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
#[gpui::test]
fn a_file_with_no_lines_to_show_says_why_and_loads(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    assert!(!p.shows("hunk/src/old.md/0"));
    p.click("load/src/old.md");
    assert!(p.shows("hunk/src/old.md/0") && !p.shows("load/src/old.md"));
}
#[gpui::test]
fn pictures_are_asked_for_once(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello"), comment("D", "Again")])]);
    let keys = |p: &Page| p.asked.borrow().iter().filter(|a| a["type"] == "picture").map(|a| a["key"].as_str().unwrap().to_string()).collect::<Vec<_>>();
    let all = ["https://avatars.githubusercontent.com/u/1", "https://avatars.githubusercontent.com/u/2", "oid3:src/p.png"];
    assert_eq!(keys(&p), all);
    p.page.update(p.cx, |page, cx| { page.picture("oid3:src/p.png", PNG, cx); page.picture("https://avatars.githubusercontent.com/u/2", b"", cx) });
    p.draw();
    assert!(p.read(|page, _| page.pictures["oid3:src/p.png"].is_some() && page.missing.contains("https://avatars.githubusercontent.com/u/2")));
    assert_eq!(keys(&p), all);
}

// MARK: Hidden lines

fn whole() -> Value { let lines: Vec<String> = (1..=100).map(|n| match n { 30 => "one".into(), 31 => "new".into(), 32 => "three".into(), 33 => "four".into(), 80 => "x".into(), 81 => "y".into(), 82 => "z".into(), n => format!("line {n}") }).collect(); json!({ "files": { A: lines.join("\n") + "\n" } }) }
#[gpui::test]
fn hidden_lines_are_shown_twenty_at_a_time_and_all_at_once(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    let lines = |p: &mut Page| p.read(|page, _| page.files[page.at[A]].shown.source_lines().filter(|(at, _)| at.side() == DiffSide::Modified).map(|(at, _)| at.line()).collect::<Vec<_>>());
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
#[gpui::test]
fn a_comment_on_a_hidden_line_brings_the_line_out(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 50, vec![comment("C", "Up here")])]);
    p.answer("pullRequests.contents", whole());
    assert!(p.read(|page, _| page.files[page.at[A]].line(false, 50) == Some("line 50")));
    assert!(p.shows("h/T"));
}

// MARK: Writing

#[gpui::test]
fn a_line_is_commented_on(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.pick(2, 2);
    p.write("Nice line");
    assert_eq!(p.told("writing").unwrap()["on"], true);
    p.click("Comment-1");
    assert_eq!(p.written(), json!({ "op": "comment", "pull": "PR", "head": "oid3", "path": A, "body": "Nice line", "line": 31, "side": "RIGHT", "startLine": 31, "startSide": "RIGHT", "review": false }));
    assert!(p.read(|page, _| page.editors[0].sending));
    p.answer("pullRequests.write", json!({ "threads": [thread("T", 31, vec![comment("C", "Nice line")])], "pending": null }));
    assert!(p.read(|page, _| page.editors.is_empty()) && p.shows("h/T"));
    assert_eq!(p.told("writing").unwrap()["on"], false);
}
#[gpui::test]
fn lines_are_picked_in_either_direction_and_over_both_sides(cx: &mut TestAppContext) {
    // Rows: one 30, -old 31, +new 31, three 32, four 33.
    for (from, to, said) in [(3, 4, json!([32, "RIGHT", 33, "RIGHT"])), (4, 3, json!([32, "RIGHT", 33, "RIGHT"])), (1, 2, json!([31, "LEFT", 31, "RIGHT"])), (2, 1, json!([31, "LEFT", 31, "RIGHT"])), (1, 1, json!([31, "LEFT", 31, "LEFT"]))] {
        let mut p = Page::new(cx, vec![]);
        p.pick(from, to);
        p.write("x");
        p.key("cmd-enter");
        let w = p.written();
        assert_eq!(json!([w["startLine"], w["startSide"], w["line"], w["side"]]), said, "{from} to {to}");
    }
}
#[gpui::test]
fn a_comment_starts_a_review_and_the_next_joins_it(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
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
#[gpui::test]
fn an_empty_comment_is_not_sent_and_one_that_failed_is_kept(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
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
    assert!(p.read(|page, cx| page.editors[0].error.as_deref() == Some("Offline") && !page.editors[0].sending && page.editors[0].text.read(cx).value().contains('x') && page.error.is_none()));
    p.click("Comment-1");
    assert_eq!(p.times("pullRequests.write"), 2);
}
#[gpui::test]
fn escape_and_cancel_put_a_comment_away(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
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
#[gpui::test]
fn a_file_is_commented_on(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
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
#[gpui::test]
fn the_boxs_tools_mark_what_is_selected(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    let text = |p: &mut Page| p.read(|page, cx| page.editors[0].text.read(cx).value().to_string());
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

#[gpui::test]
fn a_thread_is_replied_to(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.click("r/T");
    p.write("Hi");
    p.click("Reply-1");
    assert_eq!(p.written(), json!({ "op": "reply", "thread": "T", "comment": 7, "body": "Hi", "review": null }));
    p.answer("pullRequests.write", json!({ "threads": [thread("T", 31, vec![comment("C", "Hello"), comment("D", "Hi")])], "pending": null }));
    p.click("r/T");
    p.write("More");
    p.click("Start a review-2");
    assert_eq!(p.written(), json!({ "op": "startReply", "pull": "PR", "thread": "T", "body": "More" }));
    p.answer("pullRequests.write", json!({ "threads": [thread("T", 31, vec![comment("C", "Hello")])], "pending": { "id": "R", "count": 1 } }));
    p.click("r/T");
    p.write("Joins");
    p.click("Add review reply-3");
    assert_eq!(p.written()["review"], "R");
}
#[gpui::test]
fn a_comment_is_edited_quoted_and_deleted(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.click("more/C");
    p.click("link");
    assert_eq!(p.copied(), "https://github.com/o/r/pull/1#C");
    p.click("more/C");
    p.click("quote");
    assert_eq!(p.read(|page, cx| page.editors[0].text.read(cx).value().to_string()), "> Hello\n\n");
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
#[gpui::test]
fn a_comments_menu_offers_what_github_allows(cx: &mut TestAppContext) {
    let mut said = comment("C", "Hello");
    for can in ["viewerCanUpdate", "viewerCanDelete", "viewerCanMinimize", "viewerCanReact"] { said[can] = json!(false) }
    let mut only = thread("T", 31, vec![said]);
    for can in ["viewerCanReply", "viewerCanResolve"] { only[can] = json!(false) }
    let mut p = Page::new(cx, vec![only]);
    p.click("more/C");
    assert!(p.shows("link"));
    for not in ["quote", "edit", "hide", "delete", "smile/C", "r/T", "s/T"] { assert!(!p.shows(not), "{not}") }
}
#[gpui::test]
fn a_comment_is_hidden_for_a_reason_and_shown_again(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello")])]);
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
#[gpui::test]
fn a_comment_is_reacted_to(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.click("x/C/HEART");
    assert_eq!(p.written(), json!({ "op": "react", "comment": "C", "content": "HEART", "on": false }));
    p.click("smile/C");
    p.click("ROCKET");
    assert_eq!(p.written(), json!({ "op": "react", "comment": "C", "content": "ROCKET", "on": true }));
}
#[gpui::test]
fn a_thread_is_resolved_folds_and_is_opened_again(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello")])]);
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
#[gpui::test]
fn comments_are_minimized_and_opened_one_by_one(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello")]), thread("U", 33, vec![comment("D", "Other")])]);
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
#[gpui::test]
fn an_outdated_thread_is_not_in_the_diff(cx: &mut TestAppContext) {
    let mut old = thread("T", 31, vec![comment("C", "Hello")]);
    old["isOutdated"] = json!(true);
    let mut p = Page::new(cx, vec![old]);
    assert!(!p.shows("h/T") && !p.shows("m/T"));
}

// MARK: The review

#[gpui::test]
fn a_review_is_submitted(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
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
#[gpui::test]
fn a_review_with_pending_comments_is_submitted_without_words_or_discarded(cx: &mut TestAppContext) {
    let mut p = Page::over(cx, "", with(changes(vec![]), "/pending", json!({ "id": "R", "count": 2 })));
    p.key("cmd-enter");
    p.click("send");
    assert_eq!(p.written(), json!({ "op": "submit", "pull": "PR", "review": "R", "head": "oid3", "event": "COMMENT", "body": "" }));
    p.fail("pullRequests.write", "Offline");
    assert!(p.read(|page, _| page.menu == Some(Menu::Submit) && page.error.is_some()));
    p.click("discard");
    assert_eq!(p.written()["op"], "submit", "its comments are gone for good: asked twice");
    p.cx.executor().advance_clock(std::time::Duration::from_secs(6));
    p.draw();
    p.click("discard");
    assert_eq!(p.written()["op"], "submit", "a while later it asks anew");
    p.click("discard");
    assert_eq!(p.written(), json!({ "op": "discard", "review": "R" }));
    p.answer("pullRequests.write", json!({ "threads": [], "pending": null }));
    assert!(p.read(|page, _| page.pending.is_none() && page.menu.is_none()));
}
#[gpui::test]
fn an_author_only_comments_on_their_own(cx: &mut TestAppContext) {
    let mut p = Page::over(cx, "", with(changes(vec![]), "/viewer/login", json!("ann")));
    p.click("submit");
    p.click("APPROVE");
    p.click("REQUEST_CHANGES");
    assert_eq!(p.read(|page, _| page.verdict), "COMMENT");
    p.write("Fine");
    p.key("escape");
    assert!(p.read(|page, _| page.menu.is_none()));
    p.click("submit");
    p.click("send");
    assert_eq!((p.written()["event"].clone(), p.written()["body"].clone()), (json!("COMMENT"), json!("Fine")), "what was written waited");
}
#[gpui::test]
fn a_closed_pull_request_takes_no_review(cx: &mut TestAppContext) {
    let mut p = Page::over(cx, "", with(changes(vec![]), "/pull/state", json!("MERGED")));
    assert!(!p.shows("submit"));
    p.pick(0, 0);
    assert!(p.read(|page, _| page.editors.is_empty() && page.error.is_some()));
}

// MARK: Suggestions

const FIX: &str = "Try\n```suggestion\nbetter\nstill\n```\nok?";
#[gpui::test]
fn a_suggestion_is_committed(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", FIX)])]);
    p.click("a/C/1");
    p.click("commit");
    assert_eq!(p.written(), json!({ "op": "apply", "pull": "PR", "head": "oid3", "repository": "o/r", "branch": "topic", "headline": "Update a.swift", "message": "Suggested by @bob", "suggestions": [{ "path": A, "start": 31, "end": 31, "lines": ["better", "still"] }] }));
    p.answer("pullRequests.write", json!({ "threads": [thread("T", 31, vec![comment("C", FIX)])], "pending": null }));
    assert_eq!(p.written(), json!({ "op": "resolve", "thread": "T", "on": true }));
    assert_eq!(p.times("pullRequests.changes"), 2, "there is a commit more");
}
#[gpui::test]
fn suggestions_are_committed_as_a_batch(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", FIX), comment("D", FIX)]), thread("U", 33, vec![comment("E", FIX)])]);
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
    assert_eq!((w["headline"].as_str(), w["suggestions"].as_array().map(Vec::len)), (Some("Apply suggestions from code review"), Some(2)));
    p.fail("pullRequests.write", "Moved on");
    p.click("drop");
    assert!(p.read(|page, _| page.batch.is_empty()));
    assert_eq!(p.told("writing").unwrap()["on"], false);
}
#[gpui::test]
fn an_older_read_of_the_changes_does_not_take_a_newers_place(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    let read = |p: &mut Page| { p.page.update(p.cx, |page, cx| page.load(cx)); p.last("pullRequests.changes")["id"].as_u64().unwrap() };
    let (old, new) = (read(&mut p), read(&mut p));
    p.reply(new, true, &with(changes(vec![]), "/pull/headRefOid", json!("oid9")).to_string());
    p.reply(old, true, &changes(vec![]).to_string());
    assert!(p.read(|page, _| page.head() == "oid9" && !page.loading));
}
#[gpui::test]
fn a_suggestion_that_cannot_be_committed_offers_no_button(cx: &mut TestAppContext) {
    let one = || thread("T", 31, vec![comment("C", FIX)]);
    let resolved = { let mut t = one(); t["isResolved"] = json!(true); t };
    let left = { let mut t = one(); t["diffSide"] = json!("LEFT"); t };
    let pending = { let mut t = one(); t["comments"][0]["pullRequestReview"]["state"] = json!("PENDING"); t };
    let cases = [("resolved", changes(vec![resolved])), ("on a deleted line", changes(vec![left])), ("pending", changes(vec![pending])), ("closed", with(changes(vec![one()]), "/pull/state", json!("CLOSED"))),
        ("not theirs to write", with(changes(vec![one()]), "/canWrite", json!(false))), ("a fork that lets no one in", with(changes(vec![one()]), "/pull", { let mut pull = changes(vec![])["pull"].clone(); pull["isCrossRepository"] = json!(true); pull }))];
    for (why, data) in cases {
        let mut p = Page::over(cx, "", data);
        if p.shows("m/T") { p.click("m/T") }
        assert!(p.shows("h/T") && !p.shows("a/C/1") && !p.shows("b/C/1"), "{why}");
    }
}

// MARK: Commits

#[gpui::test]
fn commits_are_chosen_from_the_menu(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello")])]);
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
#[gpui::test]
fn commits_are_stepped_through(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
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
#[gpui::test]
fn since_the_last_review_is_offered_only_when_there_is_something(cx: &mut TestAppContext) {
    for review in [Value::Null, json!({ "state": "APPROVED", "commit": { "oid": "oid3" } })] {
        let mut p = Page::over(cx, "", with(changes(vec![]), "/pull/viewerLatestReview", review));
        p.click("commits");
        p.click("since");
        assert_eq!(p.times("pullRequests.changes"), 1);
    }
}

// MARK: Filters, layout and keys

#[gpui::test]
fn files_are_filtered(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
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
#[gpui::test]
fn the_layout_is_chosen_and_kept(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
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
    let mut q = Page::over(cx, &kept.to_string(), changes(vec![]));
    assert!(q.read(|page, cx| page.prefs.split && page.prefs.compact && page.prefs.space && page.state.read(cx).mode() == DiffMode::Split));
    assert!(!q.shows("hunk/package.json/0"));
}
#[gpui::test]
fn files_are_stepped_through(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.cx.simulate_resize(size(px(1340.), px(260.)));
    p.draw();
    let top = |p: &mut Page| p.read(|page, cx| page.state.read(cx).top_file());
    p.key("j");
    assert_eq!(top(&mut p), Some(1));
    p.key("j");
    assert_eq!(top(&mut p), Some(2));
    p.key("k");
    assert_eq!(top(&mut p), Some(1));
    p.click("leaf/src/a.swift");
    assert_eq!(top(&mut p), Some(0));
}
#[gpui::test]
fn a_lines_menu_copies_links_and_suggests(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello")])]);
    let menu = |p: &mut Page, nth: usize| {
        let at = p.row(A, nth) + point(px(60.), px(0.));
        p.cx.simulate_mouse_down(at, MouseButton::Right, Modifiers::default());
        p.cx.simulate_mouse_up(at, MouseButton::Right, Modifiers::default());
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
    assert_eq!(p.read(|page, cx| page.editors[0].text.read(cx).value().to_string()), "```suggestion\nnew\n```\n");
}
const HASH: &str = "f4b249a097a4444386589d94a706163c6cce7c3b8030d5da4739268563ed7e29";
#[gpui::test]
fn keys_are_words_while_something_is_written(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.pick(0, 0);
    p.write("injctp");
    assert_eq!(p.read(|page, cx| page.editors[0].text.read(cx).value().to_string()), "injctp");
    assert!(p.read(|page, _| page.menu.is_none() && page.range.is_none() && !page.prefs.minimized));
}

// MARK: What stays

#[gpui::test]
fn a_new_commit_leaves_what_is_written(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.pick(2, 2);
    p.write("Half a thought");
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    let moved = with(with(changes(vec![]), "/pull/headRefOid", json!("oid4")), "/patch", json!(PATCH.replace("+new\n", "")));
    p.answer("pullRequests.changes", moved);
    assert_eq!(p.read(|page, cx| page.editors[0].text.read(cx).value().to_string()), "Half a thought");
    assert!(p.shows("Comment-1"), "its box is with the file, its line being gone");
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    p.fail("pullRequests.changes", "Offline");
    assert!(p.read(|page, _| page.data.is_some() && page.error.as_deref() == Some("Offline")), "what was read stays");
}
#[gpui::test]
fn a_comment_whose_lines_changed_waits_to_be_placed_again(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.pick(2, 2);
    p.write("About this line");
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    p.answer("pullRequests.changes", with(with(changes(vec![]), "/pull/headRefOid", json!("oid4")), "/patch", json!(PATCH.replace("+new\n", "+other\n"))));
    let id = p.read(|page, _| page.editors[0].id);
    p.page.update(p.cx, |page, cx| page.send(id, false, cx));
    assert_eq!(p.times("pullRequests.write"), 0, "it would land on a line nobody wrote about");
    p.pick(2, 2);
    assert_eq!(p.read(|page, cx| (page.editors.len(), page.editors[0].text.read(cx).value().to_string())), (1, "About this line".into()), "moved, not begun again");
    p.page.update(p.cx, |page, cx| page.send(id, false, cx));
    assert_eq!((p.written()["head"].clone(), p.written()["body"].clone()), (json!("oid4"), json!("About this line")));
}
#[gpui::test]
fn what_is_written_stays_in_sight_when_its_place_is_gone(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.click("r/T");
    p.write("My answer");
    let mut outdated = thread("T", 31, vec![comment("C", "Hello")]);
    outdated["isOutdated"] = json!(true);
    assert!(!p.shows("adrift"));
    p.page.update(p.cx, |page, cx| page.refresh(cx));
    p.answer("pullRequests.changes", changes(vec![outdated]));
    assert!(p.shows("adrift"), "over the diff, its thread being outdated");
    let id = p.read(|page, _| page.editors[0].id);
    p.page.update(p.cx, |page, cx| page.send(id, false, cx));
    assert_eq!((p.written()["op"].clone(), p.written()["body"].clone()), (json!("reply"), json!("My answer")));
}
#[gpui::test]
fn among_some_commits_only_lines_github_can_place_are_commented_on(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.pick(2, 2);
    p.write("Hm");
    let why = |p: &mut Page, range, review| p.read(|page, _| page.why_not(&page.editors[0], review).is_some() && page.range == range);
    assert!(!why(&mut p, None, true));
    p.page.update(p.cx, |page, _| (page.range, page.seen) = (Some((0, 1)), Some((0, 1))));
    assert!(why(&mut p, Some((0, 1)), true), "a review is of the latest commit");
    assert!(!why(&mut p, Some((0, 1)), false), "a comment names its commit");
    p.page.update(p.cx, |page, _| page.seen = None);
    assert!(why(&mut p, Some((0, 1)), false), "the commits chosen are not read yet");
}
#[gpui::test]
fn edit_chosen_twice_keeps_the_words_once(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello")])]);
    for _ in 0..2 { p.page.update_in(p.cx, |page, window, cx| page.start(Place::Edit("C".into()), "Hello", window, cx)) }
    assert_eq!(p.read(|page, cx| page.editors[0].text.read(cx).value().to_string()), "Hello");
}
#[gpui::test]
fn what_was_sent_but_not_read_again_is_said(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.pick(2, 2);
    p.write("Sent");
    let id = p.read(|page, _| page.editors[0].id);
    p.page.update(p.cx, |page, cx| page.send(id, false, cx));
    p.answer("pullRequests.write", json!({ "unread": true }));
    assert!(p.read(|page, _| page.editors.is_empty() && page.error.as_deref().is_some_and(|e| e.starts_with("It was sent"))), "sent once, and not kept to be sent again");
}
#[gpui::test]
fn its_colours_follow_the_app(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.page.update(p.cx, |page, cx| page.look(true, "Menlo", cx));
    p.draw();
    assert!(p.read(|page, _| page.hub.dark && page.family.as_ref() == "Menlo"));
    assert!(p.shows("h/T"));
}

// MARK: Where an address leads

#[gpui::test]
fn an_address_leads_to_its_file_line_or_comment(cx: &mut TestAppContext) {
    let mut p = Page::bare(cx, "{\"minimized\":true}");
    let last = "src/b.rs".to_string();
    p.cx.simulate_resize(size(px(1340.), px(200.)));
    // Before the changes are read, it waits for them.
    p.page.update(p.cx, |page, cx| page.go(&format!("diff-{}", hashed(&last)), cx));
    let mut said = comment("C", "Hello");
    said["databaseId"] = json!(77);
    p.answer("pullRequests.changes", changes(vec![thread("T", 31, vec![said])]));
    let top = |p: &mut Page| p.read(|page, cx| { let state = page.state.read(cx); state.top_file().map(|at| state.files()[at].path().to_string()) });
    p.draw();
    assert_eq!(top(&mut p).as_deref(), Some(last.as_str()));
    p.page.update(p.cx, |page, cx| page.go("discussion_r77", cx));
    p.draw();
    assert_eq!(top(&mut p).as_deref(), Some(A));
    assert!(p.shows("h/T"), "its comment is opened");
    for nothing in ["", "diff-", "diff-zz", "r99", "issuecomment-1"] { p.page.update(p.cx, |page, cx| page.go(nothing, cx)) }
    assert_eq!(top(&mut p).as_deref(), Some("src/a.swift"));
}
#[gpui::test]
fn the_page_is_read_again_by_its_key_even_while_writing(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![thread("T", 31, vec![comment("C", "Hello")])]);
    p.key("cmd-r");
    assert_eq!(p.times("pullRequests.changes"), 2);
    p.key("cmd-r");
    assert_eq!(p.times("pullRequests.changes"), 2, "not while it is being read");
}
#[gpui::test]
fn a_review_is_written_and_sent_with_keys_alone(cx: &mut TestAppContext) {
    let mut p = Page::new(cx, vec![]);
    p.key("cmd-enter");
    p.write("Fine");
    p.key("escape");
    assert!(p.read(|page, _| page.menu.is_none()));
    p.key("cmd-enter");
    p.write(" by me");
    p.key("cmd-enter");
    assert_eq!(p.written(), json!({ "op": "submit", "pull": "PR", "review": null, "head": "oid3", "event": "COMMENT", "body": "Fine by me" }));
}

mod talk;
