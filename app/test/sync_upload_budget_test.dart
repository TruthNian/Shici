import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/sync/sync_service.dart';

import 'sync_platform_test.dart'
    show MemoryRepo, wire, makeService, reply, emptyDownload;

const _workspace = {
  'workspace_id': 'qa',
  'generation_id': 'initial',
  'revision': 1,
  'config': <String, dynamic>{},
};

List<Map<String, dynamic>> _events(int count, int payloadBytes) => [
  for (var i = 0; i < count; i++)
    {
      ...wire('budget-$i'),
      'device_seq': i + 1,
      'payload': {'text': 'x' * payloadBytes},
    },
];

List<Map<String, dynamic>> _sent(Map<String, dynamic>? body) =>
    List<Map<String, dynamic>>.from(body!['events'] as List);

SyncHttpReply _ack(List<Map<String, dynamic>> events) =>
    reply({'event_ids': events.map((event) => event['event_id']).toList()});

Future<void> _replaceCredentials(SyncService service) =>
    service.installCredentials(
      const DeviceCredentials(
        deviceId: 'qa-device',
        token:
            'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        endpoint: 'https://isolated.test',
        workspaceId: 'qa',
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test(
    'the first upload is bounded even when an older server has no hint',
    () async {
      final repo = MemoryRepo()..pending.addAll(_events(8, 15000));
      final counts = <int>[];
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        if (method == 'GET') return emptyDownload();
        final events = _sent(body);
        counts.add(events.length);
        expect(utf8.encode(jsonEncode(body)).length, lessThan(49152));
        return _ack(events);
      });
      addTearDown(service.dispose);
      await service.syncNow();
      expect(counts, [3, 3, 2]);
      expect(repo.pending, isEmpty);
      expect(service.rejectedEvents, isEmpty);
      expect(service.error, isNull);
    },
  );

  test(
    'an authorized budget is used and an explicit batch rejection reselects it',
    () async {
      final repo = MemoryRepo()..pending.addAll(_events(6, 8000));
      final counts = <int>[];
      var rejected = false;
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        if (uri.path == '/v1/workspace') {
          return reply({
            'workspace': _workspace,
            'capabilities': {'event_upload_bytes': 100000},
          });
        }
        if (method == 'GET') return emptyDownload();
        final events = _sent(body);
        counts.add(events.length);
        if (!rejected) {
          rejected = true;
          return reply({
            'error': 'batch_requires_smaller_upload',
            'capabilities': {'event_upload_bytes': 24576},
          }, status: 413);
        }
        expect(utf8.encode(jsonEncode(body)).length, lessThan(24576));
        return _ack(events);
      });
      addTearDown(service.dispose);
      await service.fetchWorkspace();
      await service.syncNow();
      expect(counts, [6, 2, 2, 2]);
      expect(repo.pending, isEmpty);
      expect(service.rejectedEvents, isEmpty);
      expect(service.error, isNull);
    },
  );

  test('a batch-only rejection without a hint converges to singles without quarantine', () async {
    final repo = MemoryRepo()..pending.addAll(_events(5, 8000));
    final counts = <int>[];
    final service = await makeService(repo, (method, uri, headers, body) async {
      if (method == 'GET') return emptyDownload();
      final events = _sent(body);
      counts.add(events.length);
      if (events.length > 1) {
        return reply({'error': 'batch_requires_smaller_upload'}, status: 413);
      }
      return _ack(events);
    });
    addTearDown(service.dispose);
    await service.syncNow();
    expect(counts, [5, 2, 1, 1, 1, 1, 1]);
    expect(repo.pending, isEmpty);
    expect(service.rejectedEvents, isEmpty);
  });

  test('a singleton batch-only error terminates without rejecting the original record', () async {
    final repo = MemoryRepo()..pending.addAll(_events(1, 100000));
    final original = jsonEncode(repo.pending.single);
    var posts = 0;
    final service = await makeService(repo, (method, uri, headers, body) async {
      posts++;
      return reply({'error': 'batch_requires_smaller_upload'}, status: 413);
    });
    addTearDown(service.dispose);
    await service.syncNow();
    expect(posts, 1);
    expect(jsonEncode(repo.pending.single), original);
    expect(service.rejectedEvents, isEmpty);
    expect(service.error, 'batch_requires_smaller_upload');
    expect(service.lastSync, isNull);
  });

  test('oversized recovery records still upload alone and leave following events unblocked', () async {
    final events = [
      {..._events(1, 300000).single, 'type': 'restore_point'},
      {...wire('following-answer'), 'device_seq': 2},
    ];
    final original = jsonEncode(events);
    final repo = MemoryRepo()..pending.addAll(events);
    final counts = <int>[];
    final service = await makeService(repo, (method, uri, headers, body) async {
      if (method == 'GET') return emptyDownload();
      final batch = _sent(body);
      counts.add(batch.length);
      if (batch.single['type'] == 'restore_point') {
        expect(utf8.encode(jsonEncode(body)).length, greaterThan(49152));
      }
      return _ack(batch);
    });
    addTearDown(service.dispose);
    await service.syncNow();
    expect(counts, [1, 1]);
    expect(jsonEncode(events), original);
    expect(repo.pending, isEmpty);
    expect(service.rejectedEvents, isEmpty);
  });

  test(
    'a batch-only error during legacy per-event fallback is not quarantined',
    () async {
      final repo = MemoryRepo()..pending.addAll(_events(2, 100));
      final originals = jsonEncode(repo.pending);
      var posts = 0;
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        posts++;
        return posts == 1
            ? reply({'error': 'event_conflict'}, status: 409)
            : reply({'error': 'batch_requires_smaller_upload'}, status: 413);
      });
      addTearDown(service.dispose);
      await service.syncNow();
      expect(posts, 2);
      expect(jsonEncode(repo.pending), originals);
      expect(service.rejectedEvents, isEmpty);
      expect(service.error, 'batch_requires_smaller_upload');
    },
  );

  test(
    'invalid budgets are ignored and positive extremes stay bounded',
    () async {
      for (final value in [null, 0, -1, '700000', 700000.0, 1, 999999999]) {
        final small = value == 1;
        final huge = value == 999999999;
        final repo = MemoryRepo()
          ..pending.addAll(_events(huge ? 50 : 8, small ? 600 : 15000));
        final counts = <int>[];
        final service = await makeService(repo, (
          method,
          uri,
          headers,
          body,
        ) async {
          if (uri.path == '/v1/workspace') {
            return reply({
              'workspace': _workspace,
              'capabilities': {'event_upload_bytes': value},
            });
          }
          if (method == 'GET') return emptyDownload();
          final events = _sent(body);
          counts.add(events.length);
          expect(utf8.encode(jsonEncode(body)).length, lessThan(700000));
          return _ack(events);
        });
        try {
          await service.fetchWorkspace();
          await service.syncNow();
          if (huge) {
            expect(counts, hasLength(2));
            expect(counts.first, greaterThan(40));
          } else {
            expect(counts, small ? List.filled(8, 1) : [3, 3, 2]);
          }
          expect(repo.pending, isEmpty);
        } finally {
          service.dispose();
        }
      }
    },
  );

  test('credential replacement resets a previous authorized budget', () async {
    final repo = MemoryRepo()..pending.addAll(_events(8, 15000));
    final counts = <int>[];
    final service = await makeService(repo, (method, uri, headers, body) async {
      if (uri.path == '/v1/workspace') {
        return reply({
          'workspace': _workspace,
          'capabilities': {'event_upload_bytes': 700000},
        });
      }
      if (method == 'GET') return emptyDownload();
      final events = _sent(body);
      counts.add(events.length);
      return _ack(events);
    });
    addTearDown(service.dispose);
    await service.fetchWorkspace();
    await _replaceCredentials(service);
    await service.syncNow();
    expect(counts, [3, 3, 2]);
  });

  test(
    'a late old-identity capability cannot change a new identity upload budget',
    () async {
      final repo = MemoryRepo()..pending.addAll(_events(8, 15000));
      final started = Completer<void>();
      final oldReply = Completer<SyncHttpReply>();
      final counts = <int>[];
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        if (uri.path == '/v1/workspace') {
          started.complete();
          return oldReply.future;
        }
        if (method == 'GET') return emptyDownload();
        final events = _sent(body);
        counts.add(events.length);
        return _ack(events);
      });
      addTearDown(service.dispose);
      final old = service.fetchWorkspace();
      final failed = expectLater(old, throwsA(anything));
      await started.future;
      await _replaceCredentials(service);
      oldReply.complete(
        reply({
          'workspace': _workspace,
          'capabilities': {'event_upload_bytes': 700000},
        }),
      );
      await failed;
      await service.syncNow();
      expect(counts, [3, 3, 2]);
    },
  );

  test('an unauthorized pairing health reply does not teach the current upload budget', () async {
    final repo = MemoryRepo()..pending.addAll(_events(8, 15000));
    final counts = <int>[];
    final service = await makeService(repo, (method, uri, headers, body) async {
      if (uri.path == '/health') {
        expect(headers.containsKey('authorization'), isFalse);
        return reply({
          'capabilities': {'event_upload_bytes': 700000},
        });
      }
      if (method == 'GET') return emptyDownload();
      final events = _sent(body);
      counts.add(events.length);
      return _ack(events);
    });
    addTearDown(service.dispose);
    await expectLater(
      service.claimPairing(
        '0123-4567-89AB-CDEF',
        'fixture',
        endpoint: 'https://isolated.test',
      ),
      throwsA(isA<SyncApiException>()),
    );
    await service.syncNow();
    expect(counts, [3, 3, 2]);
    expect(service.rejectedEvents, isEmpty);
  });
}
