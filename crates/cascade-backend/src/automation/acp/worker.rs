//! One ACP v1 session per run, on the built-in ACP the chats use (`cascade_chat::provider::acp::native`): the agent's own CLI
//! headless, in the run's worktree, in its Auto mode. Cascade owns the test loop. Nothing is granted unattended: an agent
//! that asks for a permission or a person's answer ends the run.
use std::{path::PathBuf, sync::Arc, time::Duration};

use agent_client_protocol::v1::schema as acp;
use anyhow::{anyhow, bail, ensure, Context, Result};
use cascade_chat::{
    contracts::{
        base::ThreadId,
        orchestration::RuntimeMode,
        provider::{ProviderSendTurnInput, ProviderSessionStartInput},
        provider_runtime::{ProviderRuntimeEventBody, RuntimeTurnState},
    },
    provider::{
        acp::{
            native::{Message, Session},
            AcpAgent,
        },
        adapter::ProviderAdapter,
        claude::ClaudeAdapter,
        codex::CodexAdapter,
        process::Spawner,
    },
};
use tokio::sync::oneshot;

use super::{check, step, Run};

const DENIED: &str = "Worker requested permission. Request declined. Continue manually in the worktree.";
/// How long the agent's CLI has to take the first prompt.
const STARTUP: Duration = Duration::from_secs(60);

/// What a run prompts: the built-in ACP in the app, a script in tests.
pub(super) trait Endpoint: Send {
    /// The session's ID, kept with the run's checkpoints.
    fn session_id(&self) -> String;
    /// One turn: how it stopped and how many tools it called. A request for a permission or an answer is refused and fails it.
    fn prompt(&mut self, text: String) -> impl std::future::Future<Output = Result<(acp::StopReason, usize)>> + Send;
    /// Ends the agent's CLI.
    fn close(&mut self) -> impl std::future::Future<Output = ()> + Send;
}

/// The built-in ACP session of one run.
pub(super) struct Native {
    session: Session,
    thread: ThreadId,
    started: bool,
}

impl Native {
    pub(super) fn open(agent: AcpAgent, transport: &dyn ProviderAdapter, cwd: &std::path::Path, spawner: Arc<dyn Spawner>) -> Self {
        let thread = ThreadId::new(format!("automation:{}", uuid::Uuid::new_v4()));
        let input = ProviderSessionStartInput {
            thread_id: thread.clone(),
            provider: None,
            lifecycle_generation: None,
            provider_instance_id: None,
            cwd: Some(cwd.to_string_lossy().into_owned()),
            model_selection: None,
            resume_cursor: None,
            fork_source_resume_cursor: None,
            approval_policy: None,
            sandbox_mode: None,
            provider_options: None,
            auto_approve_synara_tools: None,
            agent_gateway: None,
            // Codex writes in the worktree's sandbox and Claude runs on its own classifier; what they still ask about is refused.
            runtime_mode: RuntimeMode::Auto,
        };
        Self { session: Session::open(agent, transport, input, spawner), thread, started: false }
    }
}

impl Endpoint for Native {
    fn session_id(&self) -> String {
        self.session.opened().session_id.0.to_string()
    }

    async fn prompt(&mut self, text: String) -> Result<(acp::StopReason, usize)> {
        let (reply, taken) = oneshot::channel();
        let request = acp::PromptRequest::new(self.session.opened().session_id.clone(), vec![acp::ContentBlock::Text(acp::TextContent::new(text))]);
        let options = ProviderSendTurnInput {
            thread_id: self.thread.clone(),
            input: None,
            attachments: None,
            skills: None,
            mentions: None,
            model_selection: None,
            interaction_mode: None,
        };
        self.session.prompt(request, options, false, reply);
        let mut taken = Some(taken);
        // Only the first prompt waits for the CLI to start.
        let startup = tokio::time::sleep(STARTUP);
        tokio::pin!(startup);
        let mut tools = 0;
        // What the CLI last said went wrong, for a session that then ends (signed out, a thread it could not start).
        let mut error: Option<String> = None;
        let gone = |error: &Option<String>| match error {
            Some(error) => anyhow!("Agent exited before the run finished: {error}"),
            None => anyhow!("Agent exited before the run finished. Check its installation and sign-in."),
        };
        loop {
            // Frames first: an error the CLI told comes before the reply its exit drops.
            tokio::select! {
                biased;
                frame = self.session.next() => {
                    let Some(frame) = frame else { return Err(gone(&error)) };
                    match frame.message() {
                        Message::Update(update) => {
                            if matches!(update.update, acp::SessionUpdate::ToolCall(_)) {
                                tools += 1;
                            }
                        }
                        // A subagent's asking ends the run too.
                        Message::Permission(_) | Message::Question(_) => bail!(DENIED),
                        // A subagent's own turn ending, or failing, is not the run's.
                        _ if frame.is_child() => {}
                        Message::Finished(result) => return Ok((result.stop_reason, tools)),
                        Message::Extension => match frame.into_runtime().body {
                            ProviderRuntimeEventBody::TurnCompleted(end) if end.state == RuntimeTurnState::Failed => {
                                bail!("The agent's turn failed: {}", end.error_message.or(error).unwrap_or_else(|| "no reason given".into()))
                            }
                            ProviderRuntimeEventBody::RuntimeError(payload) => error = Some(payload.message),
                            ProviderRuntimeEventBody::SessionExited(_) => return Err(gone(&error)),
                            _ => {}
                        },
                    }
                }
                answer = async { taken.as_mut().expect("guarded").await }, if taken.is_some() => {
                    taken = None;
                    self.started = true;
                    answer
                        .map_err(|_| gone(&error))?
                        .context("The agent could not process the prompt. Check its installation and sign-in.")?;
                }
                _ = &mut startup, if taken.is_some() && !self.started => bail!("Agent session startup timed out."),
            }
        }
    }

    async fn close(&mut self) {
        let (reply, closed) = oneshot::channel();
        self.session.close(acp::CloseSessionRequest::new(self.session.opened().session_id.clone()), reply);
        let _ = tokio::time::timeout(Duration::from_secs(5), closed).await;
    }
}

pub(super) async fn drive(run: &mut Run<'_>, spawner: Arc<dyn Spawner>, prompt: String, check: &str) -> Result<()> {
    let worker = crate::agents::Agent::of(&run.automation.schedule.cli).context("Unknown worker")?;
    let cwd = worktree(run)?;
    run.checkpoint("", "connecting", 0).await?;
    let (agent, transport): (AcpAgent, Box<dyn ProviderAdapter>) = match worker {
        crate::agents::Agent::Claude => (AcpAgent::Claude, Box::new(ClaudeAdapter::new(std::env::temp_dir()))),
        crate::agents::Agent::Codex => (AcpAgent::Codex, Box::new(CodexAdapter::new())),
    };
    let mut endpoint = Native::open(agent, transport.as_ref(), &cwd, spawner);
    let result = turns(&mut endpoint, run, prompt, check, cwd).await;
    endpoint.close().await;
    result
}

fn worktree(run: &Run<'_>) -> Result<PathBuf> {
    let cwd = PathBuf::from(&run.task.worktree);
    ensure!(
        cwd.is_absolute() && cwd.is_dir() && cwd != std::path::Path::new(&run.task.workspace),
        "Expected a dedicated worktree."
    );
    Ok(cwd)
}

pub(super) async fn turns(endpoint: &mut impl Endpoint, run: &mut Run<'_>, mut prompt: String, command: &str, cwd: PathBuf) -> Result<()> {
    let session = endpoint.session_id();
    const REPAIRS: u32 = 2;
    for turn in 0..=REPAIRS {
        run.checkpoint(&session, "prompt", turn).await?;
        let (stop, tools) = endpoint.prompt(prompt).await?;
        ensure!(stop == acp::StopReason::EndTurn, "Worker stopped with {:?}.", stop);
        let label = if turn == 0 { "Implementation".into() } else { format!("Repair {turn} of {REPAIRS}") };
        run.trace.steps.push(step(
            &format!("turn-{turn}"),
            &label,
            "done",
            format!("{} · {} tool calls", run.automation.schedule.cli, tools),
            vec![],
        ));
        run.checkpoint(&session, "validating", turn).await?;
        let evidence = check::validate(&cwd, command).await?;
        run.trace.steps.push(step(
            &format!("check-{turn}"),
            "Local tests",
            if evidence.passed { "passed" } else { "failed" },
            format!("{} · candidate {}", evidence.summary, &evidence.revision[..12]),
            vec![],
        ));
        if evidence.passed {
            return Ok(());
        }
        ensure!(turn < REPAIRS, "Repair budget exhausted. Review the failed tests.");
        prompt = format!(
            "Local validation failed. {}. Repair the implementation in this same worktree. \
             Preserve the tests and acceptance criteria. Do not publish changes.",
            evidence.summary
        );
    }
    unreachable!()
}
