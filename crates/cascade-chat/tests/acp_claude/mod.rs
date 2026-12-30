//! Claude over ACP, on what `claude-agent-acp` 0.119.2 was recorded saying with Claude Code 2.1.358 on a
//! fake model (`fixtures/claude-acp-turns.jsonl`: a line naming each case, then what the adapter wrote).

use super::*;
use cascade_chat::contracts::orchestration::ProviderUserInputAnswer;

const TURNS: &str = include_str!("../fixtures/claude-acp-turns.jsonl");

fn case(name: &str) -> Vec<Value> {
    let lines = TURNS.lines().map(|line| serde_json::from_str::<Value>(line).unwrap());
    let found: Vec<Value> = lines.skip_while(|line| line["case"] != name).skip(1).take_while(|line| line.get("case").is_none()).collect();
    assert!(!found.is_empty(), "no case {name}");
    found
}

fn start(input: ProviderSessionStartInput) -> Chat {
    let spawner = ScriptedSpawner::new();
    let (sink, events) = mpsc::channel(4096);
    let driver = ChatDriver::new(AcpAgent::Claude, std::env::temp_dir(), Arc::new(AtomicBool::new(true)));
    Chat { handle: driver.start_session(input, sink, Arc::new(spawner.clone())), events, spawner }
}

fn with_model(mut input: ProviderSendTurnInput, model: &str, options: Value) -> ProviderSendTurnInput {
    input.model_selection = Some(serde_json::from_value(json!({ "provider": "claudeAgent", "model": model, "options": options })).unwrap());
    input
}

fn planning(text: &str) -> ProviderSendTurnInput {
    ProviderSendTurnInput { interaction_mode: Some(ProviderInteractionMode::Plan), ..message(text) }
}

/// The adapter's side, with the options it holds.
struct Claude {
    agent: Agent,
    options: Value,
    /// Every option set, as `mode=default`.
    set: Vec<String>,
    /// Modes it takes another for, as it does Auto on a model without it.
    not_taken: Vec<&'static str>,
}

impl Claude {
    async fn opened(chat: &Chat) -> (Self, Value) {
        let mut agent = Agent::spawned(&chat.spawner).await;
        assert_eq!(agent.spec.program, "claude-agent-acp");
        assert_eq!(agent.spec.env, [("CLAUDE_CODE_EXECUTABLE".to_owned(), "claude".to_owned())], "the person's own Claude Code");
        assert_eq!(agent.spec.env_remove, ["NODE_OPTIONS"]);
        let recorded = case("open");
        let hello = agent.expect("initialize").await;
        assert!(hello["params"]["clientCapabilities"]["session"]["notices"].is_object());
        agent.answer(&hello, recorded[0]["result"].clone()).await;
        let open = agent.read().await.unwrap();
        // As a person's own settings may have left it, which no chat asks for.
        let mut session = recorded[1]["result"].clone();
        let mode = session["configOptions"].as_array_mut().unwrap().iter_mut().find(|option| option["id"] == "mode").unwrap();
        mode["currentValue"] = json!("acceptEdits");
        agent.answer(&open, session.clone()).await;
        (Self { agent, options: session["configOptions"].clone(), set: Vec::new(), not_taken: Vec::new() }, open)
    }

    /// The next message that sets no option.
    async fn next(&mut self) -> Value {
        loop {
            let message = self.agent.read().await.expect("stdin closed");
            if message["method"] != "session/set_config_option" {
                return message;
            }
            let (id, value) = (&message["params"]["configId"], &message["params"]["value"]);
            self.set.push(format!("{}={}", id.as_str().unwrap(), value.as_str().unwrap()));
            let taken = if self.not_taken.iter().any(|mode| value == mode) { json!("acceptEdits") } else { value.clone() };
            let option = self.options.as_array_mut().unwrap().iter_mut().find(|option| option["id"] == *id).unwrap_or_else(|| panic!("no option {id}"));
            option["currentValue"] = taken;
            let answer = json!({ "configOptions": self.options });
            self.agent.answer(&message, answer).await;
        }
    }

    async fn prompted(&mut self) -> Value {
        let message = self.next().await;
        assert_eq!(message["method"], "session/prompt", "{message}");
        message
    }

    /// Says what was recorded from `lines`, up to and with the first request, or the end of the turn.
    async fn says(&mut self, lines: &mut std::vec::IntoIter<Value>, prompt: &Value) {
        for mut line in lines.by_ref() {
            let ended = line.get("result").is_some();
            let asks = line.get("method").is_some() && line.get("id").is_some();
            if ended {
                line["id"] = prompt["id"].clone();
            }
            self.agent.write(line).await;
            if ended || asks {
                return;
            }
        }
    }
}

/// A chat with a message sent: the agent, and that prompt.
async fn working(input: ProviderSessionStartInput, message: ProviderSendTurnInput) -> (Chat, Claude, Value) {
    let chat = start(input);
    let sent = chat.send(message);
    let (mut claude, _) = Claude::opened(&chat).await;
    let prompt = claude.prompted().await;
    sent.await.unwrap().unwrap();
    (chat, claude, prompt)
}

fn rows(seen: &[ProviderRuntimeEvent], kind_: &str) -> Vec<Value> {
    seen.iter().filter(|event| kind(event) == kind_).map(payload).collect()
}

#[tokio::test]
async fn a_recorded_turn_is_shown_as_todays_driver_shows_it() {
    let chat = start(start_input(RuntimeMode::ApprovalRequired));
    let sent = chat.send(message("go"));
    let (mut claude, open) = Claude::opened(&chat).await;
    assert_eq!(open["method"], "session/new");
    let meta = &open["params"]["_meta"];
    assert!(meta["systemPrompt"]["append"].as_str().unwrap().contains("Cascade"), "{meta}");
    let prompt = claude.prompted().await;
    assert_eq!(claude.set, ["mode=default"], "nothing else is asked of the person's own Claude settings");
    let started = sent.await.unwrap().unwrap();
    assert_eq!(started.resume_cursor, Some(json!({ "threadId": THREAD, "resume": SESSION, "turnCount": 1 })), "today's own cursor");

    let mut chat = chat;
    let mut lines = case("edit").into_iter();
    claude.says(&mut lines, &prompt).await;
    let asked = chat.until("request.opened").await;
    let request = asked.last().unwrap();
    let shown = payload(request);
    assert_eq!((&shown["requestType"], &shown["args"]["toolName"]), (&json!("file_change_approval"), &json!("Edit")));
    // Always allow, which is never given by the option that would write a rule.
    chat.handle.respond_to_request(request_id(request), ProviderApprovalDecision::AcceptForSession).await.unwrap();
    assert_eq!(claude.next().await["result"]["outcome"]["optionId"], "allow-once");
    claude.says(&mut lines, &prompt).await;
    let seen = chat.until("turn.completed").await;
    let edit = rows(&seen, "item.completed").into_iter().find(|row| row["itemType"] == "file_change").unwrap();
    assert_eq!((&edit["data"]["toolName"], &edit["data"]["input"]["new_string"], &edit["status"]), (&json!("Edit"), &json!("2nd"), &json!("completed")));
    assert!(edit["data"]["result"]["content"].as_str().unwrap().contains("has been updated successfully"));
    assert_eq!(rows(&seen, "turn.completed")[0]["state"], "completed");

    // Allowed for the chat, the next is not asked about; and one that fails says so.
    let sent = chat.send(message("again"));
    let prompt = claude.prompted().await;
    sent.await.unwrap().unwrap();
    let mut lines = case("fail").into_iter();
    claude.says(&mut lines, &prompt).await;
    assert_eq!(claude.next().await["result"]["outcome"]["optionId"], "allow-once");
    claude.says(&mut lines, &prompt).await;
    let seen = chat.until("turn.completed").await;
    assert!(rows(&seen, "request.opened").is_empty());
    let command = rows(&seen, "item.completed").into_iter().find(|row| row["itemType"] == "command_execution").unwrap();
    assert_eq!((&command["status"], &command["data"]["result"]["is_error"], &command["detail"]), (&json!("failed"), &json!(true), &json!("Bash: echo no; exit 3")));

    // Compacting is a row of its own.
    let sent = chat.send(message("/compact"));
    let prompt = claude.prompted().await;
    assert_eq!(prompt["params"]["prompt"][0]["text"], "/compact");
    sent.await.unwrap().unwrap();
    claude.says(&mut case("compact").into_iter(), &prompt).await;
    let seen = chat.until("turn.completed").await;
    assert_eq!(rows(&seen, "item.completed")[0]["itemType"], "context_compaction");
    chat.stop(claude.agent).await;
}

/// Claude's questions, one of them answered in words of the person's own.
#[tokio::test]
async fn recorded_questions_are_answered() {
    let (mut chat, mut claude, prompt) = working(start_input(RuntimeMode::FullAccess), message("ask me")).await;
    assert_eq!(claude.set, ["mode=bypassPermissions"]);
    let mut lines = case("ask").into_iter();
    claude.says(&mut lines, &prompt).await;
    let asked = chat.until("user-input.requested").await;
    let questions = payload(asked.last().unwrap())["questions"].clone();
    assert_eq!((&questions[0]["question"], &questions[0]["header"]), (&json!("Which place?"), &json!("Place")));
    assert_eq!(questions[1]["multiSelect"], true);
    let answers = [(questions[0]["id"].as_str().unwrap().to_owned(), ProviderUserInputAnswer::Text("Elsewhere".into()))].into();
    chat.handle.respond_to_user_input(request_id(asked.last().unwrap()), answers).await.unwrap();
    assert_eq!(claude.next().await["result"], json!({ "action": "accept", "content": { "question_0_custom": "Elsewhere" } }));
    claude.says(&mut lines, &prompt).await;
    let seen = chat.until("turn.completed").await;
    assert!(!seen.iter().map(payload).any(|row| row["data"]["toolName"] == "AskUserQuestion"), "a question is no row of work");
    chat.stop(claude.agent).await;
}

/// The plan is kept for the person, and Claude is not told it may begin.
#[tokio::test]
async fn a_plan_is_the_persons_to_answer() {
    let (mut chat, mut claude, prompt) = working(start_input(RuntimeMode::FullAccess), planning("plan it")).await;
    assert_eq!(claude.set, ["mode=plan"]);
    claude.says(&mut case("plan").into_iter(), &prompt).await;
    assert_eq!(claude.next().await["result"]["outcome"]["optionId"], "reject", "even with full access");
    claude.agent.end_turn(&prompt, "cancelled").await;
    let seen = chat.until("turn.completed").await;
    assert_eq!(rows(&seen, "turn.proposed.completed")[0]["planMarkdown"], "# The plan\n\n1. One\n2. Two");
    assert_eq!(rows(&seen, "turn.completed")[0]["state"], "completed");
    // The next message builds it.
    let sent = chat.send(message("build it"));
    let prompt = claude.prompted().await;
    sent.await.unwrap().unwrap();
    assert_eq!(claude.set, ["mode=plan", "mode=bypassPermissions"]);
    claude.agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    chat.stop(claude.agent).await;
}

/// A mode Claude would not take is never made up for by one that asks less.
#[tokio::test]
async fn a_mode_that_is_not_taken_never_asks_less() {
    let chat = start(start_input(RuntimeMode::Auto));
    let sent = chat.send(message("go"));
    let (mut claude, _) = Claude::opened(&chat).await;
    claude.not_taken = vec!["auto"];
    let prompt = claude.prompted().await;
    sent.await.unwrap().unwrap();
    assert_eq!(claude.set, ["mode=auto", "mode=default"]);
    claude.agent.end_turn(&prompt, "end_turn").await;
    let mut chat = chat;
    chat.until("turn.completed").await;

    claude.not_taken = vec!["plan"];
    let sent = chat.send(planning("only plan"));
    let next = tokio::spawn(async move { claude.agent.read().await.map(|asked| (claude, asked)) });
    let (mut claude, asked) = next.await.unwrap().unwrap();
    assert_eq!(asked["params"]["value"], "plan");
    let mut options = claude.options.clone();
    options.as_array_mut().unwrap().iter_mut().find(|option| option["id"] == "mode").unwrap()["currentValue"] = json!("acceptEdits");
    claude.agent.answer(&asked, json!({ "configOptions": options })).await;
    let refused = sent.await.unwrap().unwrap_err().to_string();
    assert_eq!(refused, "Claude would not change its permissions.");
    chat.stop(claude.agent).await;
}

/// Turning full access on answers what waits; turning it off asks again.
#[tokio::test]
async fn permissions_change_at_work() {
    let (mut chat, mut claude, prompt) = working(start_input(RuntimeMode::ApprovalRequired), message("go")).await;
    let mut lines = case("edit").into_iter();
    claude.says(&mut lines, &prompt).await;
    let asked = chat.until("request.opened").await;
    let handle = chat.handle.clone();
    let set = |mode: RuntimeMode| {
        let handle = handle.clone();
        tokio::spawn(async move { handle.set_runtime_mode(mode).await })
    };
    let setting = set(RuntimeMode::FullAccess);
    assert_eq!(claude.next().await["result"]["outcome"]["optionId"], "allow-once");
    setting.await.unwrap().unwrap();
    assert_eq!(claude.set.last().unwrap(), "mode=bypassPermissions");
    assert_eq!(chat.until("request.resolved").await.last().unwrap().request_id, asked.last().unwrap().request_id);
    claude.says(&mut lines, &prompt).await;
    chat.until("turn.completed").await;

    let sent = chat.send(message("again"));
    let prompt = claude.prompted().await;
    sent.await.unwrap().unwrap();
    let setting = set(RuntimeMode::ApprovalRequired);
    let nothing = timeout(Duration::from_millis(300), claude.next()).await;
    assert!(nothing.is_err());
    setting.await.unwrap().unwrap();
    let mut lines = case("fail").into_iter();
    claude.says(&mut lines, &prompt).await;
    let asked = chat.until("request.opened").await;
    // Cancelled, the command is not run and the turn goes on: it is not a Stop.
    chat.handle.respond_to_request(request_id(asked.last().unwrap()), ProviderApprovalDecision::Cancel).await.unwrap();
    assert_eq!(claude.next().await["result"], json!({ "outcome": { "outcome": "selected", "optionId": "reject" } }));
    claude.says(&mut lines, &prompt).await;
    let seen = chat.until("turn.completed").await;
    assert_eq!(rows(&seen, "request.resolved")[0]["decision"], "cancel");
    assert_eq!(rows(&seen, "turn.completed")[0]["state"], "completed");
    chat.stop(claude.agent).await;
}

/// What Claude left running comes back in a turn of its own, which ends without an answer to a prompt.
#[tokio::test]
async fn a_recorded_turn_of_claudes_own_begins_and_ends() {
    let (mut chat, mut claude, prompt) = working(start_input(RuntimeMode::FullAccess), message("leave it running")).await;
    let mut lines = case("back").into_iter();
    claude.says(&mut lines, &prompt).await;
    let first = chat.until("turn.completed").await;
    claude.says(&mut lines, &prompt).await;
    let own = chat.until("turn.completed").await;
    assert_ne!(first.last().unwrap().turn_id, own.last().unwrap().turn_id);
    assert_eq!(rows(&own, "content.delta").iter().map(|row| row["delta"].as_str().unwrap()).collect::<String>(), "Hello from the mock. ");
    assert_eq!(rows(&own, "turn.completed")[0]["state"], "completed");

    // A message gives it no time to end: the turn is the person's.
    claude.agent.say("late", "Once more").await;
    chat.until("content.delta").await;
    let sent = chat.send(message("and now this"));
    let prompt = claude.prompted().await;
    sent.await.unwrap().unwrap();
    assert_eq!(rows(&chat.until("turn.completed").await, "turn.completed")[0]["state"], "completed");
    claude.agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;

    // Stopped, it ends as stopped once Claude says it is over.
    claude.agent.say("later", "And again").await;
    chat.until("content.delta").await;
    chat.handle.interrupt_turn(None).await.unwrap();
    assert_eq!(claude.next().await["method"], "session/cancel");
    claude.agent.update(json!({ "sessionUpdate": "usage_update", "used": 1, "size": 2, "cost": { "amount": 0.1, "currency": "USD" } })).await;
    assert_eq!(rows(&chat.until("turn.completed").await, "turn.completed")[0]["state"], "interrupted");
    chat.stop(claude.agent).await;
}

/// A turn of Claude's own that never says it is over does not stand at work for ever: it ends once nothing
/// is heard for a while, or once it is stopped, and the session goes on. A notice begins none.
#[tokio::test]
async fn a_turn_of_claudes_own_that_does_not_end_is_ended() {
    let (mut chat, mut claude, prompt) = working(start_input(RuntimeMode::FullAccess), message("go")).await;
    claude.agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    claude.agent.update(json!({ "sessionUpdate": "notice", "severity": "warning", "title": "Slow", "description": "The service is busy" })).await;
    claude.agent.say("limit", "You've hit your limit").await;
    let seen = chat.until("content.delta").await;
    let kinds: Vec<String> = seen.iter().map(kind).collect();
    let (warned, began) = (kinds.iter().position(|kind| kind == "runtime.warning"), kinds.iter().position(|kind| kind == "turn.started"));
    assert!(warned.unwrap() < began.unwrap(), "{kinds:?}");
    assert_eq!(rows(&seen, "runtime.warning")[0]["message"], "Slow: The service is busy");
    tokio::time::pause();
    tokio::time::advance(Duration::from_secs(61)).await;
    assert_eq!(rows(&chat.until("turn.completed").await, "turn.completed")[0]["state"], "completed");
    tokio::time::resume();

    claude.agent.say("limit again", "You've hit your limit").await;
    chat.until("content.delta").await;
    chat.handle.interrupt_turn(None).await.unwrap();
    assert_eq!(claude.next().await["method"], "session/cancel");
    tokio::time::pause();
    tokio::time::advance(Duration::from_secs(21)).await;
    assert_eq!(rows(&chat.until("turn.completed").await, "turn.completed")[0]["state"], "interrupted");
    tokio::time::resume();
    let sent = chat.send(message("still there?"));
    let prompt = claude.prompted().await;
    sent.await.unwrap().unwrap();
    claude.agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    chat.stop(claude.agent).await;
}

/// A question in a turn of Claude's own may wait for the person as long as it takes: the turn goes on from
/// the answer, not from when Claude was last heard.
#[tokio::test]
async fn a_late_answer_does_not_end_a_turn_of_claudes_own() {
    let (mut chat, mut claude, prompt) = working(start_input(RuntimeMode::FullAccess), message("go")).await;
    claude.agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    claude.agent.say("back", "It is done").await;
    chat.until("content.delta").await;
    claude.says(&mut case("ask").into_iter(), &prompt).await;
    let asked = chat.until("user-input.requested").await;
    let asked = asked.last().unwrap();
    let question = payload(asked)["questions"][0]["id"].as_str().unwrap().to_owned();
    tokio::time::pause();
    tokio::time::advance(Duration::from_secs(120)).await;
    chat.handle.respond_to_user_input(request_id(asked), [(question, ProviderUserInputAnswer::Text("Here".into()))].into()).await.unwrap();
    assert_eq!(claude.next().await["result"]["action"], "accept");
    claude.agent.say("on", "Going on").await;
    let seen = chat.until("content.delta").await;
    tokio::time::resume();
    assert!(!seen.iter().any(|event| kind(event) == "turn.completed"), "{:?}", seen.iter().map(kind).collect::<Vec<_>>());
    assert_eq!(seen.last().unwrap().turn_id, asked.turn_id);
    chat.stop(claude.agent).await;
}

/// Claude counts down to a wake-up of its own in its process, which would go with it.
#[tokio::test]
async fn an_agent_that_is_to_wake_by_itself_is_kept() {
    let (mut chat, mut claude, prompt) = working(start_input(RuntimeMode::FullAccess), message("go")).await;
    claude.agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    assert!(chat.handle.is_idle().await.unwrap());
    let sent = chat.send(message("look again in twenty minutes"));
    let prompt = claude.prompted().await;
    sent.await.unwrap().unwrap();
    let about = json!({ "claudeCode": { "toolName": "ScheduleWakeup" } });
    let call = json!({ "sessionUpdate": "tool_call", "toolCallId": "w", "title": "ScheduleWakeup", "name": "ScheduleWakeup", "kind": "other", "status": "pending",
        "rawInput": { "delaySeconds": 1200 }, "_meta": about });
    claude.agent.update(call).await;
    claude.agent.update(json!({ "sessionUpdate": "tool_call_update", "toolCallId": "w", "status": "completed", "rawOutput": "Scheduled", "_meta": about })).await;
    claude.agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    assert!(!chat.handle.is_idle().await.unwrap());
    chat.stop(claude.agent).await;
}

/// A turn cut short says so: nothing else tells it from one that is done.
#[tokio::test]
async fn a_turn_cut_short_says_why() {
    let (mut chat, mut claude, mut prompt) = working(start_input(RuntimeMode::FullAccess), message("go")).await;
    for (reason, says) in [("max_tokens", "maximum output length"), ("max_turn_requests", "most steps"), ("refusal", "declined this request")] {
        claude.agent.say(reason, "Half of it").await;
        claude.agent.end_turn(&prompt, reason).await;
        let seen = chat.until("turn.completed").await;
        let ended = &rows(&seen, "turn.completed")[0];
        assert_eq!((&ended["state"], &ended["stopReason"]), (&json!("failed"), &json!(reason)));
        assert!(rows(&seen, "runtime.error")[0]["message"].as_str().unwrap().contains(says), "{seen:?}");
        let sent = chat.send(message("go on"));
        prompt = claude.prompted().await;
        sent.await.unwrap().unwrap();
    }
    // Stopped, it is stopped, whatever is said of it.
    chat.handle.interrupt_turn(None).await.unwrap();
    assert_eq!(claude.next().await["method"], "session/cancel");
    claude.agent.end_turn(&prompt, "max_tokens").await;
    assert!(rows(&chat.until("turn.completed").await, "runtime.error").is_empty());
    chat.stop(claude.agent).await;
}

/// Stop is told before what waits is taken back, so nothing is taken as refused.
#[tokio::test]
async fn stop_takes_back_what_waits() {
    let (mut chat, mut claude, prompt) = working(start_input(RuntimeMode::ApprovalRequired), message("go")).await;
    claude.says(&mut case("edit").into_iter(), &prompt).await;
    chat.until("request.opened").await;
    chat.handle.interrupt_turn(None).await.unwrap();
    assert_eq!(claude.next().await["method"], "session/cancel");
    assert_eq!(claude.next().await["result"], json!({ "outcome": { "outcome": "cancelled" } }));
    claude.agent.end_turn(&prompt, "cancelled").await;
    assert_eq!(rows(&chat.until("turn.completed").await, "turn.completed")[0]["state"], "interrupted");
    chat.stop(claude.agent).await;
}

/// `/compact` while Claude works is no word for the turn at work, and planning can be turned on in it.
#[tokio::test]
async fn a_message_at_work_joins_it_and_a_command_waits() {
    let (mut chat, mut claude, prompt) = working(start_input(RuntimeMode::FullAccess), message("go")).await;
    let handle = chat.handle.clone();
    let compacting = tokio::spawn(async move { handle.steer_turn(message("/compact")).await });
    assert!(timeout(Duration::from_millis(300), claude.next()).await.is_err(), "sent while Claude worked");
    let handle = chat.handle.clone();
    let steering = tokio::spawn(async move { handle.steer_turn(planning("only plan it")).await });
    let steer = claude.next().await;
    assert!(steer["params"]["prompt"][0]["text"].as_str().unwrap().ends_with("only plan it"));
    assert_eq!(claude.set.last().unwrap(), "mode=plan");
    claude.agent.answer(&steer, json!({ "outcome": "injected" })).await;
    steering.await.unwrap().unwrap();
    claude.agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    let prompt = claude.prompted().await;
    assert_eq!(prompt["params"]["prompt"][0]["text"], "/compact");
    compacting.await.unwrap().unwrap();
    claude.agent.end_turn(&prompt, "end_turn").await;
    chat.until("turn.completed").await;
    chat.stop(claude.agent).await;
}

/// The model goes before what depends on it, and what the chat never set is left as Claude has it.
#[tokio::test]
async fn model_and_effort_are_set_when_they_change() {
    let mut input = start_input(RuntimeMode::FullAccess);
    input.model_selection = with_model(message(""), "claude-opus-5-6", json!({ "effort": "high" })).model_selection;
    let chat = start(input);
    let sent = chat.send(with_model(message("go"), "claude-opus-5-6", json!({ "effort": "high" })));
    let (mut claude, open) = Claude::opened(&chat).await;
    let options = &open["params"]["_meta"]["claudeCode"]["options"];
    assert_eq!((&options["model"], &options["settings"]["effortLevel"]), (&json!("claude-opus-5-6"), &json!("high")));
    let prompt = claude.prompted().await;
    sent.await.unwrap().unwrap();
    assert_eq!(claude.set, ["mode=bypassPermissions", "effort=high"], "it has the model from its start");
    claude.agent.end_turn(&prompt, "end_turn").await;
    let mut chat = chat;
    let seen = chat.until("turn.completed").await;
    assert_eq!(rows(&seen, "turn.started")[0]["model"], "claude-opus-5-6");
    claude.set.clear();
    let sent = chat.send(with_model(message("go on"), "claude-fable-5-2", json!({ "contextWindow": "1m" })));
    let prompt = claude.prompted().await;
    sent.await.unwrap().unwrap();
    assert!(claude.set[0].starts_with("model=claude-fable-5-2"), "{:?}", claude.set);
    assert_eq!(claude.set[1..], ["effort=default"]);
    claude.agent.end_turn(&prompt, "end_turn").await;
    assert_eq!(rows(&chat.until("turn.completed").await, "turn.started")[0]["model"], "claude-fable-5-2");
    chat.stop(claude.agent).await;
}

/// A chat goes on in the conversation today's driver left.
#[tokio::test]
async fn todays_conversation_goes_on() {
    let mut input = start_input(RuntimeMode::FullAccess);
    input.resume_cursor = Some(json!({ "threadId": THREAD, "resume": "11111111-2222-4333-8444-555555555555", "resumeSessionAt": "x", "turnCount": 4 }));
    let chat = start(input);
    let sent = chat.send(message("go"));
    let mut agent = Agent::spawned(&chat.spawner).await;
    let hello = agent.expect("initialize").await;
    agent.answer(&hello, case("open")[0]["result"].clone()).await;
    let resume = agent.expect("session/resume").await;
    assert_eq!(resume["params"]["sessionId"], "11111111-2222-4333-8444-555555555555");
    assert!(resume["params"]["_meta"]["claudeCode"].is_object());
    let mut session = case("open")[1]["result"].clone();
    session["sessionId"] = json!("11111111-2222-4333-8444-555555555555");
    agent.answer(&resume, session.clone()).await;
    let mut claude = Claude { agent, options: session["configOptions"].clone(), set: Vec::new(), not_taken: Vec::new() };
    let prompt = claude.prompted().await;
    assert_eq!(sent.await.unwrap().unwrap().resume_cursor.unwrap()["resume"], "11111111-2222-4333-8444-555555555555");
    // Why a turn failed is said without the protocol's heading.
    claude.agent.refuse(&prompt, -32603, "Internal error: API Error: 400 no").await;
    let mut chat = chat;
    let seen = chat.until("turn.completed").await;
    let ended = &rows(&seen, "turn.completed")[0];
    assert_eq!((&ended["state"], &ended["errorMessage"]), (&json!("failed"), &json!("API Error: 400 no")));
    chat.stop(claude.agent).await;
}

/// The recorded subagent, in the engine: a thread of its own under the call that started it, as with
/// today's driver; and what Claude says of it after is a turn of its own.
#[tokio::test]
async fn a_recorded_subagent_has_a_thread_of_its_own() {
    let (data, workspace) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let spawner = ScriptedSpawner::new();
    let config = ChatEngineConfig {
        spawner: Arc::new(spawner.clone()),
        external_acp: ExternalAcp { claude: Arc::new(AtomicBool::new(true)), ..ExternalAcp::default() },
        ..ChatEngineConfig::new(data.path().to_path_buf(), Arc::new(|_| {}))
    };
    let engine = ChatEngine::start(config).await.unwrap();
    let mut made = serde_json::to_value(create(workspace.path())).unwrap();
    made["modelSelection"] = json!({ "provider": "claudeAgent", "model": "claude-opus-5-6" });
    made["runtimeMode"] = json!("approval-required");
    engine.dispatch(command(made)).await.unwrap();
    let mut turn = serde_json::to_value(turn_start(1)).unwrap();
    turn["runtimeMode"] = json!("approval-required");
    turn.as_object_mut().unwrap().remove("modelSelection");
    engine.dispatch(command(turn)).await.unwrap();
    let chat = Chat { spawner, ..start(start_input(RuntimeMode::FullAccess)) };
    let (mut claude, _) = Claude::opened(&chat).await;
    let prompt = claude.prompted().await;
    let mut lines = case("spawn").into_iter();
    claude.says(&mut lines, &prompt).await;
    let thread = |id: String| {
        let engine = &engine;
        async move { engine.thread(ThreadId::new(id)).await.unwrap().map(|thread| serde_json::to_value(thread).unwrap()).unwrap_or_default() }
    };
    let until = |id: String, done: fn(&Value) -> bool| async move {
        let deadline = tokio::time::Instant::now() + WAIT;
        loop {
            let now = thread(id.clone()).await;
            if done(&now) {
                return now;
            }
            assert!(tokio::time::Instant::now() < deadline, "{now:#}");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    };
    fn of<'a>(thread: &'a Value, kind: &'a str) -> impl Iterator<Item = &'a Value> {
        thread["activities"].as_array().into_iter().flatten().filter(move |row| row["kind"] == kind).map(|row| &row["payload"])
    }
    let asked = until(THREAD.into(), |chat| of(chat, "approval.requested").count() == 1).await;
    let ask = of(&asked, "approval.requested").next().unwrap();
    assert_eq!(ask["detail"], "Bash: touch made.txt && echo made\nAsked by the subagent Helper back");
    let answer = json!({ "type": "thread.approval.respond", "commandId": "answer", "threadId": THREAD, "requestId": ask["requestId"],
        "decision": "accept", "createdAt": "2026-12-26T10:05:00.000Z" });
    engine.dispatch(command(answer)).await.unwrap();
    assert_eq!(claude.next().await["result"]["outcome"]["optionId"], "allow-once");
    claude.says(&mut lines, &prompt).await;
    claude.says(&mut lines, &prompt).await;

    let child = until(format!("subagent:{THREAD}:toolu_7"), |child| child["latestTurn"]["state"] == "completed").await;
    assert_eq!((&child["title"], &child["parentThreadId"]), (&json!("Helper back [general-purpose]"), &json!(THREAD)));
    assert_eq!(child["messages"].as_array().unwrap().iter().map(|said| said["text"].as_str().unwrap()).collect::<Vec<_>>(), ["Hello from the mock. "]);
    assert!(of(&child, "tool.completed").any(|row| row["data"]["result"]["content"] == "made"));
    let parent = until(THREAD.into(), |chat| {
        chat["messages"].as_array().unwrap().iter().filter(|said| said["role"] == "assistant").count() == 3 && chat["latestTurn"]["state"] == "completed"
    })
    .await;
    let row = of(&parent, "tool.completed").find(|row| row["data"]["toolName"] == "Agent").unwrap();
    assert_eq!((&row["data"]["receiverThreadId"], &row["data"]["agentType"]), (&json!("toolu_7"), &json!("general-purpose")));
    let mut agent = claude.agent;
    let ended = tokio::spawn(async move { while agent.read().await.is_some() {} let _ = agent.exit.send(Some(0)); });
    engine.shutdown().await;
    ended.await.unwrap();
}

/// The same by the real programs, on a fake model of this Mac's own: `claude` and `claude-agent-acp` on the
/// PATH, `ANTHROPIC_BASE_URL` its address, and a HOME of its own.
#[tokio::test(flavor = "multi_thread")]
#[ignore]
async fn live_claude_through_both_drivers() {
    let root = std::path::PathBuf::from(std::env::var("CASCADE_ACP_LIVE").expect("set CASCADE_ACP_LIVE"));
    assert!(std::env::var("ANTHROPIC_BASE_URL").is_ok_and(|url| url.contains("127.0.0.1")), "never on a real account");
    let (data, workspace) = (root.join("data"), root.join("work"));
    for dir in [&data, &workspace] {
        std::fs::create_dir_all(dir).unwrap();
    }
    let napping = || std::process::Command::new("pgrep").args(["-qf", "^sleep 612$"]).status().unwrap().success();
    assert!(!napping(), "one is there from an earlier run");
    let external_acp = ExternalAcp::default();
    let config = ChatEngineConfig { spawner: Arc::new(ProcessSpawner), external_acp: external_acp.clone(), ..ChatEngineConfig::new(data, Arc::new(|_| {})) };
    let engine = ChatEngine::start(config).await.unwrap();
    let mut made = serde_json::to_value(create(&workspace)).unwrap();
    made["modelSelection"] = json!({ "provider": "claudeAgent", "model": "claude-opus-5-6" });
    made["runtimeMode"] = json!("approval-required");
    engine.dispatch(command(made)).await.unwrap();
    let clock = std::time::Instant::now();
    let said = |what: &str| println!("{:>6} ms  {what}", clock.elapsed().as_millis());
    let now = |id: String| {
        let engine = &engine;
        async move { engine.thread(ThreadId::new(id)).await.unwrap().map(|thread| serde_json::to_value(thread).unwrap()).unwrap_or_default() }
    };
    let until = |what: &'static str, done: Box<dyn Fn(&Value) -> bool>| async move {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        loop {
            let thread = now(THREAD.into()).await;
            if done(&thread) {
                return thread;
            }
            if tokio::time::Instant::now() > deadline {
                let rows = thread["activities"].as_array().unwrap();
                let last: Vec<String> = rows.iter().rev().take(6).map(|row| format!("{} {}", row["kind"], row["payload"])).collect();
                panic!("not in time: {what}: {} {} {last:#?}", thread["session"], thread["latestTurn"]);
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    };
    let send = |turn: usize, text: &str, plan: bool| {
        let mut start = serde_json::to_value(turn_start(turn)).unwrap();
        start["message"]["text"] = json!(text);
        start["runtimeMode"] = json!("approval-required");
        start["interactionMode"] = json!(if plan { "plan" } else { "default" });
        start.as_object_mut().unwrap().remove("modelSelection");
        engine.dispatch(command(start))
    };
    let dispatch = |value: Value| engine.dispatch(command(value));
    const AT: &str = "2026-12-26T10:05:00.000Z";
    let stop = |n: usize| dispatch(json!({ "type": "thread.session.stop", "commandId": format!("stop-{n}"), "threadId": THREAD, "createdAt": AT }));
    let ended = |id: usize, state: &'static str| {
        until(state, Box::new(move |thread| thread["latestTurn"]["state"] == state && thread["session"]["activeTurnId"].is_null() && replied(thread, id, state)))
    };
    let asked = |kind: &'static str, nth: usize| {
        let of = move |thread: &Value| thread["activities"].as_array().unwrap().iter().filter(|row| row["kind"] == kind).nth(nth).map(|row| row["payload"].clone());
        async move { of(&until(kind, Box::new(move |thread| of(thread).is_some())).await).unwrap() }
    };
    let allow = |ask: Value| {
        println!("           asked: {}", ask["detail"]);
        dispatch(json!({ "type": "thread.approval.respond", "commandId": format!("answer-{}", ask["requestId"]), "threadId": THREAD, "requestId": ask["requestId"], "decision": "accept", "createdAt": AT }))
    };
    let answers = |thread: &Value| thread["messages"].as_array().unwrap().iter().filter(|said| said["role"] == "assistant").count();

    send(1, "hello", false).await.unwrap();
    ended(1, "completed").await;
    said("today's driver: a first turn");
    external_acp.claude.store(true, Ordering::Relaxed);
    stop(1).await.unwrap();
    send(2, "please RUN it", false).await.unwrap();
    allow(asked("approval.requested", 0).await).await.unwrap();
    ended(2, "completed").await;
    assert!(workspace.join("made.txt").exists());
    assert_eq!(engine.external_acp(ThreadId::new(THREAD)).await.unwrap(), Some(true));
    said("over ACP on the same conversation: the command ran");

    send(3, "now NAP", false).await.unwrap();
    while !napping() {
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let interrupt = |n: usize| dispatch(json!({ "type": "thread.turn.interrupt", "commandId": format!("interrupt-{n}"), "threadId": THREAD, "createdAt": AT }));
    interrupt(1).await.unwrap();
    ended(3, "interrupted").await;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while napping() {
        assert!(tokio::time::Instant::now() < deadline, "Stop left the command running");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    said("Stop: the turn ended and its command is gone");

    send(4, "CUE_spawnbg", false).await.unwrap();
    allow(asked("approval.requested", 1).await).await.unwrap();
    let count = answers(&now(THREAD.into()).await);
    let parent = until("the subagent told of", Box::new(move |thread| answers(thread) >= count.max(5) && thread["latestTurn"]["state"] == "completed" && thread["session"]["activeTurnId"].is_null())).await;
    let row = parent["activities"].as_array().unwrap().iter().find(|row| row["payload"]["data"]["toolName"] == "Agent").expect("the subagent's row");
    let child = now(format!("subagent:{THREAD}:{}", row["payload"]["data"]["receiverThreadId"].as_str().unwrap())).await;
    assert_eq!((&child["title"], &child["latestTurn"]["state"]), (&json!("Helper back [general-purpose]"), &json!("completed")));
    said("a subagent, with a thread of its own");

    send(5, "CUE_ask1", false).await.unwrap();
    let ask = asked("user-input.requested", 0).await;
    let answer = json!({ ask["questions"][0]["id"].as_str().unwrap(): "Here" });
    dispatch(json!({ "type": "thread.user-input.respond", "commandId": "say", "threadId": THREAD, "requestId": ask["requestId"], "answers": answer, "createdAt": AT })).await.unwrap();
    ended(5, "completed").await;
    said("a question");

    send(6, "CUE_plan", true).await.unwrap();
    let thread = until("the plan", Box::new(|thread| thread["proposedPlans"].as_array().is_some_and(|plans| !plans.is_empty()) && thread["session"]["activeTurnId"].is_null())).await;
    assert_eq!((&thread["proposedPlans"][0]["planMarkdown"], &thread["latestTurn"]["state"]), (&json!("# The plan\n\n1. One\n2. Two"), &json!("completed")));
    said("plan mode: a plan, and nothing begun");

    send(7, "/compact", false).await.unwrap();
    until("compacted", Box::new(|thread| {
        thread["activities"].as_array().unwrap().iter().any(|row| row["payload"]["itemType"] == "context_compaction" && row["kind"] == "tool.completed" || row["kind"] == "context-compaction")
            && thread["session"]["activeTurnId"].is_null()
    }))
    .await;
    said("/compact");

    // Its command comes back in a turn of Claude's own, which is stopped.
    send(8, "SLOWLY CUE_bg", false).await.unwrap();
    let first = ended(8, "completed").await["latestTurn"]["turnId"].clone();
    until("a turn of its own", Box::new(move |thread| !thread["session"]["activeTurnId"].is_null() && thread["session"]["activeTurnId"] != first)).await;
    interrupt(2).await.unwrap();
    until("its turn stopped", Box::new(|thread| thread["session"]["activeTurnId"].is_null() && thread["latestTurn"]["state"] == "interrupted")).await;
    said("a turn Claude began by itself, and Stop in it");

    external_acp.claude.store(false, Ordering::Relaxed);
    stop(2).await.unwrap();
    send(9, "hello again", false).await.unwrap();
    let thread = ended(9, "completed").await;
    assert_eq!(engine.external_acp(ThreadId::new(THREAD)).await.unwrap(), Some(false));
    said("today's driver again, on what ACP left");
    let failures: Vec<&Value> = thread["activities"].as_array().unwrap().iter().filter(|row| row["tone"] == "error").collect();
    assert!(failures.is_empty(), "{failures:#?}");
    engine.shutdown().await;
}
