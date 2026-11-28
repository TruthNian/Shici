import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/ui/app.dart';

import 'answer_feedback_ui_test.dart' show fixtureWord;
import 'domain_repository_test.dart' show installFixtureMedia;
import 'learning_view_test_support.dart';

// Delays the real preparation boundary, without replacing the repository,
// scoring, persistence or widgets with mocks. Gates make transition frames
// observable instead of hiding them behind an unconditional settle.
class DelayedLearningController extends ChangeNotifier
    implements AppController {
  final AppController inner;
  Future<void>? Function()? beforePreparation;
  Future<bool> Function(String)? playback;
  DelayedLearningController(this.inner);
  @override
  AppRepository get repo => inner.repo;
  @override
  VoidCallback beginStudyInteraction() => inner.beginStudyInteraction();
  @override
  bool get learningViewPreparing => inner.learningViewPreparing;
  @override
  Object? get learningViewError => inner.learningViewError;
  @override
  Future<bool> ensureLearningView() async {
    await beforePreparation?.call();
    return inner.ensureLearningView();
  }

  @override
  void saved({bool refreshView = true, bool syncImmediately = true}) =>
      inner.saved(refreshView: refreshView, syncImmediately: syncImmediately);
  @override
  Future<bool> play(String relative) =>
      playback?.call(relative) ?? inner.play(relative);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory temp;
  late AppRepository repo;
  late AppController app;
  final now = DateTime.utc(2026, 10, 26, 8);
  setUp(() async {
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
        final id = (call.arguments as Map)['playerId'];
        if (call.method == 'create') {
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$id'),
            (_) async => null,
          );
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
        if (call.method == 'getDuration') return 1000;
        if (call.method == 'getCurrentPosition') return 1;
        return null;
      },
    );
    temp = await Directory.systemTemp.createTemp('shici-answer-transition-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'transition-fixture',
      clock: () => now,
    );
    await repo.loadContent(
      List.generate(6, fixtureWord),
      contentVersion: 'transition-old',
    );
    await installFixtureMedia(repo);
    repo.ensureTodayPlan();
    app = AppController.forTesting(repo);
  });
  tearDown(() async {
    await disposeLearningViewApp(app);
    await temp.delete(recursive: true);
  });

  for (final queuedRetry in [false, true]) {
    test(
      'continuing an upgraded interval-only answer uses its effective pass (queued=$queuedRetry)',
      () async {
        final session = repo.createSession(directTest: true)!;
        final current = session.currentQuestion!;
        final attempt = AttemptResult(
          eventId: 'legacy-correct',
          senseId: current.senseId,
          questionId: current.question.id,
          rawAnswer: current.question.answer,
          outcome: AnswerOutcome.hinted,
        );
        session.attempts.add(attempt);
        session.lastAttempt = attempt;
        session.stage = SessionStage.feedback;
        if (queuedRetry) {
          session.questions.insert(
            1,
            SessionQuestion(
              senseId: current.senseId,
              wordId: current.wordId,
              retry: true,
              question: repo
                  .sense(current.senseId)!
                  .questions
                  .firstWhere(
                    (q) =>
                        q.kind == current.question.kind &&
                        q.id != current.question.id,
                  ),
            ),
          );
        }
        repo.saveSession(session, sync: true);
        repo.mergeRemoteEvents([
          LearningEvent(
            eventId: attempt.eventId,
            deviceId: 'old-peer',
            deviceSeq: 1,
            generationId: repo.generationId,
            type: 'answer',
            learningDay: repo.learningDay,
            utc: now,
            payload: {
              'session_id': session.id,
              'sense_id': current.senseId,
              'word_id': current.wordId,
              'question_id': current.question.id,
              'kind': current.question.kind.name,
              'raw_answer': current.question.answer,
              'scoring_version': 5,
              'outcome': 'hinted',
              'correctness': 'correct',
              'hinted': false,
              'target_disclosed': false,
              'answer_contaminated': true,
            },
          ).toJson(),
        ], 1);
        final original = repo.answerById(attempt.eventId)!.encode();
        expect(
          repo.progress(current.senseId).effectiveOutcomes[attempt.eventId],
          AnswerOutcome.independent,
        );
        final count = session.questions.length;
        repo.advanceFeedback(session);
        expect(
          session.questions.length,
          count,
          reason: 'A restored pass must not append another test',
        );
        expect(
          session.lessonSenseIds,
          isEmpty,
          reason: 'A restored pass must not send the learner back to teaching',
        );
        expect(session.suspended, isEmpty);
        expect(session.index, queuedRetry ? 2 : 1);
        expect(repo.answerById(attempt.eventId)!.encode(), original);
      },
    );
  }

  testWidgets(
    'continue keeps saved feedback visible until the next question is ready',
    (tester) async {
      final session = repo.createSession(directTest: true)!;
      final first = session.currentQuestion!.question;
      repo.submit(session, first.answer);
      await tester.runAsync(app.ensureLearningView);
      final delayed = DelayedLearningController(app);
      final gate = Completer<void>();
      delayed.beforePreparation = () =>
          session.stage == SessionStage.quiz ? gate.future : null;
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: delayed, session: session),
        ),
      );
      expect(find.text('回答正确'), findsOneWidget);
      await tester.runAsync(() => tester.tap(find.text('继续')));
      await tester.pump();
      expect(session.stage, SessionStage.quiz);
      expect(
        find.text('回答正确'),
        findsOneWidget,
        reason: 'Do not destroy the feedback subtree while preparing the next question',
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      gate.complete();
      await settleLearningView(tester, delayed);
      expect(find.text('作答反馈'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('old saved feedback retains a verified Chinese sentence addition', (
    tester,
  ) async {
    List<WordEntry> content(bool translated) => List.generate(6, (i) {
      final json = fixtureWord(i).toJson();
      final sense = jsonMap((json['senses'] as List).single);
      sense['definition_en'] = 'A stable fixture meaning.';
      sense['questions'] = [
        for (final raw in sense['questions'] as List)
          {
            ...jsonMap(raw),
            'context': 'This word has a useful context.',
            'feedback':
                'This word has a useful context.\n${translated ? '这个词有实用的语境。\n' : ''}目标词：word$i',
          },
      ];
      json['senses'] = [sense];
      return WordEntry.fromJson(json);
    });
    await repo.loadContent(
      content(false),
      contentVersion: 'feedback-before-translation',
    );
    final session = repo.createSession(directTest: true)!;
    repo.submit(session, session.currentQuestion!.question.answer);
    await repo.loadContent(
      content(true),
      contentVersion: 'feedback-with-translation',
    );
    expect(
      repo.feedbackForSessionQuestion(session, session.currentQuestion!),
      contains('这个词有实用的语境。'),
    );
    await tester.runAsync(app.ensureLearningView);
    await tester.pumpWidget(
      MaterialApp(
        home: StudyScreen(app: app, session: session),
      ),
    );
    expect(
      find.textContaining('这个词有实用的语境。', findRichText: true),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  test(
    'a later dispute also controls Continue instead of the original pass',
    () {
      final session = repo.createSession(directTest: true)!;
      final current = session.currentQuestion!;
      final attempt = repo.submit(session, current.question.answer);
      repo.reportIssue(wordId: current.wordId, eventId: attempt.eventId);
      expect(
        repo.progress(current.senseId).effectiveOutcomes[attempt.eventId],
        AnswerOutcome.disputed,
      );
      final count = session.questions.length;
      repo.advanceFeedback(session);
      expect(
        session.questions.length > count ||
            session.suspended.contains(
              '${current.senseId}|${current.question.kind.name}',
            ),
        isTrue,
      );
      expect(
        repo.answerById(attempt.eventId)!.payload['outcome'],
        'independent',
      );
    },
  );

  testWidgets(
    'synced advancement replaces an open feedback without requiring another Continue click',
    (tester) async {
      final session = repo.createSession(directTest: true)!;
      repo.submit(session, session.currentQuestion!.question.answer);
      await tester.runAsync(app.ensureLearningView);
      final observed = DelayedLearningController(app);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: observed, session: session),
        ),
      );
      expect(find.text('作答反馈'), findsOneWidget);
      final remote = StudySession.fromJson(session.toJson());
      remote.index++;
      remote.stage = SessionStage.quiz;
      remote.draft = '';
      remote.meaningDraft = '';
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'remote-continue',
          deviceId: 'peer',
          deviceSeq: 1,
          generationId: repo.generationId,
          type: 'session_saved',
          learningDay: repo.learningDay,
          utc: now.add(const Duration(seconds: 1)),
          payload: {'session': remote.toJson()},
        ).toJson(),
      ], 1);
      await tester.runAsync(app.ensureLearningView);
      observed.notifyListeners();
      await tester.pump();
      expect(find.text('作答反馈'), findsNothing);
      expect(find.text('本组进度已更新，已恢复到最新位置。'), findsOneWidget);
      expect(repo.allEvents().where((e) => e.type == 'answer'), hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'continuous recall meaning and listening submissions advance exactly once per answer',
    (tester) async {
      final session = repo.createSession(directTest: true)!;
      // Native decoding/request ordering are tested at their own boundary.
      // This test drives all answer protocols through successful playback.
      final workflow = DelayedLearningController(app)
        ..playback = (_) async => true;
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: workflow, session: session),
        ),
      );
      await settleLearningView(tester, workflow);
      final questionCount = session.questions.length;
      var submitted = 0;
      final exercised = <QuizKind>{};
      Future<void> tap(String text) async {
        await tester.ensureVisible(find.text(text));
        await tester.runAsync(() => tester.tap(find.text(text)));
        await settleLearningView(tester, workflow);
      }

      while (session.stage != SessionStage.result &&
          submitted <= questionCount) {
        expect(session.stage, SessionStage.quiz);
        final current = session.currentQuestion!;
        final question = current.question;
        exercised.add(question.kind);
        if (question.kind == QuizKind.meaning) await tap('我已回想，核对含义');
        if (question.kind == QuizKind.listening) {
          await tap('播放单词');
          expect(
            session.listeningResponse?.playbackStarted,
            isTrue,
            reason: 'Successful word playback must unlock input locking',
          );
        }
        await tester.enterText(find.byType(TextField), question.answer);
        if (question.kind == QuizKind.listening) {
          await tap('锁定英语答案');
          expect(session.listeningResponse?.lockedAnswer, question.answer);
          await tap('播放句子');
          await tester.ensureVisible(
            find.widgetWithText(RadioListTile<String>, question.meaningAnswer!),
          );
          await tester.runAsync(
            () => tester.tap(
              find.widgetWithText(
                RadioListTile<String>,
                question.meaningAnswer!,
              ),
            ),
          );
          await settleLearningView(tester, app);
        }
        await tap('提交答案');
        submitted++;
        expect(session.stage, SessionStage.feedback);
        expect(find.text('回答正确'), findsOneWidget);
        expect(
          repo.allEvents().where((e) => e.type == 'answer'),
          hasLength(submitted),
        );
        await tap('继续');
        expect(session.index, submitted);
      }
      expect(exercised, QuizKind.values.toSet());
      expect(submitted, questionCount);
      expect(session.stage, SessionStage.result);
      expect(find.text('这一组已结束'), findsOneWidget);
      expect(session.suspended, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );
}
