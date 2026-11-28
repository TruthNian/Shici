import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/ui/app.dart';

import 'domain_repository_test.dart' show makeWord;
import 'learning_view_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final eventChannels = <String>{};
  final now = DateTime.utc(2026, 10, 28, 12);
  late Directory temp;
  late AppRepository repo;
  late AppController app;
  var sequence = 0;

  setUp(() async {
    sequence = 0;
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
          eventChannels.add(name);
          messenger.setMockMethodCallHandler(
            MethodChannel(name),
            (_) async => null,
          );
        }
        return null;
      },
    );
    temp = await Directory.systemTemp.createTemp('shici-task-entry-');
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'task-entry-local',
      clock: () => now,
    );
    await repo.loadContent(List.generate(6, makeWord));
    repo.setSetting('new_limit', 0, shared: true);
    repo.setSetting('review_limit', 0, shared: true);
    app = AppController.forTesting(repo);
  });
  tearDown(() async {
    await disposeLearningViewApp(app);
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

  LearningEvent evidence(
    String type,
    String id,
    Map<String, dynamic> payload, {
    int daysAgo = 0,
  }) => LearningEvent(
    eventId: id,
    deviceId: 'task-entry-history',
    deviceSeq: ++sequence,
    generationId: repo.generationId,
    type: type,
    utc: now.subtract(Duration(days: daysAgo, seconds: 1)),
    learningDay: LearningEngine.dayAfter(repo.learningDay, -daysAgo),
    payload: payload,
  );

  List<LearningEvent> passes(Iterable<String> senseIds, {int daysAgo = 0}) => [
    for (final id in senseIds)
      for (final kind in QuizKind.values)
        evidence('answer', 'pass-$daysAgo-$id-${kind.name}', {
          'word_id': repo.wordForSense(id)!.id,
          'sense_id': id,
          'kind': kind.name,
          'outcome': 'independent',
          'feedback_revealed': false,
          'scoring_version': 6,
          'correctness': 'correct',
          'hinted': false,
          'target_disclosed': false,
        }, daysAgo: daysAgo),
  ];
  void merge(List<LearningEvent> events) =>
      repo.mergeRemoteEvents(events.map((e) => e.toJson()).toList(), sequence);

  Future<void> showHome(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 1800);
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

  testWidgets(
    '100 completed new tasks route to the 100 pending review tasks without adding new work',
    (tester) async {
      await tester.runAsync(
        () => repo.loadContent(
          List.generate(200, makeWord),
          contentVersion: 'routing-200',
        ),
      );
      repo.setSetting('new_limit', 100, shared: true);
      repo.setSetting('review_limit', 100, shared: true);
      repo.ensureTodayPlan();
      final newIds = repo.todayTasks().map((t) => t.senseId).toSet();
      expect(newIds, hasLength(100));
      final reviewIds = repo.words
          .expand((w) => w.senses)
          .map((s) => s.id)
          .where((id) => !newIds.contains(id))
          .toSet();
      merge([...passes(reviewIds, daysAgo: 1), ...passes(newIds)]);
      repo.ensureTodayPlan();
      expect(repo.stats().completedTasks, 100);
      expect(repo.stats().todayTasks, 200);
      expect(repo.stats().reviewTasks, 100);
      final watch = Stopwatch()..start();
      expect(repo.studyEntryState(mode: 'new').canStart, isFalse);
      expect(repo.studyEntryState(mode: 'review').canStart, isTrue);
      watch.stop();
      // The exact 200-task reproducer also bounds this new synchronous UI work.
      // No timing threshold is used as a substitute for correct routing.
      // ignore: avoid_print
      print(
        'task-entry 200-task availability: ${watch.elapsedMicroseconds} us',
      );
      await showHome(tester);
      await tester.tap(find.text('开始一组复习'));
      await settleLearningView(tester, app);
      final session = repo.loadSession()!;
      expect(session.reviewOnly, isTrue);
      expect(session.manualContinuation, isFalse);
      expect(session.senseIds.every(reviewIds.contains), isTrue);
      expect(session.senseIds.any(newIds.contains), isFalse);
      expect(repo.stats().todayTasks, 200);
      expect(repo.stats().completedTasks, 100);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('an unfinished review is resumed even while new tasks remain', (
    tester,
  ) async {
    merge(passes(['s0', 's1'], daysAgo: 1));
    repo.setSetting('new_limit', 2, shared: true);
    repo.setSetting('review_limit', 2, shared: true);
    repo.ensureTodayPlan();
    final review = repo.createSession(mode: 'review')!;
    review.draft = 'saved answer';
    repo.saveSession(review, sync: true);
    expect(repo.studyEntryState(mode: 'new').canStart, isTrue);
    await showHome(tester);
    await tester.tap(find.text('继续未完小组'));
    await settleLearningView(tester, app);
    expect(repo.loadSession()!.id, review.id);
    expect(repo.loadSession()!.draft, 'saved answer');
    expect(repo.loadSession()!.reviewOnly, isTrue);
    expect(repo.unfinishedSessions(), hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'all completed tasks show a completed entry and only explicit extra adds a new group',
    (tester) async {
      repo.setSetting('new_limit', 2, shared: true);
      repo.ensureTodayPlan();
      final completedIds = repo.todayTasks().map((t) => t.senseId).toSet();
      merge(passes(completedIds));
      repo.ensureTodayPlan();
      await showHome(tester);
      final button = tester.widget<FilledButton>(
        find.ancestor(
          of: find.text('今日任务已完成'),
          matching: find.byType(FilledButton),
        ),
      );
      expect(button.onPressed, isNull);
      expect(repo.loadSession(), isNull);
      await tester.tap(find.text('主动继续'));
      await settleLearningView(tester, app);
      final session = repo.loadSession()!;
      expect(session.manualContinuation, isTrue);
      expect(session.senseIds.any(completedIds.contains), isFalse);
      expect(session.senseIds, hasLength(4));
      expect(
        session.senseIds.map((id) => repo.wordForSense(id)!.id).toSet(),
        hasLength(4),
      );
      expect(repo.todayTasks(), hasLength(6));
      expect(repo.stats().completedTasks, 2);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'an empty review mode offers existing learning rather than declaring all work unavailable',
    (tester) async {
      repo.setSetting('new_limit', 2, shared: true);
      repo.ensureTodayPlan();
      await showHome(tester);
      await tester.tap(find.text('复习'));
      await settleLearningView(tester, app);
      expect(find.text('当前没有待复习任务'), findsOneWidget);
      expect(find.text('开始待学习任务'), findsOneWidget);
      expect(find.textContaining('当前没有可开始的任务'), findsNothing);
      await tester.tap(find.text('开始待学习任务'));
      await settleLearningView(tester, app);
      expect(repo.loadSession()!.reviewSenseIds, isEmpty);
      expect(repo.loadSession()!.manualContinuation, isFalse);
      expect(repo.todayTasks(), hasLength(2));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'mixed retry-limit and used-up ability still offers manual continuation of the existing review',
    (tester) async {
      final words = List.generate(6, makeWord);
      final raw = words.first.toJson();
      final sense = jsonMap((raw['senses'] as List).single);
      sense['questions'] = [
        ...sense['questions'] as List,
        for (final kind in QuizKind.values)
          {
            ...repo
                .sense('s0')!
                .questions
                .firstWhere((q) => q.kind == kind)
                .toJson(),
            'id': 'q-0-${kind.name}-3',
          },
      ];
      raw['senses'] = [sense];
      words[0] = WordEntry.fromJson(raw);
      await tester.runAsync(
        () => repo.loadContent(words, contentVersion: 'routing-retry'),
      );
      merge(passes(['s0'], daysAgo: 1));
      repo.setSetting('review_limit', 1, shared: true);
      repo.ensureTodayPlan();
      final closed = repo.createSession(mode: 'review')!;
      closed.stage = SessionStage.result;
      closed.suspended.addAll(QuizKind.values.map((k) => 's0|${k.name}'));
      repo.saveSession(closed, sync: true);
      final events = <LearningEvent>[];
      for (final kind in [QuizKind.recall]) {
        final failures = [
          for (var i = 0; i < 2; i++)
            evidence('answer', 'failed-${kind.name}-$i', {
              'word_id': 'w0',
              'sense_id': 's0',
              'kind': kind.name,
              'question_id': 'q-0-${kind.name}-$i',
              'outcome': 'incorrect',
              'correctness': 'incorrect',
              'feedback_revealed': false,
            }),
        ];
        events.addAll(failures);
        final remedial = evidence(
          'remedial_completed',
          'retaught-${kind.name}',
          {
            'word_id': 'w0',
            'sense_id': 's0',
            'kind': kind.name,
            'reason': 'consecutive_errors',
            'trigger_failure_ids': failures.map((e) => e.eventId).toList(),
          },
        );
        events.add(remedial);
        events.add(
          evidence('answer', 'automatic-${kind.name}', {
            'word_id': 'w0',
            'sense_id': 's0',
            'kind': kind.name,
            'question_id': 'q-0-${kind.name}-2',
            'outcome': 'incorrect',
            'correctness': 'incorrect',
            'feedback_revealed': false,
            'automatic_retest': true,
            'remedial_event_id': remedial.eventId,
          }),
        );
      }
      // The other required ability is not retry-limited; all its fresh items were
      // used today. Only the limited recall still has a fresh item. An every-kind
      // retry-limit predicate would incorrectly hide the valid manual entry.
      for (var variant = 0; variant < 4; variant++) {
        events.add(
          evidence('answer', 'meaning-used-$variant', {
            'word_id': 'w0',
            'sense_id': 's0',
            'kind': 'meaning',
            'question_id': 'q-0-meaning-$variant',
            'outcome': 'hinted',
            'correctness': 'correct',
            'hinted': true,
            'feedback_revealed': false,
          }),
        );
      }
      merge(events);
      expect(repo.retryState('s0', QuizKind.recall).automaticExhausted, isTrue);
      expect(
        repo.retryState('s0', QuizKind.meaning).automaticExhausted,
        isFalse,
      );
      expect(repo.studyEntryState(mode: 'review').retryLimited, 1);
      expect(repo.studyEntryState(mode: 'review').canStart, isFalse);
      expect(
        repo.studyEntryState(mode: 'review', allowExhausted: true).canStart,
        isTrue,
      );
      expect(
        repo.createSession(mode: 'new', extra: true),
        isNull,
        reason: 'Unassigned new words must not bypass the unfinished review',
      );
      await showHome(tester);
      await tester.tap(find.text('查看未完成任务'));
      await settleLearningView(tester, app);
      expect(find.textContaining('自动复测上限'), findsOneWidget);
      await tester.tap(find.text('继续已有复习任务'));
      await settleLearningView(tester, app);
      expect(repo.loadSession()!.senseIds, ['s0']);
      expect(repo.loadSession()!.reviewOnly, isTrue);
      expect(repo.loadSession()!.manualContinuation, isTrue);
      expect(repo.todayTasks(), hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'used-up questions keep the pending review and report the actual blocked reason',
    (tester) async {
      merge(passes(['s0'], daysAgo: 1));
      repo.setSetting('review_limit', 1, shared: true);
      repo.ensureTodayPlan();
      merge([
        for (var variant = 0; variant < 3; variant++)
          evidence('answer', 'hinted-recall-$variant', {
            'word_id': 'w0',
            'sense_id': 's0',
            'kind': 'recall',
            'question_id': 'q-0-recall-$variant',
            'outcome': 'hinted',
            'correctness': 'correct',
            'hinted': true,
            'feedback_revealed': false,
          }),
      ]);
      final state = repo.studyEntryState(mode: 'review');
      expect(state.remaining, 1);
      expect(state.canStart, isFalse);
      expect(state.noQuestions, 1);
      expect(state.retryLimited, 0);
      await showHome(tester);
      await tester.tap(find.text('主动继续'));
      await settleLearningView(tester, app);
      expect(find.text('还有 1 项未完成'), findsOneWidget);
      expect(find.textContaining('当前没有可用的新题'), findsOneWidget);
      expect(find.textContaining('当前没有可开始的任务'), findsNothing);
      expect(repo.unfinishedSessions(), isEmpty);
      expect(repo.todayTasks(), hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
