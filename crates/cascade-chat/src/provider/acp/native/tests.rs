use super::*;
use crate::contracts::{
    base::ThreadId,
    orchestration::{ProviderApprovalDecision as Decision, ProviderUserInputAnswer as Answer, RuntimeMode},
};
use serde_json::{json, Value};

fn endpoint(agent: AcpAgent) -> (Session, EventSink, mpsc::UnboundedReceiver<SessionCommand>) {
    let (sink, events) = mpsc::channel(8);
    let (commands, inbox) = mpsc::unbounded_channel();
    let opened = acp::NewSessionResponse::new(acp::SessionId::new(uuid::Uuid::new_v4().to_string()))
        .modes(extensions::modes(agent, RuntimeMode::ApprovalRequired));
    let cli = ProviderSessionHandle::new(ThreadId::new("thread"), commands);
    (
        Session { agent, opened, cli, events, approvals: Default::default(), questions: Default::default(), changes: Default::default() },
        sink,
        inbox,
    )
}

fn event(agent: AcpAgent, kind: &str, payload: Value) -> ProviderRuntimeEvent {
    serde_json::from_value(json!({
        "eventId":"event", "provider":agent.provider(), "threadId":"thread", "createdAt":"2026-12-30T10:00:00.000Z",
        "turnId":"turn", "itemId":"item", "requestId":"req", "type":kind, "payload":payload
    }))
    .unwrap()
}

#[tokio::test]
async fn both_agents_stream_typed_chunks_and_tools_without_losing_history_fields() {
    for agent in [AcpAgent::Codex, AcpAgent::Claude] {
        let (mut session, sink, _) = endpoint(agent);
        for (kind, payload, expected) in [
            ("content.delta", json!({"streamKind":"assistant_text","delta":"hello","contentIndex":1}), "agent_message_chunk"),
            ("content.delta", json!({"streamKind":"reasoning_summary_text","delta":"why","summaryIndex":3}), "agent_thought_chunk"),
            ("item.started", json!({"itemType":"command_execution","data":{"command":"ls"}}), "tool_call"),
            (
                "item.completed",
                json!({"itemType":"command_execution","title":"Ran ls","detail":"a.txt","status":"completed"}),
                "tool_call_update",
            ),
        ] {
            let original = event(agent, kind, payload);
            sink.send(original.clone()).await.unwrap();
            let frame = session.next().await.unwrap();
            let Message::Update(update) = frame.message() else { panic!("expected ACP update") };
            assert_eq!(update.session_id, session.opened.session_id);
            assert_eq!(json!(update)["update"]["sessionUpdate"], expected);
            assert_eq!(frame.into_runtime(), original);
        }
    }
}

#[tokio::test]
async fn a_cancel_and_late_approval_affect_only_one_session() {
    let agent = AcpAgent::Codex;
    let (mut a, tx_a, mut first) = endpoint(agent);
    let (mut b, tx_b, mut second) = endpoint(agent);
    let open = event(
        agent,
        "request.opened",
        json!({
            "requestType":"command_execution_approval","args":{"command":"ls","sessionApprovalAvailable":false}
        }),
    );
    tx_a.send(open.clone()).await.unwrap();
    tx_b.send(open.clone()).await.unwrap();
    assert_eq!(a.next().await.unwrap().into_runtime(), open);
    let frame = b.next().await.unwrap();
    let id = frame.request_id().unwrap();
    let Message::Permission(permission) = frame.message() else { panic!("expected an approval") };
    assert_eq!(permission.options.len(), 2);
    let (reply, result) = oneshot::channel();
    a.cancel(acp::CancelNotification::new(b.opened.session_id.clone()), None, None, reply);
    assert!(result.await.unwrap().is_err());
    a.cancel(acp::CancelNotification::new(a.opened.session_id.clone()), Some(TurnId::new("turn")), None, oneshot::channel().0);
    assert!(matches!(first.try_recv(), Ok(SessionCommand::InterruptTurn { .. })));
    let (reply, result) = oneshot::channel();
    a.permission(id.clone(), selected("allow_once"), reply);
    assert!(result.await.unwrap().is_err());
    assert!(first.try_recv().is_err());
    let (reply, result) = oneshot::channel();
    b.permission(id.clone(), selected("allow_for_session"), reply);
    assert!(result.await.unwrap().is_err());
    b.permission(id.clone(), selected("allow_once"), oneshot::channel().0);
    assert!(matches!(second.try_recv(), Ok(SessionCommand::RespondToRequest { decision: Decision::Accept, .. })));
    let (reply, result) = oneshot::channel();
    b.permission(id, selected("allow_once"), reply);
    assert!(result.await.unwrap().is_err());
    assert!(second.try_recv().is_err());
}

#[tokio::test]
async fn forms_keep_multi_select_and_custom_answers_separate() {
    let agent = AcpAgent::Claude;
    let (mut session, tx, mut inbox) = endpoint(agent);
    let original = event(
        agent,
        "user-input.requested",
        json!({"questions":[
            {"id":"a","question":"Where?","header":"One","options":[{"label":"Here","description":"Here"}]},
            {"id":"b","question":"Which?","header":"Two","options":[{"label":"X","description":"X"},{"label":"Y","description":"Y"}],"multiSelect":true}
        ]}),
    );
    tx.send(original.clone()).await.unwrap();
    let frame = session.next().await.unwrap();
    let Message::Question(form) = frame.message() else { panic!("expected a form") };
    assert_eq!(json!(form)["requestedSchema"]["properties"]["b"]["type"], "array");
    let answers =
        [("a".to_string(), Answer::Text("elsewhere".into())), ("b".to_string(), Answer::Many(vec!["X".into(), "Y".into()]))].into();
    let id = frame.request_id().unwrap();
    assert_eq!(frame.into_runtime(), original);
    session.answer(id, questions::response(answers), oneshot::channel().0);
    let SessionCommand::RespondToUserInput { answers, .. } = inbox.try_recv().unwrap() else { panic!("missing CLI reply") };
    assert_eq!(json!(answers), json!({"a":"elsewhere","b":["X","Y"]}));
}

fn selected(id: &'static str) -> acp::RequestPermissionResponse {
    acp::RequestPermissionResponse::new(acp::RequestPermissionOutcome::Selected(acp::SelectedPermissionOutcome::new(id)))
}

#[tokio::test]
async fn codex_never_presents_a_policy_amendment_as_a_session_grant() {
    let agent = AcpAgent::Codex;
    let (mut session, tx, mut inbox) = endpoint(agent);
    tx.send(event(agent,"request.opened",json!({
        "requestType":"command_execution_approval","args":{"availableDecisions":["accept",{"acceptWithExecpolicyAmendment":{}},"cancel"]}
    }))).await.unwrap();
    let frame = session.next().await.unwrap();
    let Message::Permission(permission) = frame.message() else { panic!("expected permission") };
    assert!(permissions::response(permission, Decision::AcceptForSession).is_err());
    let id = frame.request_id().unwrap();
    let Body::RequestOpened(open) = frame.into_runtime().body else { panic!("expected approval card") };
    assert_eq!(open.args.unwrap()["sessionApprovalAvailable"], false);
    session.command(SessionCommand::RespondToRequest { request_id: id, decision: Decision::Decline, reply: oneshot::channel().0 });
    assert!(matches!(inbox.try_recv(), Ok(SessionCommand::RespondToRequest { decision: Decision::Cancel, .. })));
}

#[tokio::test]
async fn codex_command_shows_all_access_and_rejects_oversize_approval() {
    use crate::orchestration::activity_projection::project_provider_runtime_activities;
    let agent = AcpAgent::Codex;
    let (mut session, tx, mut inbox) = endpoint(agent);
    for path in ["/work/out".to_string(), "a".repeat(60_001)] {
        tx.send(event(
            agent,
            "request.opened",
            json!({
                "requestType":"command_execution_approval", "detail":"run tests",
                "args":{"cwd":"/work/repo", "networkApprovalContext":{"host":"example.org","protocol":"https"},
                    "additionalPermissions":{"fileSystem":{"write":[path]}}}
            }),
        ))
        .await
        .unwrap();
        let frame = session.next().await.unwrap();
        let id = frame.request_id().unwrap();
        let event = frame.into_runtime();
        let activity = &project_provider_runtime_activities(&event, None)[0].payload;
        let detail = activity["detail"].as_str().unwrap();
        for expected in ["run tests", "/work/repo", "example.org", "https", "write"] {
            assert!(detail.contains(expected));
        }
        if path.len() < 60_000 {
            assert!(detail.contains(&path));
            assert!(activity["truncated"].is_null());
            session.permission(id, selected("allow_once"), oneshot::channel().0);
            assert!(matches!(inbox.try_recv(), Ok(SessionCommand::RespondToRequest { decision: Decision::Accept, .. })));
        } else {
            assert_eq!(activity["truncated"], true);
            for option in ["allow_once", "allow_for_session"] {
                let (reply, result) = oneshot::channel();
                session.permission(id.clone(), selected(option), reply);
                assert!(result.await.unwrap().is_err());
            }
            assert!(inbox.try_recv().is_err());
        }
    }
}

#[tokio::test]
async fn extra_permissions_without_network_default_to_accept_and_cancel() {
    let agent = AcpAgent::Codex;
    let (mut session, tx, mut inbox) = endpoint(agent);
    tx.send(event(
        agent,
        "request.opened",
        json!({
            "requestType":"command_execution_approval","detail":"build",
            "args":{"additionalPermissions":{"fileSystem":{"write":["/out"]}}}
        }),
    ))
    .await
    .unwrap();
    let frame = session.next().await.unwrap();
    let Message::Permission(request) = frame.message() else { panic!("missing permission") };
    assert_eq!(request.options.iter().map(|o| o.option_id.0.as_ref()).collect::<Vec<_>>(), ["allow_once", "cancel"]);
    session.command(SessionCommand::RespondToRequest {
        request_id: frame.request_id().unwrap(),
        decision: Decision::Decline,
        reply: oneshot::channel().0,
    });
    assert!(matches!(inbox.try_recv(), Ok(SessionCommand::RespondToRequest { decision: Decision::Cancel, .. })));
    let Body::RequestOpened(open) = frame.into_runtime().body else { panic!("missing approval") };
    assert_eq!(open.args.unwrap()["sessionApprovalAvailable"], false);
}

#[tokio::test]
async fn claude_background_requests_survive_parent_completion() {
    let agent = AcpAgent::Claude;
    let (mut session, tx, mut inbox) = endpoint(agent);
    tx.send(event(agent, "request.opened", json!({"requestType":"command_execution_approval","detail":"ls"}))).await.unwrap();
    let approval = session.next().await.unwrap().request_id().unwrap();
    let mut ask = event(agent, "user-input.requested", json!({"questions":[{"id":"q","header":"Color","question":"Which?","options":[]}]}));
    ask.request_id = Some(serde_json::from_value(json!("form")).unwrap());
    ask.parent_turn_id = ask.turn_id.take();
    ask.turn_id = Some(TurnId::new("child"));
    tx.send(ask).await.unwrap();
    let form = session.next().await.unwrap().request_id().unwrap();
    session.cancel(acp::CancelNotification::new(session.opened.session_id.clone()), Some(TurnId::new("turn")), None, oneshot::channel().0);
    assert!(matches!(inbox.try_recv(), Ok(SessionCommand::InterruptTurn { .. })));
    tx.send(event(agent, "turn.completed", json!({"state":"interrupted"}))).await.unwrap();
    assert!(matches!(session.next().await.unwrap().message(), Message::Finished(_)));
    session.permission(approval, selected("allow-once"), oneshot::channel().0);
    assert!(matches!(inbox.try_recv(), Ok(SessionCommand::RespondToRequest { decision: Decision::Accept, .. })));
    session.answer(form, questions::response([("q".into(), Answer::Text("blue".into()))].into()), oneshot::channel().0);
    assert!(matches!(inbox.try_recv(), Ok(SessionCommand::RespondToUserInput { .. })));
}

#[tokio::test]
async fn codex_file_approval_without_reason_shows_root_and_correlated_paths() {
    use crate::orchestration::activity_projection::project_provider_runtime_activities;
    let agent = AcpAgent::Codex;
    let (mut session, tx, mut inbox) = endpoint(agent);
    tx.send(event(
        agent,
        "item.started",
        json!({
            "itemType":"file_change","data":{"item":{"changes":[
                {"kind":{"type":"update","movePath":"/work/new"},"path":"/work/old"},
                {"kind":{"type":"delete"},"path":"/work/tmp"}
            ]}}
        }),
    ))
    .await
    .unwrap();
    session.next().await.unwrap();
    tx.send(event(
        agent,
        "request.opened",
        json!({
            "requestType":"file_change_approval","args":{"grantRoot":"/work"}
        }),
    ))
    .await
    .unwrap();
    let approval = session.next().await.unwrap().into_runtime();
    let projected = project_provider_runtime_activities(&approval, None);
    let detail = projected[0].payload["detail"].as_str().unwrap();
    for part in ["Requested root: /work", "/work/old", "/work/new", "delete /work/tmp"] {
        assert!(detail.contains(part));
    }
    tx.send(event(agent, "item.completed", json!({"itemType":"file_change"}))).await.unwrap();
    session.next().await.unwrap();
    tx.send(event(agent, "request.opened", json!({"requestType":"file_change_approval","detail":"needed"}))).await.unwrap();
    drop(tx);
    assert!(session.next().await.is_none());
    assert!(matches!(inbox.try_recv(), Ok(SessionCommand::RespondToRequest { decision: Decision::Cancel, .. })));
}

fn typed(text: &str) -> ProviderSendTurnInput {
    ProviderSendTurnInput {
        thread_id: ThreadId::new("thread"),
        input: Some(text.into()),
        attachments: None,
        skills: None,
        mentions: None,
        model_selection: None,
        interaction_mode: None,
    }
}

/// A command the bridge runs reaches the CLI as itself, not as words; one it refuses reaches nothing.
#[tokio::test]
async fn the_bridge_runs_its_commands() {
    use crate::contracts::orchestration::ProviderReviewTarget as Target;
    let (mut codex, _sink, mut cli) = endpoint(AcpAgent::Codex);
    codex.command(SessionCommand::SendTurn { input: typed("/review-branch main"), reply: oneshot::channel().0 });
    assert!(matches!(cli.try_recv(), Ok(SessionCommand::StartReview { target: Target::BaseBranch { branch }, .. }) if branch == "main"));
    let (reply, result) = oneshot::channel();
    codex.command(SessionCommand::SendTurn { input: typed("/review-commit"), reply });
    assert_eq!(result.await.unwrap().unwrap_err().to_string(), "Command \"/review-commit\" requires commit sha.");
    codex.command(SessionCommand::SendTurn { input: typed("/init"), reply: oneshot::channel().0 });
    assert!(matches!(cli.try_recv(), Ok(SessionCommand::SendTurn { input, .. }) if input.input.as_deref().is_some_and(|t| t.starts_with("Generate a file named AGENTS.md"))));
    assert!(cli.try_recv().is_err());

    let (mut claude, _sink, mut cli) = endpoint(AcpAgent::Claude);
    let (reply, result) = oneshot::channel();
    claude.command(SessionCommand::SendTurn { input: typed("/clear"), reply });
    assert!(result.await.unwrap().is_err());
    claude.command(SessionCommand::SendTurn { input: typed("/context"), reply: oneshot::channel().0 });
    assert!(matches!(cli.try_recv(), Ok(SessionCommand::SendTurn { input, .. }) if input.input.as_deref() == Some("/context")));
}

/// Claude names a subagent's events only by their thread: its turn ending is not the prompt's answer, the parent's is.
#[tokio::test]
async fn a_subagents_turn_ending_is_not_the_prompts_answer() {
    let agent = AcpAgent::Claude;
    let (mut session, sink, _) = endpoint(agent);
    let mut child = event(agent, "turn.completed", json!({"state":"completed"}));
    child.provider_refs = Some(crate::contracts::provider_runtime::ProviderRefs {
        provider_thread_id: Some("agent-1".into()),
        provider_parent_thread_id: Some("thread".into()),
        ..Default::default()
    });
    sink.send(child.clone()).await.unwrap();
    let frame = session.next().await.unwrap();
    assert!(frame.is_child());
    assert!(!matches!(frame.message(), Message::Finished(_)));
    assert_eq!(frame.into_runtime(), child);
    sink.send(event(agent, "turn.completed", json!({"state":"completed"}))).await.unwrap();
    let frame = session.next().await.unwrap();
    assert!(!frame.is_child());
    assert!(matches!(frame.message(), Message::Finished(result) if result.stop_reason == acp::StopReason::EndTurn));
}
