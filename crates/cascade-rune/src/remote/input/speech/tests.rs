use super::*;
use crate::remote::input::tests::*;
use tokio::sync::oneshot;
type Calls = std::sync::mpsc::Receiver<api::Request>;
fn start(target: &Value, id: Uuid) -> Value {
    json!({"frame":{"id":id,"sequence":0,"action":"startAAC","target":target,"shareTerminal":true}})
}
fn as_peer(s: &mut State, peer: &str, msg: Value) -> Answer {
    let (send, mut rx) = oneshot::channel();
    s.paired_input(
        peer.into(),
        serde_json::from_value(msg).unwrap(),
        send,
        &mut Tx::default(),
    );
    rx.try_recv().unwrap()
}
fn begin(s: &mut State, target: &Value) -> (Uuid, Calls) {
    let id = Uuid::new_v4();
    let (api, calls) = api::test_client();
    s.api = Some(api);
    assert!(as_peer(s, "a", start(target, id)).is_ok());
    (id, calls)
}
fn job(calls: &Calls) -> Job {
    let Target::InputWork(work) = calls.try_recv().unwrap().target else {
        panic!()
    };
    work.0
}
fn frame(
    s: &mut State,
    calls: &Calls,
    target: &Value,
    id: Uuid,
    seq: usize,
    finish: bool,
) -> oneshot::Receiver<Answer> {
    let msg = json!({"frame":{"id":id,"target":target,"action":if finish{"finish"}else{"audio"},"sequence":seq,"wantsSend":finish,"packets":["AAAgBw=="]}});
    let result = post(s, msg);
    let Job::Decode(work) = job(calls) else {
        panic!()
    };
    assert_eq!(work.finish, finish);
    // Substitute a detected pause. Neither a microphone nor a network is used.
    s.decoded(
        work.tag,
        Ok(vec![vec![vec![0, 0, 32, 7]; 17]]),
        finish,
        work.reply,
        &mut Tx::default(),
    );
    result
}
fn request(s: &mut State, calls: &Calls) -> (Target, std::path::PathBuf) {
    let Job::Mux(mux) = job(calls) else { panic!() };
    let mut tx = Tx::default();
    let temp = tempfile::NamedTempFile::new().unwrap().into_temp_path();
    let path = temp.to_path_buf();
    s.muxed(mux.tag, Ok(temp), &mut tx);
    let req = calls.try_recv().unwrap();
    assert_eq!(req.path, "/api/voice/transcribe");
    assert_eq!(req.body["audio"], json!(path));
    (req.target, path)
}
fn answer(s: &mut State, calls: &Calls, words: Result<&str, &str>) {
    let (target, path) = request(s, calls);
    let mut tx = Tx::default();
    s.reply(
        target,
        words
            .map(|text| json!({"text":text}))
            .map_err(str::to_string),
        &mut tx,
    );
    assert!(!path.exists());
}
fn consume(target: &Value, id: Uuid) -> Value {
    json!({"input":{"target":target,"recording":id,"consume":true,"includeReview":true}})
}

#[test]
fn ordered_corrections_and_partial_failure_never_send_or_replace_the_composer() {
    let (mut s, page) = setup();
    let to = chat();
    let (id, calls) = begin(&mut s, &to);
    assert!(as_peer(&mut s, "b", start(&to, id)).is_err());
    assert!(as_peer(&mut s, "b", consume(&to, id)).is_err());
    assert!(as_peer(&mut s, "a", consume(&to, id)).is_err());
    assert!(as_peer(&mut s,"a",json!({"frame":{"id":id,"action":"audio","target":to,"sequence":3,"packets":["AAAgBw=="]}})).is_err());
    assert!(
        frame(&mut s, &calls, &to, id, 1, false)
            .try_recv()
            .unwrap()
            .is_ok()
    );
    answer(&mut s, &calls, Ok("hi\n  Marry"));
    let correction =
        json!({"input":{"target":to,"recording":id,"previous":"hi Marry","replacement":"Hi Mary"}});
    assert_eq!(as_peer(&mut s, "a", correction).unwrap(), "Hi Mary");
    assert!(
        frame(&mut s, &calls, &to, id, 2, false)
            .try_recv()
            .unwrap()
            .is_ok()
    );
    let (pending, path) = request(&mut s, &calls);
    let mut done = frame(&mut s, &calls, &to, id, 3, true);
    assert!(done.try_recv().is_err());
    s.reply(pending, Ok(json!({"text":"see you"})), &mut Tx::default());
    assert!(!path.exists());
    answer(&mut s, &calls, Err("offline"));
    let dict = &mut s.host.input.dictation;
    let tag = dict.find("a", id).unwrap();
    dict.live.get_mut(&tag).unwrap().retry = Some(0.);
    s.expire_inputs(&mut Tx::default());
    answer(&mut s, &calls, Err("offline"));
    assert_eq!(done.try_recv().unwrap().unwrap(), "Hi Mary see you");
    let result: Value =
        serde_json::from_str(&as_peer(&mut s, "a", consume(&to, id)).unwrap()).unwrap();
    assert_eq!(
        result,
        json!({"text":"Hi Mary see you","needsReview":true,"failure":"offline"})
    );
    assert!(s.host.input.dictation.pending.is_empty());
    assert!(!s.model.drafts.contains_key(&page) && s.shells[&page].delivery.is_none());
}

#[test]
fn cancel_expiry_and_reconnect_drop_late_results_and_allow_the_same_client_id() {
    let (mut s, page) = setup();
    let to = chat();
    let (id, calls) = begin(&mut s, &to);
    let mut done = frame(&mut s, &calls, &to, id, 1, true);
    let (pending, path) = request(&mut s, &calls);
    let cancel = json!({"frame":{"id":id,"action":"cancel","sequence":2}});
    assert!(as_peer(&mut s, "b", cancel.clone()).is_err());
    assert!(as_peer(&mut s, "a", cancel).is_ok());
    assert!(done.try_recv().unwrap().is_err());
    assert!(as_peer(&mut s, "a", start(&to, id)).is_ok());
    let mut tx = Tx::default();
    assert!(!s.reply(pending, Ok(json!({"text":"previous recording"})), &mut tx));
    assert!(!path.exists());
    let probe = json!({"input":{"target":to,"recording":id}});
    assert_eq!(as_peer(&mut s, "a", probe.clone()).unwrap(), "");
    let tag = s.host.input.dictation.find("a", id).unwrap();
    s.host.input.dictation.live.get_mut(&tag).unwrap().until = 0.;
    assert!(s.expire_inputs(&mut tx));
    assert!(as_peer(&mut s, "a", probe.clone()).is_err());
    assert!(as_peer(&mut s, "a", start(&to, id)).is_ok());
    s.shells.get_mut(&page).unwrap().mount = Uuid::new_v4();
    assert!(s.expire_inputs(&mut tx));
    assert!(as_peer(&mut s, "a", probe).is_err());
}

#[cfg(target_os = "macos")]
fn pending(s: &mut State, page: &Page) -> Value {
    let mut to = line();
    to["run"] = json!(s.shells[page].run);
    let (id, calls) = begin(s, &to);
    let mut done = frame(s, &calls, &to, id, 1, true);
    answer(s, &calls, Ok("review that change"));
    assert!(done.try_recv().unwrap().is_ok());
    let result: Value = serde_json::from_str(&as_peer(s, "a", consume(&to, id)).unwrap()).unwrap();
    assert_eq!(
        result,
        json!({"text":"review that change","needsReview":false})
    );
    assert!(s.shells[page].delivery.is_none());
    assert!(s.host.input.dictation.pending.contains_key(page));
    json!({"delivery":{"target":to,"recording":id,"line":"review that change","shared":true}})
}

#[cfg(target_os = "macos")]
#[test]
fn shared_recording_can_send_once_and_only_to_the_original_prompt() {
    with_cli(|s, page, path| {
        let send = pending(s, &page);
        assert!(!path.exists());
        assert!(as_peer(s, "b", send.clone()).is_err());
        let mut waiting = post(s, send.clone());
        assert!(s.shells[&page].delivery.is_some());
        assert!(as_peer(s, "a", send).is_err());
        assert_eq!(
            received(s, &page, path),
            "\x1b[200~review that change\x1b[201~"
        );
        assert!(waiting.try_recv().unwrap().is_ok());
    });
}

#[cfg(target_os = "macos")]
#[test]
fn refusing_changed_draft_or_new_run_does_not_fall_back_to_terminal_keys() {
    with_cli(|s, page, path| {
        let mut send = pending(s, &page);
        send["delivery"]["line"] = json!("different");
        assert!(as_peer(s, "a", send).is_err());
        let send = pending(s, &page);
        let line = s.host.input.lines.get_mut(&page).unwrap();
        line.text = TextEdit::new("edited");
        assert!(as_peer(s, "a", send).is_err());
        let send = pending(s, &page);
        s.shells.get_mut(&page).unwrap().mount = Uuid::new_v4();
        assert!(as_peer(s, "a", send).is_err());
        assert!(s.shells[&page].delivery.is_none() && !path.exists());
    });
}
