import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/ui/app.dart';

import 'learning_view_test_support.dart';
import 'domain_repository_test.dart' show makeWord;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final now = DateTime.utc(2026, 10, 13, 0);
  late Directory temp;
  late AppRepository repo;
  AppController? testingApp;
  final eventChannels = <String>[];
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-blind-entry-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'blind-entry',
      clock: () => now,
    );
  });
  tearDown(() async {
    if (testingApp != null) {
      testingApp!.dispose();
      testingApp = null;
    } else {
      repo.close();
    }
    if (!temp.absolute.path.startsWith(Directory.systemTemp.absolute.path) ||
        !temp.path
            .split(Platform.pathSeparator)
            .last
            .startsWith('shici-blind-entry-')) {
      throw StateError('Unexpected temporary profile');
    }
    await temp.delete(recursive: true);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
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

  test('200 completed tasks leave room for blind assessment within the 1000-task cap', () async {
    await repo.loadContent(
      List.generate(210, makeWord),
      contentVersion: 'capacity-fixture',
    );
    repo.setSetting('new_limit', 0, shared: true);
    repo.setSetting('review_limit', 0, shared: true);
    final imported = <Map<String, dynamic>>[];
    for (var i = 0; i < 200; i++) {
      for (final kind in QuizKind.values) {
        imported.add(
          LearningEvent(
            eventId: 'pass-$i-${kind.name}',
            deviceId: 'completed-peer',
            deviceSeq: i * 4 + kind.index + 1,
            generationId: repo.generationId,
            type: 'answer',
            utc: now,
            learningDay: repo.learningDay,
            payload: {
              'sense_id': 's$i',
              'word_id': 'w$i',
              'kind': kind.name,
              'question_id': 'q-$i-${kind.name}-0',
              'outcome': 'independent',
              'feedback_revealed': false,
            },
          ).toJson(),
        );
      }
      final task = TaskEntry(
        id: '${repo.generationId}|${repo.learningDay}|s$i',
        generationId: repo.generationId,
        learningDay: repo.learningDay,
        senseId: 's$i',
        wordId: 'w$i',
        kind: 'known',
        started: true,
        completed: true,
      );
      imported.add(
        LearningEvent(
          eventId: 'scheduled-$i',
          deviceId: 'completed-peer',
          deviceSeq: i * 4 + 4,
          generationId: repo.generationId,
          type: 'task_scheduled',
          utc: now,
          learningDay: repo.learningDay,
          payload: {'task': task.toJson()},
        ).toJson(),
      );
    }
    repo.mergeRemoteEvents(imported, 800);
    final tasks = {
      for (final task in repo.todayTasks()) task.id: jsonEncode(task.toJson()),
    };
    final events = {
      for (final event in repo.allEvents()) event.eventId: event.encode(),
    };
    expect(tasks.length, 200);
    expect(repo.todayTasks().every((t) => t.completed), isTrue);
    expect(repo.unfinishedSessions(), isEmpty);
    final session = repo.createBlindTestSession()!;
    expect(session.blindTest, isTrue);
    expect(session.manualContinuation, isFalse);
    expect(session.targetDisclosed, isFalse);
    expect(session.lessonSenseIds, isEmpty);
    expect(session.senseIds.toSet(), {for (var i = 200; i < 210; i++) 's$i'});
    expect(repo.todayTasks().length, 210);
    final afterTasks = {
      for (final task in repo.todayTasks()) task.id: jsonEncode(task.toJson()),
    };
    final afterEvents = {
      for (final event in repo.allEvents()) event.eventId: event.encode(),
    };
    for (final entry in tasks.entries) {
      expect(afterTasks[entry.key], entry.value);
    }
    for (final entry in events.entries) {
      expect(afterEvents[entry.key], entry.value);
    }
  });

  testWidgets(
    'first home shows anonymous unconfirmed tasks before any blind sample',
    (tester) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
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
      await tester.runAsync(() async {
        await repo.loadContent(
          List.generate(6, makeWord),
          contentVersion: 'home-fixture',
        );
      });
      repo.setSetting('new_limit', 6, shared: true);
      repo.setSetting('review_limit', 0, shared: true);
      repo.ensureTodayPlan();
      final app = (await tester.runAsync(() async {
        return AppController.forTesting(repo);
      }))!;
      testingApp = app;
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: shiciLocalizations,
          supportedLocales: const [Locale('zh')],
          locale: const Locale('zh'),
          home: HomeScreen(app: app),
        ),
      );
      await settleLearningView(tester, app);
      final list = find.byType(ListView).first;
      await tester.drag(list, const Offset(0, -1000));
      await settleLearningView(tester, app);
      expect(find.text('待学习或确认 6 项'), findsOneWidget);
      for (var i = 0; i < 6; i++) {
        expect(find.text('word$i'), findsNothing);
        expect(find.textContaining('词义$i'), findsNothing);
      }
      expect(repo.unfinishedSessions(), isEmpty);
      expect(
        repo.allEvents().where(
          (e) => e.type == 'lookup_revealed' || e.type == 'hint_revealed',
        ),
        isEmpty,
      );
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
