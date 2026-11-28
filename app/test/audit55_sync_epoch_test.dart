import 'dart:async';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/sync/sync_service.dart';

class _Repository implements SyncRepository {
  final pending = <Map<String, dynamic>>[];
  String? pairingGeneration;
  Map<String, dynamic>? finishedWorkspace;
  final downloaded = <Map<String, dynamic>>[];
  @override
  int cursor = 0;
  @override
  int get pendingCount => pending.length;
  @override
  String get generationId => 'initial';
  @override
  String? get pendingRemoteGeneration => null;
  @override
  String? get pendingPairingGeneration => pairingGeneration;
  @override
  Future<void> preparePairingWorkspace(Map<String, dynamic> workspace) async {}
  @override
  Future<void> finishPairingWorkspace(Map<String, dynamic> workspace) async {
    finishedWorkspace = workspace;
    pairingGeneration = null;
  }

  @override
  Future<List<Map<String, dynamic>>> pendingEvents({int limit = 50}) async =>
      pending.take(limit).toList();
  @override
  Future<void> acknowledgeEvents(List<String> ids) async =>
      pending.removeWhere((event) => ids.contains(event['event_id']));
  @override
  Future<void> mergeRemoteEvents(
    List<Map<String, dynamic>> events,
    int value, {
    Map<String, dynamic>? workspace,
  }) async {
    downloaded.addAll(events);
    cursor = value;
  }
}

// Only quarantine writes are parked. Credential persistence remains independent,
// as it is when a user re-pairs while the old flight is saving diagnostics.
class _Storage extends FlutterSecureStorage {
  final writingRejected = Completer<void>();
  final releaseRejected = Completer<void>();
  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (key.contains('.rejected.')) {
      if (!writingRejected.isCompleted) writingRejected.complete();
      await releaseRejected.future;
    }
  }

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => null;
}

class _LifecycleStorage extends FlutterSecureStorage {
  final values = <String, String>{};
  final writeStarted = Completer<void>(), releaseWrite = Completer<void>();
  final readStarted = Completer<void>(), releaseRead = Completer<void>();
  bool holdWrite = false, holdOldRejectedRead = false;
  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (holdWrite) {
      holdWrite = false;
      writeStarted.complete();
      await releaseWrite.future;
    }
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => values.remove(key);
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    final value = values[key];
    if (holdOldRejectedRead && key.contains('.rejected.old-space.')) {
      readStarted.complete();
      await releaseRead.future;
    }
    return value;
  }
}

DeviceCredentials _credentials(String workspace) => DeviceCredentials(
  deviceId: 'synthetic-device',
  token: (workspace == 'old-space' ? 'a' : 'b') * 64,
  endpoint: 'https://isolated.test',
  workspaceId: workspace,
);

SyncHttpReply _reply(Map<String, dynamic> value, {int status = 200}) =>
    SyncHttpReply(status, {'protocol': syncProtocol, ...value});

SyncHttpReply _emptyPage() => _reply({
  'events': [],
  'cursor': 0,
  'has_more': false,
  'workspace': {
    'workspace_id': 'new-space',
    'generation_id': 'initial',
    'revision': 1,
    'config': {},
  },
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test(
    'late old-identity transport failure cannot back off a new pairing',
    () async {
      final requested = Completer<void>();
      final oldReply = Completer<SyncHttpReply>();
      var requests = 0;
      final service = SyncService(
        repository: _Repository(),
        request: (method, uri, headers, body) {
          requests++;
          if (requests == 1) {
            requested.complete();
            return oldReply.future;
          }
          return Future.value(_emptyPage());
        },
      );
      addTearDown(service.dispose);
      await service.installCredentials(_credentials('old-space'));
      final oldFlight = service.syncNow();
      await requested.future;
      await service.installCredentials(_credentials('new-space'));
      oldReply.completeError(
        const SocketException('synthetic connection closed'),
      );
      await oldFlight;
      expect(service.error, isNull);
      expect(service.lastSync, isNull);
      await service.syncNow();
      expect(
        requests,
        2,
        reason: 'old failure must not set the new identity backoff',
      );
      expect(service.lastSync, isNotNull);
    },
  );

  test(
    'quarantine continuation cannot send an old batch with new credentials',
    () async {
      final storage = _Storage();
      final repository = _Repository()
        ..pending.addAll([
          {'event_id': 'old-first'},
          {'event_id': 'old-second'},
        ]);
      final authorizations = <String>[];
      final service = SyncService(
        repository: repository,
        storage: storage,
        request: (method, uri, headers, body) async {
          authorizations.add(headers['authorization']!);
          return _reply({'error': 'invalid_event'}, status: 400);
        },
      );
      addTearDown(service.dispose);
      await service.installCredentials(_credentials('old-space'));
      final oldFlight = service.syncNow();
      await storage.writingRejected.future;
      await service.installCredentials(_credentials('new-space'));
      storage.releaseRejected.complete();
      await oldFlight;
      expect(authorizations, hasLength(2));
      expect(
        authorizations.every((value) => value == 'Bearer ${'a' * 64}'),
        isTrue,
      );
      expect(repository.pendingCount, 2);
      expect(service.rejectedEvents, isEmpty);
      expect(service.workspace, isNull);
      expect(service.error, isNull);
    },
  );

  test('a newer workspace observation cannot finish pairing with an older final page', () async {
    final repository = _Repository()..pairingGeneration = 'initial';
    final firstRequested = Completer<void>();
    final firstPage = Completer<SyncHttpReply>();
    final catchupPage = Completer<SyncHttpReply>();
    var downloads = 0;
    final newerWorkspace = {
      'workspace_id': 'new-space',
      'generation_id': 'restored',
      'revision': 2,
      'config': <String, dynamic>{},
    };
    final service = SyncService(
      repository: repository,
      request: (method, uri, headers, body) async {
        if (uri.path == '/v1/workspace') {
          return _reply({'workspace': newerWorkspace});
        }
        downloads++;
        if (downloads == 1) {
          firstRequested.complete();
          return firstPage.future;
        }
        return catchupPage.future;
      },
    );
    addTearDown(service.dispose);
    await service.installCredentials(_credentials('new-space'));
    final flight = service.syncNow();
    await firstRequested.future;
    await service.fetchWorkspace();
    firstPage.complete(_emptyPage());
    await Future<void>.delayed(Duration.zero);
    expect(repository.pairingGeneration, 'initial');
    expect(repository.finishedWorkspace, isNull);
    expect(downloads, 2);
    catchupPage.complete(
      _reply({
        'workspace': newerWorkspace,
        'events': [
          {'event_id': 'restored-answer', 'seq': 1},
        ],
        'cursor': 1,
        'has_more': false,
      }),
    );
    await flight;
    expect(repository.downloaded.single['event_id'], 'restored-answer');
    expect(repository.cursor, 1);
    expect(repository.finishedWorkspace!['generation_id'], 'restored');
    expect(repository.pairingGeneration, isNull);
    expect(service.workspace!['revision'], 2);
    expect(service.error, isNull);
  });

  test('generation publication uploads its pending history before the workspace becomes visible', () async {
    final repository = _Repository()
      ..pending.add({'event_id': 'restored-history'});
    final requests = <String>[];
    final service = SyncService(
      repository: repository,
      request: (method, uri, headers, body) async {
        requests.add('$method ${uri.path}');
        if (method == 'POST') {
          return _reply({
            'event_ids': ['restored-history'],
          });
        }
        if (method == 'PUT') {
          expect(repository.pending, isEmpty);
          return _reply({
            'workspace': {
              'workspace_id': 'new-space',
              'generation_id': 'initial',
              'revision': 2,
              'config': <String, dynamic>{},
            },
          });
        }
        return _emptyPage();
      },
    );
    addTearDown(service.dispose);
    await service.installCredentials(_credentials('new-space'));
    await service.registerGeneration('initial', expectedRevision: 1);
    expect(requests, ['POST /v1/events', 'PUT /v1/workspace']);
    expect(service.workspace!['revision'], 2);
  });

  test(
    'restore-point preflight cannot publish an old manifest into a new pairing',
    () async {
      final requested = Completer<void>();
      final oldReply = Completer<SyncHttpReply>();
      final publications = <String>[];
      final service = SyncService(
        repository: _Repository(),
        request: (method, uri, headers, body) {
          if (uri.path == '/v1/events') {
            requested.complete();
            return oldReply.future;
          }
          publications.add(headers['authorization']!);
          return Future.value(_reply({}));
        },
      );
      addTearDown(service.dispose);
      await service.installCredentials(_credentials('old-space'));
      final publishing = service.createRestorePoint(
        pointId: 'old-point',
        generationId: 'initial',
        sourceEventId: 'test-source',
      );
      final failed = expectLater(publishing, throwsA(isA<Exception>()));
      await requested.future;
      await service.installCredentials(_credentials('new-space'));
      oldReply.complete(_emptyPage());
      await failed;
      expect(publications, isEmpty);
      expect(service.error, isNull);
      expect(service.workspace, isNull);
    },
  );

  test(
    'repeated old final pages retain the pairing marker and stop retrying',
    () async {
      final repository = _Repository()..pairingGeneration = 'initial';
      var downloads = 0;
      final service = SyncService(
        repository: repository,
        request: (method, uri, headers, body) async {
          if (uri.path == '/v1/workspace') {
            return _reply({
              'workspace': {
                'workspace_id': 'new-space',
                'generation_id': 'restored',
                'revision': 2,
                'config': <String, dynamic>{},
              },
            });
          }
          downloads++;
          return _emptyPage();
        },
      );
      addTearDown(service.dispose);
      await service.installCredentials(_credentials('new-space'));
      await service.fetchWorkspace();
      await service.syncNow();
      expect(downloads, 2);
      expect(service.error, 'workspace_history_incomplete');
      expect(repository.pairingGeneration, 'initial');
      expect(repository.finishedWorkspace, isNull);
      expect(repository.cursor, 0);
      expect(service.workspace!['revision'], 2);
    },
  );

  test('publication shares a pending upload and can finish before a parked download', () async {
    final repository = _Repository()
      ..pending.add({'event_id': 'pending-history'});
    final uploadStarted = Completer<void>();
    final uploadReply = Completer<SyncHttpReply>(),
        downloadReply = Completer<SyncHttpReply>();
    var uploads = 0;
    final remote = {
      'workspace_id': 'new-space',
      'generation_id': 'initial',
      'revision': 2,
      'config': <String, dynamic>{},
    };
    final service = SyncService(
      repository: repository,
      request: (method, uri, headers, body) async {
        if (method == 'POST') {
          uploads++;
          uploadStarted.complete();
          return uploadReply.future;
        }
        if (method == 'PUT') return _reply({'workspace': remote});
        return downloadReply.future;
      },
    );
    addTearDown(service.dispose);
    await service.installCredentials(_credentials('new-space'));
    final syncing = service.syncNow();
    await uploadStarted.future;
    final publishing = service.registerGeneration(
      'initial',
      expectedRevision: 1,
    );
    uploadReply.complete(
      _reply({
        'event_ids': ['pending-history'],
      }),
    );
    await publishing;
    expect(uploads, 1);
    expect(repository.pending, isEmpty);
    expect(service.syncing, isTrue);
    downloadReply.complete(
      _reply({
        'workspace': remote,
        'events': [],
        'cursor': 0,
        'has_more': false,
      }),
    );
    await syncing;
    expect(service.error, isNull);
  });

  test(
    'a later unpair wins over a parked credential write in memory and storage',
    () async {
      final storage = _LifecycleStorage();
      var requests = 0;
      final service = SyncService(
        repository: _Repository(),
        storage: storage,
        request: (method, uri, headers, body) async {
          requests++;
          return _emptyPage();
        },
      );
      addTearDown(service.dispose);
      await service.installCredentials(_credentials('old-space'));
      storage.holdWrite = true;
      final installing = service.installCredentials(_credentials('new-space'));
      final cancelled = expectLater(installing, throwsA(isA<Exception>()));
      await storage.writeStarted.future;
      await service.syncNow(force: true);
      expect(requests, 0);
      final unpairing = service.unpairLocal();
      storage.releaseWrite.complete();
      await cancelled;
      await unpairing;
      expect(service.paired, isFalse);
      expect(storage.values.keys, ['shici.sync.device.v1.last_scope.v1']);
      expect(
        storage.values.values.single,
        isNot(contains('"token"')),
        reason: 'Revocation retains scope without retaining a credential.',
      );
      await service.initialize();
      expect(service.paired, isFalse);
      expect(service.error, isNull);
    },
  );

  test('late quarantine read from a replaced identity cannot contaminate the new identity', () async {
    final storage = _LifecycleStorage()
      ..values['shici.sync.device.v1.rejected.old-space.synthetic-device'] =
          '{"old-rejected":"invalid_event"}'
      ..holdOldRejectedRead = true;
    final service = SyncService(
      repository: _Repository(),
      storage: storage,
      request: (method, uri, headers, body) async => _reply({
        'workspace': {
          'workspace_id': 'new-space',
          'generation_id': 'initial',
          'revision': 5,
          'config': <String, dynamic>{},
        },
      }),
    );
    addTearDown(service.dispose);
    final installing = service.installCredentials(_credentials('old-space'));
    final cancelled = expectLater(installing, throwsA(isA<Exception>()));
    await storage.readStarted.future;
    await service.installCredentials(_credentials('new-space'));
    await service.fetchWorkspace();
    storage.releaseRead.complete();
    await cancelled;
    expect(service.credentials!.workspaceId, 'new-space');
    expect(service.rejectedEvents, isEmpty);
    expect(service.workspace!['revision'], 5);
    expect(service.error, isNull);
  });

  for (final updateRequired in [false, true]) {
    test(
      'publication preflight rejects ${updateRequired ? 'update required' : 'unpaired'} state',
      () async {
        var requests = 0;
        final service = SyncService(
          repository: _Repository(),
          request: (method, uri, headers, body) async {
            requests++;
            return _emptyPage();
          },
        );
        addTearDown(service.dispose);
        if (updateRequired) {
          await service.installCredentials(_credentials('new-space'));
          service.needsUpdate = true;
        }
        await expectLater(
          service.registerGeneration('initial', expectedRevision: 1),
          throwsA(isA<SyncApiException>()),
        );
        await expectLater(
          service.createRestorePoint(
            pointId: 'synthetic',
            generationId: 'initial',
            sourceEventId: 'test-source',
          ),
          throwsA(isA<SyncApiException>()),
        );
        expect(requests, 0);
      },
    );
  }
}
