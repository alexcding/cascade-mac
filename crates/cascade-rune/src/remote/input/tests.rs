use super::*;
use tokio::sync::oneshot;
pub(super) fn setup() -> (State, Page) {
    let mut s = State::new();
    let page = Page::Task("local".into());
    s.model.library.tasks.push(cascade_backend::Session {
        id: "local".into(),
        cli: "codex".into(),
        worktree: "/repo/host".into(),
        ..Default::default()
    });
    let mut sh = session::Terminal::fixture(b"private shell prompt");
    sh.run = "here".into();
    sh.pid = Some(42);
    sh.service = Some(3);
    s.shells.insert(page.clone(), sh);
    s.model.settings.remote = json!({"enabled":true});
    (s, page)
}
pub(super) fn post(s: &mut State, msg: Value) -> oneshot::Receiver<Answer> {
    let (reply, result) = oneshot::channel();
    s.paired_input(
        "a".into(),
        serde_json::from_value(msg).unwrap(),
        reply,
        &mut Tx::default(),
    );
    result
}
pub(super) fn chat() -> Value {
    json!({"task":"local","run":"here","mode":"chat"})
}
pub(super) fn line() -> Value {
    json!({"task":"local","run":"here","mode":"terminal"})
}
#[test]
fn draft_exchange_keeps_terminal_text_separate_and_compares_each_edit() {
    let (mut s, page) = setup();
    let query = |target, from: &str, to: &str| json!({"input":{"target":target,"previous":from,"replacement":to,"shareTerminal":true}});
    let ask = |s: &mut State, msg| post(s, msg).try_recv().unwrap();
    assert!(ask(&mut s, json!({"input":{"target":line()}})).is_err());
    assert_eq!(
        ask(&mut s, query(line(), "", "preview")).unwrap(),
        "preview"
    );
    assert_eq!(ask(&mut s, query(chat(), "", "chat")).unwrap(), "chat");
    assert_eq!(ask(&mut s, query(chat(), "", "other")).unwrap(), "chat");
    assert_eq!(s.model.drafts[&page].text, "chat");
    s.act(Action::Select(page.clone()), &mut Tx::default());
    assert_eq!(s.model.work.draft.text, "chat");
    assert_eq!(s.shared_line().unwrap().text.text, "preview");
    assert_eq!(ask(&mut s, query(chat(), "chat", "next")).unwrap(), "next");
    assert_eq!(s.model.work.draft.text, "next");
    assert!(s.shells[&page].delivery.is_none());
    s.shells.get_mut(&page).unwrap().run = "new".into();
    assert!(s.shared_line().is_none());
    assert!(ask(&mut s, query(chat(), "next", "lost")).is_err());
    assert_eq!(s.model.work.draft.text, "next");
    s.retire_inputs(&mut Tx::default());
    assert!(s.host.input.lines.is_empty());
}
#[test]
fn draft_tools_preserve_the_phone_utf16_caret_and_never_change_the_host() {
    let (mut s, page) = setup();
    for (text, tool, suffix, caret) in [
        ("", "commands", "/", 1),
        ("𐐀", "mention", " @", 4),
        ("𐐀", "code", "\n\x60\x60\x60\n\n\x60\x60\x60", 7),
    ] {
        let msg = json!({"compose":{"target":chat(),"action":"edit","text":text,"tool":tool}});
        let result: Value =
            serde_json::from_str(&post(&mut s, msg).try_recv().unwrap().unwrap()).unwrap();
        assert_eq!(result["draft"], format!("{text}{suffix}"));
        assert_eq!(result["caret"], caret);
        assert!(!s.model.drafts.contains_key(&page));
    }
    assert!(
        post(
            &mut s,
            json!({"compose":{"target":line(),"action":"edit","text":"","tool":"commands"}})
        )
        .try_recv()
        .unwrap()
        .is_err()
    );
}
#[test]
fn completions_use_the_host_checkout_and_discard_answers_after_a_run_change() {
    let (mut s, page) = setup();
    let (api, requests) = api::test_client();
    s.api = Some(api);
    let mut file = post(
        &mut s,
        json!({"compose":{"target":chat(),"text":"src","action":"files","cwd":"/other"}}),
    );
    let req = requests.try_recv().unwrap();
    assert_eq!(req.body["params"]["cwd"], "/repo/host");
    s.reply(req.target,Ok(json!({"entries":[{"kind":"file","path":"src/A B.c"},{"kind":"file","path":"bad\nfile"}]})),&mut Tx::default());
    let data: Value = serde_json::from_str(&file.try_recv().unwrap().unwrap()).unwrap();
    assert_eq!(
        data["items"],
        json!([{"title":"A B.c","insert":"@\"src/A B.c\" ","kind":"file","detail":"src/A B.c"}])
    );
    let mut cmd = post(
        &mut s,
        json!({"compose":{"target":chat(),"text":"re","action":"commands"}}),
    );
    let req = requests.try_recv().unwrap();
    assert_eq!(
        req.path,
        "/api/agent/commands?cli=codex&worktree=%2Frepo%2Fhost"
    );
    s.shells.get_mut(&page).unwrap().run = "changed".into();
    s.reply(
        req.target,
        Ok(json!({"commands":[{"name":"review"}]})),
        &mut Tx::default(),
    );
    assert!(cmd.try_recv().unwrap().is_err());
}

#[test]
fn terminal_draft_expires_or_drops_stale_input_on_a_new_mount() {
    let (mut s, page) = setup();
    let mut tx = Tx::default();
    s.act(Action::Select(page.clone()), &mut tx);
    s.act(Action::Terminal(true), &mut tx);
    let set = |s: &mut State, text: &str| {
        post(s,json!({"input":{"target":line(),"shareTerminal":true,"previous":"","replacement":text}})).try_recv().unwrap().unwrap()
    };
    assert_eq!(set(&mut s, "hello"), "hello");
    let line = s.shared_line().unwrap();
    let mount = line.mount;
    let id = line.text.model_id();
    s.send_line(mount, id, &mut tx);
    assert!(s.shared_line().unwrap().error.is_some());
    assert!(s.shells[&page].delivery.is_none());
    s.shells.get_mut(&page).unwrap().mount = Uuid::new_v4();
    assert!(s.shared_line_edit(mount, id).is_none());
    assert_eq!(set(&mut s, "other"), "other");
    s.send_line(mount, id, &mut tx);
    assert_eq!(s.shared_line().unwrap().text.text, "other");
    assert!(s.shared_line().unwrap().error.is_none());
    s.host.input.lines.get_mut(&page).unwrap().until = 0.;
    assert!(s.expire_inputs(&mut tx));
    assert!(s.shared_line().is_none());
}

#[cfg(target_os = "macos")]
pub(super) fn with_cli(run: impl FnOnce(&mut State, Page, &std::path::Path)) {
    use std::{fs, os::unix::fs::PermissionsExt, sync::Arc};
    let dir = tempfile::Builder::new()
        .prefix("phone-pty")
        .tempdir_in("/tmp")
        .unwrap();
    let stub = dir.path().join("reply-cli");
    fs::write(
        &stub,
        r#"#!/bin/sh
printf '\033[?2004h› Ask Codex to do anything\r\n? for shortcuts'
IFS= read -r line
printf '%s' "$line" > received
sleep 5
"#,
    )
    .unwrap();
    fs::set_permissions(&stub, fs::Permissions::from_mode(0o700)).unwrap();
    let (mut s, page) = setup();
    let mut cmd = session::launch(
        dir.path().to_str().unwrap(),
        s.model.library.tasks.first(),
        "",
    );
    cmd.get_argv_mut()[0] = stub.as_os_str().into();
    let mut term = session::daemon::start(
        dir.path().into(),
        "local".into(),
        Some(cmd),
        Arc::new(|| {}),
        None,
    );
    for _ in 0..200 {
        term.poll();
        if term.parser.screen().contents().contains("shortcuts") {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(25));
    }
    assert!(
        term.parser.screen().contents().contains("shortcuts"),
        "{:?}",
        term.ended
    );
    s.shells.insert(page.clone(), term);
    s.act(Action::Select(page.clone()), &mut Tx::default());
    run(&mut s, page.clone(), &dir.path().join("received"));
    s.shells
        .remove(&page)
        .unwrap()
        .shutdown()
        .unwrap()
        .join()
        .unwrap();
    assert!(session::daemon::existing(dir.path()).is_empty());
}
#[cfg(target_os = "macos")]
pub(super) fn received(s: &mut State, page: &Page, path: &std::path::Path) -> String {
    for _ in 0..150 {
        s.poll(0., &mut Tx::default());
        if s.shells[page].delivery.is_none() && path.exists() {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    assert!(s.shells[page].delivery.is_none());
    std::fs::read_to_string(path).unwrap()
}
#[cfg(target_os = "macos")]
#[test]
fn local_send_of_shared_line_preserves_chat_and_later_edits() {
    with_cli(|s, page, path| {
        s.act(Action::Terminal(true), &mut Tx::default());
        s.model.work.draft = TextEdit::new("chat");
        let mut to = line();
        to["run"] = json!(s.shells[&page].run);
        let set = |s: &mut State, from: &str, text: &str| {
            post(s,json!({"input":{"target":to,"shareTerminal":true,"previous":from,"replacement":text}})).try_recv().unwrap().unwrap()
        };
        assert_eq!(set(s, "", "one"), "one");
        let line = s.shared_line().unwrap();
        let (mount, id) = (line.mount, line.text.model_id());
        s.send_line(mount, id, &mut Tx::default());
        assert!(
            s.shells[&page].delivery.is_some(),
            "{:?}",
            s.shared_line().unwrap().error
        );
        s.send_line(mount, id, &mut Tx::default());
        assert_eq!(set(s, "one", "later"), "later");
        assert_eq!(received(s, &page, path), "\x1b[200~one\x1b[201~");
        assert_eq!(s.shared_line().unwrap().text.text, "later");
        assert_eq!(s.model.work.draft.text, "chat");
    });
}
#[cfg(target_os = "macos")]
#[test]
fn paired_send_of_chat_resolves_only_the_owned_attachment_and_confirms_after_return() {
    with_cli(|s, page, path| {
        let mut to = chat();
        to["run"] = json!(s.shells[&page].run);
        let mut files = Uploads::default();
        let file = Uuid::new_v4().to_string();
        let piece = serde_json::from_value(
            json!({"id":file,"name":"hello.txt","offset":0,"size":2,"data":"aGk="}),
        )
        .unwrap();
        files.take("a", piece).unwrap();
        let (client, calls) = api::test_client();
        s.api = Some(client);
        s.model.work.draft = TextEdit::new("review");
        let msg = json!({"chat":{"target":to,"files":[file],"text":"review"}});
        let mut response = post(s, msg);
        let Target::InputWork(work) = calls.try_recv().unwrap().target else {
            panic!()
        };
        let Job::Attach(sub) = work.0 else { panic!() };
        let attachments = files.resolve(&sub.from, &sub.chat.files).unwrap();
        let literal = attachments[0].path.clone();
        assert!(response.try_recv().is_err());
        s.send_shared(sub, attachments);
        assert!(s.shells[&page].delivery.is_some());
        assert_eq!(s.model.work.draft.text, "review");
        assert_eq!(
            received(s, &page, path),
            format!(
                "\x1b[200~{} \x1b[201~\x1b[200~review\x1b[201~",
                literal.display()
            )
        );
        assert!(response.try_recv().unwrap().is_ok());
        assert!(s.model.work.draft.text.is_empty());
        drop(files);
        assert_eq!(std::fs::read(literal).unwrap(), b"hi");
    });
}
