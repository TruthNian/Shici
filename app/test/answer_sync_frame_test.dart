import 'dart:io';

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/sync/sync_service.dart';

import 'domain_repository_test.dart' show makeWord;
import 'sync_platform_test.dart' show reply;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('durable saves coalesce sync after the feedback frame', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    final messenger = tester.binding.defaultBinaryMessenger;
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
    final fixture = await tester.runAsync(() async {
      final temp = await Directory.systemTemp.createTemp(
        'shici-sync-after-frame-',
      );
      final repo = await AppRepository.init(
        '${temp.path}/db',
        '${temp.path}/content',
      );
      await repo.loadContent([makeWord(0)]);
      repo.acknowledgeEvents(
        repo.pendingEvents().map((e) => e['event_id'] as String).toList(),
      );
      return (temp, repo);
    });
    final (temp, repo) = fixture!;
    final seen = <bool>[];
    var feedbackFrameFinished = false;
    final app = AppController.forTesting(
      repo,
      syncRequest: (method, uri, headers, body) async {
        if (method == 'POST') {
          seen.add(feedbackFrameFinished);
          return reply({
            'event_ids': [
              for (final event in body!['events'] as List)
                (event as Map)['event_id'],
            ],
          });
        }
        return reply({
          'events': [],
          'cursor': repo.cursor,
          'has_more': false,
          'workspace': {
            'generation_id': repo.generationId,
            'revision': 1,
            'config': repo.sharedSettings,
          },
        });
      },
    );
    try {
      await app.sync.installCredentials(
        DeviceCredentials(
          deviceId: repo.deviceId,
          token: 'x' * 64,
          endpoint: 'https://isolated.test',
        ),
      );
      repo.registerLookup(repo.words.first.id);
      final pending = repo.pendingCount;
      expect(pending, greaterThan(0));
      SchedulerBinding.instance.addPostFrameCallback(
        (_) => feedbackFrameFinished = true,
      );
      app.saved(refreshView: false);
      app.saved(refreshView: false);
      expect(seen, isEmpty);
      expect(repo.pendingCount, pending);
      await tester.pump();
      expect(seen, [true]);
      expect(repo.pendingCount, 0);
      expect(app.sync.error, isNull);
    } finally {
      app.dispose();
      await tester.runAsync(() => temp.delete(recursive: true));
    }
  });
}
