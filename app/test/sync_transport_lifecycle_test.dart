import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/sync/sync_service.dart';

class _Repository implements SyncRepository {
  @override
  int get pendingCount => pending.length;
  final pending = <Map<String, dynamic>>[
    {
      'event_id': 'isolated-retained',
      'device_id': 'isolated-device',
      'device_seq': 1,
      'generation_id': 'initial',
      'type': 'answer',
      'occurred_at': '2026-10-13T00:00:00.000Z',
      'learning_day': '2026-10-13',
      'payload': {'synthetic': true},
    },
  ];
  @override
  int cursor = 0;
  @override
  String get generationId => 'initial';
  @override
  String? get pendingRemoteGeneration => null;
  @override
  String? get pendingPairingGeneration => null;
  @override
  Future<void> preparePairingWorkspace(Map<String, dynamic> workspace) async {}
  @override
  Future<void> finishPairingWorkspace(Map<String, dynamic> workspace) async {}
  @override
  Future<List<Map<String, dynamic>>> pendingEvents({int limit = 50}) async =>
      pending.take(limit).toList();
  @override
  Future<void> acknowledgeEvents(List<String> ids) async =>
      pending.removeWhere((event) => ids.contains(event['event_id']));
  @override
  Future<void> mergeRemoteEvents(
    List<Map<String, dynamic>> events,
    int cursor, {
    Map<String, dynamic>? workspace,
  }) async {}
}

enum _Stall { lateOpen, headers, body }

class _RealHttpOverrides extends HttpOverrides {}

// The production HttpClient parser, request and response stream all use real
// loopback sockets. Only the remote destination is replaced by connectionFactory.
class _Server {
  _Server(this.server, this.stall);
  final ServerSocket server;
  final _Stall stall;
  final sockets = <Socket>[];
  final firstPeerClosed = Completer<void>();
  final stalledRequest = Completer<void>();
  final managementStarted = Completer<void>();
  Socket? management;
  int receivedRequests = 0;
  bool didStall = false;

  static Future<_Server> start(_Stall stall) async {
    final instance = _Server(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      stall,
    );
    instance.server.listen(instance._accept);
    return instance;
  }

  HttpClient client() =>
      HttpOverrides.runWithHttpOverrides(HttpClient.new, _RealHttpOverrides())
        ..connectionFactory = (uri, proxyHost, proxyPort) {
          expect(proxyHost, isNull);
          expect(proxyPort, isNull);
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        };

  void _accept(Socket socket) {
    sockets.add(socket);
    final first = sockets.length == 1;
    var input = '';
    var handled = false;
    socket.listen(
      (bytes) {
        input += latin1.decode(bytes);
        if (handled || !input.contains('\r\n\r\n')) return;
        handled = true;
        receivedRequests++;
        final path = input.split('\r\n').first.split(' ')[1].split('?').first;
        if (path == '/v1/devices') {
          management = socket;
          managementStarted.complete();
          return;
        }
        if (!didStall && stall != _Stall.lateOpen) {
          didStall = true;
          if (stall == _Stall.body) {
            socket.write(
              'HTTP/1.1 200 OK\r\nContent-Length: 128\r\n'
              'Connection: keep-alive\r\n\r\n{"pro',
            );
            unawaited(socket.flush());
          }
          stalledRequest.complete();
          return;
        }
        _reply(socket, {
          'protocol': syncProtocol,
          if (input.startsWith('POST ')) 'event_ids': ['isolated-retained'],
          if (input.startsWith('GET ')) ...{
            'events': [],
            'cursor': 0,
            'has_more': false,
            'workspace': {
              'workspace_id': 'isolated',
              'generation_id': 'initial',
              'revision': 1,
              'config': {},
            },
          },
        });
      },
      onDone: () {
        if (first && !firstPeerClosed.isCompleted) firstPeerClosed.complete();
      },
      onError: (Object _) {
        if (first && !firstPeerClosed.isCompleted) firstPeerClosed.complete();
      },
    );
  }

  void finishManagement() =>
      _reply(management!, {'protocol': syncProtocol, 'devices': []});

  void _reply(Socket socket, Map<String, dynamic> value) {
    final body = jsonEncode(value);
    socket.write(
      'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n'
      'Content-Length: ${utf8.encode(body).length}\r\n'
      'Connection: close\r\n\r\n$body',
    );
    unawaited(socket.flush().then((_) => socket.close()));
  }

  Future<void> close() async {
    for (final socket in sockets) {
      socket.destroy();
    }
    await server.close();
  }
}

class _LateOpenClient implements HttpClient {
  _LateOpenClient(this.actual);
  final HttpClient actual;
  final opened = Completer<void>();
  final release = Completer<void>();
  bool first = true;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri uri) async {
    final request = await actual.openUrl(method, uri);
    if (first) {
      first = false;
      opened.complete();
      await release.future;
    }
    return request;
  }

  @override
  Duration? get connectionTimeout => actual.connectionTimeout;
  @override
  set connectionTimeout(Duration? value) => actual.connectionTimeout = value;
  @override
  void close({bool force = false}) => actual.close(force: force);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<SyncService> _service(_Repository repo, HttpClient client) async {
  final service = SyncService(repository: repo, client: client);
  await service.installCredentials(
    DeviceCredentials(
      deviceId: 'isolated-device',
      token: 'x' * 64,
      workspaceId: 'isolated',
      endpoint: 'https://isolated.test',
    ),
  );
  return service;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  for (final stall in [_Stall.headers, _Stall.body]) {
    test(
      '${stall.name} deadline closes its actual socket, retains events and leaves another call alive',
      () async {
        final server = await _Server.start(stall);
        addTearDown(server.close);
        final repo = _Repository();
        final client = server.client();
        final service = await _service(repo, client);
        addTearDown(service.dispose);
        expect(client.connectionTimeout, const Duration(seconds: 10));
        final flight = service.syncNow();
        await server.stalledRequest.future;
        // Both requests must still be active when the first reaches its deadline.
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final management = expectLater(
          service.listDevices(),
          completion(isEmpty),
        );
        await server.managementStarted.future;
        await flight;
        expect(service.error, 'connection_timeout');
        expect(repo.pending.single['event_id'], 'isolated-retained');
        expect(service.lastSync, isNull);
        // Observed by the server BEFORE disposing service or server: this is
        // socket termination evidence, rather than only a rejected Future.
        await server.firstPeerClosed.future.timeout(const Duration(seconds: 2));
        server.finishManagement();
        await management;
        await service.syncNow(force: true);
        expect(service.error, isNull);
        expect(repo.pending, isEmpty);
        expect(service.lastSync, isNotNull);
      },
    );
  }

  test('late open request is aborted without sending, then real transport recovers', () async {
    final server = await _Server.start(_Stall.lateOpen);
    addTearDown(server.close);
    final repo = _Repository();
    final client = _LateOpenClient(server.client());
    final service = await _service(repo, client);
    addTearDown(service.dispose);
    final flight = service.syncNow();
    await client.opened.future;
    await flight;
    expect(service.error, 'connection_timeout');
    expect(repo.pending, hasLength(1));
    expect(server.receivedRequests, 0);
    client.release.complete();
    await server.firstPeerClosed.future.timeout(const Duration(seconds: 2));
    expect(server.receivedRequests, 0);
    await service.syncNow(force: true);
    expect(service.error, isNull);
    expect(repo.pending, isEmpty);
    expect(service.lastSync, isNotNull);
  });
}
