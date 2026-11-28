import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

void main() {
  late Directory root;
  final repositories = <AppRepository>[];
  final now = DateTime.utc(2026, 11, 20, 8);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('shici-sync-sequence-v58-');
  });
  tearDown(() async {
    for (final repo in repositories) {
      if (!repo.isClosed) repo.close();
    }
    repositories.clear();
    await root.delete(recursive: true);
  });

  Future<AppRepository> open(String path, String id) async {
    final repo = await AppRepository.init(
      '${root.path}/$path/db',
      '${root.path}/$path/content',
      deviceId: id,
      clock: () => now,
    );
    repositories.add(repo);
    await repo.loadContent(List.generate(5, makeWord), contentVersion: 'v1');
    return repo;
  }

  int sequence(AppRepository repo) => int.parse(
    repo.db
            .select("SELECT value FROM meta WHERE key='device_seq'")
            .single['value']
        as String,
  );

  test('same bootstrap device authors above its downloaded prefix and keeps the new session draft', () async {
    final source = await open('source', 'stable-device');
    final fresh = await open('fresh', 'stable-device');
    final group = source.createBlindTestSession()!;
    group.draft = 'downloaded old draft';
    source.saveSession(group, sync: true);
    source.setSetting('group_size', 4, shared: true);
    final prefix = source.allEvents();
    final high = prefix
        .map((event) => event.deviceSeq)
        .reduce((a, b) => a > b ? a : b);
    fresh.mergeRemoteEvents(prefix.map((event) => event.toJson()).toList(), 10);
    final resumed = fresh.sessionById(group.id)!;
    resumed.draft = 'new draft after cloud recovery';
    fresh.saveSession(resumed, sync: true);
    fresh.setSetting('group_size', 3, shared: true);
    expect(
      fresh.sessionById(group.id)!.draft,
      'new draft after cloud recovery',
    );
    expect(fresh.sharedSettings['group_size'], 3);
    expect(
      fresh.pendingEvents().every(
        (event) => (event['device_seq'] as int) > high,
      ),
      isTrue,
    );
    for (final event in prefix) {
      expect(
        fresh
            .allEvents()
            .singleWhere((item) => item.eventId == event.eventId)
            .encode(),
        event.encode(),
      );
    }
  });

  test('history, immutable echoes, startup and identity binding share a monotonic sequence', () async {
    final repo = await open('echo', 'stable-device');
    final original = LearningEvent(
      eventId: 'own-archived-event',
      deviceId: 'stable-device',
      deviceSeq: 40,
      generationId: 'old-generation',
      type: 'lookup_revealed',
      utc: now,
      learningDay: repo.learningDay,
      payload: {'word_id': 'w0'},
    );
    final carrier = LearningEvent(
      eventId: 'carrier',
      deviceId: 'transport-device',
      deviceSeq: 1,
      generationId: repo.generationId,
      type: 'history_imported',
      utc: now,
      learningDay: repo.learningDay,
      payload: {
        'format': 1,
        'events': [original.toJson()],
      },
    );
    repo.mergeRemoteEvents([carrier.toJson()], 1);
    expect(sequence(repo), 40);
    repo.db.execute("UPDATE meta SET value='0' WHERE key='device_seq'");
    repo.mergeRemoteEvents([original.toJson()], 2);
    expect(sequence(repo), 40);
    repo.db.execute("UPDATE meta SET value='0' WHERE key='device_seq'");
    repo.mergeRemoteEvents([
      Map<String, dynamic>.fromEntries(
        original.toJson().entries.toList().reversed,
      ),
    ], 3);
    expect(sequence(repo), 40);
    repo.db.execute('''
      CREATE TEMP TABLE sequence_writes(n INTEGER NOT NULL);
      INSERT INTO sequence_writes VALUES(0);
      CREATE TEMP TRIGGER observe_sequence_update AFTER UPDATE ON meta
      WHEN NEW.key='device_seq'
      BEGIN UPDATE sequence_writes SET n=n+1; END;
    ''');
    repo.mergeRemoteEvents([original.toJson()], 4);
    expect(repo.db.select('SELECT n FROM sequence_writes').single['n'], 0);
    final cursor = repo.cursor;
    expect(
      () => repo.mergeRemoteEvents([
        {...original.toJson(), 'device_seq': 999},
      ], 5),
      throwsStateError,
    );
    expect(sequence(repo), 40);
    expect(repo.cursor, cursor);
    repo.db.execute("UPDATE meta SET value='0' WHERE key='device_seq'");
    repo.close();
    final reopened = await open('echo', 'stable-device');
    expect(sequence(reopened), 40);
    reopened.setSetting('group_size', 4, shared: true);
    expect(sequence(reopened), 41);

    final unbound = await open('binding', 'temporary-device');
    unbound.mergeRemoteEvents([original.toJson()], 1);
    expect(sequence(unbound), 0);
    unbound.bindDeviceId('stable-device');
    expect(sequence(unbound), 40);
    unbound.setSetting('group_size', 4, shared: true);
    expect(sequence(unbound), 41);
  });

  test('same identity backup recovery reserves the prefix before its safety snapshot', () async {
    final source = await open('backup-source', 'stable-device');
    await installFixtureMedia(source);
    source.setSetting('group_size', 4, shared: true);
    source.registerLookup('w0');
    source.createRestorePoint();
    source.setSetting('group_size', 3, shared: true);
    final original = source.allEvents();
    final high = sequence(source);
    final exported = await source.exportBackupFile();
    try {
      final legacy = await open('legacy-restore', 'stable-device');
      await legacy.restoreBackup(
        await exported.file.readAsBytes(),
        confirmed: true,
      );
      final preparedTarget = await open('prepared-restore', 'stable-device');
      final prepared = await preparedTarget.prepareBackupFile(exported.path);
      try {
        await preparedTarget.restorePreparedBackup(prepared, confirmed: true);
      } finally {
        await prepared.dispose();
      }
      for (final target in [legacy, preparedTarget]) {
        final events = target.allEvents();
        final prefixIds = original.map((event) => event.eventId).toSet();
        expect(
          events
              .where((event) => !prefixIds.contains(event.eventId))
              .every((event) => event.deviceSeq > high),
          isTrue,
          reason: 'The before_restore event is authored before the archived events are inserted.',
        );
        final sequences = events
            .where((event) => event.deviceId == target.deviceId)
            .map((event) => event.deviceSeq)
            .toList();
        expect(sequences.toSet(), hasLength(sequences.length));
        for (final event in original) {
          expect(
            events
                .singleWhere((item) => item.eventId == event.eventId)
                .encode(),
            event.encode(),
          );
        }
      }
    } finally {
      await exported.dispose();
    }
  });
}
