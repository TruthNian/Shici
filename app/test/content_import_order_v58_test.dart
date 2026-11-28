import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/platform/content_package.dart';

import 'sync_platform_test.dart' show contentZip;

List<int> _manyWords(int count) {
  final source = ZipDecoder().decodeBytes(contentZip());
  final template = (jsonDecode(
    utf8.decode(source.findFile('words.json')!.content),
  ) as List).single;
  final words = <Map<String, dynamic>>[];
  for (var i = 0; i < count; i++) {
    final word = jsonDecode(jsonEncode(template)) as Map<String, dynamic>;
    if (i > 0) {
      word['id'] = 'bulk-$i';
      word['lemma'] = 'bulk$i';
      for (final sense in word['senses'] as List) {
        sense['id'] = '${sense['id']}-$i';
        for (final question in sense['questions'] as List) {
          question['id'] = '${question['id']}-$i';
        }
      }
    }
    words.add(word);
  }
  final bytes = utf8.encode(jsonEncode(words));
  final manifest = jsonDecode(
    utf8.decode(source.findFile('manifest.json')!.content),
  ) as Map<String, dynamic>;
  manifest['word_count'] = count;
  (manifest['files'] as Map)['words.json'] = sha256.convert(bytes).toString();
  final output = Archive();
  for (final file in source.files) {
    final data = file.name == 'words.json'
        ? bytes
        : file.name == 'manifest.json'
        ? utf8.encode(jsonEncode(manifest))
        : file.content;
    output.add(ArchiveFile(file.name, data.length, data));
  }
  return ZipEncoder().encode(output);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late AppRepository repo;
  late AppController app;
  var closed = false;
  final pendingImports = <Future<void>>[];
  Future<void> trackImport(Future<void> operation) {
    // A test timeout does not cancel native/isolate work. Keep its settled
    // future so cleanup cannot remove files while an import still owns them.
    pendingImports.add(
      operation.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    return operation;
  }

  setUp(() async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final channel in [
      'xyz.luan/audioplayers.global',
      'xyz.luan/audioplayers.global/events',
      'xyz.luan/audioplayers',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(channel), (call) async {
        if (call.method == 'create') {
          final id = (call.arguments as Map)['playerId'];
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$id'),
            (_) async => null,
          );
        }
        return null;
      });
    }
    temp = await Directory.systemTemp.createTemp('shici-concurrent-content-');
    repo = await AppRepository.init('${temp.path}/db', '${temp.path}/content');
    app = AppController.forTesting(repo);
    closed = false;
    pendingImports.clear();
  });

  tearDown(() async {
    if (!closed) {
      app.dispose();
      closed = true;
    }
    await Future.wait(pendingImports).timeout(const Duration(seconds: 30));
    await repo.prepareLearningView();
    await temp.delete(recursive: true);
  });

  test(
    'concurrent controller imports retain the most recently requested edition',
    () async {
      final first = _manyWords(600);
      final second = contentZip(version: 2);
      final source = File('${temp.path}/second.zip');
      await source.writeAsBytes(second);
      final expected =
          '2-${sha256.convert(second).toString().substring(0, 16)}';
      final completed = <String>[];
      await Future.wait([
        trackImport(app.importContent(first))
            .then((_) => completed.add('first')),
        trackImport(app.importContentFile(source.path))
            .then((_) => completed.add('second')),
      ]);
      expect(completed, ['first', 'second']);
      expect(repo.contentVersion, expected);
      expect(
        (await ContentPackage.activeEdition(repo.contentDir))?.version,
        expected,
      );
    },
  );

  test('a failed import does not poison the next queued file import', () async {
    final bytes = contentZip(version: 2);
    final source = File('${temp.path}/valid.zip');
    await source.writeAsBytes(bytes);
    final rejected = expectLater(
      trackImport(app.importContent([1, 2, 3])),
      throwsA(isA<FormatException>()),
    );
    final accepted = trackImport(app.importContentFile(source.path));
    await Future.wait([rejected, accepted]);
    expect(
      repo.contentVersion,
      '2-${sha256.convert(bytes).toString().substring(0, 16)}',
    );
  });

  test(
    'closing cancels the queued import before staging its carrier',
    () async {
      final bytes = contentZip(version: 2);
      final source = File('${temp.path}/queued.zip');
      await source.writeAsBytes(bytes);
      final queuedVersion =
          '2-${sha256.convert(bytes).toString().substring(0, 16)}';
      final contentDir = repo.contentDir;
      repo.onWriteWindowChanged = (writing) {
        if (writing && !closed) {
          app.dispose();
          closed = true;
        }
      };
      final first = expectLater(
        trackImport(app.importContent(contentZip())),
        throwsA(isA<StateError>()),
      );
      final queued = expectLater(
        trackImport(app.importContentFile(source.path)),
        throwsA(isA<StateError>()),
      );
      await Future.wait([first, queued]);
      expect(closed, isTrue);
      expect(repo.isWriting, isFalse);
      expect(
        await Directory('$contentDir/versions/$queuedVersion').exists(),
        isFalse,
      );
      expect(await ContentPackage.activeEdition(contentDir), isNull);
    },
  );
}
