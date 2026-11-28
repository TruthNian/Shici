import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/ui/app.dart';

import 'domain_repository_test.dart' show makeWord;
import 'learning_view_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final channels = <String>{};
  final now = DateTime.utc(2026, 11, 14, 12);
  late Directory temp;
  late AppRepository repo;
  late AppController app;

  setUp(() async {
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
          final name =
              'xyz.luan/audioplayers/events/${(call.arguments as Map)['playerId']}';
          channels.add(name);
          messenger.setMockMethodCallHandler(
            MethodChannel(name),
            (_) async => null,
          );
        }
        return null;
      },
    );
    temp = await Directory.systemTemp.createTemp('shici-plan-ranking-ui-');
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'plan-ranking-ui',
      clock: () => now,
    );
    await repo.loadContent(List.generate(12, makeWord));
    repo.setSetting('new_limit', 0, shared: true);
    repo.setSetting('review_limit', 0, shared: true);
    app = AppController.forTesting(repo);
  });

  tearDown(() async {
    await disposeLearningViewApp(app);
    await temp.delete(recursive: true);
    for (final name in [
      ...channels,
      'xyz.luan/audioplayers',
      'xyz.luan/audioplayers.global',
      'xyz.luan/audioplayers.global/events',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), null);
    }
    channels.clear();
  });

  Future<void> showHome(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 2200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    expect(await tester.runAsync(app.ensureLearningView), isTrue);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh', 'CN'),
        supportedLocales: const [Locale('zh', 'CN')],
        localizationsDelegates: shiciLocalizations,
        home: HomeScreen(app: app),
      ),
    );
    await settleLearningView(tester, app);
  }

  LearningEvent answer(
    int word,
    int sequence,
    String outcome, {
    String? correctness,
    bool hinted = false,
  }) => LearningEvent(
    eventId: 'ranking-answer-$sequence',
    deviceId: 'ranking-peer',
    deviceSeq: sequence,
    generationId: repo.generationId,
    type: 'answer',
    utc: now.subtract(Duration(minutes: 1, seconds: 10 - sequence)),
    learningDay: repo.learningDay,
    payload: {
      'word_id': 'w$word',
      'sense_id': 's$word',
      'kind': QuizKind.recall.name,
      'outcome': outcome,
      'correctness': ?correctness,
      'scoring_version': 6,
      'hinted': hinted,
      'target_disclosed': false,
      'feedback_revealed': false,
    },
  );

  testWidgets('daily quantities reject over 1000 and save a valid 1000 total', (
    tester,
  ) async {
    await showHome(tester);
    await tester.tap(find.text('调整今日量'));
    await tester.pumpAndSettle();
    final newField = find.byKey(const ValueKey('daily-new-limit'));
    final reviewField = find.byKey(const ValueKey('daily-review-limit'));
    final save = find.byKey(const ValueKey('save-daily-limits'));
    await tester.enterText(newField, '800');
    await tester.enterText(reviewField, '300');
    await tester.pump();
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    expect(find.text('新学和复习合计不能超过1000。'), findsOneWidget);
    await tester.enterText(reviewField, '200');
    await tester.pump();
    expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
    await tester.tap(save);
    await settleLearningView(tester, app);
    expect(repo.sharedSettings['new_limit'], 800);
    expect(repo.sharedSettings['review_limit'], 200);
    expect(find.byKey(const ValueKey('daily-new-limit')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'today plan can be read without starting a task; study is explicit',
    (tester) async {
      repo.setSetting('new_limit', 4, shared: true);
      repo.ensureTodayPlan();
      await showHome(tester);
      await tester.tap(find.byKey(const ValueKey('today-task-entry-new')));
      await settleLearningView(tester, app);
      expect(find.text('4 个义项 · 点击词条查看内容'), findsOneWidget);
      expect(repo.unfinishedSessions(), isEmpty);
      expect(
        repo.allEvents().where((event) => event.type == 'answer'),
        isEmpty,
      );
      final task = repo.todayTasks().first;
      final row = find.byKey(ValueKey('today-task-${task.id}'));
      await tester.tap(
        find.descendant(
          of: row,
          matching: find.text(repo.word(task.wordId)!.lemma),
        ),
      );
      await settleLearningView(tester, app);
      expect(find.byType(WordScreen), findsOneWidget);
      expect(repo.unfinishedSessions(), isEmpty);
      await tester.tap(find.byType(BackButton).last);
      await settleLearningView(tester, app);
      await tester.tap(find.byKey(ValueKey('study-task-${task.senseId}')));
      await settleLearningView(tester, app);
      expect(find.byType(StudyScreen), findsOneWidget);
      expect(repo.loadSession()!.senseIds, contains(task.senseId));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('continue on a task resumes its own group', (tester) async {
    repo.setDailyLimits(6, 0);
    repo.ensureTodayPlan();
    final first = repo.createSession(mode: 'new')!;
    final second = repo.createSession(mode: 'new')!;
    expect(first.id, isNot(second.id));
    await showHome(tester);
    await tester.tap(find.byKey(const ValueKey('today-task-entry-new')));
    await settleLearningView(tester, app);
    await tester.tap(
      find.byKey(ValueKey('study-task-${first.senseIds.first}')),
    );
    await settleLearningView(tester, app);
    expect(find.text('继续哪个小组'), findsNothing);
    expect(find.byType(StudyScreen), findsOneWidget);
    expect(repo.loadSession()!.id, first.id);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('today plan never reveals an unfinished blind assessment', (
    tester,
  ) async {
    final blind = repo.createBlindTestSession(size: 5)!;
    expect(blind.senseIds, isNotEmpty);
    final shown = repo.words
        .expand((word) => word.senses)
        .firstWhere((sense) => !blind.senseIds.contains(sense.id));
    repo.prioritizeSense(shown.id, extra: true);
    await showHome(tester);
    await tester.tap(find.byKey(const ValueKey('today-task-entry-new')));
    await settleLearningView(tester, app);
    for (final senseId in blind.senseIds) {
      final hiddenWord = repo.wordForSense(senseId)!;
      expect(find.text(hiddenWord.lemma), findsNothing);
      expect(find.byKey(ValueKey('study-task-$senseId')), findsNothing);
    }
    expect(repo.loadSession()!.id, blind.id);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'a 1000-task plan builds visible rows and can reach its last item',
    (tester) async {
      await tester.runAsync(
        () => repo.loadContent(
          List.generate(1001, makeWord),
          contentVersion: 'plan-1000-ui',
        ),
      );
      repo.setDailyLimits(1000, 0);
      repo.ensureTodayPlan();
      expect(repo.todayTasks(), hasLength(1000));
      final last = repo.todayTasks().last;
      await showHome(tester);
      await tester.tap(find.byKey(const ValueKey('today-task-entry-new')));
      await settleLearningView(tester, app);
      expect(find.byType(ListTile).evaluate().length, lessThan(50));
      final list = find.byKey(const PageStorageKey('today-task-list-new'));
      final scrollable = find.descendant(
        of: list,
        matching: find.byType(Scrollable),
      );
      for (var pass = 0; pass < 3; pass++) {
        final position = tester.state<ScrollableState>(scrollable).position;
        position.jumpTo(position.maxScrollExtent);
        await settleLearningView(tester, app);
        if (find
            .byKey(ValueKey('today-task-${last.id}'))
            .evaluate()
            .isNotEmpty) {
          break;
        }
      }
      expect(find.byKey(ValueKey('today-task-${last.id}')), findsOneWidget);
      expect(find.byType(ListTile).evaluate().length, lessThan(50));
      expect(repo.unfinishedSessions(), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'mistake ranking opens real error details and targeted learning',
    (tester) async {
      final events = [
        answer(0, 1, 'incorrect', correctness: 'incorrect'),
        answer(0, 2, 'hinted', correctness: 'incorrect', hinted: true),
        answer(1, 3, 'incorrect', correctness: 'incorrect'),
        answer(1, 4, 'hinted', correctness: 'correct', hinted: true),
        answer(2, 5, 'disputed'),
      ];
      repo.mergeRemoteEvents(events.map((event) => event.toJson()).toList(), 5);
      await showHome(tester);
      await tester.tap(find.byIcon(Icons.insights_outlined));
      await settleLearningView(tester, app);
      final entry = find.byKey(const ValueKey('mistake-ranking-entry'));
      await tester.ensureVisible(entry);
      await tester.tap(entry);
      await settleLearningView(tester, app);
      expect(find.byKey(const ValueKey('mistake-word-w0')), findsOneWidget);
      expect(find.byKey(const ValueKey('mistake-word-w1')), findsOneWidget);
      expect(find.byKey(const ValueKey('mistake-word-w2')), findsNothing);
      expect(find.textContaining('2 次答错'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('mistake-word-w0')));
      await settleLearningView(tester, app);
      expect(find.byKey(const ValueKey('mistake-sense-s0')), findsOneWidget);
      expect(find.text('针对性学习'), findsOneWidget);
      await tester.tap(find.text('针对性学习'));
      await settleLearningView(tester, app);
      expect(repo.loadSession()!.senseIds, contains('s0'));
      expect(find.byType(StudyScreen), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
