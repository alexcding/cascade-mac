//! Codex over ACP, through `codex-acp`. A session is one task, as with today's driver
//! (`codex/adapter.rs`): it owns the process, takes [`SessionCommand`]s and what the agent says in
//! turn, and tells the sink.
//!
//! ACP has no turn of its own: a turn here is one `session/prompt`, from when it is sent until it is
//! answered, under an id made for it. A subagent is a session of its own inside the chat's, with turns
//! told by its state ([`Child`]).

use std::{
    collections::{HashMap, VecDeque},
    future::{poll_fn, Future},
    path::PathBuf,
    sync::Arc,
    task::Poll,
    time::Duration,
};

use agent_client_protocol::{v1::Responder, Error};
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
    questions::{is_async, Questions},
};
use crate::{
    contracts::{
        base::{now_iso, EventId, RuntimeItemId, RuntimeRequestId, TurnId},
        orchestration::{
            ChatAttachment, ProviderApprovalDecision, ProviderInteractionMode, ProviderKind, ProviderReviewTarget, ProviderUserInputAnswers, RuntimeMode,
        },
        provider::{ProviderSendTurnInput, ProviderSessionStartInput, ProviderTurnStartResult},
        provider_runtime::*,
    },
    provider::{
        adapter::{EventSink, ProviderSessionHandle, SessionCommand},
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
/// Codex's own command that makes a conversation's context smaller.
const COMPACT: &str = "/compact";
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

fn plans(input: &ProviderSendTurnInput) -> bool {
    input.interaction_mode == Some(ProviderInteractionMode::Plan)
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
        self.tell_of(None, turn_id, item, request, body).await;
    }

    /// Tells what a subagent did, named by its `refs`, or with none what the chat's own agent did.
    async fn tell_of(
        &self,
        refs: Option<ProviderRefs>,
        turn_id: Option<TurnId>,
        item: Option<String>,
        request: Option<String>,
        body: ProviderRuntimeEventBody,
    ) {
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
            provider_refs: refs,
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
    plan: bool,
}

/// A subagent, which the engine keeps a thread of its own for.
struct Child {
    /// Its conversation, as Codex names it.
    thread: String,
    title: Option<String>,
    events: AcpEvents,
    turn: Option<TurnId>,
    last_turn: Option<TurnId>,
    /// Whether the chat has its row.
    shown: bool,
}

impl Child {
    fn new(session: &str) -> Self {
        let thread = session.rsplit_once(":subagent:").map_or(session, |(_, thread)| thread).to_owned();
        Self { thread, title: None, events: AcpEvents::default(), turn: None, last_turn: None, shown: false }
    }
}

/// The first of `questions` that the agent no longer waits for.
fn withdrawn(questions: &[Questions]) -> impl Future<Output = usize> + Send + use<> {
    let waits = questions.iter().map(|question| question.withdrawn.clone());
    let mut all: Vec<_> = waits.map(|withdrawn| Box::pin(async move { withdrawn.cancelled().await })).collect();
    poll_fn(move |cx| all.iter_mut().position(|one| one.as_mut().poll(cx).is_ready()).map_or(Poll::Pending, Poll::Ready))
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
    /// By their sessions' ids.
    children: HashMap<String, Child>,
    approvals: Vec<Approval>,
    questions: Vec<Questions>,
    /// Questions Codex does not wait for: held, as an answer of any kind is told to the model.
    held: Vec<Responder<Value>>,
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

    pub fn start_session(&self, input: ProviderSessionStartInput, events: EventSink, spawner: Arc<dyn Spawner>) -> ProviderSessionHandle {
        let (commands_tx, commands) = mpsc::unbounded_channel();
        let handle = ProviderSessionHandle::new_over_acp(input.thread_id.clone(), commands_tx);
        let adapter = self.clone();
        tokio::spawn(async move { adapter.run(input, events, spawner, commands).await });
        handle
    }

    /// Runs a session until it ends or `commands` does.
    async fn run(&self, input: ProviderSessionStartInput, sink: EventSink, spawner: Arc<dyn Spawner>, mut commands: Commands) {
        let commands = &mut commands;
        // It starts with the first thing asked, which is then told why when it cannot.
        let Some(first) = commands.recv().await else { return };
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
                children: HashMap::new(),
                approvals: Vec::new(),
                questions: Vec::new(),
                held: Vec::new(),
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
                return;
            }
            None => {
                out.exited(RuntimeSessionExitKind::Graceful, "Session stopped".into()).await;
                early.into_iter().for_each(|command| refuse(command, "The session was stopped."));
                return;
            }
        };
        session.out.state(RuntimeSessionState::Ready, &format!("Connected to thread {}", session.id)).await;
        let started = SessionStartedPayload { message: Some(format!("Codex session ready for thread {}", session.id)), resume: None };
        session.out.tell(None, None, None, ProviderRuntimeEventBody::SessionStarted(started)).await;
        for command in early {
            match session.command(command).await {
                Next::Go => {}
                Next::Stopped | Next::Halted => return session.end(None, commands).await,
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
                at = withdrawn(&session.questions) => {
                    let question = session.questions.remove(at);
                    let _ = session.resolve_question(question, None).await;
                }
                Some(answer) = steered.recv() => session.steered(answer).await,
                command = commands.recv() => match command {
                    None => return session.end(None, commands).await,
                    Some(command) => match session.command(command).await {
                        Next::Go => {}
                        Next::Stopped | Next::Halted => return session.end(None, commands).await,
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
        let capabilities = json!({
            "session": { "tokenUsage": {} }, "subagents": {}, "plan": {}, "elicitation": { "form": {} },
        });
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
}

/// Who asked what is to be taken back.
#[derive(Clone, Copy)]
enum Whose<'a> {
    All,
    Agent,
    Child(&'a str),
}

/// The row of a subagent that was started.
fn spawned(child: &Child) -> ItemLifecyclePayload {
    let title = child.title.clone().unwrap_or_else(|| "Subagent".into());
    let names = json!({ child.thread.as_str(): { "agentNickname": child.title } });
    let item = json!({ "type": "collabAgentToolCall", "tool": "spawnAgent", "receiverThreadIds": [child.thread], "agentsStates": names });
    ItemLifecyclePayload {
        async_questions: None,
        item_type: CanonicalItemType::CollabAgentToolCall,
        status: Some(RuntimeItemStatus::Completed),
        title: Some(title.clone()),
        detail: None,
        data: Some(json!({ "toolCallId": format!("subagent-{}", child.thread), "toolName": "spawn_agent", "input": { "description": title }, "item": item })),
    }
}

fn completed(state: RuntimeTurnState, reason: Option<String>, error_message: Option<String>) -> TurnCompletedPayload {
    TurnCompletedPayload {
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
    }
}

impl Session {
    fn cursor(&self) -> Value {
        json!({ "threadId": self.id })
    }

    /// The turn an event belongs to: the one at work, else the last, whose words may come late.
    fn turn_id(&self) -> Option<TurnId> {
        self.turn.as_ref().map(|turn| turn.id.clone()).or_else(|| self.last_turn.clone())
    }

    /// Tells what the chat's agent did, or the subagent `who`.
    async fn tell(&mut self, who: Option<&str>, item: Option<String>, body: ProviderRuntimeEventBody) {
        let Some(child) = who.and_then(|who| self.children.get(who)) else {
            return self.out.tell(self.turn_id(), item, None, body).await;
        };
        let turn = child.turn.clone().or_else(|| child.last_turn.clone());
        let refs = ProviderRefs {
            provider_thread_id: Some(child.thread.clone()),
            // Whoever started it: the engine keeps all of a chat's subagents under the chat.
            provider_parent_thread_id: Some(self.id.clone()),
            provider_turn_id: turn.as_ref().map(ToString::to_string),
            ..ProviderRefs::default()
        };
        self.out.tell_of(Some(refs), turn, item, None, body).await;
    }

    /// Tells of something asked of the person, or its answer. A subagent's is asked in the chat too, as
    /// its own thread takes no answers; under the subagent's turn, for it may outlast the chat's.
    async fn tell_request(&mut self, who: Option<&str>, request: String, body: ProviderRuntimeEventBody) {
        let turn = match who.and_then(|who| self.children.get(who)) {
            Some(child) => child.turn.clone().or_else(|| child.last_turn.clone()),
            None => self.turn_id(),
        };
        self.out.tell(turn, None, Some(request), body).await;
    }

    /// What a subagent is called, for what it asks.
    fn asker(&self, who: Option<&str>) -> Option<String> {
        let child = self.children.get(who?)?;
        Some(child.title.clone().unwrap_or_else(|| "a subagent".into()))
    }

    async fn tell_all(&mut self, who: Option<&str>, told: Vec<Told>) {
        for (item, body) in told {
            self.tell(who, item, body).await;
        }
    }

    /// The subagent a message is about; `None` for the chat's own agent.
    fn who(&self, params: &Value) -> Option<String> {
        params["sessionId"].as_str().filter(|id| self.children.contains_key(*id)).map(str::to_owned)
    }

    async fn hear(&mut self, incoming: AcpIncoming) {
        match incoming {
            AcpIncoming::Update(params) => {
                let update = &params["update"];
                // One a subagent started is told of by that subagent.
                if update["sessionUpdate"] == "subagent_update" {
                    return self.child_changed(update).await;
                }
                let who = self.who(&params);
                if who.is_none() && params["sessionId"] != self.id.as_str() {
                    return;
                }
                match (update["sessionUpdate"].as_str(), &who) {
                    (Some("config_option_update"), None) => self.take_options(update),
                    (Some("session_info_update"), None) => self.status(update["_meta"]["codex"]["threadStatus"]["type"].as_str()).await,
                    _ => {
                        let (events, at_work) = match who.as_ref().and_then(|who| self.children.get_mut(who)) {
                            Some(child) => (&mut child.events, child.turn.is_some()),
                            None => (&mut self.events, self.turn.is_some()),
                        };
                        let mut told = events.read(update);
                        if !at_work {
                            // Nothing more will say that it is over.
                            events.end_said(&mut told);
                        }
                        self.tell_all(who.as_deref(), told).await;
                    }
                }
            }
            AcpIncoming::Permission { params, responder } => self.asked(params, responder).await,
            AcpIncoming::Question { params, responder } => self.questioned(params, responder).await,
            AcpIncoming::Closed(_) => {}
        }
    }

    async fn asked(&mut self, params: Value, responder: Responder<Value>) {
        if params["toolCall"]["kind"] == "switch_mode" {
            // Whether to build the plan now. The chat offers that itself, as a turn of its own, so
            // here the plan's turn ends.
            let revise = json!({ "outcome": { "outcome": "selected", "optionId": "revise_plan" } });
            let _ = responder.respond(revise);
            return;
        }
        let who = self.who(&params);
        let events = who.as_ref().and_then(|who| self.children.get(who)).map_or(&self.events, |child| &child.events);
        let known = params["toolCall"]["toolCallId"].as_str().and_then(|id| events.call(id));
        let (approval, mut shown) = Approval::read(&params, responder, who, known);
        let who = approval.who.clone();
        if shown.detail.is_none() {
            // What cannot be shown is not the person's to allow.
            let message = "Codex asked to use a tool without saying which one. It was not allowed.".to_owned();
            let _ = approval.answer(ProviderApprovalDecision::Decline);
            let warning = RuntimeWarningPayload { message, detail: None };
            return self.tell(who.as_deref(), None, ProviderRuntimeEventBody::RuntimeWarning(warning)).await;
        }
        if let (Some(asker), Some(detail)) = (self.asker(who.as_deref()), &mut shown.detail) {
            detail.push_str(&format!("\nAsked by the subagent {asker}"));
        }
        self.tell_request(who.as_deref(), approval.id.to_string(), ProviderRuntimeEventBody::RequestOpened(shown)).await;
        self.approvals.push(approval);
    }

    async fn questioned(&mut self, params: Value, responder: Responder<Value>) {
        if is_async(&params) {
            self.held.push(responder);
            return;
        }
        let who = self.who(&params);
        match Questions::read(&params, responder, who) {
            Ok((question, mut questions)) => {
                if let Some(asker) = self.asker(question.who.as_deref()) {
                    questions.iter_mut().for_each(|question| question.header = format!("{asker}: {}", question.header));
                }
                let body = ProviderRuntimeEventBody::UserInputRequested(UserInputRequestedPayload { questions });
                self.tell_request(question.who.as_deref(), question.id.to_string(), body).await;
                self.questions.push(question);
            }
            Err(responder) => {
                let _ = responder.respond(json!({ "action": "decline" }));
                let warning = RuntimeWarningPayload { message: "Cascade declined an MCP elicitation it cannot render yet.".into(), detail: None };
                self.tell(self.who(&params).as_deref(), None, ProviderRuntimeEventBody::RuntimeWarning(warning)).await;
            }
        }
    }

    /// `subagent_update`: a subagent's name, and when it starts and ends its work.
    async fn child_changed(&mut self, update: &Value) {
        let Some(session) = update["sessionId"].as_str() else { return };
        let child = self.children.entry(session.to_owned()).or_insert_with(|| Child::new(session));
        if let Some(title) = update["title"].as_str().map(str::trim).filter(|title| !title.is_empty()) {
            child.title = Some(title.to_owned());
        }
        let state = &update["state"];
        match state["state"].as_str() {
            Some("running" | "requires_action") if child.turn.is_none() => {
                let turn = TurnId::new(uuid::Uuid::new_v4().to_string());
                child.turn = Some(turn);
                let row = (!std::mem::replace(&mut child.shown, true)).then(|| spawned(child));
                if let Some(row) = row {
                    // The chat's row for it, which opens its thread and gives that its name.
                    self.tell(None, Some(uuid::Uuid::new_v4().to_string()), ProviderRuntimeEventBody::ItemCompleted(row)).await;
                }
                self.tell(Some(session), None, ProviderRuntimeEventBody::TurnStarted(TurnStartedPayload { model: None, effort: None })).await;
            }
            Some("idle") => {
                let (ended, message) = match state["stopReason"].as_str() {
                    Some("cancelled") => (RuntimeTurnState::Interrupted, None),
                    Some("error") => (RuntimeTurnState::Failed, Some(state["error"]["message"].as_str().unwrap_or("The subagent failed.").to_owned())),
                    _ => (RuntimeTurnState::Completed, None),
                };
                self.end_child(session, ended, message).await;
            }
            // Codex lost it, and says nothing more of it.
            Some("unknown") => self.end_child(session, RuntimeTurnState::Interrupted, None).await,
            _ => {}
        }
    }

    async fn end_child(&mut self, session: &str, state: RuntimeTurnState, error_message: Option<String>) {
        if self.children.get(session).is_none_or(|child| child.turn.is_none()) {
            return;
        }
        self.settle(Whose::Child(session)).await;
        let Some(child) = self.children.get_mut(session) else { return };
        let mut told = Vec::new();
        child.events.end_said(&mut told);
        if state != RuntimeTurnState::Completed {
            child.events.end_calls(&mut told);
        }
        told.push((None, ProviderRuntimeEventBody::TurnCompleted(completed(state, None, error_message))));
        self.tell_all(Some(session), told).await;
        if let Some(child) = self.children.get_mut(session) {
            child.last_turn = child.turn.take();
        }
    }

    /// Ends what the subagents are at, once nothing more will be heard of them.
    async fn end_children(&mut self) {
        for session in self.children.keys().cloned().collect::<Vec<_>>() {
            self.end_child(&session, RuntimeTurnState::Interrupted, None).await;
        }
    }

    /// Codex may begin a turn nobody asked for, when a command it left running ends. It says so only
    /// in its status.
    async fn status(&mut self, status: Option<&str>) {
        let own = self.turn.as_ref().map(|turn| turn.prompt.is_none());
        match (status, own) {
            (Some("active"), None) => self.begin(None, false).await,
            (Some(status), Some(true)) if status != "active" => {
                let state = if status == "idle" { RuntimeTurnState::Completed } else { RuntimeTurnState::Failed };
                self.end_turn(state, None, None).await;
                self.send_next().await;
            }
            _ => {}
        }
    }

    async fn begin(&mut self, prompt: Option<Answer>, plan: bool) {
        let id = TurnId::new(uuid::Uuid::new_v4().to_string());
        self.turn = Some(Turn { id: id.clone(), prompt, plan });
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
        // A subagent may work on past the turn that started it, and still be asking.
        self.settle(Whose::Agent).await;
        let mut told = Vec::new();
        self.events.end_said(&mut told);
        let plan = self.events.take_plan();
        if state == RuntimeTurnState::Completed {
            told.extend(plan);
        } else {
            self.events.end_calls(&mut told);
        }
        self.tell_all(None, told).await;
        self.stop_by = None;
        let Some(turn) = self.turn.take() else { return };
        self.last_turn = Some(turn.id.clone());
        let body = ProviderRuntimeEventBody::TurnCompleted(completed(state, reason, error_message));
        self.out.tell(Some(turn.id), None, None, body).await;
    }

    async fn resolve(&mut self, approval: Approval, decision: ProviderApprovalDecision) -> Result<(), String> {
        let (id, who, request_type) = (approval.id.to_string(), approval.who.clone(), approval.kind);
        let answered = approval.answer(decision);
        let decision = serde_json::to_value(decision).ok().and_then(|decision| decision.as_str().map(str::to_owned));
        let body = RequestResolvedPayload { request_type, decision, resolution: None };
        self.tell_request(who.as_deref(), id, ProviderRuntimeEventBody::RequestResolved(body)).await;
        answered
    }

    /// Answers a question, or with no `answers` takes it off the screen.
    async fn resolve_question(&mut self, question: Questions, answers: Option<ProviderUserInputAnswers>) -> Result<(), String> {
        let (id, who) = (question.id.to_string(), question.who.clone());
        let answered = match &answers {
            Some(answers) => question.answer(answers),
            None => {
                question.cancel();
                Ok(())
            }
        };
        let answers = serde_json::to_value(answers.unwrap_or_default()).ok().and_then(|answers| answers.as_object().cloned()).unwrap_or_default();
        self.tell_request(who.as_deref(), id, ProviderRuntimeEventBody::UserInputResolved(UserInputResolvedPayload { answers })).await;
        answered
    }

    /// Takes back what is still asked of the person.
    async fn settle(&mut self, whose: Whose<'_>) {
        let asked = |who: &Option<String>| match whose {
            Whose::All => true,
            Whose::Agent => who.is_none(),
            Whose::Child(session) => who.as_deref() == Some(session),
        };
        let (approvals, kept) = std::mem::take(&mut self.approvals).into_iter().partition(|approval| asked(&approval.who));
        self.approvals = kept;
        let (questions, kept) = std::mem::take(&mut self.questions).into_iter().partition(|question| asked(&question.who));
        self.questions = kept;
        let (approvals, questions): (Vec<Approval>, Vec<Questions>) = (approvals, questions);
        for approval in approvals {
            let _ = self.resolve(approval, ProviderApprovalDecision::Cancel).await;
        }
        for question in questions {
            let _ = self.resolve_question(question, None).await;
        }
    }

    async fn command(&mut self, command: SessionCommand) -> Next {
        match command {
            SessionCommand::SendTurn { reply, .. } if self.turn.is_some() => {
                let _ = reply.send(Err(anyhow!("Codex is still working on the last message.")));
            }
            SessionCommand::SendTurn { input, reply } => self.send_turn(input, reply).await,
            // Sent into the turn it would be worked on with leave to change things.
            SessionCommand::SteerTurn { input, reply } if plans(&input) && self.turn.as_ref().is_some_and(|turn| !turn.plan) => {
                let _ = reply.send(Err(anyhow!("Plan mode can start once Codex has finished.")));
            }
            SessionCommand::SteerTurn { input, reply } => self.steer(input, reply).await,
            SessionCommand::StartReview { reply, .. } if self.turn.is_some() => {
                let _ = reply.send(Err(anyhow!("A review can start once Codex has finished.")));
            }
            SessionCommand::StartReview { target, reply } => {
                let _ = reply.send(self.review(target).await);
            }
            SessionCommand::InterruptTurn { provider_thread_id: Some(thread), reply, .. } if thread != self.id => {
                let child = self.children.iter().find(|(_, child)| child.thread == thread).map(|(session, _)| session.clone());
                let _ = reply.send(match child {
                    Some(child) => self.interrupt_child(&child).await,
                    None => Err(anyhow!("Codex has no such subagent at work.")),
                });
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
            SessionCommand::RespondToUserInput { request_id, answers, reply } => {
                let at = self.questions.iter().position(|question| question.id == request_id);
                let _ = reply.send(match at {
                    Some(at) => {
                        let question = self.questions.remove(at);
                        self.resolve_question(question, Some(answers)).await.map_err(|why| anyhow!(why))
                    }
                    None => Err(anyhow!("Unknown pending user-input request: {request_id}")),
                });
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
        let who = approval.who.clone();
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
        match who {
            _ if !ends => Ok(()),
            Some(child) => self.interrupt_child(&child).await,
            None => self.interrupt().await,
        }
    }

    /// Stops one subagent, and leaves the chat's own turn at work.
    async fn interrupt_child(&mut self, session: &str) -> Result<()> {
        self.settle(Whose::Child(session)).await;
        self.connection.notify("session/cancel", json!({ "sessionId": session })).map_err(|error| anyhow!(describe(&error)))
    }

    async fn interrupt(&mut self) -> Result<()> {
        let Some(turn) = &self.turn else { return Ok(()) };
        let asked = turn.prompt.is_some();
        // The adapter stops only what it was asked for: one Codex began by itself goes on through a
        // cancel, so the agent is ended with it. The next message opens the conversation again.
        self.halted = !asked;
        // What waited to be said after this turn is not said either.
        self.end_waiting(STOPPED);
        // An agent waiting for an answer would not hear that it is to stop. Its subagents stop with it.
        self.settle(Whose::All).await;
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
        self.set_modes(plans(input)).await?;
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

    /// What Codex may do in the next turn, and whether it only plans in it.
    async fn set_modes(&mut self, plan: bool) -> Result<()> {
        if self.mode != self.wanted_mode {
            let mode = json!({ "sessionId": self.id, "modeId": self.wanted_mode });
            self.connection.request("session/set_mode", mode).await.map_err(|error| anyhow!("Codex would not change its permissions: {}", describe(&error)))?;
            self.mode = self.wanted_mode;
        }
        if self.option("collaboration_mode").is_some() {
            self.set_option("collaboration_mode", if plan { "plan" } else { "default" }).await
        } else if plan {
            // Never a turn that may change things in place of one that may not.
            Err(anyhow!("This version of {PROGRAM} has no plan mode. Update it with `{INSTALL}`."))
        } else {
            Ok(())
        }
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
            // and looks for it in the first block alone. In a chat they are words, as today, but the
            // one the app itself sends.
            if words.trim_start().starts_with('/') && words != COMPACT {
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
        let plan = plans(&input);
        let prompt = match self.prepare(&input).await {
            Ok(prompt) => prompt,
            Err(error) => {
                let _ = reply.send(Err(error));
                return;
            }
        };
        let _ = reply.send(Ok(self.start_turn(prompt, plan).await));
    }

    async fn start_turn(&mut self, prompt: Vec<Value>, plan: bool) -> ProviderTurnStartResult {
        let answer = self.connection.send("session/prompt", json!({ "sessionId": self.id, "prompt": prompt }));
        self.begin(Some(answer), plan).await;
        self.started()
    }

    async fn review(&mut self, target: ProviderReviewTarget) -> Result<ProviderTurnStartResult> {
        self.set_modes(false).await?;
        let command = match target {
            ProviderReviewTarget::UncommittedChanges => "/review".to_owned(),
            ProviderReviewTarget::BaseBranch { branch } => format!("/review-branch {branch}"),
        };
        Ok(self.start_turn(vec![json!({ "type": "text", "text": command })], false).await)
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
    async fn lost(mut self, why: String, commands: &mut Commands) {
        self.connection.stop().await;
        commands.close();
        let why = format!("{PROGRAM} ended unexpectedly: {why}");
        self.settle(Whose::All).await;
        self.end_children().await;
        if self.turn.is_some() {
            let payload = RuntimeErrorPayload { message: why.clone(), class: Some(RuntimeErrorClass::TransportError), detail: None };
            self.out.tell(self.turn_id(), None, None, ProviderRuntimeEventBody::RuntimeError(payload)).await;
            self.end_turn(RuntimeTurnState::Failed, None, Some(why.clone())).await;
        }
        self.end_waiting(&why);
        self.out.exited(RuntimeSessionExitKind::Error, why).await;
    }

    /// Ends the session: as asked, or for `why`. The agent is gone, and the session takes nothing
    /// more, before its turn is told to be over: a message waiting for that opens a session of its own.
    async fn end(mut self, why: Option<String>, commands: &mut Commands) {
        self.settle(Whose::All).await;
        self.connection.stop().await;
        commands.close();
        self.end_waiting("The session was stopped.");
        self.end_children().await;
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
    }

    fn end_waiting(&mut self, why: &str) {
        for (_, reply) in self.next.drain(..) {
            let _ = reply.send(Err(anyhow!(why.to_owned())));
        }
    }
}
