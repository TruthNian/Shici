import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/sync/sync_service.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('local-only save during paged sync preserves the pending remote refresh', () async {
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
    FlutterSecureStorage.setMockInitialValues({});
    final temp = await Directory.systemTemp.createTemp('shici-sync-revision-');
    final now = DateTime.utc(2026, 10, 21, 3);
    final repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'sync-revision-local',
      clock: () => now,
    );
    await repo.loadContent([makeWord(0)]);
    await installFixtureMedia(repo);
    repo.ensureTodayPlan(newLimit: 1, reviewLimit: 0);
    // Daily backup bookkeeping is already current; this regression observes
    // only the real controller/sync refresh, without a background backup error.
    await repo.automaticRestorePoint();
    repo.setSetting('cloud_points', [
      for (final point in repo.restorePoints()) point.id,
    ]);

    final secondStarted = Completer<void>();
    final secondPage = Completer<SyncHttpReply>();
    var downloadCount = 0;
    SyncHttpReply page({
      List<Map<String, dynamic>> events = const [],
      bool more = false,
    }) => SyncHttpReply(200, {
      'protocol': syncProtocol,
      'events': events,
      'cursor': 1,
      'has_more': more,
      'workspace': {
        'workspace_id': 'sync-revision',
        'generation_id': repo.generationId,
        'revision': 1,
        'config': {},
      },
    });
    final app = AppController.forTesting(
      repo,
      syncRequest: (method, uri, headers, body) async {
        if (method == 'POST' && uri.path == '/v1/events') {
          return SyncHttpReply(200, {
            'protocol': syncProtocol,
            'event_ids': [
              for (final event in body!['events'] as List) event['event_id'],
            ],
          });
        }
        if (method == 'GET' && uri.path == '/v1/events') {
          downloadCount++;
          if (downloadCount == 1) {
            return page(
              events: [
                {
                  ...LearningEvent(
                    eventId: 'remote-new-limit',
                    deviceId: 'sync-revision-peer',
                    deviceSeq: 1,
                    generationId: repo.generationId,
                    type: 'settings_changed',
                    utc: now.add(const Duration(seconds: 1)),
                    learningDay: repo.learningDay,
                    payload: {'key': 'new_limit', 'value': 80},
                  ).toJson(),
                  'seq': 1,
                },
              ],
              more: true,
            );
          }
          if (downloadCount == 2) {
            secondStarted.complete();
            return secondPage.future;
          }
          // saved() requests one follow-up pass for the new local event.
          return page();
        }
        throw StateError('Unexpected isolated request: $method ${uri.path}');
      },
    );
    try {
      await app.sync.installCredentials(
        DeviceCredentials(
          deviceId: repo.deviceId,
          token: 'x' * 64,
          endpoint: 'https://isolated.test',
          workspaceId: 'sync-revision',
        ),
      );
      var refreshes = 0;
      final viewRefreshed = Completer<void>();
      app.addListener(() {
        refreshes++;
        expect(repo.learningViewIsCurrent, isTrue);
        if (!viewRefreshed.isCompleted) viewRefreshed.complete();
      });
      app.firstFrameReady();
      app.setForeground(false); // No periodic poll is needed in this fixture.
      await secondStarted.future;
      final flight = app.sync.syncNow();
      expect(repo.sharedSettings['new_limit'], 80);
      expect(repo.cursor, 1);
      expect(app.sync.syncing, isTrue);
      expect(refreshes, 0);

      repo.registerLookup('w0');
      app.saved(refreshView: false);
      // Answer-triggered sync starts after the feedback frame. This fixture
      // has no widget pump, so explicitly deliver that frame before completing
      // the remote flight; the local outbox must join its follow-up pass.
      final binding = TestWidgetsFlutterBinding.instance;
      binding.handleBeginFrame(null);
      binding.handleDrawFrame();
      await Future<void>.delayed(Duration.zero);
      expect(
        refreshes,
        0,
        reason: 'Local study saves stay local while syncing',
      );
      secondPage.complete(page());
      await flight;
      await viewRefreshed.future.timeout(const Duration(seconds: 10));

      expect(app.sync.error, isNull);
      expect(app.sync.syncing, isFalse);
      expect(repo.pendingCount, 0);
      expect(repo.sharedSettings['new_limit'], 80);
      expect(refreshes, 1, reason: 'The merged remote change refreshes once');
    } finally {
      app.dispose();
      await temp.delete(recursive: true);
    }
  });
}
