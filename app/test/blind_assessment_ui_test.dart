// Necessary UI checks for blind assessment: a Chinese semantic cue without the
// English target/candidate list, deferred feedback, anonymous continuation, and
// a sentence-playback gate. A generic cloze alone can admit many reasonable
// words; preserving the requested meaning makes this a vocabulary-retrieval
// task rather than an underspecified reading exercise.
// The repository, media, secure storage, and player are isolated test fixtures.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/ui/app.dart';

import 'learning_view_test_support.dart';
import 'domain_repository_test.dart' show installFixtureMedia;

// Each cloze uses the actual builder's header and newline, with a real lemma
// occurring exactly once. Reusing the synthetic "independent context 0" fixture
// would miss the Chinese retrieval cue that the UI has to preserve while
// keeping the English target hidden.
const _rows = <List<String>>[
  [
    'accept',
    '接受',
    'She decided to accept the job offer.',
    'The school will accept applications until Friday.',
    'Please accept our invitation to the meeting.',
    'The shop does not accept damaged goods for return.',
  ],
  [
    'adapt',
    '适应',
    'The children soon adapt to their new school.',
    'The company must adapt to changes in demand.',
    'We need to adapt to the colder weather.',
    'Animals can adapt to a new environment.',
  ],
  [
    'adjust',
    '调整',
    'Please adjust the height of the chair.',
    'The technician will adjust the settings.',
    'You can adjust the temperature with this button.',
    'We need to adjust the schedule before Monday.',
  ],
  [
    'arrange',
    '安排',
    'Can you arrange a meeting for next week?',
    'We need to arrange transport to the airport.',
    'The manager will arrange an interview tomorrow.',
    'Please arrange a time to visit the school.',
  ],
  [
    'avoid',
    '避免',
    'We left early to avoid the traffic.',
    'You should avoid touching the hot surface.',
    'Careful planning can avoid unnecessary delays.',
    'Try to avoid making the same mistake again.',
  ],
  [
    'collect',
    '收集',
    'We collect rainwater in a large tank.',
    'The researchers collect samples from the river.',
    'Please collect the empty cups after the meeting.',
    'The volunteers collect books for the library.',
  ],
  [
    'compare',
    '比较',
    'We need to compare the prices before buying.',
    'The report will compare two methods.',
    'You can compare the results in this table.',
    'Students compare their answers after the test.',
  ],
  [
    'deliver',
    '递送',
    'The shop will deliver the furniture on Friday.',
    'Can you deliver this letter to the office?',
    'The driver will deliver the package this afternoon.',
    'We deliver fresh bread to the cafe every morning.',
  ],
  [
    'discover',
    '发现',
    'We hope to discover the cause of the problem.',
    'Researchers may discover a new species here.',
    'You can discover more about the town at the museum.',
    'The team worked hard to discover the missing evidence.',
  ],
  [
    'explain',
    '解释',
    'Can you explain the rule to the new students?',
    'The diagram will explain how the machine works.',
    'Please explain why the train was delayed.',
    'The guide can explain the history of the building.',
  ],
  [
    'protect',
    '保护',
    'A warm coat will protect you from the cold.',
    'We need to protect the river from pollution.',
    'These gloves protect your hands during the repair.',
    'A strong fence can protect the young trees.',
  ],
  [
    'restore',
    '恢复',
    'Engineers will restore power after the storm.',
    'We hope to restore the damaged painting.',
    'The repair should restore the original shape.',
    'A good rest can restore your energy.',
  ],
];

WordEntry _word(int index) {
  final row = _rows[index];
  final lemma = row[0], zh = row[1], id = 'w-$lemma-core';
  String feedback(String context) => '$context\n本句表示：$zh。\n目标词：$lemma · $zh';
  return WordEntry(
    id: 'w-$lemma',
    lemma: lemma,
    ipaUs: '/fixture/',
    ipaUk: '/fixture/',
    audioUs: 'audio/us/$lemma.mp3',
    audioUk: 'audio/uk/$lemma.mp3',
    modules: {
      '12': {'category': index < 6 ? 'daily' : 'academic_work'},
    },
    senses: [
      SenseEntry(
        id: id,
        pos: 'verb',
        definitionZh: zh,
        definitionEn: 'the action illustrated in the sentence',
        teaching: true,
        pronunciation: {'audio_us': 'audio/sense/us/$lemma.mp3'},
        questions: [
          for (var variant = 1; variant <= 2; variant++) ...[
            QuizQuestion(
              id: '$id-recall-$variant',
              kind: QuizKind.recall,
              prompt:
                  '用本义项目标词填空（$zh）：\n${row[variant + 1].replaceFirst(RegExp('\\b$lemma\\b'), '____')}',
              context: row[variant + 1],
              answer: lemma,
              accepted: [lemma],
              feedback: feedback(row[variant + 1]),
            ),
            QuizQuestion(
              id: '$id-meaning-$variant',
              kind: QuizKind.meaning,
              prompt: '先回想，再核对句中 $lemma 的意思：\n${row[variant + 1]}',
              context: row[variant + 1],
              answer: zh,
              accepted: [zh],
              choices: [zh, '取消', '隐藏', '推迟'],
              feedback: feedback(row[variant + 1]),
            ),
            QuizQuestion(
              id: '$id-listening-$variant',
              kind: QuizKind.listening,
              prompt: '听完整句子，输入正在检验的目标词，再回想并核对它在这句话中的含义；文字和释义在提交后显示。',
              context: row[variant + 3],
              answer: lemma,
              accepted: [lemma],
              meaningAnswer: zh,
              meaningChoices: [zh, '取消', '隐藏', '推迟'],
              audio: 'audio/listening/$lemma-$variant.mp3',
              feedback: feedback(row[variant + 3]),
            ),
          ],
        ],
      ),
    ],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory temp;
  late AppRepository repo;
  late AppController app;
  var failPlayback = false;
  final audioCalls = <MethodCall>[];
  final playerEventChannels = <String>{};

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    audioCalls.clear();
    failPlayback = false;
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
        audioCalls.add(call);
        final arguments = call.arguments as Map;
        final playerId = arguments['playerId'];
        if (call.method == 'create') {
          final name = 'xyz.luan/audioplayers/events/$playerId';
          playerEventChannels.add(name);
          messenger.setMockMethodCallHandler(
            MethodChannel(name),
            (_) async => null,
          );
        }
        if (call.method == 'setSourceUrl') {
          // The real plugin waits for this native prepared event before play()
          // can complete; returning null alone would not be a successful play.
          await messenger.handlePlatformMessage(
            'xyz.luan/audioplayers/events/$playerId',
            const StandardMethodCodec().encodeSuccessEnvelope({
              'event': 'audio.onPrepared',
              'value': true,
            }),
            (_) {},
          );
        }
        if (call.method == 'resume' && failPlayback) {
          throw PlatformException(code: 'fixture-playback-failed');
        }
        if (call.method == 'getDuration') return 1500;
        if (call.method == 'getCurrentPosition') return 1;
        return null;
      },
    );
    temp = await Directory.systemTemp.createTemp('shici-blind-ui-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'blind-ui-only',
      clock: () => DateTime.utc(2026, 10, 13, 0),
    );
    await repo.loadContent(
      List.generate(_rows.length, _word),
      contentVersion: 'blind-ui-fixture',
    );
    await installFixtureMedia(repo);
    repo.setSetting('new_limit', 4, shared: true);
    repo.setSetting('review_limit', 0, shared: true);
    repo.ensureTodayPlan();
    app = AppController.forTesting(repo);
  });

  final fixtureTest = learningViewFixtureTests(() => app);
  tearDown(() async {
    await temp.delete(recursive: true);
    for (final name in playerEventChannels) {
      messenger.setMockMethodCallHandler(MethodChannel(name), null);
    }
    playerEventChannels.clear();
  });

  fixtureTest(
    'Home blind entry keeps the Chinese semantic cue, hides the English target and defers answer feedback',
    (tester) async {
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(ShiciApp(app: app));
      await settleLearningView(tester, app);
      expect(find.text('开始词汇盲测'), findsOneWidget);
      final startBlind = tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '开始词汇盲测'))
          .onPressed!;
      await tester.runAsync(() async {
        // Two events can arrive before the first asynchronous start yields a
        // route. They must still create and open exactly one group.
        startBlind();
        startBlind();
      });
      await settleLearningView(tester, app);
      expect(repo.unfinishedSessions(), hasLength(1));
      final session = repo.loadSession()!;
      final current = session.currentQuestion!;
      final question = current.question;
      final sense = repo.sense(current.senseId)!;
      expect(session.blindTest, isTrue);
      expect(find.byType(StudyScreen), findsOneWidget);
      expect(find.byType(WordScreen), findsNothing);
      expect(find.byType(WordCard), findsNothing);
      expect(
        question.prompt,
        startsWith('用本义项目标词填空（${sense.definitionZh}）：\n'),
      );
      final displayedPrompt = tester
          .widget<LookupText>(find.byType(LookupText))
          .text;
      expect(displayedPrompt, contains('表达“${sense.definitionZh}”'));
      expect(displayedPrompt, endsWith(question.prompt.split('\n').last));
      expect(find.textContaining(sense.definitionZh), findsOneWidget);
      expect(
        find.textContaining(
          RegExp('\\b${question.answer}\\b', caseSensitive: false),
        ),
        findsNothing,
      );
      for (final id in session.senseIds) {
        expect(find.text(repo.wordForSense(id)!.lemma), findsNothing);
      }
      expect(find.text('看提示'), findsNothing);
      expect(find.text('查词'), findsNothing);
      await tester.enterText(find.byType(TextField), question.answer);
      await tester.ensureVisible(find.text('提交答案'));
      await tester.runAsync(() => tester.tap(find.text('提交答案')));
      await settleLearningView(tester, app);
      final saved = repo.loadSession()!;
      expect(saved.stage, SessionStage.quiz);
      expect(saved.currentQuestion!.wordId, isNot(current.wordId));
      expect(saved.attempts.single.rawAnswer, question.answer);
      expect(find.text('作答反馈'), findsNothing);
      expect(find.text('独立通过'), findsNothing);
      expect(find.textContaining('目标词：'), findsNothing);
      expect(find.textContaining(question.answer), findsNothing);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      expect(
        repo.allEvents().where((event) => event.type == 'feedback_revealed'),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
  );

  fixtureTest(
    'unfinished blind choices and the Home task list do not reveal their word set',
    (tester) async {
      final first = repo.createBlindTestSession(size: 5)!;
      final second = repo.createBlindTestSession(size: 5)!;
      final hidden = {...first.senseIds, ...second.senseIds};
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(ShiciApp(app: app));
      await settleLearningView(tester, app);
      for (final id in hidden) {
        expect(find.text(repo.wordForSense(id)!.lemma), findsNothing);
      }
      await tester.runAsync(() => tester.tap(find.text('继续词汇盲测')));
      await settleLearningView(tester, app);
      expect(find.text('继续哪个小组'), findsOneWidget);
      final dialog = find.byType(AlertDialog);
      expect(
        find.descendant(of: dialog, matching: find.text('词汇盲测')),
        findsNWidgets(2),
      );
      for (final id in hidden) {
        expect(
          find.descendant(
            of: dialog,
            matching: find.textContaining(repo.wordForSense(id)!.lemma),
          ),
          findsNothing,
        );
      }
      expect(
        find.descendant(of: dialog, matching: find.textContaining('/')),
        findsNothing,
      );
      await tester.runAsync(
        () => tester.tap(find.byKey(ValueKey('unfinished-${first.id}'))),
      );
      await settleLearningView(tester, app);
      expect(repo.loadSession()!.id, first.id);
      expect(find.byType(StudyScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  fixtureTest(
    'blind listening plays word then frozen-response context before exposing meaning choices',
    (tester) async {
      final session = repo.createBlindTestSession()!;
      while (session.currentQuestion!.question.kind != QuizKind.listening) {
        final question = session.currentQuestion!.question;
        repo.submit(
          session,
          question.answer,
          meaningAnswer: question.meaningAnswer,
        );
      }
      final question = session.currentQuestion!.question;
      final word = repo.wordForSessionSense(
        session,
        session.currentQuestion!.senseId,
      )!;
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: app, session: session),
        ),
      );
      await settleLearningView(tester, app);
      expect(find.text('播放词音'), findsNothing);
      expect(find.text('播放单词'), findsOneWidget);
      expect(find.text('播放句子'), findsNothing);
      await tester.enterText(find.byType(TextField), question.answer);
      await settleLearningView(tester, app);
      expect(find.byType(RadioListTile<String>), findsNothing);
      expect(find.text('提交答案'), findsNothing);
      expect(
        find.text(question.answer),
        findsOneWidget,
      ); // only the typed answer
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '锁定英语答案'))
            .onPressed,
        isNull,
      );
      expect(session.playedListeningQuestions, isNot(contains(question.id)));
      final answerCount = repo
          .allEvents()
          .where((event) => event.type == 'answer')
          .length;
      await tester.ensureVisible(find.text('播放单词'));
      final dynamic startWord = tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '播放单词'))
          .onPressed;
      await tester.runAsync(() async {
        await (startWord() as Future<void>).timeout(const Duration(seconds: 3));
      });
      // Render after the playback operation confirms native progress, rather
      // than assuming that a resume command acknowledgement proves a start.
      await tester.pump();
      expect(
        audioCalls
            .where((call) => call.method == 'setSourceUrl')
            .single
            .arguments['url'],
        '${repo.contentDir}/${word.senses.first.audioUs}',
      );
      expect(session.playedListeningQuestions, contains(question.id));
      await tester.runAsync(() async => app.audio.stop());
      await settleLearningView(tester, app);
      expect(find.byType(RadioListTile<String>), findsNothing);
      await tester.ensureVisible(find.text('锁定英语答案'));
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '锁定英语答案'))
            .onPressed,
        isNotNull,
      );
      await tester.runAsync(() => tester.tap(find.text('锁定英语答案')));
      await settleLearningView(tester, app);
      expect(tester.widget<TextField>(find.byType(TextField)).readOnly, isTrue);
      expect(
        repo.allEvents().where((event) => event.type == 'answer').length,
        answerCount,
      );
      expect(find.byType(RadioListTile<String>), findsNothing);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '提交答案'))
            .onPressed,
        isNull,
      );
      await tester.ensureVisible(find.text('播放句子'));
      final dynamic startContext = tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '播放句子'))
          .onPressed;
      await tester.runAsync(() async {
        await (startContext() as Future<void>).timeout(
          const Duration(seconds: 3),
        );
      });
      await tester.pump();
      expect(
        audioCalls
            .where((call) => call.method == 'setSourceUrl')
            .last
            .arguments['url'],
        '${repo.contentDir}/${question.audio}',
      );
      expect(session.listeningResponse!.contextPlaybackStarted, isTrue);
      await tester.runAsync(() async => app.audio.stop());
      await settleLearningView(tester, app);
      await tester.ensureVisible(find.text(question.meaningAnswer!));
      await tester.runAsync(
        () => tester.tap(find.text(question.meaningAnswer!)),
      );
      await settleLearningView(tester, app);
      await tester.ensureVisible(find.text('提交答案'));
      await tester.runAsync(() => tester.tap(find.text('提交答案')));
      await settleLearningView(tester, app);
      expect(
        repo.allEvents().where((event) => event.type == 'answer').length,
        answerCount + 1,
      );
      expect(session.stage, SessionStage.quiz);
      expect(find.textContaining('目标词：'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  fixtureTest(
    'failed listening playback keeps the English lock disabled and meaning choices hidden',
    (tester) async {
      final session = repo.createBlindTestSession()!;
      final listening = session.questions.firstWhere(
        (item) => item.question.kind == QuizKind.listening,
      );
      session.questions
        ..remove(listening)
        ..insert(0, listening);
      failPlayback = true;
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: app, session: session),
        ),
      );
      await settleLearningView(tester, app);
      expect(find.text(listening.question.answer), findsNothing);
      expect(find.byType(RadioListTile<String>), findsNothing);
      await tester.runAsync(() async {
        await tester.tap(find.text('播放单词'));
        await Future<void>.delayed(Duration.zero);
      });
      await settleLearningView(tester, app);
      expect(session.listeningResponse?.playbackStarted == true, isFalse);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '锁定英语答案'))
            .onPressed,
        isNull,
      );
      expect(find.byType(RadioListTile<String>), findsNothing);
      expect(
        repo.allEvents().where((event) => event.type == 'answer'),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
  );

  fixtureTest(
    'blind result dispute targets an earlier attempt and preserves other original answers',
    (tester) async {
      final session = repo.createBlindTestSession(size: 4)!;
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: app, session: session),
        ),
      );
      await settleLearningView(tester, app);
      expect(find.text('对此判分有争议'), findsNothing);
      expect(find.text('查看本词作答'), findsNothing);

      while (session.stage != SessionStage.result) {
        final question = session.currentQuestion!.question;
        if (question.kind == QuizKind.listening) {
          repo.markListeningPlayed(session);
          repo.lockListeningAnswer(session, question.answer);
          repo.markListeningContextPlayed(session);
        }
        repo.submit(
          session,
          question.answer,
          meaningAnswer: question.meaningAnswer,
        );
      }
      await tester.runAsync(() async {
        app.saved();
        await app.ensureLearningView();
      });
      await settleLearningView(tester, app);
      final earlier = session.attempts.firstWhere(
        (attempt) =>
            attempt.senseId == session.senseIds.first &&
            session.questions.any(
              (item) =>
                  item.question.id == attempt.questionId &&
                  item.question.kind == QuizKind.recall,
            ),
      );
      final other = session.attempts.last;
      expect(earlier.eventId, isNot(other.eventId));
      expect(session.lastAttempt!.eventId, other.eventId);
      final earlierOriginal = repo
          .allEvents()
          .firstWhere((event) => event.eventId == earlier.eventId)
          .toJson();
      final otherOriginal = repo
          .allEvents()
          .firstWhere((event) => event.eventId == other.eventId)
          .toJson();
      final word = repo.wordForSense(earlier.senseId)!;
      final resultCard = find.ancestor(
        of: find.text(word.lemma),
        matching: find.byType(Card),
      );
      final details = find.descendant(
        of: resultCard,
        matching: find.byType(ExpansionTile),
      );
      await tester.ensureVisible(details);
      await tester.runAsync(() => tester.tap(details));
      await settleLearningView(tester, app);
      final button = find.byKey(ValueKey('blind-dispute-${earlier.eventId}'));
      await tester.ensureVisible(button);
      await tester.runAsync(() => tester.tap(button));
      await settleLearningView(tester, app);
      expect(find.text('判分有争议'), findsOneWidget);
      await tester.runAsync(() => tester.tap(find.text('提交报告')));
      await settleLearningView(tester, app);

      final issue = repo.allEvents().singleWhere(
        (event) => event.type == 'issue_report',
      );
      expect(issue.payload['event_id'], earlier.eventId);
      expect(issue.payload['word_id'], word.id);
      expect(issue.payload['sense_id'], earlier.senseId);
      expect(issue.payload['question_id'], earlier.questionId);
      expect(
        repo
            .allEvents()
            .singleWhere((event) => event.type == 'dispute')
            .payload['event_ids'],
        [earlier.eventId],
      );
      expect(
        repo.progress(earlier.senseId).effectiveOutcomes[earlier.eventId],
        AnswerOutcome.disputed,
      );
      expect(
        repo.progress(other.senseId).effectiveOutcomes[other.eventId],
        AnswerOutcome.independent,
      );
      expect(
        repo
            .allEvents()
            .firstWhere((event) => event.eventId == earlier.eventId)
            .toJson(),
        earlierOriginal,
      );
      expect(
        repo
            .allEvents()
            .firstWhere((event) => event.eventId == other.eventId)
            .toJson(),
        otherOriginal,
      );
      expect(earlier.rawAnswer, earlierOriginal['payload']['raw_answer']);
      expect(other.rawAnswer, otherOriginal['payload']['raw_answer']);
      expect(session.lastAttempt!.eventId, other.eventId);
      expect(
        find.descendant(of: resultCard, matching: find.text('争议待复核')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  fixtureTest(
    'selected word practice explains why its exposed target cannot count as independent',
    (tester) async {
      final session = repo.createSession(
        senseId: 'w-accept-core',
        directTest: true,
      )!;
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: app, session: session),
        ),
      );
      await settleLearningView(tester, app);
      expect(session.targetDisclosed, isTrue);
      expect(find.text('本次为单词练习，不能据此确认掌握。'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
