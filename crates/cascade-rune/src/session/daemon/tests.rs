use super::*;
pub(super) fn until(t: &mut Terminal, check: impl Fn(&Terminal) -> bool) {
    for _ in 0..150 {
        t.poll();
        if check(t) {
            return;
        }
        assert!(t.ended.is_none(), "{:?}", t.ended);
        thread::sleep(Duration::from_millis(40));
    }
    panic!("timed out waiting for terminal")
}
#[test]
fn service_preserves_first_prompt_and_effort_as_literal_arguments() {
    use std::fs;
    let dir = tempfile::Builder::new()
        .prefix("launchpty")
        .tempdir_in("/tmp")
        .unwrap();
    let stub = dir.path().join("capture-shell");
    fs::write(
        &stub,
        r#"#!/bin/sh
printf '%s\0' "$@" > args
echo recorded
read -r line
"#,
    )
    .unwrap();
    fs::set_permissions(&stub, fs::Permissions::from_mode(0o700)).unwrap();
    let prompt = "--help $(echo expanded) '$HOME'\nsecond line";
    for (agent, expected) in [
        (
            Agent::Codex,
            ["-m", "gpt-5.5", "-c", "model_reasoning_effort=\"high\""],
        ),
        (Agent::Claude, ["--model", "opus", "--effort", "high"]),
    ] {
        let mut s = State::new();
        preview::dashboard(&mut s);
        let tx = &mut Tx::default();
        s.act(Action::Show(Sheet::Task), tx);
        s.model.form.name = TextEdit::new(prompt);
        s.act(Action::StartPicker(true), tx);
        s.act(Action::Agent(agent), tx);
        let model = if agent == Agent::Claude {
            "claude-opus-5"
        } else {
            "gpt-5.5"
        };
        s.act(
            Action::StartEffort(
                agent,
                menu::Preset::new(agent.provider(), model).with_effort("high"),
            ),
            tx,
        );
        let task = cascade_backend::Session {
            cli: agent.cli().into(),
            ..Default::default()
        };
        let mut cmd = launch_terminal(
            dir.path().to_str().unwrap(),
            Some(&task),
            Some(&s.model.task_launch()),
            false,
            false,
        );
        // Record the login shell's complete argv without starting an installed agent.
        cmd.get_argv_mut()[0] = stub.as_os_str().into();
        let mut term = start(
            dir.path().into(),
            agent.cli().into(),
            Some(cmd),
            std::sync::Arc::new(|| {}),
            None,
        );
        until(&mut term, |t| {
            t.parser.screen().contents().contains("recorded")
        });
        term.shutdown().unwrap().join().unwrap();
        let data = fs::read_to_string(dir.path().join("args")).unwrap();
        let mut argv = vec!["-l", "-i", "-c", r#"exec "$@""#, "cascade", agent.cli()];
        argv.extend(expected);
        argv.extend(["--", prompt]);
        assert_eq!(data.split_terminator('\0').collect::<Vec<_>>(), argv);

        // As a bundled app launches it: the real service, a real shell and a stand-in agent.
        fs::remove_file(dir.path().join("args")).unwrap();
        let named = dir.path().join(agent.cli());
        fs::copy(&stub, &named).unwrap();
        let shell = dir.path().join("agent-shell");
        fs::write(
            &shell,
            format!("#!/bin/sh\nshift 2\nPATH={}:$PATH exec /bin/sh \"$@\"\n", dir.path().display()),
        )
        .unwrap();
        fs::set_permissions(&shell, fs::Permissions::from_mode(0o700)).unwrap();
        let mut cmd = launch_terminal(
            dir.path().to_str().unwrap(),
            Some(&task),
            Some(&s.model.task_launch()),
            false,
            false,
        );
        cmd.get_argv_mut()[0] = shell.as_os_str().into();
        let (proxy, line) = (Path::new("/tools/proxy.sh"), Path::new("/tools/line.sh"));
        equip::equip_with(&mut cmd, "task-1", Some(proxy), Some(line), || None);
        let mut term = start(
            dir.path().into(),
            format!("{}-equipped", agent.cli()),
            Some(cmd),
            std::sync::Arc::new(|| {}),
            None,
        );
        until(&mut term, |t| {
            t.parser.screen().contents().contains("recorded")
        });
        let run = term.run.clone();
        term.shutdown().unwrap().join().unwrap();
        let data = fs::read_to_string(dir.path().join("args")).unwrap();
        assert!(data.contains("/tools/proxy.sh") && data.contains(&run), "{data}");
        assert!(data.ends_with(&format!("--\0{prompt}\0")), "{data}");
    }
    assert!(existing(dir.path()).is_empty());
}

#[test]
fn detach_checkpoint_recover_and_quit() {
    let dir = tempfile::Builder::new()
        .prefix("crpty")
        .tempdir_in("/tmp")
        .unwrap();
    let mut command = CommandBuilder::new("/bin/sh");
    command.arg("-l");
    command.cwd(dir.path());
    let connect = |cmd| {
        start(
            dir.path().into(),
            pair(&Page::Task("sample".into())),
            cmd,
            std::sync::Arc::new(|| {}),
            None,
        )
    };
    let mut first = connect(Some(command));
    until(&mut first, |t| t.pid.is_some());
    let pid = first.pid;
    let run = first.run.clone();
    first.send(b"export PROBE=survived; printf 'check-%s\\n' 101\r".to_vec());
    until(&mut first, |t| {
        t.parser.screen().contents().contains("check-101")
    });
    // Use two connections to the real daemon, as the two relays do. A
    // missing task must never create a shell, even if another one is live.
    let watch = |id: &str| {
        remote(
            [socket(dir.path()), socket(dir.path())],
            id.into(),
            std::sync::Arc::new(|| {}),
        )
    };
    let mut missing = watch("not-here");
    until(&mut missing, |t| t.ended.is_some());
    assert!(missing.ended.as_deref().unwrap().contains("paired Mac"));
    assert_eq!(existing(dir.path()).len(), 1);
    let mut peer = watch("sample");
    until(&mut peer, |t| {
        t.parser.screen().contents().contains("check-101")
    });
    assert!(peer.pid.is_none() && peer.service.is_none());
    first.resize(800., 450., 13., 8.);
    let size = first.parser.screen().size();
    until(&mut peer, |t| t.parser.screen().size() == size);
    peer.send(b"printf 'peer-%s\n' 402\r".to_vec());
    until(&mut first, |t| {
        t.parser.screen().contents().contains("peer-402")
    });
    let worker = peer.worker.take().unwrap();
    drop(peer);
    worker.join().unwrap();
    assert_eq!(existing(dir.path())[0]["pid"], json!(pid));
    let worker = first.worker.take().unwrap();
    drop(first); // simulate a dropped client connection, without a quit request
    worker.join().unwrap();
    assert_eq!(existing(dir.path()).len(), 1);
    let mut next = connect(None);
    until(&mut next, |t| {
        t.parser.screen().contents().contains("check-101")
    });
    assert_eq!((next.pid, &next.run), (pid, &run));
    next.send(b"printf 'state-%s\\n' \"$PROBE\"\r".to_vec());
    until(&mut next, |t| {
        t.parser.screen().contents().contains("state-survived")
    });
    next.shutdown().unwrap().join().unwrap();
    assert!(existing(dir.path()).is_empty());
}
#[test]
fn switching_six_live_shells_only_draws_the_selected_output() {
    let dir = tempfile::Builder::new()
        .prefix("sixpty")
        .tempdir_in("/tmp")
        .unwrap();
    let mut rt = app().headless_runtime((1000., 680.), rune::Env::new(false, 2.));
    rt.update(|s, _| {
        preview::terminals(s);
        for n in 1..=6 {
            let id = format!("session-{n}");
            let mut cmd = CommandBuilder::new("/bin/sh");
            cmd.arg("-l");
            cmd.cwd(dir.path());
            let mut term = start(
                dir.path().into(),
                id.clone(),
                Some(cmd),
                std::sync::Arc::new(|| {}),
                None,
            );
            until(&mut term, |t| t.pid.is_some());
            // Use the same label in every row so even a stale partial frame is detectable.
            let script = format!(
                "stty -echo; printf '\\033[2J\\033[H'; i=0; while [ $i -lt 32 ]; do \
                     printf 'grid-{n} %s 世界 %090d\\n' $i $i; i=$((i+1)); done; \
                     printf 'ready-%s\\n' {n}\r"
            );
            term.send(script.into_bytes());
            until(&mut term, |t| {
                t.parser.screen().contents().contains(&format!("ready-{n}"))
            });
            s.shells.insert(Page::Task(id), term);
        }
    });
    assert_eq!(existing(dir.path()).len(), 6);
    for (round, width) in [1000., 1360., 1000.].into_iter().enumerate() {
        rt.set_viewport((width, 680.), 2.);
        rt.frame(0.016);
        rt.update(|s, _| {
            for n in 1..=6 {
                let shell = s
                    .shells
                    .get_mut(&Page::Task(format!("session-{n}")))
                    .unwrap();
                shell.send(format!("printf 'grid-{n} update-{round}\\n'\r").into_bytes());
            }
        });
        for n in [2, 5, 3, 6, 4, 1] {
            let page = Page::Task(format!("session-{n}"));
            rt.click(&format!("nav-{page:?}"));
            rt.frame(0.016);
            assert_eq!(rt.state.model.page, page);
            let nodes = rt.elements();
            let mut grids = nodes.iter().filter(|node| node.role == "terminal");
            let grid = grids.next().unwrap();
            assert!(grids.next().is_none());
            let lines: Vec<_> = nodes
                .iter()
                .filter(|node| node.path.starts_with(&grid.path))
                .filter_map(|node| node.text.as_deref())
                .filter(|line| line.contains("grid-"))
                .collect();
            assert!(
                lines.len() > 1 && lines.iter().all(|line| line.contains(&format!("grid-{n}"))),
                "{page:?}: {lines:?}"
            );
        }
        rt.update(|s, _| {
            for term in s.shells.values_mut() {
                until(term, |t| {
                    t.parser
                        .screen()
                        .contents()
                        .contains(&format!("update-{round}"))
                });
            }
        });
    }
    rt.update(|s, _| {
        for (_, term) in s.shells.drain() {
            term.shutdown().unwrap().join().unwrap();
        }
    });
    assert!(existing(dir.path()).is_empty());
}

#[test]
fn scheduled_reuse_verifies_agent_and_waits_for_both_writes() {
    use std::fs;
    let dir = tempfile::Builder::new()
        .prefix("schedulepty")
        .tempdir_in("/tmp")
        .unwrap();
    let stub = dir.path().join("idle-cli");
    fs::write(
        &stub,
        r#"#!/bin/sh
printf '\033[?2004h› Ask Codex to do anything\r\n? for shortcuts'
IFS= read -r line
printf '%s' "$line" > submitted
sleep 4
"#,
    )
    .unwrap();
    fs::set_permissions(&stub, fs::Permissions::from_mode(0o700)).unwrap();
    let task = cascade_backend::Session {
        id: "scripted".into(),
        cli: Agent::Codex.cli().into(),
        worktree: dir.path().to_str().unwrap().into(),
        project_id: "test".into(),
        workspace: "/repo".into(),
        session_id: "conversation".into(),
        ..Default::default()
    };
    let mut cmd = launch(&task.worktree, Some(&task), "");
    cmd.get_argv_mut()[0] = stub.as_os_str().into();
    let mut term = start(
        dir.path().into(),
        task.id.clone(),
        Some(cmd),
        std::sync::Arc::new(|| {}),
        None,
    );
    until(&mut term, |t| {
        t.parser.screen().contents().contains("shortcuts")
    });
    let mut client = Connection::open(dir.path(), false).unwrap();
    assert!(
        check_agent(
            &mut client,
            &term.run,
            Agent::Claude,
            term.pid.unwrap(),
            Some("wrong")
        )
        .is_err()
    );
    assert!(
        check_agent(
            &mut client,
            &term.run,
            Agent::Codex,
            term.pid.unwrap() + 1,
            Some("wrong")
        )
        .is_err()
    );
    assert!(term.scheduled_prompt(Agent::Codex, "/clear").is_none());
    let page = Page::Task(task.id.clone());
    let mut s = State::new();
    s.model.library.tasks.push(task.clone());
    s.shells.insert(page.clone(), term);
    let (api, requests) = api::test_client();
    s.api = Some(api);
    let event = json!({"automationId":"daily","key":"slot","taskId":"scripted","fresh":false,"prompt":"Review the branch"});
    for change in ["input", "draft", "agent", "busy", "send"] {
        s.scheduled(event.clone());
        let read = requests.try_recv().unwrap();
        let mut current = task.clone();
        match change {
            "input" => s.shells.get_mut(&page).unwrap().input_revision += 1,
            "draft" => {
                s.model.drafts.insert(page.clone(), TextEdit::new("draft"));
            }
            "agent" => current.cli = Agent::Claude.cli().into(),
            "busy" => s
                .model
                .library
                .activity
                .entry(page.clone())
                .or_default()
                .set(sidebar::Status::Working, sidebar::now()),
            _ => {}
        }
        s.reply(read.target, Ok(json!([current])), &mut Tx::default());
        s.model.drafts.clear();
        s.model.library.activity.clear();
        if change == "send" {
            assert!(requests.try_recv().is_err());
            for _ in 0..100 {
                s.settle_launches();
                if s.launching.is_empty() && dir.path().join("submitted").exists() {
                    break;
                }
                thread::sleep(Duration::from_millis(20));
            }
        }
        let report = requests.try_recv().unwrap();
        assert_eq!(
            report.body["ok"],
            change == "send",
            "{change} {report:?}",
            report = report.body
        );
        assert!(!report.body.to_string().contains("Review the branch"));
    }
    s.shells
        .remove(&page)
        .unwrap()
        .shutdown()
        .unwrap()
        .join()
        .unwrap();
    assert_eq!(
        fs::read_to_string(dir.path().join("submitted")).unwrap(),
        "\x1b[200~Review the branch\x1b[201~"
    );
}

#[test]
fn peer_handoff_rechecks_input_then_waits_for_verified_terminal_exit() {
    use std::fs;
    let dir = tempfile::Builder::new()
        .prefix("handoffpty")
        .tempdir_in("/tmp")
        .unwrap();
    let stub = dir.path().join("idle-cli");
    fs::write(
        &stub,
        r#"#!/bin/sh
printf '\033[?2004h› Ask Codex to do anything\r\n? for shortcuts'
read -r line
"#,
    )
    .unwrap();
    fs::set_permissions(&stub, fs::Permissions::from_mode(0o700)).unwrap();
    let task = cascade_backend::Session {
        id: "scripted".into(),
        cli: Agent::Codex.cli().into(),
        worktree: dir.path().to_str().unwrap().into(),
        project_id: "test".into(),
        workspace: "/repo".into(),
        session_id: "conversation".into(),
        ..Default::default()
    };
    let mut cmd = launch(&task.worktree, Some(&task), "");
    cmd.get_argv_mut()[0] = stub.as_os_str().into();
    let mut term = start(
        dir.path().into(),
        task.id.clone(),
        Some(cmd),
        std::sync::Arc::new(|| {}),
        None,
    );
    until(&mut term, |t| {
        t.parser.screen().contents().contains("shortcuts")
    });
    let page = Page::Task(task.id.clone());
    let mut s = State::new();
    s.model.settings.remote = json!({"enabled":true});
    s.model.library.tasks.push(task);
    s.shells.insert(page.clone(), term);
    let (api, requests) = api::test_client();
    s.api = Some(api);
    let event =
        json!({"op":"handoff","key":"k","task":"scripted","args":{"from":"codex","cli":"claude"}});
    let mut tx = Tx::default();
    for changed in [true, false] {
        s.incoming(event.clone());
        assert!(s.model.requests.busy && requests.try_recv().is_err());
        if changed {
            s.shells.get_mut(&page).unwrap().input_revision += 1;
        }
        for _ in 0..100 {
            s.shells.get_mut(&page).unwrap().poll();
            s.settle_incoming(&mut tx);
            s.finish_stopping(0., &mut tx);
            if !s.shells.contains_key(&page) || !s.model.requests.busy {
                break;
            }
            thread::sleep(Duration::from_millis(20));
        }
        let r = requests.try_recv().unwrap();
        if changed {
            assert_eq!(r.body["ok"], false);
            assert!(s.shells[&page].pid.is_some());
        } else {
            assert!(!s.shells.contains_key(&page));
            assert_eq!(r.path, "/api/tasks/scripted/continue");
            assert_eq!(r.body, json!({"from":"codex","cli":"claude"}));
        }
    }
}

#[test]
fn paired_agent_identity_is_tied_to_the_original_process_group() {
    let mut fg = json!({"atShell":true,"pgid":21,"process":"sh","subshell":true});
    assert!(peer_agent(&fg, 21).is_none());
    fg["loginAgent"] = json!("claude");
    assert_eq!(
        peer_agent(&fg, 21),
        Some(PeerAgent {
            agent: Agent::Claude,
            group: 21,
            login: true
        })
    );
    assert!(peer_agent(&fg, 20).is_none());
    let mut fg = json!({"atShell":false,"pgid":22,"process":"codex","subshell":false});
    assert_eq!(
        peer_agent(&fg, 21),
        Some(PeerAgent {
            agent: Agent::Codex,
            group: 22,
            login: false
        })
    );
    for (key, value) in [
        ("atShell", json!(true)),
        ("subshell", json!(true)),
        ("process", json!("zsh")),
        ("pgid", json!(21)),
        ("pgid", json!(0)),
    ] {
        let was = std::mem::replace(&mut fg[key], value);
        assert!(peer_agent(&fg, 21).is_none());
        fg[key] = was;
    }
}

#[test]
fn paired_reply_verifies_the_host_and_tracks_ack_across_navigation() {
    use std::fs;
    let dir = tempfile::Builder::new()
        .prefix("paired-pty")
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
    let mut s = State::new();
    let mut tx = Tx::default();
    preview::paired_transcript(&mut s);
    let page = s.model.page.clone();
    let Page::RemoteTask(peer, key) = &page else {
        unreachable!()
    };
    let task = s.model.remote_task(peer, key).unwrap();
    let mut cmd = launch(dir.path().to_str().unwrap(), Some(task), "");
    cmd.get_argv_mut()[0] = stub.as_os_str().into();
    let mut host = start(
        dir.path().into(),
        key.clone(),
        Some(cmd),
        std::sync::Arc::new(|| {}),
        None,
    );
    until(&mut host, |t| {
        t.parser.screen().contents().contains("shortcuts")
    });
    let mut watch = remote(
        [socket(dir.path()), socket(dir.path())],
        key.clone(),
        std::sync::Arc::new(|| {}),
    );
    until(&mut watch, |t| {
        t.recovered && t.parser.screen().contents().contains("shortcuts")
    });
    assert!(watch.pid.is_none() && watch.service.is_none());
    assert_eq!(watch.run, host.run);
    let mount = watch.mount;
    s.remote_terminal = Some(watch);
    s.model.work.working = false;
    s.model.work.draft = TextEdit::new("Review this");
    let status = json!({"live":true,"cli":"codex","runId":host.run});
    for (k, v) in [
        ("busy", json!(true)),
        ("needsInput", json!(true)),
        ("runId", json!("different")),
        ("cli", json!("claude")),
        ("live", json!(false)),
    ] {
        let mut state = status.clone();
        state[k] = v;
        s.model.macs.get_mut(peer).unwrap().status[key.as_str()] = state;
        s.act(Action::Send, &mut tx);
        assert!(s.peer_deliveries.is_empty(), "{k}");
        assert_eq!(s.model.work.draft.text, "Review this");
    }
    s.model.macs.get_mut(peer).unwrap().status[key.as_str()] = status;
    s.act(Action::Terminal(true), &mut tx);
    s.act(Action::Terminal(false), &mut tx);
    assert_eq!(s.remote_terminal.as_ref().unwrap().mount, mount);
    s.act(Action::Send, &mut tx);
    assert!(s.peer_deliveries.contains_key(&page), "{}", s.model.error);
    s.act(Action::Send, &mut tx);
    s.act(Action::Select(Page::Dashboard), &mut tx);
    assert!(s.remote_terminal.is_none());
    assert_eq!(s.model.drafts[&page].text, "Review this");
    s.model.work.draft = TextEdit::new("My other draft");
    for _ in 0..100 {
        s.poll(0., &mut tx);
        if s.peer_deliveries.is_empty() && dir.path().join("received").exists() {
            break;
        }
        thread::sleep(Duration::from_millis(25));
    }
    assert!(s.peer_deliveries.is_empty());
    assert!(!s.model.drafts.contains_key(&page), "{}", s.model.error);
    assert_eq!(s.model.work.draft.text, "My other draft");
    assert_eq!(
        fs::read_to_string(dir.path().join("received")).unwrap(),
        "\x1b[200~Review this\x1b[201~"
    );
    host.shutdown().unwrap().join().unwrap();
    assert!(existing(dir.path()).is_empty());
}
