// Immediate feedback reports response correctness separately from independent
// evidence. All events and media below belong to temporary synthetic fixtures.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/ui/app.dart';

import 'learning_view_test_support.dart';

WordEntry fixtureWord(int i) => WordEntry(
  id: 'w$i',
  lemma: 'word$i',
  ipaUs: 'wɜːd',
  ipaUk: 'wɜːd',
  audioUs: 'audio/us$i.mp3',
  audioUk: 'audio/uk$i.mp3',
  senses: [
    SenseEntry(
      id: 's$i',
      definitionZh: '目标含义$i',
      questions: [
        for (final kind in QuizKind.values)
          for (var variant = 0; variant < 3; variant++)
            QuizQuestion(
              id: 'q-$i-${kind.name}-$variant',
              kind: kind,
              prompt: 'Synthetic independent context $variant',
              answer: kind == QuizKind.meaning
                  ? '目标含义$i'
                  : kind == QuizKind.listening && i == 0
                  ? 'do'
                  : 'word$i',
              acceptedByAccent: kind == QuizKind.listening && i == 0
                  ? {
                      'us': ['dew'],
                    }
                  : {},
              audio: kind == QuizKind.listening ? 'audio/listen$i.mp3' : '',
              meaningAnswer: kind == QuizKind.listening ? '正确含义$i' : null,
              meaningChoices: kind == QuizKind.listening
                  ? ['正确含义$i', '错误含义$i']
                  : [],
              feedback: '目标词：word$i；正确含义$i',
            ),
      ],
    ),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory fixtureDir;
  late AppRepository repo;
  late AppController app;
  final testNow = DateTime.utc(2026, 10, 21, 4);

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
    fixtureDir = await Directory.systemTemp.createTemp('shici-feedback-');
    repo = await AppRepository.init(
      '${fixtureDir.path}/data',
      '${fixtureDir.path}/content',
      deviceId: 'ui-feedback-fixture',
      clock: () => testNow,
    );
    await repo.loadContent(
      List.generate(6, fixtureWord),
      contentVersion: 'ui-feedback',
    );
    for (final word in repo.words) {
      for (final path in {
        word.audioUs,
        word.audioUk,
        for (final sense in word.senses)
          for (final q in sense.questions) q.audio,
      }..remove('')) {
        final file = File('${repo.contentDir}/$path');
        await file.parent.create(recursive: true);
        await file.writeAsBytes([1]);
      }
    }
    repo.ensureTodayPlan();
    app = AppController.forTesting(repo);
  });

  tearDown(() async {
    await disposeLearningViewApp(app);
    await fixtureDir.delete(recursive: true);
  });

  Future<void> showFeedback(WidgetTester tester, StudySession session) async {
    expect(await tester.runAsync(app.ensureLearningView), isTrue);
    await tester.pumpWidget(
      MaterialApp(
        home: StudyScreen(app: app, session: session),
      ),
    );
    await settleLearningView(tester, app);
    expect(tester.takeException(), isNull);
  }

  StudySession listeningSession() {
    final session = repo.createSession(directTest: true)!;
    final listening = session.questions.firstWhere(
      (q) => q.senseId == 's0' && q.question.kind == QuizKind.listening,
    );
    session.questions
      ..remove(listening)
      ..insert(0, listening);
    repo.saveSession(session, sync: true);
    return session;
  }

  void prepareListening(
    StudySession session,
    String answer, {
    String accent = 'us',
  }) {
    repo.markListeningPlayed(session, audioAccent: accent);
    repo.lockListeningAnswer(session, answer);
    repo.markListeningContextPlayed(session);
  }

  testWidgets(
    'correct answer has no interleaving penalty or user-facing spacing requirement',
    (tester) async {
      final session = repo.createSession(directTest: true)!;
      expect(session.targetDisclosed, isFalse);
      final current = session.currentQuestion!;
      repo.registerLookup(current.wordId);
      final result = repo.submit(session, current.question.answer);
      expect(result.outcome, AnswerOutcome.independent);
      expect(session.hinted, isFalse);
      final before = repo.answerById(result.eventId)!.encode();
      expect(repo.answerById('missing-answer'), isNull);
      final nonAnswer = repo.allEvents().firstWhere((e) => e.type != 'answer');
      expect(repo.answerById(nonAnswer.eventId), isNull);

      await showFeedback(tester, session);

      expect(find.text('回答正确'), findsOneWidget);
      expect(find.text('本次检验间隔不足，需穿插其他词后再独立复测。'), findsNothing);
      expect(find.text('你的答案：${current.question.answer}'), findsOneWidget);
      expect(find.textContaining('查词'), findsNothing);
      expect(repo.answerById(result.eventId)!.encode(), before);
    },
  );

  testWidgets('wrong hinted answer is never described as correct', (
    tester,
  ) async {
    final session = repo.createSession(directTest: true)!;
    repo.markHint(session);
    final result = repo.submit(session, 'wrong-spelling');
    expect(result.outcome, AnswerOutcome.hinted);
    // The explanation comes from the saved answer even if this draft flag changes.
    session.hinted = false;

    await showFeedback(tester, session);

    expect(find.text('回答需更正'), findsOneWidget);
    expect(find.text('回答正确'), findsNothing);
    expect(find.text('本题已记录使用提示，需重新独立检验。'), findsNothing);
  });

  for (final wrong in [false, true]) {
    testWidgets(
      'spacing helper explains ${wrong ? 'wrong' : 'correct'} response without inventing hint use',
      (tester) async {
        final session = repo.createSession(directTest: true)!;
        final current = session.currentQuestion!;
        session.spacingHelperSenseIds.add(current.senseId);
        final result = repo.submit(
          session,
          wrong ? 'wrong-spelling' : current.question.answer,
        );
        expect(result.outcome, AnswerOutcome.hinted);
        await showFeedback(tester, session);
        expect(find.text(wrong ? '回答需更正' : '回答正确'), findsOneWidget);
        expect(find.text('本题用于穿插其他词复习，不计为新的独立完成。'), findsNothing);
        expect(find.text('本题已记录使用提示，需重新独立检验。'), findsNothing);
        expect(find.text('独立通过'), findsNothing);
      },
    );
  }

  testWidgets(
    'correct answer with saved hint and selected target has the recorded reason',
    (tester) async {
      final hinted = repo.createSession(directTest: true)!;
      repo.markHint(hinted);
      repo.submit(hinted, hinted.currentQuestion!.question.answer);
      await showFeedback(tester, hinted);
      expect(find.text('回答正确'), findsOneWidget);
      expect(find.text('本题已记录使用提示，需重新独立检验。'), findsNothing);

      final practice = repo.createSession(senseId: 's1', directTest: true)!;
      repo.submit(practice, practice.currentQuestion!.question.answer);
      await tester.pumpWidget(const SizedBox());
      await showFeedback(tester, practice);
      expect(find.text('回答正确'), findsOneWidget);
      expect(find.text('本次练习已公开目标词，需在混合检验中独立作答。'), findsNothing);
    },
  );

  testWidgets(
    'correct listening English and wrong meaning identify only meaning for correction',
    (tester) async {
      final session = listeningSession();
      final q = session.currentQuestion!.question;
      final wrongMeaning = q.meaningChoices.firstWhere(
        (choice) => choice != q.meaningAnswer,
      );
      prepareListening(session, q.answer);
      final result = repo.submit(
        session,
        q.answer,
        meaningAnswer: wrongMeaning,
      );
      expect(result.outcome, AnswerOutcome.incorrect);

      await showFeedback(tester, session);

      expect(find.text('回答需更正'), findsOneWidget);
      expect(find.text('英语答案：${q.answer}（正确）'), findsOneWidget);
      expect(find.text('所选含义：$wrongMeaning（需更正）'), findsOneWidget);
      expect(find.text('英语答案：${q.answer}（需更正）'), findsNothing);
    },
  );

  testWidgets(
    'wrong listening English and correct meaning identify only English for correction',
    (tester) async {
      final session = listeningSession();
      final q = session.currentQuestion!.question;
      prepareListening(session, 'wrong-spelling');
      repo.submit(session, 'wrong-spelling', meaningAnswer: q.meaningAnswer);

      await showFeedback(tester, session);

      expect(find.text('英语答案：wrong-spelling（需更正）'), findsOneWidget);
      expect(find.text('所选含义：${q.meaningAnswer}（正确）'), findsOneWidget);
      expect(find.text('回答需更正'), findsOneWidget);
    },
  );

  for (final correctMeaning in [true, false]) {
    testWidgets(
      'hinted listening checks both saved parts: meaning correct=$correctMeaning',
      (tester) async {
        final session = listeningSession();
        final q = session.currentQuestion!.question;
        final meaning = correctMeaning
            ? q.meaningAnswer!
            : q.meaningChoices.firstWhere(
                (choice) => choice != q.meaningAnswer,
              );
        repo.markHint(session);
        prepareListening(session, q.answer);
        final result = repo.submit(session, q.answer, meaningAnswer: meaning);
        expect(result.outcome, AnswerOutcome.hinted);

        await showFeedback(tester, session);

        expect(find.text(correctMeaning ? '回答正确' : '回答需更正'), findsOneWidget);
        expect(find.text('英语答案：${q.answer}（正确）'), findsOneWidget);
        expect(
          find.text('所选含义：$meaning（${correctMeaning ? '正确' : '需更正'}）'),
          findsOneWidget,
        );
        expect(find.text('本题已记录使用提示，需重新独立检验。'), findsNothing);
      },
    );
  }

  testWidgets(
    'feedback uses saved listening accent and meaning rather than changed draft state',
    (tester) async {
      final session = listeningSession();
      final q = session.currentQuestion!.question;
      prepareListening(session, 'dew', accent: 'us');
      final result = repo.submit(
        session,
        'dew',
        meaningAnswer: q.meaningAnswer,
      );
      expect(result.outcome, AnswerOutcome.independent);
      session.meaningDraft = '后来改过的草稿';
      session.listeningResponse!.wordAudioAccent = 'uk';

      await showFeedback(tester, session);

      expect(find.text('回答正确'), findsOneWidget);
      expect(find.text('英语答案：dew（正确）'), findsOneWidget);
      expect(find.text('所选含义：${q.meaningAnswer}（正确）'), findsOneWidget);
      expect(find.textContaining('后来改过的草稿'), findsNothing);
    },
  );

  testWidgets(
    'late lookup in another question does not downgrade a correct response',
    (tester) async {
      final session = repo.createSession(directTest: true)!;
      final current = session.currentQuestion!;
      final result = repo.submit(session, current.question.answer);
      expect(result.outcome, AnswerOutcome.independent);
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'ui-late-earlier-exposure',
          deviceId: 'ui-peer',
          deviceSeq: 1,
          generationId: repo.generationId,
          type: 'lookup_revealed',
          learningDay: repo.learningDay,
          utc: testNow.subtract(const Duration(seconds: 1)),
          payload: {'word_id': current.wordId},
        ).toJson(),
      ], 1);
      expect(
        repo.progress(current.senseId).effectiveOutcomes[result.eventId],
        AnswerOutcome.independent,
      );

      await showFeedback(tester, session);

      expect(find.text('回答正确'), findsOneWidget);
      expect(find.text('这次作答的判定已更新，需重新核实。原回答已保留。'), findsNothing);
      expect(find.textContaining('内容或判分已修订'), findsNothing);
      expect(
        repo.answerById(result.eventId)!.payload['outcome'],
        'independent',
      );
    },
  );
  testWidgets(
    'saved feedback renders in the first frame while learning projection is cold',
    (tester) async {
      final session = repo.createSession(directTest: true)!;
      final q = session.currentQuestion!.question;
      repo.submit(session, q.answer);
      expect(repo.learningViewIsCurrent, isFalse);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: app, session: session),
        ),
      );
      expect(find.text('回答正确'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('你的答案：${q.answer}'), findsOneWidget);
      expect(repo.learningViewIsCurrent, isFalse);
      expect(tester.takeException(), isNull);
    },
  );
}
