import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/sync/sync_service.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, completeBlindFixture;
import 'sync_platform_test.dart'
    show MemoryRepo, wire, reply, emptyDownload, makeService;

const baseline = <String, dynamic>{
  'new_limit': 100,
  'review_limit': 100,
  'group_size': 5,
  'learning_timezone': 'Asia/Singapore',
  'day_start_hour': 4,
  'learning_day_config_version': 1,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  late Directory temp;
  final opened = <AppRepository>[];
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-sync-source-contract-');
  });
  tearDown(() async {
    for (final repo in opened) {
      repo.close();
    }
    opened.clear();
    await temp.delete(recursive: true);
  });
  Future<AppRepository> open(
    String name, {
    DateTime Function()? clock,
    String timezone = 'Asia/Singapore',
  }) async {
    final repo = await AppRepository.init(
      '${temp.path}/$name',
      '${temp.path}/$name-media',
      deviceId: 'source-contract-$name',
      initialTimeZone: timezone,
      clock: clock ?? () => DateTime.utc(2026, 10, 25, 12),
    );
    opened.add(repo);
    return repo;
  }

  List<Map<String, dynamic>> events(AppRepository repo) =>
      repo.allEvents().map((event) => event.toJson()).toList();

  test(
    'an observed remote setting is superseded despite an earlier local UTC',
    () async {
      final a = await open(
        'a',
        clock: () => DateTime.utc(2026, 10, 25, 12, 0, 2),
      );
      final b = await open(
        'b',
        clock: () => DateTime.utc(2026, 10, 25, 12, 0, 1),
      );
      a.setSetting('new_limit', 80, shared: true);
      final original = a.allEvents().single.encode();
      b.mergeRemoteEvents(events(a), 1);
      expect(b.sharedSettings['new_limit'], 80);
      b.setSetting('new_limit', 20, shared: true);
      expect(b.sharedSettings['new_limit'], 20);
      final change = b.allEvents().singleWhere(
        (event) => event.deviceId == b.deviceId,
      );
      expect(jsonMap(change.payload['observed_setting_heads'])[a.deviceId], 1);
      a.mergeRemoteEvents(events(b), 2);
      expect(a.sharedSettings['new_limit'], 20);
      expect(
        a
            .allEvents()
            .singleWhere((event) => event.deviceId == a.deviceId)
            .encode(),
        original,
      );
    },
  );

  test('concurrent settings converge in either order and retain same-device sequence', () async {
    final a = await open('concurrent-a');
    final b = await open('concurrent-b');
    final c = await open('concurrent-c');
    final d = await open('concurrent-d');
    a.setSetting('new_limit', 30, shared: true);
    b.setSetting('new_limit', 40, shared: true);
    final concurrent = [...events(a), ...events(b)];
    c.mergeRemoteEvents(concurrent, 2);
    d.mergeRemoteEvents(concurrent.reversed.toList(), 2);
    expect(c.sharedSettings['new_limit'], d.sharedSettings['new_limit']);
    expect([30, 40], contains(c.sharedSettings['new_limit']));
    final legacy = [
      for (var sequence = 1; sequence <= 2; sequence++)
        LearningEvent(
          eventId: 'legacy-setting-$sequence',
          deviceId: 'legacy-setting-device',
          deviceSeq: sequence,
          generationId: 'initial',
          type: 'settings_changed',
          learningDay: '2026-10-25',
          utc: DateTime.utc(2026, 10, 25, 14 - sequence),
          payload: {'key': 'group_size', 'value': sequence + 2},
        ).toJson(),
    ];
    c.mergeRemoteEvents(legacy.reversed.toList(), 4);
    expect(c.sharedSettings['group_size'], 4);
  });

  test(
    'independent delayed timezone and day-start changes both survive merging',
    () async {
      var now = DateTime.utc(2026, 10, 25, 12);
      final a = await open('day-a', clock: () => now);
      final b = await open('day-b', clock: () => now);
      a.setSetting('learning_timezone', 'UTC', shared: true);
      b.setSetting('day_start_hour', 6, shared: true);
      a.mergeRemoteEvents(events(b), 1);
      b.mergeRemoteEvents(events(a), 2);
      expect(a.sharedSettings['learning_timezone'], 'Asia/Singapore');
      now = now.add(const Duration(days: 1));
      a.ensureTodayPlan();
      b.ensureTodayPlan();
      expect(a.sharedSettings['learning_timezone'], 'UTC');
      expect(a.sharedSettings['day_start_hour'], 6);
      expect(b.sharedSettings, a.sharedSettings);
      expect(b.learningDay, a.learningDay);
    },
  );

  test('first same-initial pairing adopts baseline then replays edits; reconnect does not reset it', () async {
    final fresh = await open('fresh-initial', timezone: 'UTC');
    final workspace = {
      'workspace_id': 'fixture',
      'generation_id': 'initial',
      'revision': 2,
      'config': baseline,
    };
    fresh.preparePairingWorkspace(workspace);
    fresh.mergeRemoteEvents(
      [
        LearningEvent(
          eventId: 'remote-quota-edit',
          deviceId: 'remote-existing-device',
          deviceSeq: 1,
          generationId: 'initial',
          type: 'settings_changed',
          learningDay: '2026-10-25',
          utc: DateTime.utc(2026, 10, 25, 11),
          payload: {'key': 'new_limit', 'value': 25},
        ).toJson(),
      ],
      1,
      workspace: workspace,
    );
    fresh.finishPairingWorkspace(workspace);
    expect(fresh.sharedSettings['learning_timezone'], 'Asia/Singapore');
    expect(fresh.sharedSettings['day_start_hour'], 4);
    expect(fresh.sharedSettings['new_limit'], 25);
    expect(fresh.pendingPairingGeneration, isNull);
    fresh.setSetting('new_limit', 15, shared: true);
    fresh.joinRemoteGeneration('initial', workspaceConfig: baseline);
    expect(fresh.sharedSettings['new_limit'], 15);
  });

  test('ordinary answer/task pages retain final evidence across pagination and duplicates', () async {
    final source = await open('merge-source');
    final paged = await open('merge-paged');
    final single = await open('merge-single');
    for (final repo in [source, paged, single]) {
      await repo.loadContent(List.generate(8, makeWord));
      await installFixtureMedia(repo);
    }
    final session = source.createBlindTestSession(size: 5)!;
    completeBlindFixture(source, session);
    final wireEvents = events(source);
    expect(
      wireEvents.where((event) => event['type'] == 'task_updated').length,
      greaterThan(1),
    );
    for (var offset = 0; offset < wireEvents.length; offset += 17) {
      final end = offset + 17 < wireEvents.length
          ? offset + 17
          : wireEvents.length;
      paged.mergeRemoteEvents(wireEvents.sublist(offset, end), end);
    }
    single.mergeRemoteEvents(wireEvents, wireEvents.length);
    Map<String, dynamic> taskState(AppRepository repo) => {
      for (final task in repo.todayTasks()) task.id: task.toJson(),
    };
    expect(taskState(paged), taskState(source));
    expect(taskState(single), taskState(source));
    expect(paged.stats().completedTasks, source.stats().completedTasks);
    expect(paged.stats().todayAnswers, source.stats().todayAnswers);
    expect(single.stats().dimensions, source.stats().dimensions);
    final answers = source
        .allEvents()
        .where((event) => event.type == 'answer')
        .toList();
    for (final answer in answers) {
      expect(
        paged
            .allEvents()
            .singleWhere((event) => event.eventId == answer.eventId)
            .encode(),
        answer.encode(),
      );
    }
    // Replaying the same committed input remains idempotent.
    final before = paged.allEvents().length;
    paged.mergeRemoteEvents(wireEvents, wireEvents.length);
    expect(paged.allEvents().length, before);
    expect(taskState(paged), taskState(source));
  });

  test(
    'automatic saves during and after a failed flight respect backoff',
    () async {
      final repo = MemoryRepo()..pending.add(wire('pending-one'));
      final first = Completer<SyncHttpReply>();
      var calls = 0;
      var recover = false;
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        calls++;
        if (!recover) return first.future;
        if (method == 'POST') {
          return reply({
            'event_ids': [
              for (final event in body!['events'] as List)
                (event as Map)['event_id'],
            ],
          });
        }
        return emptyDownload();
      });
      addTearDown(service.dispose);
      final flight = service.syncNow();
      await Future<void>.delayed(Duration.zero);
      service.localSaved();
      service.localSaved();
      first.completeError(const SocketException('isolated connection failure'));
      await flight;
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);
      service.localSaved();
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);
      expect(repo.pending, hasLength(1));
      recover = true;
      service.networkRestored();
      await service.syncNow();
      expect(repo.pending, isEmpty);
      expect(service.error, isNull);
    },
  );

  test(
    'a save made during a successful download is uploaded by that flight',
    () async {
      final repo = MemoryRepo();
      final firstDownload = Completer<SyncHttpReply>();
      final started = Completer<void>();
      var downloads = 0;
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        if (method == 'POST') {
          return reply({
            'event_ids': [
              for (final event in body!['events'] as List)
                (event as Map)['event_id'],
            ],
          });
        }
        downloads++;
        if (downloads == 1) {
          started.complete();
          return firstDownload.future;
        }
        return emptyDownload();
      });
      addTearDown(service.dispose);
      final flight = service.syncNow();
      await started.future;
      repo.pending.add(wire('saved-during-download'));
      service.localSaved();
      firstDownload.complete(emptyDownload());
      await flight;
      expect(repo.pending, isEmpty);
      expect(downloads, 2);
    },
  );

  for (final conflict in [false, true]) {
    test(
      'pair creation publishes a real initial baseline with CAS (conflict=$conflict)',
      () async {
        final repo = MemoryRepo();
        var remoteConfig = <String, dynamic>{};
        var revision = 1;
        var puts = 0;
        var pairs = 0;
        final service = await makeService(repo, (
          method,
          uri,
          headers,
          body,
        ) async {
          if (uri.path == '/v1/workspace') {
            if (method == 'PUT') {
              puts++;
              expect(body!['generation_id'], 'initial');
              expect(body['expected_revision'], 1);
              if (conflict) {
                remoteConfig = {...baseline, 'new_limit': 35};
                revision = 2;
                return reply({'error': 'workspace_conflict'}, status: 409);
              }
              remoteConfig = Map<String, dynamic>.from(body['config'] as Map);
              revision++;
            }
            return reply({
              'workspace': {
                'workspace_id': 'qa',
                'generation_id': 'initial',
                'revision': revision,
                'config': remoteConfig,
              },
            });
          }
          expect(uri.path, '/v1/pair');
          expect(remoteConfig['learning_timezone'], 'Asia/Singapore');
          pairs++;
          return reply({
            'code': '0123456789ABCDEF',
            'pairing_id': 'fixture-pair',
          });
        });
        addTearDown(service.dispose);
        await service.createPairing(sharedConfig: baseline);
        expect(puts, 1);
        expect(pairs, 1);
        expect(remoteConfig['new_limit'], conflict ? 35 : 100);
        await service.createPairing(
          sharedConfig: {...baseline, 'new_limit': 99},
        );
        expect(puts, 1); // A complete baseline must never be overwritten here.
        expect(pairs, 2);
        expect(remoteConfig['new_limit'], conflict ? 35 : 100);
      },
    );
  }

  test(
    'workspace A to B to A clears only the obsolete remote marker',
    () async {
      final repo = await open('workspace-return');
      repo.resetLearning(confirmed: true);
      final a = repo.generationId;
      expect(repo.generationNeedsPublish, isTrue);
      repo.mergeRemoteEvents(
        [],
        0,
        workspace: {
          'generation_id': 'remote-branch-b',
          'revision': 2,
          'config': baseline,
        },
      );
      expect(repo.pendingRemoteGeneration, 'remote-branch-b');
      final revision = repo.viewRevision;
      repo.mergeRemoteEvents(
        [],
        0,
        workspace: {'generation_id': a, 'revision': 3, 'config': baseline},
      );
      expect(repo.pendingRemoteGeneration, isNull);
      expect(repo.viewRevision, greaterThan(revision));
      expect(repo.generationNeedsPublish, isTrue);
    },
  );

  test('multiple archive captures share a complete page and still reject sequence holes atomically', () async {
    final repo = await open('archive-page');
    final original = [
      for (var sequence = 1; sequence <= 3; sequence++)
        LearningEvent(
          eventId: 'captured-original-$sequence',
          deviceId: 'archived-device',
          deviceSeq: sequence,
          generationId: 'archived-branch',
          type: 'lookup_revealed',
          learningDay: '2026-10-24',
          utc: DateTime.utc(2026, 10, 24, 12, sequence),
          payload: {'word_id': 'fixture-lookup-$sequence'},
        ),
    ];
    LearningEvent capture(int sequence, int from, int to) => LearningEvent(
      eventId: 'capture-$sequence',
      deviceId: 'migrating-device',
      deviceSeq: sequence,
      generationId: repo.generationId,
      type: 'archive_migrated',
      learningDay: '2026-10-25',
      utc: DateTime.utc(2026, 10, 25, 12, sequence),
      payload: {
        'source_event_ranges': [
          {
            'device_id': 'archived-device',
            'generation_id': 'archived-branch',
            'from_seq': from,
            'to_seq': to,
          },
        ],
      },
    );
    repo.mergeRemoteEvents([
      ...original.map((event) => event.toJson()),
      capture(1, 1, 2).toJson(),
      capture(2, 2, 3).toJson(),
    ], 5);
    final included = jsonDecode(
      repo.db
              .select("SELECT value FROM meta WHERE key='included_event_ids'")
              .single['value']
          as String,
    ) as List;
    expect(included.toSet(), original.map((event) => event.eventId).toSet());
    expect(
      repo.archivedEvents().where(
        (event) => event.deviceId == 'archived-device',
      ),
      isEmpty,
    );
    final count = repo.allEvents().length;
    expect(
      () => repo.mergeRemoteEvents([capture(3, 1, 4).toJson()], 6),
      throwsStateError,
    );
    expect(repo.cursor, 5);
    expect(repo.allEvents().length, count);
    for (final event in original) {
      expect(
        repo
            .allEvents()
            .singleWhere((row) => row.eventId == event.eventId)
            .encode(),
        event.encode(),
      );
    }
  });

  test(
    'pending restore lookup filters uploaded rows before loading manifests',
    () async {
      final repo = await open('restore-query');
      final ids = <String>[];
      for (var index = 0; index < 3; index++) {
        final point = RestorePoint(
          id: 'fixture-point-$index',
          generationId: 'initial',
          reason: 'manual',
          createdAt: DateTime.utc(2026, 10, 25, 12, index),
          eventCount: 0,
          manifest: {'fixture': true},
        );
        repo.db.execute('INSERT INTO restore_points VALUES(?,?,?,?)', [
          point.id,
          point.createdAt.toIso8601String(),
          jsonEncode(point.toJson()),
          '{}',
        ]);
        ids.add(point.id);
      }
      expect(repo.pendingRestorePoints(ids.toSet()), isEmpty);
      expect(repo.pendingRestorePoints({ids[2]}, limit: 1).single.id, ids[1]);
      expect(repo.pendingRestorePoints({ids[2], ids[1]}).single.id, ids[0]);
    },
  );
}
