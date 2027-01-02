//! What the engine does when a thread takes an event: ported from Synara
//! `apps/server/src/orchestration/Layers/ProviderCommandReactor.ts` (`processDomainEvent` and the
//! handlers it calls), the session decisions of `provider/Layers/ProviderService.ts`, and the
//! capture, diff and revert of `orchestration/Layers/CheckpointReactor.ts`.
//!
//! Synara's reactor is a subscriber with durable delivery, leases and an interaction-claim table;
//! here it runs inside the engine's one task, so those collapse into plain state on the thread's
//! [`Entry`]. Provider calls and git run in tasks of their own and answer through
//! [`Internal`] messages. Not ported: goals, sidechats, handoffs (but for the handoff-context
//! bootstrap a chat started with a session's knowledge sends), the Claude cache, computer
//! control, messaging a running subagent (`steerSubagent`), the conversation-context title
//! regeneration (`regenerateThreadTitle`), worktree branch renames, background-task stop and
//! backgrounding (no adapter supports them yet), and one-turn file undo.

use std::{path::PathBuf, time::Duration};

use serde_json::{json, Value};

use crate::{
    checkpointing::store::{
        CheckpointStore, checkpoint_ref_for_message_start, checkpoint_ref_for_thread_turn, checkpoint_ref_for_thread_turn_in_managed_family,
        checkpoint_ref_for_turn_start, checkpoint_ref_for_turn_start_in_managed_family, is_managed_checkpoint_ref,
        is_managed_checkpoint_ref_for_thread, revert_rescue_checkpoint_ref,
    },
    contracts::{
        base::{now_iso, CheckpointRef, CommandId, EventId, IsoDateTime, ProviderDriverKind, ThreadId, TurnId},
        orchestration::*,
        provider::ProviderSessionStartInput,
        provider_runtime::{ProviderRuntimeEvent, ProviderRuntimeEventBody, RuntimeTurnState},
    },
    persistence::store::ProviderSessionRecord,
    provider::{acp::commands as bridge, adapter::ProviderSessionHandle, claude::adapter::is_claude_native_slash_command},
    text_generation::{
        is_generic_chat_thread_title, is_usable_generated_thread_title,
        sanitize_generated_thread_title, title_words, truncate_chat_thread_title, ThreadTitleGenerationInput,
        GENERIC_CHAT_THREAD_TITLE, MAX_CHAT_THREAD_TITLE_WORDS,
    },
};

use super::{
    activity_projection::{runtime_turn_state, sanitize_user_facing_error_message},
    ingestion::resolve_subagent_provider_thread_id,
    decider::{collect_tail_turn_ids, model_selection_provider, CHECKPOINT_REVERT_FAILED_ACTIVITY_KIND},
    engine::{
        is_inside_git_work_tree, resolve_cwd, send_turn_input, server_command_id, Actor, CallOutcome,
        CapturedCheckpoint, Ctx, EditRestore, HistoryLoss, Internal, InterruptFailure, LiveSession, PendingEdit, Reservation, RevertOutcome, TurnTakeBack,
    },
    handoff::{build_prior_transcript_bootstrap, has_prior_transcript, TranscriptBootstrap},
    ingestion::parse_checkpoint_files_from_unified_diff,
};

/// Synara `PROVIDER_HANDOFF_ACTIVITY_KIND` (PCR:393): the divider a handoff shows.
const PROVIDER_HANDOFF_ACTIVITY_KIND: &str = "provider.handoff";

/// Synara `PROVIDER_CONTEXT_LIFECYCLE_ACTIVITY_KIND`: the row that says the agent's conversation
/// was lost and what it was told instead.
const PROVIDER_CONTEXT_LIFECYCLE_ACTIVITY_KIND: &str = "provider.context.changed";
const HANDOFF_CONTEXT: &str = "handoff_context";
const THREAD_CONTEXT: &str = "thread_context";

/// Synara `wrapProviderContext` (PCR:630), wrapping the latest user message.
fn wrap_provider_context(tag: &str, context: &str, message: &str) -> String {
    format!("<{tag}>\n{context}\n</{tag}>\n\n<latest_user_message>\n{message}\n</latest_user_message>")
}

/// Synara `availableProviderContextChars`: what `PROVIDER_SEND_TURN_MAX_INPUT_CHARS` leaves a
/// context sent with `message`.
fn available_provider_context_chars(tag: &str, message: &str) -> usize {
    PROVIDER_SEND_TURN_MAX_INPUT_CHARS.saturating_sub(wrap_provider_context(tag, "", message).chars().count())
}

/// `message` with a handed-off conversation's context, cut to what fits; alone when nothing does.
fn with_handoff_context(context: &str, message: &str) -> String {
    let available = available_provider_context_chars(HANDOFF_CONTEXT, message);
    if available == 0 {
        return message.to_owned();
    }
    wrap_provider_context(HANDOFF_CONTEXT, &context.chars().take(available).collect::<String>(), message)
}

/// Synara `recapTailPreview`: the end of the recap, for the row's details.
fn recap_tail_preview(recap: &str) -> String {
    const MAX_CHARS: usize = 600;
    let recap = recap.trim();
    let length = recap.chars().count();
    if length <= MAX_CHARS {
        return recap.to_owned();
    }
    let tail: String = recap.chars().skip(length - (MAX_CHARS - 1)).collect();
    format!("…{}", tail.trim_start())
}

/// Synara `providerContextLifecycleSummary`, for a recap sent because the history was lost. Cascade: a fork with no conversation
/// of its source to fork (one that goes on with another agent, which is how a chat changes agent) lost nothing, and says so.
fn context_lifecycle_summary(recap: &TranscriptBootstrap, reason: HistoryLoss) -> String {
    let count = |n: usize, what: &str| (n > 0).then(|| format!("{n} {} {what}", if n == 1 { "message" } else { "messages" }));
    let left_out: Vec<String> =
        [count(recap.omitted_messages, "omitted"), count(recap.shortened_messages, "shortened")].into_iter().flatten().collect();
    let summary = match reason {
        HistoryLoss::FreshSession => "The model was told this chat's earlier messages, as a summary.",
        _ => "The session's history was lost, so the model continues from a summary.",
    };
    match left_out.is_empty() {
        true => summary.to_owned(),
        false => format!("Summary: {}. {summary}", left_out.join("; ")),
    }
}

/// How a provider is named in a timeline line.
fn provider_display_name(provider: ProviderKind) -> &'static str {
    match provider {
        ProviderKind::ClaudeAgent => "Claude",
        ProviderKind::Codex => "Codex",
        other => other.as_str(),
    }
}

/// Synara `PROVIDER_COMMAND_INTERRUPT_TIMEOUT`
const PROVIDER_COMMAND_INTERRUPT_TIMEOUT: Duration = Duration::from_secs(10);
/// Synara `PROVIDER_COMMAND_STOP_TIMEOUT`
const PROVIDER_COMMAND_STOP_TIMEOUT: Duration = Duration::from_secs(15);

/// What a turn asks of the session it runs in (Synara `ensureSessionForThread` options).
#[derive(Default)]
struct EnsureOptions {
    model_selection: Option<ModelSelection>,
    provider_options: Option<ProviderStartOptions>,
    runtime_mode: Option<RuntimeMode>,
}

/// Why a session could not be had. `reconfigure` is Synara's `session/reconfigure` validation
/// error: the thread's session is not put in error for it.
struct EnsureError {
    detail: String,
    reconfigure: bool,
}

impl EnsureError {
    fn new(detail: impl Into<String>) -> Self {
        Self { detail: detail.into(), reconfigure: false }
    }
}

struct EnsuredSession {
    handle: ProviderSessionHandle,
    generation: String,
    cwd: String,
    model_selection: ModelSelection,
}

impl Actor {
    /// Synara `processDomainEvent` (PCR:6673): the reaction to one event of `ctx`'s thread.
    pub(super) fn react(&mut self, ctx: &mut Ctx, event: &OrchestrationEvent) {
        use OrchestrationEventBody as E;
        match &event.body {
            E::ThreadDeleted(_) => {
                if let Some(gateway) = &self.agent_gateway {
                    gateway.release(&ctx.thread_id);
                }
                self.on_thread_deleted(ctx)
            }
            E::ThreadArchived(payload) => {
                let at = payload.archived_at.clone().or_else(|| payload.updated_at.clone()).unwrap_or_else(|| event.occurred_at.clone());
                self.process_session_stop(ctx, &at, None);
            }
            E::ThreadMetaUpdated(payload) => {
                // A title set after a generation started wins over the generated one.
                if payload.title.is_some() {
                    if let Some(entry) = self.entry_mut(&ctx.thread_id) {
                        entry.title_generation = None;
                    }
                }
                if let Some(selection) = &payload.model_selection {
                    self.reconcile_idle_session(ctx, EnsureOptions { model_selection: Some(selection.clone()), ..Default::default() });
                }
            }
            // The projection already saves the desired mode (PCR:7176). It is applied when the
            // next turn ensures its session, even on an idle thread: restarting here would show
            // `starting` with no turn and make the composer and finished work look active.
            E::ThreadRuntimeModeSet(_) => {}
            E::ThreadTurnQueued(payload) => {
                if let Some(entry) = self.entry_mut(&ctx.thread_id) {
                    if !entry.queue.iter().any(|p| p.message_id == payload.message_id) {
                        entry.queue.push_back(payload.clone());
                    }
                }
            }
            E::ThreadTurnStartRequested(payload) => self.on_turn_start_requested(ctx, event, payload),
            E::ThreadTurnSteerRequested(steer) => self.steer_queued(ctx, event, &steer.message_id),
            E::ThreadTurnUnqueueRequested(unqueue) => self.unqueue(ctx, unqueue.message_id.as_ref()),
            E::ThreadTurnInterruptRequested(payload) => {
                self.interrupt_provider_turn(ctx, payload.turn_id.clone(), &payload.created_at)
            }
            E::ThreadTaskStopRequested(_) => self.append_provider_failure(
                ctx,
                "provider.task.stop.failed",
                "Provider task stop failed",
                json!({ "detail": "Stopping a background task is not supported by this provider session." }),
                None,
            ),
            E::ThreadTaskBackgroundRequested(_) => self.append_provider_failure(
                ctx,
                "provider.task.background.failed",
                "Provider task background failed",
                json!({ "detail": "Moving a tool call to the background is not supported by this provider session." }),
                None,
            ),
            E::ThreadApprovalResponseRequested(payload) => self.respond_to_interaction(
                ctx,
                event,
                true,
                payload.request_id.as_str(),
                payload.lifecycle_generation.clone(),
                Some(payload.decision),
                None,
            ),
            E::ThreadUserInputResponseRequested(payload) => self.respond_to_interaction(
                ctx,
                event,
                false,
                payload.request_id.as_str(),
                payload.lifecycle_generation.clone(),
                None,
                Some(payload.answers.clone()),
            ),
            E::ThreadCheckpointRevertRequested(payload) => self.on_checkpoint_revert_requested(ctx, payload),
            E::ThreadConversationRollbackRequested(payload) => self.on_conversation_rollback_requested(ctx, payload),
            E::ThreadMessageEditResendRequested(payload) => self.on_message_edit_resend_requested(ctx, payload),
            E::ThreadSessionStopRequested(payload) => self.process_session_stop(ctx, &payload.created_at, None),
            E::ThreadSessionSet(_) => self.bind_message_of_silent_turn(ctx),
            _ => {}
        }
    }

    // --- dispatch helpers (PCR:1474-1664) ---

    /// Synara `appendProviderFailureActivity` (PCR:1474), its `detail` readable (3f55b77ef).
    fn append_provider_failure(&mut self, ctx: &mut Ctx, kind: &str, summary: &str, mut payload: Value, turn_id: Option<TurnId>) {
        if let Some(detail) = payload.get_mut("detail") {
            if let Some(text) = detail.as_str() {
                *detail = Value::String(sanitize_user_facing_error_message(text, summary));
            }
        }
        self.append_activity(ctx, OrchestrationThreadActivityTone::Error, kind, summary, payload, turn_id);
    }

    fn append_activity(
        &mut self,
        ctx: &mut Ctx,
        tone: OrchestrationThreadActivityTone,
        kind: &str,
        summary: &str,
        payload: Value,
        turn_id: Option<TurnId>,
    ) {
        let now = now_iso();
        self.run_logged(
            ctx,
            InternalThreadCommand::ActivityAppend(ThreadActivityAppendCommand {
                require_unarchived: None,
                command_id: server_command_id(kind),
                thread_id: ctx.thread_id.clone(),
                activity: OrchestrationThreadActivity {
                    id: EventId::new(uuid::Uuid::new_v4().to_string()),
                    tone,
                    kind: kind.to_owned(),
                    summary: summary.to_owned(),
                    payload,
                    turn_id,
                    sequence: None,
                    created_at: now.clone(),
                },
                created_at: now,
            }),
        );
    }

    fn set_session(&mut self, ctx: &mut Ctx, session: OrchestrationSession, tag: &str) {
        let now = now_iso();
        self.run_logged(
            ctx,
            InternalThreadCommand::SessionSet(ThreadSessionSetCommand {
                command_id: server_command_id(tag),
                thread_id: ctx.thread_id.clone(),
                session,
                expected_session_status: None,
                expected_session_updated_at: None,
                created_at: now,
            }),
        );
    }

    /// The thread's session with `change` applied, or a new one for a thread that has none.
    fn session_with(&self, thread_id: &ThreadId, change: impl FnOnce(&mut OrchestrationSession)) -> Option<OrchestrationSession> {
        let thread = self.thread(thread_id)?;
        let mut session = thread.session.clone().unwrap_or_else(|| OrchestrationSession {
            thread_id: thread.id.clone(),
            status: OrchestrationSessionStatus::Idle,
            provider_name: Some(model_selection_provider(&thread.model_selection).as_str().to_owned()),
            provider_instance_id: None,
            runtime_mode: thread.runtime_mode,
            active_turn_id: None,
            last_error: None,
            last_activity_at: None,
            last_progress_at: None,
            updated_at: now_iso(),
        });
        change(&mut session);
        Some(session)
    }

    /// Synara `setThreadSessionError` (PCR:1549)
    fn set_session_error(&mut self, ctx: &mut Ctx, detail: &str, runtime_mode: Option<RuntimeMode>) {
        // A failed rebind can leave the previous process alive: report its actual permissions
        // while the thread keeps the requested mode (PCR:1643).
        let runtime_mode = self.live_session(&ctx.thread_id).map(|live| live.runtime_mode).or(runtime_mode);
        let now = now_iso();
        let Some(session) = self.session_with(&ctx.thread_id, |session| {
            session.status = OrchestrationSessionStatus::Error;
            session.active_turn_id = None;
            session.last_error = Some(detail.to_owned());
            if let Some(mode) = runtime_mode {
                session.runtime_mode = mode;
            }
            session.updated_at = now;
        }) else {
            return;
        };
        self.set_session(ctx, session, "thread-session-error");
    }

    /// Synara `settleInterruptedProviderTurn` (PCR:1636)
    fn settle_interrupted_turn(&mut self, ctx: &mut Ctx, at: &IsoDateTime) {
        let Some(thread) = self.thread(&ctx.thread_id) else { return };
        let Some(session) = thread.session.clone() else { return };
        let latest_running = thread.latest_turn.as_ref().is_some_and(|t| t.state == OrchestrationLatestTurnState::Running);
        if session.active_turn_id.is_none() && !latest_running {
            return;
        }
        let status = match session.status {
            OrchestrationSessionStatus::Stopped | OrchestrationSessionStatus::Error => session.status,
            _ => OrchestrationSessionStatus::Interrupted,
        };
        self.set_session(
            ctx,
            OrchestrationSession { status, active_turn_id: None, updated_at: at.clone(), ..session },
            "thread-session-interrupted",
        );
    }

    fn set_record(&mut self, ctx: &mut Ctx, provider: ProviderKind, cursor: Value) {
        ctx.record = Some(Some(ProviderSessionRecord {
            thread_id: ctx.thread_id.clone(),
            provider: provider.as_str().to_owned(),
            resume_cursor: Some(cursor),
        }));
    }

    /// The resume cursor as this unit of work leaves it.
    fn current_record(&self, ctx: &Ctx) -> Option<ProviderSessionRecord> {
        match &ctx.record {
            Some(record) => record.clone(),
            None => self.entries.get(&ctx.thread_id).and_then(|e| e.record.clone()),
        }
    }

    /// `interrupt` is reported with the stop's failure, and dropped once the session stopped.
    pub(super) fn stop_in_background(&self, thread_id: &ThreadId, handle: ProviderSessionHandle, report: bool, interrupt: Option<InterruptFailure>) {
        let internal = self.internal.clone();
        let thread_id = thread_id.clone();
        tokio::spawn(async move {
            let detail = match tokio::time::timeout(PROVIDER_COMMAND_STOP_TIMEOUT, handle.stop()).await {
                Ok(Ok(())) => return,
                Ok(Err(error)) => format!("{error:#}"),
                Err(_) => format!(
                    "The provider session did not stop within {}ms.",
                    PROVIDER_COMMAND_STOP_TIMEOUT.as_millis()
                ),
            };
            if report {
                let _ = internal.send(Internal::StopFailed { thread_id, detail, interrupt });
            }
        });
    }

    /// Synara `clearSessionResumeCursor` (PS:4560): stop the CLI and forget its conversation, so
    /// the next turn starts a fresh one. Also how a rollback reaches a provider here: Claude's
    /// rollback is this in Synara, and the session handle has no native Codex rollback.
    fn reset_provider_conversation(&mut self, ctx: &mut Ctx) {
        if let Some(handle) = self.take_provider_conversation(ctx) {
            self.stop_in_background(&ctx.thread_id, handle, false, None);
        }
    }

    /// [`Self::reset_provider_conversation`] that hands the caller the session to stop, so it can
    /// wait for the CLI to be gone before it touches the workspace.
    fn take_provider_conversation(&mut self, ctx: &mut Ctx) -> Option<ProviderSessionHandle> {
        let handle = self.sessions.remove(&ctx.thread_id).map(|live| live.handle);
        if self.current_record(ctx).is_some() {
            ctx.record = Some(None);
        }
        // The knowledge went with the conversation: unless a turn has completed, it is taken again.
        if let Some(entry) = self.entry_mut(&ctx.thread_id) {
            entry.knowledge_applied = false;
            // An edit sends the same message again: it is the next turn's, not the one that went.
            entry.turn_message = None;
        }
        handle
    }

    // --- sessions (PCR:1934-2581, PS:2766-3258) ---

    /// Synara `ensureSessionForThread`: the live session when it still fits the turn, else a new
    /// one (resuming the stored conversation when only the workspace changed or nothing did).
    fn ensure_session(&mut self, ctx: &mut Ctx, options: EnsureOptions) -> Result<EnsuredSession, EnsureError> {
        let thread_id = ctx.thread_id.clone();
        let Some(thread) = self.thread(&thread_id).cloned() else {
            return Err(EnsureError::new(format!("Thread '{thread_id}' was not found in projection state.")));
        };
        let desired_runtime_mode = options.runtime_mode.unwrap_or(thread.runtime_mode);
        let live = self.live_session(&thread_id).filter(|_| {
            thread.session.as_ref().is_some_and(|s| s.status != OrchestrationSessionStatus::Stopped)
        });
        let bound_provider = live.map(|l| l.provider).or_else(|| {
            let established = thread.latest_turn.is_some()
                || thread.session.as_ref().is_some_and(|s| s.status == OrchestrationSessionStatus::Ready);
            established.then(|| model_selection_provider(&thread.model_selection))
        });
        let desired_selection = options.model_selection.unwrap_or_else(|| thread.model_selection.clone());
        let desired_provider = model_selection_provider(&desired_selection);
        if let Some(bound) = bound_provider.filter(|bound| *bound != desired_provider) {
            return Err(EnsureError::new(format!(
                "Thread '{thread_id}' is bound to provider '{}' and cannot switch to '{}'.",
                bound.as_str(),
                desired_provider.as_str()
            )));
        }
        let Some(adapter) = self.adapters.get(&desired_provider).cloned() else {
            return Err(EnsureError::new(format!("Unknown provider instance '{}'.", desired_provider.as_str())));
        };
        let cwd = resolve_cwd(&thread).map_err(EnsureError::new)?;
        let provider_options = options.provider_options.or_else(|| live.and_then(|l| l.provider_options.clone()));

        // Synara forks only a thread with no provider binding of its own (PS:3316): here, no
        // resume cursor yet (Codex has one once `thread/fork` answers, Claude once a turn is sent),
        // and none ever: a fork whose record a revert, an edit, a rollback or a stale resume
        // cleared starts a conversation of its own, not the source's again.
        // Cascade: a chat whose knowledge no conversation of it carries yet (none has started a
        // turn with it, or that one was reset before a turn completed) takes it again: a new
        // conversation forked from the knowledge's, not the one it has.
        let knowledge_pending = self.knowledge_pending(&thread_id);
        let has_own_conversation = !knowledge_pending
            && (self.current_record(ctx).is_some() || self.entries.get(&thread_id).is_some_and(|entry| entry.fork_bound));
        let mut resume_cursor = self
            .current_record(ctx)
            .filter(|_| !knowledge_pending)
            .filter(|record| record.provider == desired_provider.as_str())
            .and_then(|record| record.resume_cursor);
        if let Some(live) = live {
            let runtime_changed = live.runtime_mode != desired_runtime_mode;
            let provider_changed = live.provider != desired_provider;
            let workspace_changed = live.cwd != cwd;
            let options_changed = live.provider_options != provider_options;
            let profile_changed = claude_selection_requires_restart(&live.model_selection, &desired_selection);
            if !(runtime_changed || provider_changed || workspace_changed || options_changed || profile_changed) {
                // Both providers switch models in session: the next turn carries the model.
                let live = self.sessions.get_mut(&thread_id).expect("checked live");
                live.model_selection = desired_selection.clone();
                return Ok(EnsuredSession {
                    handle: live.handle.clone(),
                    generation: live.generation.clone(),
                    cwd: live.cwd.clone(),
                    model_selection: desired_selection,
                });
            }
            if live.provider == ProviderKind::ClaudeAgent && thread.session.as_ref().is_some_and(|s| s.active_turn_id.is_some()) {
                return Err(EnsureError {
                    detail: "Wait for Claude's active turn to finish before changing session settings.".into(),
                    reconfigure: true,
                });
            }
            // Synara's reactor drops the cursor for any of these, and its ProviderService then
            // takes the stored one again when the launch may continue it (PS:3430): only another
            // provider, or another home, account or environment, starts a new conversation.
            if provider_changed || continues_elsewhere(live.provider_options.as_ref(), provider_options.as_ref()) {
                resume_cursor = None;
            }
            let old = self.sessions.remove(&thread_id).expect("checked live");
            self.stop_in_background(&thread_id, old.handle, false, None);
        }

        // A session the thread no longer shows as running (stopped, or its CLI gone) is ended
        // before its replacement starts.
        if let Some(old) = self.sessions.remove(&thread_id) {
            self.stop_in_background(&thread_id, old.handle, false, None);
        }
        // Synara d131c6ca6: a conversation whose transcript is gone cannot be resumed, and the CLI
        // says so only once the turn has been sent. A new one is started and told of the chat.
        let had_cursor = resume_cursor.is_some();
        let still_there = |cursor: &Value| adapter.has_conversation(cursor, provider_options.as_ref());
        let resume_cursor = resume_cursor.filter(still_there);
        let fork_source_resume_cursor = match has_own_conversation {
            false => self
                .fork_source_resume_cursor(&thread, desired_provider)
                .filter(still_there)
                .or_else(|| self.knowledge_resume_cursor(&thread_id, desired_provider)),
            true => None,
        };
        let lacks_history = match (&resume_cursor, &fork_source_resume_cursor) {
            (None, None) if had_cursor => Some(HistoryLoss::NativeResumeFailed),
            (None, None) if thread.fork_source_thread_id.is_some() && !has_own_conversation => Some(HistoryLoss::FreshSession),
            (None, None) => Some(HistoryLoss::ConversationRebuilt),
            _ => None,
        };
        let generation = uuid::Uuid::new_v4().to_string();
        let input = ProviderSessionStartInput {
            thread_id: thread_id.clone(),
            provider: Some(ProviderDriverKind::from(desired_provider)),
            lifecycle_generation: Some(generation.clone()),
            provider_instance_id: None,
            cwd: Some(cwd.clone()),
            model_selection: Some(desired_selection.clone()),
            resume_cursor,
            fork_source_resume_cursor,
            approval_policy: None,
            sandbox_mode: None,
            provider_options: provider_options.clone(),
            auto_approve_synara_tools: None,
            runtime_mode: desired_runtime_mode,
            agent_gateway: self.agent_gateway.as_ref().and_then(|gateway| gateway.connection(&thread_id, desired_provider)),
        };
        let handle = adapter.start_session(input, self.sink.clone(), self.spawner.clone());
        self.generations.insert(thread_id.clone(), generation.clone());
        self.sessions.insert(
            thread_id.clone(),
            LiveSession {
                handle: handle.clone(),
                generation: generation.clone(),
                provider: desired_provider,
                cwd: cwd.clone(),
                runtime_mode: desired_runtime_mode,
                model_selection: desired_selection.clone(),
                provider_options,
                lacks_history,
            },
        );
        // Synara `bindSessionToThread`: a session that is connecting shows as starting.
        let current = thread.session.as_ref().map(|s| s.status);
        if current != Some(OrchestrationSessionStatus::Starting) {
            let now = now_iso();
            if let Some(session) = self.session_with(&thread_id, |session| {
                session.status = OrchestrationSessionStatus::Starting;
                session.provider_name = Some(desired_provider.as_str().to_owned());
                session.runtime_mode = desired_runtime_mode;
                session.active_turn_id = None;
                session.last_error = None;
                session.updated_at = now;
            }) {
                self.set_session(ctx, session, "thread-session-bind");
            }
        }
        Ok(EnsuredSession { handle, generation, cwd, model_selection: desired_selection })
    }

    /// Synara `ProviderService.forkThread` (PS:3309) and the fork branch of
    /// `ensureSessionForThread` (PCR:2425): the source's conversation to fork the thread's first
    /// session from, when the source has one with the same provider. Claude does not fork a source
    /// whose turn is in flight (ClaudeAdapter.ts:7287); like any thread with no native fork, the
    /// fork then starts a conversation of its own. The engine loads a fork's source with it.
    fn fork_source_resume_cursor(&self, thread: &OrchestrationThread, provider: ProviderKind) -> Option<Value> {
        let source_id = thread.fork_source_thread_id.as_ref()?;
        let source = self.entries.get(source_id)?;
        let cursor = source.record.as_ref().filter(|r| r.provider == provider.as_str())?.resume_cursor.clone()?;
        if provider == ProviderKind::ClaudeAgent {
            let busy = self.live_session(source_id).is_some()
                && source.thread.as_ref().and_then(|t| t.session.as_ref()).is_some_and(|s| s.active_turn_id.is_some());
            if busy {
                tracing::info!(thread = %thread.id, source = %source_id, "chat: the fork's source has a turn in flight; not forked natively");
                return None;
            }
        }
        Some(cursor)
    }

    // --- Cascade: a chat that starts with another conversation's knowledge ---

    /// The chat started knowing another conversation (`ThreadKnowledgeSource`), no turn of it has
    /// completed, and the conversation it has does not carry the knowledge: its next session forks
    /// it, or its next turn recaps it.
    fn knowledge_pending(&self, thread_id: &ThreadId) -> bool {
        self.entries.get(thread_id).is_some_and(|entry| entry.knowledge.is_some() && !entry.fork_bound && !entry.knowledge_applied)
    }

    /// What the chat's session forks when it runs the provider of the conversation it started
    /// knowing (`ThreadKnowledgeSource`): that conversation, natively. Only asked while the
    /// knowledge is pending (`knowledge_pending`).
    fn knowledge_resume_cursor(&self, thread_id: &ThreadId, provider: ProviderKind) -> Option<Value> {
        let source = self.entries.get(thread_id)?.knowledge.as_ref()?;
        (source.provider == provider && !source.conversation_id.trim().is_empty()).then(|| source.resume_cursor())
    }

    /// The recap the chat's turn carries when it runs another provider than the conversation it
    /// started knowing, which it cannot fork: Synara's provider-handoff bootstrap. Only while the
    /// knowledge is pending (`knowledge_pending`).
    fn knowledge_recap(&self, ctx: &Ctx, provider: ProviderKind) -> Option<String> {
        let source = self.entries.get(&ctx.thread_id)?.knowledge.as_ref()?;
        if !self.knowledge_pending(&ctx.thread_id) || source.provider == provider {
            return None;
        }
        source.recap.clone().filter(|recap| !recap.trim().is_empty())
    }

    /// The divider a chat started with another conversation's knowledge shows first: Synara's
    /// `provider.handoff` activity (its `ProviderHandoffDivider`), from the session's agent to the
    /// chat's, with the recap as its transferred context when there is one.
    pub(super) fn append_knowledge_divider(&mut self, ctx: &mut Ctx, source: &ThreadKnowledgeSource) {
        let Some(thread) = self.thread(&ctx.thread_id) else { return };
        let target = serde_json::to_value(&thread.model_selection).unwrap_or(Value::Null);
        let target_provider = model_selection_provider(&thread.model_selection);
        let agent = provider_display_name(source.provider);
        let source_model = source.model.clone().filter(|m| !m.trim().is_empty()).unwrap_or_else(|| "session".to_owned());
        let context_text = match target_provider == source.provider {
            true => Some(format!(
                "{agent}'s conversation in the session ({}) is forked when this chat sends its first message: \
                 its agent starts knowing what the session's agent knew, and the session's messages are not shown here.",
                source.conversation_id
            )),
            false => source.recap.clone().filter(|recap| !recap.trim().is_empty()),
        };
        let payload = json!({
            "sourceProvider": source.provider.as_str(),
            "sourceModel": source_model,
            "targetProvider": target_provider.as_str(),
            "targetModel": target["model"],
            "targetModelSelection": target,
            "contextText": context_text,
            "contextCharacters": context_text.as_ref().map_or(0, |text| text.chars().count()),
            "knowledgeSource": { "conversationId": source.conversation_id },
        });
        self.append_activity(
            ctx,
            OrchestrationThreadActivityTone::Info,
            PROVIDER_HANDOFF_ACTIVITY_KIND,
            &format!("Started with {agent}'s knowledge from the session"),
            payload,
            None,
        );
    }

    /// `thread.meta-updated` with a model (PCR:6744): only an idle live session is reconciled
    /// now; a busy or absent one is at the next turn.
    fn reconcile_idle_session(&mut self, ctx: &mut Ctx, options: EnsureOptions) {
        let Some(thread) = self.thread(&ctx.thread_id) else { return };
        let idle = thread
            .session
            .as_ref()
            .is_some_and(|s| {
                // A session still starting may have a turn's send in flight: restarting it now
                // would lose that turn to a generation whose events are dropped.
                !matches!(s.status, OrchestrationSessionStatus::Stopped | OrchestrationSessionStatus::Starting)
                    && s.active_turn_id.is_none()
            });
        if !idle || self.live_session(&ctx.thread_id).is_none() {
            return;
        }
        match self.ensure_session(ctx, options) {
            Ok(_) => {}
            Err(error) => tracing::warn!(thread = %ctx.thread_id, "chat: could not reconcile the session: {}", error.detail),
        }
    }

    /// Synara `processThreadSessionStop` (PCR:6227): stop the CLI, keep its conversation for the
    /// next turn, and show the session stopped. `interrupt` is a Stop's interrupt failure held
    /// back: reported only when no session is stopped or its stop fails (b1dca5b25).
    fn process_session_stop(&mut self, ctx: &mut Ctx, at: &IsoDateTime, interrupt: Option<InterruptFailure>) {
        self.strand_queue(ctx);
        if let Some(entry) = self.entry_mut(&ctx.thread_id) {
            entry.reservation = None;
            entry.terminal_before_bind.clear();
        }
        let stopped = self
            .thread(&ctx.thread_id)
            .and_then(|t| t.session.as_ref())
            .is_none_or(|s| s.status == OrchestrationSessionStatus::Stopped);
        let mut interrupt = interrupt;
        if let Some(live) = self.sessions.remove(&ctx.thread_id) {
            if !stopped {
                self.stop_in_background(&ctx.thread_id, live.handle, true, interrupt.take());
            }
        }
        if let Some(failure) = interrupt {
            self.append_interrupt_failure(ctx, failure);
        }
        let Some(session) = self.thread(&ctx.thread_id).and_then(|t| t.session.clone()) else { return };
        self.set_session(
            ctx,
            OrchestrationSession {
                status: OrchestrationSessionStatus::Stopped,
                active_turn_id: None,
                updated_at: at.clone(),
                ..session
            },
            "thread-session-stop",
        );
    }

    fn on_thread_deleted(&mut self, ctx: &mut Ctx) {
        if let Some(entry) = self.entry_mut(&ctx.thread_id) {
            entry.queue.clear();
            entry.reservation = None;
        }
        if let Some(live) = self.sessions.remove(&ctx.thread_id) {
            self.stop_in_background(&ctx.thread_id, live.handle, false, None);
        }
        self.generations.remove(&ctx.thread_id);
        // Cascade: its checkpoints go with it, behind the delete and never failing it.
        if let Some(cwd) = self.thread(&ctx.thread_id).and_then(|thread| resolve_cwd(thread).ok()) {
            let checkpoints = self.checkpoints.clone();
            let thread_id = ctx.thread_id.clone();
            tokio::spawn(async move {
                if let Err(error) = checkpoints.delete_thread_checkpoint_refs(std::path::Path::new(&cwd), &thread_id).await {
                    tracing::debug!(thread = %thread_id, "chat: a deleted chat's checkpoints were left: {error:#}");
                }
            });
        }
    }

    // --- turns (PCR:4118-4510, 2756-3766) ---

    /// The provider turn running now: the session is live and the read model has it running.
    fn live_turn(&self, thread_id: &ThreadId) -> Option<TurnId> {
        self.live_session(thread_id)?;
        let session = self.thread(thread_id)?.session.as_ref()?;
        (session.status == OrchestrationSessionStatus::Running).then(|| session.active_turn_id.clone()).flatten()
    }

    /// Synara `processTurnStartRequestedWithoutLease` (PCR:4118)
    fn on_turn_start_requested(&mut self, ctx: &mut Ctx, event: &OrchestrationEvent, payload: &ThreadTurnStartRequestedPayload) {
        // A turn must not start against a workspace an edit is about to restore, nor be stopped
        // by that edit's reset: it starts once the edit is done.
        if let Some(entry) = self.entry_mut(&ctx.thread_id) {
            if entry.edit_in_flight {
                entry.deferred_turn_starts.push((event.clone(), payload.clone()));
                return;
            }
        }
        let Some(thread) = self.thread(&ctx.thread_id).cloned() else { return };
        let Some(message) = thread.messages.iter().find(|m| m.id == payload.message_id).cloned() else {
            self.append_provider_failure(
                ctx,
                "provider.turn.start.failed",
                "Provider turn start failed",
                json!({ "detail": format!("User message '{}' was not found for turn start request.", payload.message_id) }),
                None,
            );
            // A queued message since rolled back holds nothing: the queue moves on.
            if let Some(entry) = self.entry_mut(&ctx.thread_id) {
                if entry.reservation.as_ref().is_some_and(|r| r.message_id == payload.message_id) {
                    entry.reservation = None;
                }
            }
            self.drain_queued_turns(ctx);
            return;
        };
        let live_turn = self.live_turn(&ctx.thread_id);
        let provider = self
            .live_session(&ctx.thread_id)
            .map(|l| l.provider)
            .unwrap_or_else(|| model_selection_provider(&thread.model_selection));
        let steers = self.adapters.get(&provider).is_some_and(|a| a.capabilities().supports_turn_steering);
        // Cascade: a message is sent to steer by default; it waits for the turn at work instead where that turn cannot take it
        // (`steerable`: a command, or settings the turn was not started with).
        let asked_to_steer = payload.dispatch_mode == TurnDispatchMode::Steer;
        let steer = asked_to_steer && self.steerable(&ctx.thread_id, payload, &message);
        let native_steer = steer && steers && live_turn.is_some();
        if asked_to_steer {
            self.run_logged(
                ctx,
                InternalThreadCommand::MessageUserSetTurnBoundary(ThreadMessageUserSetTurnBoundaryCommand {
                    command_id: CommandId::new(format!(
                        "server:message-turn-boundary:{}:{}",
                        event.event_id,
                        if native_steer { "continuation" } else { "new-turn" }
                    )),
                    thread_id: ctx.thread_id.clone(),
                    message_id: payload.message_id.clone(),
                    starts_new_turn: !native_steer,
                    created_at: payload.created_at.clone(),
                }),
            );
        }
        // Cascade: a turn whose send has not come back yet (a CLI still starting, which may take
        // seconds) is as busy as a live one. Without this a second message went out beside it, and
        // the Claude adapter closed the first turn empty to start the second ("auto-close a stale
        // synthetic turn"), so the first message's reply landed on the second.
        let in_flight = self
            .entries
            .get(&ctx.thread_id)
            .and_then(|e| e.reservation.as_ref())
            .is_some_and(|r| r.message_id != payload.message_id);
        if !native_steer && (live_turn.is_some() || in_flight) {
            // Steer by interrupt, then queue: the turn runs when the live one ends, ahead of
            // what was queued before it, since it was sent to go now.
            // In the order sent; only a steer by interrupt (an agent that cannot steer) goes first.
            if let Some(entry) = self.entry_mut(&ctx.thread_id) {
                if steer && live_turn.is_some() {
                    entry.queue.push_front(payload.clone());
                } else {
                    entry.queue.push_back(payload.clone());
                }
            }
            // Cascade: one the decider did not queue (sent while the first turn's send was in flight) is shown waiting too.
            if !thread.queued_message_ids.contains(&payload.message_id) {
                self.mark_queue(ctx, vec![payload.message_id.clone()], QueueMark::Queued);
            }
            if steer && live_turn.is_some() {
                self.interrupt_provider_turn(ctx, live_turn, &payload.created_at);
            }
            return;
        }
        if !native_steer {
            // Held as a queued turn's is, until the turn it starts ends (or fails to start).
            if let Some(entry) = self.entry_mut(&ctx.thread_id) {
                entry.reservation.get_or_insert_with(|| Reservation { message_id: payload.message_id.clone(), turn_id: None });
            }
        }
        self.maybe_rename_thread_for_first_turn(ctx, &message);
        self.dispatch_turn(ctx, payload.clone(), message, native_steer, false);
    }

    /// Cascade: a queued message goes into the turn at work now, as if it had been sent to steer.
    /// One no longer queued (its turn started, or it was taken back) is left as it is. One the thread
    /// still has as queued that this queue lost (the app quit, or its session was stopped, while it
    /// waited) is sent now: into the turn at work, or as a turn of its own.
    fn steer_queued(&mut self, ctx: &mut Ctx, event: &OrchestrationEvent, message_id: &crate::contracts::base::MessageId) {
        // A command waits for the turn at work, where it is: it runs as a turn of its own.
        let command = self.thread(&ctx.thread_id).and_then(|t| t.messages.iter().find(|m| &m.id == message_id)).is_some_and(|m| runs_as_command(&m.text));
        if command && self.live_turn(&ctx.thread_id).is_some() && self.entries.get(&ctx.thread_id).is_some_and(|e| e.queue.iter().any(|p| &p.message_id == message_id)) {
            return;
        }
        let Some(entry) = self.entry_mut(&ctx.thread_id) else { return };
        if let Some(at) = entry.queue.iter().position(|p| &p.message_id == message_id) {
            let Some(mut payload) = entry.queue.remove(at) else { return };
            payload.dispatch_mode = TurnDispatchMode::Steer;
            return self.on_turn_start_requested(ctx, event, &payload);
        }
        if !self.lost_from_queue(&ctx.thread_id).contains(message_id) {
            return;
        }
        let Some(thread) = self.thread(&ctx.thread_id) else { return };
        let mut payload = ThreadTurnStartRequestedPayload {
            thread_id: ctx.thread_id.clone(),
            message_id: message_id.clone(),
            model_selection: Some(thread.model_selection.clone()),
            provider_options: None,
            review_target: None,
            assistant_delivery_mode: None,
            dispatch_mode: TurnDispatchMode::Queue,
            dispatch_origin: None,
            runtime_mode: thread.runtime_mode,
            interaction_mode: thread.interaction_mode,
            source_proposed_plan: None,
            created_at: now_iso(),
        };
        if self.live_turn(&ctx.thread_id).is_some() {
            // Into the turn at work; a command waits for it instead (`on_turn_start_requested`).
            payload.dispatch_mode = TurnDispatchMode::Steer;
            return self.on_turn_start_requested(ctx, event, &payload);
        }
        if let Some(entry) = self.entry_mut(&ctx.thread_id) {
            entry.queue.push_front(payload);
        }
        self.drain_queued_turns(ctx);
        // Behind a turn still being sent, it waits for that one now: Queued, no longer Not sent.
        if self.entry_mut(&ctx.thread_id).is_some_and(|entry| entry.queue.iter().any(|p| &p.message_id == message_id)) {
            self.mark_queue(ctx, vec![message_id.clone()], QueueMark::Queued);
        }
    }

    /// The messages left with nothing to wait for (stranded), and any the thread has as queued that this queue does not
    /// hold and no turn is being sent for.
    fn lost_from_queue(&self, thread_id: &ThreadId) -> Vec<crate::contracts::base::MessageId> {
        let Some(entry) = self.entries.get(thread_id) else { return vec![] };
        let Some(thread) = entry.thread.as_ref() else { return vec![] };
        thread
            .stranded_message_ids
            .iter()
            .chain(&thread.queued_message_ids)
            .filter(|id| !entry.queue.iter().any(|p| &p.message_id == *id))
            .filter(|id| entry.reservation.as_ref().is_none_or(|r| &r.message_id != *id))
            .filter(|id| thread.messages.iter().any(|m| &m.id == *id))
            .cloned()
            .collect()
    }

    /// Cascade: whether a message can go into the turn at work. A command runs as a turn of its own (as in Codex's CLI), and a
    /// steer carries only words: one sent with another model, access, provider options or interaction mode than the turn was
    /// started with waits for that turn, to start one of its own with them.
    fn steerable(&self, thread_id: &ThreadId, payload: &ThreadTurnStartRequestedPayload, message: &OrchestrationMessage) -> bool {
        if runs_as_command(&message.text) {
            return false;
        }
        let Some(entry) = self.entries.get(thread_id) else { return false };
        let Some(live) = self.sessions.get(thread_id) else { return true };
        let selection = payload.model_selection.as_ref().or(entry.thread.as_ref().map(|t| &t.model_selection));
        let changed = live.runtime_mode != payload.runtime_mode
            || selection.is_some_and(|s| *s != live.model_selection)
            || payload.provider_options.as_ref().is_some_and(|o| live.provider_options.as_ref() != Some(o))
            || entry.turn_interaction.is_some_and(|mode| mode != payload.interaction_mode);
        !changed
    }

    /// Cascade: a steer the agent refused (Codex takes none into a review or a compaction): the message waits for the turn
    /// instead, as a turn of its own. The session is not failed: its turn goes on.
    fn steer_refused(&mut self, ctx: &mut Ctx, payload: &ThreadTurnStartRequestedPayload, detail: &str) {
        tracing::info!(thread = %ctx.thread_id, detail, "chat: a steer was refused; the message waits for the turn");
        self.run_logged(
            ctx,
            InternalThreadCommand::MessageUserSetTurnBoundary(ThreadMessageUserSetTurnBoundaryCommand {
                command_id: CommandId::new(format!("server:message-turn-boundary:{}:refused", payload.message_id)),
                thread_id: ctx.thread_id.clone(),
                message_id: payload.message_id.clone(),
                starts_new_turn: true,
                created_at: payload.created_at.clone(),
            }),
        );
        let mut queued = payload.clone();
        queued.dispatch_mode = TurnDispatchMode::Queue;
        if let Some(entry) = self.entry_mut(&ctx.thread_id) {
            entry.queue.push_back(queued);
        }
        self.mark_queue(ctx, vec![payload.message_id.clone()], QueueMark::Queued);
        self.drain_queued_turns(ctx);
    }

    /// Cascade: what waits in the queue is left with nothing to wait for (the agent was stopped, or a message edited): out of
    /// the queue, and marked so on the thread, to go only when sent.
    fn strand_queue(&mut self, ctx: &mut Ctx) {
        let Some(entry) = self.entry_mut(&ctx.thread_id) else { return };
        let mut ids: Vec<_> = entry.queue.drain(..).map(|p| p.message_id).collect();
        if let Some(thread) = entry.thread.as_ref() {
            ids.extend(thread.queued_message_ids.iter().cloned());
        }
        let mut seen = std::collections::HashSet::new();
        ids.retain(|id| seen.insert(id.clone()));
        if !ids.is_empty() {
            self.mark_queue(ctx, ids, QueueMark::Stranded);
        }
    }

    fn mark_queue(&mut self, ctx: &mut Ctx, message_ids: Vec<crate::contracts::base::MessageId>, mark: QueueMark) {
        self.run_logged(
            ctx,
            InternalThreadCommand::MessagesMarkQueue(ThreadMessagesMarkQueueCommand {
                command_id: server_command_id("messages-mark-queue"),
                thread_id: ctx.thread_id.clone(),
                message_ids,
                mark,
                created_at: now_iso(),
            }),
        );
    }

    /// Cascade: queued messages taken back, the one named or all, before any turn has them: out of the
    /// queue and out of the conversation. One whose turn has started already is left.
    fn unqueue(&mut self, ctx: &mut Ctx, message_id: Option<&crate::contracts::base::MessageId>) {
        let lost = self.lost_from_queue(&ctx.thread_id);
        let Some(entry) = self.entry_mut(&ctx.thread_id) else { return };
        let mut taken: Vec<_> = entry
            .queue
            .iter()
            .map(|p| p.message_id.clone())
            .chain(lost)
            .filter(|id| message_id.is_none_or(|wanted| wanted == id))
            .collect();
        let mut seen = std::collections::HashSet::new();
        taken.retain(|id| seen.insert(id.clone()));
        if taken.is_empty() {
            return;
        }
        entry.queue.retain(|p| !taken.contains(&p.message_id));
        self.run_logged(
            ctx,
            InternalThreadCommand::MessagesUnqueue(ThreadMessagesUnqueueCommand {
                command_id: server_command_id("messages-unqueue"),
                thread_id: ctx.thread_id.clone(),
                message_ids: taken,
                created_at: now_iso(),
            }),
        );
    }

    /// Synara `dispatchTurnForThreadCore`: have a session, then send (or steer) the turn beside
    /// the engine. The workspace is checkpointed before a new turn starts.
    fn dispatch_turn(
        &mut self,
        ctx: &mut Ctx,
        payload: ThreadTurnStartRequestedPayload,
        message: OrchestrationMessage,
        native_steer: bool,
        retried: bool,
    ) {
        if message.text.trim().is_empty() && message.attachments.as_ref().is_none_or(Vec::is_empty) {
            self.turn_start_failed(ctx, &payload, "Either input text or at least one attachment is required", false);
            return;
        }
        let options = EnsureOptions {
            model_selection: payload.model_selection.clone(),
            provider_options: payload.provider_options.clone(),
            runtime_mode: Some(payload.runtime_mode),
        };
        let session = match self.ensure_session(ctx, options) {
            Ok(session) => session,
            Err(error) => {
                self.turn_start_failed(ctx, &payload, &error.detail, error.reconfigure);
                return;
            }
        };
        if !native_steer {
            if let Some(entry) = self.entry_mut(&ctx.thread_id) {
                entry.turn_interaction = Some(payload.interaction_mode);
            }
        }
        let Some(entry) = self.entries.get(&ctx.thread_id) else { return };
        let thread = entry.thread.as_ref().expect("a turn's thread exists");
        let baseline_count = thread.checkpoints.iter().map(|c| c.checkpoint_turn_count).max().unwrap_or(0);
        let mut input = send_turn_input(&ctx.thread_id, &message, &session.model_selection, payload.interaction_mode);
        let lease = entry.lease.clone();
        let mut nothing_to_tell = !has_prior_transcript(thread, &payload.message_id);
        let mut recap = None;
        let mut bare = payload.review_target.is_some();
        if payload.review_target.is_none() && !native_steer {
            let provider = model_selection_provider(&session.model_selection);
            let lacks_history = self.sessions.get(&ctx.thread_id).is_some_and(|live| live.lacks_history.is_some());
            // A native command must reach Claude bare, and so must the ones the ACP bridge runs for
            // Codex (a review, `/compact`, `/init`): the turn after it carries the recap.
            let command = match provider {
                ProviderKind::ClaudeAgent => is_claude_native_slash_command(Some(&message.text), None),
                ProviderKind::Codex => bridge::runs_itself(provider, &message.text),
                _ => false,
            };
            bare = command;
            if command {
            } else if let Some(knowledge) = self.knowledge_recap(ctx, provider) {
                input.input = Some(with_handoff_context(&knowledge, &message.text));
                nothing_to_tell = true;
            } else if lacks_history && !command && !nothing_to_tell {
                // Synara `buildPriorTranscriptBootstrap`: the conversation is new to a chat that is
                // not, so the turn carries what was said.
                let available = available_provider_context_chars(THREAD_CONTEXT, &message.text);
                recap = (available > 0).then(|| build_prior_transcript_bootstrap(thread, &payload.message_id, available)).flatten();
                if let Some(recap) = &recap {
                    input.input = Some(wrap_provider_context(THREAD_CONTEXT, &recap.text, &message.text));
                }
            }
        }
        if nothing_to_tell {
            if let Some(live) = self.sessions.get_mut(&ctx.thread_id) {
                live.lacks_history = None;
            }
        }
        let checkpoints = self.checkpoints.clone();
        let internal = self.internal.clone();
        let thread_id = ctx.thread_id.clone();
        let cwd = PathBuf::from(&session.cwd);
        tokio::spawn(async move {
            let _lease = lease.lock().await;
            let message_start = checkpoint_ref_for_message_start(&thread_id, &payload.message_id);
            let checkpointed = !native_steer && checkpoints.is_git_repository(&cwd).await;
            if checkpointed {
                // Synara `captureMessageStartCheckpoint` and `ensurePreTurnBaselineFromDomainTurnStart`.
                if let Err(error) = checkpoints.capture_checkpoint(&cwd, &message_start, true).await {
                    tracing::warn!(thread = %thread_id, "chat: message-start checkpoint failed: {error:#}");
                }
                let baseline = checkpoint_ref_for_thread_turn(&thread_id, baseline_count);
                if let Err(error) = checkpoints.capture_checkpoint(&cwd, &baseline, true).await {
                    tracing::warn!(thread = %thread_id, "chat: baseline checkpoint failed: {error:#}");
                }
            }
            // Synara `dispatchTurnForThreadCore` (PCR:3482): a turn that carries a review target
            // is the provider's native review (`ProviderService.startReview`), not a message.
            let result = match (&payload.review_target, native_steer) {
                (Some(target), _) => session.handle.start_review(target.clone()).await,
                (None, true) => session.handle.steer_turn(input).await,
                (None, false) => session.handle.send_turn(input).await,
            };
            if let (true, Ok(started)) = (checkpointed, &result) {
                // Synara copies message-start to turn-start on `turn.started` (CR:806).
                let turn_start = checkpoint_ref_for_turn_start(&thread_id, &started.turn_id);
                match checkpoints.copy_checkpoint_ref(&cwd, &message_start, &turn_start).await {
                    Ok(true) => {}
                    _ => {
                        if let Err(error) = checkpoints.capture_checkpoint(&cwd, &turn_start, true).await {
                            tracing::warn!(thread = %thread_id, "chat: turn-start checkpoint failed: {error:#}");
                        }
                    }
                }
            }
            let _ = internal.send(Internal::TurnSent {
                thread_id,
                generation: session.generation,
                payload,
                native_steer,
                retried,
                recap,
                bare,
                result: result.map_err(|error| format!("{error:#}")),
            });
        });
    }

    /// The failure path of a turn start (PCR:4388)
    fn turn_start_failed(&mut self, ctx: &mut Ctx, payload: &ThreadTurnStartRequestedPayload, detail: &str, reconfigure: bool) {
        self.append_provider_failure(
            ctx,
            "provider.turn.start.failed",
            "Provider turn start failed",
            json!({ "detail": detail }),
            None,
        );
        if reconfigure {
            // The live session keeps running its turn: undo only an optimistic "starting".
            if let Some(session) = self.thread(&ctx.thread_id).and_then(|t| t.session.clone()) {
                if session.status == OrchestrationSessionStatus::Starting && self.live_session(&ctx.thread_id).is_some() {
                    self.set_session(
                        ctx,
                        OrchestrationSession { status: OrchestrationSessionStatus::Ready, updated_at: now_iso(), ..session },
                        "thread-session-reconfigure",
                    );
                }
            }
        } else {
            self.set_session_error(ctx, detail, Some(payload.runtime_mode));
        }
        if let Some(entry) = self.entry_mut(&ctx.thread_id) {
            if entry.reservation.as_ref().is_some_and(|r| r.message_id == payload.message_id) {
                entry.reservation = None;
            }
        }
        self.drain_queued_turns(ctx);
    }

    fn on_turn_sent(
        &mut self,
        ctx: &mut Ctx,
        generation: String,
        payload: ThreadTurnStartRequestedPayload,
        native_steer: bool,
        retried: bool,
        recap: Option<TranscriptBootstrap>,
        bare: bool,
        result: Result<crate::contracts::provider::ProviderTurnStartResult, String>,
    ) {
        // A send answered by a session since replaced (a restart while it was in flight): its turn's
        // events are dropped as stale, so it would never end here, and its failure is the old
        // session's, not the new one's. The message goes back to the head of the queue, to be sent
        // on the current session, and the queue moves on.
        // A session taken out of `sessions` (a reset or a stop) without a new generation counts
        // as let go too: its turn will not be heard to end either.
        let replaced = self.generations.get(&ctx.thread_id).is_some_and(|current| *current != generation);
        let taken = self.sessions.get(&ctx.thread_id).is_none_or(|live| live.generation != generation);
        if replaced || (taken && result.is_ok()) {
            // Only a message still holding the queue goes back: one the person stopped (which
            // cleared the queue and its hold) is not sent again.
            if let Some(entry) = self.entry_mut(&ctx.thread_id) {
                if entry.reservation.as_ref().is_some_and(|r| r.message_id == payload.message_id) {
                    entry.reservation = None;
                    entry.terminal_before_bind.clear();
                    // Cascade: an edited message is already waiting there, under the same id.
                    if !native_steer && !entry.queue.iter().any(|queued| queued.message_id == payload.message_id) {
                        entry.queue.push_front(payload.clone());
                    }
                }
            }
            self.drain_queued_turns(ctx);
            return;
        }
        match result {
            Ok(started) => {
                // The turn carried the chat's pending knowledge, forked or recapped: the
                // conversation has it now. A bare command carried no recap; a fork it does have.
                let recapped = self.entries.get(&ctx.thread_id).and_then(|e| e.knowledge.as_ref()).is_some_and(|k| {
                    self.sessions.get(&ctx.thread_id).is_some_and(|live| model_selection_provider(&live.model_selection) != k.provider)
                });
                if let Some(entry) = self.entry_mut(&ctx.thread_id) {
                    if entry.knowledge.is_some() && !entry.fork_bound && !(bare && recapped) {
                        entry.knowledge_applied = true;
                    }
                }
                if let Some(recap) = &recap {
                    self.append_context_lifecycle(ctx, recap, &started.turn_id);
                }
                if !native_steer {
                    if let Some(entry) = self.entry_mut(&ctx.thread_id) {
                        entry.turn_message = Some((started.turn_id.clone(), payload.message_id.clone()));
                    }
                    // The turn may have ended before its start was heard here.
                    self.bind_message_of_silent_turn(ctx);
                }
                if let Some(cursor) = started.resume_cursor.clone() {
                    let provider = self
                        .sessions
                        .get(&ctx.thread_id)
                        .filter(|live| live.generation == generation && live.lacks_history.is_none())
                        .map(|live| live.provider);
                    if let Some(provider) = provider {
                        self.set_record(ctx, provider, cursor);
                    }
                }
                if payload.dispatch_mode == TurnDispatchMode::Steer && !native_steer {
                    self.run_logged(
                        ctx,
                        InternalThreadCommand::MessageUserBindTurn(ThreadMessageUserBindTurnCommand {
                            command_id: CommandId::new(format!("server:message-turn-bind:{}:{}", payload.message_id, started.turn_id)),
                            thread_id: ctx.thread_id.clone(),
                            message_id: payload.message_id.clone(),
                            turn_id: started.turn_id.clone(),
                            created_at: payload.created_at.clone(),
                        }),
                    );
                }
                let mut drain = false;
                if let Some(entry) = self.entry_mut(&ctx.thread_id) {
                    if entry.reservation.as_ref().is_some_and(|r| r.message_id == payload.message_id) {
                        if entry.terminal_before_bind.remove(&started.turn_id) {
                            entry.reservation = None;
                            drain = true;
                        } else if let Some(reservation) = entry.reservation.as_mut() {
                            reservation.turn_id = Some(started.turn_id.clone());
                        }
                    }
                    entry.terminal_before_bind.clear();
                }
                if drain {
                    self.drain_queued_turns(ctx);
                }
            }
            Err(detail) if native_steer => self.steer_refused(ctx, &payload, &detail),
            Err(detail) if !retried && is_stale_claude_resume_error(&detail) => {
                // Synara's stale-resume retry (PCR:3591): forget the conversation and send again.
                self.reset_provider_conversation(ctx);
                let message = self
                    .thread(&ctx.thread_id)
                    .and_then(|t| t.messages.iter().find(|m| m.id == payload.message_id).cloned());
                match message {
                    Some(message) => self.dispatch_turn(ctx, payload, message, native_steer, true),
                    None => self.turn_start_failed(ctx, &payload, &detail, false),
                }
            }
            Err(detail) => self.turn_start_failed(ctx, &payload, &detail, false),
        }
    }

    /// The turn that told a new conversation of the chat was accepted: the conversation has its
    /// history now, and the timeline says it is a summary (Synara `ProviderContextLifecycle`).
    fn append_context_lifecycle(&mut self, ctx: &mut Ctx, recap: &TranscriptBootstrap, turn_id: &TurnId) {
        let Some(live) = self.sessions.get_mut(&ctx.thread_id) else { return };
        let Some(reason) = live.lacks_history.take() else { return };
        let characters = recap.text.chars().count();
        let preview = recap_tail_preview(&recap.text);
        let payload = json!({
            "provider": live.provider.as_str(),
            "nativeHistory": "unavailable",
            "sessionRestarted": true,
            "restartReason": reason.as_str(),
            "recapInjected": true,
            "recapCharacters": characters,
            "recapPreview": preview,
            "recapPreviewTruncated": preview.chars().count() < characters,
        });
        let tone = match reason {
            HistoryLoss::FreshSession => OrchestrationThreadActivityTone::Info,
            _ => OrchestrationThreadActivityTone::Error,
        };
        self.append_activity(
            ctx,
            tone,
            PROVIDER_CONTEXT_LIFECYCLE_ACTIVITY_KIND,
            &context_lifecycle_summary(recap, reason),
            payload,
            Some(turn_id.clone()),
        );
    }

    /// A turn that failed or was stopped before the agent said anything leaves nothing that names
    /// it, so its message could be neither edited nor sent again. Synara puts the message's id on
    /// the turn (`pendingMessageId`, 52bb44f93) and teaches the edit rule, here and in the page, to
    /// read it; Cascade binds the message to its turn, as a steer's is, and the rule holds as it
    /// stands. A reply that still arrives belongs to the same turn.
    fn bind_message_of_silent_turn(&mut self, ctx: &mut Ctx) {
        let Some(entry) = self.entries.get(&ctx.thread_id) else { return };
        let (Some(thread), Some((turn_id, message_id))) = (&entry.thread, &entry.turn_message) else { return };
        let silent = thread.latest_turn.as_ref().is_some_and(|turn| {
            turn.turn_id == *turn_id
                && matches!(turn.state, OrchestrationLatestTurnState::Error | OrchestrationLatestTurnState::Interrupted)
        }) && !thread.messages.iter().any(|m| m.turn_id.as_ref() == Some(turn_id));
        if !silent {
            return;
        }
        let command = ThreadMessageUserBindTurnCommand {
            command_id: CommandId::new(format!("server:message-turn-bind:{message_id}:{turn_id}")),
            thread_id: ctx.thread_id.clone(),
            message_id: message_id.clone(),
            turn_id: turn_id.clone(),
            created_at: now_iso(),
        };
        self.run_logged(ctx, InternalThreadCommand::MessageUserBindTurn(command));
    }

    /// Synara `maybeGenerateAndRenameThreadTitleForFirstTurn` (PCR:4026): the first user message
    /// names a thread that has the generic title. The first-message fallback is the title at once
    /// (Synara's, when it has no text model or generation fails); with a [`TextGeneration`] the
    /// host's CLI is then asked for a better one, which `on_title_generated` applies unless a
    /// title was set in between (Synara's `expectedTitleSequence`).
    ///
    /// [`TextGeneration`]: crate::text_generation::TextGeneration
    fn maybe_rename_thread_for_first_turn(&mut self, ctx: &mut Ctx, message: &OrchestrationMessage) {
        let Some(thread) = self.thread(&ctx.thread_id) else { return };
        let mut natives = thread.messages.iter().filter(|m| {
            m.role == OrchestrationMessageRole::User
                && matches!(m.source, OrchestrationMessageSource::Native | OrchestrationMessageSource::AsyncUserInput)
        });
        let (Some(first), None) = (natives.next(), natives.next()) else { return };
        if first.id != message.id {
            return;
        }
        let seed = match message.text.trim() {
            "" => message.attachments.as_ref().and_then(|a| a.first()).map(attachment_title_seed).unwrap_or_default(),
            text => text.to_owned(),
        };
        let fallback = build_prompt_thread_title_fallback(&seed);
        let current = thread.title.trim().to_owned();
        if !is_generic_chat_thread_title(&current) && current != fallback {
            return;
        }
        let input = ThreadTitleGenerationInput {
            cwd: resolve_cwd(thread).ok().map(PathBuf::from),
            message: message.text.clone(),
            attachments: message.attachments.clone().unwrap_or_default(),
            model_selection: thread.model_selection.clone(),
        };
        if fallback != current {
            self.rename_thread(ctx, "thread-title-fallback-rename", &fallback);
        }
        let Some(generator) = self.text_generation.clone() else { return };
        // Set after the fallback's own rename: any title set from here on cancels it.
        let Some(entry) = self.entry_mut(&ctx.thread_id) else { return };
        entry.title_generation = Some(fallback.clone());
        let internal = self.internal.clone();
        let thread_id = ctx.thread_id.clone();
        tokio::spawn(async move {
            let result = generator.generate_thread_title(input).await;
            let _ = internal.send(Internal::TitleGenerated { thread_id, expected: fallback, result });
        });
    }

    /// The generated title came: it replaces the fallback only while the fallback still stands
    /// and nothing renamed the thread meanwhile. A failure keeps the fallback, as Synara does.
    fn on_title_generated(&mut self, ctx: &mut Ctx, expected: String, result: Result<String, String>) {
        let Some(entry) = self.entry_mut(&ctx.thread_id) else { return };
        if entry.title_generation.as_deref() != Some(expected.as_str()) {
            return;
        }
        entry.title_generation = None;
        let Some(current) = self.thread(&ctx.thread_id).map(|t| t.title.trim().to_owned()) else { return };
        if current != expected {
            return;
        }
        let title = match result {
            Ok(raw) => sanitize_generated_thread_title(&raw),
            Err(detail) => {
                tracing::warn!(thread = %ctx.thread_id, %detail, "chat: the thread title was not generated");
                return;
            }
        };
        if !is_usable_generated_thread_title(&title) || title == current {
            return;
        }
        self.rename_thread(ctx, "thread-title-rename", &title);
    }

    fn rename_thread(&mut self, ctx: &mut Ctx, kind: &str, title: &str) {
        let command: ClientThreadCommand = match serde_json::from_value(json!({
            "type": "thread.meta.update",
            "commandId": server_command_id(kind),
            "threadId": ctx.thread_id,
            "title": title,
        })) {
            Ok(command) => command,
            Err(error) => {
                tracing::error!("chat: the title command did not build: {error}");
                return;
            }
        };
        self.run_logged(ctx, command);
    }

    // --- interrupts (PCR:5538-5692) ---

    /// Synara `interruptProviderTurn`
    fn interrupt_provider_turn(&mut self, ctx: &mut Ctx, requested_turn: Option<TurnId>, at: &IsoDateTime) {
        let Some(thread) = self.thread(&ctx.thread_id).cloned() else { return };
        let session = thread.session.as_ref();
        let latest_turn = thread.latest_turn.as_ref().map(|t| t.turn_id.clone());
        // A subagent shares its parent's session: its run is stopped, not the session (PCR:6304).
        let child = thread.parent_thread_id.as_ref().and_then(|parent| {
            Some((parent.clone(), resolve_subagent_provider_thread_id(&thread.id, Some(parent))?))
        });
        if let Some((parent_id, provider_thread_id)) = child {
            let running_turn = session
                .filter(|s| s.status == OrchestrationSessionStatus::Running)
                .and_then(|s| s.active_turn_id.clone());
            let parent = self.live_session(&parent_id).map(|live| (live.handle.clone(), live.generation.clone()));
            if let (Some(turn_id), Some((handle, generation))) = (running_turn, parent) {
                let internal = self.internal.clone();
                let thread_id = ctx.thread_id.clone();
                tokio::spawn(async move {
                    let call = handle.interrupt_subagent(Some(turn_id.clone()), provider_thread_id);
                    let outcome = match tokio::time::timeout(PROVIDER_COMMAND_INTERRUPT_TIMEOUT, call).await {
                        Ok(Ok(())) => CallOutcome::Ok,
                        Ok(Err(error)) => CallOutcome::Failed(format!("{error:#}")),
                        Err(_) => CallOutcome::TimedOut,
                    };
                    let _ = internal.send(Internal::Interrupted {
                        thread_id,
                        turn_id: Some(turn_id),
                        generation: Some(generation),
                        latest_turn,
                        outcome,
                    });
                });
                return;
            }
        }
        let live_turn = self.live_turn(&ctx.thread_id);
        let latest_running = thread.latest_turn.as_ref().is_some_and(|t| t.state == OrchestrationLatestTurnState::Running);
        // 3f55b77ef: a Stop of a settled thread (a repeated Stop, one that raced the turn's end)
        // needs no provider call and no error row. A send still in flight is work the projection
        // does not show yet; a child, or a turn named that is not the latest, may still be live.
        let projection_has_work = latest_running
            || session.is_some_and(|s| {
                matches!(s.status, OrchestrationSessionStatus::Starting | OrchestrationSessionStatus::Running)
                    || s.active_turn_id.is_some()
            });
        let has_unsettled_target = thread.parent_thread_id.is_some()
            || (requested_turn.is_some()
                && requested_turn != latest_turn
                && session.is_some_and(|s| s.status != OrchestrationSessionStatus::Stopped));
        let send_in_flight = self.entries.get(&ctx.thread_id).is_some_and(|e| e.reservation.is_some());
        if !projection_has_work && !has_unsettled_target && !send_in_flight && live_turn.is_none() {
            return;
        }
        let stuck = session.is_some_and(|s| {
            matches!(s.status, OrchestrationSessionStatus::Starting | OrchestrationSessionStatus::Running)
                && s.active_turn_id.is_none()
        });
        if stuck && !latest_running && live_turn.is_none() {
            // No provider turn to interrupt: stopping is the way out of a stuck start.
            self.process_session_stop(ctx, at, None);
            return;
        }
        let stopped = session.is_none_or(|s| s.status == OrchestrationSessionStatus::Stopped);
        let Some(live) = self.live_session(&ctx.thread_id).filter(|_| !stopped) else {
            let turn_id = requested_turn.or_else(|| session.and_then(|s| s.active_turn_id.clone()));
            self.append_provider_failure(
                ctx,
                "provider.turn.interrupt.failed",
                "Provider turn interrupt failed",
                json!({ "detail": "No active provider session is bound to this thread." }),
                turn_id,
            );
            self.settle_interrupted_turn(ctx, at);
            return;
        };
        let (handle, generation) = (live.handle.clone(), live.generation.clone());
        let turn_id = live_turn.or(requested_turn).or_else(|| session.and_then(|s| s.active_turn_id.clone()));
        let internal = self.internal.clone();
        let thread_id = ctx.thread_id.clone();
        tokio::spawn(async move {
            let outcome = match tokio::time::timeout(PROVIDER_COMMAND_INTERRUPT_TIMEOUT, handle.interrupt_turn(turn_id.clone())).await {
                Ok(Ok(())) => CallOutcome::Ok,
                Ok(Err(error)) => CallOutcome::Failed(format!("{error:#}")),
                Err(_) => CallOutcome::TimedOut,
            };
            let _ = internal.send(Internal::Interrupted { thread_id, turn_id, generation: Some(generation), latest_turn, outcome });
        });
    }

    /// 3f55b77ef: whether the turn or the session an interrupt went to has been replaced while it
    /// ran: the thread moved on to another turn, or the session is a newer one. A late outcome
    /// then belongs to neither, and must not settle the new turn or stop it.
    fn interrupt_target_replaced(
        &self,
        thread_id: &ThreadId,
        turn_id: Option<&TurnId>,
        generation: Option<&str>,
        latest_turn: Option<&TurnId>,
    ) -> bool {
        let Some(thread) = self.thread(thread_id) else { return false };
        let current_turn = thread.latest_turn.as_ref().map(|t| &t.turn_id);
        if current_turn != latest_turn && current_turn != turn_id {
            return true;
        }
        if let Some(active) = thread.session.as_ref().and_then(|s| s.active_turn_id.as_ref()) {
            if Some(active) != turn_id {
                return true;
            }
        }
        let owner = thread.parent_thread_id.as_ref().unwrap_or(&thread.id);
        match (generation, self.live_session(owner)) {
            (Some(generation), Some(live)) => live.generation != generation,
            _ => false,
        }
    }

    fn on_interrupted(
        &mut self,
        ctx: &mut Ctx,
        turn_id: Option<TurnId>,
        generation: Option<String>,
        latest_turn: Option<TurnId>,
        outcome: CallOutcome,
    ) {
        let now = now_iso();
        let timeout_detail =
            format!("The provider did not confirm the interrupt within {}ms.", PROVIDER_COMMAND_INTERRUPT_TIMEOUT.as_millis());
        if self.interrupt_target_replaced(&ctx.thread_id, turn_id.as_ref(), generation.as_deref(), latest_turn.as_ref()) {
            // Reported, but the replacement turn is neither settled nor stopped.
            match outcome {
                CallOutcome::Ok => {}
                CallOutcome::TimedOut => {
                    self.append_interrupt_failure(ctx, InterruptFailure { detail: timeout_detail, turn_id });
                }
                CallOutcome::Failed(detail) => self.append_provider_failure(
                    ctx,
                    "provider.turn.interrupt.failed",
                    "Provider turn interrupt failed",
                    json!({ "detail": detail }),
                    turn_id,
                ),
            }
            return;
        }
        match outcome {
            CallOutcome::Ok => {}
            // The parent was never told to end the child's turn, so no terminal child event is
            // coming: the child's turn is settled here (PCR:6330).
            CallOutcome::TimedOut if self.thread(&ctx.thread_id).is_some_and(|t| t.parent_thread_id.is_some()) => {
                self.append_interrupt_failure(ctx, InterruptFailure { detail: timeout_detail, turn_id });
                self.settle_interrupted_turn(ctx, &now);
            }
            CallOutcome::TimedOut => {
                let failure = InterruptFailure {
                    detail: format!("{timeout_detail} Stopping the provider session to settle the turn."),
                    turn_id,
                };
                // b1dca5b25: a Claude session that stops is the Stop done, not a failed one; its
                // missing acknowledgement is reported only if the session cannot be stopped.
                let claude = self.live_session(&ctx.thread_id).is_some_and(|live| live.provider == ProviderKind::ClaudeAgent);
                if claude {
                    self.process_session_stop(ctx, &now, Some(failure));
                } else {
                    self.append_interrupt_failure(ctx, failure);
                    self.process_session_stop(ctx, &now, None);
                }
            }
            CallOutcome::Failed(detail) => {
                self.append_provider_failure(
                    ctx,
                    "provider.turn.interrupt.failed",
                    "Provider turn interrupt failed",
                    json!({ "detail": detail }),
                    turn_id,
                );
                self.settle_interrupted_turn(ctx, &now);
            }
        }
    }

    /// An interrupt whose outcome is not known: `settlementStatus: uncertain`.
    fn append_interrupt_failure(&mut self, ctx: &mut Ctx, failure: InterruptFailure) {
        self.append_provider_failure(
            ctx,
            "provider.turn.interrupt.failed",
            "Provider turn interrupt failed",
            json!({ "detail": failure.detail, "settlementStatus": "uncertain" }),
            failure.turn_id,
        );
    }

    // --- approvals and user input (PCR:5764-5960) ---

    #[allow(clippy::too_many_arguments)]
    fn respond_to_interaction(
        &mut self,
        ctx: &mut Ctx,
        event: &OrchestrationEvent,
        approval: bool,
        request_id: &str,
        lifecycle_generation: Option<String>,
        decision: Option<ProviderApprovalDecision>,
        answers: Option<ProviderUserInputAnswers>,
    ) {
        let command_id = event.command_id.as_ref().map(|c| c.as_str().to_owned());
        let stopped = self
            .thread(&ctx.thread_id)
            .and_then(|t| t.session.as_ref())
            .is_none_or(|s| s.status == OrchestrationSessionStatus::Stopped);
        let Some(live) = self.live_session(&ctx.thread_id).filter(|_| !stopped) else {
            self.append_interaction_failure(
                ctx,
                approval,
                request_id,
                command_id,
                lifecycle_generation,
                &stale_pending_request_failure_detail(approval, request_id),
                "uncertain",
            );
            return;
        };
        let handle = live.handle.clone();
        let internal = self.internal.clone();
        let thread_id = ctx.thread_id.clone();
        let request = crate::contracts::base::ApprovalRequestId::new(request_id);
        let request_id = request_id.to_owned();
        tokio::spawn(async move {
            let outcome = match (decision, answers) {
                (Some(decision), _) => handle.respond_to_request(request, decision).await,
                (None, Some(answers)) => handle.respond_to_user_input(request, answers).await,
                (None, None) => Ok(()),
            };
            if let Err(error) = outcome {
                let _ = internal.send(Internal::Responded { thread_id, approval, request_id, command_id, error: format!("{error:#}") });
            }
        });
    }

    /// Synara `appendInteractionResponseFailure` (PCR:5764)
    #[allow(clippy::too_many_arguments)]
    fn append_interaction_failure(
        &mut self,
        ctx: &mut Ctx,
        approval: bool,
        request_id: &str,
        command_id: Option<String>,
        lifecycle_generation: Option<String>,
        detail: &str,
        settlement_status: &str,
    ) {
        let Some(command_id) = command_id else { return };
        let (kind, summary) = if approval {
            ("provider.approval.respond.failed", "Provider approval response failed")
        } else {
            ("provider.user-input.respond.failed", "Provider user input response failed")
        };
        let mut payload = json!({
            "detail": detail,
            "requestId": request_id,
            "responseCommandId": command_id,
            "settlementStatus": settlement_status,
        });
        if let Some(generation) = lifecycle_generation {
            payload["lifecycleGeneration"] = json!(generation);
        }
        self.append_provider_failure(ctx, kind, summary, payload, None);
    }

    // --- runtime events (PRI and PS `updateSessionBindingFromRuntimeEvent`) ---

    /// One provider runtime event: ingestion's commands, then what the session, the queue and the
    /// checkpoints make of it.
    pub(super) fn ingest_runtime(&mut self, ctx: &mut Ctx, event: &ProviderRuntimeEvent) {
        let Some(entry) = self.entries.get_mut(&ctx.thread_id) else { return };
        // One order for runtime and engine rows: never behind the thread's own sequence.
        entry.runtime_sequence = entry.runtime_sequence.max(entry.sequence) + 1;
        let runtime_sequence = entry.runtime_sequence;
        let Some(thread) = self.entries.get(&ctx.thread_id).and_then(|e| e.thread.as_ref()) else { return };
        let commands = self.ingestion.ingest(thread, event, runtime_sequence);
        for command in commands {
            self.run_logged(ctx, command);
        }
        match &event.body {
            ProviderRuntimeEventBody::SessionStarted(payload) => {
                let cursor = payload
                    .resume
                    .clone()
                    .filter(|r| r.as_object().is_some_and(|o| o.contains_key("resume") || o.contains_key("threadId")));
                let provider = self.live_session(&ctx.thread_id).filter(|l| l.lacks_history.is_none()).map(|l| l.provider);
                if let (Some(cursor), Some(provider)) = (cursor, provider) {
                    self.set_record(ctx, provider, cursor);
                }
            }
            ProviderRuntimeEventBody::TurnCompleted(_) | ProviderRuntimeEventBody::TurnAborted(_) => {
                self.capture_turn_checkpoint(ctx, event);
                self.on_terminal_turn(ctx, event.turn_id.as_ref());
            }
            ProviderRuntimeEventBody::SessionExited(_) => {
                let ended = self.sessions.get(&ctx.thread_id).is_some_and(|live| {
                    event.lifecycle_generation.as_ref().is_none_or(|g| *g == live.generation)
                });
                if ended {
                    self.sessions.remove(&ctx.thread_id);
                }
                // The session ended (the current one, or one a reset took, which a newer one would
                // have made stale): a turn bound to it will not be heard to end, so its hold goes,
                // and what waited behind it goes now, in order. A send still in flight keeps its
                // hold, for its own answer to settle.
                if let Some(entry) = self.entry_mut(&ctx.thread_id) {
                    if ended || entry.reservation.as_ref().is_some_and(|r| r.turn_id.is_some()) {
                        entry.reservation = None;
                        entry.terminal_before_bind.clear();
                    }
                }
                self.drain_queued_turns(ctx);
            }
            _ => {}
        }
    }

    /// A subagent's runtime event, ingested against its child thread. What follows a parent's
    /// events (the session's binding, checkpoints, the queue) is the parent session's and is left
    /// alone, as Synara's `updateSessionBindingFromRuntimeEvent` leaves subagent events.
    pub(super) fn ingest_subagent_runtime(&mut self, ctx: &mut Ctx, event: &ProviderRuntimeEvent) {
        let Some(entry) = self.entries.get_mut(&ctx.thread_id) else { return };
        entry.runtime_sequence = entry.runtime_sequence.max(entry.sequence) + 1;
        let runtime_sequence = entry.runtime_sequence;
        let Some(thread) = self.entries.get(&ctx.thread_id).and_then(|e| e.thread.as_ref()) else { return };
        let commands = self.ingestion.ingest(thread, event, runtime_sequence);
        for command in commands {
            self.run_logged(ctx, command);
        }
    }

    // --- queued turns (PCR:5040-5160, 5478-5536) ---

    /// Synara `processQueueDrainEvent`: a terminal turn releases the queued turn it was, then the
    /// next one goes.
    fn on_terminal_turn(&mut self, ctx: &mut Ctx, turn_id: Option<&TurnId>) {
        let Some(entry) = self.entry_mut(&ctx.thread_id) else { return };
        if let Some(reservation) = &entry.reservation {
            match &reservation.turn_id {
                Some(bound) if turn_id.is_none_or(|t| t == bound) => entry.reservation = None,
                Some(_) => return,
                None => {
                    if let Some(turn_id) = turn_id {
                        entry.terminal_before_bind.insert(turn_id.clone());
                    }
                    return;
                }
            }
        }
        self.drain_queued_turns(ctx);
    }

    /// Synara `drainQueuedTurnsForThread`: hand the next queued turn to the decider, one at a time.
    fn drain_queued_turns(&mut self, ctx: &mut Ctx) {
        if self.live_turn(&ctx.thread_id).is_some() {
            return;
        }
        let Some(entry) = self.entry_mut(&ctx.thread_id) else { return };
        if entry.reservation.is_some() {
            return;
        }
        let Some(next) = entry.queue.pop_front() else { return };
        entry.reservation = Some(Reservation { message_id: next.message_id.clone(), turn_id: None });
        let command = InternalThreadCommand::TurnDispatchQueued(ThreadDispatchQueuedTurnCommand {
            command_id: server_command_id("dispatch-queued-turn"),
            thread_id: ctx.thread_id.clone(),
            message_id: next.message_id.clone(),
            model_selection: next.model_selection.clone(),
            provider_options: next.provider_options.clone(),
            review_target: next.review_target.clone(),
            assistant_delivery_mode: next.assistant_delivery_mode,
            dispatch_mode: next.dispatch_mode,
            dispatch_origin: next.dispatch_origin,
            runtime_mode: next.runtime_mode,
            interaction_mode: next.interaction_mode,
            source_proposed_plan: next.source_proposed_plan.clone(),
            created_at: now_iso(),
        });
        if let Err(error) = self.run_command(ctx, command.into()) {
            tracing::warn!(thread = %ctx.thread_id, %error, "chat: a queued turn could not be dispatched");
            if let Some(entry) = self.entry_mut(&ctx.thread_id) {
                if entry.reservation.as_ref().is_some_and(|r| r.message_id == next.message_id) {
                    entry.reservation = None;
                }
            }
        }
    }

    // --- checkpoints (CR:403-686) ---

    /// Synara `captureCheckpointFromTurnCompletion` (CR:585)
    fn capture_turn_checkpoint(&mut self, ctx: &mut Ctx, event: &ProviderRuntimeEvent) {
        let Some(turn_id) = event.turn_id.clone() else { return };
        let Some(entry) = self.entries.get(&ctx.thread_id) else { return };
        let Some(thread) = entry.thread.as_ref() else { return };
        if thread.session.as_ref().and_then(|s| s.active_turn_id.as_ref()).is_some_and(|active| *active != turn_id) {
            return;
        }
        let existing = thread.checkpoints.iter().find(|c| c.turn_id == turn_id);
        if existing.is_some_and(|c| c.status != OrchestrationCheckpointStatus::Missing) {
            return;
        }
        let cwd = match self.sessions.get(&ctx.thread_id) {
            Some(live) => live.cwd.clone(),
            None => match resolve_cwd(thread) {
                Ok(cwd) => cwd,
                Err(_) => return,
            },
        };
        let turn_count = existing
            .map(|c| c.checkpoint_turn_count)
            .unwrap_or_else(|| thread.checkpoints.iter().map(|c| c.checkpoint_turn_count).max().unwrap_or(0) + 1);
        // Synara `checkpointStatusFromRuntime` (CR:84)
        let status = match (&event.body, runtime_turn_state(event)) {
            (ProviderRuntimeEventBody::TurnAborted(_), _) => OrchestrationCheckpointStatus::Missing,
            (_, RuntimeTurnState::Failed) => OrchestrationCheckpointStatus::Error,
            (_, RuntimeTurnState::Interrupted | RuntimeTurnState::Cancelled) => OrchestrationCheckpointStatus::Missing,
            _ => OrchestrationCheckpointStatus::Ready,
        };
        let lease = entry.lease.clone();
        let checkpoints = self.checkpoints.clone();
        let internal = self.internal.clone();
        let thread_id = ctx.thread_id.clone();
        let completed_at = event.created_at.clone();
        tokio::spawn(async move {
            let _lease = lease.lock().await;
            let cwd = PathBuf::from(cwd);
            if !checkpoints.is_git_repository(&cwd).await {
                return;
            }
            let checkpoint_ref = checkpoint_ref_for_thread_turn(&thread_id, turn_count);
            if let Err(error) = checkpoints.capture_checkpoint(&cwd, &checkpoint_ref, false).await {
                tracing::warn!(thread = %thread_id, "chat: turn checkpoint failed: {error:#}");
                return;
            }
            let from = checkpoint_ref_for_turn_start(&thread_id, &turn_id);
            let (status, files, failure) = match checkpoints.has_checkpoint_ref(&cwd, &from).await {
                Ok(true) => match checkpoints.diff_checkpoints(&cwd, &from, &checkpoint_ref).await {
                    Ok(diff) => match parse_checkpoint_files_from_unified_diff(&diff) {
                        Some(mut files) => {
                            files.sort_by(|l, r| l.path.cmp(&r.path));
                            (status, files, None)
                        }
                        None => (status, vec![], Some("Checkpoint captured, but turn diff summary is unavailable: the diff could not be read.".to_owned())),
                    },
                    Err(error) => (status, vec![], Some(format!("Checkpoint captured, but turn diff summary is unavailable: {error:#}"))),
                },
                _ => (
                    OrchestrationCheckpointStatus::Missing,
                    vec![],
                    Some("Checkpoint captured, but the turn start baseline is unavailable.".to_owned()),
                ),
            };
            let _ = internal.send(Internal::CheckpointCaptured(CapturedCheckpoint {
                thread_id,
                turn_id,
                turn_count,
                checkpoint_ref,
                status,
                files,
                failure,
                completed_at,
            }));
        });
    }

    /// Synara `captureAndDispatchCheckpoint` (CR:403): the turn's diff, then its activities.
    fn on_checkpoint_captured(&mut self, ctx: &mut Ctx, captured: CapturedCheckpoint) {
        let assistant_message_id = self.thread(&ctx.thread_id).and_then(|t| {
            t.messages
                .iter()
                .rev()
                .find(|m| m.role == OrchestrationMessageRole::Assistant && m.turn_id.as_ref() == Some(&captured.turn_id))
                .map(|m| m.id.clone())
        });
        self.run_logged(
            ctx,
            InternalThreadCommand::TurnDiffComplete(ThreadTurnDiffCompleteCommand {
                command_id: server_command_id("checkpoint-turn-diff-complete"),
                thread_id: ctx.thread_id.clone(),
                turn_id: captured.turn_id.clone(),
                completed_at: captured.completed_at.clone(),
                checkpoint_ref: captured.checkpoint_ref,
                status: captured.status,
                files: captured.files,
                assistant_message_id,
                checkpoint_turn_count: captured.turn_count,
                preserve_latest_turn: None,
                checkpoint_revert_turn_count: None,
                created_at: now_iso(),
            }),
        );
        if let Some(detail) = captured.failure {
            self.append_activity(
                ctx,
                OrchestrationThreadActivityTone::Error,
                "checkpoint.capture.failed",
                "Checkpoint capture failed",
                json!({ "detail": detail }),
                Some(captured.turn_id.clone()),
            );
        }
        self.append_activity(
            ctx,
            OrchestrationThreadActivityTone::Info,
            "checkpoint.captured",
            "Checkpoint captured",
            json!({ "turnCount": captured.turn_count, "status": captured.status }),
            Some(captured.turn_id),
        );
    }

    // --- revert (CR:983-1510) ---

    /// Synara `appendRevertFailureActivity` (CR:243)
    fn append_revert_failure(&mut self, ctx: &mut Ctx, turn_count: u64, detail: &str) {
        let turn_id = self.thread(&ctx.thread_id).and_then(|t| {
            t.checkpoints
                .iter()
                .find(|c| c.checkpoint_turn_count == turn_count)
                .or_else(|| t.checkpoints.iter().max_by_key(|c| c.checkpoint_turn_count))
                .map(|c| c.turn_id.clone())
                .or_else(|| t.latest_turn.as_ref().map(|l| l.turn_id.clone()))
        });
        self.append_activity(
            ctx,
            OrchestrationThreadActivityTone::Error,
            CHECKPOINT_REVERT_FAILED_ACTIVITY_KIND,
            "Checkpoint revert failed",
            json!({ "turnCount": turn_count, "detail": detail }),
            turn_id,
        );
    }

    fn on_checkpoint_revert_requested(&mut self, ctx: &mut Ctx, payload: &ThreadCheckpointRevertRequestedPayload) {
        let turn_count = payload.turn_count;
        let Some(thread) = self.thread(&ctx.thread_id).cloned() else { return };
        let current = thread.checkpoints.iter().map(|c| c.checkpoint_turn_count).max().unwrap_or(0);
        if turn_count > current {
            self.append_revert_failure(
                ctx,
                turn_count,
                &format!("Checkpoint turn count {turn_count} exceeds current turn count {current}."),
            );
            return;
        }
        let files_scope = payload.scope == ThreadCheckpointRevertScope::Files;
        let cwd = match self.sessions.get(&ctx.thread_id).map(|l| l.cwd.clone()).ok_or(()).or_else(|_| resolve_cwd(&thread)) {
            Ok(cwd) if is_inside_git_work_tree(std::path::Path::new(&cwd)) => PathBuf::from(cwd),
            _ => {
                let detail = if files_scope {
                    "No git workspace is available for file Undo."
                } else {
                    "No git workspace is available for this thread's checkpoints."
                };
                self.append_revert_failure(ctx, turn_count, detail);
                return;
            }
        };
        if files_scope {
            self.undo_turn_files(ctx, &thread, turn_count, cwd);
            return;
        }
        // Cascade: the chat's own turns are taken back, not the whole folder restored (see
        // `reverse_checkpoint_diffs`), so what the person or a terminal agent did stays.
        let turns = match turns_to_take_back(&thread, turn_count) {
            Ok(turns) => turns,
            Err(missing) => {
                self.append_revert_failure(ctx, turn_count, &format!("Filesystem checkpoint is unavailable for turn {missing}."));
                return;
            }
        };
        let obsolete: Vec<_> = thread
            .checkpoints
            .iter()
            .filter(|c| c.checkpoint_turn_count > turn_count && is_managed_checkpoint_ref(c.checkpoint_ref.as_str()))
            .map(|c| c.checkpoint_ref.clone())
            .collect();
        let rescue = revert_rescue_checkpoint_ref(&ctx.thread_id, &uuid::Uuid::new_v4().to_string());
        let Some(lease) = self.entries.get(&ctx.thread_id).map(|e| e.lease.clone()) else { return };
        let checkpoints = self.checkpoints.clone();
        let internal = self.internal.clone();
        let thread_id = ctx.thread_id.clone();
        let rolled_back_turns = current - turn_count;
        tokio::spawn(async move {
            let _lease = lease.lock().await;
            let result = async {
                if turns.is_empty() {
                    return Ok(RevertOutcome { rolled_back_turns, cwd: cwd.clone(), obsolete_refs: obsolete });
                }
                let ranges = take_back_ranges(&checkpoints, &cwd, &turns).await?;
                // Tried first, snapshotted, then taken back; the snapshot goes with the outcome.
                match checkpoints.reverse_checkpoint_diffs(&cwd, &ranges, &rescue).await {
                    Ok(true) => Ok(RevertOutcome { rolled_back_turns, cwd: cwd.clone(), obsolete_refs: obsolete }),
                    Ok(false) => Err(format!("Filesystem checkpoints are unavailable for the turns after turn {turn_count}.")),
                    Err(error) => Err(format!("{error:#}")),
                }
            }
            .await;
            let _ = internal.send(Internal::Reverted { thread_id, turn_count, result });
        });
    }

    /// Synara's `scope: "files"` branch of `handleRevertRequestedWithoutLease` (CR:1082-1220):
    /// take back the newest undoable turn's file changes, leaving the conversation as it is.
    fn undo_turn_files(&mut self, ctx: &mut Ctx, thread: &OrchestrationThread, turn_count: u64, cwd: PathBuf) {
        let thread_id = ctx.thread_id.clone();
        let is_undoable = |c: &OrchestrationCheckpointSummary| {
            c.status == OrchestrationCheckpointStatus::Ready
                && !c.files.is_empty()
                && is_managed_checkpoint_ref_for_thread(c.checkpoint_ref.as_str(), &thread_id)
        };
        let Some(target) = thread.checkpoints.iter().find(|c| c.checkpoint_turn_count == turn_count).filter(|c| is_undoable(c)).cloned()
        else {
            self.append_revert_failure(
                ctx,
                turn_count,
                &format!("File changes for turn {turn_count} are unavailable or already undone."),
            );
            return;
        };
        let latest_undoable = thread.checkpoints.iter().filter(|c| is_undoable(c)).map(|c| c.checkpoint_turn_count).max().unwrap_or(0);
        if target.checkpoint_turn_count != latest_undoable {
            self.append_revert_failure(ctx, turn_count, "Undo newer file changes before undoing this turn.");
            return;
        }
        let turn_start = checkpoint_ref_for_turn_start_in_managed_family(target.checkpoint_ref.as_str(), &thread_id, &target.turn_id)
            .unwrap_or_else(|| checkpoint_ref_for_turn_start(&thread_id, &target.turn_id));
        let previous = if turn_count == 1 {
            Some(
                checkpoint_ref_for_thread_turn_in_managed_family(target.checkpoint_ref.as_str(), &thread_id, 0)
                    .unwrap_or_else(|| checkpoint_ref_for_thread_turn(&thread_id, 0)),
            )
        } else {
            thread.checkpoints.iter().find(|c| c.checkpoint_turn_count + 1 == turn_count).map(|c| c.checkpoint_ref.clone())
        };
        // The later turns' refs, end and start, are moved onto the undone workspace.
        let later: Vec<crate::contracts::base::CheckpointRef> = thread
            .checkpoints
            .iter()
            .filter(|c| {
                c.checkpoint_turn_count > target.checkpoint_turn_count
                    && is_managed_checkpoint_ref_for_thread(c.checkpoint_ref.as_str(), &thread_id)
            })
            .flat_map(|c| {
                let start = checkpoint_ref_for_turn_start_in_managed_family(c.checkpoint_ref.as_str(), &thread_id, &c.turn_id)
                    .unwrap_or_else(|| checkpoint_ref_for_turn_start(&thread_id, &c.turn_id));
                [c.checkpoint_ref.clone(), start]
            })
            .collect();
        let Some(lease) = self.entries.get(&ctx.thread_id).map(|e| e.lease.clone()) else { return };
        let checkpoints = self.checkpoints.clone();
        let internal = self.internal.clone();
        tokio::spawn(async move {
            let _lease = lease.lock().await;
            let result = async {
                let from = match checkpoints.has_checkpoint_ref(&cwd, &turn_start).await {
                    Ok(true) => turn_start.clone(),
                    _ => previous.ok_or_else(|| format!("Starting checkpoint for turn {turn_count} is unavailable."))?,
                };
                match checkpoints.reverse_checkpoint_diff(&cwd, &from, &target.checkpoint_ref).await {
                    Ok(true) => {}
                    Ok(false) => return Err(format!("Filesystem checkpoints for turn {turn_count} are unavailable.")),
                    Err(error) => return Err(format!("{error:#}")),
                }
                checkpoints.capture_checkpoint(&cwd, &target.checkpoint_ref, false).await.map_err(|e| format!("{e:#}"))?;
                // Cascade: the turn's start moves onto its end too, so its diff is known to be
                // empty from its refs alone, and a revert or an edit does not take it back again.
                for reference in std::iter::once(&turn_start).chain(&later) {
                    checkpoints.copy_checkpoint_ref(&cwd, &target.checkpoint_ref, reference).await.map_err(|e| format!("{e:#}"))?;
                }
                Ok(target)
            }
            .await;
            let _ = internal.send(Internal::FilesUndone { thread_id, turn_count, result });
        });
    }

    /// The files-scope undo finished: the turn's diff is now empty, the latest turn stays.
    fn on_files_undone(&mut self, ctx: &mut Ctx, turn_count: u64, result: Result<OrchestrationCheckpointSummary, String>) {
        match result {
            Ok(target) => self.run_logged(
                ctx,
                InternalThreadCommand::TurnDiffComplete(ThreadTurnDiffCompleteCommand {
                    command_id: server_command_id("checkpoint-files-undone"),
                    thread_id: ctx.thread_id.clone(),
                    turn_id: target.turn_id,
                    completed_at: target.completed_at,
                    checkpoint_ref: target.checkpoint_ref,
                    status: target.status,
                    files: vec![],
                    assistant_message_id: target.assistant_message_id,
                    checkpoint_turn_count: target.checkpoint_turn_count,
                    preserve_latest_turn: Some(true),
                    checkpoint_revert_turn_count: Some(turn_count),
                    created_at: now_iso(),
                }),
            ),
            Err(detail) => self.append_revert_failure(ctx, turn_count, &detail),
        }
    }

    fn on_reverted(&mut self, ctx: &mut Ctx, turn_count: u64, result: Result<RevertOutcome, String>) {
        match result {
            Ok(outcome) => {
                if outcome.rolled_back_turns > 0 {
                    self.reset_provider_conversation(ctx);
                }
                self.run_logged(
                    ctx,
                    InternalThreadCommand::RevertComplete(ThreadRevertCompleteCommand {
                        command_id: server_command_id("checkpoint-revert-complete"),
                        thread_id: ctx.thread_id.clone(),
                        turn_count,
                        created_at: now_iso(),
                    }),
                );
                let checkpoints = self.checkpoints.clone();
                tokio::spawn(async move {
                    let _ = checkpoints.delete_checkpoint_refs(&outcome.cwd, &outcome.obsolete_refs).await;
                });
            }
            Err(detail) => self.append_revert_failure(ctx, turn_count, &detail),
        }
    }

    // --- rollback and edit (PCR:5962-6225) ---

    fn on_conversation_rollback_requested(&mut self, ctx: &mut Ctx, payload: &ThreadConversationRollbackRequestedPayload) {
        let Some(thread) = self.thread(&ctx.thread_id) else { return };
        let removed = collect_tail_turn_ids(&thread.messages, &payload.message_id);
        if removed.len() as u64 != payload.num_turns {
            tracing::warn!(
                thread = %ctx.thread_id,
                "Conversation rollback target '{}' is no longer valid for {} turn(s).",
                payload.message_id,
                payload.num_turns
            );
            return;
        }
        if payload.num_turns > 0 {
            if let (Some(turn), Some(live)) = (self.live_turn(&ctx.thread_id), self.live_session(&ctx.thread_id)) {
                let handle = live.handle.clone();
                tokio::spawn(async move {
                    let _ = tokio::time::timeout(PROVIDER_COMMAND_INTERRUPT_TIMEOUT, handle.interrupt_turn(Some(turn))).await;
                });
            }
            self.reset_provider_conversation(ctx);
        }
        self.run_logged(
            ctx,
            InternalThreadCommand::ConversationRollbackComplete(ThreadConversationRollbackCompleteCommand {
                command_id: server_command_id("conversation-rollback-complete"),
                thread_id: ctx.thread_id.clone(),
                message_id: payload.message_id.clone(),
                num_turns: payload.num_turns,
                removed_turn_ids: Some(removed),
                skip_attachment_prune: None,
                created_at: now_iso(),
            }),
        );
    }

    /// Synara `processMessageEditResendPayload` (PCR:6018): roll the conversation and the
    /// workspace back to before the edited message, then send it again.
    fn on_message_edit_resend_requested(&mut self, ctx: &mut Ctx, payload: &ThreadMessageEditResendRequestedPayload) {
        if self.entries.get(&ctx.thread_id).is_some_and(|e| e.edit_in_flight) {
            self.set_session_error(ctx, "Another message edit is still being applied.", Some(payload.runtime_mode));
            return;
        }
        self.strand_queue(ctx);
        if let Some(entry) = self.entry_mut(&ctx.thread_id) {
            // A turn whose send is still in flight keeps holding the queue: the resend waits for
            // it rather than going out beside it.
            if entry.reservation.as_ref().is_some_and(|r| r.turn_id.is_some()) {
                entry.reservation = None;
            }
        }
        let Some(thread) = self.thread(&ctx.thread_id).cloned() else { return };
        let Some(original) = thread
            .messages
            .iter()
            .find(|m| m.id == payload.message_id && m.role == OrchestrationMessageRole::User)
            .cloned()
        else {
            self.set_session_error(ctx, &format!("Cannot edit missing user message '{}'.", payload.message_id), Some(payload.runtime_mode));
            return;
        };
        let removed = payload.removed_turn_ids.clone().unwrap_or_default();
        let removed_counts: Vec<u64> = thread
            .checkpoints
            .iter()
            .filter(|c| removed.contains(&c.turn_id))
            .map(|c| c.checkpoint_turn_count)
            .collect();
        let cwd = resolve_cwd(&thread).ok().filter(|cwd| is_inside_git_work_tree(std::path::Path::new(cwd)));
        let edit = PendingEdit { payload: payload.clone(), original };
        // Cascade: as a revert does, the edit takes back the removed turns' own changes, newest
        // first, rather than restoring the folder to the checkpoint before them.
        let target_count = removed_counts.iter().min().copied().unwrap_or(0).saturating_sub(1);
        let turns = match (removed_counts.is_empty(), &cwd) {
            (false, Some(_)) => turns_to_take_back(&thread, target_count),
            _ => Ok(vec![]),
        };
        let turns = match turns {
            Ok(turns) => turns,
            Err(missing) => {
                self.set_session_error(
                    ctx,
                    &format!("Filesystem checkpoint for edit replay turn {missing} is unavailable."),
                    Some(payload.runtime_mode),
                );
                return;
            }
        };
        let (false, Some(cwd)) = (turns.is_empty(), cwd) else {
            if self.edit_resets_conversation(ctx, &edit) {
                self.reset_provider_conversation(ctx);
            }
            self.finish_message_edit(ctx, edit);
            return;
        };
        // Synara `planWorkspaceRestoreForEditReplay`: what the edit takes back is found, and
        // tried, before the conversation is reset, so an edit that cannot take it back leaves
        // everything as it was.
        let Some(lease) = self.entries.get(&ctx.thread_id).map(|e| e.lease.clone()) else { return };
        let checkpoints = self.checkpoints.clone();
        let internal = self.internal.clone();
        let thread_id = ctx.thread_id.clone();
        let mut restore = EditRestore { edit, cwd: PathBuf::from(cwd), ranges: vec![], target_count };
        if let Some(entry) = self.entry_mut(&ctx.thread_id) {
            entry.edit_in_flight = true;
        }
        tokio::spawn(async move {
            let result = {
                let _lease = lease.lock().await;
                match take_back_ranges(&checkpoints, &restore.cwd, &turns).await {
                    Ok(ranges) => match checkpoints.check_reverse_checkpoint_diffs(&restore.cwd, &ranges).await {
                        Ok(true) => {
                            restore.ranges = ranges;
                            Ok(())
                        }
                        Ok(false) => Err(format!("Filesystem checkpoint for edit replay turn {target_count} is unavailable.")),
                        Err(error) => Err(format!("{error:#}")),
                    },
                    Err(detail) => Err(detail),
                }
            };
            let _ = internal.send(Internal::EditChecked { thread_id, restore, result });
        });
    }

    /// Synara resets the provider's conversation for an edit that rolls turns back or lands on a
    /// running turn.
    fn edit_resets_conversation(&self, ctx: &Ctx, edit: &PendingEdit) -> bool {
        edit.payload.rollback_turn_count.unwrap_or(0) > 0 || self.live_turn(&ctx.thread_id).is_some()
    }

    /// Synara `executeEditReplayWorkspaceRestore`: the turns' changes reverse, so reset the
    /// conversation, wait for the CLI to be gone, keep a rescue snapshot, then take them back.
    fn on_edit_checked(&mut self, ctx: &mut Ctx, restore: EditRestore, result: Result<(), String>) {
        if let Err(detail) = result {
            self.set_session_error(ctx, &detail, Some(restore.edit.payload.runtime_mode));
            return;
        }
        let stopping =
            if self.edit_resets_conversation(ctx, &restore.edit) { self.take_provider_conversation(ctx) } else { None };
        let Some(lease) = self.entries.get(&ctx.thread_id).map(|e| e.lease.clone()) else { return };
        let checkpoints = self.checkpoints.clone();
        let internal = self.internal.clone();
        let thread_id = ctx.thread_id.clone();
        let rescue = revert_rescue_checkpoint_ref(&ctx.thread_id, &uuid::Uuid::new_v4().to_string());
        tokio::spawn(async move {
            if let Some(handle) = stopping {
                let _ = tokio::time::timeout(PROVIDER_COMMAND_STOP_TIMEOUT, handle.stop()).await;
            }
            let _lease = lease.lock().await;
            let EditRestore { edit, cwd, ranges, target_count } = restore;
            let result = async {
                // Tried again (the folder may have changed while the CLI stopped), snapshotted,
                // then taken back; the snapshot goes with the outcome.
                match checkpoints.reverse_checkpoint_diffs(&cwd, &ranges, &rescue).await {
                    Ok(true) => Ok(()),
                    Ok(false) => Err(format!(
                        "Filesystem checkpoint for edit replay turn {target_count} became unavailable during the rollback."
                    )),
                    Err(error) => Err(format!("{error:#}")),
                }
            }
            .await;
            let _ = internal.send(Internal::EditRestored { thread_id, edit, result });
        });
    }

    /// The edit is done: start the turns that waited for it, in the order they came.
    fn end_edit_in_flight(&mut self, ctx: &mut Ctx) {
        let deferred = match self.entry_mut(&ctx.thread_id) {
            Some(entry) => {
                entry.edit_in_flight = false;
                std::mem::take(&mut entry.deferred_turn_starts)
            }
            None => return,
        };
        for (event, payload) in deferred {
            self.on_turn_start_requested(ctx, &event, &payload);
        }
    }

    fn finish_message_edit(&mut self, ctx: &mut Ctx, edit: PendingEdit) {
        let PendingEdit { payload, original } = edit;
        self.run_logged(
            ctx,
            InternalThreadCommand::ConversationRollbackComplete(ThreadConversationRollbackCompleteCommand {
                command_id: server_command_id("message-edit-rollback-complete"),
                thread_id: ctx.thread_id.clone(),
                message_id: payload.message_id.clone(),
                num_turns: payload.rollback_turn_count.unwrap_or(0),
                removed_turn_ids: payload.removed_turn_ids.clone(),
                skip_attachment_prune: Some(true),
                created_at: now_iso(),
            }),
        );
        let attachments = original.attachments.clone().unwrap_or_default().into_iter().map(upload_attachment).collect();
        let command = ClientThreadCommand::TurnStart(ClientThreadTurnStartCommand {
            async_user_input_response: None,
            command_id: server_command_id("message-edit-resend-turn-start"),
            thread_id: ctx.thread_id.clone(),
            message: ClientThreadTurnStartMessage {
                message_id: payload.message_id.clone(),
                role: TurnStartMessageRole::User,
                text: payload.text.clone(),
                attachments,
                skills: original.skills.clone(),
                mentions: original.mentions.clone(),
            },
            model_selection: payload.model_selection.clone(),
            provider_options: payload.provider_options.clone(),
            review_target: None,
            assistant_delivery_mode: payload.assistant_delivery_mode,
            dispatch_mode: TurnDispatchMode::Queue,
            runtime_mode: payload.runtime_mode,
            interaction_mode: payload.interaction_mode,
            source_proposed_plan: None,
            created_at: now_iso(),
        });
        if let Err(error) = self.run_command(ctx, command.into()) {
            self.set_session_error(ctx, &error.to_string(), Some(payload.runtime_mode));
        }
    }

    // --- answers from beside the engine ---

    pub(super) fn handle_internal(&mut self, ctx: &mut Ctx, message: Internal) {
        match message {
            Internal::TurnSent { generation, payload, native_steer, retried, recap, bare, result, .. } => {
                self.on_turn_sent(ctx, generation, payload, native_steer, retried, recap, bare, result)
            }
            Internal::Interrupted { turn_id, generation, latest_turn, outcome, .. } => {
                self.on_interrupted(ctx, turn_id, generation, latest_turn, outcome)
            }
            Internal::Responded { approval, request_id, command_id, error, .. } => {
                let unknown = error.contains("Unknown pending") || error.contains("session has ended") || error.contains("ended before");
                let detail = if unknown { stale_pending_request_failure_detail(approval, &request_id) } else { error };
                let status = if unknown { "uncertain" } else { "retryable" };
                self.append_interaction_failure(ctx, approval, &request_id, command_id, None, &detail, status);
            }
            Internal::StopFailed { detail, interrupt, .. } => {
                self.append_provider_failure(
                    ctx,
                    "provider.session.stop.failed",
                    "Provider session stop failed",
                    json!({ "detail": detail, "settlementStatus": "uncertain" }),
                    None,
                );
                if let Some(failure) = interrupt {
                    self.append_interrupt_failure(ctx, failure);
                }
            }
            Internal::CheckpointCaptured(captured) => self.on_checkpoint_captured(ctx, captured),
            Internal::TitleGenerated { expected, result, .. } => self.on_title_generated(ctx, expected, result),
            Internal::Reverted { turn_count, result, .. } => self.on_reverted(ctx, turn_count, result),
            Internal::FilesUndone { turn_count, result, .. } => self.on_files_undone(ctx, turn_count, result),
            Internal::EditChecked { restore, result, .. } => {
                let failed = result.is_err();
                self.on_edit_checked(ctx, restore, result);
                if failed {
                    self.end_edit_in_flight(ctx);
                }
            }
            Internal::EditRestored { edit, result, .. } => {
                match result {
                    Ok(()) => self.finish_message_edit(ctx, edit),
                    Err(detail) => self.set_session_error(ctx, &detail, Some(edit.payload.runtime_mode)),
                }
                self.end_edit_in_flight(ctx);
            }
        }
    }
}

/// Cascade: the turns after `turn_count` a revert or an edit takes back, newest first — every one
/// of the thread's own turns, taken back from its refs, whatever its summary lists: a summary with
/// no files may be one that could not be computed (a diff over the cap, a failed diff, a missing
/// turn-start baseline), and a turn whose changes are known to be gone (a files-scope undo moves
/// its start onto its end) reverses as nothing. `Err(turn)` names a turn with no checkpoint of
/// this thread's yet (a placeholder until its capture lands), whose changes are not known.
fn turns_to_take_back(thread: &OrchestrationThread, turn_count: u64) -> Result<Vec<TurnTakeBack>, u64> {
    let thread_id = &thread.id;
    let mut turns = Vec::new();
    for checkpoint in thread.checkpoints.iter().filter(|c| c.checkpoint_turn_count > turn_count) {
        let reference = checkpoint.checkpoint_ref.as_str();
        if !is_managed_checkpoint_ref_for_thread(reference, thread_id) {
            return Err(checkpoint.checkpoint_turn_count);
        }
        let start = checkpoint_ref_for_turn_start_in_managed_family(reference, thread_id, &checkpoint.turn_id)
            .unwrap_or_else(|| checkpoint_ref_for_turn_start(thread_id, &checkpoint.turn_id));
        let previous = match checkpoint.checkpoint_turn_count {
            1 => Some(
                checkpoint_ref_for_thread_turn_in_managed_family(reference, thread_id, 0)
                    .unwrap_or_else(|| checkpoint_ref_for_thread_turn(thread_id, 0)),
            ),
            count => thread.checkpoints.iter().find(|c| c.checkpoint_turn_count + 1 == count).map(|c| c.checkpoint_ref.clone()),
        };
        turns.push(TurnTakeBack {
            turn_count: checkpoint.checkpoint_turn_count,
            start,
            previous,
            end: checkpoint.checkpoint_ref.clone(),
        });
    }
    turns.sort_by(|a, b| b.turn_count.cmp(&a.turn_count));
    Ok(turns)
}

/// Each turn's `(from, to)`: from its start, or the turn before's end when its start was not kept.
async fn take_back_ranges(
    checkpoints: &CheckpointStore,
    cwd: &std::path::Path,
    turns: &[TurnTakeBack],
) -> Result<Vec<(CheckpointRef, CheckpointRef)>, String> {
    let mut ranges = Vec::with_capacity(turns.len());
    for turn in turns {
        let from = match checkpoints.has_checkpoint_ref(cwd, &turn.start).await {
            Ok(true) => turn.start.clone(),
            _ => turn
                .previous
                .clone()
                .ok_or_else(|| format!("Starting checkpoint for turn {} is unavailable.", turn.turn_count))?,
        };
        ranges.push((from, turn.end.clone()));
    }
    Ok(ranges)
}

/// Synara `claudeSelectionRequiresRestart` (shared/model.ts:931): a Claude session is spawned
/// with its maximum effort and its auto-compact window, so a change to either restarts it.
fn claude_selection_requires_restart(previous: &ModelSelection, next: &ModelSelection) -> bool {
    let ModelSelection::ClaudeAgent(next) = next else { return false };
    let ModelSelection::ClaudeAgent(previous) = previous else { return true };
    let profile = |selection: &ClaudeModelSelection| {
        let options = selection.options.as_ref();
        (
            options.and_then(|o| o.effort) == Some(crate::contracts::model::ClaudeCodeEffort::Max),
            options.and_then(|o| o.auto_compact_window.clone().or_else(|| o.context_window.clone())),
        )
    };
    profile(previous) != profile(next)
}

/// Whether a session launched with `next` keeps its conversations, or its account, somewhere else
/// than one launched with `previous` (Synara's continuation identity): resuming there would find
/// nothing, or go on as another account.
fn continues_elsewhere(previous: Option<&ProviderStartOptions>, next: Option<&ProviderStartOptions>) -> bool {
    let identity = |options: Option<&ProviderStartOptions>| {
        let codex = options.and_then(|o| o.codex.clone()).map(|o| CodexProviderStartOptions { binary_path: None, ..o });
        let claude = options.and_then(|o| o.claude_agent.as_ref()).map(|o| ClaudeProviderStartOptions {
            home_path: o.home_path.clone(),
            environment: o.environment.clone(),
            ..Default::default()
        });
        (codex.unwrap_or_default(), claude.unwrap_or_default())
    };
    identity(previous) != identity(next)
}

/// Synara `isStaleClaudeResumeError`
fn is_stale_claude_resume_error(detail: &str) -> bool {
    detail.to_lowercase().contains("no conversation found with session id")
}

/// Synara `buildStalePendingRequestFailureDetail` (shared/threadSummary.ts:165)
fn stale_pending_request_failure_detail(approval: bool, request_id: &str) -> String {
    let kind = if approval { "approval" } else { "user-input" };
    format!(
        "Stale pending {kind} request: {request_id}. Provider callback state does not survive app restarts or recovered sessions. Restart the turn to continue."
    )
}

fn upload_attachment(attachment: ChatAttachment) -> UploadChatAttachment {
    match attachment {
        ChatAttachment::Image(image) => UploadChatAttachment::Image(image),
        ChatAttachment::File(file) => UploadChatAttachment::File(file),
        ChatAttachment::AssistantSelection(selection) => {
            UploadChatAttachment::AssistantSelection(UploadChatAssistantSelectionAttachment {
                assistant_message_id: selection.assistant_message_id,
                text: selection.text,
            })
        }
    }
}

/// Synara `attachmentTitleSeed`
fn attachment_title_seed(attachment: &ChatAttachment) -> String {
    match attachment {
        ChatAttachment::Image(image) => image.name.clone(),
        ChatAttachment::File(file) => file.name.clone(),
        ChatAttachment::AssistantSelection(selection) => selection.text.clone(),
    }
}

/// Synara `buildPromptThreadTitleFallback` (chatThreads.ts:153)
pub(super) fn build_prompt_thread_title_fallback(message: &str) -> String {
    let words: Vec<String> = title_words(message).into_iter().take(MAX_CHAT_THREAD_TITLE_WORDS).collect();
    if words.is_empty() {
        return GENERIC_CHAT_THREAD_TITLE.to_owned();
    }
    truncate_chat_thread_title(&words.join(" "))
}

/// Cascade: a message the bridge may run as a command of its own (`/review`), which no turn at work can take in: a `/` and a
/// name, as the app reads one (`ChatCommand.parse`), so a path (`/Users/me/a.swift fails`) is words.
fn runs_as_command(text: &str) -> bool {
    let Some(rest) = text.trim_start().strip_prefix('/') else { return false };
    let name = &rest[..rest.find(char::is_whitespace).unwrap_or(rest.len())];
    let mut chars = name.chars();
    chars.next().is_some_and(|c| c.is_ascii_alphabetic()) && chars.all(|c| c.is_alphanumeric() || matches!(c, '_' | ':' | '-' | '.'))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_first_message_names_the_thread() {
        assert_eq!(build_prompt_thread_title_fallback("  Fix the (flaky) build, please! Now and then  "), "Fix the flaky build please Now");
        assert_eq!(build_prompt_thread_title_fallback("   "), "New thread");
        let long = "Supercalifragilisticexpialidocious ".repeat(3);
        assert_eq!(build_prompt_thread_title_fallback(&long).chars().count(), 63);
    }
}
