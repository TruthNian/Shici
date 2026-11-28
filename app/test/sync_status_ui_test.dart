import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/sync/sync_service.dart';
import 'package:shici/ui/app.dart';

import 'learning_view_test_support.dart';
import 'domain_repository_test.dart' show makeWord;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'U01: sync indicators update without rebuilding home totals, then merged data and settings controls refresh',
    (tester) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      for (final channel in [
        'xyz.luan/audioplayers.global',
        'xyz.luan/audioplayers.global/events',
      ]) {
        messenger.setMockMethodCallHandler(
          MethodChannel(channel),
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
      tester.view.physicalSize = const Size(1200, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      late Directory temp;
      late AppRepository repo;
      late AppController app;
      final now = DateTime.utc(2026, 10, 14, 3);
      var download = Completer<SyncHttpReply>();
      await tester.runAsync(() async {
        temp = await Directory.systemTemp.createTemp('shici-sync-ui-');
        repo = await AppRepository.init(
          '${temp.path}/db',
          '${temp.path}/content',
          deviceId: 'sync-ui-local',
          clock: () => now,
        );
        await repo.loadContent(List.generate(6, makeWord));
        repo.ensureTodayPlan(newLimit: 4, reviewLimit: 0);
        // Cloud backup bookkeeping is already caught up in this fixture;
        // an empty sync must not rebuild the learning view.
        repo.setSetting('cloud_points', [
          for (final point in repo.restorePoints()) point.id,
        ]);
        app = AppController.forTesting(
          repo,
          syncRequest: (method, uri, headers, body) async {
            if (method == 'POST' && uri.path == '/v1/events') {
              return SyncHttpReply(200, {
                'protocol': syncProtocol,
                'event_ids': [
                  for (final event in body!['events'] as List)
                    event['event_id'],
                ],
              });
            }
            if (method == 'GET' && uri.path == '/v1/events') {
              return download.future;
            }
            throw StateError('Unexpected isolated request');
          },
        );
        await app.sync.installCredentials(
          DeviceCredentials(
            deviceId: repo.deviceId,
            token: 'x' * 64,
            endpoint: 'https://isolated.test',
            workspaceId: 'sync-ui',
          ),
        );
      });
      addTearDown(() async {
        app.dispose();
        await temp.delete(recursive: true);
      });
      SyncHttpReply response({
        List<Map<String, dynamic>> events = const [],
        String? generation,
        int cursor = 1,
      }) => SyncHttpReply(200, {
        'protocol': syncProtocol,
        'events': events,
        'cursor': cursor,
        'has_more': false,
        'workspace': {
          'generation_id': generation ?? repo.generationId,
          'revision': 1,
          'config': {},
        },
      });

      expect(
        app.sync.syncing,
        isFalse,
        reason: 'The offline first frame precedes network catch-up',
      );
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(ShiciApp(app: app));
      await settleLearningView(tester, app);
      expect(app.sync.syncing, isTrue);
      final beforeEmptySync = tester.widget<Text>(find.text('0/4'));
      await tester.runAsync(() => tester.tap(find.byTooltip('同步')));
      await tester.pump();
      download.complete(response(cursor: 0));
      await settleLearningView(tester, app);
      expect(tester.widget<Text>(find.text('0/4')), same(beforeEmptySync));

      download = Completer<SyncHttpReply>();
      final totalsBefore = tester.widget<Text>(find.text('0/4'));
      await tester.runAsync(() => tester.tap(find.byTooltip('同步')));
      await tester.pump();
      expect(find.text('正在同步'), findsOneWidget);
      expect(find.byIcon(Icons.sync), findsOneWidget);
      // The expensive totals subtree stays intact while only status changes.
      expect(tester.widget<Text>(find.text('0/4')), same(totalsBefore));
      final task = repo.todayTasks().last;
      download.complete(
        response(
          events: [
            {
              ...LearningEvent(
                eventId: 'remote-task-cancelled',
                deviceId: 'sync-ui-peer',
                deviceSeq: 1,
                generationId: repo.generationId,
                type: 'task_cancelled',
                learningDay: repo.learningDay,
                utc: now.add(const Duration(seconds: 1)),
                payload: {'task_id': task.id, 'sense_id': task.senseId},
              ).toJson(),
              'seq': 1,
            },
          ],
        ),
      );
      await settleLearningView(tester, app);
      expect(find.text('0/3'), findsOneWidget);
      expect(find.text('0/4'), findsNothing);
      expect(find.byIcon(Icons.cloud_outlined), findsOneWidget);

      // Even an empty event page can carry a recovery branch that must appear.
      download = Completer<SyncHttpReply>();
      await tester.runAsync(() => tester.tap(find.byTooltip('同步')));
      await tester.pump();
      download.complete(response(generation: 'peer-restored-generation'));
      await settleLearningView(tester, app);
      expect(find.text('本机尚未接入云端当前学习进度，请到设置处理。'), findsOneWidget);

      // A persisted rejection is a fixture; a background sync must disable its
      // retry button without disabling actions controlled only by local busy.
      app.sync.rejectedEvents['fixture-rejected-event'] = 'invalid_event';
      await tester.runAsync(() => tester.tap(find.text('设置')));
      await settleLearningView(tester, app);
      OutlinedButton retry() => tester.widget<OutlinedButton>(
        find.widgetWithText(OutlinedButton, '重试待检查记录'),
      );
      OutlinedButton pair() => tester.widget<OutlinedButton>(
        find.widgetWithText(OutlinedButton, '添加另一设备'),
      );
      FilledButton manualSync() => tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '立即同步'),
      );
      expect(retry().onPressed, isNotNull);
      download = Completer<SyncHttpReply>();
      await tester.runAsync(() => tester.tap(find.byTooltip('同步')));
      await tester.pump();
      expect(find.text('正在同步'), findsOneWidget);
      expect(retry().onPressed, isNull);
      expect(pair().onPressed, isNotNull);
      download.complete(
        const SyncHttpReply(503, {
          'protocol': syncProtocol,
          'error': 'isolated_unavailable',
        }),
      );
      await settleLearningView(tester, app);
      expect(retry().onPressed, isNotNull);
      expect(find.text('1 条记录待检查'), findsOneWidget);

      download = Completer<SyncHttpReply>();
      await tester.runAsync(() => tester.tap(find.text('立即同步')));
      await tester.pump();
      expect(manualSync().onPressed, isNull);
      expect(retry().onPressed, isNull);
      expect(pair().onPressed, isNull);
      download.complete(response());
      await settleLearningView(tester, app);
      expect(manualSync().onPressed, isNotNull);
      expect(retry().onPressed, isNotNull);
      expect(pair().onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );
}
