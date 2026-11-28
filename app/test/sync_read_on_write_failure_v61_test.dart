import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/sync/sync_service.dart';

import 'sync_platform_test.dart' show MemoryRepo, makeService, reply, wire;

SyncHttpReply _page(
  int cursor, {
  bool more = false,
  bool withEvent = true,
  String generation = 'initial',
}) => reply({
  'events': [
    if (withEvent)
      {...wire('remote-$cursor'), 'seq': cursor, 'generation_id': generation},
  ],
  'cursor': cursor,
  'has_more': more,
  'workspace': {
    'workspace_id': 'qa',
    'generation_id': generation,
    'revision': 1,
    'config': {},
  },
});

DeviceCredentials _newCredentials() => DeviceCredentials(
  deviceId: 'qa-device',
  token: 'b' * 64,
  endpoint: 'https://isolated.test',
  workspaceId: 'qa',
);

class _AckFailureRepo extends MemoryRepo {
  @override
  Future<void> acknowledgeEvents(List<String> ids) async {
    // A nonempty service-shaped body must not turn this local failure into an
    // HTTP error or allow the fallback to replace its diagnostic.
    throw const SyncApiException(503, 'local_ack_failed', {
      'protocol': syncProtocol,
      'error': 'service_error',
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test(
    'a local 5xx failure with a service-shaped body cannot start a download',
    () async {
      final repo = _AckFailureRepo()..pending.add(wire('local-answer'));
      final requests = <String>[];
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        requests.add(method);
        return reply({
          'event_ids': ['local-answer'],
        });
      });
      addTearDown(service.dispose);

      await service.syncNow();

      expect(requests, ['POST']);
      expect(service.error, 'local_ack_failed');
      expect(repo.pending.single['event_id'], 'local-answer');
      expect(repo.cursor, 0);
      expect(repo.downloaded, isEmpty);
      expect(service.lastSync, isNull);
    },
  );

  for (final status in [500, 503]) {
    test(
      'upload $status still receives all pages but preserves its queue, error and last success',
      () async {
        final repo = MemoryRepo()..pending.add(wire('local-answer'));
        final generation = status == 503 ? 'restored' : 'initial';
        if (status == 503) repo.pendingPairingGeneration = generation;
        var uploads = 0, downloads = 0;
        var writesRecovered = false;
        final service = await makeService(repo, (
          method,
          uri,
          headers,
          body,
        ) async {
          if (method == 'POST') {
            uploads++;
            return writesRecovered
                ? reply({
                    'event_ids': ['local-answer'],
                  })
                : reply({'error': 'write_unavailable'}, status: status);
          }
          downloads++;
          final after = int.parse(uri.queryParameters['after']!);
          if (after == 0) return _page(1, more: true, generation: generation);
          if (after == 1) return _page(2, generation: generation);
          return _page(2, withEvent: false, generation: generation);
        });
        addTearDown(service.dispose);
        final previousSuccess = DateTime.utc(2026, 1, 1);
        service.lastSync = previousSuccess;

        await service.syncNow();

        expect(
          uploads,
          1,
          reason: 'A read must not trigger another failed write.',
        );
        expect(downloads, 2);
        expect(repo.cursor, 2);
        expect(repo.downloaded.map((event) => event['event_id']), [
          'remote-1',
          'remote-2',
        ]);
        expect(service.downloadedEvents, 2);
        expect(repo.pending.single['event_id'], 'local-answer');
        expect(service.rejectedEvents, isEmpty);
        expect(service.error, 'write_unavailable');
        expect(service.lastSync, previousSuccess);
        expect(service.statusText, '同步暂未完成；记录已保存在本机');
        expect(repo.pendingPairingGeneration, isNull);
        if (status == 503) expect(repo.generationId, generation);

        await service.syncNow();
        expect(
          uploads,
          1,
          reason: 'A successful pull must not erase write backoff.',
        );
        expect(downloads, 2);

        writesRecovered = true;
        await service.syncNow(force: true);
        expect(uploads, 2);
        expect(repo.pending, isEmpty);
        expect(service.error, isNull);
        expect(service.lastSync!.isAfter(previousSuccess), isTrue);
      },
    );
  }

  for (final status in [500, 401, 426]) {
    test('download $status after upload failure takes precedence', () async {
      final repo = MemoryRepo()..pending.add(wire('local-answer'));
      final requests = <String>[];
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        requests.add(method);
        return method == 'POST'
            ? reply({'error': 'write_unavailable'}, status: 503)
            : reply({'error': 'read_unavailable'}, status: status);
      });
      addTearDown(service.dispose);

      await service.syncNow();

      expect(requests, ['POST', 'GET']);
      expect(service.error, 'read_unavailable');
      expect(service.needsPairing, status == 401);
      expect(service.needsUpdate, status == 426);
      expect(service.lastSync, isNull);
      expect(repo.pending, hasLength(1));
      expect(repo.cursor, 0);
    });
  }

  test('failed local download merge cannot advance cursor or hide the failed write', () async {
    final repo = MemoryRepo()
      ..pending.add(wire('local-answer'))
      ..failMerge = true;
    final service = await makeService(
      repo,
      (method, uri, headers, body) async => method == 'POST'
          ? reply({'error': 'write_unavailable'}, status: 500)
          : _page(1),
    );
    addTearDown(service.dispose);

    await service.syncNow();

    expect(service.error, 'local_merge_failed');
    expect(service.lastSync, isNull);
    expect(repo.cursor, 0);
    expect(repo.downloaded, isEmpty);
    expect(repo.pending, hasLength(1));
  });

  for (final status in [401, 426]) {
    test(
      'upload $status does not start an unauthorized or incompatible download',
      () async {
        final repo = MemoryRepo()..pending.add(wire('local-answer'));
        final requests = <String>[];
        final service = await makeService(repo, (
          method,
          uri,
          headers,
          body,
        ) async {
          requests.add(method);
          return reply({'error': 'upload_denied'}, status: status);
        });
        addTearDown(service.dispose);

        await service.syncNow();

        expect(requests, ['POST']);
        expect(service.needsPairing, status == 401);
        expect(service.needsUpdate, status == 426);
        expect(service.error, 'upload_denied');
        expect(repo.pending, hasLength(1));
        expect(repo.cursor, 0);
      },
    );
  }

  for (final changeDuringRead in [false, true]) {
    test(
      'old identity cannot start or merge the fallback read (during read=$changeDuringRead)',
      () async {
        final repo = MemoryRepo()..pending.add(wire('local-answer'));
        final started = Completer<void>();
        final release = Completer<SyncHttpReply>();
        final requests = <String>[];
        final service = await makeService(repo, (
          method,
          uri,
          headers,
          body,
        ) async {
          requests.add(method);
          if (method == 'POST' && changeDuringRead) {
            return reply({'error': 'old_write_failure'}, status: 500);
          }
          started.complete();
          return release.future;
        });
        addTearDown(service.dispose);

        final flight = service.syncNow();
        await started.future;
        await service.installCredentials(_newCredentials());
        release.complete(
          changeDuringRead
              ? _page(1)
              : reply({'error': 'old_write_failure'}, status: 500),
        );
        await flight;

        expect(requests, changeDuringRead ? ['POST', 'GET'] : ['POST']);
        expect(service.error, isNull);
        expect(service.lastSync, isNull);
        expect(repo.cursor, 0);
        expect(repo.downloaded, isEmpty);
        expect(repo.pending, hasLength(1));
      },
    );
  }

  test(
    'a completed pairing download cannot publish unacknowledged local history',
    () async {
      final repo = MemoryRepo()
        ..pending.add(wire('local-answer'))
        ..pendingPairingGeneration = 'restored';
      final paths = <String>[];
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        paths.add('$method ${uri.path}');
        if (method == 'POST' && uri.path == '/v1/events') {
          return reply({'error': 'write_unavailable'}, status: 500);
        }
        if (method == 'GET' && uri.path == '/v1/events') {
          return _page(1, withEvent: repo.cursor == 0, generation: 'restored');
        }
        fail('Unacknowledged history must not reach ${uri.path}.');
      });
      addTearDown(service.dispose);
      await service.syncNow();
      expect(repo.pendingPairingGeneration, isNull);
      expect(repo.generationId, 'restored');

      await expectLater(
        service.createRestorePoint(
          pointId: 'point',
          generationId: 'restored',
          sourceEventId: 'test-source',
        ),
        throwsA(
          isA<SyncApiException>().having(
            (error) => error.code,
            'code',
            'events_not_synced',
          ),
        ),
      );
      await expectLater(
        service.registerGeneration('restored', expectedRevision: 1),
        throwsA(
          isA<SyncApiException>().having(
            (error) => error.code,
            'code',
            'write_unavailable',
          ),
        ),
      );
      expect(
        paths.any((path) => path.contains('/v1/restore-points/ref')),
        isFalse,
      );
      expect(paths.any((path) => path.contains('/v1/workspace')), isFalse);
      expect(service.lastSync, isNull);
      expect(repo.pending, hasLength(1));
    },
  );
}
