import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/sync/pairing_link.dart';
import 'package:shici/sync/sync_service.dart';
import 'package:shici/ui/sync_connection.dart';

import 'sync_platform_test.dart' show MemoryRepo, reply, wire;

const endpoint = 'https://self-hosted.test/shici';
const code = '0123456789ABCDEF';
const ownerToken =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
const workspace = {
  'workspace_id': 'personal-workspace',
  'generation_id': 'initial',
  'revision': 1,
  'config': <String, dynamic>{},
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('pairing links carry the canonical service and one-time code only', () {
    final link = PairingLink('$endpoint///', '0123-4567 89abcdef');
    final text = link.toString();
    expect(PairingLink.read(text)!.endpoint, endpoint);
    expect(PairingLink.read(text)!.code, code);
    expect(PairingLink.read(code), isNull);
    expect(Uri.parse(text).queryParameters.keys, ['endpoint', 'code']);
    for (final invalid in [
      'http://self-hosted.test',
      'https://user@self-hosted.test',
      'https://self-hosted.test?token=example',
      'https://self-hosted.test#fragment',
    ]) {
      expect(() => PairingLink(invalid, code), throwsFormatException);
    }
    expect(
      () => PairingLink.read('$text&endpoint=https://other.test'),
      throwsFormatException,
    );
  });

  test(
    'a configured first device and a link-claim device exchange an event',
    () async {
      final firstRepo = MemoryRepo()..pending.add(wire('submitted-answer'));
      final secondRepo = MemoryRepo();
      final devices = {'qa-device': ownerToken};
      final events = <Map<String, dynamic>>[];
      Future<SyncHttpReply> request(
        String method,
        Uri uri,
        Map<String, String> headers,
        Map<String, dynamic>? body,
      ) async {
        expect(uri.origin, 'https://self-hosted.test');
        final route = uri.path.substring('/shici'.length);
        switch (route) {
          case '/v1/device-state':
            expect(headers['authorization'], 'Bearer $ownerToken');
            return reply({
              'device_id': 'qa-device',
              'device_seq': 0,
              'workspace': workspace,
            });
          case '/v1/pair':
            expect(headers['authorization'], 'Bearer $ownerToken');
            return reply({'code': code});
          case '/health':
            expect(headers.containsKey('authorization'), isFalse);
            return reply({
              'capabilities': {'pairing_claim_idempotency': true},
            });
          case '/v1/pair/claim':
            expect(headers.containsKey('authorization'), isFalse);
            expect(body!['code'], code);
            final token = body['device_token'] as String;
            expect(token, isNot(ownerToken));
            devices[body['device_id'] as String] = token;
            return reply({
              'device_id': body['device_id'],
              'token': token,
              'workspace': workspace,
            });
          case '/v1/events':
            expect(
              headers['authorization'],
              isIn(devices.values.map((value) => 'Bearer $value')),
            );
            if (method == 'POST') {
              final batch = (body!['events'] as List)
                  .cast<Map<String, dynamic>>();
              for (final event in batch) {
                events.add({...event, 'seq': events.length + 1});
              }
              return reply({
                'event_ids': batch.map((e) => e['event_id']).toList(),
              });
            }
            final cursor = int.parse(uri.queryParameters['after']!);
            return reply({
              'events': events.skip(cursor).toList(),
              'cursor': events.length,
              'has_more': false,
              'workspace': workspace,
            });
          default:
            throw StateError('Unexpected sync route $route');
        }
      }

      final first = SyncService(repository: firstRepo, request: request);
      final second = SyncService(repository: secondRepo, request: request);
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      await first.connectFirstDevice(
        endpoint: endpoint,
        deviceId: 'qa-device',
        token: ownerToken,
        syncAfter: false,
      );
      expect(first.credentials!.workspaceId, 'personal-workspace');
      final invite = await first.createPairing();
      final link = PairingLink(first.boundEndpoint!, invite['code'] as String);
      await second.claimPairing(
        link.toString(),
        '第二台设备',
        deviceId: 'paired-device',
        syncAfter: false,
      );
      expect(second.boundEndpoint, endpoint);
      await first.syncNow(force: true);
      await second.syncNow(force: true);
      expect(firstRepo.pending, isEmpty);
      expect(secondRepo.downloaded.single['event_id'], 'submitted-answer');
    },
  );

  test(
    'the old service binding survives revoke and reopening sans a token',
    () async {
      var outbound = 0;
      SyncService open() => SyncService(
        repository: MemoryRepo(),
        request: (method, uri, headers, body) async {
          outbound++;
          throw StateError('Unexpected send');
        },
      );
      final first = open();
      addTearDown(first.dispose);
      await first.installCredentials(
        const DeviceCredentials(
          deviceId: 'bound-device',
          token: ownerToken,
          endpoint: endpoint,
          workspaceId: 'personal-workspace',
        ),
      );
      final foreign = PairingLink('https://other.test', code).toString();
      await expectLater(first.claimPairing(foreign, '设备'), throwsStateError);
      expect(first.credentials!.token, ownerToken);
      await first.unpairLocal();
      final restored = open();
      addTearDown(restored.dispose);
      await restored.initialize(resumePending: false);
      expect(restored.paired, isFalse);
      expect(restored.pairingEndpoint, endpoint);
      await expectLater(restored.claimPairing(foreign, '设备'), throwsStateError);
      expect(outbound, 0);
    },
  );

  test('a failed first-device credential check leaves setup unbound', () async {
    final repo = MemoryRepo();
    final sync = SyncService(
      repository: repo,
      request: (method, uri, headers, body) async {
        expect(uri.host, 'self-hosted.test');
        expect(headers['authorization'], 'Bearer $ownerToken');
        return reply({'error': 'invalid_token'}, status: 401);
      },
    );
    addTearDown(sync.dispose);
    await expectLater(
      sync.connectFirstDevice(
        endpoint: endpoint,
        deviceId: 'qa-device',
        token: ownerToken,
      ),
      throwsA(isA<SyncApiException>()),
    );
    expect(sync.credentials, isNull);
    expect(sync.boundEndpoint, isNull);
    expect(repo.preparedWorkspace, isNull);
  });

  testWidgets('an incoming link shows its destination before confirmation', (
    tester,
  ) async {
    final sync = SyncService(repository: MemoryRepo());
    addTearDown(sync.dispose);
    Future<void> Function()? action;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                action = await showSyncConnection(
                  context,
                  sync,
                  'local-device',
                  link: PairingLink(endpoint, code).toString(),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text(endpoint), findsOneWidget);
    expect(action, isNull);
    await tester.tap(find.text('配对'));
    await tester.pumpAndSettle();
    expect(action, isNotNull);
    expect(sync.paired, isFalse);
  });
}
