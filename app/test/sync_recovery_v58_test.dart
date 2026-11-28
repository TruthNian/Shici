import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/sync/sync_service.dart';

import 'sync_platform_test.dart' show MemoryRepo, reply, wire;

const _endpoint = 'https://isolated.test';
const _pendingKey = 'shici.sync.device.v1.pending_claim.v1';
const _rejectedKey = 'shici.sync.device.v1.rejected.qa.recovery-device';
const _workspace = {
  'workspace_id': 'qa',
  'generation_id': 'restored',
  'revision': 4,
  'config': <String, dynamic>{},
};
const _capabilities = {
  'pairing_claim_idempotency': true,
  'recovery_payload_bytes': 524288,
  'history_single_payload_bytes': 589824,
};

SyncHttpReply _page(MemoryRepo repo, {bool capability = false}) => reply({
  'events': [],
  'cursor': repo.cursor,
  'has_more': false,
  'workspace': _workspace,
  if (capability) 'capabilities': _capabilities,
});

SyncHttpReply _claimed(Map<String, dynamic> body) => reply({
  'device_id': body['device_id'],
  'token': body['device_token'],
  'workspace': _workspace,
});

Future<String?> _pending() =>
    const FlutterSecureStorage().read(key: _pendingKey);

Future<void> _install(SyncService service) => service.installCredentials(
  DeviceCredentials(
    deviceId: 'recovery-device',
    token: 'a' * 64,
    endpoint: _endpoint,
    workspaceId: 'qa',
  ),
);

class _FailingStorage extends FlutterSecureStorage {
  bool failCredentialWrite = true;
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
  }) {
    if (failCredentialWrite && key == 'shici.sync.device.v1') {
      throw const FileSystemException('isolated credential write failure');
    }
    return super.write(key: key, value: value);
  }
}

class _RecreatedProfile extends MemoryRepo {
  String get deviceId => 'new-local-device';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('a consumed claim with a lost reply resumes after restart with the same candidate', () async {
    final repo = MemoryRepo()..cursor = 17;
    Map<String, dynamic>? firstClaim;
    final completed = Completer<void>();
    var loseReply = true;
    Future<SyncHttpReply> request(
      String method,
      Uri uri,
      Map<String, String> headers,
      Map<String, dynamic>? body,
    ) async {
      if (uri.path == '/health') return reply({'capabilities': _capabilities});
      if (uri.path == '/v1/pair/claim') {
        final persisted = jsonDecode((await _pending())!) as Map;
        expect(persisted['claim_id'], body!['claim_id']);
        expect(persisted['device_token'], body['device_token']);
        expect(
          RegExp(r'^[a-f0-9]{64}$').hasMatch(body['device_token'] as String),
          isTrue,
        );
        firstClaim ??= Map<String, dynamic>.from(body);
        expect(body, firstClaim);
        if (loseReply) throw TimeoutException('isolated lost response');
        return _claimed(body);
      }
      if (!completed.isCompleted) completed.complete();
      expect(uri.queryParameters['after'], '17');
      return _page(repo);
    }

    final first = SyncService(repository: repo, request: request);
    await expectLater(
      first.claimPairing(
        '0123-4567-89AB-CDEF',
        'device',
        endpoint: _endpoint,
        deviceId: 'recovery-device',
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(first.hasPendingPairing, isTrue);
    expect(first.paired, isFalse);
    expect(repo.preparedWorkspace, isNull);
    first.dispose();
    loseReply = false;
    final restarted = SyncService(repository: repo, request: request);
    addTearDown(restarted.dispose);
    await restarted.initialize();
    await completed.future;
    await restarted.syncNow();
    expect(restarted.credentials!.token, firstClaim!['device_token']);
    expect(restarted.hasPendingPairing, isFalse);
    expect(await _pending(), isNull);
    expect(repo.generationId, 'restored');
    expect(repo.cursor, 17);
  });

  test('credential persistence failure keeps the consumed claim and durable join marker retryable', () async {
    final repo = MemoryRepo();
    final storage = _FailingStorage();
    final claims = <Map<String, dynamic>>[];
    final service = SyncService(
      repository: repo,
      storage: storage,
      request: (method, uri, headers, body) async {
        if (uri.path == '/health') {
          return reply({'capabilities': _capabilities});
        }
        if (uri.path == '/v1/pair/claim') {
          claims.add(Map<String, dynamic>.from(body!));
          return _claimed(body);
        }
        return _page(repo);
      },
    );
    addTearDown(service.dispose);
    await expectLater(
      service.claimPairing(
        '0123456789ABCDEF',
        'device',
        endpoint: _endpoint,
        deviceId: 'recovery-device',
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(repo.pendingPairingGeneration, 'restored');
    expect(service.hasPendingPairing, isTrue);
    expect(await _pending(), isNotNull);
    storage.failCredentialWrite = false;
    await service.resumePendingPairing();
    await service.syncNow();
    expect(claims, hasLength(2));
    expect(claims[1], claims[0]);
    expect(service.paired, isTrue);
    expect(service.hasPendingPairing, isFalse);
    expect(repo.pendingPairingGeneration, isNull);
  });

  test('an old worker cannot consume a recovery claim and a late reply cannot replace newer credentials', () async {
    final repo = MemoryRepo()..cursor = 9;
    var posts = 0;
    final unsupported = SyncService(
      repository: repo,
      request: (method, uri, headers, body) async {
        if (method == 'POST') posts++;
        return reply({});
      },
    );
    await expectLater(
      unsupported.claimPairing(
        '0123456789ABCDEF',
        'device',
        endpoint: _endpoint,
        deviceId: 'recovery-device',
      ),
      throwsA(isA<SyncApiException>()),
    );
    expect(posts, 0);
    expect(unsupported.hasPendingPairing, isTrue);
    unsupported.dispose();

    final received = Completer<void>();
    final response = Completer<SyncHttpReply>();
    late Map<String, dynamic> oldClaim;
    final service = SyncService(
      repository: repo,
      request: (method, uri, headers, body) async {
        if (uri.path == '/health') {
          return reply({'capabilities': _capabilities});
        }
        oldClaim = body!;
        received.complete();
        return response.future;
      },
    );
    addTearDown(service.dispose);
    final old = service.claimPairing(
      '0123456789ABCDEF',
      'device',
      endpoint: _endpoint,
      deviceId: 'recovery-device',
    );
    final cancelled = expectLater(old, throwsA(isA<Exception>()));
    await received.future;
    await service.unpairLocal();
    await _install(service);
    response.complete(_claimed(oldClaim));
    await cancelled;
    expect(service.credentials!.token, 'a' * 64);
    expect(service.hasPendingPairing, isFalse);
    expect(repo.preparedWorkspace, isNull);
    expect(repo.cursor, 9);
  });

  test('restore-point pages are complete and malformed or cyclic cursors fail visibly', () async {
    var mode = 'complete';
    final requests = <String?>[];
    final service = SyncService(
      repository: MemoryRepo(),
      request: (method, uri, headers, body) async {
        final after = uri.queryParameters['after'];
        requests.add(after);
        if (mode == 'missing') return reply({'points': []});
        return reply({
          'points': [
            {'point_id': after == null ? 'point-a' : 'point-b'},
          ],
          'has_more': mode == 'cycle' || after == null,
          'next_cursor': mode == 'cycle' || after == null
              ? 'opaque +/游标'
              : null,
        });
      },
    );
    addTearDown(service.dispose);
    await _install(service);
    expect(
      (await service.listRestorePoints()).map((point) => point['point_id']),
      ['point-a', 'point-b'],
    );
    expect(requests, [null, 'opaque +/游标']);
    mode = 'cycle';
    requests.clear();
    await expectLater(
      service.listRestorePoints(),
      throwsA(isA<FormatException>()),
    );
    expect(requests, hasLength(2));
    mode = 'missing';
    await expectLater(
      service.listRestorePoints(),
      throwsA(isA<FormatException>()),
    );
  });

  test(
    '401 retains durable local state and a same-scope re-pair recovers it',
    () async {
      final event = {...wire('offline-answer'), 'device_id': 'recovery-device'};
      final original = jsonEncode(event);
      final repo = MemoryRepo()
        ..cursor = 23
        ..pending.add(event);
      var expired = true;
      final service = SyncService(
        repository: repo,
        request: (method, uri, headers, body) async {
          if (uri.path == '/health') {
            return reply({'capabilities': _capabilities});
          }
          if (uri.path == '/v1/pair/claim') {
            expired = false;
            return _claimed(body!);
          }
          if (expired) return reply({'error': 'unauthorized'}, status: 401);
          if (method == 'POST') {
            expect(jsonEncode((body!['events'] as List).single), original);
            return reply({
              'event_ids': ['offline-answer'],
            });
          }
          return _page(repo);
        },
      );
      addTearDown(service.dispose);
      await _install(service);
      await service.syncNow();
      expect(service.needsPairing, isTrue);
      expect(service.paired, isTrue);
      expect(repo.cursor, 23);
      expect(jsonEncode(repo.pending.single), original);
      await service.claimPairing(
        '0123456789ABCDEF',
        'device',
        endpoint: _endpoint,
        deviceId: 'recovery-device',
      );
      await service.syncNow();
      expect(service.needsPairing, isFalse);
      expect(service.error, isNull);
      expect(repo.cursor, 23);
      expect(repo.pending, isEmpty);
    },
  );

  test(
    'only newly supported legal single recovery carriers leave quarantine',
    () async {
      final source = {
        ...wire('original-point'),
        'type': 'restore_point',
        'payload': {'blob': 'x' * 524240},
      };
      Map<String, dynamic> carrier(
        String id,
        List<Map<String, dynamic>> events,
      ) => {
        ...wire(id),
        'device_id': 'recovery-device',
        'type': 'history_imported',
        'payload': {'format': 1, 'events': events},
      };
      final good = carrier('valid-carrier', [source]);
      final malformed = carrier('invalid-carrier', [
        {
          'type': 'restore_point',
          'payload': {'blob': 'x' * 140000},
        },
      ]);
      final mixed = carrier('mixed-carrier', [source, wire('another')]);
      final invalidReason = {...good, 'event_id': 'invalid-reason'};
      final repo = MemoryRepo()
        ..pending.addAll([good, malformed, mixed, invalidReason]);
      FlutterSecureStorage.setMockInitialValues({
        _rejectedKey: jsonEncode({
          'valid-carrier': 'event_too_large',
          'invalid-carrier': 'event_too_large',
          'mixed-carrier': 'event_too_large',
          'invalid-reason': 'invalid_history_import',
        }),
      });
      final sent = <String>[];
      final service = SyncService(
        repository: repo,
        request: (method, uri, headers, body) async {
          if (method == 'GET') return _page(repo, capability: true);
          final ids = (body!['events'] as List)
              .map((event) => (event as Map)['event_id'] as String)
              .toList();
          sent.addAll(ids);
          return reply({'event_ids': ids});
        },
      );
      addTearDown(service.dispose);
      await _install(service);
      await service.syncNow();
      expect(sent, ['valid-carrier']);
      expect(service.rejectedEvents.keys.toSet(), {
        'invalid-carrier',
        'mixed-carrier',
        'invalid-reason',
      });
      expect(repo.pending.map((event) => event['event_id']).toSet(), {
        'invalid-carrier',
        'mixed-carrier',
        'invalid-reason',
      });
    },
  );

  test(
    'a pending cloud identity cannot overwrite a recreated local profile',
    () async {
      final repo = _RecreatedProfile()..cursor = 31;
      var requests = 0;
      final service = SyncService(
        repository: RepositorySyncAdapter(repo),
        request: (method, uri, headers, body) async {
          requests++;
          return reply({});
        },
      );
      addTearDown(service.dispose);
      await expectLater(
        service.claimPairing(
          '0123456789ABCDEF',
          'device',
          endpoint: _endpoint,
          deviceId: 'old-cloud-device',
        ),
        throwsA(isA<StateError>()),
      );
      expect(requests, 0);
      expect(service.paired, isFalse);
      expect(service.pendingPairingDeviceId, 'old-cloud-device');
      expect(repo.deviceId, 'new-local-device');
      expect(repo.preparedWorkspace, isNull);
      expect(repo.cursor, 31);
    },
  );

  for (final rejectedReplacement in [true, false]) {
    test(
      'a replacement claim preserves every recoverable candidate (rejected=$rejectedReplacement)',
      () async {
        final repo = MemoryRepo();
        final candidates = <String, Map<String, dynamic>>{};
        final completed = Completer<void>();
        var attempts = 0;
        Future<SyncHttpReply> request(
          String method,
          Uri uri,
          Map<String, String> headers,
          Map<String, dynamic>? body,
        ) async {
          if (uri.path == '/health') {
            return reply({'capabilities': _capabilities});
          }
          if (uri.path == '/v1/pair/claim') {
            attempts++;
            final code = body!['code'] as String;
            final original = candidates.putIfAbsent(
              code,
              () => Map<String, dynamic>.from(body),
            );
            expect(body, original);
            if (attempts == 1 || attempts == 2 && !rejectedReplacement) {
              throw TimeoutException('isolated lost candidate response');
            }
            if (attempts == 2) {
              return reply({'error': 'pairing_unavailable'}, status: 404);
            }
            return _claimed(body);
          }
          if (!completed.isCompleted) completed.complete();
          return _page(repo);
        }

        final first = SyncService(repository: repo, request: request);
        await expectLater(
          first.claimPairing(
            '0123456789ABCDEF',
            'device',
            endpoint: _endpoint,
            deviceId: 'recovery-device',
          ),
          throwsA(isA<TimeoutException>()),
        );
        await expectLater(
          first.claimPairing(
            '1111222233334444',
            'device',
            endpoint: _endpoint,
            deviceId: 'recovery-device',
          ),
          throwsA(isA<Exception>()),
        );
        final persisted = jsonDecode((await _pending())!) as Map;
        final chosenCode = rejectedReplacement
            ? '0123456789ABCDEF'
            : '1111222233334444';
        expect(persisted['code'], chosenCode);
        expect(
          persisted['device_token'],
          candidates[chosenCode]!['device_token'],
        );
        expect(persisted['previous_claims'], hasLength(1));
        final alternative =
            (persisted['previous_claims'] as List).single as Map;
        expect(
          alternative['device_token'],
          candidates[alternative['code']]!['device_token'],
        );
        first.dispose();
        final restarted = SyncService(repository: repo, request: request);
        addTearDown(restarted.dispose);
        await restarted.initialize();
        await completed.future;
        await restarted.syncNow();
        expect(
          restarted.credentials!.token,
          candidates[chosenCode]!['device_token'],
        );
        expect(await _pending(), isNull);
      },
    );
  }

  test('startup can inspect pending identity and restore it without starting event sync', () async {
    final repo = MemoryRepo();
    var requests = 0;
    var fail = true;
    Future<SyncHttpReply> request(
      String method,
      Uri uri,
      Map<String, String> headers,
      Map<String, dynamic>? body,
    ) async {
      requests++;
      if (uri.path == '/health') return reply({'capabilities': _capabilities});
      expect(uri.path, '/v1/pair/claim');
      if (fail) throw TimeoutException('isolated lost response');
      return _claimed(body!);
    }

    final first = SyncService(repository: repo, request: request);
    await expectLater(
      first.claimPairing(
        '0123456789ABCDEF',
        'device',
        endpoint: _endpoint,
        deviceId: 'recovery-device',
      ),
      throwsA(isA<TimeoutException>()),
    );
    first.dispose();
    final before = requests;
    fail = false;
    final restarted = SyncService(repository: repo, request: request);
    addTearDown(restarted.dispose);
    await restarted.initialize(resumePending: false);
    expect(requests, before);
    expect(restarted.pendingPairingDeviceId, 'recovery-device');
    await restarted.resumePendingPairing(syncAfter: false);
    expect(requests, before + 2);
    expect(restarted.paired, isTrue);
    expect(restarted.syncing, isFalse);
    expect(repo.finishedWorkspace, isNull);
  });

  test('device identity state validates its own device sequence and workspace before use', () async {
    var mode = 'valid';
    final service = SyncService(
      repository: MemoryRepo(),
      request: (method, uri, headers, body) async {
        expect(uri.path, '/v1/device-state');
        return reply({
          'device_id': 'recovery-device',
          'device_seq': mode == 'unsafe' ? 9007199254740992 : 765,
          'workspace': {
            ..._workspace,
            if (mode == 'foreign') 'workspace_id': 'another',
          },
        });
      },
    );
    addTearDown(service.dispose);
    await _install(service);
    final state = await service.deviceIdentityState();
    expect(state['device_seq'], 765);
    expect((state['workspace'] as Map)['active_generation'], 'restored');
    mode = 'unsafe';
    await expectLater(
      service.deviceIdentityState(),
      throwsA(isA<FormatException>()),
    );
    mode = 'foreign';
    await expectLater(
      service.deviceIdentityState(),
      throwsA(isA<FormatException>()),
    );
    expect(service.workspace!['workspace_id'], 'qa');
  });

  test(
    'a mismatched stored identity cannot upload or publish local originals',
    () async {
      final repo = _RecreatedProfile()
        ..pending.add(wire('original-local-event'));
      final original = jsonEncode(repo.pending);
      var requests = 0;
      final service = SyncService(
        repository: RepositorySyncAdapter(repo),
        request: (method, uri, headers, body) async {
          requests++;
          return reply({});
        },
      );
      addTearDown(service.dispose);
      await _install(service);
      await service.syncNow(force: true);
      expect(service.needsPairing, isTrue);
      expect(service.error, 'device_identity_mismatch');
      await expectLater(
        service.registerGeneration('initial', expectedRevision: 1),
        throwsA(isA<SyncApiException>()),
      );
      expect(requests, 0);
      expect(jsonEncode(repo.pending), original);
      expect(service.credentials!.deviceId, 'recovery-device');
    },
  );

  test('a near-512 KiB legacy content revision carrier retries without reopening standalone revisions', () async {
    final source = {
      ...wire('legacy-revision'),
      'type': 'content_revision',
      'payload': {'affected_event_ids': <String>[], 'padding': 'x' * 524220},
    };
    final carrier = {
      ...wire('legacy-revision-carrier'),
      'device_id': 'recovery-device',
      'type': 'history_imported',
      'payload': {
        'format': 1,
        'events': [source],
      },
    };
    final standalone = {
      ...source,
      'device_id': 'recovery-device',
      'event_id': 'standalone-revision',
    };
    expect(
      utf8.encode(jsonEncode(source['payload'])).length,
      lessThanOrEqualTo(524288),
    );
    expect(
      utf8.encode(jsonEncode(carrier['payload'])).length,
      greaterThan(524288),
    );
    final repo = MemoryRepo()..pending.addAll([carrier, standalone]);
    final encoded = jsonEncode(carrier);
    FlutterSecureStorage.setMockInitialValues({
      _rejectedKey: jsonEncode({
        'legacy-revision-carrier': 'event_too_large',
        'standalone-revision': 'event_too_large',
      }),
    });
    var uploads = 0;
    final service = SyncService(
      repository: repo,
      request: (method, uri, headers, body) async {
        if (method == 'GET') return _page(repo, capability: true);
        uploads++;
        expect(jsonEncode((body!['events'] as List).single), encoded);
        return reply({
          'event_ids': ['legacy-revision-carrier'],
        });
      },
    );
    addTearDown(service.dispose);
    await _install(service);
    await service.syncNow();
    await service.syncNow(force: true);
    expect(uploads, 1);
    expect(service.rejectedEvents.keys, ['standalone-revision']);
    expect(repo.pending.single, standalone);
  });

  test('resume reports incomplete pairing and a late old failure cannot change a new identity', () async {
    final repo = MemoryRepo();
    final held = Completer<SyncHttpReply>();
    final received = Completer<void>();
    var hold = false;
    final service = SyncService(
      repository: repo,
      request: (method, uri, headers, body) async {
        if (uri.path == '/health') {
          return reply({'capabilities': _capabilities});
        }
        if (hold) {
          received.complete();
          return held.future;
        }
        throw TimeoutException('isolated pending response');
      },
    );
    addTearDown(service.dispose);
    await expectLater(
      service.claimPairing(
        '0123456789ABCDEF',
        'device',
        endpoint: _endpoint,
        deviceId: 'recovery-device',
      ),
      throwsA(isA<TimeoutException>()),
    );
    var notifications = 0;
    service.addListener(() => notifications++);
    await expectLater(
      service.resumePendingPairing(syncAfter: false),
      throwsA(isA<TimeoutException>()),
    );
    expect(service.error, 'pairing_incomplete');
    expect(notifications, greaterThan(0));
    hold = true;
    final old = service.resumePendingPairing(syncAfter: false);
    final cancelled = expectLater(old, throwsA(isA<Exception>()));
    await received.future;
    await service.unpairLocal();
    await _install(service);
    held.completeError(TimeoutException('isolated old response'));
    await cancelled;
    expect(service.error, isNull);
    expect(service.credentials!.token, 'a' * 64);
    expect(service.hasPendingPairing, isFalse);
  });

  for (final accept in [true, false]) {
    test(
      'compatible quarantined recovery retries once across restart (accept=$accept)',
      () async {
        final recovery = {
          ...wire('large-recovery'),
          'device_id': 'recovery-device',
          'type': 'restore_point',
          'payload': {'blob': 'x' * 140000},
        };
        final ordinary = {
          ...wire('large-answer'),
          'device_id': 'recovery-device',
          'payload': {'blob': 'x' * 140000},
        };
        final repo = MemoryRepo()..pending.addAll([recovery, ordinary]);
        final original = jsonEncode(recovery);
        FlutterSecureStorage.setMockInitialValues({
          _rejectedKey: jsonEncode({
            'large-recovery': 'event_too_large',
            'large-answer': 'event_too_large',
          }),
        });
        var attempts = 0;
        Future<SyncHttpReply> request(
          String method,
          Uri uri,
          Map<String, String> headers,
          Map<String, dynamic>? body,
        ) async {
          if (method == 'GET') return _page(repo, capability: true);
          attempts++;
          final events = body!['events'] as List;
          expect(events, hasLength(1));
          expect(jsonEncode(events.single), original);
          return accept
              ? reply({
                  'event_ids': ['large-recovery'],
                })
              : reply({'error': 'event_too_large'}, status: 413);
        }

        final service = SyncService(repository: repo, request: request);
        await _install(service);
        await service.syncNow();
        expect(attempts, accept ? 1 : 2);
        expect(
          service.rejectedEvents.keys,
          accept ? ['large-answer'] : ['large-answer', 'large-recovery'],
        );
        service.dispose();
        final restarted = SyncService(repository: repo, request: request);
        addTearDown(restarted.dispose);
        await restarted.initialize();
        await restarted.syncNow(force: true);
        expect(attempts, accept ? 1 : 2);
        expect(restarted.rejectedEvents['large-answer'], 'event_too_large');
      },
    );
  }
}
