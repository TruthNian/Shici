import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import '../domain/models.dart';
import 'session_event_store.dart';

/// Disposable learning evidence, never a replacement for immutable originals.
/// Quiz presentation text and restore wrappers do not participate in progress;
/// their complete source remains available to restore, sync and content review.
class LearningEventIndex {
  static const _schemaVersion = 6;
  static const _noLearningPayload = [
    'restore_point',
    'history_imported',
    'generation_restored',
    'task_scheduled',
    'task_cancelled',
    'settings_changed',
    'issue_report',
    'archive_migrated',
  ];

  static void ensureSchema(Database db) => db.execute('''
    CREATE TABLE IF NOT EXISTS learning_event_evidence (
      event_id TEXT PRIMARY KEY, json TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS learning_event_state (
      id INTEGER PRIMARY KEY CHECK(id=1),source_rowid INTEGER NOT NULL,
      schema_version INTEGER NOT NULL);
  ''');

  static int _sourceRowid(Database db) =>
      db.select('SELECT coalesce(max(rowid),0) AS n FROM events').single['n']
          as int;

  static bool current(Database db) {
    final state = db.select(
      'SELECT source_rowid,schema_version FROM learning_event_state WHERE id=1',
    );
    return state.isNotEmpty &&
        state.single['schema_version'] == _schemaVersion &&
        state.single['source_rowid'] == _sourceRowid(db);
  }

  /// Upgrade only fields added to an otherwise current projection. SQL extracts
  /// the small teaching facts from session originals; their questions, drafts
  /// and backup wrappers never need decoding. Caller owns a transaction.
  static bool upgradeCurrent(Database db) {
    final state = db.select(
      'SELECT source_rowid,schema_version FROM learning_event_state WHERE id=1',
    );
    if (state.isEmpty ||
        !const [2, 3, 4, 5].contains(state.single['schema_version']) ||
        state.single['source_rowid'] != _sourceRowid(db)) {
      return false;
    }
    if (state.single['schema_version'] == 2) {
      for (final row in db.select('''
      SELECT json FROM events
      WHERE type IN ('lookup_revealed','hint_revealed','feedback_revealed')
    ''')) {
        final event = LearningEvent.fromJson(
          jsonMap(jsonDecode(row['json'] as String)),
        );
        db.execute(
          'UPDATE learning_event_evidence SET json=? WHERE event_id=?',
          [compact(event).encode(), event.eventId],
        );
        if (db.updatedRows != 1) return false;
      }
    }
    if ((state.single['schema_version'] as int) < 4) {
      db.execute('''
      UPDATE learning_event_evidence SET json=(
        SELECT json_set(learning_event_evidence.json,
          '\$.payload.session.content_version',
            json_extract(e.json,'\$.payload.session.content_version'),
          '\$.payload.session.lesson_sense_ids',
            json_extract(e.json,'\$.payload.session.lesson_sense_ids'),
          '\$.payload.session.lesson_index',
            json_extract(e.json,'\$.payload.session.lesson_index'))
        FROM events e WHERE e.event_id=learning_event_evidence.event_id)
      WHERE event_id IN (SELECT event_id FROM events WHERE type='session_saved')
    ''');
    }
    if ((state.single['schema_version'] as int) < 5) {
      db.execute('''
      UPDATE learning_event_evidence SET json=(
        SELECT json_set(learning_event_evidence.json,
          '\$.payload.session.completed_lesson_fingerprints',
            json_extract(e.json,'\$.payload.session.completed_lesson_fingerprints'))
        FROM events e WHERE e.event_id=learning_event_evidence.event_id)
      WHERE event_id IN (SELECT event_id FROM events WHERE type='session_saved')
    ''');
    }
    // Closed groups are not completed groups. Keep the original boolean JSON
    // type, and touch only the few sessions that actually carry this flag.
    // The source payload stays in SQLite; no quiz or backup is decoded in Dart.
    db.execute('''
      UPDATE learning_event_evidence SET json=(
        SELECT json_set(learning_event_evidence.json,
          '\$.payload.cancelled', e.json -> '\$.payload.cancelled')
        FROM events e WHERE e.event_id=learning_event_evidence.event_id)
      WHERE event_id IN (
        SELECT event_id FROM events
        WHERE type='session_saved'
          AND json_type(json,'\$.payload.cancelled') IS NOT NULL)
    ''');
    mark(db);
    return true;
  }

  static void clear(Database db) =>
      db.execute('DELETE FROM learning_event_evidence');

  static void mark(Database db) => db.execute(
    'INSERT OR REPLACE INTO learning_event_state VALUES(1,?,?)',
    [_sourceRowid(db), _schemaVersion],
  );

  /// SessionIndex's one-time rebuild already parses these rows. Suppress large
  /// non-learning wrappers in SQL so their nested original histories never need
  /// decoding just to build this read projection.
  static ResultSet sourceRows(Database db) => db.select('''
    SELECT rowid,event_id,device_id,device_seq,generation_id,type,occurred_at,learning_day,
      CASE WHEN type IN ('restore_point','history_imported','generation_restored')
        THEN NULL ELSE json END AS json
    FROM events ORDER BY occurred_at,event_id
  ''');

  static LearningEvent sourceEvent(Database db, Row row) {
    final source = row['json'];
    if (source is String) return SessionEventStore.read(db, source);
    return LearningEvent(
      eventId: row['event_id'] as String,
      deviceId: row['device_id'] as String,
      deviceSeq: row['device_seq'] as int,
      generationId: row['generation_id'] as String,
      type: row['type'] as String,
      utc: DateTime.parse(row['occurred_at'] as String),
      learningDay: row['learning_day'] as String,
      payload: const {},
    );
  }

  static Map<String, dynamic> _pick(
    Map<String, dynamic> source,
    List<String> keys,
  ) => {
    for (final key in keys)
      if (source.containsKey(key)) key: source[key],
  };

  /// Fields below come from the actual consumers, not the session serializer:
  /// LearningEngine's exposure/lock folds and repository task completion proofs.
  /// Result proofs retain every kind/retry. Other snapshots need only meaning
  /// questions referenced by prior attempts or displayed now. Their relative
  /// order stays intact and the displayed index is remapped to that small list.
  static LearningEvent compact(LearningEvent event) {
    Map<String, dynamic> payload;
    if (_noLearningPayload.contains(event.type)) {
      payload = const {};
    } else if (const [
      'lookup_revealed',
      'hint_revealed',
      'feedback_revealed',
    ].contains(event.type)) {
      // Exposure qualification consumes these identities, never UI/source text.
      payload = _pick(event.payload, [
        'word_id',
        'session_id',
        'question_id',
        'question_position',
      ]);
    } else if (event.type == 'session_saved') {
      final source = jsonMap(event.payload['session']);
      final session = _pick(source, [
        'id',
        'generation_id',
        'learning_day',
        'sense_ids',
        'content_version',
        'lesson_sense_ids',
        'lesson_index',
        'completed_lesson_fingerprints',
        'blind_test',
        'stage',
        'index',
        'suspended',
        'required_kinds_by_sense',
        'spacing_helper_sense_ids',
      ]);
      final questions = source['questions'] as List? ?? [];
      final attempts = source['attempts'] as List? ?? [];
      final result = source['stage'] == SessionStage.result.name;
      final blind = source['blind_test'] == true;
      final originalIndex = (source['index'] as num?)?.toInt() ?? 0;
      final references = {
        for (final item in attempts) jsonMap(item)['question_id']?.toString(),
      };
      if (source['stage'] == SessionStage.quiz.name &&
          originalIndex >= 0 &&
          originalIndex < questions.length) {
        final displayed = jsonMap(
          jsonMap(questions[originalIndex])['question'],
        );
        if (displayed['kind'] == QuizKind.meaning.name) {
          references.add(displayed['id']?.toString());
        }
      }
      final selected = <dynamic>[];
      var activeIndex = -1;
      for (var index = 0; index < questions.length; index++) {
        final item = questions[index];
        final question = jsonMap(jsonMap(item)['question']);
        final displayedMeaning =
            source['stage'] == SessionStage.quiz.name &&
            index == originalIndex &&
            question['kind'] == QuizKind.meaning.name;
        if (result ||
            blind &&
                question['kind'] == QuizKind.meaning.name &&
                (references.contains(question['id']?.toString()) ||
                    displayedMeaning)) {
          if (displayedMeaning) activeIndex = selected.length;
          selected.add(item);
        }
      }
      if (!result) session['index'] = activeIndex;
      session['questions'] = [
        for (final item in selected)
          {
            ..._pick(jsonMap(item), [
              'word_id',
              'sense_id',
              'retry',
              'spacing_helper',
            ]),
            'question': _pick(jsonMap(jsonMap(item)['question']), [
              'id',
              'kind',
            ]),
          },
      ];
      final meaningIds = {
        for (final item in selected)
          jsonMap(jsonMap(item)['question'])['id']?.toString(),
      };
      session['attempts'] = [
        for (final item in attempts)
          if (result ||
              meaningIds.contains(jsonMap(item)['question_id']?.toString()))
            _pick(jsonMap(item), ['event_id', 'sense_id', 'question_id']),
      ];
      // The learning fold reads only these three original response facts.
      // Drafts/playback presentation belong to the complete session, not this
      // disposable projection. Do not run legacy screen adaptation here.
      if (source.containsKey('listening_responses')) {
        session['listening_responses'] = {
          for (final entry in jsonMap(source['listening_responses']).entries)
            entry.key: _pick(jsonMap(entry.value), [
              'locked_answer',
              'conflict',
              'word_audio_sha256',
            ]),
        };
      }
      payload = {
        'session': session,
        if (event.payload.containsKey('cancelled'))
          'cancelled': event.payload['cancelled'],
      };
    } else {
      // Answers, corrections, migrations, exposure, task and review evidence
      // retain their complete original payload, including future unknown fields.
      payload = event.payload;
    }
    return LearningEvent(
      eventId: event.eventId,
      deviceId: event.deviceId,
      deviceSeq: event.deviceSeq,
      generationId: event.generationId,
      type: event.type,
      utc: event.utc,
      learningDay: event.learningDay,
      payload: payload,
    );
  }

  static void record(Database db, LearningEvent event) => db.execute(
    'INSERT INTO learning_event_evidence VALUES(?,?)',
    [event.eventId, compact(event).encode()],
  );

  static List<LearningEvent> read(Database db) => db
      .select('''
    SELECT p.json FROM learning_event_evidence p JOIN events e USING(event_id)
    ORDER BY e.occurred_at,e.event_id
  ''')
      .map(
        (row) =>
            LearningEvent.fromJson(jsonMap(jsonDecode(row['json'] as String))),
      )
      .toList();
}
