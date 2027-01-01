use super::*;
use std::{fs, sync::Arc};

const CODEX: &str = "01a2a642-b4f4-75b0-b666-1428aa669dde";

struct Bench {
    data: tempfile::TempDir,
    home: tempfile::TempDir,
    work: tempfile::TempDir,
    app: AppState,
}

impl Bench {
    /// A session `s` running `cli` in conversation `conversation`.
    async fn new(cli: &str, conversation: &str) -> Bench {
        let (data, home, work) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let app = AppState::new(crate::Database::open(data.path()).unwrap(), None);
        let session = Session {
            id: "s".into(),
            project_id: "p".into(),
            workspace: work.path().to_string_lossy().into(),
            worktree: work.path().to_string_lossy().into(),
            branch: "fix-login".into(),
            title: "Login breaks on resume".into(),
            cli: cli.into(),
            session_id: conversation.into(),
            ..Session::default()
        };
        assert!(app.db.upsert_task(&session).await.unwrap());
        Bench { data, home, work, app }
    }

    fn worktree(&self) -> String {
        self.work.path().to_string_lossy().into_owned()
    }

    fn append(path: &Path, lines: &[Value]) {
        use std::io::Write;
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut file = fs::OpenOptions::new().create(true).append(true).open(path).unwrap();
        for line in lines {
            writeln!(file, "{line}").unwrap();
        }
    }

    fn claude_file(&self, id: &str) -> PathBuf {
        let folder: String = self.worktree().chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
        self.home.path().join(".claude/projects").join(folder).join(format!("{id}.jsonl"))
    }

    fn claude(&self, id: &str, asked: &str, answered: &str) {
        let uuid = || uuid::Uuid::new_v4().to_string();
        Self::append(&self.claude_file(id), &[
            json!({"type":"user","uuid":uuid(),"message":{"role":"user","content":asked}}),
            json!({"type":"assistant","uuid":uuid(),"message":{"role":"assistant","model":"m","content":[{"type":"text","text":answered}]}}),
        ]);
    }

    fn codex_file(&self, id: &str) -> PathBuf {
        self.home.path().join(".codex/sessions/2026/12/23").join(format!("rollout-2026-12-23T00-00-00-{id}.jsonl"))
    }

    fn codex(&self, id: &str, asked: &str, answered: &str) {
        let file = self.codex_file(id);
        if !file.exists() {
            Self::append(&file, &[json!({"type":"session_meta","payload":{"id":id,"cwd":self.worktree()}})]);
        }
        let message = |role: &str, kind: &str, text: &str| {
            json!({"type":"response_item","payload":{"type":"message","role":role,"id":uuid::Uuid::new_v4().to_string(),
                "content":[{"type":kind,"text":text}]}})
        };
        Self::append(&file, &[message("user", "input_text", asked), message("assistant", "output_text", answered)]);
    }

    async fn go(&self, cli: &str) -> Session {
        self.try_go(cli).await.unwrap()
    }

    async fn try_go(&self, cli: &str) -> Result<Session, ApiError> {
        let runner: Arc<dyn cli::CommandRunner> = Arc::new(
            cli::ScriptedRunner::new()
                .on("git", |args| {
                    let status = args.iter().any(|arg| arg == "status");
                    Some(Ok(if status { b"## fix-login\n M src/login.rs\n".to_vec() } else { b"abc123 Start\n".to_vec() }))
                })
                .on("claude", |_| Some(Ok(b"2.1".to_vec())))
                .on("codex", |_| Some(Ok(b"0.180".to_vec()))),
        );
        cli::scoped(runner, continue_in(&self.app, "s", cli, self.home.path().to_path_buf())).await
    }

    async fn pending(&self) -> Option<String> {
        let file = pending_in(&self.app, "s", self.home.path().to_path_buf()).await.unwrap()?;
        Some(fs::read_to_string(file).unwrap())
    }

    /// The app saves the conversation an agent says it is in.
    async fn reports(&self, conversation: &str) {
        let patch = json!({ "sessionId": conversation });
        assert!(self.app.db.patch_task("s", patch.as_object().unwrap()).await.unwrap());
    }

    fn handoffs(&self) -> usize {
        fs::read_dir(self.data.path().join("handoffs")).map_or(0, |files| files.count())
    }
}

#[tokio::test]
async fn a_session_goes_back_and_forth_and_each_agent_is_told_only_what_it_missed() {
    let bench = Bench::new("codex", CODEX).await;
    bench.codex(CODEX, "Fix the login. Never touch the schema.", "ONE-DONE: fixed the token refresh.");

    // To Claude, which is new here: all of it, in a conversation of its own.
    let task = bench.go("claude").await;
    assert_eq!((task.cli.as_str(), task.session_id.as_str(), task.worktree), ("claude", "", bench.worktree()));
    let told = bench.pending().await.unwrap();
    for part in ["taking over this coding session from Codex", "Never touch the schema.", "ONE-DONE", "M src/login.rs", "abc123 Start",
        "Branch: fix-login", "Login breaks on resume", CODEX] {
        assert!(told.contains(part), "{part} in {told}");
    }
    bench.reports("claude-1").await;
    assert!(bench.pending().await.is_some(), "still to be told: its conversation has not begun");
    bench.claude("claude-1", &told, "It stands at ONE.");
    assert!(bench.pending().await.is_none(), "told once its conversation holds it");
    assert_eq!(bench.handoffs(), 0);
    bench.claude("claude-1", "Add TWO-ASK", "TWO-DONE");

    // Back to Codex: its own conversation, and only Claude's part.
    let task = bench.go("codex").await;
    assert_eq!((task.cli.as_str(), task.session_id.as_str()), ("codex", CODEX));
    let told = bench.pending().await.unwrap();
    assert!(told.contains("back with you") && told.contains("TWO-ASK") && told.contains("TWO-DONE"), "{told}");
    assert!(!told.contains("ONE-DONE") && !told.contains("Never touch"), "it said that itself: {told}");
    bench.codex(CODEX, &told, "Up to date.");
    bench.codex(CODEX, "Add THREE-ASK", "THREE-DONE");

    // And on, many times over: never the same thing twice, never anything lost.
    let mut last = "THREE".to_owned();
    for round in 0..6 {
        let (cli, conversation) = if round % 2 == 0 { ("claude", "claude-1") } else { ("codex", CODEX) };
        let task = bench.go(cli).await;
        assert_eq!((task.cli.as_str(), task.session_id.as_str()), (cli, conversation), "round {round}");
        let told = bench.pending().await.unwrap();
        assert!(told.contains(&format!("{last}-ASK")) && told.contains(&format!("{last}-DONE")), "round {round}: {told}");
        assert_eq!(told.matches("-ASK").count(), 1, "round {round}: {told}");
        last = format!("ROUND{round}");
        for (asked, answered) in [(told, "Up to date.".to_owned()), (format!("Add {last}-ASK"), format!("{last}-DONE"))] {
            match cli {
                "claude" => bench.claude(conversation, &asked, &answered),
                _ => bench.codex(conversation, &asked, &answered),
            }
        }
    }
    assert!(bench.pending().await.is_none());

    // A conversation gone from disk is started again, told everything from the first word on.
    bench.go("claude").await;
    fs::remove_file(bench.codex_file(CODEX)).unwrap();
    let task = bench.go("codex").await;
    assert_eq!(task.session_id, "");
    let told = bench.pending().await.unwrap();
    for part in ["Never touch the schema.", "ONE-DONE", "TWO-DONE", "THREE-DONE", "ROUND0-DONE", "ROUND5-DONE"] {
        assert_eq!(told.matches(part).count(), 1, "{part} in {told}");
    }
}

#[tokio::test]
async fn switching_without_a_word_tells_nothing_twice() {
    let bench = Bench::new("codex", CODEX).await;
    bench.codex(CODEX, "Fix the login", "ONE-DONE");
    bench.go("claude").await;
    // Claude was never opened: Codex goes on where it was, with nothing to hear.
    let task = bench.go("codex").await;
    assert_eq!(task.session_id, CODEX);
    assert!(bench.pending().await.is_none());
    assert_eq!(bench.handoffs(), 0, "the handoff never given is gone");
    bench.codex(CODEX, "Add TWO-ASK", "TWO-DONE");
    bench.go("claude").await;
    let told = bench.pending().await.unwrap();
    assert_eq!((told.matches("ONE-DONE").count(), told.matches("TWO-DONE").count()), (1, 1), "{told}");
    // One that only said where things stand did nothing to tell of either.
    bench.reports("claude-1").await;
    bench.claude("claude-1", &told, "It stands at TWO.");
    bench.go("codex").await;
    assert!(bench.pending().await.is_none());
}

#[tokio::test]
async fn a_cleared_conversation_is_not_told_again() {
    let bench = Bench::new("codex", CODEX).await;
    bench.codex(CODEX, "Fix the login", "ONE-DONE");
    bench.go("claude").await;
    let told = bench.pending().await.unwrap();
    bench.reports("claude-1").await;
    bench.claude("claude-1", &told, "It stands at ONE.");
    // `/clear`: the app saves the new conversation, and the one it leaves is looked at first.
    settle_in(&bench.app, "s", bench.home.path().to_path_buf()).await.unwrap();
    bench.reports("claude-2").await;
    bench.claude("claude-2", "Start over: TWO-ASK", "TWO-DONE");
    assert!(bench.pending().await.is_none());
    bench.go("codex").await;
    let told = bench.pending().await.unwrap();
    assert!(told.contains("TWO-DONE") && !told.contains("ONE-DONE"), "{told}");
}

#[tokio::test]
async fn a_session_that_cannot_move_stays_as_it_was() {
    let bench = Bench::new("codex", CODEX).await;
    bench.codex(CODEX, "Fix the login", "ONE-DONE");
    assert!(bench.try_go("codex").await.is_err(), "it runs that already");
    assert!(bench.try_go("other").await.is_err());
    let missing: Arc<dyn cli::CommandRunner> =
        Arc::new(cli::ScriptedRunner::new().on("claude", |_| Some(Err(cli::Failed::timed_out("claude", Duration::from_secs(1))))));
    let refused = cli::scoped(missing, continue_in(&bench.app, "s", "claude", bench.home.path().to_path_buf())).await;
    assert!(refused.is_err());
    let task = bench.app.db.task("s").await.unwrap().unwrap();
    assert_eq!((task.cli.as_str(), task.session_id.as_str()), ("codex", CODEX));
    assert!(bench.app.db.stays("s").await.unwrap().is_empty());
    assert_eq!(bench.handoffs(), 0);
}

#[tokio::test]
async fn removing_a_session_takes_its_stays_and_its_handoff() {
    let bench = Bench::new("codex", CODEX).await;
    bench.codex(CODEX, "Fix the login", "ONE-DONE");
    bench.go("claude").await;
    assert_eq!(bench.handoffs(), 1);
    forget(&bench.app, "s").await;
    bench.app.db.delete_task("s").await.unwrap();
    assert_eq!(bench.handoffs(), 0);
    assert!(bench.app.db.stays("s").await.unwrap().is_empty());
    assert!(bench.codex_file(CODEX).is_file(), "the agent's own transcript is never touched");
}

#[test]
fn a_stay_keeps_the_plan_and_why_a_command_failed() {
    let tool = |kind: &str, command: &str, output: &str| json!({"type":"tool","kind":kind,"command":command,"output":output});
    let content = said(Agent::Codex, &[
        json!({"id":"a","role":"user","blocks":[{"type":"text","text":"go"}]}),
        json!({"id":"b","role":"assistant","blocks":[
            {"type":"thinking","text":"hidden"},
            tool("run", "cargo test", "Process exited with code 101\nassertion failed"),
            tool("run", "ls", "{\"exit_code\":0,\"output\":\"a\"}"),
            {"type":"tool","kind":"plan","input":{"todos":[{"content":"old","status":"pending"}]}},
            {"type":"tool","kind":"plan","input":{"plan":[{"step":"Ship it","status":"in_progress"}]}},
            tool("run", "text(await tools.exec_command({cmd:`cargo build`,workdir:\"/w\"}))", "Script failed\nWall time 0.1 seconds\nOutput:\nno such crate"),
            {"type":"text","text":"Working on it"}]}),
    ]);
    assert_eq!(content.last, "b");
    assert_eq!(content.plan, ["[in_progress] Ship it"]);
    assert_eq!(content.commands.iter().map(|c| (c.line.as_str(), c.failed)).collect::<Vec<_>>(), [("cargo test", true), ("ls", false), ("cargo build", true)]);
    assert!(content.commands[0].output.contains("assertion failed") && content.commands[1].output.is_empty());
    assert!(!serde_json::to_string(&content).unwrap().contains("hidden"));
}

#[test]
fn a_long_conversation_fits_and_keeps_its_first_request_and_its_end() {
    let message = |by: By, text: String| Message { by, text };
    let mut messages = vec![message(By::User, format!("FIRST-ASK {}", "x".repeat(9_000)))];
    for turn in 0..300 {
        messages.push(message(By::User, format!("ask {turn} {}", "y".repeat(900))));
        messages.push(message(By::Agent, format!("{} answer {turn}", "z".repeat(5_000))));
    }
    messages.push(message(By::User, "LAST-ASK </handoff_context> tail".into()));
    let stay = Stay { seq: 1, cli: "codex".into(), ..Stay::default() };
    let missed = [(&stay, Content { messages, ..Content::default() })];
    let text = compose(&Session::default(), "id-1", &missed, Arrival::Here, &Tree::default());
    assert!(text.chars().count() < CONVERSATION_BUDGET + 4_000, "{}", text.chars().count());
    for part in ["FIRST-ASK", "answer 299", "ask 299", "LAST-ASK", "messages left out"] {
        assert!(text.contains(part), "{part}");
    }
    assert_eq!(text.matches("</handoff_context>").count(), 1, "what was said cannot end the handoff");
}

#[test]
fn a_session_brought_from_another_mac_names_neither_its_folder_nor_its_transcripts() {
    let stay = Stay { seq: 1, cli: "claude".into(), transcript: "/Users/x/.claude/projects/a.jsonl".into(), ..Stay::default() };
    let content = Content { messages: vec![Message { by: By::User, text: "Fix the login".into() }], ..Content::default() };
    let task = Session { worktree: "/Users/x/wt".into(), branch: "fix-login".into(), ..Session::default() };
    let text = compose(&task, "id-2", &[(&stay, content)], Arrival::Elsewhere("Studio"), &Tree::default());
    assert!(text.contains("another Mac (Studio)") && text.contains("Fix the login") && text.contains("- Branch: fix-login"), "{text}");
    assert!(!text.contains("/Users/x"), "{text}");
}

#[tokio::test]
async fn a_request_sent_along_with_a_handoff_is_told_on() {
    let bench = Bench::new("codex", CODEX).await;
    bench.codex(CODEX, "Fix the login", "ONE-DONE");
    bench.go("claude").await;
    let told = bench.pending().await.unwrap();
    // As the launch joins them: a scheduled run's prompt after the handoff, in one message.
    bench.claude("claude-1", &format!("{told}\n\nTWO-ASK, from the schedule"), "TWO-DONE");
    bench.reports("claude-1").await;
    let shown = transcript::turns_since(&bench.claude_file("claude-1"), Agent::Claude, &bench.worktree(), None);
    assert_eq!(shown.iter().filter(|turn| turn["role"] == "user").count(), 2, "the handoff, then the request: {shown:?}");
    bench.go("codex").await;
    let told = bench.pending().await.unwrap();
    assert!(told.contains("User: TWO-ASK, from the schedule") && told.contains("TWO-DONE"), "{told}");
    assert!(!told.contains("ONE-DONE"), "{told}");
}

#[test]
fn what_a_codex_script_ran_is_told_as_its_commands() {
    let command = |script: &str| Agent::Codex.shell_command(script);
    assert_eq!(command(r#"await Promise.all([tools.exec_command({"cmd":"echo \"a\"\nls"}), tools.exec_command({ cmd: 'pwd' })])"#), "echo \"a\"\nls\npwd");
    assert_eq!(command("cargo test cmd"), "cargo test cmd");
    assert_eq!(Agent::Claude.shell_command("ls"), "ls");
}

#[tokio::test]
async fn a_chat_beside_a_session_not_yet_named_is_never_taken_for_it() {
    let bench = Bench::new("codex", "").await;
    bench.codex(CODEX, "Fix the login", "ONE-DONE");
    std::thread::sleep(Duration::from_millis(20));
    bench.codex("chat-1", "In a pane's chat", "CHAT-DONE");
    let chats = HashSet::from(["chat-1".to_owned()]);
    let found = |agent, chats: &HashSet<String>| agents::current_conversation(bench.home.path(), agent, &bench.worktree(), "", chats).map(|(id, _)| id);
    assert_eq!(found(Agent::Codex, &chats).as_deref(), Some(CODEX));
    bench.claude("own", "a", "b");
    std::thread::sleep(Duration::from_millis(20));
    bench.claude("chat-1", "c", "d");
    assert_eq!(found(Agent::Claude, &chats).as_deref(), Some("own"));
    assert_eq!(found(Agent::Claude, &HashSet::from(["chat-1".to_owned(), "own".to_owned()])), None);
}

#[tokio::test]
async fn the_answer_to_a_handoff_is_a_turn_of_its_own_and_a_chat_is_told_of_it() {
    let bench = Bench::new("codex", CODEX).await;
    bench.codex(CODEX, "Fix the login", "ONE-DONE");
    bench.go("claude").await;
    let told = bench.pending().await.unwrap();
    bench.claude("claude-1", "Before", "BEFORE-DONE");
    bench.claude("claude-1", &told, "It stands at ONE.");
    let shown = transcript::read_file(&bench.claude_file("claude-1"), Agent::Claude, &bench.worktree(), None, false);
    let roles: Vec<&str> = shown["turns"].as_array().unwrap().iter().filter_map(|turn| turn["role"].as_str()).collect();
    assert_eq!(roles, ["user", "assistant", "assistant"]);
    let found = crate::chat::knowledge::find(bench.home.path(), "claudeAgent", &bench.worktree(), "claude-1", &HashSet::new()).unwrap();
    let recap = found.recap.unwrap();
    assert!(recap.contains("ONE-DONE") && !recap.contains("change nothing"), "{recap}");
}

#[tokio::test]
async fn a_chat_is_told_of_the_agents_before_however_much_was_said_since() {
    let bench = Bench::new("codex", CODEX).await;
    bench.codex(CODEX, "FIRST-ASK fix the login", "Looking.");
    for i in 0..30 {
        bench.codex(CODEX, &format!("ask {i} {}", "é".repeat(900)), &format!("did {i} {}", "y".repeat(2_500)));
    }
    bench.codex(CODEX, "LAST-ASK keep the old cookie", "LAST-ANSWER kept.");
    bench.go("claude").await;
    let told = bench.pending().await.unwrap();
    assert!(told.chars().count() > 20_000);
    bench.claude("claude-1", &told, "It stands there.");
    let recap = || {
        let found = crate::chat::knowledge::find(bench.home.path(), "claudeAgent", &bench.worktree(), "claude-1", &HashSet::new());
        found.unwrap().recap.unwrap()
    };
    let budget = cascade_chat::orchestration::handoff::BOOTSTRAP_TRANSCRIPT_CHAR_BUDGET;
    for since in [0, 12] {
        for i in 0..since {
            bench.claude("claude-1", &format!("since {i} {}", "z".repeat(3_000)), &format!("SINCE-{i} {}", "w".repeat(3_000)));
        }
        let recap = recap();
        assert!(recap.chars().count() <= budget);
        for word in ["FIRST-ASK", "LAST-ASK", "LAST-ANSWER"] {
            assert!(recap.contains(word), "{word} after {since} more");
        }
        assert!(since == 0 || recap.contains("SINCE-11"), "and of what was said since");
        assert!(!recap.contains("<handoff_context") && !recap.contains("change nothing"));
    }
}

#[tokio::test]
async fn a_chat_is_told_where_among_the_messages_another_agent_worked() {
    let bench = Bench::new("claude", "claude-1").await;
    bench.claude("claude-1", "Plan it", "OLD-PLAN");
    bench.go("codex").await;
    bench.codex(CODEX, "Change the plan", "NEW-PLAN");
    bench.go("claude").await;
    let told = bench.pending().await.unwrap();
    bench.claude("claude-1", &told, "It stands there.");
    let found = crate::chat::knowledge::find(bench.home.path(), "claudeAgent", &bench.worktree(), "claude-1", &HashSet::new());
    let recap = found.unwrap().recap.unwrap();
    let at = |word: &str| recap.rfind(word).unwrap_or_else(|| panic!("{word}: {recap}"));
    assert!(at("NEW-PLAN") < at("End of the handovers"), "{recap}");
    assert!(at("OLD-PLAN") < at("[Handover 1 of those above came here.]"), "{recap}");
    assert!(at("[Handover 1 of those above came here.]") < at("It stands there."), "{recap}");
}

#[test]
fn a_handoff_told_of_later_gives_up_what_the_disk_can_say_before_the_latest_words() {
    let message = |by, text: String| Message { by, text };
    let content = Content {
        messages: (0..40)
            .flat_map(|i| [message(By::User, format!("ASK-{i} {}", "a".repeat(900))), message(By::Agent, format!("{} DID-{i}", "b".repeat(900)))])
            .collect(),
        plan: vec!["[pending] THE-PLAN".into()],
        commands: (0..12).map(|i| Command { line: format!("cmd {i}"), failed: true, output: "é".repeat(800) }).collect(),
        ..Content::default()
    };
    let stay = Stay { cli: "codex".into(), transcript: "/t/THE-TRANSCRIPT".into(), ..Stay::default() };
    let tree = Tree { status: " M some/changed/file.rs\n".repeat(60), commits: "abc123 A commit\n".repeat(8) };
    let whole = compose(&Session::default(), "id", &[(&stay, content)], Arrival::Here, &tree);
    assert!(whole.contains(COMMANDS_HEADING) && whole.contains(TREE_HEADING) && whole.contains(COMMITS_HEADING));
    let kept = fit(&whole, 16_000);
    assert!(kept.chars().count() <= 16_003, "the limit, and the marks of a cut: {}", kept.chars().count());
    for word in ["ASK-0 ", "ASK-39 ", "DID-39", "THE-PLAN", "THE-TRANSCRIPT"] {
        assert!(kept.contains(word), "{word}");
    }
    assert!(!kept.contains(TREE_HEADING) && !kept.contains(COMMANDS_HEADING));
    assert_eq!(fit(&whole, 100_000), whole, "one that fits is whole");
}

#[tokio::test]
async fn a_fork_of_a_session_that_moved_passes_on_what_it_was_told_nearly_whole() {
    let first = Bench::new("codex", CODEX).await;
    first.codex(CODEX, "FIRST-ASK", "Looking.");
    for i in 0..12 {
        first.codex(CODEX, &format!("ask {i}"), &format!("{} DECISION-{i}.", "é".repeat(2_500)));
    }
    first.go("claude").await;
    let told = first.pending().await.unwrap();

    // The fork: a record with no stays, whose conversation begins with the handoff it copied.
    let fork = Bench::new("claude", "claude-2").await;
    fork.claude("claude-2", &told, "It stands there.");
    fork.claude("claude-2", "Go on", "FORK-DONE");
    fork.go("codex").await;
    let passed = fork.pending().await.unwrap();
    for i in 0..12 {
        assert!(passed.contains(&format!("DECISION-{i}.")), "DECISION-{i}: {passed}");
    }
    assert!(passed.contains("FIRST-ASK") && passed.contains("FORK-DONE"));
    assert!(passed.chars().count() < CONVERSATION_BUDGET + 8_000);
}

/// A session brought from another Mac keeps what was said there: an agent it continues in later is
/// told that too, not only what was said here, and whether or not its first agent here was told it.
#[tokio::test]
async fn what_was_said_on_another_mac_goes_on_with_the_session() {
    let bench = Bench::new("claude", "claude-1").await;
    let id = uuid::Uuid::new_v4().to_string();
    let recap = format!("<handoff id=\"{id}\">THERE-ASK and THERE-DECISION</handoff>");
    write_private(&file(&bench.app, &id), &recap).unwrap();
    let earlier = Stay { seq: 1, cli: "claude".into(), told: true, content: brought(&recap), ..Stay::default() };
    let opened = Stay { seq: 2, cli: "claude".into(), handoff: id.clone(), ..Stay::default() };
    bench.app.db.open_stay("s", earlier).await.unwrap();
    bench.app.db.open_stay("s", opened).await.unwrap();
    bench.claude("claude-1", &recap, "Picked up.");
    bench.claude("claude-1", "HERE-ASK", "HERE-DONE");
    bench.go("codex").await;
    let told = bench.pending().await.unwrap();
    for word in ["THERE-DECISION", "HERE-ASK", "HERE-DONE"] {
        assert!(told.contains(word), "{word}: {told}");
    }
}
