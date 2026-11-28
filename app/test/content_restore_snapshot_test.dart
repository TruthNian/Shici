import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/platform/local_restore_snapshot.dart';
import 'package:sqlite3/sqlite3.dart';

import 'domain_repository_test.dart' show installFixtureMedia;
import 'listening_staged_test.dart' show stagedWord;

Map<String, dynamic> _expandedSnapshot(AppRepository repo, String id) =>
    LocalRestoreSnapshot.expand(
      repo.db,
      jsonMap(
        jsonDecode(
          repo.db.select('SELECT snapshot FROM restore_points WHERE id=?', [
                id,
              ]).single['snapshot']
              as String,
        ),
      ),
    )..remove(LocalRestoreSnapshot.captureKey);

void main() {
  test('content update snapshots retain preference edits without future-config starvation', () async {
    final temp = await Directory.systemTemp.createTemp('shici-content-prefs-');
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
    );
    try {
      final words = List.generate(2, stagedWord);
      await repo.loadContent(words, contentVersion: 'preferences-before');
      expect(await repo.prepareLearningView(), isTrue);
      final source = File('${temp.path}/words.json');
      await source.writeAsString(
        jsonEncode(words.map((w) => w.toJson()).toList()),
      );
      var preparations = 0;
      await repo.loadContentFile(
        source.path,
        contentVersion: 'preferences-after',
        onImportTiming: (phase, _) {
          if (phase != 'worker_preparation') return;
          preparations++;
          if (preparations == 1) {
            // The first stage already captured the old preferences. These
            // edits are neutral to learning but must refresh its restore point.
            repo.setSetting('theme', 'dark');
            repo.setSetting('accent', 'uk');
          }
          expect(repo.learningViewIsCurrent, isTrue);
          repo.mergeRemoteEvents(
            [],
            repo.cursor + 1,
            workspace: {
              'revision': repo.workspaceRevision + 1,
              'active_generation': repo.generationId,
              'config': {'new_limit': 30 + preparations},
            },
          );
          expect(repo.learningViewIsCurrent, isTrue);
        },
      );
      expect(
        preparations,
        2,
        reason: 'Only the actual snapshot preference edit needs a retry.',
      );
      final point = repo.restorePoints().singleWhere(
        (p) => p.reason == 'content_update',
      );
      expect(point.manifest.containsKey('content_sha256'), isFalse);
      final snapshot = _expandedSnapshot(repo, point.id);
      expect(snapshot['local_settings']['theme'], 'dark');
      expect(snapshot['local_settings']['accent'], 'uk');
      expect(repo.localSettings['theme'], 'dark');
      expect(repo.localSettings['accent'], 'uk');
      expect(repo.contentVersion, 'preferences-after');
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });

  test('manual restore snapshots fence external preference edits before commit', () async {
    final temp = await Directory.systemTemp.createTemp('shici-manual-prefs-');
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
    );
    try {
      await repo.loadContent(
        List.generate(2, stagedWord),
        contentVersion: 'manual-preferences',
      );
      expect(await repo.prepareLearningView(), isTrue);
      var commitWindows = 0;
      repo.onWriteWindowChanged = (writing) {
        if (!writing) return;
        commitWindows++;
        if (commitWindows != 1) return;
        // Another WAL connection can commit after preparation but before the
        // native adoption lock. It cannot update the already staged snapshot.
        final external = sqlite3.open('${repo.dataDir}/shici.sqlite');
        try {
          external.execute('BEGIN IMMEDIATE');
          external.execute(
            "UPDATE settings SET json='\"dark\"' WHERE shared=0 AND key='theme'",
          );
          external.execute(
            "UPDATE settings SET json='\"uk\"' WHERE shared=0 AND key='accent'",
          );
          external.execute('COMMIT');
        } finally {
          external.close();
        }
      };
      final point = await repo.createRestorePointAsync();
      expect(
        commitWindows,
        2,
        reason: 'The stale first stage must be discarded.',
      );
      final snapshot = _expandedSnapshot(repo, point.id);
      expect(snapshot['local_settings']['theme'], 'dark');
      expect(snapshot['local_settings']['accent'], 'uk');
      expect(
        repo.restorePoints().where((p) => p.reason == 'manual'),
        hasLength(1),
      );
      expect(
        repo.learningViewIsCurrent,
        isTrue,
        reason:
            'Preference snapshot fences must not re-evaluate learning history.',
      );
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  test('content update retains exact captured history, settings, groups and hearing locks', () async {
    final temp = await Directory.systemTemp.createTemp('shici-content-point-');
    final now = DateTime.utc(2026, 11, 5, 5);
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      clock: () => now,
      deviceId: 'snapshot-device',
    );
    try {
      final words = List.generate(12, stagedWord);
      await repo.loadContent(words, contentVersion: 'snapshot-before');
      await installFixtureMedia(repo);
      repo.setSetting('theme', 'dark');
      repo.setSetting('new_limit', 37, shared: true);
      repo.setSetting('day_start_hour', 5, shared: true);
      final session = repo.createBlindTestSession()!;
      final listening = session.questions.firstWhere(
        (item) => item.question.kind == QuizKind.listening,
      );
      session.questions
        ..remove(listening)
        ..insert(0, listening);
      repo.saveSession(session, sync: true);
      final unlocked = jsonDecode(jsonEncode(session.toJson()));
      final imported = [
        for (final seq in [0, 1, 3])
          LearningEvent(
            eventId: 'embedded-$seq',
            deviceId: 'legacy',
            deviceSeq: seq,
            generationId: 'older-generation',
            type: 'archive_note',
            utc: now,
            learningDay: repo.learningDay,
            payload: {'note': '完整旧历史'},
          ).toJson(),
      ];
      final question = session.currentQuestion!.question;
      repo.markListeningPlayed(session);
      repo.lockListeningAnswer(session, question.answer);
      session.meaningDraft = '保留中文草稿';
      repo.markListeningContextPlayed(session);
      repo.saveSession(session, sync: true);
      // A concurrent device head without the word lock cannot erase it. The
      // snapshot must carry the folded lock, not just the elected head.
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'peer-unlocked-head',
          deviceId: 'peer',
          deviceSeq: 1,
          generationId: repo.generationId,
          type: 'session_saved',
          utc: now.add(const Duration(minutes: 1)),
          learningDay: repo.learningDay,
          payload: {'session': unlocked},
        ).toJson(),
        for (final entry in [('archive-hole', 3), ('archive-duplicate', 3)])
          LearningEvent(
            eventId: entry.$1,
            deviceId: 'peer',
            deviceSeq: entry.$2,
            generationId: 'older-generation',
            type: 'history_imported',
            utc: now,
            learningDay: repo.learningDay,
            payload: {'format': 1, 'events': imported, 'note': '中文与 emoji 🌱'},
          ).toJson(),
      ], 1);
      repo.db.execute('INSERT OR REPLACE INTO meta VALUES(?,?)', [
        'included_event_ids',
        jsonEncode(['embedded-0', 'embedded-3']),
      ]);
      final baseline = repo.createRestorePoint(reason: 'baseline');
      final baselineSnapshot = _expandedSnapshot(repo, baseline.id);
      final original = repo.db
          .select('SELECT json FROM events ORDER BY occurred_at,event_id')
          .map((row) => row['json'] as String)
          .toList();
      final source = File('${temp.path}/words.json');
      await source.writeAsString(
        jsonEncode(words.map((word) => word.toJson()).toList()),
      );
      await repo.loadContentFile(source.path, contentVersion: 'snapshot-after');
      await installFixtureMedia(repo);
      final point = repo.restorePoints().firstWhere(
        (p) => p.reason == 'content_update',
      );
      final raw =
          repo.db.select('SELECT snapshot FROM restore_points WHERE id=?', [
                point.id,
              ]).single['snapshot']
              as String;
      final storedSnapshot = jsonMap(jsonDecode(raw));
      expect(storedSnapshot.containsKey('events'), false);
      expect(storedSnapshot.containsKey(LocalRestoreSnapshot.captureKey), true);
      final actual = _expandedSnapshot(repo, point.id);
      expect(actual['events'], original.map(jsonDecode).toList());
      for (final event in original) {
        final id = jsonMap(jsonDecode(event))['event_id'];
        expect(
          repo.db.select('SELECT json FROM events WHERE event_id=?', [
            id,
          ]).single['json'],
          event,
          reason: 'The capture retains each original stored JSON verbatim',
        );
      }
      expect(
        {...actual}..remove('events'),
        {...baselineSnapshot}..remove('events'),
      );
      expect(
        point.eventCount,
        original
            .map(jsonDecode)
            .where((e) => e['type'] != 'history_imported')
            .length,
      );
      expect(
        actual['events'].where((e) => e['type'] == 'history_imported'),
        hasLength(2),
      );
      expect(actual['included_event_ids'], ['embedded-0', 'embedded-3']);
      expect(point.manifest['extra_event_ids'], contains('embedded-0'));
      expect(
        (point.manifest['event_ranges'] as List).where(
          (range) => range['device_id'] == 'legacy',
        ),
        hasLength(2),
      );
      expect(actual['pending_day_config']['day_start_hour'], 5);
      expect(point.manifest['session_event_ids'], isNotEmpty);
      final locks =
          point.manifest['session_drafts'][session.id]['listening_responses'];
      expect(
        locks.values.any((entry) => entry['locked_answer'] == question.answer),
        isTrue,
      );

      // A complete export retains the new point's inline format and all old
      // histories. Restore it in a fresh profile, then restore the old point.
      final backup = await repo.exportBackup();
      final restored = await AppRepository.init(
        '${temp.path}/restored',
        '${temp.path}/restored-media',
        clock: () => now,
      );
      try {
        await restored.restoreBackup(backup, confirmed: true);
        restored.restorePoint(point.id, confirmed: true);
        expect(restored.contentVersion, 'snapshot-before');
        final group = restored.loadSession()!;
        expect(group.listeningResponse!.lockedAnswer, question.answer);
        expect(group.listeningResponse!.contextPlaybackStarted, isTrue);
        expect(group.meaningDraft, actual['session']['meaning_draft']);
        expect(restored.localSettings['theme'], 'dark');
        expect(restored.sharedSettings['new_limit'], 37);
        for (final event in original.map(jsonDecode)) {
          final stored = restored.db.select(
            'SELECT json FROM events WHERE event_id=?',
            [event['event_id']],
          ).single['json'];
          expect(
            jsonDecode(stored as String),
            event,
            reason: 'A portable restore keeps the original transport record.',
          );
        }
      } finally {
        restored.close();
      }
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });

  test('large historical snapshots stay off the content preparation object graph', () async {
    final temp = await Directory.systemTemp.createTemp('shici-content-large-');
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
    );
    try {
      final words = List.generate(12, stagedWord);
      await repo.loadContent(words, contentVersion: 'large-before');
      final history = {
        'snapshot': {
          'events': [
            for (var i = 0; i < 6000; i++)
              {
                'event_id': 'old-$i',
                'payload': {
                  'note': '保留原历史 🌱 ' * 25,
                  'answers': [1, 2, 3],
                },
              },
          ],
        },
      };
      repo.mergeRemoteEvents([
        for (var i = 0; i < 16; i++)
          LearningEvent(
            eventId: 'large-$i',
            deviceId: 'old',
            deviceSeq: i + 1,
            generationId: 'old-generation',
            type: 'archive_payload',
            utc: DateTime.utc(2026, 10, 1),
            learningDay: '2026-10-01',
            payload: history,
          ).toJson(),
      ], 1);
      final bytes =
          repo.db
                  .select(
                    'SELECT sum(length(cast(json AS BLOB))) AS n FROM events',
                  )
                  .single['n']
              as int;
      final syncWatch = Stopwatch()..start();
      repo.createRestorePoint(reason: 'raw-sql-sync-baseline');
      syncWatch.stop();
      final source = File('${temp.path}/words.json');
      await source.writeAsString(
        jsonEncode(words.map((w) => w.toJson()).toList()),
      );
      var callbacks = 0;
      final timer = Timer.periodic(
        const Duration(milliseconds: 5),
        (_) => callbacks++,
      );
      final timings = <String, int>{};
      try {
        await repo.loadContentFile(
          source.path,
          contentVersion: 'large-after',
          onImportTiming: (phase, elapsed) =>
              timings[phase] = elapsed.inMilliseconds,
        );
      } finally {
        timer.cancel();
      }
      expect(callbacks, greaterThan(0));
      final point = repo.restorePoints().firstWhere(
        (p) => p.reason == 'content_update',
      );
      final count =
          (_expandedSnapshot(repo, point.id)['events'] as List).length;
      expect(count, repo.allEvents().length - 1);
      // ignore: avoid_print
      print(
        'CONTENT_RESTORE_BENCHMARK history_bytes=$bytes raw_sql_sync_ms=${syncWatch.elapsedMilliseconds} import_timings_ms=$timings callbacks=$callbacks',
      );
      await installFixtureMedia(repo);
      final asyncWatch = Stopwatch()..start();
      var asyncCallbacks = 0;
      var lastTick = 0;
      var longestGap = 0;
      void recordTick(Timer _) {
        final now = asyncWatch.elapsedMilliseconds;
        final gap = now - lastTick;
        if (gap > longestGap) longestGap = gap;
        lastTick = now;
        asyncCallbacks++;
      }

      final asyncTimer = Timer.periodic(
        const Duration(milliseconds: 5),
        recordTick,
      );
      Timer? dailyTimer;
      try {
        final pending = repo.createRestorePointAsync();
        await expectLater(repo.createRestorePointAsync(), throwsStateError);
        // This changes the captured revision while the worker runs. The first
        // stage must be discarded and a fresh point must retain this setting.
        repo.setSetting('theme', 'dark');
        final manual = await pending;
        asyncTimer.cancel();
        final manualMilliseconds = asyncWatch.elapsedMilliseconds;
        expect(asyncCallbacks, greaterThan(0));
        expect(
          repo.db.select(
            r"SELECT json_extract(snapshot,'$.local_settings.theme') AS theme FROM restore_points WHERE id=?",
            [manual.id],
          ).single['theme'],
          'dark',
        );
        expect(
          (_expandedSnapshot(repo, manual.id)['events'] as List).length,
          (repo.db.select('SELECT count(*) AS n FROM events').single['n']
                  as int) -
              1,
        );
        final beforeDailyCallbacks = asyncCallbacks;
        // Verification SQL parses the large fixture on this test isolate. Keep
        // that work outside the application's API latency measurement.
        lastTick = asyncWatch.elapsedMilliseconds;
        final dailyWatch = Stopwatch()..start();
        dailyTimer = Timer.periodic(
          const Duration(milliseconds: 5),
          recordTick,
        );
        repo.registerLookup('w0');
        await repo.automaticRestorePoint();
        dailyWatch.stop();
        dailyTimer.cancel();
        expect(asyncCallbacks, greaterThan(beforeDailyCallbacks));
        final daily = repo.restorePoints().singleWhere(
          (p) => p.reason == 'daily',
        );
        final dailyEvents = _expandedSnapshot(repo, daily.id)['events'] as List;
        expect(
          dailyEvents.length,
          (repo.db.select('SELECT count(*) AS n FROM events').single['n']
                  as int) -
              1,
        );
        final legacySnapshot = jsonMap(
          jsonMap(jsonMap(dailyEvents.first)['payload'])['snapshot'],
        );
        final legacyEvents = legacySnapshot['events'] as List;
        expect(
          jsonMap(jsonMap(legacyEvents.first)['payload'])['note'],
          '保留原历史 🌱 ' * 25,
        );
        // ignore: avoid_print
        print(
          'ASYNC_RESTORE_BENCHMARK history_bytes=$bytes manual_with_retry_ms=$manualMilliseconds daily_ms=${dailyWatch.elapsedMilliseconds} callbacks=$asyncCallbacks longest_ui_gap_ms=$longestGap',
        );
      } finally {
        asyncTimer.cancel();
        dailyTimer?.cancel();
      }
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });

  test('manual close during preparation writes no point and avoids disposed handles', () async {
    final temp = await Directory.systemTemp.createTemp('shici-manual-close-');
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
    );
    await repo.loadContent(
      List.generate(12, stagedWord),
      contentVersion: 'close-v1',
    );
    final pending = expectLater(
      repo.createRestorePointAsync(),
      throwsStateError,
    );
    repo.close();
    try {
      await pending;
      final check = sqlite3.open(
        '${temp.path}/data/shici.sqlite',
        mode: OpenMode.readOnly,
      );
      try {
        expect(
          check.select('SELECT count(*) AS n FROM restore_points').single['n'],
          0,
        );
      } finally {
        check.close();
      }
    } finally {
      await temp.delete(recursive: true);
    }
  });
}
