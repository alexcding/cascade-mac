//! One ACP v1 connection per run. Cascade owns the process group and test loop.
//! No filesystem, terminal, MCP or unattended permission grants on the client.
use std::{
    path::PathBuf,
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    },
    time::Duration,
};

use agent_client_protocol::{
    schema::ProtocolVersion,
    v1::{schema::*, ConnectionTo},
    Agent, ByteStreams, Client,
};
use anyhow::{ensure, Context, Result};
use cascade_chat::provider::process::{SpawnSpec, Spawner};
use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};
use tokio_util::sync::CancellationToken;

use super::{check, step, Run};

#[derive(Default)]
struct Activity {
    denied: CancellationToken,
    tools: AtomicUsize,
}

pub(super) async fn drive(
    run: &mut Run<'_>,
    spawner: &dyn Spawner,
    prompt: String,
    check: &str,
) -> Result<()> {
    let worker = crate::agents::Agent::of(&run.automation.schedule.cli).context("Unknown worker")?;
    let program = worker.acp_program();
    let cwd = PathBuf::from(&run.task.worktree);
    ensure!(
        cwd.is_absolute() && cwd.is_dir() && cwd != std::path::Path::new(&run.task.workspace),
        "Expected a dedicated worktree."
    );
    run.checkpoint("", "connecting", 0).await?;
    let mut child = spawner
        .spawn(&SpawnSpec {
            program: program.into(),
            cwd: Some(cwd.clone()),
            env: worker.acp_env(),
            ..Default::default()
        })
        .with_context(|| format!("Could not start {program}."))?;
    let pipes = ByteStreams::new(child.stdin.compat_write(), child.stdout.compat());
    let activity = Arc::new(Activity::default());
    let tools = activity.clone();
    let permissions = activity.denied.clone();
    let denied = activity.denied.clone();
    let deadline = denied.clone();
    const DENIED: &str =
        "Worker requested permission. Request declined. Continue manually in the worktree.";
    let connection = Client
        .v1()
        .on_receive_notification(
            async move |notification: SessionNotification, _cx| {
                if matches!(notification.update, SessionUpdate::ToolCall(_)) {
                    tools.tools.fetch_add(1, Ordering::Relaxed);
                }
                Ok(())
            },
            agent_client_protocol::on_receive_notification!(),
        )
        .on_receive_request(
            async move |_request: RequestPermissionRequest, responder, _cx| {
                let reply = responder.respond(RequestPermissionResponse::new(
                    RequestPermissionOutcome::Cancelled,
                ));
                permissions.cancel();
                reply
            },
            agent_client_protocol::on_receive_request!(),
        )
        .connect_with(pipes, async move |cx: ConnectionTo<Agent>| {
            // Returning Ok from the SDK callback drains the queued denial to
            // stdin. Drop the prompt immediately, even if the agent ignores it.
            Ok(tokio::select! {
                biased;
                _ = activity.denied.cancelled() => Err(anyhow::anyhow!(DENIED)),
                result = turns(cx, run, activity.clone(), prompt, check, cwd) => result,
            })
        });
    // Drain stderr even for verbose agents. Dropping the process guard on
    // cancellation or a deadline also terminates any remaining tool children.
    let drain = async {
        if let Some(mut stderr) = child.stderr {
            let _ = tokio::io::copy(&mut stderr, &mut tokio::io::sink()).await;
        }
        std::future::pending::<()>().await
    };
    let result = tokio::select! {
        result = connection => result.context("Lost the connection to the agent. Inspect the worktree before retrying.").and_then(|r| r),
        _ = drain => unreachable!(),
        _ = child.exited => Err(anyhow::anyhow!("Agent exited before the run finished.")),
        // Bound the SDK drain if the worker has stopped reading its input.
        _ = async { deadline.cancelled().await; tokio::time::sleep(Duration::from_millis(250)).await } =>
            Err(anyhow::anyhow!(DENIED)),
    };
    (child.terminate)();
    ensure!(!denied.is_cancelled(), DENIED);
    result
}

async fn turns(
    cx: ConnectionTo<Agent>,
    run: &mut Run<'_>,
    activity: Arc<Activity>,
    mut prompt: String,
    command: &str,
    cwd: PathBuf,
) -> Result<()> {
    let session = tokio::time::timeout(Duration::from_secs(60), async {
        let init = cx
            .send_request(
                InitializeRequest::new(ProtocolVersion::V1)
                    .client_info(Implementation::new("Cascade", env!("CARGO_PKG_VERSION"))),
            )
            .block_task()
            .await
            .context("Could not initialize the agent.")?;
        ensure!(
            init.protocol_version == ProtocolVersion::V1,
            "Incompatible agent adapter. Check the installed version."
        );
        let new = cx
            .send_request(NewSessionRequest::new(cwd.clone()))
            .block_task()
            .await
            .context("Cannot create an agent session. Check adapter installation and sign-in.")?;
        ensure!(
            !new.session_id.0.is_empty(),
            "The agent returned an empty session ID."
        );
        Ok::<_, anyhow::Error>(new.session_id)
    })
    .await
    .context("Agent session startup timed out.")??;
    const REPAIRS: u32 = 2;
    for turn in 0..=REPAIRS {
        run.checkpoint(&session.0, "prompt", turn).await?;
        let request = PromptRequest::new(
            session.clone(),
            vec![ContentBlock::Text(TextContent::new(prompt))],
        );
        let response =
            cx.send_request(request).block_task().await.context(
                "The agent could not process the prompt. Check the adapter and sign-in.",
            )?;
        ensure!(
            response.stop_reason == StopReason::EndTurn,
            "Worker stopped with {:?}.",
            response.stop_reason
        );
        let label = if turn == 0 {
            "Implementation".into()
        } else {
            format!("Repair {turn} of {REPAIRS}")
        };
        run.trace.steps.push(step(
            &format!("turn-{turn}"),
            &label,
            "done",
            format!(
                "{} · {} tool calls",
                run.automation.schedule.cli,
                activity.tools.swap(0, Ordering::Relaxed)
            ),
            vec![],
        ));
        run.checkpoint(&session.0, "validating", turn).await?;
        let evidence = check::validate(&cwd, command).await?;
        run.trace.steps.push(step(
            &format!("check-{turn}"),
            "Local tests",
            if evidence.passed { "passed" } else { "failed" },
            format!(
                "{} · candidate {}",
                evidence.summary,
                &evidence.revision[..12]
            ),
            vec![],
        ));
        if evidence.passed {
            return Ok(());
        }
        ensure!(
            turn < REPAIRS,
            "Repair budget exhausted. Review the failed tests."
        );
        prompt = format!(
            "Local validation failed. {}. Repair the implementation in this same worktree. \
             Preserve the tests and acceptance criteria. Do not publish changes.",
            evidence.summary
        );
    }
    unreachable!()
}
