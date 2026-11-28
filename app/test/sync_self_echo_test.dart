import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/sync/sync_service.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

// Real adapter/SQLite boundaries. All sessions and history are disposable;
// timings cover downloaded self-echo work, not HTTP, native audio or GUI FPS.
void main() {
  late Directory temp;
  late AppRepository repo;
  final now = DateTime.utc(2026, 10, 27, 12);
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-sync-self-echo-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'isolated-echo-device',
      clock: () => now,
    );
    await repo.loadContent(List.generate(5, makeWord));
    await installFixtureMedia(repo);
  });
  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  StudySession makePublishedDrafts({int count = 3}) {
    final session = repo.createSession(directTest: true)!;
    for (var i = 0; i < count; i++) {
      session.draft = 'fixture draft $i';
      repo.saveSession(session, sync: true);
    }
    return session;
  }

  List<Map<String, dynamic>> sessionPage() => repo
      .allEvents()
      .where((event) => event.type == 'session_saved')
      .map((event) => event.toJson())
      .toList();

  void observeSessionProjectionWrites() {
    repo.db.execute('''
      CREATE TEMP TABLE self_echo_writes(n INTEGER NOT NULL);
      INSERT INTO self_echo_writes VALUES(0);
      CREATE TEMP TRIGGER self_echo_meta_update AFTER UPDATE ON meta
      WHEN NEW.key LIKE 'session_winner:%'
        OR NEW.key LIKE 'active_session_winner:%'
        OR NEW.key LIKE 'session_winner_projection:%'
      BEGIN UPDATE self_echo_writes SET n=n+1; END;
      CREATE TEMP TRIGGER self_echo_session_update AFTER UPDATE ON sessions
      BEGIN UPDATE self_echo_writes SET n=n+1; END;
    ''');
  }

  test('self-echo preserves session and projection without derived rewrites; transport still commits', () async {
    final session = makePublishedDrafts();
    final workspace = {
      'active_generation': repo.generationId,
      'revision': 8,
      'config': {'fixture': true},
    };
    // The first remote workspace/config is a real state change. Measure an
    // already-paired self echo whose workspace has not changed.
    repo.mergeRemoteEvents([], 99, workspace: workspace);
    await repo.prepareLearningView();
    final adapter = RepositorySyncAdapter(repo);
    final page = sessionPage();
    final eventsBefore = jsonEncode(
      repo.allEvents().map((e) => e.toJson()).toList(),
    );
    final sessionsBefore = jsonEncode(
      repo.db
          .select('SELECT * FROM sessions')
          .map((r) => Map<String, dynamic>.from(r))
          .toList(),
    );
    final revision = repo.viewRevision;
    observeSessionProjectionWrites();
    await adapter.mergeRemoteEvents(page, 100, workspace: workspace);
    expect(repo.cursor, 100);
    expect(
      repo.db.select('SELECT value FROM meta WHERE key=?', [
        'workspace_revision',
      ]).single['value'],
      '8',
    );
    expect(repo.db.select('SELECT n FROM self_echo_writes').single['n'], 0);
    expect(
      jsonEncode(repo.allEvents().map((e) => e.toJson()).toList()),
      eventsBefore,
    );
    expect(
      jsonEncode(
        repo.db
            .select('SELECT * FROM sessions')
            .map((r) => Map<String, dynamic>.from(r))
            .toList(),
      ),
      sessionsBefore,
    );
    expect(repo.sessionById(session.id)!.draft, session.draft);
    expect(repo.viewRevision, revision);
    expect(repo.learningViewIsCurrent, isTrue);
    // Download acknowledgement metadata is not an upload acknowledgement.
    expect(repo.pendingEvents(limit: 100), isNotEmpty);
    for (final event in page) {
      expect(
        repo.db.select('SELECT value FROM meta WHERE key=?', [
          'cloud_known:${event['event_id']}',
        ]).single['value'],
        'true',
      );
    }
    final sent = await adapter.pendingEvents(limit: 100);
    await adapter.acknowledgeEvents([
      for (final event in sent) event['event_id'] as String,
    ]);
    expect(repo.pendingEvents(), isEmpty);
    expect(repo.learningViewIsCurrent, isTrue);
    await adapter.mergeRemoteEvents(
      page,
      101,
      workspace: {
        'active_generation': 'other-fixture-generation',
        'revision': 9,
        'config': const {},
      },
    );
    expect(repo.cursor, 101);
    expect(repo.pendingRemoteGeneration, 'other-fixture-generation');
  });

  test('mixed self-echo and new remote session applies the new winner, while conflicting IDs roll back', () async {
    final session = makePublishedDrafts();
    final adapter = RepositorySyncAdapter(repo);
    final page = sessionPage();
    final before = repo.allEvents().length;
    final remote = LearningEvent(
      eventId: 'new-remote-session',
      deviceId: 'isolated-peer',
      deviceSeq: 1,
      generationId: repo.generationId,
      type: 'session_saved',
      learningDay: repo.learningDay,
      utc: now.add(const Duration(seconds: 1)),
      payload: {
        'observed_session_heads': {
          'isolated-echo-device': page.last['device_seq'],
        },
        'session': {...session.toJson(), 'draft': 'new remote draft'},
      },
    ).toJson();
    await adapter.mergeRemoteEvents([...page, remote], 20);
    expect(repo.allEvents().length, before + 1);
    expect(repo.sessionById(session.id)!.draft, 'new remote draft');
    // Identical JSON with changed key order must retain canonical compatibility.
    final reordered = {
      for (final key in remote.keys.toList().reversed) key: remote[key],
    };
    observeSessionProjectionWrites();
    await adapter.mergeRemoteEvents([reordered], 21);
    expect(repo.db.select('SELECT n FROM self_echo_writes').single['n'], 0);
    final originalRows = jsonEncode(
      repo.db
          .select('SELECT * FROM events ORDER BY event_id')
          .map((r) => Map<String, dynamic>.from(r))
          .toList(),
    );
    final conflicting = jsonDecode(jsonEncode(remote)) as Map<String, dynamic>;
    (conflicting['payload']['session'] as Map)['draft'] =
        'conflicting immutable bytes';
    await expectLater(
      adapter.mergeRemoteEvents([conflicting], 22),
      throwsStateError,
    );
    expect(repo.cursor, 21);
    expect(repo.allEvents().length, before + 1);
    expect(
      jsonEncode(
        repo.db
            .select('SELECT * FROM events ORDER BY event_id')
            .map((r) => Map<String, dynamic>.from(r))
            .toList(),
      ),
      originalRows,
    );
    expect(repo.sessionById(session.id)!.draft, 'new remote draft');
  });

  test('real adapter self-echo page cost observation', () async {
    makePublishedDrafts(count: 50);
    final page = sessionPage().take(50).toList();
    expect(page.length, 50);
    final adapter = RepositorySyncAdapter(repo);
    final durations = <double>[];
    final eventCount = repo.allEvents().length;
    final sessions = jsonEncode(
      repo.db
          .select('SELECT * FROM sessions')
          .map((r) => Map<String, dynamic>.from(r))
          .toList(),
    );
    for (var i = 0; i < 12; i++) {
      await Future<void>.delayed(Duration.zero);
      final watch = Stopwatch()..start();
      await adapter.mergeRemoteEvents(page, i + 1);
      watch.stop();
      durations.add(watch.elapsedMicroseconds / 1000);
    }
    expect(repo.allEvents().length, eventCount);
    expect(
      jsonEncode(
        repo.db
            .select('SELECT * FROM sessions')
            .map((r) => Map<String, dynamic>.from(r))
            .toList(),
      ),
      sessions,
    );
    final sorted = [...durations]..sort();
    final result = {
      'scope': 'Synthetic 5-word 15-question SQLite session, real RepositorySyncAdapter; 50 already-local session snapshots per downloaded page; no native audio, HTTP or GUI measurement.',
      'label': const String.fromEnvironment(
        'ECHO_COST_LABEL',
        defaultValue: 'current',
      ),
      'page_events': page.length,
      'iterations': durations.length,
      'page_ms': durations,
      'median_ms': sorted[sorted.length ~/ 2],
      'maximum_ms': sorted.last,
      'event_rows_preserved': true,
      'session_rows_preserved': true,
    };
    const output = String.fromEnvironment('ECHO_COST_OUTPUT');
    if (output.isNotEmpty) {
      final file = File(output);
      await file.parent.create(recursive: true);
      await file.writeAsString(
        const JsonEncoder.withIndent('  ').convert(result),
      );
    }
    // A bounded observation is useful evidence, not a machine-speed assertion.
    // ignore: avoid_print
    print('SELF_ECHO_COST ${jsonEncode(result)}');
  });
}
