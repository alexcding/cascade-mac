//! Rust counterparts of the upstream modules identified in ACP-PORT.tsv.
//! The existing Rust CLI drivers provide the streaming SDK / app-server transport.
pub(crate) mod claude {
    pub mod permissions {
        pub mod options {
            pub mod shared;
        }
    }
    pub mod claude_code_commands;
    pub mod sdk_to_acp;
    pub mod session_mode;
    pub mod slash_commands;
}
pub(crate) mod codex {
    pub mod permissions {
        pub mod option_ids;
        pub mod options;
    }
    pub mod agent_mode;
    pub mod codex_commands;
    pub mod codex_event_handler;
}

use super::AcpAgent;
use crate::contracts::orchestration::RuntimeMode;

pub(super) fn mode(agent: AcpAgent, mode: RuntimeMode) -> Option<&'static str> {
    match agent {
        AcpAgent::Claude => claude::session_mode::mode(mode),
        AcpAgent::Codex => codex::agent_mode::mode(mode),
    }
}
pub(super) mod updates;
