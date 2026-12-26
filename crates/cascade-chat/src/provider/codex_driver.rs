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

use super::{
    acp::{adapter::permission_mode, AcpAdapter, AcpAgent},
    adapter::{EventSink, ProviderAdapter, ProviderAdapterCapabilities, ProviderModel, ProviderSessionHandle},
    codex::CodexAdapter,
    process::Spawner,
};
use crate::contracts::{orchestration::ProviderKind, provider::ProviderSessionStartInput};

pub struct CodexDriver {
    native: CodexAdapter,
    acp: AcpAdapter,
    /// Read as each session starts: one already running keeps the way it has.
    over_acp: Arc<AtomicBool>,
}

impl CodexDriver {
    pub fn new(attachments_dir: impl Into<PathBuf>, over_acp: Arc<AtomicBool>) -> Self {
        let attachments_dir = attachments_dir.into();
        Self { native: CodexAdapter::with_attachments_dir(attachments_dir.clone()), acp: AcpAdapter::new(AcpAgent::Codex, attachments_dir), over_acp }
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
        self.acp.start_session(input, events, spawner)
    }
}
