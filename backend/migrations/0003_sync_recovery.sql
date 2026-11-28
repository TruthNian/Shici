-- Additive protocol-2 recovery metadata. Existing events, devices and grants
-- keep their original identities and contents; legacy claims leave these NULL.
ALTER TABLE pairings ADD COLUMN claim_id TEXT;
ALTER TABLE pairings ADD COLUMN claim_token_sha256 TEXT;

CREATE INDEX restore_workspace_page
  ON restore_points(workspace_id,removed,created_at DESC,point_id DESC);
