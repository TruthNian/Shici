-- Event pages still use the INTEGER PRIMARY KEY range on seq.
DROP INDEX IF EXISTS events_workspace_cursor;
