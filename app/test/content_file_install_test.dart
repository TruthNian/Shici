import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/platform/content_package.dart';

import 'sync_platform_test.dart' show contentZip;

void main() {
  test(
    'file-backed and memory import activate the same edition without a mirror',
    () async {
      final temp = await Directory.systemTemp.createTemp('shici-file-content-');
      try {
        final zip = File('${temp.path}/content input.zip');
        final bytes = contentZip(lookup: true);
        await zip.writeAsBytes(bytes);
        final memory = await ContentPackage.install(
          bytes,
          '${temp.path}/memory',
        );
        final fromFile = await ContentPackage.installFile(
          zip.path,
          '${temp.path}/from-file',
          activate: false,
        );
        expect(fromFile.version, memory.version);
        expect(
          jsonEncode(fromFile.words.map((word) => word.toJson()).toList()),
          jsonEncode(memory.words.map((word) => word.toJson()).toList()),
        );
        expect(await File('${temp.path}/from-file/words.json').exists(), false);
        expect(
          await ContentPackage.activeEdition('${temp.path}/from-file'),
          isNull,
        );
        await ContentPackage.activate(fromFile, '${temp.path}/from-file');
        expect(
          (await ContentPackage.activeEdition('${temp.path}/from-file'))
              ?.version,
          (await ContentPackage.activeEdition('${temp.path}/memory'))?.version,
        );
        expect(
          await zip.readAsBytes(),
          bytes,
          reason: 'The selected source file is never changed',
        );
      } finally {
        await temp.delete(recursive: true);
      }
    },
  );
}
