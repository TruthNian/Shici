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

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;
import 'learning_view_test_support.dart';
import 'sync_platform_test.dart' show reply;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late AppRepository repo;
  late AppController app;
  final now = DateTime.utc(2026, 11, 15, 4);
  final writes = <bool>[];
  var downloads = 0;
  var uploads = 0;
  Map<String, dynamic>? remoteEvent;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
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
    temp = await Directory.systemTemp.createTemp('shici-study-daily-ui-');
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'study-daily-ui',
      clock: () => now,
    );
    await repo.loadContent(List.generate(5, makeWord));
    await installFixtureMedia(repo);
    repo.ensureTodayPlan();
    downloads = 0;
    uploads = 0;
    remoteEvent = null;
    app = AppController.forTesting(
      repo,
      syncRequest: (method, uri, headers, body) async {
        if (method == 'POST' && uri.path == '/v1/events') {
          uploads++;
          return reply({
            'event_ids': [
              for (final event in body!['events'] as List)
                (event as Map)['event_id'],
            ],
          });
        }
        if (method == 'GET' && uri.path == '/v1/events') {
          downloads++;
          final event = remoteEvent;
          remoteEvent = null;
          return reply({
            'events': [
              if (event != null) {...event, 'seq': repo.cursor + 1},
            ],
            'cursor': repo.cursor + (event == null ? 0 : 1),
            'has_more': false,
            'workspace': {
              'generation_id': repo.generationId,
              'revision': 1,
              'config': repo.sharedSettings,
            },
          });
        }
        return reply({});
      },
    );
    writes.clear();
    final controllerWriteChanged = repo.onWriteWindowChanged;
    repo.onWriteWindowChanged = (writing) {
      writes.add(writing);
      controllerWriteChanged?.call(writing);
    };
  });

  tearDown(() async {
    await disposeLearningViewApp(app);
    await temp.delete(recursive: true);
  });

  int dailyPoints() =>
      repo.restorePoints().where((point) => point.reason == 'daily').length;

  Future<void> pumpUntil(WidgetTester tester, bool Function() ready) async {
    final elapsed = Stopwatch()..start();
    while (!ready() && elapsed.elapsed < const Duration(seconds: 10)) {
      await tester.pump(const Duration(milliseconds: 10));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
    }
    expect(ready(), isTrue);
    await tester.pump();
  }

  Future<void> observeBackgroundWork(WidgetTester tester) async {
    // Give the real SQLite isolate time to finish after its read lock opens.
    // Record every write-window transition, including a short-lived modal.
    final elapsed = Stopwatch()..start();
    while (elapsed.elapsed < const Duration(seconds: 1)) {
      await tester.pump(const Duration(milliseconds: 10));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
  }

  Future<void> leaveAndFinishBackup(WidgetTester tester) async {
    // A lesson title can render while its route is still sliding into view.
    // Advance the route's animation clock, independent of runner speed, before
    // tapping its app-bar action. This does not wait for background maintenance.
    final route = ModalRoute.of(tester.element(find.byType(StudyScreen)))!;
    await tester.pump(route.transitionDuration);
    await tester.pump();
    await tester.tap(find.text('稍后继续'));
    await pumpUntil(tester, () => dailyPoints() == 1 && !repo.isWriting);
    await settleLearningView(tester, app);
    expect(find.byType(StudyScreen), findsNothing);
    expect(writes.where((writing) => writing), hasLength(1));
    expect(
      repo.db
          .select("SELECT value FROM meta WHERE key='daily_backup_day'")
          .single['value'],
      repo.learningDay,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  }

  testWidgets(
    'a startup backup prepared before study entry cannot block lesson four',
    (tester) async {
      final session = repo.createSession(mode: 'new')!;
      expect(session.lessonSenseIds, hasLength(5));
      for (var i = 0; i < 3; i++) {
        repo.advanceTeaching(session);
      }
      expect(await tester.runAsync(app.ensureLearningView), isTrue);

      // Block only the native snapshot reader. The already prepared home and
      // existing group can be read through their original SQLite connection.
      repo.db.execute('PRAGMA journal_mode=DELETE');
      repo.db.execute('BEGIN EXCLUSIVE');
      var locked = true;
      try {
        await tester.pumpWidget(ShiciApp(app: app));
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        expect(dailyPoints(), 0);
        await tester.tap(find.text('继续未完小组'));
        await pumpUntil(
          tester,
          () => find.text('学习 · 4/5').evaluate().isNotEmpty,
        );

        repo.db.execute('COMMIT');
        locked = false;
        await observeBackgroundWork(tester);
        expect(
          writes,
          isEmpty,
          reason: 'The deferred backup must not enter a native write window.',
        );
        expect(repo.isWriting, isFalse);
        expect(dailyPoints(), 0);
        expect(find.text('正在完成数据更新…'), findsNothing);
        expect(
          repo.db.select("SELECT value FROM meta WHERE key='daily_backup_day'"),
          isEmpty,
        );
        // Restore production WAL semantics before the deferred writer starts.
        // DELETE mode above exists only to hold the preparation reader.
        repo.db.execute('PRAGMA journal_mode=WAL');

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await pumpUntil(
          tester,
          () => find.text('学习 · 5/5').evaluate().isNotEmpty,
        );
        expect(tester.takeException(), isNull);
        await leaveAndFinishBackup(tester);
      } finally {
        if (locked) repo.db.execute('COMMIT');
      }
    },
  );

  testWidgets(
    'direct quiz navigation retains its backup lease through saves and resume while syncing',
    (tester) async {
      final session = repo.createSession(directTest: true)!;
      final recall = session.questions.firstWhere(
        (item) => item.question.kind == QuizKind.recall,
      );
      session.questions
        ..remove(recall)
        ..insert(0, recall);
      repo.saveSession(session, sync: true);
      expect(await tester.runAsync(app.ensureLearningView), isTrue);
      // Keep startup neutral; the save/resume below requests the real backup.
      repo.db.execute('INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)', [
        'daily_backup_day',
        repo.learningDay,
      ]);
      await app.sync.installCredentials(
        DeviceCredentials(
          deviceId: repo.deviceId,
          token: 'x' * 64,
          endpoint: 'https://isolated.test',
        ),
      );
      await tester.pumpWidget(ShiciApp(app: app));
      await pumpUntil(tester, () => downloads > 0 && !app.sync.syncing);
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => StudyScreen(app: app, session: session),
          ),
        ),
      );
      await pumpUntil(
        tester,
        () => find.byType(TextField).evaluate().isNotEmpty,
      );
      repo.db.execute("DELETE FROM meta WHERE key='daily_backup_day'");
      final input = find.widgetWithText(TextField, '你的答案');
      await tester.enterText(input, 'draft with composition');
      final controller = tester.widget<TextField>(input).controller!;
      controller.value = controller.value.copyWith(
        selection: const TextSelection(baseOffset: 1, extentOffset: 4),
        composing: const TextRange(start: 0, end: 5),
      );
      final editing = controller.value;
      final beforeDownloads = downloads;
      final beforeUploads = uploads;
      final otherWord = repo.words.firstWhere(
        (word) => word.id != recall.wordId,
      );
      remoteEvent = LearningEvent(
        eventId: 'peer-unrelated-lookup',
        deviceId: 'peer',
        deviceSeq: 1,
        generationId: repo.generationId,
        type: 'lookup_revealed',
        utc: now,
        learningDay: repo.learningDay,
        payload: {'word_id': otherWord.id},
      ).toJson();
      repo.registerLookup(otherWord.id);
      app.saved(refreshView: false);
      await pumpUntil(
        tester,
        () =>
            downloads > beforeDownloads &&
            uploads > beforeUploads &&
            repo.cursor == 1 &&
            repo.pendingCount == 0 &&
            !app.sync.syncing,
      );
      expect(controller.value, editing);
      expect(writes, isEmpty);
      expect(dailyPoints(), 0);

      final beforeResume = downloads;
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await pumpUntil(
        tester,
        () => downloads > beforeResume && !app.sync.syncing,
      );
      expect(controller.text, editing.text);
      await tester.enterText(input, 'still editable after resume');
      await observeBackgroundWork(tester);
      expect(controller.text, 'still editable after resume');
      expect(repo.isWriting, isFalse);
      expect(writes, isEmpty);
      expect(dailyPoints(), 0);
      expect(find.text('正在完成数据更新…'), findsNothing);
      expect(tester.takeException(), isNull);
      await leaveAndFinishBackup(tester);
    },
  );

  testWidgets('cancelling group selection releases the entry backup lease', (
    tester,
  ) async {
    repo.setSetting('group_size', 2, shared: true);
    repo.createSession(mode: 'new');
    repo.createSession(mode: 'new');
    expect(repo.unfinishedSessions(), hasLength(2));
    expect(await tester.runAsync(app.ensureLearningView), isTrue);
    repo.db.execute('INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)', [
      'daily_backup_day',
      repo.learningDay,
    ]);
    await tester.pumpWidget(ShiciApp(app: app));
    await tester.pump();
    repo.db.execute("DELETE FROM meta WHERE key='daily_backup_day'");
    await tester.tap(find.text('继续未完小组（2）'));
    await pumpUntil(
      tester,
      () => find.byType(AlertDialog).evaluate().isNotEmpty,
    );
    app.scheduleRestorePoint();
    await tester.pump(const Duration(milliseconds: 20));
    expect(writes, isEmpty);
    expect(dailyPoints(), 0);

    await tester.tap(find.text('取消'));
    await pumpUntil(tester, () => dailyPoints() == 1 && !repo.isWriting);
    expect(find.byType(StudyScreen), findsNothing);
    expect(writes.where((writing) => writing), hasLength(1));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
