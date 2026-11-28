import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/platform/backup_archive.dart';

void main() {
  test(
    'backup preview releases its operation when the selected file disappeared',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'shici-audit55-cleanup-',
      );
      try {
        await IOOverrides.runZoned(() async {
          final source = File('${temp.path}/selected.zip');
          await source.writeAsBytes([1, 2, 3]);
          final path = source.path;
          await source.delete();

          await expectLater(
            BackupArchive.prepare(path),
            throwsA(isA<FileSystemException>()),
          );
          expect(
            await temp.list().toList(),
            isEmpty,
            reason:
                'Opening the selected file must remain inside owned cleanup',
          );
        }, getSystemTempDirectory: () => temp);
      } finally {
        await temp.delete(recursive: true);
      }
    },
  );

  test(
    'backup preview also releases its operation after ZIP validation fails',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'shici-audit55-cleanup-',
      );
      try {
        await IOOverrides.runZoned(() async {
          final source = File('${temp.path}/selected.zip');
          await source.writeAsBytes([1, 2, 3]);
          await expectLater(
            BackupArchive.prepare(source.path),
            throwsA(anything),
          );
          expect(
            (await temp.list().toList()).map(
              (entry) => entry.path.replaceAll('\\', '/'),
            ),
            [source.path.replaceAll('\\', '/')],
          );
        }, getSystemTempDirectory: () => temp);
      } finally {
        await temp.delete(recursive: true);
      }
    },
  );
}
