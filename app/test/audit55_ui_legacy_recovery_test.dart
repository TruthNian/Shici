import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/ui/app.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;
import 'learning_view_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late AppController app;
  late AppRepository repo;
  setUp(() async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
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
    temp = await Directory.systemTemp.createTemp('audit55-old-recovery-');
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'local',
      clock: () => DateTime.utc(2026, 10, 22, 8),
    );
    await repo.loadContent(
      List.generate(6, makeWord),
      contentVersion: 'fixture',
    );
    await installFixtureMedia(repo);
    app = AppController.forTesting(repo);
  });
  tearDown(() async {
    await disposeLearningViewApp(app);
    await temp.delete(recursive: true);
  });
  for (final sameDay in [false, true]) {
    testWidgets(
      'old result recovery flag follows actual answer day; sameDay=$sameDay',
      (tester) async {
        final session = repo.createSession(directTest: true)!;
        final question = session.questions.firstWhere(
          (q) => q.senseId == 's0' && q.question.kind == QuizKind.recall,
        );
        session.questions
          ..clear()
          ..add(question);
        session.senseIds
          ..clear()
          ..add('s0');
        final failed = LearningEvent(
          eventId: 'failed',
          deviceId: 'peer',
          deviceSeq: 1,
          generationId: repo.generationId,
          type: 'answer',
          utc: DateTime.utc(2026, 10, sameDay ? 22 : 21, 7),
          learningDay: sameDay ? '2026-10-22' : '2026-10-21',
          payload: {
            'sense_id': 's0',
            'word_id': 'w0',
            'kind': 'recall',
            'question_id': question.question.id,
            'content_version': 'fixture',
            'outcome': 'incorrect',
            'correctness': 'incorrect',
            'raw_answer': 'wrong',
            'scoring_version': 6,
            'hinted': false,
            'target_disclosed': false,
          },
        );
        final passed = LearningEvent(
          eventId: 'passed',
          deviceId: 'peer',
          deviceSeq: 2,
          generationId: repo.generationId,
          type: 'answer',
          utc: DateTime.utc(2026, 10, 22, 8),
          learningDay: '2026-10-22',
          payload: {
            'sense_id': 's0',
            'word_id': 'w0',
            'kind': 'recall',
            'question_id': question.question.id,
            'content_version': 'fixture',
            'outcome': 'independent',
            'correctness': 'correct',
            'raw_answer': question.question.answer,
            'scoring_version': 6,
            'hinted': false,
            'target_disclosed': false,
            'resolves_failure_ids': ['failed'],
            'recovered': true,
          },
        );
        repo.mergeRemoteEvents([failed.toJson(), passed.toJson()], 2);
        session.stage = SessionStage.result;
        session.attempts.add(
          AttemptResult(
            eventId: passed.eventId,
            senseId: 's0',
            questionId: question.question.id,
            rawAnswer: question.question.answer,
            outcome: AnswerOutcome.independent,
            recovered: true,
          ),
        );
        repo.saveSession(session, sync: true);
        expect(await tester.runAsync(app.ensureLearningView), isTrue);
        expect(repo.progress('s0').failures[QuizKind.recall], hasLength(1));
        await tester.pumpWidget(
          MaterialApp(
            home: StudyScreen(app: app, session: session),
          ),
        );
        await settleLearningView(tester, app);
        expect(find.text(sameDay ? '回忆恢复' : '独立通过'), findsOneWidget);
        expect(find.text(sameDay ? '独立通过' : '回忆恢复'), findsNothing);
        expect(repo.answerById('passed')!.encode(), passed.encode());
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
