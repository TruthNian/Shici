-- Body compression only. Keep original event identities, hashes and cursors.
CREATE TABLE event_payload_archives (
  archive_id TEXT NOT NULL,
  workspace_id TEXT NOT NULL REFERENCES workspaces(workspace_id),
  unpacked_bytes INTEGER NOT NULL CHECK(unpacked_bytes BETWEEN 1 AND 524288),
  compressed BLOB NOT NULL CHECK(length(compressed)>0),
  PRIMARY KEY(workspace_id,archive_id)
) WITHOUT ROWID;

CREATE TABLE event_archive_progress (
  id INTEGER PRIMARY KEY CHECK(id=1),
  seq INTEGER NOT NULL
);
