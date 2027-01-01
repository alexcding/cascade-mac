mod agents;
mod automation;
pub mod chat;
pub mod cli;
mod db;
mod device;
mod domain;
mod error;
pub mod event;
mod fork;
mod handoff;
pub mod gateway;
pub mod ffi;
mod flow;
mod github;
mod http_client;
mod integrations;
mod issues;
mod jira;
mod kept;
mod latest;
mod local;
mod poller;
mod pull_requests;
pub mod recovery;
mod remote;
mod routes;
mod search;
mod session_names;
mod sessions;
mod settings_file;
mod tickets;
mod took;
mod usage;
mod voice;
mod warmup;
mod worktrees;
mod xcode;

use std::sync::Arc;

use axum::{
    extract::DefaultBodyLimit,
    http::{header, HeaderValue},
    routing::{delete, get, patch, post},
    Router,
};
pub use db::Database;
pub use domain::{Fault, PrSnapshot, Project, Session};
pub use event::Event;
use serde_json::Value;
use tokio::sync::broadcast;
use tower_http::{set_header::SetResponseHeaderLayer, trace::TraceLayer};

#[derive(Clone)]
pub struct AppState {
    pub db: Arc<Database>,
    pub events: broadcast::Sender<Value>,
    pub instance_id: Option<String>,
    pub poller: poller::Poller,
    pub forwarders: integrations::ForwarderManager,
    pub permissions: agents::permission::Permissions,
    pub limits: Arc<automation::Limits>,
    pub(crate) worker_stops: Arc<automation::WorkerStops>,
    pub usage: Arc<usage::Usage>,
    pub(crate) identity: Arc<github::Identity>,
    pub warmup: Arc<warmup::Warmup>,
    pub fetches: Arc<worktrees::Fetches>,
    pub kept: Arc<kept::Kept>,
    /// The chat engine, once `chat::start` has started it.
    pub chat: Arc<chat::Chat>,
    /// The listener other Macs reach, while it is on (`remote`).
    pub remote: Arc<remote::Remote>,
    /// The MCP server the agents are given (`gateway`), configured once the port is bound.
    pub gateway: Arc<gateway::Gateway>,
    /// The iOS Simulator device manager, once `start_devices` has started it.
    pub device: Arc<device::service::Devices>,
    /// The subagents each terminal's agent has running, and the Stop held for them.
    pub subagents: Arc<integrations::Subagents>,
    /// Voice control and `cascade-control` (`voice/`).
    pub voice: Arc<voice::Voice>,
    /// What each repository lets a pull request be merged with (`pull_requests.rs`).
    pub capabilities: Arc<pull_requests::Capabilities>,
}

/// How many events the broadcast keeps for a subscriber that has not read them yet. A chat thread
/// streams its turn as `chat-thread` events, a delta at a time, so a long answer or a few chats at
/// once publish hundreds in a burst; a subscriber that falls this far behind is sent `reload`
/// (`ffi.rs`, the SSE route) and reads everything again, which a deep buffer keeps rare.
const EVENTS_CAPACITY: usize = 4096;

impl AppState {
    pub fn new(db: Database, instance_id: Option<String>) -> Self {
        let (events, _) = broadcast::channel(EVENTS_CAPACITY);
        Self {
            voice: Arc::new(voice::Voice::new(&db.data_dir)),
            db: Arc::new(db),
            events,
            instance_id,
            poller: poller::Poller::new(),
            forwarders: integrations::ForwarderManager::new(),
            permissions: agents::permission::Permissions::new(),
            limits: Arc::new(automation::Limits::default()),
            worker_stops: Arc::default(),
            usage: Arc::new(usage::Usage::default()),
            identity: Arc::default(),
            warmup: Arc::new(warmup::Warmup::default()),
            fetches: Arc::new(worktrees::Fetches::default()),
            kept: Arc::new(kept::Kept::default()),
            chat: Arc::new(chat::Chat::default()),
            remote: Arc::new(remote::Remote::default()),
            gateway: Arc::new(gateway::Gateway::default()),
            device: Arc::new(device::service::Devices::default()),
            subagents: Arc::new(integrations::Subagents::default()),
            capabilities: Arc::new(pull_requests::Capabilities::default()),
        }
    }

    pub(crate) async fn cached_login(&self) -> Option<String> {
        self.identity.login(|| {
            self.publish(Event::Sync { scope: Some("github-profile"), project_id: None });
        }).await
    }

    /// Tells every subscriber what changed.
    pub fn publish(&self, event: Event) {
        let _ = self.events.send(event.into());
    }

    /// Logs a line of activity and tells the app of it.
    pub async fn record(&self, kind: &str, payload: Value) {
        if let Ok(event) = self.db.add_event(kind, &payload).await {
            self.publish(Event::Activity { event });
        }
    }

    /// An agent hook relayed as it arrived, under its own `type`. Everything the backend says
    /// itself goes through `publish`.
    pub fn broadcast(&self, value: Value) {
        let _ = self.events.send(value);
    }
}

/// Starts the background services once the loopback listener is bound: the sync engine, and
/// the webhook forwarders for the repos of the projects that forward. The wiring lives here so
/// `integrations` need not know which module decides what is forwarded. Where new worktrees go
/// is settled before the app can read Settings.
pub async fn start_background(state: &AppState, port: u16) {
    worktrees::settle_location(state).await;
    worktrees::clear_removed(state);
    automation::start(state).await;
    state.poller.start(state.clone());
    let wanted: integrations::Wanted =
        Arc::new(|app: AppState| Box::pin(async move { automation::forward_repos(&app).await }));
    state.forwarders.start(state.clone(), port, wanted);
    state.device.frames().set_port(port);
    remote::resume(state).await;
}

/// Starts the iOS Simulator device manager (`device::service::start`).
pub use device::service::{start as start_devices, stop as stop_devices};

pub fn build_app(state: AppState) -> Router {
    let no_store = SetResponseHeaderLayer::overriding(
        header::CACHE_CONTROL,
        HeaderValue::from_static("no-store"),
    );

    Router::new()
        .route("/api/backend/health", get(routes::health))
        .route(
            gateway::MCP_PATH,
            post(gateway::mcp::post).get(gateway::mcp::not_allowed).delete(gateway::mcp::not_allowed),
        )
        .route(
            "/api/config",
            get(routes::get_config).post(routes::set_config),
        )
        .route("/api/xcode/cache/clear", post(routes::clear_xcode_cache))
        .route("/api/sounds", get(routes::sounds))
        .route("/api/sessions", post(sessions::create_session))
        .route(
            "/api/tasks",
            get(routes::get_tasks)
                .post(routes::upsert_task)
                .delete(routes::delete_task),
        )
        .route("/api/tasks/{id}/fork", post(fork::fork_task))
        .route("/api/tasks/{id}/continue", post(handoff::continue_task))
        .route("/api/tasks/{id}/handoff", get(handoff::pending))
        .route("/api/tasks/{id}/name", post(session_names::suggest))
        .route("/api/tasks/{id}", patch(routes::patch_task))
        .route(
            "/api/projects",
            get(routes::get_projects).post(routes::create_project),
        )
        .route(
            "/api/projects/{id}",
            get(routes::get_project)
                .put(routes::update_project)
                .delete(routes::delete_project),
        )
        .route("/api/projects/{id}/board", get(routes::project_board))
        .route("/api/detect-repo", get(routes::detect_repo))
        .route("/api/file", get(local::get_file).put(local::put_file))
        .route("/api/files", get(local::list_files))
        .route("/api/launch-target", get(local::launch_target))
        .route(
            "/api/worktree",
            get(local::resolve_worktree).post(local::create_worktree),
        )
        .route("/api/worktrees", get(local::list_worktrees_route))
        .route("/api/worktrees/shared", get(local::shared_worktrees_route))
        .route("/api/worktrees/shared/sizes", post(local::shared_worktree_sizes))
        .route("/api/worktrees/leftover/remove", post(local::remove_leftover_worktree))
        .route("/api/worktree/remove", post(local::remove_worktree))
        .route("/api/worktree/holders", get(local::worktree_holders))
        .route("/api/diff", get(local::diff))
        .route("/api/git/commit", post(local::git_commit))
        .route("/api/git/push", post(local::git_push))
        .route("/api/git/log", get(local::git_log))
        .route("/api/git/refs", get(local::git_refs))
        .route("/api/git/tracked", get(local::git_tracked))
        .route("/api/git/show", get(local::git_show))
        .route("/api/git/discard", post(local::git_discard))
        .route("/api/git/switch", post(local::git_switch))
        .route("/api/xcode/schemes", get(xcode::schemes))
        .route("/api/xcode/destinations", get(xcode::destinations))
        .route(
            "/api/xcode/build-settings",
            get(xcode::build_settings),
        )
        .route(
            "/api/ide/warmup",
            get(warmup::get_warmup).post(warmup::post_warmup),
        )
        .route("/api/prs/lookup", get(routes::lookup_pr))
        .route("/api/prs/tray", get(routes::prs_tray))
        .route("/api/github/profile", get(routes::github_profile))
        .route("/api/prs/viewed", post(routes::pr_viewed))
        .route("/api/pull-requests/rpc", post(pull_requests::rpc))
        .route("/api/dashboard", get(routes::dashboard))
        .route("/api/logs", get(routes::get_logs))
        .route("/api/logs/categories", get(routes::log_categories))
        .route("/api/logs/clear", post(routes::clear_logs))
        .route("/api/db", get(routes::inspect_db))
        .route("/api/poll", post(routes::poll))
        .route("/api/upstreams", get(routes::upstreams))
        .route("/api/jira/search", post(routes::jira_search))
        .route("/api/jira/site", get(integrations::jira_site))
        .route("/api/jira/{key}/transition", post(routes::jira_transition))
        .route("/api/jira/{key}/assign", post(routes::jira_assign))
        .route("/api/issues/search", post(routes::issues_search))
        .route("/api/issues/lookup", get(routes::issue_lookup))
        .route("/api/stream", get(routes::stream))
        .route("/api/remote", get(remote::routes::status))
        .route("/api/remote/enable", post(remote::routes::enable))
        .route("/api/remote/disable", post(remote::routes::disable))
        .route("/api/remote/tunnel", post(remote::routes::tunnel))
        .route("/api/remote/tunnels", post(remote::routes::allow_tunnels))
        .route("/api/remote/invitations", get(remote::routes::invitations).post(remote::routes::invite))
        .route("/api/remote/invitations/{id}", post(remote::routes::answer_invitation).delete(remote::routes::cancel_invitation))
        .route("/api/remote/clients", get(remote::routes::clients))
        .route("/api/remote/clients/{id}", delete(remote::routes::revoke))
        .route("/api/remote/clients/{id}/notifications", post(remote::routes::notify_client))
        .route(
            "/api/remote/pairing",
            get(remote::routes::pairing_state)
                .post(remote::routes::open_pairing)
                .delete(remote::routes::close_pairing),
        )
        .route("/api/remote/peers", get(remote::routes::peers))
        .route("/api/remote/peers/pair", post(remote::routes::pair))
        .route("/api/remote/peers/{id}", delete(remote::routes::forget_peer))
        .route("/api/remote/peers/{id}/connect", post(remote::routes::connect_peer))
        .route("/api/remote/peers/{id}/tasks", get(remote::routes::peer_tasks))
        .route("/api/remote/peers/{id}/projects", get(remote::routes::peer_projects))
        .route("/api/remote/peers/{id}/session-status", get(remote::routes::peer_session_status))
        .route("/api/remote/peers/{id}/session-transcript", get(remote::routes::peer_session_transcript))
        .route("/api/remote/peers/{id}/session-chat", get(remote::sync::peer_session_chat))
        .route("/api/remote/peers/{id}/session-browser", post(remote::routes::peer_session_browser))
        .route("/api/remote/peers/{id}/session-command", post(remote::routes::peer_session_command))
        .route("/api/remote/peers/{id}/handover", post(remote::handover::send))
        .route("/api/session-sync", post(remote::sync::session_sync))
        .route("/api/session-step", get(remote::sync::session_step))
        .route("/api/session-page", get(remote::sync::session_page))
        .route("/api/session-chat", get(remote::sync::session_chat))
        .route("/api/remote/peers/{id}/session-step", get(remote::routes::peer_session_step))
        .route("/api/remote/peers/{id}/session-asks", get(remote::routes::peer_session_asks))
        .route("/api/remote/peers/{id}/session-completions", get(remote::routes::peer_session_completions))
        .route("/api/remote/peers/{id}/session-answer", post(remote::routes::peer_session_answer))
        .route("/api/remote/peers/{id}/session-input", post(remote::routes::peer_session_input))
        .route("/api/remote/peers/{id}/session-send", post(remote::routes::peer_session_send))
        .route("/api/remote/command-result", post(remote::routes::command_result))
        .route("/api/remote/session-status", post(remote::routes::set_session_status))
        .route("/api/remote/session-draft", post(remote::sync::set_draft))
        .route("/api/remote/peers/{id}/chat/rpc", post(remote::routes::peer_chat_rpc))
        .route("/api/remote/peers/{id}/terminal", post(remote::routes::open_peer_terminal))
        .route("/api/remote/peers/{id}/live", post(remote::routes::open_peer_live))
        .route("/api/remote/terminal-daemon", post(remote::routes::set_terminal_daemon))
        .route("/api/usage", get(usage::get))
        .route("/api/agent/catalog", get(agents::catalog))
        .route("/api/agent/status", get(agents::status))
        .route("/api/agent/conversation", get(agents::conversation))
        .route("/api/agent/transcript", get(routes::agent_transcript))
        .route("/api/search", post(search::search))
        .route("/api/latest", post(latest::latest))
        // Its own limit, past the router's: an attachment comes as base64 (`chat::RPC_BODY_LIMIT`).
        .route("/api/chat/rpc", post(chat::rpc).layer(DefaultBodyLimit::max(chat::RPC_BODY_LIMIT)))
        .route("/api/device/rpc", post(device::rpc::rpc))
        .route("/api/device/frames", post(device::routes::frames))
        .route(device::frames::WS_PATH, get(device::frames::route))
        .route("/api/agent/commands", get(agents::commands))
        .route("/api/agent/last-hook", get(integrations::last_hook))
        .route("/api/agent/permission", post(agents::permission::answer))
        .route("/api/agent/permission/screen", post(agents::permission::screen))
        .route("/api/hooks/permission", post(agents::permission::request))
        .route("/api/forwarders/fix", post(automation::routes::fix_forwarder))
        .route(
            "/api/automations",
            get(automation::routes::list).post(automation::routes::create),
        )
        .route("/api/automations/catalog", get(automation::routes::get_catalog))
        .route("/api/automations/samples", get(automation::routes::samples))
        .route("/api/automations/dry-run", post(automation::routes::dry_run))
        .route("/api/automations/runs", get(automation::routes::runs))
        .route(
            "/api/automations/settings",
            get(automation::routes::get_settings).put(automation::routes::put_settings),
        )
        .route(
            "/api/automations/{id}",
            get(automation::routes::get)
                .put(automation::routes::update)
                .delete(automation::routes::remove),
        )
        .route("/api/automations/{id}/stop", post(automation::routes::stop_run))
        .route("/api/automations/{id}/run", post(automation::routes::run_now))
        .route("/api/automations/{id}/launch", post(automation::routes::launch_report))
        .route("/api/cli-tools", get(integrations::cli_tools))
        .route("/api/codex-swap/accounts", get(integrations::codex_swap_accounts).post(integrations::add_codex_account))
        .route("/api/codex-swap/install", post(integrations::install_codex_swap))
        .route("/api/claude-swap/accounts", get(integrations::claude_swap_accounts).post(integrations::add_claude_account))
        .route("/api/claude-swap/install", post(integrations::install_claude_swap))
        .route("/api/agent-hooks", get(integrations::agent_hooks).post(integrations::update_hooks))
        .route(
            "/api/agent-hooks/{cli}",
            post(integrations::install_hook).delete(integrations::uninstall_hook),
        )
        .route("/api/hooks/turn-start", post(integrations::turn_start))
        .route("/api/hooks/turn-done", post(integrations::turn_done))
        .route("/api/hooks/session-start", post(integrations::session_start))
        .route("/api/hooks/tool", post(integrations::tool_event))
        .route("/api/hooks/open-url", post(integrations::open_url))
        .route("/api/hooks/relaunch", post(integrations::relaunch))
        .route("/webhook/github", post(integrations::github_webhook))
        .merge(voice::routes())
        .layer(no_store)
        .layer(DefaultBodyLimit::max(15 * 1024 * 1024))
        .layer(TraceLayer::new_for_http())
        .with_state(state)
}

pub async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let terminate = async {
        if let Ok(mut signal) =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            signal.recv().await;
        }
    };
    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();
    tokio::select! { _ = ctrl_c => {}, _ = terminate => {}, _ = parent_exit() => {} }
}

async fn parent_exit() {
    let Some(pid) = std::env::var("CASCADE_NATIVE_PARENT_PID")
        .ok()
        .and_then(|value| value.parse::<i32>().ok())
        .filter(|pid| *pid > 1)
    else {
        std::future::pending::<()>().await;
        return;
    };
    #[cfg(unix)]
    loop {
        let alive = unsafe { libc::kill(pid, 0) } == 0
            || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM);
        if !alive {
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    }
    #[cfg(not(unix))]
    std::future::pending::<()>().await;
}

#[cfg(test)]
mod route_contract {
    /// The native app addresses this backend through `macos/Services/Backend/Routes.swift`, which
    /// used to be generated by node from a shared contract, and checked by a node test. The app
    /// is native Swift over this crate now, so the contract is asserted here instead: every path
    /// the Swift constants name must be a route this router actually serves.
    ///
    /// Swift writes `:key`, axum writes `{key}`; both are normalised to `{}` so the comparison is
    /// about the SHAPE of the path, not the parameter's name.
    fn normalise(path: &str) -> String {
        path.split('/')
            .map(|segment| {
                if segment.starts_with(':') || (segment.starts_with('{') && segment.ends_with('}'))
                {
                    "{}"
                } else {
                    segment
                }
            })
            .collect::<Vec<_>>()
            .join("/")
    }

    fn literals(source: &str, pattern: &str) -> Vec<String> {
        let mut found = Vec::new();
        for part in source.split(pattern).skip(1) {
            let Some(rest) = part.trim_start().strip_prefix('"') else {
                continue;
            };
            if let Some(end) = rest.find('"') {
                let path = &rest[..end];
                if path.starts_with("/api/") {
                    found.push(normalise(path));
                }
            }
        }
        found
    }

    #[test]
    fn every_route_the_native_app_names_is_served() {
        let router = literals(include_str!("lib.rs"), ".route(");
        let swift = literals(
            include_str!("../../../macos/Services/Backend/Routes.swift"),
            "=",
        );
        assert!(swift.len() > 40, "parsed too few Swift routes: {swift:?}");
        let missing: Vec<_> = swift
            .iter()
            .filter(|path| !router.contains(path))
            .collect();
        assert!(
            missing.is_empty(),
            "the native app names routes this backend does not serve: {missing:?}"
        );
    }
}
