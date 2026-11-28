import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, prepareListeningFixture;
import 'prepared_learning_view_test.dart' show progressSnapshot, statsSnapshot;

void main() {
  late Directory temp;
  late AppRepository repo;
  late DateTime now;
  setUp(() async {
    now = DateTime.utc(2026, 10, 27, 12);
    temp = await Directory.systemTemp.createTemp('shici-settlement-boundary-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'settlement-local',
      clock: () => now,
    );
    await repo.loadContent(
      List.generate(5, makeWord),
      contentVersion: 'settlement-v1',
    );
    await installFixtureMedia(repo);
  });
  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });
  void tick() => now = now.add(const Duration(milliseconds: 1));

  void expectFullFold() {
    final included = stringList(
      jsonDecode(
        repo.db.select('SELECT value FROM meta WHERE key=?', [
              'included_event_ids',
            ]).single['value']
            as String,
      ),
    ).toSet();
    final full = LearningEngine.project(
      repo.words,
      repo.allEvents(),
      repo.generationId,
      includedIds: included,
      includeUntouched: false,
      asOf: now,
    );
    expect(progressSnapshot(repo.progressMap), progressSnapshot(full));
  }

  Future<void> expectReopened() async {
    final reference = await AppRepository.init(
      repo.dataDir,
      repo.contentDir,
      deviceId: repo.deviceId,
      clock: () => now,
    );
    try {
      expect(await reference.prepareLearningView(), isTrue);
      expect(
        progressSnapshot(repo.progressMap),
        progressSnapshot(reference.progressMap),
      );
      expect(statsSnapshot(repo.stats()), statsSnapshot(reference.stats()));
      expect(
        repo.todayTasks().map((t) => t.toJson()).toList(),
        reference.todayTasks().map((t) => t.toJson()).toList(),
      );
    } finally {
      reference.close();
    }
  }

  Future<void> reachFinalFeedback(StudySession session) async {
    var actions = 0;
    while (actions++ < 100) {
      if (!repo.learningViewIsCurrent) {
        expect(await repo.prepareLearningView(), isTrue);
      }
      if (session.stage == SessionStage.feedback) {
        if (session.index == session.questions.length - 1) return;
        tick();
        repo.advanceFeedback(session);
      } else if (session.stage == SessionStage.teaching) {
        tick();
        repo.advanceTeaching(session);
      } else {
        expect(session.stage, SessionStage.quiz);
        final q = session.currentQuestion!.question;
        tick();
        prepareListeningFixture(repo, session, q.answer);
        tick();
        repo.submit(
          session,
          q.answer,
          meaningAnswer: q.meaningAnswer,
          deferPlan: true,
        );
      }
    }
    fail('Disposable group did not reach its last feedback.');
  }

  test('included archived mastery settles review, and changed terminal locks still invalidate its answers', () async {
    final prior = <LearningEvent>[];
    for (var i = 0; i < 5; i++) {
      for (final kind in QuizKind.values) {
        final q = makeWord(i).senses.single.questions
            .firstWhere((q) => q.kind == kind);
        prior.add(
          LearningEvent(
            eventId: 'archived-$i-${kind.name}',
            deviceId: 'archived-peer',
            deviceSeq: prior.length + 1,
            generationId: 'archived-fixture-generation',
            type: 'answer',
            learningDay: '2026-10-25',
            utc: DateTime.utc(
              2026,
              10,
              25,
              12,
            ).add(Duration(seconds: prior.length)),
            payload: {
              'word_id': 'w$i',
              'sense_id': 's$i',
              'question_id': q.id,
              'kind': kind.name,
              'raw_answer': q.answer,
              'outcome': 'independent',
              'correctness': 'correct',
              'scoring_version': 6,
              'feedback_revealed': false,
              'content_version': 'settlement-v1',
            },
          ),
        );
      }
    }
    repo.mergeRemoteEvents(prior.map((e) => e.toJson()).toList(), 1);
    repo.migrateArchivedEvents(
      prior.map((e) => e.eventId).toList(),
      confirmed: true,
    );
    repo.ensureTodayPlan(newLimit: 0, reviewLimit: 5);
    expect(await repo.prepareLearningView(), isTrue);
    final session = repo.createSession(mode: 'review', directTest: true)!;
    expect(session.reviewSenseIds, isNotEmpty);
    await reachFinalFeedback(session);
    tick();
    repo.advanceFeedback(session);
    expect(session.stage, SessionStage.result);
    expect(repo.learningViewIsCurrent, isTrue);
    expect(
      repo.allEvents().where((e) => e.type == 'review_completed'),
      isNotEmpty,
    );
    expect(
      repo.progressMap.values.any((p) => p.validReviews.isNotEmpty),
      isTrue,
    );
    expectFullFold();
    await expectReopened();

    final listening = repo.allEvents().firstWhere(
      (event) =>
          event.type == 'answer' &&
          event.payload['session_id'] == session.id &&
          event.payload['kind'] == QuizKind.listening.name,
    );
    final original = listening.encode();
    final responseKey = listening.payload['listening_response_key'] as String;
    session.listeningResponses[responseKey]!.conflict = true;
    tick();
    repo.saveSession(session, sync: true);
    expect(
      repo.learningViewIsCurrent,
      isFalse,
      reason: 'A result snapshot may still revise already-answered listening evidence.',
    );
    expect(await repo.prepareLearningView(), isTrue);
    expect(
      repo
          .progress(listening.payload['sense_id'] as String)
          .effectiveOutcomes[listening.eventId],
      AnswerOutcome.disputed,
    );
    expect(repo.answerById(listening.eventId)!.encode(), original);
    expectFullFold();
    await expectReopened();
  });

  test('clock reversal at final feedback declines local settlement and matches the cold projection', () async {
    repo.ensureTodayPlan();
    expect(await repo.prepareLearningView(), isTrue);
    final session = repo.createSession(directTest: true)!;
    await reachFinalFeedback(session);
    now = now.subtract(const Duration(minutes: 1));
    repo.advanceFeedback(session);
    expect(session.stage, SessionStage.result);
    expect(
      repo.learningViewIsCurrent,
      isFalse,
      reason: 'A backdated settlement must use the existing cold preparation.',
    );
    expect(await repo.prepareLearningView(), isTrue);
    expectFullFold();
    await expectReopened();
  });
}
