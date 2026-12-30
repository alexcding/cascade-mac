//! One driver per provider, one independent ACP session per running chat.
//! Both transports keep the provider's cursor so the next launch can use either.
use std::{
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
};

use serde_json::Value;

use super::{
    acp::{native, AcpAdapter, AcpAgent},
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
    external: AcpAdapter,
    use_external: Arc<AtomicBool>,
}

impl ChatDriver {
    pub fn new(agent: AcpAgent, attachments: impl Into<PathBuf>, use_external: Arc<AtomicBool>) -> Self {
        let attachments = attachments.into();
        let cli: Box<dyn ProviderAdapter> = match agent {
            AcpAgent::Claude => Box::new(ClaudeAdapter::new(attachments.clone())),
            AcpAgent::Codex => Box::new(CodexAdapter::with_attachments_dir(attachments.clone())),
        };
        Self { agent, cli, external: AcpAdapter::new(agent, attachments), use_external }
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
        if self.use_external.load(Ordering::Relaxed) && self.agent.external_supports(input.runtime_mode) {
            return self.external.start_session(input, events, spawner);
        }
        native::start(self.agent, self.cli.as_ref(), input, events, spawner)
    }
}
