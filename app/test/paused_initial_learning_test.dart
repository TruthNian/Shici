import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, prepareListeningFixture;

void main() {
  late Directory temp;
  late AppRepository repo;
  final peers = <AppRepository>[];
  var now = DateTime.utc(2026, 11, 5, 8);
  var sequence = 0;

  Future<AppRepository> open(String id) async {
    final value = await AppRepository.init(
      '${temp.path}/$id',
      '${temp.path}/$id-media',
      deviceId: id,
      clock: () => now,
    );
    await value.loadContent(
      List.generate(5, makeWord),
      contentVersion: 'paused-v1',
    );
    await installFixtureMedia(value);
    value.setSetting('new_limit', 1, shared: true);
    value.setSetting('review_limit', 0, shared: true);
    return value;
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-paused-initial-');
    now = DateTime.utc(2026, 11, 5, 8);
    sequence = 0;
    repo = await open('local');
  });
  tearDown(() async {
    repo.close();
    for (final peer in peers) {
      peer.close();
    }
    peers.clear();
    await temp.delete(recursive: true);
  });

  Map<String, dynamic> remoteAnswer(
    QuizKind kind, {
    String outcome = 'independent',
    int daysAgo = 0,
  }) {
    final utc = now.subtract(Duration(days: daysAgo, minutes: 20 - sequence));
    return LearningEvent(
      eventId: 'remote-answer-${++sequence}',
      deviceId: 'other-group-peer',
      deviceSeq: sequence,
      generationId: repo.generationId,
      learningDay: utc.toIso8601String().substring(0, 10),
      utc: utc,
      type: 'answer',
      payload: {
        'session_id': 'different-group',
        'sense_id': 's0',
        'word_id': 'w0',
        'kind': kind.name,
        'question_id': 'q-0-${kind.name}-2',
        'outcome': outcome,
        'feedback_revealed': false,
        'scoring_version': 6,
        'hinted': false,
        'target_disclosed': false,
        'content_version': 'paused-v1',
      },
    ).toJson();
  }

  test(
    'remote mastery retires a paused initial route without invented evidence',
    () async {
      final group = repo.createSession(mode: 'new')!;
      final frozenQuestions = group.questions.map((q) => q.toJson()).toList();
      expect(group.stage, SessionStage.teaching);
      repo.mergeRemoteEvents([
        for (final kind in QuizKind.values) remoteAnswer(kind),
      ], 1);
      await repo.prepareLearningView();
      final originals = repo
          .allEvents()
          .map((event) => event.encode())
          .toList();

      expect(repo.progress('s0').initiallyComplete, isTrue);
      expect(repo.unfinishedSessions().any((s) => s.id == group.id), isFalse);
      final restored = repo.sessionById(group.id)!;
      expect(restored.stage, SessionStage.result);
      expect(
        restored.questions.map((q) => q.toJson()).toList(),
        frozenQuestions,
      );
      expect(restored.attempts, isEmpty);
      expect(
        repo.todayTasks().singleWhere((t) => t.senseId == 's0').completed,
        isTrue,
      );
      expect(
        repo.allEvents().map((event) => event.encode()).toList(),
        originals,
      );
    },
  );

  test('a synchronized passed ability is skipped without assuming an unread lesson was read', () async {
    final group = repo.createSession(mode: 'new')!;
    repo.mergeRemoteEvents([remoteAnswer(QuizKind.recall)], 1);
    await repo.prepareLearningView();
    final restored = repo.resumeSession(group.id);
    expect(restored.stage, SessionStage.teaching);
    expect(restored.currentLesson, 's0');
    repo.advanceTeaching(restored);
    expect(restored.stage, SessionStage.quiz);
    expect(restored.currentQuestion!.question.kind, QuizKind.meaning);
    expect(restored.attempts, isEmpty);
  });

  test(
    'a completed equivalent introduction in another group is not taught twice',
    () async {
      final group = repo.createSession(mode: 'new')!;
      final peer = await open('lesson-peer');
      peers.add(peer);
      final peerGroup = peer.createSession(mode: 'new')!;
      peer.advanceTeaching(peerGroup);
      expect(peerGroup.stage, SessionStage.quiz);
      repo.mergeRemoteEvents(
        peer.allEvents().map((event) => event.toJson()).toList(),
        1,
      );
      await repo.prepareLearningView();

      final restored = repo.resumeSession(group.id);
      expect(restored.stage, SessionStage.quiz);
      expect(restored.currentQuestion!.senseId, 's0');
      expect(repo.progress('s0').answers, isEmpty);
    },
  );

  test(
    'mixed paused groups skip only externally completed initial work',
    () async {
      repo.setSetting('new_limit', 2, shared: true);
      final group = repo.createSession(mode: 'new')!;
      expect(group.senseIds.toSet(), {'s0', 's1'});
      final frozen = group.questions.map((q) => q.toJson()).toList();
      repo.mergeRemoteEvents([
        for (final kind in QuizKind.values) remoteAnswer(kind),
      ], 1);
      await repo.prepareLearningView();
      final restored = repo.resumeSession(group.id);
      expect(restored.currentLesson, 's1');
      var answered = 0;
      while (restored.stage != SessionStage.result) {
        if (restored.stage == SessionStage.teaching) {
          repo.advanceTeaching(restored);
        } else if (restored.stage == SessionStage.feedback) {
          repo.advanceFeedback(restored);
        } else {
          final item = restored.currentQuestion!;
          expect(item.senseId, 's1');
          prepareListeningFixture(repo, restored, item.question.answer);
          repo.submit(restored, item.question.answer);
          answered++;
        }
      }
      expect(answered, 3);
      expect(restored.questions.map((q) => q.toJson()).toList(), frozen);
      expect(repo.progress('s0').answers, hasLength(3));
      expect(repo.progress('s1').initiallyComplete, isTrue);
    },
  );

  for (final direct in [false, true]) {
    test(
      'explicit named practice remains available after remote mastery; direct=$direct',
      () async {
        final group = repo.createSession(senseId: 's0', directTest: direct)!;
        repo.mergeRemoteEvents([
          for (final kind in QuizKind.values) remoteAnswer(kind),
        ], 1);
        await repo.prepareLearningView();
        final restored = repo.resumeSession(group.id);
        expect(restored.targetDisclosed, isTrue);
        expect(
          restored.stage,
          direct ? SessionStage.quiz : SessionStage.teaching,
        );
        expect(restored.currentQuestion!.senseId, 's0');
      },
    );
  }

  test(
    'an actual due review is not skipped because its abilities passed before',
    () async {
      repo.mergeRemoteEvents([
        for (final kind in QuizKind.values) remoteAnswer(kind, daysAgo: 1),
      ], 1);
      repo.setSetting('new_limit', 0, shared: true);
      repo.setSetting('review_limit', 1, shared: true);
      final group = repo.createSession(mode: 'review')!;
      expect(group.reviewSenseIds, ['s0']);
      final restored = repo.resumeSession(group.id);
      expect(restored.stage, SessionStage.quiz);
      expect(restored.currentQuestion!.senseId, 's0');
    },
  );

  for (final started in [false, true]) {
    test(
      'a peer-completed ordinary review retires only untouched work; started=$started',
      () async {
        repo.mergeRemoteEvents([
          for (final kind in QuizKind.values) remoteAnswer(kind, daysAgo: 1),
        ], 1);
        repo.setSetting('new_limit', 0, shared: true);
        repo.setSetting('review_limit', 1, shared: true);
        final group = repo.createSession(mode: 'review')!;
        expect(group.questions, hasLength(1));
        final kind = group.currentQuestion!.question.kind;
        if (started) {
          group.draft = 'in-progress';
          repo.saveSession(group);
        }
        final answer = remoteAnswer(kind);
        repo.mergeRemoteEvents([
          answer,
          LearningEvent(
            eventId: 'peer-ordinary-review-completed',
            deviceId: 'other-group-peer',
            deviceSeq: ++sequence,
            generationId: repo.generationId,
            learningDay: repo.learningDay,
            utc: now,
            type: 'review_completed',
            payload: {
              'session_id': 'different-group',
              'sense_id': 's0',
              'required_kinds': [kind.name],
              'evidence_ids': [answer['event_id']],
              'comprehensive': false,
            },
          ).toJson(),
        ], 2);
        await repo.prepareLearningView();
        expect(repo.progress('s0').validReviews, hasLength(1));
        final restored = started
            ? repo.resumeSession(group.id)
            : repo.sessionById(group.id)!;
        expect(
          restored.stage,
          started ? SessionStage.quiz : SessionStage.result,
        );
        expect(restored.attempts, isEmpty);
        if (started) expect(restored.draft, 'in-progress');
      },
    );
  }

  test(
    'a peer ordinary review cannot retire a due comprehensive check',
    () async {
      repo.mergeRemoteEvents([
        for (final kind in QuizKind.values) remoteAnswer(kind, daysAgo: 31),
      ], 1);
      repo.setSetting('new_limit', 0, shared: true);
      repo.setSetting('review_limit', 1, shared: true);
      final group = repo.createSession(mode: 'review')!;
      expect(group.questions, hasLength(3));
      final kind = group.currentQuestion!.question.kind;
      final answer = remoteAnswer(kind);
      repo.mergeRemoteEvents([
        answer,
        LearningEvent(
          eventId: 'peer-incomplete-comprehensive-check',
          deviceId: 'other-group-peer',
          deviceSeq: ++sequence,
          generationId: repo.generationId,
          learningDay: repo.learningDay,
          utc: now,
          type: 'review_completed',
          payload: {
            'session_id': 'different-group',
            'sense_id': 's0',
            'required_kinds': [kind.name],
            'evidence_ids': [answer['event_id']],
            'comprehensive': false,
          },
        ).toJson(),
      ], 2);
      await repo.prepareLearningView();
      final restored = repo.resumeSession(group.id);
      expect(restored.stage, SessionStage.quiz);
      expect(restored.currentQuestion!.question.kind, isNot(kind));
    },
  );

  test(
    'unresolved real failures retain initial teaching and the affected check',
    () async {
      final group = repo.createSession(mode: 'new')!;
      repo.mergeRemoteEvents([
        remoteAnswer(QuizKind.recall),
        remoteAnswer(QuizKind.recall, outcome: 'incorrect'),
        remoteAnswer(QuizKind.recall, outcome: 'incorrect'),
      ], 1);
      await repo.prepareLearningView();
      final restored = repo.resumeSession(group.id);
      expect(restored.stage, SessionStage.teaching);
      repo.advanceTeaching(restored);
      expect(restored.currentQuestion!.question.kind, QuizKind.recall);
      expect(repo.progress('s0').weakKinds, contains(QuizKind.recall));
    },
  );

  test('a corrected ability in a frozen initial group is checked without repeating passed abilities', () async {
    final group = repo.createSession(mode: 'new')!;
    final answers = [for (final kind in QuizKind.values) remoteAnswer(kind)];
    final listening = answers.singleWhere(
      (event) => jsonMap(event['payload'])['kind'] == QuizKind.listening.name,
    );
    repo.mergeRemoteEvents([
      ...answers,
      LearningEvent(
        eventId: 'changed-listening-input',
        deviceId: 'other-group-peer',
        deviceSeq: ++sequence,
        generationId: repo.generationId,
        learningDay: repo.learningDay,
        utc: now,
        type: 'content_revision',
        payload: {
          'affected_event_ids': [listening['event_id']],
          'content_version': 'paused-v1',
        },
      ).toJson(),
    ], 1);
    await repo.prepareLearningView();
    expect(repo.progress('s0').needsInitialRecheck, isTrue);
    final restored = repo.resumeSession(group.id);
    expect(restored.stage, SessionStage.quiz);
    expect(restored.currentQuestion!.question.kind, QuizKind.listening);
    expect(restored.attempts, isEmpty);
  });

  for (final daysPaused in [0, 1]) {
    test(
      'a paused review-routed initial recheck reuses restored abilities after $daysPaused days',
      () async {
        final oldAnswers = [
          for (final kind in QuizKind.values) remoteAnswer(kind, daysAgo: 2),
        ];
        repo.mergeRemoteEvents([
          ...oldAnswers,
          LearningEvent(
            eventId: 'revoked-initial-evidence',
            deviceId: 'other-group-peer',
            deviceSeq: ++sequence,
            generationId: repo.generationId,
            learningDay: repo.learningDay,
            utc: now.subtract(const Duration(minutes: 18)),
            type: 'content_revision',
            payload: {
              'affected_event_ids': oldAnswers
                  .map((e) => e['event_id'])
                  .toList(),
              'content_version': 'paused-v1',
            },
          ).toJson(),
        ], 1);
        repo.setSetting('new_limit', 0, shared: true);
        repo.setSetting('review_limit', 1, shared: true);
        final group = repo.createSession(mode: 'review')!;
        expect(group.reviewSenseIds, ['s0']);
        expect(repo.progress('s0').needsInitialRecheck, isTrue);
        while (group.stage == SessionStage.teaching) {
          repo.advanceTeaching(group);
        }
        Map<String, dynamic> restoredAnswer(QuizKind kind) {
          final answer = remoteAnswer(kind);
          answer['payload'] = {
            ...jsonMap(answer['payload']),
            'resolves_dispute_ids': [
              oldAnswers.singleWhere(
                (event) => jsonMap(event['payload'])['kind'] == kind.name,
              )['event_id'],
            ],
          };
          return answer;
        }

        final firstKind = group.currentQuestion!.question.kind;
        now = now.add(Duration(days: daysPaused));
        repo.mergeRemoteEvents([remoteAnswer(firstKind)], 2);
        await repo.prepareLearningView();
        // Unrelated independent evidence must not silently clear a correction
        // the other device had not observed when it answered.
        expect(repo.progress('s0').pendingKinds, contains(firstKind));
        expect(
          repo.resumeSession(group.id).currentQuestion!.question.kind,
          firstKind,
        );
        repo.mergeRemoteEvents([restoredAnswer(firstKind)], 2);
        await repo.prepareLearningView();
        expect(repo.progress('s0').pendingKinds, isNot(contains(firstKind)));
        final restored = repo.resumeSession(group.id);
        expect(restored.currentQuestion!.question.kind, isNot(firstKind));
        expect(restored.attempts, isEmpty);

        repo.mergeRemoteEvents([
          for (final kind in QuizKind.values)
            if (kind != firstKind) restoredAnswer(kind),
        ], 3);
        await repo.prepareLearningView();
        expect(repo.progress('s0').initiallyComplete, isTrue);
        expect(repo.sessionById(group.id)!.stage, SessionStage.result);
      },
    );
  }

  test(
    'a paused review drops remedial teaching already completed by a peer',
    () async {
      final failures = [
        remoteAnswer(QuizKind.recall, outcome: 'incorrect'),
        remoteAnswer(QuizKind.recall, outcome: 'incorrect'),
      ];
      repo.mergeRemoteEvents([
        for (final kind in QuizKind.values) remoteAnswer(kind, daysAgo: 2),
        ...failures,
      ], 1);
      repo.setSetting('new_limit', 0, shared: true);
      repo.setSetting('review_limit', 1, shared: true);
      final group = repo.createSession(mode: 'review')!;
      expect(group.reviewSenseIds, ['s0']);
      expect(group.stage, SessionStage.teaching);
      expect(repo.retryState('s0', QuizKind.recall).needsTeaching, isTrue);
      expect(repo.resumeSession(group.id).stage, SessionStage.teaching);
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'peer-remedial-completed',
          deviceId: 'other-group-peer',
          deviceSeq: ++sequence,
          generationId: repo.generationId,
          learningDay: repo.learningDay,
          utc: now,
          type: 'remedial_completed',
          payload: {
            'session_id': 'different-group',
            'sense_id': 's0',
            'word_id': 'w0',
            'kind': QuizKind.recall.name,
            'reason': 'consecutive_errors',
            'trigger_failure_ids': failures.map((e) => e['event_id']).toList(),
          },
        ).toJson(),
      ], 2);
      await repo.prepareLearningView();
      expect(repo.retryState('s0', QuizKind.recall).needsTeaching, isFalse);
      final restored = repo.resumeSession(group.id);
      expect(restored.stage, SessionStage.quiz);
      expect(restored.currentQuestion!.question.kind, QuizKind.recall);
      expect(repo.progress('s0').weakKinds, contains(QuizKind.recall));
    },
  );

  for (final kind in [QuizKind.recall, QuizKind.listening]) {
    test(
      'remote mastery preserves the started $kind response and its locks',
      () async {
        final group = repo.createSession(mode: 'new')!;
        repo.advanceTeaching(group);
        final item = group.questions.firstWhere((q) => q.question.kind == kind);
        group.questions
          ..remove(item)
          ..insert(0, item);
        group.draft = 'my current input';
        repo.saveSession(group, sync: true);
        if (kind == QuizKind.listening) {
          repo.markListeningPlayed(group);
          repo.lockListeningAnswer(group, item.question.answer);
          repo.markListeningContextPlayed(group);
        }
        final draft = group.draft;
        final response = group.listeningResponse?.toJson();
        repo.mergeRemoteEvents([
          for (final ability in QuizKind.values) remoteAnswer(ability),
        ], 1);
        await repo.prepareLearningView();

        final restored = repo.resumeSession(group.id);
        expect(restored.currentQuestion!.question.kind, kind);
        expect(restored.draft, draft);
        expect(restored.listeningResponse?.toJson(), response);
        final result = repo.submit(restored, item.question.answer);
        expect(result.outcome, AnswerOutcome.independent);
        expect(restored.stage, SessionStage.feedback);
        expect(restored.listeningResponse?.toJson(), response);
        repo.advanceFeedback(restored);
        expect(restored.stage, SessionStage.result);
        expect(restored.attempts, hasLength(1));
        expect(
          repo.allEvents().where((e) => e.type == 'review_completed'),
          isEmpty,
        );
      },
    );
  }

  test('an externally resolved failure keeps feedback but does not append another retry', () async {
    final group = repo.createSession(mode: 'new')!;
    repo.advanceTeaching(group);
    final kind = group.currentQuestion!.question.kind;
    final failed = repo.submit(group, 'wrong');
    final success = remoteAnswer(kind);
    success['payload'] = {
      ...jsonMap(success['payload']),
      'resolves_failure_ids': [failed.eventId],
    };
    repo.mergeRemoteEvents([success], 1);
    await repo.prepareLearningView();
    final restored = repo.resumeSession(group.id);
    expect(restored.stage, SessionStage.feedback);
    expect(restored.lastAttempt!.eventId, failed.eventId);
    final questions = restored.questions.length;
    repo.advanceFeedback(restored);
    expect(restored.questions, hasLength(questions));
    expect(restored.currentQuestion!.question.kind, isNot(kind));
    expect(repo.answerById(failed.eventId)!.payload['outcome'], 'incorrect');
  });

  test('an explicitly disputed answer in the same group is not skipped', () {
    final group = repo.createSession(mode: 'new')!;
    repo.advanceTeaching(group);
    final item = group.currentQuestion!;
    repo.submit(group, item.question.answer);
    repo.disputeAttempt(group);
    repo.advanceFeedback(group);
    expect(
      group.questions.where(
        (q) => q.retry && q.question.kind == item.question.kind,
      ),
      hasLength(1),
    );
    expect(repo.progress('s0').pendingKinds, contains(item.question.kind));
  });

  test('one mistake does not repeat a completed introduction; consecutive errors do', () async {
    final group = repo.createSession(mode: 'new')!;
    final peer = await open('taught-peer');
    peers.add(peer);
    final peerGroup = peer.createSession(mode: 'new')!;
    peer.advanceTeaching(peerGroup);
    repo.mergeRemoteEvents([
      ...peer.allEvents().map((event) => event.toJson()),
      remoteAnswer(QuizKind.recall, outcome: 'incorrect'),
    ], 1);
    await repo.prepareLearningView();
    final single = repo.sessionById(group.id)!;
    expect(single.stage, SessionStage.quiz);
    expect(single.currentQuestion!.question.kind, QuizKind.recall);
    repo.mergeRemoteEvents([
      remoteAnswer(QuizKind.recall, outcome: 'incorrect'),
    ], 2);
    await repo.prepareLearningView();
    final consecutive = repo.sessionById(group.id)!;
    expect(consecutive.stage, SessionStage.teaching);
    expect(consecutive.currentLesson, 's0');
  });

  test(
    'a cold unfinished-group read leaves mastery preparation to the background',
    () async {
      final group = repo.createSession(mode: 'new')!;
      repo.mergeRemoteEvents([
        for (final kind in QuizKind.values) remoteAnswer(kind),
      ], 1);
      repo.close();
      repo = await AppRepository.init(
        '${temp.path}/local',
        '${temp.path}/local-media',
        deviceId: 'local',
        clock: () => now,
      );
      expect(repo.learningViewIsCurrent, isFalse);
      expect(repo.unfinishedSessions().any((s) => s.id == group.id), isTrue);
      await repo.prepareLearningView();
      final prepared = repo.progressMap;
      expect(repo.unfinishedSessions().any((s) => s.id == group.id), isFalse);
      expect(identical(prepared, repo.progressMap), isTrue);
      expect(repo.learningViewIsCurrent, isTrue);
    },
  );
}
