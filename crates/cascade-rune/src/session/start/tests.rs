use super::*;

fn composer(sheet: Sheet) -> State {
    let mut s = State::new();
    preview::dashboard(&mut s);
    s.act(Action::Show(sheet), &mut Tx::default());
    s.model.form.name = TextEdit::new("--help \"hello\" $(echo hi)\nsecond line");
    s
}
fn argv(task: &cascade_backend::Session, launch: &Launch) -> Vec<String> {
    launch_terminal("/work", Some(task), Some(launch), false, false)
        .get_argv()
        .iter()
        .map(|arg| arg.to_str().unwrap().to_string())
        .collect()
}

#[test]
fn first_launch_freezes_prompt_alias_and_effort_but_never_overrides_resume_or_fork() {
    for (agent, model, flags) in [
        (
            Agent::Claude,
            "claude-opus-5",
            ["--model", "opus", "--effort", "high"],
        ),
        (
            Agent::Codex,
            "gpt-5.5",
            ["-m", "gpt-5.5", "-c", "model_reasoning_effort=\"high\""],
        ),
    ] {
        let mut s = composer(Sheet::Task);
        let tx = &mut Tx::default();
        let prompt = s.model.form.name.text.clone();
        s.act(Action::StartPicker(true), tx);
        s.act(Action::Agent(agent), tx);
        let pick = Preset::new(agent.provider(), model).with_effort("high");
        s.act(Action::StartEffort(agent, pick.clone()), tx);
        s.act(Action::StartPicker(false), tx);
        assert_eq!(s.model.start_selection(agent), Some(pick));
        let (client, requests) = api::test_client();
        s.api = Some(client);
        s.act(Action::Submit, tx);
        let request = requests.try_recv().unwrap();
        assert_eq!(request.path, "/api/sessions");
        assert_eq!(request.body["cli"], agent.cli());
        let Target::Write(Write::Task(launch)) = request.target else {
            panic!("missing launch")
        };
        s.model.form = Form::default();
        s.model.prefs.launch_choices.clear();
        let mut task = cascade_backend::Session {
            cli: agent.cli().into(),
            ..Default::default()
        };
        let mut suffix = flags.to_vec();
        suffix.extend(["--", &prompt]);
        let args = argv(&task, &launch);
        assert_eq!(args[args.len() - suffix.len()..], suffix);
        task.session_id = "old".into();
        assert_eq!(argv(&task, &launch), argv(&task, &Launch::plain(agent, "")));
        task.session_id.clear();
        task.fork_from = "source".into();
        assert_eq!(argv(&task, &launch), argv(&task, &Launch::plain(agent, "")));
        for cli in [
            "",
            if agent == Agent::Claude {
                "codex"
            } else {
                "claude"
            },
        ] {
            task.fork_from.clear();
            task.cli = cli.into();
            assert_eq!(argv(&task, &launch), argv(&task, &Launch::plain(agent, "")));
        }
    }
}

#[test]
fn saved_choices_wait_for_the_correct_catalog_and_reject_stale_results() {
    let mut s = composer(Sheet::Task);
    let tx = &mut Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    let codex = Agent::Codex;
    let claude = Agent::Claude;
    s.model.prefs.launch_choices.insert(
        "codex".into(),
        Preset::new("codex", "old").with_effort("retired"),
    );
    s.act(Action::StartPicker(true), tx);
    let first = requests.try_recv().unwrap();
    assert_eq!(first.path, "/api/agent/catalog?cli=codex");
    s.act(Action::StartPicker(false), tx);
    assert!(s.model.waiting_for_launch());
    s.act(Action::Submit, tx);
    s.act(Action::StartPicker(true), tx);
    assert!(requests.try_recv().is_err());
    s.act(Action::Agent(claude), tx);
    assert!(!s.model.waiting_for_launch());
    let second = requests.try_recv().unwrap();
    assert_eq!(second.path, "/api/agent/catalog?cli=claude");
    let catalog = json!({"models":[{"id":"old","alias":"new","efforts":[{"id":"low"}]},
        {"id":"bad","alias":"--help"},{"id":"bad id","alias":"good"}]});
    s.reply(first.target, Ok(catalog.clone()), tx);
    assert_eq!(s.model.form.agent, claude);
    assert_eq!(s.model.form.catalog(codex).len(), 1);
    assert!(s.model.form.catalog(claude).is_empty());
    assert_eq!(
        s.model.start_selection(codex),
        Some(Preset::new("codex", "old"))
    );
    s.act(Action::StartEffort(codex, Preset::new("codex", "old")), tx);
    assert!(s.model.form.chooser.open);
    s.reply(second.target, Ok(json!({"models":[]})), tx);
    s.act(Action::StartPicker(false), tx);
    assert!(s.model.task_launch().choice.is_none());
    s.act(Action::StartPicker(true), tx);
    let retry = requests.try_recv().unwrap();
    assert_eq!(retry.path, "/api/agent/catalog?cli=claude");
    s.act(Action::Show(Sheet::Closed), tx);
    assert!(!s.reply(retry.target, Ok(catalog), tx));
    assert!(s.model.form.catalog(claude).is_empty());
}
#[test]
fn standalone_chat_sends_provider_options_without_touching_launch_preferences() {
    for (agent, key) in [(Agent::Claude, "effort"), (Agent::Codex, "reasoningEffort")] {
        let mut s = composer(Sheet::Chat);
        let tx = &mut Tx::default();
        s.act(Action::StartPicker(true), tx);
        s.act(Action::Agent(agent), tx);
        s.model.form.models =
            vec![json!({"slug":"chat-model","supportedReasoningEfforts":[{"value":"high"}]})];
        s.act(
            Action::StartEffort(
                agent,
                Preset::new(agent.provider(), "chat-model").with_effort("high"),
            ),
            tx,
        );
        assert!(s.model.prefs.launch_choices.is_empty());
        s.act(Action::StartPicker(false), tx);
        let (client, requests) = api::test_client();
        s.api = Some(client);
        s.act(Action::Submit, tx);
        let req = requests.try_recv().unwrap();
        let selection = &req.body["params"]["command"]["modelSelection"];
        assert_eq!(selection["provider"], agent.provider());
        assert_eq!(selection["model"], "chat-model");
        assert_eq!(selection["options"][key], "high");
    }
}
#[test]
fn composer_clicks_preserve_prompt_and_support_cross_agent_stars_and_shell() {
    for size in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(true, 1.));
        rt.update(|s, _| preview::dashboard(s));
        rt.frame(0.);
        rt.click("new-task");
        rt.update(|s, _| s.model.form.name = TextEdit::new("Keep the draft"));
        rt.frame(0.);
        for key in ["agent-chip", "model-star-0", "start-tab-claude", "model-0"] {
            rt.click(key);
            rt.frame(0.);
        }
        let [x, y, w, h] = rt
            .elements()
            .into_iter()
            .find(|e| e.key.as_deref() == Some("start-effort"))
            .unwrap()
            .rect;
        assert!(y > 0. && y + h <= size.1);
        let mid = y + h / 2.;
        rt.pointer_down(x + 4., mid);
        rt.pointer_move(x + w - 5., mid);
        rt.frame(0.);
        assert_eq!(rt.state.model.form.chooser.dragging, Some(2));
        assert_eq!(
            rt.state.model.prefs.launch_choices["claude"].effort,
            "medium"
        );
        rt.pointer_up(x + w - 5., mid);
        rt.frame(0.);
        rt.click("start-effort-reset");
        rt.frame(0.);
        assert_eq!(rt.state.model.prefs.launch_choices["claude"].effort, "");
        rt.pointer_down(x + w - 5., mid);
        rt.pointer_up(x + w - 5., mid);
        rt.frame(0.);
        rt.click("model-0");
        rt.frame(0.);
        assert!(!rt.state.model.form.chooser.open);
        assert_eq!(
            rt.state.model.task_launch().choice,
            Some(("opus".into(), "high".into()))
        );
        for key in ["agent-chip", "model-0"] {
            rt.click(key);
            rt.frame(0.);
        }
        assert_eq!(rt.state.model.form.agent, Agent::Codex);
        assert_eq!(
            rt.state.model.task_launch().choice,
            Some(("gpt-6-astra".into(), "medium".into()))
        );
        for key in [
            "agent-chip",
            "start-tab-codex",
            "start-default",
            "agent-chip",
            "start-tab-shell",
        ] {
            rt.click(key);
            rt.frame(0.);
        }
        rt.key(rune::Key::Escape.into());
        rt.frame(0.);
        assert!(!rt.state.model.prefs.launch_choices.contains_key("codex"));
        assert_eq!(rt.state.model.prefs.launch_choices["claude"].effort, "high");
        assert_eq!(rt.state.model.form.agent, Agent::Shell);
        assert!(!rt.state.model.form.chooser.open);
        assert_eq!(rt.state.model.form.name.text, "Keep the draft");
        assert!(!rt.state.model.requests.busy);
    }
}

#[test]
fn keyboard_cycles_tabs_and_results_without_starting_the_session() {
    use rune::Key;
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(true, 1.));
    rt.update(|s, _| preview::dashboard(s));
    rt.frame(0.);
    for key in ["new-task", "agent-chip"] {
        rt.click(key);
        rt.frame(0.);
    }
    rt.key(Key::Tab.into());
    rt.frame(0.);
    assert_eq!(rt.state.model.form.agent, Agent::Claude);
    for key in [Key::Up, Key::Down, Key::Up, Key::Enter] {
        rt.key(key.into());
        rt.frame(0.);
    }
    assert_eq!(
        rt.state.model.task_launch().choice,
        Some(("sonnet".into(), "medium".into()))
    );
    assert!(rt.state.model.form.chooser.open);
    rt.key(Key::Escape.into());
    rt.frame(0.);
    assert!(!rt.state.model.form.chooser.open);
    assert_eq!(rt.state.model.form.sheet, Sheet::Task);
    assert!(!rt.state.model.requests.busy);
}

#[test]
fn unavailable_star_can_be_removed_but_never_launches_and_aliases_resolve() {
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(true, 1.));
    rt.update(|s, _| {
        preview::dashboard(s);
        s.model.prefs.presets = vec![
            Preset::new("codex", "retired"),
            Preset::new("claudeAgent", "opus").with_effort("high"),
        ];
    });
    rt.frame(0.);
    for key in ["new-task", "agent-chip", "model-0"] {
        rt.click(key);
        rt.frame(0.);
    }
    assert!(rt.state.model.form.chooser.open);
    assert!(rt.state.model.task_launch().choice.is_none());
    rt.click("model-star-0");
    rt.frame(0.);
    assert_eq!(rt.state.model.prefs.presets.len(), 1);
    rt.click("model-0");
    rt.frame(0.);
    assert_eq!(
        rt.state.model.task_launch().choice,
        Some(("opus".into(), "high".into()))
    );
    let dir = tempfile::tempdir().unwrap();
    rt.state.model.prefs.save(dir.path()).unwrap();
    let saved = settings::Preferences::load(dir.path()).unwrap();
    assert_eq!(saved.launch_choices["claude"].slug, "claude-opus-5");
    assert_eq!(saved.launch_choices["claude"].effort, "high");
    rt.update(|s, tx| {
        s.model
            .prefs
            .presets
            .push(Preset::new("claudeAgent", "claude-opus-5").with_effort("low"));
        s.act(Action::StartPicker(true), tx);
        s.act(Action::Agent(Agent::Claude), tx);
    });
    rt.frame(0.);
    rt.click("model-star-0");
    rt.frame(0.);
    assert!(rt.state.model.prefs.presets.is_empty());
}
