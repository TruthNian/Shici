import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/data/learning_event_index.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;
import 'prepared_learning_view_test.dart' show progressSnapshot, statsSnapshot;

void main() {
  late Directory temp;
  late AppRepository repo;
  var now = DateTime.utc(2026, 10, 26, 9);
  setUp(() async {
    now = DateTime.utc(2026, 10, 26, 9);
    temp = await Directory.systemTemp.createTemp('shici-local-session-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'local-session',
      clock: () => now,
    );
    await repo.loadContent(
      List.generate(6, makeWord),
      contentVersion: 'local-session',
    );
    await installFixtureMedia(repo);
    repo.ensureTodayPlan();
    await repo.prepareLearningView();
  });
  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });
  Future<StudySession> listening() async {
    final s = repo.createSession(directTest: true)!;
    final item = s.questions.firstWhere(
      (q) => q.question.kind == QuizKind.listening,
    );
    s.questions
      ..remove(item)
      ..insert(0, item);
    repo.saveSession(s, sync: true);
    await repo.prepareLearningView();
    return s;
  }

  void sameAsFullFold() {
    final full = LearningEngine.project(
      repo.words,
      repo.allEvents(),
      repo.generationId,
      includeUntouched: false,
      asOf: now,
    );
    expect(progressSnapshot(repo.progressMap), progressSnapshot(full));
  }

  Future<void> sameAsReopenedRepository() async {
    final reference = await AppRepository.init(
      repo.dataDir,
      repo.contentDir,
      deviceId: repo.deviceId,
      clock: () => now,
    );
    try {
      await reference.prepareLearningView();
      expect(statsSnapshot(repo.stats()), statsSnapshot(reference.stats()));
      expect(
        repo.todayTasks().map((t) => t.toJson()).toList(),
        reference.todayTasks().map((t) => t.toJson()).toList(),
      );
    } finally {
      reference.close();
    }
  }

  Future<void> finishOrdinary(StudySession session, {String? variation}) async {
    var varied = false;
    var steps = 0;
    while (session.stage != SessionStage.result && steps++ < 80) {
      if (session.stage == SessionStage.teaching) {
        repo.advanceTeaching(session);
        await repo.prepareLearningView();
        continue;
      }
      if (session.stage == SessionStage.feedback) {
        repo.advanceFeedback(session);
        if (session.stage == SessionStage.result) {
          expect(repo.learningViewIsCurrent, isTrue);
          sameAsFullFold();
          break;
        }
        await repo.prepareLearningView();
        continue;
      }
      final q = session.currentQuestion!.question;
      if (q.kind == QuizKind.listening) {
        repo.markListeningPlayed(session);
        repo.lockListeningAnswer(session, q.answer);
        repo.markListeningContextPlayed(session);
      }
      var input = q.answer;
      if (!varied && variation != null && q.kind == QuizKind.recall) {
        varied = true;
        if (variation == 'wrong') input = 'wrong';
        if (variation == 'hint') repo.markHint(session);
      }
      repo.submit(
        session,
        input,
        meaningAnswer: q.meaningAnswer,
        deferPlan: true,
      );
      await repo.prepareLearningView();
    }
    expect(steps, lessThan(80));
    expect(session.stage, SessionStage.result);
    if (variation != null) expect(varied, isTrue);
    await sameAsReopenedRepository();
  }

  test(
    'ordinary and qualified review settlement keep the exact warm projection',
    () async {
      final first = repo.createSession(directTest: true, extra: true)!;
      await repo.prepareLearningView();
      await finishOrdinary(first);
      now = now.add(const Duration(days: 2));
      repo.ensureTodayPlan();
      await repo.prepareLearningView();
      final review = repo.createSession(
        mode: 'review',
        directTest: true,
        extra: true,
      )!;
      await repo.prepareLearningView();
      await finishOrdinary(review);
      expect(
        review.senseIds.any((id) => repo.progress(id).validReviews.isNotEmpty),
        isTrue,
      );
    },
  );

  for (final variation in ['wrong', 'hint']) {
    test(
      'ordinary $variation retry settlement matches full replay while warm',
      () async {
        final session = repo.createSession(directTest: true, extra: true)!;
        await repo.prepareLearningView();
        await finishOrdinary(session, variation: variation);
      },
    );
  }

  test('a current v2 evidence index upgrades exposure positions without rebuilding session routing', () async {
    final s = repo.createSession(directTest: true)!;
    repo.markHint(s);
    final originals = repo.allEvents().map((e) => e.encode()).toList();
    final routing = repo.db
        .select('SELECT * FROM session_index_events ORDER BY event_id')
        .map((row) => row.values.toList())
        .toList();
    repo.db.execute(
      "UPDATE learning_event_evidence SET json=json_remove(json,'\$.payload.question_position')",
    );
    repo.db.execute(
      'UPDATE learning_event_state SET schema_version=2 WHERE id=1',
    );
    expect(LearningEventIndex.current(repo.db), isFalse);
    final data = repo.dataDir, content = repo.contentDir;
    repo.close();
    repo = await AppRepository.init(
      data,
      content,
      deviceId: 'local-session',
      clock: () => now,
    );
    expect(LearningEventIndex.current(repo.db), isTrue);
    expect(
      LearningEventIndex.read(repo.db)
          .lastWhere((e) => e.type == 'hint_revealed')
          .payload['question_position'],
      s.index,
    );
    expect(repo.allEvents().map((e) => e.encode()).toList(), originals);
    expect(
      repo.db
          .select('SELECT * FROM session_index_events ORDER BY event_id')
          .map((row) => row.values.toList())
          .toList(),
      routing,
    );
    await repo.prepareLearningView();
    sameAsFullFold();
  });

  test(
    'cross-day continuation retains both answer-day and original-task proofs',
    () async {
      final s = repo.createSession(directTest: true)!;
      final target = s.currentQuestion!.senseId;
      s.questions.removeWhere((q) => q.senseId != target);
      repo.saveSession(s, sync: true);
      final originalDay = s.learningDay;
      now = now.add(const Duration(days: 1));
      repo.ensureTodayPlan();
      await repo.prepareLearningView();
      while (s.stage != SessionStage.result) {
        if (s.stage == SessionStage.feedback) {
          repo.advanceFeedback(s);
          await repo.prepareLearningView();
          continue;
        }
        final q = s.currentQuestion!.question;
        if (q.kind == QuizKind.listening) {
          repo.markListeningPlayed(s);
          repo.lockListeningAnswer(s, q.answer);
          repo.markListeningContextPlayed(s);
        }
        final result = repo.submit(s, q.answer, meaningAnswer: q.meaningAnswer);
        expect(repo.learningViewIsCurrent, isTrue);
        expect(
          repo.answerById(result.eventId)!.learningDay,
          isNot(originalDay),
        );
        sameAsFullFold();
        await sameAsReopenedRepository();
      }
      now = now.subtract(const Duration(days: 1));
      await sameAsReopenedRepository();
      expect(
        repo.todayTasks().firstWhere((t) => t.senseId == target).completed,
        isTrue,
      );
    },
  );

  test(
    'clock reversal rejects the incremental path and adopts a full replay',
    () async {
      final s = repo.createSession(directTest: true)!;
      await repo.prepareLearningView();
      now = now.subtract(const Duration(minutes: 1));
      repo.submit(s, s.currentQuestion!.question.answer);
      expect(repo.learningViewIsCurrent, isFalse);
      await repo.prepareLearningView();
      sameAsFullFold();
      await sameAsReopenedRepository();
    },
  );

  test('blind answers retain the complete exposure policy without preparing every question', () async {
    final s = repo.createBlindTestSession(size: 5, extra: true)!;
    await repo.prepareLearningView();
    var retained = 0;
    while (s.stage != SessionStage.result) {
      final current = s.currentQuestion!;
      final q = current.question;
      if (q.kind == QuizKind.listening) {
        repo.markListeningPlayed(s);
        repo.lockListeningAnswer(s, q.answer);
        repo.markListeningContextPlayed(s);
      }
      repo.submit(s, q.answer, meaningAnswer: q.meaningAnswer, deferPlan: true);
      if (repo.learningViewIsCurrent) retained++;
      await repo.prepareLearningView();
      sameAsFullFold();
    }
    expect(retained, greaterThan(1));
    await sameAsReopenedRepository();
    final ordinary = repo.createSession(directTest: true, extra: true)!;
    await repo.prepareLearningView();
    final q = ordinary.currentQuestion!.question;
    if (q.kind == QuizKind.listening) {
      repo.markListeningPlayed(ordinary);
      repo.lockListeningAnswer(ordinary, q.answer);
      repo.markListeningContextPlayed(ordinary);
    }
    repo.submit(ordinary, q.answer, meaningAnswer: q.meaningAnswer);
    sameAsFullFold();
    await sameAsReopenedRepository();
  });

  test(
    'a remote same-question blind hint is retained after other-word answers',
    () async {
      final s = repo.createBlindTestSession(size: 5, extra: true)!;
      final first = s.questions.firstWhere(
        (q) => q.question.kind == QuizKind.recall,
      );
      s.questions
        ..remove(first)
        ..insert(0, first);
      repo.saveSession(s, sync: true);
      final others = repo.words
          .where((w) => w.id != first.wordId)
          .take(3)
          .toList();
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'blind-exact-hint',
          deviceId: 'hint-peer',
          deviceSeq: 1,
          generationId: repo.generationId,
          type: 'hint_revealed',
          utc: now.subtract(const Duration(seconds: 5)),
          learningDay: repo.learningDay,
          payload: {
            'word_id': first.wordId,
            'session_id': s.id,
            'question_id': first.question.id,
            'question_position': 0,
          },
        ).toJson(),
        for (var i = 0; i < others.length; i++)
          LearningEvent(
            eventId: 'intervening-blind-$i',
            deviceId: 'hint-peer',
            deviceSeq: i + 2,
            generationId: repo.generationId,
            type: 'answer',
            utc: now.subtract(Duration(seconds: 4 - i)),
            learningDay: repo.learningDay,
            payload: {
              'word_id': others[i].id,
              'sense_id': others[i].senses.single.id,
              'kind': 'recall',
              'outcome': 'independent',
              'feedback_revealed': false,
              'scoring_version': 6,
              'target_disclosed': false,
            },
          ).toJson(),
      ], 1);
      await repo.prepareLearningView();
      final answer = repo.submit(s, first.question.answer);
      expect(answer.outcome, AnswerOutcome.hinted);
      await repo.prepareLearningView();
      sameAsFullFold();
    },
  );

  test('local playback lock context hint and draft preserve the exact prepared evidence', () async {
    final s = await listening();
    final prepared = repo.progressMap;
    for (final operation in <void Function()>[
      () => repo.markListeningPlayed(s),
      () => repo.lockListeningAnswer(s, s.currentQuestion!.question.answer),
      () => repo.markListeningContextPlayed(s),
      () => repo.markHint(s),
      () => repo.registerLookup(s.currentQuestion!.wordId),
      () => repo.saveSession(s, sync: true),
    ]) {
      operation();
      expect(repo.learningViewIsCurrent, isTrue);
      expect(identical(repo.progressMap, prepared), isTrue);
      sameAsFullFold();
    }
  });
  test('a local answer extends its prepared evidence and normal Continue retains it', () async {
    final s = repo.createSession(directTest: true)!;
    await repo.prepareLearningView();
    repo.submit(s, s.currentQuestion!.question.answer);
    expect(repo.learningViewIsCurrent, isTrue);
    await repo.prepareLearningView();
    final prepared = repo.progressMap;
    repo.advanceFeedback(s);
    expect(s.stage, SessionStage.quiz);
    expect(repo.learningViewIsCurrent, isTrue);
    expect(identical(repo.progressMap, prepared), isTrue);
    sameAsFullFold();
  });

  test(
    'incremental local answers match a complete replay in all three dimensions',
    () async {
      final s = repo.createSession(directTest: true)!;
      final target = s.currentQuestion!.senseId;
      s.questions.removeWhere((q) => q.senseId != target);
      repo.saveSession(s, sync: true);
      await repo.prepareLearningView();
      while (s.stage != SessionStage.result) {
        if (s.stage == SessionStage.feedback) {
          repo.advanceFeedback(s);
          await repo.prepareLearningView();
          continue;
        }
        final q = s.currentQuestion!.question;
        if (q.kind == QuizKind.listening) {
          repo.markListeningPlayed(s);
          repo.lockListeningAnswer(s, q.answer);
          repo.markListeningContextPlayed(s);
        }
        repo.submit(s, q.answer, meaningAnswer: q.meaningAnswer);
        expect(repo.learningViewIsCurrent, isTrue);
        sameAsFullFold();
        final reference = await AppRepository.init(
          repo.dataDir,
          repo.contentDir,
          deviceId: repo.deviceId,
          clock: () => now,
        );
        try {
          await reference.prepareLearningView();
          expect(statsSnapshot(repo.stats()), statsSnapshot(reference.stats()));
        } finally {
          reference.close();
        }
      }
    },
  );

  for (final mode in ['wrong', 'hinted', 'disputed']) {
    test('incremental $mode answers retain the full evidence policy', () async {
      final s = repo.createSession(directTest: true, extra: true)!;
      await repo.prepareLearningView();
      if (mode == 'hinted') repo.markHint(s);
      repo.submit(
        s,
        mode == 'wrong' ? 'wrong' : s.currentQuestion!.question.answer,
        disputed: mode == 'disputed',
      );
      expect(repo.learningViewIsCurrent, isTrue);
      sameAsFullFold();
    });
  }
  test('changed listening evidence on an answered position cannot retain an old pass', () async {
    final s = await listening();
    repo.markListeningPlayed(s);
    repo.lockListeningAnswer(s, s.currentQuestion!.question.answer);
    repo.markListeningContextPlayed(s);
    final answer = repo.submit(s, s.currentQuestion!.question.answer);
    await repo.prepareLearningView();
    final original = repo.answerById(answer.eventId)!.encode();
    s.listeningResponse!.lockedAnswer = 'conflicting-answer';
    repo.saveSession(s, sync: true);
    expect(repo.learningViewIsCurrent, isFalse);
    await repo.prepareLearningView();
    expect(
      repo.progress(answer.senseId).effectiveOutcomes[answer.eventId],
      AnswerOutcome.disputed,
    );
    expect(repo.answerById(answer.eventId)!.encode(), original);
    sameAsFullFold();
  });
  test(
    'late same-position hint survives the actual compact evidence projection',
    () async {
      final s = repo.createSession(directTest: true)!;
      final q = s.currentQuestion!;
      final answer = repo.submit(s, q.question.answer);
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'late-position-hint',
          deviceId: 'peer',
          deviceSeq: 1,
          generationId: repo.generationId,
          type: 'hint_revealed',
          utc: now.subtract(const Duration(seconds: 1)),
          learningDay: repo.learningDay,
          payload: {
            'word_id': q.wordId,
            'session_id': s.id,
            'question_id': q.question.id,
            'question_position': 0,
          },
        ).toJson(),
      ], 1);
      await repo.prepareLearningView();
      expect(
        repo.progress(q.senseId).effectiveOutcomes[answer.eventId],
        AnswerOutcome.hinted,
      );
      expect(
        repo.answerById(answer.eventId)!.payload['outcome'],
        'independent',
      );
      sameAsFullFold();
    },
  );

  test(
    'warm sense evidence follows late insertion and preserved sense aliases',
    () async {
      repo.retryState('s0', QuizKind.recall);
      final late = LearningEvent(
        eventId: 'late-aliased-failure',
        deviceId: 'peer',
        deviceSeq: 1,
        generationId: repo.generationId,
        type: 'answer',
        utc: now.subtract(const Duration(minutes: 1)),
        learningDay: repo.learningDay,
        payload: {
          'word_id': 'w0',
          'sense_id': 'old-s0',
          'kind': 'recall',
          'raw_answer': 'wrong',
          'outcome': 'incorrect',
          'correctness': 'incorrect',
          'scoring_version': 6,
        },
      );
      final migration = LearningEvent(
        eventId: 'preserved-sense-alias',
        deviceId: 'peer',
        deviceSeq: 2,
        generationId: repo.generationId,
        type: 'content_migration',
        utc: now,
        learningDay: repo.learningDay,
        payload: {
          'sense_map': {
            'old-s0': ['s0'],
          },
          'preserve_sense_ids': ['old-s0'],
        },
      );
      repo.mergeRemoteEvents([migration.toJson(), late.toJson()], 1);
      expect(
        repo
            .retryState('s0', QuizKind.recall)
            .consecutiveFailures
            .map((e) => e.eventId),
        [late.eventId],
      );
      await repo.prepareLearningView();
      expect(
        repo
            .retryState('s0', QuizKind.recall)
            .consecutiveFailures
            .map((e) => e.eventId),
        [late.eventId],
      );
      sameAsFullFold();
      await sameAsReopenedRepository();
    },
  );

  test(
    'warm evidence excludes archived answers until explicitly included',
    () async {
      repo.retryState('s0', QuizKind.recall);
      final old = LearningEvent(
        eventId: 'archived-sense-failure',
        deviceId: 'old-peer',
        deviceSeq: 1,
        generationId: 'archived-generation',
        type: 'answer',
        utc: now.subtract(const Duration(minutes: 1)),
        learningDay: repo.learningDay,
        payload: {
          'word_id': 'w0',
          'sense_id': 's0',
          'kind': 'recall',
          'raw_answer': 'wrong',
          'outcome': 'incorrect',
          'correctness': 'incorrect',
          'scoring_version': 6,
        },
      );
      repo.mergeRemoteEvents([old.toJson()], 1);
      expect(
        repo.retryState('s0', QuizKind.recall).consecutiveFailures,
        isEmpty,
      );
      repo.migrateArchivedEvents([old.eventId], confirmed: true);
      expect(
        repo
            .retryState('s0', QuizKind.recall)
            .consecutiveFailures
            .map((e) => e.eventId),
        [old.eventId],
      );
      await repo.prepareLearningView();
      final full = LearningEngine.project(
        repo.words,
        repo.allEvents(),
        repo.generationId,
        includedIds: {old.eventId},
        includeUntouched: false,
        asOf: now,
      );
      expect(progressSnapshot(repo.progressMap), progressSnapshot(full));
      await sameAsReopenedRepository();
    },
  );
}
