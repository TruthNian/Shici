import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, prepareListeningFixture;

WordEntry _twoVariantWord(int index) {
  final original = makeWord(index);
  return WordEntry.fromJson({
    ...original.toJson(),
    'senses': [
      {
        ...original.senses.single.toJson(),
        'questions': [
          for (final kind in QuizKind.values)
            ...original.senses.single.questions
                .where((question) => question.kind == kind)
                .take(2)
                .map((question) => question.toJson()),
        ],
      },
    ],
  });
}

void main() {
  late Directory temp;
  late AppRepository repo;
  late DateTime now;
  var sequence = 0;

  setUp(() async {
    sequence = 0;
    now = DateTime.utc(2026, 11, 14, 12);
    temp = await Directory.systemTemp.createTemp('shici-study-workflow-v56-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'workflow-local',
      clock: () => now,
    );
    await repo.loadContent(
      List.generate(5, _twoVariantWord),
      contentVersion: 'workflow-v1',
    );
    await installFixtureMedia(repo);
  });

  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  void tick() => now = now.add(const Duration(milliseconds: 1));

  LearningEvent event(
    String id,
    String type,
    Map<String, dynamic> payload, {
    int daysAgo = 0,
  }) => LearningEvent(
    eventId: id,
    deviceId: 'workflow-history',
    deviceSeq: ++sequence,
    generationId: repo.generationId,
    type: type,
    utc: now
        .subtract(Duration(days: daysAgo, seconds: 1))
        .add(Duration(microseconds: sequence)),
    learningDay: LearningEngine.dayAfter(repo.learningDay, -daysAgo),
    payload: payload,
  );

  void merge(Iterable<LearningEvent> events) => repo.mergeRemoteEvents(
    events.map((entry) => entry.toJson()).toList(),
    sequence,
  );

  void masterYesterday(Iterable<String> senseIds) {
    merge([
      for (final id in senseIds)
        for (final kind in QuizKind.values)
          event('initial-$id-${kind.name}', 'answer', {
            'word_id': repo.wordForSense(id)!.id,
            'sense_id': id,
            'question_id': repo
                .sense(id)!
                .questions
                .firstWhere((question) => question.kind == kind)
                .id,
            'kind': kind.name,
            'outcome': 'independent',
            'correctness': 'correct',
            'hinted': false,
            'target_disclosed': false,
            'feedback_revealed': false,
            'scoring_version': 6,
            'content_version': repo.contentVersion,
          }, daysAgo: 1),
    ]);
  }

  Future<void> ready() async {
    expect(await repo.prepareLearningView(), isTrue);
  }

  Future<void> reopen() async {
    final data = repo.dataDir;
    final content = repo.contentDir;
    repo.close();
    repo = await AppRepository.init(
      data,
      content,
      deviceId: 'workflow-local',
      clock: () => now,
    );
    await ready();
  }

  List<LearningEvent> reviewsFor(String sessionId) => repo
      .allEvents()
      .where(
        (entry) =>
            entry.type == 'review_completed' &&
            entry.payload['session_id'] == sessionId,
      )
      .toList();

  test('last remedial teaching settles successful peers and ends exhausted practice', () async {
    repo.setDailyLimits(0, 5);
    masterYesterday(List.generate(5, (index) => 's$index'));
    repo.ensureTodayPlan();
    await ready();
    final session = repo.createSession(mode: 'review')!;
    expect(session.senseIds, hasLength(5));
    expect(
      session.questions.every((q) => q.question.kind == QuizKind.recall),
      isTrue,
    );
    final failedSense = session.questions.last.senseId;
    final passedSenses = session.senseIds.toSet()..remove(failedSense);
    var sawLastTeaching = false;
    var transitions = 0;
    while (session.stage != SessionStage.result) {
      expect(++transitions, lessThan(40));
      await ready();
      tick();
      switch (session.stage) {
        case SessionStage.quiz:
          final current = session.currentQuestion!;
          final question = current.question;
          final answer = current.senseId == failedSense
              ? 'deliberately-wrong-response'
              : question.answer;
          prepareListeningFixture(repo, session, answer);
          repo.submit(
            session,
            answer,
            meaningAnswer: question.meaningAnswer,
            deferPlan: true,
          );
        case SessionStage.feedback:
          repo.advanceFeedback(session);
        case SessionStage.teaching:
          expect(session.index, session.questions.length);
          sawLastTeaching = true;
          repo.advanceTeaching(session);
        case SessionStage.result:
          break;
      }
    }
    expect(sawLastTeaching, isTrue);
    await ready();
    final today = repo.learningDay;
    final allAnswers = {
      for (final entry in repo.allEvents().where(
        (entry) => entry.type == 'answer',
      ))
        entry.eventId: entry.encode(),
    };
    final reviewEvents = reviewsFor(session.id);
    expect(
      reviewEvents.map((entry) => entry.payload['sense_id']).toSet(),
      passedSenses,
    );
    for (final id in passedSenses) {
      expect(
        repo.progress(id).dueLearningDay,
        LearningEngine.dayAfter(today, 3),
      );
      final task = repo.todayTasks().singleWhere((task) => task.senseId == id);
      expect(task.completed, isTrue);
      expect(task.practiceOnly, isFalse);
    }
    final failedTask = repo.todayTasks().singleWhere(
      (task) => task.senseId == failedSense,
    );
    expect(failedTask.completed, isTrue);
    expect(failedTask.practiceOnly, isTrue);
    expect(repo.progress(failedSense).weak, isTrue);
    expect(repo.progress(failedSense).validReviews, isEmpty);
    expect(
      repo.allEvents().where(
        (entry) =>
            entry.type == 'answer' &&
            entry.learningDay == today &&
            entry.payload['sense_id'] == failedSense,
      ),
      hasLength(2),
    );
    expect(repo.todayTasks().every((task) => task.completed), isTrue);
    expect(repo.createSession(mode: 'review'), isNull);

    tick();
    repo.completeSession(session);
    tick();
    repo.completeSession(session);
    expect(reviewsFor(session.id), hasLength(reviewEvents.length));
    await reopen();
    expect(reviewsFor(session.id), hasLength(reviewEvents.length));
    final replay = repo.allEvents().map((entry) => entry.toJson()).toList();
    repo.mergeRemoteEvents(replay, repo.cursor);
    await ready();
    expect(reviewsFor(session.id), hasLength(reviewEvents.length));
    expect({
      for (final entry in repo.allEvents().where(
        (entry) => entry.type == 'answer',
      ))
        entry.eventId: entry.encode(),
    }, allAnswers);

    now = now.add(const Duration(days: 1));
    await ready();
    repo.ensureTodayPlan();
    final tomorrow = repo.todayTasks().map((task) => task.senseId).toSet();
    expect(tomorrow.intersection(passedSenses), isEmpty);
    expect(tomorrow, contains(failedSense));
  });

  test(
    'viewing results cannot complete a group with unattempted abilities',
    () async {
      repo.setDailyLimits(0, 5);
      masterYesterday(List.generate(5, (index) => 's$index'));
      repo.ensureTodayPlan();
      await ready();
      final session = repo.createSession(mode: 'review', directTest: true)!;
      final first = session.currentQuestion!.question;
      prepareListeningFixture(repo, session, first.answer);
      repo.submit(session, first.answer, meaningAnswer: first.meaningAnswer);
      await ready();
      repo.advanceFeedback(session);
      expect(session.currentQuestion, isNotNull);
      expect(() => repo.completeSession(session), throwsStateError);
      expect(repo.todayTasks().every((task) => !task.completed), isTrue);
      expect(reviewsFor(session.id), isEmpty);
    },
  );

  test(
    'explicitly closing an unfinished group never settles its passed prefix',
    () async {
      repo.setDailyLimits(0, 5);
      masterYesterday(List.generate(5, (index) => 's$index'));
      repo.ensureTodayPlan();
      await ready();
      final session = repo.createSession(mode: 'review')!;
      final first = session.currentQuestion!.question;
      repo.submit(session, first.answer);
      await ready();
      repo.advanceFeedback(session);
      expect(session.stage, isNot(SessionStage.result));
      expect(
        repo.removeUnfinishedSessions([
          session.id,
        ], expectedGenerationId: repo.generationId),
        1,
      );
      await ready();
      expect(reviewsFor(session.id), isEmpty);
      expect(repo.todayTasks().where((task) => task.completed), isEmpty);
      await reopen();
      expect(reviewsFor(session.id), isEmpty);
      expect(repo.todayTasks().where((task) => task.completed), isEmpty);
      final closed = repo.sessionById(session.id)!;
      final eventCount = repo.allEvents().length;
      repo.saveSession(closed, sync: true);
      repo.completeSession(closed);
      expect(repo.allEvents(), hasLength(eventCount));
      expect(reviewsFor(session.id), isEmpty);
      expect(repo.todayTasks().where((task) => task.completed), isEmpty);
    },
  );

  test(
    'default and validated daily limits have one shared 1000-sense budget',
    () async {
      expect(repo.sharedSettings['new_limit'], 100);
      expect(repo.sharedSettings['review_limit'], 100);
      final original = Map<String, dynamic>.from(repo.sharedSettings);
      expect(() => repo.setDailyLimits(600, 401), throwsArgumentError);
      expect(() => repo.setDailyLimits(-1, 100), throwsArgumentError);
      expect(repo.sharedSettings, original);
      repo.setDailyLimits(600, 400);
      expect(repo.sharedSettings['new_limit'], 600);
      expect(repo.sharedSettings['review_limit'], 400);
      await reopen();
      expect(repo.sharedSettings['new_limit'], 600);
      expect(repo.sharedSettings['review_limit'], 400);
    },
  );

  test(
    '1000-task plan and extra entry points preserve the cap and started tasks',
    () async {
      await repo.loadContent(
        List.generate(1005, makeWord),
        contentVersion: 'workflow-capacity-v1',
      );
      await installFixtureMedia(repo);
      masterYesterday(List.generate(400, (index) => 's${index + 600}'));
      repo.setDailyLimits(600, 400);
      repo.ensureTodayPlan();
      final fullPlan = repo.todayTasks();
      expect(fullPlan, hasLength(1000));
      expect(fullPlan.where((task) => task.kind == 'new'), hasLength(600));
      expect(fullPlan.where((task) => task.kind == 'review'), hasLength(400));
      await ready();
      final started = repo.createSession(mode: 'new')!;
      final startedIds = started.senseIds.toSet();
      expect(
        () => repo.prioritizeSense('s1000', extra: true),
        throwsStateError,
      );
      expect(repo.todayTasks(), hasLength(1000));
      expect(repo.createBlindTestSession(extra: true), isNotNull);
      expect(repo.todayTasks().length, lessThanOrEqualTo(1000));
      expect(
        repo
            .todayTasks()
            .where((task) => task.started)
            .map((task) => task.senseId)
            .toSet(),
        containsAll(startedIds),
      );
      repo.setDailyLimits(1, 0);
      repo.ensureTodayPlan();
      expect(
        repo
            .todayTasks()
            .where((task) => task.started)
            .map((task) => task.senseId)
            .toSet(),
        containsAll(startedIds),
      );
      expect(repo.todayTasks().length, lessThanOrEqualTo(1000));
    },
  );

  test(
    'mistake ranking uses effective errors, word grouping, and event identity',
    () async {
      final first = makeWord(0);
      final secondSense = {
        ...first.senses.single.toJson(),
        'id': 's0-extra',
        'questions': [
          for (final question in first.senses.single.questions)
            {...question.toJson(), 'id': '${question.id}-extra'},
        ],
      };
      await repo.loadContent([
        WordEntry.fromJson({
          ...first.toJson(),
          'senses': [first.senses.single.toJson(), secondSense],
        }),
        for (var index = 1; index < 5; index++) makeWord(index),
      ], contentVersion: 'workflow-ranking-v1');
      LearningEvent answer(
        String id,
        String senseId,
        QuizKind kind,
        String outcome, {
        String correctness = 'incorrect',
        bool hinted = false,
      }) => event(id, 'answer', {
        'word_id': repo.wordForSense(senseId)!.id,
        'sense_id': senseId,
        'question_id': repo
            .sense(senseId)!
            .questions
            .firstWhere((q) => q.kind == kind)
            .id,
        'kind': kind.name,
        'outcome': outcome,
        'correctness': correctness,
        'hinted': hinted,
        'target_disclosed': false,
        'feedback_revealed': false,
        'scoring_version': 6,
        'content_version': repo.contentVersion,
      });
      final entries = [
        answer('w0-plain-error', 's0', QuizKind.recall, 'incorrect'),
        answer(
          'w0-hinted-error',
          's0-extra',
          QuizKind.meaning,
          'hinted',
          hinted: true,
        ),
        answer(
          'w0-hinted-correct',
          's0',
          QuizKind.meaning,
          'hinted',
          hinted: true,
          correctness: 'correct',
        ),
        answer('w1-error-one', 's1', QuizKind.recall, 'incorrect'),
        answer('w1-error-two', 's1', QuizKind.meaning, 'incorrect'),
        answer('w2-disputed', 's2', QuizKind.recall, 'disputed'),
        answer('w3-retracted', 's3', QuizKind.recall, 'incorrect'),
        event('retract-w3', 'content_revision', {
          'affected_event_ids': ['w3-retracted'],
          'content_version': repo.contentVersion,
        }),
      ];
      merge(entries);
      merge(entries);
      await ready();
      final ranked = repo.stats().mistakeWords;
      expect(ranked.map((entry) => entry.wordId), ['w1', 'w0']);
      expect(ranked.map((entry) => entry.count), [2, 2]);
      final zero = ranked.singleWhere((entry) => entry.wordId == 'w0');
      expect(zero.senseCounts, {'s0': 1, 's0-extra': 1});
      expect(zero.kindCounts, {QuizKind.recall: 1, QuizKind.meaning: 1});
      expect(zero.pending, isTrue);
      expect(repo.answerById('w3-retracted')!.payload['outcome'], 'incorrect');
      await reopen();
      expect(repo.stats().mistakeWords.map((entry) => entry.wordId), [
        'w1',
        'w0',
      ]);
      expect(repo.stats().mistakeWords.map((entry) => entry.count), [2, 2]);
    },
  );
}
