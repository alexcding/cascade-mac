//! Native session/update. The transport already parsed the CLI's JSON. Move
//! text into ACP blocks and keep correlation, diffs and accounting typed.
use super::super::AcpAgent;
use crate::contracts::provider_runtime::{
    CanonicalItemType as Item, ItemLifecyclePayload, ProviderRuntimeEvent, ProviderRuntimeEventBody as Body,
    RuntimeContentStreamKind as Stream, RuntimeItemStatus as Status, RuntimeTurnState,
};
use agent_client_protocol::v1::schema::{
    ContentBlock, ContentChunk, MessageId, PromptResponse, SessionUpdate, StopReason, ToolCall, ToolCallStatus, ToolCallUpdate,
    ToolCallUpdateFields, ToolKind,
};

fn kind(agent: AcpAgent, item: &ItemLifecyclePayload) -> Option<ToolKind> {
    let specific = match agent {
        AcpAgent::Claude => super::claude::sdk_to_acp::tool_kind(item),
        AcpAgent::Codex => super::codex::codex_event_handler::tool_kind(item),
    };
    if specific != ToolKind::Other {
        return Some(specific);
    }
    Some(match item.item_type {
        Item::CommandExecution => ToolKind::Execute,
        Item::FileChange => ToolKind::Edit,
        Item::WebSearch => ToolKind::Search,
        Item::ImageView => ToolKind::Read,
        Item::McpToolCall | Item::DynamicToolCall | Item::CollabAgentToolCall | Item::ImageGeneration | Item::ContextCompaction => {
            ToolKind::Other
        }
        _ => return None,
    })
}

pub(crate) fn update(agent: AcpAgent, event: &mut ProviderRuntimeEvent) -> Option<SessionUpdate> {
    let id = event.item_id.as_ref().map(|item| item.as_str());
    let started = matches!(event.body, Body::ItemStarted(_));
    let completed = matches!(event.body, Body::ItemCompleted(_));
    let item = match &mut event.body {
        Body::ContentDelta(d) => {
            let message = match d.stream_kind {
                Stream::AssistantText => SessionUpdate::AgentMessageChunk,
                Stream::ReasoningText | Stream::ReasoningSummaryText => SessionUpdate::AgentThoughtChunk,
                _ => return None,
            };
            let content = ContentChunk::new(ContentBlock::from(std::mem::take(&mut d.delta))).message_id(id.map(MessageId::new));
            return Some(message(content));
        }
        Body::ItemStarted(item) | Body::ItemUpdated(item) | Body::ItemCompleted(item) => item,
        _ => return None,
    };
    let id = id?.to_owned();
    let kind = kind(agent, item)?;
    let status = match item.status {
        Some(Status::Failed | Status::Declined) => ToolCallStatus::Failed,
        Some(Status::Completed) => ToolCallStatus::Completed,
        None if completed => ToolCallStatus::Completed,
        _ => ToolCallStatus::InProgress,
    };
    if started {
        let title = item.title.as_deref().unwrap_or("Tool");
        Some(SessionUpdate::ToolCall(ToolCall::new(id, title).kind(kind).status(status).raw_input(item.data.take())))
    } else {
        let fields =
            ToolCallUpdateFields::new().kind(kind).status(status).title(item.title.take()).raw_output(item.detail.take().map(Into::into));
        Some(SessionUpdate::ToolCallUpdate(ToolCallUpdate::new(id, fields)))
    }
}

pub(crate) fn result(state: RuntimeTurnState, stop: Option<&str>) -> PromptResponse {
    let reason = match (state, stop) {
        (RuntimeTurnState::Cancelled | RuntimeTurnState::Interrupted, _) => StopReason::Cancelled,
        (_, Some("max_tokens")) => StopReason::MaxTokens,
        (_, Some("max_turn_requests")) => StopReason::MaxTurnRequests,
        (_, Some("refusal")) => StopReason::Refusal,
        _ => StopReason::EndTurn,
    };
    PromptResponse::new(reason)
}
