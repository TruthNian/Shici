import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:sqlite3/sqlite3.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;
import 'prepared_learning_view_test.dart' show answerEvent;

void main() {
  late Directory root;
  late AppRepository repo;
  var now = DateTime.utc(2026, 10, 26, 9);
  Future<AppRepository> open() => AppRepository.init(
    '${root.path}/data',
    '${root.path}/content',
    deviceId: 'index-device',
    clock: () => now,
  );
  Future<void> reopen() async {
    repo.close();
    repo = await open();
  }

  File baseFile() {
    final key = repo.db
        .select('SELECT file FROM learning_projection_base WHERE id=1')
        .single['file'];
    return File('${repo.dataDir}/learning-projection-cache/$key.base');
  }

  Future<Map<String, Object>> profile(bool use, {DateTime? time}) =>
      AppRepository.profileLearningViewReadOnly(
        databasePath: '${repo.dataDir}/shici.sqlite',
        contentDir: repo.contentDir,
        asOf: time ?? now,
        reusePersistedProjection: use,
      );
  Future<void> equivalent({required bool hit, DateTime? time}) async {
    final used = await profile(true, time: time),
        full = await profile(false, time: time);
    expect(
      (used['timings_us'] as Map).containsKey('projection_index_hit'),
      hit,
    );
    expect(used['result_sha256'], full['result_sha256']);
  }

  setUp(() async {
    now = DateTime.utc(2026, 10, 26, 9);
    root = await Directory.systemTemp.createTemp('shici-derived-index-');
    repo = await open();
    await repo.loadContent(
      List.generate(4, makeWord),
      contentVersion: 'prepared-view-v1',
    );
    await installFixtureMedia(repo);
    // Reopen installs the catalog summary for the normal on-disk startup path.
    await reopen();
    repo.ensureTodayPlan();
    repo.mergeRemoteEvents([answerEvent(1, QuizKind.meaning).toJson()], 1);
    expect(await repo.prepareLearningView(), isTrue);
  });
  tearDown(() async {
    repo.close();
    await root.delete(recursive: true);
  });

  test('local answers, feedback and settlement survive immediate close as exact indexed results', () async {
    await equivalent(hit: true);
    final group = repo.createSession(directTest: true, extra: true)!;
    await repo.prepareLearningView();
    var answers = 0;
    for (var i = 0; group.stage != SessionStage.result && i < 70; i++) {
      if (group.stage == SessionStage.feedback) {
        repo.advanceFeedback(group);
      } else if (group.stage == SessionStage.teaching) {
        repo.advanceTeaching(group);
      } else {
        final q = group.currentQuestion!.question;
        if (q.kind == QuizKind.listening) {
          repo.markListeningPlayed(group);
          repo.lockListeningAnswer(group, q.answer);
          repo.markListeningContextPlayed(group);
        }
        await repo.prepareLearningView();
        var commits = 0;
        repo.db.commitFilter = () {
          commits++;
          return true;
        };
        try {
          repo.submit(
            group,
            q.answer,
            meaningAnswer: q.meaningAnswer,
            deferPlan: true,
          );
        } finally {
          repo.db.commitFilter = null;
        }
        expect(
          commits,
          1,
          reason: 'Submitting and indexing must share a single durable commit.',
        );
        answers++;
        if (answers == 1) await equivalent(hit: true);
      }
      await repo.prepareLearningView();
    }
    expect(answers, greaterThan(0));
    expect(group.stage, SessionStage.result);
    final originals = repo.allEvents().map((e) => e.encode()).toList();
    await reopen();
    final phases = <String>[];
    expect(
      await repo.prepareLearningView(
        onPreparationTiming: (p, _) => phases.add(p),
      ),
      isTrue,
    );
    expect(phases, contains('projection_index_hit'));
    await equivalent(hit: true);
    expect(repo.allEvents().map((e) => e.encode()), originals);
  });

  test('a cold worker stages its base while another connection owns the source write lock', () async {
    baseFile().deleteSync();
    await reopen();
    final dir = Directory('${repo.dataDir}/learning-projection-cache');
    final writer = sqlite3.open('${repo.dataDir}/shici.sqlite');
    try {
      writer.execute('BEGIN IMMEDIATE');
      final phases = <String>[];
      expect(
        await repo.prepareLearningView(
          onPreparationTiming: (phase, _) => phases.add(phase),
        ),
        isTrue,
      );
      expect(
        phases,
        contains('projection_index_store'),
        reason: 'Even a writer held for the whole fold must not stop off-isolate staging.',
      );
      expect(
        dir.listSync().whereType<File>(),
        isEmpty,
        reason: 'A contended pointer publication must drop only its unpublished candidate.',
      );
      writer.execute('ROLLBACK');
    } finally {
      writer.close();
    }
    await reopen();
    expect(await repo.prepareLearningView(), isTrue);
    await equivalent(hit: true);
    expect(dir.listSync().whereType<File>().length, 1);
    final raw = baseFile().readAsStringSync();
    expect(raw, isNot(contains('"raw_answer"')));
  });

  test('missing and corrupt rows, a remote answer, and rollback of the clock fall back safely', () async {
    await equivalent(hit: true);
    final history = repo.allEvents().map((e) => e.encode()).toList();
    baseFile().writeAsStringSync('{}');
    await equivalent(hit: false);
    await reopen();
    await repo.prepareLearningView();
    await equivalent(hit: true);
    baseFile().deleteSync();
    await equivalent(hit: false);
    await reopen();
    await repo.prepareLearningView();
    await equivalent(hit: true, time: now.add(const Duration(days: 1)));
    await equivalent(hit: false, time: now.subtract(const Duration(days: 2)));
    expect(repo.allEvents().map((e) => e.encode()), history);
    repo.mergeRemoteEvents([answerEvent(2, QuizKind.recall).toJson()], 2);
    await equivalent(hit: false);
    await repo.prepareLearningView();
    await equivalent(hit: true);
    repo.resetLearning(confirmed: true);
    await equivalent(hit: false);
  });

  test(
    'an aborted source commit also rolls back the exact indexed result',
    () async {
      final previous = repo.db
          .select('SELECT stamp FROM learning_projection_head')
          .single['stamp'];
      final originals = repo
          .allEvents()
          .map((event) => event.encode())
          .toList();
      repo.db.commitFilter = () => false;
      try {
        expect(() => repo.registerLookup('w0'), throwsA(anything));
      } finally {
        repo.db.commitFilter = null;
      }
      expect(
        repo.db
            .select('SELECT stamp FROM learning_projection_head')
            .single['stamp'],
        previous,
      );
      expect(repo.allEvents().map((e) => e.encode()), originals);
      await equivalent(hit: true);
      await reopen();
      await equivalent(hit: true);
    },
  );

  test('only the winner scan cursor exempts content invalidation under old and new keys', () {
    int revision(String scope) =>
        repo.db.select(
              'SELECT revision FROM runtime_state_revision WHERE scope=?',
              [scope],
            ).single['revision']
            as int;
    final initial = revision('content_plan'),
        restore = revision('restore_plan');
    const cursor = 'session_winner_projection:example';
    const actual = 'session_winner:example';
    repo.db.execute('INSERT INTO meta VALUES(?,?)', [cursor, '0']);
    repo.db.execute('UPDATE meta SET value=? WHERE key=?', ['1', cursor]);
    expect(revision('content_plan'), initial);
    expect(revision('restore_plan'), restore + 2);
    repo.db.execute('UPDATE meta SET key=? WHERE key=?', [actual, cursor]);
    repo.db.execute('UPDATE meta SET key=? WHERE key=?', [cursor, actual]);
    expect(revision('content_plan'), initial + 2);
    repo.db.execute('DELETE FROM meta WHERE key=?', [cursor]);
    expect(revision('content_plan'), initial + 2);
    expect(revision('restore_plan'), restore + 5);
  });

  test('repaired media invalidates an exact revision before using historical grades', () async {
    WordEntry audioWord(String version) {
      final w = makeWord(0).toJson();
      final path = 'versions/$version/test.mp3';
      w['audio_us'] = w['audio_uk'] = path;
      final sense = jsonMap((w['senses'] as List).single);
      sense['questions'] = [
        for (final q in sense['questions'] as List)
          {...jsonMap(q), 'audio': path},
      ];
      w['senses'] = [sense];
      return WordEntry.fromJson(w);
    }

    await repo.loadContent([audioWord('new')], contentVersion: 'new');
    repo.db.execute('INSERT INTO content_versions VALUES(?,?,?)', [
      'old',
      jsonEncode([audioWord('old').toJson()]),
      now.toIso8601String(),
    ]);
    final answer = answerEvent(4, QuizKind.listening).toJson();
    final payload = jsonMap(answer['payload']);
    answer['payload'] = {
      ...payload,
      'content_version': 'old',
      'raw_answer': 'wrong',
      'outcome': 'incorrect',
    };
    repo.mergeRemoteEvents([
      answer,
      {
        ...answer,
        'device_seq': 5,
        'event_id': 'edition-revision',
        'type': 'content_revision',
        'payload': {
          'content_version': 'assessment',
          'affected_event_ids': [answer['event_id']],
        },
      },
    ], 3);
    await repo.prepareLearningView();
    await equivalent(hit: true);
    expect(
      repo.db
              .select("SELECT media_count AS n FROM learning_projection_head")
              .single['n']
          as int,
      greaterThan(0),
    );
    for (final version in ['new', 'old']) {
      final clip = File('${repo.contentDir}/versions/$version/test.mp3');
      await clip.parent.create(recursive: true);
      await clip.writeAsBytes([9, 8]);
    }
    await equivalent(hit: false);
  });
}
