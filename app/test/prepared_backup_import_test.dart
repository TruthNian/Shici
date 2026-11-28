import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

void main() {
  test('verified file is reused; restore retains originals, identity and listening lock', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-prepared-backup-',
    );
    final source = await AppRepository.init(
      '${temp.path}/source',
      '${temp.path}/source-media',
      deviceId: 'source',
    );
    final target = await AppRepository.init(
      '${temp.path}/target',
      '${temp.path}/target-media',
      deviceId: 'target',
    );
    try {
      await source.loadContent(
        List.generate(6, makeWord),
        contentVersion: 'prepared-v1',
      );
      await installFixtureMedia(source);
      final session = source.createBlindTestSession()!;
      session.index = session.questions.indexWhere(
        (q) => q.question.kind == QuizKind.listening,
      );
      source.saveSession(session, sync: true);
      source.markListeningPlayed(session);
      source.lockListeningAnswer(session, 'frozen original answer');
      final expectedLock = session.listeningResponse!.toJson();
      final oldSource = source
          .allEvents()
          .map((event) => event.toJson())
          .toList();
      await target.loadContent(
        List.generate(6, makeWord),
        contentVersion: 'prepared-v1',
      );
      await installFixtureMedia(target);
      target.registerLookup('w0');
      final oldTarget = target
          .allEvents()
          .map((event) => event.toJson())
          .toList();
      final originalGeneration = target.generationId;
      final exported = await source.exportBackupFile();
      final prepared = await target.prepareBackupFile(exported.path);
      try {
        expect(prepared.preview.events, oldSource.length);
        await exported
            .dispose(); // Proves confirm never rereads/decompresses the ZIP.
        await target.restorePreparedBackup(prepared, confirmed: true);
        expect(target.deviceId, 'target');
        expect(target.generationId, isNot(originalGeneration));
        final byId = {
          for (final event in target.allEvents()) event.eventId: event.toJson(),
        };
        for (final event in [...oldSource, ...oldTarget]) {
          expect(byId[event['event_id']], event);
        }
        final restored = target.unfinishedSessions().single;
        expect(restored.listeningResponse!.toJson(), expectedLock);
        expect(restored.draft, 'frozen original answer');
      } finally {
        await prepared.dispose();
      }
    } finally {
      source.close();
      target.close();
      await temp.delete(recursive: true);
    }
  });

  test('a concurrent local change rejects staged restore and preserves the new setting', () async {
    final temp = await Directory.systemTemp.createTemp('shici-backup-race-');
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'retained-device',
    );
    try {
      await repo.loadContent([makeWord(0)], contentVersion: 'race-v1');
      await installFixtureMedia(repo);
      repo.registerLookup('w0');
      final exported = await repo.exportBackupFile();
      final prepared = await repo.prepareBackupFile(exported.path);
      await exported.dispose();
      try {
        final generation = repo.generationId;
        final pending = repo.restorePreparedBackup(prepared, confirmed: true);
        repo.setSetting('theme', 'dark');
        await expectLater(pending, throwsStateError);
        expect(repo.generationId, generation);
        expect(repo.localSettings['theme'], 'dark');
        expect(repo.deviceId, 'retained-device');
      } finally {
        await prepared.dispose();
      }
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });
  for (final closeBeforeCommit in [false, true]) {
    test(
      'closing restore preserves its commit boundary; before=$closeBeforeCommit',
      () async {
        final temp = await Directory.systemTemp.createTemp(
          'shici-restore-close-',
        );
        final source = await AppRepository.init(
          '${temp.path}/source',
          '${temp.path}/source-media',
          deviceId: 'source',
        );
        final target = await AppRepository.init(
          '${temp.path}/target',
          '${temp.path}/target-media',
          deviceId: 'target',
        );
        var targetClosed = false;
        try {
          await source.loadContent([
            makeWord(0),
          ], contentVersion: 'restore-close-v1');
          await installFixtureMedia(source);
          source.registerLookup('w0');
          await target.loadContent([
            makeWord(0),
          ], contentVersion: 'restore-close-v1');
          await installFixtureMedia(target);
          final oldGeneration = target.generationId;
          final originalTargetIds = target
              .allEvents()
              .map((e) => e.eventId)
              .toSet();
          final sourceIds = source
              .allEvents()
              .map((event) => event.eventId)
              .toSet();
          final exported = await source.exportBackupFile();
          final prepared = await target.prepareBackupFile(exported.path);
          await exported.dispose();
          final gates = <bool>[];
          target.onWriteWindowChanged = (writing) {
            gates.add(writing);
            if (writing == closeBeforeCommit) {
              target.close();
              targetClosed = true;
            }
          };
          try {
            if (closeBeforeCommit) {
              await expectLater(
                target.restorePreparedBackup(prepared, confirmed: true),
                throwsStateError,
              );
            } else {
              await target.restorePreparedBackup(prepared, confirmed: true);
            }
            expect(target.isWriting, isFalse);
            expect(gates, [true, false]);
            final check = sqlite3.open(
              '${temp.path}/target/shici.sqlite',
              mode: OpenMode.readOnly,
            );
            try {
              expect(
                check
                    .select("SELECT value FROM meta WHERE key='generation_id'")
                    .single['value'],
                closeBeforeCommit ? oldGeneration : isNot(oldGeneration),
              );
              expect(
                check
                    .select("SELECT value FROM meta WHERE key='device_id'")
                    .single['value'],
                'target',
              );
              expect(
                check
                    .select('SELECT event_id FROM events')
                    .map((row) => row['event_id'])
                    .toSet(),
                closeBeforeCommit ? originalTargetIds : containsAll(sourceIds),
              );
            } finally {
              check.close();
            }
          } finally {
            await prepared.dispose();
          }
        } finally {
          source.close();
          if (!targetClosed) target.close();
          await temp.delete(recursive: true);
        }
      },
    );
  }
}
