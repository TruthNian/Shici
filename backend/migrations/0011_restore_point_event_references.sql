-- A listing can reference the already-synchronized immutable restore event.
ALTER TABLE restore_points ADD COLUMN source_event_seq INTEGER REFERENCES events(seq);
ALTER TABLE restore_points ADD COLUMN source_manifest_bytes INTEGER;
