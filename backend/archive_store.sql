-- Standalone D1 archive binding. Authentication and event coordinates stay in
-- the primary database. A body is written here before the pointer is published.
CREATE TABLE event_payload_archives (
  archive_id TEXT NOT NULL,
  workspace_id TEXT NOT NULL,
  unpacked_bytes INTEGER NOT NULL CHECK(unpacked_bytes BETWEEN 1 AND 524288),
  compressed BLOB NOT NULL CHECK(length(compressed)>0),
  PRIMARY KEY(workspace_id,archive_id)
) WITHOUT ROWID;
