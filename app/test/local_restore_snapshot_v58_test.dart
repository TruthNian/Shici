import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/platform/local_restore_snapshot.dart';

import 'domain_repository_test.dart'
    show blindFixtureStartingWith, installFixtureMedia, makeWord;

Map<String, dynamic> _rawSnapshot(AppRepository repo, String pointId) =>
    jsonMap(
      jsonDecode(
        repo.db.select('SELECT snapshot FROM restore_points WHERE id=?', [
              pointId,
            ]).single['snapshot']
            as String,
      ),
    );

List<String> _eventRows(AppRepository repo) => repo.db
    .select('SELECT json FROM events ORDER BY occurred_at,event_id')
    .map((row) => row['json'] as String)
    .toList();

String _digest(Object? value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

LearningEvent _note(
  AppRepository repo,
  String id,
  int sequence, {
  String note = 'retained original',
}) => LearningEvent(
  eventId: id,
  deviceId: 'old-peer',
  deviceSeq: sequence,
  generationId: repo.generationId,
  type: 'archive_note',
  utc: DateTime.utc(2026, 10, 1),
  learningDay: repo.learningDay,
  payload: {'note': note},
);

Future<File> _externalReferenceBackup(
  File input,
  String output,
  Map<String, dynamic> capture, {
  required bool pointSnapshot,
}) async {
  final original = ZipDecoder().decodeBytes(await input.readAsBytes());
  final entries = <String, List<int>>{
    for (final file in original.files.where((file) => file.isFile))
      file.name: file.content,
  };
  final name = pointSnapshot ? 'restore-points.json' : 'state.json';
  final value = jsonDecode(utf8.decode(entries[name]!));
  final snapshot = pointSnapshot
      ? jsonMap(jsonMap((value as List).single)['snapshot'])
      : jsonMap(value);
  snapshot[LocalRestoreSnapshot.captureKey] = capture;
  if (pointSnapshot) {
    ((value as List).single as Map)['snapshot'] = snapshot;
  }
  entries[name] = utf8.encode(jsonEncode(pointSnapshot ? value : snapshot));
  final manifest = jsonMap(jsonDecode(utf8.decode(entries['manifest.json']!)));
  (manifest['files'] as Map)[name] = sha256.convert(entries[name]!).toString();
  entries['manifest.json'] = utf8.encode(jsonEncode(manifest));
  final archive = Archive();
  for (final entry in entries.entries) {
    archive.add(ArchiveFile(entry.key, entry.value.length, entry.value));
  }
  return File(output)..writeAsBytesSync(ZipEncoder().encode(archive));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late AppRepository repo;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-local-snapshot-v58-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'local-snapshot-source',
      clock: () => DateTime.utc(2026, 11, 20, 5),
    );
    await repo.loadContent(
      List.generate(6, makeWord),
      contentVersion: 'local-v1',
    );
    await installFixtureMedia(repo);
  });

  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  test('new raw points stay small while retaining large immutable originals', () async {
    final first = repo.createRestorePoint();
    final small = _rawSnapshot(repo, first.id);
    repo.mergeRemoteEvents([
      _note(repo, 'large-original', 9, note: 'original 🌱 ' * 32768).toJson(),
    ], 1);
    final original = _eventRows(repo);
    final point = await repo.createRestorePointAsync();
    final raw = _rawSnapshot(repo, point.id);
    expect(raw.containsKey('events'), false);
    expect(jsonMap(raw[LocalRestoreSnapshot.captureKey])['schema'], 2);
    expect(raw.containsKey('content_retirements'), false);
    expect(utf8.encode(jsonEncode(raw)).length, lessThan(32 * 1024));
    expect(
      utf8.encode(jsonEncode(raw)).length -
          utf8.encode(jsonEncode(small)).length,
      lessThan(4096),
    );
    final expanded = LocalRestoreSnapshot.expand(repo.db, raw);
    expect(
      _digest(expanded['events']),
      _digest(original.map(jsonDecode).toList()),
    );
    for (final stored in original) {
      final id = jsonMap(jsonDecode(stored))['event_id'];
      final current = repo.db.select(
        'SELECT json FROM events WHERE event_id=?',
        [id],
      ).single['json'];
      expect(_digest(current), _digest(stored));
    }
    // ignore: avoid_print
    print(
      'LOCAL_SNAPSHOT_V58 original_event_bytes=${utf8.encode(original.join()).length} '
      'first_snapshot_bytes=${utf8.encode(jsonEncode(small)).length} '
      'large_snapshot_bytes=${utf8.encode(jsonEncode(raw)).length}',
    );
  });

  test('row boundary preserves repeated sequences and excludes late lower sequences', () {
    repo.mergeRemoteEvents([
      _note(repo, 'same-sequence-a', 7).toJson(),
      _note(repo, 'same-sequence-b', 7).toJson(),
    ], 1);
    final before = _eventRows(repo);
    final point = repo.createRestorePoint();
    final raw = _rawSnapshot(repo, point.id);
    repo.mergeRemoteEvents([
      _note(repo, 'late-lower-sequence', 1).toJson(),
      _note(repo, 'late-same-sequence', 7).toJson(),
    ], 2);
    final expanded = LocalRestoreSnapshot.expand(repo.db, raw);
    final events = (expanded['events'] as List).map(jsonMap).toList();
    expect(_digest(events), _digest(before.map(jsonDecode).toList()));
    expect(
      events.map((event) => event['event_id']),
      containsAll(['same-sequence-a', 'same-sequence-b']),
    );
    expect(
      events.map((event) => event['event_id']),
      isNot(contains('late-lower-sequence')),
    );
    expect(
      events.map((event) => event['event_id']),
      isNot(contains('late-same-sequence')),
    );
  });

  test('portable export expands captured events and roundtrip preserves raw answers', () async {
    final session = blindFixtureStartingWith(repo, 's0');
    final answer = repo.submit(session, 'word0');
    final originalAnswer = repo.db.select(
      'SELECT json FROM events WHERE event_id=?',
      [answer.eventId],
    ).single['json'];
    final before = _eventRows(repo);
    final point = repo.createRestorePoint();
    repo.mergeRemoteEvents([_note(repo, 'after-point', 1).toJson()], 1);
    final exported = await repo.exportBackupFile();
    final target = await AppRepository.init(
      '${temp.path}/restored',
      '${temp.path}/restored-media',
      deviceId: 'local-snapshot-target',
    );
    try {
      final archive = ZipDecoder().decodeBytes(
        await exported.file.readAsBytes(),
      );
      final points = jsonDecode(
        utf8.decode(archive.findFile('restore-points.json')!.content),
      ) as List;
      final portable = jsonMap(
        jsonMap(
          points.singleWhere((raw) => jsonMap(raw)['id'] == point.id),
        )['snapshot'],
      );
      expect(portable.containsKey(LocalRestoreSnapshot.captureKey), false);
      expect(
        _digest(portable['events']),
        _digest(before.map(jsonDecode).toList()),
      );
      final prepared = await target.prepareBackupFile(exported.path);
      try {
        await target.restorePreparedBackup(prepared, confirmed: true);
      } finally {
        await prepared.dispose();
      }
      expect(
        target.db.select('SELECT json FROM events WHERE event_id=?', [
          answer.eventId,
        ]).single['json'],
        originalAnswer,
      );
      final stored = _rawSnapshot(target, point.id);
      expect(stored.containsKey('events'), false);
      expect(jsonMap(stored[LocalRestoreSnapshot.captureKey])['schema'], 2);
      final restoredPoint = LocalRestoreSnapshot.expand(target.db, stored);
      expect(
        _digest(restoredPoint['events']),
        _digest(before.map(jsonDecode).toList()),
      );
    } finally {
      target.close();
      await exported.dispose();
    }
  });

  test('old inline points remain readable and restorable', () {
    final session = blindFixtureStartingWith(repo, 's0');
    final answer = repo.submit(session, 'word0');
    final original = repo.answerById(answer.eventId)!.encode();
    final point = repo.createRestorePoint();
    final inline = LocalRestoreSnapshot.expand(
      repo.db,
      _rawSnapshot(repo, point.id),
    )..remove(LocalRestoreSnapshot.captureKey);
    repo.db.execute('UPDATE restore_points SET snapshot=? WHERE id=?', [
      jsonEncode(inline),
      point.id,
    ]);
    expect(LocalRestoreSnapshot.expand(repo.db, inline), inline);
    repo.restorePoint(point.id, confirmed: true);
    expect(repo.answerById(answer.eventId)!.encode(), original);
  });

  test(
    'a point preserves the earlier retirement declaration of a reused edition',
    () async {
      final words = List.generate(6, makeWord);
      await repo.loadContent(
        words,
        contentVersion: 'retirement-edition',
        retiredSenseIds: {'old-retired-sense'},
      );
      final point = repo.createRestorePoint();
      final raw = _rawSnapshot(repo, point.id);
      expect(raw.containsKey('content_retirements'), false);

      await repo.loadContent(words, contentVersion: 'other-edition');
      await repo.loadContent(
        words,
        contentVersion: 'retirement-edition',
        retiredSenseIds: {'new-retired-sense'},
      );
      final materialized = LocalRestoreSnapshot.expand(repo.db, raw);
      expect(
        jsonMap(
          jsonMap(materialized['content_retirements'])['retirement-edition'],
        )['retired_sense_ids'],
        ['old-retired-sense'],
      );
      final output = StringBuffer();
      LocalRestoreSnapshot.writeExpanded(
        repo.db,
        raw,
        write: output.write,
        writeEvent: (rowid) => output.write(
          repo.db.select('SELECT json FROM events WHERE rowid=?', [
            rowid,
          ]).single['json'],
        ),
      );
      expect(jsonDecode(output.toString()), materialized);
    },
  );

  test('local references reject count, boundary and identity tampering', () {
    repo.mergeRemoteEvents([_note(repo, 'identity-original', 3).toJson()], 1);
    final point = repo.createRestorePoint();
    final raw = _rawSnapshot(repo, point.id);
    final capture = jsonMap(raw[LocalRestoreSnapshot.captureKey]);
    for (final invalid in [
      {...capture, 'event_count': (capture['event_count'] as int) + 1},
      {...capture, 'event_ids_sha256': '0' * 64},
    ]) {
      expect(
        () => LocalRestoreSnapshot.expand(repo.db, {
          ...raw,
          LocalRestoreSnapshot.captureKey: invalid,
        }),
        throwsStateError,
      );
    }
    expect(
      () => LocalRestoreSnapshot.expand(repo.db, {
        ...raw,
        LocalRestoreSnapshot.captureKey: {...capture, 'max_rowid': -1},
      }),
      throwsFormatException,
    );
    repo.db.execute('UPDATE events SET event_id=? WHERE event_id=?', [
      'replaced-identity',
      'identity-original',
    ]);
    expect(() => LocalRestoreSnapshot.expand(repo.db, raw), throwsStateError);
  });

  test(
    'invalid local capture blocks restore and export before mutation',
    () async {
      repo.mergeRemoteEvents([_note(repo, 'captured-original', 3).toJson()], 1);
      final point = repo.createRestorePoint();
      final raw = _rawSnapshot(repo, point.id);
      final capture = jsonMap(raw[LocalRestoreSnapshot.captureKey]);
      raw[LocalRestoreSnapshot.captureKey] = {
        ...capture,
        'event_count': (capture['event_count'] as int) + 1,
      };
      repo.db.execute('UPDATE restore_points SET snapshot=? WHERE id=?', [
        jsonEncode(raw),
        point.id,
      ]);
      final original = _eventRows(repo);
      final generation = repo.generationId;
      expect(
        () => repo.restorePoint(point.id, confirmed: true),
        throwsStateError,
      );
      await expectLater(repo.exportBackupFile(), throwsStateError);
      expect(_eventRows(repo), original);
      expect(repo.generationId, generation);
    },
  );

  test(
    'prepared content updates and daily points both use local captures',
    () async {
      repo.mergeRemoteEvents([
        _note(repo, 'before-content-update', 1).toJson(),
      ], 1);
      final beforeUpdate = _eventRows(repo);
      final words = File('${temp.path}/updated-words.json');
      await words.writeAsString(
        jsonEncode(
          List.generate(6, makeWord).map((word) => word.toJson()).toList(),
        ),
      );
      await repo.loadContentFile(words.path, contentVersion: 'local-v2');
      await installFixtureMedia(repo);
      final update = repo.restorePoints().singleWhere(
        (point) => point.reason == 'content_update',
      );
      final rawUpdate = _rawSnapshot(repo, update.id);
      expect(rawUpdate.containsKey('events'), false);
      expect(rawUpdate.containsKey(LocalRestoreSnapshot.captureKey), true);
      expect(
        _digest(LocalRestoreSnapshot.expand(repo.db, rawUpdate)['events']),
        _digest(beforeUpdate.map(jsonDecode).toList()),
      );
      repo.registerLookup('w0');
      final beforeDaily = _eventRows(repo);
      await repo.automaticRestorePoint();
      final daily = repo.restorePoints().singleWhere(
        (point) => point.reason == 'daily',
      );
      final rawDaily = _rawSnapshot(repo, daily.id);
      expect(rawDaily.containsKey('events'), false);
      expect(rawDaily.containsKey(LocalRestoreSnapshot.captureKey), true);
      expect(
        _digest(LocalRestoreSnapshot.expand(repo.db, rawDaily)['events']),
        _digest(beforeDaily.map(jsonDecode).toList()),
      );
    },
  );

  for (final preparedPath in [false, true]) {
    for (final pointSnapshot in [false, true]) {
      test(
        'external local references reject via ${preparedPath ? 'prepared' : 'bytes'} ${pointSnapshot ? 'point' : 'state'} restore',
        () async {
          final point = repo.createRestorePoint();
          final capture = jsonMap(
            _rawSnapshot(repo, point.id)[LocalRestoreSnapshot.captureKey],
          );
          final exported = await repo.exportBackupFile();
          final target = await AppRepository.init(
            '${temp.path}/target',
            '${temp.path}/target-media',
            deviceId: 'external-reference-target',
          );
          try {
            await target.loadContent(
              List.generate(6, makeWord),
              contentVersion: 'local-v1',
            );
            await installFixtureMedia(target);
            target.registerLookup('w0');
            final original = _eventRows(target);
            final generation = target.generationId;
            final media = await File('${target.contentDir}/audio/us0.mp3')
                .readAsBytes();
            final altered = await _externalReferenceBackup(
              exported.file,
              '${temp.path}/external.zip',
              capture,
              pointSnapshot: pointSnapshot,
            );
            if (preparedPath) {
              final prepared = await target.prepareBackupFile(altered.path);
              try {
                await expectLater(
                  target.restorePreparedBackup(prepared, confirmed: true),
                  throwsFormatException,
                );
              } finally {
                await prepared.dispose();
              }
            } else {
              await expectLater(
                target.restoreBackup(
                  await altered.readAsBytes(),
                  confirmed: true,
                ),
                throwsFormatException,
              );
            }
            expect(_eventRows(target), original);
            expect(target.generationId, generation);
            expect(
              await File('${target.contentDir}/audio/us0.mp3').readAsBytes(),
              media,
            );
          } finally {
            target.close();
            await exported.dispose();
          }
        },
      );
    }
  }
}
