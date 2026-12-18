CREATE TABLE IF NOT EXISTS pr_snapshots (
  id TEXT PRIMARY KEY, prs TEXT NOT NULL DEFAULT '[]', last_synced TEXT, error TEXT
);
CREATE TABLE IF NOT EXISTS jira_snapshots (
  id TEXT PRIMARY KEY, items TEXT NOT NULL DEFAULT '[]', jql TEXT, last_synced TEXT, error TEXT, meta TEXT
);
CREATE TABLE IF NOT EXISTS pr_scope_snapshots (
  id TEXT NOT NULL, state TEXT NOT NULL, identity TEXT NOT NULL, prs TEXT NOT NULL DEFAULT '[]',
  last_synced TEXT, error TEXT, PRIMARY KEY (id, state)
);
-- What xcodebuild said about a worktree (schemes, destinations, build settings), kept against a
-- fingerprint of the project files. Key: "<worktree>\n<kind>\n...". `at`: when xcodebuild
-- answered, in Unix seconds.
CREATE TABLE IF NOT EXISTS xcode_answers (
  key TEXT PRIMARY KEY, stamp TEXT NOT NULL, value TEXT NOT NULL, at INTEGER NOT NULL DEFAULT 0
);
-- The last turn hook each terminal's agent sent (`agent-turn-start`, `agent-turn-done`,
-- `agent-session`), so an app relaunched under a running agent knows whether it is at its prompt.
-- Key: the terminal's run id. `at`: when it was heard, in Unix seconds.
CREATE TABLE IF NOT EXISTS agent_hooks (run_id TEXT PRIMARY KEY, event TEXT NOT NULL, at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS automation_pr_state (key TEXT PRIMARY KEY, repo TEXT NOT NULL, state TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS automation_jira_state (
  automation_id TEXT NOT NULL, key TEXT NOT NULL, status TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (automation_id, key)
);
-- The sidebar's Search over the sessions' agent conversations: each transcript's messages, read
-- a piece at a time as the file grows (`indexed`: the bytes read so far), in an FTS5 trigram
-- index, so any part of a word matches; case and accents folded. Regenerable, as the rest of this
-- file is.
CREATE TABLE IF NOT EXISTS transcript_files (id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE, indexed INTEGER NOT NULL);
CREATE VIRTUAL TABLE IF NOT EXISTS transcript_search USING fts5 (text, file UNINDEXED, tokenize = 'trigram remove_diacritics 1');
