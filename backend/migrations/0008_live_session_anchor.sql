-- The indexed identity is populated for eligible new writes with the live
-- gate on. Existing immutable rows and historical anchor links stay untouched.
ALTER TABLE events ADD COLUMN payload_session_id TEXT;

CREATE INDEX events_live_session_anchor ON events(workspace_id,generation_id,payload_session_id,seq DESC)
  WHERE payload_session_id IS NOT NULL AND payload_anchor_seq IS NULL;

DROP TRIGGER reject_inserting_session_delta;
CREATE TRIGGER validate_inserted_session_delta BEFORE INSERT ON events
WHEN (NEW.payload_codec='session-anchor-v1') <> (NEW.payload_anchor_seq IS NOT NULL)
  OR (NEW.payload_codec='session-anchor-v1' AND (
    NEW.type<>'session_saved' OR NEW.event_sha256 IS NULL OR NEW.payload_session_id IS NULL
    OR (SELECT COUNT(*) FROM events WHERE payload_anchor_seq=NEW.payload_anchor_seq)>=11
    OR NOT EXISTS(SELECT 1 FROM events a
      WHERE a.seq=NEW.payload_anchor_seq AND a.workspace_id=NEW.workspace_id
        AND a.generation_id=NEW.generation_id AND a.payload_session_id=NEW.payload_session_id
        AND a.type='session_saved' AND a.payload_anchor_seq IS NULL AND a.event_sha256 IS NOT NULL
        AND a.payload_codec IN ('json','gzip-base64')
        AND (a.device_id<>NEW.device_id OR a.device_seq<NEW.device_seq))))
BEGIN SELECT RAISE(ABORT,'invalid_live_session_anchor'); END;

CREATE TRIGGER validate_inserted_anchor_order AFTER INSERT ON events
WHEN NEW.payload_anchor_seq>=NEW.seq
BEGIN SELECT RAISE(ABORT,'invalid_live_session_anchor_order'); END;
