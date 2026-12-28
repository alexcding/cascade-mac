use super::*;
use Command::*;
fn command(s: &mut State, c: Command) {
    s.act(Action::Pipeline(c), &mut Tx::default());
}
fn fixtures() -> (State, mpsc::Receiver<api::Request>) {
    let mut s = State::new();
    preview::automation(&mut s);
    command(&mut s, Cancel);
    let (client, rx) = api::test_client();
    s.api = Some(client);
    s.preview = false;
    s.model.connected = true;
    (s, rx)
}
#[test]
fn fresh_project_run_needs_tests_and_keeps_a_separate_incomplete_draft() {
    let (mut s, rx) = fixtures();
    s.model.automation_filter = 1;
    command(&mut s, Schedule(true));
    assert_eq!(s.model.automation_filter, 2);
    let d = s.model.automation.draft.as_ref().unwrap();
    assert!(d.needs_test() && d.supports_live());
    assert!(!d.shown("/schedule/session") && !d.shown("/schedule/branch"));
    assert_eq!(d.value("/schedule/project"), "Atlas");
    assert_eq!(d.value("/schedule/time"), "09:00");
    let key = d.key.clone();
    command(&mut s, Save(false));
    assert!(s.model.error.contains("test command"));
    assert!(rx.try_recv().is_err());
    command(&mut s, Set("/name".into(), "Quality".into()));
    command(
        &mut s,
        Set("/schedule/everyHours".into(), "unfinished".into()),
    );
    command(&mut s, Back);
    command(&mut s, Schedule(false));
    let other = s.model.automation.draft.as_ref().unwrap().key.clone();
    command(&mut s, Back);
    assert_eq!(s.model.automation.aside.len(), 2);
    command(&mut s, Discard(other));
    assert_eq!(s.model.automation.aside.len(), 1);
    command(&mut s, Open(key));
    let d = s.model.automation.draft.as_ref().unwrap();
    assert_eq!(d.value("/name"), "Quality");
    assert_eq!(d.value("/schedule/everyHours"), "unfinished");
    command(&mut s, Set("/schedule/everyHours".into(), "2".into()));
    command(
        &mut s,
        Set("/schedule/acpCheck".into(), "cargo test".into()),
    );
    command(&mut s, Save(false));
    let save = rx.try_recv().unwrap();
    assert_eq!(save.method, "POST");
    assert_eq!(save.body["schedule"]["acpCheck"], "cargo test");
    assert_eq!(save.body["mode"], "off");
}
#[test]
fn list_mode_only_sends_saved_values_and_keeps_unsaved_edits() {
    let (mut s, rx) = fixtures();
    command(&mut s, Open("release".into()));
    command(&mut s, Set("/name".into(), "Unsent name".into()));
    command(&mut s, Back);
    assert_eq!(s.model.automation.aside.len(), 1);
    command(&mut s, Mode("release".into(), true));
    let update = rx.try_recv().unwrap();
    assert_eq!(update.method, "PUT");
    assert_eq!(update.path, "/api/automations/release");
    assert_eq!(update.body["name"], "Release readiness");
    assert_eq!(update.body["mode"], "live");
    let mut new = update.body;
    new["armedAt"] = json!("2026-01-02T00:00:00Z");
    s.reply(update.target, Ok(new), &mut Tx::default());
    assert_eq!(rx.try_recv().unwrap().method, "GET");
    command(&mut s, Open("release".into()));
    let d = s.model.automation.draft.as_ref().unwrap();
    assert_eq!(d.value("/name"), "Unsent name");
    assert_eq!(d.materialize().unwrap()["mode"], "live");
    assert!(d.current(&s.model.library) && !d.saved(&s.model.library));
    s.model.library.automations[0]["name"] = json!("Another edit");
    command(&mut s, Save(false));
    assert_eq!(s.model.error, CHANGED);
    assert!(rx.try_recv().is_err());
    command(&mut s, Revert);
    let d = s.model.automation.draft.as_ref().unwrap();
    assert_eq!(d.value("/name"), "Another edit");
    assert!(d.saved(&s.model.library));
}

#[test]
fn delete_checks_current_identity_and_global_resume_only_changes_paused() {
    let (mut s, rx) = fixtures();
    command(&mut s, AskDelete("release".into()));
    command(&mut s, Keep);
    command(&mut s, ConfirmDelete);
    assert!(rx.try_recv().is_err());
    command(&mut s, AskDelete("release".into()));
    s.model.library.automations[0]["name"] = json!("A newer edit");
    command(&mut s, ConfirmDelete);
    assert!(rx.try_recv().is_err());
    assert!(s.model.error.contains("changed"));
    command(&mut s, Resume);
    assert!(rx.try_recv().is_err());
    s.model.settings.forwarders["paused"] = json!(true);
    command(&mut s, Resume);
    let req = rx.try_recv().unwrap();
    assert_eq!(req.method, "PUT");
    assert_eq!(req.path, "/api/automations/settings");
    assert_eq!(req.body, json!({"paused":false}));
}
#[test]
fn scheduled_menu_and_weekdays_at_lower_window_limit() {
    let mut rt = app().headless_runtime((760., 480.), rune::Env::new(false, 1.));
    rt.update(|s, tx| {
        preview::automation(s);
        s.act(Action::Pipeline(Cancel), tx);
    });
    rt.frame(0.2);
    rt.click("new-automation");
    rt.frame(0.);
    rt.resolve_popup(Some("schedule")).unwrap();
    rt.frame(0.3);
    let edit = |s: &mut State| {
        s.act(
            Action::Pipeline(Set("/schedule/repeat".into(), "weekly".into())),
            &mut Tx::default(),
        )
    };
    rt.update(|s, _| edit(s));
    rt.frame(0.2);
    assert!(rt.find("automation-day-5").is_some());
    rt.update(|_, tx| tx.scroll_to_instant("automation-editor", 0., 300.));
    rt.frame(0.2);
    rt.click("automation-day-5");
    rt.frame(0.1);
    let d = rt.state.model.automation.draft.as_ref().unwrap();
    assert_eq!(d.materialize().unwrap()["schedule"]["days"], json!([1, 5]));
    assert!(d.shown("/schedule/time") && !d.shown("/schedule/cron"));
    rt.update(|s, t| {
        s.act(
            Action::Pipeline(Set("/schedule/repeat".into(), "hours".into())),
            t,
        )
    });
    rt.frame(0.1);
    assert!(rt.find("automation-time").is_some());
    assert!(rt.find("automation-day-5").is_none());
    assert!(rt.find("automation-every-hours").is_some());
}
#[test]
fn run_history_and_its_expansion_follow_only_the_open_saved_pipeline() {
    let (mut s, rx) = fixtures();
    let mut tx = Tx::default();
    command(&mut s, Open("release".into()));
    command(&mut s, Set("/name".into(), "Proposed change".into()));
    command(&mut s, ShowRuns(true));
    let req = rx.try_recv().unwrap();
    assert_eq!(req.path, "/api/automations/runs?automation=release");
    s.reply(
        req.target,
        Ok(json!([
            {"id":12,"automationId":"release","subject":"Saved run"},
            {"id":13,"automationId":"another","subject":"Another pipeline"}
        ])),
        &mut tx,
    );
    command(&mut s, ExpandRun(12));
    command(&mut s, ExpandRun(13));
    let d = s.model.automation.draft.as_ref().unwrap();
    let runs = d.runs.as_ref().unwrap();
    assert_eq!(runs.items.len(), 1);
    assert!(runs.expanded.contains(&12) && !runs.expanded.contains(&13));
    command(&mut s, ShowRuns(true));
    let old = rx.try_recv().unwrap();
    command(&mut s, Back);
    command(&mut s, Open("release".into()));
    command(&mut s, ShowRuns(true));
    let latest = rx.try_recv().unwrap();
    assert!(!s.reply(
        old.target,
        Ok(json!([{"id":99,"automationId":"release"}])),
        &mut tx
    ));
    s.reply(
        latest.target,
        Ok(json!([{"id":14,"automationId":"release"}])),
        &mut tx,
    );
    let d = s.model.automation.draft.as_ref().unwrap();
    assert_eq!(d.runs.as_ref().unwrap().items[0]["id"], 14);
    assert_eq!(d.value("/name"), "Proposed change");
    command(&mut s, ShowRuns(false));
    assert!(s.model.automation.draft.as_ref().unwrap().runs.is_none());
    assert!(rx.try_recv().is_err());
}
