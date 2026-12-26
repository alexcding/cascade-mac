//! Codex's chats, by whichever way drives them: `codex app-server` (`codex/`), or ACP (`acp/`) when
//! the person has turned it on. It is one provider either way, since a chat's history and its forks
//! go by the provider's name, and both ways keep a conversation under the same cursor: a chat may
//! change between them whenever its session starts.

use std::{
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
};

use tokio::sync::mpsc;

use super::{
    acp::{
        adapter::{needs_native, permission_mode},
        CodexAcpAdapter,
    },
    adapter::{EventSink, ProviderAdapter, ProviderAdapterCapabilities, ProviderModel, ProviderSessionHandle, SessionCommand},
    codex::CodexAdapter,
    process::Spawner,
};
use crate::contracts::{orchestration::ProviderKind, provider::ProviderSessionStartInput};

pub struct CodexDriver {
    native: CodexAdapter,
    acp: CodexAcpAdapter,
    /// Read as each session starts: one already running keeps the way it has.
    over_acp: Arc<AtomicBool>,
}

impl CodexDriver {
    pub fn new(attachments_dir: impl Into<PathBuf>, over_acp: Arc<AtomicBool>) -> Self {
        let attachments_dir = attachments_dir.into();
        Self { native: CodexAdapter::with_attachments_dir(attachments_dir.clone()), acp: CodexAcpAdapter::new(attachments_dir), over_acp }
    }
}

impl ProviderAdapter for CodexDriver {
    fn provider(&self) -> ProviderKind {
        self.native.provider()
    }

    fn capabilities(&self) -> ProviderAdapterCapabilities {
        self.native.capabilities()
    }

    fn models(&self) -> Vec<ProviderModel> {
        self.native.models()
    }

    fn start_session(&self, input: ProviderSessionStartInput, events: EventSink, spawner: Arc<dyn Spawner>) -> ProviderSessionHandle {
        if !self.over_acp.load(Ordering::Relaxed) || permission_mode(input.runtime_mode).is_none() {
            return self.native.start_session(input, events, spawner);
        }
        let (commands_tx, commands) = mpsc::unbounded_channel();
        let handle = ProviderSessionHandle::new(input.thread_id.clone(), commands_tx);
        tokio::spawn(run(self.native.clone(), self.acp.clone(), input, events, spawner, commands));
        handle
    }
}

async fn run(
    native: CodexAdapter,
    acp: CodexAcpAdapter,
    mut input: ProviderSessionStartInput,
    events: EventSink,
    spawner: Arc<dyn Spawner>,
    mut commands: mpsc::UnboundedReceiver<SessionCommand>,
) {
    // What the session is first asked says which way it goes: a session is started to be sent something.
    let Some(mut command) = commands.recv().await else { return };
    if !needs_native(&command) {
        let Some(over) = acp.run(input.clone(), events.clone(), spawner.clone(), command, &mut commands).await else { return };
        command = over.command;
        input.resume_cursor = Some(over.cursor);
        input.fork_source_resume_cursor = None;
    }
    let session = native.start_session(input, events, spawner);
    session.pass(command);
    loop {
        tokio::select! {
            command = commands.recv() => match command {
                Some(command) => session.pass(command),
                None => return,
            },
            _ = session.ended() => return,
        }
    }
}
