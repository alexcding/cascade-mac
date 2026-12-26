//! Codex or Claude over ACP, each through its own adapter. A session is one task, as with today's
//! drivers (`codex/adapter.rs`, `claude/adapter.rs`): it owns the process, takes [`SessionCommand`]s and what the agent says in
//! turn, and tells the sink.
//!
//! ACP has no turn of its own: a turn here is one `session/prompt`, from when it is sent until it is
//! answered, under an id made for it. A subagent is a session of its own inside the chat's, with turns
//! told by its state ([`Child`]). What only Claude does is in `claude.rs`.

use std::{
    collections::{HashMap, VecDeque},
    future::{poll_fn, Future},
    path::PathBuf,
    sync::Arc,
    task::Poll,
    time::{Duration, SystemTime},
};

use agent_client_protocol::{v1::Responder, Error, RequestCancellation};
use anyhow::{anyhow, Result};
use serde_json::{json, Value};
use tokio::{
    sync::{mpsc, oneshot},
    time::{sleep_until, Instant},
};

use super::{
    claude::{self, Claude},
    connection::{describe, is_gone, AcpConnection, AcpIncoming, Answer},
    events::{claude_subagent, AcpEvents, Told},
    permissions::Approval,
    questions::{is_async, Questions},
    AcpAgent,
};
use crate::{
    contracts::{
        base::{now_iso, EventId, RuntimeItemId, RuntimeRequestId, TurnId},
        model::default_model_by_provider,
        orchestration::{
            ChatAttachment, ProviderApprovalDecision, ProviderInteractionMode, ProviderKind, ProviderReviewTarget, ProviderUserInputAnswers, RuntimeMode,
        },
        provider::{ProviderSendTurnInput, ProviderSessionStartInput, ProviderTurnStartResult},
        provider_runtime::*,
    },
    provider::{
        adapter::{EventSink, ProviderSessionHandle, SessionCommand},
        attachment_projection::{append_file_attachments_prompt_block, resolve_provider_attachment_path, ProjectedAttachments, StoredAttachment},
        claude::adapter::{
            base64_encode, claude_assistant_error_message, claude_permission_mode, claude_selection, is_claude_compaction_command, strip_claude_context_window_suffix,
        },
        codex::{
            adapter::codex_model_selection_overrides,
            app_server_manager::{format_codex_thread_resume_error, normalize_codex_model_slug, read_resume_cursor_thread_id, CODEX_SPARK_MODEL},
        },
        process::{SpawnSpec, Spawner},
    },
};

/// How long a stopped turn may take to end before the agent is taken to be stuck.
const STOP_TIMEOUT: Duration = Duration::from_secs(20);

/// How long nothing is heard in a turn of Claude's own, with nothing of it running, before it is over.
const QUIET: Duration = Duration::from_secs(60);
/// `ResourceNotFound`: a conversation the agent does not have.
const NOT_FOUND: i32 = -32002;
/// What a message is refused with when its conversation is gone. The engine begins another, told what was
/// said, and sends the message again.
pub(crate) const GONE: &str = "The agent no longer has this chat's conversation.";
const AUTH_REQUIRED: i32 = -32000;
/// Codex's own command that makes a conversation's context smaller.
pub(crate) const COMPACT: &str = "/compact";

/// `codex-acp`'s name for what a runtime mode allows; `None` for one it has no equal of. Codex's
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
pub struct AcpAdapter {
    agent: AcpAgent,
    attachments_dir: PathBuf,
}

/// A session's events, with what every one of them carries.
struct Out {
    agent: AcpAgent,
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
            provider: self.agent.provider().into(),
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
        SessionCommand::IsIdle { reply } => {
            let _ = reply.send(Ok(false));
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
    began: SystemTime,
}

/// A subagent, which the engine keeps a thread of its own for.
struct Child {
    /// Its conversation, as today's driver names it: Codex's own id, or the call of Claude's that
    /// started it, which is empty until Claude has said which.
    thread: String,
    title: Option<String>,
    /// What kind of agent it is, and what it was told to do (Claude's).
    role: Option<String>,
    prompt: Option<String>,
    events: AcpEvents,
    turn: Option<TurnId>,
    last_turn: Option<TurnId>,
    /// Whether the chat has its row.
    shown: bool,
}

impl Child {
    fn new(agent: AcpAgent, session: &str) -> Self {
        let thread = match agent {
            AcpAgent::Codex => session.rsplit_once(":subagent:").map_or(session, |(_, thread)| thread).to_owned(),
            AcpAgent::Claude => String::new(),
        };
        Self { thread, title: None, role: None, prompt: None, events: AcpEvents::new(agent), turn: None, last_turn: None, shown: false }
    }
}

/// The first of what was asked that the agent no longer waits for.
fn withdrawn<I: Iterator<Item = RequestCancellation>>(asked: I) -> impl Future<Output = usize> + Send + use<I> {
    let mut all: Vec<_> = asked.map(|withdrawn| Box::pin(async move { withdrawn.cancelled().await })).collect();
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
    /// The person allowed everything for the rest of this session, which its end would take back.
    lifted: bool,
    /// The person allowed a tool for this session, which Codex keeps to itself.
    granted: bool,
    /// When the agent first said or did something. What it had started by then are the person's tool servers, which it
    /// may start only after the session is open, and no commands of the chat's.
    began: Option<SystemTime>,
    /// What is only Claude's, in a session of its.
    claude: Option<Claude>,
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
    /// When something was last heard.
    heard: Instant,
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

impl AcpAdapter {
    pub fn new(agent: AcpAgent, attachments_dir: impl Into<PathBuf>) -> Self {
        Self { agent, attachments_dir: attachments_dir.into() }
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
        let first = loop {
            match commands.recv().await {
                // Nothing runs that could be ended.
                Some(SessionCommand::IsIdle { reply }) => _ = reply.send(Ok(false)),
                Some(first) => break first,
                None => return,
            }
        };
        let agent = self.agent;
        let out = Out { agent, sink, input };
        if let SessionCommand::Stop { reply } = first {
            out.exited(RuntimeSessionExitKind::Graceful, "Session stopped".into()).await;
            let _ = reply.send(Ok(()));
            return;
        }
        out.state(RuntimeSessionState::Starting, &format!("Starting {} over ACP", agent.name())).await;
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
                began: None,
                lifted: false,
                granted: false,
                connection,
                attachments_dir: self.attachments_dir.clone(),
                id,
                options,
                mode,
                wanted_mode: mode,
                claude: (agent == AcpAgent::Claude).then(|| Claude::new(&out.input)),
                events: AcpEvents::new(agent),
                turn: None,
                last_turn: None,
                children: HashMap::new(),
                approvals: Vec::new(),
                questions: Vec::new(),
                held: Vec::new(),
                stop_by: None,
                heard: Instant::now(),
                next: VecDeque::new(),
                steers,
                stopped: None,
                halted: false,
                out,
            },
            Some(Err(why)) => {
                early.into_iter().for_each(|command| refuse(command, &why));
                if why == GONE {
                    // The message goes on in another session, which this one's end is no part of.
                    return;
                }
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
        let started = SessionStartedPayload { message: Some(format!("{} session ready for thread {}", agent.name(), session.id)), resume: None };
        session.out.tell(None, None, None, ProviderRuntimeEventBody::SessionStarted(started)).await;
        for command in early {
            match session.command(command).await {
                Next::Go => {}
                Next::Stopped | Next::Halted => return session.end(None, commands).await,
            }
        }
        loop {
            let stop_by = session.stop_by;
            let quiet_by = session.quiet_by();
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
                at = withdrawn(session.approvals.iter().map(|approval| approval.withdrawn.clone())) => {
                    let approval = session.approvals.remove(at);
                    let _ = session.resolve(approval, ProviderApprovalDecision::Cancel).await;
                }
                at = withdrawn(session.questions.iter().map(|question| question.withdrawn.clone())) => {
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
                _ = async { sleep_until(quiet_by.expect("only polled with one")).await }, if quiet_by.is_some() => {
                    session.end_turn(RuntimeTurnState::Completed, None, None).await;
                    session.send_next().await;
                }
                _ = async { sleep_until(stop_by.expect("only polled with one")).await }, if stop_by.is_some() => {
                    // Nothing of it runs on, so only the word that it is over is missing.
                    if session.claude.is_some() && session.on_its_own() && !session.events.has_calls() {
                        session.end_turn(RuntimeTurnState::Interrupted, None, None).await;
                        session.send_next().await;
                        continue;
                    }
                    return session.end(Some(format!("{} did not stop when it was told to, so it was ended.", agent.name())), commands).await;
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
        let (agent, input) = (self.agent, &out.input);
        let (name, program, install) = (agent.name(), agent.program(), agent.install());
        let provider = input.provider_options.as_ref();
        // The person's own agent, not the one the adapter brings.
        let (mode, environment, own) = match agent {
            AcpAgent::Codex => {
                let mode = permission_mode(input.runtime_mode).ok_or("This permission mode is not offered over ACP.")?;
                let codex = provider.and_then(|options| options.codex.clone()).unwrap_or_default();
                (mode, codex.environment, ("CODEX_PATH", codex.binary_path.unwrap_or_else(|| "codex".into())))
            }
            AcpAgent::Claude => {
                let claude = provider.and_then(|options| options.claude_agent.clone()).unwrap_or_default();
                let binary = claude.binary_path.unwrap_or_else(|| "claude".into());
                (claude::permission_mode(input), claude.environment, ("CLAUDE_CODE_EXECUTABLE", binary))
            }
        };
        let mut env: Vec<(String, String)> = environment.unwrap_or_default().into_iter().collect();
        env.push((own.0.into(), own.1));
        // As today's Claude driver.
        let env_remove = if agent == AcpAgent::Claude { vec!["NODE_OPTIONS".into()] } else { vec![] };
        let spec = SpawnSpec { program: program.into(), args: vec![], cwd: input.cwd.clone().map(Into::into), env, env_remove };
        let connection = AcpConnection::open(spawner, &spec).await.map_err(|error| {
            let missing = error.kind() == std::io::ErrorKind::NotFound && !error.to_string().starts_with("Working directory");
            if missing {
                format!("{name} chats are set to use ACP, but {program} is not installed. Install it with `{install}`, or turn off \"Use ACP for {name} chats\" in Settings → Integrations.")
            } else {
                format!("Failed to start {program}: {error}")
            }
        })?;
        match self.open_conversation(&connection, input, mode).await {
            Ok((id, options)) => Ok((connection, id, options, mode)),
            Err(error) => {
                let mut why = if agent == AcpAgent::Claude { claude::describe(&error) } else { describe(&error) };
                let mut connection = connection;
                if is_gone(&error) {
                    why = format!("{program} ended while it was starting: {}", connection.last_words().await);
                }
                connection.stop().await;
                if i32::from(error.code) == NOT_FOUND && input.resume_cursor.is_some() && input.fork_source_resume_cursor.is_none() {
                    tracing::warn!(agent = name, "chat: a conversation is gone; another is begun and told what was said");
                    return Err(GONE.into());
                }
                if i32::from(error.code) == AUTH_REQUIRED {
                    why = signed_out(agent).into();
                }
                if agent == AcpAgent::Claude {
                    return Err(why);
                }
                let conversation = read_resume_cursor_thread_id(input.resume_cursor.as_ref()).unwrap_or_default();
                Err(format_codex_thread_resume_error(&why, &conversation))
            }
        }
    }

    async fn open_conversation(&self, connection: &AcpConnection, input: &ProviderSessionStartInput, mode: &str) -> Result<(String, Vec<Value>), Error> {
        let (agent, program) = (self.agent, self.agent.program());
        let client = json!({ "name": "cascade", "title": "Cascade", "version": env!("CARGO_PKG_VERSION") });
        let mut capabilities = json!({
            "session": { "tokenUsage": {} }, "subagents": {}, "plan": {}, "elicitation": { "form": {} },
        });
        if agent == AcpAgent::Claude {
            // Or they come as Claude's own words.
            capabilities["session"]["notices"] = json!({});
        }
        let hello = connection
            .request("initialize", json!({ "protocolVersion": 1, "clientInfo": client, "clientCapabilities": capabilities }))
            .await?;
        if hello["protocolVersion"] != 1 {
            return Err(Error::internal_error().data(json!({ "details": format!("{program} speaks another version of ACP. Update it with `{}`.", agent.install()) })));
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
            if agent == AcpAgent::Claude {
                params["_meta"] = claude::meta(input);
            }
            connection.request(method, params)
        };
        let conversation = |cursor: Option<&Value>| match agent {
            AcpAgent::Codex => read_resume_cursor_thread_id(cursor),
            AcpAgent::Claude => claude::conversation(cursor),
        };
        let source = conversation(input.fork_source_resume_cursor.as_ref());
        let own = conversation(input.resume_cursor.as_ref());
        let (session, resumed) = match (source, own) {
            (Some(source), _) => (open("session/fork", Some(source)).await?, None),
            (None, Some(own)) => (open("session/resume", Some(own.clone())).await?, Some(own)),
            _ => (open("session/new", None).await?, None),
        };
        let id = resumed
            .or_else(|| session["sessionId"].as_str().filter(|id| !id.is_empty()).map(str::to_owned))
            .ok_or_else(|| Error::internal_error().data(json!({ "details": format!("{program} opened no conversation.") })))?;
        // The adapter picks a mode of its own, or the one the conversation was left in. Claude's depends
        // on the model, and is set with it before anything is asked.
        if agent == AcpAgent::Codex {
            connection.request("session/set_mode", json!({ "sessionId": id, "modeId": mode })).await?;
        }
        Ok((id, session["configOptions"].as_array().cloned().unwrap_or_default()))
    }
}

fn signed_out(agent: AcpAgent) -> &'static str {
    match agent {
        AcpAgent::Codex => "Codex is not signed in. Run `codex login` in a terminal, then send the message again.",
        AcpAgent::Claude => claude_assistant_error_message("authentication_failed"),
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

/// The same of Claude's.
fn spawned_by_claude(child: &Child) -> ItemLifecyclePayload {
    let asked = [("description", &child.title), ("subagent_type", &child.role), ("prompt", &child.prompt)];
    claude_subagent(&child.thread, asked.into_iter().filter_map(|(name, value)| Some((name.to_owned(), json!(value.as_ref()?)))).collect())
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
        match &self.claude {
            None => json!({ "threadId": self.id }),
            Some(claude) => json!({ "threadId": self.out.input.thread_id, "resume": self.id, "turnCount": claude.turns }),
        }
    }

    fn name(&self) -> &'static str {
        self.out.agent.name()
    }

    /// When a turn of Claude's own is taken to be over though it did not say so, as when all there was to
    /// say is that the service would not answer.
    fn quiet_by(&self) -> Option<Instant> {
        let waits = self.events.has_calls() || !self.approvals.is_empty() || !self.questions.is_empty() || self.stop_by.is_some();
        (self.claude.is_some() && self.on_its_own() && !waits).then(|| self.heard + QUIET)
    }

    /// Whether the agent is in a turn it was not asked for.
    fn on_its_own(&self) -> bool {
        self.turn.as_ref().is_some_and(|turn| turn.prompt.is_none())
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
        self.heard = Instant::now();
        let acts = match &incoming {
            AcpIncoming::Update(params) => {
                matches!(params["update"]["sessionUpdate"].as_str(), Some("agent_message_chunk" | "agent_thought_chunk" | "tool_call" | "tool_call_update"))
            }
            AcpIncoming::Permission { .. } | AcpIncoming::Question { .. } => true,
            AcpIncoming::Closed(_) => false,
        };
        if acts {
            self.began.get_or_insert_with(SystemTime::now);
        }
        match incoming {
            AcpIncoming::Update(params) => {
                let update = &params["update"];
                // One a subagent started is told of by that subagent.
                if update["sessionUpdate"] == "subagent_update" {
                    return self.child_changed(update).await;
                }
                if self.claude.is_some() && update["sessionUpdate"] == "session_message" {
                    return self.child_told(update).await;
                }
                let who = self.who(&params);
                if let Some(child) = &who {
                    self.name_child(child, &update["_meta"]).await;
                }
                if who.is_none() && params["sessionId"] != self.id.as_str() {
                    return;
                }
                if self.claude.is_some() && who.is_none() && self.turn.is_none() && claude::begins(update) {
                    self.begin(None, false).await;
                }
                match (update["sessionUpdate"].as_str(), &who) {
                    (Some("config_option_update"), None) => self.take_options(update),
                    (Some("current_mode_update"), None) => self.take_mode(&update["currentModeId"]),
                    (Some("available_commands_update"), None) => {
                        if let Some(claude) = &mut self.claude {
                            claude.takes(update);
                        }
                    }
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
                        if self.claude.is_some() && who.is_none() && self.on_its_own() && claude::ends(update) {
                            let state = if self.stop_by.is_some() { RuntimeTurnState::Interrupted } else { RuntimeTurnState::Completed };
                            self.end_turn(state, None, None).await;
                            self.send_next().await;
                        }
                    }
                }
            }
            AcpIncoming::Permission { params, responder } => self.asked(params, responder).await,
            AcpIncoming::Question { params, responder } => self.questioned(params, responder).await,
            AcpIncoming::Closed(_) => {}
        }
    }

    async fn asked(&mut self, params: Value, responder: Responder<Value>) {
        if self.claude.is_some() {
            return self.asked_by_claude(params, responder).await;
        }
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
        let (approval, shown) = Approval::read(&params, responder, who, known);
        self.ask(approval, shown).await;
    }

    async fn asked_by_claude(&mut self, params: Value, responder: Responder<Value>) {
        let who = self.who(&params);
        match &who {
            Some(child) => self.name_child(child, &params["toolCall"]["_meta"]).await,
            None if self.turn.is_none() => self.begin(None, false).await,
            None => {}
        }
        let mode = self.claude.as_ref().map_or(self.out.input.runtime_mode, |claude| claude.runtime_mode);
        let (approval, shown) = claude::approval(&params, responder, who, mode);
        if let Some(plan) = claude::plan(&params["toolCall"]) {
            // As today's driver: the plan is the person's to answer, in a turn of its own. Kept from it,
            // Claude stops here.
            if let Some(plan) = plan.filter(|_| approval.who.is_none()) {
                self.events.set_plan(plan);
            }
            let _ = approval.answer(ProviderApprovalDecision::Decline);
            return;
        }
        let tool = claude::tool(&params["toolCall"]).unwrap_or_default();
        if approval.can_allow() && self.claude.as_ref().is_some_and(|claude| !tool.is_empty() && claude.allows(tool, &approval)) {
            let _ = approval.answer(ProviderApprovalDecision::Accept);
            return;
        }
        self.ask(approval, shown).await;
    }

    /// Asks the person.
    async fn ask(&mut self, approval: Approval, mut shown: RequestOpenedPayload) {
        let who = approval.who.clone();
        if shown.detail.is_none() {
            // What cannot be shown is not the person's to allow.
            let message = format!("{} asked to use a tool without saying which one. It was not allowed.", self.name());
            let _ = approval.answer(ProviderApprovalDecision::Decline);
            let warning = RuntimeWarningPayload { message, detail: None };
            return self.tell(who.as_deref(), None, ProviderRuntimeEventBody::RuntimeWarning(warning)).await;
        }
        if self.lifted && approval.widens() {
            // Allowed for the session in this very turn, whose mode only the next one changes.
            let _ = approval.answer(ProviderApprovalDecision::AcceptForSession);
            return;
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
        match &who {
            Some(child) => self.name_child(child, &Value::Null).await,
            None if self.claude.is_some() && self.turn.is_none() => self.begin(None, false).await,
            None => {}
        }
        match Questions::read(self.out.agent, &params, responder, who) {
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
        let agent = self.out.agent;
        let child = self.children.entry(session.to_owned()).or_insert_with(|| Child::new(agent, session));
        if let Some(title) = update["title"].as_str().map(str::trim).filter(|title| !title.is_empty()) {
            child.title = Some(title.to_owned());
        }
        if let Some(role) = update["description"].as_str().filter(|role| agent == AcpAgent::Claude && !role.is_empty()) {
            child.role = Some(role.to_owned());
        }
        let state = &update["state"];
        match state["state"].as_str() {
            // Claude's begins once it is named, by what comes next.
            Some("running" | "requires_action") if !child.thread.is_empty() => self.begin_child(session).await,
            Some("idle") => {
                let (ended, message) = match state["stopReason"].as_str() {
                    Some("cancelled") => (RuntimeTurnState::Interrupted, None),
                    Some("error") => (RuntimeTurnState::Failed, Some(state["error"]["message"].as_str().unwrap_or("The subagent failed.").to_owned())),
                    _ => (RuntimeTurnState::Completed, None),
                };
                self.end_child(session, ended, message).await;
            }
            // It was lost, and nothing more is said of it.
            Some("unknown") => self.end_child(session, RuntimeTurnState::Interrupted, None).await,
            _ => {}
        }
    }

    async fn begin_child(&mut self, session: &str) {
        let Some(child) = self.children.get_mut(session).filter(|child| child.turn.is_none()) else { return };
        child.turn = Some(TurnId::new(uuid::Uuid::new_v4().to_string()));
        let row = (!std::mem::replace(&mut child.shown, true)).then(|| match self.out.agent {
            AcpAgent::Codex => (uuid::Uuid::new_v4().to_string(), spawned(child)),
            AcpAgent::Claude => (child.thread.clone(), spawned_by_claude(child)),
        });
        if let Some((id, row)) = row {
            // The chat's row for it, which opens its thread and gives that its name.
            let mut told = Vec::new();
            if self.claude.is_some() {
                self.events.end_said(&mut told);
            }
            told.push((Some(id), ProviderRuntimeEventBody::ItemCompleted(row)));
            self.tell_all(None, told).await;
        }
        self.tell(Some(session), None, ProviderRuntimeEventBody::TurnStarted(TurnStartedPayload { model: None, effort: None })).await;
    }

    /// `session_message`: what Claude told a subagent, under the call that told it. The first is the one
    /// that started it, whose id is the subagent's in the chat, as with today's driver.
    async fn child_told(&mut self, message: &Value) {
        let (Some(session), Some(id)) = (message["recipientSessionId"].as_str(), message["messageId"].as_str()) else { return };
        let Some(child) = self.children.get_mut(session).filter(|child| child.thread.is_empty()) else { return };
        let said = message["content"].as_array().into_iter().flatten().filter_map(|part| part["text"].as_str());
        child.prompt = Some(said.collect::<String>()).filter(|said| !said.is_empty());
        child.thread = id.to_owned();
        self.begin_child(session).await;
    }

    /// Names a subagent heard of before Claude said who it is.
    async fn name_child(&mut self, session: &str, meta: &Value) {
        let Some(child) = self.children.get_mut(session).filter(|child| child.thread.is_empty()) else { return };
        child.thread = meta["claudeCode"]["parentToolUseId"].as_str().unwrap_or(session).to_owned();
        self.begin_child(session).await;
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
        self.turn = Some(Turn { id: id.clone(), prompt, plan, began: SystemTime::now() });
        let started = match &mut self.claude {
            None => TurnStartedPayload { model: self.chosen("model"), effort: self.chosen("reasoning_effort") },
            Some(claude) => {
                claude.turns += 1;
                self.events.planning = plan;
                let model = claude.model.as_deref().map(|model| strip_claude_context_window_suffix(model).to_owned());
                TurnStartedPayload { model, effort: None }
            }
        };
        self.out.tell(Some(id), None, None, ProviderRuntimeEventBody::TurnStarted(started)).await;
    }

    /// The prompt was answered: the turn is over.
    async fn finish(&mut self, answer: Result<Value, Error>) {
        match answer {
            Ok(answer) => {
                let reason = answer["stopReason"].as_str().unwrap_or("end_turn").to_owned();
                // Claude's turn is over so when its plan was kept for the person to answer.
                let planned = self.claude.is_some() && self.stop_by.is_none() && self.events.has_plan();
                if let Some(why) = self.cut_short(&reason).filter(|_| self.stop_by.is_none() && !planned) {
                    self.fail(why, Some(reason)).await;
                    return self.send_next().await;
                }
                let state = if reason == "cancelled" && !planned { RuntimeTurnState::Interrupted } else { RuntimeTurnState::Completed };
                self.end_turn(state, Some(reason), None).await;
            }
            Err(_) if self.stop_by.is_some() => self.end_turn(RuntimeTurnState::Interrupted, None, None).await,
            Err(error) => {
                let message = match self.out.agent {
                    agent if i32::from(error.code) == AUTH_REQUIRED => signed_out(agent).to_owned(),
                    AcpAgent::Codex => describe(&error),
                    AcpAgent::Claude => claude::describe(&error),
                };
                self.fail(message, None).await;
            }
        }
        self.send_next().await;
    }

    /// Why a turn that says it is over ended before its work was, which nothing else says.
    fn cut_short(&self, reason: &str) -> Option<String> {
        let name = self.name();
        match reason {
            "max_tokens" => Some(format!("{name} reached the maximum output length before completing the turn.")),
            "max_turn_requests" => Some(format!("{name} reached the most steps one turn may take. Send a message to have it go on.")),
            "refusal" => Some(format!("{name} declined this request. Rephrase it, or choose another model.")),
            _ => None,
        }
    }

    async fn fail(&mut self, message: String, reason: Option<String>) {
        let payload = RuntimeErrorPayload { message: message.clone(), class: Some(RuntimeErrorClass::ProviderError), detail: None };
        self.out.tell(self.turn_id(), None, None, ProviderRuntimeEventBody::RuntimeError(payload)).await;
        self.end_turn(RuntimeTurnState::Failed, reason, Some(message)).await;
    }

    /// Whether what was started then is a tool server. A command may be told of a little after it started.
    fn is_server(&self, started: SystemTime) -> bool {
        self.began.is_none_or(|began| started + Duration::from_secs(1) < began)
    }

    /// Whether the agent can be ended with nothing lost: no turn, no subagent, nothing asked, no command
    /// it left running, no time it is to wake by itself, and nothing the person allowed for this session alone.
    fn is_idle(&self) -> bool {
        let works = self.turn.is_some() || self.stop_by.is_some() || self.events.has_calls() || self.children.values().any(|child| child.turn.is_some());
        let waits = !(self.next.is_empty() && self.approvals.is_empty() && self.questions.is_empty());
        let wakes = self.events.wakes || self.children.values().any(|child| child.events.wakes);
        let allowed = self.lifted || self.granted || self.claude.as_ref().is_some_and(|claude| claude.allows_all || !claude.allowed.is_empty());
        !works && !waits && !wakes && !allowed && self.connection.runs().is_some_and(|runs| runs.into_iter().all(|started| self.is_server(started)))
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
        self.resolve_as(approval, decision, decision).await
    }

    /// Tells that the person decided on `decision`, and the agent `answer`.
    async fn resolve_as(&mut self, approval: Approval, decision: ProviderApprovalDecision, answer: ProviderApprovalDecision) -> Result<(), String> {
        let (id, who, request_type) = (approval.id.to_string(), approval.who.clone(), approval.kind);
        let answered = approval.answer(answer);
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
        let name = self.name();
        // What Claude does by itself gives way to the person, as with today's driver.
        if self.claude.is_some() && self.on_its_own() && matches!(command, SessionCommand::SendTurn { .. } | SessionCommand::SteerTurn { .. }) {
            self.end_turn(RuntimeTurnState::Completed, None, None).await;
        }
        match command {
            SessionCommand::SendTurn { reply, .. } if self.turn.is_some() => {
                let _ = reply.send(Err(anyhow!("{name} is still working on the last message.")));
            }
            SessionCommand::SendTurn { input, reply } => self.send_turn(input, reply).await,
            // Sent into the turn it would be worked on with leave to change things.
            SessionCommand::SteerTurn { input, reply } if self.claude.is_none() && plans(&input) && self.turn.as_ref().is_some_and(|turn| !turn.plan) => {
                let _ = reply.send(Err(anyhow!("Plan mode can start once Codex has finished.")));
            }
            // A command of Claude's is no message for the turn at work: it is the next one.
            SessionCommand::SteerTurn { input, reply } if self.claude.is_some() && self.turn.is_some() && is_claude_compaction_command(input.input.as_deref()) => {
                self.next.push_back((input, reply));
            }
            SessionCommand::SteerTurn { input, reply } => self.steer(input, reply).await,
            SessionCommand::StartReview { reply, .. } if self.claude.is_some() => {
                let _ = reply.send(Err(anyhow!("Provider 'claudeAgent' does not support native review.")));
            }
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
                    None => Err(anyhow!("{name} has no such subagent at work.")),
                });
            }
            SessionCommand::InterruptTurn { reply, .. } => {
                let _ = reply.send(self.interrupt().await);
            }
            SessionCommand::RespondToRequest { request_id, decision, reply } => {
                // Claude goes on from here, however long the person took.
                self.heard = Instant::now();
                let at = self.approvals.iter().position(|approval| approval.id == request_id);
                let result = match at {
                    Some(at) => self.respond(at, decision).await,
                    None => Err(anyhow!("Unknown pending approval request: {request_id}")),
                };
                let _ = reply.send(result);
            }
            SessionCommand::RespondToUserInput { request_id, answers, reply } => {
                self.heard = Instant::now();
                let at = self.questions.iter().position(|question| question.id == request_id);
                let _ = reply.send(match at {
                    Some(at) => {
                        let question = self.questions.remove(at);
                        self.resolve_question(question, Some(answers)).await.map_err(|why| anyhow!(why))
                    }
                    None => Err(anyhow!("Unknown pending user-input request: {request_id}")),
                });
            }
            SessionCommand::SetRuntimeMode { mode, reply } if self.claude.is_some() => {
                let _ = reply.send(self.set_runtime_mode(mode).await);
            }
            SessionCommand::SetRuntimeMode { mode, reply } => {
                let _ = reply.send(match permission_mode(mode) {
                    Some(mode) => {
                        self.wanted_mode = mode;
                        self.lifted = false;
                        Ok(())
                    }
                    None => Err(anyhow!("This permission mode needs the chat's session to start again.")),
                });
            }
            SessionCommand::IsIdle { reply } => {
                let _ = reply.send(Ok(self.is_idle()));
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
        if let Some(claude) = &mut self.claude {
            if decision == ProviderApprovalDecision::AcceptForSession {
                claude.allow_always(&approval);
            }
            // Declined as well when it is cancelled: ACP keeps "cancelled" for a turn that is stopped, and
            // this one goes on.
            let answer = if decision == ProviderApprovalDecision::Cancel { ProviderApprovalDecision::Decline } else { decision };
            return self.resolve_as(approval, decision, answer).await.map_err(|why| anyhow!(why));
        }
        let lifts = decision == ProviderApprovalDecision::AcceptForSession && approval.widens();
        self.granted |= decision == ProviderApprovalDecision::AcceptForSession && !lifts;
        let ends = decision == ProviderApprovalDecision::Cancel && !approval.widens();
        let who = approval.who.clone();
        self.resolve(approval, decision).await.map_err(|why| anyhow!(why))?;
        if lifts {
            // As today's driver: from the next turn on nothing is asked, and what waits is allowed.
            self.wanted_mode = FULL_ACCESS;
            self.lifted = true;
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

    fn stopped_before(&self) -> String {
        format!("The chat was stopped before {} took this message.", self.name())
    }

    async fn interrupt(&mut self) -> Result<()> {
        let Some(turn) = &self.turn else { return Ok(()) };
        let stopped = self.stopped_before();
        if self.claude.is_some() {
            // Told first, so that what it still asks is taken as stopped, not refused. Its subagents work
            // on, as with today's driver.
            self.connection.notify("session/cancel", json!({ "sessionId": self.id })).map_err(|error| anyhow!(describe(&error)))?;
            self.stop_by.get_or_insert_with(|| Instant::now() + STOP_TIMEOUT);
            self.end_waiting(&stopped);
            self.settle(Whose::Agent).await;
            return Ok(());
        }
        let asked = turn.prompt.is_some();
        // The adapter stops only what it was asked for: one Codex began by itself goes on through a
        // cancel, so the agent is ended with it. The next message opens the conversation again.
        self.halted = !asked;
        // What waited to be said after this turn is not said either.
        self.end_waiting(&stopped);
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

    /// The mode Claude is in now, which it may change by itself.
    fn take_mode(&mut self, mode: &Value) {
        if let Some(option) = self.options.iter_mut().find(|option| option["id"] == "mode") {
            option["currentValue"] = mode.clone();
        }
    }

    async fn set_option(&mut self, id: &str, value: &str) -> Result<()> {
        if self.option(id).is_some_and(|option| option["currentValue"] == value) {
            return Ok(());
        }
        let asked = self.connection.request("session/set_config_option", json!({ "sessionId": self.id, "configId": id, "value": value })).await;
        // Its answer says only "Invalid params".
        let answer = asked.map_err(|error| anyhow!("{} would not take \"{value}\" for {}: {}", self.name(), id.replace(['_', '-'], " "), describe(&error)))?;
        self.take_options(&answer);
        Ok(())
    }

    /// The message as ACP content, once the session is set as the message asks.
    async fn prepare(&mut self, input: &ProviderSendTurnInput) -> Result<Vec<Value>> {
        if self.claude.is_some() {
            return self.prepare_claude(input).await;
        }
        let prompt = self.prompt(input)?;
        self.set_modes(plans(input)).await?;
        let wanted = codex_model_selection_overrides(input.model_selection.as_ref());
        let mut model = normalize_codex_model_slug(wanted.model.as_deref());
        if model.as_deref() == Some(CODEX_SPARK_MODEL) && !self.offers("model", CODEX_SPARK_MODEL) {
            // As today's driver (`resolve_codex_model_for_account`): not every plan has this one. With the
            // default not offered either, the model stays the one Codex opened with.
            model = default_model_by_provider(ProviderKind::Codex).filter(|model| self.offers("model", model)).map(str::to_owned);
        }
        if let Some(model) = model {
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

    async fn prepare_claude(&mut self, input: &ProviderSendTurnInput) -> Result<Vec<Value>> {
        let prompt = self.prompt(input)?;
        let wanted = claude_selection(input.model_selection.as_ref()).map(claude::wanted);
        let Some(claude) = &self.claude else { return Ok(prompt) };
        let (model, effort, fast, ultracode) = (claude.model.clone(), claude.effort, claude.fast, claude.ultracode);
        // The model first: which modes and efforts there are is the model's.
        if let Some(wanted) = wanted.as_ref().filter(|wanted| model.as_ref() != Some(&wanted.model)) {
            self.set_option("model", &wanted.model).await?;
            self.claude.iter_mut().for_each(|claude| claude.model = Some(wanted.model.clone()));
        }
        self.set_claude_mode(plans(input)).await?;
        let Some(wanted) = wanted else { return Ok(prompt) };
        // What the chat never set stays as the person's own Claude settings have it.
        if let Some(level) = wanted.effort.or(effort.map(|_| "default")).filter(|level| self.offers("effort", level)) {
            self.set_option("effort", level).await?;
        }
        for (id, on, was) in [("ultracode", wanted.ultracode, ultracode), ("fast", wanted.fast, fast)] {
            let value = if on { "on" } else { "off" };
            if (on || was) && self.offers(id, value) {
                self.set_option(id, value).await?;
            }
        }
        if let Some(claude) = &mut self.claude {
            (claude.effort, claude.fast, claude.ultracode) = (wanted.effort, wanted.fast, wanted.ultracode);
        }
        Ok(prompt)
    }

    /// Puts Claude in the mode its next work is for. A mode it would not take is never made up for by
    /// one that asks less.
    async fn set_claude_mode(&mut self, plan: bool) -> Result<()> {
        let wanted = if plan { claude::PLAN } else { self.wanted_mode };
        let answer = self.set_option("mode", wanted).await;
        if answer.is_ok() && self.chosen("mode").as_deref() == Some(wanted) {
            return Ok(());
        }
        if !plan && wanted != claude::ASKS {
            // The adapter has a model without Auto accept every edit instead. What full access allows is
            // allowed all the same, as it is asked (`Claude::allows`).
            self.set_option("mode", claude::ASKS).await?;
            if self.chosen("mode").as_deref() == Some(claude::ASKS) {
                return Ok(());
            }
        }
        answer?;
        Err(anyhow!("Claude would not change its permissions."))
    }

    /// As today's driver: at once, but in a turn that only plans.
    async fn set_runtime_mode(&mut self, mode: RuntimeMode) -> Result<()> {
        let Some(claude) = &mut self.claude else { return Ok(()) };
        claude.runtime_mode = mode;
        if mode != RuntimeMode::FullAccess {
            claude.allows_all = false;
            claude.allowed.clear();
        }
        self.wanted_mode = claude_permission_mode(mode, None).unwrap_or(claude::ASKS);
        if !self.turn.as_ref().is_some_and(|turn| turn.plan) {
            self.set_claude_mode(false).await?;
        }
        if mode == RuntimeMode::FullAccess {
            for approval in std::mem::take(&mut self.approvals) {
                self.resolve(approval, ProviderApprovalDecision::Accept).await.map_err(|why| anyhow!(why))?;
            }
        }
        Ok(())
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
            Err(anyhow!("This version of {} has no plan mode. Update it with `{}`.", self.out.agent.program(), self.out.agent.install()))
        } else {
            Ok(())
        }
    }

    fn prompt(&self, input: &ProviderSendTurnInput) -> Result<Vec<Value>> {
        if let Some(claude) = &self.claude {
            return claude::prompt(input, &self.attachments_dir, claude.commands.as_ref());
        }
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
        if self.stop_by.is_some() {
            // The turn is on its way out: taken into it, the message would go with it.
            self.next.push_back((input, reply));
            return;
        }
        let prompt = match self.prompt(&input) {
            Ok(prompt) => prompt,
            Err(error) => {
                let _ = reply.send(Err(error));
                return;
            }
        };
        // Claude can go in and out of planning at work.
        let plan = plans(&input);
        if self.claude.is_some() && self.turn.as_ref().is_some_and(|turn| turn.plan != plan) {
            if let Err(error) = self.set_claude_mode(plan).await {
                let _ = reply.send(Err(error));
                return;
            }
            self.events.planning = plan;
            self.turn.iter_mut().for_each(|turn| turn.plan = plan);
        }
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
                let _ = reply.send(Err(anyhow!(self.stopped_before())));
            }
            // The turn had ended, or was about to: the message is the next one.
            Ok(Some("promptRequired")) if self.turn.is_none() => self.send_turn(input, reply).await,
            Ok(Some("promptRequired")) => self.next.push_back((input, reply)),
            Ok(_) => {
                let _ = reply.send(Err(anyhow!("{} could not take the message while it was working.", self.name())));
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
        let why = format!("{} ended unexpectedly: {why}", self.out.agent.program());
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
        if let Some(turn) = self.turn.as_ref().filter(|_| why.is_some() || self.halted) {
            // The agent did not stop its turn, so what that runs is ended here.
            self.connection.end_commands(turn.began);
        }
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
