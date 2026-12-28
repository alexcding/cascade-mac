use super::*;

fn state() -> State {
    let mut s = State::new();
    preview::dashboard(&mut s);
    s.model.page = Page::Pulls;
    s.model.connected = true;
    s
}
fn numbers(m: &Model) -> Vec<u64> {
    let list = m.pull_listing().unwrap();
    m.visible_pulls()
        .rows
        .into_iter()
        .filter_map(|row| match row {
            Row::Heading(_) => None,
            Row::Item { index, .. } => Some(list.items[index].number),
        })
        .collect()
}

#[test]
fn tabs_and_search_filter_counts_before_sorting_and_pins_stay_first() {
    let mut s = state();
    let m = &mut s.model;
    assert_eq!(numbers(m), [42, 45, 43]);
    assert_eq!(m.visible_pulls().counts, [3, 2, 1]);
    m.change_inbox(Command::Sort(Sort::Updated));
    assert_eq!(numbers(m), [42, 43, 45]);
    m.change_inbox(Command::Tab(Tab::Created));
    assert_eq!(numbers(m), [43, 45]);
    m.change_inbox(Command::Label("OFFLINE".into()));
    assert_eq!(numbers(m), [43]);
    m.change_inbox(Command::Label("Design".into()));
    assert_eq!(numbers(m), [43, 45]);
    assert_eq!(m.visible_pulls().counts, [2, 2, 0]);
    m.change_inbox(Command::Clear);
    assert_eq!(m.prefs.pulls.sort, Sort::Updated);
    assert_eq!(m.prefs.pulls.tab, Tab::Created);
    m.change_inbox(Command::Tab(Tab::Assigned));
    for query in [
        "ann",
        "atlas/maps",
        "Quiet-Hours",
        "notifications",
        "MIDNIGHT",
    ] {
        m.inbox.query = TextEdit::new(query);
        assert_eq!(numbers(m), [42]);
    }
    m.inbox.query = TextEdit::new("sam");
    assert_eq!(m.visible_pulls().counts, [2, 2, 0]);
    assert!(numbers(m).is_empty());
    let dir = tempfile::tempdir().unwrap();
    m.prefs.save(dir.path()).unwrap();
    let saved = settings::Preferences::load(dir.path()).unwrap();
    assert_eq!(saved.pulls, m.prefs.pulls);
    assert!(!serde_json::to_string(&saved).unwrap().contains("midnight"));
}

#[test]
fn scoped_projects_count_each_label_once_and_prefer_open_context() {
    let mut s = state();
    let m = &mut s.model;
    let mut list = preview::pull_list();
    m.library.projects[1].info.repo = "atlas/maps".into();
    let first = &mut list["items"][0];
    first["projectContexts"]
        .as_array_mut()
        .unwrap()
        .push(json!({"projectId":"Beacon","projectTitle":"Beacon","isPinned":false}));
    first["labels"]
        .as_array_mut()
        .unwrap()
        .push(json!({"name":"notifications"}));
    m.preview_pulls(Window::Open, Some(list));
    assert_eq!(
        m.pull_labels()["notifications"],
        ("Notifications".into(), 1)
    );
    m.page = Page::Review(review::Pull {
        project: "Beacon".into(),
        repo: "atlas/maps".into(),
        number: 42,
    });
    assert_eq!(
        m.visible_pulls().rows[1],
        Row::Item {
            index: 0,
            context: 1,
            pinned: true
        }
    );
    m.change_inbox(Command::Project("Beacon".into()));
    assert_eq!(
        m.visible_pulls().rows,
        [Row::Item {
            index: 0,
            context: 1,
            pinned: false
        }]
    );
    m.change_inbox(Command::Label("no longer present".into()));
    assert!(numbers(m).is_empty());
    assert_eq!(m.pull_labels()["no longer present"].1, 0);
    m.library.projects[1].info.repo.clear();
    assert!(m.pull_selection().is_empty());
    m.change_inbox(Command::Clear);
    assert_eq!(numbers(m), [42, 45, 43]);
}

#[test]
fn exact_url_or_unique_number_can_select_a_known_pull_in_either_cached_window() {
    let mut s = state();
    let m = &mut s.model;
    for text in [
        "https://example.com/atlas/maps/pull/42",
        "https://github.com/x/y/pull/42",
        "https://github.com/atlas/maps/pull/999",
        "https://name@github.com/atlas/maps/pull/42",
        "42",
        "#0",
        "42abc",
    ] {
        m.inbox.query = TextEdit::new(text);
        assert!(m.named_pull().is_none(), "{text}");
    }
    for text in [
        " github.com/ATLAS/maps/pull/42?q=test ",
        "https://www.github.com/atlas/maps/pull/42/files#review",
        "http://github.com/atlas/maps/pull/42",
        "#42",
    ] {
        m.inbox.query = TextEdit::new(text);
        assert_eq!(Page::Review(m.named_pull().unwrap()), preview::pull());
    }
    let mut history = preview::pull_list();
    history["items"][0]["state"] = json!("merged");
    history["items"][1]["state"] = json!("closed");
    history["items"][2]["state"] = json!("closed");
    history["items"][1]["repository"] = json!("elsewhere/maps");
    history["items"][1]["number"] = json!(42);
    history["repositoryBatches"] = json!([{"projectIds":["Atlas"],"truncatedPullRequests":true}]);
    m.preview_pulls(Window::History, Some(history));
    m.change_inbox(Command::Clear);
    m.change_inbox(Command::Scope(Scope::Closed));
    assert!(!m.visible_pulls().warning.is_empty());
    m.inbox.query = TextEdit::new("#42");
    assert!(m.named_pull().is_none());
    m.change_inbox(Command::Scope(Scope::Merged));
    assert_eq!(numbers(m), [42]);
    m.inbox.query = TextEdit::new("https://github.com/atlas/maps/pull/45");
    m.change_inbox(Command::Query);
    assert!(matches!(&m.page,Page::Review(p) if p.number==45));
    assert!(m.inbox.query.text.is_empty());
}

#[test]
fn inbox_coalesces_echoes_and_refreshes_without_syncing_hidden_pages() {
    let mut s = state();
    let (client, rx) = api::test_client();
    s.api = Some(client);
    let mut tx = Tx::default();
    s.attention(&mut tx);
    let look = rx.try_recv().unwrap();
    assert_eq!(
        look.body,
        json!({"method":"githubInbox.list","params":{"state":"open","forceRefresh":false,"look":true}})
    );
    s.attention(&mut tx);
    for _ in 0..3 {
        s.event(json!({"type":"sync","scope":"prs"}), &mut tx);
    }
    assert!(rx.try_iter().all(|r| r.path != "/api/pull-requests/rpc"));
    s.reply(look.target, Ok(preview::pull_list()), &mut tx);
    let echo = rx.try_recv().unwrap();
    assert_eq!(
        echo.body["params"],
        json!({"state":"open","forceRefresh":false,"look":false})
    );
    s.read_pulls(Reason::Look);
    s.act(Action::Refresh, &mut tx);
    s.act(Action::Refresh, &mut tx);
    s.reply(echo.target, Err("offline".into()), &mut tx);
    assert_eq!(numbers(&s.model), [42, 45, 43]);
    assert!(s.model.visible_pulls().warning.contains("last loaded"));
    let refresh = rx.try_recv().unwrap();
    assert_eq!(refresh.body["params"]["forceRefresh"], true);
    assert!(s.model.refreshing_pulls());
    s.reply(refresh.target, Ok(preview::pull_list()), &mut tx);
    assert!(!s.model.refreshing_pulls());
    assert!(s.model.pull_trouble().is_none());
    s.act(Action::Inbox(Command::Scope(Scope::Closed)), &mut tx);
    let closed = rx.try_recv().unwrap();
    assert_eq!(
        closed.body["params"],
        json!({"state":"closed","forceRefresh":false,"look":true})
    );
    s.act(Action::Inbox(Command::Scope(Scope::Merged)), &mut tx);
    assert!(rx.try_recv().is_err());
    s.focused = false;
    s.read_pulls(Reason::Look);
    s.reply(closed.target, Err("rate-limited".into()), &mut tx);
    assert!(rx.try_recv().is_err());
    assert_eq!(s.model.pull_trouble(), Some("rate-limited"));
    s.model.change_inbox(Command::Clear);
    assert_eq!(numbers(&s.model), [42, 45, 43]);
    assert!(s.model.pull_trouble().is_none());
}

#[test]
fn pin_only_updates_changed_contexts_and_reads_the_cached_snapshot() {
    let mut s = state();
    let (client, rx) = api::test_client();
    s.api = Some(client);
    let mut tx = Tx::default();
    let Page::Review(pull) = preview::pull() else {
        unreachable!()
    };
    s.pin_pull(pull.clone(), true);
    assert!(rx.try_recv().is_err());
    s.pin_pull(pull.clone(), false);
    s.pin_pull(pull.clone(), false);
    let pin = rx.try_recv().unwrap();
    assert_eq!(
        pin.body,
        json!({"method":"pullRequests.setPinned","params":{"projectId":"Atlas","repository":"atlas/maps","number":42,"isPinned":false}})
    );
    assert!(rx.try_recv().is_err());
    s.reply(pin.target, Ok(json!({})), &mut tx);
    let echo = rx.try_recv().unwrap();
    assert_eq!(echo.body["params"]["look"], false);
    let mut updated = preview::pull_list();
    updated["items"][0]["projectContexts"][0]["isPinned"] = json!(false);
    s.reply(echo.target, Ok(updated), &mut tx);
    assert_eq!(numbers(&s.model), [45, 43, 42]);
    s.model.library.projects[0].info.repo = "replaced/repo".into();
    s.pin_pull(pull, true);
    assert!(rx.try_recv().is_err());
}

#[test]
fn transport_preserves_cli_trouble_and_rejects_malformed_lists() {
    let bytes = serde_json::to_vec(&preview::pull_list()).unwrap();
    assert_eq!(decode(200, &bytes).unwrap().items.len(), 3);
    assert!(decode(200, b"{}").is_err());
    for code in ["gh-not-installed", "gh-not-authenticated", "rate-limited"] {
        let err = json!({"error":{"code":code,"message":"failed"}}).to_string();
        assert_eq!(decode(502, err.as_bytes()).unwrap_err(), code);
    }
}
