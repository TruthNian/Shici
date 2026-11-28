import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/sync/sync_service.dart';

import 'domain_repository_test.dart' show makeWord;

const _credentialKey = 'shici.sync.device.v1';
const _pendingKey = '$_credentialKey.pending_claim.v1';
const _workspace = {
  'workspace_id': 'identity-space',
  'generation_id': 'cloud-restored',
  'revision': 3,
  'config': <String, dynamic>{},
};

DeviceCredentials _credentials(String id) => DeviceCredentials(
  deviceId: id,
  token: 'a' * 64,
  endpoint: 'https://isolated.test',
  workspaceId: 'identity-space',
);

SyncHttpReply _reply(Map<String, dynamic> value) =>
    SyncHttpReply(200, {'protocol': syncProtocol, ...value});

SyncHttpReply _state(String id, int sequence) => _reply({
  'device_id': id,
  'device_seq': sequence,
  'workspace': _workspace,
  'capabilities': {'device_sequence_recovery': true},
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final apps = <AppController>[];

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'xyz.luan/audioplayers.global',
      'xyz.luan/audioplayers.global/events',
    ]) {
      messenger.setMockMethodCallHandler(
        MethodChannel(name),
        (_) async => null,
      );
    }
    messenger.setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers'),
      (call) async {
        if (call.method == 'create') {
          final id = (call.arguments as Map)['playerId'];
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$id'),
            (_) async => null,
          );
        }
        return null;
      },
    );
    root = await Directory.systemTemp.createTemp('shici-startup-identity-v58-');
  });
  tearDown(() async {
    for (final app in apps) {
      if (!app.repo.isClosed) app.dispose();
    }
    apps.clear();
    await root.delete(recursive: true);
  });

  Future<AppController> open(
    String path,
    SyncRequest request, {
    String? deviceId,
  }) async {
    final repo = await AppRepository.init(
      '${root.path}/$path/db',
      '${root.path}/$path/content',
      deviceId: deviceId,
      deferContentBootstrap: true,
    );
    final app = AppController.forTesting(repo, syncRequest: request);
    apps.add(app);
    return app;
  }

  test(
    'bootstrap identity is recovered before legacy content or any local event',
    () async {
      final content = Directory('${root.path}/seeded/content');
      await content.create(recursive: true);
      await File('${content.path}/words.json').writeAsString(
        jsonEncode({
          'version': 'legacy-v1',
          'words': [makeWord(0).toJson()],
        }),
      );
      final requested = Completer<void>();
      final response = Completer<SyncHttpReply>();
      final app = await open('seeded', (method, uri, headers, body) async {
        expect(method, 'GET');
        expect(uri.path, '/v1/device-state');
        requested.complete();
        return response.future;
      });
      final repo = app.repo;
      expect(repo.words, isEmpty);
      final startup = app.initializeStartupIdentity(
        seed: _credentials('cloud-device'),
      );
      await requested.future;
      expect(repo.deviceId, 'cloud-device');
      expect(repo.pendingDeviceSequenceRecovery, 'cloud-device');
      expect(repo.hasStoredEvents, isFalse);
      expect(
        () => repo.setSetting('group_size', 4, shared: true),
        throwsStateError,
      );
      await expectLater(repo.loadBootstrapContent(), throwsStateError);
      response.complete(_state('cloud-device', 80));
      expect(await startup, isTrue);
      expect(repo.pendingDeviceSequenceRecovery, isNull);
      expect(repo.pendingPairingGeneration, 'cloud-restored');
      await repo.loadBootstrapContent();
      expect(repo.contentVersion, 'legacy-v1');
      repo.setSetting('group_size', 4, shared: true);
      expect(repo.allEvents().single.deviceSeq, 81);
      expect(() => repo.createSession(), throwsStateError);
    },
  );

  test('failed empty-profile recovery remains write blocked across restart and retries safely', () async {
    final failed = await open('retry', (method, uri, headers, body) async {
      throw const SocketException('isolated offline startup');
    });
    await expectLater(
      failed.initializeStartupIdentity(seed: _credentials('recovered-device')),
      throwsA(anything),
    );
    expect(failed.repo.pendingDeviceSequenceRecovery, 'recovered-device');
    expect(failed.repo.hasStoredEvents, isFalse);
    failed.dispose();

    final restarted = await open('retry', (method, uri, headers, body) async {
      expect(method, 'GET');
      expect(uri.path, '/v1/device-state');
      return _state('recovered-device', 55);
    });
    expect(restarted.repo.pendingDeviceSequenceRecovery, 'recovered-device');
    expect(
      () => restarted.repo.setSetting('group_size', 4, shared: true),
      throwsStateError,
    );
    expect(await restarted.initializeStartupIdentity(), isFalse);
    expect(restarted.repo.pendingDeviceSequenceRecovery, isNull);
    restarted.repo.setSetting('group_size', 4, shared: true);
    expect(restarted.repo.allEvents().single.deviceSeq, 56);
  });

  test('a durable pending claim completes before recovering the empty-profile sequence', () async {
    FlutterSecureStorage.setMockInitialValues({
      _pendingKey: jsonEncode({
        'claim_id': 'retained-claim',
        'code': '0123456789ABCDEF',
        'name': 'isolated device',
        'device_id': 'pending-device',
        'device_token': 'b' * 64,
        'endpoint': 'https://isolated.test',
        'workspace_id': 'identity-space',
      }),
    });
    final calls = <String>[];
    final app = await open('pending', (method, uri, headers, body) async {
      calls.add('$method ${uri.path}');
      if (uri.path == '/health') {
        return _reply({
          'capabilities': {'pairing_claim_idempotency': true},
        });
      }
      if (uri.path == '/v1/pair/claim') {
        expect(body!['device_id'], 'pending-device');
        return _reply({
          'device_id': body['device_id'],
          'token': body['device_token'],
          'workspace': _workspace,
        });
      }
      expect(uri.path, '/v1/device-state');
      return _state('pending-device', 120);
    });
    expect(await app.initializeStartupIdentity(), isFalse);
    expect(calls, [
      'GET /health',
      'POST /v1/pair/claim',
      'GET /v1/device-state',
    ]);
    expect(app.sync.hasPendingPairing, isFalse);
    expect(app.repo.pendingDeviceSequenceRecovery, isNull);
    expect(app.repo.pendingPairingGeneration, 'cloud-restored');
    app.repo.setSetting('group_size', 4, shared: true);
    expect(app.repo.allEvents().single.deviceSeq, 121);
    expect(await const FlutterSecureStorage().read(key: _pendingKey), isNull);
  });

  test('existing local history remains offline and mismatched credentials are retained', () async {
    final saved = _credentials('other-cloud-device');
    FlutterSecureStorage.setMockInitialValues({
      _credentialKey: jsonEncode(saved.toJson()),
    });
    var requests = 0;
    final app = await open('existing', (method, uri, headers, body) async {
      requests++;
      throw StateError('Existing profiles must not need startup networking');
    }, deviceId: 'local-history-device');
    app.repo.setSetting('group_size', 4, shared: true);
    final original = app.repo.allEvents().single.encode();
    expect(await app.initializeStartupIdentity(), isFalse);
    expect(requests, 0);
    expect(app.repo.deviceId, 'local-history-device');
    expect(app.repo.pendingDeviceSequenceRecovery, isNull);
    expect(app.sync.error, 'device_identity_mismatch');
    expect(app.sync.credentials!.toJson(), saved.toJson());
    expect(
      await const FlutterSecureStorage().read(key: _credentialKey),
      jsonEncode(saved.toJson()),
    );
    expect(app.repo.allEvents().single.encode(), original);
    app.repo.setSetting('group_size', 3, shared: true);
    expect(app.repo.allEvents().last.deviceSeq, 2);
  });

  test('a recovery marker takes precedence over existing events and rejects a different credential identity', () async {
    final initial = await open('marked-history', (
      method,
      uri,
      headers,
      body,
    ) async {
      throw StateError('No networking before the restart');
    });
    initial.repo.beginDeviceSequenceRecovery('marked-device');
    // Model a previously merged prefix surviving a crash before the watermark
    // response. A marker remains authoritative even when the DB is not empty.
    final original = LearningEvent(
      eventId: 'surviving-own-answer',
      deviceId: 'marked-device',
      deviceSeq: 45,
      generationId: 'initial',
      type: 'answer',
      utc: DateTime.utc(2026, 11, 20),
      learningDay: '2026-11-20',
      payload: {
        'word_id': 'w0',
        'sense_id': 's0',
        'kind': 'meaning',
        'outcome': 'independent',
        'scoring_version': 1,
      },
    );
    initial.repo.mergeRemoteEvents([original.toJson()], 1);
    initial.dispose();
    FlutterSecureStorage.setMockInitialValues({
      _credentialKey: jsonEncode(_credentials('wrong-device').toJson()),
    });
    var requests = 0;
    final restarted = await open('marked-history', (
      method,
      uri,
      headers,
      body,
    ) async {
      requests++;
      return _state('marked-device', 90);
    });
    await expectLater(
      restarted.initializeStartupIdentity(),
      throwsA(
        isA<StartupIdentityRecoveryException>().having(
          (error) => error.cause,
          'cause',
          isA<StateError>(),
        ),
      ),
    );
    expect(requests, 0);
    expect(restarted.repo.deviceId, 'marked-device');
    expect(restarted.repo.pendingDeviceSequenceRecovery, 'marked-device');
    expect(restarted.sync.credentials!.deviceId, 'wrong-device');
    FlutterSecureStorage.setMockInitialValues({
      _credentialKey: jsonEncode(_credentials('marked-device').toJson()),
    });
    await restarted.initializeStartupIdentity();
    expect(requests, 1);
    expect(restarted.repo.pendingDeviceSequenceRecovery, isNull);
    expect(restarted.repo.allEvents().single.encode(), original.encode());
    restarted.repo.setSetting('group_size', 4, shared: true);
    expect(restarted.repo.allEvents().last.deviceSeq, 91);
  });

  test('an existing same-id pending claim keeps its token ahead of an old bootstrap', () async {
    final seed = _credentials('pending-history-device');
    final claimed = Completer<SyncHttpReply>();
    final requested = Completer<void>();
    final consumed = Completer<void>();
    final app = await open('pending-history', (
      method,
      uri,
      headers,
      body,
    ) async {
      if (uri.path == '/health') {
        return _reply({
          'capabilities': {'pairing_claim_idempotency': true},
        });
      }
      expect(uri.path, '/v1/pair/claim');
      expect(body!['device_token'], 'b' * 64);
      requested.complete();
      return claimed.future;
    }, deviceId: seed.deviceId);
    app.repo.setSetting('group_size', 4, shared: true);
    FlutterSecureStorage.setMockInitialValues({
      _credentialKey: jsonEncode(seed.toJson()),
      _pendingKey: jsonEncode({
        'claim_id': 'pending-history-claim',
        'code': '0123456789ABCDEF',
        'name': 'isolated device',
        'device_id': seed.deviceId,
        'device_token': 'b' * 64,
        'previous_token': seed.token,
        'endpoint': seed.endpoint,
        'workspace_id': seed.workspaceId,
      }),
    });
    expect(
      await app.initializeStartupIdentity(
        seed: seed,
        consumeBootstrap: () async {
          consumed.complete();
        },
      ),
      isFalse,
    );
    await requested.future;
    expect(app.sync.hasPendingPairing, isTrue);
    expect(
      await const FlutterSecureStorage().read(key: _pendingKey),
      isNotNull,
    );
    expect(consumed.isCompleted, isFalse);
    claimed.complete(
      _reply({
        'device_id': seed.deviceId,
        'token': 'b' * 64,
        'workspace': _workspace,
      }),
    );
    await consumed.future;
    expect(app.sync.credentials!.token, 'b' * 64);
    expect(app.sync.hasPendingPairing, isFalse);
    expect(app.repo.allEvents(), hasLength(1));
  });

  test('revoked credentials and expired pending codes can reconnect the same startup identity', () async {
    for (final expiredClaim in [false, true]) {
      final id = expiredClaim ? 'expired-claim-device' : 'revoked-device';
      final credential = _credentials(id);
      FlutterSecureStorage.setMockInitialValues({
        if (!expiredClaim) _credentialKey: jsonEncode(credential.toJson()),
        if (expiredClaim)
          _pendingKey: jsonEncode({
            'claim_id': 'expired-startup-claim',
            'code': '0000000000000000',
            'name': 'old claim',
            'device_id': id,
            'device_token': 'b' * 64,
            'endpoint': credential.endpoint,
            'workspace_id': credential.workspaceId,
          }),
      });
      var reconnected = false;
      final calls = <String>[];
      final app = await open(id, (method, uri, headers, body) async {
        calls.add('$method ${uri.path}');
        if (uri.path == '/health') {
          return _reply({
            'capabilities': {'pairing_claim_idempotency': true},
          });
        }
        if (uri.path == '/v1/pair/claim') {
          if (body!['code'] == '0000000000000000') {
            return const SyncHttpReply(404, {
              'protocol': syncProtocol,
              'error': 'pair_code_expired',
            });
          }
          expect(body['code'], '0123456789ABCDEF');
          expect(body['device_id'], id);
          expect(body['name'], '重新连接设备');
          reconnected = true;
          return _reply({
            'device_id': body['device_id'],
            'token': body['device_token'],
            'workspace': _workspace,
          });
        }
        expect(method, 'GET');
        expect(uri.path, '/v1/device-state');
        return reconnected
            ? _state(id, 200)
            : const SyncHttpReply(401, {
                'protocol': syncProtocol,
                'error': 'device_revoked',
              });
      });
      await expectLater(
        app.initializeStartupIdentity(),
        throwsA(
          isA<StartupIdentityRecoveryException>().having(
            (error) => error.cause,
            'cause',
            isA<SyncApiException>(),
          ),
        ),
      );
      expect(app.repo.pendingDeviceSequenceRecovery, id);
      expect(app.repo.hasStoredEvents, isFalse);
      await app.initializeStartupIdentity(
        startupPairingCode: '0123456789ABCDEF',
        startupDeviceName: '重新连接设备',
      );
      expect(app.repo.deviceId, id);
      expect(app.sync.credentials!.deviceId, id);
      expect(app.repo.pendingDeviceSequenceRecovery, isNull);
      expect(app.sync.hasPendingPairing, isFalse);
      expect(calls, isNot(contains('POST /v1/events')));
      app.repo.setSetting('group_size', 4, shared: true);
      expect(app.repo.allEvents().single.deviceSeq, 201);
      app.dispose();
    }
  });
}
