//! One driver per provider, one independent native ACP session per running chat.
use std::{path::PathBuf, sync::Arc};

use serde_json::Value;

use super::{
    acp::{native, AcpAgent},
    adapter::{EventSink, ProviderAdapter, ProviderAdapterCapabilities, ProviderModel, ProviderSessionHandle},
    claude::ClaudeAdapter,
    codex::CodexAdapter,
    process::Spawner,
};
use crate::contracts::{
    orchestration::{ProviderKind, ProviderStartOptions},
    provider::ProviderSessionStartInput,
};

pub struct ChatDriver {
    agent: AcpAgent,
    cli: Box<dyn ProviderAdapter>,
}

impl ChatDriver {
    pub fn new(agent: AcpAgent, attachments: impl Into<PathBuf>) -> Self {
        let attachments = attachments.into();
        let cli: Box<dyn ProviderAdapter> = match agent {
            AcpAgent::Claude => Box::new(ClaudeAdapter::new(attachments.clone())),
            AcpAgent::Codex => Box::new(CodexAdapter::with_attachments_dir(attachments)),
        };
        Self { agent, cli }
    }
}

impl ProviderAdapter for ChatDriver {
    fn provider(&self) -> ProviderKind {
        self.cli.provider()
    }
    fn capabilities(&self) -> ProviderAdapterCapabilities {
        self.cli.capabilities()
    }
    fn models(&self) -> Vec<ProviderModel> {
        self.cli.models()
    }
    fn has_conversation(&self, cursor: &Value, options: Option<&ProviderStartOptions>) -> bool {
        self.cli.has_conversation(cursor, options)
    }

    fn start_session(&self, input: ProviderSessionStartInput, events: EventSink, spawner: Arc<dyn Spawner>) -> ProviderSessionHandle {
        native::start(self.agent, self.cli.as_ref(), input, events, spawner)
    }
}
