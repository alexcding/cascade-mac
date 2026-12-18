-- chat.db. Tables are created if missing; there is no migration framework. Every row's `json`
-- is the Synara wire shape of what it holds, so new Synara fields need no column.

CREATE TABLE IF NOT EXISTS threads (
  id          TEXT PRIMARY KEY,
  -- A Cascade project id, or '' for a chat that belongs to no project.
  project_id  TEXT NOT NULL,
  deleted     INTEGER NOT NULL DEFAULT 0,
  updated_at  TEXT NOT NULL,
  json        TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS threads_by_project ON threads (project_id, deleted, updated_at);

CREATE TABLE IF NOT EXISTS messages (
  thread_id  TEXT NOT NULL REFERENCES threads (id) ON DELETE CASCADE,
  id         TEXT NOT NULL,
  ordinal    INTEGER NOT NULL,
  json       TEXT NOT NULL,
  PRIMARY KEY (thread_id, id)
);

CREATE TABLE IF NOT EXISTS activities (
  thread_id  TEXT NOT NULL REFERENCES threads (id) ON DELETE CASCADE,
  id         TEXT NOT NULL,
  ordinal    INTEGER NOT NULL,
  json       TEXT NOT NULL,
  PRIMARY KEY (thread_id, id)
);

CREATE TABLE IF NOT EXISTS proposed_plans (
  thread_id  TEXT NOT NULL REFERENCES threads (id) ON DELETE CASCADE,
  id         TEXT NOT NULL,
  ordinal    INTEGER NOT NULL,
  json       TEXT NOT NULL,
  PRIMARY KEY (thread_id, id)
);

CREATE TABLE IF NOT EXISTS checkpoints (
  thread_id  TEXT NOT NULL REFERENCES threads (id) ON DELETE CASCADE,
  id         TEXT NOT NULL,
  ordinal    INTEGER NOT NULL,
  json       TEXT NOT NULL,
  PRIMARY KEY (thread_id, id)
);

-- Synara `provider_session_runtime`: what picks a CLI's conversation up again.
CREATE TABLE IF NOT EXISTS provider_sessions (
  thread_id      TEXT PRIMARY KEY REFERENCES threads (id) ON DELETE CASCADE,
  provider       TEXT NOT NULL,
  resume_cursor  TEXT,
  updated_at     TEXT NOT NULL
);

-- A fork whose own first session has bound: from then on its conversation is its own, and its
-- source's is never forked again, whatever later clears `provider_sessions` (a revert, an edit,
-- a rollback, a stale resume).
CREATE TABLE IF NOT EXISTS fork_bindings (
  thread_id  TEXT PRIMARY KEY REFERENCES threads (id) ON DELETE CASCADE,
  bound_at   TEXT NOT NULL
);

-- Cascade, not Synara: what a chat started with from another agent conversation (a terminal
-- session's), as `ThreadKnowledgeSource` JSON. Used by its first session alone: once that binds,
-- `fork_bindings` notes it, as for a fork.
CREATE TABLE IF NOT EXISTS knowledge_sources (
  thread_id  TEXT PRIMARY KEY REFERENCES threads (id) ON DELETE CASCADE,
  source     TEXT NOT NULL
);

-- The last event `sequence` the engine numbered for each thread, so numbering continues after a
-- restart.
CREATE TABLE IF NOT EXISTS thread_sequences (
  thread_id  TEXT PRIMARY KEY,
  sequence   INTEGER NOT NULL
);

-- Cascade's own: the messages' text, indexed for the sidebar's Search (FTS5 trigrams, so any part
-- of a word matches, Chinese and Japanese included; case and accents folded).
-- Its rowid is the message row's; the triggers keep it in step with every write, and never fail
-- one: a row that is not JSON is indexed as empty.
CREATE VIRTUAL TABLE IF NOT EXISTS message_search USING fts5 (text, tokenize = 'trigram remove_diacritics 1');
CREATE TRIGGER IF NOT EXISTS message_search_insert AFTER INSERT ON messages BEGIN
  INSERT INTO message_search (rowid, text) VALUES (new.rowid, CASE WHEN json_valid(new.json) THEN coalesce(json_extract(new.json, '$.text'), '') ELSE '' END);
END;
CREATE TRIGGER IF NOT EXISTS message_search_update AFTER UPDATE OF json ON messages BEGIN
  DELETE FROM message_search WHERE rowid = old.rowid;
  INSERT INTO message_search (rowid, text) VALUES (new.rowid, CASE WHEN json_valid(new.json) THEN coalesce(json_extract(new.json, '$.text'), '') ELSE '' END);
END;
CREATE TRIGGER IF NOT EXISTS message_search_delete AFTER DELETE ON messages BEGIN
  DELETE FROM message_search WHERE rowid = old.rowid;
END;
