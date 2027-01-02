//! The chat engine: one task that owns every thread, every provider session and the database,
//! and the [`ChatEngine`] handle the backend holds. Ported from Synara's orchestration engine and
//! `ProviderService.ts`, reduced to what a single-user app needs; the per-event reactions of
//! `ProviderCommandReactor.ts` and `CheckpointReactor.ts` are in [`super::reactor`].
//!
//! Every command, a client's or the server's own, goes through one pipeline: the decider turns it
//! into events, each is numbered with the thread's next `sequence` and projected, ingestion hears
//! the ones it listens to (and its commands go through the pipeline first), the reactor reacts,
//! and the thread is saved and the events published. A provider call never blocks the task: it
//! runs in a task of its own and its answer comes back as a message.
//!
//! Synara keeps an event store and replays it; here the read model is what is stored (see
//! SYNARA.md), and each thread's last sequence with it. Streaming assistant text is saved at most
//! every [`STREAMING_SAVE_INTERVAL`] per thread and published at once; everything else is saved
//! before it is published.

use std::{
    collections::{HashMap, HashSet, VecDeque},
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use anyhow::{anyhow, Context, Result};
use serde::Serialize;
use serde_json::{json, Value};
use tokio::{
    sync::{mpsc, oneshot},
    time::Instant,
};

use crate::{
    checkpointing::{
        diff_query::{get_full_thread_diff, get_turn_diff, CheckpointDiffError},
        CheckpointStore, GitRunner, ProcessGit,
    },
    contracts::{
        base::{now_iso, CheckpointRef, MessageId, ThreadId, TurnId},
        orchestration::*,
        provider::{ProviderTurnStartResult, ProviderSendTurnInput},
        provider_runtime::{ProviderRuntimeEvent, ProviderRuntimeEventBody},
    },
    persistence::store::{ChatStore, ProviderSessionRecord},
    provider::{
        adapter::{
            ProviderAdapter, ProviderAdapterCapabilities, ProviderModel, ProviderSessionHandle,
            PROVIDER_ADAPTER_RUNTIME_EVENT_BUFFER_CAPACITY,
        },
        attachment_projection::{
            attachment_relative_path, resolve_attachment_path_by_id, resolve_attachment_relative_path, StoredAttachment,
        },
        acp::AcpAgent,
        driver::ChatDriver,
        process::Spawner,
    },
    text_generation::TextGeneration,
};

use super::{
    decider::{command_thread_id, decide, decide_fork_create, DecideError},
    fork_thread_title::ForkLineageThread,
    handoff::TranscriptBootstrap,
    ingestion::{
        ensure_subagent_thread_command, local_subagent_thread_id, native_child_budget_key, native_child_overflow_command,
        subagent_routing, IngestionEnvironment, ProviderRuntimeIngestion, SubagentIdentity,
    },
    projector::project,
};

/// How often a thread's streaming assistant text is saved while it streams.
pub const STREAMING_SAVE_INTERVAL: Duration = Duration::from_millis(250);
/// How many threads the engine keeps in memory beyond those with work in flight; the least
/// recently used idle one is let go past it, and read again from `chat.db` when next needed.
pub const MAX_IDLE_THREADS_IN_MEMORY: usize = 32;
/// How long a chat's CLI is kept with nothing asked of the chat: no turn at work, nothing queued, and no read or command
/// from any device. It is then stopped as Stop does, and the next message resumes its conversation.
pub const IDLE_SESSION_STOP: Duration = Duration::from_secs(30 * 60);

/// What the engine needs from its host.
pub struct ChatEngineConfig {
    /// Where `chat.db` and `attachments/` live.
    pub data_dir: PathBuf,
    /// How provider CLIs are started.
    pub spawner: Arc<dyn Spawner>,
    /// The providers; `None` is Claude and Codex, reading attachments from `data_dir/attachments`.
    pub adapters: Option<Vec<Arc<dyn ProviderAdapter>>>,
    /// Hears every [`ChatEngineEvent`], on the engine's task: it must not block.
    pub publish: Arc<dyn Fn(ChatEngineEvent) + Send + Sync>,
    /// How checkpoints run git; `None` is the `git` on `PATH`.
    pub git: Option<Arc<dyn GitRunner>>,
    /// What generates a chat's title from its first message; `None` keeps the first-message
    /// fallback title (`text_generation.rs`).
    pub text_generation: Option<Arc<dyn TextGeneration>>,
    /// The MCP server each chat's CLI is given; `None` gives none.
    pub agent_gateway: Option<Arc<dyn crate::agent_gateway::AgentGateway>>,
}

impl ChatEngineConfig {
    /// The production configuration: real processes, Claude and Codex, the `git` on `PATH`.
    pub fn new(data_dir: impl Into<PathBuf>, publish: Arc<dyn Fn(ChatEngineEvent) + Send + Sync>) -> Self {
        Self {
            data_dir: data_dir.into(),
            spawner: Arc::new(crate::provider::process::ProcessSpawner),
            adapters: None,
            publish,
            git: None,
            text_generation: None,
            agent_gateway: None,
        }
    }
}

/// What the engine tells its host.
#[derive(Clone, Debug, Serialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum ChatEngineEvent {
    /// Events a thread took, in order, each with its `sequence`. A client that sees a gap in the
    /// sequence reads the thread again.
    #[serde(rename_all = "camelCase")]
    Thread { thread_id: ThreadId, events: Vec<OrchestrationEvent> },
    /// A thread's list-level fields changed.
    #[serde(rename_all = "camelCase")]
    Shell { shell: OrchestrationThreadShell },
    /// A thread was deleted.
    #[serde(rename_all = "camelCase")]
    Removed { thread_id: ThreadId },
}

/// What a dispatched command did.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DispatchResult {
    /// The thread's last event sequence once the command and what it set off were applied.
    pub sequence: u64,
}

/// Why a command was not applied.
#[derive(Debug)]
pub enum ChatError {
    /// The command breaks an invariant; the text is the decider's.
    Invalid(String),
    /// The engine could not do it.
    Internal(anyhow::Error),
}

impl std::fmt::Display for ChatError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Invalid(detail) => f.write_str(detail),
            Self::Internal(error) => write!(f, "{error:#}"),
        }
    }
}

impl std::error::Error for ChatError {}

/// A provider the engine can run.
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderInfo {
    pub provider: ProviderKind,
    pub capabilities: ProviderAdapterCapabilities,
    pub models: Vec<ProviderModel>,
}

enum Request {
    Dispatch { command: ClientThreadCommand, reply: oneshot::Sender<Result<DispatchResult, ChatError>> },
    Thread { thread_id: ThreadId, reply: oneshot::Sender<Result<Option<OrchestrationThread>>> },
    /// Reads what it needs of a thread (`None` for one never made or deleted) where it is, rather than a copy of it all.
    ReadThread { thread_id: ThreadId, read: Box<dyn FnOnce(Result<Option<&OrchestrationThread>>) + Send> },
    ThreadSequence { thread_id: ThreadId, reply: oneshot::Sender<Result<u64>> },
    ThreadDetail { thread_id: ThreadId, reply: oneshot::Sender<Result<Option<(OrchestrationThread, u64)>>> },
    Shells { project: Option<String>, reply: oneshot::Sender<Result<Vec<OrchestrationThreadShell>>> },
    ShellSnapshot { reply: oneshot::Sender<Result<OrchestrationShellSnapshot>> },
    Conversations { reply: oneshot::Sender<Result<HashSet<String>>> },
    RunningTurn { thread_id: ThreadId, reply: oneshot::Sender<Result<Option<TurnId>>> },
    LiveTurnPatch {
        thread_id: ThreadId,
        turn_id: TurnId,
        checkpoint_ref: crate::contracts::base::CheckpointRef,
        reply: oneshot::Sender<Option<String>>,
    },
    AppendTurnActivity {
        thread_id: ThreadId,
        turn_id: TurnId,
        command_id: crate::contracts::base::CommandId,
        activity: OrchestrationThreadActivity,
        reply: oneshot::Sender<Result<(), ChatError>>,
    },
    IdleSessionStop { after: Duration },
    Shutdown { reply: oneshot::Sender<()> },
}

/// The handle to the engine. Cloning it is cheap; the engine runs until [`ChatEngine::shutdown`]
/// or until every handle is dropped.
#[derive(Clone)]
pub struct ChatEngine {
    requests: mpsc::UnboundedSender<Request>,
    /// The engine's store, for reads that change nothing: Cascade's search.
    store: ChatStore,
    checkpoints: Arc<CheckpointStore>,
    adapters: Arc<Vec<Arc<dyn ProviderAdapter>>>,
    attachments_dir: PathBuf,
}

impl ChatEngine {
    /// Opens `data_dir/chat.db`, settles the sessions a previous run left running (no CLI
    /// outlives the engine) and starts the engine's task.
    pub async fn start(config: ChatEngineConfig) -> Result<ChatEngine> {
        let attachments_dir = config.data_dir.join("attachments");
        let store = ChatStore::open(&config.data_dir.join("chat.db"))?;
        let adapters: Vec<Arc<dyn ProviderAdapter>> = config.adapters.unwrap_or_else(|| {
            [AcpAgent::Claude, AcpAgent::Codex].into_iter()
                .map(|agent| Arc::new(ChatDriver::new(agent, &attachments_dir)) as Arc<dyn ProviderAdapter>)
                .collect()
        });
        let live_diff: HashSet<String> = adapters
            .iter()
            .filter(|a| a.capabilities().supports_live_turn_diff_patch)
            .map(|a| a.provider().as_str().to_owned())
            .collect();
        let ingestion = ProviderRuntimeIngestion::with_environment(IngestionEnvironment {
            is_git_repo: Box::new(|thread| resolve_cwd(thread).ok().is_some_and(|cwd| is_inside_git_work_tree(Path::new(&cwd)))),
            supports_live_turn_diff_patch: Box::new(move |provider| live_diff.contains(provider.as_str())),
        });
        let checkpoints = Arc::new(CheckpointStore::new(config.git.unwrap_or_else(|| Arc::new(ProcessGit))));
        let (sink, runtime) = mpsc::channel(PROVIDER_ADAPTER_RUNTIME_EVENT_BUFFER_CAPACITY);
        let (internal, internal_inbox) = mpsc::unbounded_channel();
        let (requests, inbox) = mpsc::unbounded_channel();
        let mut actor = Actor {
            store: store.clone(),
            publish: config.publish,
            spawner: config.spawner,
            adapters: adapters.iter().map(|a| (a.provider(), a.clone())).collect(),
            checkpoints: checkpoints.clone(),
            ingestion,
            sink,
            internal,
            entries: HashMap::new(),
            sessions: HashMap::new(),
            generations: HashMap::new(),
            text_generation: config.text_generation,
            agent_gateway: config.agent_gateway,
            idle_stop: IDLE_SESSION_STOP,
        };
        actor.settle_after_restart().await.context("settle the sessions of the last run")?;
        tokio::spawn(actor.run(inbox, internal_inbox, runtime));
        Ok(ChatEngine { requests, store, checkpoints, adapters: Arc::new(adapters), attachments_dir })
    }

    /// Cascade's search of the chats' messages (`ChatStore::search_messages`).
    pub async fn search_messages(&self, fts: String, likes: Vec<String>, threads: Vec<String>, limit: usize) -> Result<Vec<(String, String, f64)>> {
        self.store.search_messages(fts, likes, threads, limit).await
    }

    /// The last message in each chat, for Cascade's sidebar (`ChatStore::latest_messages`).
    pub async fn latest_messages(&self, threads: Vec<String>) -> Result<Vec<(String, String, Option<String>)>> {
        self.store.latest_messages(threads).await
    }

    async fn ask<T>(&self, request: impl FnOnce(oneshot::Sender<T>) -> Request) -> Result<T> {
        let (reply, answer) = oneshot::channel();
        self.requests.send(request(reply)).map_err(|_| anyhow!("the chat engine has stopped"))?;
        answer.await.map_err(|_| anyhow!("the chat engine stopped before it answered"))
    }

    /// Applies a client's command and everything it sets off that can be done at once; provider
    /// calls carry on in the background and report through [`ChatEngineEvent`]s.
    pub async fn dispatch(&self, command: ClientThreadCommand) -> Result<DispatchResult, ChatError> {
        self.ask(|reply| Request::Dispatch { command, reply }).await.map_err(ChatError::Internal)?
    }

    /// The whole thread, or `None` for one never made or deleted.
    pub async fn thread(&self, thread_id: ThreadId) -> Result<Option<OrchestrationThread>> {
        self.ask(|reply| Request::Thread { thread_id, reply }).await?
    }

    /// What `read` takes from the thread, or `None` for one never made or deleted: a field or two without copying the whole
    /// conversation.
    pub async fn read_thread<R: Send + 'static>(
        &self,
        thread_id: ThreadId,
        read: impl FnOnce(&OrchestrationThread) -> R + Send + 'static,
    ) -> Result<Option<R>> {
        self.ask(|reply: oneshot::Sender<Result<Option<R>>>| Request::ReadThread {
            thread_id,
            read: Box::new(move |thread| {
                let _ = reply.send(thread.map(|thread| thread.map(read)));
            }),
        })
        .await?
    }

    /// Check a client's cursor without cloning or loading a conversation.
    pub async fn thread_sequence(&self, thread_id: ThreadId) -> Result<u64> {
        self.ask(|reply| Request::ThreadSequence { thread_id, reply }).await?
    }

    /// The whole thread with the sequence of the last event it includes, or `None` for one never
    /// made or deleted: what a client applies before the events that follow it.
    pub async fn thread_detail(&self, thread_id: ThreadId) -> Result<Option<(OrchestrationThread, u64)>> {
        self.ask(|reply| Request::ThreadDetail { thread_id, reply }).await?
    }

    /// How long an idle chat's CLI is kept ([`IDLE_SESSION_STOP`] unless told otherwise).
    pub fn stop_idle_sessions_after(&self, after: Duration) {
        let _ = self.requests.send(Request::IdleSessionStop { after });
    }

    /// Threads not deleted, newest first; `project` as [`ChatStore::list_shells`] takes it.
    pub async fn shells(&self, project: Option<String>) -> Result<Vec<OrchestrationThreadShell>> {
        self.ask(|reply| Request::Shells { project, reply }).await?
    }

    /// The providers this engine runs, with what they can do and the models they offer.
    pub async fn providers(&self) -> Vec<ProviderInfo> {
        self.adapters
            .iter()
            .map(|adapter| ProviderInfo {
                provider: adapter.provider(),
                capabilities: adapter.capabilities(),
                models: adapter.models(),
            })
            .collect()
    }

    /// What `provider`'s adapter can do, when this engine runs it.
    pub fn capabilities(&self, provider: ProviderKind) -> Option<ProviderAdapterCapabilities> {
        self.adapters.iter().find(|adapter| adapter.provider() == provider).map(|adapter| adapter.capabilities())
    }

    /// Keeps an upload as `attachments/<id><ext>`, where the adapters look for it, and returns the
    /// attachment a `thread.turn.start` names it by.
    pub async fn save_attachment(
        &self,
        thread: ThreadId,
        name: String,
        mime_type: String,
        bytes: Vec<u8>,
    ) -> Result<ChatAttachment> {
        let size_bytes = bytes.len() as u64;
        let is_image = mime_type.to_ascii_lowercase().starts_with("image/");
        let limit = if is_image { PROVIDER_SEND_TURN_MAX_IMAGE_BYTES } else { PROVIDER_SEND_TURN_MAX_FILE_BYTES };
        if size_bytes > limit {
            anyhow::bail!("'{name}' is larger than the {limit} bytes an attachment may be.");
        }
        let safe_thread = to_safe_thread_attachment_segment(thread.as_str())
            .with_context(|| format!("thread '{thread}' cannot name an attachment"))?;
        let id = format!("{safe_thread}-{}", uuid::Uuid::new_v4());
        let attachment = if is_image {
            ChatAttachment::Image(ChatImageAttachment { id, name, mime_type, size_bytes })
        } else {
            ChatAttachment::File(ChatFileAttachment { id, name, mime_type, size_bytes })
        };
        let stored = match &attachment {
            ChatAttachment::Image(image) => StoredAttachment::Image(image),
            ChatAttachment::File(file) => StoredAttachment::File(file),
            ChatAttachment::AssistantSelection(_) => unreachable!("made above"),
        };
        let path = resolve_attachment_relative_path(&self.attachments_dir, &attachment_relative_path(stored))
            .context("the attachment's path leaves the attachments folder")?;
        tokio::task::spawn_blocking(move || -> Result<()> {
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent)?;
            }
            std::fs::write(&path, bytes).with_context(|| format!("write {}", path.display()))
        })
        .await??;
        Ok(attachment)
    }

    /// Synara `attachments` HTTP read, as a call: the file a saved attachment's id names, and its
    /// bytes. `None` for an id that is not an attachment id
    /// ([`crate::provider::attachment_projection::is_attachment_id`]), for no such file, or for
    /// one larger than an attachment may be.
    pub async fn read_attachment(&self, id: String) -> Result<Option<(PathBuf, Vec<u8>)>> {
        let dir = self.attachments_dir.clone();
        tokio::task::spawn_blocking(move || -> Result<Option<(PathBuf, Vec<u8>)>> {
            let Some(path) = resolve_attachment_path_by_id(&dir, &id) else { return Ok(None) };
            let size = std::fs::metadata(&path)?.len();
            if size > PROVIDER_SEND_TURN_MAX_FILE_BYTES.max(PROVIDER_SEND_TURN_MAX_IMAGE_BYTES) {
                return Ok(None);
            }
            let bytes = std::fs::read(&path).with_context(|| format!("read {}", path.display()))?;
            Ok(Some((path, bytes)))
        })
        .await?
    }

    /// Synara `orchestration.getTurnDiff` (`CheckpointDiffQuery.getTurnDiff`).
    pub async fn turn_diff(&self, input: OrchestrationGetTurnDiffInput) -> Result<ThreadTurnDiff, CheckpointDiffError> {
        let thread = self.thread(input.thread_id.clone()).await.map_err(|e| CheckpointDiffError::Failed(format!("{e:#}")))?;
        // A running turn's live revision is read from the patch the provider streamed for it.
        let live = thread
            .as_ref()
            .and_then(|t| t.checkpoints.iter().find(|c| c.checkpoint_turn_count == input.to_turn_count))
            .filter(|c| c.checkpoint_ref.as_str().starts_with("provider-diff:"))
            .map(|c| (c.turn_id.clone(), c.checkpoint_ref.clone()));
        let live_patch = match live {
            Some((turn_id, checkpoint_ref)) => {
                let patch = self
                    .ask(|reply| Request::LiveTurnPatch {
                        thread_id: input.thread_id.clone(),
                        turn_id: turn_id.clone(),
                        checkpoint_ref: checkpoint_ref.clone(),
                        reply,
                    })
                    .await
                    .map_err(|e| CheckpointDiffError::Failed(format!("{e:#}")))?;
                patch.map(|patch| (turn_id, checkpoint_ref, patch))
            }
            None => None,
        };
        get_turn_diff(&self.checkpoints, thread.as_ref(), &input, |turn_id, checkpoint_ref| {
            live_patch
                .as_ref()
                .filter(|(turn, reference, _)| turn == turn_id && reference == checkpoint_ref)
                .map(|(_, _, patch)| patch.clone())
        })
        .await
    }

    /// Synara `orchestration.getFullThreadDiff` (`CheckpointDiffQuery.getFullThreadDiff`).
    pub async fn full_thread_diff(
        &self,
        input: OrchestrationGetFullThreadDiffInput,
    ) -> Result<ThreadTurnDiff, CheckpointDiffError> {
        let thread = self.thread(input.thread_id.clone()).await.map_err(|e| CheckpointDiffError::Failed(format!("{e:#}")))?;
        get_full_thread_diff(&self.checkpoints, thread.as_ref(), &input).await
    }

    /// Synara `orchestration.getShellSnapshot`: every thread's shell (archived ones included,
    /// newest first). Sequences are per thread here, so `snapshotSequence` is their sum, which
    /// grows whenever any thread takes an event.
    pub async fn shell_snapshot(&self) -> Result<OrchestrationShellSnapshot> {
        self.ask(|reply| Request::ShellSnapshot { reply }).await?
    }

    /// Cascade: the ids of every provider conversation a chat holds (`provider_sessions`), so
    /// the backend never takes one of them for a terminal session's agent's.
    pub async fn chat_conversations(&self) -> Result<HashSet<String>> {
        self.ask(|reply| Request::Conversations { reply }).await?
    }

    /// The turn the thread runs now (its latest turn, while `running`), or `None`: what Synara's
    /// agent gateway binds a tool call's write authority to (`mcpTransport.ts`
    /// `callerWriteAuthority`).
    pub async fn running_turn(&self, thread_id: ThreadId) -> Result<Option<TurnId>> {
        self.ask(|reply| Request::RunningTurn { thread_id, reply }).await?
    }

    /// Appends `activity` to the thread for `turn_id`, as Synara's gateway does with
    /// `thread.activity.append` once `assertCallerTurnActive` holds: refused unless that turn is
    /// still the thread's running one, checked on the engine's task with the append, so a turn
    /// that ended meanwhile gains no row. An activity of the same id already on the thread is an
    /// identical retry, and succeeds without a second event (Synara's command-identity collision).
    pub async fn append_turn_activity(
        &self,
        thread_id: ThreadId,
        turn_id: TurnId,
        command_id: crate::contracts::base::CommandId,
        activity: OrchestrationThreadActivity,
    ) -> Result<(), ChatError> {
        self.ask(|reply| Request::AppendTurnActivity { thread_id, turn_id, command_id, activity, reply })
            .await
            .map_err(ChatError::Internal)?
    }

    /// Stops every provider session and saves what is unsaved; the engine then stops.
    pub async fn shutdown(&self) {
        let _ = self.ask(|reply| Request::Shutdown { reply }).await;
    }
}

/// What a provider call or a git operation running beside the engine reports back.
pub(super) enum Internal {
    TurnSent {
        thread_id: ThreadId,
        generation: String,
        payload: ThreadTurnStartRequestedPayload,
        native_steer: bool,
        retried: bool,
        /// The recap the turn carried, for a conversation that lacked the chat's history.
        recap: Option<TranscriptBootstrap>,
        /// A command the agent runs bare (a review, `/compact`, Codex's `/init`): it carried none of
        /// the chat's pending knowledge, which goes with the next turn.
        bare: bool,
        result: Result<ProviderTurnStartResult, String>,
    },
    /// `generation` is the session the interrupt went to and `latest_turn` the thread's latest
    /// turn when it was asked: an outcome is fenced to that target (3f55b77ef).
    Interrupted {
        thread_id: ThreadId,
        turn_id: Option<TurnId>,
        generation: Option<String>,
        latest_turn: Option<TurnId>,
        outcome: CallOutcome,
    },
    Responded { thread_id: ThreadId, approval: bool, request_id: String, command_id: Option<String>, error: String },
    /// `interrupt` is the interrupt failure a Stop held back while the stop could still retire
    /// the session (b1dca5b25): reported only now that it could not.
    StopFailed { thread_id: ThreadId, detail: String, interrupt: Option<InterruptFailure> },
    CheckpointCaptured(CapturedCheckpoint),
    Reverted { thread_id: ThreadId, turn_count: u64, result: Result<RevertOutcome, String> },
    /// A files-scope undo finished; on success, the checkpoint whose changes were taken back.
    FilesUndone { thread_id: ThreadId, turn_count: u64, result: Result<OrchestrationCheckpointSummary, String> },
    /// The edit's restore checkpoint was looked for in git before anything was reset.
    EditChecked { thread_id: ThreadId, restore: EditRestore, result: Result<(), String> },
    EditRestored { thread_id: ThreadId, edit: PendingEdit, result: Result<(), String> },
    /// A first-turn title was generated (or not) for a thread whose title was `expected`.
    TitleGenerated { thread_id: ThreadId, expected: String, result: Result<String, String> },
}

/// How a bounded provider call ended (Synara `runBoundedProviderCall`).
pub(super) enum CallOutcome {
    Ok,
    TimedOut,
    Failed(String),
}

/// A `provider.turn.interrupt.failed` row a Stop has not reported yet.
pub(super) struct InterruptFailure {
    pub detail: String,
    pub turn_id: Option<TurnId>,
}

pub(super) struct CapturedCheckpoint {
    pub thread_id: ThreadId,
    pub turn_id: TurnId,
    pub turn_count: u64,
    pub checkpoint_ref: CheckpointRef,
    pub status: OrchestrationCheckpointStatus,
    pub files: Vec<OrchestrationCheckpointFile>,
    pub failure: Option<String>,
    pub completed_at: crate::contracts::base::IsoDateTime,
}

pub(super) struct RevertOutcome {
    pub rolled_back_turns: u64,
    pub cwd: PathBuf,
    pub obsolete_refs: Vec<CheckpointRef>,
}

/// An edit-and-resend waiting for its workspace restore.
pub(super) struct PendingEdit {
    pub payload: ThreadMessageEditResendRequestedPayload,
    pub original: OrchestrationMessage,
}

/// One turn a revert or an edit takes back: its changes run from its start (`start`, or the
/// turn before's end, `previous`, when the start was not kept) to its end.
#[derive(Clone, Debug)]
pub(super) struct TurnTakeBack {
    pub turn_count: u64,
    pub start: CheckpointRef,
    pub previous: Option<CheckpointRef>,
    pub end: CheckpointRef,
}

/// What an edit-and-resend takes back, once its turns' changes are known to reverse: each turn's
/// `(from, to)`, newest first.
pub(super) struct EditRestore {
    pub edit: PendingEdit,
    pub cwd: PathBuf,
    pub ranges: Vec<(CheckpointRef, CheckpointRef)>,
    pub target_count: u64,
}

/// A queued turn that has been handed to the provider and not yet finished (Synara's pending
/// queued dispatch reservation): the next one waits for it.
pub(super) struct Reservation {
    pub message_id: MessageId,
    pub turn_id: Option<TurnId>,
}

/// One thread as the engine holds it.
pub(super) struct Entry {
    /// The thread as it is now (`None` before `thread.created`).
    pub thread: Option<OrchestrationThread>,
    /// The thread as last saved.
    pub saved: Option<OrchestrationThread>,
    pub sequence: u64,
    pub runtime_sequence: u64,
    /// Projected since the last save.
    pub dirty: bool,
    /// When the unsaved streaming text must be saved.
    pub flush_at: Option<Instant>,
    /// The shell last published.
    pub shell: Option<OrchestrationThreadShell>,
    /// What resumes the provider's conversation.
    pub record: Option<ProviderSessionRecord>,
    /// A fork whose own first session has bound (`fork_bindings`): its conversation is its own
    /// for good, even once `record` is cleared, and its source's is never forked again. For a chat
    /// that started with another conversation's knowledge (`knowledge`), that a turn of it has
    /// completed: the knowledge is used up for good.
    pub fork_bound: bool,
    /// Cascade: what the chat started knowing from another agent conversation, which its session
    /// forks or its turn recaps until a turn of it completes (`knowledge_sources`).
    pub knowledge: Option<ThreadKnowledgeSource>,
    /// Cascade: the chat's provider conversation now carries `knowledge`: a turn that carried it
    /// (forked or recapped) started in it. Cleared with the conversation, so a chat whose
    /// conversation is reset before a turn completed takes the knowledge again.
    pub knowledge_applied: bool,
    /// Synara's queued turn promotions, in order.
    pub queue: VecDeque<ThreadTurnQueuedPayload>,
    pub reservation: Option<Reservation>,
    /// The message the last turn was started from (Synara `pendingMessageId`).
    pub turn_message: Option<(TurnId, MessageId)>,
    /// Terminal turn ids seen while the reservation was not yet bound to its turn.
    pub terminal_before_bind: HashSet<TurnId>,
    /// Serializes a thread's turn starts and checkpoint captures (Synara's thread lease).
    pub lease: Arc<tokio::sync::Mutex<()>>,
    /// When the thread was last loaded or used, for letting idle ones go.
    pub last_used: Instant,
    /// An edit-and-resend is checking or restoring the workspace: turn starts wait for it.
    pub edit_in_flight: bool,
    /// Turn starts that arrived while an edit was in flight, started when it ends.
    pub deferred_turn_starts: Vec<(OrchestrationEvent, ThreadTurnStartRequestedPayload)>,
    /// Cascade: the interaction mode the turn at work was started in. A message sent in another (Plan turned on meanwhile)
    /// waits for that turn rather than steering into it, as a steer carries no mode.
    pub turn_interaction: Option<ProviderInteractionMode>,
    /// A first-turn title being generated: the title it may replace. Any title set meanwhile
    /// clears it, and the generated one is then dropped.
    pub title_generation: Option<String>,
}

/// A provider session the engine started.
pub(super) struct LiveSession {
    pub handle: ProviderSessionHandle,
    pub generation: String,
    pub provider: ProviderKind,
    pub cwd: String,
    pub runtime_mode: RuntimeMode,
    pub model_selection: ModelSelection,
    pub provider_options: Option<ProviderStartOptions>,
    /// The CLI started a conversation that knows nothing of the chat so far, and why, until a turn
    /// has told it. Its cursor is not recorded meanwhile, so a session that ends first is followed
    /// by one that starts anew and is told, not by one that resumes the empty conversation.
    pub lacks_history: Option<HistoryLoss>,
}

/// Synara `ProviderContextLifecycleReason`, those Cascade can tell.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum HistoryLoss {
    /// A revert, an edit or a rollback took back what the provider's conversation still held.
    ConversationRebuilt,
    /// The conversation is not there to resume.
    NativeResumeFailed,
    /// The chat never had one of its own: a fork whose source could not be forked.
    FreshSession,
}

impl HistoryLoss {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ConversationRebuilt => "conversation-rebuilt",
            Self::NativeResumeFailed => "native-resume-failed",
            Self::FreshSession => "fresh-session",
        }
    }
}

/// What one unit of work did to one thread, to save and publish when it ends.
pub(super) struct Ctx {
    pub thread_id: ThreadId,
    pub events: Vec<OrchestrationEvent>,
    pub record: Option<Option<ProviderSessionRecord>>,
}

impl Ctx {
    pub fn new(thread_id: ThreadId) -> Self {
        Self { thread_id, events: Vec::new(), record: None }
    }
}

pub(super) struct Actor {
    pub store: ChatStore,
    pub publish: Arc<dyn Fn(ChatEngineEvent) + Send + Sync>,
    pub spawner: Arc<dyn Spawner>,
    pub adapters: HashMap<ProviderKind, Arc<dyn ProviderAdapter>>,
    pub checkpoints: Arc<CheckpointStore>,
    pub ingestion: ProviderRuntimeIngestion,
    pub sink: mpsc::Sender<ProviderRuntimeEvent>,
    pub internal: mpsc::UnboundedSender<Internal>,
    pub entries: HashMap<ThreadId, Entry>,
    pub sessions: HashMap<ThreadId, LiveSession>,
    /// The lifecycle generation of the session each thread last started: events of an older
    /// one are dropped (Synara's lifecycle-generation guard).
    pub generations: HashMap<ThreadId, String>,
    pub text_generation: Option<Arc<dyn TextGeneration>>,
    pub agent_gateway: Option<Arc<dyn crate::agent_gateway::AgentGateway>>,
    /// How long a chat's CLI is kept with nothing asked of the chat.
    pub idle_stop: Duration,
}

impl Actor {
    async fn run(
        mut self,
        mut requests: mpsc::UnboundedReceiver<Request>,
        mut internal: mpsc::UnboundedReceiver<Internal>,
        mut runtime: mpsc::Receiver<ProviderRuntimeEvent>,
    ) {
        let shutdown_reply = loop {
            let deadline = self.entries.values().filter_map(|e| e.flush_at).min();
            let flush = async move {
                match deadline {
                    Some(deadline) => tokio::time::sleep_until(deadline).await,
                    None => std::future::pending().await,
                }
            };
            // One timer for every CLI: the one left alone longest.
            let idle = self.sessions.keys().filter_map(|id| self.entries.get(id)).map(|e| e.last_used + self.idle_stop).min();
            let idle = async move {
                match idle {
                    Some(deadline) => tokio::time::sleep_until(deadline).await,
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                request = requests.recv() => match request {
                    None => break None,
                    Some(Request::Shutdown { reply }) => break Some(reply),
                    Some(request) => self.on_request(request).await,
                },
                Some(message) = internal.recv() => self.on_internal(message).await,
                Some(event) = runtime.recv() => self.on_runtime(event).await,
                _ = flush => self.flush_due().await,
                _ = idle => self.stop_idle_sessions().await,
            }
            self.evict_idle();
        };
        self.stop_all_sessions().await;
        self.flush_all().await;
        if let Some(reply) = shutdown_reply {
            let _ = reply.send(());
        }
    }

    async fn on_request(&mut self, request: Request) {
        match request {
            Request::Dispatch { command, reply } => {
                let _ = reply.send(self.dispatch(command).await);
            }
            Request::Thread { thread_id, reply } => {
                self.touch(&thread_id);
                let answer = match self.entries.get(&thread_id) {
                    Some(entry) => Ok(entry.thread.clone().filter(|t| t.deleted_at.is_none())),
                    None => self.store.load_thread(thread_id).await,
                };
                let _ = reply.send(answer);
            }
            Request::ReadThread { thread_id, read } => {
                self.touch(&thread_id);
                match self.entries.get(&thread_id) {
                    Some(entry) => read(Ok(entry.thread.as_ref().filter(|t| t.deleted_at.is_none()))),
                    None => match self.store.load_thread(thread_id).await {
                        Ok(thread) => read(Ok(thread.as_ref())),
                        Err(error) => read(Err(error)),
                    },
                }
            }
            Request::ThreadSequence { thread_id, reply } => {
                self.touch(&thread_id);
                let sequence = match self.entries.get(&thread_id) {
                    Some(entry) => Ok(entry.sequence),
                    None => self.store.thread_sequence(thread_id).await,
                };
                let _ = reply.send(sequence);
            }
            Request::ThreadDetail { thread_id, reply } => {
                self.touch(&thread_id);
                let answer = match self.entries.get(&thread_id) {
                    Some(entry) => Ok(entry.thread.clone().filter(|t| t.deleted_at.is_none()).map(|t| (t, entry.sequence))),
                    None => self.load_detail(thread_id).await,
                };
                let _ = reply.send(answer);
            }
            Request::Shells { project, reply } => {
                self.flush_all().await;
                let _ = reply.send(self.store.list_shells(project).await);
            }
            Request::ShellSnapshot { reply } => {
                self.flush_all().await;
                let snapshot = async {
                    let threads = self.store.list_shells(None).await?;
                    // One read for every thread's sequence, not one per thread on the actor.
                    let stored = self.store.thread_sequences().await?;
                    let snapshot_sequence = threads
                        .iter()
                        .map(|thread| match self.entries.get(&thread.id) {
                            Some(entry) => entry.sequence,
                            None => stored.get(&thread.id).copied().unwrap_or(0),
                        })
                        .sum();
                    Ok(OrchestrationShellSnapshot {
                        snapshot_sequence,
                        spaces: Vec::new(),
                        projects: Vec::new(),
                        threads,
                        updated_at: now_iso(),
                    })
                }
                .await;
                let _ = reply.send(snapshot);
            }
            Request::Conversations { reply } => {
                let _ = reply.send(self.store.provider_conversation_ids().await);
            }
            Request::RunningTurn { thread_id, reply } => {
                let running = |thread: &OrchestrationThread| {
                    thread
                        .latest_turn
                        .as_ref()
                        .filter(|turn| thread.deleted_at.is_none() && turn.state == OrchestrationLatestTurnState::Running)
                        .map(|turn| turn.turn_id.clone())
                };
                let answer = match self.entries.get(&thread_id) {
                    Some(entry) => Ok(entry.thread.as_ref().and_then(running)),
                    None => self.store.load_thread(thread_id).await.map(|thread| thread.as_ref().and_then(running)),
                };
                let _ = reply.send(answer);
            }
            Request::LiveTurnPatch { thread_id, turn_id, checkpoint_ref, reply } => {
                let _ = reply.send(self.ingestion.live_turn_patch(&thread_id, &turn_id, &checkpoint_ref));
            }
            Request::AppendTurnActivity { thread_id, turn_id, command_id, activity, reply } => {
                let _ = reply.send(self.append_turn_activity(thread_id, turn_id, command_id, activity).await);
            }
            Request::IdleSessionStop { after } => self.idle_stop = after,
            Request::Shutdown { .. } => unreachable!("handled by the loop"),
        }
    }

    async fn dispatch(&mut self, command: ClientThreadCommand) -> Result<DispatchResult, ChatError> {
        let command = OrchestrationCommand::Client(command);
        let thread_id = command_thread_id(&command).clone();
        self.load(&thread_id).await.map_err(ChatError::Internal)?;
        // A subagent's thread follows its parent's agent; messaging a running subagent
        // (Synara's `steerSubagent`) is not ported, so nothing is sent from it.
        let is_send = matches!(
            &command,
            OrchestrationCommand::Client(ClientThreadCommand::TurnStart(_) | ClientThreadCommand::MessageEditAndResend(_))
        );
        if is_send && self.thread(&thread_id).is_some_and(|t| t.parent_thread_id.is_some()) {
            return Err(ChatError::Invalid("A subagent's thread is read-only: it follows its parent's agent.".into()));
        }
        let mut ctx = Ctx::new(thread_id.clone());
        let outcome = match &command {
            OrchestrationCommand::Client(ClientThreadCommand::ForkCreate(fork)) => {
                self.run_fork_create(&mut ctx, fork).await.map_err(ChatError::Internal)?
            }
            _ => self.run_command(&mut ctx, command.clone()),
        };
        // Cascade: a chat created with another conversation's knowledge says so in its timeline,
        // and keeps the knowledge for its first session once its own row is saved.
        let knowledge = match (&outcome, &command) {
            (Ok(()), OrchestrationCommand::Client(ClientThreadCommand::Create(create))) => create.knowledge_source.clone(),
            _ => None,
        };
        if let Some(source) = &knowledge {
            if let Some(entry) = self.entries.get_mut(&thread_id) {
                entry.knowledge = Some(source.clone());
            }
            self.append_knowledge_divider(&mut ctx, source);
        }
        let sequence = self.entries.get(&thread_id).map_or(0, |e| e.sequence);
        self.commit(ctx).await;
        if let Some(source) = &knowledge {
            if let Err(error) = self.store.set_knowledge_source(thread_id.clone(), source).await {
                tracing::warn!(thread = %thread_id, "chat: what the chat starts knowing could not be saved: {error:#}");
            }
        }
        self.forget_if_absent(&thread_id);
        if let (Ok(()), OrchestrationCommand::Client(client)) = (&outcome, &command) {
            // The thread itself took the command, and it is saved: a subtree that did not follow
            // is logged, not reported as the command failing.
            if let Err(error) = self.cascade_to_subagents(client).await {
                tracing::warn!(thread = %thread_id, "chat: subagent threads did not follow their parent: {error:#}");
            }
        }
        match outcome {
            Ok(()) => Ok(DispatchResult { sequence }),
            Err(error) => Err(ChatError::Invalid(error.to_string())),
        }
    }

    async fn append_turn_activity(
        &mut self,
        thread_id: ThreadId,
        turn_id: TurnId,
        command_id: crate::contracts::base::CommandId,
        activity: OrchestrationThreadActivity,
    ) -> Result<(), ChatError> {
        self.load(&thread_id).await.map_err(ChatError::Internal)?;
        let outcome = match self.thread(&thread_id).filter(|thread| thread.deleted_at.is_none()) {
            None => Err(ChatError::Invalid(format!("Thread '{thread_id}' does not exist."))),
            Some(thread) => {
                let running = thread
                    .latest_turn
                    .as_ref()
                    .is_some_and(|turn| turn.turn_id == turn_id && turn.state == OrchestrationLatestTurnState::Running);
                if !running {
                    Err(ChatError::Invalid("The turn is no longer active.".into()))
                } else if thread.activities.iter().any(|existing| existing.id == activity.id) {
                    Ok(None)
                } else {
                    Ok(Some(()))
                }
            }
        };
        let outcome = match outcome {
            Ok(Some(())) => {
                let mut ctx = Ctx::new(thread_id.clone());
                let command = InternalThreadCommand::ActivityAppend(ThreadActivityAppendCommand {
                    require_unarchived: None,
                    command_id,
                    thread_id: thread_id.clone(),
                    created_at: activity.created_at.clone(),
                    activity,
                });
                let outcome = self.run_command(&mut ctx, command.into()).map_err(|error| ChatError::Invalid(error.to_string()));
                self.commit(ctx).await;
                outcome
            }
            Ok(None) => Ok(()),
            Err(error) => Err(error),
        };
        self.forget_if_absent(&thread_id);
        outcome
    }

    /// Subagent threads are reached only through their parent, so archiving, restoring or deleting
    /// a thread does the same to its subagent subtree once the thread itself took it (Synara
    /// decider.ts:1497-1555 and `collectSubagentDescendants`). A child that refuses (already in
    /// that state) is skipped.
    async fn cascade_to_subagents(&mut self, command: &ClientThreadCommand) -> Result<()> {
        let (root, kind) = match command {
            ClientThreadCommand::Archive(c) => (&c.thread_id, "thread.archive"),
            ClientThreadCommand::Unarchive(c) => (&c.thread_id, "thread.unarchive"),
            ClientThreadCommand::Delete(c) => (&c.thread_id, "thread.delete"),
            _ => return Ok(()),
        };
        self.flush_all().await;
        let shells = self.store.list_shells(None).await?;
        let mut descendants: Vec<(ThreadId, bool)> = Vec::new();
        let mut queue = vec![root.clone()];
        let mut seen: HashSet<ThreadId> = HashSet::from([root.clone()]);
        while let Some(parent) = queue.pop() {
            for shell in shells.iter().filter(|t| t.parent_thread_id.as_ref() == Some(&parent)) {
                if seen.insert(shell.id.clone()) {
                    descendants.push((shell.id.clone(), shell.archived_at.is_some()));
                    queue.push(shell.id.clone());
                }
            }
        }
        for (child, archived) in descendants {
            let applies = match kind {
                "thread.archive" => !archived,
                "thread.unarchive" => archived,
                _ => true,
            };
            if !applies {
                continue;
            }
            if let Err(error) = self.load(&child).await {
                tracing::warn!(thread = %child, "chat: a subagent thread could not be read to follow its parent: {error:#}");
                continue;
            }
            let command: ClientThreadCommand = serde_json::from_value(serde_json::json!({
                "type": kind,
                "commandId": server_command_id("subagent-cascade"),
                "threadId": child,
            }))?;
            let mut ctx = Ctx::new(child.clone());
            if let Err(error) = self.run_command(&mut ctx, command.into()) {
                tracing::debug!(thread = %child, %error, "chat: a subagent thread did not follow its parent");
            }
            self.commit(ctx).await;
            self.forget_if_absent(&child);
        }
        Ok(())
    }

    /// A thread not in memory as stored, with its sequence.
    async fn load_detail(&self, thread_id: ThreadId) -> Result<Option<(OrchestrationThread, u64)>> {
        let Some(thread) = self.store.load_thread(thread_id.clone()).await? else {
            return Ok(None);
        };
        Ok(Some((thread, self.store.thread_sequence(thread_id).await?)))
    }

    /// Synara decides `thread.fork.create` against the whole read model: here the source thread
    /// and its project's threads (for the fork's title) are read first, then the fork is decided
    /// and its events go the way every command's do.
    async fn run_fork_create(&mut self, ctx: &mut Ctx, fork: &ThreadForkCreateCommand) -> Result<Result<(), DecideError>> {
        self.load(&fork.source_thread_id).await?;
        let source = self.thread(&fork.source_thread_id).cloned();
        self.forget_if_absent(&fork.source_thread_id);
        self.flush_all().await;
        let project_threads: Vec<ForkLineageThread> = self
            .store
            .list_shells(Some(fork.project_id.to_string()))
            .await?
            .into_iter()
            .map(|shell| ForkLineageThread {
                id: shell.id.to_string(),
                project_id: shell.project_id.to_string(),
                title: shell.title,
                fork_source_thread_id: shell.fork_source_thread_id.map(|id| id.to_string()),
            })
            .collect();
        let thread = self.entries.get(&ctx.thread_id).and_then(|e| e.thread.as_ref());
        match decide_fork_create(fork, thread, source.as_ref(), &project_threads) {
            Ok(events) => {
                self.apply_events(ctx, events);
                Ok(Ok(()))
            }
            Err(error) => Ok(Err(error)),
        }
    }

    /// Brings a thread into memory, with its sequence and its provider session record; for a fork
    /// that has no conversation of its own yet (no session of its own has ever bound), its source
    /// too, whose conversation the fork's first session forks (`ensure_session`).
    pub(super) async fn load(&mut self, thread_id: &ThreadId) -> Result<()> {
        self.load_one(thread_id).await?;
        let source = self
            .entries
            .get(thread_id)
            .filter(|entry| entry.record.is_none() && !entry.fork_bound)
            .and_then(|entry| entry.thread.as_ref())
            .and_then(|thread| thread.fork_source_thread_id.clone())
            .filter(|source| source != thread_id);
        if let Some(source) = source {
            match self.load_one(&source).await {
                Ok(()) => self.forget_if_absent(&source),
                Err(error) => tracing::warn!(thread = %source, "chat: a fork's source could not be read: {error:#}"),
            }
        }
        Ok(())
    }

    async fn load_one(&mut self, thread_id: &ThreadId) -> Result<()> {
        if let Some(entry) = self.entries.get_mut(thread_id) {
            entry.last_used = Instant::now();
            return Ok(());
        }
        let thread = self.store.load_thread(thread_id.clone()).await?;
        let sequence = self.store.thread_sequence(thread_id.clone()).await?;
        let record = self.store.provider_session(thread_id.clone()).await?;
        let knowledge = match thread.is_some() {
            true => self.store.knowledge_source(thread_id.clone()).await.unwrap_or_else(|error| {
                tracing::warn!(thread = %thread_id, "chat: what the chat started knowing could not be read: {error:#}");
                None
            }),
            false => None,
        };
        let fork_bound = match thread.as_ref().is_some_and(|t| t.fork_source_thread_id.is_some()) || knowledge.is_some() {
            true => self.store.fork_bound(thread_id.clone()).await?,
            false => false,
        };
        let shell = thread.as_ref().map(shell_of);
        let knowledge_applied = record.is_some() && thread.as_ref().is_some_and(|t| t.latest_turn.is_some());
        self.entries.insert(
            thread_id.clone(),
            Entry {
                saved: thread.clone(),
                thread,
                sequence,
                runtime_sequence: sequence,
                dirty: false,
                flush_at: None,
                shell,
                record,
                fork_bound,
                knowledge,
                knowledge_applied,
                queue: VecDeque::new(),
                reservation: None,
                turn_message: None,
                terminal_before_bind: HashSet::new(),
                lease: Arc::new(tokio::sync::Mutex::new(())),
                last_used: Instant::now(),
                edit_in_flight: false,
                deferred_turn_starts: Vec::new(),
                turn_interaction: None,
                title_generation: None,
            },
        );
        Ok(())
    }

    /// Decides `command` against its thread, numbers and projects the events, lets ingestion and
    /// the reactor hear each, in order. The thread must be loaded.
    pub(super) fn run_command(&mut self, ctx: &mut Ctx, command: OrchestrationCommand) -> Result<(), DecideError> {
        if command_thread_id(&command) != &ctx.thread_id {
            tracing::warn!(thread = %ctx.thread_id, "chat: a command for another thread was dropped");
            return Ok(());
        }
        let Some(entry) = self.entries.get_mut(&ctx.thread_id) else {
            tracing::error!(thread = %ctx.thread_id, "chat: a command ran before its thread was loaded");
            return Ok(());
        };
        let events = decide(&command, entry.thread.as_ref(), &now_iso())?;
        self.apply_events(ctx, events);
        Ok(())
    }

    /// Numbers and projects decided events, then lets ingestion and the reactor hear each.
    fn apply_events(&mut self, ctx: &mut Ctx, events: Vec<OrchestrationEvent>) {
        let Some(entry) = self.entries.get_mut(&ctx.thread_id) else { return };
        let mut numbered = Vec::with_capacity(events.len());
        for mut event in events {
            entry.sequence += 1;
            event.sequence = entry.sequence;
            entry.thread = project(entry.thread.take(), &event);
            entry.dirty = true;
            numbered.push(event);
        }
        ctx.events.extend(numbered.iter().cloned());
        for event in &numbered {
            if matches!(
                event.body,
                OrchestrationEventBody::ThreadTurnStartRequested(_)
                    | OrchestrationEventBody::ThreadReverted(_)
                    | OrchestrationEventBody::ThreadConversationRolledBack(_)
            ) {
                let thread = self.entries.get(&ctx.thread_id).and_then(|e| e.thread.as_ref());
                for follow_up in self.ingestion.ingest_domain_event(thread, event) {
                    self.run_logged(ctx, follow_up);
                }
            }
            self.react(ctx, event);
        }
    }

    /// [`Self::run_command`] for the server's own commands: a refusal is logged, as Synara does.
    pub(super) fn run_logged(&mut self, ctx: &mut Ctx, command: impl Into<OrchestrationCommand>) {
        let command = command.into();
        let kind = super::decider::command_type(&command);
        if let Err(error) = self.run_command(ctx, command) {
            tracing::debug!(thread = %ctx.thread_id, command = kind, %error, "chat: an internal command was refused");
        }
    }

    /// Saves (or schedules the save of) what a unit of work did, then publishes it.
    pub(super) async fn commit(&mut self, ctx: Ctx) {
        let Ctx { thread_id, events, record } = ctx;
        let Some(entry) = self.entries.get_mut(&thread_id) else { return };
        if let Some(record) = &record {
            entry.record = record.clone();
        }
        // A fork's first session of its own has bound: never fork its source again. A chat's
        // knowledge is used up once a turn of it has completed; until then a conversation reset
        // (a revert, an edit, a stale resume) clears it from the conversation, to be taken again.
        if matches!(record, Some(None)) {
            entry.knowledge_applied = false;
        }
        let is_fork = entry.thread.as_ref().is_some_and(|t| t.fork_source_thread_id.is_some());
        let knowledge_used = entry.knowledge.is_some()
            && entry
                .thread
                .as_ref()
                .and_then(|t| t.latest_turn.as_ref())
                .is_some_and(|turn| turn.state == OrchestrationLatestTurnState::Completed);
        // One that could not be forked has a conversation of its own once a turn of it starts, though
        // its cursor waits until the chat has been told to it (`LiveSession::lacks_history`).
        let started_anew = entry.thread.as_ref().is_some_and(|t| t.latest_turn.is_some())
            && self.sessions.get(&thread_id).is_some_and(|live| live.lacks_history == Some(HistoryLoss::FreshSession));
        let own_conversation = matches!(record, Some(Some(_))) || started_anew;
        let fork_binds = !entry.fork_bound && ((is_fork && own_conversation) || (!is_fork && knowledge_used));
        if fork_binds {
            entry.fork_bound = true;
        }
        if events.is_empty() && record.is_none() && !fork_binds {
            return;
        }
        let streaming_only = record.is_none() && !fork_binds && events.iter().all(is_streaming_delta);
        if streaming_only {
            entry.flush_at.get_or_insert_with(|| Instant::now() + STREAMING_SAVE_INTERVAL);
        } else {
            self.save(&thread_id).await;
            if let Some(record) = record {
                let outcome = match record {
                    Some(record) => self.store.set_provider_session(record).await,
                    None => self.store.clear_provider_session(thread_id.clone()).await,
                };
                if let Err(error) = outcome {
                    tracing::warn!(thread = %thread_id, "chat: could not save the provider session: {error:#}");
                }
            }
            if fork_binds {
                if let Err(error) = self.store.set_fork_bound(thread_id.clone()).await {
                    tracing::warn!(thread = %thread_id, "chat: could not save the fork's binding: {error:#}");
                }
            }
        }
        if !events.is_empty() {
            (self.publish)(ChatEngineEvent::Thread { thread_id: thread_id.clone(), events });
        }
        let Some(entry) = self.entries.get_mut(&thread_id) else { return };
        match &entry.thread {
            Some(thread) if thread.deleted_at.is_some() => {
                self.entries.remove(&thread_id);
                (self.publish)(ChatEngineEvent::Removed { thread_id });
            }
            Some(thread) => {
                let shell = shell_of(thread);
                if entry.shell.as_ref() != Some(&shell) {
                    entry.shell = Some(shell.clone());
                    (self.publish)(ChatEngineEvent::Shell { shell });
                }
            }
            None => {}
        }
    }

    async fn save(&mut self, thread_id: &ThreadId) {
        let Some(entry) = self.entries.get_mut(thread_id) else { return };
        entry.flush_at = None;
        if !entry.dirty {
            return;
        }
        let Some(thread) = entry.thread.clone() else { return };
        // The copy saved last is handed over, not cloned, and the one saved now comes back: one copy of the thread a save.
        // A save that fails leaves none, and the next compares with what the database holds.
        match self.store.save_thread_at(entry.saved.take(), thread, entry.sequence).await {
            Ok(saved) => {
                entry.saved = Some(saved);
                entry.dirty = false;
            }
            Err(error) => tracing::error!(thread = %thread_id, "chat: could not save the thread: {error:#}"),
        }
    }

    async fn flush_due(&mut self) {
        let now = Instant::now();
        let due: Vec<ThreadId> =
            self.entries.iter().filter(|(_, e)| e.flush_at.is_some_and(|at| at <= now)).map(|(id, _)| id.clone()).collect();
        for thread_id in due {
            self.save(&thread_id).await;
        }
    }

    async fn flush_all(&mut self) {
        let dirty: Vec<ThreadId> = self.entries.iter().filter(|(_, e)| e.dirty).map(|(id, _)| id.clone()).collect();
        for thread_id in dirty {
            self.save(&thread_id).await;
        }
    }

    async fn stop_all_sessions(&mut self) {
        let stops: Vec<_> = self
            .sessions
            .drain()
            .map(|(_, live)| {
                tokio::spawn(async move {
                    let _ = tokio::time::timeout(Duration::from_secs(5), live.handle.stop()).await;
                })
            })
            .collect();
        for stop in stops {
            let _ = stop.await;
        }
    }

    async fn on_runtime(&mut self, event: ProviderRuntimeEvent) {
        let thread_id = event.thread_id.clone();
        if let (Some(generation), Some(current)) = (&event.lifecycle_generation, self.generations.get(&thread_id)) {
            if generation != current
                && !is_superseded_subagent_settling_event(&event)
                && !is_retired_task_end(&event)
            {
                return;
            }
        }
        if let Err(error) = self.load(&thread_id).await {
            tracing::warn!(thread = %thread_id, "chat: could not load a thread for a provider event: {error:#}");
            return;
        }
        if self.entries.get(&thread_id).and_then(|e| e.thread.as_ref()).is_none_or(|t| t.deleted_at.is_some()) {
            self.forget_if_absent(&thread_id);
            return;
        }
        // Synara `processRuntimeEvent` (PRI:2286): the children a collab tool call names are made
        // first, then a subagent's own event goes to its child thread.
        let routing = subagent_routing(&event);
        for (provider_thread_id, identity) in &routing.receivers {
            let source_turn = event.turn_id.clone();
            self.ensure_subagent_thread(&thread_id, provider_thread_id, identity.as_ref(), source_turn, &event).await;
        }
        if let Some((provider_thread_id, identity)) = &routing.target {
            // A subagent's own event carries the child's turn, not the parent's: the child it may
            // make belongs to the parent's turn, which is what the cap and `sourceTurnId` count.
            let source_turn = self.thread(&thread_id).and_then(parent_source_turn);
            let Some(child) =
                self.ensure_subagent_thread(&thread_id, provider_thread_id, identity.as_ref(), source_turn, &event).await
            else {
                return;
            };
            let mut ctx = Ctx::new(child);
            self.ingest_subagent_runtime(&mut ctx, &event);
            self.commit(ctx).await;
            return;
        }
        let mut ctx = Ctx::new(thread_id);
        self.ingest_runtime(&mut ctx, &event);
        self.commit(ctx).await;
    }

    /// Synara `ensureSubagentThread` (PRI:2111): the child thread of `parent_id` that runs as
    /// `provider_thread_id`, made if it is not there yet, or told what `identity` adds. `None`
    /// when there is no child to write to: one deleted (it stays deleted), or one past the cap of
    /// children a parent turn may make. `source_turn` is the parent's turn that spawned it.
    async fn ensure_subagent_thread(
        &mut self,
        parent_id: &ThreadId,
        provider_thread_id: &str,
        identity: Option<&SubagentIdentity>,
        source_turn: Option<TurnId>,
        event: &ProviderRuntimeEvent,
    ) -> Option<ThreadId> {
        let child_id = local_subagent_thread_id(parent_id, provider_thread_id);
        if let Err(error) = self.load(&child_id).await {
            tracing::warn!(thread = %child_id, "chat: could not load a subagent thread: {error:#}");
            return None;
        }
        let parent = self.thread(parent_id)?.clone();
        let existing = self.thread(&child_id).cloned();
        if existing.as_ref().is_some_and(|t| t.deleted_at.is_some()) {
            return None;
        }
        if existing.is_none() {
            let key = native_child_budget_key(parent_id, source_turn.as_ref());
            if !self.ingestion.has_native_child_budget(&key) {
                self.flush_all().await;
                let siblings = match self.store.list_shells(Some(parent.project_id.to_string())).await {
                    Ok(shells) => shells,
                    Err(error) => {
                        tracing::warn!(thread = %parent_id, "chat: could not list a thread's subagents: {error:#}");
                        Vec::new()
                    }
                };
                self.ingestion.init_native_child_budget(
                    key.clone(),
                    siblings
                        .into_iter()
                        .filter(|t| t.parent_thread_id.as_ref() == Some(parent_id) && t.source_turn_id == source_turn)
                        .map(|t| t.id),
                );
            }
            if !self.ingestion.claim_native_child_slot(&key, &child_id) {
                self.forget_if_absent(&child_id);
                let mut ctx = Ctx::new(parent_id.clone());
                self.run_logged(&mut ctx, native_child_overflow_command(parent_id, source_turn.as_ref(), &event.created_at));
                self.commit(ctx).await;
                return None;
            }
        }
        if let Some(command) = ensure_subagent_thread_command(&parent, existing.as_ref(), provider_thread_id, identity, source_turn.as_ref(), event) {
            let mut ctx = Ctx::new(child_id.clone());
            self.run_logged(&mut ctx, command);
            self.commit(ctx).await;
        }
        if self.thread(&child_id).is_none() {
            self.forget_if_absent(&child_id);
            return None;
        }
        Some(child_id)
    }

    async fn on_internal(&mut self, message: Internal) {
        let thread_id = match &message {
            Internal::TurnSent { thread_id, .. }
            | Internal::Interrupted { thread_id, .. }
            | Internal::Responded { thread_id, .. }
            | Internal::StopFailed { thread_id, .. }
            | Internal::Reverted { thread_id, .. }
            | Internal::FilesUndone { thread_id, .. }
            | Internal::EditChecked { thread_id, .. }
            | Internal::EditRestored { thread_id, .. }
            | Internal::TitleGenerated { thread_id, .. } => thread_id.clone(),
            Internal::CheckpointCaptured(captured) => captured.thread_id.clone(),
        };
        if self.load(&thread_id).await.is_err()
            || self.entries.get(&thread_id).and_then(|e| e.thread.as_ref()).is_none_or(|t| t.deleted_at.is_some())
        {
            self.forget_if_absent(&thread_id);
            return;
        }
        let mut ctx = Ctx::new(thread_id);
        self.handle_internal(&mut ctx, message);
        self.commit(ctx).await;
    }

    /// No CLI outlives the engine: a thread whose session was starting or running when the last
    /// run ended is settled as Synara settles a `session.exited` (stopped, its turn interrupted,
    /// its streaming text completed).
    ///
    /// Tasks a dead runtime left open are retired too (Synara `reconcileRestartStuckTurns`'s
    /// orphaned tasks, startupTurnReconciliation.ts:581-611): on a thread whose session was not
    /// stopped, or a subagent child of one (children share their root's runtime), each task
    /// started before this run gets a `stopped` end carrying its launching call.
    async fn settle_after_restart(&mut self) -> Result<()> {
        // Work started by this run is live; everything opened before it is not.
        let started_at = now_iso();
        let shells = self.store.list_shells(None).await?;
        let dead_runtime_thread_ids: HashSet<ThreadId> = shells
            .iter()
            .filter(|shell| shell.session.as_ref().is_some_and(|s| s.status != OrchestrationSessionStatus::Stopped))
            .map(|shell| shell.id.clone())
            .collect();
        for shell in shells {
            let live = shell.session.as_ref().is_some_and(|s| {
                matches!(s.status, OrchestrationSessionStatus::Starting | OrchestrationSessionStatus::Running)
            });
            let dead_runtime = dead_runtime_thread_ids.contains(&shell.id)
                || shell.parent_thread_id.as_ref().is_some_and(|parent| dead_runtime_thread_ids.contains(parent));
            if !live && !dead_runtime {
                continue;
            }
            if let Err(error) = self.load(&shell.id).await {
                tracing::warn!(thread = %shell.id, "chat: a thread could not be read to settle it and is skipped: {error:#}");
                continue;
            }
            let mut ctx = Ctx::new(shell.id.clone());
            let Some(thread) = self.entries.get(&shell.id).and_then(|e| e.thread.clone()) else { continue };
            let now = now_iso();
            for command in plan_orphaned_task_commands(&thread, started_at.as_str(), now.as_str()) {
                self.run_logged(&mut ctx, command);
            }
            // Cascade: what waited in the queue, which did not outlive the last run, waits for nothing now.
            if !thread.queued_message_ids.is_empty() {
                self.run_logged(
                    &mut ctx,
                    InternalThreadCommand::MessagesMarkQueue(ThreadMessagesMarkQueueCommand {
                        command_id: server_command_id("messages-strand-restart"),
                        thread_id: thread.id.clone(),
                        message_ids: thread.queued_message_ids.clone(),
                        mark: QueueMark::Stranded,
                        created_at: now.clone(),
                    }),
                );
            }
            if !live {
                // No CLI outlived the last run: a session it left ready (or idle, or failed) is
                // stopped now, once, so the next start does not read this thread again.
                if let Some(session) = thread.session.clone().filter(|s| s.status != OrchestrationSessionStatus::Stopped) {
                    self.run_logged(
                        &mut ctx,
                        InternalThreadCommand::SessionSet(ThreadSessionSetCommand {
                            command_id: server_command_id("session-settle-restart"),
                            thread_id: thread.id.clone(),
                            session: OrchestrationSession {
                                status: OrchestrationSessionStatus::Stopped,
                                active_turn_id: None,
                                updated_at: now.clone(),
                                ..session
                            },
                            expected_session_status: None,
                            expected_session_updated_at: None,
                            created_at: now.clone(),
                        }),
                    );
                }
                self.commit(ctx).await;
                self.evict_idle();
                continue;
            }
            for message in thread.messages.iter().filter(|m| m.streaming && m.role == OrchestrationMessageRole::Assistant) {
                self.run_logged(
                    &mut ctx,
                    InternalThreadCommand::MessageAssistantComplete(ThreadMessageAssistantCompleteCommand {
                        async_questions: None,
                        command_id: server_command_id("assistant-complete-restart"),
                        thread_id: thread.id.clone(),
                        message_id: message.id.clone(),
                        turn_id: message.turn_id.clone(),
                        created_at: now.clone(),
                    }),
                );
            }
            if let Some(session) = thread.session.clone() {
                self.run_logged(
                    &mut ctx,
                    InternalThreadCommand::SessionSet(ThreadSessionSetCommand {
                        command_id: server_command_id("session-settle-restart"),
                        thread_id: thread.id.clone(),
                        session: OrchestrationSession {
                            status: OrchestrationSessionStatus::Stopped,
                            active_turn_id: None,
                            updated_at: now.clone(),
                            ..session
                        },
                        expected_session_status: None,
                        expected_session_updated_at: None,
                        created_at: now.clone(),
                    }),
                );
            }
            self.commit(ctx).await;
            self.evict_idle();
        }
        Ok(())
    }

    /// Lets go of the entry `load` made for a thread that does not exist (and that the command
    /// did not create), so an unknown id leaves nothing behind.
    fn forget_if_absent(&mut self, thread_id: &ThreadId) {
        if self.entries.get(thread_id).is_some_and(|e| e.thread.is_none() && !e.dirty) {
            self.entries.remove(thread_id);
        }
    }

    /// A read of a chat, by any device: someone has it open, so its CLI is kept.
    fn touch(&mut self, thread_id: &ThreadId) {
        if let Some(entry) = self.entries.get_mut(thread_id) {
            entry.last_used = Instant::now();
        }
    }

    /// Stops, as Stop does, each chat's CLI left alone for [`Self::idle_stop`]; one still at work (a turn running, which an
    /// approval or a question waits in, something queued, an edit or a checkpoint under way) counts as used now.
    async fn stop_idle_sessions(&mut self) {
        let now = Instant::now();
        let due: Vec<ThreadId> =
            self.sessions.keys().filter(|id| self.entries.get(*id).is_some_and(|e| e.last_used + self.idle_stop <= now)).cloned().collect();
        for thread_id in due {
            let Some(entry) = self.entries.get_mut(&thread_id) else { continue };
            let busy = entry.thread.as_ref().is_none_or(|thread| {
                thread.parent_thread_id.is_some()
                    || thread.latest_turn.as_ref().is_some_and(|turn| turn.state == OrchestrationLatestTurnState::Running)
                    || thread.session.as_ref().is_some_and(|s| {
                        matches!(s.status, OrchestrationSessionStatus::Starting | OrchestrationSessionStatus::Running)
                    })
                    || !thread.queued_message_ids.is_empty()
            }) || !entry.queue.is_empty()
                || entry.reservation.is_some()
                || entry.edit_in_flight
                || !entry.deferred_turn_starts.is_empty()
                || Arc::strong_count(&entry.lease) > 1;
            if busy {
                entry.last_used = now;
                continue;
            }
            tracing::info!(thread = %thread_id, "chat: its CLI was idle for {:?} and is stopped", self.idle_stop);
            let mut ctx = Ctx::new(thread_id.clone());
            self.run_logged(
                &mut ctx,
                OrchestrationCommand::Client(ClientThreadCommand::SessionStop(ThreadSessionStopCommand {
                    command_id: server_command_id("session-stop-idle"),
                    thread_id: thread_id.clone(),
                    created_at: now_iso(),
                })),
            );
            self.commit(ctx).await;
            // Whatever the stop left (a session with nothing to stop), the timer is not set for it again.
            if let Some(live) = self.sessions.remove(&thread_id) {
                self.stop_in_background(&thread_id, live.handle, false, None);
            }
        }
    }

    /// Lets the least recently used idle threads go once more than [`MAX_IDLE_THREADS_IN_MEMORY`]
    /// are held. Idle: no live session, nothing queued or reserved, nothing unsaved, and no task
    /// beside the engine holding its lease.
    fn evict_idle(&mut self) {
        if self.entries.len() <= MAX_IDLE_THREADS_IN_MEMORY {
            return;
        }
        let mut idle: Vec<(Instant, ThreadId)> = self
            .entries
            .iter()
            .filter(|(id, e)| {
                !self.sessions.contains_key(*id)
                    && e.queue.is_empty()
                    && e.reservation.is_none()
                    && !e.edit_in_flight
                    && e.title_generation.is_none()
                    && !e.dirty
                    && e.flush_at.is_none()
                    && Arc::strong_count(&e.lease) == 1
            })
            .map(|(id, e)| (e.last_used, id.clone()))
            .collect();
        let excess = self.entries.len() - MAX_IDLE_THREADS_IN_MEMORY;
        idle.sort_by_key(|(last_used, _)| *last_used);
        for (_, thread_id) in idle.into_iter().take(excess) {
            self.entries.remove(&thread_id);
        }
    }

    pub(super) fn thread(&self, thread_id: &ThreadId) -> Option<&OrchestrationThread> {
        self.entries.get(thread_id).and_then(|e| e.thread.as_ref())
    }

    pub(super) fn entry_mut(&mut self, thread_id: &ThreadId) -> Option<&mut Entry> {
        self.entries.get_mut(thread_id)
    }

    /// The live session of a thread, if its CLI is still there.
    pub(super) fn live_session(&self, thread_id: &ThreadId) -> Option<&LiveSession> {
        self.sessions.get(thread_id).filter(|live| live.handle.is_alive())
    }
}

/// A provider task a dead runtime left open, retired with a `stopped` end (Synara
/// `RestartOrphanedTask`, startupTurnReconciliation.ts:273).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct RestartOrphanedTask {
    pub task_id: String,
    pub tool_use_id: Option<String>,
    pub workflow_task_id: Option<String>,
    pub turn_id: Option<TurnId>,
}

struct OpenTask {
    started_at: crate::contracts::base::IsoDateTime,
    turn_id: Option<TurnId>,
    // Present only while the task's own start is still open, so a re-listed task that already
    // ended cannot rewrite its launching call's outcome.
    tool_use_id: Option<String>,
    workflow_task_id: Option<String>,
}

fn task_payload_string(record: Option<&Value>, key: &str) -> Option<String> {
    record?.get(key)?.as_str().map(str::trim).filter(|v| !v.is_empty()).map(str::to_owned)
}

/// Synara `findRestartOrphanedTasks` (startupTurnReconciliation.ts:309): tasks still open in a
/// thread's activity log that started before this run. Provider runtimes live in-process, so
/// none of them can still be running, and without an end the page keeps counting them as running
/// agents or background work. A start, a "moved to background" patch or notice opens a task; a
/// completion or a terminal/paused status patch closes it.
pub(crate) fn find_restart_orphaned_tasks(
    activities: &[OrchestrationThreadActivity],
    started_before: &str,
) -> Vec<RestartOrphanedTask> {
    // Insertion order, as Synara's Map.
    let mut open: Vec<(String, OpenTask)> = Vec::new();
    fn open_if_unknown(open: &mut Vec<(String, OpenTask)>, task_id: String, activity: &OrchestrationThreadActivity) {
        if !open.iter().any(|(id, _)| *id == task_id) {
            open.push((
                task_id,
                OpenTask {
                    started_at: activity.created_at.clone(),
                    turn_id: activity.turn_id.clone(),
                    tool_use_id: None,
                    workflow_task_id: None,
                },
            ));
        }
    }
    for activity in activities {
        let payload = Some(&activity.payload).filter(|p| p.is_object());
        if activity.kind == "runtime.warning" {
            if payload.and_then(|p| p.get("nativeEventType")).and_then(Value::as_str) != Some("background_tasks_changed") {
                continue;
            }
            let Some(tasks) = payload.and_then(|p| p.get("data")).and_then(|d| d.get("tasks")).and_then(Value::as_array) else {
                continue;
            };
            for task in tasks {
                if let Some(task_id) = task_payload_string(Some(task).filter(|t| t.is_object()), "task_id") {
                    open_if_unknown(&mut open, task_id, activity);
                }
            }
            continue;
        }
        let Some(task_id) = task_payload_string(payload, "taskId") else { continue };
        match activity.kind.as_str() {
            "task.started" => {
                let task = OpenTask {
                    started_at: activity.created_at.clone(),
                    turn_id: activity.turn_id.clone(),
                    tool_use_id: task_payload_string(payload, "toolUseId"),
                    workflow_task_id: task_payload_string(payload, "workflowTaskId"),
                };
                match open.iter_mut().find(|(id, _)| *id == task_id) {
                    Some((_, existing)) => *existing = task,
                    None => open.push((task_id, task)),
                }
            }
            "task.completed" => open.retain(|(id, _)| *id != task_id),
            "task.updated" => {
                let status = task_payload_string(payload, "status");
                if matches!(status.as_deref(), Some("completed" | "failed" | "killed" | "paused")) {
                    open.retain(|(id, _)| *id != task_id);
                } else if payload.and_then(|p| p.get("isBackgrounded")) == Some(&Value::Bool(true)) {
                    open_if_unknown(&mut open, task_id, activity);
                }
            }
            _ => {}
        }
    }
    open.into_iter()
        .filter(|(_, task)| task.started_at.as_str() < started_before)
        .map(|(task_id, task)| RestartOrphanedTask {
            task_id,
            tool_use_id: task.tool_use_id,
            workflow_task_id: task.workflow_task_id,
            turn_id: task.turn_id,
        })
        .collect()
}

/// Synara `planOrphanedTaskCommands` (startupTurnReconciliation.ts:370). Activities are ordered
/// by sequence first, so the end continues the thread's sequence rather than sorting before its
/// start.
fn plan_orphaned_task_commands(thread: &OrchestrationThread, started_before: &str, now: &str) -> Vec<OrchestrationCommand> {
    let last_sequence = thread.activities.iter().filter_map(|a| a.sequence).max();
    find_restart_orphaned_tasks(&thread.activities, started_before)
        .into_iter()
        .enumerate()
        .map(|(index, task)| {
            let command_key = format!("restart-reconcile-task:{}:{}:{now}", thread.id, task.task_id);
            let mut payload = json!({ "taskId": task.task_id, "status": "stopped" });
            if let Some(tool_use_id) = task.tool_use_id {
                payload["toolUseId"] = json!(tool_use_id);
            }
            if let Some(workflow_task_id) = task.workflow_task_id {
                payload["workflowTaskId"] = json!(workflow_task_id);
            }
            InternalThreadCommand::ActivityAppend(ThreadActivityAppendCommand {
                require_unarchived: None,
                command_id: crate::contracts::base::CommandId::new(command_key.clone()),
                thread_id: thread.id.clone(),
                activity: OrchestrationThreadActivity {
                    id: crate::contracts::base::EventId::new(command_key),
                    tone: OrchestrationThreadActivityTone::Info,
                    kind: "task.completed".into(),
                    summary: "Task stopped".into(),
                    payload,
                    turn_id: task.turn_id,
                    sequence: last_sequence.map(|last| last + 1 + index as u64),
                    created_at: crate::contracts::base::IsoDateTime::new(now),
                },
                created_at: crate::contracts::base::IsoDateTime::new(now),
            })
            .into()
        })
        .collect()
}

/// Synara `isSubagentChildRuntimeEvent` (ProviderService.ts:816): subagent-scoped events name
/// the parent thread but belong to a child thread (the child identity rides in providerRefs).
fn is_subagent_child_runtime_event(event: &ProviderRuntimeEvent) -> bool {
    let refs = event.provider_refs.as_ref();
    match (refs.and_then(|r| r.provider_thread_id.as_ref()), refs.and_then(|r| r.provider_parent_thread_id.as_ref())) {
        (Some(child), Some(parent)) => child != parent,
        _ => false,
    }
}

/// The subagent case of Synara's stale-generation gate (ProviderService.ts:2129, 9fd08c1ff and
/// d453766b5): a superseded session's subagent turns have no newer owner, since the replacement
/// session never resumes them and child events never touch the parent. Their settling events (a
/// turn end, an interaction resolution, both naming a turn, and the tool rows the turn end
/// closes) are the only thing that settles the child thread; an interrupt that rotated the
/// generation would otherwise leave it running with live tool rows. Synara's other stale
/// settling cases (no current generation, the binding's active turn) are not ported.
fn is_superseded_subagent_settling_event(event: &ProviderRuntimeEvent) -> bool {
    let settling = matches!(
        event.body,
        ProviderRuntimeEventBody::TurnCompleted(_)
            | ProviderRuntimeEventBody::TurnAborted(_)
            | ProviderRuntimeEventBody::SessionExited(_)
            | ProviderRuntimeEventBody::RuntimeError(_)
            | ProviderRuntimeEventBody::UserInputResolved(_)
            | ProviderRuntimeEventBody::RequestResolved(_)
    ) && event.turn_id.is_some();
    is_subagent_child_runtime_event(event)
        && (settling || matches!(event.body, ProviderRuntimeEventBody::ItemCompleted(_)))
}

/// Synara ProviderService.ts (3bf4d1368): a `task.completed` is accepted from a superseded
/// generation. A task retired when its session stopped or rotated cannot outlive its process,
/// and dropping its end leaves it open in the activity log ("In Background" for good). It
/// settles only the task's own rows, never the session, so it cannot clobber the new one.
fn is_retired_task_end(event: &ProviderRuntimeEvent) -> bool {
    matches!(event.body, ProviderRuntimeEventBody::TaskCompleted(_))
}

/// A batch made only of streamed assistant text is saved on a timer rather than at once.
/// The parent's turn a subagent's own event belongs to: the one running, else the last one.
fn parent_source_turn(parent: &OrchestrationThread) -> Option<TurnId> {
    parent
        .session
        .as_ref()
        .and_then(|s| s.active_turn_id.clone())
        .or_else(|| parent.latest_turn.as_ref().map(|t| t.turn_id.clone()))
}

fn is_streaming_delta(event: &OrchestrationEvent) -> bool {
    matches!(
        &event.body,
        OrchestrationEventBody::ThreadMessageSent(payload)
            if payload.streaming && payload.role == OrchestrationMessageRole::Assistant
    )
}

/// Synara `serverCommandId`: `server:<tag>:<uuid>`.
pub(super) fn server_command_id(tag: &str) -> crate::contracts::base::CommandId {
    crate::contracts::base::CommandId::new(format!("server:{tag}:{}", uuid::Uuid::new_v4()))
}

/// The folder a thread's provider runs in: the working directory, else the worktree (Synara
/// `resolveThreadWorkspaceCwd`, with no project root to fall back to).
pub fn resolve_cwd(thread: &OrchestrationThread) -> Result<String, String> {
    let working_directory = thread.working_directory.as_deref().filter(|d| !d.trim().is_empty());
    let worktree = thread.worktree_path.as_deref().filter(|d| !d.trim().is_empty());
    match thread.env_mode {
        ThreadEnvironmentMode::Worktree => {
            let Some(worktree) = worktree else {
                return Err(format!("Thread '{}' targets a worktree that has not been created yet.", thread.id));
            };
            Ok(working_directory
                .filter(|d| !d.contains("..") && Path::new(d).starts_with(worktree))
                .unwrap_or(worktree)
                .to_owned())
        }
        ThreadEnvironmentMode::Local => working_directory
            .or(worktree)
            .or(thread.associated_worktree_path.as_deref())
            .map(str::to_owned)
            .ok_or_else(|| format!("Thread '{}' has no working directory to run its provider in.", thread.id)),
    }
}

/// Synara `toSafeThreadAttachmentSegment` (attachmentStore.ts:25): the thread's part of an
/// attachment id, lower case, runs of other characters made one `-`, at most 80 characters.
fn to_safe_thread_attachment_segment(thread_id: &str) -> Option<String> {
    let mut segment = String::new();
    for c in thread_id.trim().to_lowercase().chars() {
        if c.is_ascii_alphanumeric() || c == '_' {
            segment.push(c);
        } else if !segment.ends_with('-') {
            segment.push('-');
        }
    }
    let trimmed = segment.trim_matches(|c| c == '-' || c == '_');
    let truncated: String = trimmed.chars().take(80).collect();
    let segment = truncated.trim_end_matches(|c| c == '-' || c == '_').to_owned();
    (!segment.is_empty()).then_some(segment)
}

/// Whether `path` is inside a git work tree, by looking for `.git` up the tree: ingestion asks
/// synchronously, so it does not run git.
pub(super) fn is_inside_git_work_tree(path: &Path) -> bool {
    path.ancestors().any(|dir| dir.join(".git").exists())
}

/// A thread's list-level fields.
pub fn shell_of(thread: &OrchestrationThread) -> OrchestrationThreadShell {
    let t = thread;
    OrchestrationThreadShell {
        is_project_import: t.is_project_import.clone(),
        id: t.id.clone(),
        project_id: t.project_id.clone(),
        title: t.title.clone(),
        model_selection: t.model_selection.clone(),
        runtime_mode: t.runtime_mode.clone(),
        interaction_mode: t.interaction_mode.clone(),
        env_mode: t.env_mode.clone(),
        branch: t.branch.clone(),
        worktree_path: t.worktree_path.clone(),
        working_directory: t.working_directory.clone(),
        associated_worktree_path: t.associated_worktree_path.clone(),
        associated_worktree_branch: t.associated_worktree_branch.clone(),
        associated_worktree_ref: t.associated_worktree_ref.clone(),
        create_branch_flow_completed: t.create_branch_flow_completed.clone(),
        is_pinned: t.is_pinned.clone(),
        parent_thread_id: t.parent_thread_id.clone(),
        creation_source: t.creation_source.clone(),
        source_thread_id: t.source_thread_id.clone(),
        source_turn_id: t.source_turn_id.clone(),
        gateway_operation_id: t.gateway_operation_id.clone(),
        gateway_operation_index: t.gateway_operation_index.clone(),
        subagent_agent_id: t.subagent_agent_id.clone(),
        subagent_nickname: t.subagent_nickname.clone(),
        subagent_role: t.subagent_role.clone(),
        fork_source_thread_id: t.fork_source_thread_id.clone(),
        latest_turn: t.latest_turn.clone(),
        latest_user_message_at: t.latest_user_message_at.clone(),
        latest_human_message_at: t.latest_human_message_at.clone(),
        has_pending_approvals: t.has_pending_approvals.clone(),
        has_pending_user_input: t.has_pending_user_input.clone(),
        has_actionable_proposed_plan: t.has_actionable_proposed_plan.clone(),
        created_at: t.created_at.clone(),
        updated_at: t.updated_at.clone(),
        archived_at: t.archived_at.clone(),
        settled_at: t.settled_at.clone(),
        snoozed_until: t.snoozed_until.clone(),
        snooze_reminder_at: t.snooze_reminder_at.clone(),
        session: t.session.clone(),
    }
}

/// The turn input for a user message.
pub(super) fn send_turn_input(
    thread_id: &ThreadId,
    message: &OrchestrationMessage,
    model_selection: &ModelSelection,
    interaction_mode: ProviderInteractionMode,
) -> ProviderSendTurnInput {
    let attachments = message.attachments.clone().filter(|a| !a.is_empty());
    ProviderSendTurnInput {
        thread_id: thread_id.clone(),
        input: Some(message.text.clone()).filter(|t| !t.trim().is_empty()),
        attachments,
        skills: message.skills.clone(),
        mentions: message.mentions.clone(),
        model_selection: Some(model_selection.clone()),
        interaction_mode: Some(interaction_mode),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const BOOT: &str = "2026-06-13T09:00:30.000Z";

    fn task(id: &str, kind: &str, payload: Value, sequence: u64, turn_id: Option<&str>) -> OrchestrationThreadActivity {
        OrchestrationThreadActivity {
            id: crate::contracts::base::EventId::new(id),
            tone: OrchestrationThreadActivityTone::Info,
            kind: kind.into(),
            summary: kind.into(),
            payload,
            turn_id: turn_id.map(TurnId::new),
            sequence: Some(sequence),
            created_at: crate::contracts::base::IsoDateTime::new("2026-06-13T09:00:00.000Z"),
        }
    }

    /// Synara startupTurnReconciliation.test.ts "keeps tasks opened before boot that never ended".
    #[test]
    fn keeps_tasks_opened_before_boot_that_never_ended() {
        let activities = [
            task("a", "task.started", json!({ "taskId": "agent", "toolUseId": "toolu_agent", "workflowTaskId": "wf" }), 1, Some("turn-1")),
            task("b", "task.started", json!({ "taskId": "done" }), 2, None),
            task("c", "task.completed", json!({ "taskId": "done", "status": "completed" }), 3, None),
            task("d", "task.started", json!({ "taskId": "paused" }), 4, None),
            task("e", "task.updated", json!({ "taskId": "paused", "status": "paused" }), 5, None),
            task("f", "task.updated", json!({ "taskId": "moved", "isBackgrounded": true }), 6, None),
            task(
                "g",
                "runtime.warning",
                json!({ "nativeEventType": "background_tasks_changed", "data": { "tasks": [{ "task_id": "noticed", "task_type": "local_bash" }] } }),
                7,
                None,
            ),
        ];
        let open = |task_id: &str| RestartOrphanedTask { task_id: task_id.into(), tool_use_id: None, workflow_task_id: None, turn_id: None };
        assert_eq!(
            find_restart_orphaned_tasks(&activities, BOOT),
            [
                RestartOrphanedTask {
                    task_id: "agent".into(),
                    tool_use_id: Some("toolu_agent".into()),
                    workflow_task_id: Some("wf".into()),
                    turn_id: Some(TurnId::new("turn-1")),
                },
                open("moved"),
                open("noticed"),
            ]
        );
    }

    /// Synara "does not name the launching call of a task re-listed after it ended".
    #[test]
    fn a_task_relisted_after_it_ended_is_retired_without_its_launching_call() {
        let activities = [
            task("a", "task.started", json!({ "taskId": "agent", "toolUseId": "toolu_agent" }), 1, None),
            task("b", "task.completed", json!({ "taskId": "agent", "status": "completed" }), 2, None),
            task("c", "runtime.warning", json!({ "nativeEventType": "background_tasks_changed", "data": { "tasks": [{ "task_id": "agent" }] } }), 3, None),
        ];
        assert_eq!(
            find_restart_orphaned_tasks(&activities, BOOT),
            [RestartOrphanedTask { task_id: "agent".into(), tool_use_id: None, workflow_task_id: None, turn_id: None }]
        );
    }

    fn stale_child_event(kind: &str, payload: Value, refs: Value) -> ProviderRuntimeEvent {
        serde_json::from_value(json!({
            "type": kind,
            "eventId": format!("stale-{kind}"),
            "provider": "codex",
            "threadId": "thread-stale-subagent-child",
            "turnId": "turn-child-synthetic",
            "itemId": "toolu_child_bash",
            "createdAt": "2026-07-14T14:00:00.000Z",
            "lifecycleGeneration": "old-generation",
            "providerRefs": refs,
            "payload": payload,
        }))
        .unwrap()
    }

    /// Synara ProviderService.test.ts "settles a superseded session's subagent child turn"
    /// (9fd08c1ff, d453766b5): an old generation's child turn end and the tool rows it closes are
    /// accepted; its other events, and the parent's own, are not.
    #[test]
    fn a_superseded_sessions_subagent_settling_events_are_accepted() {
        let child = json!({ "providerThreadId": "toolu_child", "providerParentThreadId": "thread-stale-subagent-child" });
        let completed = stale_child_event("turn.completed", json!({ "state": "interrupted" }), child.clone());
        assert!(is_superseded_subagent_settling_event(&completed));
        let tool = stale_child_event(
            "item.completed",
            json!({ "itemType": "command_execution", "status": "failed", "title": "Command run" }),
            child.clone(),
        );
        assert!(is_superseded_subagent_settling_event(&tool));
        let delta = stale_child_event("content.delta", json!({ "streamKind": "assistant_text", "delta": "invisible" }), child);
        assert!(!is_superseded_subagent_settling_event(&delta));
        let parent = json!({ "providerThreadId": "thread-stale-subagent-child" });
        assert!(!is_superseded_subagent_settling_event(&stale_child_event(
            "turn.completed",
            json!({ "state": "interrupted" }),
            parent
        )));
    }

    /// Synara ProviderService.test.ts (3bf4d1368): a superseded generation's task end is
    /// accepted, for the parent's own tasks too; its other task events are not.
    #[test]
    fn a_superseded_generations_task_end_is_accepted() {
        let parent = json!({ "providerThreadId": "thread-stale-subagent-child" });
        let end = stale_child_event("task.completed", json!({ "taskId": "bg", "status": "stopped" }), parent.clone());
        assert!(is_retired_task_end(&end));
        let progress = stale_child_event("task.progress", json!({ "taskId": "bg", "description": "still" }), parent);
        assert!(!is_retired_task_end(&progress));
    }

    /// Synara "leaves work started by this process alone".
    #[test]
    fn leaves_work_started_by_this_run_alone() {
        let mut live = task("a", "task.started", json!({ "taskId": "live" }), 1, None);
        live.created_at = crate::contracts::base::IsoDateTime::new(BOOT);
        assert!(find_restart_orphaned_tasks(&[live], BOOT).is_empty());
    }
}
