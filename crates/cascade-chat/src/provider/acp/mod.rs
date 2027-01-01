//! ACP v1 for standalone chats, built in: one native CLI session per running chat.
//! `ports/` follows the upstream adapters file for file, and `extensions/` holds
//! Cascade's own features on top of them. See docs/ACP-NATIVE.md.

pub mod commands;
pub mod extensions;
pub mod native;
mod ports;

use crate::contracts::orchestration::ProviderKind;

/// Whose agent it is. Both speak one protocol, and each says in its own way what ACP leaves open.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AcpAgent {
    Codex,
    Claude,
}

impl AcpAgent {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Codex => "Codex",
            Self::Claude => "Claude",
        }
    }

    pub const fn of(provider: ProviderKind) -> Option<Self> {
        match provider {
            ProviderKind::Codex => Some(Self::Codex),
            ProviderKind::ClaudeAgent => Some(Self::Claude),
            _ => None,
        }
    }

    pub const fn provider(self) -> ProviderKind {
        match self {
            Self::Codex => ProviderKind::Codex,
            Self::Claude => ProviderKind::ClaudeAgent,
        }
    }
}
