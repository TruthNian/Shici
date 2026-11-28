import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/platform/file_export.dart';
import 'package:shici/platform/local_restore_snapshot.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late AppRepository repo;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-backup-contract-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'backup-contract',
    );
    await repo.loadContent([makeWord(0)], contentVersion: 'captured-v1');
    await installFixtureMedia(repo);
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/file_selector'),
          null,
        );
    repo.close();
    if (!temp.absolute.path.startsWith(Directory.systemTemp.absolute.path) ||
        !temp.path
            .split(Platform.pathSeparator)
            .last
            .startsWith('shici-backup-contract-')) {
      throw StateError('Unexpected temporary profile');
    }
    await temp.delete(recursive: true);
  });

  test('worker file retains one snapshot, hashes and restore points while callbacks continue', () async {
    repo.setSetting('new_limit', 57, shared: true);
    repo.createRestorePoint(reason: 'captured_point');
    final original = repo.allEvents().map((e) => e.toJson()).toList();
    final bytes = Uint8List.fromList(
      List.generate(256 * 1024, (i) => (i * 97 + (i >> 8)) & 255),
    );
    for (var i = 0; i < 16; i++) {
      await File('${repo.contentDir}/payload-$i.bin').writeAsBytes(bytes);
    }
    var callbacks = 0;
    final heartbeat = Timer.periodic(
      const Duration(milliseconds: 5),
      (_) => callbacks++,
    );
    final pending = repo.exportBackupFile();
    repo.setSetting('new_limit', 58, shared: true);
    await repo.loadContent([makeWord(0)], contentVersion: 'later-v2');
    repo.createRestorePoint(reason: 'late_point');
    final backup = await pending;
    heartbeat.cancel();
    try {
      expect(callbacks, greaterThan(0));
      final data = await backup.file.readAsBytes();
      final zip = ZipDecoder().decodeBytes(data, verify: true);
      Map<String, dynamic> entry(String name) =>
          jsonDecode(utf8.decode(zip.findFile(name)!.content))
              as Map<String, dynamic>;
      final state = entry('state.json');
      final manifest = entry('manifest.json');
      expect(state['content_version'], 'captured-v1');
      expect(manifest['content_version'], state['content_version']);
      expect(manifest['event_count'], original.length);
      expect(state['events'], original);
      expect(state['shared_settings']['new_limit'], 57);
      expect(zip.findFile('content/later-v2/words.json'), isNull);
      final points = jsonDecode(
        utf8.decode(zip.findFile('restore-points.json')!.content),
      ) as List;
      expect(points.map((e) => e['reason']), ['captured_point']);
      for (final e in (manifest['files'] as Map).entries) {
        expect(
          sha256.convert(zip.findFile(e.key as String)!.content).toString(),
          e.value,
        );
      }
      expect(repo.previewBackup(data).events, original.length);
      final target = await AppRepository.init(
        '${temp.path}/restored',
        '${temp.path}/restored-media',
        deviceId: 'restore-target',
      );
      try {
        await target.restoreBackup(data, confirmed: true);
        expect(target.contentVersion, 'captured-v1');
        expect(
          target.restorePoints().any((p) => p.reason == 'captured_point'),
          isTrue,
        );
        for (final event in original) {
          expect(
            target.allEvents().any(
              (e) => jsonEncode(e.toJson()) == jsonEncode(event),
            ),
            isTrue,
          );
        }
      } finally {
        target.close();
      }
    } finally {
      await backup.dispose();
    }
    expect(await backup.file.parent.exists(), isFalse);
  });

  test('file save streams atomically and cancel or failure releases the owned export', () async {
    final backup = await repo.exportBackupFile();
    final sourceHash = sha256
        .convert(await backup.file.readAsBytes())
        .toString();
    final saved = File('${temp.path}/saved.zip');
    await saved.writeAsBytes([9, 8, 7]);
    await FileExport.writeFileAtomically(saved.path, backup.file);
    expect(sha256.convert(await saved.readAsBytes()).toString(), sourceHash);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/file_selector'),
          (_) async => null,
        );
    try {
      expect(
        await FileExport.saveFile(backup.file, 'backup.zip', 'application/zip'),
        isFalse,
      );
    } finally {
      await backup.dispose();
    }
    expect(await backup.file.parent.exists(), isFalse);
    final failing = await repo.exportBackupFile();
    final blocked = await Directory('${temp.path}/blocked.zip').create();
    try {
      await expectLater(
        FileExport.writeFileAtomically(blocked.path, failing.file),
        throwsA(isA<FileSystemException>()),
      );
      expect(sha256.convert(await saved.readAsBytes()).toString(), sourceHash);
      expect(
        (await temp.list().toList()).any(
          (e) => e.path.contains('.shici-export-'),
        ),
        isFalse,
      );
    } finally {
      await failing.dispose();
    }
    expect(await failing.file.parent.exists(), isFalse);
  });

  test(
    'worker validation error completes without changing the caller profile',
    () async {
      final original = repo.allEvents().map((e) => e.encode()).toList();
      await File('${repo.contentDir}/${repo.words.single.audioUs}').delete();
      await expectLater(repo.exportBackupFile(), throwsA(isA<StateError>()));
      expect(repo.allEvents().map((e) => e.encode()).toList(), original);
      expect(repo.contentVersion, 'captured-v1');
    },
  );

  test(
    'export rejects a concurrent worker and releases its guard after failure',
    () async {
      final first = repo.exportBackupFile();
      await expectLater(
        repo.exportBackupFile(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('正在导出'),
          ),
        ),
      );
      final completed = await first;
      await completed.dispose();
      final path = File('${repo.contentDir}/${repo.words.single.audioUs}');
      final original = await path.readAsBytes();
      await path.delete();
      await expectLater(repo.exportBackupFile(), throwsStateError);
      await path.writeAsBytes(original);
      final retry = await repo.exportBackupFile();
      await retry.dispose();
    },
  );

  test('chunked export retains a multibyte event and large restore snapshot exactly', () async {
    repo.registerLookup('w0');
    final event = repo.allEvents().single.toJson();
    final payload = event['payload'] as Map<String, dynamic>;
    const marker = 'streaming-boundary-marker';
    payload['future_payload'] = marker;
    final encoded = jsonEncode(event);
    final prefixBytes = utf8
        .encode(encoded.substring(0, encoded.indexOf(marker)))
        .length;
    payload['future_payload'] =
        '${'a' * (4 * 1024 * 1024 - prefixBytes - 1)}汉字🙂${'尾' * 4096}';
    final originalEvent = jsonEncode(event);
    expect(utf8.encode(originalEvent)[4 * 1024 * 1024 - 1], 0xe6);
    repo.db.execute('UPDATE events SET json=? WHERE event_id=?', [
      originalEvent,
      event['event_id'],
    ]);
    repo.createRestorePoint(reason: 'large-utf8-snapshot');
    final originalSnapshot = LocalRestoreSnapshot.expand(
      repo.db,
      jsonMap(
        jsonDecode(
          repo.db
                  .select('SELECT snapshot FROM restore_points')
                  .single['snapshot']
              as String,
        ),
      ),
    )..remove(LocalRestoreSnapshot.captureKey);
    final backup = await repo.exportBackupFile();
    try {
      final zip = ZipDecoder().decodeBytes(
        await backup.file.readAsBytes(),
        verify: true,
      );
      final state =
          jsonDecode(utf8.decode(zip.findFile('state.json')!.content)) as Map;
      expect((state['events'] as List).first, event);
      final points = jsonDecode(
        utf8.decode(zip.findFile('restore-points.json')!.content),
      ) as List;
      expect(points.single['snapshot'], originalSnapshot);
      final manifest = jsonDecode(
        utf8.decode(zip.findFile('manifest.json')!.content),
      ) as Map;
      for (final entry in (manifest['files'] as Map).entries) {
        expect(
          sha256.convert(zip.findFile(entry.key as String)!.content).toString(),
          entry.value,
        );
      }
    } finally {
      await backup.dispose();
    }
  });

  test(
    'an unreferenced historical version does not require its unused media',
    () async {
      repo.db.execute('INSERT INTO content_versions VALUES(?,?,?)', [
        'unreferenced-old',
        jsonEncode([makeWord(1).toJson()]),
        DateTime.utc(2020).toIso8601String(),
      ]);
      final backup = await repo.exportBackupFile();
      try {
        final zip = ZipDecoder().decodeBytes(
          await backup.file.readAsBytes(),
          verify: true,
        );
        expect(zip.findFile('content/unreferenced-old/words.json'), isNotNull);
      } finally {
        await backup.dispose();
      }
    },
  );

  for (final reference in [
    'inline_sessions',
    'session_event_ids',
    'session_ids',
  ]) {
    test('frozen $reference requires only its selected historical words media', () async {
      Map<String, dynamic> historicalWord(int id) {
        final word = makeWord(id).toJson();
        word['audio_us'] = 'versions/frozen-old/audio/us$id.mp3';
        word['audio_uk'] = 'versions/frozen-old/audio/uk$id.mp3';
        for (final raw in word['senses'] as List) {
          final sense = raw as Map<String, dynamic>;
          sense['pronunciation'] = {
            'audio_us': 'versions/frozen-old/audio/sense$id.mp3',
          };
          for (final question in sense['questions'] as List) {
            question['audio'] = 'versions/frozen-old/audio/listen$id.mp3';
          }
        }
        return word;
      }

      final selected = historicalWord(0);
      // The other old word is intentionally absent from disk: an unrelated
      // historical word must not prevent a complete, restorable export.
      repo.db.execute('INSERT INTO content_versions VALUES(?,?,?)', [
        'frozen-old',
        jsonEncode([selected, historicalWord(1)]),
        DateTime.utc(2020).toIso8601String(),
      ]);
      final paths = [
        'versions/frozen-old/audio/us0.mp3',
        'versions/frozen-old/audio/uk0.mp3',
        'versions/frozen-old/audio/sense0.mp3',
        'versions/frozen-old/audio/listen0.mp3',
      ];
      for (final path in paths) {
        final file = File('${repo.contentDir}/$path');
        await file.parent.create(recursive: true);
        await file.writeAsBytes([1]);
      }
      final session = StudySession(
        id: 'frozen-group',
        generationId: repo.generationId,
        learningDay: repo.learningDay,
        senseIds: ['s0'],
        lessonSenseIds: ['s0'],
        questions: [],
        contentVersion: 'frozen-old',
      ).toJson();
      final point = repo.createRestorePoint(reason: 'legacy-frozen-group');
      final row = repo.db.select(
        'SELECT snapshot FROM restore_points WHERE id=?',
        [point.id],
      ).single;
      final snapshot = LocalRestoreSnapshot.expand(
        repo.db,
        jsonMap(jsonDecode(row['snapshot'] as String)),
      )..remove(LocalRestoreSnapshot.captureKey);
      final event = LearningEvent(
        eventId: 'frozen-head',
        deviceId: 'legacy-group-device',
        deviceSeq: 2,
        generationId: repo.generationId,
        type: 'session_saved',
        utc: DateTime.utc(2020, 1, 2),
        learningDay: repo.learningDay,
        payload: {'session': session},
      ).toJson();
      if (reference == 'inline_sessions') {
        snapshot[reference] = [session];
      } else {
        snapshot[reference] = [
          reference == 'session_ids' ? session['id'] : event['event_id'],
        ];
        (snapshot['events'] as List).add(event);
        if (reference == 'session_ids') {
          // An earlier head references the absent second word. Restore elects
          // the newer head; validation must not accidentally require its media.
          (snapshot['events'] as List).add({
            ...event,
            'event_id': 'stale-frozen-head',
            'device_seq': 1,
            'occurred_at': DateTime.utc(2020).toIso8601String(),
            'payload': {
              'session': {
                ...session,
                'sense_ids': ['s1'],
              },
            },
          });
        }
      }
      repo.db.execute('UPDATE restore_points SET snapshot=? WHERE id=?', [
        jsonEncode(snapshot),
        point.id,
      ]);
      for (final missing in [paths.first, paths[2], paths.last]) {
        final file = File('${repo.contentDir}/$missing');
        await file.delete();
        await expectLater(
          repo.exportBackupFile(),
          throwsStateError,
          reason: 'A frozen group must retain $missing',
        );
        await file.writeAsBytes([1]);
      }
      final backup = await repo.exportBackupFile();
      final target = await AppRepository.init(
        '${temp.path}/frozen-restored',
        '${temp.path}/frozen-restored-media',
      );
      try {
        await target.restoreBackup(
          await backup.file.readAsBytes(),
          confirmed: true,
        );
        expect(target.restorePoints().any((p) => p.id == point.id), isTrue);
      } finally {
        target.close();
        await backup.dispose();
      }
    });
  }
}
