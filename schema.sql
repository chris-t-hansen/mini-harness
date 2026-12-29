-- Mini bash AI harness — schema (idempotent; safe to re-run)
PRAGMA journal_mode=WAL;

CREATE TABLE IF NOT EXISTS sessions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  started_at TEXT DEFAULT (datetime('now')),
  title TEXT,
  cwd TEXT,
  current_profile TEXT,     -- active profile, updated on every switch
  current_model  TEXT,
  current_base_url TEXT
);

CREATE TABLE IF NOT EXISTS messages (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  session_id INTEGER NOT NULL REFERENCES sessions(id),
  role TEXT NOT NULL,        -- system|user|assistant (tool results are user text)
  content TEXT,
  thinking TEXT,             -- reasoning trace: stored, never sent to providers
  model TEXT,                -- which model produced this turn
  created_at TEXT DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS tool_calls (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  session_id INTEGER,
  message_id INTEGER,
  name TEXT, args_json TEXT, result TEXT,
  exit_code INTEGER, duration_ms INTEGER,
  approved INTEGER DEFAULT 0,
  created_at TEXT DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS api_calls (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  session_id INTEGER,
  request_json TEXT, response_json TEXT,
  http_status INTEGER,
  prompt_tokens INTEGER, completion_tokens INTEGER,
  latency_ms INTEGER,
  created_at TEXT DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS session_events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  session_id INTEGER,
  kind TEXT,                 -- session_start | profile_switch | ...
  detail_json TEXT,
  created_at TEXT DEFAULT (datetime('now'))
);
