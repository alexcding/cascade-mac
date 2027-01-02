//! ACP is a worker for scheduled automations only. A slot owns one isolated task,
//! one ACP conversation and at most two repairs. There is no terminal launch.
mod check;
mod worker;

use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

use anyhow::{ensure, Context, Result};
use rusqlite::params;
use tokio::sync::broadcast;

use super::{
    model::{Automation, Trace},
    runner,
    schedule::{self, step},
    store,
};
use crate::{agents::Agent, cli, domain::now, AppState, Database, Event, Project, Session};

/// A stop names the exact run, so a delayed click cannot stop the next one.
/// The durable claim still owns exclusion across automations in a project.
#[derive(Default)]
pub(crate) struct WorkerStops(Mutex<HashMap<(String, String), CancellationToken>>);

/// Owned by the run, including while its initial database requests are
/// pending. Dropping the request before spawn or any early return cleans up.
struct Registration {
    registry: Arc<WorkerStops>,
    key: (String, String),
    stop: CancellationToken,
}

impl Drop for Registration {
    fn drop(&mut self) {
        self.registry.0.lock().unwrap().remove(&self.key);
    }
}

impl WorkerStops {
    fn register(self: &Arc<Self>, id: &str, event_key: &str) -> Option<Registration> {
        let key = (id.to_owned(), event_key.to_owned());
        let mut stops = self.0.lock().unwrap();
        if stops.contains_key(&key) {
            return None;
        }
        let stop = CancellationToken::new();
        stops.insert(key.clone(), stop.clone());
        Some(Registration {
            registry: self.clone(),
            key,
            stop,
        })
    }

    // Signal at the settings write. A later resume cannot undo a pause,
    // even if both arrive while the precheck is waiting on a child.
    pub(crate) fn cancel_matching(&self, id: Option<&str>) {
        let stops: Vec<_> = self
            .0
            .lock()
            .unwrap()
            .iter()
            .filter(|((job, _), _)| id.is_none_or(|id| job == id))
            .map(|(_, token)| token.clone())
            .collect();
        for stop in stops {
            stop.cancel();
        }
    }

    pub(crate) fn cancel(&self, id: String, key: String) -> bool {
        let stop = self.0.lock().unwrap().get(&(id, key)).cloned();
        if let Some(stop) = stop {
            stop.cancel();
            return true;
        }
        false
    }
}

/// Run Now returns after recording the intent. A disconnected caller must not
/// cancel a running worker or leave a half-created worktree.
pub(super) async fn start(
    app: &AppState,
    automation: &Automation,
    key: &str,
    origin: &str,
) -> Trace {
    let registration = app.worker_stops.register(&automation.id, key);
    let mut trace = schedule::initial_trace(app, automation, key, origin).await;
    let Some(registration) = registration else {
        trace.status = "error".into();
        trace.steps.push(step(
            "acp",
            "Project run",
            "error",
            "This run is already starting.",
            vec![],
        ));
        return trace;
    };
    let (app, automation) = (app.clone(), automation.clone());
    let mut initial = trace.clone();
    let (send, receive) = tokio::sync::oneshot::channel();
    cli::spawn_inherited(async move {
        let prepare = async {
            schedule::validate(&mut automation.schedule.clone()).map_err(anyhow::Error::msg)?;
            let agent = Agent::of(&automation.schedule.cli).context("Unknown automation agent")?;
            let program = agent.profile().command;
            ensure!(
                cli::find(program).is_some(),
                "Install {program} on your login PATH to run this automation."
            );
            ensure!(!super::paused(&app).await, "Automations are paused.");
            ensure!(
                claim(&app.db, &automation, &trace.event_key).await?,
                "This project already has an active run."
            );
            Ok::<_, anyhow::Error>(())
        };
        if let Err(error) = prepare.await {
            trace.status = "error".into();
            trace.steps.push(step(
                "acp",
                "Project run",
                "error",
                error.to_string(),
                vec![],
            ));
            let _ = send.send(runner::finish(&app, &automation, trace).await);
            return;
        }
        if store::record_run(&app.db, &trace).await.is_err() {
            trace.status = "error".into();
            trace.steps.push(step(
                "acp",
                "Project run",
                "error",
                "Could not record the run.",
                vec![],
            ));
            let _ = release(&app.db, &trace).await;
            let _ = send.send(trace);
            return;
        }
        let _ = send.send(trace.clone());
        changed(&app, &trace);
        let mut launch = None;
        let status = schedule::run_steps(
            &app,
            &automation,
            &mut trace,
            &mut launch,
            &registration.stop,
        )
        .await;
        drop(registration);
        debug_assert!(launch.is_none());
        trace.status = status.into();
        trace.finished_at = now();
        if let Err(error) = update(&app.db, &trace).await {
            tracing::warn!(%error, "could not settle ACP trace");
        }
        if let Err(error) = release(&app.db, &trace).await {
            tracing::warn!(%error, "could not release ACP slot");
        }
        runner::report(&app, &automation, &trace).await;
    });
    receive.await.unwrap_or_else(|_| {
        initial.status = "error".into();
        initial.steps.push(step(
            "acp",
            "Project run",
            "error",
            "Worker stopped unexpectedly.",
            vec![],
        ));
        initial
    })
}

fn changed(app: &AppState, trace: &Trace) {
    app.publish(Event::Automations {
        scope: Some("runs"),
        id: Some(trace.automation_id.clone()),
    });
}

async fn claim(db: &Database, automation: &Automation, key: &str) -> rusqlite::Result<bool> {
    let (project, id, key) = (
        automation.schedule.project.clone(),
        automation.id.clone(),
        key.to_owned(),
    );
    db.durable
        .call(move |conn| {
            Ok(conn.execute(
                "INSERT INTO automation_acp(project_id, automation_id, event_key, stage, active)
             VALUES (?1,?2,?3,'preparing',1) ON CONFLICT(project_id) DO UPDATE SET
             automation_id=?2,event_key=?3,stage='preparing',active=1,task_id='',session_id='',turn=0
             WHERE active=0 AND (automation_id!=?2 OR event_key!=?3)",
                params![project, id, key],
            )? == 1)
        })
        .await
}

async fn release(db: &Database, trace: &Trace) -> rusqlite::Result<()> {
    let (id, key, status) = (
        trace.automation_id.clone(),
        trace.event_key.clone(),
        trace.status.clone(),
    );
    db.durable
        .call(move |conn| {
            conn.execute(
                "UPDATE automation_acp SET active=0,stage=?3 WHERE automation_id=?1 AND event_key=?2",
                params![id, key, status],
            )?;
            Ok(())
        })
        .await
}

/// Logs are a presentation copy. Losing one must never authorize another turn.
async fn update(db: &Database, trace: &Trace) -> Result<()> {
    let json = serde_json::to_string(trace)?;
    let trace = trace.clone();
    let rows = db
        .logs
        .call(move |conn| {
            conn.execute(
                "UPDATE automation_runs SET trace=?1,status=?2,finished_at=?3
            WHERE automation_id=?4 AND event_key=?5 AND status='running'",
                params![
                    json,
                    trace.status,
                    trace.finished_at,
                    trace.automation_id,
                    trace.event_key
                ],
            )
        })
        .await?;
    ensure!(rows == 1, "Could not find the active run in history.");
    Ok(())
}

pub(super) async fn recover(db: &Database) {
    // The provider may have applied the last edit. Never replay a prompt on startup.
    let _ = db
        .durable
        .call(|conn| {
            conn.execute(
                "UPDATE automation_acp SET active=0,stage='interrupted' WHERE active=1",
                [],
            )
        })
        .await;
    let _ = db
        .logs
        .call(|conn| {
            conn.execute(
                "UPDATE automation_runs SET status='error', finished_at=?1,
         trace=json_set(trace,'$.status','error','$.finishedAt',?1,'$.steps[#]',json(?2)) WHERE status='running'",
                params![
                    now(),
                    serde_json::to_string(&step(
                        "interrupted",
                        "Project run",
                        "error",
                        "Cascade closed during the run. Inspect the worktree before starting another run.",
                        vec![]
                    ))
                    .unwrap()
                ],
            )
        })
        .await;
}

struct Run<'a> {
    app: &'a AppState,
    automation: &'a Automation,
    task: &'a Session,
    project: &'a Project,
    trace: &'a mut Trace,
}

impl Run<'_> {
    async fn checkpoint(&mut self, session: &str, stage: &'static str, turn: u32) -> Result<()> {
        let (id, key, task, session) = (
            self.automation.id.clone(),
            self.trace.event_key.clone(),
            self.task.id.clone(),
            session.to_owned(),
        );
        let changed_rows = self
            .app
            .db
            .durable
            .call(move |conn| {
                conn.execute(
                    "UPDATE automation_acp SET task_id=?1,session_id=?2,stage=?3,turn=?4
             WHERE automation_id=?5 AND event_key=?6 AND active=1",
                    params![task, session, stage, turn, id, key],
                )
            })
            .await?;
        ensure!(changed_rows == 1, "Lost the project run reservation.");
        update(&self.app.db, self.trace).await?;
        // Last check before setup, adapter launch, each prompt and validation.
        let current = self
            .app
            .db
            .project(&self.project.id)
            .await?
            .context("Project removed during the run.")?;
        ensure!(
            self.task.workspace == self.project.workspace
                && crate::worktrees::same_setup(self.project, &current),
            "Project workspace or worktree settings changed. Inspect the worktree before retrying."
        );
        changed(self.app, self.trace);
        Ok(())
    }
}

async fn stopped(app: &AppState, automation: &Automation, task: &Session, project: &Project) {
    let mut events = app.events.subscribe();
    loop {
        if app
            .db
            .project(&project.id)
            .await
            .ok()
            .flatten()
            .is_none_or(|current| !crate::worktrees::same_setup(project, &current))
            || super::paused(app).await
            || store::get(&app.db, &automation.id)
                .await
                .ok()
                .flatten()
                .as_ref()
                != Some(automation)
            || app
                .db
                .task(&task.id)
                .await
                .ok()
                .flatten()
                .is_none_or(|t| t.worktree != task.worktree)
        {
            return;
        }
        loop {
            match events.recv().await {
                Ok(event)
                    if event["type"] == "sync"
                        && event["scope"].is_null()
                        && event["projectId"] == project.id =>
                {
                    break
                }
                Ok(event)
                    if event["type"] == "tasks"
                        || (event["type"] == "automations" && event["scope"] != "runs") =>
                {
                    break
                }
                Err(broadcast::error::RecvError::Lagged(_)) => break,
                Err(broadcast::error::RecvError::Closed) => return,
                _ => {}
            }
        }
    }
}

pub(super) async fn execute(
    app: &AppState,
    automation: &Automation,
    task: &Session,
    project: &Project,
    prompt: String,
    check: &str,
    trace: &mut Trace,
) -> &'static str {
    trace
        .steps
        .push(step("session", "Worktree", "done", &task.branch, vec![]));
    let mut run = Run {
        app,
        automation,
        task,
        project,
        trace,
    };
    let result = tokio::select! {
        biased;
        _ = stopped(app, automation, task, project) => Err(anyhow::anyhow!("Automation paused or the automation, task or project settings changed. Inspect the worktree.")),
        _ = tokio::time::sleep(Duration::from_secs(45 * 60)) => Err(anyhow::anyhow!("Project run exceeded 45 minutes.")),
        result = async {
            let setup = &project.worktree_setup;
            if !setup.trim().is_empty() {
                run.checkpoint("", "setup", 0).await?;
                crate::worktrees::run_setup(app, &task.workspace, &task.worktree, &task.branch, setup)
                    .await
                    .context("Worktree setup failed. See Activity for details.")?;
            }
            worker::drive(&mut run, std::sync::Arc::new(crate::chat::CliSpawner), prompt, check).await
        } => result,
    };
    match result {
        Ok(()) => "completed",
        Err(error) => {
            trace.steps.push(step(
                "acp",
                "Project run",
                "error",
                error.to_string(),
                vec![],
            ));
            "error"
        }
    }
}

#[cfg(test)]
mod tests;
