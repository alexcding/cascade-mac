//! In-process ACP v1 for the built-in agents. One endpoint per running chat.
//! The app-server and stream-json transports already know how to resume, fork,
//! attach files and correlate child turns. Keep that data local and typed.
//! In particular, a gateway credential is never copied into protocol metadata.
use std::{collections::HashMap, sync::Arc};

use super::{
    commands::{self, Turn},
    extensions::{self, permissions, questions},
    ports::updates,
    AcpAgent,
};
use crate::{
    contracts::{
        base::{ApprovalRequestId, TurnId},
        provider::{ProviderSendTurnInput, ProviderSessionStartInput, ProviderTurnStartResult},
        provider_runtime::{ProviderRuntimeEvent, ProviderRuntimeEventBody as Body, RuntimeTurnState},
    },
    provider::{
        adapter::{EventSink, ProviderAdapter, ProviderSessionHandle, SessionCommand, PROVIDER_ADAPTER_RUNTIME_EVENT_BUFFER_CAPACITY},
        process::Spawner,
    },
};
use agent_client_protocol::v1::schema as acp;
use anyhow::{anyhow, bail, ensure, Result};
use tokio::sync::{mpsc, oneshot};

type Reply<T> = oneshot::Sender<Result<T>>;

/// Non-ACP fields (checkpoints, raw provider references, timing, usage and
/// rich tool data) stay with the event for the local history projection.
pub enum Message {
    Update(acp::SessionNotification),
    Permission(acp::RequestPermissionRequest),
    Question(acp::CreateElicitationRequest),
    Finished(acp::PromptResponse),
    Extension,
}

pub struct Frame {
    message: Message,
    metadata: ProviderRuntimeEvent,
}

impl Frame {
    pub fn message(&self) -> &Message {
        &self.message
    }

    /// Whether it is a subagent's: Codex names the parent turn, Claude only the parent thread.
    pub fn is_child(&self) -> bool {
        is_child(&self.metadata)
    }

    /// The runtime event as it came. A payload the ACP message carries may have been moved into it: read it for its kind and
    /// its ids, and `into_runtime` for the whole.
    pub fn runtime(&self) -> &ProviderRuntimeEvent {
        &self.metadata
    }

    pub fn request_id(&self) -> Option<ApprovalRequestId> {
        self.metadata.request_id.as_ref().map(|id| ApprovalRequestId::new(id.as_str()))
    }

    /// Project ACP into the durable event format. Keep the precise stream,
    /// native item type, provider ids and other non-ACP fields alongside it.
    pub fn into_runtime(mut self) -> ProviderRuntimeEvent {
        use acp::SessionUpdate as Update;
        match (self.message, &mut self.metadata.body) {
            (Message::Update(notification), body) => match (notification.update, body) {
                (Update::AgentMessageChunk(chunk) | Update::AgentThoughtChunk(chunk), Body::ContentDelta(delta)) => {
                    if let acp::ContentBlock::Text(text) = chunk.content {
                        delta.delta = text.text;
                    }
                }
                (Update::ToolCall(tool), Body::ItemStarted(item)) => item.data = tool.raw_input,
                (Update::ToolCallUpdate(tool), Body::ItemCompleted(item) | Body::ItemUpdated(item)) => {
                    item.title = tool.fields.title;
                    if let Some(serde_json::Value::String(detail)) = tool.fields.raw_output {
                        item.detail = Some(detail);
                    }
                }
                _ => unreachable!("ACP update and local event must agree"),
            },
            (Message::Permission(request), Body::RequestOpened(open)) => {
                open.args = request.tool_call.fields.raw_input;
                if !request.options.iter().any(|o| o.kind == acp::PermissionOptionKind::AllowAlways) {
                    if let Some(args) = open.args.as_mut().and_then(|a| a.as_object_mut()) {
                        args.insert("sessionApprovalAvailable".into(), false.into());
                    }
                }
            }
            (Message::Question(request), Body::UserInputRequested(ask)) => {
                if let acp::ElicitationMode::Form(form) = request.mode {
                    ask.questions.retain(|q| form.requested_schema.properties.contains_key(&q.id));
                }
            }
            (Message::Finished(result), Body::TurnCompleted(end)) => {
                if result.stop_reason == acp::StopReason::Cancelled && end.state != RuntimeTurnState::Interrupted {
                    end.state = RuntimeTurnState::Cancelled;
                }
            }
            (Message::Extension, _) => {}
            _ => unreachable!("ACP frame and local event must agree"),
        }
        self.metadata
    }
}

struct Pending<T> {
    request: T,
    turn: Option<TurnId>,
    parent: Option<TurnId>,
    child: Option<String>,
}

impl<T> Pending<T> {
    fn matches(&self, turn: Option<&TurnId>, child: Option<&str>) -> bool {
        turn.is_none_or(|id| self.turn.as_ref() == Some(id) || self.parent.as_ref() == Some(id))
            && child.is_none_or(|id| self.child.as_deref() == Some(id))
    }
}

/// A session owns its outstanding replies. A stopped chat cannot answer a
/// request from a replacement agent, even if the two have the same thread id.
pub struct Session {
    agent: AcpAgent,
    opened: acp::NewSessionResponse,
    cli: ProviderSessionHandle,
    events: mpsc::Receiver<ProviderRuntimeEvent>,
    approvals: HashMap<String, Pending<acp::RequestPermissionRequest>>,
    questions: HashMap<String, Pending<acp::CreateElicitationRequest>>,
    changes: permissions::FileChanges,
}

impl Session {
    pub fn open(agent: AcpAgent, transport: &dyn ProviderAdapter, input: ProviderSessionStartInput, spawner: Arc<dyn Spawner>) -> Self {
        let (sink, events) = mpsc::channel(PROVIDER_ADAPTER_RUNTIME_EVENT_BUFFER_CAPACITY);
        let id = acp::SessionId::new(uuid::Uuid::new_v4().to_string());
        let opened = acp::NewSessionResponse::new(id).modes(extensions::modes(agent, input.runtime_mode));
        let cli = transport.start_session(input, sink, spawner);
        Self { agent, opened, cli, events, approvals: HashMap::new(), questions: HashMap::new(), changes: Default::default() }
    }

    pub fn opened(&self) -> &acp::NewSessionResponse {
        &self.opened
    }

    fn check(&self, id: &acp::SessionId) -> Result<()> {
        ensure!(id == &self.opened.session_id, "The request belongs to another chat session");
        Ok(())
    }

    /// The start ACK is for the composer. The ACP prompt response arrives
    /// after its streamed updates, in Frame::message.
    pub fn prompt(
        &self,
        request: acp::PromptRequest,
        mut options: ProviderSendTurnInput,
        steer: bool,
        reply: Reply<ProviderTurnStartResult>,
    ) {
        let input = (|| -> Result<_> {
            self.check(&request.session_id)?;
            ensure!(options.thread_id == self.cli.thread_id, "The message belongs to another chat");
            let mut words = Vec::new();
            for block in request.prompt {
                match block {
                    acp::ContentBlock::Text(text) => words.push(text.text),
                    _ => bail!("Unsupported content block. Pass local attachments through the chat attachment store."),
                }
            }
            options.input = (!words.is_empty()).then(|| words.join("\n"));
            Ok(options)
        })();
        match input {
            Err(error) => {
                let _ = reply.send(Err(error));
            }
            Ok(input) => {
                self.cli.dispatch(if steer {
                    SessionCommand::SteerTurn { input, reply }
                } else {
                    SessionCommand::SendTurn { input, reply }
                });
            }
        }
    }

    pub fn set_mode(&self, request: acp::SetSessionModeRequest, reply: Reply<()>) {
        let mode = self
            .check(&request.session_id)
            .and_then(|_| extensions::runtime_mode(self.agent, &request.mode_id.0).ok_or_else(|| anyhow!("Unsupported permission mode")));
        match mode {
            Ok(mode) => {
                self.cli.dispatch(SessionCommand::SetRuntimeMode { mode, reply });
            }
            Err(error) => {
                let _ = reply.send(Err(error));
            }
        }
    }

    fn withdraw(&mut self, turn: Option<&TurnId>, child: Option<&str>) {
        self.approvals.retain(|_, p| !p.matches(turn, child));
        self.questions.retain(|_, p| !p.matches(turn, child));
    }

    pub fn cancel(&mut self, request: acp::CancelNotification, turn_id: Option<TurnId>, child: Option<String>, reply: Reply<()>) {
        if let Err(error) = self.check(&request.session_id) {
            let _ = reply.send(Err(error));
            return;
        }
        // Claude can interrupt a launcher while its background tasks live
        // on. The CLI explicitly resolves each request it actually cancels.
        if self.agent != AcpAgent::Claude {
            self.withdraw(turn_id.as_ref(), child.as_deref());
        }
        self.cli.dispatch(SessionCommand::InterruptTurn { turn_id, provider_thread_id: child, reply });
    }

    pub fn close(&mut self, request: acp::CloseSessionRequest, reply: Reply<()>) {
        if let Err(error) = self.check(&request.session_id) {
            let _ = reply.send(Err(error));
            return;
        }
        self.approvals.clear();
        self.questions.clear();
        self.cli.dispatch(SessionCommand::Stop { reply });
    }

    pub fn permission(&mut self, request_id: ApprovalRequestId, response: acp::RequestPermissionResponse, reply: Reply<()>) {
        let id = request_id.as_str();
        let decision = self
            .approvals
            .get(id)
            .ok_or_else(|| anyhow!("Unknown pending approval request: {id}"))
            .and_then(|request| permissions::decision(&request.request, response));
        match decision {
            Ok(decision) => {
                self.approvals.remove(id);
                self.cli.dispatch(SessionCommand::RespondToRequest { request_id, decision, reply });
            }
            Err(error) => {
                let _ = reply.send(Err(error));
            }
        }
    }

    pub fn answer(&mut self, request_id: ApprovalRequestId, response: acp::CreateElicitationResponse, reply: Reply<()>) {
        let id = request_id.as_str();
        let answers = self
            .questions
            .get(id)
            .ok_or_else(|| anyhow!("Unknown pending user-input request: {id}"))
            .and_then(|form| questions::answers(&form.request, response));
        match answers {
            Ok(answers) => {
                // The CLI can reject incomplete input and keep the form open.
                // UserInputResolved retires the id after a successful reply.
                self.cli.dispatch(SessionCommand::RespondToUserInput { request_id, answers, reply });
            }
            Err(error) => {
                let _ = reply.send(Err(error));
            }
        }
    }

    pub async fn next(&mut self) -> Option<Frame> {
        loop {
            let mut event = self.events.recv().await?;
            if self.agent == AcpAgent::Codex {
                self.changes.observe(&mut event);
            }
            let id = event.request_id.as_ref().map(|id| id.as_str());
            // The CLI resolves its own requests. A background agent can still
            // be waiting for an answer after its parent's turn has finished.
            let session = &self.opened.session_id;
            let child = is_child(&event);
            let message = match (&mut event.body, id) {
                (Body::RequestOpened(open), Some(id)) => {
                    let call = event
                        .item_id
                        .as_ref()
                        .map(|id| id.as_str())
                        .or_else(|| open.args.as_ref()?.get("toolUseId")?.as_str())
                        .unwrap_or(id)
                        .to_owned();
                    let request = permissions::request(self.agent, session, &call, open);
                    if !request.options.iter().any(|o| o.kind == acp::PermissionOptionKind::AllowOnce) {
                        // No safe interactive choice (e.g. only a policy amendment).
                        self.cli.dispatch(SessionCommand::RespondToRequest {
                            request_id: ApprovalRequestId::new(id),
                            decision: crate::contracts::orchestration::ProviderApprovalDecision::Cancel,
                            reply: oneshot::channel().0,
                        });
                        continue;
                    }
                    self.approvals.insert(
                        id.to_owned(),
                        Pending {
                            request: request.clone(),
                            turn: event.turn_id.clone(),
                            parent: event.parent_turn_id.clone(),
                            child: event.provider_refs.as_ref().and_then(|r| r.provider_thread_id.clone()),
                        },
                    );
                    Message::Permission(request)
                }
                (Body::UserInputRequested(ask), Some(id)) => match questions::form(session, &ask.questions) {
                    Ok(form) => {
                        self.questions.insert(
                            id.to_owned(),
                            Pending {
                                request: form.clone(),
                                turn: event.turn_id.clone(),
                                parent: event.parent_turn_id.clone(),
                                child: event.provider_refs.as_ref().and_then(|r| r.provider_thread_id.clone()),
                            },
                        );
                        Message::Question(form)
                    }
                    Err(error) => {
                        tracing::warn!(%error, "chat: declined an unrepresentable question");
                        self.cli.dispatch(SessionCommand::RespondToUserInput {
                            request_id: ApprovalRequestId::new(id),
                            answers: Default::default(),
                            reply: oneshot::channel().0,
                        });
                        continue;
                    }
                },
                (Body::UserInputResolved(_), Some(id)) => {
                    self.questions.remove(id);
                    Message::Extension
                }
                (Body::RequestResolved(_), Some(id)) => {
                    self.approvals.remove(id);
                    Message::Extension
                }
                (Body::SessionExited(_), _) => {
                    self.approvals.clear();
                    self.questions.clear();
                    Message::Extension
                }
                (Body::TurnCompleted(end), _) if end.state != RuntimeTurnState::Failed && !child => {
                    Message::Finished(updates::result(end.state, end.stop_reason.as_ref().and_then(|s| s.as_deref())))
                }
                _ => match updates::update(self.agent, &mut event) {
                    Some(update) => Message::Update(acp::SessionNotification::new(session.clone(), update)),
                    None => Message::Extension,
                },
            };
            return Some(Frame { message, metadata: event });
        }
    }

    fn command(&mut self, command: SessionCommand) {
        let id = self.opened.session_id.clone();
        let steer = matches!(command, SessionCommand::SteerTurn { .. });
        match command {
            SessionCommand::SendTurn { mut input, reply } if input.attachments.as_ref().is_none_or(Vec::is_empty) => {
                // A command the bridge runs itself (`commands::turn`); the rest is the message.
                match commands::turn(self.agent, input.input.take()) {
                    Turn::Send(text) => {
                        input.input = text;
                        let blocks = input.input.take().into_iter().map(acp::ContentBlock::from).collect();
                        self.prompt(acp::PromptRequest::new(id, blocks), input, false, reply);
                    }
                    Turn::Review(target) => {
                        self.cli.dispatch(SessionCommand::StartReview { target, reply });
                    }
                    Turn::Refuse(message) => {
                        let _ = reply.send(Err(anyhow!(message)));
                    }
                }
            }
            SessionCommand::SendTurn { mut input, reply } | SessionCommand::SteerTurn { mut input, reply } => {
                let blocks = input.input.take().into_iter().map(acp::ContentBlock::from).collect();
                self.prompt(acp::PromptRequest::new(id, blocks), input, steer, reply);
            }
            SessionCommand::SetRuntimeMode { mode, reply } => {
                self.set_mode(acp::SetSessionModeRequest::new(id, extensions::mode_id(self.agent, mode)), reply)
            }
            SessionCommand::RespondToRequest { request_id, decision, reply } => {
                let response = self
                    .approvals
                    .get(request_id.as_str())
                    .ok_or_else(|| anyhow!("Unknown pending approval request: {request_id}"))
                    .and_then(|p| permissions::response(&p.request, decision));
                match response {
                    Ok(response) => self.permission(request_id, response, reply),
                    Err(error) => {
                        let _ = reply.send(Err(error));
                    }
                }
            }
            SessionCommand::RespondToUserInput { request_id, answers, reply } => {
                self.answer(request_id, questions::response(answers), reply)
            }
            SessionCommand::InterruptTurn { turn_id, provider_thread_id, reply } => {
                self.cancel(acp::CancelNotification::new(id), turn_id, provider_thread_id, reply)
            }
            SessionCommand::Stop { reply } => self.close(acp::CloseSessionRequest::new(id), reply),
            SessionCommand::StartReview { .. } => {
                self.cli.dispatch(command);
            }
        }
    }
}

fn is_child(event: &ProviderRuntimeEvent) -> bool {
    event.parent_turn_id.is_some() || event.provider_refs.as_ref().is_some_and(|refs| refs.provider_parent_thread_id.is_some())
}

pub(crate) fn start(
    agent: AcpAgent,
    transport: &dyn ProviderAdapter,
    input: ProviderSessionStartInput,
    events: EventSink,
    spawner: Arc<dyn Spawner>,
) -> ProviderSessionHandle {
    let (commands, mut inbox) = mpsc::unbounded_channel();
    let handle = ProviderSessionHandle::new(input.thread_id.clone(), commands);
    let mut port = Session::open(agent, transport, input, spawner);
    tokio::spawn(async move {
        loop {
            tokio::select! {
                frame = port.next() => {
                    let Some(frame) = frame else { break };
                    let event = frame.into_runtime();
                    // A full output queue must not prevent Stop or a reply from
                    // reaching the CLI. Hold at most one event outside the queue.
                    loop {
                        tokio::select! {
                            permit = events.reserve() => {
                                let Ok(permit) = permit else { return };
                                permit.send(event);
                                break;
                            }
                            command = inbox.recv() => match command {
                                Some(command) => port.command(command),
                                None => return,
                            }
                        }
                    }
                }
                command = inbox.recv() => match command {
                    Some(command) => port.command(command),
                    None => break,
                },
            }
        }
    });
    handle
}

#[cfg(test)]
mod tests;
