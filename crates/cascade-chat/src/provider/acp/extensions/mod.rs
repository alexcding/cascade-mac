//! Cascade policy lives beside the ports. Drop an override once upstream passes
//! the corresponding parity test. Nothing here changes external agents' options.
pub(super) mod commands;
pub(super) mod permissions;
pub(super) mod questions;
mod strict_ask;

use super::{ports, AcpAgent};
use crate::contracts::orchestration::RuntimeMode;
use agent_client_protocol::v1::schema::{SessionMode, SessionModeState};

const MODES: [(RuntimeMode, &str); 3] =
    [(RuntimeMode::ApprovalRequired, "Ask"), (RuntimeMode::Auto, "Auto"), (RuntimeMode::FullAccess, "Full access")];

pub(super) fn mode_id(agent: AcpAgent, mode: RuntimeMode) -> &'static str {
    ports::mode(agent, mode).or_else(|| strict_ask::mode(agent, mode)).expect("each supported runtime mode must have a verified policy")
}

pub(super) fn modes(agent: AcpAgent, selected: RuntimeMode) -> SessionModeState {
    let modes = MODES.into_iter().map(|(mode, title)| SessionMode::new(mode_id(agent, mode), title)).collect();
    SessionModeState::new(mode_id(agent, selected), modes)
}

pub(super) fn runtime_mode(agent: AcpAgent, id: &str) -> Option<RuntimeMode> {
    MODES.into_iter().map(|(mode, _)| mode).find(|mode| mode_id(agent, *mode) == id)
}
