import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord;

void main() {
  test('startup sequence recovery migrates its covering index and preserves history', () async {
    final temp = await Directory.systemTemp.createTemp('shici-sequence-index-');
    final now = DateTime.utc(2026, 11, 21, 2);
    Future<AppRepository> open() => AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'sequence-index-local',
      clock: () => now,
    );
    var repo = await open();
    int sequence() => int.parse(
      repo.db
              .select("SELECT value FROM meta WHERE key='device_seq'")
              .single['value']
          as String,
    );
    try {
      repo.mergeRemoteEvents([
        for (final (id, device, generation, number, hour) in [
          ('own-archived-high', 'sequence-index-local', 'archived', 40, 0),
          ('own-current-lower', 'sequence-index-local', 'initial', 12, 1),
          ('peer-higher', 'sequence-index-peer', 'initial', 9000, 2),
        ])
          LearningEvent(
            eventId: id,
            deviceId: device,
            deviceSeq: number,
            generationId: generation,
            type: 'lookup_revealed',
            utc: now.add(Duration(hours: hour)),
            learningDay: repo.learningDay,
            payload: {'word_id': 'w0'},
          ).toJson(),
      ], 1);
      final originals = repo.db
          .select('SELECT event_id,json FROM events ORDER BY event_id')
          .map((row) => row.values.toList())
          .toList();
      // An older installation has no covering index and can contain a stale
      // restored counter. All generations of this device must still count.
      repo.db.execute('DROP INDEX IF EXISTS events_device_sequence');
      repo.db.execute("UPDATE meta SET value='2' WHERE key='device_seq'");
      repo.close();
      repo = await open();
      expect(sequence(), 40);
      final plan = repo.db.select(
        'EXPLAIN QUERY PLAN SELECT coalesce(max(device_seq),0) AS n '
        'FROM events WHERE device_id=?',
        [repo.deviceId],
      );
      expect(
        plan.any(
          (row) => row['detail'].toString().contains(
            'USING COVERING INDEX events_device_sequence',
          ),
        ),
        isTrue,
      );
      expect(
        repo.db
            .select('SELECT event_id,json FROM events ORDER BY event_id')
            .map((row) => row.values.toList())
            .toList(),
        originals,
      );
      repo.db.execute("UPDATE meta SET value='5000' WHERE key='device_seq'");
      repo.close();
      repo = await open();
      expect(sequence(), 5000);
      repo.setSetting('group_size', 4, shared: true);
      expect(sequence(), 5001);
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });

  test('unfinished partial index preserves legacy stages, order and remote transitions', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-unfinished-index-',
    );
    final now = DateTime.utc(2026, 11, 7, 12);
    Future<AppRepository> open() => AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'unfinished-index-local',
      clock: () => now,
    );
    var repo = await open();
    try {
      await repo.loadContent(List.generate(5, makeWord));
      Map<String, dynamic> group(String id, {String? generation}) =>
          StudySession(
            id: id,
            generationId: generation ?? repo.generationId,
            learningDay: repo.learningDay,
            senseIds: ['s0'],
            lessonSenseIds: ['s0'],
            questions: [
              SessionQuestion(
                senseId: 's0',
                wordId: 'w0',
                question: makeWord(0).senses.single.questions.first,
              ),
            ],
          ).toJson();
      final snapshots = <String, Map<String, dynamic>>{
        'completed': {...group('completed'), 'stage': 'result'},
        'quiz-b': {...group('quiz-b'), 'stage': 'quiz'},
        'teaching-c': group('teaching-c'),
        'null-stage': {...group('null-stage'), 'stage': null},
        'missing-stage': group('missing-stage')..remove('stage'),
        'other-generation': group('other-generation', generation: 'archived'),
      };
      for (final entry in snapshots.entries) {
        final hour = switch (entry.key) {
          'completed' => 11,
          'quiz-b' || 'teaching-c' => 10,
          'null-stage' => 9,
          'missing-stage' => 8,
          _ => 12,
        };
        repo.db.execute('INSERT INTO sessions VALUES(?,?,?,?)', [
          entry.key,
          entry.value['generation_id'],
          jsonEncode(entry.value),
          DateTime.utc(2026, 11, 7, hour).toIso8601String(),
        ]);
      }
      // Simulate an existing installation predating the new derived index.
      repo.db.execute('DROP INDEX sessions_unfinished_order');
      repo.close();
      repo = await open();
      const query =
          r"SELECT json FROM sessions WHERE generation_id=? AND coalesce(json_extract(json,'$.stage'),'teaching')!='result' ORDER BY updated_at DESC,id DESC";
      void expectPlanAndOrder(List<String> expected) {
        final plan = repo.db.select('EXPLAIN QUERY PLAN $query', [
          repo.generationId,
        ]);
        expect(
          plan.any(
            (row) => row['detail'].toString().contains(
              'USING INDEX sessions_unfinished_order',
            ),
          ),
          isTrue,
        );
        expect(
          plan.any((row) => row['detail'].toString().contains('TEMP B-TREE')),
          isFalse,
        );
        expect(
          repo.db
              .select(query, [repo.generationId])
              .map((row) => jsonDecode(row['json'] as String)['id']),
          expected,
        );
        expect(
          repo.unfinishedSessions().map((session) => session.id),
          expected,
        );
      }

      expectPlanAndOrder([
        'teaching-c',
        'quiz-b',
        'null-stage',
        'missing-stage',
      ]);
      repo.mergeRemoteEvents([
        for (final (index, id, stage) in [
          (1, 'quiz-b', 'result'),
          (2, 'completed', 'quiz'),
        ])
          LearningEvent(
            eventId: 'unfinished-remote-$index',
            deviceId: 'unfinished-peer',
            deviceSeq: index,
            generationId: repo.generationId,
            type: 'session_saved',
            learningDay: repo.learningDay,
            utc: now,
            payload: {
              'session': {...snapshots[id]!, 'stage': stage},
            },
          ).toJson(),
      ], 1);
      expectPlanAndOrder([
        'completed',
        'teaching-c',
        'null-stage',
        'missing-stage',
      ]);
      repo.close();
      repo = await open();
      expectPlanAndOrder([
        'completed',
        'teaching-c',
        'null-stage',
        'missing-stage',
      ]);
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });

  test('background startup rebuild keeps immutable history, sessions and winner', () async {
    final temp = await Directory.systemTemp.createTemp('shici-startup-index-');
    Future<AppRepository> open() => AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'startup-index-device',
      clock: () => DateTime.utc(2026, 10, 25, 3),
    );
    var repo = await open();
    try {
      await repo.loadContent(
        List.generate(5, makeWord),
        contentVersion: 'index-migration',
      );
      final group = repo.createBlindTestSession()!;
      repo.submit(group, group.currentQuestion!.question.answer);
      final originalEvents = repo.db
          .select(
            'SELECT event_id,device_id,device_seq,generation_id,type,occurred_at,learning_day,json FROM events ORDER BY event_id',
          )
          .map((row) => row.values.toList())
          .toList();
      final originalSessions = repo.db
          .select(
            'SELECT id,generation_id,json,updated_at FROM sessions ORDER BY id',
          )
          .map((row) => row.values.toList())
          .toList();
      final originalWords = repo.words.map((word) => word.toJson()).toList();
      final winner = repo.db
          .select(
            "SELECT value FROM meta WHERE key='active_session_winner:initial'",
          )
          .single['value'];
      for (final table in [
        'session_index_state',
        'session_index_events',
        'session_index_heads',
        'session_index_responses',
        'session_index_locks',
        'session_index_clocks',
        'learning_event_state',
        'learning_event_evidence',
        'content_index_senses',
      ]) {
        repo.db.execute('DROP TABLE $table');
      }
      repo.db.execute('DELETE FROM content_index_sources');
      repo.db.execute(
        "DELETE FROM meta WHERE key LIKE 'session_winner_projection:%' OR key LIKE 'active_session_winner:%'",
      );
      repo.close();
      repo = await open();
      expect(
        repo.db
            .select(
              'SELECT event_id,device_id,device_seq,generation_id,type,occurred_at,learning_day,json FROM events ORDER BY event_id',
            )
            .map((row) => row.values.toList())
            .toList(),
        originalEvents,
      );
      expect(
        repo.db
            .select(
              'SELECT id,generation_id,json,updated_at FROM sessions ORDER BY id',
            )
            .map((row) => row.values.toList())
            .toList(),
        originalSessions,
      );
      expect(repo.words.map((word) => word.toJson()).toList(), originalWords);
      expect(
        repo.db
            .select(
              "SELECT value FROM meta WHERE key='active_session_winner:initial'",
            )
            .single['value'],
        winner,
      );
      expect(repo.sessionById(group.id)!.index, group.index);
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });
}
