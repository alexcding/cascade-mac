//! Codex over ACP against a recorded `codex-acp` 2.18.0 session
//! (`fixtures/codex-acp-turn-with-approval.jsonl`: Codex 0.180.0 on a fake model, one turn that runs
//! a command after an approval; the lists of models and commands are cut short) and another with two
//! subagents (`fixtures/codex-acp-subagents.jsonl`), then against messages of the same shapes: what
//! goes wrong, and which driver a chat gets.

#[path = "acp_claude/mod.rs"]
mod claude;

use std::{
    path::Path,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::Duration,
};

use cascade_chat::{
    agent_gateway::{AgentGateway, GatewayConnection},
    contracts::{
        base::{ApprovalRequestId, ThreadId},
        orchestration::{
            ClientThreadCommand, ModelSelection, OrchestrationLatestTurnState, OrchestrationSessionStatus, ProviderApprovalDecision,
            ProviderInteractionMode, ProviderKind, RuntimeMode,
        },
        provider::{ProviderSendTurnInput, ProviderSessionStartInput},
        provider_runtime::ProviderRuntimeEvent,
    },
    provider::{
        acp::{AcpAgent, ExternalAcp},
        adapter::{ProviderAdapter, ProviderSessionHandle},
        driver::ChatDriver,
        process::{ChildProcess, ProcessSpawner, ScriptedSpawner, SpawnSpec, Spawner},
    },
    ChatEngine, ChatEngineConfig,
};
use serde_json::{json, Value};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream, Lines},
    sync::{mpsc, oneshot},
    time::timeout,
};

const FIXTURE: &str = include_str!("fixtures/codex-acp-turn-with-approval.jsonl");
const SUBAGENTS: &str = include_str!("fixtures/codex-acp-subagents.jsonl");
const SESSION: &str = "01a2b38a-06c0-7d43-b8c9-318fc111c490";
const WAIT: Duration = Duration::from_secs(10);
const THREAD: &str = "thread-acp";

fn recorded() -> Vec<Value> {
    FIXTURE.lines().map(|line| serde_json::from_str(line).unwrap()).collect()
}

fn codex(codex: Arc<AtomicBool>) -> ExternalAcp {
    ExternalAcp { codex, ..ExternalAcp::default() }
}

fn start_input(runtime_mode: RuntimeMode) -> ProviderSessionStartInput {
    ProviderSessionStartInput {
        thread_id: ThreadId::new(THREAD),
        provider: None,
        lifecycle_generation: None,
        provider_instance_id: None,
        cwd: Some("/tmp/probe".into()),
        model_selection: None,
        resume_cursor: None,
        fork_source_resume_cursor: None,
        approval_policy: None,
        sandbox_mode: None,
        provider_options: None,
        auto_approve_synara_tools: None,
        runtime_mode,
        agent_gateway: None,
    }
}

fn message(text: &str) -> ProviderSendTurnInput {
    ProviderSendTurnInput {
        thread_id: ThreadId::new(THREAD),
        input: Some(text.into()),
        attachments: None,
        skills: None,
        mentions: None,
        model_selection: None,
        interaction_mode: None,
    }
}

fn kind(event: &ProviderRuntimeEvent) -> String {
    serde_json::to_value(event).unwrap()["type"].as_str().unwrap().to_owned()
}

fn payload(event: &ProviderRuntimeEvent) -> Value {
    serde_json::to_value(event).unwrap()["payload"].clone()
}

/// The adapter's side of a scripted process.
struct Agent {
    spec: SpawnSpec,
    stdin: Lines<BufReader<DuplexStream>>,
    stdout: DuplexStream,
    stderr: DuplexStream,
    exit: oneshot::Sender<Option<i32>>,
}

impl Agent {
    async fn spawned(spawner: &ScriptedSpawner) -> Self {
        let child = timeout(WAIT, spawner.next()).await.expect("nothing was started");
        Self { spec: child.spec, stdin: BufReader::new(child.stdin).lines(), stdout: child.stdout, stderr: child.stderr, exit: child.exit }
    }

    async fn read(&mut self) -> Option<Value> {
        let line = timeout(WAIT, self.stdin.next_line()).await.expect("Cascade went quiet").unwrap()?;
        Some(serde_json::from_str(&line).unwrap())
    }

    /// The next message, which must be this one.
    async fn expect(&mut self, method: &str) -> Value {
        let message = self.read().await.unwrap_or_else(|| panic!("stdin closed before {method}"));
        assert_eq!(message["method"], method, "{message}");
        message
    }

    async fn write(&mut self, message: Value) {
        self.stdout.write_all(format!("{message}\n").as_bytes()).await.unwrap();
    }

    async fn answer(&mut self, request: &Value, result: Value) {
        self.write(json!({ "jsonrpc": "2.0", "id": request["id"], "result": result })).await;
    }

    async fn refuse(&mut self, request: &Value, code: i32, message: &str) {
        self.write(json!({ "jsonrpc": "2.0", "id": request["id"], "error": { "code": code, "message": message } })).await;
    }

    async fn update(&mut self, update: Value) {
        self.write(json!({ "jsonrpc": "2.0", "method": "session/update", "params": { "sessionId": SESSION, "update": update } })).await;
    }

    async fn say(&mut self, id: &str, text: &str) {
        self.update(json!({ "sessionUpdate": "agent_message_chunk", "messageId": id, "content": { "type": "text", "text": text } })).await;
    }

    async fn ask(&mut self, id: i64, command: &str) {
        let options = json!([
            { "optionId": "allow_once", "name": "Yes, proceed", "kind": "allow_once" },
            { "optionId": "accept_execpolicy_amendment", "name": "Yes, and don't ask again", "kind": "allow_always" },
            { "optionId": "cancel", "name": "No", "kind": "reject_once" }
        ]);
        let call = json!({ "toolCallId": format!("exec-{id}"), "title": "short…", "kind": "execute", "status": "pending", "rawInput": { "command": command, "cwd": "/tmp/probe" } });
        self.write(json!({ "jsonrpc": "2.0", "id": id, "method": "session/request_permission", "params": { "sessionId": SESSION, "toolCall": call, "options": options } })).await;
    }

    /// The handshake, up to the request that opens the conversation.
    async fn opened_with(&mut self) -> Value {
        assert_eq!(self.spec.program, "codex-acp");
        let hello = self.expect("initialize").await;
        let mut answer = recorded()[0]["result"].clone();
        answer["protocolVersion"] = hello["params"]["protocolVersion"].clone();
        self.answer(&hello, answer).await;
        self.read().await.expect("stdin closed before the conversation was opened")
    }

    /// Opens the conversation as asked; the request that did, and the permission mode then set.
    async fn open(&mut self) -> (Value, String) {
        let open = self.opened_with().await;
        self.answer(&open, session()).await;
        let mode = self.expect("session/set_mode").await;
        self.answer(&mode, json!({})).await;
        (open, mode["params"]["modeId"].as_str().unwrap().to_owned())
    }

    async fn end_turn(&mut self, prompt: &Value, reason: &str) {
        self.answer(prompt, json!({ "stopReason": reason })).await;
    }

    fn die(self, code: i32) {
        let Self { stdin, stdout, stderr, exit, .. } = self;
        drop((stdin, stdout, stderr));
        let _ = exit.send(Some(code));
    }

    /// Reads until Cascade closes the pipe, then ends.
    async fn closed(mut self) {
        while let Some(message) = self.read().await {
            panic!("sent after the end: {message}");
        }
        let _ = self.exit.send(Some(0));
    }
}

/// `session/new`'s recorded answer.
fn session() -> Value {
    recorded().into_iter().find(|message| message["id"] == 2).unwrap()["result"].clone()
}

struct Chat {
    handle: ProviderSessionHandle,
    events: mpsc::Receiver<ProviderRuntimeEvent>,
    spawner: ScriptedSpawner,
}

impl Chat {
    fn start(input: ProviderSessionStartInput) -> Self {
        let spawner = ScriptedSpawner::new();
        let (sink, events) = mpsc::channel(4096);
        let driver = ChatDriver::new(AcpAgent::Codex, std::env::temp_dir(), Arc::new(AtomicBool::new(true)));
        Self { handle: driver.start_session(input, sink, Arc::new(spawner.clone())), events, spawner }
    }

    /// A chat with its first message sent: the agent, and that prompt.
    async fn working(input: ProviderSessionStartInput) -> (Self, Agent, Value) {
        let chat = Self::start(input);
        let sent = chat.send(message("go"));
        let mut agent = Agent::spawned(&chat.spawner).await;
        agent.open().await;
        let prompt = agent.expect("session/prompt").await;
        sent.await.unwrap().unwrap();
        (chat, agent, prompt)
    }

    fn send(&self, input: ProviderSendTurnInput) -> tokio::task::JoinHandle<anyhow::Result<cascade_chat::contracts::provider::ProviderTurnStartResult>> {
        let handle = self.handle.clone();
        tokio::spawn(async move { handle.send_turn(input).await })
    }

    async fn until(&mut self, last: &str) -> Vec<ProviderRuntimeEvent> {
        let mut seen: Vec<ProviderRuntimeEvent> = Vec::new();
        loop {
            let event = timeout(WAIT, self.events.recv())
                .await
                .unwrap_or_else(|_| panic!("timed out waiting for {last}; saw {:?}", seen.iter().map(kind).collect::<Vec<_>>()))
                .unwrap_or_else(|| panic!("the events ended before {last}"));
            let done = kind(&event) == last;
            seen.push(event);
            if done {
                return seen;
            }
        }
    }

    async fn stop(self, agent: Agent) {
        let handle = self.handle.clone();
        let stopping = tokio::spawn(async move { handle.stop().await });
        timeout(WAIT, agent.closed()).await.unwrap();
        stopping.await.unwrap().unwrap();
    }
}

fn request_id(event: &ProviderRuntimeEvent) -> ApprovalRequestId {
    ApprovalRequestId::new(event.request_id.as_ref().expect("an approval has an id").as_str())
}

#[tokio::test]
async fn a_recorded_turn_with_an_approval_runs_as_todays_driver_shows_it() {
    let mut chat = Chat::start(start_input(RuntimeMode::Auto));
    let sent = chat.send(message("please RUN it"));
    let mut agent = Agent::spawned(&chat.spawner).await;
    assert!(agent.spec.args.is_empty());
    assert_eq!(agent.spec.env, [("CODEX_PATH".to_owned(), "codex".to_owned())], "the person's own Codex");
    let script = tokio::spawn(async move {
        let mut asked: Vec<Value> = Vec::new();
        for mut line in recorded() {
            let is_answer = line.get("method").is_none();
            let is_mode_set = is_answer && line["id"] == 3;
            if is_answer {
                // The prompt was read when it came, before what the agent did about it.
                if line["id"] != 4 {
                    asked.push(agent.read().await.unwrap());
                }
                let request = asked.iter().rfind(|message| message.get("method").is_some()).unwrap();
                line["id"] = request["id"].clone();
            }
            let is_approval = !is_answer && line.get("id").is_some();
            agent.write(line).await;
            if is_approval {
                asked.push(agent.read().await.unwrap());
            }
            if is_mode_set {
                asked.push(agent.expect("session/prompt").await);
            }
        }
        (agent, asked)
    });

    let started = sent.await.unwrap().unwrap();
    assert_eq!(started.resume_cursor, Some(json!({ "threadId": SESSION })), "today's own cursor");
    let mut seen = chat.until("request.opened").await;
    let request = seen.last().unwrap().clone();
    let shown = payload(&request);
    assert_eq!(shown["requestType"], "command_execution_approval");
    assert_eq!(shown["detail"], "/bin/zsh -lc 'touch made.txt && echo made'");
    assert_eq!(request.turn_id, Some(started.turn_id.clone()));
    chat.handle.respond_to_request(request_id(&request), ProviderApprovalDecision::Accept).await.unwrap();
    seen.extend(chat.until("turn.completed").await);

    let kinds: Vec<String> = seen.iter().map(kind).collect();
    let mut left = kinds.iter();
    for wanted in [
        "session.state.changed", "session.started", "turn.started", "item.started", "request.opened", "request.resolved",
        "item.completed", "thread.token-usage.updated", "item.started", "content.delta", "item.completed", "turn.completed",
    ] {
        assert!(left.any(|kind| kind == wanted), "{wanted} missing or out of order in {kinds:?}");
    }
    let text: String = seen.iter().filter(|event| kind(event) == "content.delta").map(|event| payload(event)["delta"].as_str().unwrap().to_owned()).collect();
    assert_eq!(text, "All done after the tool. ");
    let command = seen.iter().map(payload).find(|row| row["itemType"] == "command_execution" && row["status"] == "completed").unwrap();
    let item = &command["data"]["item"];
    assert_eq!(item["command"], "/bin/zsh -lc 'touch made.txt && echo made'");
    assert_eq!((&item["aggregatedOutput"], &item["exitCode"]), (&json!("made\n"), &json!(0)));
    let usage = seen.iter().map(payload).find(|told| told["usage"].is_object()).unwrap();
    assert_eq!((&usage["usage"]["usedTokens"], &usage["usage"]["maxTokens"]), (&json!(15), &json!(258_400)));
    assert_eq!(payload(seen.last().unwrap())["state"], "completed");

    let (agent, asked) = script.await.unwrap();
    let methods: Vec<&str> = asked.iter().map(|message| message["method"].as_str().unwrap_or("answer")).collect();
    assert_eq!(methods, ["initialize", "session/new", "session/set_mode", "session/prompt", "answer"]);
    assert_eq!(asked[1]["params"], json!({ "cwd": "/tmp/probe", "mcpServers": [] }));
    assert_eq!(asked[2]["params"]["modeId"], "agent");
    assert_eq!(asked[3]["params"]["prompt"], json!([{ "type": "text", "text": "please RUN it" }]));
    assert_eq!(asked[4]["result"], json!({ "outcome": { "outcome": "selected", "optionId": "allow_once" } }));
    chat.stop(agent).await;
}

/// What the agent said before it answered the prompt is told within the turn, however close the two are.
#[tokio::test]
async fn the_last_words_belong_to_the_turn() {
    for _ in 0..20 {
        let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::FullAccess)).await;
        let mut burst = String::new();
        for n in 0..200 {
            let update = json!({ "sessionUpdate": "agent_message_chunk", "messageId": "m", "content": { "type": "text", "text": format!("{n} ") } });
            burst += &format!("{}\n", json!({ "jsonrpc": "2.0", "method": "session/update", "params": { "sessionId": SESSION, "update": update } }));
        }
        burst += &format!("{}\n", json!({ "jsonrpc": "2.0", "id": prompt["id"], "result": { "stopReason": "end_turn" } }));
        agent.stdout.write_all(burst.as_bytes()).await.unwrap();
        let seen = chat.until("turn.completed").await;
        assert_eq!(seen.iter().filter(|event| kind(event) == "content.delta").count(), 200);
        assert_eq!(kind(&seen[seen.len() - 2]), "item.completed");
        chat.stop(agent).await;
    }
}

#[tokio::test]
async fn stop_takes_back_an_open_approval_and_ends_the_turn() {
    let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::Auto)).await;
    agent.ask(7, "sleep 600").await;
    chat.until("request.opened").await;
    // A message sent to the turn, which Codex says must be one of its own: Stop takes it back too.
    let handle = chat.handle.clone();
    let steered = tokio::spawn(async move { handle.steer_turn(message("and this")).await });
    let steer = agent.expect("_session/steering").await;
    agent.answer(&steer, json!({ "outcome": "promptRequired" })).await;
    tokio::time::sleep(Duration::from_millis(50)).await;

    chat.handle.interrupt_turn(None).await.unwrap();
    assert!(steered.await.unwrap().is_err());
    let answer = agent.read().await.unwrap();
    assert_eq!((&answer["id"], &answer["result"]), (&json!(7), &json!({ "outcome": { "outcome": "selected", "optionId": "cancel" } })));
    assert_eq!(agent.expect("session/cancel").await["params"]["sessionId"], SESSION);
    agent.end_turn(&prompt, "cancelled").await;
    let seen = chat.until("turn.completed").await;
    assert!(seen.iter().any(|event| kind(event) == "request.resolved"));
    assert_eq!(payload(seen.last().unwrap())["state"], "interrupted");
    chat.stop(agent).await;
}

impl Agent {
    async fn status(&mut self, status: &str) {
        self.update(json!({ "sessionUpdate": "session_info_update", "_meta": { "codex": { "threadStatus": { "type": status } } } })).await;
    }
}

/// Codex goes on by itself when a command it left running ends. The adapter's cancel does not reach
/// that turn, so Stop ends the agent: no later than the chat says it stopped.
#[tokio::test]
async fn stop_ends_a_turn_codex_began_by_itself() {
    let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::FullAccess)).await;
    agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    agent.status("active").await;
    chat.until("turn.started").await;
    chat.handle.interrupt_turn(None).await.unwrap();
    assert!(timeout(Duration::from_millis(200), chat.events.recv()).await.is_err(), "said to be stopped while the agent runs");
    agent.closed().await;
    let seen = chat.until("session.exited").await;
    let ended = seen.iter().find(|event| kind(event) == "turn.completed").expect("the turn ended");
    assert_eq!(payload(ended)["state"], "interrupted");
}

#[tokio::test]
async fn a_turn_codex_began_by_itself_ends_when_it_fails() {
    let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::FullAccess)).await;
    agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    for (status, state) in [("systemError", "failed"), ("idle", "completed")] {
        agent.status("active").await;
        agent.status(status).await;
        assert_eq!(payload(chat.until("turn.completed").await.last().unwrap())["state"], state);
    }
    chat.stop(agent).await;
}

/// A tool that asks with no name, arguments or question: there is nothing a person could allow.
#[tokio::test]
async fn a_tool_that_cannot_be_shown_is_not_allowed() {
    let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::Auto)).await;
    let options = json!([
        { "optionId": "allow_once", "name": "Allow", "kind": "allow_once" },
        { "optionId": "allow_session", "name": "Allow for this session", "kind": "allow_always" },
        { "optionId": "cancel", "name": "Cancel", "kind": "reject_once" }
    ]);
    agent
        .write(json!({ "jsonrpc": "2.0", "id": 9, "method": "session/request_permission", "params": { "sessionId": SESSION,
            "toolCall": { "toolCallId": "unknown", "kind": "execute", "status": "pending" }, "options": options, "_meta": { "is_mcp_tool_approval": true } } }))
        .await;
    assert_eq!(agent.read().await.unwrap()["result"]["outcome"]["optionId"], "cancel");
    let seen = chat.until("runtime.warning").await;
    assert!(seen.iter().all(|event| kind(event) != "request.opened"));
    agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    chat.stop(agent).await;
}

/// What a person allowed for the session is the session's, so an agent that holds such is not one at rest.
#[tokio::test]
async fn a_tool_allowed_for_the_session_keeps_its_agent() {
    for (decision, idle) in [(ProviderApprovalDecision::Accept, true), (ProviderApprovalDecision::AcceptForSession, false)] {
        let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::Auto)).await;
        let options = json!([
            { "optionId": "allow_once", "name": "Allow", "kind": "allow_once" },
            { "optionId": "allow_session", "name": "Allow for this session", "kind": "allow_always" },
            { "optionId": "cancel", "name": "Cancel", "kind": "reject_once" }
        ]);
        let call = json!({ "toolCallId": "t", "title": "Look it up", "kind": "execute", "status": "pending", "rawInput": { "server": "helper", "tool": "look", "arguments": { "a": 1 } } });
        agent
            .write(json!({ "jsonrpc": "2.0", "id": 9, "method": "session/request_permission",
                "params": { "sessionId": SESSION, "toolCall": call, "options": options, "_meta": { "is_mcp_tool_approval": true } } }))
            .await;
        let asked = chat.until("request.opened").await;
        let id = ApprovalRequestId::new(asked.last().unwrap().request_id.as_ref().unwrap().to_string());
        chat.handle.respond_to_request(id, decision).await.unwrap();
        assert_eq!(agent.read().await.unwrap()["result"]["outcome"]["optionId"], if idle { "allow_once" } else { "allow_session" });
        agent.end_turn(&prompt, "end_turn").await;
        chat.until("turn.completed").await;
        assert_eq!(chat.handle.is_idle().await.unwrap(), idle);
        chat.stop(agent).await;
    }
}

/// A message waiting for the turn to end is not given to a session that is ending with it.
#[tokio::test]
async fn a_session_that_died_takes_nothing_more_once_its_turn_is_over() {
    let (mut chat, agent, _prompt) = Chat::working(start_input(RuntimeMode::Auto)).await;
    agent.die(1);
    chat.until("turn.completed").await;
    assert!(!chat.handle.is_alive());
}

#[tokio::test]
async fn an_approval_shows_the_whole_of_a_long_command() {
    let (mut chat, mut agent, _prompt) = Chat::working(start_input(RuntimeMode::Auto)).await;
    let command = format!("echo {}; rm -rf build", "x".repeat(60_000));
    agent.ask(3, &command).await;
    let asked = chat.until("request.opened").await;
    assert_eq!(payload(asked.last().unwrap())["detail"], command.as_str());
    chat.stop_unread(agent).await;
}

impl Chat {
    /// Stops while the agent is still owed an answer.
    async fn stop_unread(self, mut agent: Agent) {
        let handle = self.handle.clone();
        let stopping = tokio::spawn(async move { handle.stop().await });
        while agent.read().await.is_some() {}
        let _ = agent.exit.send(Some(0));
        stopping.await.unwrap().unwrap();
    }
}

/// "Always allow" lasts for the chat, and never writes a rule to the person's own Codex settings.
#[tokio::test]
async fn always_allow_lifts_the_questions_for_this_chat_alone() {
    let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::Auto)).await;
    agent.ask(1, "one").await;
    let asked = chat.until("request.opened").await;
    chat.handle.respond_to_request(request_id(asked.last().unwrap()), ProviderApprovalDecision::AcceptForSession).await.unwrap();
    assert_eq!(agent.read().await.unwrap()["result"]["outcome"]["optionId"], "allow_once");
    // The turn at work still asks, as its mode is not changed: it is answered for the person.
    agent.ask(2, "two").await;
    let answer = agent.read().await.unwrap();
    assert_eq!((&answer["id"], &answer["result"]["outcome"]["optionId"]), (&json!(2), &json!("allow_once")));
    agent.end_turn(&prompt, "end_turn").await;
    assert!(chat.until("turn.completed").await.iter().all(|event| kind(event) != "request.opened"));
    let sent = chat.send(message("next"));
    let mode = agent.expect("session/set_mode").await;
    assert_eq!(mode["params"]["modeId"], "agent-full-access");
    agent.answer(&mode, json!({})).await;
    let prompt = agent.expect("session/prompt").await;
    sent.await.unwrap().unwrap();
    agent.end_turn(&prompt, "end_turn").await;
    chat.stop(agent).await;
}

#[tokio::test]
async fn a_message_mid_turn_joins_it_or_is_the_next() {
    let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::FullAccess)).await;
    let steer = |chat: &Chat, text: &str| {
        let (handle, input) = (chat.handle.clone(), message(text));
        tokio::spawn(async move { handle.steer_turn(input).await })
    };
    let joined = steer(&chat, "use the other file");
    let asked = agent.expect("_session/steering").await;
    assert_eq!(asked["params"]["_meta"]["steering"]["idleBehavior"], "promptRequired");
    agent.answer(&asked, json!({ "outcome": "injected" })).await;
    let first = joined.await.unwrap().unwrap().turn_id;
    let told = chat.until("turn.steered").await;
    assert_eq!(told.last().unwrap().turn_id, Some(first.clone()));

    let late = steer(&chat, "/one more");
    let asked = agent.expect("_session/steering").await;
    agent.answer(&asked, json!({ "outcome": "promptRequired" })).await;
    agent.end_turn(&prompt, "end_turn").await;
    let next = agent.expect("session/prompt").await;
    // Behind an empty block, or the adapter would run it as a command of its own.
    assert_eq!(next["params"]["prompt"], json!([{ "type": "text", "text": "" }, { "type": "text", "text": "/one more" }]));
    assert_ne!(late.await.unwrap().unwrap().turn_id, first);
    agent.end_turn(&next, "end_turn").await;
    chat.stop(agent).await;
}

/// A message sent while a stopped turn is on its way out is the next turn's, not that one's to lose.
#[tokio::test]
async fn a_message_after_stop_is_a_turn_of_its_own() {
    let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::FullAccess)).await;
    chat.handle.interrupt_turn(None).await.unwrap();
    agent.expect("session/cancel").await;
    let handle = chat.handle.clone();
    let sent = tokio::spawn(async move { handle.steer_turn(message("rather this")).await });
    tokio::time::sleep(Duration::from_millis(50)).await;
    agent.end_turn(&prompt, "cancelled").await;
    let next = agent.expect("session/prompt").await;
    assert_eq!(next["params"]["prompt"][0]["text"], "rather this");
    sent.await.unwrap().unwrap();
    assert_eq!(payload(chat.until("turn.completed").await.last().unwrap())["state"], "interrupted");
    agent.end_turn(&next, "end_turn").await;
    chat.stop(agent).await;
}

/// Nothing is started only to be ended.
#[tokio::test]
async fn a_session_stopped_before_its_first_message_starts_no_agent() {
    let mut chat = Chat::start(start_input(RuntimeMode::FullAccess));
    chat.handle.stop().await.unwrap();
    chat.until("session.exited").await;
    assert!(timeout(Duration::from_millis(100), chat.spawner.next()).await.is_err());
}

/// Settings that need another session are taken by the next message's: until then the chat is not starting.
#[tokio::test]
async fn a_model_picked_at_rest_does_not_leave_the_chat_starting() {
    let (data, workspace) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (engine, spawner) = over_acp_engine(data.path()).await;
    engine.dispatch(create(workspace.path())).await.unwrap();
    engine.dispatch(turn_start(1)).await.unwrap();
    let mut agent = Agent::spawned(&spawner).await;
    agent.open().await;
    let prompt = agent.expect_past("session/prompt").await;
    agent.say("m1", "reply 1").await;
    agent.end_turn(&prompt, "end_turn").await;
    at_rest(&engine, THREAD, 1).await;
    let at = "2026-12-26T10:05:00.000Z";
    engine.dispatch(command(json!({ "type": "thread.runtime-mode.set", "commandId": "mode", "threadId": THREAD, "runtimeMode": "full-access", "createdAt": at }))).await.unwrap();
    engine.dispatch(command(json!({ "type": "thread.meta.update", "commandId": "model", "threadId": THREAD, "modelSelection": { "provider": "codex", "model": "gpt-6.3-astra" } }))).await.unwrap();
    assert!(agent.read().await.is_none(), "the session had the settings of before");
    let _ = agent.exit.send(Some(0));
    tokio::time::sleep(Duration::from_millis(100)).await;
    at_rest(&engine, THREAD, 1).await;

    let mut second = serde_json::to_value(turn_start(2)).unwrap();
    second["runtimeMode"] = json!("full-access");
    engine.dispatch(command(second)).await.unwrap();
    let mut agent = Agent::spawned(&spawner).await;
    let (open, mode) = agent.open().await;
    assert_eq!((&open["method"], mode.as_str()), (&json!("session/resume"), "agent-full-access"));
    let prompt = agent.expect_past("session/prompt").await;
    agent.say("m2", "reply 2").await;
    agent.end_turn(&prompt, "end_turn").await;
    at_rest(&engine, THREAD, 2).await;
    agent.leaves(&engine).await;
}

#[tokio::test]
async fn model_effort_and_speed_are_set_when_they_change() {
    let mut chat = Chat::start(start_input(RuntimeMode::FullAccess));
    let choose = |options: Value| {
        let selection: ModelSelection = serde_json::from_value(json!({ "provider": "codex", "model": "gpt-6.3-astra", "options": options })).unwrap();
        ProviderSendTurnInput { model_selection: Some(selection), ..message("go") }
    };
    let first = chat.send(choose(json!({ "reasoningEffort": "high", "fastMode": true })));
    let mut agent = Agent::spawned(&chat.spawner).await;
    let (_, mode) = agent.open().await;
    assert_eq!(mode, "agent-full-access");
    let mut options = session()["configOptions"].clone();
    for (id, value) in [("reasoning_effort", "high"), ("fast-mode", "fast")] {
        let set = agent.expect("session/set_config_option").await;
        assert_eq!((&set["params"]["configId"], &set["params"]["value"]), (&json!(id), &json!(value)));
        options.as_array_mut().unwrap().iter_mut().find(|option| option["id"] == id).unwrap()["currentValue"] = json!(value);
        agent.answer(&set, json!({ "configOptions": options })).await;
    }
    let prompt = agent.expect("session/prompt").await;
    first.await.unwrap().unwrap();
    agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    // Nothing changed; and a speed this model does not have fails nothing.
    let second = chat.send(choose(json!({ "reasoningEffort": "high", "serviceTier": "ultrafast" })));
    let prompt = agent.expect("session/prompt").await;
    second.await.unwrap().unwrap();
    agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    // One Codex refuses is said, and starts no turn.
    let third = chat.send(choose(json!({ "reasoningEffort": "wild" })));
    let set = agent.expect("session/set_config_option").await;
    agent.refuse(&set, -32602, "Invalid params").await;
    let error = third.await.unwrap().unwrap_err().to_string();
    assert!(error.contains("\"wild\" for reasoning effort"), "{error}");
    chat.stop(agent).await;
}

/// A conversation that is gone is begun again by the engine, which tells the new one what was said: Codex
/// would otherwise go on as if nothing had been. The person sees one turn, and what the agent now knows.
#[tokio::test]
async fn a_conversation_that_is_gone_is_begun_again_and_told_the_chat() {
    let (data, workspace) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (engine, spawner) = over_acp_engine(data.path()).await;
    engine.dispatch(create(workspace.path())).await.unwrap();
    engine.dispatch(turn_start(1)).await.unwrap();
    let mut agent = Agent::spawned(&spawner).await;
    agent.open().await;
    let prompt = agent.expect_past("session/prompt").await;
    agent.say("m1", "reply 1").await;
    agent.end_turn(&prompt, "end_turn").await;
    at_rest(&engine, THREAD, 1).await;
    agent.leaves(&engine).await;

    let (engine, spawner) = over_acp_engine(data.path()).await;
    engine.dispatch(turn_start(2)).await.unwrap();
    let mut agent = Agent::spawned(&spawner).await;
    let resume = agent.opened_with().await;
    assert_eq!((&resume["method"], &resume["params"]["sessionId"]), (&json!("session/resume"), &json!(SESSION)));
    agent.refuse(&resume, -32002, "Session not found").await;
    agent.closed().await;
    let mut agent = Agent::spawned(&spawner).await;
    let (open, _) = agent.open().await;
    assert_eq!(open["method"], "session/new");
    let prompt = agent.expect_past("session/prompt").await;
    let told = prompt["params"]["prompt"].to_string();
    assert!(told.contains("reply 1") && told.contains("turn 2"), "{told}");
    agent.say("m2", "reply 2").await;
    agent.end_turn(&prompt, "end_turn").await;
    let thread = at_rest(&engine, THREAD, 2).await;
    let kinds: Vec<&str> = thread.activities.iter().map(|activity| activity.kind.as_str()).collect();
    assert!(kinds.contains(&"provider.context.changed"), "{kinds:?}");
    assert!(!kinds.iter().any(|kind| kind.contains("error") || kind.contains("failed")), "{kinds:?}");
    agent.leaves(&engine).await;
}

async fn over_acp_engine(data: &Path) -> (ChatEngine, ScriptedSpawner) {
    let spawner = ScriptedSpawner::new();
    let config = ChatEngineConfig {
        spawner: Arc::new(spawner.clone()),
        external_acp: codex(Arc::new(AtomicBool::new(true))),
        ..ChatEngineConfig::new(data.to_path_buf(), Arc::new(|_| {}))
    };
    (ChatEngine::start(config).await.unwrap(), spawner)
}

/// The thread, once `turns` turns of it have been answered and nothing works.
async fn at_rest(engine: &ChatEngine, thread: &str, turns: usize) -> cascade_chat::contracts::orchestration::OrchestrationThread {
    let deadline = std::time::Instant::now() + WAIT;
    loop {
        let thread = engine.thread(ThreadId::new(thread)).await.unwrap().unwrap();
        let ready = thread.session.as_ref().is_some_and(|session| session.status == OrchestrationSessionStatus::Ready);
        if ready && thread.messages.len() == turns * 2 && !thread.messages.iter().any(|message| message.streaming) {
            return thread;
        }
        assert!(std::time::Instant::now() < deadline, "turn {turns}: {}", serde_json::to_string_pretty(&thread).unwrap());
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// As if this long went by, for everything that waits.
async fn pass(minutes: u64) {
    tokio::time::sleep(Duration::from_millis(50)).await;
    tokio::time::pause();
    tokio::time::advance(Duration::from_secs(minutes * 60)).await;
    tokio::time::resume();
    tokio::time::sleep(Duration::from_millis(100)).await;
}

fn on_thread(command_: ClientThreadCommand, thread: &str) -> ClientThreadCommand {
    let mut value = serde_json::to_value(command_).unwrap();
    value["threadId"] = json!(thread);
    value["commandId"] = json!(format!("{}-{thread}", value["commandId"].as_str().unwrap()));
    if value["message"].is_object() {
        value["message"]["messageId"] = json!(format!("{}-{thread}", value["message"]["messageId"].as_str().unwrap()));
    }
    command(value)
}

/// An agent at rest ten minutes is ended, which the chat does not show, and the next message goes on in
/// the same conversation. One at work, or waiting for the person, is let be.
#[tokio::test]
async fn an_agent_at_rest_is_ended_and_its_conversation_resumed() {
    let (data, workspace) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (engine, spawner) = over_acp_engine(data.path()).await;
    engine.dispatch(create(workspace.path())).await.unwrap();
    engine.dispatch(turn_start(1)).await.unwrap();
    let mut agent = Agent::spawned(&spawner).await;
    agent.open().await;
    let prompt = agent.expect_past("session/prompt").await;
    pass(30).await;
    agent.ask(7, "ls").await;
    pass(30).await;
    agent.say("m1", "reply 1").await;
    agent.end_turn(&prompt, "end_turn").await;
    // The question goes with its turn.
    let withdrawn = agent.read().await.expect("ended while it worked");
    assert_eq!(withdrawn["id"], 7);
    let before = at_rest(&engine, THREAD, 1).await;
    pass(5).await;
    assert!(timeout(Duration::from_millis(200), agent.read()).await.is_err(), "ended too soon");
    pass(6).await;
    assert!(agent.read().await.is_none(), "an agent at rest is ended");
    let _ = agent.exit.send(Some(0));
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(at_rest(&engine, THREAD, 1).await, before, "the chat shows nothing of it");

    engine.dispatch(turn_start(2)).await.unwrap();
    let mut agent = Agent::spawned(&spawner).await;
    let (open, _) = agent.open().await;
    assert_eq!((&open["method"], &open["params"]["sessionId"]), (&json!("session/resume"), &json!(SESSION)));
    let prompt = agent.expect_past("session/prompt").await;
    assert_eq!(prompt["params"]["prompt"], json!([{ "type": "text", "text": "turn 2" }]));
    agent.say("m2", "reply 2").await;
    agent.end_turn(&prompt, "end_turn").await;
    at_rest(&engine, THREAD, 2).await;
    agent.leaves(&engine).await;
}

/// Past four at rest the longest goes after two minutes, but never one the person allowed things in.
#[tokio::test]
async fn no_more_than_four_agents_at_rest_are_kept() {
    let (data, workspace) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (engine, spawner) = over_acp_engine(data.path()).await;
    let mut agents = Vec::new();
    for at in 0..6 {
        let thread = format!("chat-{at}");
        engine.dispatch(on_thread(create(workspace.path()), &thread)).await.unwrap();
        engine.dispatch(on_thread(turn_start(1), &thread)).await.unwrap();
        let mut agent = Agent::spawned(&spawner).await;
        agent.open().await;
        let prompt = agent.expect_past("session/prompt").await;
        if at == 0 {
            agent.ask(9, "ls").await;
            let request = loop {
                let asked = engine.thread(ThreadId::new(&thread)).await.unwrap().unwrap();
                let id = asked.activities.iter().find(|row| row.kind == "approval.requested").map(|row| row.payload["requestId"].as_str().unwrap().to_owned());
                if let Some(id) = id { break id }
                tokio::time::sleep(Duration::from_millis(10)).await;
            };
            engine.dispatch(command(json!({
                "type": "thread.approval.respond", "commandId": "allow", "threadId": thread, "requestId": request,
                "decision": "acceptForSession", "createdAt": "2026-12-26T10:00:00.000Z",
            }))).await.unwrap();
            assert_eq!(agent.read().await.unwrap()["id"], 9);
        }
        agent.say("m1", "reply 1").await;
        agent.end_turn(&prompt, "end_turn").await;
        at_rest(&engine, &thread, 1).await;
        agents.push(agent);
    }
    pass(1).await;
    pass(2).await;
    let mut ended = Vec::new();
    for (at, agent) in agents.iter_mut().enumerate() {
        if let Ok(None) = timeout(Duration::from_millis(100), agent.read()).await {
            ended.push(at);
        }
    }
    assert_eq!(ended, [1]);
    let done: Vec<_> = agents.into_iter().map(|mut agent| tokio::spawn(async move { while agent.read().await.is_some() {} let _ = agent.exit.send(Some(0)); })).collect();
    engine.shutdown().await;
    for one in done { one.await.unwrap(); }
}

#[tokio::test]
async fn a_fork_forks_the_conversation_it_came_from() {
    let input = ProviderSessionStartInput { fork_source_resume_cursor: Some(json!({ "threadId": "source" })), ..start_input(RuntimeMode::Auto) };
    let chat = Chat::start(input);
    let sent = chat.send(message("go"));
    let mut agent = Agent::spawned(&chat.spawner).await;
    let (open, _) = agent.open().await;
    assert_eq!((&open["method"], &open["params"]["sessionId"]), (&json!("session/fork"), &json!("source")));
    let prompt = agent.expect("session/prompt").await;
    assert_eq!(sent.await.unwrap().unwrap().resume_cursor, Some(json!({ "threadId": SESSION })), "the fork's own");
    agent.end_turn(&prompt, "end_turn").await;
    chat.stop(agent).await;
}

#[tokio::test]
async fn a_missing_adapter_says_how_to_go_on() {
    struct Missing;
    impl Spawner for Missing {
        fn spawn(&self, _: &SpawnSpec) -> std::io::Result<ChildProcess> {
            Err(std::io::Error::new(std::io::ErrorKind::NotFound, "No such file or directory"))
        }
    }
    let (sink, mut events) = mpsc::channel(64);
    let driver = ChatDriver::new(AcpAgent::Codex, std::env::temp_dir(), Arc::new(AtomicBool::new(true)));
    let handle = driver.start_session(start_input(RuntimeMode::Auto), sink, Arc::new(Missing));
    let error = handle.send_turn(message("go")).await.unwrap_err().to_string();
    for part in ["codex-acp is not installed", "npm install -g @agentclientprotocol/codex-acp", "Use external ACP for Codex chats"] {
        assert!(error.contains(part), "{error}");
    }
    let mut last = None;
    while let Some(event) = timeout(WAIT, events.recv()).await.unwrap() {
        last = Some(event);
    }
    assert_eq!(kind(&last.unwrap()), "session.exited");
    assert!(!handle.is_alive());
}

#[tokio::test]
async fn an_adapter_that_dies_as_it_starts_says_why() {
    let mut chat = Chat::start(start_input(RuntimeMode::Auto));
    let sent = chat.send(message("go"));
    let mut agent = Agent::spawned(&chat.spawner).await;
    agent.expect("initialize").await;
    agent.stderr.write_all(b"Node.js 22 or newer is needed\n").await.unwrap();
    agent.die(1);
    let error = sent.await.unwrap().unwrap_err().to_string();
    assert_eq!(error, "codex-acp ended while it was starting: Node.js 22 or newer is needed");
    let seen = chat.until("session.exited").await;
    assert!(payload(seen.last().unwrap()).to_string().contains("Node.js 22"));
}

#[tokio::test]
async fn an_adapter_that_dies_mid_turn_fails_the_turn_and_says_why() {
    let (mut chat, mut agent, _prompt) = Chat::working(start_input(RuntimeMode::Auto)).await;
    agent.say("m", "Half a sen").await;
    chat.until("content.delta").await;
    agent.stderr.write_all(b"noise\nout of memory\n").await.unwrap();
    agent.die(1);
    let seen = chat.until("session.exited").await;
    let kinds: Vec<String> = seen.iter().map(kind).collect();
    assert_eq!(kinds, ["runtime.error", "item.completed", "turn.completed", "session.exited"]);
    assert_eq!(payload(&seen[2])["state"], "failed");
    for event in [&seen[0], &seen[3]] {
        assert!(payload(event).to_string().contains("codex-acp ended unexpectedly: out of memory"), "{}", payload(event));
    }
    assert!(chat.handle.send_turn(message("again")).await.is_err());
}

impl Agent {
    async fn child(&mut self, session: &str, state: Value) {
        self.update(json!({ "sessionUpdate": "subagent_update", "sessionId": session, "title": "Helper", "state": state })).await;
    }

    async fn question(&mut self, id: i64, properties: Value, meta: Value) {
        let schema = json!({ "type": "object", "properties": properties });
        let params = json!({ "sessionId": SESSION, "mode": "form", "message": "Which?", "requestedSchema": schema, "_meta": meta });
        self.write(json!({ "jsonrpc": "2.0", "id": id, "method": "elicitation/create", "params": params })).await;
    }
}

fn place() -> Value {
    let about = json!({ "codex": { "isOther": true, "isSecret": false } });
    let options = json!([{ "const": "Here", "title": "Here", "description": "this folder" }, { "const": "None of the above", "title": "None of the above" }]);
    json!({
        "where": { "title": "Which place?", "description": "Place", "_meta": about, "type": "string", "oneOf": options },
        "where_note": { "type": "string", "title": "Additional answer or note", "_meta": { "codex": { "questionId": "where", "role": "user_note" } } }
    })
}

/// The recorded subagents, in the engine: each has a thread of its own with its words and its command,
/// what it asks is asked in the chat, and it works on past the turn that started it.
#[tokio::test]
async fn recorded_subagents_have_threads_of_their_own() {
    let (data, workspace) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let spawner = ScriptedSpawner::new();
    let config = ChatEngineConfig {
        spawner: Arc::new(spawner.clone()),
        external_acp: codex(Arc::new(AtomicBool::new(true))),
        ..ChatEngineConfig::new(data.path().to_path_buf(), Arc::new(|_| {}))
    };
    let engine = ChatEngine::start(config).await.unwrap();
    engine.dispatch(create(workspace.path())).await.unwrap();
    engine.dispatch(turn_start(1)).await.unwrap();
    let mut agent = Agent::spawned(&spawner).await;
    agent.open().await;
    let mut prompt = agent.expect_past("session/prompt").await;
    let thread = |id: &str| engine.thread(ThreadId::new(id));
    let child_id = |session: &str| format!("subagent:{THREAD}:{}", session.rsplit(':').next().unwrap());
    let mut turn = 1;
    let mut children = Vec::new();
    for line in SUBAGENTS.lines() {
        let message: Value = serde_json::from_str(line).unwrap();
        if message.get("result").is_some() {
            agent.end_turn(&prompt, "end_turn").await;
            turn += 1;
            if turn == 2 {
                engine.dispatch(turn_start(2)).await.unwrap();
                prompt = agent.expect_past("session/prompt").await;
            }
            continue;
        }
        let asks = message.get("id").is_some();
        let child = message["params"]["sessionId"].as_str().map(child_id);
        agent.write(message).await;
        if !asks {
            continue;
        }
        let child = child.unwrap();
        let deadline = tokio::time::Instant::now() + WAIT;
        let row = loop {
            let asked = thread(THREAD).await.unwrap().unwrap().activities.into_iter().filter(|row| row.kind == "approval.requested");
            let found = asked.skip(children.len()).next();
            if let Some(row) = found {
                break row;
            }
            assert!(tokio::time::Instant::now() < deadline, "nothing was asked for {child}");
            tokio::time::sleep(Duration::from_millis(10)).await;
        };
        let shown = ["/bin/zsh -lc 'touch made.txt && echo made'\nAsked by the subagent Second", "cascade: probe_tool\n{\"a\":1}\nAsked by the subagent Helper 31081"][children.len()];
        assert_eq!(row.payload["detail"], shown);
        let answer = json!({ "type": "thread.approval.respond", "commandId": format!("answer-{child}"), "threadId": THREAD,
            "requestId": row.payload["requestId"], "decision": "accept", "createdAt": "2026-12-26T10:05:00.000Z" });
        engine.dispatch(command(answer)).await.unwrap();
        assert_eq!(agent.read().await.unwrap()["result"]["outcome"]["optionId"], "allow_once");
        children.push(child);
    }
    let title = ["Second", "Helper 31081"];
    let deadline = tokio::time::Instant::now() + WAIT;
    for (child, title) in children.iter().zip(title) {
        let child = loop {
            let child = thread(child).await.unwrap().unwrap();
            if child.latest_turn.as_ref().is_some_and(|turn| turn.state == OrchestrationLatestTurnState::Completed) {
                break child;
            }
            assert!(tokio::time::Instant::now() < deadline, "{}", serde_json::to_string_pretty(&child).unwrap());
            tokio::time::sleep(Duration::from_millis(10)).await;
        };
        assert_eq!((child.title.as_str(), child.parent_thread_id.as_ref().map(ThreadId::as_str)), (title, Some(THREAD)));
        assert_eq!(child.messages.iter().map(|message| message.text.trim()).collect::<Vec<_>>(), ["All done after the tool."]);
        assert!(child.activities.iter().any(|row| row.kind == "tool.completed"));
    }
    let parent = thread(THREAD).await.unwrap().unwrap();
    assert_eq!(parent.latest_turn.unwrap().state, OrchestrationLatestTurnState::Completed);
    assert_eq!(parent.activities.iter().filter(|row| row.kind == "approval.resolved").count(), 2);
    // The chat's rows open them.
    let opens: Vec<String> = parent.activities.iter().filter_map(|row| row.payload["data"]["item"]["receiverThreadIds"][0].as_str()).map(child_id).collect();
    assert_eq!(opens, children);
    let ended = tokio::spawn(async move { while agent.read().await.is_some() {} let _ = agent.exit.send(Some(0)); });
    engine.shutdown().await;
    ended.await.unwrap();
}

/// One subagent is stopped by itself, and the turn that started it goes on; the chat's end ends them all.
#[tokio::test]
async fn one_subagent_is_stopped_and_the_turn_goes_on() {
    let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::Auto)).await;
    let session = |name: &str| format!("{SESSION}:subagent:{name}");
    for name in ["one", "two"] {
        agent.child(&session(name), json!({ "state": "running" })).await;
    }
    let of = |event: &ProviderRuntimeEvent| event.provider_refs.as_ref().and_then(|refs| refs.provider_thread_id.clone());
    chat.until("turn.started").await;
    chat.until("turn.started").await;
    chat.until("turn.started").await;
    let handle = chat.handle.clone();
    let stopping = tokio::spawn(async move { handle.interrupt_subagent(None, "one".into()).await });
    let cancel = agent.expect("session/cancel").await;
    assert_eq!(cancel["params"]["sessionId"], session("one"));
    stopping.await.unwrap().unwrap();
    agent.child(&session("one"), json!({ "state": "idle", "stopReason": "cancelled" })).await;
    let ended = chat.until("turn.completed").await.pop().unwrap();
    assert_eq!((of(&ended).as_deref(), payload(&ended)["state"].as_str()), (Some("one"), Some("interrupted")));
    agent.end_turn(&prompt, "end_turn").await;
    let ended = chat.until("turn.completed").await.pop().unwrap();
    assert_eq!((of(&ended), payload(&ended)["state"].as_str()), (None, Some("completed")));

    // Asked after the turn that started it was over, and taken back with it.
    let options = json!([{ "optionId": "allow_once", "kind": "allow_once" }, { "optionId": "cancel", "kind": "reject_once" }]);
    let call = json!({ "toolCallId": "e", "kind": "execute", "rawInput": { "command": "ls" } });
    agent
        .write(json!({ "jsonrpc": "2.0", "id": 9, "method": "session/request_permission", "params": { "sessionId": session("two"), "toolCall": call, "options": options } }))
        .await;
    assert_eq!(payload(&chat.until("request.opened").await.pop().unwrap())["detail"], "ls\nAsked by the subagent Helper");
    let handle = chat.handle.clone();
    let stopping = tokio::spawn(async move { handle.stop().await });
    assert_eq!(agent.read().await.unwrap()["result"]["outcome"]["optionId"], "cancel");
    timeout(WAIT, agent.closed()).await.unwrap();
    let ended = chat.until("turn.completed").await.pop().unwrap();
    assert_eq!((of(&ended).as_deref(), payload(&ended)["state"].as_str()), (Some("two"), Some("interrupted")));
    stopping.await.unwrap().unwrap();
}

/// Codex's app-server died under the adapter: no `idle` will follow.
#[tokio::test]
async fn a_lost_subagent_is_not_left_at_work() {
    let (mut chat, mut agent, _prompt) = Chat::working(start_input(RuntimeMode::Auto)).await;
    let session = format!("{SESSION}:subagent:one");
    agent.child(&session, json!({ "state": "running" })).await;
    chat.until("turn.started").await;
    chat.until("turn.started").await;
    agent.child(&session, json!({ "state": "unknown" })).await;
    let ended = chat.until("turn.completed").await.pop().unwrap();
    assert_eq!(ended.provider_refs.as_ref().unwrap().provider_thread_id.as_deref(), Some("one"));
    assert_eq!(payload(&ended)["state"], "interrupted");
}

#[tokio::test]
async fn a_question_is_answered_or_taken_back() {
    let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::Auto)).await;
    agent.question(1, place(), json!({ "codex": { "autoResolutionMs": null } })).await;
    let asked = chat.until("user-input.requested").await.pop().unwrap();
    let options = json!([{ "label": "Here", "description": "this folder" }]);
    assert_eq!(payload(&asked)["questions"], json!([{ "id": "where", "header": "Place", "question": "Which place?", "options": options }]));
    let answers = serde_json::from_value(json!({ "where": "Elsewhere" })).unwrap();
    chat.handle.respond_to_user_input(request_id(&asked), answers).await.unwrap();
    let answer = agent.read().await.unwrap();
    assert_eq!(answer["result"], json!({ "action": "accept", "content": { "where": "None of the above", "where_note": "Elsewhere" } }));
    assert_eq!(payload(&chat.until("user-input.resolved").await.pop().unwrap())["answers"], json!({ "where": "Elsewhere" }));

    // Codex goes on without an answer after a while.
    agent.question(2, place(), json!({})).await;
    let asked = chat.until("user-input.requested").await.pop().unwrap();
    agent.write(json!({ "jsonrpc": "2.0", "method": "$/cancel_request", "params": { "requestId": 2 } })).await;
    let taken = chat.until("user-input.resolved").await.pop().unwrap();
    assert_eq!(taken.request_id, asked.request_id);
    assert_eq!(agent.read().await.unwrap()["id"], 2);

    // One Codex does not wait for is a message already; an MCP server's form is not ours to fill in.
    agent.question(3, place(), json!({ "codex": { "delivery": "async" } })).await;
    agent.question(4, json!({ "token": { "type": "string", "title": "Token" } }), json!({})).await;
    let declined = agent.read().await.unwrap();
    assert_eq!((&declined["id"], &declined["result"]["action"]), (&json!(4), &json!("decline")));
    assert!(chat.until("runtime.warning").await.iter().all(|event| kind(event) != "user-input.requested"));

    // Stop takes an open one off the screen.
    agent.question(5, place(), json!({})).await;
    chat.until("user-input.requested").await;
    chat.handle.interrupt_turn(None).await.unwrap();
    assert_eq!(agent.read().await.unwrap()["result"]["action"], "cancel");
    agent.expect("session/cancel").await;
    chat.until("user-input.resolved").await;
    agent.end_turn(&prompt, "cancelled").await;
    chat.until("turn.completed").await;
    chat.stop(agent).await;
}

/// A plan ends its turn: the adapter's own question whether to build it is never answered with yes.
#[tokio::test]
async fn plan_mode_ends_with_a_plan_and_builds_nothing() {
    let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::Auto)).await;
    let planning = || ProviderSendTurnInput { interaction_mode: Some(ProviderInteractionMode::Plan), ..message("plan it") };
    // Not into a turn that may change things.
    assert!(chat.handle.steer_turn(planning()).await.is_err());
    agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;

    let sent = chat.send(planning());
    let set = agent.expect("session/set_config_option").await;
    assert_eq!((&set["params"]["configId"], &set["params"]["value"]), (&json!("collaboration_mode"), &json!("plan")));
    let mut planned = session();
    for option in planned["configOptions"].as_array_mut().unwrap() {
        if option["id"] == "collaboration_mode" {
            option["currentValue"] = json!("plan");
        }
    }
    agent.answer(&set, planned).await;
    let prompt = agent.expect("session/prompt").await;
    sent.await.unwrap().unwrap();
    for content in ["# The", "# The plan"] {
        agent.update(json!({ "sessionUpdate": "plan_update", "plan": { "type": "markdown", "planId": "p", "content": content } })).await;
    }
    let options = json!([{ "optionId": "implement_plan", "kind": "allow_once" }, { "optionId": "revise_plan", "kind": "reject_once" }]);
    let call = json!({ "toolCallId": "plan-review:p", "kind": "switch_mode", "status": "pending", "title": "Implement this plan?", "rawInput": { "plan": "# The plan" } });
    agent
        .write(json!({ "jsonrpc": "2.0", "id": 9, "method": "session/request_permission", "params": { "sessionId": SESSION, "toolCall": call, "options": options } }))
        .await;
    assert_eq!(agent.read().await.unwrap()["result"]["outcome"]["optionId"], "revise_plan");
    agent.update(json!({ "sessionUpdate": "tool_call_update", "toolCallId": "plan-review:p", "status": "completed", "rawOutput": "User kept the session in plan mode." })).await;
    agent.end_turn(&prompt, "end_turn").await;
    let seen = chat.until("turn.completed").await;
    assert_eq!(seen.iter().map(kind).collect::<Vec<_>>(), ["turn.started", "turn.proposed.completed", "turn.completed"]);
    assert_eq!(payload(&seen[1])["planMarkdown"], "# The plan");

    // The next message may change things again.
    let sent = chat.send(message("build it"));
    assert_eq!(agent.expect("session/set_config_option").await["params"]["value"], "default");
    drop(sent);
    agent.die(1);
}

#[tokio::test]
async fn a_review_and_compacting_are_commands_of_the_adapters() {
    let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::Auto)).await;
    let target = |value: Value| serde_json::from_value(value).unwrap();
    assert!(chat.handle.start_review(target(json!({ "type": "uncommittedChanges" }))).await.is_err(), "not into a turn at work");
    agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    for (asked, sent) in [(json!({ "type": "uncommittedChanges" }), "/review"), (json!({ "type": "baseBranch", "branch": "main" }), "/review-branch main")] {
        chat.handle.start_review(target(asked)).await.unwrap();
        let prompt = agent.expect("session/prompt").await;
        assert_eq!(prompt["params"]["prompt"], json!([{ "type": "text", "text": sent }]));
        agent.end_turn(&prompt, "end_turn").await;
        chat.until("turn.completed").await;
    }
    let sent = chat.send(message("/compact"));
    let prompt = agent.expect("session/prompt").await;
    sent.await.unwrap().unwrap();
    assert_eq!(prompt["params"]["prompt"], json!([{ "type": "text", "text": "/compact" }]));
    agent.update(json!({ "sessionUpdate": "tool_call", "toolCallId": "k", "kind": "think", "title": "Compact conversation", "status": "in_progress" })).await;
    agent.update(json!({ "sessionUpdate": "tool_call_update", "toolCallId": "k", "status": "completed" })).await;
    agent.end_turn(&prompt, "end_turn").await;
    let seen = chat.until("turn.completed").await;
    let rows: Vec<Value> = seen.iter().filter(|event| kind(event).starts_with("item.")).map(payload).collect();
    assert_eq!(rows.iter().map(|row| (row["itemType"].as_str().unwrap(), row["status"].as_str().unwrap())).collect::<Vec<_>>(),
        [("context_compaction", "inProgress"), ("context_compaction", "completed")]);
    chat.stop(agent).await;
}

/// Off, and in the mode ACP has no equal of, a chat is started exactly as it is without any of this.
#[tokio::test]
async fn what_acp_does_not_do_never_starts_it() {
    for (on, mode) in [(false, RuntimeMode::Auto), (false, RuntimeMode::FullAccess), (true, RuntimeMode::ApprovalRequired)] {
        let spawner = ScriptedSpawner::new();
        let (sink, _events) = mpsc::channel(64);
        let driver = ChatDriver::new(AcpAgent::Codex, std::env::temp_dir(), Arc::new(AtomicBool::new(on)));
        // Started at once, with nothing sent yet, as today.
        let _handle = driver.start_session(start_input(mode), sink, Arc::new(spawner.clone()));
        let agent = Agent::spawned(&spawner).await;
        assert_eq!(agent.spec.program, "codex");
        assert_eq!(agent.spec.args, ["app-server"]);
        assert!(agent.spec.env.is_empty() && agent.spec.env_remove.is_empty());
    }
}

/// Today's driver, ACP, then today's again: one chat and one conversation throughout.
#[tokio::test]
async fn a_chat_goes_from_one_driver_to_the_other_and_back() {
    let (data, workspace) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let external_acp = Arc::new(AtomicBool::new(false));
    let started = |spawner: ScriptedSpawner| {
        let (dir, external_acp) = (data.path().to_path_buf(), external_acp.clone());
        async move {
            let config = ChatEngineConfig { external_acp: codex(external_acp), ..ChatEngineConfig::new(dir, Arc::new(|_| {})) };
            ChatEngine::start(ChatEngineConfig { spawner: Arc::new(spawner), ..config }).await.unwrap()
        }
    };
    for (turn, acp) in [(1, false), (2, true), (3, false)] {
        external_acp.store(acp, Ordering::Relaxed);
        // A new engine each time, as after the app was quit.
        let spawner = ScriptedSpawner::new();
        let engine = started(spawner.clone()).await;
        if turn == 1 {
            engine.dispatch(create(workspace.path())).await.unwrap();
        }
        engine.dispatch(turn_start(turn)).await.unwrap();
        let mut agent = Agent::spawned(&spawner).await;
        if acp {
            let (open, _) = agent.open().await;
            assert_eq!((&open["method"], &open["params"]["sessionId"]), (&json!("session/resume"), &json!(SESSION)));
            let prompt = agent.expect_past("session/prompt").await;
            assert_eq!(prompt["params"]["prompt"], json!([{ "type": "text", "text": "turn 2" }]), "nothing is told again");
            agent.say("m2", "reply 2").await;
            agent.end_turn(&prompt, "end_turn").await;
        } else {
            agent.native_turn(turn).await;
        }
        let deadline = tokio::time::Instant::now() + WAIT;
        let thread = loop {
            let thread = engine.thread(ThreadId::new(THREAD)).await.unwrap().unwrap();
            let done = thread.latest_turn.as_ref().is_some_and(|turn| turn.state == OrchestrationLatestTurnState::Completed)
                && thread.session.as_ref().is_some_and(|session| session.status == OrchestrationSessionStatus::Ready)
                && thread.messages.len() == turn * 2;
            if done {
                break thread;
            }
            assert!(tokio::time::Instant::now() < deadline, "turn {turn}: {}", serde_json::to_string_pretty(&thread).unwrap());
            tokio::time::sleep(Duration::from_millis(20)).await;
        };
        let said: Vec<&str> = thread.messages.iter().map(|message| message.text.as_str()).collect();
        assert_eq!(said, ["turn 1", "reply 1", "turn 2", "reply 2", "turn 3", "reply 3"][..turn * 2]);
        assert!(!thread.activities.iter().any(|activity| activity.kind.contains("context-lifecycle")), "no history was lost");
        let ended = tokio::spawn(async move { while agent.read().await.is_some() {} let _ = agent.exit.send(Some(0)); });
        engine.shutdown().await;
        ended.await.unwrap();
    }
}

/// Codex's adapter compacts for a message that is "/compact" and nothing else, so the history a new
/// conversation lacks is told with the message after it.
#[tokio::test]
async fn compacting_goes_bare_to_a_conversation_that_lacks_the_history() {
    let (data, workspace) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let spawner = ScriptedSpawner::new();
    let config = ChatEngineConfig {
        spawner: Arc::new(spawner.clone()),
        external_acp: codex(Arc::new(AtomicBool::new(true))),
        ..ChatEngineConfig::new(data.path().to_path_buf(), Arc::new(|_| {}))
    };
    let engine = ChatEngine::start(config).await.unwrap();
    let mut source = serde_json::to_value(create(workspace.path())).unwrap();
    source["threadId"] = json!("source");
    engine.dispatch(command(source)).await.unwrap();
    let at = "2026-12-26T10:00:00.000Z";
    let said = |id: &str, role: &str, text: &str| json!({ "messageId": id, "role": role, "text": text, "createdAt": at, "updatedAt": at });
    engine.dispatch(command(json!({
        "type": "thread.fork.create", "commandId": "fork", "threadId": THREAD, "sourceThreadId": "source", "projectId": "project-1", "title": "Fork",
        "modelSelection": { "provider": "codex", "model": "gpt-6.3-astra" }, "runtimeMode": "auto", "branch": null,
        "worktreePath": workspace.path().to_string_lossy(), "createdAt": at,
        "importedMessages": [said("one", "user", "Write the probe"), said("two", "assistant", "Written")],
    }))).await.unwrap();
    let mut compact = serde_json::to_value(turn_start(1)).unwrap();
    compact["message"]["text"] = json!("/compact");
    engine.dispatch(command(compact)).await.unwrap();
    let mut agent = Agent::spawned(&spawner).await;
    agent.open().await;
    let prompt = agent.expect_past("session/prompt").await;
    assert_eq!(prompt["params"]["prompt"], json!([{ "type": "text", "text": "/compact" }]));
    agent.end_turn(&prompt, "end_turn").await;
    engine.dispatch(turn_start(2)).await.unwrap();
    let prompt = agent.expect_past("session/prompt").await;
    let told = prompt["params"]["prompt"].to_string();
    assert!(told.contains("Write the probe") && told.contains("turn 2"), "{told}");
    agent.end_turn(&prompt, "end_turn").await;
    let ended = tokio::spawn(async move { while agent.read().await.is_some() {} let _ = agent.exit.send(Some(0)); });
    engine.shutdown().await;
    ended.await.unwrap();
}

/// Spark is not on every plan: a chat set to it goes on with the default model, or the one Codex opened with.
#[tokio::test]
async fn a_plan_without_spark_gets_the_default_model() {
    let default = cascade_chat::contracts::model::default_model_by_provider(ProviderKind::Codex).unwrap();
    for offered in [None, Some(default), Some("gpt-5.3-codex-spark")] {
        let chat = Chat::start(start_input(RuntimeMode::FullAccess));
        let selection: ModelSelection = serde_json::from_value(json!({ "provider": "codex", "model": "gpt-5.3-codex-spark" })).unwrap();
        let sent = chat.send(ProviderSendTurnInput { model_selection: Some(selection), ..message("go") });
        let mut agent = Agent::spawned(&chat.spawner).await;
        let open = agent.opened_with().await;
        let mut session = session();
        let model = session["configOptions"].as_array_mut().unwrap().iter_mut().find(|option| option["id"] == "model").unwrap();
        model["currentValue"] = json!("gpt-6.2-sol");
        if let Some(offered) = offered {
            model["options"].as_array_mut().unwrap().push(json!({ "value": offered, "name": offered }));
        }
        agent.answer(&open, session.clone()).await;
        let mut model = None;
        loop {
            let asked = agent.read().await.unwrap();
            if asked["method"] == "session/prompt" {
                break;
            }
            if asked["params"]["configId"] == "model" {
                model = asked["params"]["value"].as_str().map(str::to_owned);
            }
            agent.answer(&asked, json!({ "configOptions": session["configOptions"] })).await;
        }
        sent.await.unwrap().unwrap();
        assert_eq!(model.as_deref(), offered);
        chat.stop(agent).await;
    }
}

impl Agent {
    /// The engine quits, and the agent with it.
    async fn leaves(mut self, engine: &ChatEngine) {
        let ended = tokio::spawn(async move { while self.read().await.is_some() {} let _ = self.exit.send(Some(0)); });
        engine.shutdown().await;
        ended.await.unwrap();
    }

    /// The next request of `method`, past the options set before it.
    async fn expect_past(&mut self, method: &str) -> Value {
        loop {
            let asked = self.read().await.unwrap_or_else(|| panic!("stdin closed before {method}"));
            if asked["method"] == method {
                return asked;
            }
            assert_eq!(asked["method"], "session/set_config_option", "{asked}");
            self.answer(&asked, session()).await;
        }
    }

    /// `codex app-server`'s side of one turn on the conversation.
    async fn native_turn(&mut self, turn: usize) {
        assert_eq!(self.spec.program, "codex");
        let open = if turn == 1 { "thread/start" } else { "thread/resume" };
        loop {
            let asked = self.read().await.unwrap();
            match asked["method"].as_str().unwrap() {
                method @ ("thread/start" | "thread/resume") => {
                    assert_eq!(method, open);
                    if turn > 1 {
                        assert_eq!(asked["params"]["threadId"], SESSION);
                    }
                    self.answer(&asked, json!({ "thread": { "id": SESSION }, "model": "gpt-6.3-astra" })).await;
                }
                "turn/start" => {
                    let id = format!("native-{turn}");
                    self.answer(&asked, json!({ "turn": { "id": id } })).await;
                    let about = json!({ "threadId": SESSION, "turnId": id });
                    let tell = |method: &str, more: Value| {
                        let mut params = about.clone();
                        params.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
                        json!({ "method": method, "params": params })
                    };
                    self.write(tell("turn/started", json!({ "turn": { "id": id, "status": "inProgress" } }))).await;
                    let item = json!({ "item": { "type": "agentMessage", "id": format!("item-{turn}"), "text": format!("reply {turn}") } });
                    self.write(tell("item/completed", item)).await;
                    self.write(tell("turn/completed", json!({ "turn": { "id": id, "status": "completed" } }))).await;
                    return;
                }
                _ if asked.get("id").is_some() => self.answer(&asked, json!({})).await,
                _ => {}
            }
        }
    }
}

/// Whether the message was answered: the thread holds an agent's message after it.
fn replied(thread: &Value, id: usize, state: &str) -> bool {
    let messages = thread["messages"].as_array().unwrap();
    let at = messages.iter().position(|message| message["id"] == format!("msg-{id}"));
    state != "completed" || at.is_some_and(|at| {
        if messages[at]["text"] == "/compact" {
            // Native compaction produces an activity and no assistant text.
            return thread["activities"].as_array().unwrap().iter().any(|row| {
                row["kind"] == "context-compaction" && row["payload"]["status"] == "completed"
                    && row["turnId"] == thread["latestTurn"]["turnId"]
            });
        }
        messages[at..].iter().any(|message| message["role"] == "assistant")
    })
}

fn command(value: Value) -> ClientThreadCommand {
    serde_json::from_value(value).unwrap()
}

fn create(cwd: &Path) -> ClientThreadCommand {
    command(json!({
        "type": "thread.create", "commandId": "create", "threadId": THREAD, "projectId": "project-1", "title": "Two drivers",
        "modelSelection": { "provider": "codex", "model": "gpt-6.3-astra" }, "runtimeMode": "auto", "branch": null,
        "worktreePath": cwd.to_string_lossy(), "createdAt": "2026-12-26T10:00:00.000Z",
    }))
}

fn turn_start(turn: usize) -> ClientThreadCommand {
    command(json!({
        "type": "thread.turn.start", "commandId": format!("turn-{turn}"), "threadId": THREAD,
        "message": { "messageId": format!("msg-{turn}"), "role": "user", "text": format!("turn {turn}"), "attachments": [] },
        "assistantDeliveryMode": "streaming", "dispatchMode": "queue", "runtimeMode": "auto", "interactionMode": "default",
        "createdAt": format!("2026-12-26T10:0{turn}:00.000Z"),
    }))
}

/// The real programs: an agent at rest is idle though a tool server of the person's runs under it, and is not
/// while a command it left runs. As the test below, on a fake model that has a cue for one ("CUE_leave");
/// `CASCADE_ACP_LIVE_AGENT` says whose.
#[tokio::test(flavor = "multi_thread")]
#[ignore]
async fn live_a_command_left_running_keeps_its_agent() {
    let root = std::path::PathBuf::from(std::env::var("CASCADE_ACP_LIVE").expect("set CASCADE_ACP_LIVE"));
    let (work, external_acp) = (root.join("work"), Arc::new(AtomicBool::new(true)));
    std::fs::create_dir_all(&work).unwrap();
    let mut input = start_input(RuntimeMode::FullAccess);
    input.cwd = Some(work.to_string_lossy().into_owned());
    let (driver, nap): (Box<dyn ProviderAdapter>, _) = match std::env::var("CASCADE_ACP_LIVE_AGENT").as_deref() {
        Ok("claude") => {
            input.model_selection = Some(serde_json::from_value(json!({ "provider": "claudeAgent", "model": "claude-opus-5-6" })).unwrap());
            (Box::new(ChatDriver::new(AcpAgent::Claude, std::env::temp_dir(), external_acp)), "sleep 614")
        }
        _ => (Box::new(ChatDriver::new(AcpAgent::Codex, std::env::temp_dir(), external_acp)), "sleep 613"),
    };
    let (sink, events) = mpsc::channel(4096);
    let mut chat = Chat { handle: driver.start_session(input, sink, Arc::new(ProcessSpawner)), events, spawner: ScriptedSpawner::new() };
    let runs = |what: &str| std::process::Command::new("pgrep").args(["-qf", what]).status().unwrap().success();
    // As a real model does, it takes a moment to answer; Codex starts the server meanwhile.
    chat.send(message("hello, AFTERAWHILE")).await.unwrap().unwrap();
    assert!(!chat.handle.is_idle().await.unwrap(), "it is at work");
    chat.until("turn.completed").await;
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert!(runs("stdio-mcp.mjs"), "the person's tool server runs");
    assert!(chat.handle.is_idle().await.unwrap(), "at rest");
    chat.send(message("CUE_leave")).await.unwrap().unwrap();
    chat.until("turn.completed").await;
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(runs(&format!("^{nap}$")), "the command runs on");
    assert!(!chat.handle.is_idle().await.unwrap(), "a command it left runs");
    std::process::Command::new("pkill").args(["-f", &format!("^{nap}$")]).status().unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while !chat.handle.is_idle().await.unwrap() {
        assert!(tokio::time::Instant::now() < deadline, "at rest again");
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
    chat.handle.stop().await.unwrap();
    eprintln!("ok");
}

/// The real `codex-acp` and Codex, one chat through both drivers: approve, Stop, a message mid-turn, a
/// picture, plan mode, "ask", and on and off. Only against a fake model, with a HOME of its own:
/// `CASCADE_ACP_LIVE` names a scratch folder, `CASCADE_ACP_LIVE_TOOLS` the fake model's MCP address, and
/// `CODEX_HOME` holds a config with the model's.
#[tokio::test(flavor = "multi_thread")]
#[ignore]
async fn live_chat_through_both_drivers() {
    let Ok(root) = std::env::var("CASCADE_ACP_LIVE") else { panic!("set CASCADE_ACP_LIVE") };
    let root = std::path::PathBuf::from(root);
    let (data, workspace) = (root.join("data"), root.join("work"));
    for dir in [&data, &workspace] {
        std::fs::create_dir_all(dir).unwrap();
    }
    let external_acp = Arc::new(AtomicBool::new(false));
    struct Tools(String);
    impl AgentGateway for Tools {
        fn connection(&self, _: &ThreadId, _: ProviderKind) -> Option<GatewayConnection> {
            Some(GatewayConnection { name: "cascade".into(), url: self.0.clone(), bearer_token: "probe".into() })
        }
        fn release(&self, _: &ThreadId) {}
    }
    let tools = std::env::var("CASCADE_ACP_LIVE_TOOLS").expect("the fake model's MCP address");
    struct Noted(Arc<std::sync::Mutex<Vec<String>>>);
    impl Spawner for Noted {
        fn spawn(&self, spec: &SpawnSpec) -> std::io::Result<ChildProcess> {
            self.0.lock().unwrap().push(spec.program.clone());
            ProcessSpawner.spawn(spec)
        }
    }
    let started = Arc::new(std::sync::Mutex::new(Vec::new()));
    let config = ChatEngineConfig {
        spawner: Arc::new(Noted(started.clone())),
        external_acp: codex(external_acp.clone()),
        agent_gateway: Some(Arc::new(Tools(tools))),
        ..ChatEngineConfig::new(data, Arc::new(|_| {}))
    };
    let engine = ChatEngine::start(config).await.unwrap();
    engine.dispatch(create(&workspace)).await.unwrap();
    let clock = std::time::Instant::now();
    let said = |what: &str| println!("{:>6} ms  {what}", clock.elapsed().as_millis());
    let send = |turn: usize, text: &str, more: Value| {
        let mut start = serde_json::to_value(turn_start(turn)).unwrap();
        start["message"]["text"] = json!(text);
        for (key, value) in more.as_object().unwrap() {
            start[key] = value.clone();
        }
        engine.dispatch(command(start))
    };
    let now = || async { serde_json::to_value(engine.thread(ThreadId::new(THREAD)).await.unwrap().unwrap()).unwrap() };
    // What is asked on the way is allowed, once each; how many were.
    let answered = std::cell::RefCell::new(std::collections::HashSet::new());
    let ended = |id: usize, state: &'static str| {
        let (now, answered, engine) = (&now, &answered, &engine);
        async move {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
            loop {
                let thread = now().await;
                let rows = thread["activities"].as_array().unwrap();
                let asked: Vec<&Value> = rows.iter().filter(|row| row["kind"] == "approval.requested").map(|row| &row["payload"]).collect();
                for ask in asked {
                    let request = ask["requestId"].as_str().unwrap().to_owned();
                    if answered.borrow_mut().insert(request.clone()) {
                        println!("           asked: {}", ask["detail"]);
                        let answer = json!({ "type": "thread.approval.respond", "commandId": format!("answer-{request}"), "threadId": THREAD,
                            "requestId": request, "decision": "accept", "createdAt": "2026-12-26T10:00:00.000Z" });
                        engine.dispatch(command(answer)).await.unwrap();
                    }
                }
                let sent = thread["messages"].as_array().unwrap().iter().any(|message| message["id"] == format!("msg-{id}"));
                if sent && thread["latestTurn"]["state"] == state && thread["session"]["activeTurnId"].is_null() && replied(&thread, id, state) {
                    return thread;
                }
                if tokio::time::Instant::now() > deadline {
                    let last: Vec<String> = rows.iter().rev().take(6).map(|row| format!("{} {}", row["kind"], row["payload"])).collect();
                    panic!("turn {id} did not end {state}: {} {} {last:#?}", thread["session"], thread["latestTurn"]);
                }
                tokio::time::sleep(Duration::from_millis(30)).await;
            }
        }
    };
    let quiet = json!({});

    send(1, "hello", quiet.clone()).await.unwrap();
    ended(1, "completed").await;
    said("1 today's driver: a first turn");
    external_acp.store(true, Ordering::Relaxed);
    // The setting is heard when a session starts: end this one, as quitting does.
    let stop = |n: usize| engine.dispatch(command(json!({ "type": "thread.session.stop", "commandId": format!("stop-{n}"), "threadId": THREAD, "createdAt": "2026-12-26T10:00:00.000Z" })));
    stop(1).await.unwrap();
    send(2, "please RUN it", quiet.clone()).await.unwrap();
    ended(2, "completed").await;
    assert!(workspace.join("made.txt").exists());
    said("2 over ACP on the same conversation: the command ran");

    send(3, "now NAP", quiet.clone()).await.unwrap();
    let napping = || std::process::Command::new("pgrep").args(["-qf", "^sleep 611$"]).status().unwrap().success();
    while !napping() {
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    engine.dispatch(command(json!({ "type": "thread.turn.interrupt", "commandId": "interrupt", "threadId": THREAD, "createdAt": "2026-12-26T10:00:00.000Z" }))).await.unwrap();
    ended(3, "interrupted").await;
    assert!(!napping(), "Stop left the command running");
    said("3 Stop: the turn ended and its command is gone");

    send(4, "SHORT wait", quiet.clone()).await.unwrap();
    while !std::process::Command::new("pgrep").args(["-qf", "^sleep 4$"]).status().unwrap().success() {
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    send(5, "STEERED use the other file", json!({ "dispatchMode": "steer" })).await.unwrap();
    ended(5, "completed").await;
    said("4 a message mid-turn");

    // One white pixel.
    let png = vec![
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 0x0d, 0x49, 0x48, 0x44, 0x52, 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, 0x1f,
        0x15, 0xc4, 0x89, 0, 0, 0, 0x0d, 0x49, 0x44, 0x41, 0x54, 0x78, 0xda, 0x63, 0x64, 0xf8, 0xcf, 0x50, 0x0f, 0, 3, 0x86, 1, 0x80, 0x5a,
        0x34, 0x7d, 0x6b, 0, 0, 0, 0, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
    ];
    let picture = engine.save_attachment(ThreadId::new(THREAD), "dot.png".into(), "image/png".into(), png).await.unwrap();
    let file = engine.save_attachment(ThreadId::new(THREAD), "notes.txt".into(), "text/plain".into(), b"notes".to_vec()).await.unwrap();
    let message = json!({ "messageId": "msg-6", "role": "user", "text": "look at this", "attachments": [picture, file] });
    send(6, "", json!({ "message": message })).await.unwrap();
    ended(6, "completed").await;
    said("5 a picture and a file");

    send(10, "use the tool CUE_mcp", quiet.clone()).await.unwrap();
    let thread = ended(10, "completed").await;
    assert!(thread.to_string().contains("probed"), "Cascade's own tool answered nothing");
    said("  one of Cascade's own tools");

    send(7, "plan something", json!({ "interactionMode": "plan" })).await.unwrap();
    ended(7, "completed").await;
    said("6 plan mode");
    stop(2).await.unwrap();
    send(8, "hello again", quiet.clone()).await.unwrap();
    ended(8, "completed").await;
    said("7 over ACP again");
    send(9, "and in ask mode", json!({ "runtimeMode": "approval-required" })).await.unwrap();
    ended(9, "completed").await;
    said("8 strict Ask immediately after an external ACP turn");
    send(11, "/compact", json!({ "runtimeMode": "approval-required" })).await.unwrap();
    let thread = ended(11, "completed").await;
    assert!(thread["activities"].as_array().unwrap().iter().any(|row| row["kind"] == "context-compaction"));
    said("9 compacting in built-in Ask");
    let failures: Vec<&Value> = thread["activities"].as_array().unwrap().iter().filter(|a| a["tone"] == "error").collect();
    assert!(failures.is_empty(), "{failures:#?}");
    assert_eq!(*started.lock().unwrap(), ["codex", "codex-acp", "codex-acp", "codex"]);
    engine.shutdown().await;
}

/// What came after the first turns, by the real programs: subagents and one stopped by itself, a question,
/// plan mode, a review and compacting. As the test above, on a fake model that has cues for them.
#[tokio::test(flavor = "multi_thread")]
#[ignore]
async fn live_the_rest_of_codex_over_acp() {
    let root = std::path::PathBuf::from(std::env::var("CASCADE_ACP_LIVE").expect("set CASCADE_ACP_LIVE"));
    let (data, workspace) = (root.join("data"), root.join("work"));
    for dir in [&data, &workspace] {
        std::fs::create_dir_all(dir).unwrap();
    }
    let napping = || std::process::Command::new("pgrep").args(["-qf", "^sleep 611$"]).status().unwrap().success();
    assert!(!napping(), "one is there from an earlier run");
    let git = "git init -q && echo a > a.txt && git add . && git -c user.name=a -c user.email=a@a commit -qm x && echo b >> a.txt";
    assert!(std::process::Command::new("sh").args(["-c", git]).current_dir(&workspace).status().unwrap().success());
    let config = ChatEngineConfig {
        spawner: Arc::new(ProcessSpawner),
        external_acp: codex(Arc::new(AtomicBool::new(true))),
        ..ChatEngineConfig::new(data, Arc::new(|_| {}))
    };
    let engine = ChatEngine::start(config).await.unwrap();
    engine.dispatch(create(&workspace)).await.unwrap();
    let clock = std::time::Instant::now();
    let said = |what: &str| println!("{:>6} ms  {what}", clock.elapsed().as_millis());
    let now = |id: String| {
        let engine = &engine;
        async move { engine.thread(ThreadId::new(id)).await.unwrap().map(|thread| serde_json::to_value(thread).unwrap()).unwrap_or_default() }
    };
    // The chat, or a thread of it, once it is as wanted.
    let until = |id: String, what: &'static str, done: fn(&Value) -> bool| async move {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
        loop {
            let thread = now(id.clone()).await;
            if done(&thread) {
                return thread;
            }
            assert!(tokio::time::Instant::now() < deadline && thread["session"]["status"] != "error", "{what}: {}", serde_json::to_string_pretty(&thread).unwrap());
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
    };
    let over = |thread: &Value| thread["latestTurn"]["state"] != "running" && ["ready", "interrupted"].contains(&thread["session"]["status"].as_str().unwrap_or("")) && thread["session"]["activeTurnId"].is_null();
    let send = |turn: usize, text: &str, mode: &str| {
        let mut start = serde_json::to_value(turn_start(turn)).unwrap();
        start["message"]["text"] = json!(text);
        start["interactionMode"] = json!(mode);
        let before = engine.dispatch(command(start));
        async move {
            before.await.unwrap();
            tokio::time::sleep(Duration::from_millis(300)).await;
        }
    };
    let tell = |value: Value| engine.dispatch(command(value));
    let children = |thread: &Value| -> Vec<String> {
        let rows = thread["activities"].as_array().unwrap().iter();
        rows.filter_map(|row| row["payload"]["data"]["item"]["receiverThreadIds"][0].as_str()).map(|id| format!("subagent:{THREAD}:{id}")).collect()
    };
    let at = "2026-12-26T10:00:00.000Z";

    send(1, "hello", "default").await;
    until(THREAD.into(), "hello", over).await;
    send(2, "CUE_spawnwait", "default").await;
    let thread = until(THREAD.into(), "a subagent", over).await;
    let child = until(children(&thread)[0].clone(), "the subagent's end", |thread| thread["latestTurn"]["state"] == "completed").await;
    assert_eq!(child["title"], "Second");
    assert!(workspace.join("made.txt").exists() && child["activities"].to_string().contains("touch made.txt"));
    said("a subagent ran a command, in a thread of its own");

    send(3, "CUE_ask", "plan").await;
    let asked = |thread: &Value| thread["activities"].as_array().is_some_and(|rows| rows.iter().any(|row| row["kind"] == "user-input.requested"));
    let thread = until(THREAD.into(), "a question", asked).await;
    let ask = thread["activities"].as_array().unwrap().iter().find(|row| row["kind"] == "user-input.requested").unwrap()["payload"].clone();
    tell(json!({ "type": "thread.user-input.respond", "commandId": "answer", "threadId": THREAD, "requestId": ask["requestId"], "answers": { "where": "On the moon" }, "createdAt": at })).await.unwrap();
    until(THREAD.into(), "the answer", over).await;
    said("a question, answered in the person's own words");
    send(4, "PLANNOW", "plan").await;
    let thread = until(THREAD.into(), "a plan", |thread| thread["proposedPlans"].as_array().is_some_and(|plans| !plans.is_empty()) && thread["session"]["activeTurnId"].is_null()).await;
    assert!(thread["proposedPlans"][0]["planMarkdown"].as_str().unwrap().contains("1. One"));
    said("plan mode");

    let mut review = serde_json::to_value(turn_start(5)).unwrap();
    review["reviewTarget"] = json!({ "type": "uncommittedChanges" });
    review["message"]["text"] = json!("Review my changes");
    tell(review).await.unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    let thread = until(THREAD.into(), "a review", over).await;
    assert_eq!(thread["latestTurn"]["state"], "completed");
    said("a review");
    assert_eq!(engine.external_acp(ThreadId::new(THREAD)).await.unwrap(), Some(true));
    send(6, "/compact", "default").await;
    let thread = until(THREAD.into(), "compacting", over).await;
    assert!(thread["activities"].as_array().unwrap().iter().any(|row| row["kind"] == "context-compaction" && row["summary"] == "Context compacted"));
    said("compacting");

    let nap = |want: bool| async move {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
        while napping() != want {
            assert!(tokio::time::Instant::now() < deadline, "the subagent's command should be {}", if want { "there" } else { "gone" });
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
    };
    for (turn, whole) in [(7, false), (8, true)] {
        // The second waits for its subagent, so the chat's turn is at work when it is stopped.
        send(turn, if whole { "CUE_spawnnapwait" } else { "CUE_spawnnap" }, "default").await;
        nap(true).await;
        let child = children(&now(THREAD.into()).await).pop().unwrap();
        // Codex 0.180 loses a command it is stopped within a tenth of a second of starting: both turns end and it runs on.
        tokio::time::sleep(Duration::from_millis(500)).await;
        let stop = if whole { THREAD.to_owned() } else { child.clone() };
        tell(json!({ "type": "thread.turn.interrupt", "commandId": format!("stop-{turn}"), "threadId": stop, "createdAt": at })).await.unwrap();
        nap(false).await;
        until(child, "the subagent stopped", |thread| thread["latestTurn"]["state"] == "interrupted").await;
        let thread = until(THREAD.into(), "the chat after it", over).await;
        assert_eq!(thread["latestTurn"]["state"], if whole { "interrupted" } else { "completed" });
        said(&format!("{} stopped: the chat's turn {}", if whole { "the chat" } else { "one subagent" }, thread["latestTurn"]["state"]));
    }
    // Work a session ends with ends too: a command of the chat's, and one of a subagent the chat no longer waits for.
    for (turn, text) in [(9, "now NAP"), (10, "CUE_spawnnap")] {
        send(turn, text, "default").await;
        nap(true).await;
        if turn == 10 {
            until(THREAD.into(), "the chat, its subagent still at work", over).await;
        }
        tell(json!({ "type": "thread.session.stop", "commandId": format!("end-{turn}"), "threadId": THREAD, "createdAt": at })).await.unwrap();
        nap(false).await;
        until(THREAD.into(), "the end of the session", |thread| thread["session"]["status"] == "stopped").await;
        said(&format!("the session ended in {text:?}: its command is gone"));
    }
    let thread = now(THREAD.into()).await;
    let failures: Vec<&Value> = thread["activities"].as_array().unwrap().iter().filter(|row| row["tone"] == "error").collect();
    assert!(failures.is_empty(), "{failures:#?}");
    engine.shutdown().await;
}
