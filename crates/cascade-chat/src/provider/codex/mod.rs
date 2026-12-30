//! Codex, driven as `codex app-server` over JSON-RPC on stdio.

pub mod adapter;
pub mod app_server_manager;
pub mod transport;
pub mod turn_input;

/// Codex's own command that makes a conversation's context smaller.
pub(crate) const COMPACT: &str = "/compact";

pub use adapter::CodexAdapter;
