use super::*;

#[test]
fn only_matching_user_turns_can_trigger_one_action_in_either_order() {
    let page = Page::Dashboard;
    let begin = json!({"type":"turn.created","turn":{"role":"user","id":"t"}});
    let said =
        json!({"type":"turn.done","turn":{"role":"user","id":"t","transcript":"Open Files"}});
    let delegate = json!({"type":"delegation.created","item":{"type":"delegation","id":"command","target":"client","user_bidi_turn_id":"t","text":"open dashboard"}});
    for (first, second) in [(&said, &delegate), (&delegate, &said)] {
        let mut call = fixture();
        assert_eq!(call.receive(&begin, 0., &page), None);
        assert_eq!(call.receive(first, 1., &page), None);
        assert_eq!(call.receive(&json!({"type":"turn.done","turn":{"role":"assistant","id":"t","transcript":"Open Terminal"}}),1.5,&page),None);
        assert_eq!(call.caption, "Open Terminal");
        assert_eq!(
            call.receive(second, 2., &page),
            Some(("command".into(), "Open Files".into()))
        );
        assert_eq!(call.receive(&begin, 2.1, &page), None);
        assert_eq!(call.receive(second, 2.2, &page), None);
        assert_eq!(call.receive(first, 2.3, &page), None);
    }
    for (muted, now, current) in [
        (true, 1., Page::Dashboard),
        (false, 45., Page::Dashboard),
        (false, 1., Page::Tickets),
    ] {
        let mut call = fixture();
        call.muted = muted;
        call.receive(&begin, 0., &page);
        call.receive(&said, 0.5, &page);
        assert!(call.receive(&delegate, now, &current).is_none());
    }
}

#[test]
fn hangup_cancels_only_the_offered_call_and_ignores_its_late_answer() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let (client, rx) = api::test_client();
    s.api = Some(client);
    let first = Call::new(0.);
    let id = first.id;
    s.call = Some(first);
    s.send_offer(id, "v=0\r\n".into());
    let request = rx.try_recv().unwrap();
    assert_eq!(request.path, "/api/voice/call");
    assert_eq!(request.body["navigation"], true);
    assert_eq!(request.body["control"], true);
    assert_eq!(request.body["id"], id.to_string());
    s.end_call();
    assert_eq!(rx.try_recv().unwrap().body, json!({"id":id.to_string()}));
    s.call = Some(Call::new(1.));
    let next = s.call.as_ref().unwrap().id;
    assert!(!s.call_answer(id, Ok(json!({"sdp":"v=0"}))));
    assert_eq!(rx.try_recv().unwrap().body, json!({"id":id.to_string()}));
    assert_eq!(s.call.as_ref().unwrap().id, next);
    assert!(!s.poll_call(45.));
    assert!(s.poll_call(46.));
    assert!(s.call.is_none());
    assert!(rx.try_recv().is_err());
}

#[test]
fn call_controls_stay_visible_and_mute_survives_refocus() {
    for (w, h) in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime((w, h), rune::Env::new(false, 1.));
        rt.update(|s, _| {
            preview::call(s);
            s.focused = true;
            s.visible = true;
        });
        rt.frame(0.);
        rt.click("call-mute");
        rt.frame(0.1);
        assert!(rt.state.call.as_ref().unwrap().muted);
        rt.click("call-mute");
        rt.frame(0.1);
        assert!(!rt.state.call.as_ref().unwrap().muted);
        rt.update(|s, _| {
            s.focused = false;
            s.pause_voice();
        });
        rt.frame(0.1);
        rt.click("call-mute");
        rt.update(|s, _| s.focused = true);
        rt.frame(0.1);
        assert!(rt.state.call.as_ref().unwrap().muted);
        rt.update(|s, _| s.model.requests.busy = true);
        rt.click("call-end");
        rt.frame(0.2);
        assert!(rt.state.call.is_none());
        assert!(rt.find("voice-call").is_none());
    }
}

#[test]
fn live_navigation_does_not_execute_submit_or_cross_a_sheet() {
    let mut s = State::new();
    preview::workspace(&mut s);
    s.focused = true;
    s.visible = true;
    let mut tx = Tx::default();
    let (client, rx) = api::test_client();
    s.api = Some(client);
    let original = s.model.page.clone();
    let draft = s.model.work.draft.text.clone();
    for phrase in [
        "Run this",
        "Type hello and send",
        "He said open dashboard",
        "open missing",
    ] {
        s.live_navigation(phrase, &mut tx);
    }
    assert_eq!(s.model.page, original);
    assert_eq!(s.model.work.draft.text, draft);
    assert!(rx.try_recv().is_err());
    s.model.form.sheet = Sheet::Settings;
    s.live_navigation("Open dashboard", &mut tx);
    assert_eq!(s.model.page, original);
    s.model.form.sheet = Sheet::Closed;
    s.live_navigation("Dictate Check this.", &mut tx);
    assert!(s.model.work.draft.text.ends_with("Check this."));
    assert!(
        !rx.try_iter()
            .any(|r| r.path == "/api/chat/rpc" && r.body.to_string().contains("thread.turn.start"))
    );
    s.live_navigation("Open Dashboard.", &mut tx);
    assert_eq!(s.model.page, Page::Dashboard);
}

#[test]
fn only_connected_desktop_calls_keep_listening_on_focus_loss() {
    for desktop in [false, true] {
        let mut s = State::new();
        let mut call = fixture();
        call.desktop = desktop;
        s.call = Some(call);
        s.pause_voice();
        assert_eq!(s.call.as_ref().unwrap().muted, !desktop);
        s.mute_call(true);
        s.pause_voice();
        assert!(s.call.as_ref().unwrap().muted);
        s.call.as_mut().unwrap().phase = Phase::Waiting;
        s.call.as_mut().unwrap().muted = false;
        s.pause_voice();
        assert!(s.call.as_ref().unwrap().muted);
    }
}

#[test]
fn desktop_permission_changes_offer_scope_only_for_that_call() {
    for desktop in [false, true] {
        let mut s = State::new();
        let (client, rx) = api::test_client();
        s.api = Some(client);
        let mut call = Call::new(0.);
        let id = call.id;
        call.desktop = desktop;
        s.call = Some(call);
        s.send_offer(id, "v=0\r\n".into());
        let request = rx.try_recv().unwrap();
        assert_eq!(request.body["navigation"], !desktop);
        assert_eq!(request.body["control"], true);
        s.end_call();
        assert_eq!(rx.try_recv().unwrap().body, json!({"id":id.to_string()}));
    }
}
