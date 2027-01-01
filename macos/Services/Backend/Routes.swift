// The paths this app addresses the Rust backend on. Hand-maintained since the node
// generator was removed; `route_contract` in crates/cascade-backend/src/lib.rs fails the
// build if a path here is not a route the backend serves.
import Foundation

public enum Routes {
    public static let BACKEND_HEALTH = "/api/backend/health"
    public static let XCODE_CLEAR_CACHE = "/api/xcode/cache/clear"
    public static let CONFIG = "/api/config"
    public static let SOUNDS = "/api/sounds"
    /// One request creates a session: worktree resolved, made or reused, main checkout freed if it
    /// held the branch, record written last.
    public static let SESSIONS = "/api/sessions"
    public static let TASKS = "/api/tasks"
    public static let TASK = "/api/tasks/:id"
    public static func task(_ value: String) -> String {
        "/api/tasks/\(encodeComponent(value))"
    }
    public static let TASK_FORK = "/api/tasks/:id/fork"
    public static func taskFork(_ value: String) -> String {
        "/api/tasks/\(encodeComponent(value))/fork"
    }
    /// Moves the session to another agent, which is told what happened so far.
    public static let TASK_CONTINUE = "/api/tasks/:id/continue"
    public static func taskContinue(_ value: String) -> String {
        "/api/tasks/\(encodeComponent(value))/continue"
    }
    /// The handoff the session's agent has yet to be given.
    public static let TASK_HANDOFF = "/api/tasks/:id/handoff"
    public static func taskHandoff(_ value: String) -> String {
        "/api/tasks/\(encodeComponent(value))/handoff"
    }
    /// A name for the session from what it is about now, by its own CLI; not saved.
    public static let TASK_NAME = "/api/tasks/:id/name"
    public static func taskName(_ value: String) -> String {
        "/api/tasks/\(encodeComponent(value))/name"
    }
    public static let FILE = "/api/file"
    public static let FILES = "/api/files"
    public static let LAUNCH_TARGET = "/api/launch-target"
    public static let IDE_WARMUP = "/api/ide/warmup"
    public static let XCODE_SCHEMES = "/api/xcode/schemes"
    public static let XCODE_DESTINATIONS = "/api/xcode/destinations"
    public static let XCODE_BUILD_SETTINGS = "/api/xcode/build-settings"
    public static let DEVICE_RPC = "/api/device/rpc"
    public static let DEVICE_FRAMES = "/api/device/frames"
    public static let PROJECTS = "/api/projects"
    public static let PROJECT = "/api/projects/:id"
    public static func project(_ value: String) -> String {
        "/api/projects/\(value)"
    }
    public static let PROJECT_BOARD = "/api/projects/:id/board"
    public static func projectBoard(_ value: String) -> String {
        "/api/projects/\(value)/board"
    }
    public static let DETECT_REPO = "/api/detect-repo"
    public static let WORKTREE = "/api/worktree"
    public static let WORKTREES = "/api/worktrees"
    public static let WORKTREES_SHARED = "/api/worktrees/shared"
    public static let WORKTREES_SHARED_SIZES = "/api/worktrees/shared/sizes"
    public static let WORKTREE_LEFTOVER_REMOVE = "/api/worktrees/leftover/remove"
    public static let WORKTREE_REMOVE = "/api/worktree/remove"
    public static let WORKTREE_HOLDERS = "/api/worktree/holders"
    public static let DIFF = "/api/diff"
    public static let GIT_COMMIT = "/api/git/commit"
    public static let GIT_PUSH = "/api/git/push"
    public static let GIT_LOG = "/api/git/log"
    public static let GIT_REFS = "/api/git/refs"
    public static let GIT_TRACKED = "/api/git/tracked"
    public static let GIT_SWITCH = "/api/git/switch"
    public static let GIT_SHOW = "/api/git/show"
    public static let GIT_DISCARD = "/api/git/discard"
    public static let PR_LOOKUP = "/api/prs/lookup"
    public static let PRS_TRAY = "/api/prs/tray"
    public static let GITHUB_PROFILE = "/api/github/profile"
    public static let PRS_VIEWED = "/api/prs/viewed"
    public static let PULL_REQUESTS_RPC = "/api/pull-requests/rpc"
    public static let DASHBOARD = "/api/dashboard"
    public static let UPSTREAMS = "/api/upstreams"
    public static let JIRA_SITE = "/api/jira/site"
    public static let JIRA_SEARCH = "/api/jira/search"
    public static let JIRA_KEY_TRANSITION = "/api/jira/:key/transition"
    public static func jiraKeyTransition(_ value: String) -> String {
        "/api/jira/\(encodeComponent(value))/transition"
    }
    public static let JIRA_KEY_ASSIGN = "/api/jira/:key/assign"
    public static func jiraKeyAssign(_ value: String) -> String {
        "/api/jira/\(encodeComponent(value))/assign"
    }
    public static let ISSUES_SEARCH = "/api/issues/search"
    public static let ISSUE_LOOKUP = "/api/issues/lookup"
    public static let USAGE = "/api/usage"
    public static let AGENT_CATALOG = "/api/agent/catalog"
    public static let AGENT_STATUS = "/api/agent/status"
    public static let AGENT_CONVERSATION = "/api/agent/conversation"
    public static let AGENT_TRANSCRIPT = "/api/agent/transcript"
    public static let SESSION_CHAT = "/api/session-chat"
    public static let SESSION_STEP = "/api/session-step"
    public static let SEARCH = "/api/search"
    public static let LATEST = "/api/latest"
    public static let AGENT_COMMANDS = "/api/agent/commands"
    public static let AGENT_LAST_HOOK = "/api/agent/last-hook"
    public static let AGENT_PERMISSION = "/api/agent/permission"
    public static let AGENT_PERMISSION_SCREEN = "/api/agent/permission/screen"
    /// The chat engine's calls: `{method, params}` → `{result}` or `{error:{message, code?}}`.
    public static let CHAT_RPC = "/api/chat/rpc"
    public static let LOGS = "/api/logs"
    public static let LOGS_CATEGORIES = "/api/logs/categories"
    public static let LOGS_CLEAR = "/api/logs/clear"
    public static let DB = "/api/db"
    public static let STREAM = "/api/stream"
    public static let FORWARDERS_FIX = "/api/forwarders/fix"
    public static let AUTOMATIONS = "/api/automations"
    public static let AUTOMATIONS_CATALOG = "/api/automations/catalog"
    public static let AUTOMATIONS_SAMPLES = "/api/automations/samples"
    public static let AUTOMATIONS_DRY_RUN = "/api/automations/dry-run"
    public static let AUTOMATIONS_RUNS = "/api/automations/runs"
    public static let AUTOMATIONS_SETTINGS = "/api/automations/settings"
    public static let AUTOMATION = "/api/automations/:id"
    public static func automation(_ value: String) -> String {
        "/api/automations/\(encodeComponent(value))"
    }
    public static let AUTOMATION_LAUNCH = "/api/automations/:id/launch"
    public static func automationLaunch(_ value: String) -> String {
        "/api/automations/\(encodeComponent(value))/launch"
    }
    public static let AUTOMATION_RUN = "/api/automations/:id/run"
    public static func automationRun(_ value: String) -> String {
        "/api/automations/\(encodeComponent(value))/run"
    }
    public static let AUTOMATION_STOP = "/api/automations/:id/stop"
    public static func automationStop(_ value: String) -> String {
        "/api/automations/\(encodeComponent(value))/stop"
    }
    /// Other Macs: this one's listener and the Macs paired with it (host), and the Macs this one
    /// paired with, read through its own backend (client). `docs/remote/05-mac-to-mac.md`.
    public static let REMOTE = "/api/remote"
    public static let REMOTE_ENABLE = "/api/remote/enable"
    public static let REMOTE_DISABLE = "/api/remote/disable"
    public static let REMOTE_TUNNEL = "/api/remote/tunnel"
    public static let REMOTE_TUNNELS = "/api/remote/tunnels"
    public static let REMOTE_INVITATIONS = "/api/remote/invitations"
    public static let REMOTE_INVITATION = "/api/remote/invitations/:id"
    public static func remoteInvitation(_ value: String) -> String {
        "/api/remote/invitations/\(encodeComponent(value))"
    }
    public static let REMOTE_CLIENTS = "/api/remote/clients"
    public static let REMOTE_CLIENT = "/api/remote/clients/:id"
    public static func remoteClient(_ value: String) -> String {
        "/api/remote/clients/\(encodeComponent(value))"
    }
    public static let REMOTE_CLIENT_NOTIFICATIONS = "/api/remote/clients/:id/notifications"
    public static func remoteClientNotifications(_ value: String) -> String {
        "/api/remote/clients/\(encodeComponent(value))/notifications"
    }
    public static let REMOTE_PAIRING = "/api/remote/pairing"
    public static let REMOTE_PEERS = "/api/remote/peers"
    public static let REMOTE_PEERS_PAIR = "/api/remote/peers/pair"
    public static let REMOTE_PEER = "/api/remote/peers/:id"
    public static func remotePeer(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))"
    }
    public static let REMOTE_PEER_CONNECT = "/api/remote/peers/:id/connect"
    public static func remotePeerConnect(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/connect"
    }
    public static let REMOTE_PEER_TASKS = "/api/remote/peers/:id/tasks"
    public static func remotePeerTasks(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/tasks"
    }
    public static let REMOTE_PEER_CHAT_RPC = "/api/remote/peers/:id/chat/rpc"
    public static func remotePeerChatRPC(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/chat/rpc"
    }
    public static let REMOTE_TERMINAL_DAEMON = "/api/remote/terminal-daemon"
    public static let REMOTE_PEER_PROJECTS = "/api/remote/peers/:id/projects"
    public static func remotePeerProjects(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/projects"
    }
    public static let REMOTE_SESSION_STATUS = "/api/remote/session-status"
    public static let REMOTE_SESSION_DRAFT = "/api/remote/session-draft"
    public static let REMOTE_PEER_SESSION_STATUS = "/api/remote/peers/:id/session-status"
    public static func remotePeerSessionStatus(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/session-status"
    }
    public static let REMOTE_PEER_SESSION_TRANSCRIPT = "/api/remote/peers/:id/session-transcript"
    public static func remotePeerSessionTranscript(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/session-transcript"
    }
    public static let REMOTE_PEER_SESSION_CHAT = "/api/remote/peers/:id/session-chat"
    public static func remotePeerSessionChat(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/session-chat"
    }
    public static let REMOTE_PEER_SESSION_BROWSER = "/api/remote/peers/:id/session-browser"
    public static func remotePeerSessionBrowser(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/session-browser"
    }
    public static let REMOTE_PEER_SESSION_COMMAND = "/api/remote/peers/:id/session-command"
    public static func remotePeerSessionCommand(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/session-command"
    }
    public static let REMOTE_PEER_HANDOVER = "/api/remote/peers/:id/handover"
    public static func remotePeerHandover(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/handover"
    }
    public static let REMOTE_PEER_SESSION_STEP = "/api/remote/peers/:id/session-step"
    public static func remotePeerSessionStep(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/session-step"
    }
    public static let REMOTE_PEER_SESSION_ASKS = "/api/remote/peers/:id/session-asks"
    public static func remotePeerSessionAsks(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/session-asks"
    }
    public static let REMOTE_PEER_SESSION_COMPLETIONS = "/api/remote/peers/:id/session-completions"
    public static func remotePeerSessionCompletions(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/session-completions"
    }
    public static let REMOTE_PEER_SESSION_ANSWER = "/api/remote/peers/:id/session-answer"
    public static func remotePeerSessionAnswer(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/session-answer"
    }
    public static let REMOTE_PEER_SESSION_INPUT = "/api/remote/peers/:id/session-input"
    public static func remotePeerSessionInput(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/session-input"
    }
    public static let REMOTE_PEER_SESSION_SEND = "/api/remote/peers/:id/session-send"
    public static func remotePeerSessionSend(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/session-send"
    }
    public static let REMOTE_COMMAND_RESULT = "/api/remote/command-result"
    public static let REMOTE_PEER_TERMINAL = "/api/remote/peers/:id/terminal"
    public static func remotePeerTerminal(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/terminal"
    }
    public static let REMOTE_PEER_LIVE = "/api/remote/peers/:id/live"
    public static func remotePeerLive(_ value: String) -> String {
        "/api/remote/peers/\(encodeComponent(value))/live"
    }
    public static let WEBHOOK_GITHUB = "/webhook/github"
    public static let CLI_TOOLS = "/api/cli-tools"
    public static let CODEX_SWAP_ACCOUNTS = "/api/codex-swap/accounts"
    public static let CODEX_SWAP_INSTALL = "/api/codex-swap/install"
    public static let CLAUDE_SWAP_ACCOUNTS = "/api/claude-swap/accounts"
    public static let CLAUDE_SWAP_INSTALL = "/api/claude-swap/install"
    public static let AGENT_HOOKS = "/api/agent-hooks"
    public static let AGENT_HOOK = "/api/agent-hooks/:cli"
    public static func agentHook(_ value: String) -> String {
        "/api/agent-hooks/\(value)"
    }
    public static let HOOK_TURN_START = "/api/hooks/turn-start"
    public static let HOOK_TURN_DONE = "/api/hooks/turn-done"
    public static let HOOK_SESSION_START = "/api/hooks/session-start"
    public static let HOOK_OPEN_URL = "/api/hooks/open-url"
    public static let HOOK_RELAUNCH = "/api/hooks/relaunch"
    public static let HOOK_PERMISSION = "/api/hooks/permission"
    public static let HOOK_TOOL = "/api/hooks/tool"

    private static func encodeComponent(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        return value.addingPercentEncoding(withAllowedCharacters: allowed)!
    }
}
