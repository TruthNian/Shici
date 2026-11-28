import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

const _rawLimit = 512 * 1024;
const _carrierLimit = 576 * 1024;
final _now = DateTime.utc(2026, 11, 20, 4);

int _bytes(Object value) => utf8.encode(jsonEncode(value)).length;

Map<String, dynamic> _sizedPayload(String type, int bytes) {
  final payload = <String, dynamic>{
    if (type == 'content_revision') 'affected_event_ids': <String>[],
    if (type == 'generation_restored') ...{
      'previous_generation_id': 'older-source',
      'included_event_ids': <String>[],
      'reset': true,
      'content_version': '0',
    },
    if (type == 'answer') ...{
      'word_id': 'fixture-word',
      'sense_id': 'fixture-sense',
      'kind': 'recall',
      'raw_answer': 'original answer',
      'outcome': 'correct',
    },
    'fixture_padding': '',
  };
  if (type == 'restore_point') {
    payload['point'] = RestorePoint(
      id: 'fixture-point',
      generationId: 'archived-generation',
      reason: 'manual',
      createdAt: _now,
      eventCount: 0,
      manifest: const {'generation_id': 'archived-generation'},
    ).toJson();
  }
  payload['fixture_padding'] = 'x' * (bytes - _bytes(payload));
  expect(_bytes(payload), bytes);
  return payload;
}

LearningEvent _original(
  String id,
  String type,
  Map<String, dynamic> payload, {
  int sequence = 1,
}) => LearningEvent(
  eventId: id,
  deviceId: 'archived-device',
  generationId: 'archived-generation',
  deviceSeq: sequence,
  type: type,
  utc: _now,
  learningDay: '2026-11-20',
  payload: payload,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  AppRepository? opened;

  Future<AppRepository> open() async {
    final repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'history-payload-local',
      initialTimeZone: 'Asia/Singapore',
      clock: () => _now,
    );
    opened = repo;
    return repo;
  }

  // These are offline originals retained by a prior installation, not a cloud
  // download. Reopen the isolated database so normal repository caches/indexes
  // discover them and no cloud_known flag skips history carrier construction.
  Future<AppRepository> retain(List<LearningEvent> originals) async {
    final repo = opened!;
    for (final event in originals) {
      repo.db.execute('INSERT INTO events VALUES(?,?,?,?,?,?,?,?)', [
        event.eventId,
        event.deviceId,
        event.deviceSeq,
        event.generationId,
        event.type,
        event.utc.toIso8601String(),
        event.learningDay,
        event.encode(),
      ]);
    }
    repo.close();
    opened = null;
    return open();
  }

  String stored(AppRepository repo, String id) =>
      repo.db.select('SELECT json FROM events WHERE event_id=?', [
            id,
          ]).single['json']
          as String;

  Map<String, dynamic> carrierFor(AppRepository repo, String id) =>
      repo.pendingEvents(limit: 10000).singleWhere((event) {
        if (event['type'] != 'history_imported') return false;
        return (jsonMap(event['payload'])['events'] as List).any(
          (original) => jsonMap(original)['event_id'] == id,
        );
      });

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-history-payload-v58-');
    await open();
  });
  tearDown(() async {
    opened?.close();
    opened = null;
    await temp.delete(recursive: true);
  });

  for (final type in [
    'content_revision',
    'restore_point',
    'generation_restored',
  ]) {
    test(
      '$type keeps a precise 512 KiB original and rejects one extra byte atomically',
      () async {
        final valid = _original(
          'valid-$type',
          type,
          _sizedPayload(type, _rawLimit),
        );
        final oversized = _original(
          'oversized-$type',
          type,
          _sizedPayload(type, _rawLimit + 1),
          sequence: 2,
        );
        final repo = await retain([valid, oversized]);
        expect(
          repo.archivedEvents().map((event) => event.eventId),
          contains(valid.eventId),
        );
        repo.migrateArchivedEvents([valid.eventId], confirmed: true);
        final carrier = carrierFor(repo, valid.eventId);
        final payload = jsonMap(carrier['payload']);
        expect(payload['events'], hasLength(1));
        expect(jsonMap((payload['events'] as List).single), valid.toJson());
        expect(_bytes(payload), greaterThan(_rawLimit));
        expect(_bytes(payload), lessThanOrEqualTo(_carrierLimit));
        expect(stored(repo, valid.eventId), valid.encode());
        final pendingBefore = jsonEncode(repo.pendingEvents(limit: 10000));
        expect(
          () =>
              repo.migrateArchivedEvents([oversized.eventId], confirmed: true),
          throwsStateError,
        );
        expect(jsonEncode(repo.pendingEvents(limit: 10000)), pendingBefore);
        expect(
          repo.archivedEvents().map((event) => event.eventId),
          contains(oversized.eventId),
        );
        expect(stored(repo, oversized.eventId), oversized.encode());
      },
    );
  }

  test('an oversized ordinary answer remains archived without a carrier or outbox mutation', () async {
    final answer = _original(
      'oversized-answer',
      'answer',
      _sizedPayload('answer', _rawLimit),
    );
    final repo = await retain([answer]);
    final before = jsonEncode(repo.pendingEvents(limit: 10000));
    expect(
      () => repo.migrateArchivedEvents([answer.eventId], confirmed: true),
      throwsStateError,
    );
    expect(jsonEncode(repo.pendingEvents(limit: 10000)), before);
    expect(repo.archivedEvents().single.eventId, answer.eventId);
    expect(stored(repo, answer.eventId), answer.encode());
  });

  test('a real 500 KiB restore manifest fits its raw point and single history envelope', () async {
    final repoBefore = opened!;
    final baseline = repoBefore.createRestorePoint(reason: 'fixture-baseline');
    final manifest = <String, dynamic>{
      ...baseline.manifest,
      'fixture_padding': '',
    };
    manifest['fixture_padding'] = 'x' * (500 * 1024 - _bytes(manifest));
    expect(_bytes(manifest), 500 * 1024);
    final point = RestorePoint(
      id: 'archived-large-point',
      generationId: baseline.generationId,
      reason: 'manual',
      createdAt: _now,
      eventCount: baseline.eventCount,
      manifest: manifest,
    );
    final original = _original('large-real-point', 'restore_point', {
      'point': point.toJson(),
    });
    expect(_bytes(original.payload), lessThanOrEqualTo(_rawLimit));
    final repo = await retain([original]);
    repo.migrateArchivedEvents([original.eventId], confirmed: true);
    final payload = jsonMap(carrierFor(repo, original.eventId)['payload']);
    expect(_bytes(payload), lessThanOrEqualTo(_carrierLimit));
    expect(jsonMap((payload['events'] as List).single), original.toJson());
    expect(stored(repo, original.eventId), original.encode());
  });
}
