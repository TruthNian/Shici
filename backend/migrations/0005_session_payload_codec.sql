-- Column-only changes leave historical rows intact. NULL payload_bytes marks
-- pre-codec JSON. The Worker validates codec and length while decoding.
ALTER TABLE events ADD COLUMN payload_codec TEXT NOT NULL DEFAULT 'json';
ALTER TABLE events ADD COLUMN payload_bytes INTEGER;

DROP TRIGGER IF EXISTS reject_event_id_conflict;
CREATE TRIGGER reject_event_id_conflict BEFORE INSERT ON events
WHEN EXISTS(SELECT 1 FROM events WHERE event_id=NEW.event_id AND
  (workspace_id<>NEW.workspace_id OR device_id<>NEW.device_id OR device_seq<>NEW.device_seq
   OR generation_id<>NEW.generation_id OR type<>NEW.type OR occurred_at<>NEW.occurred_at
   OR learning_day<>NEW.learning_day OR
   CASE WHEN event_sha256 IS NOT NULL AND NEW.event_sha256 IS NOT NULL
        THEN event_sha256<>NEW.event_sha256
        ELSE payload_codec<>'json' OR NEW.payload_codec<>'json' OR payload_json<>NEW.payload_json
   END))
BEGIN SELECT RAISE(ABORT,'event_id_conflict'); END;
