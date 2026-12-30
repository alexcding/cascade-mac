//! codex-acp/src/CodexEventHandler.ts. App-server command actions distinguish
//! a file read or search from an ordinary shell command.
use crate::contracts::provider_runtime::ItemLifecyclePayload;
use agent_client_protocol::v1::schema::ToolKind;

pub fn tool_kind(item: &ItemLifecyclePayload) -> ToolKind {
    let actions = item.data.as_ref().and_then(|d| d["item"]["commandActions"].as_array());
    match actions.and_then(|a| a.first().filter(|_| a.len() == 1)).and_then(|a| a["type"].as_str()) {
        Some("read" | "listFiles") => ToolKind::Read,
        Some("search") => ToolKind::Search,
        _ => ToolKind::Other,
    }
}
