import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/sync/sync_service.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, prepareListeningFixture;
import 'sync_platform_test.dart'
    show MemoryRepo, wire, reply, emptyDownload, makeService;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  testWidgets(
    'foreground sync starts immediately then falls back once per minute',
    (tester) async {
      var downloads = 0;
      final methods = <String>[];
      final service = await makeService(MemoryRepo(), (
        method,
        uri,
        headers,
        body,
      ) async {
        // This callback runs while tester.pump flushes the transport Futures.
        // Record here and assert after pump: Flutter's guarded expect() inside
        // this unrelated callback would conflict with the guarded pump itself.
        methods.add(method);
        downloads++;
        return emptyDownload();
      });
      addTearDown(service.dispose);
      expect(service.paired, isTrue);
      service.setForeground(true);
      // Entry must start the real service flight before advancing fake time.
      expect(service.syncing, isTrue);
      await tester.pump();
      expect(downloads, 1);
      expect(methods, ['GET']);
      expect(service.error, isNull);
      await tester.pump(const Duration(seconds: 59));
      expect(downloads, 1);
      await tester.pump(const Duration(seconds: 1));
      expect(downloads, 2);
      expect(methods, ['GET', 'GET']);
      expect(service.error, isNull);
      service.setForeground(false);
      await tester.pump(const Duration(minutes: 2));
      expect(downloads, 2);
    },
    timeout: const Timeout(Duration(seconds: 10)),
  );

  test(
    'rapid answer saves return immediately and share one upload flight',
    () async {
      final repo = MemoryRepo()..pending.add(wire('answer-one'));
      final firstStarted = Completer<void>();
      final releaseFirstAck = Completer<void>();
      final sent = <String>[];
      var active = 0, maximum = 0;
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        active++;
        if (active > maximum) maximum = active;
        try {
          if (method == 'GET') return emptyDownload();
          final ids = [
            for (final event in body!['events'] as List)
              (event as Map)['event_id'] as String,
          ];
          sent.addAll(ids);
          if (sent.length == 1) {
            firstStarted.complete();
            await releaseFirstAck.future;
          }
          return reply({'event_ids': ids});
        } finally {
          active--;
        }
      });
      addTearDown(service.dispose);
      service.localSaved();
      // The caller continues before a response exists. The answer is still in
      // outbox until the exact acknowledgement arrives.
      await firstStarted.future;
      expect(releaseFirstAck.isCompleted, isFalse);
      expect(repo.pending.map((event) => event['event_id']), ['answer-one']);
      for (final id in ['answer-two', 'answer-three']) {
        repo.pending.add(wire(id));
        service.localSaved();
      }
      final flight = service.syncNow();
      releaseFirstAck.complete();
      await flight;
      expect(maximum, 1);
      expect(sent, ['answer-one', 'answer-two', 'answer-three']);
      expect(repo.pending, isEmpty);
      expect(service.error, isNull);
    },
  );

  test('offline answer survives repository restart and uploads unchanged on recovery', () async {
    final temp = await Directory.systemTemp.createTemp('shici-answer-outbox-');
    final opened = <AppRepository>[];
    final services = <SyncService>[];
    addTearDown(() async {
      for (final service in services) {
        service.dispose();
      }
      for (final repo in opened) {
        repo.close();
      }
      await temp.delete(recursive: true);
    });
    Future<AppRepository> open() async {
      final repo = await AppRepository.init(
        '${temp.path}/data',
        '${temp.path}/content',
        deviceId: 'isolated-answer-device',
        initialTimeZone: 'Asia/Singapore',
        clock: () => DateTime.utc(2026, 10, 27, 12),
      );
      opened.add(repo);
      return repo;
    }

    final original = await open();
    await original.loadContent(List.generate(5, makeWord));
    await installFixtureMedia(original);
    final session = original.createSession(directTest: true)!;
    final question = session.currentQuestion!.question;
    prepareListeningFixture(original, session, question.answer);
    original.submit(
      session,
      question.answer,
      meaningAnswer: question.meaningAnswer,
    );
    final answerBefore = original
        .allEvents()
        .singleWhere((event) => event.type == 'answer')
        .encode();
    final pendingBefore = jsonEncode(original.pendingEvents(limit: 10000));
    final offline = SyncService(
      repository: RepositorySyncAdapter(original),
      request: (_, _, _, _) async =>
          throw const SocketException('isolated offline fixture'),
    );
    services.add(offline);
    await offline.installCredentials(
      DeviceCredentials(
        deviceId: 'isolated-answer-device',
        token: 'x' * 64,
        workspaceId: 'qa',
        endpoint: 'https://isolated.test',
      ),
    );
    offline.localSaved();
    await offline.syncNow();
    expect(offline.error, 'connection_failed');
    expect(jsonEncode(original.pendingEvents(limit: 10000)), pendingBefore);
    offline.dispose();
    services.remove(offline);
    original.close();
    opened.remove(original);

    final reopened = await open();
    expect(jsonEncode(reopened.pendingEvents(limit: 10000)), pendingBefore);
    final recovered = SyncService(
      repository: RepositorySyncAdapter(reopened),
      request: (method, uri, headers, body) async => method == 'POST'
          ? reply({
              'event_ids': [
                for (final event in body!['events'] as List)
                  (event as Map)['event_id'],
              ],
            })
          : emptyDownload(),
    );
    services.add(recovered);
    await recovered.initialize();
    recovered.networkRestored();
    await recovered.syncNow();
    expect(reopened.pendingEvents(limit: 10000), isEmpty);
    expect(
      reopened
          .allEvents()
          .singleWhere((event) => event.type == 'answer')
          .encode(),
      answerBefore,
    );
    expect(recovered.error, isNull);
  });
}
