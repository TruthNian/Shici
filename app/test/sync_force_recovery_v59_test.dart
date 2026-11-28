import 'dart:async';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/sync/sync_service.dart';

import 'sync_platform_test.dart'
    show MemoryRepo, wire, makeService, reply, emptyDownload;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test('network restoration during an old failing request retains one forced retry', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final repo = MemoryRepo()..pending.add(wire('offline-answer'));
    final started = Completer<void>();
    final oldConnection = Completer<void>();
    var uploads = 0;
    final service = await makeService(repo, (method, uri, headers, body) async {
      if (method == 'GET') return emptyDownload();
      uploads++;
      if (uploads == 1) {
        started.complete();
        await oldConnection.future;
        throw const SocketException('isolated stale connection failure');
      }
      return reply({
        'event_ids': ['offline-answer'],
      });
    });
    addTearDown(service.dispose);
    final flight = service.syncNow();
    await started.future;
    service.networkRestored();
    oldConnection.complete();
    await flight;
    await Future<void>.delayed(Duration.zero);
    expect(
      uploads,
      2,
      reason: 'The restored network must retry after the old connection fails.',
    );
    await service.syncNow();
    expect(repo.pending, isEmpty);
    expect(service.error, isNull);
  });

  test('one manual forced retry can fail without looping or letting saves bypass backoff', () async {
    final repo = MemoryRepo()..pending.add(wire('offline-answer'));
    final started = Completer<void>(), release = Completer<void>();
    var uploads = 0;
    final service = await makeService(repo, (method, uri, headers, body) async {
      uploads++;
      if (uploads == 1) {
        started.complete();
        await release.future;
      }
      throw const SocketException('isolated offline connection');
    });
    addTearDown(service.dispose);
    final flight = service.syncNow();
    await started.future;
    final forced = service.syncNow(force: true);
    service.localSaved();
    release.complete();
    await Future.wait([flight, forced]);
    await Future<void>.delayed(Duration.zero);
    expect(uploads, 2);
    expect(service.error, 'connection_failed');
    service.localSaved();
    await service.syncNow();
    await Future<void>.delayed(Duration.zero);
    expect(uploads, 2);
    expect(repo.pending, hasLength(1));
  });

  for (final forceNewIdentity in [false, true]) {
    test(
      'old queued force does not transfer identity (new force=$forceNewIdentity)',
      () async {
        final repo = MemoryRepo()..pending.add(wire('offline-answer'));
        final started = Completer<void>(), release = Completer<void>();
        final authorizations = <String>[];
        final service = await makeService(repo, (
          method,
          uri,
          headers,
          body,
        ) async {
          if (method == 'GET') return emptyDownload();
          authorizations.add(headers['authorization']!);
          if (authorizations.length == 1) {
            started.complete();
            await release.future;
            throw const SocketException('isolated old connection');
          }
          return reply({
            'event_ids': ['offline-answer'],
          });
        });
        addTearDown(service.dispose);
        final flight = service.syncNow();
        await started.future;
        service.networkRestored();
        await service.installCredentials(
          DeviceCredentials(
            deviceId: 'qa-device',
            token: 'b' * 64,
            endpoint: 'https://isolated.test',
            workspaceId: 'qa',
          ),
        );
        if (forceNewIdentity) service.networkRestored();
        release.complete();
        await flight;
        await Future<void>.delayed(Duration.zero);
        expect(authorizations.length, forceNewIdentity ? 2 : 1);
        expect(authorizations.first, 'Bearer ${'x' * 64}');
        expect(service.error, isNull);
        if (forceNewIdentity) {
          await service.syncNow();
          expect(authorizations.last, 'Bearer ${'b' * 64}');
          expect(repo.pending, isEmpty);
        } else {
          expect(repo.pending, hasLength(1));
          expect(service.lastSync, isNull);
        }
      },
    );
  }
}
