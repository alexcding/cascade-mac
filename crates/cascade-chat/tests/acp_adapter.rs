//! Codex over ACP against a recorded `codex-acp` 2.18.0 session
//! (`fixtures/codex-acp-turn-with-approval.jsonl`: Codex 0.180.0 on a fake model, one turn that runs
//! a command after an approval; the lists of models and commands are cut short), then against
//! messages of the same shapes: what goes wrong, and which driver a chat gets.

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
        adapter::{ProviderAdapter, ProviderSessionHandle},
        codex_driver::CodexDriver,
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
const SESSION: &str = "01a2b38a-06c0-7d43-b8c9-318fc111c490";
const WAIT: Duration = Duration::from_secs(10);
const THREAD: &str = "thread-acp";

fn recorded() -> Vec<Value> {
    FIXTURE.lines().map(|line| serde_json::from_str(line).unwrap()).collect()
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
        let driver = CodexDriver::new(std::env::temp_dir(), Arc::new(AtomicBool::new(true)));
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

/// A subagent's tool asks with no name, arguments or question: there is nothing a person could allow.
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
    agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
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

#[tokio::test]
async fn a_conversation_that_is_gone_is_begun_again() {
    let chat = Chat::start(ProviderSessionStartInput { resume_cursor: Some(json!({ "threadId": "gone" })), ..start_input(RuntimeMode::Auto) });
    let sent = chat.send(message("go"));
    let mut agent = Agent::spawned(&chat.spawner).await;
    let resume = agent.opened_with().await;
    assert_eq!((&resume["method"], &resume["params"]["sessionId"]), (&json!("session/resume"), &json!("gone")));
    agent.refuse(&resume, -32002, "Session not found: gone").await;
    let new = agent.expect("session/new").await;
    agent.answer(&new, session()).await;
    let mode = agent.expect("session/set_mode").await;
    agent.answer(&mode, json!({})).await;
    let prompt = agent.expect("session/prompt").await;
    assert_eq!(sent.await.unwrap().unwrap().resume_cursor, Some(json!({ "threadId": SESSION })));
    agent.end_turn(&prompt, "end_turn").await;
    chat.stop(agent).await;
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
    let driver = CodexDriver::new(std::env::temp_dir(), Arc::new(AtomicBool::new(true)));
    let handle = driver.start_session(start_input(RuntimeMode::Auto), sink, Arc::new(Missing));
    let error = handle.send_turn(message("go")).await.unwrap_err().to_string();
    for part in ["codex-acp is not installed", "npm install -g @agentclientprotocol/codex-acp", "Use ACP for Codex chats"] {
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

/// Plan mode is today's driver's: the conversation goes on there, once the adapter has let go of it.
#[tokio::test]
async fn plan_mode_goes_on_with_todays_driver() {
    let (mut chat, mut agent, prompt) = Chat::working(start_input(RuntimeMode::Auto)).await;
    agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    let _planned = chat.send(ProviderSendTurnInput { interaction_mode: Some(ProviderInteractionMode::Plan), ..message("plan it") });
    timeout(WAIT, agent.closed()).await.unwrap();
    let mut native = Agent::spawned(&chat.spawner).await;
    assert_eq!((native.spec.program.as_str(), native.spec.args.as_slice()), ("codex", ["app-server".to_owned()].as_slice()));
    let resume = loop {
        let asked = native.read().await.unwrap();
        match asked["method"].as_str().unwrap() {
            "thread/resume" => break asked,
            _ if asked.get("id").is_some() => native.answer(&asked, json!({})).await,
            _ => {}
        }
    };
    assert_eq!(resume["params"]["threadId"], SESSION);
}

/// Off, and in the mode ACP has no equal of, a chat is started exactly as it is without any of this.
#[tokio::test]
async fn what_acp_does_not_do_never_starts_it() {
    for (on, mode) in [(false, RuntimeMode::Auto), (false, RuntimeMode::FullAccess), (true, RuntimeMode::ApprovalRequired)] {
        let spawner = ScriptedSpawner::new();
        let (sink, _events) = mpsc::channel(64);
        let driver = CodexDriver::new(std::env::temp_dir(), Arc::new(AtomicBool::new(on)));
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
    let over_acp = Arc::new(AtomicBool::new(false));
    let started = |spawner: ScriptedSpawner| {
        let (dir, over_acp) = (data.path().to_path_buf(), over_acp.clone());
        async move {
            let config = ChatEngineConfig { codex_over_acp: over_acp, ..ChatEngineConfig::new(dir, Arc::new(|_| {})) };
            ChatEngine::start(ChatEngineConfig { spawner: Arc::new(spawner), ..config }).await.unwrap()
        }
    };
    for (turn, acp) in [(1, false), (2, true), (3, false)] {
        over_acp.store(acp, Ordering::Relaxed);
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

impl Agent {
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
    state != "completed" || at.is_some_and(|at| messages[at..].iter().any(|message| message["role"] == "assistant"))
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
    let over_acp = Arc::new(AtomicBool::new(false));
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
        codex_over_acp: over_acp.clone(),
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
    over_acp.store(true, Ordering::Relaxed);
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
    said("6 plan mode, handed to today's driver");
    stop(2).await.unwrap();
    send(8, "hello again", quiet.clone()).await.unwrap();
    ended(8, "completed").await;
    said("7 over ACP again");
    send(9, "and in ask mode", json!({ "runtimeMode": "approval-required" })).await.unwrap();
    let thread = ended(9, "completed").await;
    said("8 'ask', by today's driver, at once after ACP");
    let failures: Vec<&Value> = thread["activities"].as_array().unwrap().iter().filter(|a| a["tone"] == "error").collect();
    assert!(failures.is_empty(), "{failures:#?}");
    assert_eq!(*started.lock().unwrap(), ["codex", "codex-acp", "codex", "codex-acp", "codex"]);
    engine.shutdown().await;
}
