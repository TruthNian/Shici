import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/platform/content_package.dart';
import 'package:sqlite3/sqlite3.dart';

import 'sync_platform_test.dart' show contentZip;

void main() {
  test('closing before native content adoption starts cancels its disk update', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-content-close-before-',
    );
    final repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
    );
    var closed = false;
    try {
      final before = repo.db
          .select("SELECT value FROM meta WHERE key='content_version'")
          .map((row) => row['value'])
          .toList();
      final installed = await ContentPackage.stage(
        contentZip(lookup: true),
        repo.contentDir,
      );
      // The barrier announces itself before its zero-duration yield and before
      // the worker opens a transaction. A desktop close can arrive here.
      repo.onWriteWindowChanged = (writing) {
        if (writing && !closed) {
          repo.close();
          closed = true;
        }
      };
      Object? failure;
      try {
        await repo.loadContentFile(
          installed.sourceWordsPath!,
          contentVersion: installed.version,
        );
      } catch (error) {
        failure = error;
      }
      expect(closed, isTrue);
      expect(repo.isWriting, isFalse);
      final check = sqlite3.open(
        '${temp.path}/db/shici.sqlite',
        mode: OpenMode.readOnly,
      );
      try {
        expect(
          check
              .select("SELECT value FROM meta WHERE key='content_version'")
              .map((row) => row['value'])
              .toList(),
          before,
          reason:
              'A close before native adoption must not start a later commit.',
        );
      } finally {
        check.close();
      }
      expect(failure, isA<StateError>());
    } finally {
      if (!closed) repo.close();
      await temp.delete(recursive: true);
    }
  });
}
