//! Codex over ACP, through `codex-acp`. A session is one task, as with today's driver
//! (`codex/adapter.rs`): it owns the process, takes [`SessionCommand`]s and what the agent says in
//! turn, and tells the sink.
//!
//! ACP has no turn of its own: a turn here is one `session/prompt`, from when it is sent until it is
//! answered, under an id made for it. What ACP cannot say (plan mode, a review) is handed back with
//! the conversation, for today's driver to go on with ([`HandOver`]).

use std::{
    collections::VecDeque,
    path::PathBuf,
    sync::Arc,
    time::Duration,
};

use agent_client_protocol::Error;
use anyhow::{anyhow, Result};
use serde_json::{json, Value};
use tokio::{
    sync::{mpsc, oneshot},
    time::{sleep_until, Instant},
};

use super::{
    connection::{describe, is_gone, AcpConnection, AcpIncoming, Answer},
    events::{AcpEvents, Told},
    permissions::Approval,
};
use crate::{
    contracts::{
        base::{now_iso, EventId, RuntimeItemId, RuntimeRequestId, TurnId},
        orchestration::{ChatAttachment, ProviderApprovalDecision, ProviderInteractionMode, ProviderKind, RuntimeMode},
        provider::{ProviderSendTurnInput, ProviderSessionStartInput, ProviderTurnStartResult},
        provider_runtime::*,
    },
    provider::{
        adapter::{EventSink, SessionCommand},
        attachment_projection::{append_file_attachments_prompt_block, resolve_provider_attachment_path, ProjectedAttachments, StoredAttachment},
        claude::adapter::base64_encode,
        codex::{
            adapter::codex_model_selection_overrides,
            app_server_manager::{format_codex_thread_resume_error, normalize_codex_model_slug, read_resume_cursor_thread_id},
        },
        process::{SpawnSpec, Spawner},
    },
};

/// The program Codex is driven through, and how a person gets it.
pub const PROGRAM: &str = "codex-acp";
pub const INSTALL: &str = "npm install -g @agentclientprotocol/codex-acp@2.18.0";
/// How long a stopped turn may take to end before the agent is taken to be stuck.
const STOP_TIMEOUT: Duration = Duration::from_secs(20);
/// `ResourceNotFound`: a conversation the agent does not have.
const NOT_FOUND: i32 = -32002;
const AUTH_REQUIRED: i32 = -32000;
const STOPPED: &str = "The chat was stopped before Codex took this message.";

/// The adapter's name for what a runtime mode allows; `None` for one it has no equal of. Codex's
/// "ask before everything" (`untrusted`) is one the adapter cannot ask for: its `read-only` leaves
/// it to Codex when to ask, which is less often.
pub fn permission_mode(mode: RuntimeMode) -> Option<&'static str> {
    match mode {
        RuntimeMode::ApprovalRequired => None,
        RuntimeMode::Auto => Some("agent"),
        RuntimeMode::FullAccess => Some(FULL_ACCESS),
    }
}
const FULL_ACCESS: &str = "agent-full-access";

/// Whether `command` asks for what only today's driver does.
pub fn needs_native(command: &SessionCommand) -> bool {
    let plans = |input: &ProviderSendTurnInput| input.interaction_mode.is_some_and(|mode| mode != ProviderInteractionMode::Default);
    match command {
        SessionCommand::SendTurn { input, .. } | SessionCommand::SteerTurn { input, .. } => plans(input),
        SessionCommand::StartReview { .. } => true,
        _ => false,
    }
}

/// A session that ended for today's driver to go on with.
pub struct HandOver {
    pub command: SessionCommand,
    /// The conversation, as either driver reads it.
    pub cursor: Value,
}

#[derive(Clone, Debug)]
pub struct CodexAcpAdapter {
    attachments_dir: PathBuf,
}

/// A session's events, with what every one of them carries.
struct Out {
    sink: EventSink,
    input: ProviderSessionStartInput,
}

impl Out {
    async fn tell(&self, turn_id: Option<TurnId>, item: Option<String>, request: Option<String>, body: ProviderRuntimeEventBody) {
        let event = ProviderRuntimeEvent {
            event_id: EventId::new(uuid::Uuid::new_v4().to_string()),
            provider: ProviderKind::Codex.into(),
            provider_instance_id: self.input.provider_instance_id.clone(),
            thread_id: self.input.thread_id.clone(),
            created_at: now_iso(),
            turn_id,
            parent_turn_id: None,
            item_id: item.map(RuntimeItemId::new),
            request_id: request.map(RuntimeRequestId::new),
            lifecycle_generation: self.input.lifecycle_generation.clone(),
            provider_refs: None,
            raw: None,
            body,
        };
        let _ = self.sink.send(event).await;
    }

    async fn state(&self, state: RuntimeSessionState, reason: &str) {
        let body = SessionStateChangedPayload { state, reason: Some(reason.into()), detail: None };
        self.tell(None, None, None, ProviderRuntimeEventBody::SessionStateChanged(body)).await;
    }

    async fn exited(&self, kind: RuntimeSessionExitKind, reason: String) {
        let body = SessionExitedPayload { reason: Some(reason), recoverable: None, exit_kind: Some(kind) };
        self.tell(None, None, None, ProviderRuntimeEventBody::SessionExited(body)).await;
    }
}

/// Answers a command with why it cannot be done.
fn refuse(command: SessionCommand, why: &str) {
    let error = || anyhow!(why.to_owned());
    match command {
        SessionCommand::SendTurn { reply, .. } | SessionCommand::SteerTurn { reply, .. } | SessionCommand::StartReview { reply, .. } => {
            let _ = reply.send(Err(error()));
        }
        SessionCommand::InterruptTurn { reply, .. }
        | SessionCommand::RespondToRequest { reply, .. }
        | SessionCommand::RespondToUserInput { reply, .. }
        | SessionCommand::SetRuntimeMode { reply, .. } => {
            let _ = reply.send(Err(error()));
        }
        SessionCommand::Stop { reply } => {
            let _ = reply.send(Ok(()));
        }
    }
}

type Commands = mpsc::UnboundedReceiver<SessionCommand>;
type TurnReply = oneshot::Sender<Result<ProviderTurnStartResult>>;

struct Turn {
    id: TurnId,
    /// The prompt's answer, which ends the turn. `None` for one the agent began by itself (a
    /// command it left running came back), which ends when the agent says it is idle.
    prompt: Option<Answer>,
}

struct Session {
    connection: AcpConnection,
    out: Out,
    attachments_dir: PathBuf,
    id: String,
    /// `configOptions`, as the agent last gave them.
    options: Vec<Value>,
    /// The permission mode the session runs in, and the one its next turn is to.
    mode: &'static str,
    wanted_mode: &'static str,
    events: AcpEvents,
    turn: Option<Turn>,
    last_turn: Option<TurnId>,
    approvals: Vec<Approval>,
    /// When a turn that was stopped must have ended.
    stop_by: Option<Instant>,
    /// Messages meant for a turn that could no longer take them: each is one of its own next.
    next: VecDeque<(ProviderSendTurnInput, TurnReply)>,
    steers: mpsc::UnboundedSender<Steered>,
    /// Who asked for the session to stop.
    stopped: Option<oneshot::Sender<Result<()>>>,
    halted: bool,
}

/// `_session/steering`'s answer.
struct Steered {
    input: ProviderSendTurnInput,
    reply: TurnReply,
    turn: TurnId,
    answer: Result<Value, Error>,
}

impl CodexAcpAdapter {
    pub fn new(attachments_dir: impl Into<PathBuf>) -> Self {
        Self { attachments_dir: attachments_dir.into() }
    }

    /// Runs a session until it ends or `commands` does, `first` before anything else asked.
    pub async fn run(
        &self,
        input: ProviderSessionStartInput,
        sink: EventSink,
        spawner: Arc<dyn Spawner>,
        first: SessionCommand,
        commands: &mut Commands,
    ) -> Option<HandOver> {
        let out = Out { sink, input };
        out.state(RuntimeSessionState::Starting, "Starting Codex over ACP").await;
        let (steers, mut steered) = mpsc::unbounded_channel();
        // A chat deleted or stopped while its agent starts does not wait for it.
        let mut early = VecDeque::from([first]);
        let opened = {
            let opening = self.open(&out, spawner);
            tokio::pin!(opening);
            loop {
                tokio::select! {
                    opened = &mut opening => break Some(opened),
                    command = commands.recv() => match command {
                        Some(command @ SessionCommand::Stop { .. }) => { early.push_back(command); break None }
                        Some(command) => early.push_back(command),
                        None => break None,
                    }
                }
            }
        };
        let mut session = match opened {
            Some(Ok((connection, id, options, mode))) => Session {
                connection,
                attachments_dir: self.attachments_dir.clone(),
                id,
                options,
                mode,
                wanted_mode: mode,
                events: AcpEvents::default(),
                turn: None,
                last_turn: None,
                approvals: Vec::new(),
                stop_by: None,
                next: VecDeque::new(),
                steers,
                stopped: None,
                halted: false,
                out,
            },
            Some(Err(why)) => {
                early.into_iter().for_each(|command| refuse(command, &why));
                out.exited(RuntimeSessionExitKind::Error, why).await;
                return None;
            }
            None => {
                out.exited(RuntimeSessionExitKind::Graceful, "Session stopped".into()).await;
                early.into_iter().for_each(|command| refuse(command, "The session was stopped."));
                return None;
            }
        };
        session.out.state(RuntimeSessionState::Ready, &format!("Connected to thread {}", session.id)).await;
        let started = SessionStartedPayload { message: Some(format!("Codex session ready for thread {}", session.id)), resume: None };
        session.out.tell(None, None, None, ProviderRuntimeEventBody::SessionStarted(started)).await;
        for command in early {
            match session.command(command).await {
                Next::Go => {}
                Next::Stopped | Next::Halted => return session.end(None, commands).await,
                Next::HandOver(command) => return session.hand_over(command).await,
            }
        }
        loop {
            let stop_by = session.stop_by;
            let answer = async {
                match session.turn.as_mut().and_then(|turn| turn.prompt.as_mut()) {
                    Some(prompt) => prompt.await,
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                incoming = session.connection.incoming.recv() => match incoming {
                    Some(AcpIncoming::Closed(why)) => return session.lost(why, commands).await,
                    Some(incoming) => session.hear(incoming).await,
                    None => return session.lost("the connection ended".into(), commands).await,
                },
                answer = answer => {
                    // What was said before the answer is said within the turn.
                    while let Ok(incoming) = session.connection.incoming.try_recv() {
                        if let AcpIncoming::Closed(why) = incoming { return session.lost(why, commands).await }
                        session.hear(incoming).await;
                    }
                    if answer.as_ref().is_err_and(is_gone) {
                        let why = session.connection.last_words().await;
                        return session.lost(why, commands).await;
                    }
                    session.finish(answer).await;
                }
                Some(answer) = steered.recv() => session.steered(answer).await,
                command = commands.recv() => match command {
                    None => return session.end(None, commands).await,
                    Some(command) => match session.command(command).await {
                        Next::Go => {}
                        Next::Stopped | Next::Halted => return session.end(None, commands).await,
                        Next::HandOver(command) => return session.hand_over(command).await,
                    }
                },
                _ = async { sleep_until(stop_by.expect("only polled with one")).await }, if stop_by.is_some() => {
                    return session.end(Some("Codex did not stop when it was told to, so it was ended.".into()), commands).await;
                }
            }
        }
    }

    /// Starts the agent and opens the conversation, in the permission mode asked for.
    async fn open(
        &self,
        out: &Out,
        spawner: Arc<dyn Spawner>,
    ) -> Result<(AcpConnection, String, Vec<Value>, &'static str), String> {
        let input = &out.input;
        let mode = permission_mode(input.runtime_mode).ok_or("This permission mode is not offered over ACP.")?;
        let codex = input.provider_options.as_ref().and_then(|options| options.codex.clone()).unwrap_or_default();
        let mut env: Vec<(String, String)> = codex.environment.unwrap_or_default().into_iter().collect();
        // The person's own Codex, not the one the adapter brings.
        env.push(("CODEX_PATH".into(), codex.binary_path.unwrap_or_else(|| "codex".into())));
        let spec = SpawnSpec { program: PROGRAM.into(), args: vec![], cwd: input.cwd.clone().map(Into::into), env, env_remove: vec![] };
        let connection = AcpConnection::open(spawner, &spec).await.map_err(|error| {
            let missing = error.kind() == std::io::ErrorKind::NotFound && !error.to_string().starts_with("Working directory");
            if missing {
                format!("Codex chats are set to use ACP, but {PROGRAM} is not installed. Install it with `{INSTALL}`, or turn off \"Use ACP for Codex chats\" in Settings → Integrations.")
            } else {
                format!("Failed to start {PROGRAM}: {error}")
            }
        })?;
        match Self::open_conversation(&connection, input, mode).await {
            Ok((id, options)) => Ok((connection, id, options, mode)),
            Err(error) => {
                let mut why = describe(&error);
                let mut connection = connection;
                if is_gone(&error) {
                    why = format!("{PROGRAM} ended while it was starting: {}", connection.last_words().await);
                }
                connection.stop().await;
                if i32::from(error.code) == AUTH_REQUIRED {
                    why = "Codex is not signed in. Run `codex login` in a terminal, then send the message again.".into();
                }
                let conversation = read_resume_cursor_thread_id(input.resume_cursor.as_ref()).unwrap_or_default();
                Err(format_codex_thread_resume_error(&why, &conversation))
            }
        }
    }

    async fn open_conversation(connection: &AcpConnection, input: &ProviderSessionStartInput, mode: &str) -> Result<(String, Vec<Value>), Error> {
        let client = json!({ "name": "cascade", "title": "Cascade", "version": env!("CARGO_PKG_VERSION") });
        let capabilities = json!({ "session": { "tokenUsage": {} } });
        let hello = connection
            .request("initialize", json!({ "protocolVersion": 1, "clientInfo": client, "clientCapabilities": capabilities }))
            .await?;
        if hello["protocolVersion"] != 1 {
            return Err(Error::internal_error().data(json!({ "details": format!("{PROGRAM} speaks another version of ACP. Update it with `{INSTALL}`.") })));
        }
        let servers: Vec<Value> = input
            .agent_gateway
            .iter()
            .map(|gateway| {
                let token = json!({ "name": "Authorization", "value": format!("Bearer {}", gateway.bearer_token) });
                json!({ "type": "http", "name": gateway.name, "url": gateway.url, "headers": [token] })
            })
            .collect();
        let open = |method: &'static str, from: Option<String>| {
            let mut params = json!({ "cwd": input.cwd, "mcpServers": servers });
            if let Some(from) = from {
                params["sessionId"] = json!(from);
            }
            connection.request(method, params)
        };
        let source = read_resume_cursor_thread_id(input.fork_source_resume_cursor.as_ref());
        let own = read_resume_cursor_thread_id(input.resume_cursor.as_ref());
        let (session, resumed) = match (source, own) {
            (Some(source), _) => (open("session/fork", Some(source)).await?, None),
            (None, Some(own)) => match open("session/resume", Some(own.clone())).await {
                // As today's driver: a conversation that is gone is begun again.
                Err(error) if i32::from(error.code) == NOT_FOUND => {
                    tracing::warn!(conversation = %own, "chat: Codex has no such conversation over ACP; a new one was started");
                    (open("session/new", None).await?, None)
                }
                answer => (answer?, Some(own)),
            },
            _ => (open("session/new", None).await?, None),
        };
        let id = resumed
            .or_else(|| session["sessionId"].as_str().filter(|id| !id.is_empty()).map(str::to_owned))
            .ok_or_else(|| Error::internal_error().data(json!({ "details": format!("{PROGRAM} opened no conversation.") })))?;
        // The adapter picks a mode of its own, or the one the conversation was left in.
        connection.request("session/set_mode", json!({ "sessionId": id, "modeId": mode })).await?;
        Ok((id, session["configOptions"].as_array().cloned().unwrap_or_default()))
    }
}

enum Next {
    Go,
    Stopped,
    /// A turn was stopped that only the agent's end stops.
    Halted,
    HandOver(SessionCommand),
}

impl Session {
    fn cursor(&self) -> Value {
        json!({ "threadId": self.id })
    }

    /// The turn an event belongs to: the one at work, else the last, whose words may come late.
    fn turn_id(&self) -> Option<TurnId> {
        self.turn.as_ref().map(|turn| turn.id.clone()).or_else(|| self.last_turn.clone())
    }

    async fn tell_all(&mut self, told: Vec<Told>) {
        for (item, body) in told {
            self.out.tell(self.turn_id(), item, None, body).await;
        }
    }

    async fn hear(&mut self, incoming: AcpIncoming) {
        match incoming {
            AcpIncoming::Update(params) => {
                // Another conversation's (a subagent's) is not this chat's to tell.
                if params["sessionId"] != self.id.as_str() {
                    return;
                }
                let update = &params["update"];
                match update["sessionUpdate"].as_str() {
                    Some("config_option_update") => self.take_options(update),
                    Some("session_info_update") => self.status(update["_meta"]["codex"]["threadStatus"]["type"].as_str()).await,
                    _ => {
                        let mut told = self.events.read(update);
                        if self.turn.is_none() {
                            // Nothing more will say that it is over.
                            self.events.end_said(&mut told);
                        }
                        self.tell_all(told).await;
                    }
                }
            }
            AcpIncoming::Permission { params, responder } => {
                let known = params["toolCall"]["toolCallId"].as_str().and_then(|id| self.events.call(id));
                let (approval, shown) = Approval::read(&params, responder, known);
                if shown.detail.is_none() {
                    // A subagent's tool: its calls are told to no client but the adapter's own editor.
                    // What cannot be shown is not the person's to allow.
                    let message = "Codex asked to use a tool without saying which one, as it does for a subagent over ACP. It was not allowed.".to_owned();
                    let _ = approval.answer(ProviderApprovalDecision::Decline);
                    let warning = RuntimeWarningPayload { message, detail: None };
                    self.out.tell(self.turn_id(), None, None, ProviderRuntimeEventBody::RuntimeWarning(warning)).await;
                    return;
                }
                self.out.tell(self.turn_id(), None, Some(approval.id.to_string()), ProviderRuntimeEventBody::RequestOpened(shown)).await;
                self.approvals.push(approval);
            }
            AcpIncoming::Closed(_) => {}
        }
    }

    /// Codex may begin a turn nobody asked for, when a command it left running ends. It says so only
    /// in its status.
    async fn status(&mut self, status: Option<&str>) {
        let own = self.turn.as_ref().map(|turn| turn.prompt.is_none());
        match (status, own) {
            (Some("active"), None) => self.begin(None).await,
            (Some(status), Some(true)) if status != "active" => {
                let state = if status == "idle" { RuntimeTurnState::Completed } else { RuntimeTurnState::Failed };
                self.end_turn(state, None, None).await;
                self.send_next().await;
            }
            _ => {}
        }
    }

    async fn begin(&mut self, prompt: Option<Answer>) {
        let id = TurnId::new(uuid::Uuid::new_v4().to_string());
        self.turn = Some(Turn { id: id.clone(), prompt });
        let started = TurnStartedPayload { model: self.chosen("model"), effort: self.chosen("reasoning_effort") };
        self.out.tell(Some(id), None, None, ProviderRuntimeEventBody::TurnStarted(started)).await;
    }

    /// The prompt was answered: the turn is over.
    async fn finish(&mut self, answer: Result<Value, Error>) {
        match answer {
            Ok(answer) => {
                let reason = answer["stopReason"].as_str().unwrap_or("end_turn").to_owned();
                let state = if reason == "cancelled" { RuntimeTurnState::Interrupted } else { RuntimeTurnState::Completed };
                self.end_turn(state, Some(reason), None).await;
            }
            Err(_) if self.stop_by.is_some() => self.end_turn(RuntimeTurnState::Interrupted, None, None).await,
            Err(error) => {
                let message = describe(&error);
                let payload = RuntimeErrorPayload { message: message.clone(), class: Some(RuntimeErrorClass::ProviderError), detail: None };
                self.out.tell(self.turn_id(), None, None, ProviderRuntimeEventBody::RuntimeError(payload)).await;
                self.end_turn(RuntimeTurnState::Failed, None, Some(message)).await;
            }
        }
        self.send_next().await;
    }

    async fn send_next(&mut self) {
        if let Some((input, reply)) = self.next.pop_front() {
            self.send_turn(input, reply).await;
        }
    }

    async fn end_turn(&mut self, state: RuntimeTurnState, reason: Option<String>, error_message: Option<String>) {
        self.settle_approvals().await;
        let mut told = Vec::new();
        self.events.end_said(&mut told);
        if state != RuntimeTurnState::Completed {
            self.events.end_calls(&mut told);
        }
        self.tell_all(told).await;
        self.stop_by = None;
        let Some(turn) = self.turn.take() else { return };
        self.last_turn = Some(turn.id.clone());
        let completed = TurnCompletedPayload {
            state,
            context_compacted: None,
            stop_reason: reason.map(Some),
            usage: None,
            model_usage: None,
            token_accounting_version: None,
            main_loop_tokens: None,
            total_cost_usd: None,
            cumulative_cost_usd: None,
            error_message,
        };
        self.out.tell(Some(turn.id), None, None, ProviderRuntimeEventBody::TurnCompleted(completed)).await;
    }

    async fn resolve(&mut self, approval: Approval, decision: ProviderApprovalDecision) -> Result<(), String> {
        let (id, request_type) = (approval.id.to_string(), approval.kind);
        let answered = approval.answer(decision);
        let decision = serde_json::to_value(decision).ok().and_then(|decision| decision.as_str().map(str::to_owned));
        let body = RequestResolvedPayload { request_type, decision, resolution: None };
        self.out.tell(self.turn_id(), None, Some(id), ProviderRuntimeEventBody::RequestResolved(body)).await;
        answered
    }

    async fn settle_approvals(&mut self) {
        for approval in std::mem::take(&mut self.approvals) {
            let _ = self.resolve(approval, ProviderApprovalDecision::Cancel).await;
        }
    }

    async fn command(&mut self, command: SessionCommand) -> Next {
        if self.turn.is_none() && needs_native(&command) {
            return Next::HandOver(command);
        }
        match command {
            SessionCommand::SendTurn { reply, .. } if self.turn.is_some() => {
                let _ = reply.send(Err(anyhow!("Codex is still working on the last message.")));
            }
            SessionCommand::SendTurn { input, reply } => self.send_turn(input, reply).await,
            // Sent into the turn it would be worked on with leave to change things.
            command @ SessionCommand::SteerTurn { .. } if needs_native(&command) => {
                refuse(command, "Plan mode can start once Codex has finished.");
            }
            SessionCommand::SteerTurn { input, reply } => self.steer(input, reply).await,
            SessionCommand::StartReview { reply, .. } => {
                let _ = reply.send(Err(anyhow!("A review can start once Codex has finished.")));
            }
            SessionCommand::InterruptTurn { provider_thread_id: Some(_), reply, .. } => {
                let _ = reply.send(Err(anyhow!("One subagent cannot be stopped by itself over ACP. Stop the chat's turn.")));
            }
            SessionCommand::InterruptTurn { reply, .. } => {
                let _ = reply.send(self.interrupt().await);
            }
            SessionCommand::RespondToRequest { request_id, decision, reply } => {
                let at = self.approvals.iter().position(|approval| approval.id == request_id);
                let result = match at {
                    Some(at) => self.respond(at, decision).await,
                    None => Err(anyhow!("Unknown pending approval request: {request_id}")),
                };
                let _ = reply.send(result);
            }
            SessionCommand::RespondToUserInput { request_id, reply, .. } => {
                let _ = reply.send(Err(anyhow!("Unknown pending user-input request: {request_id}")));
            }
            SessionCommand::SetRuntimeMode { mode, reply } => {
                let _ = reply.send(match permission_mode(mode) {
                    Some(mode) => {
                        self.wanted_mode = mode;
                        Ok(())
                    }
                    None => Err(anyhow!("This permission mode needs the chat's session to start again.")),
                });
            }
            SessionCommand::Stop { reply } => {
                // Answered once the process is gone, which `end` waits for.
                self.next.clear();
                self.stopped = Some(reply);
                return Next::Stopped;
            }
        }
        if self.halted { Next::Halted } else { Next::Go }
    }

    async fn respond(&mut self, at: usize, decision: ProviderApprovalDecision) -> Result<()> {
        let approval = self.approvals.remove(at);
        let lifts = decision == ProviderApprovalDecision::AcceptForSession && approval.widens();
        let ends = decision == ProviderApprovalDecision::Cancel && !approval.widens();
        self.resolve(approval, decision).await.map_err(|why| anyhow!(why))?;
        if lifts {
            // As today's driver: from the next turn on nothing is asked, and what waits is allowed.
            self.wanted_mode = FULL_ACCESS;
            let (lifted, kept) = std::mem::take(&mut self.approvals).into_iter().partition(Approval::widens);
            self.approvals = kept;
            let lifted: Vec<Approval> = lifted;
            for approval in lifted {
                self.resolve(approval, decision).await.map_err(|why| anyhow!(why))?;
            }
        }
        if ends { self.interrupt().await } else { Ok(()) }
    }

    async fn interrupt(&mut self) -> Result<()> {
        let Some(turn) = &self.turn else { return Ok(()) };
        let asked = turn.prompt.is_some();
        // The adapter stops only what it was asked for: one Codex began by itself goes on through a
        // cancel, so the agent is ended with it. The next message opens the conversation again.
        self.halted = !asked;
        // What waited to be said after this turn is not said either.
        self.end_waiting(STOPPED);
        // An agent waiting for an answer would not hear that it is to stop.
        self.settle_approvals().await;
        if asked {
            self.connection.notify("session/cancel", json!({ "sessionId": self.id })).map_err(|error| anyhow!(describe(&error)))?;
            self.stop_by.get_or_insert_with(|| Instant::now() + STOP_TIMEOUT);
        }
        Ok(())
    }

    fn option(&self, id: &str) -> Option<&Value> {
        self.options.iter().find(|option| option["id"] == id)
    }

    fn chosen(&self, id: &str) -> Option<String> {
        self.option(id)?["currentValue"].as_str().map(str::to_owned)
    }

    fn offers(&self, id: &str, value: &str) -> bool {
        self.option(id).and_then(|option| option["options"].as_array()).is_some_and(|all| all.iter().any(|one| one["value"] == value))
    }

    fn take_options(&mut self, from: &Value) {
        if let Some(options) = from["configOptions"].as_array() {
            self.options = options.clone();
        }
    }

    async fn set_option(&mut self, id: &str, value: &str) -> Result<()> {
        if self.option(id).is_some_and(|option| option["currentValue"] == value) {
            return Ok(());
        }
        let asked = self.connection.request("session/set_config_option", json!({ "sessionId": self.id, "configId": id, "value": value })).await;
        // Its answer says only "Invalid params".
        let answer = asked.map_err(|error| anyhow!("Codex would not take \"{value}\" for {}: {}", id.replace(['_', '-'], " "), describe(&error)))?;
        self.take_options(&answer);
        Ok(())
    }

    /// The message as ACP content, once the session is set as the message asks.
    async fn prepare(&mut self, input: &ProviderSendTurnInput) -> Result<Vec<Value>> {
        let prompt = self.prompt(input)?;
        if self.mode != self.wanted_mode {
            let mode = json!({ "sessionId": self.id, "modeId": self.wanted_mode });
            self.connection.request("session/set_mode", mode).await.map_err(|error| anyhow!("Codex would not change its permissions: {}", describe(&error)))?;
            self.mode = self.wanted_mode;
        }
        // Plan mode is today's driver's, and may have been left on in the conversation.
        if self.option("collaboration_mode").is_some() {
            self.set_option("collaboration_mode", "default").await?;
        }
        let wanted = codex_model_selection_overrides(input.model_selection.as_ref());
        if let Some(model) = normalize_codex_model_slug(wanted.model.as_deref()) {
            self.set_option("model", &model).await?;
        }
        if let Some(effort) = &wanted.effort {
            self.set_option("reasoning_effort", effort).await?;
        }
        // A speed the model does not have is left out, as Codex itself passes over it.
        let speed = wanted.service_tier.as_deref().map(|tier| if tier == "default" { "off" } else { tier });
        if let Some(speed) = speed.filter(|speed| self.offers("fast-mode", speed)) {
            self.set_option("fast-mode", speed).await?;
        }
        Ok(prompt)
    }

    fn prompt(&self, input: &ProviderSendTurnInput) -> Result<Vec<Value>> {
        let attachments = input.attachments.as_deref().unwrap_or_default();
        let words = append_file_attachments_prompt_block(
            input.input.as_deref(),
            Some(attachments),
            &self.attachments_dir,
            ProjectedAttachments::AllFiles,
            None,
        );
        let text = |text: &str| json!({ "type": "text", "text": text });
        let mut prompt = Vec::new();
        if let Some(words) = words.filter(|words| !words.is_empty()) {
            // The adapter runs commands of its own from a prompt that opens with one ("/logout"),
            // and looks for it in the first block alone. In a chat they are words, as today.
            if words.trim_start().starts_with('/') {
                prompt.push(text(""));
            }
            prompt.push(text(&words));
        }
        for attachment in attachments {
            let ChatAttachment::Image(image) = attachment else { continue };
            let bytes = resolve_provider_attachment_path(&self.attachments_dir, StoredAttachment::Image(image))
                .and_then(|path| std::fs::read(path).ok())
                .ok_or_else(|| anyhow!("The picture \"{}\" could not be read.", image.name))?;
            prompt.push(json!({ "type": "image", "mimeType": image.mime_type, "data": base64_encode(&bytes) }));
        }
        // Codex reads a skill or an app named in the text by its link.
        let skills = input.skills.iter().flatten().map(|skill| (&skill.name, &skill.path));
        let mentions = input.mentions.iter().flatten().map(|mention| (&mention.name, &mention.path));
        prompt.extend(skills.chain(mentions).map(|(name, path)| text(&format!("[${name}]({path})"))));
        if prompt.is_empty() {
            return Err(anyhow!("Turn input must include text or attachments."));
        }
        Ok(prompt)
    }

    async fn send_turn(&mut self, input: ProviderSendTurnInput, reply: TurnReply) {
        let prompt = match self.prepare(&input).await {
            Ok(prompt) => prompt,
            Err(error) => {
                let _ = reply.send(Err(error));
                return;
            }
        };
        let answer = self.connection.send("session/prompt", json!({ "sessionId": self.id, "prompt": prompt }));
        self.begin(Some(answer)).await;
        let _ = reply.send(Ok(self.started()));
    }

    fn started(&self) -> ProviderTurnStartResult {
        ProviderTurnStartResult {
            thread_id: self.out.input.thread_id.clone(),
            turn_id: self.turn_id().expect("a turn was begun"),
            resume_cursor: Some(self.cursor()),
        }
    }

    /// A message for the turn at work; with none, a turn of its own.
    async fn steer(&mut self, input: ProviderSendTurnInput, reply: TurnReply) {
        let Some(turn) = self.turn.as_ref().map(|turn| turn.id.clone()) else { return self.send_turn(input, reply).await };
        let prompt = match self.prompt(&input) {
            Ok(prompt) => prompt,
            Err(error) => {
                let _ = reply.send(Err(error));
                return;
            }
        };
        let params = json!({ "sessionId": self.id, "prompt": prompt, "_meta": { "steering": { "idleBehavior": "promptRequired" } } });
        let (asked, steers) = (self.connection.send("_session/steering", params), self.steers.clone());
        tokio::spawn(async move {
            let answer = asked.await;
            let _ = steers.send(Steered { input, reply, turn, answer });
        });
    }

    async fn steered(&mut self, Steered { input, reply, turn, answer }: Steered) {
        match answer.as_ref().map(|answer| answer["outcome"].as_str()) {
            Ok(Some("injected")) => {
                if let Some(message) = input.input.as_deref().map(str::trim).filter(|message| !message.is_empty()) {
                    let body = TurnSteeredPayload { message: message.to_owned(), target: Some(TurnSteeredTarget::Turn) };
                    self.out.tell(Some(turn.clone()), None, None, ProviderRuntimeEventBody::TurnSteered(body)).await;
                }
                let _ = reply.send(Ok(ProviderTurnStartResult { turn_id: turn, thread_id: input.thread_id, resume_cursor: Some(self.cursor()) }));
            }
            // Stopped while it was asked: no turn is to follow.
            Ok(Some("promptRequired")) if self.stop_by.is_some() => {
                let _ = reply.send(Err(anyhow!(STOPPED)));
            }
            // The turn had ended, or was about to: the message is the next one.
            Ok(Some("promptRequired")) if self.turn.is_none() => self.send_turn(input, reply).await,
            Ok(Some("promptRequired")) => self.next.push_back((input, reply)),
            Ok(_) => {
                let _ = reply.send(Err(anyhow!("Codex could not take the message while it was working.")));
            }
            Err(error) => {
                let _ = reply.send(Err(anyhow!(describe(error))));
            }
        }
    }

    /// The agent is gone on its own.
    async fn lost(mut self, why: String, commands: &mut Commands) -> Option<HandOver> {
        self.connection.stop().await;
        commands.close();
        let why = format!("{PROGRAM} ended unexpectedly: {why}");
        if self.turn.is_some() {
            let payload = RuntimeErrorPayload { message: why.clone(), class: Some(RuntimeErrorClass::TransportError), detail: None };
            self.out.tell(self.turn_id(), None, None, ProviderRuntimeEventBody::RuntimeError(payload)).await;
            self.end_turn(RuntimeTurnState::Failed, None, Some(why.clone())).await;
        }
        self.end_waiting(&why);
        self.out.exited(RuntimeSessionExitKind::Error, why).await;
        None
    }

    /// Ends the session: as asked, or for `why`. The agent is gone, and the session takes nothing
    /// more, before its turn is told to be over: a message waiting for that opens a session of its own.
    async fn end(mut self, why: Option<String>, commands: &mut Commands) -> Option<HandOver> {
        self.settle_approvals().await;
        self.connection.stop().await;
        commands.close();
        self.end_waiting("The session was stopped.");
        if why.is_some() || self.halted {
            self.end_turn(RuntimeTurnState::Interrupted, None, None).await;
        }
        let (kind, reason) = match why {
            Some(why) => (RuntimeSessionExitKind::Error, why),
            None => (RuntimeSessionExitKind::Graceful, "Session stopped".into()),
        };
        self.out.exited(kind, reason).await;
        if let Some(reply) = self.stopped {
            let _ = reply.send(Ok(()));
        }
        None
    }

    async fn hand_over(mut self, command: SessionCommand) -> Option<HandOver> {
        let cursor = self.cursor();
        // Codex lets one process at a time write a conversation.
        self.connection.stop().await;
        Some(HandOver { command, cursor })
    }

    fn end_waiting(&mut self, why: &str) {
        for (_, reply) in self.next.drain(..) {
            let _ = reply.send(Err(anyhow!(why.to_owned())));
        }
    }
}
