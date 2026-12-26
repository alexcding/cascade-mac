//! An agent driven over ACP, the Agent Client Protocol (v1), through the adapter its makers publish:
//! `codex-acp` for Codex. Not Synara's: `docs/ACP-CHAT.md` says what it is for and how far it has come.

pub mod adapter;
pub mod connection;
pub mod events;
pub mod permissions;
pub mod questions;

pub use adapter::CodexAcpAdapter;
