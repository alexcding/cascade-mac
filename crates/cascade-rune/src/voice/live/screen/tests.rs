use super::*;

// Keep aligned with VoiceControlTests.aScreenQuestionIsExplicitAndSeparateFromDictation.
#[test]
fn distinguish_screen_questions_from_dictation_and_navigation() {
    for phrase in [
        "Desktop, what's wrong here?",
        "What is on my screen?",
        "看看我的屏幕",
        "桌面，解释一下这个图",
        "Desktop, what does this chart show?",
        "Desktop, how can I fix this error?",
        "桌面，帮我解释这个错误",
        "Desktop — what is on my screen?",
        "屏幕上有什么",
        "Screen, please describe this chart.",
    ] {
        assert_eq!(route(phrase), Route::Inspect, "{phrase}");
    }
    for phrase in [
        "Open Settings",
        "Explain this",
        "Type what you see on my screen",
        "输入我的屏幕上有什么",
        "Next tab",
        "Desktop, type what is on my screen",
        "Screen, click Send",
        "Desktop",
        "Desktop, scroll up and click Send",
        "桌面，向下滚动然后点击发送",
        "Desktop, read the previous answer again",
        "Screen, can you see me?",
        "What is my screen time limit?",
        "What does ‘share my screen’ mean?",
        "Desktop, explain how screen sharing works",
        "Desktop, what does ‘stop sharing my screen’ mean?",
        "桌面，读一下上次的回答",
        "Desktop, what time is it?",
        "Desktop, what can you do?",
        "Desktop, what is the weather?",
    ] {
        assert_eq!(route(phrase), Route::Other, "{phrase}");
    }
    for phrase in [
        "Desktop, stop sharing.",
        "Screen, stop sharing",
        "Can you stop sharing my screen?",
        "Desktop, stop sharing my desktop",
        "Could you please stop screen sharing?",
        "Stop sharing this window, please!",
        "桌面，停止共享",
        "可以帮我停止共享屏幕吗？",
        "請停止分享螢幕",
    ] {
        assert_eq!(route(phrase), Route::Stop, "{phrase}");
    }
    for phrase in [
        "Don't stop sharing",
        "Type stop sharing",
        "What does stop sharing mean?",
        "Desktop, type stop sharing",
    ] {
        assert_eq!(route(phrase), Route::Other, "{phrase}");
    }
}

fn selected() -> Call {
    let mut call = fixture();
    call.preview_selection();
    call
}
fn begin(c: &mut Call) {
    c.receive(
        &json!({"type":"turn.created","turn":{"role":"user","id":"request"}}),
        1.,
        &Page::Dashboard,
    );
}
#[test]
fn only_the_matching_user_transcript_can_revoke_before_delegation() {
    let mut call = selected();
    begin(&mut call);
    for (id, role, phrase) in [
        ("request", "assistant", "Stop sharing"),
        ("wrong", "user", "Stop sharing"),
    ] {
        call.receive(
            &json!({"type":"turn.done","turn":{"role":role,"id":id,"transcript":phrase}}),
            2.,
            &Page::Dashboard,
        );
        assert_eq!(call.sharing(), Sharing::Ready);
    }
    call.receive(&json!({"type":"turn.done","turn":{"role":"user","id":"request","transcript":"Stop sharing!"}}),3.,&Page::Dashboard);
    assert_eq!(call.sharing(), Sharing::Off);
    assert!(call.turn.as_ref().unwrap().selection.is_none());
}

fn question() -> (State, Uuid) {
    let mut s = State::new();
    s.focused = true;
    s.visible = true;
    let mut call = selected();
    begin(&mut call);
    call.turn.as_mut().unwrap().phrase = Some("What's on my screen?".into());
    let id = Uuid::new_v4();
    call.share.as_mut().unwrap().question = Some(Question {
        id,
        deadline: 45.,
        image: None,
        lifetime: Arc::new(()),
    });
    s.call = Some(call);
    (s, id)
}

fn still() -> Still {
    Still {
        file: NamedTempFile::new().unwrap(),
        width: 80,
        height: 40,
    }
}

#[test]
fn stop_mute_timeout_hangup_and_new_turn_discard_late_pixels() {
    for why in 0..5 {
        let (mut s, id) = question();
        let (api, rx) = api::test_client();
        s.api = Some(api);
        match why {
            0 => s.share_screen(),
            1 => s.mute_call(true),
            2 => {
                s.poll_call(45.);
            }
            3 => s.end_call(),
            _ => {
                s.call.as_mut().unwrap().receive(
                    &json!({"type":"turn.created","turn":{"role":"user","id":"next"}}),
                    3.,
                    &Page::Dashboard,
                );
            }
        }
        let image = still();
        let path = image.file.path().to_owned();
        assert!(!s.send_still(id, Some(image), 4.));
        assert!(!path.exists());
        assert!(!rx.try_iter().any(|r| r.path.ends_with("/intent")));
    }
}

#[test]
fn a_single_picture_and_question_leave_no_file_and_only_accept_a_spoken_answer() {
    for answer in [true, false] {
        let (mut s, id) = question();
        let (api, rx) = api::test_client();
        s.api = Some(api);
        let image = still();
        let path = image.file.path().to_owned();
        assert!(s.send_still(id, Some(image), 2.));
        assert!(!s.send_still(id, Some(still()), 3.));
        let request = rx.try_recv().unwrap();
        assert!(rx.try_recv().is_err());
        assert_eq!(
            request.body,
            json!({"cli":"codex","model":"gpt-6.3-astra","heard":["What's on my screen?"],"pictures":[{"id":"desktop","width":80,"height":40,"path":path}]})
        );
        assert!(path.exists());
        let result = json!({"for_app":true,"actions":[{"action":if answer {"say"}else{"type"},"text":"Test reply"}]});
        assert!(s.screen_answer(id, Ok(result.clone()), 5.));
        assert!(!s.screen_answer(id, Ok(result), 6.));
        assert!(!path.exists());
        assert_eq!(s.call.as_ref().unwrap().caption == "Test reply", answer);
        assert!(s.model.work.draft.text.is_empty());
    }
}

#[test]
fn sharing_and_caption_controls_work_at_compact_and_regular_sizes() {
    for size in [(760., 480.), (1000., 680.)] {
        let mut rt = app().headless_runtime(size, rune::Env::new(false, 1.));
        rt.update(|s, _| {
            preview::workspace(s);
            s.call = Some(selected());
        });
        rt.frame(0.);
        rt.click("voice-call-captions");
        rt.frame(0.1);
        assert!(rt.state.model.prefs.hide_voice_captions);
        #[cfg(target_os = "macos")]
        {
            rt.click("call-share");
            rt.frame(0.2);
            assert_eq!(rt.state.call.as_ref().unwrap().sharing(), Sharing::Off);
        }
        rt.click("call-end");
        rt.frame(0.3);
        assert!(rt.state.call.is_none());
    }
}
