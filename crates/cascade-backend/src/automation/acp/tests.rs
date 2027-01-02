use super::super::model::{Kind, Schedule, SessionMode, Workspace};
use super::*;
use cascade_chat::provider::process::ScriptedSpawner;
use serde_json::{json, Value};
use std::sync::{
    atomic::{AtomicUsize, Ordering},
    Arc,
};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

fn automation() -> Automation {
    Automation {
        kind: Kind::Schedule,
        id: "job".into(),
        schedule: Schedule {
            cli: "codex".into(),
            project: "repo".into(),
            prompt: "fix it".into(),
            acp_check: Some("cargo test".into()),
            ..Default::default()
        },
        ..Default::default()
    }
}

#[test]
fn old_schedules_remain_terminal_based_and_workers_require_isolation() {
    let old: Schedule = serde_json::from_value(json!({"cli":"claude"})).unwrap();
    assert!(old.acp_check.is_none());
    let mut schedule = automation().schedule;
    assert!(schedule::validate(&mut schedule).is_ok());
    schedule.session = SessionMode::Reuse;
    assert!(schedule::validate(&mut schedule).is_err());
    schedule.session = SessionMode::Fresh;
    schedule.workspace = Workspace::Worktree;
    assert!(schedule::validate(&mut schedule).is_err());
    schedule.workspace = Workspace::New;
    schedule.acp_check = Some(" ".into());
    assert!(schedule::validate(&mut schedule).is_err());
}

#[tokio::test]
async fn project_claim_is_exclusive_and_restart_does_not_repeat_a_turn() {
    let dir = tempfile::tempdir().unwrap();
    let app = AppState::new(Database::open(dir.path()).unwrap(), None);
    let job = automation();
    let mut other = job.clone();
    other.id = "other".into();
    let (a, b) = tokio::join!(claim(&app.db, &job, "one"), claim(&app.db, &other, "two"));
    assert_ne!(a.unwrap(), b.unwrap());
    let trace = schedule::initial_trace(&app, &job, "one", "manual").await;
    store::record_run(&app.db, &trace).await.unwrap();
    drop(app);
    let db = Database::open(dir.path()).unwrap();
    recover(&db).await;
    recover(&db).await;
    let runs = store::runs(&db, None, 5).await.unwrap();
    assert_eq!(runs.len(), 1);
    assert_eq!(runs[0]["status"], "error");
    assert_eq!(runs[0]["steps"].as_array().unwrap().len(), 1);
    assert!(claim(&db, &job, "new").await.unwrap());
}

#[tokio::test]
async fn history_retention_preserves_running_workers_until_settlement() {
    let dir = tempfile::tempdir().unwrap();
    let app = AppState::new(Database::open(dir.path()).unwrap(), None);
    let job = automation();
    let mut trace = schedule::initial_trace(&app, &job, "active", "manual").await;
    store::record_run(&app.db, &trace).await.unwrap();
    // Put the worker beyond the 2,000-run window without making 2,000 requests.
    app.db
        .logs
        .call(|conn| {
            conn.execute(
                "INSERT INTO automation_runs(seq, automation_id, mode, status, started_at, finished_at)
         VALUES (2001, 'other', 'live', 'completed', '', '')",
                [],
            )
        })
        .await
        .unwrap();
    let mut other = trace.clone();
    other.automation_id = "other".into();
    other.status = "completed".into();
    store::record_run(&app.db, &other).await.unwrap();
    update(&app.db, &trace).await.unwrap();
    trace.status = "completed".into();
    update(&app.db, &trace).await.unwrap();
    store::record_run(&app.db, &other).await.unwrap();
    assert!(store::runs(&app.db, Some(&job.id), 5)
        .await
        .unwrap()
        .is_empty());
}

#[tokio::test]
async fn preparation_failure_releases_cancellation_registration() {
    let dir = tempfile::tempdir().unwrap();
    let app = AppState::new(Database::open(dir.path()).unwrap(), None);
    let mut job = automation();
    job.schedule.acp_check = Some(String::new());
    let result = start(&app, &job, "invalid", "manual").await;
    assert_eq!(result.status, "error");
    assert!(!app.worker_stops.cancel(job.id, "invalid".into()));
}

#[derive(Clone, Copy)]
enum Scenario {
    Assertions,
    Repair,
    Fail,
    Denied,
    Cancelled,
    Changed,
    /// The turn before ends again while a repair runs: a turn the CLI started by itself.
    Stale,
}

async fn simulate(case: Scenario) -> (Result<()>, Trace, usize) {
    let dir = tempfile::tempdir().unwrap();
    let app = AppState::new(Database::open(dir.path()).unwrap(), None);
    let mut job = automation();
    let project = app
        .db
        .add_project(json!({"name":"demo"}).as_object().unwrap())
        .await
        .unwrap();
    job.schedule.project = project.id.clone();
    let task = Session {
        id: "task".into(),
        worktree: dir.path().to_string_lossy().into(),
        ..Default::default()
    };
    let mut trace = schedule::initial_trace(&app, &job, "manual:1", "manual").await;
    claim(&app.db, &job, &trace.event_key).await.unwrap();
    store::record_run(&app.db, &trace).await.unwrap();
    let checks = Arc::new(AtomicUsize::new(0));
    let count = checks.clone();
    let seen = checks.clone();
    let revisions = AtomicUsize::new(0);
    let runner = cli::ScriptedRunner::new()
        .on("git", move |args| {
            Some(Ok(
                if args[0] == "rev-parse" && matches!(case, Scenario::Changed) {
                    revisions
                        .fetch_add(1, Ordering::SeqCst)
                        .to_string()
                        .into_bytes()
                } else {
                    vec![]
                },
            ))
        })
        .on("/bin/zsh", move |args| {
            assert_eq!(args.last().unwrap(), "cargo test");
            let failed =
                count.fetch_add(1, Ordering::SeqCst) == 0 || matches!(case, Scenario::Fail);
            let log = if failed && matches!(case, Scenario::Assertions) {
                "Executed 1 test, with 2 failures (0 unexpected)\n1"
            } else if failed {
                "private log\ntest claim ... FAILED\ntest result: FAILED. 0 passed; 1 failed;\n101"
            } else {
                "test result: ok. 2 passed; 0 failed;\n0"
            };
            Some(Ok(log.as_bytes().to_vec()))
        });
    let spawner = ScriptedSpawner::new();
    let server = spawner.clone();
    let path = task.worktree.clone();
    // Codex's app-server, as the built-in ACP drives it.
    let agent = tokio::spawn(async move {
        let child = server.next().await;
        assert_eq!(child.spec.cwd.as_ref().and_then(|cwd| cwd.to_str()), Some(path.as_str()));
        let mut cli = FakeCodex { from: BufReader::new(child.stdin).lines(), to: child.stdout };
        let request = cli.request("initialize").await.unwrap();
        cli.answer(&request, json!({})).await;
        let request = cli.request("thread/start").await.unwrap();
        assert_eq!(request["params"]["cwd"], path);
        assert_eq!(request["params"]["sandbox"], "workspace-write", "the run's Auto mode");
        cli.answer(&request, json!({"thread":{"id":"codex-thread"},"model":"gpt-6-astra"})).await;
        let mut prompts = 0;
        while let Some(request) = cli.request("turn/start").await {
            let prompt = request["params"]["input"][0]["text"].as_str().unwrap().to_owned();
            if prompts == 0 {
                assert!(prompt.contains("fix it"), "{prompt}");
            } else {
                let evidence = if matches!(case, Scenario::Assertions) { "1 test, 2 failures" } else { "claim" };
                assert!(prompt.contains(evidence), "{prompt}");
                assert!(!prompt.contains("private log"));
            }
            prompts += 1;
            let stale = matches!(case, Scenario::Stale) && prompts > 1;
            let before = json!({"threadId":"codex-thread","turn":turn(prompts - 1, "completed")});
            if stale {
                // Before the reply names this prompt's turn, and after.
                cli.tell("turn/completed", before.clone()).await;
            }
            cli.answer(&request, json!({"turn":turn(prompts, "inProgress")})).await;
            cli.tell("turn/started", json!({"threadId":"codex-thread","turn":turn(prompts, "inProgress")})).await;
            if stale {
                cli.tell("turn/completed", before).await;
                tokio::time::sleep(Duration::from_millis(200)).await;
                assert_eq!(seen.load(Ordering::SeqCst), 1, "the tests ran on the stale turn's word");
            }
            let command = json!({"type":"commandExecution","id":format!("exec-{prompts}"),"command":"ls","cwd":path,"status":"inProgress",
                                 "commandActions":[],"source":"agent"});
            cli.tell("item/started", json!({"threadId":"codex-thread","turnId":format!("codex-turn-{prompts}"),"item":command})).await;
            if matches!(case, Scenario::Denied) {
                cli.send(&json!({"method":"item/commandExecution/requestApproval","id":0,"params":{"threadId":"codex-thread","turnId":format!("codex-turn-{prompts}"),
                    "itemId":format!("exec-{prompts}"),"command":"rm -rf build","cwd":path}})).await;
                // Never answered: the run ends the agent, which closes its input.
                while cli.read().await.is_some() {}
                break;
            }
            let status = if matches!(case, Scenario::Cancelled) { "interrupted" } else { "completed" };
            cli.tell("turn/completed", json!({"threadId":"codex-thread","turn":turn(prompts, status)})).await;
        }
        let _ = child.exit.send(Some(0));
        prompts
    });
    let mut run = Run {
        app: &app,
        automation: &job,
        task: &task,
        project: &project,
        trace: &mut trace,
    };
    let result = cli::scoped(
        Arc::new(runner),
        worker::drive(&mut run, Arc::new(spawner), "fix it".into(), "cargo test"),
    )
    .await;
    let prompts = agent.await.unwrap();
    assert_eq!(
        checks.load(Ordering::SeqCst),
        if matches!(case, Scenario::Denied | Scenario::Cancelled) {
            0
        } else {
            prompts
        }
    );
    (result, trace, prompts)
}

fn turn(n: usize, status: &str) -> Value {
    json!({"id":format!("codex-turn-{n}"),"items":[],"status":status,"error":null})
}

/// The CLI's side of the pipes: reads what the adapter writes, and answers.
struct FakeCodex {
    from: tokio::io::Lines<BufReader<tokio::io::DuplexStream>>,
    to: tokio::io::DuplexStream,
}

impl FakeCodex {
    async fn read(&mut self) -> Option<Value> {
        let line = tokio::time::timeout(Duration::from_secs(10), self.from.next_line()).await.expect("the adapter went quiet").ok()??;
        Some(serde_json::from_str(&line).unwrap())
    }

    async fn send(&mut self, message: &Value) {
        let _ = self.to.write_all(format!("{message}\n").as_bytes()).await;
    }

    async fn tell(&mut self, method: &str, params: Value) {
        self.send(&json!({"method":method,"params":params})).await;
    }

    async fn answer(&mut self, request: &Value, result: Value) {
        self.send(&json!({"id":request["id"],"result":result})).await;
    }

    /// The next request for `method`, refusing any other the adapter asks (`account/read`, `model/list`); None once its input closes.
    async fn request(&mut self, method: &str) -> Option<Value> {
        loop {
            let message = self.read().await?;
            match message.get("method").and_then(Value::as_str) {
                Some(found) if found == method && message.get("id").is_some() => return Some(message),
                Some(_) if message.get("id").is_some() => {
                    self.send(&json!({"id":message["id"],"error":{"code":-32601,"message":"not here"}})).await;
                }
                _ => {}
            }
        }
    }
}

#[tokio::test]
async fn repair_reuses_session_and_revalidates() {
    let (result, trace, prompts) = simulate(Scenario::Repair).await;
    result.unwrap();
    assert_eq!(prompts, 2);
    assert_eq!(
        trace
            .steps
            .iter()
            .map(|s| s.status.as_str())
            .collect::<Vec<_>>(),
        ["done", "failed", "done", "passed"]
    );
}

#[tokio::test]
async fn multiple_assertions_in_one_xctest_trigger_repair() {
    let (result, _, prompts) = simulate(Scenario::Assertions).await;
    result.unwrap();
    assert_eq!(prompts, 2);
}

#[tokio::test]
async fn two_repair_limit() {
    let (result, _, prompts) = simulate(Scenario::Fail).await;
    assert!(result.unwrap_err().to_string().contains("budget"));
    assert_eq!(prompts, 3);
}

#[tokio::test]
async fn denies_permissions_and_never_checks_cancelled_turns() {
    for case in [Scenario::Denied, Scenario::Cancelled] {
        let (result, _, prompts) = tokio::time::timeout(Duration::from_secs(3), simulate(case))
            .await
            .unwrap();
        let reason = result.unwrap_err().to_string();
        if matches!(case, Scenario::Denied) {
            assert!(reason.contains("permission"), "{reason}");
        }
        assert_eq!(prompts, 1);
    }
}

#[tokio::test]
async fn a_turn_the_cli_started_itself_is_not_the_repairs_answer() {
    let (result, _, prompts) = simulate(Scenario::Stale).await;
    result.unwrap();
    assert_eq!(prompts, 2);
}

/// Claude's transport answers a prompt once it is written: a CLI that then says nothing times out, rather than holding the
/// project for the run's whole limit.
#[tokio::test]
async fn a_cli_that_never_takes_the_prompt_times_out() {
    let dir = tempfile::tempdir().unwrap();
    let spawner = ScriptedSpawner::new();
    let server = spawner.clone();
    let quiet = tokio::spawn(async move {
        let child = server.next().await;
        // Reads what it is sent and says nothing, until it is ended.
        let mut from = BufReader::new(child.stdin).lines();
        while let Ok(Some(_)) = from.next_line().await {}
        let _ = child.exit.send(Some(0));
    });
    let (agent, transport) = crate::agents::Agent::Claude.acp();
    let mut endpoint = worker::Native::open(agent, transport.as_ref(), dir.path(), Arc::new(spawner));
    endpoint.startup = Duration::from_millis(300);
    let reason = tokio::time::timeout(Duration::from_secs(5), worker::Endpoint::prompt(&mut endpoint, "fix it".into()))
        .await
        .expect("held past its startup limit")
        .unwrap_err()
        .to_string();
    assert!(reason.contains("startup timed out"), "{reason}");
    worker::Endpoint::close(&mut endpoint).await;
    quiet.await.unwrap();
}

#[tokio::test]
async fn changed_candidate_discards_evidence() {
    let (result, _, prompts) = simulate(Scenario::Changed).await;
    assert!(result.unwrap_err().to_string().contains("changed"));
    assert_eq!(prompts, 1);
}

/// A real run with the agent's real CLI, signed in as the person: a file made and checked in a throwaway repository.
/// `CASCADE_LIVE_AGENT=codex cargo test live_run -- --ignored --nocapture` (or `claude`; add `CASCADE_LIVE_SUBAGENT=1` for a subagent first).
#[tokio::test]
#[ignore = "runs the real agent CLI"]
async fn live_run_with_the_real_agent() {
    let cli_name = std::env::var("CASCADE_LIVE_AGENT").unwrap_or_else(|_| "codex".into());
    let dir = tempfile::tempdir().unwrap();
    let repo = dir.path().join("repo");
    std::fs::create_dir(&repo).unwrap();
    let git = |args: &[&str]| assert!(std::process::Command::new("git").args(args).current_dir(&repo).status().unwrap().success());
    git(&["init", "-q"]);
    std::fs::write(repo.join("test_hello.py"), "import pathlib, unittest\n\nclass Hello(unittest.TestCase):\n    def test_file(self):\n        self.assertEqual(pathlib.Path('hello.txt').read_text().strip(), 'hi')\n\nif __name__ == '__main__':\n    unittest.main()\n").unwrap();
    git(&["add", "."]);
    git(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "test"]);
    let app = AppState::new(Database::open(dir.path()).unwrap(), None);
    let mut job = automation();
    job.schedule.cli = cli_name.clone();
    let project = app.db.add_project(json!({"name":"live"}).as_object().unwrap()).await.unwrap();
    job.schedule.project = project.id.clone();
    let task = Session { id: "task".into(), worktree: repo.to_string_lossy().into(), ..Default::default() };
    let mut trace = schedule::initial_trace(&app, &job, "manual:live", "manual").await;
    claim(&app.db, &job, &trace.event_key).await.unwrap();
    store::record_run(&app.db, &trace).await.unwrap();
    let mut run = Run { app: &app, automation: &job, task: &task, project: &project, trace: &mut trace };
    let mut prompt = "Create a file named hello.txt in this folder containing exactly the word hi and a newline. Change nothing else.".to_owned();
    // A subagent's own turn ending must not end the run: `CASCADE_LIVE_SUBAGENT=1` has one look first.
    if std::env::var_os("CASCADE_LIVE_SUBAGENT").is_some() {
        prompt = format!("First use a subagent (the Task or Agent tool) to list the files in this folder and report them. Once it has answered: {prompt}");
    }
    let result = worker::drive(&mut run, Arc::new(crate::chat::CliSpawner), prompt, "python3 -m unittest -v").await;
    for step in &trace.steps {
        println!("{} · {} · {}", step.label, step.status, step.detail);
    }
    result.unwrap();
    assert_eq!(std::fs::read_to_string(repo.join("hello.txt")).unwrap().trim(), "hi");
    assert_eq!(trace.steps.last().unwrap().status, "passed");
}
