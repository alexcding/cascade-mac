//! Claude's chats, by whichever way drives them: `claude` over stream-json (`claude/`), or ACP (`acp/`)
//! when the person has turned it on. As with Codex (`codex_driver.rs`), a conversation is kept under the
//! same cursor either way, and a chat may change between them whenever its session starts.

use std::{
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
};

use serde_json::Value;

use super::{
    acp::{AcpAdapter, AcpAgent},
    adapter::{EventSink, ProviderAdapter, ProviderAdapterCapabilities, ProviderModel, ProviderSessionHandle},
    claude::ClaudeAdapter,
    process::Spawner,
};
use crate::contracts::{
    orchestration::{ProviderKind, ProviderStartOptions},
    provider::ProviderSessionStartInput,
};

pub struct ClaudeDriver {
    native: ClaudeAdapter,
    acp: AcpAdapter,
    /// Read as each session starts: one already running keeps the way it has.
    over_acp: Arc<AtomicBool>,
}

impl ClaudeDriver {
    pub fn new(attachments_dir: impl Into<PathBuf>, over_acp: Arc<AtomicBool>) -> Self {
        let attachments_dir = attachments_dir.into();
        Self { native: ClaudeAdapter::new(attachments_dir.clone()), acp: AcpAdapter::new(AcpAgent::Claude, attachments_dir), over_acp }
    }
}

impl ProviderAdapter for ClaudeDriver {
    fn provider(&self) -> ProviderKind {
        self.native.provider()
    }

    fn capabilities(&self) -> ProviderAdapterCapabilities {
        self.native.capabilities()
    }

    fn models(&self) -> Vec<ProviderModel> {
        self.native.models()
    }

    fn has_conversation(&self, cursor: &Value, options: Option<&ProviderStartOptions>) -> bool {
        self.native.has_conversation(cursor, options)
    }

    fn start_session(&self, input: ProviderSessionStartInput, events: EventSink, spawner: Arc<dyn Spawner>) -> ProviderSessionHandle {
        if self.over_acp.load(Ordering::Relaxed) {
            self.acp.start_session(input, events, spawner)
        } else {
            self.native.start_session(input, events, spawner)
        }
    }
}
