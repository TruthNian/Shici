import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:shici/data/content_index.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/platform/content_package.dart';

import 'sync_platform_test.dart' show contentZip;

void main() {
  test(
    'staged file uses small descriptor and adopts exactly the verified model',
    () async {
      final temp = await Directory.systemTemp.createTemp('shici-staged-file-');
      final repo = await AppRepository.init(
        '${temp.path}/data',
        '${temp.path}/content',
      );
      try {
        final source = File('${temp.path}/input.zip');
        final bytes = contentZip(lookup: true);
        await source.writeAsBytes(bytes);
        final descriptor = await ContentPackage.stageFile(
          source.path,
          repo.contentDir,
        );
        expect(descriptor.words, isEmpty);
        expect(descriptor.sourceWordsPath, isNotNull);
        final operation = repo.loadContentFile(
          descriptor.sourceWordsPath!,
          contentVersion: descriptor.version,
          senseMigrations: descriptor.senseMigrations,
          retiredSenseIds: descriptor.retiredSenseIds,
          retiredWordIds: descriptor.retiredWordIds,
        );
        repo.setSetting('theme', 'dark');
        await operation;
        final reference = await ContentPackage.install(
          bytes,
          '${temp.path}/reference',
        );
        expect(repo.contentVersion, reference.version);
        expect(repo.words.first, isA<IndexedWordEntry>());
        expect(
          jsonEncode(repo.words.map((word) => word.toJson()).toList()),
          jsonEncode(reference.words.map((word) => word.toJson()).toList()),
        );
        expect(
          repo.localSettings['theme'],
          'dark',
          reason:
              'A concurrent local setting forces re-prepare and is retained',
        );
        await ContentPackage.activate(descriptor, repo.contentDir);
        expect(
          (await ContentPackage.activeEdition(repo.contentDir))?.version,
          reference.version,
        );
        expect(await File('${repo.contentDir}/words.json').exists(), isFalse);
        final recovered = await AppRepository.init(
          '${temp.path}/new-database',
          repo.contentDir,
        );
        try {
          expect(recovered.contentVersion, reference.version);
          expect(
            recovered.words.map((word) => word.toJson()).toList(),
            reference.words.map((word) => word.toJson()).toList(),
          );
        } finally {
          recovered.close();
        }
        expect(await source.readAsBytes(), bytes);
      } finally {
        repo.close();
        await temp.delete(recursive: true);
      }
    },
  );
  test('close after worker commit keeps content and releases the gate without main activation', () async {
    final temp = await Directory.systemTemp.createTemp('shici-staged-close-');
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
    );
    var closed = false;
    try {
      final source = File('${temp.path}/input.zip');
      await source.writeAsBytes(contentZip(lookup: true));
      final descriptor = await ContentPackage.stageFile(
        source.path,
        repo.contentDir,
      );
      final gates = <bool>[];
      repo.onWriteWindowChanged = gates.add;
      await repo.loadContentFile(
        descriptor.sourceWordsPath!,
        contentVersion: descriptor.version,
        onImportTiming: (phase, _) {
          if (phase == 'guarded_native_commit') {
            repo.close();
            closed = true;
          }
        },
      );
      expect(closed, isTrue);
      expect(repo.isWriting, isFalse);
      expect(gates, [true, false]);
      final check = sqlite3.open(
        '${temp.path}/data/shici.sqlite',
        mode: OpenMode.readOnly,
      );
      try {
        expect(
          check
              .select("SELECT value FROM meta WHERE key='content_version'")
              .single['value'],
          descriptor.version,
        );
        expect(
          check
              .select('SELECT count(*) AS n FROM content_index_words')
              .single['n'],
          greaterThan(0),
        );
      } finally {
        check.close();
      }
    } finally {
      if (!closed) repo.close();
      await temp.delete(recursive: true);
    }
  });
}
