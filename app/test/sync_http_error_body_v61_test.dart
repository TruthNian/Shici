import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/sync/sync_service.dart';

import 'sync_platform_test.dart' show MemoryRepo, wire;

class _RealHttpOverrides extends HttpOverrides {}

Future<SyncService> _service(MemoryRepo repo, HttpServer server) async {
  // Keep the production HTTPS URI checks, parser and response stream. Only
  // redirect its actual socket to our local HTTP server; no SyncRequest is used.
  final client =
      HttpOverrides.runWithHttpOverrides(HttpClient.new, _RealHttpOverrides())
        ..connectionFactory = (uri, proxyHost, proxyPort) {
          expect(proxyHost, isNull);
          expect(proxyPort, isNull);
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        };
  final service = SyncService(repository: repo, client: client);
  await service.installCredentials(
    DeviceCredentials(
      deviceId: 'qa-device',
      token: 'a' * 64,
      workspaceId: 'qa',
      endpoint: 'https://isolated.test',
    ),
  );
  return service;
}

Map<String, dynamic> _page(int cursor, {bool more = false}) => {
  'protocol': syncProtocol,
  'events': [
    {...wire('remote-$cursor'), 'seq': cursor},
  ],
  'cursor': cursor,
  'has_more': more,
  'workspace': {
    'workspace_id': 'qa',
    'generation_id': 'initial',
    'revision': 1,
    'config': {},
  },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  for (final status in [500, 503]) {
    for (final errorBody in [
      '<html><body>Cloudflare error 1102</body></html>',
      '["upstream unavailable"]',
    ]) {
      final bodyKind = errorBody.startsWith('<') ? 'HTML' : 'non-map JSON';
      test('real HTTP $status $bodyKind keeps its status and permits pull', () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final repo = MemoryRepo()..pending.add(wire('local-answer'));
        final requests = <String>[];
        var writesRecovered = false;
        server.listen((request) async {
          await request.drain<void>();
          requests.add('${request.method} ${request.uri.path}');
          if (request.uri.path == '/v1/devices' ||
              request.method == 'POST' && !writesRecovered) {
            request.response
              ..statusCode = status
              ..headers.contentType = ContentType.html
              ..write(errorBody);
          } else {
            request.response.headers.contentType = ContentType.json;
            request.response.write(
              jsonEncode(
                request.method == 'POST'
                    ? {
                        'protocol': syncProtocol,
                        'event_ids': ['local-answer'],
                      }
                    : _page(repo.cursor + 1, more: repo.cursor == 0),
              ),
            );
          }
          await request.response.close();
        });
        final service = await _service(repo, server);
        addTearDown(service.dispose);
        // Management calls expose the exact HTTP status and safe diagnostic;
        // the synchronization below separately proves the private error class.
        await expectLater(
          service.listDevices(),
          throwsA(
            isA<SyncApiException>()
                .having((error) => error.status, 'status', status)
                .having(
                  (error) => error.code,
                  'code',
                  'invalid_service_response',
                )
                .having((error) => error.body, 'body', isEmpty),
          ),
        );
        requests.clear();
        final previousSuccess = DateTime.utc(2026, 1, 1);
        service.lastSync = previousSuccess;

        await service.syncNow();

        expect(requests, [
          'POST /v1/events',
          'GET /v1/events',
          'GET /v1/events',
        ]);
        expect(repo.cursor, 2);
        expect(repo.downloaded.map((event) => event['event_id']), [
          'remote-1',
          'remote-2',
        ]);
        expect(service.downloadedEvents, 2);
        expect(repo.pending.single['event_id'], 'local-answer');
        expect(service.error, 'invalid_service_response');
        expect(service.lastSync, previousSuccess);
        expect(service.needsUpdate, isFalse);
        expect(service.needsPairing, isFalse);

        await service.syncNow();
        expect(
          requests,
          hasLength(3),
          reason: 'A pull must preserve write backoff.',
        );
        writesRecovered = true;
        await service.syncNow(force: true);
        expect(repo.pending, isEmpty);
        expect(service.error, isNull);
        expect(service.lastSync!.isAfter(previousSuccess), isTrue);
      });
    }
  }

  for (final reply in [
    (body: '<html>invalid success</html>', error: 'invalid_service_response'),
    (body: '[]', error: 'invalid_service_response'),
    (
      body: jsonEncode({
        'protocol': syncProtocol,
        'event_ids': ['not-sent'],
      }),
      error: 'invalid_event_acknowledgement',
    ),
    (
      body: jsonEncode({
        'protocol': syncProtocol + 1,
        'event_ids': ['local-answer'],
      }),
      error: 'protocol_update_required',
    ),
  ]) {
    test(
      'real HTTP 200 ${reply.error} stops before pull and retains its queue',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final requests = <String>[];
        server.listen((request) async {
          await request.drain<void>();
          requests.add(request.method);
          request.response
            ..headers.contentType = ContentType.json
            ..write(reply.body);
          await request.response.close();
        });
        final repo = MemoryRepo()..pending.add(wire('local-answer'));
        final service = await _service(repo, server);
        addTearDown(service.dispose);

        await service.syncNow();

        expect(requests, ['POST']);
        expect(service.error, reply.error);
        expect(repo.pending.single['event_id'], 'local-answer');
        expect(repo.cursor, 0);
        expect(repo.downloaded, isEmpty);
        expect(service.lastSync, isNull);
      },
    );
  }
}
