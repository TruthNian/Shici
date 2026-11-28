-- Additive. Enable writes only after every Worker reader understands the codec.
ALTER TABLE events ADD COLUMN payload_anchor_seq INTEGER REFERENCES events(seq);

CREATE INDEX events_session_anchor ON events(payload_anchor_seq)
  WHERE payload_anchor_seq IS NOT NULL;

-- Existing append paths only insert full original payloads. Compaction keeps
-- original event identity and converts the already present row with CAS.
CREATE TRIGGER reject_inserting_session_delta BEFORE INSERT ON events
WHEN NEW.payload_codec='session-anchor-v1' OR NEW.payload_anchor_seq IS NOT NULL
BEGIN SELECT RAISE(ABORT,'session_anchor_requires_compaction'); END;

CREATE TRIGGER reject_invalid_session_anchor BEFORE UPDATE OF payload_codec,payload_anchor_seq ON events
WHEN (NEW.payload_codec='session-anchor-v1') <> (NEW.payload_anchor_seq IS NOT NULL)
  OR (NEW.payload_codec='session-anchor-v1' AND (
    NEW.type<>'session_saved' OR NEW.event_sha256 IS NULL
    OR EXISTS(SELECT 1 FROM events WHERE payload_anchor_seq=OLD.seq)
    OR NOT EXISTS(SELECT 1 FROM events a
      WHERE a.seq=NEW.payload_anchor_seq AND a.seq<NEW.seq
        AND a.workspace_id=NEW.workspace_id AND a.generation_id=NEW.generation_id
        AND a.type='session_saved' AND a.event_sha256 IS NOT NULL
        AND a.payload_anchor_seq IS NULL AND a.payload_codec IN ('json','gzip-base64','json-dag-v1'))))
BEGIN SELECT RAISE(ABORT,'invalid_session_anchor'); END;

CREATE TRIGGER protect_referenced_session_anchor BEFORE UPDATE ON events
WHEN EXISTS(SELECT 1 FROM events WHERE payload_anchor_seq=OLD.seq)
BEGIN SELECT RAISE(ABORT,'session_anchor_is_referenced'); END;
