import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/session_index.dart';
import 'package:shici/domain/models.dart';
import 'package:sqlite3/sqlite3.dart';

void prepare(Database db) {
  db.execute('''
    CREATE TABLE events(event_id TEXT PRIMARY KEY,device_id TEXT,
      device_seq INTEGER,generation_id TEXT,type TEXT,occurred_at TEXT,
      learning_day TEXT,json TEXT)
  ''');
  SessionIndex.ensureSchema(db);
}

LearningEvent lessonEvent(
  int sequence, {
  String generation = 'current',
  String? version = 'v1',
  List<String> lessons = const ['taught', 'not-taught'],
  int lessonIndex = 1,
  String stage = 'quiz',
  Map<String, String> fingerprints = const {},
}) => LearningEvent(
  eventId: 'lesson-$sequence',
  deviceId: 'peer',
  deviceSeq: sequence,
  generationId: generation,
  type: 'session_saved',
  learningDay: '2026-10-29',
  utc: DateTime.utc(2026, 10, 29).add(Duration(seconds: sequence)),
  payload: {
    'session': {
      'id': 'group-$generation',
      'generation_id': generation,
      'content_version': ?version,
      'lesson_sense_ids': lessons,
      'lesson_index': lessonIndex,
      if (fingerprints.isNotEmpty)
        'completed_lesson_fingerprints': fingerprints,
      'stage': stage,
      'index': 0,
      'questions': [
        {
          'sense_id': 'taught',
          'word_id': 'word',
          'question': {
            'id': 'question',
            'kind': 'meaning',
            'prompt': 'large original prompt ' * 10000,
          },
        },
      ],
      'listening_protocol_version': 1,
    },
  },
);

void append(Database db, LearningEvent event) {
  db.execute('INSERT INTO events VALUES(?,?,?,?,?,?,?,?)', [
    event.eventId,
    event.deviceId,
    event.deviceSeq,
    event.generationId,
    event.type,
    event.utc.toIso8601String(),
    event.learningDay,
    event.encode(),
  ]);
  SessionIndex.record(db, event);
}

void main() {
  test(
    'actual teaching fingerprints round trip without inventing old facts',
    () {
      final session = StudySession(
        id: 'actual-content',
        generationId: 'current',
        learningDay: '2026-11-05',
        senseIds: ['taught'],
        lessonSenseIds: ['taught'],
        questions: [],
        completedLessonFingerprints: {'taught': 'lesson-v1:actual-edition'},
      );
      expect(
        StudySession.fromJson(session.toJson()).completedLessonFingerprints,
        {'taught': 'lesson-v1:actual-edition'},
      );
      final legacy = {...session.toJson()}
        ..remove('completed_lesson_fingerprints');
      expect(
        StudySession.fromJson(legacy).completedLessonFingerprints,
        isEmpty,
      );
    },
  );

  test('fingerprints require an advanced cursor and duplicate snapshots stay compact', () {
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    prepare(db);
    for (var seq = 1; seq <= 3; seq++) {
      append(
        db,
        lessonEvent(
          seq,
          fingerprints: {
            'taught': 'lesson-v1:actual-edition',
            'not-taught': 'lesson-v1:unadvanced',
          },
        ),
      );
    }
    final facts = SessionIndex.completedLessons(db, 'current', {
      'taught',
      'not-taught',
    });
    expect(facts, [
      (
        senseId: 'taught',
        contentVersion: 'v1',
        fingerprint: 'lesson-v1:actual-edition',
        sessionId: 'group-current',
        eventId: 'lesson-1',
      ),
    ]);
    expect(
      db
          .select(
            "SELECT json FROM learning_event_evidence WHERE event_id='lesson-1'",
          )
          .single['json'],
      contains('lesson-v1:actual-edition'),
    );
  });

  test(
    'teaching facts use advanced cursors, requested IDs and active history',
    () {
      final db = sqlite3.openInMemory();
      addTearDown(db.close);
      prepare(db);
      append(db, lessonEvent(1));
      // A later concurrent snapshot cannot erase the earlier teaching fact.
      append(db, lessonEvent(2, lessonIndex: 0, stage: 'result'));
      append(db, lessonEvent(3, generation: 'old', lessons: ['archived']));
      append(db, lessonEvent(4, generation: 'old', lessons: ['excluded']));
      append(db, lessonEvent(5, lessons: ['legacy'], version: null));
      final before = db
          .select('SELECT json FROM events')
          .map((r) => r['json'])
          .toList();
      final selected = SessionIndex.completedLessons(
        db,
        'current',
        {'taught', 'not-taught', 'archived', 'excluded', 'legacy'},
        includedEventIds: {'lesson-3'},
      );
      expect(selected.toSet(), {
        (
          senseId: 'taught',
          contentVersion: 'v1',
          fingerprint: null,
          sessionId: 'group-current',
          eventId: 'lesson-1',
        ),
        (
          senseId: 'archived',
          contentVersion: 'v1',
          fingerprint: null,
          sessionId: 'group-old',
          eventId: 'lesson-3',
        ),
        (
          senseId: 'legacy',
          contentVersion: null,
          fingerprint: null,
          sessionId: 'group-current',
          eventId: 'lesson-5',
        ),
      });
      expect(SessionIndex.completedLessons(db, 'reset', {'taught'}), isEmpty);
      expect(SessionIndex.completedLessons(db, 'current', {}), isEmpty);
      expect(
        db.select('SELECT json FROM events').map((r) => r['json']).toList(),
        before,
      );
      expect(
        db
            .select('SELECT json FROM learning_event_evidence')
            .map((r) => r['json'])
            .join(),
        isNot(contains('large original prompt')),
      );
    },
  );

  for (final previousVersion in [3, 4]) {
    test(
      'v$previousVersion upgrades teaching fields without rebuilding history or routing',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'shici-teaching-index-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final path = '${directory.path}/fixture.sqlite';
        var db = sqlite3.open(path);
        var closed = false;
        try {
          prepare(db);
          append(
            db,
            lessonEvent(
              1,
              fingerprints: {'taught': 'lesson-v1:actual-edition'},
            ),
          );
          append(
            db,
            LearningEvent(
              eventId: 'large-backup',
              deviceId: 'peer',
              deviceSeq: 2,
              generationId: 'current',
              type: 'restore_point',
              learningDay: '2026-10-29',
              utc: DateTime.utc(2026, 10, 29, 0, 0, 2),
              payload: {'snapshot': 'unrelated backup wrapper ' * 10000},
            ),
          );
          if (previousVersion == 3) {
            db.execute(r'''
        UPDATE learning_event_evidence SET json=json_remove(json,
          '$.payload.session.content_version',
          '$.payload.session.lesson_sense_ids',
          '$.payload.session.lesson_index') WHERE event_id='lesson-1';
        ''');
          }
          db.execute(r'''
        UPDATE learning_event_evidence SET json=json_remove(json,
          '$.payload.session.completed_lesson_fingerprints') WHERE event_id='lesson-1';
        CREATE TRIGGER no_routing_rebuild BEFORE DELETE ON session_index_events
          BEGIN SELECT RAISE(FAIL,'routing rebuilt'); END;
        CREATE TRIGGER no_evidence_rebuild BEFORE DELETE ON learning_event_evidence
          BEGIN SELECT RAISE(FAIL,'evidence rebuilt'); END;
        CREATE TRIGGER no_backup_rewrite BEFORE UPDATE ON learning_event_evidence
          WHEN old.event_id='large-backup'
          BEGIN SELECT RAISE(FAIL,'backup rewritten'); END;
      ''');
          db.execute('UPDATE learning_event_state SET schema_version=?', [
            previousVersion,
          ]);
          final originals = db
              .select('SELECT json FROM events')
              .map((r) => r['json'])
              .toList();
          final oldCompact = jsonMap(
            jsonDecode(
              db
                      .select(
                        "SELECT json FROM learning_event_evidence WHERE event_id='lesson-1'",
                      )
                      .single['json']
                  as String,
            ),
          );
          db.close();
          closed = true;
          await SessionIndex.rebuild(path);
          db = sqlite3.open(path);
          closed = false;
          expect(SessionIndex.current(db), isTrue);
          expect(SessionIndex.completedLessons(db, 'current', {'taught'}), [
            (
              senseId: 'taught',
              contentVersion: 'v1',
              fingerprint: 'lesson-v1:actual-edition',
              sessionId: 'group-current',
              eventId: 'lesson-1',
            ),
          ]);
          final upgraded = jsonMap(
            jsonDecode(
              db
                      .select(
                        "SELECT json FROM learning_event_evidence WHERE event_id='lesson-1'",
                      )
                      .single['json']
                  as String,
            ),
          );
          final compactSession = jsonMap(
            jsonMap(upgraded['payload'])['session'],
          );
          if (previousVersion == 3) {
            expect(compactSession.remove('content_version'), 'v1');
            expect(compactSession.remove('lesson_sense_ids'), [
              'taught',
              'not-taught',
            ]);
            expect(compactSession.remove('lesson_index'), 1);
          }
          expect(compactSession.remove('completed_lesson_fingerprints'), {
            'taught': 'lesson-v1:actual-edition',
          });
          upgraded['payload'] = {
            ...jsonMap(upgraded['payload']),
            'session': compactSession,
          };
          expect(upgraded, oldCompact);
          expect(
            db.select('SELECT json FROM events').map((r) => r['json']).toList(),
            originals,
          );
          expect(
            db
                .select('SELECT schema_version FROM learning_event_state')
                .single['schema_version'],
            6,
          );
        } finally {
          if (!closed) db.close();
        }
      },
    );
  }
}
