import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

WordEntry _word() => WordEntry(
  id: 'word',
  lemma: 'sample',
  senses: [
    SenseEntry(
      id: 'sense',
      definitionZh: '示例',
      questions: [
        for (final kind in QuizKind.values)
          for (var variant = 0; variant < 4; variant++)
            QuizQuestion(
              id: '${kind.name}-$variant',
              kind: kind,
              prompt: 'Context $variant',
              answer: kind == QuizKind.meaning ? '示例' : 'sample',
              audio: 'audio/sample.mp3',
            ),
      ],
    ),
  ],
);

void main() {
  late Directory temp;
  late AppRepository repo;
  late DateTime now;
  var sequence = 0;

  setUp(() async {
    sequence = 0;
    now = DateTime.utc(2026, 10, 28, 12);
    temp = await Directory.systemTemp.createTemp('shici-quota-tail-helper-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'helper-local',
      clock: () => now,
    );
    await repo.loadContent([_word()]);
    repo.setSetting('new_limit', 0, shared: true);
    repo.setSetting('review_limit', 1, shared: true);
  });

  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  LearningEvent event(
    String type,
    String id,
    Map<String, dynamic> payload, {
    int daysAgo = 0,
  }) => LearningEvent(
    eventId: id,
    deviceId: 'helper-peer',
    deviceSeq: ++sequence,
    generationId: repo.generationId,
    type: type,
    utc: now.subtract(Duration(days: daysAgo, seconds: 100 - sequence)),
    learningDay: LearningEngine.dayAfter(repo.learningDay, -daysAgo),
    payload: payload,
  );

  LearningEvent answer(
    String id,
    QuizKind kind,
    AnswerOutcome outcome, {
    int daysAgo = 0,
    int variant = 0,
    Map<String, dynamic> extra = const {},
  }) => event('answer', id, {
    'word_id': 'word',
    'sense_id': 'sense',
    'kind': kind.name,
    'question_id': '${kind.name}-$variant',
    'outcome': outcome.name,
    'scoring_version': 6,
    'correctness': outcome == AnswerOutcome.incorrect ? 'incorrect' : 'correct',
    'hinted': outcome == AnswerOutcome.hinted,
    'target_disclosed': false,
    'feedback_revealed': false,
    ...extra,
  }, daysAgo: daysAgo);

  void merge(Iterable<LearningEvent> events) =>
      repo.mergeRemoteEvents(events.map((e) => e.toJson()).toList(), sequence);

  StudySession frozenReview(String id, List<QuizKind> kinds, {int index = 0}) {
    final session = StudySession(
      id: id,
      generationId: repo.generationId,
      learningDay: repo.learningDay,
      contentVersion: repo.contentVersion,
      senseIds: ['sense'],
      lessonSenseIds: [],
      reviewSenseIds: ['sense'],
      stage: SessionStage.quiz,
      index: index,
      requiredKindsBySense: {'sense': QuizKind.values.toList()},
      questions: [
        for (final kind in kinds)
          SessionQuestion(
            senseId: 'sense',
            wordId: 'word',
            question: repo
                .sense('sense')!
                .questions
                .firstWhere((q) => q.kind == kind),
          ),
      ],
    );
    repo.saveSession(session, sync: true);
    return session;
  }

  void installBlockedRecall({
    AnswerOutcome helperOutcome = AnswerOutcome.independent,
    int initialDaysAgo = 1,
  }) {
    final history = [
      for (final kind in QuizKind.values)
        answer(
          'initial-${kind.name}',
          kind,
          AnswerOutcome.independent,
          daysAgo: initialDaysAgo,
        ),
    ];
    final failures = [
      for (var variant = 0; variant < 2; variant++)
        answer(
          'recall-failure-$variant',
          QuizKind.recall,
          AnswerOutcome.incorrect,
          variant: variant,
        ),
    ];
    final remedial = event('remedial_completed', 'recall-retaught', {
      'word_id': 'word',
      'sense_id': 'sense',
      'kind': 'recall',
      'reason': 'consecutive_errors',
      'trigger_failure_ids': failures.map((e) => e.eventId).toList(),
    });
    merge([
      ...history,
      ...failures,
      remedial,
      answer(
        'automatic-recall-failed',
        QuizKind.recall,
        AnswerOutcome.incorrect,
        variant: 2,
        extra: {
          'automatic_retest': true,
          'remedial_event_id': remedial.eventId,
        },
      ),
      answer('helper-pass', QuizKind.meaning, helperOutcome),
    ]);
    repo.ensureTodayPlan();
    expect(
      repo.retryState('sense', QuizKind.recall).automaticExhausted,
      isTrue,
    );
    expect(repo.progress('sense').weakKinds, contains(QuizKind.recall));
    expect(repo.todayTasks().single.completed, isFalse);
  }

  test(
    'a passed helper cannot keep a blocked weak review starting forever',
    () {
      installBlockedRecall();
      final entry = repo.studyEntryState(mode: 'review');
      expect(entry.canStart, isFalse);
      expect(entry.retryLimited, 1);
      expect(repo.createSession(mode: 'review'), isNull);
      expect(repo.todayTasks().single.completed, isFalse);
      expect(repo.progress('sense').weakKinds, {QuizKind.recall});

      // Explicitly continuing existing work may retry the real weak ability,
      // but must not add another meaning question that already passed today.
      expect(
        repo.studyEntryState(mode: 'review', allowExhausted: true).canStart,
        isTrue,
      );
      final manual = repo.createSession(mode: 'review', extra: true)!;
      expect(manual.manualContinuation, isTrue);
      expect(manual.requiredKindsBySense['sense'], [QuizKind.recall]);
      expect(manual.questions.map((q) => q.question.kind), [QuizKind.recall]);
      expect(repo.todayTasks().single.completed, isFalse);
    },
  );

  test('a hinted helper is still required and is not an independent pass', () {
    installBlockedRecall(helperOutcome: AnswerOutcome.hinted);
    expect(
      repo
          .progress('sense')
          .independent[QuizKind.meaning]!
          .where((e) => e.learningDay == repo.learningDay),
      isEmpty,
    );
    expect(repo.studyEntryState(mode: 'review').canStart, isTrue);
    final group = repo.createSession(mode: 'review')!;
    expect(group.requiredKindsBySense['sense'], contains(QuizKind.meaning));
    expect(group.questions.map((q) => q.question.kind), [QuizKind.meaning]);
  });

  test('a later dispute invalidates the helper exemption', () {
    installBlockedRecall();
    merge([
      event('dispute', 'helper-disputed', {
        'event_ids': ['helper-pass'],
      }),
    ]);
    expect(repo.progress('sense').pendingKinds, contains(QuizKind.meaning));
    expect(repo.studyEntryState(mode: 'review').canStart, isTrue);
    final group = repo.createSession(mode: 'review')!;
    expect(group.requiredKindsBySense['sense'], contains(QuizKind.meaning));
    expect(group.questions.map((q) => q.question.kind), [QuizKind.meaning]);
  });

  test('a new real failure keeps a previously passed helper required', () {
    installBlockedRecall();
    merge([
      answer(
        'meaning-new-failure',
        QuizKind.meaning,
        AnswerOutcome.incorrect,
        variant: 1,
      ),
    ]);
    expect(repo.progress('sense').weakKinds, contains(QuizKind.meaning));
    expect(repo.studyEntryState(mode: 'review').canStart, isTrue);
    final group = repo.createSession(mode: 'review')!;
    expect(group.requiredKindsBySense['sense'], contains(QuizKind.meaning));
    expect(
      group.questions.map((q) => q.question.kind),
      contains(QuizKind.meaning),
    );
  });

  test('yesterday helper evidence does not exempt the next learning day', () {
    installBlockedRecall();
    now = now.add(const Duration(days: 1));
    repo.ensureTodayPlan();
    expect(
      repo.retryState('sense', QuizKind.recall).automaticExhausted,
      isFalse,
    );
    expect(repo.studyEntryState(mode: 'review').canStart, isTrue);
    final group = repo.createSession(mode: 'review')!;
    expect(group.requiredKindsBySense['sense'], contains(QuizKind.meaning));
    expect(group.questions.map((q) => q.question.kind).toSet(), {
      QuizKind.recall,
      QuizKind.meaning,
    });
  });

  test('explicit direct testing still requires every ability', () {
    installBlockedRecall();
    final group = repo.createSession(
      mode: 'review',
      directTest: true,
      extra: true,
    )!;
    expect(
      group.requiredKindsBySense['sense']!.toSet(),
      QuizKind.values.toSet(),
    );
    expect(
      group.questions.map((q) => q.question.kind).toSet(),
      QuizKind.values.toSet(),
    );
  });

  test('content verification still requires the passed helper', () {
    installBlockedRecall();
    merge([
      event('content_migration', 'new-meaning-verification', {
        'verify_sense_ids': ['sense'],
        'content_version': 'new-unverified-content',
      }),
    ]);
    expect(repo.progress('sense').requiresFullVerification, isTrue);
    final group = repo.createSession(mode: 'review')!;
    expect(
      group.requiredKindsBySense['sense']!.toSet(),
      QuizKind.values.toSet(),
    );
    expect(
      group.questions.map((q) => q.question.kind),
      contains(QuizKind.meaning),
    );
  });

  test('a due comprehensive check still requires the passed helper', () {
    installBlockedRecall(initialDaysAgo: 30);
    expect(
      LearningEngine.needsComprehensive(
        repo.progress('sense'),
        now,
        learningDay: repo.learningDay,
      ),
      isTrue,
    );
    final group = repo.createSession(mode: 'review')!;
    expect(
      group.requiredKindsBySense['sense']!.toSet(),
      QuizKind.values.toSet(),
    );
    expect(group.questions.map((q) => q.question.kind), [QuizKind.listening]);
    expect(repo.todayTasks().single.completed, isFalse);
  });

  test(
    'a blocked comprehensive round does not repeat its passed abilities',
    () {
      installBlockedRecall(initialDaysAgo: 30);
      merge([
        answer('listening-pass', QuizKind.listening, AnswerOutcome.independent),
      ]);
      expect(repo.studyEntryState(mode: 'review').canStart, isFalse);
      expect(repo.createSession(mode: 'review'), isNull);
      expect(repo.todayTasks().single.completed, isFalse);
      expect(repo.progress('sense').validReviews, isEmpty);

      final manual = repo.createSession(mode: 'review', extra: true)!;
      expect(
        manual.requiredKindsBySense['sense']!.toSet(),
        QuizKind.values.toSet(),
      );
      expect(manual.questions.map((q) => q.question.kind), [QuizKind.recall]);
      repo.submit(manual, 'sample');
      repo.advanceFeedback(manual);
      expect(repo.todayTasks().single.completed, isTrue);
      final completed = repo
          .allEvents()
          .where((e) => e.type == 'review_completed')
          .single;
      expect(completed.payload['comprehensive'], isTrue);
      expect(
        completed.payload['evidence_ids'],
        containsAll(['helper-pass', 'listening-pass']),
      );
      expect(repo.progress('sense').validReviews, hasLength(1));
      expect(
        repo.progress('sense').dueLearningDay,
        LearningEngine.dayAfter(repo.learningDay, 1),
      );
    },
  );

  test('new failure starts a fresh comprehensive round for every ability', () {
    installBlockedRecall(initialDaysAgo: 30);
    merge([
      answer('listening-pass', QuizKind.listening, AnswerOutcome.independent),
      answer(
        'new-recall-failure',
        QuizKind.recall,
        AnswerOutcome.incorrect,
        variant: 3,
      ),
    ]);
    final group = repo.createSession(mode: 'review')!;
    expect(group.questions.map((q) => q.question.kind).toSet(), {
      QuizKind.meaning,
      QuizKind.listening,
    });
    expect(repo.todayTasks().single.completed, isFalse);
  });

  for (final amendment in ['dispute', 'content_revision']) {
    test('$amendment starts a fresh comprehensive round', () {
      installBlockedRecall(initialDaysAgo: 30);
      merge([
        answer('listening-pass', QuizKind.listening, AnswerOutcome.independent),
        event(amendment, 'new-amendment', {
          amendment == 'content_revision' ? 'affected_event_ids' : 'event_ids':
              ['helper-pass'],
        }),
      ]);
      final group = repo.createSession(mode: 'review')!;
      expect(group.questions.map((q) => q.question.kind).toSet(), {
        QuizKind.meaning,
        QuizKind.listening,
      });
      expect(repo.todayTasks().single.completed, isFalse);
    });
  }

  test('comprehensive carry evidence cannot cross learning days', () {
    installBlockedRecall(initialDaysAgo: 30);
    merge([
      answer('listening-pass', QuizKind.listening, AnswerOutcome.independent),
    ]);
    now = now.add(const Duration(days: 1));
    repo.ensureTodayPlan();
    final group = repo.createSession(mode: 'review')!;
    expect(
      group.questions.map((q) => q.question.kind).toSet(),
      QuizKind.values.toSet(),
    );
  });

  test(
    'a restored comprehensive group skips other-group passed abilities',
    () async {
      installBlockedRecall(initialDaysAgo: 30);
      final frozen = frozenReview('paused-full-review', [
        QuizKind.recall,
        QuizKind.meaning,
        QuizKind.listening,
      ], index: 1);
      merge([
        answer('listening-pass', QuizKind.listening, AnswerOutcome.independent),
      ]);
      await repo.prepareLearningView();
      final restored = repo.sessionById(frozen.id)!;
      expect(restored.stage, SessionStage.result);
      expect(restored.index, 3);
      expect(restored.questions, hasLength(3));
      expect(
        restored.requiredKindsBySense['sense']!.toSet(),
        QuizKind.values.toSet(),
      );
      expect(repo.todayTasks().single.completed, isFalse);
    },
  );

  for (final started in ['draft', 'listening']) {
    test(
      'a restored comprehensive group preserves active $started input',
      () async {
        installBlockedRecall(initialDaysAgo: 30);
        final kind = started == 'draft' ? QuizKind.meaning : QuizKind.listening;
        final frozen = frozenReview('paused-$started', [kind]);
        if (started == 'draft') {
          frozen.draft = '未完成输入';
        } else {
          frozen.listeningResponses[frozen.listeningResponseKey] =
              ListeningResponse(playbackStarted: true);
        }
        repo.saveSession(frozen, sync: true);
        merge([
          answer(
            'listening-pass',
            QuizKind.listening,
            AnswerOutcome.independent,
          ),
        ]);
        await repo.prepareLearningView();
        final restored = repo.sessionById(frozen.id)!;
        expect(restored.stage, SessionStage.quiz);
        expect(restored.index, 0);
      },
    );
  }

  test(
    'a full review completed elsewhere retires a blank paused full group',
    () async {
      merge([
        for (final kind in QuizKind.values)
          answer(
            'initial-${kind.name}',
            kind,
            AnswerOutcome.independent,
            daysAgo: 30,
          ),
      ]);
      repo.ensureTodayPlan();
      final frozen = frozenReview('old-full-round', QuizKind.values.toList());
      final completed = [
        for (final kind in QuizKind.values)
          answer(
            'elsewhere-${kind.name}',
            kind,
            AnswerOutcome.independent,
            extra: {'session_id': 'other-full-round'},
          ),
      ];
      merge([
        ...completed,
        event('review_completed', 'other-full-completed', {
          'sense_id': 'sense',
          'session_id': 'other-full-round',
          'comprehensive': true,
          'required_kinds': QuizKind.values.map((k) => k.name).toList(),
          'evidence_ids': completed.map((e) => e.eventId).toList(),
          'failure_ids': <String>[],
        }),
      ]);
      await repo.prepareLearningView();
      expect(
        LearningEngine.needsComprehensive(
          repo.progress('sense'),
          now,
          learningDay: repo.learningDay,
        ),
        isFalse,
      );
      final before = repo.allEvents().length;
      final restored = repo.sessionById(frozen.id)!;
      expect(restored.stage, SessionStage.result);
      expect(restored.index, 3);
      expect(repo.todayTasks().single.completed, isTrue);
      expect(repo.allEvents(), hasLength(before));
      expect(repo.progress('sense').validReviews, hasLength(1));
    },
  );

  test(
    'a finished practice does not grant a full-round mastery proof',
    () async {
      installBlockedRecall(initialDaysAgo: 30);
      final frozen = frozenReview('same-group-barrier', [
        QuizKind.meaning,
        QuizKind.listening,
        QuizKind.recall,
      ], index: 2);
      final history = [
        answer(
          'group-meaning-pass',
          QuizKind.meaning,
          AnswerOutcome.independent,
          extra: {'session_id': frozen.id},
        ),
        answer(
          'group-new-failure',
          QuizKind.recall,
          AnswerOutcome.incorrect,
          variant: 3,
          extra: {'session_id': frozen.id},
        ),
        answer(
          'group-listening-pass',
          QuizKind.listening,
          AnswerOutcome.independent,
          extra: {'session_id': frozen.id},
        ),
        answer(
          'group-recall-pass',
          QuizKind.recall,
          AnswerOutcome.independent,
          extra: {'session_id': frozen.id},
        ),
      ];
      merge(history);
      frozen.attempts.addAll(
        history.map(
          (e) => AttemptResult(
            eventId: e.eventId,
            senseId: 'sense',
            questionId: e.payload['question_id'] as String,
            rawAnswer: 'sample',
            outcome: AnswerOutcome.values.byName(
              e.payload['outcome'] as String,
            ),
          ),
        ),
      );
      frozen.stage = SessionStage.feedback;
      frozen.lastAttempt = frozen.attempts.last;
      repo.saveSession(frozen, sync: true);
      repo.advanceFeedback(frozen);
      expect(frozen.stage, SessionStage.result);
      expect(repo.todayTasks().single.completed, isTrue);
      expect(repo.todayTasks().single.practiceOnly, isTrue);
      expect(
        repo.allEvents().where((e) => e.type == 'review_completed'),
        isEmpty,
      );
      expect(await repo.prepareLearningView(), isTrue);
      expect(repo.progress('sense').validReviews, isEmpty);
      final reopened = await AppRepository.init(
        repo.dataDir,
        repo.contentDir,
        clock: () => now,
      );
      try {
        expect(await reopened.prepareLearningView(), isTrue);
        expect(reopened.progress('sense').validReviews, isEmpty);
      } finally {
        reopened.close();
      }
    },
  );
}
