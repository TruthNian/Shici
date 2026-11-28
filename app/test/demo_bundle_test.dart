import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/platform/content_package.dart';
import 'package:shici/platform/release_metadata.dart';

void main() {
  test('the bundled demo starts an offline study group with audio', () async {
    final sandbox = await Directory.systemTemp.createTemp('shici-demo-');
    addTearDown(() => sandbox.delete(recursive: true));
    final root = '${sandbox.path}/content';
    final release = AppReleaseMetadata.parse(
      await File('assets/release.json').readAsString(),
    );
    final installed = await ContentPackage.install(
      await File('assets/content-package.zip').readAsBytes(),
      root,
    );
    expect(release.matchesInstalledVersion(installed.version), isTrue);
    expect(installed.words.length, 6);
    final senses = installed.words.expand((word) => word.senses).toList();
    expect(senses.every((sense) => sense.hasAllDimensions), isTrue);
    expect(senses.expand((sense) => sense.questions).length, 36);
    for (final word in installed.words) {
      expect(File('$root/${word.audioUs}').existsSync(), isTrue);
      expect(word.audioUk, isEmpty);
    }

    final repo = await AppRepository.init('${sandbox.path}/data', root);
    try {
      expect(repo.words.length, 6);
      final session = repo.createSession(mode: 'new');
      expect(session, isNotNull);
      expect(session!.questions, isNotEmpty);
    } finally {
      repo.close();
    }
  });
}
