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
    let agent = tokio::spawn(async move {
        let mut child = server.next().await;
        assert_eq!(child.spec.program, "codex-acp");
        assert_eq!(child.spec.env, [("CODEX_PATH".to_owned(), "codex".to_owned())]);
        assert_eq!(child.spec.cwd.unwrap().to_str(), Some(path.as_str()));
        let mut lines = BufReader::new(child.stdin).lines();
        let mut prompts = 0;
        while let Some(line) = lines.next_line().await.unwrap() {
            let request: Value = serde_json::from_str(&line).unwrap();
            let result = match request["method"].as_str().unwrap() {
                "initialize" => json!({"protocolVersion":1,"agentCapabilities":{}}),
                "session/new" => {
                    assert_eq!(request["params"]["cwd"], path);
                    assert_eq!(prompts, 0);
                    json!({"sessionId":"worker-A"})
                }
                "session/prompt" => {
                    assert_eq!(request["params"]["sessionId"], "worker-A");
                    let prompt = request["params"]["prompt"][0]["text"].as_str().unwrap();
                    if prompts == 0 {
                        assert_eq!(prompt, "fix it");
                    } else {
                        let evidence = if matches!(case, Scenario::Assertions) {
                            "1 test, 2 failures"
                        } else {
                            "claim"
                        };
                        assert!(prompt.contains(evidence));
                        assert!(!prompt.contains("private log"));
                    }
                    prompts += 1;
                    if matches!(case, Scenario::Denied) {
                        let ask = json!({"jsonrpc":"2.0","method":"session/request_permission","id":74,
                          "params":{"sessionId":"worker-A","toolCall":{"toolCallId":"1"},"options":[{"optionId":"yes","name":"Yes","kind":"allow_always"}]}});
                        child
                            .stdout
                            .write_all(format!("{ask}\n").as_bytes())
                            .await
                            .unwrap();
                        let answer: Value =
                            serde_json::from_str(&lines.next_line().await.unwrap().unwrap())
                                .unwrap();
                        assert_eq!(answer["result"]["outcome"]["outcome"], "cancelled");
                        // Never answer session/prompt. The client must close the
                        // connection on its own after sending the denial.
                        while let Some(line) = lines.next_line().await.unwrap() {
                            let message: Value = serde_json::from_str(&line).unwrap();
                            assert_eq!(message["method"], "$/cancel_request");
                        }
                        break;
                    }
                    let stop = if matches!(case, Scenario::Cancelled) {
                        "cancelled"
                    } else {
                        "end_turn"
                    };
                    json!({"stopReason":stop})
                }
                method => panic!("unexpected method {method}"),
            };
            let reply = json!({"jsonrpc":"2.0","id":request["id"],"result":result});
            child
                .stdout
                .write_all(format!("{reply}\n").as_bytes())
                .await
                .unwrap();
        }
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
        worker::drive(&mut run, &spawner, "fix it".into(), "cargo test"),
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
async fn changed_candidate_discards_evidence() {
    let (result, _, prompts) = simulate(Scenario::Changed).await;
    assert!(result.unwrap_err().to_string().contains("changed"));
    assert_eq!(prompts, 1);
}
