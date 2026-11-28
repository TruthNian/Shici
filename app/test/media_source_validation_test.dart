import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/platform/content_package.dart';

void writeSources(String root, String version, Map<String, Object?> sources) {
  final file = File(
    '$root/versions/$version/${ContentPackage.mediaSourcesName}',
  );
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(jsonEncode(sources));
}

void main() {
  late Directory temp;
  const clip = 'audio/clip.mp3';
  const logical = 'versions/delta/$clip';
  const physical = 'versions/base/$clip';

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-media-map-');
  });
  tearDown(() async {
    await temp.delete(recursive: true);
  });

  test(
    'a valid lookup ignores unrelated corrupt entries but export rejects them',
    () {
      const corrupt = 'audio/corrupt.mp3';
      const missing = 'versions/delta/audio/missing.mp3';
      writeSources(temp.path, 'delta', {clip: physical, corrupt: null});
      expect(
        ContentPackage.resolveMediaPath(temp.path, logical),
        File('${temp.path}/$physical').path,
      );
      expect(
        ContentPackage.resolveMediaPath(temp.path, missing),
        File('${temp.path}/$missing').path,
      );
      expect(
        () => ContentPackage.resolveMediaPath(
          temp.path,
          'versions/delta/$corrupt',
        ),
        throwsFormatException,
      );
      expect(
        () => ContentPackage.reusedMediaPaths(temp.path, 'delta'),
        throwsFormatException,
      );
    },
  );

  test('invalid source names and values are rejected when used', () {
    final values = [
      42,
      '..',
      '/versions/base/$clip',
      'versions/base/../$clip',
      r'versions\base\audio\clip.mp3',
      'versions/base/clip.mp3',
      'audio/base/$clip',
      'versions/base/aux/clip.mp3',
    ];
    for (final (index, value) in values.indexed) {
      final version = 'invalid-$index';
      writeSources(temp.path, version, {clip: value});
      expect(
        () => ContentPackage.resolveMediaPath(
          temp.path,
          'versions/$version/$clip',
        ),
        throwsFormatException,
        reason: '$value cannot identify an installed source clip.',
      );
    }
    writeSources(temp.path, 'delta', {'../outside.mp3': physical});
    expect(
      () => ContentPackage.resolveMediaPath(
        temp.path,
        'versions/delta/../outside.mp3',
      ),
      throwsFormatException,
    );
    expect(
      () => ContentPackage.reusedMediaPaths(temp.path, 'delta'),
      throwsFormatException,
    );
  });

  test(
    'a mapped clip returns its direct target without following another map',
    () {
      const intermediate = 'versions/intermediate/$clip';
      writeSources(temp.path, 'delta', {clip: intermediate});
      writeSources(temp.path, 'intermediate', {clip: physical});
      expect(ContentPackage.reusedMediaPaths(temp.path, 'delta'), {logical});
      expect(
        ContentPackage.resolveMediaPath(temp.path, intermediate),
        File('${temp.path}/$physical').path,
      );
      expect(
        ContentPackage.resolveMediaPath(temp.path, logical),
        File('${temp.path}/$intermediate').path,
      );
    },
  );

  test('a direct file wins and a map stays scoped to its own root', () {
    final root = '${temp.path}/first-root';
    final otherRoot = '${temp.path}/second-root';
    const otherPhysical = 'versions/other/$clip';
    const directName = 'audio/direct.mp3';
    const directPath = 'versions/delta/$directName';
    writeSources(root, 'delta', {clip: physical, directName: null});
    writeSources(otherRoot, 'delta', {clip: otherPhysical});
    expect(
      ContentPackage.resolveMediaPath(root, logical),
      File('$root/$physical').path,
    );
    expect(
      ContentPackage.resolveMediaPath(otherRoot, logical),
      File('$otherRoot/$otherPhysical').path,
    );
    final direct = File('$root/$directPath')..createSync(recursive: true);
    expect(ContentPackage.resolveMediaPath(root, directPath), direct.path);
    expect(
      ContentPackage.resolveMediaPath(otherRoot, logical),
      File('$otherRoot/$otherPhysical').path,
    );
  });
}
