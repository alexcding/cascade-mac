//! In-memory grants are scoped to a session. No settings-file amendment is
//! ever synthesized as a result of picking an option.
use crate::contracts::{
    orchestration::ProviderApprovalDecision as Decision,
    provider_runtime::{
        CanonicalItemType, CanonicalRequestType as KindOfRequest, ProviderRuntimeEvent, ProviderRuntimeEventBody as Body,
        RequestOpenedPayload,
    },
};
use agent_client_protocol::v1::schema::{
    PermissionOption, PermissionOptionKind as Kind, RequestPermissionOutcome as Outcome, RequestPermissionRequest,
    RequestPermissionResponse, SelectedPermissionOutcome, SessionId, ToolCallStatus, ToolCallUpdate, ToolCallUpdateFields, ToolKind,
};
use anyhow::{bail, Result};

use super::super::{
    ports::{
        claude::permissions::options::shared as claude,
        codex::permissions::{option_ids as codex, options},
    },
    AcpAgent,
};

/// A Codex approval names the item. The earlier item carries the affected
/// files. Keep only paths and operations until the item completes.
#[derive(Default)]
pub(crate) struct FileChanges(std::collections::HashMap<(Option<String>, String), String>);

fn changed_files(changes: &serde_json::Value) -> Option<String> {
    let rows = changes.as_array().filter(|rows| !rows.is_empty())?;
    let mut paths = Vec::new();
    for change in rows {
        let path = change["path"].as_str().filter(|s| !s.is_empty())?;
        let kind = &change["kind"];
        let operation = kind["type"].as_str().or_else(|| kind.as_str()).unwrap_or("change");
        let mut line = format!("{operation} {path}");
        if let Some(dest) = kind["movePath"].as_str() {
            line.push_str(&format!(" → {dest}"));
        }
        paths.push(line);
    }
    Some(paths.join("\n"))
}

impl FileChanges {
    pub(crate) fn observe(&mut self, event: &mut ProviderRuntimeEvent) {
        let key = || {
            event
                .item_id
                .as_ref()
                .map(|id| (event.provider_refs.as_ref().and_then(|refs| refs.provider_thread_id.clone()), id.as_str().to_owned()))
        };
        match &mut event.body {
            Body::ItemStarted(item) | Body::ItemUpdated(item) if item.item_type == CanonicalItemType::FileChange => {
                let Some(key) = key() else { return };
                if let Some(raw) = item.data.as_ref().and_then(|data| data["item"].get("changes").or_else(|| data.get("changes"))) {
                    self.0.remove(&key);
                    if let Some(paths) = changed_files(raw) {
                        self.0.insert(key, paths);
                    }
                }
            }
            Body::ItemCompleted(_) => {
                if let Some(key) = key() {
                    self.0.remove(&key);
                }
            }
            Body::RequestOpened(open)
                if matches!(open.request_type, KindOfRequest::FileChangeApproval | KindOfRequest::ApplyPatchApproval) =>
            {
                let args = open.args.as_ref();
                let root = args.and_then(|a| a["grantRoot"].as_str()).filter(|r| !r.is_empty());
                let files = match args.and_then(|a| a.get("changes")) {
                    Some(raw) => changed_files(raw),
                    None => key().and_then(|key| self.0.get(&key).cloned()),
                };
                let mut lines: Vec<_> = open.detail.take().into_iter().collect();
                if let Some(path) = root {
                    lines.push(format!("Requested root: {path}"));
                }
                if let Some(paths) = files {
                    lines.push(paths);
                } else if root.is_none() {
                    // A reason alone cannot identify the files this grants access to.
                    open.detail = None;
                    return;
                }
                open.detail = Some(lines.join("\n"));
            }
            _ => {}
        }
    }
}

fn options_for(agent: AcpAgent, payload: &RequestOpenedPayload) -> Vec<PermissionOption> {
    use KindOfRequest::*;
    let args = payload.args.as_ref();
    let session = args.and_then(|a| a["sessionApprovalAvailable"].as_bool());
    let (once, lasting, deny) = match agent {
        AcpAgent::Claude => (claude::ONCE, (session == Some(true)).then_some(claude::WITH_UPDATES), claude::REJECT),
        AcpAgent::Codex => match payload.request_type {
            FileChangeApproval | ApplyPatchApproval if payload.detail.is_none() => return Vec::new(),
            PermissionsApproval => (codex::TURN_PERMISSIONS, Some(codex::SESSION_PERMISSIONS), codex::REJECT_PERMISSIONS),
            ToolApproval => (codex::ONCE, (session != Some(false)).then_some(codex::MCP_SESSION), codex::DECLINE),
            CommandExecutionApproval | ExecCommandApproval => {
                if let Some(decisions) = args.and_then(|a| a.get("availableDecisions")).filter(|d| !d.is_null()) {
                    return decisions.as_array().map(|d| options::command_decision_options(d)).unwrap_or_default();
                }
                // Codex command-decision-contract.ts, defaultCommandDecisions.
                if args.is_some_and(|a| !a["additionalPermissions"].is_null() && a["networkApprovalContext"].is_null()) {
                    return options::command_decision_options(&["accept".into(), "cancel".into()]);
                }
                (codex::ONCE, Some(codex::SESSION), codex::DECLINE)
            }
            _ => (codex::ONCE, Some(codex::SESSION), codex::DECLINE),
        },
    };
    let mut options = vec![PermissionOption::new(once, "Allow once", Kind::AllowOnce)];
    if let Some(id) = lasting.filter(|_| session != Some(false)) {
        options.push(PermissionOption::new(id, "Allow for this session", Kind::AllowAlways));
    }
    options.push(PermissionOption::new(deny, "Deny", Kind::RejectOnce));
    options
}

pub(crate) fn request(agent: AcpAgent, session: &SessionId, call: &str, payload: &mut RequestOpenedPayload) -> RequestPermissionRequest {
    use KindOfRequest::*;
    let (kind, title) = match payload.request_type {
        CommandExecutionApproval | ExecCommandApproval => (ToolKind::Execute, "Run command"),
        FileChangeApproval | ApplyPatchApproval => (ToolKind::Edit, "Change files"),
        FileReadApproval => (ToolKind::Read, "Read files"),
        _ => (ToolKind::Other, "Use tool"),
    };
    if agent == AcpAgent::Codex && kind == ToolKind::Execute {
        if let Some(args) = &payload.args {
            // All clients see detail. Keep the scope in the same truncation
            // budget as the command so a partial request cannot be approved.
            let mut lines: Vec<_> = payload.detail.take().into_iter().collect();
            if let Some(cwd) = args["cwd"].as_str() {
                lines.push(format!("Working directory: {cwd}"));
            }
            for (key, label) in [("networkApprovalContext", "Network"), ("additionalPermissions", "Additional permissions")] {
                if !args[key].is_null() {
                    lines.push(format!("{label}: {}", args[key]));
                }
            }
            payload.detail = (!lines.is_empty()).then(|| lines.join("\n"));
        }
    }
    let fields = ToolCallUpdateFields::new()
        .kind(kind)
        .status(ToolCallStatus::Pending)
        .title(payload.detail.clone().unwrap_or_else(|| title.into()));
    let options = options_for(agent, payload);
    RequestPermissionRequest::new(session.clone(), ToolCallUpdate::new(call.to_owned(), fields.raw_input(payload.args.take())), options)
}

/// Only options produced by options_for enter this list. Every AllowAlways
/// here is backed by a session grant, never a durable settings amendment.
pub(crate) fn response(request: &RequestPermissionRequest, decision: Decision) -> Result<RequestPermissionResponse> {
    let kind = match decision {
        Decision::Accept => Kind::AllowOnce,
        Decision::AcceptForSession => Kind::AllowAlways,
        Decision::Decline => Kind::RejectOnce,
        Decision::Cancel => return Ok(RequestPermissionResponse::new(Outcome::Cancelled)),
    };
    let option = request.options.iter().filter(|o| o.kind == kind).min_by_key(|o| o.option_id.0.as_ref() == codex::CANCEL);
    match option {
        Some(o) => Ok(RequestPermissionResponse::new(Outcome::Selected(SelectedPermissionOutcome::new(o.option_id.clone())))),
        None if decision == Decision::Decline => Ok(RequestPermissionResponse::new(Outcome::Cancelled)),
        None => bail!("Permission option was not offered"),
    }
}

pub(crate) fn decision(request: &RequestPermissionRequest, response: RequestPermissionResponse) -> Result<Decision> {
    let selected = match response.outcome {
        Outcome::Selected(selected) => selected,
        Outcome::Cancelled => return Ok(Decision::Cancel),
        _ => bail!("Unrecognized permission response"),
    };
    let Some(option) = request.options.iter().find(|o| o.option_id == selected.option_id) else {
        bail!("Permission option was not offered");
    };
    use crate::orchestration::activity_projection::{js_len, MAX_APPROVAL_CHARS};
    if matches!(option.kind, Kind::AllowOnce | Kind::AllowAlways)
        && request.tool_call.fields.title.as_deref().is_some_and(|detail| js_len(detail) > MAX_APPROVAL_CHARS)
    {
        bail!("Cannot approve an action that was too long to display");
    }
    match option.kind {
        Kind::AllowOnce => Ok(Decision::Accept),
        Kind::AllowAlways => Ok(Decision::AcceptForSession),
        Kind::RejectOnce if option.option_id.0.as_ref() == codex::CANCEL => Ok(Decision::Cancel),
        Kind::RejectOnce => Ok(Decision::Decline),
        _ => bail!("Unknown permission option"),
    }
}
