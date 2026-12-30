//! claude-agent-acp/src/sdk-to-acp.ts. The stream-json transport supplies
//! Claude tool names separately from their input and streamed result.
use crate::contracts::provider_runtime::ItemLifecyclePayload;
use agent_client_protocol::v1::schema::ToolKind;

pub fn tool_kind(item: &ItemLifecyclePayload) -> ToolKind {
    let data = item.data.as_ref();
    match data.and_then(|d| d["toolName"].as_str().or_else(|| d["name"].as_str())) {
        Some("Read" | "NotebookRead") => ToolKind::Read,
        Some("Glob" | "Grep" | "WebSearch") => ToolKind::Search,
        Some("WebFetch") => ToolKind::Fetch,
        Some("Bash") => ToolKind::Execute,
        Some("Edit" | "Write" | "MultiEdit" | "NotebookEdit") => ToolKind::Edit,
        _ => ToolKind::Other,
    }
}
