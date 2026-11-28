import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/platform/backup_archive.dart';
import 'package:shici/platform/content_package.dart';

import 'content_delta_import_test.dart' show Fixture;
import 'domain_repository_test.dart' show installFixtureMedia, makeWord;

Future<InstalledContent> _install(AppRepository repo, List<int> bytes) async {
  final installed = await ContentPackage.stage(
    bytes,
    repo.contentDir,
    currentVersion: repo.contentVersion,
  );
  await repo.loadContentFile(
    installed.sourceWordsPath!,
    contentVersion: installed.version,
    expectedBaseVersion: installed.expectedBaseVersion,
  );
  await ContentPackage.activate(installed, repo.contentDir);
  return installed;
}

Future<File> _changeTransportMedia(
  File backup,
  String path,
  List<int> bytes,
  String output,
) async {
  final original = ZipDecoder().decodeBytes(await backup.readAsBytes());
  final entries = <String, List<int>>{
    for (final entry in original.files.where((entry) => entry.isFile))
      entry.name: entry.content,
  };
  entries['media/$path'] = bytes;
  final manifest = jsonDecode(utf8.decode(entries['manifest.json']!)) as Map;
  manifest['files']['media/$path'] = sha256.convert(bytes).toString();
  entries['manifest.json'] = utf8.encode(jsonEncode(manifest));
  final archive = Archive();
  for (final entry in entries.entries) {
    archive.add(ArchiveFile(entry.key, entry.value.length, entry.value));
  }
  return File(output)..writeAsBytesSync(ZipEncoder().encode(archive));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late AppRepository source, target;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-backup-integrity-v58-');
    source = await AppRepository.init(
      '${temp.path}/source',
      '${temp.path}/source-media',
      deviceId: 'backup-source',
    );
    target = await AppRepository.init(
      '${temp.path}/target',
      '${temp.path}/target-media',
      deviceId: 'backup-target',
    );
  });

  tearDown(() async {
    source.close();
    target.close();
    await temp.delete(recursive: true);
  });

  test(
    'export refuses damaged immutable media instead of blessing new bytes',
    () async {
      await _install(source, Fixture.base().encode());
      final path = source.words.single.audioUs;
      await File('${source.contentDir}/$path').writeAsBytes([99]);
      final originalEvents = source.allEvents().map((e) => e.encode()).toList();
      await expectLater(source.exportBackupFile(), throwsStateError);
      expect(
        source.allEvents().map((e) => e.encode()).toList(),
        originalEvents,
      );
      expect(await File('${source.contentDir}/$path').readAsBytes(), [99]);
    },
  );

  test(
    'transport hash cannot override the original content media identity',
    () async {
      final bytes = Fixture.base().next(2).encode();
      await _install(source, bytes);
      await _install(target, bytes);
      target.registerLookup(target.words.single.id);
      final originalEvents = target.allEvents().map((e) => e.encode()).toList();
      final originalGeneration = target.generationId;
      final path = source.words.single.audioUs;
      final good = await File('${target.contentDir}/$path').readAsBytes();
      final exported = await source.exportBackupFile();
      try {
        final altered = await _changeTransportMedia(exported.file, path, [
          99,
        ], '${temp.path}/altered.zip');
        await expectLater(
          target.prepareBackupFile(altered.path),
          throwsFormatException,
        );
        expect(await File('${target.contentDir}/$path').readAsBytes(), good);
        expect(target.generationId, originalGeneration);
        expect(
          target.allEvents().map((e) => e.encode()).toList(),
          originalEvents,
        );
      } finally {
        await exported.dispose();
      }
    },
  );

  test(
    'delta backup materializes logical media and restores independently',
    () async {
      final base = Fixture.base(), next = Fixture.base().next(2);
      await _install(source, base.encode());
      await _install(source, next.encode(base: base));
      final path = source.words.single.audioUk;
      expect(await File('${source.contentDir}/$path').exists(), false);
      final exported = await source.exportBackupFile();
      try {
        final prepared = await target.prepareBackupFile(exported.path);
        try {
          await target.restorePreparedBackup(prepared, confirmed: true);
          expect(target.contentVersion, source.contentVersion);
          expect(await File('${target.contentDir}/$path').readAsBytes(), [
            3,
            4,
          ]);
          await BackupArchive.validateMediaDirectory(target.contentDir);
        } finally {
          await prepared.dispose();
        }
        final again = await target.exportBackupFile();
        await again.dispose();
      } finally {
        await exported.dispose();
      }
    },
  );

  test(
    'matching original declarations allow restoration to repair damaged media',
    () async {
      final bytes = Fixture.base().next(2).encode();
      await _install(source, bytes);
      await _install(target, bytes);
      final path = source.words.single.audioUs;
      await File('${target.contentDir}/$path').writeAsBytes([99]);
      final exported = await source.exportBackupFile();
      try {
        final prepared = await target.prepareBackupFile(exported.path);
        try {
          await target.restorePreparedBackup(prepared, confirmed: true);
          expect(await File('${target.contentDir}/$path').readAsBytes(), [
            1,
            2,
          ]);
        } finally {
          await prepared.dispose();
        }
      } finally {
        await exported.dispose();
      }
    },
  );

  for (final preparedPath in [true, false]) {
    test(
      'legacy conflicting media rejects before writes via ${preparedPath ? 'prepared' : 'bytes'} restore',
      () async {
        for (final repo in [source, target]) {
          await repo.loadContent([makeWord(0)], contentVersion: 'legacy-v1');
          await installFixtureMedia(repo);
        }
        final path = source.words.single.audioUs;
        final original = await File('${target.contentDir}/$path').readAsBytes();
        await File('${source.contentDir}/$path').writeAsBytes([99]);
        final newFile = File('${source.contentDir}/audio/new-only.mp3');
        await newFile.parent.create(recursive: true);
        await newFile.writeAsBytes([77]);
        final generation = target.generationId;
        final originalEvents = target
            .allEvents()
            .map((e) => e.encode())
            .toList();
        final exported = await source.exportBackupFile();
        try {
          if (preparedPath) {
            final prepared = await target.prepareBackupFile(exported.path);
            try {
              await expectLater(
                target.restorePreparedBackup(prepared, confirmed: true),
                throwsFormatException,
              );
            } finally {
              await prepared.dispose();
            }
          } else {
            await expectLater(
              target.restoreBackup(
                await exported.file.readAsBytes(),
                confirmed: true,
              ),
              throwsFormatException,
            );
          }
          expect(
            await File('${target.contentDir}/$path').readAsBytes(),
            original,
          );
          expect(
            await File('${target.contentDir}/audio/new-only.mp3').exists(),
            false,
          );
          expect(target.generationId, generation);
          expect(
            target.allEvents().map((e) => e.encode()).toList(),
            originalEvents,
          );
        } finally {
          await exported.dispose();
        }
      },
    );
  }
}
