import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/platform/content_package.dart';

import 'sync_platform_test.dart' show contentZip;

class Fixture {
  Fixture(this.manifest, this.files);
  final Map<String, dynamic> manifest;
  final Map<String, List<int>> files;

  static Fixture base() {
    final zip = ZipDecoder().decodeBytes(contentZip(lookup: true));
    final files = <String, List<int>>{
      for (final entry in zip.files.where(
        (entry) => entry.isFile && entry.name != 'manifest.json',
      ))
        entry.name: entry.content,
    };
    final words = jsonDecode(utf8.decode(files['words.json']!)) as List;
    words.first['modules'] = {
      'source_audio_record': {
        'audio': 'original-recording.ogg',
        'ogg_url': 'https://example.test/original-recording.ogg',
      },
      'forms': [
        {
          'word': 'tests',
          'audio_us': 'audio/us.mp3',
          'audio_uk': 'audio/uk.mp3',
        },
      ],
    };
    files['words.json'] = utf8.encode(jsonEncode(words));
    return Fixture({
      'format': 'shici-content',
      'format_version': 1,
      'version': 1,
      'package_id': 'test-content',
      'word_count': 1,
      'question_count': 6,
      'audio_count': 4,
      'family_count': 1,
      'license': 'test',
      'attribution': '测试',
      'files': {
        for (final entry in files.entries)
          entry.key: sha256.convert(entry.value).toString(),
      },
    }, files);
  }

  Fixture next(int version) {
    final updated = {...files};
    final words = jsonDecode(utf8.decode(updated['words.json']!)) as List;
    words.first['modules']['forms'][0]['audio_us'] = 'audio/new-$version.mp3';
    updated['words.json'] = utf8.encode(jsonEncode(words));
    updated['audio/new-$version.mp3'] = [20, version];
    final manifest = <String, dynamic>{
      ...this.manifest,
      'format_version': 2,
      'version': version,
      'audio_count': updated.length - 1,
      'files': {
        for (final entry in updated.entries)
          entry.key: sha256.convert(entry.value).toString(),
      },
    };
    manifest['snapshot_sha256'] = ContentPackage.semanticSnapshotSha256(
      manifest,
    );
    return Fixture(manifest, updated);
  }

  List<int> encode({
    Fixture? base,
    void Function(Map<String, List<int>>)? alterPayload,
  }) {
    final payload = <String, List<int>>{
      for (final entry in files.entries)
        if (base == null ||
            entry.key == 'words.json' ||
            this.manifest['files'][entry.key] !=
                base.manifest['files'][entry.key])
          entry.key: entry.value,
    };
    final manifest = <String, dynamic>{...this.manifest};
    if (manifest['format_version'] == 2) {
      manifest['package_type'] = base == null ? 'full' : 'delta';
      manifest['payload_files'] = {
        for (final name in payload.keys) name: this.manifest['files'][name],
      };
      if (base != null) {
        manifest['base'] = {
          'version': base.manifest['version'],
          'snapshot_sha256': ContentPackage.semanticSnapshotSha256(
            base.manifest,
          ),
          'words_sha256': base.manifest['files']['words.json'],
        };
      }
    }
    alterPayload?.call(payload);
    final zip = Archive();
    for (final entry in {
      ...payload,
      'manifest.json': utf8.encode(jsonEncode(manifest)),
    }.entries) {
      zip.add(ArchiveFile(entry.key, entry.value.length, entry.value));
    }
    return ZipEncoder().encode(zip);
  }
}

Future<void> adopt(AppRepository repo, InstalledContent content) async {
  await repo.loadContentFile(
    content.sourceWordsPath!,
    contentVersion: content.version,
    expectedBaseVersion: content.expectedBaseVersion,
  );
  await ContentPackage.activate(content, repo.contentDir);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('snapshot identity matches Python Unicode canonical fixture', () {
    final fixture = jsonDecode(
      File('../content/scripts/tests/fixtures/content_snapshot_unicode.json')
          .readAsStringSync(),
    ) as Map<String, dynamic>;
    expect(
      ContentPackage.semanticSnapshotSha256(
        fixture['manifest'] as Map<String, dynamic>,
      ),
      fixture['snapshot_sha256'],
    );
  });

  test('v1 to v2 delta uses identical logical edition as full, without copying old media', () async {
    final temp = await Directory.systemTemp.createTemp('shici-delta-contract-');
    try {
      final base = Fixture.base(), target = Fixture.base().next(2);
      final old = await ContentPackage.install(
        base.encode(),
        '${temp.path}/delta',
      );
      final delta = await ContentPackage.install(
        target.encode(base: base),
        '${temp.path}/delta',
        currentVersion: old.version,
      );
      final full = await ContentPackage.install(
        target.encode(),
        '${temp.path}/full',
      );
      expect(delta.version, full.version);
      expect(
        delta.words.map((word) => word.toJson()).toList(),
        full.words.map((word) => word.toJson()).toList(),
      );
      final logical = 'versions/${delta.version}/audio/uk.mp3';
      expect(File('${temp.path}/delta/$logical').existsSync(), false);
      expect(
        ContentPackage.resolveMediaPath('${temp.path}/delta', logical),
        File('${temp.path}/delta/versions/${old.version}/audio/uk.mp3').path,
      );
      expect(
        File(
          ContentPackage.resolveMediaPath(
            '${temp.path}/delta',
            delta.words.first.audioUk,
          ),
        ).readAsBytesSync(),
        [3, 4],
      );
      final forms = delta.words.first.modules['forms'] as List;
      expect(
        forms.first['audio_us'],
        'versions/${delta.version}/audio/new-2.mp3',
      );
      expect(
        File(
          ContentPackage.resolveMediaPath(
            '${temp.path}/delta',
            forms.first['audio_us'],
          ),
        ).readAsBytesSync(),
        [20, 2],
      );
      final again = await ContentPackage.install(
        target.encode(base: base),
        '${temp.path}/delta',
        currentVersion: delta.version,
      );
      expect(again.version, delta.version);
      // A full carrier can reinstall the edition and restore its physical media.
      await ContentPackage.install(
        target.encode(),
        '${temp.path}/delta',
        currentVersion: delta.version,
      );
      expect(File('${temp.path}/delta/$logical').existsSync(), true);
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test(
    'delta chooses its base and imports without auditing audio bytes',
    () async {
      final temp = await Directory.systemTemp.createTemp('shici-delta-fast-');
      try {
        final base = Fixture.base(), target = Fixture.base().next(2);
        final old = await ContentPackage.install(base.encode(), temp.path);
        await expectLater(
          ContentPackage.install(
            target.encode(base: base),
            temp.path,
            currentVersion: 'missing-version',
          ),
          throwsFormatException,
        );
        expect(
          (await ContentPackage.activeEdition(temp.path))?.version,
          old.version,
        );
        final reused = File(
          '${temp.path}/versions/${old.version}/audio/uk.mp3',
        );
        reused.writeAsBytesSync([99]);
        final imported = await ContentPackage.install(
          target.encode(
            base: base,
            alterPayload: (p) => p['audio/new-2.mp3'] = [98],
          ),
          temp.path,
          currentVersion: old.version,
        );
        expect(
          File(
            ContentPackage.resolveMediaPath(
              temp.path,
              imported.words.single.audioUk,
            ),
          ).readAsBytesSync(),
          [99],
        );
        expect(
          File('${temp.path}/versions/${imported.version}/audio/new-2.mp3')
              .readAsBytesSync(),
          [98],
        );
        expect(
          (await ContentPackage.activeEdition(temp.path))?.version,
          imported.version,
        );
      } finally {
        await temp.delete(recursive: true);
      }
    },
  );

  test(
    'full package replaces damaged modern full and delta editions',
    () async {
      for (final deltaFirst in [false, true]) {
        for (final failure in ['missing', 'corrupt', 'words']) {
          final temp = await Directory.systemTemp.createTemp(
            'shici-modern-repair-',
          );
          try {
            final base = Fixture.base(), target = Fixture.base().next(2);
            final old = await ContentPackage.install(base.encode(), temp.path);
            final installed = await ContentPackage.install(
              target.encode(base: deltaFirst ? base : null),
              temp.path,
              currentVersion: old.version,
            );
            final bootstrap = File('${temp.path}/.active-version')
                .readAsBytesSync();
            final expected = installed.words
                .map((word) => word.toJson())
                .toList();
            final damaged = File(
              failure == 'words'
                  ? '${temp.path}/versions/${installed.version}/words.json'
                  : ContentPackage.resolveMediaPath(
                      temp.path,
                      installed.words.single.audioUk,
                    ),
            );
            if (failure == 'missing') {
              damaged.deleteSync();
            } else {
              damaged.writeAsBytesSync([99]);
            }

            final repaired = await ContentPackage.install(
              target.encode(),
              temp.path,
              currentVersion: installed.version,
              activate: false,
            );
            expect(repaired.version, installed.version);
            expect(
              repaired.words.map((word) => word.toJson()).toList(),
              expected,
            );
            expect(
              File('${temp.path}/.active-version').readAsBytesSync(),
              bootstrap,
            );
            for (final entry in target.files.entries) {
              expect(
                File('${temp.path}/versions/${repaired.version}/${entry.key}')
                    .readAsBytesSync(),
                entry.value,
              );
            }
            expect(
              Directory('${temp.path}/versions')
                  .listSync()
                  .any((entry) => entry.path.contains('.staging-')),
              false,
            );
          } finally {
            await temp.delete(recursive: true);
          }
        }
      }
    },
  );

  for (final deltaFirst in [false, true]) {
    for (final failure in [
      'manifest-missing',
      'manifest-json',
      'manifest-fields',
      'manifest-checksum',
      if (deltaFirst) ...[
        'sources-missing',
        'sources-json',
        'sources-path',
        'sources-array',
        'sources-missing-target',
      ],
    ]) {
      test('full repair restores $failure after ${deltaFirst ? 'delta' : 'full'} install', () async {
        final temp = await Directory.systemTemp.createTemp(
          'shici-metadata-repair-',
        );
        try {
          final base = Fixture.base(), target = Fixture.base().next(2);
          final old = await ContentPackage.install(base.encode(), temp.path);
          final installed = await ContentPackage.install(
            target.encode(base: deltaFirst ? base : null),
            temp.path,
            currentVersion: old.version,
          );
          final bootstrap = File('${temp.path}/.active-version')
              .readAsBytesSync();
          final metadata = File(
            '${temp.path}/versions/${installed.version}/${failure.startsWith('manifest') ? 'manifest.json' : ContentPackage.mediaSourcesName}',
          );
          switch (failure) {
            case 'manifest-missing':
            case 'sources-missing':
              metadata.deleteSync();
            case 'manifest-json':
            case 'sources-json':
              metadata.writeAsStringSync('{');
            case 'manifest-fields':
              metadata.writeAsStringSync('{}');
            case 'manifest-checksum':
              final manifest = jsonDecode(metadata.readAsStringSync()) as Map;
              manifest['license'] = 'damaged-license';
              metadata.writeAsStringSync(jsonEncode(manifest));
            case 'sources-path':
              metadata.writeAsStringSync(
                jsonEncode({'audio/uk.mp3': '../outside.mp3'}),
              );
            case 'sources-array':
              metadata.writeAsStringSync('[]');
            case 'sources-missing-target':
              metadata.writeAsStringSync(
                jsonEncode({'audio/uk.mp3': 'versions/missing/audio/uk.mp3'}),
              );
          }
          final repaired = await ContentPackage.install(
            target.encode(),
            temp.path,
            currentVersion: installed.version,
            activate: false,
          );
          expect(repaired.version, installed.version);
          expect(
            File('${temp.path}/.active-version').readAsBytesSync(),
            bootstrap,
          );
          for (final entry in target.files.entries) {
            expect(
              File('${temp.path}/versions/${repaired.version}/${entry.key}')
                  .readAsBytesSync(),
              entry.value,
            );
          }
          expect(
            jsonDecode(
              File('${temp.path}/versions/${repaired.version}/manifest.json')
                  .readAsStringSync(),
            )['snapshot_sha256'],
            target.manifest['snapshot_sha256'],
          );
          expect(
            File(
              '${temp.path}/versions/${repaired.version}/${ContentPackage.mediaSourcesName}',
            ).existsSync(),
            false,
          );
        } finally {
          await temp.delete(recursive: true);
        }
      });
    }
  }

  test('full repair uses the selected package when installed metadata is inconsistent', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-repair-conflict-',
    );
    try {
      final target = Fixture.base().next(2);
      final installed = await ContentPackage.install(
        target.encode(),
        temp.path,
      );
      final metadata = File(
        '${temp.path}/versions/${installed.version}/manifest.json',
      );
      final manifest =
          jsonDecode(metadata.readAsStringSync()) as Map<String, dynamic>;
      manifest['license'] = 'different-valid-content';
      manifest['snapshot_sha256'] = ContentPackage.semanticSnapshotSha256(
        manifest,
      );
      metadata.writeAsStringSync(jsonEncode(manifest));
      final repaired = await ContentPackage.install(target.encode(), temp.path);
      expect(repaired.version, installed.version);
      expect(
        jsonDecode(metadata.readAsStringSync())['snapshot_sha256'],
        target.manifest['snapshot_sha256'],
      );
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('invalid JSON cannot replace the existing edition files', () async {
    final temp = await Directory.systemTemp.createTemp('shici-repair-invalid-');
    try {
      final target = Fixture.base().next(2);
      final installed = await ContentPackage.install(
        target.encode(),
        temp.path,
      );
      final metadata = File(
        '${temp.path}/versions/${installed.version}/manifest.json',
      );
      metadata.writeAsStringSync('{');
      final bootstrap = File('${temp.path}/.active-version').readAsBytesSync();
      await expectLater(
        ContentPackage.install(
          target.encode(
            alterPayload: (payload) => payload['words.json'] = utf8.encode('{'),
          ),
          temp.path,
        ),
        throwsFormatException,
      );
      expect(metadata.readAsStringSync(), '{');
      expect(File('${temp.path}/.active-version').readAsBytesSync(), bootstrap);
      expect(
        File('${temp.path}/versions/${installed.version}/audio/uk.mp3')
            .readAsBytesSync(),
        target.files['audio/uk.mp3'],
      );
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('chain delta flattens reuse and backup restores complete canonical media', () async {
    final temp = await Directory.systemTemp.createTemp('shici-delta-backup-');
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
    );
    final restored = await AppRepository.init(
      '${temp.path}/restore-data',
      '${temp.path}/restore-content',
    );
    try {
      final base = Fixture.base(), second = Fixture.base().next(2);
      final third = second.next(3);
      final old = await ContentPackage.stage(base.encode(), repo.contentDir);
      await adopt(repo, old);
      final v2 = await ContentPackage.stage(
        second.encode(base: base),
        repo.contentDir,
        currentVersion: repo.contentVersion,
      );
      await adopt(repo, v2);
      final v3 = await ContentPackage.stage(
        third.encode(base: second),
        repo.contentDir,
        currentVersion: repo.contentVersion,
      );
      await adopt(repo, v3);
      final mapping = jsonDecode(
        File(
          '${repo.contentDir}/versions/${v3.version}/${ContentPackage.mediaSourcesName}',
        ).readAsStringSync(),
      ) as Map;
      expect(mapping['audio/uk.mp3'], 'versions/${old.version}/audio/uk.mp3');
      expect(
        mapping['audio/new-2.mp3'],
        'versions/${v2.version}/audio/new-2.mp3',
      );
      final before = repo.words.map((word) => word.toJson()).toList();
      final backup = await repo.exportBackup();
      await restored.restoreBackup(backup, confirmed: true);
      expect(restored.contentVersion, v3.version);
      expect(restored.words.map((word) => word.toJson()).toList(), before);
      final path = 'versions/${v3.version}/audio/uk.mp3';
      expect(File('${restored.contentDir}/$path').readAsBytesSync(), [3, 4]);
      expect(
        File(ContentPackage.resolveMediaPath(restored.contentDir, path))
            .readAsBytesSync(),
        [3, 4],
      );
    } finally {
      repo.close();
      restored.close();
      await temp.delete(recursive: true);
    }
  });

  test('legacy module media repair preserves immutable version bytes and backup identity', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-module-path-upgrade-',
    );
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
    );
    final restored = await AppRepository.init(
      '${temp.path}/restore-data',
      '${temp.path}/restore-content',
    );
    try {
      final fixture = Fixture.base();
      // This exercises re-import of one immutable ZIP edition, whose identity
      // includes the archive timestamps. A second encode is a new carrier.
      final carrier = fixture.encode();
      final descriptor = await ContentPackage.install(carrier, repo.contentDir);
      final raw = descriptor.words.first.toJson();
      raw['modules']['forms'][0]['audio_us'] = 'audio/us.mp3';
      raw['modules']['forms'][0]['audio_uk'] = 'audio/uk.mp3';
      await repo.loadContent([
        WordEntry.fromJson(raw),
      ], contentVersion: descriptor.version);
      final original = repo.db.select(
        'SELECT json FROM content_versions WHERE version=?',
        [descriptor.version],
      ).single['json'];
      await adopt(repo, await ContentPackage.stage(carrier, repo.contentDir));
      expect(
        repo.words.first.modules['forms'][0]['audio_us'],
        'versions/${descriptor.version}/audio/us.mp3',
      );
      expect(
        repo.db.select('SELECT json FROM content_versions WHERE version=?', [
          descriptor.version,
        ]).single['json'],
        original,
      );
      repo.createRestorePoint(reason: 'module-path-repair');
      final backup = await repo.exportBackup();
      await restored.restoreBackup(backup, confirmed: true);
      expect(restored.words.first.toJson(), repo.words.first.toJson());
    } finally {
      repo.close();
      restored.close();
      await temp.delete(recursive: true);
    }
  });

  test('delta commit rejects a baseline changed after staging or during preparation', () async {
    for (final duringPreparation in [false, true]) {
      final temp = await Directory.systemTemp.createTemp('shici-delta-race-');
      final repo = await AppRepository.init(
        '${temp.path}/data',
        '${temp.path}/content',
      );
      try {
        final base = Fixture.base(), target = Fixture.base().next(2);
        final old = await ContentPackage.stage(base.encode(), repo.contentDir);
        await adopt(repo, old);
        final delta = await ContentPackage.stage(
          target.encode(base: base),
          repo.contentDir,
          currentVersion: repo.contentVersion,
        );
        void changeBase() {
          repo.db.execute(
            "UPDATE meta SET value='changed-base' WHERE key='content_version'",
          );
        }

        if (!duringPreparation) changeBase();
        final eventsBefore = repo.allEvents().length;
        await expectLater(
          repo.loadContentFile(
            delta.sourceWordsPath!,
            contentVersion: delta.version,
            expectedBaseVersion: delta.expectedBaseVersion,
            onImportTiming: (phase, _) {
              if (duringPreparation && phase == 'worker_preparation') {
                changeBase();
              }
            },
          ),
          throwsStateError,
        );
        expect(repo.contentVersion, 'changed-base');
        expect(repo.allEvents().length, eventsBefore);
        expect(
          (await ContentPackage.activeEdition(repo.contentDir))?.version,
          old.version,
        );
      } finally {
        repo.close();
        await temp.delete(recursive: true);
      }
    }
  });
}
