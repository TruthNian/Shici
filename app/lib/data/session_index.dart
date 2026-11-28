import 'dart:convert';
import 'dart:isolate';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:sqlite3/sqlite3.dart';

import '../domain/models.dart';
import 'learning_event_index.dart';

/// Disposable routing/clock projection of immutable session events. Historical
/// quiz snapshots stay solely in events; ordinary edits read only device heads.
class SessionIndex {
  static void ensureSchema(Database db) {
    LearningEventIndex.ensureSchema(db);
    db.execute('''
      CREATE INDEX IF NOT EXISTS events_type_order ON events(type,occurred_at,event_id);
      CREATE INDEX IF NOT EXISTS events_order ON events(occurred_at,event_id);
      CREATE INDEX IF NOT EXISTS events_generation_type_order
        ON events(generation_id,type,occurred_at,event_id);
      CREATE TABLE IF NOT EXISTS session_index_state (
        id INTEGER PRIMARY KEY CHECK(id=1), source_rowid INTEGER NOT NULL,schema_version INTEGER NOT NULL DEFAULT 2);
      CREATE TABLE IF NOT EXISTS session_index_events (
        event_id TEXT PRIMARY KEY, generation_id TEXT NOT NULL,
        session_id TEXT NOT NULL, source_rowid INTEGER NOT NULL,
        occurred_at TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS session_index_group
        ON session_index_events(generation_id,session_id,occurred_at,event_id);
      CREATE INDEX IF NOT EXISTS session_index_generation
        ON session_index_events(generation_id,source_rowid);
      CREATE TABLE IF NOT EXISTS session_index_heads (
        generation_id TEXT NOT NULL, scope TEXT NOT NULL,
        device_id TEXT NOT NULL, device_seq INTEGER NOT NULL,
        occurred_at TEXT NOT NULL, event_id TEXT NOT NULL,
        PRIMARY KEY(generation_id,scope,device_id));
      CREATE TABLE IF NOT EXISTS session_index_responses (
        event_id TEXT PRIMARY KEY,generation_id TEXT NOT NULL,session_id TEXT NOT NULL,
        occurred_at TEXT NOT NULL,json TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS session_index_response_order
        ON session_index_responses(generation_id,session_id,occurred_at,event_id);
      CREATE TABLE IF NOT EXISTS session_index_locks (
        generation_id TEXT NOT NULL,session_id TEXT NOT NULL,
        occurred_at TEXT NOT NULL,event_id TEXT NOT NULL,json TEXT NOT NULL,
        PRIMARY KEY(generation_id,session_id));
      CREATE TABLE IF NOT EXISTS session_index_clocks (
        generation_id TEXT NOT NULL, device_id TEXT NOT NULL,
        device_seq INTEGER NOT NULL, PRIMARY KEY(generation_id,device_id));
    ''');
    if (!db
        .select('PRAGMA table_info(session_index_state)')
        .any((row) => row['name'] == 'schema_version')) {
      db.execute(
        'ALTER TABLE session_index_state ADD COLUMN schema_version INTEGER NOT NULL DEFAULT 1',
      );
    }
  }

  static int _sourceRowid(Database db) =>
      db.select('SELECT coalesce(max(rowid),0) AS n FROM events').single['n']
          as int;

  static bool current(Database db) =>
      _routingCurrent(db) && LearningEventIndex.current(db);

  static bool _routingCurrent(Database db) {
    final state = db.select(
      'SELECT source_rowid,schema_version FROM session_index_state WHERE id=1',
    );
    return state.isNotEmpty &&
        state.single['schema_version'] == 2 &&
        state.single['source_rowid'] == _sourceRowid(db);
  }

  static Future<void> rebuild(String path, {String? contentDir}) =>
      Isolate.run(() {
        final db = sqlite3.open(path);
        try {
          ensureSchema(db);
          db.execute('BEGIN IMMEDIATE');
          try {
            if (_routingCurrent(db) &&
                (LearningEventIndex.current(db) ||
                    LearningEventIndex.upgradeCurrent(db))) {
              db.execute('COMMIT');
              return;
            }
            for (final table in [
              'session_index_events',
              'session_index_heads',
              'session_index_clocks',
              'session_index_responses',
              'session_index_locks',
            ]) {
              db.execute('DELETE FROM $table');
            }
            LearningEventIndex.clear(db);
            for (final row in LearningEventIndex.sourceRows(db)) {
              record(
                db,
                LearningEventIndex.sourceEvent(row),
                sourceRowid: row['rowid'] as int,
                markSource: false,
                contentDir: contentDir,
              );
            }
            _mark(db);
            db.execute('COMMIT');
          } catch (_) {
            db.execute('ROLLBACK');
            rethrow;
          }
        } finally {
          db.close();
        }
      });

  static void _mark(Database db) {
    db.execute('INSERT OR REPLACE INTO session_index_state VALUES(1,?,2)', [
      _sourceRowid(db),
    ]);
    LearningEventIndex.mark(db);
  }

  /// Called in the event's own transaction. A rollback rolls this index back too.
  static void record(
    Database db,
    LearningEvent event, {
    int? sourceRowid,
    bool markSource = true,
    String? contentDir,
  }) {
    if (event.type == 'session_saved') {
      final sessionId = jsonMap(event.payload['session'])['id'].toString();
      final utc = event.utc.toIso8601String();
      _recordLocks(db, event, sessionId, contentDir);
      db.execute('INSERT INTO session_index_events VALUES(?,?,?,?,?)', [
        event.eventId,
        event.generationId,
        sessionId,
        sourceRowid ?? _sourceRowid(db),
        utc,
      ]);
      for (final scope in ['generation', 'session:$sessionId']) {
        db.execute(
          '''
          INSERT INTO session_index_heads VALUES(?,?,?,?,?,?)
          ON CONFLICT(generation_id,scope,device_id) DO UPDATE SET
            device_seq=excluded.device_seq,occurred_at=excluded.occurred_at,event_id=excluded.event_id
          WHERE excluded.device_seq>session_index_heads.device_seq
            OR (excluded.device_seq=session_index_heads.device_seq AND
              (excluded.occurred_at>session_index_heads.occurred_at OR
                (excluded.occurred_at=session_index_heads.occurred_at AND excluded.event_id>session_index_heads.event_id)))
        ''',
          [
            event.generationId,
            scope,
            event.deviceId,
            event.deviceSeq,
            utc,
            event.eventId,
          ],
        );
      }
      final clock = <String, int>{
        for (final entry in jsonMap(
          event.payload['observed_session_heads'],
        ).entries)
          if (entry.value is num) entry.key: (entry.value as num).toInt(),
        event.deviceId: event.deviceSeq,
      };
      for (final entry in clock.entries) {
        db.execute(
          '''
          INSERT INTO session_index_clocks VALUES(?,?,?)
          ON CONFLICT(generation_id,device_id) DO UPDATE SET
            device_seq=max(session_index_clocks.device_seq,excluded.device_seq)
        ''',
          [event.generationId, entry.key, entry.value],
        );
      }
    }
    LearningEventIndex.record(db, event);
    if (markSource) _mark(db);
  }

  static String? _digest(String? path, String? contentDir) {
    if (path == null ||
        contentDir == null ||
        path.contains('..') ||
        path.contains('\\') ||
        path.contains(':') ||
        path.startsWith('/')) {
      return null;
    }
    try {
      return sha256
          .convert(File('$contentDir/$path').readAsBytesSync())
          .toString();
    } on FileSystemException {
      return null;
    }
  }

  static void _fold(
    Map<String, ListeningResponse> target,
    Map<String, ListeningResponse> incoming,
    String? contentDir,
  ) {
    for (final entry in incoming.entries) {
      final value = target[entry.key] ??= ListeningResponse();
      final next = entry.value;
      if (!value.playbackStarted && next.playbackStarted) {
        value.wordAudioPath = next.wordAudioPath;
        value.wordAudioSha256 = next.wordAudioSha256;
        value.wordAudioAccent = next.wordAudioAccent;
      } else if (value.wordAudioPath != null && next.wordAudioPath != null) {
        final before =
            value.wordAudioSha256 ?? _digest(value.wordAudioPath, contentDir);
        final after =
            next.wordAudioSha256 ?? _digest(next.wordAudioPath, contentDir);
        if (before != null && after != null && before != after) {
          value.conflict = true;
        }
      }
      value.playbackStarted |= next.playbackStarted;
      value.contextPlaybackStarted |= next.contextPlaybackStarted;
      value.legacyExposed |= next.legacyExposed;
      value.conflict |= next.conflict;
      if (next.lockedAnswer != null) {
        if (value.lockedAnswer != null &&
            value.lockedAnswer != next.lockedAnswer) {
          value.conflict = true;
        }
        value.lockedAnswer ??= next.lockedAnswer;
      }
    }
  }

  static Map<String, ListeningResponse> _decodeLocks(String source) =>
      jsonMap(jsonDecode(source)).map(
        (key, value) =>
            MapEntry(key, ListeningResponse.fromJson(jsonMap(value))),
      );
  static String _encodeLocks(Map<String, ListeningResponse> values) =>
      jsonEncode(values.map((key, value) => MapEntry(key, value.toJson())));

  static void _recordLocks(
    Database db,
    LearningEvent event,
    String sessionId,
    String? contentDir,
  ) {
    final utc = event.utc.toIso8601String();
    final responses = StudySession.listeningResponsesFromJson(
      jsonMap(event.payload['session']),
    );
    db.execute('INSERT INTO session_index_responses VALUES(?,?,?,?,?)', [
      event.eventId,
      event.generationId,
      sessionId,
      utc,
      _encodeLocks(responses),
    ]);
    final prior = db.select(
      'SELECT occurred_at,event_id,json FROM session_index_locks WHERE generation_id=? AND session_id=?',
      [event.generationId, sessionId],
    );
    final folded = <String, ListeningResponse>{};
    String lastUtc = utc, lastId = event.eventId;
    final appended =
        prior.isEmpty ||
        utc.compareTo(prior.single['occurred_at'] as String) > 0 ||
        (utc == prior.single['occurred_at'] &&
            event.eventId.compareTo(prior.single['event_id'] as String) >= 0);
    if (appended) {
      if (prior.isNotEmpty) {
        folded.addAll(_decodeLocks(prior.single['json'] as String));
      }
      _fold(folded, responses, contentDir);
    } else {
      // Reordering only compact response maps preserves first-input/lock rules
      // without reparsing every historical quiz in this group.
      for (final row in db.select(
        'SELECT occurred_at,event_id,json FROM session_index_responses WHERE generation_id=? AND session_id=? ORDER BY occurred_at,event_id',
        [event.generationId, sessionId],
      )) {
        _fold(folded, _decodeLocks(row['json'] as String), contentDir);
        lastUtc = row['occurred_at'] as String;
        lastId = row['event_id'] as String;
      }
    }
    db.execute('INSERT OR REPLACE INTO session_index_locks VALUES(?,?,?,?,?)', [
      event.generationId,
      sessionId,
      lastUtc,
      lastId,
      _encodeLocks(folded),
    ]);
  }

  static Map<String, dynamic>? locks(
    Database db,
    String generation,
    String sessionId, {
    String? contentDir,
  }) {
    final rows = db.select(
      'SELECT occurred_at,event_id,json FROM session_index_locks WHERE generation_id=? AND session_id=?',
      [generation, sessionId],
    );
    if (rows.isEmpty) return null;
    final result = Map<String, dynamic>.from(rows.single);
    final decoded = _decodeLocks(result['json'] as String);
    // Legacy events lack content hashes. Media can arrive after this disposable
    // index was built (notably backup restoration), so re-evaluate only those
    // compact responses with today's files, rather than freezing an unknown
    // comparison or decoding the historical question snapshots again.
    if (decoded.values.any(
      (value) => value.wordAudioPath != null && value.wordAudioSha256 == null,
    )) {
      final refreshed = <String, ListeningResponse>{};
      for (final row in db.select(
        'SELECT json FROM session_index_responses WHERE generation_id=? AND session_id=? ORDER BY occurred_at,event_id',
        [generation, sessionId],
      )) {
        _fold(refreshed, _decodeLocks(row['json'] as String), contentDir);
      }
      result['json'] = _encodeLocks(refreshed);
    }
    return result;
  }

  static int generationStamp(Database db, String generation) =>
      db.select(
            'SELECT coalesce(max(source_rowid),0) AS n FROM session_index_events WHERE generation_id=?',
            [generation],
          ).single['n']
          as int;

  /// A teaching cursor proves only lessons already advanced, not mastery.
  /// Read the compact projection once for the requested identities, preserving
  /// the source version for the caller's content-equivalence check. Explicitly
  /// activated archive events participate; an ordinary reset does not.
  static List<
    ({
      String senseId,
      String? contentVersion,
      String? fingerprint,
      String? sessionId,
      String eventId,
    })
  >
  completedLessons(
    Database db,
    String generation,
    Set<String> senseIds, {
    Set<String> includedEventIds = const {},
  }) {
    if (senseIds.isEmpty) return const [];
    return db
        .select(
          r'''
          WITH active(event_id) AS (
            SELECT event_id FROM session_index_events WHERE generation_id=?
            UNION
            SELECT i.event_id FROM session_index_events i
              JOIN json_each(?) included ON included.value=i.event_id
          )
          SELECT lesson.value AS sense_id,
            json_extract(p.json,'$.payload.session.content_version') AS content_version,
            json_extract(p.json,'$.payload.session.id') AS session_id,
            fingerprint.value AS fingerprint,
            min(a.event_id) AS event_id
          FROM active a JOIN learning_event_evidence p USING(event_id)
          JOIN json_each(p.json,'$.payload.session.lesson_sense_ids') lesson
          JOIN json_each(?) wanted ON wanted.value=lesson.value
          LEFT JOIN json_each(p.json,'$.payload.session.completed_lesson_fingerprints') fingerprint
            ON fingerprint.key=lesson.value AND fingerprint.type='text'
          WHERE json_type(p.json,'$.payload.session.lesson_sense_ids')='array'
            AND json_type(p.json,'$.payload.session.lesson_index')='integer'
            AND lesson.type='text' AND CAST(lesson.key AS INTEGER)>=0
            AND CAST(lesson.key AS INTEGER)<coalesce(
              json_extract(p.json,'$.payload.session.lesson_index'),0)
          GROUP BY lesson.value,content_version,session_id,fingerprint.value
          ''',
          [
            generation,
            jsonEncode(includedEventIds.toList()),
            jsonEncode(senseIds.toList()),
          ],
        )
        .map(
          (row) => (
            senseId: row['sense_id'] as String,
            contentVersion: row['content_version'] as String?,
            fingerprint: row['fingerprint'] as String?,
            sessionId: row['session_id'] as String?,
            eventId: row['event_id'] as String,
          ),
        )
        .toList();
  }

  /// Legacy snapshots can acquire identifying retry inputs after teaching.
  /// Filter the small projection first; callers read original questions only
  /// when their representative snapshot could not establish the taught sense.
  static List<String> legacyCompletedLessonSnapshots(
    Database db,
    String generation,
    String sessionId,
    String senseId,
    String? contentVersion, {
    Set<String> includedEventIds = const {},
  }) => db
      .select(
        r'''
    SELECT DISTINCT i.event_id,i.source_rowid
    FROM session_index_events i JOIN learning_event_evidence p USING(event_id)
    JOIN json_each(p.json,'$.payload.session.lesson_sense_ids') lesson
    WHERE (i.generation_id=? OR i.event_id IN (SELECT value FROM json_each(?)))
      AND i.session_id=?
      AND json_extract(p.json,'$.payload.session.content_version') IS ?
      AND lesson.type='text' AND lesson.value=?
      AND json_type(p.json,'$.payload.session.lesson_index')='integer'
      AND CAST(lesson.key AS INTEGER)>=0
      AND CAST(lesson.key AS INTEGER)<json_extract(p.json,'$.payload.session.lesson_index')
      AND NOT EXISTS (
        SELECT 1 FROM json_each(p.json,'$.payload.session.completed_lesson_fingerprints') fingerprint
        WHERE fingerprint.key=? AND fingerprint.type='text')
    ORDER BY i.source_rowid DESC
  ''',
        [
          generation,
          jsonEncode(includedEventIds.toList()),
          sessionId,
          contentVersion,
          senseId,
          senseId,
        ],
      )
      .map((row) => row['event_id'] as String)
      .toList();

  static List<String> groups(Database db, String generation) => db
      .select(
        "SELECT substr(scope,9) AS id FROM session_index_heads WHERE generation_id=? AND scope LIKE 'session:%' GROUP BY scope",
        [generation],
      )
      .map((r) => r['id'] as String)
      .toList();

  static List<LearningEvent> heads(
    Database db,
    String generation, {
    String? sessionId,
  }) => db
      .select(
        '''SELECT e.json FROM session_index_heads h JOIN events e ON e.event_id=h.event_id
         WHERE h.generation_id=? AND h.scope=? ORDER BY e.occurred_at,e.event_id''',
        [generation, sessionId == null ? 'generation' : 'session:$sessionId'],
      )
      .map(
        (r) => LearningEvent.fromJson(jsonMap(jsonDecode(r['json'] as String))),
      )
      .toList();

  static Map<String, int> clock(Database db, String generation) => {
    for (final row in db.select(
      'SELECT device_id,device_seq FROM session_index_clocks WHERE generation_id=?',
      [generation],
    ))
      row['device_id'] as String: row['device_seq'] as int,
  };

  static List<LearningEvent> events(
    Database db,
    String generation,
    String sessionId,
  ) => db
      .select(
        '''SELECT e.json FROM session_index_events i JOIN events e ON e.event_id=i.event_id
         WHERE i.generation_id=? AND i.session_id=? ORDER BY i.occurred_at,i.event_id''',
        [generation, sessionId],
      )
      .map(
        (r) => LearningEvent.fromJson(jsonMap(jsonDecode(r['json'] as String))),
      )
      .toList();
}
