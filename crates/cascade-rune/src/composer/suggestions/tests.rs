use super::*;

#[test]
fn tokens_ignore_email_addresses_absolute_paths_and_quotes() {
    for value in [
        "someone@host",
        " @\"two words",
        "@\"one",
        "there /hi",
        "/usr/bin",
        "/path/to/a",
        "a@b",
        "draft ",
    ] {
        assert_eq!(token(&TextEdit::new(value)), None, "{value}");
    }
    assert_eq!(token(&TextEdit::new("你好 @图")), Some((7, "@图")));
    assert_eq!(token(&TextEdit::new("/diff")), Some((0, "/diff")));
    let mut edit = TextEdit::new("a @map");
    edit.set_selection(3, 5);
    assert!(token(&edit).is_none());
}

#[test]
fn suggestions_in_start_coalesce_file_queries_and_discard_hidden_replies() {
    let mut s = State::new();
    let mut tx = Tx::default();
    preview::dashboard(&mut s);
    s.act(Action::NewTaskFor("Atlas".into()), &mut tx);
    let (api, rx) = api::test_client();
    s.api = Some(api);
    for text in ["@", "@r", "@ro", "@route"] {
        s.model.form.name = TextEdit::new(text);
        let query = Query::current(&s.model, Composer::Start).unwrap();
        s.fetch_suggestions(query);
    }
    let first = rx.try_recv().unwrap();
    assert_eq!(first.body["method"], "projects.searchEntries");
    assert_eq!(first.body["params"]["limit"], 60);
    assert_eq!(first.body["params"]["query"], "");
    assert!(rx.try_recv().is_err());
    assert!(!s.reply(
        first.target,
        Ok(json!({"entries":[{"path":"stale"}]})),
        &mut tx
    ));
    let latest = rx.try_recv().unwrap();
    assert_eq!(latest.body["params"]["query"], "route");
    assert!(rx.try_recv().is_err());
    s.act(Action::Show(Sheet::Closed), &mut tx);
    assert!(!s.reply(
        latest.target,
        Ok(json!({"entries":[{"path":"other"}]})),
        &mut tx
    ));
    assert!(s.model.suggestions.slot(Composer::Start).result.is_none());
}

#[test]
fn first_prompts_only_offer_commands_the_provider_can_run_and_files_need_a_folder() {
    let mut s = State::new();
    let mut tx = Tx::default();
    preview::dashboard(&mut s);
    s.act(Action::Show(Sheet::Chat), &mut tx);
    s.model.form.name = TextEdit::new("/rev");
    for agent in [Agent::Claude, Agent::Codex, Agent::Shell] {
        s.model.form.agent = agent;
        let q = Query::current(&s.model, Composer::Start);
        assert_eq!(q.is_some(), agent == Agent::Claude);
        if let Some(q) = q {
            assert_eq!(
                q.request(Attempt(1)).body["method"],
                "provider.listCommands"
            );
        }
    }
    s.model.form.agent = Agent::Codex;
    s.model.form.name = TextEdit::new("@");
    assert!(Query::current(&s.model, Composer::Start).is_none());
    s.act(Action::ChooseProject("Atlas".into()), &mut tx);
    assert_eq!(
        Query::current(&s.model, Composer::Start).unwrap().cwd,
        "/preview"
    );
}

#[test]
fn start_and_pane_insertion_preserve_the_rest_of_the_sentence_and_leave_main_alone() {
    let mut s = State::new();
    let mut tx = Tx::default();
    preview::pane_thread(&mut s);
    s.model.work.draft = TextEdit::new("Unrelated");
    let place = Composer::Pane(1);
    let pane = &mut s.model.pane_chat_mut().unwrap().text;
    *pane = TextEdit::new("Check @foo now");
    pane.set_caret(10);
    assert!(Query::current(&s.model, place).is_some());
    place.insert(&mut s, 6, "@foo", "@src/foo.rs", &mut tx);
    assert_eq!(
        s.model.pane_chat().unwrap().text.text,
        "Check @src/foo.rs now"
    );
    assert_eq!(s.model.work.draft.text, "Unrelated");
    s.act(Action::Show(Sheet::Task), &mut tx);
    s.model.form.name = TextEdit::new("Check @foo");
    Composer::Start.insert(&mut s, 6, "@foo", "@src/foo.rs", &mut tx);
    assert_eq!(s.model.form.name.text, "Check @src/foo.rs ");
    place.insert(&mut s, 6, "@foo", "other", &mut tx);
    assert_eq!(s.model.work.draft.text, "Unrelated");
}

#[test]
fn start_keyboard_moves_and_completes_without_submitting_and_dismissal_keeps_the_draft() {
    for size in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(false, 1.));
        rt.update(|s, tx| {
            preview::dashboard(s);
            s.act(Action::Show(Sheet::Task), tx);
            s.model.form.agent = Agent::Claude;
            s.model.form.name = TextEdit::new("/re");
            let q = Query::current(&s.model, Composer::Start).unwrap();
            s.model.suggestions.fixture(
                q,
                vec![
                    json!({"name":"prepare"}),
                    json!({"name":"review"}),
                    json!({"name":"resume"}),
                ],
            );
            tx.focus_when_shown("start-field", false);
        });
        rt.frame(0.);
        rt.frame(0.05);
        assert!(rt.find("start-completion-0").is_some());
        rt.key(rune::Key::Down.into());
        rt.frame(0.01);
        rt.key(rune::Key::Tab.into());
        rt.frame(0.01);
        assert_eq!(rt.state.model.form.name.text, "/resume ");
        assert_eq!(rt.state.model.form.sheet, Sheet::Task);
        rt.update(|s, tx| {
            s.model.form.name = TextEdit::new("@r");
            let q = Query::current(&s.model, Composer::Start).unwrap();
            s.model
                .suggestions
                .fixture(q, vec![json!({"path":"src/Route Map.swift"})]);
            tx.focus_when_shown("start-field", false);
        });
        rt.frame(0.);
        rt.key(rune::Key::Escape.into());
        rt.frame(0.01);
        assert_eq!(rt.state.model.form.sheet, Sheet::Task);
        assert_eq!(rt.state.model.form.name.text, "@r");
        assert!(rt.find("start-completion-0").is_none());
    }
}
