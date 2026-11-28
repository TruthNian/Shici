import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord;

void main() {
  late Directory root;
  late AppRepository repo;
  late DateTime now;
  var sequence = 0;

  setUp(() async {
    sequence = 0;
    now = DateTime.utc(2026, 11, 7, 12);
    root = await Directory.systemTemp.createTemp('shici-today-stats-');
    repo = await AppRepository.init(
      '${root.path}/db',
      '${root.path}/content',
      deviceId: 'today-stats-local',
      clock: () => now,
    );
    repo.setSetting('new_limit', 0, shared: true);
    repo.setSetting('review_limit', 0, shared: true);
    await repo.loadContent(List.generate(12, makeWord));
  });

  tearDown(() async {
    repo.close();
    await root.delete(recursive: true);
  });

  LearningEvent answer(
    int word,
    QuizKind kind, {
    String? generation,
    String? day,
    DateTime? utc,
    String outcome = 'independent',
  }) => LearningEvent(
    eventId: 'today-stats-answer-${++sequence}',
    deviceId: 'today-stats-peer',
    deviceSeq: sequence,
    generationId: generation ?? repo.generationId,
    type: 'answer',
    learningDay: day ?? repo.learningDay,
    utc: utc ?? now.add(Duration(seconds: sequence)),
    payload: {
      'word_id': 'w$word',
      'sense_id': 's$word',
      'kind': kind.name,
      'outcome': outcome,
      'feedback_revealed': false,
      'scoring_version': 6,
    },
  );

  void expectMatchingSummary() {
    final today = repo.todayStats();
    final all = repo.stats();
    expect(today.todayTasks, all.todayTasks);
    expect(today.todayAnswers, all.todayAnswers);
    expect(today.newTasks, all.newTasks);
    expect(today.reviewTasks, all.reviewTasks);
    expect(today.knownTasks, all.knownTasks);
    expect(today.pendingKnownTasks, all.pendingKnownTasks);
    expect(today.completedTasks, all.completedTasks);
    expect(today.confirmedKnownTasks, all.confirmedKnownTasks);
    expect(today.plannedKnownTasks, all.plannedKnownTasks);
    expect(repo.archivedEventCount(), repo.archivedEvents().length);
    expect(repo.archivedEventCount(), all.archivedEvents);
  }

  test('day count includes active originals once across import, reset and rollover', () async {
    final active = [
      answer(0, QuizKind.recall),
      answer(1, QuizKind.meaning, outcome: 'hinted'),
    ];
    final archived = answer(2, QuizKind.recall, generation: 'archived');
    final excluded = answer(3, QuizKind.recall, generation: 'archived');
    final previous = answer(4, QuizKind.recall, day: '2026-11-06');
    repo.mergeRemoteEvents([
      ...active.map((event) => event.toJson()),
      archived.toJson(),
      excluded.toJson(),
      previous.toJson(),
    ], 1);
    repo.mergeRemoteEvents([active.first.toJson()], 2);
    expect(repo.todayStats().todayAnswers, 2);
    expect(repo.archivedEventCount(), 2);
    expectMatchingSummary();

    repo.migrateArchivedEvents([archived.eventId], confirmed: true);
    expect(repo.archivedEventCount(), 1);
    expect(
      repo.todayStats().todayAnswers,
      3,
      reason: 'The history wrapper and an already active original add no duplicates.',
    );
    expectMatchingSummary();

    repo.resetLearning(confirmed: true);
    expect(repo.todayStats().todayAnswers, 0);
    expect(repo.archivedEventCount(), repo.archivedEvents().length);
    repo.migrateArchivedEvents([
      ...active.map((event) => event.eventId),
      archived.eventId,
    ], confirmed: true);
    expect(repo.todayStats().todayAnswers, 3);
    expectMatchingSummary();
    now = now.add(const Duration(days: 1));
    expect(repo.todayStats().todayAnswers, 0);
    expectMatchingSummary();

    final plan = repo.db.select(
      '''EXPLAIN QUERY PLAN
      SELECT COUNT(*) FROM events WHERE learning_day=? AND type='answer'
      AND (generation_id=? OR event_id IN (SELECT value FROM json_each(?)))''',
      [repo.learningDay, repo.generationId, '[]'],
    );
    expect(
      plan.any(
        (row) => row['detail'].toString().contains(
          'COVERING INDEX events_day_type_generation',
        ),
      ),
      isTrue,
    );
  });

  test('light summary keeps confirmation, remedial, review and completion semantics', () async {
    final day = repo.learningDay;
    repo.mergeRemoteEvents([
      for (final kind in QuizKind.values) answer(0, kind).toJson(),
      answer(2, QuizKind.recall, outcome: 'incorrect').toJson(),
      for (final kind in QuizKind.values)
        answer(3, kind, day: '2026-10-28').toJson(),
    ], 1);
    repo.ensureTodayPlan(newLimit: 6, reviewLimit: 6);
    for (final entry in {
      's0': 'known',
      's1': 'known',
      's2': 'remedial',
    }.entries) {
      final id = '${repo.generationId}|$day|${entry.key}';
      // s0's existing independent evidence normally excludes a new allocation.
      // Keep a planned known-confirmation row to exercise that accounting case.
      repo.db.execute('INSERT OR REPLACE INTO tasks VALUES(?,?,?,?,?)', [
        id,
        repo.generationId,
        day,
        entry.key,
        jsonEncode(
          TaskEntry(
            id: id,
            generationId: repo.generationId,
            learningDay: day,
            senseId: entry.key,
            wordId: 'w${entry.key.substring(1)}',
            kind: entry.value,
          ).toJson(),
        ),
      ]);
    }
    await repo.prepareLearningView();
    final summary = repo.todayStats();
    expect(summary.knownTasks, 1);
    expect(summary.pendingKnownTasks, 1);
    expect(summary.plannedKnownTasks, 2);
    expect(summary.reviewTasks, 1);
    expect(summary.todayAnswers, 4);
    expect(summary.completedTasks, 1);
    expect(
      summary.newTasks,
      repo
          .todayTasks()
          .where((task) => task.kind == 'new' || task.kind == 'remedial')
          .length,
    );
    expectMatchingSummary();
  });

  test(
    'sparse planning preserves weak-first mixed category and source ordering',
    () async {
      final words = [
        for (var index = 0; index < 12; index++)
          WordEntry.fromJson({
            ...makeWord(index).toJson(),
            'modules': {
              '12': {'category': index.isEven ? 'daily' : 'academic_work'},
            },
          }),
      ];
      await repo.loadContent(words, contentVersion: 'mixed-sparse-plan');
      repo.mergeRemoteEvents([
        answer(2, QuizKind.recall, outcome: 'incorrect').toJson(),
        answer(9, QuizKind.recall, outcome: 'incorrect').toJson(),
      ], 1);
      await repo.prepareLearningView();
      expect(
        repo.progressMap.length,
        2,
        reason: 'Untouched catalog senses remain absent from sparse progress.',
      );
      final planned = repo.ensureTodayPlan(newLimit: 6, reviewLimit: 0);
      expect(planned.map((task) => task.senseId), [
        's2',
        's9',
        's0',
        's1',
        's4',
        's3',
      ]);
      expect(repo.progressMap.length, 2);
      expect(
        repo
            .ensureTodayPlan(newLimit: 6, reviewLimit: 0)
            .map((task) => task.senseId),
        planned.map((task) => task.senseId),
      );
    },
  );

  test(
    'prepared evidence lookup accepts tail, late insert and new history scope',
    () async {
      final initial = answer(0, QuizKind.recall, outcome: 'incorrect');
      repo.mergeRemoteEvents([initial.toJson()], 1);
      expect(await repo.prepareLearningView(), isTrue);
      expect(
        repo
            .retryState('s0', QuizKind.recall)
            .consecutiveFailures
            .map((event) => event.eventId),
        [initial.eventId],
      );

      final tail = answer(0, QuizKind.recall, outcome: 'incorrect');
      repo.mergeRemoteEvents([tail.toJson()], 2);
      expect(
        repo
            .retryState('s0', QuizKind.recall)
            .consecutiveFailures
            .map((event) => event.eventId),
        [initial.eventId, tail.eventId],
      );
      final late = answer(
        0,
        QuizKind.recall,
        outcome: 'incorrect',
        utc: now.subtract(const Duration(minutes: 1)),
      );
      repo.mergeRemoteEvents([late.toJson()], 3);
      expect(
        repo
            .retryState('s0', QuizKind.recall)
            .consecutiveFailures
            .map((event) => event.eventId),
        [initial.eventId, tail.eventId, late.eventId],
      );

      repo.resetLearning(confirmed: true);
      expect(await repo.prepareLearningView(), isTrue);
      expect(
        repo.retryState('s0', QuizKind.recall).consecutiveFailures,
        isEmpty,
      );
      repo.migrateArchivedEvents([tail.eventId], confirmed: true);
      expect(await repo.prepareLearningView(), isTrue);
      expect(
        repo
            .retryState('s0', QuizKind.recall)
            .consecutiveFailures
            .map((event) => event.eventId),
        [tail.eventId],
      );
    },
  );

  test('home snapshot shares one current task prefix without retaining mutable tasks or read scope', () async {
    repo.ensureTodayPlan(newLimit: 6, reviewLimit: 0);
    expect(await repo.prepareLearningView(), isTrue);
    final snapshot = repo.homeSnapshot();
    expect(
      snapshot.tasks.map((task) => task.toJson()),
      repo.todayTasks().map((task) => task.toJson()),
    );
    expect(snapshot.stats.todayTasks, snapshot.tasks.length);
    expect(snapshot.stats.todayAnswers, repo.todayStats().todayAnswers);
    expect(
      snapshot.unfinished.map((session) => session.toJson()),
      repo.unfinishedSessions().map((session) => session.toJson()),
    );
    for (final pair in [
      (snapshot.learningEntry, repo.studyEntryState(mode: 'new')),
      (snapshot.reviewEntry, repo.studyEntryState(mode: 'review')),
    ]) {
      expect(pair.$1.canStart, pair.$2.canStart);
      expect(pair.$1.remaining, pair.$2.remaining);
      expect(pair.$1.inProgress, pair.$2.inProgress);
      expect(pair.$1.retryLimited, pair.$2.retryLimited);
      expect(pair.$1.noQuestions, pair.$2.noQuestions);
      expect(pair.$1.notDue, pair.$2.notDue);
    }
    snapshot.tasks.first.kind = 'known';
    expect(
      repo.homeSnapshot().tasks.first.kind,
      'new',
      reason: 'A returned task cannot poison later snapshots or SQLite.',
    );
    repo.mergeRemoteEvents([
      answer(0, QuizKind.recall, outcome: 'incorrect').toJson(),
    ], 1);
    expect(await repo.prepareLearningView(), isTrue);
    expect(
      repo.homeSnapshot().stats.todayAnswers,
      1,
      reason: 'Read metadata and counters cannot survive the synchronous call.',
    );
    now = now.add(const Duration(days: 1));
    final next = repo.homeSnapshot();
    expect(next.learningDay, isNot(snapshot.learningDay));
    expect(next.stats.todayTasks, 0);
    expect(next.stats.todayAnswers, 0);
  });
}
