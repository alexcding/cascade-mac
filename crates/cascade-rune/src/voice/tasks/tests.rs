use super::*;

#[test]
fn wake_once_by_session_and_match_and_bound_timers() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let id = s.model.library.tasks[0].id.clone();
    let t = &mut s.voice_tasks;
    assert!(t.apply(&json!([
        {"op":"open","title":"Watch this run","session":id,"wake":["run_finished"],"match":"Failed"},
        {"op":"open","title":"Other","session":"stale","wake":["agent_finished"]},
        {"op":"open","title":"Remind me","minutes":-1,"wake":["time"]}
    ]),0.,&s.model));
    assert_eq!(t.open.len(), 2);
    assert!(!t.wake("run_finished", "other", "Failed"));
    assert!(!t.wake("run_finished", &id, "Success"));
    assert!(t.wake("run_finished", &id, "FAILED"));
    assert!(!t.wake("run_finished", &id, "Failed"));
    let mut tx = Tx::default();
    assert!(!t.timers(59., &mut tx));
    assert!(t.timers(60., &mut tx));
    assert!(!t.timers(120., &mut tx));
    assert!(t.apply(&json!([{"op":"done","id":"t1"},{"op":"note","id":"t2","wake":["agent_permission"],"session":id,"note":"Wait here"}]),121.,&s.model));
    assert_eq!(t.open.len(), 1);
    assert!(!t.open[0].fired);
    assert!(t.wake("agent_permission", &id, "Example"));
    assert!(t.apply(
        &json!(vec![
            json!({"op":"open","title":"Task","wake":["time"]});
            20
        ]),
        122.,
        &s.model
    ));
    assert_eq!(t.open.len(), MAX_TASKS);
}

#[test]
fn stale_voice_tasks_do_not_reopen_after_stop_or_end_a_call() {
    let mut s = State::new();
    preview::call(&mut s);
    let mut tx = Tx::default();
    let (id, _) = s.voice_tasks.begin();
    let event = json!({"type":"voice-tasks","args":{"listening_id":id.to_string(),"tasks":[{"op":"open","title":"Review","wake":["activity"],"match":"fix"}]}});
    assert!(s.event(event.clone(), &mut tx));
    assert!(!s.event(event.clone(), &mut tx));
    assert_eq!(s.voice_tasks.open.len(), 1);
    let (next, tasks) = s.voice_tasks.begin();
    assert_eq!(tasks[0]["id"], "t1");
    assert!(!s.event(event.clone(), &mut tx));
    assert!(!s.event(
        json!({"type":"activity","event":{"type":"merge","payload":{"title":"Other"}}}),
        &mut tx
    ));
    assert!(s.event(
        json!({"type":"activity","event":{"type":"merge","payload":{"title":"FIX"}}}),
        &mut tx
    ));
    s.model.requests.busy = true;
    s.act(Action::Voice(Command::StopTasks(None)), &mut tx);
    assert!(s.voice_tasks.open.is_empty());
    assert!(s.call.is_some());
    let mut late = event;
    late["args"]["listening_id"] = json!(next.to_string());
    assert!(!s.event(late, &mut tx));
    assert!(s.voice_tasks.open.is_empty());
}

#[test]
fn reminders_follow_chat_transitions_and_never_send_another_prompt() {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let mut tx = Tx::default();
    let (api, rx) = api::test_client();
    s.api = Some(api);
    s.apply_tasks(
        &json!([{"op":"open","title":"Watch the agent","wake":["agent_finished"]}]),
        &mut tx,
    );
    let turn = |status: &str| json!({"type":"chat-thread","threadId":"abc","events":[{"type":"thread.session-set","payload":{"session":{"status":status}}}]});
    assert!(!s.event(turn("finished"), &mut tx));
    assert!(!s.event(turn("running"), &mut tx));
    assert!(s.event(turn("finished"), &mut tx));
    assert!(!s.event(turn("finished"), &mut tx));
    assert!(rx.try_recv().is_err());
}

#[test]
fn compact_reminders_allow_removal_and_dismissal() {
    for size in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(false, 1.));
        rt.update(|s, _| preview::reminders(s));
        rt.frame(0.);
        rt.click("stop-reminder-1");
        rt.frame(0.1);
        assert_eq!(rt.state.voice_tasks.open.len(), 1);
        rt.click("voice-cancel");
        rt.frame(0.2);
        rt.update(|s, tx| {
            s.voice_tasks.timers(601., tx);
        });
        rt.frame(0.3);
        rt.click("dismiss-voice-reminder");
        rt.frame(0.4);
        assert!(rt.state.voice_tasks.open.is_empty());
    }
}
