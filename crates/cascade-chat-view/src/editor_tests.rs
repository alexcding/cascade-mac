use super::*;
use rune::Env;
use std::cell::Cell;

const SWIFT: &str = "import Foundation\n\nfunc greet() {\n    print(\"hello\")\n}\n";

fn open(text: &str, path: &str) -> (Runtime<Editor>, Rc<Cell<usize>>) {
    let told = Rc::new(Cell::new(0));
    let count = told.clone();
    let page = Editor::new(text, path, false, Look::default(), move || count.set(count.get() + 1));
    (shown(page), told)
}
fn shown(mut page: Editor) -> Runtime<Editor> {
    page.resize((600., 400.));
    page.focus(true);
    let mut rt = Runtime::new(page, <Editor as Page>::view, (600., 400.), Env::default());
    rt.update(|s, tx| s.changed(tx));
    settle(&mut rt);
    rt
}
fn settle(rt: &mut Runtime<Editor>) {
    for _ in 0..4 {
        Editor::tick(rt);
        rt.step_headless(0.016);
    }
}
fn keys(rt: &mut Runtime<Editor>, keys: &[&str]) {
    for key in keys { Editor::key(rt, key, |_| {}) }
}
fn edit(rt: &mut Runtime<Editor>, f: impl FnOnce(&mut Editor)) {
    rt.update(|s, tx| { f(s); s.changed(tx) });
    settle(rt)
}

#[test]
fn types_and_undoes_to_what_was_saved() {
    let (mut rt, told) = open("one\n", "a.txt");
    assert!(rt.has_focus());
    assert!(!rt.state.dirty());
    keys(&mut rt, &["type:a", "type:b"]);
    assert_eq!(rt.state.text(), "abone\n");
    assert!(rt.state.dirty() && told.get() >= 1);
    keys(&mut rt, &["cmd-z", "cmd-z"]);
    assert_eq!(rt.state.text(), "one\n");
    assert!(!rt.state.dirty(), "undone, it is as it was saved");
}
#[test]
fn a_save_covers_what_it_was_given_and_no_more() {
    let (mut rt, _) = open("one", "a.txt");
    keys(&mut rt, &["type:a"]);
    let version = rt.state.version();
    assert_eq!(rt.state.submit(), "aone");
    keys(&mut rt, &["type:b"]);
    assert!(rt.state.acknowledge(version), "typed since");
    keys(&mut rt, &["cmd-z"]);
    assert!(!rt.state.dirty(), "undone to what is on disk");
    assert!(!rt.state.acknowledge(version), "an answer twice changes nothing");
}
#[test]
fn line_ends_stay_as_the_file_has_them() {
    let (mut rt, _) = open("a\r\nb\r\n", "a.txt");
    assert_eq!(rt.state.text(), "a\nb\n");
    assert!(!rt.state.dirty());
    keys(&mut rt, &["paste:x\r\ny\r\n"]);
    assert_eq!(rt.state.submit(), "x\r\ny\r\na\r\nb\r\n");
    // Mixed ends are the file's own business: written back byte for byte.
    let mut mixed = Editor::new("a\r\nb\n", "a.txt", false, Look::default(), || {});
    assert_eq!(mixed.submit(), "a\r\nb\n");
}
#[test]
fn read_only_and_frozen_take_no_text() {
    let mut rt = shown(Editor::new("one", "a.txt", true, Look::default(), || {}));
    keys(&mut rt, &["type:a", "paste:b", "commit:c", "backspace", "delete", "enter", "comment", "tab", "cut", "kill"]);
    assert_eq!(rt.state.text(), "one");
    let (mut rt, _) = open("one", "a.txt");
    edit(&mut rt, |e| e.freeze(true));
    keys(&mut rt, &["type:a", "enter"]);
    edit(&mut rt, |e| e.replace(&[(0..1, "x".into())]));
    assert_eq!(rt.state.text(), "one");
    edit(&mut rt, |e| e.freeze(false));
    keys(&mut rt, &["type:a"]);
    assert_eq!(rt.state.text(), "aone");
}
#[test]
fn copies_and_cuts_the_selection() {
    let (mut rt, _) = open("one two", "a.txt");
    let mut copied = String::new();
    Editor::key(&mut rt, "copy", |t| copied = t.into());
    assert_eq!(copied, "", "nothing is selected");
    edit(&mut rt, |e| e.select(0..3));
    Editor::key(&mut rt, "cut", |t| copied = t.into());
    assert_eq!((copied.as_str(), rt.state.text()), ("one", " two"));
}
#[test]
fn counts_as_appkit_does() {
    let (mut rt, _) = open("a😀é b", "a.txt");
    edit(&mut rt, |e| e.select(1..4));
    assert_eq!(rt.state.edit.selected(), "😀é");
    assert_eq!(rt.state.selection(), 1..4);
    edit(&mut rt, |e| e.replace(&[(1..3, "x".into()), (5..6, "yy".into())]));
    assert_eq!(rt.state.text(), "axé yy");
    keys(&mut rt, &["cmd-z"]);
    assert_eq!(rt.state.text(), "a😀é b", "all of it is one step");
    edit(&mut rt, |e| e.select(90..95));
    assert_eq!(rt.state.selection(), 6..6);
}
#[test]
fn replacing_all_leaves_the_caret_in_its_place() {
    let (mut rt, _) = open("line 1\nline 2\nline 3\n", "a.txt");
    edit(&mut rt, |e| e.select(13..13));
    edit(&mut rt, |e| e.replace(&[(0..4, "é".into()), (7..11, "é".into()), (14..18, "é".into())]));
    keys(&mut rt, &["type:!"]);
    assert_eq!(rt.state.text(), "é 1\né 2!\né 3\n");
    edit(&mut rt, |e| e.select(1..7));
    edit(&mut rt, |e| e.replace(&[(0..2, "ab".into()), (4..5, "row".into())]));
    assert_eq!(rt.state.edit.selected(), "1\nrow 2", "from the end of a word replaced under it");
}
#[test]
fn a_comment_goes_before_indents_of_other_spaces() {
    let (mut rt, _) = open("  a\n\u{3000}b", "a.swift");
    keys(&mut rt, &["cmd-a", "comment"]);
    assert_eq!(rt.state.text(), "  // a\n// \u{3000}b");
}
#[test]
fn a_matched_range_goes_with_the_next_change() {
    let (mut rt, _) = open("one one", "a.txt");
    edit(&mut rt, |e| e.mark(&[0..3, 4..7]));
    assert_eq!(rt.state.marks, [0..3, 4..7]);
    keys(&mut rt, &["type:a"]);
    assert!(rt.state.marks.is_empty());
}
#[test]
fn comments_lines_and_takes_it_back() {
    let (mut rt, _) = open(SWIFT, "a.swift");
    edit(&mut rt, |e| e.select(19..SWIFT.len() - 1));
    keys(&mut rt, &["comment"]);
    assert_eq!(rt.state.text(), "import Foundation\n\n// func greet() {\n//     print(\"hello\")\n// }\n");
    keys(&mut rt, &["comment"]);
    assert_eq!(rt.state.text(), SWIFT);
    let (mut rt, _) = open("<p>hi</p>", "a.html");
    keys(&mut rt, &["comment"]);
    assert_eq!(rt.state.text(), "<!-- <p>hi</p> -->");
    keys(&mut rt, &["comment"]);
    assert_eq!(rt.state.text(), "<p>hi</p>");
    let (mut rt, _) = open("{}", "a.json");
    keys(&mut rt, &["comment"]);
    assert_eq!(rt.state.text(), "{}", "JSON has no comments");
}
#[test]
fn indents_as_the_file_does() {
    let (mut rt, _) = open("a:\n  b: 1\n  c: 2\n", "a.yml");
    edit(&mut rt, |e| e.select(3..16));
    keys(&mut rt, &["tab"]);
    assert_eq!(rt.state.text(), "a:\n    b: 1\n    c: 2\n");
    keys(&mut rt, &["shift-tab", "shift-tab"]);
    assert_eq!(rt.state.text(), "a:\nb: 1\nc: 2\n");
    let (mut rt, _) = open("all:\n\tcc a.c\n", "Makefile");
    keys(&mut rt, &["tab"]);
    assert_eq!(rt.state.text(), "\tall:\n\tcc a.c\n");
    assert_eq!(rt.state.selection(), 1..1, "the caret stays by its words");
}
#[test]
fn a_new_line_keeps_the_indent_and_pairs_close() {
    let (mut rt, _) = open("    a", "a.swift");
    keys(&mut rt, &["end", "enter", "type:("]);
    assert_eq!(rt.state.text(), "    a\n    ()");
}
#[test]
fn kill_takes_the_rest_of_the_line_then_its_end() {
    let (mut rt, _) = open("one two\nthree", "a.txt");
    edit(&mut rt, |e| e.go(1, 4));
    keys(&mut rt, &["kill"]);
    assert_eq!(rt.state.text(), "one\nthree");
    keys(&mut rt, &["kill"]);
    assert_eq!(rt.state.text(), "onethree");
}
#[test]
fn goes_to_a_line_and_shows_it() {
    let text = (1..=500).map(|n| format!("line {n}\n")).collect::<String>();
    let (mut rt, _) = open(&text, "a.txt");
    edit(&mut rt, |e| e.go(300, 6));
    assert_eq!(&text[rt.state.selection().start..][..3], "300");
    let place = rt.state.place(rt.state.selection()).unwrap();
    assert!(place[1] > 0. && place[1] < 400., "in sight: {place:?}");
    assert!(rt.state.layout.scroll_offset()[1] > 1000.);
    // Past the end is the end.
    edit(&mut rt, |e| e.go(9_000, 9_000));
    assert_eq!(rt.state.selection().start, text.len());
}
#[test]
fn a_place_asked_before_it_is_shown_is_gone_to_once_it_is() {
    let text = "x\n".repeat(900);
    let mut page = Editor::new(&text, "a.txt", false, Look::default(), || {});
    page.go(700, 1);
    let rt = shown(page);
    assert!(rt.state.reveal.is_none() && rt.state.layout.scroll_offset()[1] > 1000.);
}
#[test]
fn text_being_composed_is_not_yet_the_files() {
    let (mut rt, _) = open("", "a.txt");
    keys(&mut rt, &["marked:ni"]);
    assert!(rt.state.edit.is_composing());
    keys(&mut rt, &["commit:你"]);
    assert_eq!(rt.state.text(), "你");
    assert!(rt.state.dirty());
}
#[test]
fn a_shift_click_selects_to_it() {
    let (mut rt, _) = open("one two three", "a.txt");
    let [x, y, ..] = rt.state.place(7..7).unwrap();
    keys(&mut rt, &["held:shift-"]);
    rt.pointer_move(x, y + 5.);
    rt.pointer_down(x, y + 5.);
    rt.pointer_up(x, y + 5.);
    settle(&mut rt);
    assert_eq!(rt.state.selection(), 0..7);
    keys(&mut rt, &["held:"]);
    rt.pointer_down(x, y + 5.);
    rt.pointer_up(x, y + 5.);
    settle(&mut rt);
    assert_eq!(rt.state.selection(), 7..7);
}
#[test]
fn knows_the_common_files() {
    for path in ["a.swift", "a.rs", "a.ts", "a.tsx", "a.js", "a.py", "a.go", "a.java", "a.kt", "a.c", "a.cpp", "a.h", "a.m", "a.rb", "a.sh", "a.json", "a.yml", "a.toml", "a.md", "a.html", "a.css", "a.sql", "Dockerfile", "Makefile"] {
        assert!(lang_for_path(path).is_some_and(rune_kit::syntax::known), "{path}: {:?}", lang_for_path(path));
    }
}

#[test]
fn marks_its_changes_and_puts_one_back() {
    let said = Rc::new(std::cell::RefCell::new(vec![]));
    let heard = said.clone();
    let now = "a\nB\nc\nnew\nd\n";
    let page = Editor::new(now, "f.txt", false, Look::default(), || {}).saying(move |s| heard.borrow_mut().push(s.to_string()));
    let mut rt = shown(page);
    let patch = "@@ -1,4 +1,5 @@\n a\n-b\n+B\n c\n+new\n d\n";
    edit(&mut rt, |e| e.compare(patch, false));
    assert_eq!(rt.state.changes().len(), 2);
    assert!(said.borrow().last().unwrap().contains("\"count\":2"));
    // The caret goes from change to change, round past the last.
    edit(&mut rt, |e| { e.go(1, 1); assert_eq!(e.step(true), 1); assert_eq!(e.step(true), 2); assert_eq!(e.step(true), 1); });
    // Putting the changed line back leaves the added one, and is one step to undo.
    edit(&mut rt, |e| assert!(e.revert(0, 1)));
    assert_eq!(rt.state.text(), "a\nb\nc\nnew\nd\n");
    assert_eq!(rt.state.changes().len(), 1);
    edit(&mut rt, |e| assert!(!e.revert(0, 1), "it starts elsewhere now"));
    keys(&mut rt, &["cmd-z"]);
    assert_eq!(rt.state.text(), now);
    // A new file is all added; no patch is no change.
    edit(&mut rt, |e| e.compare("", true));
    assert_eq!(rt.state.changes().len(), 1);
    edit(&mut rt, |e| e.compare("", false));
    assert!(rt.state.changes().is_empty());
}
