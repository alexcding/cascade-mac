//! What the backend tells the app, typed. The app decodes each one as `ServerEvent` by its
//! `type`, so the variant names (kebab-case) and field names (camelCase) here are that contract.
//! `AppState::publish` sends one; the one untyped path left is an agent hook relayed as it came.

use serde::Serialize;
use serde_json::Value;

#[derive(Debug, Clone, Serialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum Event {
    /// A snapshot changed. `scope` says which (`prs`, `usage`, `tickets` for My Tickets' kept
    /// searches); none is a project edit, which the app answers with a full refresh.
    Sync {
        #[serde(skip_serializing_if = "Option::is_none")]
        scope: Option<&'static str>,
        #[serde(rename = "projectId", skip_serializing_if = "Option::is_none")]
        project_id: Option<String>,
    },
    /// A service the syncs ask stopped answering, or answers again; `name` is `github` or
    /// `jira`. Told once each way, in place of an error for every project it serves.
    Upstream { name: &'static str, reachable: bool },
    /// A board's Jira snapshot changed; `id` is `board:<project>`.
    JiraSync { id: String },
    /// The session records changed.
    Tasks,
    /// A local program asks the app to look at or work its interface (`voice/control.rs`); the app
    /// answers through `POST /api/control/result` with `key`. `op` is `look` or `do`, `args` the
    /// actions of a `do`.
    Control { key: String, op: String, args: Value },
    /// Voice control's task changes from a turn whose actions were answered early (`voice/intent.rs`).
    VoiceTasks { args: Value },
    /// A paired Mac asks this Mac's app to do something with a session (`remote::commands`); the
    /// app answers through `POST /api/remote/command-result` with `key`.
    RemoteCommand {
        key: String,
        op: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        task: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        project: Option<String>,
        args: Value,
    },
    /// The app's answer to a paired Mac's command, which that Mac alone hears (`client`).
    SessionCommandDone {
        key: String,
        client: String,
        ok: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<String>,
        data: Value,
    },
    /// The sessions' agent states the app reported changed (`POST /api/remote/session-status`),
    /// for paired Macs to read again.
    SessionStatus,
    /// The backend's config changed.
    Config,
    /// A review was acknowledged.
    Reviews,
    /// Events were missed on the way to this subscriber; it should refetch everything.
    Reload,
    /// A line of activity, as `GET /api/logs?category=event` lists it.
    Activity { event: Value },
    /// An automation, or the automations' settings or runs, changed.
    Automations {
        #[serde(skip_serializing_if = "Option::is_none")]
        scope: Option<&'static str>,
        #[serde(skip_serializing_if = "Option::is_none")]
        id: Option<String>,
    },
    /// A scheduled automation made or chose a session: the app starts its agent with the prompt,
    /// in a new conversation when `fresh`, else resuming the session's own.
    /// The app answers through `POST /api/automations/{automationId}/launch` with the run's `key`.
    AutomationLaunch {
        #[serde(rename = "taskId")]
        task_id: String,
        prompt: String,
        fresh: bool,
        automation: String,
        #[serde(rename = "automationId")]
        automation_id: String,
        key: String,
        /// Older sessions this automation's New runs made, past the ones it keeps and with nothing
        /// unsaved or unpushed in their worktrees: the app removes them as Remove Session would.
        prune: Vec<String>,
    },
    /// An IDE warm-up moved; the same fields the warm-up endpoint answers with.
    IdeWarmup {
        worktree: String,
        status: String,
        label: String,
        message: String,
    },
    /// A terminal's `BROWSER` asked for a web address to open.
    TerminalOpenUrl {
        #[serde(rename = "runId")]
        run_id: String,
        url: String,
    },
    /// An agent is waiting on a tool approval.
    AgentPermission {
        id: String,
        #[serde(rename = "runId")]
        run_id: String,
        request: Value,
        cli: String,
    },
    /// The approval was answered, left to the CLI's own prompt, or is no longer waited on.
    AgentPermissionDone {
        id: String,
        #[serde(rename = "runId")]
        run_id: String,
        outcome: &'static str,
        /// The answer to one read from the terminal's screen, which the app presses there.
        #[serde(skip_serializing_if = "Option::is_none")]
        choice: Option<&'static str>,
    },
    /// A running agent's tool call or subagent started or ended, as its hooks report it: `phase`
    /// is `start`, `done` or `failed` for a call, `subagent-start` or `subagent-done` for a
    /// subagent. `kind` is the CLI's tool in the kinds every CLI shares; `agentId` names the
    /// subagent — the one starting or stopping, or the one that made the call — and `agentType`
    /// what kind of subagent it is.
    AgentTool {
        #[serde(rename = "runId")]
        run_id: String,
        cli: String,
        #[serde(rename = "sessionId")]
        session_id: String,
        phase: &'static str,
        #[serde(rename = "toolUseId")]
        tool_use_id: Option<String>,
        tool: Option<String>,
        kind: Option<&'static str>,
        label: Option<String>,
        /// The agent's own words for the call, when it gave any (Claude's `description`).
        about: Option<String>,
        #[serde(rename = "agentId")]
        agent_id: Option<String>,
        #[serde(rename = "agentType")]
        agent_type: Option<String>,
    },
    /// Events a chat thread took, in order, each with its `sequence` (Synara's
    /// `OrchestrationEvent`s): the page showing the thread applies them, and reads the thread again
    /// past a gap.
    ChatThread {
        #[serde(rename = "threadId")]
        thread_id: String,
        events: Value,
    },
    /// A chat's list-level fields changed (`OrchestrationThreadShell`): its title or status.
    ChatShell { shell: Value },
    /// A chat was deleted.
    ChatRemoved {
        #[serde(rename = "threadId")]
        thread_id: String,
    },
    /// The Macs paired to see this one's sessions changed: one paired, or one was revoked.
    RemoteClients,
    /// A first phone looks at this Mac, or the last one stopped: one that did may soon ask for a way in from
    /// another network (`RemoteMeeting`).
    RemoteListening { listening: bool },
    /// This Mac's listener went on or off (`GET /api/remote`): the app advertises it while it is on.
    RemoteHost,
    /// The Macs this one paired with changed.
    RemotePeers,
    /// The pairing window opened, closed, paired a Mac or used its attempts up
    /// (`GET /api/remote/pairing`).
    RemotePairing,
    /// An invitation was made, used or cancelled, or a device asks to be let in with one
    /// (`GET /api/remote/invitations`).
    RemoteInvitations,
    /// Something of `task` that paired devices which are not looking want to hear of: its agent waits for an
    /// answer, or finished. The app tells them through iCloud, at the `places` they are met.
    RemoteNews { task: String, asks: bool, places: Vec<String> },
    /// An event a paired Mac told this one, as it told it (`remote::links`).
    Remote { peer: String, relayed: Value },
    /// Whether a paired Mac answers changed: `connecting`, `online`, `offline`, `revoked` or `changed`.
    RemotePeer { peer: String, reach: &'static str },
    /// What an owner's Simulator pane shows changed (`device::manager::OwnerDeviceState`). The
    /// owner is the working folder the pane's session or chat works in.
    Device { owner: String, state: Value },
    /// An agent drove a device: the owner's Simulator pane should open on it. Once per owner and
    /// device.
    DeviceOpenPane {
        owner: String,
        udid: String,
        reason: crate::device::manager::OpenPaneReason,
    },
}

impl Event {
    /// What a subscriber that fell behind is told in place of the events it missed: refetch
    /// everything. Both transports, the embedded callback and SSE, answer a lag with this, once.
    pub fn lagged() -> String {
        serde_json::to_string(&Event::Reload).expect("an event serializes")
    }
}

impl From<Event> for Value {
    fn from(event: Event) -> Value {
        serde_json::to_value(event).expect("an event serializes")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn events_serialize_to_the_shapes_the_app_decodes() {
        let sync: Value = Event::Sync {
            scope: Some("prs"),
            project_id: Some("p1".into()),
        }
        .into();
        assert_eq!(sync, json!({"type":"sync","scope":"prs","projectId":"p1"}));
        let edit: Value = Event::Sync {
            scope: None,
            project_id: None,
        }
        .into();
        assert_eq!(edit, json!({"type":"sync"}));
        assert_eq!(Value::from(Event::Tasks), json!({"type":"tasks"}));
        assert_eq!(Value::from(Event::Reload), json!({"type":"reload"}));
        assert_eq!(Value::from(Event::RemoteClients), json!({"type":"remote-clients"}));
        assert_eq!(Value::from(Event::RemoteListening { listening: true }), json!({"type":"remote-listening","listening":true}));
        assert_eq!(Value::from(Event::RemoteHost), json!({"type":"remote-host"}));
        assert_eq!(Value::from(Event::RemotePeers), json!({"type":"remote-peers"}));
        assert_eq!(Value::from(Event::RemotePairing), json!({"type":"remote-pairing"}));
        assert_eq!(Value::from(Event::RemoteInvitations), json!({"type":"remote-invitations"}));
        assert_eq!(
            Value::from(Event::RemoteNews { task: "t".into(), asks: true, places: vec!["a".into()] }),
            json!({"type":"remote-news","task":"t","asks":true,"places":["a"]})
        );
        assert_eq!(
            Value::from(Event::Remote { peer: "ab".into(), relayed: json!({"type":"tasks"}) }),
            json!({"type":"remote","peer":"ab","relayed":{"type":"tasks"}})
        );
        assert_eq!(
            Value::from(Event::RemotePeer { peer: "ab".into(), reach: "online" }),
            json!({"type":"remote-peer","peer":"ab","reach":"online"})
        );
        assert_eq!(
            Value::from(Event::JiraSync {
                id: "board:p1".into()
            }),
            json!({"type":"jira-sync","id":"board:p1"})
        );
        assert_eq!(
            Value::from(Event::Automations {
                scope: Some("runs"),
                id: Some("a".into())
            }),
            json!({"type":"automations","scope":"runs","id":"a"})
        );
        assert_eq!(
            Value::from(Event::TerminalOpenUrl {
                run_id: "r".into(),
                url: "https://x".into()
            }),
            json!({"type":"terminal-open-url","runId":"r","url":"https://x"})
        );
        assert_eq!(
            Value::from(Event::AgentPermissionDone {
                id: "i".into(),
                run_id: "r".into(),
                outcome: "answered",
                choice: None
            }),
            json!({"type":"agent-permission-done","id":"i","runId":"r","outcome":"answered"})
        );
        assert_eq!(Value::from(Event::Config), json!({"type":"config"}));
        assert_eq!(Value::from(Event::Reviews), json!({"type":"reviews"}));
        assert_eq!(
            Value::from(Event::Activity {
                event: json!({"type":"pr_merged"})
            }),
            json!({"type":"activity","event":{"type":"pr_merged"}})
        );
        assert_eq!(
            Value::from(Event::IdeWarmup {
                worktree: "/w".into(),
                status: "running".into(),
                label: "Resolving packages".into(),
                message: String::new()
            }),
            json!({"type":"ide-warmup","worktree":"/w","status":"running","label":"Resolving packages","message":""})
        );
        assert_eq!(
            Value::from(Event::AgentPermission {
                id: "i".into(),
                run_id: "r".into(),
                request: json!({"tool":"Bash"}),
                cli: "claude".into()
            }),
            json!({"type":"agent-permission","id":"i","runId":"r","request":{"tool":"Bash"},"cli":"claude"})
        );
        assert_eq!(
            Value::from(Event::AgentTool {
                run_id: "r".into(),
                cli: "claude".into(),
                session_id: "s".into(),
                phase: "start",
                tool_use_id: Some("t".into()),
                tool: Some("Bash".into()),
                kind: Some("run"),
                label: Some("ls".into()),
                about: Some("List the files".into()),
                agent_id: None,
                agent_type: None
            }),
            json!({"type":"agent-tool","runId":"r","cli":"claude","sessionId":"s","phase":"start","toolUseId":"t",
                   "tool":"Bash","kind":"run","label":"ls","about":"List the files","agentId":null,"agentType":null})
        );
        assert_eq!(
            Value::from(Event::ChatThread { thread_id: "t".into(), events: json!([{"sequence": 1}]) }),
            json!({"type":"chat-thread","threadId":"t","events":[{"sequence":1}]})
        );
        assert_eq!(
            Value::from(Event::ChatShell { shell: json!({"id": "t"}) }),
            json!({"type":"chat-shell","shell":{"id":"t"}})
        );
        assert_eq!(
            Value::from(Event::ChatRemoved { thread_id: "t".into() }),
            json!({"type":"chat-removed","threadId":"t"})
        );
        assert_eq!(
            Value::from(Event::Device { owner: "/w".into(), state: json!({"version": 1}) }),
            json!({"type":"device","owner":"/w","state":{"version":1}})
        );
        assert_eq!(
            Value::from(Event::DeviceOpenPane {
                owner: "/w".into(),
                udid: "U".into(),
                reason: crate::device::manager::OpenPaneReason::AgentLaunch
            }),
            json!({"type":"device-open-pane","owner":"/w","udid":"U","reason":"agent-launch"})
        );
    }
}
