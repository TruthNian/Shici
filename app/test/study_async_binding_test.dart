// Real session/event repositories exercise asynchronous widget callbacks.
// Platform audio is mocked only because neither case tests native playback.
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

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory temp;
  late AppRepository repo, peer;
  late AppController app;
  final now = DateTime.utc(2026, 10, 25, 12);
  var cursor = 0;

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
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$id'),
            (_) async => null,
          );
        }
        return null;
      },
    );
    FlutterSecureStorage.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('shici-study-async-binding-');
    Future<AppRepository> open(String name) async {
      final result = await AppRepository.init(
        '${temp.path}/$name-data',
        '${temp.path}/$name-media',
        deviceId: 'study-async-$name',
        clock: () => now,
      );
      await result.loadContent(List.generate(6, makeWord));
      await installFixtureMedia(result);
      return result;
    }

    repo = await open('screen');
    peer = await open('remote');
    app = AppController.forTesting(repo);
    cursor = 0;
  });

  tearDown(() async {
    await disposeLearningViewApp(app);
    peer.close();
    await temp.delete(recursive: true);
  });

  StudySession groupWithTwoRecallItems() {
    final session = repo.createSession(directTest: true)!;
    final first = session.questions.firstWhere(
      (item) => item.question.kind == QuizKind.recall,
    );
    final second = session.questions.firstWhere(
      (item) =>
          item.question.kind == QuizKind.recall &&
          item.senseId != first.senseId,
    );
    // Keep a normal multiword session; choose two non-audio items to isolate
    // the asynchronous report/confirm binding rather than playback semantics.
    session.questions
      ..remove(first)
      ..remove(second)
      ..insertAll(0, [first, second]);
    repo.saveSession(session, sync: true);
    return session;
  }

  StudySession remoteSnapshot(String id) {
    peer.mergeRemoteEvents(
      repo.allEvents().map((event) => event.toJson()).toList(),
      ++cursor,
    );
    return peer.sessionById(id)!;
  }

  Future<void> deliverRemote(WidgetTester tester) async {
    await tester.runAsync(() async {
      repo.mergeRemoteEvents(
        peer.allEvents().map((event) => event.toJson()).toList(),
        ++cursor,
      );
      app.saved();
      expect(await app.ensureLearningView(), isTrue);
    });
    await settleLearningView(tester, app);
    expect(tester.takeException(), isNull);
  }

  Future<StudySession> finishOtherGroupTeaching() async {
    final other = peer.createSession(mode: 'new')!;
    while (other.stage == SessionStage.teaching) {
      peer.advanceTeaching(other);
    }
    return other;
  }

  testWidgets(
    'a visible initial lesson is not repeated after another group taught it',
    (tester) async {
      final session = repo.createSession(mode: 'new')!;
      expect(await tester.runAsync(app.ensureLearningView), isTrue);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: app, session: session),
        ),
      );
      await settleLearningView(tester, app);
      expect(find.textContaining('学习 ·'), findsOneWidget);
      final other = await finishOtherGroupTeaching();
      expect(other.id, isNot(session.id));
      expect(other.senseIds.toSet(), session.senseIds.toSet());

      await deliverRemote(tester);

      expect(repo.sessionById(session.id)!.stage, SessionStage.quiz);
      expect(find.textContaining('学习 ·'), findsNothing);
      expect(find.byType(TextField), findsOneWidget);
      expect(
        repo.allEvents().where((event) => event.type == 'answer'),
        isEmpty,
      );
    },
  );

  testWidgets(
    'home continuation prepares synchronized teaching before restoring a group',
    (tester) async {
      final session = repo.createSession(mode: 'new')!;
      await finishOtherGroupTeaching();
      repo.mergeRemoteEvents(
        peer.allEvents().map((event) => event.toJson()).toList(),
        ++cursor,
      );
      expect(repo.learningViewIsCurrent, isFalse);
      await tester.pumpWidget(ShiciApp(app: app));
      await settleLearningView(tester, app);
      final resume = find.textContaining('继续未完小组');
      expect(
        resume,
        findsOneWidget,
        reason: tester
            .widgetList<Text>(find.byType(Text))
            .map((widget) => widget.data)
            .join(' | '),
      );
      await tester.ensureVisible(resume);
      await tester.runAsync(() => tester.tap(resume));
      await settleLearningView(tester, app);
      if (find.byType(AlertDialog).evaluate().isNotEmpty) {
        await tester.runAsync(
          () => tester.tap(find.byKey(ValueKey('unfinished-${session.id}'))),
        );
        await settleLearningView(tester, app);
      }

      expect(find.byType(StudyScreen), findsOneWidget);
      expect(repo.sessionById(session.id)!.stage, SessionStage.quiz);
      expect(find.textContaining('学习 ·'), findsNothing);
      expect(
        repo.allEvents().where((event) => event.type == 'answer'),
        isEmpty,
      );
    },
  );

  testWidgets(
    'a feedback report opened before remote advance disputes only its captured answer',
    (tester) async {
      final session = groupWithTwoRecallItems();
      final original = repo.submit(
        session,
        session.currentQuestion!.question.answer,
      );
      expect(session.stage, SessionStage.feedback);
      expect(await tester.runAsync(app.ensureLearningView), isTrue);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: app, session: session),
        ),
      );
      await settleLearningView(tester, app);
      final reportButton = find.text('对此判分有争议');
      await tester.scrollUntilVisible(reportButton, 300);
      await tester.runAsync(() => tester.tap(reportButton));
      await settleLearningView(tester, app);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('提交报告'), findsOneWidget);

      final remote = remoteSnapshot(session.id);
      peer.advanceFeedback(remote);
      expect(remote.stage, SessionStage.quiz);
      final next = peer.submit(remote, remote.currentQuestion!.question.answer);
      expect(next.eventId, isNot(original.eventId));
      expect(next.senseId, isNot(original.senseId));
      final nextBytes = peer
          .allEvents()
          .singleWhere((event) => event.eventId == next.eventId)
          .encode();
      await deliverRemote(tester);
      expect(repo.sessionById(session.id)!.lastAttempt!.eventId, next.eventId);
      expect(find.byType(AlertDialog), findsOneWidget);

      await tester.runAsync(() => tester.tap(find.text('提交报告')));
      await settleLearningView(tester, app);
      expect(tester.takeException(), isNull);
      expect(
        repo.progress(original.senseId).disputedIds,
        contains(original.eventId),
      );
      expect(
        repo.progress(next.senseId).disputedIds,
        isNot(contains(next.eventId)),
      );
      final reports = repo
          .allEvents()
          .where((event) => event.type == 'issue_report')
          .toList();
      expect(reports, hasLength(1));
      expect(reports.single.payload['event_id'], original.eventId);
      final disputedIds = repo
          .allEvents()
          .where((event) => event.type == 'dispute')
          .expand((event) => stringList(event.payload['event_ids']))
          .toSet();
      expect(disputedIds, {original.eventId});
      expect(
        repo.allEvents().where((event) => event.type == 'answer'),
        hasLength(2),
      );
      expect(
        repo
            .allEvents()
            .singleWhere((event) => event.eventId == next.eventId)
            .encode(),
        nextBytes,
      );
      expect(repo.sessionById(session.id)!.lastAttempt!.eventId, next.eventId);
    },
  );

  testWidgets(
    'a suspend confirmation opened before remote advance cannot submit the next item',
    (tester) async {
      final session = groupWithTwoRecallItems();
      final originalQuestion = session.currentQuestion!.question.id;
      expect(await tester.runAsync(app.ensureLearningView), isTrue);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: app, session: session),
        ),
      );
      await settleLearningView(tester, app);
      final studyScroll = find
          .descendant(
            of: find.byType(StudyScreen),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byType(TextField),
        250,
        scrollable: studyScroll,
      );
      await tester.enterText(find.byType(TextField), 'old unsubmitted input');
      final suspend = find.text('暂挂');
      await tester.scrollUntilVisible(suspend, 250, scrollable: studyScroll);
      await tester.runAsync(() => tester.tap(suspend));
      await settleLearningView(tester, app);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('暂挂并继续'), findsOneWidget);

      final remote = remoteSnapshot(session.id);
      peer.submit(remote, remote.currentQuestion!.question.answer);
      peer.advanceFeedback(remote);
      expect(remote.stage, SessionStage.quiz);
      expect(remote.currentQuestion!.question.id, isNot(originalQuestion));
      final nextQuestion = remote.currentQuestion!.question.id;
      final nextIndex = remote.index;
      await deliverRemote(tester);
      final before = repo
          .allEvents()
          .where((event) => event.type == 'answer')
          .map((event) => event.encode())
          .toSet();
      expect(before, hasLength(1));
      expect(
        repo.sessionById(session.id)!.currentQuestion!.question.id,
        nextQuestion,
      );

      await tester.runAsync(() => tester.tap(find.text('暂挂并继续')));
      await settleLearningView(tester, app);
      expect(tester.takeException(), isNull);
      final saved = repo.sessionById(session.id)!;
      expect(saved.stage, SessionStage.quiz);
      expect(saved.index, nextIndex);
      expect(saved.currentQuestion!.question.id, nextQuestion);
      expect(
        repo
            .allEvents()
            .where((event) => event.type == 'answer')
            .map((event) => event.encode())
            .toSet(),
        before,
      );
      expect(
        repo.allEvents().where((event) => event.type == 'dispute'),
        isEmpty,
      );
      expect(
        repo.allEvents().where((event) => event.type == 'issue_report'),
        isEmpty,
      );
      expect(find.byType(AlertDialog), findsNothing);
    },
  );
}
