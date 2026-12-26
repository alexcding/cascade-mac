CREATE TABLE IF NOT EXISTS config (key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS projects (
  id TEXT PRIMARY KEY, name TEXT NOT NULL DEFAULT '', repo TEXT NOT NULL DEFAULT '',
  workspace TEXT NOT NULL DEFAULT '', jira_project_key TEXT NOT NULL DEFAULT '',
  merge_transition TEXT NOT NULL DEFAULT '', forward_webhooks INTEGER NOT NULL DEFAULT 1,
  fix_version_enabled INTEGER NOT NULL DEFAULT 0, fix_version_prefix TEXT NOT NULL DEFAULT '',
  fix_version_script TEXT NOT NULL DEFAULT '', ide TEXT NOT NULL DEFAULT '',
  ide_cmd TEXT NOT NULL DEFAULT '', ide_target TEXT NOT NULL DEFAULT '', run_scheme TEXT NOT NULL DEFAULT '',
  run_sim TEXT NOT NULL DEFAULT '', worktree_setup TEXT NOT NULL DEFAULT '',
  worktree_include TEXT NOT NULL DEFAULT '', issues_enabled INTEGER NOT NULL DEFAULT 1,
  board_enabled INTEGER NOT NULL DEFAULT 0, icon TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS links (
  id TEXT PRIMARY KEY, pr_number INTEGER, pr_repo TEXT, jira_key TEXT, project_id TEXT, created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS tasks (
  id TEXT PRIMARY KEY, project_id TEXT NOT NULL, workspace TEXT NOT NULL, worktree TEXT NOT NULL,
  branch TEXT, title TEXT, kind TEXT, url TEXT, jira_key TEXT, cli TEXT, session_id TEXT,
  created_at TEXT NOT NULL,
  run_scheme TEXT NOT NULL DEFAULT '', run_sim TEXT NOT NULL DEFAULT '',
  -- A name the user gave the session; empty means it is shown by its worktree folder.
  name TEXT NOT NULL DEFAULT '',
  -- What a forked session's agent starts from, until its own conversation exists.
  fork_from TEXT NOT NULL DEFAULT '',
  -- The session a fork was made from, kept for good so the sidebar can mark it.
  forked_from TEXT NOT NULL DEFAULT '',
  -- The simulator made for the session, deleted with it.
  made_sim TEXT NOT NULL DEFAULT ''
);
-- Each stay of an agent in a session that was continued in another (`handoff.rs`), in order: the
-- conversation it was in, the handoff it was given, whether that reached it (`told`), and what was
-- said in it (`content`, empty while the stay goes on). A session never continued has none.
CREATE TABLE IF NOT EXISTS session_stays (
  task_id TEXT NOT NULL, seq INTEGER NOT NULL, cli TEXT NOT NULL, conversation_id TEXT NOT NULL DEFAULT '',
  transcript TEXT NOT NULL DEFAULT '', handoff_id TEXT NOT NULL DEFAULT '', told INTEGER NOT NULL DEFAULT 0,
  content TEXT NOT NULL DEFAULT '', PRIMARY KEY (task_id, seq)
);
CREATE TABLE IF NOT EXISTS review_state (key TEXT PRIMARY KEY, requested_at TEXT, viewed_at TEXT);
-- The pull requests pinned to the top of the Pull Requests page.
CREATE TABLE IF NOT EXISTS pr_pins (project_id TEXT NOT NULL, number INTEGER NOT NULL, PRIMARY KEY (project_id, number));
CREATE TABLE IF NOT EXISTS automations (
  id TEXT PRIMARY KEY, name TEXT NOT NULL DEFAULT '', mode TEXT NOT NULL DEFAULT 'off', armed_at TEXT,
  trigger TEXT NOT NULL DEFAULT '{}', steps TEXT NOT NULL DEFAULT '[]', position INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
  -- What starts an automation, an event or a schedule, and a scheduled one's settings.
  kind TEXT NOT NULL DEFAULT 'event', schedule TEXT NOT NULL DEFAULT '{}'
);
-- The session a scheduled automation's last run started, which a Reuse run resumes.
CREATE TABLE IF NOT EXISTS automation_sessions (automation_id TEXT PRIMARY KEY, task_id TEXT NOT NULL);
-- Every session a scheduled automation's New runs made, so the oldest can be cleaned up.
CREATE TABLE IF NOT EXISTS automation_run_sessions (
  automation_id TEXT NOT NULL, task_id TEXT NOT NULL, created_at TEXT NOT NULL, PRIMARY KEY (automation_id, task_id)
);
CREATE TABLE IF NOT EXISTS automation_fired (
  automation_id TEXT NOT NULL, event_key TEXT NOT NULL, fired_at TEXT NOT NULL,
  PRIMARY KEY (automation_id, event_key)
);
-- This Mac's listener for other Macs (src/remote, docs/remote/05-mac-to-mac.md): one row, made on
-- first enable. The certificate and its key are DER; the port is kept so a paired Mac's address stays good.
CREATE TABLE IF NOT EXISTS remote_host (
  id INTEGER PRIMARY KEY CHECK (id = 1), enabled INTEGER NOT NULL DEFAULT 0, port INTEGER NOT NULL DEFAULT 0,
  cert_der BLOB NOT NULL, key_der BLOB NOT NULL
);
-- The Macs paired with this one. Only a hash of each one's token is kept; revoking deletes the row.
CREATE TABLE IF NOT EXISTS remote_clients (
  id TEXT PRIMARY KEY, label TEXT NOT NULL DEFAULT '', token_sha256 TEXT NOT NULL UNIQUE,
  created_at TEXT NOT NULL, last_seen_at TEXT
);
-- Invitations not used yet. Their tokens only ask to be let in; an accepted one becomes the client of its id.
CREATE TABLE IF NOT EXISTS remote_invitations (
  id TEXT PRIMARY KEY, token_sha256 TEXT NOT NULL UNIQUE, expires INTEGER NOT NULL
);
-- A client that replaced an invited one, and the invitation its place in iCloud is named for.
CREATE TABLE IF NOT EXISTS remote_guests (client TEXT PRIMARY KEY, invitation TEXT NOT NULL);
-- The paired devices that want notifications.
CREATE TABLE IF NOT EXISTS remote_notified (client TEXT PRIMARY KEY);
-- The Macs this one paired with, to see their sessions: `id` is the SHA-256 of the certificate
-- every connection pins; where they were reached, and the token each request carries.
CREATE TABLE IF NOT EXISTS remote_peers (
  id TEXT PRIMARY KEY, name TEXT NOT NULL DEFAULT '', addresses TEXT NOT NULL DEFAULT '[]',
  token TEXT NOT NULL, created_at TEXT NOT NULL
);

-- One ACP worker per project. Keep its last checkpoint across resets of logs.db.
CREATE TABLE IF NOT EXISTS automation_acp (
  project_id TEXT PRIMARY KEY, automation_id TEXT NOT NULL, event_key TEXT NOT NULL,
  task_id TEXT NOT NULL DEFAULT '', session_id TEXT NOT NULL DEFAULT '',
  stage TEXT NOT NULL, turn INTEGER NOT NULL DEFAULT 0, active INTEGER NOT NULL
);
