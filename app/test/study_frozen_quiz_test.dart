import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';

import 'learning_view_test_support.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/ui/app.dart';

import 'domain_repository_test.dart' show installFixtureMedia, makeWord;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory temp;
  late AppRepository repo;
  late AppController app;
  late StudySession session;
  Completer<void>? pauseGate;
  late Completer<void> pauseEntered;
  var resumed = false;
  final now = DateTime.utc(2026, 10, 27, 8);

  setUp(() async {
    pauseGate = null;
    pauseEntered = Completer<void>();
    resumed = false;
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
        final id = (call.arguments as Map)['playerId'];
        if (call.method == 'create') {
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$id'),
            (_) async => null,
          );
        }
        if (call.method == 'pause' && pauseGate != null) {
          if (!pauseEntered.isCompleted) pauseEntered.complete();
          await pauseGate!.future;
        }
        if (call.method == 'setSourceUrl') {
          await messenger.handlePlatformMessage(
            'xyz.luan/audioplayers/events/$id',
            const StandardMethodCodec().encodeSuccessEnvelope({
              'event': 'audio.onPrepared',
              'value': true,
            }),
            (_) {},
          );
        }
        if (call.method == 'resume') resumed = true;
        if (call.method == 'getCurrentPosition') return 1;
        if (call.method == 'getDuration') return 1000;
        return null;
      },
    );
    temp = await Directory.systemTemp.createTemp('shici-frozen-quiz-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'frozen-quiz-only',
      clock: () => now,
    );
    await repo.loadContent(List.generate(6, makeWord));
    await installFixtureMedia(repo);
    repo.ensureTodayPlan();
    session = repo.createSession(directTest: true)!;
    final listening = session.questions.firstWhere(
      (question) => question.question.kind == QuizKind.listening,
    );
    session.questions
      ..remove(listening)
      ..insert(0, listening);
    repo.saveSession(session, sync: true);
    app = AppController.forTesting(repo);
    await app.ensureLearningView();
  });

  tearDown(() async {
    if (pauseGate?.isCompleted == false) pauseGate!.complete();
    await disposeLearningViewApp(app);
    await temp.delete(recursive: true);
  });

  Future<void> pumpUntil(WidgetTester tester, bool Function() ready) async {
    final clock = Stopwatch()..start();
    while (!ready() && clock.elapsedMilliseconds < 5000) {
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
    }
    expect(ready(), isTrue);
    await tester.pump();
  }

  Widget screen() => MaterialApp(
    home: StudyScreen(app: app, session: session),
  );

  testWidgets(
    'a cold unrelated plan cannot block frozen quiz input or audio start',
    (tester) async {
      // Change the next group's limit without preparing its global projection.
      // The existing quiz question and its saved listening input stay frozen.
      repo.setSetting('new_limit', 4, shared: true);
      expect(repo.learningViewIsCurrent, isFalse);
      await tester.pumpWidget(screen());
      final input = find.widgetWithText(TextField, '你的答案');
      expect(input, findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.enterText(input, 'draft-before-play');
      pauseGate = Completer<void>();
      await tester.ensureVisible(find.text('播放单词'));
      await tester.tap(find.text('播放单词'));
      await pumpUntil(tester, () => pauseEntered.isCompleted);
      expect(repo.learningViewIsCurrent, isFalse);
      expect(resumed, isFalse);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.ensureVisible(input);
      await tester.enterText(input, 'draft-during-play');
      pauseGate!.complete();
      await pumpUntil(
        tester,
        () => session.listeningResponse?.playbackStarted == true,
      );
      expect(resumed, isTrue);
      expect(repo.learningViewIsCurrent, isFalse);
      expect(
        tester.widget<TextField>(input).controller!.text,
        'draft-during-play',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('listening lock saves against a cold unrelated plan', (
    tester,
  ) async {
    repo.markListeningPlayed(session);
    repo.setSetting('new_limit', 4, shared: true);
    expect(repo.learningViewIsCurrent, isFalse);
    await tester.pumpWidget(screen());
    final input = find.widgetWithText(TextField, '你的答案');
    await tester.enterText(input, 'my-locked-answer');
    await tester.ensureVisible(find.text('锁定英语答案'));
    await tester.tap(find.text('锁定英语答案'));
    await pumpUntil(
      tester,
      () => session.listeningResponse?.lockedAnswer == 'my-locked-answer',
    );
    expect(repo.learningViewIsCurrent, isFalse);
    expect(
      repo.sessionById(session.id)!.listeningResponse!.lockedAnswer,
      'my-locked-answer',
    );
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    // Finish the save notification queued after the synchronous durable lock.
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'a remote session winner during native audio wait cannot gain stale playback evidence',
    (tester) async {
      await tester.pumpWidget(screen());
      pauseGate = Completer<void>();
      await tester.ensureVisible(find.text('播放单词'));
      await tester.tap(find.text('播放单词'));
      await pumpUntil(tester, () => pauseEntered.isCompleted);
      final incoming = StudySession.fromJson(session.toJson());
      incoming.index++;
      incoming.draft = 'remote-draft';
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'newer-session-winner',
          deviceId: 'frozen-remote',
          deviceSeq: 1,
          generationId: repo.generationId,
          type: 'session_saved',
          utc: now.add(const Duration(minutes: 1)),
          learningDay: repo.learningDay,
          payload: {'session': incoming.toJson()},
        ).toJson(),
      ], 1);
      expect(repo.sessionIsCurrent(session), isFalse);
      pauseGate!.complete();
      await pumpUntil(tester, () => resumed);
      for (var i = 0; i < 5; i++) {
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
      final current = repo.sessionById(session.id)!;
      expect(current.index, incoming.index);
      expect(current.draft, 'remote-draft');
      expect(current.playedListeningQuestions, isEmpty);
      expect(session.playedListeningQuestions, isEmpty);
      expect(find.text('本组进度已更新，已恢复到最新位置。'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
