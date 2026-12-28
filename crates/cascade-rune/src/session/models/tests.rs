use super::*;

const EMPTY: &str = "› Ask Codex to do anything\r\n\r\n  GPT-6.3 Astra low · ~/work\r\n  ← for agents · ? for shortcuts";
const MODELS: &str = "  Select Model and Effort\r\n\r\n\r\n› 1. GPT-6.3 Astra (current)  Our most capable model.\r\n  2. GPT-6.2 Astra            Previous generation model for complex\r\n                              coding.\r\n↓\r\n  enter select · esc back";
const EFFORT: &str = "  Select Reasoning Level for GPT-6.3 Astra\r\n\r\n› 1. Low (default)  Fast\r\n  2. Medium  Balanced\r\n  3. More reasoning…\r\n\r\n  enter default · s session · esc back";
const CLAUDE: &str = "─────────────\r\n❯\r\n─────────────";
fn catalog() -> Value {
    json!({"models":[{"id":"astra","name":"GPT-6.3 Astra","defaultEffort":"low",
    "efforts":[{"id":"low","name":"Low"},{"id":"medium","name":"Medium"},{"id":"max","name":"Max"},{"id":"ultra","name":"Ultra"}]},
    {"id":"older","name":"GPT-6.2 Astra","defaultEffort":"low","efforts":[{"id":"low","name":"Low"}]}]})
}
fn setup(agent: Agent, screen: &str, action: Action) -> (State, mpsc::Receiver<Input>, Target) {
    let mut s = State::new();
    preview::task_reply(&mut s);
    let page = s.model.page.clone();
    s.model
        .library
        .tasks
        .iter_mut()
        .find(|t| Page::Task(t.id.clone()) == page)
        .unwrap()
        .cli = agent.cli().into();
    s.model.library.activity.remove(&page);
    s.model.work.working = false;
    s.model.work.draft = TextEdit::new("keep draft");
    s.model.prefs.presets = vec![
        menu::Preset::new("codex", "older"),
        menu::Preset::new("claudeAgent", "opus-5"),
        menu::Preset::new("codex", "astra"),
    ];
    let (input, rx) = mpsc::channel();
    let mut sh = Terminal::fixture(screen.as_bytes());
    sh.input = input;
    sh.pid = Some(11);
    sh.selected_model = Some(menu::Preset::new(agent.provider(), "older"));
    s.shells.insert(page, sh);
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.act(action, &mut Tx::default());
    let r = requests
        .try_iter()
        .find(|r| r.path.starts_with("/api/agent/catalog"))
        .expect("read CLI catalog");
    assert_eq!(r.path, format!("/api/agent/catalog?cli={}", agent.cli()));
    (s, rx, r.target)
}
fn redraw(s: &mut State, text: &str) {
    s.shells
        .get_mut(&s.model.page)
        .unwrap()
        .parser
        .process(format!("\x1b[2J\x1b[H{text}").as_bytes());
    s.advance_model(0.1, true, &mut Tx::default());
}
fn sent(rx: &mpsc::Receiver<Input>, expected: &[u8]) {
    assert!(matches!(rx.try_recv(),Ok(Input::Keys(k)) if k==expected));
    assert!(rx.try_recv().is_err());
}
#[test]
fn cycles_in_favorite_order_but_types_in_catalog_order() {
    let (mut s, rx, target) = setup(Agent::Codex, EMPTY, Action::CycleModel(1));
    s.reply(target, Ok(catalog()), &mut Tx::default());
    sent(&rx, b"/model\r");
    redraw(
        &mut s,
        &MODELS.replace("GPT-6.3 Astra", "GPT-6.3 Astra Pro"),
    );
    redraw(
        &mut s,
        &MODELS.replace("Select Model and Effort", "Select a review preset"),
    );
    assert!(rx.try_recv().is_err());
    redraw(&mut s, MODELS);
    sent(&rx, b"1");
    redraw(&mut s, MODELS);
    assert!(rx.try_recv().is_err());
    redraw(&mut s, EFFORT);
    sent(&rx, b"1");
    redraw(&mut s, EMPTY);
    assert!(s.switching.is_none());
    assert_eq!(
        s.shells[&s.model.page]
            .selected_model
            .as_ref()
            .map(|p| p.slug.as_str()),
        Some("astra")
    );
    assert_eq!(s.model.work.draft.text, "keep draft");
}
#[test]
fn effort_choice_walks_advanced_rows_only_when_visible() {
    let (mut s, rx, target) = setup(Agent::Codex, EMPTY, Action::Show(Sheet::PickModel));
    let tx = &mut Tx::default();
    s.reply(target, Ok(catalog()), tx);
    let preset = menu::Preset::new("codex", "astra");
    s.act(Action::ModelEffort(preset.clone(), "ultra".into()), tx);
    s.act(Action::ModelEffort(preset.clone(), "invalid".into()), tx);
    assert_eq!(s.model.prefs.model_efforts[&preset.title()], "ultra");
    s.act(Action::Model(preset.slug), tx);
    s.act(Action::Submit, tx);
    sent(&rx, b"/model\r");
    redraw(&mut s, MODELS);
    sent(&rx, b"1");
    redraw(&mut s, EFFORT);
    sent(&rx, b"3");
    redraw(&mut s, EFFORT);
    assert!(rx.try_recv().is_err());
    redraw(
        &mut s,
        &EFFORT.replace("Low", "Max").replace("Medium", "Ultra"),
    );
    sent(&rx, b"2");
}
#[test]
fn stale_requests_and_dirty_prompts_send_nothing() {
    for case in 0..5 {
        let (mut s, rx, target) = setup(Agent::Codex, EMPTY, Action::CycleModel(-1));
        let sh = s.shells.get_mut(&s.model.page).unwrap();
        match case {
            0 => sh.mount = uuid::Uuid::new_v4(),
            1 => sh.parser.process("\x1b[2J\x1b[H› draft".as_bytes()),
            2 => s.model.work.working = true,
            3 => s.act(Action::Show(Sheet::Closed), &mut Tx::default()),
            _ => sh.run = "replacement".into(),
        }
        s.reply(target, Ok(catalog()), &mut Tx::default());
        assert!(rx.try_recv().is_err());
        assert!(s.switching.is_none());
    }
}
#[test]
fn switching_stops_on_manual_input_timeout_or_session_change() {
    for case in 0..5 {
        let (mut s, rx, target) = setup(
            Agent::Codex,
            EMPTY,
            Action::ApplyPreset(menu::Preset::new("codex", "astra")),
        );
        s.reply(target, Ok(catalog()), &mut Tx::default());
        sent(&rx, b"/model\r");
        let sh = s.shells.get_mut(&s.model.page).unwrap();
        match case {
            0 => sh.pid = Some(12),
            1 => {
                sh.paste("hello");
                sent(&rx, b"hello");
            }
            2 => {
                s.advance_model(f64::MAX, false, &mut Tx::default());
            }
            3 => s.model.work.working = true,
            _ => {
                let page = s.model.page.clone();
                s.model.page = Page::Dashboard;
                s.advance_model(0.2, false, &mut Tx::default());
                s.model.page = page;
            }
        }
        redraw(&mut s, MODELS);
        assert!(rx.try_recv().is_err());
        assert!(s.switching.is_none());
    }
}
#[test]
fn claude_uses_safe_alias_and_waits_for_a_fresh_acknowledgment() {
    let preset = menu::Preset::new("claudeAgent", "opus-5");
    let old = format!("⎿ Set model to Sonnet\r\n{CLAUDE}");
    for alias in ["opus", "opus\r/clear", "bad alias"] {
        let (mut s, rx, target) = setup(Agent::Claude, &old, Action::ApplyPreset(preset.clone()));
        s.reply(target,Ok(json!({"models":[{"id":"opus-5","alias":alias,"name":"Opus","efforts":[{"id":"high","name":"High"}]}]})),&mut Tx::default());
        if alias != "opus" {
            assert!(rx.try_recv().is_err());
            continue;
        }
        sent(&rx, b"/model opus\r");
        redraw(&mut s, &old);
        redraw(&mut s, &format!("Not logged in\r\n{CLAUDE}"));
        redraw(&mut s, &format!("⎿ Set model to Other\r\n{CLAUDE}"));
        assert!(rx.try_recv().is_err());
        redraw(&mut s, &format!("⎿ Set model to Opus\r\n{CLAUDE}"));
        sent(&rx, b"/effort auto\r");
        redraw(&mut s, &format!("⎿ Set effort to auto\r\n{CLAUDE}"));
        assert!(s.switching.is_none());
        assert_eq!(
            s.shells[&s.model.page]
                .selected_model
                .as_ref()
                .map(|p| p.slug.as_str()),
            Some("opus-5")
        );
    }
}

#[test]
fn releasing_shortcut_modifiers_uses_only_the_final_choice() {
    let (mut s, rx, _) = setup(Agent::Codex, EMPTY, Action::Show(Sheet::PickModel));
    let tx = &mut Tx::default();
    s.act(Action::Show(Sheet::Closed), tx);
    s.act(Action::Terminal(true), tx);
    let (client, requests) = api::test_client();
    s.api = Some(client);
    for (count, busy) in [(2, false), (1, true), (3, false)] {
        s.switch_keys = true;
        for _ in 0..count {
            s.act(Action::CycleModel(1), tx);
            assert!(s.held_model.is_some());
            assert!(requests.try_recv().is_err());
        }
        s.switch_keys = false;
        s.model.work.working = busy;
        s.release_model(tx);
        s.model.work.working = false;
        assert!(s.held_model.is_none());
        assert!(rx.try_recv().is_err());
        if count == 3 {
            let r = requests.try_recv().unwrap();
            assert_eq!(r.path, "/api/agent/catalog?cli=codex");
            s.reply(r.target, Ok(catalog()), tx);
            sent(&rx, b"/model\r");
        } else {
            assert!(requests.try_recv().is_err());
        }
    }
}

#[test]
fn unsupported_models_and_efforts_fail_before_typing() {
    let mut models = catalog()["models"].as_array().unwrap().clone();
    assert!(plan(Agent::Codex, &models, "astra", "unknown", &[]).is_err());
    models.resize(10, Value::Null);
    models[9] = json!({"id":"tenth","name":"Tenth","efforts":[{"id":"low","name":"Low"}]});
    assert!(plan(Agent::Codex, &models, "tenth", "low", &[]).is_err());
    let (line, steps) = plan(
        Agent::Claude,
        &[json!({"id":"quick","alias":"haiku","efforts":[]})],
        "quick",
        "",
        &[],
    )
    .unwrap();
    assert_eq!(line, "/model haiku\r");
    assert!(matches!(
        steps.front(),
        Some(Step::Claude { effort: None, .. })
    ));
}

#[test]
fn recorded_model_is_scoped_to_the_terminal_and_cannot_undo_a_local_switch() {
    let (mut s, _, _) = setup(Agent::Codex, EMPTY, Action::Show(Sheet::PickModel));
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let page = s.model.page.clone();
    s.model
        .library
        .tasks
        .iter_mut()
        .find(|t| Page::Task(t.id.clone()) == page)
        .unwrap()
        .worktree = "/tmp/routes".into();
    for case in 0..3 {
        s.shells.get_mut(&page).unwrap().selected_model = None;
        s.read_agent_status();
        s.read_agent_status();
        let r = requests.try_recv().unwrap();
        assert!(
            r.path
                .starts_with("/api/agent/status?cli=codex&task=Saved+routes&worktree=")
        );
        assert!(requests.try_recv().is_err());
        let sh = s.shells.get_mut(&page).unwrap();
        match case {
            0 => sh.mount = uuid::Uuid::new_v4(),
            1 => sh.selected_model = Some(menu::Preset::new("codex", "fresh")),
            _ => {}
        }
        s.reply(r.target, Ok(json!({"model":"older"})), &mut Tx::default());
        assert_eq!(
            s.shells[&page]
                .selected_model
                .as_ref()
                .map(|p| p.slug.as_str()),
            [None, Some("fresh"), Some("older")][case]
        );
    }
}

#[test]
fn shortcuts_change_effort_without_changing_the_model_or_the_picker_default() {
    let (mut s, rx, _) = setup(Agent::Codex, EMPTY, Action::Show(Sheet::PickModel));
    let tx = &mut Tx::default();
    s.act(Action::Show(Sheet::Closed), tx);
    s.act(Action::Terminal(true), tx);
    let base = menu::Preset::new("codex", "astra");
    let low = base.clone().with_effort("low");
    let medium = base.clone().with_effort("medium");
    s.model.prefs.presets = vec![base.clone(), low.clone(), medium.clone()];
    s.model
        .prefs
        .model_efforts
        .insert(base.title(), "ultra".into());
    s.shells.get_mut(&s.model.page).unwrap().selected_model = Some(low);
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.switch_keys = true;
    s.act(Action::CycleModel(1), tx);
    assert_eq!(&s.held_model.as_ref().unwrap().1, &medium);
    s.switch_keys = false;
    s.release_model(tx);
    let request = requests.try_recv().unwrap();
    s.reply(request.target, Ok(catalog()), tx);
    sent(&rx, b"/model\r");
    redraw(&mut s, MODELS);
    sent(&rx, b"1");
    redraw(&mut s, EFFORT);
    sent(&rx, b"2");
    redraw(&mut s, EMPTY);
    assert!(s.switching.is_some());
    redraw(&mut s, &EMPTY.replace("low", "medium"));
    assert_eq!(s.shells[&s.model.page].selected_model, Some(medium));
    assert_eq!(s.model.prefs.model_efforts[&base.title()], "ultra");
    s.act(Action::CycleModel(1), tx);
    s.reply(requests.try_recv().unwrap().target, Ok(catalog()), tx);
    sent(&rx, b"/model\r");
    redraw(&mut s, MODELS);
    sent(&rx, b"1");
    redraw(&mut s, EFFORT);
    sent(&rx, b"1");
}

#[test]
fn current_effort_takes_precedence_over_global_picker_history() {
    let (mut s, _, _) = setup(Agent::Codex, EMPTY, Action::Show(Sheet::PickModel));
    let tx = &mut Tx::default();
    s.act(Action::Show(Sheet::Closed), tx);
    let base = menu::Preset::new("codex", "astra");
    let low = base.clone().with_effort("low");
    s.model
        .prefs
        .model_efforts
        .insert(base.title(), "ultra".into());
    s.shells.get_mut(&s.model.page).unwrap().selected_model = Some(low.clone());
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.act(Action::Show(Sheet::PickModel), tx);
    s.reply(requests.try_recv().unwrap().target, Ok(catalog()), tx);
    assert_eq!(s.model.picked_model(), low);
    s.act(Action::ModelEffort(low, "medium".into()), tx);
    assert_eq!(s.model.picked_model().effort, "medium");
    s.model.form.models[0]["efforts"] = json!([]);
    assert_eq!(s.model.picked_model(), base);
}

#[cfg(target_os = "macos")]
mod paired_host {
    use super::*;
    const RUN: &str = "only-this-run";
    const TASK: &str = "local";
    fn local(
        screen: &str,
    ) -> (
        State,
        Page,
        mpsc::Receiver<Input>,
        mpsc::Receiver<api::Request>,
    ) {
        let mut s = State::new();
        let page = Page::Task(TASK.into());
        s.model.library.tasks.push(cascade_backend::Session {
            id: TASK.into(),
            cli: "codex".into(),
            ..Default::default()
        });
        s.model.settings.remote = json!({"enabled":true});
        let (input, rx) = mpsc::channel();
        let mut sh = Terminal::fixture(screen.as_bytes());
        sh.input = input;
        sh.pid = Some(31);
        sh.service = Some(2);
        sh.run = RUN.into();
        s.shells.insert(page.clone(), sh);
        let (client, requests) = api::test_client();
        s.api = Some(client);
        (s, page, rx, requests)
    }
    fn ask(s: &mut State, op: &str) {
        s.incoming(json!({"op":op,"key":"command","task":TASK,"args":{"runId":RUN,"model":"astra","effort":"medium"}}));
    }
    fn check(rx: &mpsc::Receiver<Input>, action: Option<&[u8]>) {
        let Input::CheckAgent {
            action: typed,
            agent,
            pid,
            ack,
        } = rx.try_recv().unwrap()
        else {
            panic!("unguarded input")
        };
        assert_eq!((agent, pid), (Agent::Codex, 31));
        match (typed, action) {
            (AgentInput::Keys(k), Some(expected)) => assert_eq!(k, expected),
            (AgentInput::Verify, None) => {}
            _ => panic!("unexpected submission"),
        }
        let _ = ack.send(true);
    }
    #[test]
    fn paired_model_switch_does_not_select_its_recipient_or_confirm_early() {
        let (mut s, page, rx, requests) = local(EMPTY);
        let mut tx = Tx::default();
        ask(&mut s, "switch-model");
        check(&rx, None);
        s.check_controls();
        let catalog_request = requests.try_recv().unwrap();
        assert_eq!(catalog_request.path, "/api/agent/catalog?cli=codex");
        s.reply(catalog_request.target, Ok(catalog()), &mut tx);
        check(&rx, Some(b"/model\r"));
        for (body, keys) in [
            (MODELS, Some(&b"1"[..])),
            (EFFORT, Some(&b"2"[..])),
            (&EMPTY.replace(" low ", " medium "), None),
        ] {
            assert!(requests.try_recv().is_err());
            s.shells
                .get_mut(&page)
                .unwrap()
                .parser
                .process(format!("\x1b[2J\x1b[H{body}").as_bytes());
            s.advance_model(1., true, &mut tx);
            if let Some(keys) = keys {
                check(&rx, Some(keys))
            }
            assert_eq!(s.model.page, Page::Dashboard);
        }
        assert!(s.switching.is_none());
        assert_eq!(
            s.shells[&page].selected_model.as_ref().unwrap().effort,
            "medium"
        );
        let answer = requests.try_recv().unwrap();
        assert_eq!(answer.body, json!({"ok":true,"key":"command","data":null}));
        assert!(s.model.error.is_empty());
    }
    #[test]
    fn paired_model_switch_rechecks_input_before_loading_and_using_the_catalog() {
        for before in [true, false] {
            let (mut s, page, rx, requests) = local(EMPTY);
            ask(&mut s, "switch-model");
            check(&rx, None);
            if before {
                s.shells.get_mut(&page).unwrap().input_revision += 1
            }
            s.check_controls();
            if !before {
                let request = requests.try_recv().unwrap();
                s.shells.get_mut(&page).unwrap().input_revision += 1;
                s.reply(request.target, Ok(catalog()), &mut Tx::default());
            }
            assert!(rx.try_recv().is_err());
            assert_eq!(requests.try_recv().unwrap().body["ok"], false);
        }
    }
    #[test]
    fn paired_stop_targets_only_this_working_agent_and_waits_for_escape_ack() {
        let working = format!("• Working · esc to interrupt\r\n{EMPTY}");
        let (mut s, page, rx, requests) = local(&working);
        s.model
            .library
            .activity
            .entry(page.clone())
            .or_default()
            .begin_turn(12);
        s.incoming(json!({"op":"interrupt","key":"wrong","task":TASK,"args":{"runId":"old"}}));
        assert_eq!(requests.try_recv().unwrap().body["ok"], false);
        assert!(rx.try_recv().is_err());
        ask(&mut s, "interrupt");
        check(&rx, None);
        s.check_controls();
        assert!(requests.try_recv().is_err());
        check(&rx, Some(&[0x1b]));
        s.check_controls();
        assert_eq!(requests.try_recv().unwrap().body["ok"], true);
        ask(&mut s, "interrupt");
        check(&rx, None);
        s.model
            .library
            .activity
            .get_mut(&page)
            .unwrap()
            .set(sidebar::Status::Waiting, 13);
        s.check_controls();
        assert_eq!(requests.try_recv().unwrap().body["ok"], false);
        assert!(rx.try_recv().is_err());
    }
    #[test]
    fn paired_prompt_status_returns_only_the_current_verdict() {
        for (text, ready, draft) in [
            (EMPTY, true, false),
            ("› My unsent text", false, true),
            (MODELS, false, false),
        ] {
            let (mut s, _, rx, requests) = local(text);
            ask(&mut s, "agent-prompt");
            check(&rx, None);
            s.check_controls();
            let result = requests.try_recv().unwrap();
            assert_eq!(result.body["data"]["ready"], ready);
            assert_eq!(result.body["data"]["draft"], draft);
            assert!(!result.body.to_string().contains("unsent"));
            assert_eq!(result.body["data"]["runId"], RUN);
            assert!(rx.try_recv().is_err());
        }
    }
}
