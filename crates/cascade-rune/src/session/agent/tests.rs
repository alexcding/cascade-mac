use super::*;
#[test]
fn only_an_idle_empty_prompt_can_receive_input() {
    let accepts = |a: Agent, lines: &str| {
        a.empty_prompt(&lines.lines().map(str::to_owned).collect::<Vec<_>>())
    };
    assert!(accepts(
        Agent::Codex,
        "› ⠊ Ask Codex to do anything\n? for shortcuts"
    ));
    assert!(!accepts(
        Agent::Codex,
        "› Ask Codex to do anything\n1. Yes\n2. No"
    ));
    assert!(!accepts(Agent::Codex, "› Hidden draft"));
    assert!(accepts(Agent::Claude, "─────────────\n❯ \n─────────────"));
    assert!(!accepts(
        Agent::Claude,
        "─────────────\n❯ \ncontinued\n─────────────"
    ));
    assert!(!accepts(Agent::Shell, "› Ask Codex to do anything"));
}

#[test]
fn agent_files_are_individual_pastes_and_never_terminal_controls() {
    let paths = [PathBuf::from("/tmp/a b.png")];
    let file = "/tmp/a\\ b.png";
    assert_eq!(
        message_paste("/check", &paths, true).unwrap(),
        format!("\x1b[200~/check\x1b[201~\x1b[200~ {file}\x1b[201~")
    );
    assert_eq!(
        message_paste("read @a", &paths, true).unwrap(),
        format!("\x1b[200~{file} \x1b[201~\x1b[200~read @a \x1b[201~")
    );
    assert!(message_paste("check", &paths, false).is_none());
    assert!(message_paste("check", &["a\x1b[201~".into()], true).is_none());
}

#[test]
fn delivery_confirmation_is_scoped_to_the_original_draft() {
    let mut state = State::new();
    preview::task_files(&mut state);
    let m = &mut state.model;
    let page = m.page.clone();
    let mut terminal = Terminal::fixture(b"");
    let (ack, rx) = mpsc::channel();
    let delivery = |ack| Delivery {
        line: false,
        stamp: None,
        reply: None,
        ack,
        paths: vec!["/preview/Route.png".into()],
        draft: Some("Check @route".into()),
    };
    terminal.delivery = Some(delivery(rx));
    assert!(!terminal.poll_delivery(&page, m, &mut state.host.input));
    ack.send(false).unwrap();
    assert!(terminal.poll_delivery(&page, m, &mut state.host.input));
    assert_eq!(m.images().len(), 1);
    assert_eq!(m.work.draft.text, "Check @route");
    let (ack, rx) = mpsc::channel();
    terminal.delivery = Some(delivery(rx));
    m.reduce(Action::Select(Page::Dashboard));
    m.work.draft = TextEdit::new("unrelated");
    ack.send(true).unwrap();
    terminal.poll_delivery(&page, m, &mut state.host.input);
    assert_eq!(m.work.draft.text, "unrelated");
    assert!(!m.drafts.contains_key(&page));
    assert!(!m.images.contains_key(&page));
}

#[test]
fn agent_prompt_ignores_only_the_real_footer_and_recognizes_multiline_drafts() {
    let read = |driver: Agent, body: &str| {
        driver.composer_line(&body.lines().map(str::to_owned).collect::<Vec<_>>())
    };
    let placeholder = "› Ask Codex to do anything";
    assert!(read(Agent::Codex, &format!("{placeholder}\nGPT-6.3 high")).is_none());
    assert!(
        read(
            Agent::Codex,
            &format!("{placeholder}\n──────────\nGPT-6.3 high")
        )
        .unwrap()
        .draft
        .is_empty()
    );
    assert_eq!(
        read(
            Agent::Codex,
            "› hello\nsecond line\n\nGPT-6.2 high\n← for agents"
        )
        .unwrap()
        .draft,
        "hello\nsecond line"
    );
    assert_eq!(
        read(
            Agent::Claude,
            "─────────────\n❯ line 1\nline 2\n─────────────"
        )
        .unwrap()
        .draft,
        "line 1\nline 2"
    );
    assert!(
        read(
            Agent::Claude,
            "─────────────\n❯ line\n? yes\nEsc to cancel\n─────────────"
        )
        .is_none()
    );
    assert!(read(Agent::Codex, "› previous\n• Working (esc to interrupt)").is_none());
}

#[cfg(target_os = "macos")]
#[test]
fn queue_turn_uses_the_cli_submission_key_and_checks_the_working_prompt_again() {
    let codex = "› Ask Codex to do anything\r\n? for shortcuts";
    let claude = "─────────────\r\n❯ \r\n─────────────";
    for (agent, placeholder, line, key) in [
        (Agent::Claude, claude, "Next request", "\r"),
        (Agent::Claude, claude, "/help", "\r"),
        (Agent::Codex, codex, "Next request", "\r"),
        (Agent::Codex, codex, "/review", "\t"),
    ] {
        let mut s = State::new();
        let mut tx = Tx::default();
        preview::task_reply(&mut s);
        let page = s.model.page.clone();
        let task = s
            .model
            .library
            .tasks
            .iter_mut()
            .find(|t| page == Page::Task(t.id.clone()))
            .unwrap();
        task.cli = agent.cli().into();
        let (input, rx) = mpsc::channel();
        let mut terminal = Terminal::fixture(
            format!("\x1b[?2004h• Working · esc to interrupt\r\n{placeholder}").as_bytes(),
        );
        terminal.input = input;
        terminal.service = Some(31);
        terminal.pid = Some(41);
        terminal.run = "the-run".into();
        s.shells.insert(page.clone(), terminal);
        s.model.work.working = true;
        s.model.work.draft = TextEdit::new(line);
        s.model
            .library
            .activity
            .entry(page.clone())
            .or_default()
            .set(sidebar::Status::Waiting, 3);
        s.act(Action::Send, &mut tx);
        s.act(Action::Stop, &mut tx);
        assert!(rx.try_recv().is_err());
        s.model
            .library
            .activity
            .get_mut(&page)
            .unwrap()
            .begin_turn(4);
        s.act(Action::Send, &mut tx);
        let Ok(Input::CheckAgent {
            agent: recipient,
            action: AgentInput::Submit(paste, submit),
            ack,
            ..
        }) = rx.try_recv()
        else {
            panic!("{}", s.model.error)
        };
        assert_eq!(agent, recipient);
        assert_eq!(submit, key);
        assert_eq!(paste, format!("\x1b[200~{line}\x1b[201~"));
        assert_eq!(s.model.work.draft.text, line);
        ack.send(true).unwrap();
        s.shells
            .get_mut(&page)
            .unwrap()
            .poll_delivery(&page, &mut s.model, &mut s.host.input);
        assert!(s.model.work.draft.text.is_empty());
        s.act(Action::Stop, &mut tx);
        assert!(
            matches!(rx.try_recv(),Ok(Input::CheckAgent{action:AgentInput::Keys(keys),..}) if keys==[0x1b])
        );
    }
}
