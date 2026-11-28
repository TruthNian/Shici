import 'package:sqlite3/sqlite3.dart';

/// An acceleration of the legacy repair guard, not new learning evidence.
class LegacyFeedbackIndex {
  static void ensureSchema(Database db) => db.execute(r'''
    CREATE INDEX IF NOT EXISTS events_legacy_feedback_candidates
    ON events(generation_id,event_id)
    WHERE type='answer'
      AND json_extract(json,'$.payload.outcome')='independent'
      AND json_extract(json,'$.payload.kind') IN ('meaning','listening')
      AND cast(coalesce(json_extract(json,'$.payload.scoring_version'),1) AS INTEGER)<=1
  ''');

  // The repair list must be evaluated once, not once per historical answer.
  // NULL IDs never matched the original equality predicate and must not poison
  // NOT IN. TEXT conversion keeps the event_id column's original affinity.
  static const pendingQuery = r'''
    SELECT 1 FROM events e INDEXED BY events_legacy_feedback_candidates
    WHERE e.type='answer'
      AND (e.generation_id=? OR e.event_id IN
        (SELECT value FROM json_each(?)))
      AND json_extract(e.json,'$.payload.outcome')='independent'
      AND json_extract(e.json,'$.payload.kind') IN ('meaning','listening')
      AND cast(coalesce(json_extract(e.json,'$.payload.scoring_version'),1) AS INTEGER)<=1
      AND e.event_id NOT IN (
        SELECT cast(ids.value AS TEXT)
        FROM events c,json_each(c.json,'$.payload.event_ids') ids
        WHERE c.type='evidence_correction'
          AND (c.generation_id=? OR c.event_id IN
            (SELECT value FROM json_each(?)))
          AND json_extract(c.json,'$.payload.repair_id')=?
          AND ids.value IS NOT NULL)
    LIMIT 1
  ''';
}
