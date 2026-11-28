import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/session_index.dart';
import 'package:shici/domain/models.dart';
import 'package:sqlite3/sqlite3.dart';

LearningEvent lockEvent(int sequence, String text, String path) =>
    LearningEvent(
      eventId: 'lock-$sequence',
      deviceId: 'peer',
      deviceSeq: sequence,
      generationId: 'initial',
      type: 'session_saved',
      learningDay: '2026-10-25',
      utc: DateTime.utc(2026, 10, 25).add(Duration(seconds: sequence)),
      payload: {
        'session': {
          'id': 'group',
          'listening_protocol_version': 1,
          'listening_responses': {
            '0|q': {
              'playback_started': true,
              'word_audio_path': path,
              'locked_answer': text,
            },
          },
        },
      },
    );

void main() {
  late Database db;
  setUp(() {
    db = sqlite3.openInMemory();
    db.execute(
      'CREATE TABLE events(event_id TEXT PRIMARY KEY,device_id TEXT,device_seq INTEGER,generation_id TEXT,type TEXT,occurred_at TEXT,learning_day TEXT,json TEXT)',
    );
    SessionIndex.ensureSchema(db);
  });
  tearDown(() => db.close());

  test('late compact lock keeps chronological first answer and conflict', () {
    SessionIndex.record(
      db,
      lockEvent(2, 'second', 'versions/two/audio.mp3'),
      sourceRowid: 1,
    );
    SessionIndex.record(
      db,
      lockEvent(1, 'first', 'versions/one/audio.mp3'),
      sourceRowid: 2,
    );
    final value = jsonDecode(
      SessionIndex.locks(db, 'initial', 'group')!['json'] as String,
    )['0|q'];
    expect(value['locked_answer'], 'first');
    expect(value['conflict'], isTrue);
  });

  test(
    'legacy missing audio hashes are rechecked after media arrives',
    () async {
      final media = await Directory.systemTemp.createTemp(
        'shici-compact-lock-',
      );
      try {
        SessionIndex.record(
          db,
          lockEvent(1, 'same', 'versions/one/audio.mp3'),
          sourceRowid: 1,
          contentDir: media.path,
        );
        SessionIndex.record(
          db,
          lockEvent(2, 'same', 'versions/two/audio.mp3'),
          sourceRowid: 2,
          contentDir: media.path,
        );
        final before = jsonDecode(
          SessionIndex.locks(
                db,
                'initial',
                'group',
                contentDir: media.path,
              )!['json']
              as String,
        )['0|q'];
        expect(before['conflict'], isFalse);
        for (final entry in {'one': 1, 'two': 2}.entries) {
          final file = File('${media.path}/versions/${entry.key}/audio.mp3');
          await file.parent.create(recursive: true);
          await file.writeAsBytes([entry.value]);
        }
        final after = jsonDecode(
          SessionIndex.locks(
                db,
                'initial',
                'group',
                contentDir: media.path,
              )!['json']
              as String,
        )['0|q'];
        expect(after['locked_answer'], 'same');
        expect(after['conflict'], isTrue);
      } finally {
        await media.delete(recursive: true);
      }
    },
  );
}
