use super::*;

use std::time::Duration;

#[test]
fn workspace_material_and_pane_switching() {
    let mut rt = app().headless_runtime((1360., 850.), rune::Env::new(true, 1.));
    rt.update(|s, _| preview::workspace(s));
    rt.frame(0.);
    assert!(rt.find("composer").is_some());
    assert!(rt.system_materials().is_empty());
    assert_eq!(rt.effect_slots().count(), 0);
    assert!(rt.find("changed-files").is_some());
    rt.click("toggle-file-tree");
    rt.frame(0.15);
    assert!(rt.find("changed-files").is_none());
    rt.click("files-title");
    rt.frame(0.2);
    assert_eq!(rt.state.model.active_panel(), Panel::Files);
    assert_eq!(rt.state.model.work.panel, Panel::Changes);
    rt.click("hide-pane");
    rt.frame(0.);
    assert!(rt.find("inspector").is_none());
    assert!(rt.find("composer").is_some());
}
#[test]
fn new_chat_page_can_be_cancelled_at_minimum_size() {
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(false, 1.));
    rt.update(|s, _| preview::dashboard(s));
    for key in ["new-task", "chat-mode", "nav-Dashboard"] {
        rt.frame(0.);
        assert!(rt.find(key).is_some(), "{key}");
        rt.click(key);
    }
    assert_eq!(rt.state.model.form.sheet, Sheet::Closed);
    assert_eq!(rt.state.model.page, Page::Dashboard);
}
#[test]
fn documents_survive_panel_changes_and_inflight_saves() {
    let mut s = State::new();
    preview::workspace(&mut s);
    let mut tx = Tx::default();
    s.model.work.doc = Document {
        filename: "test".into(),
        revision: "a".into(),

        ..Default::default()
    };
    s.model.work.doc.replace_text("older");
    let b = s.model.work.doc.buffer.as_mut().unwrap();
    let stamp = session::draft_stamp(b.input());
    b.submit();
    s.model.work.doc.replace_text("new");
    s.model.reduce(Action::Open(Panel::Editor));
    s.model.reduce(Action::Inspector);
    assert_eq!(s.model.reduce(Action::Inspector).into_iter().count(), 0);
    s.model.reduce(Action::Show(Sheet::Task));
    assert_eq!(s.model.form.sheet, Sheet::Closed);
    s.model.reduce(Action::Select(Page::Dashboard));
    assert!(s.model.page.workspace());
    assert!(!s.close(&mut tx));
    s.reply(
        Target::Write(Write::Save("test".into(), stamp)),
        Ok(json!({"revision":"b"})),
        &mut tx,
    );
    assert!(s.model.work.doc.dirty());
    assert_eq!(s.model.work.doc.revision, "b");
    s.model.reduce(Action::Revert);
    assert_eq!(s.model.work.doc.text(), "older");
    assert!(s.close(&mut tx));
}
#[test]
fn late_reads_are_retired_and_drafts_belong_to_their_chat() {
    let mut s = State::new();
    preview::workspace(&mut s);
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let page = s.model.page.clone();
    s.model.work.draft = TextEdit::new("unsent");
    s.read(Read::Files, false);
    let files = requests.recv().unwrap();
    s.read(Read::Thread, false);
    let thread = requests.recv().unwrap();
    s.act(Action::Select(Page::Dashboard), &mut tx);
    s.act(Action::Select(page), &mut tx);
    s.reply(files.target, Ok(json!({"files":["wrong"]})), &mut tx);
    s.reply(thread.target, Err("late error".into()), &mut tx);
    assert!(s.model.work.files.is_empty() && s.model.error.is_empty());
    assert_eq!(s.model.work.draft.text, "unsent");
}
#[test]
fn only_visible_looks_can_start_a_sync() {
    let mut s = State::new();
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.model.connected = true;
    s.attention(&mut tx);
    assert_eq!(requests.recv().unwrap().path, "/api/usage");
    assert_eq!(requests.recv().unwrap().path, "/api/dashboard?look=1");
    assert_eq!(requests.try_iter().count(), 2);
    s.visible = false;
    s.attention(&mut tx);
    assert!(s.next_read.is_none() && requests.try_recv().is_err());
    s.event(json!({"type":"sync","scope":"prs"}), &mut tx);
    assert_eq!(requests.recv().unwrap().path, "/api/dashboard");
}
#[test]
fn embedded_router_round_trip() {
    let dir = tempfile::tempdir().unwrap();
    let backend = cascade_backend::ffi::CascadeBackend::open(dir.path().into()).unwrap();
    let (events, rx) = mpsc::channel();
    backend.listen(move |e| {
        let _ = events.send(e);
    });
    let mut s = State::new();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let pump = |s: &mut State| {
        pump_backend(s, &backend, &requests);
        assert!(s.model.error.is_empty(), "{}", s.model.error);
    };
    s.read(Read::Dashboard, false);
    s.read(Read::Tasks, false);
    s.model.form.sheet = Sheet::Chat;
    s.model.form.model = TextEdit::new("test");
    s.act(Action::Submit, &mut Tx::default());
    pump(&mut s);
    assert!(s.model.thread().is_some());
    assert!(rx.try_iter().any(|e| e["type"] == "chat-shell"));
    s.model.form.sheet = Sheet::PickModel;
    s.act(Action::Model("test-two".into()), &mut Tx::default());
    s.act(Action::Submit, &mut Tx::default());
    pump(&mut s);
    assert_eq!(
        s.model.thread().unwrap()["modelSelection"]["model"],
        "test-two"
    );
    let chat = s.model.page.clone();
    s.act(Action::Rename(chat.clone()), &mut Tx::default());
    s.model.form.name = TextEdit::new("Updated title");
    s.act(Action::Submit, &mut Tx::default());
    pump(&mut s);
    assert_eq!(s.model.thread().unwrap()["title"], "Updated title");
    let path = dir.path().join("file with &.txt");
    std::fs::write(&path, "hello").unwrap();
    s.model.library.chats[0]["workingDirectory"] = json!(dir.path());
    s.act(Action::File("file with &.txt".into()), &mut Tx::default());
    pump(&mut s);
    assert_eq!(s.model.work.doc.buffer.as_ref().unwrap().saved(), "hello");
    s.model.work.doc.replace_text("world");
    s.act(Action::Save, &mut Tx::default());
    pump(&mut s);
    assert_eq!(std::fs::read_to_string(path).unwrap(), "world");
    let Page::Chat(id) = chat else {
        panic!("Expected a chat")
    };
    s.act(Action::DeleteChat(id), &mut Tx::default());
    assert_eq!(s.model.form.sheet, Sheet::DeleteChat);
    s.act(Action::Submit, &mut Tx::default());
    pump(&mut s);
    assert_eq!(s.model.page, Page::Dashboard);
    assert!(s.model.library.chats.is_empty());
    // Exercise the same catalog and validation as the native editor, against
    // an empty disposable DB. Never arm an automation or invoke a real action.
    use automation::Command as Auto;
    s.act(Action::Select(Page::Automation), &mut Tx::default());
    pump(&mut s);
    let catalog = &s.model.automation.catalog;
    let filter = list(&catalog["filters"])
        .iter()
        .position(|f| f["type"] == "pr.draft")
        .unwrap();
    let notify = list(&catalog["actions"])
        .iter()
        .position(|f| f["type"] == "cascade.notify")
        .unwrap();
    let edit = |s: &mut State, cmd| s.act(Action::Pipeline(cmd), &mut Tx::default());
    edit(&mut s, Auto::New);
    edit(&mut s, Auto::Set("/name".into(), "Test automation".into()));
    assert_eq!(
        s.model.automation.draft.as_ref().unwrap().data["trigger"]["types"],
        json!(["pr.opened"])
    );
    edit(&mut s, Auto::Add("filters", filter));
    edit(&mut s, Auto::Add("actions", notify));
    edit(
        &mut s,
        Auto::Set("/steps/1/params/title".into(), "Sample {{pr.title}}".into()),
    );
    edit(&mut s, Auto::Save(false));
    pump(&mut s);
    let saved = &s.model.library.automations[0];
    assert_eq!(saved["mode"], "off");
    assert_eq!(saved["steps"][0]["params"]["is"], "no");
    assert_eq!(saved["steps"][1]["params"]["title"], "Sample {{pr.title}}");
    edit(&mut s, Auto::Edit(0));
    edit(&mut s, Auto::Remove(0));
    edit(&mut s, Auto::Save(false));
    pump(&mut s);
    assert_eq!(list(&s.model.library.automations[0]["steps"]).len(), 1);
    edit(&mut s, Auto::Edit(0));
    let id = field(&s.model.library.automations[0], "id").to_owned();
    edit(&mut s, Auto::AskDelete(id));
    assert!(s.model.automation.deleting.is_some());
    edit(&mut s, Auto::ConfirmDelete);
    pump(&mut s);
    assert!(s.model.library.automations.is_empty());
    backend.shutdown();
    assert!(!dir.path().join(".server-port").exists());
}

#[test]
fn ticket_reads_preserve_look_refresh_and_echo() {
    let mut s = State::new();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.model.connected = true;
    s.model.tickets.site = Some("https://example.com".into());
    let mut tx = Tx::default();
    s.act(Action::Select(Page::Tickets), &mut tx);
    let looks: Vec<_> = requests.try_iter().collect();
    assert_eq!(looks.len(), 3);
    assert!(
        looks
            .iter()
            .all(|r| r.body["kept"] == true && r.body["look"] == true && r.body["fresh"] == false)
    );
    s.act(Action::Refresh, &mut tx);
    assert_eq!(
        requests
            .try_iter()
            .filter(|r| r.body["fresh"] == true)
            .count(),
        3
    );
    s.event(json!({"type":"sync","scope":"tickets"}), &mut tx);
    assert_eq!(
        requests
            .try_iter()
            .filter(|r| r.body["look"] == false && r.body["fresh"] == false)
            .count(),
        3
    );
    s.act(Action::Select(Page::Board("abc".into())), &mut tx);
    assert_eq!(requests.try_recv().unwrap().path, "/api/projects/abc/board");
    s.event(json!({"type":"jira-sync","id":"board:abc"}), &mut tx);
    assert_eq!(
        requests.try_recv().unwrap().path,
        "/api/projects/abc/board?echo=1"
    );
}

#[test]
fn review_and_workspace_share_one_tree_and_reject_stale_replies() {
    let mut rt = app().headless_runtime((1360., 850.), rune::Env::new(true, 1.));
    let (client, requests) = api::test_client();
    rt.update(|s, _| {
        preview::workspace(s);
        s.api = Some(client);
    });
    rt.frame(0.);
    assert!(rt.find("composer").is_some() && rt.find("inspector").is_some());
    let chat = rt.state.model.page.clone();
    let repeats = std::env::var("CASCADE_TEST_SWITCHES")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(2);
    for _ in 0..repeats {
        rt.update(|s, tx| {
            s.act(Action::Select(preview::pull()), tx);
            s.poll(0., tx);
        });
        rt.frame(0.);
        assert!(rt.find("open-review").is_some() && rt.find("sidebar").is_some());
        assert!(rt.find("composer").is_none() && rt.find("inspector").is_none());
        let req = requests
            .try_iter()
            .find(|r| r.body["method"] == "pullRequests.conversation")
            .unwrap();
        assert_eq!(
            req.body["params"],
            json!({"projectId":"Atlas","repository":"atlas/maps","number":42})
        );
        rt.update(|s, tx| {
            s.reply(req.target, Ok(preview::conversation()), tx);
        });
        rt.frame(0.);
        assert!(rt.find("talk").is_some());
        rt.click("review-changes");
        rt.update(|s, tx| {
            s.poll(0., tx);
        });
        rt.frame(0.);
        let late = requests
            .try_iter()
            .find(|r| r.body["method"] == "pullRequests.changes")
            .unwrap();
        assert!(!rt.state.review.showing_summary());
        rt.click("back-to-pulls");
        rt.frame(0.);
        assert!(rt.state.visit.is_none() && rt.find("open-review").is_none());
        rt.update(|s, tx| {
            s.act(Action::Select(chat.clone()), tx);
            s.reply(late.target, Err("wrong review".into()), tx);
        });
        rt.frame(0.);
        assert!(rt.state.model.error.is_empty() && rt.find("composer").is_some());
    }
}

#[test]
fn native_commands_follow_window_state_and_sidebar_order() {
    let mut s = State::new();
    preview::workspace(&mut s);
    let mut tx = Tx::default();
    let item = |s: &State, title: &str| {
        menu::items((&s.model).into())
            .into_iter()
            .find(|i| i.title() == title)
            .unwrap()
    };
    assert!(item(&s, "Open File…").invoke(&mut s, &mut tx));
    assert_eq!(s.model.work.panel, Panel::Files);
    assert!(!item(&s, "Save File").is_enabled());
    assert!(item(&s, "Settings…").invoke(&mut s, &mut tx));
    assert_eq!(s.model.form.sheet, Sheet::Settings);
    assert!(!item(&s, "New Project…").is_enabled());
    assert!(item(&s, "Close Tab / Window").invoke(&mut s, &mut tx));
    s.model.library.tasks.rotate_left(2);
    assert!(item(&s, "Show Session 1").invoke(&mut s, &mut tx));
    assert_eq!(s.model.page, Page::Task("Saved routes".into()));
    assert!(item(&s, "Previous Session").invoke(&mut s, &mut tx));
    assert_eq!(s.model.page, Page::Task("Export usage reports".into()));
    assert!(item(&s, "Dashboard").invoke(&mut s, &mut tx));
    assert!(!item(&s, "Open File…").is_enabled());
    assert_eq!(
        item(&s, "Refresh").key_equivalent_shortcut(),
        Some(&"cmd+shift+r".parse().unwrap())
    );
}

#[test]
fn flat_layout_respects_reduced_transparency() {
    let env = rune::Env::new(true, 1.);
    let mut rt = app().headless_runtime((1420., 879.), env);
    rt.set_system_reduced_transparency(true);
    rt.update(|s, _| preview::workspace(s));
    rt.frame(0.);
    assert!(rt.find("composer").is_some());
    assert!(rt.system_materials().is_empty());
    assert_eq!(rt.effect_slots().count(), 0);
}

#[test]
fn composer_menus_dispatch_to_the_open_chat() {
    let mut rt = app().headless_runtime((1420., 879.), rune::Env::new(true, 1.));
    let (client, requests) = api::test_client();
    rt.update(|s, _| {
        preview::workspace(s);
        s.api = Some(client);
    });
    rt.frame(0.);
    rt.click("permission");
    rt.frame(0.);
    rt.resolve_popup(None).unwrap();
    assert!(requests.try_recv().is_err());
    rt.click("attach");
    rt.frame(0.);
    rt.resolve_popup(Some("plan")).unwrap();
    let req = requests.try_recv().unwrap();
    let command = &req.body["params"]["command"];
    assert_eq!(command["threadId"], "Quiet hours for alerts");
    assert_eq!(command["interactionMode"], "plan");
    assert_eq!(command["type"], "thread.interaction-mode.set");
}

#[test]
fn composer_matches_mac_metrics() {
    // macos/Components/Composer/ComposerControls.swift, ComposerMetrics.
    for (width, scale) in [(1420., 1.), (1280., 2.)] {
        let mut rt = app().headless_runtime((width, 879.), rune::Env::new(true, scale));
        rt.update(|s, _| preview::workspace(s));
        rt.frame(0.);
        let nodes = rt.elements();
        let get = |key: &str| {
            nodes
                .iter()
                .find(|e| e.path.rsplit('/').next() == Some(key))
                .unwrap()
        };
        let composer = get("composer");
        assert_eq!(composer.radius, 22.);
        assert_eq!(get("attach").radius, 16.);
        assert_eq!(get("send").radius, 16.);
        let [x, y, w, h] = composer.rect;
        assert_eq!(h, 110.);
        assert_eq!(879. - y - h, 16.);
        assert_eq!(get("attach").rect, [x + 10., y + h - 42., 32., 32.]);
        assert_eq!(get("send").rect, [x + w - 42., y + h - 42., 32., 32.]);
        assert!(get("send").disabled);
        assert_eq!(rt.effect_slots().count(), 0);
    }
}

#[test]
fn rounded_controls_and_dialogs_keep_their_shapes_without_glass() {
    for (size, dark, scale) in [((760., 480.), true, 1.), ((1000., 680.), false, 2.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(dark, scale));
        rt.update(|s, _| preview::dashboard(s));
        for (sheet, expected) in [
            (
                Sheet::Closed,
                &[
                    ("new-project", 18.),
                    ("dashboard-tabs", 15.),
                    ("dashboard-totals", 14.),
                ][..],
            ),
            (
                Sheet::Project,
                &[
                    ("sheet-Project", 20.),
                    ("project-folder-source", 12.),
                    ("cancel", 16.),
                    ("submit", 16.),
                ],
            ),
            (Sheet::Search, &[("sheet-Search", 20.), ("scope-0", 14.)]),
            (
                Sheet::Settings,
                &[("sheet-Settings", 20.), ("appearance", 6.)],
            ),
            (Sheet::Tray, &[("sheet-Tray", 16.)]),
            (
                Sheet::Task,
                &[
                    ("new-task-mode", 20.),
                    ("composer", 22.),
                    ("start-attach", 16.),
                    ("start-submit", 16.),
                ],
            ),
        ] {
            rt.update(move |s, tx| s.act(Action::Show(sheet), tx));
            rt.frame(0.);
            let nodes = rt.elements();
            for &(key, radius) in expected {
                let node = nodes
                    .iter()
                    .find(|e| e.path.rsplit('/').next() == Some(key))
                    .unwrap_or_else(|| panic!("{key} absent at {size:?}"));
                assert_eq!(node.radius, radius, "{key} at {size:?}");
            }
            assert!(rt.system_materials().is_empty());
            assert_eq!(rt.effect_slots().count(), 0);
        }
    }
}

#[test]
fn resizing_open_panels_keeps_controls_reachable() {
    for scale in [1., 2.] {
        let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(scale == 2., scale));
        rt.update(|s, _| preview::workspace(s));
        rt.frame(0.);
        for (sheet, width, controls) in [
            (
                Sheet::Closed,
                0.,
                &["composer", "draft", "send", "attach"][..],
            ),
            (
                Sheet::Task,
                0.,
                &[
                    "new-session",
                    "project-chip",
                    "start-submit",
                    "new-task-mode",
                    "start-field",
                ],
            ),
            (
                Sheet::Chat,
                0.,
                &[
                    "new-chat",
                    "project-chip",
                    "start-submit",
                    "new-task-mode",
                    "start-field",
                ],
            ),
            (
                Sheet::Project,
                440.,
                &["sheet-Project", "project-fields", "submit", "cancel"],
            ),
            (
                Sheet::Commit,
                400.,
                &["sheet-Commit", "commit-message", "submit"],
            ),
            (
                Sheet::Discard,
                620.,
                &["sheet-Discard", "block", "submit", "cancel"],
            ),
            (
                Sheet::Search,
                560.,
                &["sheet-Search", "thread-search-field", "results"],
            ),
            (
                Sheet::PickModel,
                300.,
                &[
                    "sheet-PickModel",
                    "model-search",
                    "model-effort-0",
                    "model-star-0",
                ],
            ),
            (
                Sheet::Settings,
                0.,
                // The rest of General scrolls at the smallest size.
                &["sheet-Settings", "appearance", "cancel"],
            ),
        ] {
            rt.update(move |s, tx| {
                s.act(Action::Show(Sheet::Closed), tx);
                s.act(Action::Show(sheet), tx);
            });
            for (w, h) in [
                (1000., 680.),
                (910., 540.),
                (909., 540.),
                (760., 480.),
                (820., 540.),
                (1280., 770.),
                (1420., 879.),
                (1920., 1080.),
                (1000., 680.),
            ] {
                rt.set_viewport((w, h), scale);
                for _ in 0..3 {
                    rt.frame(0.016);
                }
                let nodes = rt.elements();
                for &key in controls {
                    let node = nodes
                        .iter()
                        .find(|e| e.path.rsplit('/').next() == Some(key))
                        .unwrap_or_else(|| panic!("{key} missing at {w} x {h}"));
                    let [x, y, a, b] = node.rect;
                    assert!(
                        x >= 0.
                            && y >= 0.
                            && a > 0.
                            && b > 0.
                            && x + a <= w + 0.5
                            && y + b <= h + 0.5,
                        "{sheet:?} {key} {:?} at {w} x {h} @{scale}",
                        node.rect
                    );
                    if key.starts_with("sheet-") && width > 0. {
                        assert_eq!(a, width, "{sheet:?} at {w} x {h}");
                        if matches!(sheet, Sheet::Project | Sheet::Search | Sheet::Discard) {
                            assert!((x * 2. + a - w).abs() <= 1.)
                        }
                        if sheet == Sheet::Commit {
                            assert_eq!(x + a, w - 12.)
                        }
                    }
                }
                if sheet == Sheet::Closed {
                    assert_eq!(rt.find("inspector").is_some(), w >= Model::MIN_THREE);
                    assert!(
                        nodes
                            .iter()
                            .find(|e| e.path.ends_with("/conversation"))
                            .unwrap()
                            .rect[2]
                            >= 360.
                    );
                }
            }
        }
    }
}

#[test]
fn navigation_and_nested_dialogs_keep_the_current_draft() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
    rt.update(|s, _| preview::dashboard(s));
    for page in [
        Page::Pulls,
        Page::Tickets,
        Page::Automation,
        Page::Board("Atlas".into()),
        Page::Task("Saved routes".into()),
        Page::Chat("Quiet hours for alerts".into()),
        Page::Dashboard,
    ] {
        rt.frame(0.);
        if page.tickets() {
            rt.click("nav-Dashboard");
            rt.frame(0.);
        }
        rt.click(&format!("nav-{page:?}"));
        rt.frame(0.);
        assert_eq!(rt.state.model.page, page);
    }
    rt.click("new-task");
    rt.update(|s, _| s.model.form.name = TextEdit::new("Draft"));
    rt.update(|s, tx| s.act(Action::Show(Sheet::Project), tx));
    for key in [
        "project-icon",
        "symbol-map",
        "new-folder",
        "existing-folder",
        "cancel",
    ] {
        rt.frame(0.);
        assert!(rt.find(key).is_some(), "{key}");
        rt.click(key);
    }
    assert_eq!(rt.state.model.form.sheet, Sheet::Task);
    assert_eq!(rt.state.model.form.name.text, "Draft");
    for key in ["search", "scope-2", "search-0"] {
        rt.frame(0.);
        assert!(rt.find(key).is_some(), "{key}");
        rt.click(key);
    }
    assert_eq!(
        rt.state.model.page,
        Page::Chat("Quiet hours for alerts".into())
    );
}

#[test]
fn reference_frames_at_default_size() {
    for scale in [1., 2.] {
        let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, scale));
        rt.update(|s, _| preview::dashboard(s));
        rt.frame(0.);
        let check = |nodes: Vec<rune::ElementInfo>, key: &str, frame: [f32; 4]| {
            let actual = nodes
                .iter()
                .find(|e| e.path.rsplit('/').next() == Some(key))
                .unwrap()
                .rect;
            for (a, b) in actual.into_iter().zip(frame) {
                assert!(
                    (a - b).abs() * scale <= 1.,
                    "{key} {actual:?} expected {frame:?} @{scale}"
                )
            }
        };
        check(rt.elements(), "dashboard-totals", [278., 120., 694., 144.]);
        rt.click("sessions-board");
        rt.frame(0.);
        assert!(rt.state.model.session_board);
        rt.click("new-project");
        rt.frame(0.);
        // Its fields are 30 points tall, as Mochis' are, where the Mac's are 24.
        check(rt.elements(), "sheet-Project", [280., 28.125, 440., 623.75]);
        rt.click("cancel");
        rt.frame(0.);
        rt.click("new-task");
        rt.frame(0.);
        check(rt.elements(), "composer", [302., 554., 646., 110.]);
        check(rt.elements(), "new-task-mode", [537.5, 291., 175., 40.]);
    }
}

#[test]
fn delayed_chat_creation_never_sends_after_navigation() {
    let mut s = State::new();
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.model.form.sheet = Sheet::Chat;
    s.model.form.name = TextEdit::new("Preserve this draft");
    s.reply(
        Target::Write(Write::Chat("new".into())),
        Ok(json!({})),
        &mut tx,
    );
    let threads = requests.recv().unwrap();
    s.act(Action::Select(Page::Pulls), &mut tx);
    s.reply(
        threads.target,
        Ok(json!([{"id":"new","title":"New thread"}])),
        &mut tx,
    );
    assert_eq!(s.model.page, Page::Pulls);
    assert!(requests.try_iter().all(|r| r.path != "/api/chat/rpc"));
    s.act(Action::Select(Page::Chat("new".into())), &mut tx);
    assert_eq!(s.model.work.draft.text, "Preserve this draft");
}

#[test]
fn stale_folder_detection_cannot_create_a_project() {
    let mut s = State::new();
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.act(Action::Show(Sheet::Project), &mut tx);
    let dir = tempfile::tempdir().unwrap();
    s.model.form.path = TextEdit::new(dir.path().to_string_lossy().as_ref());
    s.model.form.name = TextEdit::new("Atlas");
    s.act(Action::Submit, &mut tx);
    let detection = requests.recv().unwrap();
    s.act(Action::FolderMode(true), &mut tx);
    s.reply(detection.target, Ok(json!({"git":true})), &mut tx);
    assert!(requests.try_recv().is_err());
    s.model.form.location = TextEdit::new(dir.path().to_string_lossy().as_ref());
    assert!(s.model.form.complete());
    for name in ["..", ".", "foo/bar", "/absolute"] {
        s.model.form.name = TextEdit::new(name);
        assert!(!s.model.form.complete());
    }
}

#[test]
fn review_toolbar_fits_beside_the_file_tree() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 2.));
    rt.update(|s, _| preview::review(s));
    rt.frame(0.);
    rt.click("review-changes");
    for width in [1000., 984., 983., 870., 760., 1280.] {
        rt.set_viewport((width, 680.), 2.);
        for _ in 0..3 {
            rt.frame(0.016);
        }
        let nodes = rt.elements();
        for key in ["commits", "submit", "gear"] {
            let [x, _, w, _] = nodes
                .iter()
                .find(|e| e.path.rsplit('/').next() == Some(key))
                .unwrap()
                .rect;
            assert!(x + w <= width && w > 0., "{key} overflows at {width}");
        }
    }
}

#[test]
fn settings_divider_is_independent_and_keeps_sections_reachable() {
    for (width, height, scale) in [(760., 480., 1.), (1000., 680., 2.)] {
        let mut rt = app().headless_runtime((width, height), rune::Env::new(false, scale));
        rt.update(|s, _| preview::dashboard(s));
        rt.frame(0.);
        rt.click("account");
        rt.frame(0.2);
        rt.click("account-settings");
        rt.frame(0.3);
        let original_sidebar = rt.state.model.sidebar;
        let initial = rt.find("settings-divider").unwrap().0;
        for (dx, expected) in [(-80., 170.), (110., 240.), (-35., 205.)] {
            let (x, y) = rt.find("settings-divider").unwrap();
            rt.pointer_move(x, y);
            rt.pointer_down(x, y);
            rt.pointer_move(x + dx, y);
            rt.frame(0.1);
            rt.pointer_up(x + dx, y);
            rt.frame(0.2);
            assert_eq!(rt.state.model.settings.sidebar_width, Some(expected));
            assert_eq!(rt.state.model.sidebar, original_sidebar);
            assert!(
                (rt.find("settings-divider").unwrap().0 - initial - (expected - 200.)).abs() < 1.
            );
            for (section, _, _, key) in Section::ALL {
                rt.click(&format!("settings-{key}"));
                rt.frame(0.);
                assert_eq!(rt.state.model.settings.section, section);
                assert!(rt.find("cancel").is_some());
                let nodes = rt.elements();
                let [left, _, w, _] = nodes
                    .iter()
                    .find(|e| e.path.ends_with("sheet-Settings"))
                    .unwrap()
                    .rect;
                for element in nodes.iter().filter(|e| {
                    e.path.contains("sheet-Settings/")
                        && (e.role == "button" || e.role == "textbox")
                }) {
                    let [x, _, width, _] = element.rect;
                    assert!(
                        x >= left - 0.5 && x + width <= left + w + 0.5,
                        "{} exceeds settings bounds at {expected}",
                        element.path
                    );
                }
            }
            rt.click("settings-toggle");
            rt.frame(0.);
            assert!(rt.find("settings-divider").is_none());
            rt.click("settings-toggle");
            rt.frame(0.);
            assert_eq!(rt.state.model.settings.sidebar_width, Some(expected));
        }
    }
}

#[test]
fn settings_sections_and_system_usage_are_accessible_at_both_sizes() {
    for (w, h, scale) in [(760., 480., 1.), (1000., 680., 2.)] {
        let mut rt = app().headless_runtime((w, h), rune::Env::new(false, scale));
        rt.update(|s, _| preview::dashboard(s));
        rt.frame(0.);
        rt.click("account");
        rt.frame(0.2);
        rt.click("account-settings");
        rt.frame(0.);
        for (section, _, _, key) in Section::ALL {
            let name = format!("settings-{key}");
            let nodes = rt.elements();
            let [x, y, a, b] = nodes.iter().find(|e| e.path.ends_with(&name)).unwrap().rect;
            assert!(
                x >= 0. && y >= 0. && x + a <= w && y + b <= h,
                "{key} out of bounds"
            );
            rt.click(&name);
            rt.frame(0.);
            assert_eq!(rt.state.model.settings.section, section);
            if section == Section::System {
                for name in [
                    "resources-refresh",
                    "resources-processes",
                    "resources-memory",
                    "resources-terminal-memory",
                    "resources-cpu",
                    "diagnostics-counts",
                ] {
                    assert!(rt.find(name).is_some(), "{name}");
                }
            }
        }
        rt.click("settings-toggle");
        rt.frame(0.);
        assert!(rt.find("settings-sidebar").is_none());
        rt.click("settings-toggle");
        rt.frame(0.);
        assert!(rt.find("settings-sidebar").is_some());
    }
}

#[test]
fn config_patch_keeps_edits_and_omits_unchanged_secrets() {
    let mut draft =
        settings::Draft::new(&json!({"jira_api_token":"example","worktree_location":"sibling"}));
    draft.fetch = true;
    draft.poll = TextEdit::new("17");
    draft.receive(&json!({"jira_api_token":"updated","jira_poll_interval":"300","worktree_location":"sibling"}));
    assert_eq!(
        draft.patch(),
        json!({"worktree_fetch":"true","poll_interval":"17"})
    );
    let submitted = draft.patch();
    draft.poll = TextEdit::new("42");
    draft.saved(&submitted);
    assert_eq!(draft.patch(), json!({"poll_interval":"42"}));
    draft.site = TextEdit::new("https://user@host/path");
    assert!(draft.error().is_some());
    draft.revert();
    assert_eq!(draft.jira_poll.text, "300");
    assert_eq!(draft.poll.text, "17");
    assert!(!draft.dirty());
    draft.jira_poll = TextEdit::new("29");
    assert!(draft.error().is_some());
    draft.revert();
    draft.location = "custom".into();
    assert!(draft.error().is_some());
}

#[test]
fn shortcuts_and_preferences_survive_relaunch() {
    let dir = tempfile::tempdir().unwrap();
    let mut m = Model::new();
    m.reduce(Action::Zoom(1));
    m.reduce(Action::DefaultAgent(Agent::Claude));
    m.reduce(Action::Bind("Dashboard".into(), "cmd+shift+g".into()));
    m.prefs.save(dir.path()).unwrap();
    let restored = settings::Preferences::load(dir.path()).unwrap();
    assert_eq!(restored, m.prefs);
    let key = "cmd+shift+g".parse().unwrap();
    assert!(menu::conflicts(&m, "Refresh", &key));
    assert!(!menu::conflicts(&m, "Dashboard", &key));
    assert!(
        menu::items((&m).into())
            .iter()
            .any(|i| i.title() == "Dashboard" && i.key_equivalent_shortcut() == Some(&key))
    );
    m.reduce(Action::Show(Sheet::Task));
    assert_eq!(m.form.agent, Agent::Claude);
    m.reduce(Action::ResetKeys);
    assert!(!menu::conflicts(&m, "Refresh", &key));
}
#[test]
fn diagnostics_never_keeps_config_or_project_commands() {
    let mut s = State::new();
    let serial = s.model.requests.begin(Read::Database);
    s.reply(Target::Read(Read::Database,serial),Ok(json!({"config":{"jira_api_token":"example"},"projects":[{"id":"one","worktreeSetup":"example"}]})),&mut Tx::default());
    assert_eq!(s.model.settings.database["projects"][0]["id"], "one");
    assert!(!s.model.settings.database.to_string().contains("example"));
}

fn activity_fixture(s: &mut State, tx: &mut Tx) {
    preview::dashboard(s);
    s.act(Action::Preferences(Section::Activity), tx);
    s.model.library.logs = (0..200)
        .map(|i| {
            settings::activity::Entry::new(json!({
                "seq":i,"type":"sync","category":"github","created_at":"2026-12-27 13:54:22",
                "payload":format!("Refreshed pull requests for project {i}")
            }))
        })
        .collect();
}

#[test]
#[ignore = "local timing diagnostic"]
fn activity_frame_cost() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
    rt.update(activity_fixture);
    rt.frame(0.);
    let mut times = vec![];
    for i in 0..31 {
        let start = std::time::Instant::now();
        rt.update(|s, tx| {
            s.model.settings.query = TextEdit::new(if i % 2 == 0 { "refreshed" } else { "" });
            tx.instant();
        });
        rt.frame(0.);
        times.push(start.elapsed());
    }
    times.sort();
    eprintln!(
        "200 logs, {} nodes, median {:?}",
        rt.elements().len(),
        times[15]
    );
}

#[test]
fn activity_only_mounts_a_window_and_filters_offscreen_events() {
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(true, 1.));
    rt.update(activity_fixture);
    rt.frame(0.);
    assert!(rt.find("log-0").is_some());
    assert!(rt.find("log-199").is_none());
    rt.update(|s, tx| {
        s.model.settings.query = TextEdit::new("PROJECT 199");
        tx.instant();
    });
    rt.frame(0.);
    assert!(rt.find("log-199").is_some());
    assert!(rt.find("log-0").is_none());
    rt.click("cancel");
    assert!(rt.state.model.library.logs.is_empty());
}

#[test]
fn settings_pause_the_underlying_page_until_dismissal() {
    let mut s = State::new();
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.model.connected = true;
    s.schedule(&mut tx);
    assert!(s.next_read.is_some());
    s.act(Action::Preferences(Section::General), &mut tx);
    assert!(s.next_read.is_none());
    assert_eq!(requests.try_recv().unwrap().path, "/api/sounds");
    s.attention(&mut tx);
    s.poll(120., &mut tx);
    assert!(requests.try_recv().is_err());
    s.act(Action::Show(Sheet::Closed), &mut tx);
    assert!(s.next_read.is_some());
    assert_eq!(
        requests
            .try_iter()
            .filter(|r| r.path == "/api/dashboard?look=1")
            .count(),
        1
    );
}

#[test]
fn tray_is_narrower_than_dashboard_and_echoes_are_plain_reads() {
    let mut s = State::new();
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.model.connected = true;
    s.act(Action::Show(Sheet::Tray), &mut tx);
    let req = requests.try_recv().unwrap();
    assert_eq!(req.path, "/api/prs/tray?look=1");
    assert_eq!(requests.try_recv().unwrap().path, "/api/usage");
    s.reply(
        req.target,
        Ok(json!([
            {"category":"other","awaitingMyReview":true,"state":"OPEN","reviewPending":true},
            {"category":"review","state":"CLOSED","reviewPending":true},
            {"category":"review","state":"OPEN","reviewPending":false},
            {"category":"review","state":"OPEN","reviewPending":true,"number":42}
        ])),
        &mut tx,
    );
    assert_eq!(s.model.library.reviews.len(), 1);
    s.event(json!({"type":"reviews"}), &mut tx);
    assert_eq!(requests.try_recv().unwrap().path, "/api/prs/tray");
    s.act(Action::Select(preview::pull()), &mut tx);
    let viewed = requests.try_recv().unwrap();
    assert_eq!(viewed.method, "POST");
    assert_eq!(viewed.path, "/api/prs/viewed");
    assert_eq!(viewed.body["number"], 42);
}

#[test]
fn usage_panel_follows_the_selected_agent_and_keeps_the_workspace() {
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(true, 1.));
    rt.update(|s, _| preview::dashboard(s));
    rt.frame(0.);
    rt.click("reviews-usage");
    rt.frame(0.);
    assert!(rt.find("review-Atlas-43").is_some());
    let codex = &rt.state.model.library.usage["agents"]["codex"];
    assert_eq!(tray::remaining(codex, "session"), Some(21));
    rt.click("usage-claude");
    rt.frame(0.);
    assert_eq!(rt.state.model.prefs.usage_agent, Agent::Claude);
    rt.click("cancel");
    assert_eq!(rt.state.model.page, Page::Dashboard);
    let temp = tempfile::tempdir().unwrap();
    rt.state.model.prefs.save(temp.path()).unwrap();
    assert_eq!(
        settings::Preferences::load(temp.path())
            .unwrap()
            .usage_agent,
        Agent::Claude
    );
}

#[test]
#[ignore = "local timing diagnostic"]
fn file_list_frame_cost() {
    let mut rt = app().headless_runtime((1200., 800.), rune::Env::new(false, 1.));
    rt.update(|s, tx| {
        preview::workspace(s);
        s.act(Action::Open(Panel::Files), tx);
        s.model.work.files = (0..20_000)
            .map(|i| format!("Sources/Folder{}/File{i}.swift", i / 50))
            .collect();
        s.model.work.filter = TextEdit::new("file");
    });
    rt.frame(0.);
    assert!(rt.find("Sources/Folder0/File0.swift").is_some());
    let mut times = vec![];
    for i in 0..31 {
        let start = std::time::Instant::now();
        rt.update(|s, tx| {
            s.model.work.draft = TextEdit::new(format!("typing {i}"));
            tx.instant();
        });
        rt.frame(0.);
        times.push(start.elapsed());
    }
    times.sort();
    eprintln!(
        "20k files, {} nodes, median {:?}",
        rt.elements().len(),
        times[15]
    );
}

#[test]
fn unchanged_transcript_replies_retire_attempts_without_requesting_frames() {
    let mut s = State::new();
    let mut tx = Tx::default();
    preview::dashboard(&mut s);
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.model.page = Page::Task("Saved routes".into());
    s.read(Read::Thread, false);
    s.read(Read::Thread, false);
    let first = requests.try_recv().unwrap();
    assert!(!s.reply(first.target, Ok(json!({"revision":"v1"})), &mut tx));
    let second = requests.try_recv().unwrap();
    assert!(second.path.contains("since=v1"));
    assert!(!s.reply(second.target, Ok(json!({"revision":"v1"})), &mut tx));
    assert!(s.model.requests.pending.is_empty());
    assert!(requests.try_recv().is_err());
}

#[test]
fn filtered_files_replace_keys_even_when_count_is_unchanged() {
    let mut rt = app().headless_runtime((1200., 800.), rune::Env::new(true, 1.));
    rt.update(|s, tx| {
        preview::workspace(s);
        s.act(Action::Open(Panel::Files), tx);
        s.model.work.filter = TextEdit::new("swift");
    });
    rt.frame(0.);
    assert!(rt.find("QuietHours.swift").is_some());
    rt.update(|s, tx| {
        let serial = s.model.requests.begin(Read::Files);
        s.reply(
            Target::Read(Read::Files, serial),
            Ok(json!({"files":["first.swift","second.swift"]})),
            tx,
        );
    });
    rt.frame(0.);
    assert!(rt.find("QuietHours.swift").is_none());
    assert!(rt.find("second.swift").is_some());
    for key in ["first.swift", "second.swift"] {
        rt.update(|s, tx| {
            s.model.work.filter = TextEdit::new(key);
            tx.instant()
        });
        rt.frame(0.);
        assert!(rt.find(key).is_some());
    }
}

#[test]
fn sidebar_hover_controls_and_nested_filters() {
    for size in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(true, 1.));
        rt.update(|s, _| preview::dashboard(s));
        rt.frame(0.);
        let (x, y) = rt.find("group-tasks").unwrap();
        rt.pointer_move(x, y);
        rt.frame(0.2);
        for choice in [
            "project:Atlas",
            "project:Beacon",
            "claude",
            "clear",
            "double",
            "group-projects",
            "single",
            "group-projects",
        ] {
            rt.click("sidebar-options");
            rt.frame(0.);
            rt.resolve_popup(Some(choice)).unwrap();
            rt.frame(0.2);
            assert!(!rt.state.model.prefs.sidebar.folded.contains("tasks"));
            match choice {
                "project:Atlas" => assert!(rt.find("group-Beacon").is_none()),
                "project:Beacon" => {
                    assert!(rt.find("group-Atlas").is_some() && rt.find("group-Beacon").is_some())
                }
                "claude" => assert!(
                    rt.find("group-Atlas").is_none() && rt.find("sidebar-options").is_some()
                ),
                "clear" => assert!(
                    rt.find("group-Orbit").is_some() && !rt.state.model.prefs.sidebar.filtering()
                ),
                "double" => assert!(rt.state.model.prefs.sidebar.two_lines),
                _ => {}
            }
        }
        let (x, y) = rt.find("group-Beacon").unwrap();
        rt.pointer_move(x, y);
        rt.frame(0.2);
        rt.click("new-Beacon");
        rt.frame(0.);
        assert_eq!(rt.state.model.form.sheet, Sheet::Task);
        assert_eq!(rt.state.model.form.project, "Beacon");
        assert!(rt.state.model.prefs.sidebar.folded.is_empty());
    }
}

#[test]
fn sidebar_context_actions_keep_the_clicked_target() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
    rt.update(|s, _| preview::dashboard(s));
    for (key, pick, sheet) in [
        ("group-Atlas", "edit", Sheet::Project),
        ("nav-Task(\"Webhook signatures\")", "rename", Sheet::Rename),
        (
            "nav-Chat(\"Quiet hours for alerts\")",
            "rename",
            Sheet::Rename,
        ),
        (
            "nav-Chat(\"Quiet hours for alerts\")",
            "delete",
            Sheet::DeleteChat,
        ),
    ] {
        rt.frame(0.2);
        let (x, y) = rt.find(key).unwrap();
        rt.secondary_down(x, y);
        rt.secondary_up(x, y);
        rt.frame(0.);
        rt.resolve_popup(Some(pick)).unwrap();
        rt.frame(0.2);
        let m = &rt.state.model;
        assert_eq!(m.form.sheet, sheet);
        assert_eq!(m.page, Page::Dashboard);
        if sheet == Sheet::Project {
            assert!(m.form.editing);
            assert_eq!(m.form.repo.text, "atlas/maps")
        } else {
            assert_eq!(key, format!("nav-{:?}", m.form.target.as_ref().unwrap()))
        }
        rt.click("cancel");
        rt.frame(0.2);
        assert_eq!(rt.state.model.form.sheet, Sheet::Closed);
        assert_eq!(rt.state.model.library.chats.len(), 4);
    }
    rt.click("account");
    rt.frame(0.2);
    assert!(rt.find("mobile-app").is_some());
    rt.click("account-settings");
    rt.frame(0.2);
    assert_eq!(rt.state.model.form.sheet, Sheet::Settings);
}

#[test]
fn sidebar_drags_are_manual_and_within_the_same_project() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
    rt.update(|s, _| preview::dashboard(s));
    let order = |m: &Model| {
        sidebar::listing(m, sidebar::now())
            .into_iter()
            .flat_map(|g| g.rows)
            .map(|r| r.title)
            .collect::<Vec<_>>()
    };
    for (from, to, first) in [
        (
            "nav-Task(\"Saved routes\")",
            "nav-Task(\"Offline map downloads\")",
            "Offline map downloads",
        ),
        (
            "nav-Task(\"Offline map downloads\")",
            "nav-Task(\"Webhook signatures\")",
            "Offline map downloads",
        ),
        ("group-Beacon", "group-Atlas", "Webhook signatures"),
    ] {
        rt.frame(0.2);
        let (x, y) = rt.find(from).unwrap();
        let (xx, yy) = rt.find(to).unwrap();
        rt.pointer_move(x, y);
        rt.pointer_down(x, y);
        rt.pointer_move(x + 10., y);
        rt.frame(0.1);
        rt.pointer_move(xx, yy);
        rt.frame(0.1);
        rt.pointer_up(xx, yy);
        rt.frame(0.2);
        assert_eq!(order(&rt.state.model)[0], first);
    }
    let mut s = State::new();
    preview::dashboard(&mut s);
    let dir = tempfile::tempdir().unwrap();
    rt.state.model.prefs.save(dir.path()).unwrap();
    s.model.prefs = settings::Preferences::load(dir.path()).unwrap();
    assert_eq!(order(&s.model), order(&rt.state.model));
}

#[test]
fn sidebar_active_order_filter_boundaries_and_orphans() {
    use sidebar::Status;
    let mut s = State::new();
    preview::dashboard(&mut s);
    let m = &mut s.model;
    let time = chrono::DateTime::parse_from_rfc3339("2026-12-27T10:00:00Z")
        .unwrap()
        .timestamp();
    m.library.projects.push(Project {
        info: cascade_backend::Project {
            id: "Empty".into(),
            ..Default::default()
        },
        ..Default::default()
    });
    m.library.tasks[0].created_at = "2026-12-26T10:00:00Z".into();
    m.library.tasks[1].created_at = "2026-12-26T09:59:59Z".into();
    m.library.tasks[2].project_id = "missing".into();
    m.library.chats[0]["updatedAt"] = json!("2026-12-27T09:59:59Z");
    m.library.chats[0]["latestTurn"] = json!({"completedAt":"2026-11-02T08:00:00Z"});
    m.library.chats[1]["hasPendingApprovals"] = json!(false);
    let names = |m: &Model, t| {
        sidebar::listing(m, t)
            .into_iter()
            .flat_map(|g| g.rows)
            .map(|r| r.title)
            .collect::<Vec<_>>()
    };
    assert_eq!(sidebar::listing(m, time).len(), 6);
    m.prefs.sidebar.choose("empty");
    assert_eq!(sidebar::listing(m, time).len(), 5);
    m.prefs.sidebar.choose("days:1");
    assert_eq!(names(m, time), ["Saved routes"]);
    m.page = Page::Task("Webhook signatures".into());
    m.prefs.sidebar.choose("claude");
    assert_eq!(names(m, time), ["Webhook signatures"]);
    m.prefs.sidebar.choose("clear");
    m.prefs.sidebar.choose("sort-active");
    let first = Page::Task("Offline map downloads".into());
    let second = Page::Task("Saved routes".into());
    let events = &mut m.library.activity;
    events
        .entry(first.clone())
        .or_default()
        .set(Status::Working, time);
    events
        .entry(second)
        .or_default()
        .set(Status::Working, time + 5);
    events
        .get_mut(&first)
        .unwrap()
        .set(Status::Waiting, time + 10);
    events.get_mut(&first).unwrap().set(Status::Done, time + 15);
    events.get_mut(&first).unwrap().set(Status::Idle, time + 20);
    assert_eq!(names(m, time + 319)[0], "Offline map downloads");
    assert_eq!(names(m, time + 320)[0], "Saved routes");
}

#[test]
fn sidebar_batch_previews_ignore_stale_messages_and_hidden_windows() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.model.connected = true;
    let mut tx = Tx::default();
    let id = "Saved routes";
    let key = Page::Task(id.into());
    s.model.library.tasks[0].worktree = "/tmp/task".into();
    s.model.library.tasks[0].session_id = "own".into();
    s.model.library.wanted.insert(key.clone());
    s.model
        .library
        .wanted
        .insert(Page::Chat("Quiet hours for alerts".into()));
    s.visible = false;
    s.schedule_latest(&mut tx);
    assert!(s.latest_due.is_none());
    s.visible = true;
    s.schedule_latest(&mut tx);
    s.poll(s.latest_due.unwrap() + 0.01, &mut tx);
    let request = requests.recv_timeout(Duration::from_secs(1)).unwrap();
    assert_eq!(request.path, "/api/latest");
    assert_eq!(request.body["sessions"][0]["conversation"], "own");
    assert_eq!(request.body["chats"], json!(["Quiet hours for alerts"]));
    s.model
        .library
        .activity
        .entry(key.clone())
        .or_default()
        .message("Newer", 2000000000);
    s.reply(request.target,Ok(json!({"latest":[{"kind":"session","id":id,"text":"Older","at":"2026-10-01T09:00:00Z"}]})),&mut tx);
    assert_eq!(s.model.library.activity[&key].said, "Newer");
    assert!(s.latest_due.is_none());
}

#[test]
fn sidebar_project_settings_and_fork_use_the_existing_records() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    s.model.library.projects[0].info.worktree_setup = "first\nsecond".into();
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.act(Action::EditProject("Atlas".into()), &mut tx);
    s.act(Action::ProjectBoard, &mut tx);
    s.act(Action::Submit, &mut tx);
    let req = requests.try_iter().find(|r| r.method == "PUT").unwrap();
    assert_eq!(req.path, "/api/projects/Atlas");
    assert_eq!(req.body["worktreeSetup"], "first\nsecond");
    assert_eq!(req.body["boardEnabled"], false);
    assert_eq!(req.body["repo"], "atlas/maps");
    s.reply(req.target, Ok(json!({})), &mut tx);
    s.act(Action::Fork("Saved routes".into()), &mut tx);
    let fork = requests
        .try_iter()
        .find(|r| matches!(r.target, Target::Write(Write::Fork)))
        .unwrap();
    assert_eq!(fork.path, "/api/tasks/Saved routes/fork");
    s.reply(fork.target,Ok(json!({"task":{"id":"new","projectId":"Atlas","forkedFrom":"Saved routes","forkFrom":"abc","cli":"codex"},"warning":"Skipped one file"})),&mut tx);
    assert_eq!(s.model.page, Page::Task("new".into()));
    assert_eq!(s.model.error, "Skipped one file");
}

#[test]
fn sidebar_shortcuts_obey_filters_and_unfold_their_destination() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let mut tx = Tx::default();
    s.act(Action::SidebarOption("project:Beacon".into()), &mut tx);
    s.act(Action::Fold("Beacon".into()), &mut tx);
    s.act(Action::Fold("tasks".into()), &mut tx);
    let commands = menu::items((&s.model).into());
    let item = |title: &str| commands.iter().find(|i| i.title() == title).unwrap();
    assert!(!item("Show Session 3").is_enabled());
    assert!(item("Show Session 1").invoke(&mut s, &mut tx));
    assert_eq!(s.model.page, Page::Task("Webhook signatures".into()));
    assert!(s.model.prefs.sidebar.folded.is_empty());
}

#[test]
fn removal_rechecks_shared_worktrees_and_keeps_the_main_checkout() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let repo = root.join("main checkout");
    let tree = root.join("linked task");
    let backend = cascade_backend::ffi::CascadeBackend::open(root.join("data")).unwrap();
    let send = |method: &str, path: &str, body: Value| {
        let (sender, rx) = mpsc::channel();
        let bytes = if body.is_null() {
            vec![]
        } else {
            serde_json::to_vec(&body).unwrap()
        };
        let rpc = path == "/api/chat/rpc";
        backend.request(method, path.to_owned(), bytes, move |code, bytes| {
            sender.send(api::decode(code, &bytes, rpc)).unwrap()
        });
        rx.recv_timeout(Duration::from_secs(30)).unwrap()
    };
    let project = send(
        "POST",
        "/api/projects",
        json!({"name":"Test","workspace":repo,"createFolder":true,"forwardWebhooks":false}),
    )
    .unwrap();
    assert!(
        std::process::Command::new("git")
            .current_dir(&repo)
            .args([
                "-c",
                "core.hooksPath=/dev/null",
                "worktree",
                "add",
                "-q",
                "-b",
                "test-task"
            ])
            .arg(&tree)
            .status()
            .unwrap()
            .success()
    );
    std::fs::write(repo.join("keep"), "original").unwrap();
    std::fs::write(tree.join("uncommitted"), "discard only on confirmation").unwrap();
    let add = |id: &str, path: &std::path::Path| {
        send("POST","/api/tasks",json!({"id":id,"projectId":project["id"],"name":id,"workspace":repo,"worktree":path,"cli":"codex"})).unwrap()
    };
    add("one", &tree);
    add("main", &repo);
    let mut s = State::new();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let mut tx = Tx::default();
    let pump = |s: &mut State| {
        let mut tx = Tx::default();
        for _ in 0..18 {
            let Ok(req) = requests.try_recv() else { return };
            // No agent process is needed to create and reopen an empty chat.
            let result = if req.body["method"] == "provider.listModels" {
                Ok(json!({"models":[{"slug":"test-model"}]}))
            } else {
                send(req.method, &req.path, req.body)
            };
            s.reply(req.target, result, &mut tx);
        }
        panic!("unbounded requests")
    };
    s.read(Read::Tasks, false);
    s.read(Read::Dashboard, false);
    pump(&mut s);
    s.model.page = Page::Task("one".into());
    s.act(Action::Web(browser::Command::NewChat), &mut tx);
    pump(&mut s);
    let id = s.model.pane_chat().unwrap().id.clone();
    s.act(Action::Pane(1, pane::Command::Send), &mut tx);
    pump(&mut s);
    assert!(s.pane.loaded, "{}", s.model.error);
    assert_eq!(s.model.pane_shell().unwrap()["worktreePath"], json!(tree));
    s.act(Action::Web(browser::Command::Close), &mut tx);
    assert!(s.pane.thread.is_none());
    s.act(Action::Web(browser::Command::NewChat), &mut tx);
    pump(&mut s);
    s.act(Action::Pane(2, pane::Command::Open(id.clone())), &mut tx);
    pump(&mut s);
    assert!(s.pane.loaded, "{}", s.model.error);
    s.act(Action::RemoveTask("one".into()), &mut tx);
    pump(&mut s);
    let original = s
        .model
        .form
        .removal
        .as_ref()
        .expect("removal preview")
        .plan
        .clone();
    assert!(original.linked.is_some());
    assert!(original.pane_chats.contains(&id));
    s.act(Action::Show(Sheet::Closed), &mut tx);
    assert!(tree.join("uncommitted").is_file());
    s.act(Action::RemoveTask("one".into()), &mut tx);
    pump(&mut s);
    add("also", &tree);
    s.act(Action::Submit, &mut tx);
    pump(&mut s);
    assert!(s.model.error.contains("changed"), "{}", s.model.error);
    assert!(send("POST", "/api/tasks/one/removal", json!(original)).is_err());
    assert!(tree.join("uncommitted").is_file());
    s.act(Action::Show(Sheet::Closed), &mut tx);
    s.read(Read::Tasks, false);
    pump(&mut s);
    s.act(Action::RemoveTask("one".into()), &mut tx);
    pump(&mut s);
    assert_eq!(s.model.form.removal.as_ref().unwrap().plan.tasks.len(), 2);
    s.act(Action::Submit, &mut tx);
    pump(&mut s);
    assert!(s.model.error.is_empty(), "{}", s.model.error);
    assert_eq!(s.model.page, Page::Task("main".into()));
    assert_eq!(s.model.library.tasks.len(), 1);
    assert!(!tree.exists());
    s.act(Action::RemoveTask("main".into()), &mut tx);
    pump(&mut s);
    assert!(s.model.form.removal.as_ref().unwrap().plan.linked.is_none());
    s.act(Action::Submit, &mut tx);
    pump(&mut s);
    assert_eq!(s.model.page, Page::Dashboard);
    assert_eq!(
        std::fs::read_to_string(repo.join("keep")).unwrap(),
        "original"
    );
    assert!(s.model.library.tasks.is_empty());
    let id = field(&project, "id").to_owned();
    s.act(Action::RemoveProject(id.clone()), &mut tx);
    pump(&mut s);
    assert!(s.model.form.checked_project);
    // Another window created a session after this one reviewed the empty list.
    add("late", &repo);
    s.act(Action::Submit, &mut tx);
    pump(&mut s);
    assert!(
        s.model.error.contains("still has sessions"),
        "{}",
        s.model.error
    );
    assert_eq!(s.model.library.tasks.len(), 1);
    assert!(s.model.library.projects.iter().any(|p| p.info.id == id));
    s.act(Action::RemoveTask("late".into()), &mut tx);
    pump(&mut s);
    s.act(Action::Submit, &mut tx);
    pump(&mut s);
    assert_eq!(s.model.form.sheet, Sheet::RemoveProject);
    assert!(s.model.form.checked_project);
    s.act(Action::Submit, &mut tx);
    pump(&mut s);
    assert!(s.model.error.is_empty(), "{}", s.model.error);
    assert_eq!(s.model.form.sheet, Sheet::Closed);
    assert!(s.model.library.projects.is_empty());
    assert_eq!(
        std::fs::read_to_string(repo.join("keep")).unwrap(),
        "original"
    );
    backend.shutdown();
}

#[test]
fn project_removal_returns_from_session_review_without_deleting() {
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(true, 1.));
    rt.update(|s, _| preview::project_removal(s));
    rt.frame(0.);
    rt.click("review-Saved routes");
    assert_eq!(rt.state.model.form.sheet, Sheet::RemoveTask);
    rt.frame(0.);
    rt.click("cancel");
    assert_eq!(rt.state.model.form.sheet, Sheet::RemoveProject);
    assert_eq!(rt.state.model.library.tasks.len(), 6);
}

#[test]
fn continue_refuses_busy_then_keeps_the_record_and_asks_for_pending_handoff() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let id = "Saved routes";
    let page = Page::Task(id.into());
    s.model
        .library
        .activity
        .entry(page.clone())
        .or_default()
        .set(sidebar::Status::Waiting, 5);
    s.act(Action::Continue(id.into(), Agent::Claude), &mut tx);
    assert!(requests.try_recv().is_err());
    assert!(!s.model.error.is_empty());
    s.model
        .library
        .activity
        .get_mut(&page)
        .unwrap()
        .set(sidebar::Status::Idle, 6);
    s.act(Action::Continue(id.into(), Agent::Claude), &mut tx);
    let req = requests.try_recv().unwrap();
    assert_eq!(req.path, "/api/tasks/Saved routes/continue");
    assert_eq!(req.body, json!({"from":"codex","cli":"claude"}));
    let mut moved = s.model.library.tasks[0].clone();
    moved.cli = "claude".into();
    s.reply(req.target, Ok(json!({"task":moved})), &mut tx);
    assert_eq!(s.model.page, page);
    assert_eq!(s.model.task(), Some(&moved));
    let calls = requests.try_iter().collect::<Vec<_>>();
    assert!(
        calls
            .iter()
            .any(|r| r.path == "/api/tasks/Saved routes/handoff")
    );
    assert!(
        !calls
            .iter()
            .any(|r| r.method == "DELETE" || r.path.contains("removal"))
    );
}

#[test]
fn branch_picker_search_and_cancel_are_usable_at_both_sizes() {
    for size in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(true, 1.));
        rt.update(|s, _| preview::dashboard(s));
        rt.frame(0.);
        for key in ["new-task", "base-chip", "project-composer-branch-mode"] {
            rt.click(key);
            rt.frame(0.);
        }
        assert!(rt.state.model.form.existing);
        let [x, y, w, h] = rt
            .elements()
            .into_iter()
            .find(|e| e.path.ends_with("#!feature%2Fquiet-hours"))
            .unwrap()
            .rect;
        assert!(y > 0. && y + h < size.1 && h == 34.);
        rt.pointer_down(x + w / 2., y + h / 2.);
        rt.pointer_up(x + w / 2., y + h / 2.);
        rt.frame(0.);
        assert_eq!(rt.state.model.form.work_branch, "feature/quiet-hours");
        assert!(!rt.state.model.form.branch_picker);
        rt.update(|s, tx| s.act(Action::Show(Sheet::Closed), tx));
        rt.update(|s, _| preview::removal(s));
        rt.frame(0.);
        let n = rt.state.model.library.tasks.len();
        rt.click("cancel");
        rt.frame(0.);
        assert_eq!(rt.state.model.form.sheet, Sheet::Closed);
        assert_eq!(rt.state.model.library.tasks.len(), n);
        rt.update(|s, _| preview::search_results(s));
        rt.frame(0.);
        rt.click("search-1");
        rt.frame(0.);
        assert_eq!(rt.state.model.page, Page::Task("Saved routes".into()));
        assert!(!rt.state.model.work.terminal);
    }
}

#[test]
fn project_switch_rejects_old_refs_and_existing_branch_does_not_create_a_branch() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.act(Action::Show(Sheet::Task), &mut tx);
    let local = requests
        .try_iter()
        .find(|r| matches!(r.target, Target::Read(Read::Branches, _)))
        .unwrap();
    assert!(!local.path.contains("fetch=1"));
    let refs = json!({"branches":[{"name":"main"},{"name":"feature"}],"defaultBranch":"main"});
    s.reply(local.target, Ok(refs.clone()), &mut tx);
    s.act(Action::BranchPicker(true), &mut tx);
    let fetch = requests.try_recv().unwrap();
    assert!(fetch.path.contains("fetch=1"));
    s.act(Action::ChooseProject("Beacon".into()), &mut tx);
    s.reply(requests.try_recv().unwrap().target, Ok(refs), &mut tx);
    assert!(!s.reply(
        fetch.target,
        Ok(json!({"fetched":true,"references":{"branches":[{"name":"stale"}]}})),
        &mut tx
    ));
    assert_eq!(s.model.form.branches, ["main", "feature"]);
    s.model
        .library
        .tasks
        .iter_mut()
        .find(|t| t.project_id == "Beacon")
        .unwrap()
        .branch = "main".into();
    s.act(Action::BranchMode, &mut tx);
    s.act(Action::ChooseBase("main".into()), &mut tx);
    assert!(s.model.form.work_branch.is_empty());
    s.act(Action::ChooseBase("feature".into()), &mut tx);
    s.model.form.name = TextEdit::new("use branch");
    s.act(Action::Submit, &mut tx);
    let req = requests.try_recv().unwrap();
    assert_eq!(req.path, "/api/sessions");
    assert_eq!(req.body["projectId"], "Beacon");
    assert_eq!(req.body["branch"], "feature");
    assert_eq!(req.body["createBranch"], false);
    assert_eq!(req.body["base"], "");
}

#[test]
fn conversation_search_debounces_and_ignores_late_snippets() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.act(Action::Show(Sheet::Search), &mut tx);
    let mut query = |q: &str| {
        s.model.form.name = TextEdit::new(q);
        s.act(Action::QueryChanged, &mut tx);
        let at = s.model.form.search_due.unwrap();
        s.poll(at - 0.01, &mut tx);
        assert!(requests.try_recv().is_err());
        s.poll(at + 0.01, &mut tx);
        let req = requests.try_recv().unwrap();
        assert_eq!(req.path, "/api/search");
        req.target
    };
    let old = query("first");
    let new = query("second");
    assert!(matches!(&old,Target::Search(_,token) if token.is_cancelled()));
    assert!(matches!(&new,Target::Search(_,token) if !token.is_cancelled()));
    let hits =
        |text: &str| Ok(json!({"hits":[{"kind":"session","id":"Saved routes","snippet":text}]}));
    assert!(!s.reply(old, hits("first"), &mut tx));
    assert!(s.model.form.hits.is_empty());
    assert!(s.reply(new, hits("second"), &mut tx));
    assert_eq!(
        s.model.form.hits[&Page::Task("Saved routes".into())].1,
        "second"
    );
}

#[test]
fn sidebar_and_segment_motion_respect_the_system_setting() {
    for reduced in [false, true] {
        let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
        rt.set_system_reduced_motion(reduced);
        rt.update(|s, _| {
            preview::dashboard(s);
            s.model
                .library
                .activity
                .entry(Page::Task("Saved routes".into()))
                .or_default()
                .set(sidebar::Status::Working, 1);
        });
        rt.frame(0.);
        let arc = || {
            rt.elements()
                .into_iter()
                .find(|e| e.path.ends_with("working-arc"))
                .unwrap()
                .loop_phase
        };
        let start = arc();
        rt.frame(0.1);
        let phase = rt
            .elements()
            .into_iter()
            .find(|e| e.path.ends_with("working-arc"))
            .unwrap()
            .loop_phase;
        assert_eq!(start == phase, reduced, "{start:?} -> {phase:?}");
        let before = rt.find("group-Beacon").unwrap().1;
        rt.click("group-Atlas");
        rt.frame(0.);
        rt.frame(0.1);
        let mid = rt.find("group-Beacon").unwrap().1;
        for _ in 0..6 {
            rt.frame(0.05);
        }
        let end = rt.find("group-Beacon").unwrap().1;
        assert!(before > end);
        assert_eq!(
            before > mid && mid > end,
            !reduced,
            "{before} -> {mid} -> {end}"
        );
        rt.click("new-task");
        rt.frame(0.);
        let start = rt.find("indicator").unwrap().0;
        rt.click("chat-mode");
        rt.frame(0.);
        rt.frame(0.06);
        let mid = rt.find("indicator").unwrap().0;
        for _ in 0..12 {
            rt.frame(0.05);
        }
        let end = rt.find("indicator").unwrap().0;
        assert!(end > start);
        assert_eq!(
            start < mid && mid < end,
            !reduced,
            "{start} -> {mid} -> {end}"
        );
    }
}

#[test]
fn command_hints_follow_bindings_and_clear_on_focus_loss() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
    rt.update(|s, _| {
        preview::dashboard(s);
        s.model
            .prefs
            .shortcuts
            .insert("Show Session 1".into(), "cmd+8".into());
    });
    rt.frame(0.);
    let cmd = rune::Mods {
        cmd: true,
        ..Default::default()
    };
    for (mods, show) in [
        (cmd, true),
        (rune::Mods { shift: true, ..cmd }, false),
        (cmd, true),
    ] {
        rt.physical_observation(rune::PhysicalInput::Modifiers(mods));
        rt.frame(0.);
        assert_eq!(rt.find("shortcut-hint").is_some(), show);
        if show {
            assert_eq!(
                menu::session_hints(&rt.state.model)["Saved routes"],
                "cmd+8".parse::<rune::Shortcut>().unwrap().menu_display()
            );
        }
    }
    rt.window_focus(false);
    rt.frame(0.);
    assert!(rt.find("shortcut-hint").is_none());
}

#[test]
fn git_client_settings_validate_save_and_revert_independently() {
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(true, 1.));
    rt.update(|s, _| preview::dashboard(s));
    rt.frame(0.);
    rt.click("account");
    rt.frame(0.2);
    rt.click("account-settings");
    rt.frame(0.);
    rt.update(|_, tx| tx.scroll_center_in_instant("preferences-General", "settings-git-client"));
    rt.frame(0.);
    rt.click("settings-git-client");
    rt.frame(0.);
    rt.resolve_popup(Some("custom")).unwrap();
    rt.frame(0.);
    assert!(rt.find("settings-git-client-command").is_some());
    let mut tx = Tx::default();
    let s = &mut rt.state;
    s.model.form.command = TextEdit::new("tool '{path}");
    s.act(Action::SaveGitCommand, &mut tx);
    assert!(!s.model.error.is_empty());
    assert!(s.model.prefs.git_command.is_empty());
    s.model.form.command = TextEdit::new("tool {path}");
    s.act(Action::SaveGitCommand, &mut tx);
    assert!(s.model.error.is_empty());
    s.model.form.command = TextEdit::new("oops");
    s.act(Action::RevertGitCommand, &mut tx);
    assert_eq!(s.model.form.command.text, "tool {path}");
    let dir = tempfile::tempdir().unwrap();
    s.model.prefs.save(dir.path()).unwrap();
    let prefs = settings::Preferences::load(dir.path()).unwrap();
    assert_eq!(prefs.git_client, "custom");
    assert_eq!(prefs.git_command, "tool {path}");
}

#[test]
fn han_fonts_respect_preferred_system_languages() {
    for (tag, expected) in [
        ("zh-Hans-CN", Some("PingFang SC")),
        ("zh-Hant-HK", Some("PingFang HK")),
        ("zh_TW", Some("PingFang TC")),
        ("zh-Hant", Some("PingFang TC")),
        ("ja-JP", None),
        ("ko", None),
    ] {
        assert_eq!(
            han_family(&["en-CA".into(), tag.into(), "zh-CN".into()]),
            expected
        );
    }
}

#[test]
fn file_tabs_retain_each_revision_and_protect_hidden_edits() {
    let mut s = State::new();
    preview::workspace(&mut s);
    let mut tx = Tx::default();
    for (name, text) in [("a.rs", "first"), ("b.rs", "second")] {
        s.act(Action::File(name.into()), &mut tx);
        s.model.work.doc.revision = format!("rev-{name}");
        s.model.work.doc.replace_text(text);
    }
    s.act(Action::File("a.rs".into()), &mut tx);
    assert_eq!(s.model.work.doc.text(), "first");
    assert_eq!(s.model.work.doc.revision, "rev-a.rs");
    s.act(Action::CloseDocument, &mut tx);
    assert_eq!(s.model.work.open_files.len(), 2);
    s.act(Action::Revert, &mut tx);
    s.act(Action::Open(Panel::Files), &mut tx);
    s.act(Action::Select(Page::Dashboard), &mut tx);
    assert!(s.model.page.workspace());
    assert!(!s.close(&mut tx));
    assert_eq!(s.model.work.doc.filename, "b.rs");
    assert_eq!(s.model.work.doc.revision, "rev-b.rs");
    assert_eq!(s.model.work.doc.text(), "second");
    s.act(Action::Revert, &mut tx);
    s.act(Action::CloseDocument, &mut tx);
    assert_eq!(s.model.work.doc.filename, "a.rs");
    assert!(s.close(&mut tx));
}

#[test]
fn search_keeps_the_highlighted_thread_when_rows_move() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 1.));
    rt.update(|s, tx| {
        preview::dashboard(s);
        s.act(Action::Show(Sheet::Search), tx);
        s.act(Action::Scope(1), tx);
        s.act(Action::Highlight(Page::Task("Saved routes".into())), tx);
    });
    rt.frame(0.);
    let fill = |elements: Vec<rune::ElementInfo>, key: &str| {
        elements
            .into_iter()
            .find(|e| e.path.ends_with(key))
            .unwrap()
            .fill
    };
    let selected = fill(rt.elements(), "search-0");
    assert_ne!(selected, fill(rt.elements(), "search-1"));
    rt.update(|s, _| s.model.library.tasks.swap(0, 1));
    rt.frame(0.);
    assert_eq!(selected, fill(rt.elements(), "search-1"));
    rt.update(|s, tx| s.act(Action::QueryChanged, tx));
    assert!(rt.state.model.form.highlighted.is_none());
}

#[test]
fn cleanup_sizes_and_destruction_only_for_an_unchanged_unused_worktree() {
    use settings::Operation::Cleanup;
    let mut s = State::new();
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.model.form.sheet = Sheet::Settings;
    s.model.settings.section = Section::Worktrees;
    s.api = Some(client);
    s.read(Read::Worktrees, false);
    let tree = json!({"path":"/unused","workspace":"/repo","projectId":"p","inUse":false});
    let claimed = json!({"path":"/claimed","inUse":true});
    let leftover = json!({"path":"/old","workspace":null,"projectId":null,"inUse":false});
    s.reply(
        requests.recv().unwrap().target,
        Ok(json!([tree, claimed, leftover])),
        &mut tx,
    );
    let sizes = requests.recv().unwrap();
    assert_eq!(sizes.method, "POST");
    assert_eq!(sizes.body, json!({"paths":["/unused","/old"]}));
    for unsafe_target in [claimed, json!({"path":"/other","inUse":false})] {
        s.act(Action::Manage(Cleanup(unsafe_target)), &mut tx);
        assert!(requests.try_recv().is_err());
    }
    s.act(Action::Manage(Cleanup(tree.clone())), &mut tx);
    let remove = requests.recv().unwrap();
    assert_eq!(remove.path, "/api/worktree/remove");
    assert_eq!(
        remove.body,
        json!({"path":"/repo","worktree":"/unused","projectId":"p","cleanup":true,"force":true})
    );
    s.reply(remove.target, Ok(json!({"ok":true})), &mut tx);
    s.reply(
        requests.recv().unwrap().target,
        Ok(json!([leftover])),
        &mut tx,
    );
    let _ = requests.recv().unwrap();
    s.reply(sizes.target, Ok(json!({"/unused":42})), &mut tx);
    assert!(s.model.settings.sizes.is_null());
    s.act(Action::Manage(Cleanup(tree)), &mut tx);
    assert!(requests.try_recv().is_err());
    s.act(Action::Manage(Cleanup(leftover)), &mut tx);
    assert_eq!(
        requests.recv().unwrap().path,
        "/api/worktrees/leftover/remove"
    );
}

#[test]
fn pairing_is_ephemeral_and_revocation_requires_a_known_device() {
    use settings::Operation::*;
    let mut s = State::new();
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.model.form.sheet = Sheet::Settings;
    s.model.settings.section = Section::Remote;
    s.model.settings.remote = json!({"enabled":true});
    s.model.settings.clients = json!([{"id":"my-device"}]);
    for id in ["other", "../host"] {
        s.act(Action::Manage(Revoke(id.into())), &mut tx);
        assert!(requests.try_recv().is_err());
    }
    s.act(Action::Manage(Revoke("my-device".into())), &mut tx);
    let revoke = requests.recv().unwrap();
    assert_eq!(
        (revoke.method, revoke.path.as_str()),
        ("DELETE", "/api/remote/clients/my-device")
    );
    s.reply(revoke.target, Ok(json!({})), &mut tx);
    // Revoking also resets what the device was typing.
    let clients = requests
        .try_iter()
        .find(|r| r.path == "/api/remote/clients")
        .unwrap();
    s.reply(clients.target, Ok(json!([])), &mut tx);
    s.act(Action::Manage(Open), &mut tx);
    let open = requests.recv().unwrap();
    assert_eq!(
        (open.method, open.path.as_str()),
        ("POST", "/api/remote/pairing")
    );
    s.reply(open.target,Ok(json!({"code":"654321","link":"cascade-pair://mac?token=private&at=example.test%3A8453","seconds":90})),&mut tx);
    let pairing = s.model.settings.pairing.as_ref().unwrap();
    assert_eq!(pairing.addresses, "example.test:8453");
    assert!(pairing.qr.is_some());
    let prefs = serde_json::to_string(&s.model.prefs).unwrap();
    assert!(!prefs.contains("654321") && !prefs.contains("private"));
    s.reply(
        requests.recv().unwrap().target,
        Ok(json!({"open":true})),
        &mut tx,
    );
    s.act(Action::Preferences(Section::General), &mut tx);
    assert!(s.model.settings.pairing.is_none());
    assert_eq!(requests.try_recv().unwrap().path, "/api/sounds");
    let end = requests.recv().unwrap();
    assert_eq!(
        (end.method, end.path.as_str()),
        ("DELETE", "/api/remote/pairing")
    );
    s.model.settings.hooks = json!({"claude":"absent"});
    s.model.settings.section = Section::Integrations;
    s.act(Action::Manage(Hook("claude".into(), true)), &mut tx);
    let hook = requests.recv().unwrap();
    assert_eq!(
        (hook.method, hook.path.as_str()),
        ("POST", "/api/agent-hooks/claude")
    );
    s.reply(
        hook.target,
        Ok(json!({"status":{"claude":"installed"}})),
        &mut tx,
    );
    s.act(Action::Manage(Hook("claude".into(), false)), &mut tx);
    assert_eq!(requests.recv().unwrap().method, "DELETE");
}

#[test]
fn tree_filter_searches_collapsed_folders_and_keeps_expansion() {
    let mut rt = app().headless_runtime((1200., 800.), rune::Env::new(true, 1.));
    rt.update(|s, tx| {
        preview::workspace(s);
        s.act(Action::Open(Panel::Files), tx);
    });
    rt.frame(0.);
    assert!(rt.find("Tests/QuietHoursTests.swift").is_none());
    rt.click("Tests/");
    rt.frame(0.);
    assert!(rt.find("Tests/QuietHoursTests.swift").is_some());
    rt.click("Tests/");
    rt.frame(0.);
    rt.update(|s, tx| {
        s.model.work.filter = TextEdit::new("test");
        tx.instant()
    });
    rt.frame(0.);
    assert!(rt.find("Tests/QuietHoursTests.swift").is_some());
    rt.update(|s, tx| {
        s.model.work.filter = TextEdit::default();
        tx.instant()
    });
    rt.frame(0.);
    assert!(rt.find("Tests/QuietHoursTests.swift").is_none());
}

#[test]
fn project_script_respects_git_modes_quotes_names_and_reverts() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let mut tx = Tx::default();
    let edit = Action::EditProject("Atlas".into());
    s.act(edit.clone(), &mut tx);
    let read = Read::Setup(
        s.model.form.folder(),
        "scripts/it's $safe".into(),
        String::new(),
    );
    let serial = s.model.requests.begin(read.clone());
    s.reply(
        Target::Read(read.clone(), serial),
        Ok(json!({"tracked":false,"executable":false})),
        &mut tx,
    );
    assert_eq!(
        s.model.form.worktree_setup.text,
        r"sh './scripts/it'\''s $safe'"
    );
    assert!(s.model.error.contains("untracked"));
    let serial = s.model.requests.begin(read.clone());
    s.act(edit, &mut tx);
    s.reply(
        Target::Read(read, serial),
        Ok(json!({"tracked":true,"executable":true})),
        &mut tx,
    );
    assert!(s.model.form.worktree_setup.text.is_empty());
}

#[test]
fn dry_run_uses_the_draft_and_never_posts_to_a_live_run() {
    use automation::Command::*;
    let mut s = State::new();
    preview::automation(&mut s);
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let mut tx = Tx::default();
    s.act(
        Action::Pipeline(Set("/name".into(), "Unsaved".into())),
        &mut tx,
    );
    s.act(Action::Pipeline(Samples), &mut tx);
    let samples = requests.try_recv().unwrap();
    assert!(samples.path.starts_with("/api/automations/samples?"));
    s.reply(
        samples.target,
        Ok(json!([{"projectId":"Atlas","number":17,"kind":"pr"}])),
        &mut tx,
    );
    s.act(Action::Pipeline(Dry(0)), &mut tx);
    let dry = requests.try_recv().unwrap();
    assert_eq!(dry.path, "/api/automations/dry-run");
    assert_eq!(dry.body["automation"]["name"], "Unsaved");
    assert_eq!(dry.body["sample"]["number"], 17);
    s.reply(
        dry.target,
        Ok(json!({"steps":[],"status":"passed"})),
        &mut tx,
    );
    assert_eq!(
        s.model
            .automation
            .draft
            .as_ref()
            .unwrap()
            .result
            .as_ref()
            .unwrap()["status"],
        "passed"
    );
    s.act(Action::Pipeline(Cancel), &mut tx);
    assert!(s.model.automation.draft.is_none() && requests.try_recv().is_err());
    assert_eq!(s.model.library.automations[0]["name"], "Release readiness");
}

#[test]
fn fresh_schedules_never_send_the_prompt_to_an_existing_session() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    s.model.page = Page::Automation;
    s.model.automation.catalog = json!({"templates":[{"automation":{"kind":"schedule","schedule":{"prompt":"Review","time":"14:00"}}}]});
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    use automation::Command::*;
    s.act(Action::Pipeline(Template(0)), &mut tx);
    let d = s.model.automation.draft.as_ref().unwrap();
    assert!(d.supports_live());
    assert_eq!(d.materialize().unwrap()["schedule"]["project"], "Atlas");
    s.act(
        Action::Pipeline(Set("/schedule/session".into(), "reuse".into())),
        &mut tx,
    );
    s.act(Action::Pipeline(Save(true)), &mut tx);
    let save = requests.try_recv().unwrap();
    assert_eq!(save.body["schedule"]["session"], "reuse");
    assert_eq!(save.body["mode"], "live");
    let event = json!({"type":"automation-launch","automationId":"scheduled","key":"slot","taskId":"a","fresh":true,"prompt":"private"});
    s.event(event, &mut tx);
    let read = requests.try_recv().unwrap();
    assert_eq!(read.path, "/api/tasks");
    s.reply(read.target,Ok(json!([{"id":"a","workspace":"/repo","projectId":"project","worktree":"/existing","cli":"codex","sessionId":"session"}])),&mut tx);
    let refused = requests.try_recv().unwrap();
    assert_eq!(refused.path, "/api/automations/scheduled/launch");
    assert_eq!(refused.body["ok"], false);
    assert!(!refused.body.to_string().contains("private"));
    assert!(s.shells.is_empty() && s.launching.is_empty());
}

#[test]
fn peer_snapshots_coalesce_and_disconnect_retires_only_that_macs_requests() {
    use remote::Part;
    let mut s = State::new();
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.read(Read::Peers, false);
    let peers = requests.try_recv().unwrap();
    assert_eq!(peers.path, "/api/remote/peers");
    s.reply(peers.target,Ok(json!([
        {"id":"a","name":"Studio","reach":"online"},{"id":"b","name":"Mini","reach":"online"},
        {"id":"../bad","reach":"online"},{"id":"a","reach":"online"},{"id":"asleep","reach":"offline"}
    ])),&mut tx);
    let reads: Vec<_> = requests.try_iter().collect();
    assert_eq!(reads.len(), 8);
    for _ in 0..4 {
        s.event(
            json!({"type":"remote","peer":"a","relayed":{"type":"session-status"}}),
            &mut tx,
        );
    }
    assert!(requests.try_recv().is_err());
    for req in reads {
        let Target::Read(Read::Peer(ref p, part), _) = req.target else {
            panic!()
        };
        let value = match part {
            Part::Tasks => json!([{"id":"same","name":p,"cli":"codex","worktree":"/never/open"}]),
            Part::Projects => json!([]),
            Part::Chats => {
                assert_eq!(req.method, "POST");
                assert_eq!(req.body["method"], "chat.listThreads");
                json!([{"id":"thread"},{"id":"child","parentThreadId":"thread"}])
            }
            Part::Status => json!({"same":{"busy":true,"said":"Started"}}),
            _ => unreachable!(),
        };
        s.reply(req.target, Ok(value), &mut tx);
    }
    let extra = requests.try_recv().unwrap();
    assert_eq!(extra.path, "/api/remote/peers/a/session-status");
    assert!(requests.try_recv().is_err());
    assert_eq!(s.model.macs["a"].library.chats.len(), 1);
    assert_eq!(
        s.model.macs["b"].library.activity[&Page::Task("same".into())].status,
        sidebar::Status::Working
    );
    s.act(
        Action::Select(Page::RemoteTask("a".into(), "same".into())),
        &mut tx,
    );
    assert!(s.model.folder().is_empty());
    let transcript = requests.try_recv().unwrap();
    assert!(
        transcript
            .path
            .starts_with("/api/remote/peers/a/session-transcript?task=same&format=thread")
    );
    assert!(requests.try_recv().is_err());
    s.event(
        json!({"type":"remote-peer","peer":"a","reach":"offline"}),
        &mut tx,
    );
    assert_eq!(s.model.page, Page::Dashboard);
    assert!(!s.reply(transcript.target, Err("late thread".into()), &mut tx));
    assert!(!s.reply(extra.target, Err("late status".into()), &mut tx));
    assert_eq!(s.model.remote_task("b", "same").unwrap().label(), "b");
    assert!(s.model.error.is_empty());
    s.peers_received(json!([]), &mut tx);
    assert!(s.model.macs.is_empty())
}

#[test]
fn peer_rows_keep_local_controls_and_relay_out_of_other_workspaces() {
    for size in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(true, 1.));
        rt.update(|s, _| preview::paired(s));
        rt.frame(0.);
        let page = Page::RemoteTask("mac".into(), "Saved routes".into());
        let row = format!("nav-{page:?}");
        assert!(rt.find(&row).is_some());
        rt.click("group-peer:mac");
        rt.frame(0.4);
        assert!(rt.find(&row).is_none());
        rt.click("group-peer:mac");
        rt.frame(0.8);
        rt.click(&row);
        rt.frame(1.);
        assert_eq!(rt.state.model.page, page);
        assert!(rt.state.model.task().is_none());
        assert!(rt.find("composer").is_none() && rt.find("show-pane").is_none());
        let (client, requests) = api::test_client();
        rt.update(move |s, _| s.api = Some(client));
        rt.click("Terminal");
        rt.frame(1.1);
        let relays: Vec<_> = requests.try_iter().collect();
        assert_eq!(relays.len(), 2);
        assert!(
            relays
                .iter()
                .all(|r| r.method == "POST" && r.path == "/api/remote/peers/mac/terminal")
        );
        rt.update(|s, tx| {
            s.act(
                Action::Select(Page::RemoteChat("mac".into(), "routing".into())),
                tx,
            );
            for req in relays {
                assert!(!s.reply(req.target, Err("late relay".into()), tx))
            }
            assert!(s.remote_terminal.is_none() && s.shells.is_empty());
        });
        let rpc = requests.try_recv().unwrap();
        assert_eq!(rpc.path, "/api/remote/peers/mac/chat/rpc");
        assert_eq!(rpc.body["params"]["threadId"], "routing");
        assert!(requests.try_recv().is_err());
    }
}

#[test]
fn host_status_is_opt_in_serialized_and_only_reports_local_tasks() {
    let mut s = State::new();
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.model.library.tasks.push(cascade_backend::Session {
        id: "local".into(),
        cli: "codex".into(),
        ..Default::default()
    });
    s.model
        .macs
        .entry("a".into())
        .or_default()
        .library
        .tasks
        .push(cascade_backend::Session {
            id: "there".into(),
            ..Default::default()
        });
    s.report_host();
    assert!(requests.try_recv().is_err());
    s.model.settings.remote = json!({"enabled":true});
    s.report_host();
    let first = requests.try_recv().unwrap();
    assert_eq!(first.path, "/api/remote/session-status");
    assert_eq!(first.body["sessions"].as_object().unwrap().len(), 1);
    for status in [sidebar::Status::Working, sidebar::Status::Waiting] {
        s.model
            .library
            .activity
            .entry(Page::Task("local".into()))
            .or_default()
            .set(status, 42);
        s.report_host()
    }
    assert!(requests.try_recv().is_err());
    s.reply(first.target, Ok(json!({})), &mut tx);
    let second = requests.try_recv().unwrap();
    assert_eq!(second.body["sessions"]["local"]["needsInput"], true);
    s.reply(second.target, Ok(json!({})), &mut tx);
    s.report_host();
    assert!(requests.try_recv().is_err())
}

#[test]
fn account_arrow_keys_wrap_and_return_opens_settings() {
    use rune::Key;
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(true, 1.));
    rt.update(|s, _| preview::dashboard(s));
    rt.frame(0.);
    rt.click("account");
    rt.frame(0.2);
    assert!(rt.find("ring-codex").is_some() && rt.find("ring-claude").is_none());
    rt.key(Key::Up.into());
    rt.frame(0.3);
    assert_eq!(rt.state.model.form.account_item, Some(AccountItem::Mobile));
    rt.key(Key::Down.into());
    rt.frame(0.4);
    assert_eq!(
        rt.state.model.form.account_item,
        Some(AccountItem::Settings)
    );
    rt.key(Key::Enter.into());
    rt.frame(0.5);
    assert_eq!(rt.state.model.form.sheet, Sheet::Settings);
}

#[test]
fn peer_terminal_keeps_its_screen_during_window_and_sidebar_resizes() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 2.));
    rt.update(|s, _| preview::paired_terminal(s));
    for (w, h, scale) in [(1000., 680., 2.), (760., 480., 1.), (1280., 770., 2.)] {
        rt.set_viewport((w, h), scale);
        for _ in 0..3 {
            rt.frame(0.016);
        }
        let work = &rt.state.model.work;
        assert_eq!(work.terminal_area, (w - rt.state.model.sidebar, h - 52.));
        let screen = rt.state.remote_terminal.as_ref().unwrap().parser.screen();
        assert_eq!(screen.size(), (32, 96));
        assert!(screen.contents().contains("12 passed."));
        for node in rt
            .elements()
            .iter()
            .filter(|e| e.path.contains("/terminal/"))
        {
            let [x, y, a, b] = node.rect;
            assert!(x + a <= w + 0.5 && y + b <= h + 0.5, "{:?}", node.rect)
        }
        rt.update(|s, tx| s.act(Action::Resize(true, 312.), tx));
    }
}

#[test]
fn rename_is_sent_only_to_the_mac_owning_the_clicked_row() {
    let mut s = State::new();
    preview::paired(&mut s);
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let mut tx = Tx::default();
    let page = Page::RemoteTask("mac".into(), "Saved routes".into());
    s.act(Action::Rename(page), &mut tx);
    assert_eq!(s.model.form.name.text, "Overnight alerts");
    s.model.form.name = TextEdit::new("Night routes");
    s.act(Action::Submit, &mut tx);
    let req = requests.try_recv().unwrap();
    assert_eq!(req.path, "/api/remote/peers/mac/session-command");
    assert_eq!(
        req.body,
        json!({"op":"rename","task":"Saved routes","args":{"name":"Night routes"}})
    );
    s.reply(req.target, Ok(json!({"done":true})), &mut tx);
    assert_eq!(
        requests.try_recv().unwrap().path,
        "/api/remote/peers/mac/tasks"
    );
    assert_eq!(s.model.library.tasks[0].name, "Saved routes");
}

#[test]
fn usage_history_tracks_the_selected_agent_and_only_plans_get_rows() {
    for size in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(true, 1.));
        rt.update(|s, _| preview::allowances(s));
        rt.frame(0.);
        assert!(rt.find("dashboard-usage-claude").is_some());
        assert!(rt.find("dashboard-usage-codex").is_some());
        rt.click("reviews-usage");
        rt.frame(0.2);
        assert!(rt.find("daily-cost").is_some());
        rt.click("usage-claude");
        rt.frame(0.4);
        assert!(rt.find("daily-cost").is_none());
        rt.click("cancel");
        rt.update(|s, _| s.model.library.usage["agents"]["codex"]["limits"] = Value::Null);
        rt.frame(0.6);
        assert!(rt.find("dashboard-usage-codex").is_none());
    }
}

#[test]
fn peer_removal_waits_for_matching_plan_then_explicit_confirmation() {
    let mut s = State::new();
    preview::paired(&mut s);
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let mut tx = Tx::default();
    s.act(
        Action::Peer("mac".into(), "Saved routes".into(), remote::Op::Preview),
        &mut tx,
    );
    let req = requests.try_recv().unwrap();
    assert_eq!(req.path, "/api/remote/peers/mac/session-command");
    assert_eq!(req.body["op"], "removal");
    s.event(json!({"type":"remote","peer":"mac","relayed":{"type":"session-command-done","key":"k","ok":true,"data":{"sessions":["Saved routes"],"removesWorktree":true,"paneChats":2}}}),&mut tx);
    s.reply(req.target, Ok(json!({"key":"k"})), &mut tx);
    assert!(requests.try_recv().is_err());
    assert_eq!(s.model.form.preview["paneChats"], 2);
    s.act(Action::Submit, &mut tx);
    let req = requests.try_recv().unwrap();
    assert_eq!(
        req.body,
        json!({"op":"remove","task":"Saved routes","args":{"sessions":["Saved routes"]}})
    );
    s.reply(req.target, Err("Changed".into()), &mut tx);
    s.act(Action::Submit, &mut tx);
    assert_eq!(requests.try_recv().unwrap().body["op"], "removal");
}

#[cfg(target_os = "macos")]
#[test]
fn voice_privacy_links_follow_permissions_and_opt_ins() {
    for size in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(false, 1.));
        rt.update(|s, _| preview::voice_privacy(s));
        rt.frame(0.);
        for key in [
            "voice-privacy-microphone",
            "voice-privacy-accessibility",
            "voice-privacy-screen",
        ] {
            assert!(rt.find(key).is_some(), "{key} at {size:?}");
        }
        rt.update(|s, tx| {
            s.model.settings.desktop.microphone = desktop::Microphone::Restricted;
            s.act(Action::ToggleVoiceOtherApps, tx);
            s.act(Action::ToggleVoicePictures, tx);
        });
        rt.frame(0.4);
        for key in [
            "voice-privacy-microphone",
            "voice-privacy-accessibility",
            "voice-privacy-screen",
        ] {
            assert!(rt.find(key).is_none(), "{key} at {size:?}");
        }
    }
}

#[test]
fn voice_controls_save_and_open_without_recording() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 2.));
    rt.update(|s, _| preview::dashboard(s));
    rt.frame(0.);
    rt.click("sidebar-voice");
    rt.frame(0.2);
    assert_eq!(rt.state.model.form.sheet, Sheet::Voice);
    assert!(rt.state.voice.until.is_none() && rt.state.voice.pending.is_none());
    rt.update(|s, tx| s.act(Action::Voice(voice::Command::Cancel), tx));
    rt.frame(0.2);
    rt.click("account");
    rt.frame(0.2);
    rt.click("account-settings");
    rt.frame(0.2);
    rt.click("settings-voice");
    rt.frame(0.2);
    assert!(!rt.state.model.prefs.fast_voice);
    assert!(rt.find("shortcut-Toggle Voice Control").is_some());
    rt.click("settings-voice-button");
    rt.frame(0.2);
    rt.click("settings-voice-live");
    rt.frame(0.2);
    rt.update(|_, tx| tx.scroll_to_instant("preferences-Voice", 0., 4000.));
    rt.frame(0.4);
    rt.click("settings-voice-pictures");
    rt.frame(0.2);
    rt.click("settings-voice-fast");
    rt.frame(0.2);
    rt.update(|s, tx| {
        s.act(
            Action::Bind(menu::VOICE_TITLE.into(), "cmd+shift+9".into()),
            tx,
        )
    });
    rt.frame(0.2);
    let dir = tempfile::tempdir().unwrap();
    rt.state.model.prefs.save(dir.path()).unwrap();
    let prefs = settings::Preferences::load(dir.path()).unwrap();
    assert!(prefs.fast_voice && prefs.hide_voice_button);
    assert!(prefs.live_voice && prefs.disable_voice_pictures);
    assert!(prefs.shortcuts.contains_key(menu::VOICE_TITLE));
    rt.click("cancel");
    rt.frame(0.2);
    assert!(rt.find("sidebar-voice").is_none());
    assert!(rt.find("account").is_some());
}

#[test]
fn voice_only_edits_the_original_draft_and_never_submits() {
    let mut s = State::new();
    preview::workspace(&mut s);
    let mut tx = Tx::default();
    s.act(Action::Show(Sheet::Voice), &mut tx);
    let a = s.model.requests.serial.next();
    s.voice.pending = Some((a, s.model.page.clone()));
    s.voice.dictate = true;
    assert!(s.voice_reply(a, Ok(json!({"text":"Check this change."})), &mut tx));
    assert!(s.model.work.draft.text.contains("Check this change."));
    assert_eq!(s.model.form.sheet, Sheet::Closed);
    assert!(!s.voice_reply(a, Ok(json!({"text":"Late words."})), &mut tx));
    s.act(Action::Show(Sheet::Voice), &mut tx);
    let a = s.model.requests.serial.next();
    s.voice.pending = Some((a, s.model.page.clone()));
    s.voice_reply(
        a,
        Ok(json!({"for_app":true,"actions":[{"action":"run","text":"untrusted","submit":true}]})),
        &mut tx,
    );
    assert_eq!(s.model.form.sheet, Sheet::Voice);
    assert!(!s.model.work.draft.text.contains("untrusted"));
}
#[test]
fn paired_viewer_closes_a_pending_stream_and_never_reuses_its_pixels() {
    let mut s = State::new();
    preview::paired_transcript(&mut s);
    let mut tx = Tx::default();
    s.preview = false;
    s.model.connected = true;
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let toggle = Action::Screen(viewer::Control::Toggle);
    s.act(toggle.clone(), &mut tx);
    s.viewer.as_mut().unwrap().size = (700, 480);
    s.poll_viewer(&mut tx);
    s.poll_viewer(&mut tx);
    let req = requests.try_recv().unwrap();
    assert_eq!(req.path, "/api/remote/peers/mac/session-browser");
    assert!(requests.try_recv().is_err());
    s.act(toggle, &mut tx);
    s.reply(
        req.target,
        Ok(json!({"unchanged":true,"cursor":"k","tab":"a"})),
        &mut tx,
    );
    let stop = requests.try_recv().unwrap();
    assert_eq!(stop.body["stream"], req.body["stream"]);
    assert_eq!(stop.body["close"], true);
    assert!(stop.body.get("cursor").is_none() && s.viewer.is_none());
}
#[test]
fn simulator_taps_use_points_and_ignore_letterboxing() {
    let mut s = State::new();
    preview::devices(&mut s);
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let v = s.viewer.as_mut().unwrap();
    v.selected = "A".into();
    v.input = true;
    v.items[0]["geometry"] = json!({"pointWidth":390,"pointHeight":844});
    v.pixels = Some(rune::Pixels::from_rgba(1, 2, vec![255; 8]));
    v.point(10., 50., 100., 100.);
    s.viewer_input(None, None, &mut tx);
    assert!(requests.try_recv().is_err());
    s.viewer.as_mut().unwrap().point(50., 50., 100., 100.);
    s.viewer_input(None, None, &mut tx);
    assert_eq!(
        requests.try_recv().unwrap().body,
        json!({"method":"device.tap","params":{"udid":"A","x":195.0,"y":422.0}})
    );
}

#[test]
fn grouped_save_stops_at_conflict_and_preserves_every_unsaved_revision() {
    let mut s = State::new();
    preview::workspace(&mut s);
    let mut tx = Tx::default();
    for name in ["a.rs", "b.rs", "c.rs"] {
        s.act(Action::File(name.into()), &mut tx);
        s.model.work.doc.revision = format!("rev-{name}");
        s.model.work.doc.replace_text(&format!("edited {name}"));
    }
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.act(Action::Show(Sheet::Documents), &mut tx);
    s.act(Action::Document(documents::Command::SaveAll), &mut tx);
    let first = requests.try_recv().unwrap();
    assert_eq!(first.method, "PUT");
    assert_eq!(first.body["revision"], "rev-a.rs");
    s.reply(first.target, Ok(json!({"revision":"new"})), &mut tx);
    let second = requests.try_recv().unwrap();
    assert_eq!(second.body["revision"], "rev-b.rs");
    s.reply(second.target, Err("File changed".into()), &mut tx);
    assert!(requests.try_recv().is_err());
    assert!(!s.model.work.modified("a.rs"));
    assert_eq!(s.model.work.edits["b.rs"].revision, "rev-b.rs");
    assert!(s.model.work.modified("b.rs") && s.model.work.modified("c.rs"));
    assert_eq!(s.model.form.sheet, Sheet::Documents);
    assert_eq!(s.model.error, "File changed");
}
#[test]
fn search_wraps_both_directions_on_utf8_boundaries() {
    let mut w = Workspace::default();
    w.doc.replace_text("日a日b");
    w.doc.edit_mut().unwrap().set_caret(0);
    w.find = TextEdit::new("日");
    for (back, range) in [
        (false, (0, 3)),
        (false, (4, 7)),
        (false, (0, 3)),
        (true, (4, 7)),
    ] {
        assert!(w.search_file(back));
        assert_eq!(w.doc.edit().unwrap().range(), range)
    }
}
#[test]
fn changed_host_plan_cannot_stop_a_session() {
    let mut s = State::new();
    preview::paired(&mut s);
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let mut v = json!({"plan":{"id":"a","workspace":"/original","worktree":"/shared","linked":"/shared","tasks":{"a":"one"},"paneChats":[]},"holders":[]});
    s.incoming_result(
        json!({"op":"removal","key":"k","task":"a"}),
        Ok(v.clone()),
        &mut tx,
    );
    let preview = requests.try_recv().unwrap();
    assert_eq!(preview.body["data"]["sessions"], json!(["a"]));
    v["plan"]["paneChats"] = json!(["late"]);
    s.incoming_result(
        json!({"op":"remove","key":"k2","task":"a","args":{"sessions":["a"]}}),
        Ok(v),
        &mut tx,
    );
    let rejected = requests.try_recv().unwrap();
    assert_eq!(rejected.path, "/api/remote/command-result");
    assert_eq!(rejected.body["ok"], false);
    assert!(s.stopping.is_none());
    assert!(requests.try_recv().is_err());
}
#[test]
fn product_retains_selected_scheme_and_ignores_late_destinations() {
    use product::Control::*;
    let mut s = State::new();
    preview::workspace(&mut s);
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.act(Action::Product(Open), &mut tx);
    let schemes = requests.try_recv().unwrap();
    assert!(schemes.path.starts_with("/api/xcode/schemes?"));
    s.reply(
        schemes.target,
        Ok(json!({"target":"/tmp/a.xcodeproj","schemes":["A","A & B"]})),
        &mut tx,
    );
    let old = requests.try_recv().unwrap();
    s.act(Action::Product(Scheme("A & B".into())), &mut tx);
    let req = requests.try_recv().unwrap();
    assert!(req.path.contains("%26"));
    s.reply(
        req.target,
        Ok(json!([{"udid":"mac","kind":"mac"}])),
        &mut tx,
    );
    s.reply(old.target, Ok(json!([])), &mut tx);
    assert!(s.product.runnable());
    assert_eq!(s.product.scheme, "A & B");
    assert!(requests.try_recv().is_err())
}

#[test]
fn tab_selection_during_an_inflight_picture_takes_precedence() {
    let mut s = State::new();
    preview::paired_transcript(&mut s);
    let mut tx = Tx::default();
    s.preview = false;
    s.model.connected = true;
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.act(Action::Screen(viewer::Control::Toggle), &mut tx);
    let v = s.viewer.as_mut().unwrap();
    v.size = (400, 320);
    v.items = vec![json!({"id":"a"}), json!({"id":"b"})];
    v.selected = "a".into();
    s.poll_viewer(&mut tx);
    let old = requests.try_recv().unwrap();
    s.act(Action::Screen(viewer::Control::Select("b".into())), &mut tx);
    assert!(requests.try_recv().is_err());
    s.reply(old.target, Err("old frame".into()), &mut tx);
    let current = requests.try_recv().unwrap();
    assert_eq!(current.body["tab"], "b");
    assert!(current.body.get("cursor").is_none() && current.body.get("input").is_none());
    assert!(s.viewer.as_ref().unwrap().error.is_empty());
}
#[test]
#[cfg(target_os = "macos")]
fn sharing_never_follows_host_enablement_and_revocation_discards_pending_pixels() {
    let mut s = State::new();
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.model.library.tasks.push(cascade_backend::Session {
        id: "local".into(),
        ..Default::default()
    });
    s.model.settings.remote = json!({"enabled":true});
    s.incoming(json!({"op":"browser-frame","task":"local","key":"browser-1","args":{"width":350,"height":300}}));
    let denied = requests.try_recv().unwrap();
    assert_eq!(denied.body["ok"], false);
    assert!(!s.model.prefs.share_pages);
    s.act(Action::ToggleSharePages, &mut tx);
    let generation = s.host.share_generation;
    s.act(Action::ToggleSharePages, &mut tx);
    assert_ne!(generation, s.host.share_generation);
    s.finish_capture(
        "browser-2".into(),
        Page::Task("local".into()),
        8,
        generation,
        Some(json!({"packet":"discard"})),
    );
    let req = requests
        .try_iter()
        .find(|r| r.path == "/api/remote/command-result")
        .unwrap();
    assert_eq!(req.body["ok"], false);
    assert!(req.body.get("data").is_none());
}

#[test]
fn setup_is_skippable_and_only_checks_tools_on_request() {
    let mut s = State::new();
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.act(Action::Show(Sheet::Welcome), &mut tx);
    assert!(requests.try_recv().is_err());
    s.act(Action::SetupPage(1), &mut tx);
    let req = requests.try_recv().unwrap();
    assert_eq!(req.path, "/api/cli-tools");
    s.act(Action::Show(Sheet::Closed), &mut tx);
    assert!(!s.reply(req.target, Ok(json!({"old":true})), &mut tx));
    s.act(Action::Show(Sheet::Welcome), &mut tx);
    assert_eq!(s.model.form.setup_page, 0);
    s.act(Action::SetupPage(2), &mut tx);
    let req = requests.try_recv().unwrap();
    assert_eq!(req.path, "/api/agent-hooks");
    s.reply(req.target, Ok(json!({"codex":"absent"})), &mut tx);
    assert!(requests.try_recv().is_err());
    s.act(
        Action::Manage(settings::Operation::Hook("codex".into(), true)),
        &mut tx,
    );
    let install = requests.try_recv().unwrap();
    assert_eq!(install.path, "/api/agent-hooks/codex");
    s.reply(
        install.target,
        Ok(json!({"status":{"codex":"installed"}})),
        &mut tx,
    );
    assert_eq!(s.model.settings.hooks["codex"], "installed");
    s.act(Action::SetupPage(3), &mut tx);
    s.act(Action::Show(Sheet::Closed), &mut tx);
    assert_eq!(s.model.form.sheet, Sheet::Closed);
}

#[test]
fn ticket_links_follow_repository_and_selected_project() {
    use tickets::Row;
    let mut s = State::new();
    preview::ticket_list(&mut s);
    let m = &mut s.model;
    let jira = &m.tickets.results[&Feed::Jira]["items"][0];
    let row = Row::owner(m, jira).unwrap();
    assert_eq!(row.linked(m, jira).unwrap().id, "Saved routes");
    assert_eq!(row.pull(m).unwrap().number, 42);
    m.library.projects[1].info.jira_project_key = "ATL".into();
    m.dashboard_project = "Beacon".into();
    assert_eq!(Row::owner(m, jira).unwrap().project, "Beacon");
    m.dashboard_project.clear();
    let issue = &m.tickets.results[&Feed::Assigned]["items"][0];
    m.library.projects[0].prs[0]["issueKeys"] = json!(["elsewhere/repo#12"]);
    let gh = Row::owner(m, issue).unwrap();
    assert!(gh.pull(m).is_none());
    m.library.projects[0].prs[0]["issueKeys"] = json!(["ATLAS/maps#12"]);
    assert_eq!(gh.pull(m).unwrap().number, 42);
    s.act(
        Action::Ticket(tickets::Command::Open(row)),
        &mut Tx::default(),
    );
    assert_eq!(s.model.page, Page::Task("Saved routes".into()));
}
#[test]
fn ticket_session_request_keeps_jira_identity() {
    let mut s = State::new();
    preview::ticket_list(&mut s);
    let row =
        tickets::Row::owner(&s.model, &s.model.tickets.results[&Feed::Jira]["items"][1]).unwrap();
    let mut tx = Tx::default();
    s.act(Action::Ticket(tickets::Command::Open(row)), &mut tx);
    assert_eq!(s.model.form.sheet, Sheet::Task);
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.preview = false;
    s.model.connected = true;
    s.act(Action::Submit, &mut tx);
    let req = requests.try_recv().unwrap();
    assert_eq!(req.path, "/api/sessions");
    assert_eq!(req.body["jiraKey"], "ATL-51");
    assert_eq!(req.body["url"], "https://example.org/browse/ATL-51");
    assert_eq!(req.body["kind"], "jira");
}
#[test]
fn ticket_board_only_refreshes_after_valid_successful_write() {
    use tickets::Command::*;
    let mut s = State::new();
    preview::dashboard(&mut s);
    s.model.page = Page::Board("Atlas".into());
    preview::read(&mut s.model, Read::Ticket(Feed::Board));
    let snapshot = s.model.tickets.results[&Feed::Board].clone();
    let row = tickets::Row::owner(&s.model, &snapshot["items"][0]).unwrap();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.preview = false;
    s.model.connected = true;
    let mut tx = Tx::default();
    for c in [
        Move(row.clone(), "Missing".into()),
        Assign(row.clone(), "unknown".into()),
    ] {
        s.act(Action::Ticket(c), &mut tx);
        assert!(requests.try_recv().is_err());
    }
    s.act(Action::Ticket(Move(row.clone(), "Done".into())), &mut tx);
    let req = requests.try_recv().unwrap();
    assert_eq!(req.path, "/api/jira/ATL-42/transition");
    assert_eq!(req.body, json!({"transition":"Done"}));
    s.reply(req.target, Err("Denied".into()), &mut tx);
    assert_eq!(s.model.tickets.results[&Feed::Board], snapshot);
    assert!(requests.try_recv().is_err());
    s.act(Action::Ticket(Assign(row, "sam".into())), &mut tx);
    let req = requests.try_recv().unwrap();
    assert_eq!(req.path, "/api/jira/ATL-42/assign");
    assert_eq!(req.body, json!({"assignee":"sam"}));
    s.reply(req.target, Ok(json!({})), &mut tx);
    assert!(
        requests
            .try_iter()
            .any(|req| req.path == "/api/projects/Atlas/board?refresh=1")
    );
}
#[test]
fn ticket_switcher_and_link_at_minimum_size() {
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(true, 1.));
    rt.update(|s, _| preview::ticket_list(s));
    rt.frame(0.);
    for key in ["ticket-others", "ticket-mine", "ticket-Atlas-ATL-42"] {
        assert!(rt.find(key).is_some(), "{key}");
        rt.click(key);
        rt.frame(0.);
    }
    assert_eq!(rt.state.model.page, Page::Task("Saved routes".into()));
}

#[test]
fn integration_settings_patch_rebase_and_revert() {
    use settings::Integration::*;
    let mut s = State::new();
    preview::dashboard(&mut s);
    let mut tx = Tx::default();
    s.act(Action::Preferences(Section::Integrations), &mut tx);
    let config = json!({"chat_acp_codex":"true","jira_api_token":"fixture","unrelated":"keep"});
    s.model.settings.draft.receive(&config);
    assert!(s.model.settings.draft.webhooks);
    for which in [Webhooks, CodexAcp, ClaudeAcp] {
        s.act(Action::Integration(which), &mut tx)
    }
    let patch = json!({"automation_forward_webhooks":"false","chat_acp_codex":"false","chat_acp_claude":"true"});
    let d = &mut s.model.settings.draft;
    assert_eq!(d.patch(), patch);
    d.receive(&json!({"chat_acp_codex":"true","poll_interval":"95"}));
    assert_eq!(d.patch(), patch);
    assert_eq!(d.poll.text, "95");
    d.revert();
    assert!(d.webhooks && d.codex_acp && !d.claude_acp && !d.dirty());
}

#[test]
fn attachment_upload_uses_embedded_rpc_and_rejects_oversized_or_mislabeled_files() {
    use base64::{Engine, engine::general_purpose::STANDARD};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("a \"quote\".png");
    let upload = composer::Upload {
        thread: "test-chat".into(),
        path: path.clone(),
        command: Value::Null,
    };
    std::fs::write(&path, b"not an image").unwrap();
    assert!(upload.encode().is_err());
    std::fs::File::create(&path)
        .unwrap()
        .set_len(10 * 1024 * 1024 + 1)
        .unwrap();
    assert!(upload.encode().is_err());
    let png=STANDARD.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=").unwrap();
    std::fs::write(&path, &png).unwrap();
    let body = upload.encode().unwrap();
    let value: Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(value["params"]["name"], "a \"quote\".png");
    assert_eq!(value["params"]["mimeType"], "image/png");
    let backend = cascade_backend::ffi::CascadeBackend::open(dir.path().join("data")).unwrap();
    let (send, receive) = mpsc::channel();
    backend.request("POST", "/api/chat/rpc".into(), body, move |code, data| {
        send.send(api::decode(code, &data, true)).unwrap()
    });
    let result = receive
        .recv_timeout(Duration::from_secs(10))
        .unwrap()
        .unwrap();
    assert_eq!(result["type"], "image");
    assert_eq!(result["sizeBytes"], png.len());
    backend.shutdown();
}
#[test]
fn attachment_retry_reuses_saved_images_and_preserves_edits() {
    let mut s = State::new();
    preview::workspace(&mut s);
    let mut tx = Tx::default();
    s.act(
        Action::AttachImages(vec!["a.png".into(), "a.png".into(), "b.jpeg".into()]),
        &mut tx,
    );
    assert_eq!(s.model.images().len(), 2);
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.preview = false;
    s.model.connected = true;
    s.model.work.draft = TextEdit::default();
    s.act(Action::Send, &mut tx);
    let first = requests.try_recv().unwrap();
    assert!(matches!(&first.target,Target::Write(Write::Upload(u)) if u.path.ends_with("a.png")));
    s.reply(first.target, Ok(json!({"type":"image","id":"a"})), &mut tx);
    let second = requests.try_recv().unwrap();
    s.reply(second.target, Err("no space".into()), &mut tx);
    assert_eq!(s.model.images().len(), 2);
    assert!(requests.try_recv().is_err());
    s.act(Action::Send, &mut tx);
    let retry = requests.try_recv().unwrap();
    assert!(matches!(&retry.target,Target::Write(Write::Upload(u)) if u.path.ends_with("b.jpeg")));
    s.reply(retry.target, Ok(json!({"type":"image","id":"b"})), &mut tx);
    let dispatch = requests.try_recv().unwrap();
    let message = &dispatch.body["params"]["command"]["message"];
    assert_eq!(
        message["attachments"],
        json!([{"type":"image","id":"a"},{"type":"image","id":"b"}])
    );
    s.model.work.draft = TextEdit::new("next message");
    s.reply(dispatch.target, Ok(json!({})), &mut tx);
    assert!(s.model.images().is_empty());
    assert_eq!(s.model.work.draft.text, "next message");
}
#[test]
fn attachment_chips_are_scoped_to_the_current_chat() {
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(true, 1.));
    rt.update(|s, _| preview::attachments(s));
    rt.frame(0.);
    assert!(rt.find("remove-image-0").is_some());
    rt.click("remove-image-0");
    assert_eq!(rt.state.model.images().len(), 1);
    rt.update(|s, tx| s.act(Action::Select(Page::Chat("Route cache policy".into())), tx));
    assert!(rt.state.model.images().is_empty());
}
#[test]
fn peer_handoff_names_the_expected_source_and_rejects_changed_or_busy_agents() {
    let mut s = State::new();
    preview::peer_handoff(&mut s);
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let mut tx = Tx::default();
    s.act(Action::Submit, &mut tx);
    let req = requests.try_recv().unwrap();
    assert_eq!(
        req.body,
        json!({"op":"handoff","task":"Saved routes","args":{"from":"codex","cli":"claude"}})
    );
    s.act(Action::Show(Sheet::Closed), &mut tx);
    s.act(
        Action::Peer(
            "mac".into(),
            "routes".into(),
            remote::Op::Handoff(Agent::Codex),
        ),
        &mut tx,
    );
    s.act(Action::Submit, &mut tx);
    assert!(requests.try_recv().is_err());
}
#[test]
fn host_handoff_checks_source_and_does_not_change_the_host_selection() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let task = &mut s.model.library.tasks[0];
    task.id = "local".into();
    task.workspace = "/preview".into();
    task.worktree = "/preview/worktree".into();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let event = |from: &str, to: &str| json!({"op":"handoff","key":"k","task":"local","args":{"from":from,"cli":to}});
    s.incoming(event("claude", "codex"));
    assert_eq!(requests.try_recv().unwrap().body["ok"], false);
    s.incoming(event("codex", "claude"));
    let req = requests.try_recv().unwrap();
    assert_eq!(req.path, "/api/tasks/local/continue");
    assert!(s.model.requests.busy);
    let mut task = s.model.library.tasks[0].clone();
    task.cli = "claude".into();
    s.reply(req.target, Ok(json!({"task":task})), &mut Tx::default());
    assert_eq!(s.model.page, Page::Dashboard);
    assert_eq!(s.model.library.tasks[0].cli, "claude");
    assert_eq!(
        requests.try_recv().unwrap().path,
        "/api/tasks/local/handoff"
    );
    assert!(!s.model.requests.busy);
}

#[test]
fn manual_run_requires_saved_draft_and_same_preview_and_stops_by_key() {
    use automation::Command::*;
    let mut s = State::new();
    preview::automation(&mut s);
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let mut tx = Tx::default();
    let sample = json!({"kind":"pr","number":17,"label":"#17","projectId":"Atlas"});
    let run = || Action::Pipeline(Run("release".into(), sample.clone()));
    s.act(run(), &mut tx);
    assert!(requests.try_recv().is_err());
    s.model.automation.draft.as_mut().unwrap().samples = Some(json!([sample]));
    s.act(Action::Pipeline(Dry(0)), &mut tx);
    let req = requests.try_recv().unwrap();
    s.reply(req.target, Ok(json!({"status":"completed"})), &mut tx);
    s.act(
        Action::Pipeline(Run("release".into(), json!({"number":18}))),
        &mut tx,
    );
    assert!(requests.try_recv().is_err());
    let d = s.model.automation.draft.as_mut().unwrap();
    d.fields[0].edit = TextEdit::new("unsaved");
    s.act(run(), &mut tx);
    assert!(requests.try_recv().is_err());
    s.model.automation.draft.as_mut().unwrap().fields[0].edit = TextEdit::new("Release readiness");
    s.act(run(), &mut tx);
    let live = requests.try_recv().unwrap();
    assert_eq!(live.path, "/api/automations/release/run");
    assert_eq!(live.body, json!({"sample":sample}));
    s.reply(
        live.target,
        Ok(json!({"automationId":"release","status":"running","eventKey":"one"})),
        &mut tx,
    );
    assert!(
        requests
            .try_recv()
            .unwrap()
            .path
            .starts_with("/api/automations/runs")
    );
    s.act(
        Action::Pipeline(StopRun("release".into(), "old".into())),
        &mut tx,
    );
    assert!(requests.try_recv().is_err());
    s.act(
        Action::Pipeline(StopRun("release".into(), "one".into())),
        &mut tx,
    );
    let stop = requests.try_recv().unwrap();
    assert_eq!(stop.path, "/api/automations/release/stop");
    assert_eq!(stop.body, json!({"key":"one"}));
}

#[cfg(target_os = "macos")]
#[test]
fn browser_extension_requires_opt_in_and_preserves_state_on_failure() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    assert!(!s.model.prefs.block_ads);
    s.act(
        Action::Web(browser::Command::BlockAds(true)),
        &mut Tx::default(),
    );
    assert!(!s.model.prefs.block_ads && !s.model.browser.blocker_error.is_empty());
    s.blocker_result(true, Ok(()));
    assert!(s.model.prefs.block_ads);
    s.blocker_result(false, Err("still loaded"));
    assert!(s.model.prefs.block_ads);
    s.blocker_result(false, Ok(()));
    assert!(!s.model.prefs.block_ads);
}

#[test]
fn font_choices_are_independent_and_missing_fonts_fall_back() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let mut tx = Tx::default();
    let names = settings::code_fonts();
    #[cfg(target_os = "macos")]
    assert!(names.iter().any(|n| n == "Menlo"), "{names:?}");
    s.act(Action::FontFace(true, "System Mono".into()), &mut tx);
    s.act(Action::FontFace(false, "not installed".into()), &mut tx);
    assert_eq!(s.model.prefs.code_family(false), rune::Family::Mono);
    assert_eq!(s.model.prefs.code_family(true), rune::Family::SystemMono);
    assert!(s.model.prefs.thick());
    assert_eq!(s.model.prefs.strength(), 10);
    s.act(Action::TerminalStrength(255, true), &mut tx);
    s.act(Action::Thicker, &mut tx);
    assert_eq!(s.model.prefs.terminal_weight(), 400.);
    s.act(Action::Thicker, &mut tx);
    let dir = tempfile::tempdir().unwrap();
    s.model.prefs.save(dir.path()).unwrap();
    let prefs = settings::Preferences::load(dir.path()).unwrap();
    assert_eq!(prefs.terminal_weight(), 700.);
    assert_eq!(prefs.face(true), "System Mono");
    assert_eq!(prefs.face(false), "Default");
}
#[test]
fn workspace_pane_shells_keep_their_own_focus_and_do_not_replace_the_agent() {
    use browser::Command::*;
    for size in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(true, 1.));
        rt.update(|s, _| preview::workspace(s));
        rt.frame(0.);
        rt.frame(0.);
        assert_eq!(rt.state.model.narrow, size.0 < Model::MIN_THREE);
        rt.update(|s, tx| s.act(Action::Web(Shell), tx));
        rt.frame(0.1);
        let m = &rt.state.model;
        assert!(
            rt.find("pane-shell-1").is_some(),
            "size={size:?} hidden={} narrow={} web={:?} folder={} inspector={} shells={}",
            m.inspector_hidden(),
            m.narrow,
            m.web().map(|t| (t.id, t.shell)),
            m.folder(),
            rt.find("inspector").is_some(),
            rt.state.web_views.shells.len()
        );
        assert!(rt.native_views().is_empty());
        rt.update(|s, tx| {
            assert!(s.shells.is_empty());
            s.act(Action::Web(Shell), tx);
            assert_eq!(s.web_views.shells.len(), 2);
            assert!(s.terminal_for(Some(1)).is_none());
            assert!(s.terminal_for(Some(2)).is_some());
            s.act(Action::Web(Visit("https://example.org".into())), tx);
            assert!(s.model.web().unwrap().url.is_empty());
            s.act(Action::Web(EndShell(1)), tx);
            assert_eq!(s.web_views.shells.len(), 2);
            s.act(Action::Web(EndShell(2)), tx);
            assert_eq!(s.web_views.shells.len(), 1);
            assert!(s.terminal_for(Some(1)).is_some());
            s.act(Action::Web(New), tx);
            s.act(Action::Web(Shell), tx);
            assert_eq!(s.model.tabs().unwrap().list.len(), 2);
            s.act(Action::Select(Page::Dashboard), tx);
            assert!(s.terminal_for(Some(3)).is_none());
        })
    }
}
#[test]
fn pane_shell_pty_input_does_not_reach_another_tab() {
    use browser::Command::*;
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(true, 1.));
    rt.update(|s, _| preview::pane_terminal(s));
    rt.frame(0.);
    rt.update(|s, tx| s.act(Action::Web(Shell), tx));
    rt.frame(0.);
    let mut tx = Tx::default();
    let s = &mut rt.state;
    let (send, rx) = mpsc::channel();
    for id in [1, 2] {
        let wake = send.clone();
        s.web_views.shells.insert(
            id,
            session::Terminal::spawn(
                portable_pty::CommandBuilder::new("/bin/cat"),
                std::sync::Arc::new(move || {
                    let _ = wake.send(());
                }),
                None,
            ),
        );
    }
    rt.click("pane-shell-2");
    rt.frame(0.);
    rt.paste("second tab only\r");
    rt.frame(0.);
    let s = &mut rt.state;
    for _ in 0..10 {
        rx.recv_timeout(Duration::from_secs(5)).unwrap();
        s.poll(0., &mut tx);
        if s.web_views.shells[&2]
            .parser
            .screen()
            .contents()
            .contains("second tab only")
        {
            break;
        }
    }
    assert!(
        s.web_views.shells[&2]
            .parser
            .screen()
            .contents()
            .contains("second tab only")
    );
    assert!(
        !s.web_views.shells[&1]
            .parser
            .screen()
            .contents()
            .contains("second tab only")
    );
    for (_, shell) in s.web_views.shells.drain() {
        shell.shutdown().unwrap().join().unwrap()
    }
}

fn pump_backend(
    s: &mut State,
    backend: &cascade_backend::ffi::CascadeBackend,
    requests: &mpsc::Receiver<api::Request>,
) {
    let mut tx = Tx::default();

    for _ in 0..20 {
        let Ok(req) = requests.try_recv() else { return };
        let (send, receive) = mpsc::channel();
        let rpc = req.path == "/api/chat/rpc";
        let bytes = if req.body.is_null() {
            vec![]
        } else {
            req.body.to_string().into_bytes()
        };
        backend.request(req.method, req.path, bytes, move |code, data| {
            send.send(api::decode(code, &data, rpc)).unwrap()
        });
        s.reply(
            req.target,
            receive.recv_timeout(Duration::from_secs(10)).unwrap(),
            &mut tx,
        );
    }
    panic!("unbounded requests")
}
#[test]
fn grouped_save_respects_an_external_edit_in_a_checkout() {
    let dir = tempfile::tempdir().unwrap();
    let repo = dir.path().join("work");
    assert!(
        std::process::Command::new("git")
            .args(["init", "-q"])
            .arg(&repo)
            .status()
            .unwrap()
            .success()
    );
    let backend = cascade_backend::ffi::CascadeBackend::open(dir.path().join("data")).unwrap();
    let (client, requests) = api::test_client();
    let mut s = State::new();
    s.api = Some(client);
    s.model
        .library
        .chats
        .push(json!({"id":"local","workingDirectory":repo}));
    s.model.page = Page::Chat("local".into());
    let mut tx = Tx::default();
    for name in ["one.rs", "two.rs", "three.rs"] {
        std::fs::write(repo.join(name), "original").unwrap();
        s.act(Action::File(name.into()), &mut tx);
        pump_backend(&mut s, &backend, &requests);
        assert_eq!(
            s.model.work.doc.buffer.as_ref().unwrap().saved(),
            "original",
            "{}",
            s.model.error
        );
        s.model.work.doc.replace_text(&format!("edited {name}"));
    }
    std::fs::write(repo.join("two.rs"), "external change").unwrap();
    s.act(Action::Show(Sheet::Documents), &mut tx);
    s.act(Action::Document(documents::Command::SaveAll), &mut tx);
    pump_backend(&mut s, &backend, &requests);
    assert!(
        s.model.error.contains("changed on disk"),
        "{}",
        s.model.error
    );
    assert_eq!(s.model.form.sheet, Sheet::Documents);
    for (name, on_disk, dirty) in [
        ("one.rs", "edited one.rs", false),
        ("two.rs", "external change", true),
        ("three.rs", "original", true),
    ] {
        assert_eq!(std::fs::read_to_string(repo.join(name)).unwrap(), on_disk);
        assert_eq!(s.model.work.modified(name), dirty);
    }
    assert_eq!(s.model.work.edits["two.rs"].text(), "edited two.rs");
    assert_eq!(s.model.work.doc.text(), "edited three.rs");
    backend.shutdown();
}

#[test]
fn integration_status_and_fixes_follow_the_current_project_snapshot() {
    let mut s = State::new();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let mut tx = Tx::default();
    s.act(Action::Preferences(Section::Integrations), &mut tx);
    let reads: Vec<_> = requests.try_iter().collect();
    assert_eq!(reads.len(), 3);
    let status = reads
        .into_iter()
        .find(|r| r.path == "/api/automations/settings")
        .unwrap();
    assert_eq!(status.method, "GET");
    let project =
        json!({"forwardWebhooks":true,"projects":[{"repo":"atlas/maps","state":"hookExists"}]});
    s.reply(status.target, Ok(project.clone()), &mut tx);
    let fix = Action::Manage(settings::Operation::FixForwarder("atlas/maps".into()));
    s.model.settings.forwarders["projects"][0]["state"] = json!("running");
    s.act(fix.clone(), &mut tx);
    assert!(requests.try_recv().is_err());
    s.model.settings.forwarders = project;
    s.act(fix, &mut tx);
    let req = requests.try_recv().unwrap();
    assert_eq!(
        (req.method, req.path.as_str()),
        ("POST", "/api/forwarders/fix")
    );
    assert_eq!(req.body, json!({"repo":"atlas/maps"}));
    s.reply(req.target, Ok(json!({})), &mut tx);
    assert!(s.model.settings.forwarders.is_null());
    assert_eq!(
        requests.try_recv().unwrap().path,
        "/api/automations/settings"
    );
    assert!(settings::tool("untrusted").is_none());
    assert_eq!(
        settings::tool("gh").unwrap().command(true).unwrap().1,
        "gh auth login"
    );
    assert!(settings::tool("codexAcp").unwrap().command(true).is_none());
}

#[test]
fn pane_chat_focus_is_local_at_compact_and_wide_sizes() {
    for width in [760., 910., 1360.] {
        let mut rt = app().headless_runtime((width, 480.), rune::Env::new(true, 1.));
        rt.update(|s, _| preview::pane_thread(s));
        rt.frame(0.);
        rt.frame(0.);
        assert!(rt.find("pane-transcript").is_some());
        assert!(rt.find("pane-composer").is_some());
        assert!(rt.native_views().is_empty());
        rt.click("pane-draft");
        rt.frame(0.);
        rt.paste("pane only");
        rt.frame(0.);
        assert_eq!(rt.state.model.pane_chat().unwrap().text.text, "pane only");
        assert!(rt.state.model.work.draft.text.is_empty());
        if width >= 910. {
            rt.click("draft");
            rt.frame(0.);
            rt.paste("main only");
            rt.frame(0.);
            assert_eq!(rt.state.model.work.draft.text, "main only");
            assert_eq!(rt.state.model.pane_chat().unwrap().text.text, "pane only");
        }
    }
}
#[test]
fn pane_chat_creation_checks_the_source_and_preserves_later_edits() {
    use pane::Command::Send;
    for change in ["source", "prompt", "after"] {
        let mut s = State::new();
        preview::pane_chat(&mut s);
        let mut tx = Tx::default();
        let (client, requests) = api::test_client();
        s.api = Some(client);
        s.model.library.tasks[0].session_id = "session".into();
        let d = s.model.pane_chat_mut().unwrap();
        let id = d.id.clone();
        d.text = TextEdit::new("initial");
        s.act(Action::Pane(1, Send), &mut tx);
        let source = requests.try_recv().unwrap();
        assert_eq!(source.body["method"], "chat.sessionKnowledge");
        assert_eq!(source.body["params"]["conversationId"], "session");
        if change == "source" {
            s.model.library.tasks[0].session_id = "other".into();
        }
        s.reply(
            source.target,
            Ok(json!({"conversationId":"verified"})),
            &mut tx,
        );
        if change == "source" {
            assert!(requests.try_recv().is_err());
            assert!(s.model.error.contains("session changed"));
            continue;
        }
        let create = requests.try_recv().unwrap();
        let command = &create.body["params"]["command"];
        assert_eq!(command["type"], "thread.create");
        assert_eq!(command["threadId"], id);
        assert_eq!(command["worktreePath"], s.model.folder());
        assert_eq!(command["workingDirectory"], s.model.folder());
        assert_eq!(command["knowledgeSource"]["conversationId"], "verified");
        if change == "prompt" {
            s.model.pane_chat_mut().unwrap().text = TextEdit::new("new");
        }
        s.reply(create.target, Ok(json!({})), &mut tx);
        let send = requests
            .try_iter()
            .find(|r| r.body["params"]["command"]["type"] == "thread.turn.start");
        if change == "after" {
            let send = send.unwrap();
            assert_eq!(send.body["params"]["command"]["threadId"], id);
            assert_eq!(send.body["params"]["command"]["message"]["text"], "initial");
            s.model.pane_chat_mut().unwrap().text = TextEdit::new("new");
            s.reply(send.target, Ok(json!({})), &mut tx);
        } else {
            assert!(send.is_none());
        }
        assert_eq!(s.model.pane_chat().unwrap().text.text, "new");
        assert_eq!(s.pane.thread.as_deref(), Some(id.as_str()));
    }
}
#[test]
fn pane_chat_switch_retires_stale_reads_and_close_preserves_drafts() {
    use browser::Command::{Close, NewChat};
    use pane::Command::Open;
    let mut s = State::new();
    preview::pane_chat(&mut s);
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let mut tx = Tx::default();
    s.model
        .library
        .chats
        .push(json!({"id":"other","worktreePath":"/other"}));
    assert_eq!(s.model.available_chats().len(), 2);
    s.act(Action::Pane(1, Open("tests".into())), &mut tx);
    let old = requests.try_recv().unwrap();
    assert_eq!(old.body["params"]["threadId"], "tests");
    s.act(Action::Web(NewChat), &mut tx);
    assert!(s.pane.thread.is_none());
    assert_eq!(s.model.available_chats().len(), 1);
    s.act(Action::Pane(2, Open("state".into())), &mut tx);
    assert!(s.model.available_chats().is_empty());
    assert!(!s.reply(old.target, Ok(json!({"thread":{"id":"tests"}})), &mut tx));
    assert_eq!(s.pane.thread.as_deref(), Some("state"));
    s.model.pane_chat_mut().unwrap().text = TextEdit::new("resume");
    s.act(Action::Web(Close), &mut tx);
    s.act(Action::Web(NewChat), &mut tx);
    s.act(Action::Pane(3, Open("state".into())), &mut tx);
    assert_eq!(s.model.pane_chat().unwrap().text.text, "resume");
    assert!(
        requests
            .try_iter()
            .all(|r| r.body["method"] != "orchestration.dispatchCommand")
    );
}

#[test]
fn pane_questions_send_values_and_custom_answers_to_the_asking_thread() {
    let mut rt = app().headless_runtime((910., 480.), rune::Env::new(true, 1.));
    rt.update(|s, _| preview::pane_question(s));
    let (client, requests) = api::test_client();
    rt.state.api = Some(client);
    rt.frame(0.);
    rt.frame(0.);
    assert!(rt.find("pane-composer").is_none());
    rt.click("pane-answer");
    rt.frame(0.);
    assert!(requests.try_recv().is_err());
    for label in ["pane-option-0-0", "pane-option-0-1", "pane-other-scope-0"] {
        rt.click(label);
        rt.frame(0.);
    }
    rt.paste("leap day");
    rt.frame(0.);
    rt.click("pane-answer");
    rt.frame(0.);
    let request = requests.try_recv().unwrap();
    let command = &request.body["params"]["command"];
    assert_eq!(command["type"], "thread.user-input.respond");
    assert_eq!(command["threadId"], "tests");
    assert_eq!(command["requestId"], "scope");
    assert_eq!(command["lifecycleGeneration"], "first");
    assert_eq!(
        command["answers"],
        json!({"tests":["00:00","dst"],"extra":"leap day"})
    );
}
#[test]
fn chat_requests_recheck_generation_truncation_and_settlement() {
    use chat_request::{Reply, Request};
    let mut s = State::new();
    preview::workspace(&mut s);
    let id = field(s.model.thread().unwrap(), "id").to_owned();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let mut tx = Tx::default();
    let ask = |g: &str, cut: bool| json!({"kind":"approval.requested","payload":{"requestId":"r","lifecycleGeneration":g,"truncated":cut,"requestKind":"file-read","sessionApprovalAvailable":true}});
    let mut thread = json!({"id":id,"activities":[ask("1",true)]});
    Request::refresh(&mut s.model.work.approval, &thread);
    let stale = s.model.work.approval.as_ref().unwrap().key.clone();
    s.act(
        Action::ChatReply(false, stale.clone(), Reply::Submit("allow")),
        &mut tx,
    );
    assert!(requests.try_recv().is_err());
    thread["activities"] = json!([ask("1",true),ask("2",false),{"kind":"approval.resolved","payload":{"requestId":"r","lifecycleGeneration":"1"}}]);
    Request::refresh(&mut s.model.work.approval, &thread);
    s.act(
        Action::ChatReply(false, stale, Reply::Submit("allow")),
        &mut tx,
    );
    assert!(requests.try_recv().is_err());
    let key = s.model.work.approval.as_ref().unwrap().key.clone();
    s.act(
        Action::ChatReply(false, key.clone(), Reply::Submit("allow-lasting")),
        &mut tx,
    );
    let req = requests.try_recv().unwrap();
    let cmd = &req.body["params"]["command"];
    assert_eq!(cmd["threadId"], id);
    assert_eq!(cmd["decision"], "acceptForSession");
    assert_eq!(cmd["lifecycleGeneration"], "2");
    s.reply(req.target, Ok(json!({})), &mut tx);
    Request::refresh(&mut s.model.work.approval, &thread);
    assert!(s.model.work.approval.as_ref().unwrap().submitted);
    thread["activities"].as_array_mut().unwrap().push(json!({"kind":"provider.approval.respond.failed","payload":{"requestId":"r","settlementStatus":"retryable"}}));
    Request::refresh(&mut s.model.work.approval, &thread);
    assert!(!s.model.work.approval.as_ref().unwrap().submitted);
    thread["pendingInteractions"] = json!([{"requestId":"r","status":"settled"}]);
    Request::refresh(&mut s.model.work.approval, &thread);
    assert!(s.model.work.approval.is_none());
}

#[test]
fn restored_chat_tabs_store_only_identity_and_require_the_matching_worktree() {
    let mut s = State::new();
    preview::pane_chat(&mut s);
    s.act(
        Action::Pane(1, pane::Command::Open("state".into())),
        &mut Tx::default(),
    );
    let m = &mut s.model;
    m.pane_chat_mut().unwrap().text = TextEdit::new("draft secret");
    m.browse(browser::Command::NewChat);
    m.browse(browser::Command::Select(1));
    let dir = tempfile::tempdir().unwrap();
    m.browser.save(dir.path(), true).unwrap();
    let stored = std::fs::read_to_string(dir.path().join("rune-tabs.json")).unwrap();
    assert_eq!(
        serde_json::from_str::<Value>(&stored).unwrap(),
        json!([{"task":true,"key":"Saved routes","thread":"state","selected":true}])
    );
    m.browser = browser::Browser::default();
    m.browser.restore(dir.path()).unwrap();
    let path = std::mem::replace(&mut m.library.tasks[0].worktree, "/other".into());
    m.refresh_chat_tabs();
    assert!(m.pane_shell().is_none());
    assert_eq!(m.web().unwrap().label(), "Chat");
    m.library.tasks[0].worktree = path;
    m.refresh_chat_tabs();
    assert_eq!(m.pane_shell().unwrap()["id"], "state");
    assert_eq!(m.web().unwrap().label(), "Saved route state");
    assert_eq!(m.pane_chat().unwrap().agent, Agent::Claude);
    assert!(m.pane_chat().unwrap().text.text.is_empty());
}

#[test]
fn chat_cards_receive_mixed_drops_and_limit_growing_messages() {
    for side in [false, true] {
        let mut rt = app().headless_runtime((1000., 480.), rune::Env::new(true, 1.));
        rt.update(|s, _| {
            if side {
                preview::pane_thread(s)
            } else {
                preview::workspace(s)
            }
        });
        rt.frame(0.);
        rt.frame(0.);
        let field = if side { "pane-draft" } else { "draft" };
        let point = rt.find(field).unwrap();
        rt.drop_files(
            vec!["/tmp/shot.PNG".into(), "/tmp/file name.rs".into()],
            Some(point),
        );
        rt.frame(0.);
        let m = &rt.state.model;
        let (draft, key) = if side {
            assert!(m.work.draft.text.is_empty());
            (&m.pane_chat().unwrap().text, Page::Chat("tests".into()))
        } else {
            (&m.work.draft, m.page.clone())
        };
        assert_eq!(draft.text.trim(), r#"@"/tmp/file name.rs""#);
        assert_eq!(m.images[&key].len(), 1);
        rt.click(field);
        rt.frame(0.);
        rt.paste("wrap me\n".repeat(25));
        for _ in 0..60 {
            rt.frame(0.016);
        }
        let submit = rt.find(if side { "pane-submit" } else { "send" }).unwrap();
        assert!(submit.1 < 480.);
        assert!(rt.find(field).unwrap().1 < point.1);
    }
}

#[test]
fn sidebar_live_previews_use_one_foreground_batch_for_current_turns() {
    let mut s = State::new();
    preview::previews(&mut s);
    s.model.connected = true;
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let lib = &mut s.model.library;
    lib.tasks[0].worktree = "/tmp/routes".into();
    lib.tasks[1].worktree = "/tmp/maps".into();
    lib.chats
        .push(json!({"id":"side","worktreePath":"/tmp/routes"}));
    let key = Page::Task("Saved routes".into());
    let a = lib.activity.get_mut(&key).unwrap();
    let now = sidebar::now() + 10;
    a.begin_turn(now);
    assert_eq!(a.preview(true), "");
    a.message("started", now - 2);
    assert_eq!(a.preview(true), "started");
    a.set(sidebar::Status::Waiting, now + 1);
    a.ask(&session::prompt::summary(
        &json!({"prompt":{"questions":[{"question":"Which tests?\nextra"}]}}),
    ));
    assert_eq!(a.preview(true), "Which tests?");
    a.set(sidebar::Status::Working, now + 4);
    assert_eq!(a.preview(true), "started");
    for id in ["side", "Quiet hours for alerts"] {
        lib.activity
            .entry(Page::Chat(id.into()))
            .or_default()
            .begin_turn(now);
    }
    s.model.hide_sidebar = true;
    s.schedule_latest(&mut tx);
    assert!(s.working_due.is_none());
    s.model.hide_sidebar = false;
    s.schedule_latest(&mut tx);
    let due = s.working_due.unwrap();
    s.poll(due - 0.01, &mut tx);
    assert!(requests.try_recv().is_err());
    s.poll(due, &mut tx);
    let request = requests.try_recv().unwrap();
    assert_eq!(request.path, "/api/latest");
    assert_eq!(request.body["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(request.body["sessions"][0]["id"], "Saved routes");
    assert_eq!(request.body["chats"], json!(["Quiet hours for alerts"]));
    s.poll(due + 4., &mut tx);
    assert!(requests.try_recv().is_err());
    s.reply(request.target,Ok(json!({"latest":[{"kind":"session","id":"Saved routes","text":"Running tests","at":chrono::DateTime::from_timestamp(now+5,0).unwrap().to_rfc3339()}]})),&mut tx);
    assert_eq!(
        s.model.library.activity[&key].preview(true),
        "Running tests"
    );
    s.focused = false;
    s.schedule_latest(&mut tx);
    s.poll(due + 8., &mut tx);
    assert!(s.working_due.is_none());
    assert!(requests.try_recv().is_err());
    s.focused = true;
    s.model.prefs.sidebar.two_lines = false;
    s.schedule_latest(&mut tx);
    assert!(s.working_due.is_none());
}

#[test]
fn sidebar_pins_ignore_filters_keep_children_unique_and_restore_order() {
    use sidebar::{Pin, Sort};
    let mut s = State::new();
    preview::pinned(&mut s);
    let m = &mut s.model;
    let task = Pin::row(&Page::Task("Webhook signatures".into())).unwrap();
    m.reduce(Action::TogglePin(task.clone()));
    let rows = |m: &Model| {
        sidebar::listing(m, sidebar::now())
            .into_iter()
            .flat_map(|g| g.rows)
            .map(|r| r.title)
            .collect::<Vec<_>>()
    };
    let expected = [
        "Saved routes",
        "Retry failed deliveries",
        "Quiet hours for alerts",
        "Webhook signatures",
    ];
    let all = rows(m);
    assert_eq!(all[..4], expected);
    assert_eq!(all.len(), 10);
    assert_eq!(
        sidebar::listing(m, sidebar::now())[0].rows[0].subtitle,
        "Atlas"
    );
    m.prefs.sidebar.only.insert("Orbit".into());
    m.prefs.sidebar.flat_projects = true;
    m.prefs.sidebar.sort = Sort::Active;
    assert_eq!(rows(m)[..4], expected);
    m.prefs.sidebar.folded.insert("tasks".into());
    assert_eq!(rows(m), expected);
    m.prefs.sidebar.agent = Some(Agent::Codex);
    assert_eq!(
        rows(m),
        [
            "Saved routes",
            "Quiet hours for alerts",
            "Webhook signatures"
        ]
    );
    m.reduce(Action::MovePin(
        task.clone(),
        m.prefs.sidebar.pinned[0].clone(),
    ));
    assert_eq!(rows(m)[0], "Webhook signatures");
    assert_eq!(sidebar::shortcut_ids(m)[0], "Webhook signatures");
    let dir = tempfile::tempdir().unwrap();
    m.prefs.save(dir.path()).unwrap();
    assert_eq!(
        settings::Preferences::load(dir.path())
            .unwrap()
            .sidebar
            .pinned,
        m.prefs.sidebar.pinned
    );
    m.reduce(Action::TogglePin(task.clone()));
    m.reduce(Action::TogglePin(task.clone()));
    assert_eq!(m.prefs.sidebar.pinned.last(), Some(&task));
    m.reduce(Action::Fold("pinned".into()));
    m.reduce(Action::Select(Page::Task("Saved routes".into())));
    assert!(m.prefs.sidebar.folded.contains("tasks"));
    assert!(!m.prefs.sidebar.folded.contains("pinned"));
}
#[test]
fn sidebar_remote_pins_are_local_to_one_mac_and_pruned_only_after_unpairing() {
    use sidebar::Pin;
    let mut s = State::new();
    preview::paired(&mut s);
    let m = &mut s.model;
    let local = Pin::project(None, "Atlas");
    let project = Pin::project(Some("mac"), "Atlas");
    let session = Pin::row(&Page::RemoteTask("mac".into(), "Saved routes".into())).unwrap();
    let chat = Pin::row(&Page::RemoteChat("mac".into(), "routing".into())).unwrap();
    for pin in [&session, &project, &chat, &local] {
        m.reduce(Action::TogglePin(pin.clone()));
    }
    assert!(!m.prefs.sidebar.move_pin(&project, &local));
    let groups = sidebar::peer_rows(m, "mac", &m.macs["mac"].library, sidebar::now());
    assert_eq!(groups.len(), 3);
    assert_eq!(groups[0].pin.as_ref(), Some(&session));
    assert_eq!(groups[1].rows.len(), 1);
    assert_eq!(groups[2].pin.as_ref(), Some(&chat));
    assert_eq!(sidebar::listing(m, sidebar::now())[0].rows.len(), 2);
    s.peers_received(json!([{"id":"mac","reach":"offline"}]), &mut Tx::default());
    assert_eq!(s.model.prefs.sidebar.pinned.len(), 4);
    s.peers_received(json!([]), &mut Tx::default());
    assert_eq!(s.model.prefs.sidebar.pinned, [local]);
}

#[test]
fn sidebar_pin_menu_collapse_and_cross_kind_drag_work_in_active_first() {
    let mut rt = app().headless_runtime((1000., 800.), rune::Env::new(false, 1.));
    rt.update(|s, _| {
        preview::dashboard(s);
        s.model.prefs.sidebar.sort = sidebar::Sort::Active;
    });
    let task = r#"nav-Task("Saved routes")"#;
    for key in [
        task,
        "group-Beacon",
        r#"nav-Chat("Quiet hours for alerts")"#,
    ] {
        rt.frame(0.3);
        let (x, y) = rt.find(key).unwrap();
        rt.secondary_down(x, y);
        rt.secondary_up(x, y);
        rt.frame(0.);
        rt.resolve_popup(Some("pin")).unwrap();
        rt.frame(0.3);
    }
    assert_eq!(rt.state.model.prefs.sidebar.pinned.len(), 3);
    let (x, y) = rt.find("group-Beacon").unwrap();
    let (xx, yy) = rt.find(task).unwrap();
    rt.pointer_move(x, y);
    rt.pointer_down(x, y);
    rt.pointer_move(x + 10., y);
    rt.frame(0.1);
    rt.pointer_move(xx, yy);
    rt.frame(0.1);
    rt.pointer_up(xx, yy);
    rt.frame(0.3);
    assert_eq!(rt.state.model.prefs.sidebar.pinned[0].id, "Beacon");
    rt.click("group-pinned");
    rt.frame(0.4);
    rt.frame(0.4);
    assert!(rt.find(task).is_none());
    assert!(rt.find("group-Beacon").is_none());
    assert!(rt.find("group-tasks").is_some());
    assert_eq!(rt.state.model.page, Page::Dashboard);
}

#[test]
fn themes_persist_separately_and_only_accept_matching_appearances() {
    use themes::Surface::*;
    let mut m = Model::new();
    let name = |m: &Model| Editor.selected(&m.prefs, true);
    assert_eq!(Editor.names(true).count(), 17);
    assert_eq!(Editor.names(false).count(), 11);
    assert_eq!(Terminal.names(true).count(), 485);
    assert_eq!(
        m.prefs.terminal_colors(true).background(),
        rune::Color::srgb(0x212121)
    );
    assert_eq!(
        m.prefs.terminal_colors(false).cursor(),
        rune::Color::srgb(0x007acc)
    );
    m.reduce(Action::PickTheme(Editor, true, "Dracula".into()));
    m.reduce(Action::PickTheme(Editor, false, "Xcode Light".into()));
    m.reduce(Action::PickTheme(Editor, true, "Xcode Light".into()));
    assert_eq!(name(&m), "Dracula");
    assert_eq!(
        m.prefs.code_colors(true).background(),
        rune::Color::srgb(0x282a36)
    );
    assert_eq!(
        m.prefs.code_colors(false).selection(),
        rune::Color::srgb(0xb2d7ff)
    );
    for n in Terminal.names(true) {
        m.reduce(Action::PickTheme(Terminal, true, n.into()));
        assert_eq!(Terminal.selected(&m.prefs, true), n)
    }
    m.reduce(Action::PickTheme(Terminal, false, "Alabaster".into()));
    let tmp = tempfile::tempdir().unwrap();
    m.prefs.save(tmp.path()).unwrap();
    assert_eq!(settings::Preferences::load(tmp.path()).unwrap(), m.prefs);
    m.reduce(Action::PickTheme(Editor, true, String::new()));
    assert_eq!(name(&m), "");
    assert_eq!(Editor.selected(&m.prefs, false), "Xcode Light");
    let src = "fn greet() { let n = 42; }";
    let color = m
        .prefs
        .code_colors(false)
        .syntax(&rune_kit::Kit::neutral(false));
    let spans = rune_kit::syntax::Highlighter::builtin().shared_spans(Some("rust"), src, &color, 0);
    assert!(!spans.is_empty());
}

#[test]
fn settings_previews_and_lower_controls_work_at_both_sizes() {
    for (w, h, scale) in [(760., 480., 1.), (1000., 680., 2.)] {
        let mut rt = app().headless_runtime((w, h), rune::Env::new(false, scale));
        rt.update(|s, _| file_icons::preview(s));
        rt.frame(0.);
        let before = rt.state.model.prefs.clone();
        rt.click("preview-dark");
        rt.frame(0.);
        assert_eq!(rt.state.model.settings.preview_dark, Some(true));
        assert_eq!(rt.state.model.prefs, before);
        rt.update(|_, tx| tx.scroll_to_bottom_instant("preferences-Editor"));
        rt.frame(0.);
        rt.click("settings-file-icon-link");
        rt.frame(0.);
        rt.paste("https://open-vsx.org/extension/PKief/material-icon-theme");
        rt.frame(0.);
        assert!(
            rt.state
                .model
                .icons
                .link
                .text
                .ends_with("material-icon-theme")
        );
        rt.click("settings-terminal");
        rt.frame(0.);
        assert_eq!(rt.state.model.settings.preview_dark, None);
        rt.click("preview-dark");
        rt.frame(0.);
        assert_eq!(rt.state.model.settings.preview_dark, Some(true));
        rt.update(|_, tx| tx.scroll_to_bottom_instant("preferences-Terminal"));
        rt.frame(0.);
        rt.click("settings-terminal-keybind-add");
        rt.frame(0.);
        rt.frame(0.);
        assert_eq!(rt.state.model.settings.bindings.entries.len(), 3);
        rt.paste("shift+up=text:hello");
        rt.frame(0.);
        assert_eq!(
            rt.state.model.settings.bindings.entries[2].1.text,
            "shift+up=text:hello"
        );
        assert_eq!(rt.state.model.prefs, before);
        rt.key(rune::Key::Enter.into());
        rt.frame(0.);
        assert_ne!(rt.state.model.prefs, before);
        rt.click("reset-terminal-keybinds");
        rt.frame(0.);
        assert_eq!(rt.state.model.prefs, before);
    }
}

#[test]
fn terminal_and_editor_theme_popups_apply_to_the_target_surface() {
    for (width, height) in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime((width, height), rune::Env::new(true, 1.));
        rt.update(|s, _| preview::dashboard(s));
        rt.frame(0.);
        rt.click("account");
        rt.frame(0.2);
        rt.click("account-settings");
        rt.frame(0.);
        for (section, key, id, name) in [
            (
                "settings-terminal",
                "preferences-Terminal",
                "settings-terminal-theme-light",
                "Ayu Light",
            ),
            (
                "settings-editor",
                "preferences-Editor",
                "settings-editor-theme-dark",
                "Tokyo Night",
            ),
        ] {
            rt.click(section);
            rt.frame(0.);
            rt.update(|_, tx| tx.scroll_center_in_instant(key, id));
            rt.frame(0.);
            rt.click(id);
            rt.frame(0.);
            rt.resolve_popup(Some(name)).unwrap();
            rt.frame(0.);
        }
        let p = &rt.state.model.prefs;
        assert_eq!(p.editor_theme.dark, "Tokyo Night");
        assert_eq!(p.terminal_theme.light, "Ayu Light");
        assert!(p.editor_theme.light.is_empty() && p.terminal_theme.dark.is_empty());
    }
}

#[test]
fn switching_same_size_terminals_updates_each_grid_and_keeps_content_separate() {
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 2.));
    let tasks = [
        "Saved routes",
        "Offline map downloads",
        "Webhook signatures",
        "Retry failed deliveries",
        "Search by team",
        "Export usage reports",
    ];
    rt.update(|s, _| {
        preview::dashboard(s);
        s.model.prefs.sidebar.two_lines = true;
        for task in &mut s.model.library.tasks {
            task.worktree = "/preview/checkout".into();
        }
        for (i, id) in tasks.iter().enumerate() {
            let body = format!("unique-{i} {} end-{i}\r\n> ", "0123456789".repeat(9));
            s.shells.insert(
                Page::Task((*id).into()),
                session::Terminal::fixture(body.as_bytes()),
            );
        }
    });
    for (width, height, scale) in [
        (1000., 680., 2.),
        (760., 480., 1.),
        (1360., 780., 2.),
        (1000., 680., 2.),
    ] {
        rt.set_viewport((width, height), scale);
        rt.frame(0.016);
        rt.frame(0.016);
        let mut sizes = vec![];
        for (i, id) in tasks.iter().enumerate() {
            let page = Page::Task((*id).into());
            rt.update(|s, tx| {
                s.act(Action::Select(page.clone()), tx);
                s.model.work.hidden = width < Model::MIN_THREE;
                s.act(Action::Terminal(true), tx);
            });
            for _ in 0..2 {
                rt.frame(0.016);
                let nodes = rt.elements();
                let grids: Vec<_> = nodes.iter().filter(|e| e.role == "terminal").collect();
                assert_eq!(grids.len(), 1, "old terminal still drawing");
                let marks: Vec<_> = nodes
                    .iter()
                    .filter_map(|e| e.text.as_deref())
                    .filter(|t| t.starts_with("unique-"))
                    .collect();
                assert_eq!(marks.len(), 1, "{marks:?}");
                assert!(marks[0].starts_with(&format!("unique-{i}")), "{marks:?}");
                let lines: Vec<_> = nodes
                    .iter()
                    .filter(|e| e.path.starts_with(&grids[0].path) && e.text.is_some())
                    .collect();
                assert!(lines.len() >= 2);
                for pair in lines.windows(2) {
                    assert!(
                        pair[0].rect[1] + pair[0].rect[3] <= pair[1].rect[1] + 0.01,
                        "row overlap at {width}, {:?} {:?}",
                        pair[0].rect,
                        pair[1].rect
                    )
                }
            }
            let screen = rt.state.shells[&page].parser.screen();
            sizes.push(screen.size());
        }
        assert!(
            sizes[0].1 != 96 && sizes.iter().all(|s| s == &sizes[0]),
            "{sizes:?}"
        );
    }
    for (i, id) in tasks.iter().enumerate() {
        let screen = rt.state.shells[&Page::Task((*id).into())].parser.screen();
        let content = screen.contents();
        assert_eq!(
            content,
            format!("unique-{i} {} end-{i}\n> ", "0123456789".repeat(9))
        );
    }
}

#[test]
fn integration_controls_and_setup_preserve_draft_and_protect_jira_token() {
    for (width, height) in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime((width, height), rune::Env::new(true, 1.));
        rt.update(|s, _| {
            preview::dashboard(s);
            s.model.settings.tools["claude"]["present"] = json!(false);
            s.model
                .settings
                .draft
                .receive(&json!({"jira_api_token":"fixture-secret"}));
            s.model.settings.draft.site = TextEdit::new("https://test.example");
        });
        rt.frame(0.);
        for key in [
            "account",
            "account-settings",
            "settings-integrations",
            "cli-show-welcome",
        ] {
            rt.click(key);
            rt.frame(0.);
        }
        assert_eq!(rt.state.model.form.sheet, Sheet::Welcome);
        for key in ["welcome-next", "welcome-next"] {
            rt.click(key);
            rt.frame(0.);
        }
        assert_eq!(rt.state.model.form.setup_page, 2);
        assert!(rt.find("hook-toggle-claude").is_some());
        assert!(rt.find("statusline-toggle").is_none());
        rt.click("welcome-skip");
        rt.frame(0.);
        assert!(rt.state.model.in_settings(Section::Integrations));
        for id in [
            "install-claude",
            "hook-toggle-claude",
            "hook-toggle-codex",
            "statusline-toggle",
            "settings-codex-yolo",
            "settings-claudeAcp",
            "settings-codexAcp",
            "settings-jira-reveal",
        ] {
            rt.update(|_, tx| tx.scroll_center_in_instant("preferences-Integrations", id));
            rt.frame(0.);
            let nodes = rt.elements();
            let hits: Vec<_> = nodes
                .iter()
                .filter(|n| n.key.as_deref() == Some(id))
                .collect();
            assert_eq!(hits.len(), 1, "{id}");
            let [x, y, w, h] = hits[0].rect;
            assert!(
                x >= 0. && y >= 0. && x + w <= width && y + h <= height,
                "{id} {:?}",
                hits[0].rect
            );
            if id == "settings-codex-yolo" {
                assert!(!rt.state.model.prefs.codex_yolo);
                for (pick, enabled) in [("cancel", false), ("enable", true)] {
                    rt.click(id);
                    rt.frame(0.);
                    rt.resolve_popup(Some(pick)).unwrap();
                    rt.frame(0.);
                    assert_eq!(rt.state.model.prefs.codex_yolo, enabled);
                }
                rt.click(id);
                rt.frame(0.);
                assert!(!rt.state.model.prefs.codex_yolo);
            }
        }
        rt.click("settings-jira-reveal");
        rt.frame(0.);
        let token = &rt.state.model.settings.draft.token;
        assert!(token.is_secure() && token.is_revealed());
        assert!(!rt.elements().iter().any(|e| {
            e.text
                .as_deref()
                .is_some_and(|s| s.contains("fixture-secret"))
        }));
        rt.click("settings-general");
        rt.frame(0.);
        let draft = &rt.state.model.settings.draft;
        assert!(!draft.token.is_revealed());
        assert_eq!(
            draft.patch(),
            json!({"jira_base_url":"https://test.example"})
        );
    }
}

#[test]
fn status_line_is_independent_of_workflow_hooks_and_excluded_from_setup() {
    let mut s = State::new();
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.model.settings.hooks =
        json!({"claude":"installed","claude-statusline":"absent","unknown":"absent"});
    let change = |id: &str, on| Action::Manage(settings::Operation::Hook(id.into(), on));
    s.model.form.sheet = Sheet::Welcome;
    s.model.form.setup_page = 2;
    s.act(change("claude-statusline", true), &mut tx);
    assert!(requests.try_recv().is_err());
    s.model.form.sheet = Sheet::Settings;
    s.model.settings.section = Section::Integrations;
    s.act(change("unknown", true), &mut tx);
    assert!(requests.try_recv().is_err());
    for (enabled, method) in [(true, "POST"), (false, "DELETE")] {
        s.act(change("claude-statusline", enabled), &mut tx);
        let request = requests.try_recv().unwrap();
        assert_eq!(
            (request.method, request.path.as_str()),
            (method, "/api/agent-hooks/claude-statusline")
        );
        let new_status = if enabled { "installed" } else { "absent" };
        s.reply(
            request.target,
            Ok(json!({"status":{"claude":"installed","claude-statusline":new_status}})),
            &mut tx,
        );
        assert_eq!(s.model.settings.hooks["claude"], "installed");
    }
}

#[test]
fn desktop_settings_are_guarded_and_do_not_register_or_prompt_on_open() {
    use desktop::Command::*;
    let mut m = Model::new();
    let effects: Vec<_> = m
        .reduce(Action::Preferences(Section::General))
        .into_iter()
        .collect();
    assert!(effects.contains(&Effect::Desktop(Refresh)));
    assert!(effects.iter().all(|e| matches!(
        e,
        Effect::Desktop(Refresh) | Effect::Read(Read::Sounds, false)
    )));
    for cmd in [SetLogin(true), Enable, AskMicrophone] {
        assert!(m.reduce(Action::Desktop(cmd)).into_iter().next().is_none());
    }
    m.settings.desktop.permission = Some(rune_notify::Permission::NotDetermined);
    m.settings.desktop.login = Some(rune::LoginItemStatus::Disabled);
    m.settings.desktop.microphone = desktop::Microphone::Ask;
    for cmd in [SetLogin(true), Enable, AskMicrophone] {
        let effects = m.reduce(Action::Desktop(cmd.clone()));
        assert_eq!(
            effects.into_iter().collect::<Vec<_>>(),
            vec![Effect::Desktop(cmd)]
        );
    }
    // A changed permission or a stale switch must not start another OS request.
    m.settings.desktop.changing_login = true;
    m.settings.desktop.permission = Some(rune_notify::Permission::Denied);
    m.settings.desktop.microphone = desktop::Microphone::Allowed;
    for cmd in [SetLogin(true), Enable, AskMicrophone] {
        assert!(m.reduce(Action::Desktop(cmd)).into_iter().next().is_none());
    }
    m.reduce(Action::Desktop(Sound("/not-in-the-catalog".into())));
    assert_eq!(m.prefs.desktop.sound, "system");
    m.reduce(Action::Desktop(Sound("off".into())));
    m.reduce(Action::Desktop(Activity));
    let dir = tempfile::tempdir().unwrap();
    m.prefs.save(dir.path()).unwrap();
    let saved = settings::Preferences::load(dir.path()).unwrap();
    assert!(!saved.desktop.activity);
    assert_eq!(saved.desktop.sound, "off");
    assert_eq!(
        serde_json::to_value(saved.desktop).unwrap(),
        json!({"activity":false,"sound":"off"})
    );
}

#[test]
fn shortcuts_reject_collisions_and_restore_individual_defaults() {
    let mut m = Model::new();
    let keys = menu::bindings(&m);
    for (title, _, key) in &keys {
        if let Some(k) = key {
            assert!(
                !menu::conflicts(&m, title, k),
                "default conflict on {title} {k}"
            )
        }
    }
    for name in [
        "Find in File…",
        "Find in Page…",
        "New Terminal Tab",
        "New Chat Tab",
    ] {
        assert!(keys.iter().any(|(title, _, _)| title == name));
    }
    #[cfg(target_os = "macos")]
    assert!(!m.bind_key("Dashboard".into(), Some("ctrl+d".into())));
    assert!(!m.bind_key("Dashboard".into(), Some("cmd+q".into())));
    assert!(m.bind_key("Dashboard".into(), Some("".into())));
    assert!(m.bind_key("Refresh".into(), Some("cmd+shift+h".into())));
    m.reduce(Action::ResetKey("Dashboard".into()));
    assert!(!m.error.is_empty());
    assert_eq!(m.prefs.shortcuts["Dashboard"], "");
    m.reduce(Action::ResetKey("Refresh".into()));
    m.reduce(Action::ResetKey("Dashboard".into()));
    assert!(m.prefs.shortcuts.is_empty());
    assert!(m.error.is_empty());
}

#[test]
fn model_presets_share_shortcuts_and_cycle_only_within_the_provider() {
    let mut s = State::new();
    preview::workspace(&mut s);
    let mut tx = Tx::default();
    s.act(Action::Preferences(Section::Shortcuts), &mut tx);
    let a = menu::Preset::new("codex", "GPT-5.5");
    let b = menu::Preset::new("codex", "GPT-5.4");
    let c = menu::Preset::new("claudeAgent", "sonnet");
    for p in [&a, &c, &b] {
        s.act(Action::TogglePreset(p.clone()), &mut tx)
    }
    s.act(Action::MovePreset(b.clone(), -1), &mut tx);
    assert_eq!(s.model.prefs.presets, [b.clone(), c.clone(), a.clone()]);
    assert!(!s.model.bind_key(a.title(), Some("cmd+d".into())));
    assert!(s.model.bind_key(a.title(), Some("cmd+shift+9".into())));
    assert!(!s.model.bind_key(c.title(), Some("cmd+shift+9".into())));
    s.act(Action::Show(Sheet::Closed), &mut tx);
    assert!(
        s.model
            .reduce(Action::ApplyPreset(c.clone()))
            .into_iter()
            .next()
            .is_none()
    );
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.act(Action::CycleModel(1), &mut tx);
    let models = requests.try_recv().unwrap();
    s.reply(
        models.target,
        Ok(json!({"models":[{"slug":"GPT-5.5"},{"slug":"other"},{"slug":"GPT-5.4"}]})),
        &mut tx,
    );
    let update = requests.try_recv().unwrap();
    assert_eq!(
        update.body["params"]["command"]["modelSelection"]["model"],
        "GPT-5.4"
    );
}

#[test]
fn session_title_and_margin_menu_follow_the_visible_chat_width() {
    let mut rt = app().headless_runtime((1520., 760.), rune::Env::new(false, 1.));
    rt.update(|s, _| preview::quick(s));
    for width in [1520., 1519., 760., 1680.] {
        rt.set_viewport((width, 760.), 1.);
        rt.frame(0.);
        rt.frame(0.);
        let visible = width >= 1520.;
        for key in [
            "session-quick-menu",
            "session-quick-run",
            "session-quick-changes",
            "session-quick-editor",
            "session-quick-pull-request",
        ] {
            assert_eq!(rt.find(key).is_some(), visible, "{key} at {width}");
        }
        if visible {
            let rect = rt
                .elements()
                .iter()
                .find(|e| e.key.as_deref() == Some("session-quick-menu"))
                .unwrap()
                .rect;
            assert_eq!([rect[0], rect[1], rect[2]], [width - 222., 64., 204.]);
        }
    }
    rt.click("session-title");
    rt.frame(0.);
    rt.resolve_popup(Some("pin")).unwrap();
    rt.frame(0.);
    assert!(
        rt.state
            .model
            .prefs
            .sidebar
            .pinned
            .contains(&sidebar::Pin::row(&rt.state.model.page).unwrap())
    );
    rt.click("session-title");
    rt.frame(0.);
    rt.resolve_popup(Some("rename")).unwrap();
    rt.frame(0.);
    assert!(rt.find("rename-generate").is_some());
    rt.update(|s, tx| s.act(Action::Show(Sheet::Closed), tx));
    rt.frame(0.);
    rt.click("session-quick-changes");
    rt.frame(0.);
    assert!(!rt.state.model.inspector_hidden());
    assert!(rt.find("session-quick-menu").is_none());
    rt.update(|s, tx| {
        s.model.work.hidden = true;
        s.act(Action::Terminal(true), tx)
    });
    rt.frame(0.);
    assert!(rt.find("session-quick-menu").is_none());
}

#[test]
fn generated_names_cannot_overwrite_manual_edits_or_a_different_session() {
    let mut s = State::new();
    preview::quick(&mut s);
    s.preview = false;
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let id = s.model.task().unwrap().id.clone();
    let request = || Action::SuggestName(id.clone(), true);
    s.act(request(), &mut tx);
    s.act(request(), &mut tx);
    let first = requests.try_recv().unwrap();
    assert!(requests.try_recv().is_err());
    assert_eq!(first.method, "POST");
    assert_eq!(first.path, format!("/api/tasks/{id}/name"));
    s.model.library.tasks[0].name = "Newer name".into();
    s.reply(first.target, Ok(json!({"name":"Stale"})), &mut tx);
    assert!(requests.try_recv().is_err());
    s.act(request(), &mut tx);
    let second = requests.try_recv().unwrap();
    s.model.page = Page::Task("Offline map downloads".into());
    s.reply(second.target, Ok(json!({"name":"Wrong session"})), &mut tx);
    assert!(requests.try_recv().is_err());
    s.model.page = Page::Task(id.clone());
    s.act(Action::Rename(s.model.page.clone()), &mut tx);
    s.act(Action::SuggestName(id.clone(), false), &mut tx);
    let draft = requests.try_recv().unwrap();
    s.model.form.name = TextEdit::new("Typing");
    s.reply(draft.target, Ok(json!({"name":"Late draft"})), &mut tx);
    assert_eq!(s.model.form.name.text, "Typing");
    s.act(Action::Show(Sheet::Closed), &mut tx);
    let _ = requests.try_iter().count();
    s.act(request(), &mut tx);
    let current = requests.try_recv().unwrap();
    s.reply(
        current.target,
        Ok(json!({"name":"Keep this title"})),
        &mut tx,
    );
    let write = requests.try_recv().unwrap();
    assert_eq!(write.method, "PATCH");
    assert_eq!(write.path, format!("/api/tasks/{id}"));
    assert_eq!(write.body, json!({"name":"Keep this title"}));
}

#[test]
fn desktop_controls_and_preset_picker_work_through_the_rendered_settings() {
    for size in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(true, 1.));
        rt.update(|s, _| preview::workspace(s));
        rt.frame(0.);
        rt.click("model-picker");
        rt.frame(0.);
        rt.click("model-star-0");
        rt.frame(0.);
        assert_eq!(
            rt.state.model.prefs.presets,
            [menu::Preset::new("codex", "GPT-5.5")]
        );
        rt.update(|s, tx| s.act(Action::Preferences(Section::General), tx));
        rt.frame(0.);
        #[cfg(target_os = "macos")]
        {
            rt.update(|_, tx| {
                tx.scroll_center_in_instant("preferences-General", "settings-review-sound")
            });
            rt.frame(0.);
            rt.click("settings-review-sound");
            rt.frame(0.);
            rt.resolve_popup(Some("off")).unwrap();
            rt.frame(0.);
            assert_eq!(rt.state.model.prefs.desktop.sound, "off");
        }
        rt.update(|_, tx| {
            tx.scroll_center_in_instant("preferences-General", "settings-activity-notify")
        });
        rt.frame(0.);
        rt.click("settings-activity-notify");
        rt.frame(0.);
        assert!(!rt.state.model.prefs.desktop.activity);
        rt.click("settings-shortcuts");
        rt.frame(0.);
        rt.update(|_, tx| tx.scroll_center_in_instant("preferences-Shortcuts", "preset-add-codex"));
        rt.frame(0.);
        rt.click("preset-add-codex");
        rt.frame(0.);
        rt.resolve_popup(Some("GPT-5.4")).unwrap();
        rt.frame(0.);
        assert_eq!(rt.state.model.prefs.presets.len(), 2);
        rt.update(|_, tx| {
            tx.scroll_center_in_instant("preferences-Shortcuts", "preset-up-codex-1")
        });
        rt.frame(0.);
        rt.click("preset-up-codex-1");
        rt.frame(0.);
        assert_eq!(rt.state.model.prefs.presets[0].slug, "GPT-5.4");
        rt.click("preset-remove-codex-1");
        rt.frame(0.);
        assert_eq!(rt.state.model.prefs.presets.len(), 1);
    }
}

#[test]
fn sprint_controls_and_drag_work_after_resizing() {
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(true, 1.));
    rt.update(|s, _| preview::dashboard(s));
    rt.frame(0.);
    rt.click("nav-Board(\"Atlas\")");
    rt.frame(0.3);
    rt.click("board-assignee");
    rt.frame(0.);
    rt.resolve_popup(Some("none")).unwrap();
    rt.frame(0.2);
    assert!(rt.find("ticket-Atlas-ATL-42").is_none());
    rt.click("board-assignee");
    rt.frame(0.);
    rt.resolve_popup(Some("all")).unwrap();
    rt.frame(0.2);
    let (api, requests) = api::test_client();
    rt.state.api = Some(api);
    rt.state.preview = false;
    rt.state.model.connected = true;
    rt.click("board-query");
    rt.paste("labels = ux");
    rt.key(rune::Key::Enter.into());
    rt.frame(0.2);
    let request = requests
        .try_iter()
        .find(|r| r.path == "/api/config")
        .expect("Return should save JQL");
    assert_eq!(request.body, json!({"board_query_Atlas":"labels = ux"}));
    rt.update(|s, tx| {
        s.reply(request.target, Err("Denied".into()), tx);
        s.model.error.clear();
    });
    rt.set_viewport((1250., 740.), 2.);
    rt.frame(0.3);
    let (x, y) = rt.find("ticket-Atlas-ATL-51").unwrap();
    rt.pointer_move(x, y);
    rt.frame(0.2);
    rt.click("board-Atlas-ATL-51-true");
    rt.frame(0.);
    rt.resolve_popup(None).unwrap();
    rt.frame(0.1);
    rt.click("board-Atlas-ATL-51-false");
    rt.frame(0.);
    rt.resolve_popup(None).unwrap();
    rt.frame(0.1);
    rt.pointer_move(x, y);
    rt.pointer_down(x, y);
    rt.pointer_move(x + 12., y);
    rt.frame(0.2);
    let (xx, yy) = rt.find("board-lane-2-0").expect("Done drop target");
    rt.pointer_move(xx, yy);
    rt.frame(0.1);
    rt.pointer_up(xx, yy);
    rt.frame(0.2);
    assert!(rt.find("board-lane-2-0").is_none());
    let moved = requests
        .try_iter()
        .find(|r| r.path == "/api/jira/ATL-51/transition")
        .expect("move ticket");
    assert_eq!(moved.body, json!({"transition":"Done"}));
}

#[test]
fn downloads_hold_the_tab_awake_until_finished_or_cancelled() {
    let mut s = State::new();
    preview::downloads(&mut s);
    let m = &mut s.model;
    let tab = m.web_mut().unwrap();
    tab.url = "https://example.org/".into();
    tab.loading = false;
    assert!(tab.downloading());
    m.browse(browser::Command::Sleep);
    assert!(!m.web().unwrap().asleep);
    m.browse(browser::Command::DismissDownload(2));
    assert!(!m.web().unwrap().downloading());
    m.browse(browser::Command::Sleep);
    assert!(m.web().unwrap().asleep);
}

#[cfg(target_os = "macos")]
#[test]
fn leaving_a_web_prompt_cancels_only_that_request() {
    use cascade_webkit::dialog::{Answer, Dialog, Kind};
    for size in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(false, 1.));
        rt.update(|s, _| preview::web_prompt(s));
        rt.frame(0.);
        assert!(rt.find("web-prompt").is_some());
        let first = rt.state.web_views.dialog.as_ref().unwrap().id;
        let tab = rt.state.model.web().unwrap().id;
        rt.click("web-cancel");
        rt.frame(0.);
        assert!(rt.state.web_views.dialog.is_none());
        let (tx, rx) = mpsc::channel();
        rt.update(|s, t| {
            s.show_web_dialog(
                tab,
                Dialog::new(
                    "example.org".into(),
                    "Continue?",
                    Kind::Confirm,
                    move |reply| tx.send(matches!(reply, Answer::Cancel)).unwrap(),
                ),
                t,
            );
            s.answer_web_dialog(first, true, t);
        });
        rt.frame(0.);
        assert!(rx.try_recv().is_err());
        assert!(rt.find("web-ok").is_some());
        rt.update(|s, t| s.act(Action::Web(browser::Command::New), t));
        rt.frame(0.);
        assert!(rx.try_recv().unwrap());
        assert!(rt.state.web_views.dialog.is_none());
    }
}

#[test]
fn dashboard_uses_live_activity_before_review_and_preserves_project_navigation() {
    for width in [760., 1000.] {
        let mut rt = app().headless_runtime((width, 680.), rune::Env::new(false, 1.));
        rt.update(|s, _| {
            preview::native_reference(s);
            s.model.library.projects[0]
                .prs
                .push(json!({"headRefName":"feature","number":42,"title":"Example"}));
        });
        rt.frame(0.);
        // AppKit DashboardSessionRowView in the native-reference inventory.
        let elements = rt.elements();
        let session = elements
            .iter()
            .find(|e| e.path.ends_with(r#"/session-Task("s")"#))
            .unwrap();
        assert_eq!(session.rect, [278., 552., width - 306., 46.]);
        rt.click("session-edit-p");
        rt.frame(0.2);
        assert!(rt.find("project-settings-page").is_some());
        rt.click("cancel");
        rt.frame(0.2);
        rt.click("sessions-board");
        let task = Page::Task("s".into());
        for (status, index) in [
            (sidebar::Status::Idle, 2),
            (sidebar::Status::Working, 1),
            (sidebar::Status::Waiting, 0),
        ] {
            rt.update(|s, _| {
                s.model
                    .library
                    .activity
                    .entry(task.clone())
                    .or_default()
                    .set(status, 10)
            });
            rt.frame(0.2);
            let suffix = format!("/session-lane-{index}/session-{task:?}");
            assert!(
                rt.elements()
                    .iter()
                    .any(|item| item.path.ends_with(&suffix)),
                "{suffix}"
            );
        }
    }
}
