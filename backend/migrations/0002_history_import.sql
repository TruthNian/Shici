-- Run once after 0001, before publishing protocol 2. No history is deleted.
ALTER TABLE events ADD COLUMN event_sha256 TEXT;

CREATE TABLE imported_events (
  workspace_id TEXT NOT NULL REFERENCES workspaces(workspace_id),
  event_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  device_seq INTEGER NOT NULL,
  event_sha256 TEXT NOT NULL,
  carrier_id TEXT NOT NULL REFERENCES events(event_id),
  PRIMARY KEY(workspace_id,event_id),
  UNIQUE(workspace_id,device_id,device_seq)
);

CREATE TRIGGER reject_imported_id_conflict BEFORE INSERT ON imported_events
WHEN EXISTS(SELECT 1 FROM imported_events WHERE workspace_id=NEW.workspace_id AND
  (event_id=NEW.event_id OR (device_id=NEW.device_id AND device_seq=NEW.device_seq))
  AND (event_id<>NEW.event_id OR event_sha256<>NEW.event_sha256))
BEGIN SELECT RAISE(ABORT,'imported_event_conflict'); END;

CREATE TRIGGER reject_imported_live_conflict BEFORE INSERT ON imported_events
WHEN EXISTS(SELECT 1 FROM events WHERE workspace_id=NEW.workspace_id AND
  (event_id=NEW.event_id OR (device_id=NEW.device_id AND device_seq=NEW.device_seq))
  AND event_sha256 IS NOT NULL AND
  (event_id<>NEW.event_id OR event_sha256<>NEW.event_sha256))
BEGIN SELECT RAISE(ABORT,'imported_event_conflict'); END;

CREATE TRIGGER reject_live_imported_conflict BEFORE INSERT ON events
WHEN EXISTS(SELECT 1 FROM imported_events WHERE workspace_id=NEW.workspace_id AND
  (event_id=NEW.event_id OR (device_id=NEW.device_id AND device_seq=NEW.device_seq))
  AND (event_id<>NEW.event_id OR event_sha256<>NEW.event_sha256))
BEGIN SELECT RAISE(ABORT,'imported_event_conflict'); END;
