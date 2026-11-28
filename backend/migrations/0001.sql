PRAGMA foreign_keys = ON;
CREATE TABLE IF NOT EXISTS workspaces (
  workspace_id TEXT PRIMARY KEY,
  generation_id TEXT NOT NULL,
  revision INTEGER NOT NULL DEFAULT 1,
  config_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(config_json)),
  updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS devices (
  device_id TEXT PRIMARY KEY,
  workspace_id TEXT NOT NULL REFERENCES workspaces(workspace_id),
  name TEXT NOT NULL,
  token_sha256 TEXT NOT NULL UNIQUE,
  enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN(0,1)),
  created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS devices_workspace ON devices(workspace_id);
CREATE TABLE IF NOT EXISTS events (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  workspace_id TEXT NOT NULL REFERENCES workspaces(workspace_id),
  event_id TEXT NOT NULL UNIQUE,
  device_id TEXT NOT NULL REFERENCES devices(device_id),
  device_seq INTEGER NOT NULL,
  generation_id TEXT NOT NULL,
  type TEXT NOT NULL,
  occurred_at TEXT NOT NULL,
  learning_day TEXT NOT NULL,
  payload_json TEXT NOT NULL CHECK(json_valid(payload_json)),
  received_at TEXT NOT NULL,
  UNIQUE(device_id,device_seq)
);
CREATE INDEX IF NOT EXISTS events_workspace_cursor ON events(workspace_id,seq);
CREATE TRIGGER IF NOT EXISTS reject_event_id_conflict BEFORE INSERT ON events
WHEN EXISTS(SELECT 1 FROM events WHERE event_id=NEW.event_id AND
  (workspace_id<>NEW.workspace_id OR device_id<>NEW.device_id OR device_seq<>NEW.device_seq
   OR generation_id<>NEW.generation_id OR type<>NEW.type OR occurred_at<>NEW.occurred_at
   OR learning_day<>NEW.learning_day OR payload_json<>NEW.payload_json))
BEGIN SELECT RAISE(ABORT,'event_id_conflict'); END;
CREATE TRIGGER IF NOT EXISTS reject_device_seq_conflict BEFORE INSERT ON events
WHEN EXISTS(SELECT 1 FROM events WHERE device_id=NEW.device_id AND device_seq=NEW.device_seq
  AND event_id<>NEW.event_id)
BEGIN SELECT RAISE(ABORT,'device_seq_conflict'); END;
CREATE TABLE IF NOT EXISTS pairings (
  pairing_id TEXT PRIMARY KEY,
  workspace_id TEXT NOT NULL REFERENCES workspaces(workspace_id),
  code_sha256 TEXT NOT NULL UNIQUE,
  created_by TEXT NOT NULL REFERENCES devices(device_id),
  expires_at INTEGER NOT NULL,
  consumed_by TEXT,
  cancelled INTEGER NOT NULL DEFAULT 0 CHECK(cancelled IN(0,1))
);
CREATE INDEX IF NOT EXISTS pairings_active ON pairings(workspace_id,expires_at);
CREATE TABLE IF NOT EXISTS rate_limits (
  bucket TEXT PRIMARY KEY,
  count INTEGER NOT NULL,
  expires_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS restore_points (
  point_id TEXT PRIMARY KEY,
  workspace_id TEXT NOT NULL REFERENCES workspaces(workspace_id),
  created_by TEXT NOT NULL REFERENCES devices(device_id),
  generation_id TEXT NOT NULL,
  manifest_json TEXT NOT NULL CHECK(json_valid(manifest_json)),
  created_at TEXT NOT NULL,
  removed INTEGER NOT NULL DEFAULT 0 CHECK(removed IN(0,1))
);
CREATE INDEX IF NOT EXISTS restore_workspace ON restore_points(workspace_id,created_at);
CREATE TABLE IF NOT EXISTS generations (
  generation_id TEXT PRIMARY KEY,
  workspace_id TEXT NOT NULL REFERENCES workspaces(workspace_id),
  parent_id TEXT,
  point_id TEXT,
  created_by TEXT NOT NULL REFERENCES devices(device_id),
  created_at TEXT NOT NULL
);
