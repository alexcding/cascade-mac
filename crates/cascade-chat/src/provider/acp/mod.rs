//! ACP v1 for standalone chats. The built-in endpoint owns one native CLI
//! session. External adapters use the stdio client and the same chat contract.
//! See docs/ACP-NATIVE.md for the port map and extension boundaries.

pub mod adapter;
pub mod claude;
pub mod connection;
pub mod events;
pub mod extensions;
pub mod native;
mod ports;
pub mod permissions;
pub mod questions;

pub use adapter::AcpAdapter;

use std::sync::{atomic::AtomicBool, Arc};

use crate::contracts::orchestration::ProviderKind;

/// Which providers use external ACP helpers. Read as each session starts, and changed by whoever holds a copy.
#[derive(Clone, Debug, Default)]
pub struct ExternalAcp {
    pub codex: Arc<AtomicBool>,
    pub claude: Arc<AtomicBool>,
}

impl ExternalAcp {
    pub fn of(&self, agent: AcpAgent) -> &Arc<AtomicBool> {
        match agent {
            AcpAgent::Codex => &self.codex,
            AcpAgent::Claude => &self.claude,
        }
    }
}

/// Whose agent it is. Both speak one protocol, and each says in its own way what ACP leaves open.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AcpAgent {
    Codex,
    Claude,
}

impl AcpAgent {
    /// The external Codex adapter cannot enforce the native Ask policy.
    pub fn external_supports(self, mode: crate::contracts::orchestration::RuntimeMode) -> bool {
        self == Self::Claude || adapter::permission_mode(mode).is_some()
    }

    pub const fn name(self) -> &'static str {
        match self {
            Self::Codex => "Codex",
            Self::Claude => "Claude",
        }
    }

    pub const fn provider(self) -> ProviderKind {
        match self {
            Self::Codex => ProviderKind::Codex,
            Self::Claude => ProviderKind::ClaudeAgent,
        }
    }

    /// The program it is driven through, and how a person gets it.
    pub const fn program(self) -> &'static str {
        match self {
            Self::Codex => "codex-acp",
            Self::Claude => "claude-agent-acp",
        }
    }

    pub const fn install(self) -> &'static str {
        match self {
            Self::Codex => "npm install -g @agentclientprotocol/codex-acp@2.18.0",
            Self::Claude => "npm install -g @agentclientprotocol/claude-agent-acp@0.119.2",
        }
    }
}
