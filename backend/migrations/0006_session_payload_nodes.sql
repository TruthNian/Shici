-- Physical storage only. Existing event ids, original hashes, cursor coordinates
-- and protocol-2 payloads remain unchanged. Components never cross workspaces.
ALTER TABLE events ADD COLUMN payload_node_count INTEGER;
ALTER TABLE events ADD COLUMN payload_node_bytes INTEGER;

CREATE TABLE session_payload_nodes (
  workspace_id TEXT NOT NULL REFERENCES workspaces(workspace_id),
  node_sha256 TEXT NOT NULL CHECK(length(node_sha256)=64 AND node_sha256 NOT GLOB '*[^0-9a-f]*'),
  node_json TEXT NOT NULL CHECK(json_valid(node_json)),
  canonical_bytes INTEGER NOT NULL CHECK(canonical_bytes>0 AND canonical_bytes<=589824),
  PRIMARY KEY(workspace_id,node_sha256)
) WITHOUT ROWID;

CREATE TRIGGER reject_payload_node_conflict BEFORE INSERT ON session_payload_nodes
WHEN EXISTS(SELECT 1 FROM session_payload_nodes WHERE workspace_id=NEW.workspace_id
  AND node_sha256=NEW.node_sha256
  AND (node_json<>NEW.node_json OR canonical_bytes<>NEW.canonical_bytes))
BEGIN SELECT RAISE(ABORT,'payload_node_conflict'); END;
