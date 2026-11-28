// Correctness, short-term exposure and ordinary group selection are separate
// contracts. Every profile/event/media fixture here is synthetic and isolated.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/content_index.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, prepareListeningFixture;

final base = DateTime.utc(2026, 10, 25, 23, 30);
LearningEvent event(
  String id,
  int seq,
  String type,
  DateTime utc,
  Map<String, dynamic> payload, {
  String device = 'local',
}) => LearningEvent(
  eventId: id,
  deviceId: device,
  deviceSeq: seq,
  generationId: 'initial',
  type: type,
  utc: utc,
  learningDay: utc.toIso8601String().substring(0, 10),
  payload: payload,
);
Map<String, dynamic> answer(
  int word, {
  String outcome = 'independent',
  bool mixed = true,
}) => {
  'word_id': 'w$word',
  'sense_id': 's$word',
  'kind': 'recall',
  'question_id': 'q-$word-recall-0',
  'outcome': outcome,
  'feedback_revealed': false,
  'mixed_check': mixed,
  'scoring_version': 5,
};

void main() {
  late Directory temp;
  late AppRepository repo;
  late DateTime now;
  Future<AppRepository> open(String name) => AppRepository.init(
    '${temp.path}/$name',
    '${temp.path}/$name-media',
    clock: () => now,
    deviceId: name == 'data' ? 'local' : name,
  );
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-retrieval-policy-');
    now = base;
    repo = await open('data');
    await repo.loadContent(
      List.generate(5, makeWord),
      contentVersion: 'policy-v1',
    );
  });
  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  for (final wrong in [true, false]) {
    test(
      'hinted ${wrong ? 'wrong' : 'correct'} responses retain independent gate and distinct remedial state',
      () {
        AttemptResult? last;
        StudySession? group;
        for (var i = 0; i < 2; i++) {
          group = repo.createSession(senseId: 's0')!;
          while (group.stage == SessionStage.teaching) {
            repo.advanceTeaching(group);
          }
          expect(group.currentQuestion!.question.kind, QuizKind.recall);
          repo.markHint(group);
          last = repo.submit(
            group,
            wrong
                ? 'demonstrably wrong'
                : group.currentQuestion!.question.answer,
          );
          expect(last.outcome, AnswerOutcome.hinted);
        }
        final original = repo
            .allEvents()
            .singleWhere((e) => e.eventId == last!.eventId)
            .encode();
        final p = repo.progress('s0');
        expect(p.initiallyComplete, isFalse);
        expect(p.weak, wrong);
        final retry = repo.retryState('s0', QuizKind.recall);
        expect(retry.consecutiveFailures.length, wrong ? 2 : 0);
        expect(retry.needsTeaching, wrong);
        final stored = repo.allEvents().singleWhere(
          (e) => e.eventId == last!.eventId,
        );
        expect(stored.payload['correctness'], wrong ? 'incorrect' : 'correct');
        repo.advanceFeedback(group!);
        expect(group.stage == SessionStage.teaching, wrong);
        expect(
          repo
              .allEvents()
              .singleWhere((e) => e.eventId == last!.eventId)
              .encode(),
          original,
        );
      },
    );
  }

  test('legacy hinted correctness uses only known frozen input and preserves missing input', () {
    final records = [
      event('old-wrong', 1, 'answer', base, {
        ...answer(0, outcome: 'hinted'),
        'content_version': 'policy-v1',
        'raw_answer': 'wrong',
      }),
      event('old-correct', 2, 'answer', base, {
        ...answer(1, outcome: 'hinted'),
        'content_version': 'policy-v1',
        'raw_answer': 'word1',
      }),
      event('old-unknown', 3, 'answer', base, {
        ...answer(2, outcome: 'hinted'),
        'content_version': 'missing-edition',
        'raw_answer': 'wrong',
      }),
      event('old-missing-input', 4, 'answer', base, {
        ...answer(3, outcome: 'hinted'),
        'content_version': 'policy-v1',
      }),
    ];
    repo.mergeRemoteEvents(records.map((e) => e.toJson()).toList(), 1);
    final original = {
      for (final row in repo.db.select('SELECT event_id,json FROM events'))
        row['event_id']: row['json'],
    };
    expect(repo.progress('s0').weak, isTrue);
    for (final id in ['s1', 's2', 's3']) {
      expect(repo.progress(id).weak, isFalse);
    }
    expect(
      repo.progress('s0').effectiveOutcomes['old-wrong'],
      AnswerOutcome.hinted,
    );
    expect({
      for (final row in repo.db.select('SELECT event_id,json FROM events'))
        row['event_id']: row['json'],
    }, original);
  });

  test(
    'newly included hinted history derives correctness without reopening',
    () {
      final old = LearningEvent(
        eventId: 'archived-wrong',
        deviceId: 'archived',
        deviceSeq: 1,
        generationId: 'retired-generation',
        type: 'answer',
        utc: base,
        learningDay: repo.learningDay,
        payload: {
          ...answer(0, outcome: 'hinted'),
          'content_version': 'policy-v1',
          'raw_answer': 'wrong',
        },
      );
      repo.mergeRemoteEvents([old.toJson()], 1);
      final original = repo
          .allEvents()
          .singleWhere((e) => e.eventId == old.eventId)
          .encode();
      expect(repo.progress('s0').weak, isFalse);
      repo.migrateArchivedEvents([old.eventId], confirmed: true);
      expect(repo.progress('s0').weak, isTrue);
      expect(
        repo.allEvents().singleWhere((e) => e.eventId == old.eventId).encode(),
        original,
      );
    },
  );

  test(
    'invalidated retained point index leaves legacy hinted correctness unknown',
    () async {
      ContentIndex.store(
        repo.db,
        'policy-v1',
        '{}',
        List.generate(5, makeWord),
      );
      await repo.loadContent(
        List.generate(5, makeWord),
        contentVersion: 'policy-v2',
      );
      expect(
        repo.db.select('SELECT 1 FROM content_index_senses WHERE version=?', [
          'policy-v1',
        ]),
        isNotEmpty,
      );
      repo.db.execute('DELETE FROM content_index_sources WHERE version=?', [
        'policy-v1',
      ]);
      final old = event('unindexed-wrong', 1, 'answer', base, {
        ...answer(0, outcome: 'hinted'),
        'content_version': 'policy-v1',
        'raw_answer': 'wrong',
      });
      repo.mergeRemoteEvents([old.toJson()], 1);
      expect(repo.progress('s0').weak, isFalse);
      expect(
        repo
            .allEvents()
            .singleWhere((e) => e.eventId == old.eventId)
            .payload
            .containsKey('correctness'),
        isFalse,
      );
    },
  );

  final timeCases = [
    (
      label: '23h59 does not expire',
      gap: const Duration(hours: 23, minutes: 59),
      allowed: false,
    ),
    (
      label: '24h expires for a new same-clock mixed response',
      gap: const Duration(hours: 24),
      allowed: true,
    ),
    (
      label: 'crossing midnight alone does not expire',
      gap: const Duration(hours: 1),
      allowed: false,
    ),
  ];
  for (final scenario in timeCases) {
    test(scenario.label, () {
      final exposure = event('hint', 1, 'hint_revealed', base, {
        'word_id': 'w0',
      });
      final response = event(
        'response',
        2,
        'answer',
        base.add(scenario.gap),
        answer(0),
      );
      expect(
        LearningEngine.effectiveOutcomes([
          exposure,
          response,
        ], asOf: response.utc)['response'],
        scenario.allowed ? AnswerOutcome.independent : AnswerOutcome.hinted,
      );
      final oldHinted = event(
        'old-hinted',
        2,
        'answer',
        response.utc,
        answer(0, outcome: 'hinted'),
      );
      expect(
        LearningEngine.effectiveOutcomes([
          exposure,
          oldHinted,
        ], asOf: response.utc)['old-hinted'],
        AnswerOutcome.hinted,
      );
    });
  }

  test(
    'unreliable, reversed, remote and future clocks cannot create a 24h pass',
    () {
      final response = event(
        'response',
        3,
        'answer',
        base.add(const Duration(hours: 24)),
        answer(0),
      );
      for (final exposure in [
        event(
          'missing-time',
          1,
          'hint_revealed',
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
          {'word_id': 'w0'},
        ),
        event(
          'future-exposure',
          1,
          'hint_revealed',
          base.add(const Duration(hours: 48)),
          {'word_id': 'w0'},
        ),
        event(
          'remote-slow-clock',
          1,
          'hint_revealed',
          base.subtract(const Duration(hours: 48)),
          {'word_id': 'w0'},
          device: 'remote',
        ),
      ]) {
        expect(
          LearningEngine.effectiveOutcomes([
            exposure,
            response,
          ], asOf: response.utc)['response'],
          AnswerOutcome.hinted,
        );
      }
      final hint = event('hint', 1, 'hint_revealed', base, {'word_id': 'w0'});
      expect(
        LearningEngine.effectiveOutcomes([
          hint,
          response,
        ], asOf: base)['response'],
        AnswerOutcome.hinted,
      );
      final reversed = event(
        'clock-rollback',
        2,
        'hint_revealed',
        base.subtract(const Duration(days: 2)),
        {'word_id': 'w0'},
      );
      expect(
        LearningEngine.effectiveOutcomes([
          hint,
          reversed,
          response,
        ], asOf: response.utc)['response'],
        AnswerOutcome.hinted,
      );
      final spaced = [
        event('remote', 1, 'hint_revealed', base, {
          'word_id': 'w0',
        }, device: 'remote'),
        for (var i = 1; i <= 3; i++)
          event(
            'other-$i',
            i,
            'answer',
            base.add(Duration(seconds: i)),
            answer(i),
          ),
        event(
          'spaced',
          4,
          'answer',
          base.add(const Duration(seconds: 4)),
          answer(0),
        ),
      ];
      expect(
        LearningEngine.effectiveOutcomes(
          spaced,
          asOf: base.add(const Duration(seconds: 5)),
        )['spaced'],
        AnswerOutcome.independent,
      );
    },
  );

  test(
    'same-question hint stays assisted after a pause and sync replay agrees',
    () async {
      final group = repo.createBlindTestSession()!;
      repo.markHint(group);
      final hint = repo.allEvents().singleWhere(
        (e) => e.type == 'hint_revealed',
      );
      expect(
        group.revealedAtEventIds[group.currentQuestion!.senseId],
        hint.eventId,
      );
      final id = group.id;
      final originalHint = hint.encode();
      now = base.add(const Duration(hours: 24));
      repo.close();
      repo = await open('data');
      final resumed = repo.resumeSession(id);
      final q = resumed.currentQuestion!.question;
      final result = repo.submit(resumed, q.answer);
      expect(result.outcome, AnswerOutcome.hinted);
      final originalAnswer = repo
          .allEvents()
          .singleWhere((e) => e.eventId == result.eventId)
          .encode();
      final peer = await open('peer');
      try {
        await peer.loadContent(
          List.generate(5, makeWord),
          contentVersion: 'policy-v1',
        );
        peer.mergeRemoteEvents(
          repo.allEvents().map((e) => e.toJson()).toList(),
          1,
        );
        expect(
          peer.progress(result.senseId).effectiveOutcomes[result.eventId],
          AnswerOutcome.hinted,
        );
        expect(
          peer
              .allEvents()
              .singleWhere((e) => e.eventId == result.eventId)
              .encode(),
          originalAnswer,
        );
        expect(
          peer
              .allEvents()
              .singleWhere((e) => e.eventId == hint.eventId)
              .encode(),
          originalHint,
        );
      } finally {
        peer.close();
      }
    },
  );

  test(
    'an unmapped legacy local exposure offset remains conservative after 24h',
    () {
      final group = repo.createBlindTestSession()!;
      final current = group.currentQuestion!;
      group.revealedAt[current.senseId] = 0;
      group.hinted = true;
      repo.saveSession(group, sync: true);
      now = base.add(const Duration(hours: 24));
      expect(
        repo.submit(group, current.question.answer).outcome,
        AnswerOutcome.hinted,
      );
    },
  );

  test('late synchronized mastery reclassifies stale new tasks and does not schedule a review before due', () async {
    repo.ensureTodayPlan();
    final prior = LearningEngine.dayAfter(repo.learningDay, -2);
    final yesterday = LearningEngine.dayAfter(repo.learningDay, -1);
    repo.mergeRemoteEvents([
      for (final kind in QuizKind.values)
        {
          ...event(
            'old-pass-${kind.name}',
            kind.index + 1,
            'answer',
            base.subtract(const Duration(days: 2)),
            {
              ...answer(0),
              'kind': kind.name,
              'question_id': 'q-0-${kind.name}-0',
            },
            device: 'history-peer',
          ).toJson(),
          'learning_day': prior,
        },
      {
        ...event(
          'yesterday-review-answer',
          4,
          'answer',
          base.subtract(const Duration(days: 1)),
          {
            ...answer(0),
            'question_id': 'q-0-recall-1',
            'session_id': 'yesterday-review',
          },
          device: 'history-peer',
        ).toJson(),
        'learning_day': yesterday,
      },
      {
        ...event(
          'yesterday-review-finish',
          5,
          'review_completed',
          base.subtract(const Duration(days: 1)),
          {
            'sense_id': 's0',
            'session_id': 'yesterday-review',
            'required_kinds': ['recall'],
            'evidence_ids': ['yesterday-review-answer'],
            'comprehensive': false,
          },
          device: 'history-peer',
        ).toJson(),
        'learning_day': yesterday,
      },
    ], 1);
    expect(repo.progress('s0').initiallyComplete, isTrue);
    expect(
      repo.progress('s0').due(now, learningDay: repo.learningDay),
      isFalse,
    );
    expect(
      repo.todayTasks().firstWhere((t) => t.senseId == 's0').kind,
      'review',
    );
    final group = repo.createSession(mode: 'new')!;
    expect(group.senseIds, isNot(contains('s0')));
    expect(repo.todayTasks().any((t) => t.senseId == 's0'), isFalse);
    expect(repo.createSession(mode: 'review'), isNull);
  });

  test('answer-only sync completes a first-mastery task spanning two days', () {
    repo.ensureTodayPlan();
    final yesterday = LearningEngine.dayAfter(repo.learningDay, -1);
    repo.mergeRemoteEvents([
      for (final kind in QuizKind.values)
        {
          ...event(
            'spanning-${kind.name}',
            kind.index + 1,
            'answer',
            kind == QuizKind.listening
                ? base
                : base.subtract(const Duration(days: 1)),
            {
              ...answer(0),
              'kind': kind.name,
              'question_id': 'q-0-${kind.name}-0',
            },
            device: 'spanning-peer',
          ).toJson(),
          'learning_day': kind == QuizKind.listening
              ? repo.learningDay
              : yesterday,
        },
    ], 1);
    final task = repo.todayTasks().firstWhere((t) => t.senseId == 's0');
    expect(repo.progress('s0').initiallyComplete, isTrue);
    expect(task.kind, 'new');
    expect(task.completed, isTrue);
    expect(repo.createSession(mode: 'new')!.senseIds, isNot(contains('s0')));
  });

  for (final allKnown in [false, true]) {
    test('extra new selection skips mastered words; allKnown=$allKnown', () {
      repo.setSetting('new_limit', 0, shared: true);
      repo.setSetting('review_limit', 0, shared: true);
      repo.mergeRemoteEvents([
        for (var i = 0; i < (allKnown ? 5 : 4); i++)
          for (final kind in QuizKind.values)
            event(
              'extra-old-$i-${kind.name}',
              i * 3 + kind.index + 1,
              'answer',
              base.subtract(const Duration(days: 1)),
              {
                ...answer(i),
                'kind': kind.name,
                'question_id': 'q-$i-${kind.name}-0',
              },
              device: 'extra-peer',
            ).toJson(),
      ], 1);
      final group = repo.createSession(mode: 'new', extra: true);
      if (allKnown) {
        expect(group, isNull);
      } else {
        expect(group!.senseIds, ['s4']);
        expect(group.targetDisclosed, isFalse);
        expect(StudySession.fromJson(group.toJson()).targetDisclosed, isFalse);
      }
    });
  }

  Future<void> finishOrdinary(StudySession group) async {
    while (group.stage != SessionStage.result) {
      if (group.stage == SessionStage.teaching) {
        repo.advanceTeaching(group);
      } else if (group.stage == SessionStage.feedback) {
        repo.advanceFeedback(group);
      } else {
        final q = group.currentQuestion!.question;
        prepareListeningFixture(repo, group, q.answer);
        expect(
          repo.submit(group, q.answer, meaningAnswer: q.meaningAnswer).outcome,
          AnswerOutcome.independent,
        );
      }
    }
  }

  test(
    'ordinary new-word tail never borrows due review words to fill the group',
    () async {
      await repo.loadContent(
        List.generate(4, makeWord),
        contentVersion: 'tail-v1',
      );
      repo.setSetting('new_limit', 1, shared: true);
      repo.setSetting('review_limit', 0, shared: true);
      repo.mergeRemoteEvents([
        for (var i = 1; i < 4; i++)
          for (final kind in QuizKind.values)
            event(
              'known-$i-${kind.name}',
              i * 3 + kind.index,
              'answer',
              base.subtract(const Duration(days: 1)),
              {
                ...answer(i),
                'kind': kind.name,
                'question_id': 'q-$i-${kind.name}-0',
              },
              device: 'known-peer',
            ).toJson(),
      ], 1);
      final originals = {
        for (final e in repo.allEvents()) e.eventId: e.encode(),
      };
      await installFixtureMedia(repo);
      final group = repo.createSession(mode: 'new')!;
      expect(group.senseIds, ['s0']);
      expect(group.reviewSenseIds, isEmpty);
      expect(group.spacingHelperSenseIds, isEmpty);
      expect(group.questions, hasLength(3));
      expect(group.targetDisclosed, isFalse);
      expect(StudySession.fromJson(group.toJson()).targetDisclosed, isFalse);
      await finishOrdinary(group);
      expect(repo.progress('s0').initiallyComplete, isTrue);
      expect(repo.todayTasks().single.completed, isTrue);
      expect(repo.todayTasks().where((t) => t.kind == 'review'), isEmpty);
      expect(repo.createSession(mode: 'new'), isNull);
      for (final entry in originals.entries) {
        expect(
          repo.answerById(entry.key)?.encode() ??
              repo
                  .allEvents()
                  .firstWhere((e) => e.eventId == entry.key)
                  .encode(),
          entry.value,
        );
      }
    },
  );

  test(
    'exhausted variants of mastered words cannot create filler questions',
    () async {
      await repo.loadContent(
        List.generate(4, makeWord),
        contentVersion: 'exhausted-tail',
      );
      repo.setSetting('new_limit', 1, shared: true);
      repo.setSetting('review_limit', 0, shared: true);
      var sequence = 0;
      repo.mergeRemoteEvents([
        for (var i = 1; i < 4; i++)
          for (final kind in QuizKind.values)
            for (var variant = 0; variant < 3; variant++)
              {
                ...event(
                  'exhausted-${++sequence}',
                  sequence,
                  'answer',
                  base.subtract(Duration(minutes: 40 - sequence)),
                  {
                    ...answer(i),
                    'kind': kind.name,
                    'question_id': 'q-$i-${kind.name}-$variant',
                  },
                  device: 'exhausted-peer',
                ).toJson(),
                'learning_day': repo.learningDay,
              },
      ], 1);
      for (var i = 1; i < 4; i++) {
        for (final kind in QuizKind.values) {
          expect(
            LearningEngine.chooseQuestion(
              repo.sense('s$i')!,
              kind,
              repo.progress('s$i'),
              repo.learningDay,
            ),
            isNull,
          );
        }
      }
      final before = repo
          .allEvents()
          .where((e) => e.type == 'answer')
          .map((e) => e.encode())
          .toList();
      await installFixtureMedia(repo);
      final group = repo.createSession(mode: 'new')!;
      expect(group.senseIds, ['s0']);
      expect(group.questions, hasLength(3));
      expect(group.questions.any((q) => q.spacingHelper), isFalse);
      await finishOrdinary(group);
      expect(repo.progress('s0').initiallyComplete, isTrue);
      expect(
        repo.allEvents().where((e) => e.type == 'review_completed'),
        isEmpty,
      );
      final after = repo
          .allEvents()
          .where((e) => e.type == 'answer')
          .map((e) => e.encode())
          .toList();
      expect(after, containsAll(before));
      expect(after.length, before.length + 3);
    },
  );

  test('a partial new word asks only its missing ability', () async {
    repo.setSetting('new_limit', 1, shared: true);
    repo.setSetting('review_limit', 0, shared: true);
    repo.mergeRemoteEvents([
      for (final kind in [QuizKind.recall, QuizKind.meaning])
        event(
          'passed-${kind.name}',
          kind.index + 1,
          'answer',
          base.subtract(const Duration(days: 1)),
          {
            ...answer(0),
            'kind': kind.name,
            'question_id': 'q-0-${kind.name}-0',
          },
          device: 'partial-peer',
        ).toJson(),
    ], 1);
    await installFixtureMedia(repo);
    final group = repo.createSession(mode: 'new')!;
    expect(group.senseIds, ['s0']);
    expect(group.questions.map((q) => q.question.kind), [QuizKind.listening]);
    await finishOrdinary(group);
    expect(repo.progress('s0').initiallyComplete, isTrue);
    expect(repo.todayTasks().single.completed, isTrue);
  });

  test('a one-word new group needs no known helpers; explicit named practice remains disclosed', () async {
    repo.setSetting('new_limit', 1, shared: true);
    repo.setSetting('review_limit', 0, shared: true);
    final group = repo.createSession(mode: 'new')!;
    expect(group.senseIds, ['s0']);
    expect(group.targetDisclosed, isFalse);
    expect(repo.allEvents().where((e) => e.type == 'answer'), isEmpty);
    final practice = repo.createSession(senseId: 's0')!;
    while (practice.stage == SessionStage.teaching) {
      repo.advanceTeaching(practice);
    }
    repo.markHint(practice);
    now = base.add(const Duration(hours: 24));
    expect(practice.targetDisclosed, isTrue);
    expect(
      repo.submit(practice, practice.currentQuestion!.question.answer).outcome,
      AnswerOutcome.hinted,
    );
    expect(repo.progress('s0').initiallyComplete, isFalse);
  });
}
