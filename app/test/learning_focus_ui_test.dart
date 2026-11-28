// Three concrete regressions: visible search answers must affect blind scoring,
// an already-passed dimension must not be taught again, and pending reviews must
// not disclose their answers before the learner starts them.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/ui/app.dart';

import 'learning_view_test_support.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, blindFixtureStartingWith;

WordEntry focusWord(int index, {bool sampledCategory = false}) {
  final json = makeWord(index).toJson();
  if (sampledCategory) {
    // A sole member of one category is guaranteed to join a real mixed blind
    // sample. No candidate is selected by opening its word or sense in the UI.
    json['modules'] = {
      '12': {'category': index == 49 ? 'daily' : 'other'},
    };
  }
  if (index == 0) {
    final modules = jsonMap(json['modules']);
    modules['etymology'] = '完整词源资料哨兵';
    json['modules'] = modules;
    final sense = jsonMap((json['senses'] as List).single);
    sense['definition_en'] = 'Full English definition sentinel.';
    sense['collocations'] = ['full collocation sentinel'];
    sense['examples'] = [
      {'en': 'Use word0 when describing this example.', 'zh': '使用词义0说明这个例子。'},
    ];
    sense['questions'] = [
      for (final raw in sense['questions'] as List)
        {
          ...jsonMap(raw),
          'context': 'Use word0 in independent sentence ${jsonMap(raw)['id']}.',
        },
    ];
    json['senses'] = [sense];
  }
  return WordEntry.fromJson(json);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final eventChannels = <String>{};
  var now = DateTime.utc(2026, 10, 13, 0);
  late Directory temp;
  late AppRepository repo;
  late AppController app;
  final widgetTest = learningViewFixtureTests(() => app);

  setUp(() async {
    now = DateTime.utc(2026, 10, 13, 0);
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
          final name = 'xyz.luan/audioplayers/events/$id';
          eventChannels.add(name);
          messenger.setMockMethodCallHandler(
            MethodChannel(name),
            (_) async => null,
          );
        }
        return null;
      },
    );
    temp = await Directory.systemTemp.createTemp('shici-learning-focus-ui-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'learning-focus-ui-only',
      clock: () => now,
    );
    await repo.loadContent(
      List.generate(6, focusWord),
      contentVersion: 'learning-focus-fixture',
    );
    await installFixtureMedia(repo);
    repo.setSetting('new_limit', 6, shared: true);
    repo.setSetting('review_limit', 0, shared: true);
    app = AppController.forTesting(repo);
  });

  tearDown(() async {
    // The widget wrapper has already disposed the controller and drained its
    // native readers while Flutter could still pump their fake-zone callbacks.
    repo.close();
    if (!temp.absolute.path.startsWith(Directory.systemTemp.absolute.path) ||
        !temp.path
            .split(Platform.pathSeparator)
            .last
            .startsWith('shici-learning-focus-ui-')) {
      throw StateError('Unexpected temporary learning profile');
    }
    await temp.delete(recursive: true);
    for (final name in [
      ...eventChannels,
      'xyz.luan/audioplayers',
      'xyz.luan/audioplayers.global',
      'xyz.luan/audioplayers.global/events',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), null);
    }
    eventChannels.clear();
  });

  List<LearningEvent> passes(
    int index,
    Iterable<QuizKind> kinds, {
    required String prefix,
    required DateTime utc,
    required String day,
    int sequenceStart = 0,
  }) => [
    for (final kind in kinds)
      LearningEvent(
        eventId: '$prefix-$index-${kind.name}',
        deviceId: 'learning-focus-history',
        deviceSeq: sequenceStart + kind.index + 1,
        generationId: repo.generationId,
        type: 'answer',
        utc: utc,
        learningDay: day,
        payload: {
          'sense_id': 's$index',
          'word_id': 'w$index',
          'kind': kind.name,
          'question_id': 'q-$index-${kind.name}-0',
          'outcome': 'independent',
          'feedback_revealed': false,
        },
      ),
  ];

  widgetTest(
    'visible library results record exposure once and affect the following blind answer',
    (tester) async {
      await tester.runAsync(() async {
        await repo.loadContent(
          List.generate(50, (index) => focusWord(index, sampledCategory: true)),
          contentVersion: 'learning-focus-library-50',
        );
        await installFixtureMedia(repo);
      });
      repo.ensureTodayPlan();
      expect(await tester.runAsync(app.ensureLearningView), isTrue);
      await tester.pumpWidget(ShiciApp(app: app));
      await settleLearningView(tester, app);
      await tester.tap(find.text('词库'));
      await settleLearningView(tester, app);
      expect(find.text('word0').hitTestable(), findsOneWidget);

      List<LearningEvent> exposures() => repo
          .allEvents()
          .where((event) => event.type == 'lookup_revealed')
          .toList();
      expect(
        exposures().any((event) => event.payload['word_id'] == 'w0'),
        isTrue,
      );
      expect(
        exposures().any((event) => event.payload['word_id'] == 'w49'),
        isFalse,
      );
      final initialCounts = <String, int>{};
      for (final event in exposures()) {
        final id = event.payload['word_id'].toString();
        initialCounts[id] = (initialCounts[id] ?? 0) + 1;
      }
      app.saved();
      await settleLearningView(tester, app);
      final sameVisibilityCounts = <String, int>{};
      for (final event in exposures()) {
        final id = event.payload['word_id'].toString();
        sameVisibilityCounts[id] = (sameVisibilityCounts[id] ?? 0) + 1;
      }
      expect(sameVisibilityCounts, initialCounts);
      expect(initialCounts['w0'], 1);
      final libraryList = find.byType(ListView).first;
      await tester.drag(libraryList, const Offset(0, -1500));
      await settleLearningView(tester, app);
      expect(find.text('word0').hitTestable(), findsNothing);
      expect(
        exposures().where((event) => event.payload['word_id'] == 'w0'),
        hasLength(1),
      );
      await tester.drag(libraryList, const Offset(0, 1500));
      await settleLearningView(tester, app);
      expect(find.text('word0').hitTestable(), findsOneWidget);
      expect(
        exposures().where((event) => event.payload['word_id'] == 'w0'),
        hasLength(2),
      );
      app.saved();
      await settleLearningView(tester, app);
      expect(
        exposures().where((event) => event.payload['word_id'] == 'w0'),
        hasLength(2),
      );

      await tester.enterText(
        find.byKey(const ValueKey('library-search')),
        '词义49',
      );
      await settleLearningView(tester, app);
      expect(find.text('word49').hitTestable(), findsOneWidget);
      expect(find.byType(WordScreen), findsNothing);
      expect(
        exposures().where((event) => event.payload['word_id'] == 'w49'),
        hasLength(1),
      );
      await tester.tap(find.text('学习'));
      await settleLearningView(tester, app);
      final session = blindFixtureStartingWith(repo, 's49');
      expect(session.blindTest, isTrue);
      expect(session.targetDisclosed, isFalse);
      expect(session.currentQuestion!.senseId, 's49');
      final result = repo.submit(
        session,
        session.currentQuestion!.question.answer,
      );
      expect(result.outcome, AnswerOutcome.hinted);
      expect(repo.progress('s49').passedKinds, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  widgetTest(
    'partial teaching presents only missing listening and preserves existing independent evidence',
    (tester) async {
      final originals = passes(
        0,
        [QuizKind.recall, QuizKind.meaning],
        prefix: 'partial-passed',
        utc: now.subtract(const Duration(hours: 1)),
        day: repo.learningDay,
      );
      repo.mergeRemoteEvents(
        originals.map((event) => event.toJson()).toList(),
        2,
      );
      final encodedBefore = {
        for (final event in originals) event.eventId: event.encode(),
      };
      repo.ensureTodayPlan();
      final session = repo.createSession(mode: 'new')!;
      expect(session.senseIds, contains('s0'));
      expect(session.currentLesson, 's0');
      expect(session.requiredKindsBySense['s0'], [QuizKind.listening]);
      expect(repo.progress('s0').passedKinds, {
        QuizKind.recall,
        QuizKind.meaning,
      });
      expect(await tester.runAsync(app.ensureLearningView), isTrue);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: shiciLocalizations,
          supportedLocales: const [Locale('zh', 'CN')],
          locale: const Locale('zh', 'CN'),
          home: StudyScreen(app: app, session: session),
        ),
      );
      await settleLearningView(tester, app);
      expect(find.text('补学：听音识词'), findsOneWidget);
      expect(find.text('播放词音'), findsOneWidget);
      expect(find.text('播放句子'), findsNothing);
      const teachingSentence = 'Use word0 when describing this example.';
      expect(
        session.questions
            .where((question) => question.senseId == 's0')
            .any((question) => question.question.context == teachingSentence),
        isFalse,
      );
      expect(
        find.byWidgetPredicate(
          (widget) => widget is LookupText && widget.text == teachingSentence,
        ),
        findsOneWidget,
      );
      expect(find.text('使用词义0说明这个例子。'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is LookupText &&
              widget.text.startsWith('Use word0 in independent sentence '),
        ),
        findsNothing,
      );
      expect(find.byType(WordCard), findsNothing);
      expect(find.text('Full English definition sentinel.'), findsNothing);
      expect(find.textContaining('full collocation sentinel'), findsNothing);
      expect(find.textContaining('完整词源资料哨兵'), findsNothing);
      expect(repo.progress('s0').passedKinds, {
        QuizKind.recall,
        QuizKind.meaning,
      });
      final after = {
        for (final event in repo.allEvents()) event.eventId: event.encode(),
      };
      for (final entry in encodedBefore.entries) {
        expect(after[entry.key], entry.value);
      }
      expect(
        repo.allEvents().where((event) => event.type == 'answer'),
        hasLength(2),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  widgetTest(
    'home keeps pending review answers hidden and completed tasks require explicit expansion',
    (tester) async {
      final previousDay = LearningEngine.dayAfter(repo.learningDay, -1);
      final history = [
        for (var index = 0; index < 6; index++)
          ...passes(
            index,
            QuizKind.values,
            prefix: 'review-history',
            utc: now.subtract(const Duration(days: 1)),
            day: previousDay,
            sequenceStart: index * 3,
          ),
      ];
      repo.mergeRemoteEvents(
        history.map((event) => event.toJson()).toList(),
        18,
      );
      // Setting events use UTC then event ID to choose their shared winner.
      // Advance beyond setUp rather than letting identical fixture timestamps
      // make the later daily limits depend on random event IDs.
      now = now.add(const Duration(milliseconds: 1));
      repo.setSetting('new_limit', 0, shared: true);
      repo.setSetting('review_limit', 6, shared: true);
      repo.ensureTodayPlan();
      expect(
        repo.todayTasks(),
        hasLength(6),
        reason:
            'day=${repo.learningDay}, '
            'complete=${repo.progress('s0').initiallyComplete}, '
            'due=${repo.progress('s0').dueLearningDay}, '
            'limits=${repo.sharedSettings['new_limit']}/'
            '${repo.sharedSettings['review_limit']}',
      );
      expect(repo.todayTasks().every((task) => task.kind == 'review'), isTrue);
      expect(repo.todayTasks().any((task) => task.completed), isFalse);
      expect(await tester.runAsync(app.ensureLearningView), isTrue);
      await tester.pumpWidget(ShiciApp(app: app));
      await settleLearningView(tester, app);
      await tester.drag(find.byType(ListView).first, const Offset(0, -1000));
      await settleLearningView(tester, app);
      expect(find.text('待复习 6 项'), findsOneWidget);
      for (var index = 0; index < 6; index++) {
        expect(find.text('word$index'), findsNothing);
        expect(find.textContaining('词义$index'), findsNothing);
      }
      expect(
        repo.allEvents().where((event) => event.type == 'lookup_revealed'),
        isEmpty,
      );

      final completed = passes(
        5,
        QuizKind.values,
        prefix: 'completed-review',
        utc: now,
        day: repo.learningDay,
        sequenceStart: 18,
      );
      repo.mergeRemoteEvents(
        completed.map((event) => event.toJson()).toList(),
        21,
      );
      expect(
        repo.todayTasks().singleWhere((task) => task.senseId == 's5').completed,
        isTrue,
      );
      app.saved();
      await settleLearningView(tester, app);
      expect(find.text('word5'), findsNothing);
      final completedHeader = find.textContaining('查看已完成任务');
      await tester.ensureVisible(completedHeader);
      await settleLearningView(tester, app);
      await tester.tap(completedHeader);
      await settleLearningView(tester, app);
      expect(find.text('word5'), findsOneWidget);
      expect(find.textContaining('词义5'), findsOneWidget);
      expect(find.text('word0'), findsNothing);
      expect(find.textContaining('词义0'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
