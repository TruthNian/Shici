import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/learning_event_index.dart';
import 'package:shici/domain/models.dart';
import 'package:sqlite3/sqlite3.dart';

LearningEvent saved(String id, {bool? cancelled}) => LearningEvent(
  eventId: id,
  deviceId: 'peer',
  deviceSeq: 1,
  generationId: 'generation',
  type: 'session_saved',
  utc: DateTime.utc(2026, 11, 13),
  learningDay: '2026-11-13',
  payload: {
    'cancelled': ?cancelled,
    'session': {
      'id': 'group-$id',
      'generation_id': 'generation',
      'learning_day': '2026-11-13',
      'stage': 'result',
      'index': 0,
      'lesson_index': 1,
      'lesson_sense_ids': ['sense'],
      'content_version': 'current',
      'completed_lesson_fingerprints': {'sense': 'fingerprint'},
      'sense_ids': ['sense'],
      'questions': [],
      'attempts': [],
    },
  },
);

void main() {
  test('cancelled results remain distinguishable from normal completion', () {
    expect(
      LearningEventIndex.compact(saved('closed', cancelled: true))
          .payload['cancelled'],
      isTrue,
    );
    expect(
      LearningEventIndex.compact(saved('explicit-normal', cancelled: false))
          .payload['cancelled'],
      isFalse,
    );
    expect(
      LearningEventIndex.compact(saved('normal')).payload
          .containsKey('cancelled'),
      isFalse,
    );
  });

  for (final oldVersion in [2, 3, 4, 5]) {
    test(
      'legacy index $oldVersion recovers cancellation without editing sources',
      () {
        final db = sqlite3.openInMemory();
        addTearDown(db.close);
        db.execute(
          'CREATE TABLE events (event_id TEXT PRIMARY KEY, '
          'type TEXT NOT NULL, json TEXT NOT NULL)',
        );
        LearningEventIndex.ensureSchema(db);
        final events = [
          saved('closed', cancelled: true),
          saved('explicit-normal', cancelled: false),
          saved('normal'),
        ];
        for (final event in events) {
          db.execute('INSERT INTO events VALUES(?,?,?)', [
            event.eventId,
            event.type,
            event.encode(),
          ]);
          final compact = LearningEventIndex.compact(event).toJson();
          final payload = jsonMap(compact['payload'])..remove('cancelled');
          if (oldVersion < 4) {
            payload['session'] = {
              for (final entry in jsonMap(payload['session']).entries)
                if (!const [
                  'content_version',
                  'lesson_sense_ids',
                  'lesson_index',
                ].contains(entry.key))
                  entry.key: entry.value,
            };
          }
          if (oldVersion < 5) {
            payload['session'] = {
              for (final entry in jsonMap(payload['session']).entries)
                if (entry.key != 'completed_lesson_fingerprints')
                  entry.key: entry.value,
            };
          }
          compact['payload'] = payload;
          db.execute('INSERT INTO learning_event_evidence VALUES(?,?)', [
            event.eventId,
            jsonEncode(compact),
          ]);
        }
        db.execute('INSERT INTO learning_event_state VALUES(1,?,?)', [
          events.length,
          oldVersion,
        ]);
        final originalBytes = [
          for (final row in db.select('SELECT json FROM events ORDER BY rowid'))
            row['json'],
        ];
        final untouchedNormal = db
            .select(
              "SELECT json FROM learning_event_evidence WHERE event_id='normal'",
            )
            .single['json'];

        expect(LearningEventIndex.upgradeCurrent(db), isTrue);
        expect(LearningEventIndex.current(db), isTrue);
        final projected = {
          for (final row in db.select(
            'SELECT event_id,json FROM learning_event_evidence',
          ))
            row['event_id']: LearningEvent.fromJson(
              jsonMap(jsonDecode(row['json'] as String)),
            ),
        };
        expect(projected['closed']!.payload['cancelled'], isTrue);
        expect(projected['explicit-normal']!.payload['cancelled'], isFalse);
        expect(projected['normal']!.payload.containsKey('cancelled'), isFalse);
        for (final event in projected.values) {
          expect(
            jsonMap(event.payload['session'])['content_version'],
            'current',
          );
          expect(jsonMap(event.payload['session'])['lesson_sense_ids'], [
            'sense',
          ]);
          expect(jsonMap(event.payload['session'])['lesson_index'], 1);
          expect(
            jsonMap(event.payload['session'])['completed_lesson_fingerprints'],
            {'sense': 'fingerprint'},
          );
        }
        expect([
          for (final row in db.select('SELECT json FROM events ORDER BY rowid'))
            row['json'],
        ], originalBytes);
        if (oldVersion == 5) {
          expect(
            db
                .select(
                  "SELECT json FROM learning_event_evidence WHERE event_id='normal'",
                )
                .single['json'],
            untouchedNormal,
          );
        }
        expect(LearningEventIndex.upgradeCurrent(db), isFalse);
      },
    );
  }
}
