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
  final now = DateTime.utc(2026, 10, 28, 12);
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
          final id = (call.arguments as Map)['playerId'];
          final name = 'xyz.luan/audioplayers/events/$id';
          channels.add(name);
          messenger.setMockMethodCallHandler(
            MethodChannel(name),
            (_) async => null,
          );
        }
        return null;
      },
    );
    temp = await Directory.systemTemp.createTemp('shici-review-stats-ui-');
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'review-stats-local',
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
      ...channels,
      'xyz.luan/audioplayers',
      'xyz.luan/audioplayers.global',
      'xyz.luan/audioplayers.global/events',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), null);
    }
    channels.clear();
  });

  LearningEvent answer(
    String id,
    QuizKind kind,
    String outcome,
    int sequence, {
    DateTime? utc,
    String? day,
    Map<String, dynamic> extra = const {},
  }) => LearningEvent(
    eventId: id,
    deviceId: 'review-stats-peer',
    deviceSeq: sequence,
    generationId: repo.generationId,
    type: 'answer',
    utc: utc ?? now,
    learningDay: day ?? repo.learningDay,
    payload: {
      'word_id': 'w0',
      'sense_id': 's0',
      'kind': kind.name,
      'outcome': outcome,
      'feedback_revealed': false,
      ...extra,
    },
  );

  Future<void> showReview(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    expect(await tester.runAsync(app.ensureLearningView), isTrue);
    // HomeScreen avoids network/backup lifecycle jobs unrelated to this page.
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh', 'CN'),
        supportedLocales: const [Locale('zh', 'CN')],
        localizationsDelegates: shiciLocalizations,
        home: HomeScreen(app: app),
      ),
    );
    await settleLearningView(tester, app);
    await tester.tap(find.byIcon(Icons.insights_outlined));
    await settleLearningView(tester, app);
    expect(tester.takeException(), isNull);
  }

  testWidgets(
    'hinted mistakes count as errors and old non-independent samples are not pending tasks',
    (tester) async {
      final mistake = answer(
        'hinted-wrong',
        QuizKind.recall,
        'hinted',
        1,
        extra: {
          'correctness': 'incorrect',
          'hinted': true,
          'scoring_version': 6,
        },
      );
      repo.mergeRemoteEvents([mistake.toJson()], 1);
      await showReview(tester);
      final recallPanel = find.ancestor(
        of: find.text('回忆运用'),
        matching: find.byType(Card),
      );
      final errorMetric = find
          .ancestor(
            of: find.descendant(of: recallPanel, matching: find.text('已确认错误')),
            matching: find.byType(Column),
          )
          .first;
      expect(
        find.descendant(of: errorMetric, matching: find.text('1')),
        findsOneWidget,
      );
      expect(find.textContaining('非独立作答 1'), findsOneWidget);
      expect(find.textContaining('待独立复测'), findsNothing);
      expect(find.textContaining('答错待复核：回忆运用'), findsOneWidget);

      final recheck = answer(
        'correct-recheck',
        QuizKind.recall,
        'independent',
        2,
        utc: now.add(const Duration(seconds: 1)),
        extra: {
          'correctness': 'correct',
          'hinted': false,
          'scoring_version': 6,
          'resolves_failure_ids': [mistake.eventId],
        },
      );
      repo.mergeRemoteEvents([recheck.toJson()], 2);
      app.saved(syncImmediately: false);
      await settleLearningView(tester, app);
      expect(find.textContaining('非独立作答 1'), findsOneWidget);
      expect(find.text('当前没有待复核义项。'), findsOneWidget);
      expect(repo.stats().trueErrors[QuizKind.recall], 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a due comprehensive check has the same pending total and detailed row',
    (tester) async {
      repo.mergeRemoteEvents([
        for (final kind in QuizKind.values)
          answer(
            'old-${kind.name}',
            kind,
            'independent',
            kind.index + 1,
            utc: DateTime.utc(2026, 9, 20, 12),
            day: '2026-09-20',
          ).toJson(),
      ], 3);
      await showReview(tester);
      expect(find.text('1 个待复核义项，其中 0 个薄弱义项'), findsOneWidget);
      final row = find.byKey(const ValueKey('review-sense-s0'));
      expect(row, findsOneWidget);
      expect(
        find.descendant(of: row, matching: find.text('word0')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: row, matching: find.text('词义0\n需要三维全面复核')),
        findsOneWidget,
      );
      expect(find.text('当前没有待复核义项。'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('disputed-only review explains the meaning and ability', (
    tester,
  ) async {
    repo.mergeRemoteEvents([
      answer('disputed-meaning', QuizKind.meaning, 'disputed', 1).toJson(),
    ], 1);
    await showReview(tester);
    expect(find.text('1 个待复核义项，其中 0 个薄弱义项'), findsOneWidget);
    final row = find.byKey(const ValueKey('review-sense-s0'));
    expect(row, findsOneWidget);
    expect(
      find.descendant(of: row, matching: find.text('词义0\n争议待复核：语境理解')),
      findsOneWidget,
    );
    expect(find.textContaining('答错待复核：'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('large review backlog stays lazy and its last row is reachable', (
    tester,
  ) async {
    const count = 200;
    await repo.loadContent(
      List.generate(count, makeWord),
      contentVersion: 'large-review-backlog',
    );
    repo.mergeRemoteEvents([
      for (var i = 0; i < count; i++)
        answer(
          'backlog-$i',
          QuizKind.recall,
          'incorrect',
          i + 1,
          extra: {
            'word_id': 'w$i',
            'sense_id': 's$i',
            'correctness': 'incorrect',
            'scoring_version': 6,
          },
        ).toJson(),
    ], 1);
    await showReview(tester);
    expect(find.text('200 个待复核义项，其中 200 个薄弱义项'), findsOneWidget);
    final list = find.byKey(const PageStorageKey('review-list'));
    final widget = tester.widget<ListView>(list);
    // A SliverChildListDelegate eagerly allocates every row's widget tree even
    // though only visible elements are mounted. Guard both kinds of laziness.
    expect(widget.childrenDelegate, isA<SliverChildBuilderDelegate>());
    final rows = find.byWidgetPredicate(
      (widget) =>
          widget is ListTile &&
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>).value.startsWith('review-sense-'),
    );
    expect(rows.evaluate().length, lessThan(30));
    final lastSense = repo.stats().reviewSenses.last;
    final last = find.byKey(ValueKey('review-sense-${lastSense.senseId}'));
    expect(last, findsNothing);
    await tester.scrollUntilVisible(
      last,
      1200,
      scrollable: find.descendant(of: list, matching: find.byType(Scrollable)),
      maxScrolls: 40,
    );
    expect(last, findsOneWidget);
    expect(
      find.descendant(
        of: last,
        matching: find.textContaining('答错待复核：回忆运用'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
