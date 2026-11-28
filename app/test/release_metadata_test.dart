import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/platform/release_metadata.dart';
import 'package:shici/platform/content_package.dart';

import 'content_delta_import_test.dart' show Fixture;

class _CountingBundle extends CachingAssetBundle {
  final Map<String, List<int>> assets;
  int contentLoads = 0;

  _CountingBundle(this.assets);

  @override
  Future<ByteData> load(String key) async {
    if (key == 'assets/content-package.zip') contentLoads++;
    final bytes = assets[key];
    if (bytes == null) throw StateError('Missing asset: $key');
    return ByteData.sublistView(Uint8List.fromList(bytes));
  }
}

void main() {
  test(
    'a missing bundle marker cannot downgrade a newer or custom library',
    () async {
      final directory = await Directory.systemTemp.createTemp('shici-seed-');
      addTearDown(() => directory.delete(recursive: true));
      final bytes = [9, 8, 7];
      final digest = sha256.convert(bytes).toString();
      final release = AppReleaseMetadata.parse(
        jsonEncode({
          'app_version': '1.0.33',
          'bundled_content_sha256': digest,
          'bundled_content_version': '39-${digest.substring(0, 16)}',
        }),
      );
      final bundle = _CountingBundle({}); // There is deliberately no ZIP asset.
      final marker = File('${directory.path}/missing-marker');
      for (final version in [
        '43-1a71d88bf8affe64',
        '39-0123456789abcdef',
        'custom',
      ]) {
        expect(
          await release.loadContentForProfile(
            bundle,
            marker,
            currentVersion: version,
            hasContent: true,
          ),
          isNull,
        );
      }
      expect(bundle.contentLoads, 0);
      expect(await marker.exists(), isFalse);
    },
  );

  test(
    'an old marker cannot block an empty profile or a proven newer bundle',
    () async {
      final directory = await Directory.systemTemp.createTemp('shici-seed-');
      addTearDown(() => directory.delete(recursive: true));
      final bytes = [9, 8, 7];
      final digest = sha256.convert(bytes).toString();
      final release = AppReleaseMetadata.parse(
        jsonEncode({
          'app_version': '1.0.33',
          'bundled_content_sha256': digest,
          'bundled_content_version': '43-${digest.substring(0, 16)}',
        }),
      );
      final bundle = _CountingBundle({'assets/content-package.zip': bytes});
      final marker = File('${directory.path}/marker');
      await marker.writeAsString(digest);
      expect(
        await release.loadContentForProfile(
          bundle,
          marker,
          currentVersion: '39-0123456789abcdef',
          hasContent: true,
        ),
        bytes,
      );
      expect(
        await release.loadContentForProfile(
          bundle,
          marker,
          currentVersion: '0',
          hasContent: false,
        ),
        bytes,
      );
      expect(bundle.contentLoads, 2);
      expect(
        () => AppReleaseMetadata.parse(
          jsonEncode({
            'app_version': '1.0.33',
            'bundled_content_sha256': digest,
            'bundled_content_version': '43-invalid',
          }),
        ),
        throwsFormatException,
      );
    },
  );

  test('V2 snapshot identity differs from ZIP hash and reopens without loading its carrier', () async {
    final directory = await Directory.systemTemp.createTemp(
      'shici-release-v2-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final fixture = Fixture.base().next(54);
    final bytes = fixture.encode();
    final transportHash = sha256.convert(bytes).toString();
    final semanticHash = ContentPackage.semanticSnapshotSha256(
      fixture.manifest,
    );
    expect(transportHash, isNot(semanticHash));
    final edition = '54-${semanticHash.substring(0, 16)}';
    final release = AppReleaseMetadata.parse(
      jsonEncode({
        'app_version': '1.0.51',
        'bundled_content_sha256': transportHash,
        'bundled_content_version': edition,
      }),
    );
    final bundle = _CountingBundle({'assets/content-package.zip': bytes});
    final marker = File('${directory.path}/marker');
    final content = await release.loadContentForProfile(
      bundle,
      marker,
      currentVersion: '0',
      hasContent: false,
    );
    final installed = await ContentPackage.stage(
      content!,
      '${directory.path}/content',
    );
    expect(installed.version, edition);
    expect(release.matchesInstalledVersion(installed.version), isTrue);
    expect(
      release.matchesInstalledVersion('54-${transportHash.substring(0, 16)}'),
      isFalse,
    );
    expect(
      await release.loadContentForProfile(
        bundle,
        marker,
        currentVersion: edition,
        hasContent: true,
      ),
      isNull,
    );
    expect(bundle.contentLoads, 1);
    bundle.assets['assets/content-package.zip'] = [1, 2, 3];
    await expectLater(
      release.loadContentForProfile(
        bundle,
        marker,
        currentVersion: '53-0123456789abcdef',
        hasContent: true,
      ),
      throwsStateError,
    );
  });

  test(
    'cached content skips ZIP reads; updates verify bytes before install',
    () async {
      final directory = await Directory.systemTemp.createTemp('shici-release-');
      addTearDown(() => directory.delete(recursive: true));
      final marker = File('${directory.path}/bundled-content.sha256');
      final bytes = [1, 2, 3, 4];
      final digest = sha256.convert(bytes).toString();
      final metadata = utf8.encode(
        jsonEncode({
          'app_version': '1.0.20+27',
          'bundled_content_sha256': digest,
        }),
      );
      final bundle = _CountingBundle({'assets/release.json': metadata});
      final release = await AppReleaseMetadata.load(bundle);
      expect(release.appVersion, '1.0.20+27');

      // No ZIP asset is even available on the current-version path.
      await marker.writeAsString(digest);
      expect(await release.loadChangedContent(bundle, marker), isNull);
      expect(bundle.contentLoads, 0);

      final oldDigest = sha256.convert([0]).toString();
      await marker.writeAsString(oldDigest);
      bundle.assets['assets/content-package.zip'] = bytes;
      expect(await release.loadChangedContent(bundle, marker), bytes);
      expect(bundle.contentLoads, 1);
      expect(await marker.readAsString(), oldDigest);

      // Mismatched bytes cannot be installed or marked as the current bundle.
      bundle.assets['assets/content-package.zip'] = [5, 6];
      await expectLater(
        release.loadChangedContent(bundle, marker),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('内置词库与应用版本信息不一致'),
          ),
        ),
      );
      expect(await marker.readAsString(), oldDigest);

      expect(() => AppReleaseMetadata.parse('{'), throwsFormatException);
      expect(
        () => AppReleaseMetadata.parse('{"app_version":"1.0.20"}'),
        throwsFormatException,
      );
      await expectLater(
        AppReleaseMetadata.load(_CountingBundle({})),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('无法读取应用版本信息'),
          ),
        ),
      );
    },
  );
}
