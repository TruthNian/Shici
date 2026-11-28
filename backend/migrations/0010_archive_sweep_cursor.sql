-- Revisiting older anchors must never delay archival of the new tail.
ALTER TABLE event_archive_progress ADD COLUMN sweep_seq INTEGER NOT NULL DEFAULT 0;
