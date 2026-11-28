// Each case protects an explicit V1 rule: fair scoring, task accounting,
// immutable cross-device failure evidence, continuation, and restore isolation.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/platform/local_restore_snapshot.dart';

WordEntry makeWord(int i) => WordEntry(
  id: 'w$i',
  lemma: 'word$i',
  ipaUs: 'wɜːd',
  ipaUk: 'wɜːd',
  audioUs: 'audio/us$i.mp3',
  audioUk: 'audio/uk$i.mp3',
  senses: [
    SenseEntry(
      id: 's$i',
      definitionZh: '词义$i',
      questions: [
        for (final kind in QuizKind.values)
          for (var variant = 0; variant < 3; variant++)
            QuizQuestion(
              id: 'q-$i-${kind.name}-$variant',
              kind: kind,
              prompt: 'independent context $variant',
              answer: kind == QuizKind.meaning ? '词义$i' : 'word$i',
              alternatives: ['synonym$i'],
              audio: 'audio/listen$i.mp3',
            ),
      ],
    ),
  ],
);

Future<void> installFixtureMedia(AppRepository repo) async {
  final createdParents = <String>{};
  for (final word in repo.words) {
    for (final path in {
      word.audioUs,
      word.audioUk,
      for (final sense in word.senses) ...[
        if (sense.audioUs != null) sense.audioUs!,
        if (sense.audioUk != null) sense.audioUk!,
      ],
      for (final sense in word.senses)
        for (final question in sense.questions) question.audio,
    }..remove('')) {
      final file = File('${repo.contentDir}/$path');
      if (await file.exists()) continue;
      if (createdParents.add(file.parent.path)) {
        await file.parent.create(recursive: true);
      }
      await file.writeAsBytes([1]);
    }
  }
}

// These fixtures used to select a named word and then claim independent
// retrieval. Start a real multiword blind group instead; move its first hidden
// recall item only to target the contract under test, without disclosing it.
StudySession blindFixtureStartingWith(AppRepository repo, String senseId) {
  final session = repo.createBlindTestSession()!;
  final first = session.questions.firstWhere(
    (q) => q.senseId == senseId && q.question.kind == QuizKind.recall,
  );
  session.questions
    ..remove(first)
    ..insert(0, first);
  repo.saveSession(session, sync: true);
  return session;
}

void completeBlindFixture(AppRepository repo, StudySession session) {
  while (session.stage != SessionStage.result) {
    final q = session.currentQuestion!.question;
    prepareListeningFixture(repo, session, q.answer);
    repo.submit(session, q.answer, meaningAnswer: q.meaningAnswer);
  }
}

void prepareListeningFixture(
  AppRepository repo,
  StudySession session,
  String answer,
) {
  if (session.currentQuestion?.question.kind == QuizKind.listening) {
    repo.markListeningPlayed(session);
    repo.lockListeningAnswer(session, answer, skip: answer.trim().isEmpty);
    if (answer.trim().isNotEmpty) repo.markListeningContextPlayed(session);
  }
}

// These single-sense fixtures must supply the same real other-sense spacing
// as a normal study group before claiming another independent dimension.
void separateRevealedAnswerForSenseZero(
  AppRepository repo,
  StudySession session,
) {
  session.questions.insertAll(session.index, [
    for (var i = 1; i <= 3; i++)
      SessionQuestion(
        senseId: 's$i',
        wordId: 'w$i',
        question: LearningEngine.chooseQuestion(
          repo.sense('s$i')!,
          QuizKind.recall,
          repo.progress('s$i'),
          repo.learningDay,
        )!,
      ),
  ]);
  for (var i = 1; i <= 3; i++) {
    repo.submit(session, session.currentQuestion!.question.answer);
    repo.advanceFeedback(session);
  }
}

void main() {
  late Directory temp;
  late AppRepository repo;
  final now = DateTime.utc(2026, 10, 11, 22);
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-domain-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'test-phone',
      clock: () => now,
    );
    await repo.loadContent(List.generate(6, makeWord));
  });
  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  LearningEvent evidence(
    String id,
    DateTime time,
    String day, {
    String type = 'answer',
    Map<String, dynamic> payload = const {},
  }) => LearningEvent(
    eventId: id,
    deviceId: 'work',
    deviceSeq: 1,
    generationId: repo.generationId,
    type: type,
    learningDay: day,
    utc: time,
    payload: {if (type == 'answer') 'feedback_revealed': false, ...payload},
  );

  List<LearningEvent> initialEvidence() => [
    for (final kind in QuizKind.values)
      evidence(
        'initial-${kind.name}',
        now,
        repo.learningDay,
        payload: {
          'sense_id': 's0',
          'word_id': 'w0',
          'kind': kind.name,
          'outcome': 'independent',
          'question_id': 'q-0-${kind.name}-0',
        },
      ),
  ];

  test('A05: next-sense recommendation requires two qualified review days, one at least seven days later', () {
    final first = initialEvidence();
    final day1 = evidence(
      'day1-answer',
      now.add(const Duration(days: 1)),
      '2026-10-13',
      payload: {
        'sense_id': 's0',
        'word_id': 'w0',
        'kind': 'recall',
        'outcome': 'independent',
      },
    );
    final day7 = evidence(
      'day7-answer',
      now.add(const Duration(days: 7)),
      '2026-10-19',
      payload: {
        'sense_id': 's0',
        'word_id': 'w0',
        'kind': 'meaning',
        'outcome': 'independent',
      },
    );
    repo.mergeRemoteEvents(
      [...first, day1, day7].map((e) => e.toJson()).toList(),
      5,
    );
    expect(
      LearningEngine.eligibleNextSense(repo.progress('s0')),
      isFalse,
      reason: 'Isolated answers on later days do not prove a qualified review',
    );
    final reviews = [
      evidence(
        'review1',
        day1.utc,
        day1.learningDay,
        type: 'review_completed',
        payload: {
          'sense_id': 's0',
          'evidence_ids': [day1.eventId],
          'required_kinds': ['recall'],
        },
      ),
      evidence(
        'review7',
        day7.utc,
        day7.learningDay,
        type: 'review_completed',
        payload: {
          'sense_id': 's0',
          'evidence_ids': [day7.eventId],
          'required_kinds': ['meaning'],
        },
      ),
    ];
    repo.mergeRemoteEvents(reviews.map((e) => e.toJson()).toList(), 7);
    expect(LearningEngine.eligibleNextSense(repo.progress('s0')), isTrue);
    final recovery = evidence(
      'same-day-recovery',
      day1.utc,
      day1.learningDay,
      type: 'review_completed',
      payload: {
        'sense_id': 's0',
        'evidence_ids': [day1.eventId],
        'required_kinds': ['recall'],
        'recovered': true,
      },
    );
    repo.mergeRemoteEvents([recovery.toJson()], 8);
    expect(
      LearningEngine.eligibleNextSense(repo.progress('s0')),
      isFalse,
      reason:
          'A day requiring recovery is not an independent qualified-review day',
    );
  });

  test('A03/U06: two qualified devices on the same learning day advance one review interval', () {
    final first = initialEvidence();
    final answer = evidence(
      'review-answer',
      now.add(const Duration(days: 1)),
      '2026-10-13',
      payload: {
        'sense_id': 's0',
        'word_id': 'w0',
        'kind': 'recall',
        'outcome': 'independent',
      },
    );
    final reviews = [
      for (final id in ['phone-review', 'work-review'])
        evidence(
          id,
          answer.utc,
          answer.learningDay,
          type: 'review_completed',
          payload: {
            'sense_id': 's0',
            'evidence_ids': [answer.eventId],
            'required_kinds': ['recall'],
          },
        ),
    ];
    repo.mergeRemoteEvents(
      [...first, answer, ...reviews].map((e) => e.toJson()).toList(),
      6,
    );
    expect(repo.progress('s0').reviewLevel, 1);
    expect(repo.progress('s0').dueAt, answer.utc.add(const Duration(days: 3)));
  });

  test('E02/T08: content revisions and evidence corrections share the statistics/progress outcome', () {
    final a = evidence(
      'affected',
      now,
      repo.learningDay,
      payload: {
        'sense_id': 's0',
        'word_id': 'w0',
        'kind': 'recall',
        'outcome': 'independent',
      },
    );
    final b = evidence(
      'unaffected',
      now,
      repo.learningDay,
      payload: {
        'sense_id': 's1',
        'word_id': 'w1',
        'kind': 'recall',
        'outcome': 'independent',
      },
    );
    final revision = evidence(
      'revision',
      now.add(const Duration(seconds: 1)),
      repo.learningDay,
      type: 'content_revision',
      payload: {
        'affected_event_ids': [a.eventId],
      },
    );
    repo.mergeRemoteEvents([a, b, revision].map((e) => e.toJson()).toList(), 3);
    expect(
      repo.stats().dimensions[QuizKind.recall]![AnswerOutcome.independent],
      1,
    );
    expect(
      repo.stats().dimensions[QuizKind.recall]![AnswerOutcome.disputed],
      1,
    );
    expect(repo.progress('s0').passedKinds, isEmpty);
    expect(repo.progress('s1').passedKinds, contains(QuizKind.recall));
    final correction = evidence(
      'correction',
      now.add(const Duration(seconds: 2)),
      repo.learningDay,
      type: 'evidence_correction',
      payload: {
        'event_ids': [a.eventId],
        'outcome': 'independent',
      },
    );
    repo.mergeRemoteEvents([correction.toJson()], 4);
    expect(
      repo.stats().dimensions[QuizKind.recall]![AnswerOutcome.independent],
      2,
    );
    expect(
      repo.stats().dimensions[QuizKind.recall]![AnswerOutcome.disputed],
      0,
    );
    expect(repo.progress('s0').passedKinds, contains(QuizKind.recall));
  });

  // Each independent delivery order keeps its own normal timeout and fixture.
  // The old aggregate put six native database startups under one test clock.
  const settingOrders = [
    [0, 1, 2],
    [0, 2, 1],
    [1, 0, 2],
    [1, 2, 0],
    [2, 0, 1],
    [2, 1, 0],
  ];
  for (final order in settingOrders) {
    test(
      'U02: shared settings preserve device sequence for causal order ${order.join(',')}',
      () async {
        LearningEvent setting(
          String id,
          String device,
          int sequence,
          int value,
        ) => LearningEvent(
          eventId: id,
          deviceId: device,
          deviceSeq: sequence,
          generationId: repo.generationId,
          type: 'settings_changed',
          learningDay: repo.learningDay,
          utc: now,
          payload: {'key': 'new_limit', 'value': value},
        );
        final events = [
          setting('setting-z', 'work', 1, 20),
          setting('setting-a', 'work', 2, 90),
          setting('setting-m', 'other-work', 1, 60),
        ];
        final other = await AppRepository.init(
          '${temp.path}/setting-data',
          '${temp.path}/setting-content',
          clock: () => now,
        );
        try {
          for (var cursor = 0; cursor < events.length; cursor++) {
            other.mergeRemoteEvents([
              events[order[cursor]].toJson(),
            ], cursor + 1);
          }
          expect(other.sharedSettings['new_limit'], 90);
          expect(
            other.allEvents().map((event) => event.encode()).toSet(),
            events.map((event) => event.encode()).toSet(),
          );
        } finally {
          other.close();
        }
      },
    );
  }
  test(
    'U02: local shared settings with a tied clock survive reopening',
    () async {
      // The same rule applies to local successive writes with a tied clock.
      repo.setSetting('new_limit', 20, shared: true);
      repo.setSetting('new_limit', 90, shared: true);
      expect(repo.sharedSettings['new_limit'], 90);
      repo.close();
      repo = await AppRepository.init(
        '${temp.path}/data',
        '${temp.path}/content',
        clock: () => now,
      );
      expect(repo.sharedSettings['new_limit'], 90);
    },
  );

  test(
    'U02: shared-setting UTC/id winner is independent of download ordering',
    () async {
      final older = evidence(
        'setting-a',
        now,
        repo.learningDay,
        type: 'settings_changed',
        payload: {'key': 'new_limit', 'value': 20},
      );
      final winner = evidence(
        'setting-z',
        now,
        repo.learningDay,
        type: 'settings_changed',
        payload: {'key': 'new_limit', 'value': 90},
      );
      final other = await AppRepository.init(
        '${temp.path}/other-data',
        '${temp.path}/other-content',
        clock: () => now,
      );
      try {
        repo.mergeRemoteEvents([winner.toJson(), older.toJson()], 2);
        other.mergeRemoteEvents([older.toJson(), winner.toJson()], 2);
        expect(repo.sharedSettings['new_limit'], 90);
        expect(other.sharedSettings['new_limit'], 90);
      } finally {
        other.close();
      }
    },
  );

  test('T02/I01: lookup contamination persists across session/restart until three other-sense answers', () async {
    repo.registerLookup('w0');
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      clock: () => now,
    );
    final contaminated = blindFixtureStartingWith(repo, 's0');
    final firstQuestion = contaminated.currentQuestion!;
    expect(
      repo
          .submit(contaminated, contaminated.currentQuestion!.question.answer)
          .outcome,
      AnswerOutcome.hinted,
    );
    for (var i = 1; i <= 3; i++) {
      expect(contaminated.currentQuestion!.senseId, isNot('s0'));
      repo.submit(contaminated, contaminated.currentQuestion!.question.answer);
    }
    final next = LearningEngine.chooseQuestion(
      repo.sense('s0')!,
      QuizKind.recall,
      repo.progress('s0'),
      repo.learningDay,
    )!;
    contaminated.questions.insert(
      contaminated.index,
      SessionQuestion(
        senseId: 's0',
        wordId: firstQuestion.wordId,
        question: next,
        retry: true,
      ),
    );
    expect(
      repo.submit(contaminated, next.answer).outcome,
      AnswerOutcome.independent,
    );
  });

  test('U06/T03/I01: late exposure uses the original answer prefix and preserves raw evidence', () async {
    final early = await AppRepository.init(
      '${temp.path}/early-data',
      '${temp.path}/early-content',
      deviceId: 'early-phone',
      clock: () => now,
    );
    final spaced = await AppRepository.init(
      '${temp.path}/spaced-data',
      '${temp.path}/spaced-content',
      deviceId: 'spaced-phone',
      clock: () => now,
    );
    try {
      await early.loadContent(List.generate(6, makeWord));
      await spaced.loadContent(List.generate(6, makeWord));
      LearningEvent lookup(String id, DateTime utc, {String? generation}) =>
          LearningEvent(
            eventId: id,
            deviceId: 'offline-work',
            deviceSeq: 1,
            generationId: generation ?? repo.generationId,
            type: 'lookup_revealed',
            learningDay: repo.learningDay,
            utc: utc,
            payload: {'word_id': 'w0'},
          );
      final exposure = lookup(
        'earlier-lookup',
        now.subtract(const Duration(seconds: 1)),
      );
      final lateSession = blindFixtureStartingWith(repo, 's0');
      final late = repo.submit(
        lateSession,
        lateSession.currentQuestion!.question.answer,
      );
      final raw = repo
          .allEvents()
          .firstWhere((event) => event.eventId == late.eventId)
          .encode();
      repo.mergeRemoteEvents([
        lookup(
          'old-restore-lookup',
          exposure.utc,
          generation: 'old-restore',
        ).toJson(),
      ], 1);
      expect(repo.progress('s0').passedKinds, contains(QuizKind.recall));
      // Three answers AFTER the original answer cannot clear an earlier exposure.
      for (var index = 0; index < 3; index++) {
        expect(lateSession.currentQuestion!.senseId, isNot('s0'));
        repo.submit(lateSession, lateSession.currentQuestion!.question.answer);
      }
      repo.mergeRemoteEvents([exposure.toJson()], 2);
      final active = repo
          .allEvents()
          .where((event) => event.generationId == repo.generationId)
          .toList();
      final outcomes = LearningEngine.effectiveOutcomes(active);
      expect(late.outcome, AnswerOutcome.independent);
      expect(outcomes[late.eventId], AnswerOutcome.hinted);
      expect(
        LearningEngine.effectiveOutcomes(active.reversed.toList()),
        outcomes,
      );
      expect(repo.progress('s0').passedKinds, isEmpty);
      expect(
        repo
            .allEvents()
            .firstWhere((event) => event.eventId == late.eventId)
            .encode(),
        raw,
      );
      final earlySession = blindFixtureStartingWith(early, 's0');
      early.mergeRemoteEvents([exposure.toJson()], 1);
      final first = early.submit(
        earlySession,
        earlySession.currentQuestion!.question.answer,
      );
      expect(first.outcome, AnswerOutcome.hinted);
      expect(early.progress('s0').passedKinds, repo.progress('s0').passedKinds);
      expect(early.progress('s0').unresolvedFailureIds, isEmpty);

      // With three real other-sense answers BEFORE the answer, recall is valid.
      final spacedSession = blindFixtureStartingWith(spaced, 's0');
      final target = spacedSession.questions.removeAt(0);
      spacedSession.questions.insert(3, target);
      spaced.saveSession(spacedSession, sync: true);
      spaced.mergeRemoteEvents([exposure.toJson()], 1);
      for (var index = 0; index < 3; index++) {
        expect(spacedSession.currentQuestion!.senseId, isNot('s0'));
        spaced.submit(
          spacedSession,
          spacedSession.currentQuestion!.question.answer,
        );
      }
      expect(spacedSession.currentQuestion!.senseId, 's0');
      final spacedAnswer = spaced.submit(
        spacedSession,
        spacedSession.currentQuestion!.question.answer,
      );
      expect(spacedAnswer.outcome, AnswerOutcome.independent);
      spaced.mergeRemoteEvents([
        lookup('future-lookup', now.add(const Duration(seconds: 1))).toJson(),
      ], 2);
      expect(spaced.progress('s0').passedKinds, contains(QuizKind.recall));

      // Equal UTC instants still preserve a device's before/after sequence.
      LearningEvent tied(
        String id,
        int sequence,
        String type,
        Map<String, dynamic> payload,
      ) => LearningEvent(
        eventId: id,
        deviceId: 'tied-device',
        deviceSeq: sequence,
        generationId: repo.generationId,
        type: type,
        learningDay: repo.learningDay,
        utc: now,
        payload: payload,
      );
      final tiedAnswer = tied('a-answer', 2, 'answer', {
        'word_id': 'w0',
        'sense_id': 's0',
        'kind': 'recall',
        'outcome': 'independent',
        'feedback_revealed': false,
      });
      for (final type in [
        'lookup_revealed',
        'hint_revealed',
        'feedback_revealed',
      ]) {
        final before = tied('z-before', 1, type, {'word_id': 'w0'});
        expect(
          LearningEngine.effectiveOutcomes([
            tiedAnswer,
            before,
          ])[tiedAnswer.eventId],
          AnswerOutcome.hinted,
        );
      }
      final after = tied('a-after', 3, 'feedback_revealed', {'word_id': 'w0'});
      expect(
        LearningEngine.effectiveOutcomes([
          after,
          tiedAnswer,
        ])[tiedAnswer.eventId],
        AnswerOutcome.independent,
      );
      final wrong = tied('a-wrong', 2, 'answer', {
        ...tiedAnswer.payload,
        'raw_answer': 'wrong',
        'outcome': 'incorrect',
      });
      final hint = tied('z-hint', 1, 'hint_revealed', {'word_id': 'w0'});
      expect(
        LearningEngine.effectiveOutcomes([wrong, hint])[wrong.eventId],
        AnswerOutcome.hinted,
      );
      expect(
        LearningEngine.project(repo.words, [
          wrong,
          hint,
        ], repo.generationId)['s0']!.unresolvedFailureIds,
        contains(wrong.eventId),
      );
      final correction = evidence(
        'late-correction',
        now.add(const Duration(seconds: 2)),
        repo.learningDay,
        type: 'evidence_correction',
        payload: {
          'event_ids': [late.eventId],
          'outcome': 'independent',
        },
      );
      expect(
        LearningEngine.effectiveOutcomes([...active, correction])[late.eventId],
        AnswerOutcome.hinted,
      );
      final dispute = evidence(
        'late-dispute',
        now.add(const Duration(seconds: 3)),
        repo.learningDay,
        type: 'dispute',
        payload: {
          'event_ids': [late.eventId],
        },
      );
      expect(
        LearningEngine.effectiveOutcomes([
          ...active,
          correction,
          dispute,
        ])[late.eventId],
        AnswerOutcome.disputed,
      );
    } finally {
      early.close();
      spaced.close();
    }
  });

  test('T03: immediate first meaning and listening after revealed feedback are hinted', () async {
    const context = 'Please light the candle with a match before dinner.';
    const meaning = '点燃；使开始燃烧';
    await repo.loadContent([
      WordEntry(
        id: 'w0',
        lemma: 'light',
        senses: [
          SenseEntry(
            id: 's0',
            pos: 'verb',
            definitionZh: meaning,
            questions: [
              for (final kind in QuizKind.values)
                QuizQuestion(
                  id: 'light-${kind.name}-1',
                  kind: kind,
                  prompt: context,
                  context: context,
                  answer: kind == QuizKind.meaning ? meaning : 'light',
                  meaningAnswer: kind == QuizKind.listening ? meaning : null,
                  meaningChoices: kind == QuizKind.listening
                      ? [meaning, '照亮', '轻的']
                      : const [],
                  feedback: '$context\n晚饭前，请用火柴点燃蜡烛。\n目标词：light · $meaning',
                ),
            ],
          ),
        ],
      ),
      for (var i = 1; i < 6; i++) makeWord(i),
    ], contentVersion: 't03-feedback');
    repo.registerLookup('w0');
    final session = repo.createSession(senseId: 's0')!;
    while (session.stage == SessionStage.teaching) {
      repo.advanceTeaching(session);
    }
    expect(session.currentQuestion!.question.kind, QuizKind.recall);
    final first = repo.submit(session, 'light');
    expect(first.outcome, AnswerOutcome.hinted);
    final firstJson = repo.db.select(
      'SELECT json FROM events WHERE event_id=?',
      [first.eventId],
    ).single['json'];
    for (final kind in [QuizKind.meaning, QuizKind.listening]) {
      repo.advanceFeedback(session);
      expect(session.currentQuestion!.question.kind, kind);
      prepareListeningFixture(
        repo,
        session,
        kind == QuizKind.meaning ? meaning : 'light',
      );
      final result = repo.submit(
        session,
        kind == QuizKind.meaning ? meaning : 'light',
        meaningAnswer: kind == QuizKind.listening ? meaning : null,
      );
      expect(result.outcome, AnswerOutcome.hinted);
      expect(
        repo
            .allEvents()
            .singleWhere((event) => event.eventId == result.eventId)
            .payload['answer_contaminated'],
        isTrue,
      );
    }
    repo.advanceFeedback(session);
    expect(session.stage, SessionStage.result);
    expect(repo.progress('s0').passedKinds, isEmpty);
    expect(repo.stats().completedTasks, 1);
    expect(
      repo
          .todayTasks()
          .singleWhere((task) => task.senseId == 's0')
          .practiceOnly,
      isTrue,
    );
    expect(
      repo.db.select('SELECT json FROM events WHERE event_id=?', [
        first.eventId,
      ]).single['json'],
      firstJson,
    );
  });

  test('T03: a five-sense group keeps independent dimensions after four other-sense answers', () {
    repo.setSetting('new_limit', 5, shared: true);
    final session = repo.createSession(directTest: true)!;
    expect(session.senseIds, hasLength(5));
    while (session.stage != SessionStage.result) {
      expect(session.stage, SessionStage.quiz);
      final question = session.currentQuestion!.question;
      prepareListeningFixture(repo, session, question.answer);
      expect(
        repo.submit(session, question.answer).outcome,
        AnswerOutcome.independent,
      );
      repo.advanceFeedback(session);
    }
    expect(session.attempts, hasLength(15));
    for (final senseId in session.senseIds) {
      expect(repo.progress(senseId).passedKinds, QuizKind.values.toSet());
    }
    expect(repo.stats().completedTasks, 5);
  });

  test('T03/A07: startup repairs proven legacy feedback evidence once and preserves the pre-repair state', () async {
    repo.ensureTodayPlan(newLimit: 6);
    final originals = [
      for (final kind in QuizKind.values)
        LearningEvent(
          eventId: 'legacy-feedback-${kind.name}',
          deviceId: 'legacy-origin',
          deviceSeq: kind.index + 1,
          generationId: repo.generationId,
          type: 'answer',
          learningDay: repo.learningDay,
          utc: now.subtract(Duration(seconds: 3 - kind.index)),
          payload: {
            'word_id': 'w0',
            'sense_id': 's0',
            'kind': kind.name,
            'question_id': 'q-0-${kind.name}-0',
            'raw_answer': kind == QuizKind.meaning ? '词义0' : 'word0',
            'outcome': 'independent',
            'scoring_version': 1,
          },
        ),
    ];
    repo.mergeRemoteEvents(
      originals.map((event) => event.toJson()).toList(),
      3,
    );
    final originalJson = {
      for (final event in originals)
        event.eventId: repo.db.select(
          'SELECT json FROM events WHERE event_id=?',
          [event.eventId],
        ).single['json'],
    };
    expect(repo.stats().todayAnswers, 3);
    // Projection now recognizes the exposure immediately; startup still writes
    // the existing immutable repair and its snapshot without changing answers.
    expect(repo.stats().completedTasks, 0);
    expect(repo.stats().verifiedWords, 0);
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      clock: () => now,
    );
    final corrections = repo
        .allEvents()
        .where(
          (event) =>
              event.type == 'evidence_correction' &&
              event.payload['repair_id'] == 't03-feedback-spacing-v2',
        )
        .toList();
    expect(corrections, hasLength(1));
    expect(
      corrections.single.payload['event_ids'],
      unorderedEquals([originals[1].eventId, originals[2].eventId]),
    );
    expect(corrections.single.payload['outcome'], 'hinted');
    expect(repo.stats().todayAnswers, 3);
    expect(repo.stats().completedTasks, 0);
    expect(repo.stats().verifiedWords, 0);
    expect(
      repo.todayTasks().singleWhere((task) => task.senseId == 's0').completed,
      isFalse,
    );
    expect(repo.progress('s0').passedKinds, {QuizKind.recall});
    final point = repo.restorePoints().single;
    expect(point.reason, 'important');
    expect(corrections.single.payload['pre_repair_point_id'], point.id);
    final snapshot = LocalRestoreSnapshot.expand(
      repo.db,
      jsonMap(
        jsonDecode(
          repo.db.select('SELECT snapshot FROM restore_points WHERE id=?', [
                point.id,
              ]).single['snapshot']
              as String,
        ),
      ),
    );
    expect(
      (snapshot['events'] as List).where(
        (event) => jsonMap(event)['type'] == 'evidence_correction',
      ),
      isEmpty,
    );
    expect(
      (snapshot['tasks'] as List)
          .map(jsonMap)
          .singleWhere((task) => task['sense_id'] == 's0')['completed'],
      isFalse,
    );
    final next = repo.createSession(senseId: 's0')!;
    expect(next.requiredKindsBySense['s0'], [
      QuizKind.meaning,
      QuizKind.listening,
    ]);
    for (final entry in originalJson.entries) {
      expect(
        repo.db.select('SELECT json FROM events WHERE event_id=?', [
          entry.key,
        ]).single['json'],
        entry.value,
      );
    }
    final afterRepairCount = repo.allEvents().length;
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      clock: () => now,
    );
    expect(repo.allEvents(), hasLength(afterRepairCount));
    expect(repo.restorePoints(), hasLength(1));
    expect(repo.stats().todayAnswers, 3);
    expect(repo.progress('s0').passedKinds, {QuizKind.recall});
  });

  test('D03/U02: lowering the plan cancels only unstarted tasks and cancellation survives reversed delivery', () async {
    repo.ensureTodayPlan(newLimit: 6);
    repo.createSession(senseId: 's0');
    repo.ensureTodayPlan(newLimit: 1);
    expect(repo.todayTasks().length, 1);
    expect(repo.todayTasks().single.senseId, 's0');
    expect(repo.todayTasks().single.started, isTrue);
    final other = await AppRepository.init(
      '${temp.path}/quota-other',
      '${temp.path}/quota-content',
      clock: () => now,
    );
    try {
      await other.loadContent(List.generate(6, makeWord));
      other.mergeRemoteEvents(
        repo.allEvents().reversed.map((e) => e.toJson()).toList(),
        50,
      );
      expect(other.todayTasks().length, 1);
      expect(other.todayTasks().single.started, isTrue);
    } finally {
      other.close();
    }
  });

  test('D08/I02: explicit empty review returns null; pending direct test counts known until failure', () {
    expect(repo.createSession(mode: 'review'), isNull);
    expect(repo.createSession(mode: 'review', extra: true), isNull);
    final session = blindFixtureStartingWith(repo, 's0');
    expect(
      repo.todayTasks().singleWhere((t) => t.senseId == 's0').kind,
      'known',
    );
    repo.submit(session, 'wrong');
    expect(
      repo.todayTasks().singleWhere((t) => t.senseId == 's0').kind,
      'remedial',
    );
  });

  test('A08: sequence spans exclude captured holes and restore keeps its original CAS base revision', () async {
    final a = evidence(
      'captured-a',
      now,
      repo.learningDay,
      payload: {
        'sense_id': 's0',
        'word_id': 'w0',
        'kind': 'recall',
        'outcome': 'independent',
      },
    );
    final c = LearningEvent(
      eventId: 'captured-c',
      deviceId: 'work',
      deviceSeq: 3,
      generationId: repo.generationId,
      type: 'answer',
      learningDay: repo.learningDay,
      utc: now,
      payload: {
        'sense_id': 's0',
        'word_id': 'w0',
        'kind': 'meaning',
        'outcome': 'independent',
        'feedback_revealed': false,
      },
    );
    repo.mergeRemoteEvents(
      [a.toJson(), c.toJson()],
      3,
      workspace: {'generation_id': repo.generationId, 'revision': 4},
    );
    final point = repo.createRestorePoint();
    expect((point.manifest['event_ranges'] as List).length, 2);
    final b = LearningEvent(
      eventId: 'late-hole',
      deviceId: 'work',
      deviceSeq: 2,
      generationId: repo.generationId,
      type: 'answer',
      learningDay: repo.learningDay,
      utc: now,
      payload: {
        'sense_id': 's1',
        'word_id': 'w1',
        'kind': 'recall',
        'outcome': 'incorrect',
      },
    );
    repo.mergeRemoteEvents([b.toJson()], 4);
    for (final word in repo.words) {
      for (final path in {
        word.audioUs,
        word.audioUk,
        for (final sense in word.senses)
          for (final question in sense.questions) question.audio,
      }) {
        final file = File('${repo.contentDir}/$path');
        await file.parent.create(recursive: true);
        await file.writeAsBytes([1]);
      }
    }
    repo.restoreCloudManifest(point.manifest, confirmed: true);
    expect(repo.progress('s1').weak, isFalse);
    expect(repo.archivedEvents().any((e) => e.eventId == 'late-hole'), isTrue);
    expect(repo.generationBaseRevision, 4);
    repo.mergeRemoteEvents(
      [],
      5,
      workspace: {'generation_id': 'other-branch', 'revision': 9},
    );
    expect(repo.workspaceRevision, 9);
    expect(repo.generationBaseRevision, 4);
  });

  test('A08: a v2 cloud point with an unfinished v1 session requires both content and old audio before restoration', () async {
    List<WordEntry> versionedWords(String version) => [
      for (final word in List.generate(6, makeWord))
        WordEntry.fromJson({
          ...word.toJson(),
          'audio_us': 'versions/$version/${word.audioUs}',
          'audio_uk': 'versions/$version/${word.audioUk}',
          'senses': [
            for (final sense in word.senses)
              {
                ...sense.toJson(),
                'questions': [
                  for (final q in sense.questions)
                    {...q.toJson(), 'audio': 'versions/$version/${q.audio}'},
                ],
              },
          ],
        }),
    ];
    Future<void> installMedia(
      AppRepository target,
      List<WordEntry> words,
    ) async {
      for (final word in words) {
        for (final path in {
          word.audioUs,
          word.audioUk,
          for (final sense in word.senses)
            for (final q in sense.questions) q.audio,
        }) {
          final file = File('${target.contentDir}/$path');
          await file.parent.create(recursive: true);
          await file.writeAsBytes([1]);
        }
      }
    }

    final v1 = versionedWords('1-old');
    final v2 = versionedWords('2-new');
    await repo.loadContent(v1, contentVersion: '1-old');
    final session = repo.createSession(senseId: 's0', directTest: true)!;
    await repo.loadContent(v2, contentVersion: '2-new');
    final point = repo.createRestorePoint();
    expect(point.manifest['content_versions'], ['1-old', '2-new']);
    expect(repo.loadSession()!.id, session.id);
    final other = await AppRepository.init(
      '${temp.path}/cloud-data',
      '${temp.path}/cloud-content',
      deviceId: 'cloud-device',
      clock: () => now,
    );
    try {
      await other.loadContent(v2, contentVersion: '2-new');
      await installMedia(other, v2);
      other.mergeRemoteEvents(
        repo.allEvents().map((e) => e.toJson()).toList(),
        1,
      );
      final generationBeforeMissingVersion = other.generationId;
      final pointsBeforeMissingVersion = other.restorePoints().length;
      expect(
        () => other.restoreCloudManifest(point.manifest, confirmed: true),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('1-old'),
          ),
        ),
      );
      expect(other.generationId, generationBeforeMissingVersion);
      expect(other.restorePoints().length, pointsBeforeMissingVersion);
      await other.loadContent(v1, contentVersion: '1-old');
      await other.loadContent(v2, contentVersion: '2-new');
      final generationBeforeMissingAudio = other.generationId;
      final pointsBeforeMissingAudio = other.restorePoints().length;
      expect(
        () => other.restoreCloudManifest(point.manifest, confirmed: true),
        throwsA(
          isA<StateError>().having((e) => e.message, 'message', contains('音频')),
        ),
      );
      expect(other.generationId, generationBeforeMissingAudio);
      expect(other.restorePoints().length, pointsBeforeMissingAudio);
      await installMedia(other, v1);
      other.restoreCloudManifest(point.manifest, confirmed: true);
      expect(other.contentVersion, '2-new');
      expect(
        other.loadSession()!.questions.first.question.audio,
        startsWith('versions/1-old/'),
      );
      expect(
        File(
          '${other.contentDir}/${other.loadSession()!.questions.first.question.audio}',
        ).existsSync(),
        isTrue,
      );
      expect(other.deviceId, 'cloud-device');
    } finally {
      other.close();
    }
  });

  test('A03/T01: an exhausted required dimension cannot complete a task or qualified review', () {
    var seq = 0;
    final priorDay = LearningEngine.dayAfter(repo.learningDay, -1);
    final history = [
      for (var i = 0; i < 2; i++)
        for (final kind in QuizKind.values)
          LearningEvent(
            eventId: 'initial-$i-${kind.name}',
            deviceId: 'work',
            deviceSeq: ++seq,
            generationId: repo.generationId,
            type: 'answer',
            learningDay: priorDay,
            utc: now.subtract(const Duration(days: 1)),
            payload: {
              'sense_id': 's$i',
              'word_id': 'w$i',
              'kind': kind.name,
              'question_id': 'q-$i-${kind.name}-0',
              'outcome': 'independent',
              'feedback_revealed': false,
            },
          ),
      for (var variant = 0; variant < 3; variant++)
        LearningEvent(
          eventId: 'exhausted-$variant',
          deviceId: 'work',
          deviceSeq: ++seq,
          generationId: repo.generationId,
          type: 'answer',
          learningDay: repo.learningDay,
          utc: now,
          payload: {
            'sense_id': 's0',
            'word_id': 'w0',
            'kind': 'recall',
            'question_id': 'q-0-recall-$variant',
            'outcome': 'hinted',
          },
        ),
    ];
    repo.mergeRemoteEvents(history.map((e) => e.toJson()).toList(), seq);
    final session = repo.createSession(mode: 'review')!;
    expect(session.requiredKindsBySense['s0'], [QuizKind.recall]);
    expect(session.suspended, contains('s0|recall'));
    expect(session.currentQuestion!.senseId, 's1');
    final resumed = repo.sessionById(session.id)!;
    expect(resumed.requiredKindsBySense['s0'], [QuizKind.recall]);
    repo.submit(resumed, resumed.currentQuestion!.question.answer);
    repo.advanceFeedback(resumed);
    expect(resumed.stage, SessionStage.result);
    expect(
      repo.todayTasks().singleWhere((t) => t.senseId == 's0').completed,
      isTrue,
    );
    expect(
      repo.todayTasks().singleWhere((t) => t.senseId == 's0').practiceOnly,
      isTrue,
    );
    expect(
      repo.todayTasks().singleWhere((t) => t.senseId == 's1').completed,
      isTrue,
    );
    expect(
      repo.allEvents().any(
        (e) => e.type == 'review_completed' && e.payload['sense_id'] == 's0',
      ),
      isFalse,
    );
  });

  test('A03/A05/A06: closing last feedback after day boundary uses the actual review answer day', () async {
    var testNow = DateTime.utc(2026, 10, 12, 19, 59); // 03:59 Singapore.
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      clock: () => testNow,
    );
    final answerDay = repo.learningDay;
    final firstDay = LearningEngine.dayAfter(answerDay, -7);
    repo.mergeRemoteEvents([
      for (var i = 0; i < 6; i++)
        for (final kind in QuizKind.values)
          LearningEvent(
            eventId: 'feedback-boundary-initial-$i-${kind.name}',
            deviceId: 'boundary-peer',
            deviceSeq: i * 3 + kind.index + 1,
            generationId: repo.generationId,
            type: 'answer',
            utc: testNow.subtract(const Duration(days: 7)),
            learningDay: firstDay,
            payload: {
              'sense_id': 's$i',
              'word_id': 'w$i',
              'kind': kind.name,
              'question_id': 'q-$i-${kind.name}-0',
              'outcome': 'independent',
              'feedback_revealed': false,
            },
          ).toJson(),
    ], 1);
    final session = repo.createSession(mode: 'review')!;
    while (session.stage == SessionStage.quiz) {
      final q = session.currentQuestion!.question;
      prepareListeningFixture(repo, session, q.answer);
      expect(repo.submit(session, q.answer).outcome, AnswerOutcome.independent);
      if (session.index == session.questions.length - 1) break;
      repo.advanceFeedback(session);
    }
    final originalAnswers = {
      for (final e in repo.allEvents().where((e) => e.type == 'answer'))
        e.eventId: e.encode(),
    };
    testNow = testNow.add(const Duration(minutes: 2));
    expect(repo.learningDay, LearningEngine.dayAfter(answerDay, 1));
    repo.advanceFeedback(session);
    expect(session.stage, SessionStage.result);
    final completed = repo
        .allEvents()
        .where((e) => e.type == 'review_completed')
        .toList();
    // Another device closed the same captured result before the boundary.
    // Those saves are one actual review day, never two new retrievals.
    repo.mergeRemoteEvents([
      for (var i = 0; i < completed.length; i++)
        LearningEvent(
          eventId: 'feedback-boundary-peer-$i',
          deviceId: 'boundary-peer',
          deviceSeq: 100 + i,
          generationId: repo.generationId,
          type: 'review_completed',
          utc: testNow.subtract(const Duration(minutes: 2)),
          learningDay: answerDay,
          payload: completed[i].payload,
        ).toJson(),
    ], 2);
    for (final senseId in session.senseIds) {
      final progress = repo.progress(senseId);
      expect(progress.reviewLevel, 1);
      expect(progress.validReviews, hasLength(2));
      expect(progress.validReviews.map(progress.reviewDay).toSet(), {
        answerDay,
      });
      expect(
        progress.validReviews.every(
          (r) => progress.reviewTime(r).isBefore(testNow),
        ),
        isTrue,
      );
      expect(progress.dueLearningDay, LearningEngine.dayAfter(answerDay, 3));
      expect(LearningEngine.eligibleNextSense(progress), isFalse);
    }
    final currentTask = repo.prioritizeSense(session.senseIds.first);
    expect(
      repo
          .todayTasks()
          .singleWhere((task) => task.id == currentTask.id)
          .completed,
      isFalse,
    );
    expect({
      for (final e in repo.allEvents().where((e) => e.type == 'answer'))
        e.eventId: e.encode(),
    }, originalAnswers);
  });

  test('A03/A06: evening completion is due at the next shared learning-day boundary', () async {
    var testNow = DateTime.utc(2026, 10, 12, 15); // 23:00, Asia/Singapore.
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      clock: () => testNow,
    );
    final completedDay = repo.learningDay;
    repo.mergeRemoteEvents([
      for (final kind in QuizKind.values)
        LearningEvent(
          eventId: 'evening-${kind.name}',
          deviceId: 'work',
          deviceSeq: kind.index + 1,
          generationId: repo.generationId,
          type: 'answer',
          learningDay: completedDay,
          utc: testNow,
          payload: {
            'sense_id': 's0',
            'word_id': 'w0',
            'kind': kind.name,
            'outcome': 'independent',
            'feedback_revealed': false,
          },
        ).toJson(),
    ], 3);
    expect(repo.progress('s0').dueLearningDay, '2026-10-13');
    testNow = DateTime.utc(2026, 10, 12, 20); // 04:00, five real hours later.
    expect(repo.learningDay, '2026-10-13');
    expect(
      repo.progress('s0').due(testNow, learningDay: repo.learningDay),
      isTrue,
    );
    expect(
      repo.ensureTodayPlan().singleWhere((t) => t.senseId == 's0').kind,
      'review',
    );
    expect(
      () => repo.setSetting('learning_timezone', 'Asia/Invalid', shared: true),
      throwsArgumentError,
    );
    for (final hour in [-1, 24, 3.5]) {
      expect(
        () => repo.setSetting('day_start_hour', hour, shared: true),
        throwsArgumentError,
      );
    }
    repo.setSetting('learning_timezone', 'Asia/Singapore', shared: true);
    repo.setSetting('day_start_hour', 4, shared: true);
  });

  test('A08/U05: full backup restores older content and point snapshots on a fresh device', () async {
    final oldPoint = repo.createRestorePoint(reason: 'manual');
    final newer = List.generate(6, makeWord);
    final changed = newer.first.toJson();
    changed['lemma'] = 'updated-word0';
    newer[0] = WordEntry.fromJson(changed);
    await repo.loadContent(newer, contentVersion: '2');
    await installFixtureMedia(repo);
    final backup = await repo.exportBackup();
    final other = await AppRepository.init(
      '${temp.path}/fresh-data',
      '${temp.path}/fresh-content',
      deviceId: 'fresh-device',
      clock: () => now,
    );
    try {
      await other.restoreBackup(backup, confirmed: true);
      expect(other.deviceId, 'fresh-device');
      expect(other.word('w0')!.lemma, 'updated-word0');
      expect(
        other.db
            .select('SELECT version FROM content_versions')
            .map((row) => row['version']),
        containsAll(['1', '2']),
      );
      expect(other.restorePoints().any((p) => p.id == oldPoint.id), isTrue);
      other.restorePoint(oldPoint.id, confirmed: true);
      expect(other.contentVersion, '1');
      expect(other.word('w0')!.lemma, 'word0');
      expect(other.deviceId, 'fresh-device');
      expect(
        other.pendingEvents().every((e) => e['device_id'] == 'fresh-device'),
        isTrue,
      );
    } finally {
      other.close();
    }
  });

  test('T06/T12: exact spelling, permitted variants, hint, alternative, dispute remain distinct', () {
    final q = QuizQuestion(
      id: 'q',
      kind: QuizKind.recall,
      prompt: '',
      answer: 'organise',
      accepted: ['organize'],
      alternatives: ['arrange'],
    );
    expect(LearningEngine.evaluate(q, ' ORGANIZE '), AnswerOutcome.independent);
    expect(LearningEngine.evaluate(q, 'organzie'), AnswerOutcome.incorrect);
    final accented = QuizQuestion(
      id: 'accented',
      kind: QuizKind.recall,
      prompt: '',
      answer: 'café',
    );
    expect(
      LearningEngine.evaluate(accented, 'cafe\u0301'),
      AnswerOutcome.independent,
    );
    expect(LearningEngine.evaluate(accented, 'cafe'), AnswerOutcome.incorrect);
    expect(LearningEngine.evaluate(q, 'arrange'), AnswerOutcome.alternative);
    expect(
      LearningEngine.evaluate(q, 'organise', hinted: true),
      AnswerOutcome.hinted,
    );
    expect(
      LearningEngine.evaluate(q, 'wrong', disputed: true),
      AnswerOutcome.disputed,
    );
  });

  test('M03/D08: failed direct test becomes remedial without adding a task; session survives reopen', () async {
    final session = repo.createSession(senseId: 's0', directTest: true)!;
    session.meaningDraft = '释义草稿';
    repo.saveSession(session);
    final taskCount = repo.todayTasks().length;
    repo.submit(session, 'wrong');
    expect(repo.todayTasks().length, taskCount);
    expect(
      repo.todayTasks().singleWhere((t) => t.senseId == 's0').kind,
      'remedial',
    );
    final sessionId = session.id;
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      clock: () => now,
    );
    expect(repo.loadSession()!.id, sessionId);
    expect(repo.loadSession()!.stage, SessionStage.feedback);
    expect(repo.loadSession()!.meaningDraft, '释义草稿');
    expect(repo.stats().todayAnswers, 1);
  });

  test(
    'D08: a group continued after the day boundary keeps its original task day',
    () async {
      var testNow = now;
      repo.close();
      repo = await AppRepository.init(
        '${temp.path}/data',
        '${temp.path}/content',
        clock: () => testNow,
      );
      final session = blindFixtureStartingWith(repo, 's0');
      final originalTaskId = repo
          .todayTasks()
          .singleWhere((t) => t.senseId == 's0')
          .id;
      testNow = now.add(const Duration(days: 1));
      expect(repo.learningDay, isNot(session.learningDay));
      repo.ensureTodayPlan();
      expect(repo.todayTasks().any((t) => t.senseId == 's0'), isFalse);
      final carryoverPoint = repo.createRestorePoint(reason: 'carryover');
      expect(
        (carryoverPoint.manifest['tasks'] as List).map(
          (task) => jsonMap(task)['id'],
        ),
        contains(originalTaskId),
      );
      completeBlindFixture(repo, session);
      final answers = repo.allEvents().where(
        (e) => e.type == 'answer' && e.payload['sense_id'] == 's0',
      );
      expect(answers, hasLength(3));
      expect(answers.every((e) => e.learningDay == repo.learningDay), isTrue);
      expect(
        answers.every((e) => e.payload['original_task_id'] == originalTaskId),
        isTrue,
      );
      final tasks = repo.db.select('SELECT json FROM tasks WHERE sense_id=?', [
        's0',
      ]);
      expect(tasks.length, 1);
      expect(
        TaskEntry.fromJson(jsonMap(jsonDecode(tasks.single['json'] as String)))
            .completed,
        isTrue,
      );
      expect(repo.stats().todayAnswers, session.senseIds.length * 3);
      expect(repo.todayTasks().any((t) => t.senseId == 's0'), isFalse);
    },
  );

  test('U06: unseen remote failure remains weak after a local independent success; replay deduplicates', () {
    final session = blindFixtureStartingWith(repo, 's0');
    expect(
      repo.submit(session, session.currentQuestion!.question.answer).outcome,
      AnswerOutcome.independent,
    );
    final remote = LearningEvent(
      eventId: 'remote-failure',
      deviceId: 'work',
      deviceSeq: 1,
      generationId: repo.generationId,
      type: 'answer',
      learningDay: repo.learningDay,
      utc: now.subtract(const Duration(seconds: 1)),
      payload: {
        'sense_id': 's0',
        'word_id': 'w0',
        'kind': session.currentQuestion!.question.kind.name,
        'question_id': 'remote-q',
        'outcome': 'incorrect',
        'raw_answer': 'wrong',
      },
    ).toJson();
    repo.mergeRemoteEvents([remote], 1);
    repo.mergeRemoteEvents([remote], 1);
    expect(
      repo.progress('s0').unresolvedFailureIds,
      contains('remote-failure'),
    );
    expect(
      repo.allEvents().where((e) => e.eventId == 'remote-failure').length,
      1,
    );
  });

  test('T01/T08: cumulative vocabulary requires independent evidence for all three dimensions', () {
    final remote = [
      for (final k in QuizKind.values)
        LearningEvent(
          eventId: 'pass-${k.name}',
          deviceId: 'work',
          deviceSeq: k.index + 1,
          generationId: repo.generationId,
          type: 'answer',
          learningDay: repo.learningDay,
          utc: now.add(Duration(seconds: k.index)),
          payload: {
            'sense_id': 's0',
            'word_id': 'w0',
            'kind': k.name,
            'question_id': 'q-0-${k.name}-0',
            'outcome': 'independent',
            'feedback_revealed': false,
          },
        ).toJson(),
    ];
    repo.mergeRemoteEvents(remote.take(2).toList(), 2);
    expect(repo.stats().verifiedWords, 0);
    repo.mergeRemoteEvents([remote.last], 3);
    expect(repo.stats().verifiedWords, 1);
  });

  test('U05/A08: full ZIP roundtrip includes media; restored generation archives late old events', () async {
    final media = File('${repo.contentDir}/audio/us0.mp3');
    await media.parent.create(recursive: true);
    await media.writeAsBytes([1, 2, 3]);
    await installFixtureMedia(repo);
    final session = repo.createSession(senseId: 's0', directTest: true)!;
    repo.submit(session, session.currentQuestion!.question.answer);
    final oldGeneration = repo.generationId;
    repo.setSetting('new_limit', 23, shared: true);
    final backup = await repo.exportBackup();
    final preview = repo.previewBackup(backup);
    expect(preview.mediaFiles, 18);
    expect(preview.words, 6);
    await repo.restoreBackup(backup, confirmed: true);
    expect(repo.generationId, isNot(oldGeneration));
    expect(repo.loadSession()!.stage, SessionStage.feedback);
    expect(repo.loadSession()!.generationId, repo.generationId);
    expect(await media.readAsBytes(), [1, 2, 3]);
    final other = await AppRepository.init(
      '${temp.path}/restore-other-data',
      '${temp.path}/restore-other-content',
      clock: () => now,
    );
    try {
      await other.loadContent(List.generate(6, makeWord));
      other.mergeRemoteEvents(
        repo.allEvents().map((e) => e.toJson()).toList(),
        30,
        workspace: {
          'generation_id': repo.generationId,
          'revision': 2,
          'config': repo.sharedSettings,
        },
      );
      await installFixtureMedia(other);
      other.applyRemoteGeneration(repo.generationId, confirmed: true);
      expect(other.sharedSettings['new_limit'], 23);
      expect(other.loadSession()!.id, repo.loadSession()!.id);
      expect(other.todayTasks().length, repo.todayTasks().length);
    } finally {
      other.close();
    }
    final oldLate = LearningEvent(
      eventId: 'late-old',
      deviceId: 'work',
      deviceSeq: 8,
      generationId: oldGeneration,
      type: 'answer',
      learningDay: repo.learningDay,
      utc: now,
      payload: {
        'sense_id': 's1',
        'word_id': 'w1',
        'kind': 'recall',
        'outcome': 'incorrect',
      },
    ).toJson();
    repo.mergeRemoteEvents([oldLate], 8);
    expect(repo.archivedEvents().any((e) => e.eventId == 'late-old'), isTrue);
    expect(repo.progress('s1').weak, isFalse);
    repo.migrateArchivedEvents(['late-old'], confirmed: true);
    expect(repo.progress('s1').weak, isTrue);
    expect(jsonDecode(repo.allEvents().last.encode()), isA<Map>());
  });

  test('U06: explicit recheck references resolve failures despite device clock skew', () {
    final failure = LearningEvent(
      eventId: 'clock-failure',
      deviceId: 'work',
      deviceSeq: 1,
      generationId: repo.generationId,
      type: 'answer',
      learningDay: repo.learningDay,
      utc: now.add(const Duration(hours: 1)),
      payload: {
        'sense_id': 's0',
        'word_id': 'w0',
        'kind': 'recall',
        'outcome': 'incorrect',
      },
    );
    final pass = LearningEvent(
      eventId: 'clock-pass',
      deviceId: 'test-phone',
      deviceSeq: 1,
      generationId: repo.generationId,
      type: 'answer',
      learningDay: repo.learningDay,
      utc: now,
      payload: {
        'sense_id': 's0',
        'word_id': 'w0',
        'kind': 'recall',
        'outcome': 'independent',
        'resolves_failure_ids': [failure.eventId],
      },
    );
    repo.mergeRemoteEvents([pass.toJson(), failure.toJson()], 2);
    expect(repo.progress('s0').weak, isFalse);
  });

  test('T13/A02: errors and the single post-remedial automatic retest survive groups, restart and remote merge', () async {
    var testNow = now;
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      clock: () => testNow,
    );
    final words = List.generate(6, makeWord);
    final target = words.first.toJson();
    final targetSense = (target['senses'] as List).first as Map;
    (targetSense['questions'] as List).addAll(<Map<String, dynamic>>[
      for (var variant = 3; variant < 5; variant++)
        QuizQuestion(
          id: 'q-0-recall-$variant',
          kind: QuizKind.recall,
          prompt: 'independent additional context $variant',
          answer: 'word0',
        ).toJson(),
    ]);
    words[0] = WordEntry.fromJson(target);
    words.add(words.removeAt(0)); // Failed target is last, behind fresh words.
    await repo.loadContent(words, contentVersion: 'retry-test');
    repo.setSetting('new_limit', 20, shared: true);
    repo.setSetting('group_size', 5, shared: true);
    var remoteSeq = 0;
    void separate() {
      final events = <Map<String, dynamic>>[];
      for (final i in [1, 2, 3, 4, 5, 4]) {
        testNow = testNow.add(const Duration(seconds: 1));
        events.add(
          LearningEvent(
            eventId: 'other-${++remoteSeq}',
            deviceId: 'work',
            deviceSeq: remoteSeq,
            generationId: repo.generationId,
            type: 'answer',
            learningDay: repo.learningDay,
            utc: testNow,
            payload: {
              'sense_id': 's$i',
              'word_id': 'w$i',
              'kind': 'meaning',
              'question_id': 'q-$i-meaning-0',
              'outcome': 'independent',
              'feedback_revealed': false,
            },
          ).toJson(),
        );
      }
      repo.mergeRemoteEvents(events, remoteSeq);
    }

    void finishGroup(StudySession group) {
      while (group.stage != SessionStage.result) {
        testNow = testNow.add(const Duration(seconds: 1));
        switch (group.stage) {
          case SessionStage.teaching:
            repo.advanceTeaching(group);
          case SessionStage.quiz:
            final question = group.currentQuestion!.question;
            prepareListeningFixture(
              repo,
              group,
              question.kind == QuizKind.recall &&
                      group.currentQuestion!.senseId == 's0'
                  ? 'wrong'
                  : question.answer,
            );
            repo.submit(
              group,
              question.kind == QuizKind.recall &&
                      group.currentQuestion!.senseId == 's0'
                  ? 'wrong'
                  : question.answer,
            );
          case SessionStage.feedback:
            repo.advanceFeedback(group);
          case SessionStage.result:
            break;
        }
      }
    }

    // A named single-word practice can no longer manufacture independent
    // errors. Establish the first real failure in a mixed blind assessment.
    final first = blindFixtureStartingWith(repo, 's0');
    repo.submit(first, 'wrong');
    // Keep three other words pending through prompted recall. They provide a
    // real multiword group; a taught one-word group now discloses its target.
    while (first.stage != SessionStage.result) {
      final current = first.currentQuestion!;
      prepareListeningFixture(repo, first, current.question.answer);
      repo.submit(
        first,
        current.question.answer,
        hinted:
            current.question.kind == QuizKind.recall &&
            ['s1', 's2', 's3'].contains(current.senseId),
      );
    }
    expect(
      repo.retryState('s0', QuizKind.recall).consecutiveFailures.length,
      1,
    );
    final neutral = <Map<String, dynamic>>[];
    for (final outcome in ['hinted', 'alternative', 'disputed']) {
      testNow = testNow.add(const Duration(seconds: 1));
      neutral.add(
        LearningEvent(
          eventId: 'neutral-$outcome',
          deviceId: 'work',
          deviceSeq: ++remoteSeq,
          generationId: repo.generationId,
          type: 'answer',
          learningDay: repo.learningDay,
          utc: testNow,
          payload: {
            'sense_id': 's0',
            'word_id': 'w0',
            'kind': 'recall',
            'question_id': 'q-0-recall-0',
            'outcome': outcome,
          },
        ).toJson(),
      );
    }
    repo.mergeRemoteEvents(neutral, remoteSeq);
    expect(
      repo.retryState('s0', QuizKind.recall).consecutiveFailures.length,
      1,
    );
    separate();
    final second = repo.createSession(mode: 'new')!;
    expect(second.targetDisclosed, isFalse);
    second.questions.sort(
      (a, b) =>
          (a.senseId == 's0' ? 1 : 0).compareTo(b.senseId == 's0' ? 1 : 0),
    );
    while (second.stage == SessionStage.teaching) {
      testNow = testNow.add(const Duration(seconds: 1));
      repo.advanceTeaching(second);
    }
    while (second.currentQuestion!.senseId != 's0') {
      repo.submit(second, second.currentQuestion!.question.answer);
      repo.advanceFeedback(second);
    }
    expect(second.currentQuestion!.question.kind, QuizKind.recall);
    testNow = testNow.add(const Duration(seconds: 1));
    expect(repo.submit(second, 'wrong').outcome, AnswerOutcome.incorrect);
    testNow = testNow.add(const Duration(seconds: 1));
    repo.advanceFeedback(second);
    expect(second.stage, SessionStage.teaching);
    expect(repo.retryState('s0', QuizKind.recall).needsTeaching, isTrue);
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      clock: () => testNow,
    );
    final resumed = repo.loadSession()!;
    expect(resumed.stage, SessionStage.teaching);
    expect(
      repo.retryState('s0', QuizKind.recall).consecutiveFailures.length,
      2,
    );
    finishGroup(resumed);
    final remedialId = repo
        .retryState('s0', QuizKind.recall)
        .remedialCompleted!
        .eventId;
    separate();
    // Fresh words make the post-teaching retest a real mixed group. A single
    // taught target would correctly be a disclosed practice, not new evidence.
    words.addAll(List.generate(4, (index) => makeWord(index + 6)));
    await repo.loadContent(words, contentVersion: 'retry-test-expanded');
    final third = repo.createSession(mode: 'new')!;
    expect(third.targetDisclosed, isFalse);
    third.questions.sort(
      (a, b) =>
          (a.senseId == 's0' ? 1 : 0).compareTo(b.senseId == 's0' ? 1 : 0),
    );
    finishGroup(third);
    final state = repo.retryState('s0', QuizKind.recall);
    expect(state.automaticRetestCount, 1);
    expect(state.automaticExhausted, isTrue);
    expect(state.remedialCompleted!.eventId, remedialId);
    expect(
      repo.todayTasks().singleWhere((t) => t.senseId == 's0').completed,
      isTrue,
    );
    expect(
      repo.todayTasks().singleWhere((t) => t.senseId == 's0').practiceOnly,
      isTrue,
    );
    separate();
    expect(
      repo.createSession(mode: 'new'),
      isNull,
      reason: 'Unused variants exist, but the automatic daily budget is spent',
    );
    final other = await AppRepository.init(
      '${temp.path}/retry-peer',
      '${temp.path}/retry-peer-content',
      deviceId: 'peer',
      clock: () => testNow,
    );
    try {
      await other.loadContent(words, contentVersion: 'retry-test-expanded');
      other.mergeRemoteEvents(
        repo.allEvents().reversed.map((e) => e.toJson()).toList(),
        1,
      );
      expect(
        other.retryState('s0', QuizKind.recall).automaticExhausted,
        isTrue,
      );
      expect(
        other.retryState('s0', QuizKind.recall).consecutiveFailures.length,
        3,
      );
      expect(other.createSession(mode: 'new'), isNull);
    } finally {
      other.close();
    }
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      clock: () => testNow,
    );
    expect(repo.retryState('s0', QuizKind.recall).automaticExhausted, isTrue);
    final manual = repo.createSession(
      mode: 'new',
      directTest: true,
      extra: true,
    )!;
    expect(manual.manualContinuation, isTrue);
    testNow = testNow.add(const Duration(seconds: 1));
    repo.submit(manual, 'wrong');
    expect(repo.retryState('s0', QuizKind.recall).automaticRetestCount, 1);
    repo.advanceFeedback(manual);
    while (manual.stage == SessionStage.teaching) {
      repo.advanceTeaching(manual);
    }
    expect(repo.todayTasks().where((t) => t.senseId == 's0').length, 1);
    // Direct test now contains all three dimensions. Finish this group before
    // checking next-day admission; cross-day continuation is tested separately.
    finishGroup(manual);
    testNow = testNow.add(const Duration(days: 1));
    expect(repo.retryState('s0', QuizKind.recall).automaticExhausted, isFalse);
    expect(repo.retryState('s0', QuizKind.recall).consecutiveFailures, isEmpty);
    expect(repo.createSession(mode: 'new')!.senseIds, contains('s0'));
    expect(
      repo
          .allEvents()
          .where(
            (e) =>
                e.type == 'answer' &&
                e.payload['sense_id'] == 's0' &&
                e.payload['outcome'] == 'incorrect',
          )
          .length,
      // A real wrong response is no longer hidden by an interval-only hint.
      5,
    );
  });

  test('T04/A02: same-day error retest uses a new item after at least three other-sense answers', () {
    final session = repo.createSession(directTest: true)!;
    final first = session.currentQuestion!;
    repo.submit(session, 'wrong');
    repo.advanceFeedback(session);
    var other = 0;
    var sawRetry = false;
    for (
      var step = 0;
      step < 40 && session.stage != SessionStage.result;
      step++
    ) {
      if (session.stage == SessionStage.teaching) {
        repo.advanceTeaching(session);
        continue;
      }
      final q = session.currentQuestion!;
      if (q.retry &&
          q.senseId == first.senseId &&
          q.question.kind == first.question.kind) {
        expect(other, greaterThanOrEqualTo(3));
        expect(q.question.id, isNot(first.question.id));
        sawRetry = true;
        break;
      }
      if (q.senseId != first.senseId) other++;
      prepareListeningFixture(repo, session, q.question.answer);
      repo.submit(session, q.question.answer);
      repo.advanceFeedback(session);
    }
    expect(sawRetry, isTrue);
  });
}
