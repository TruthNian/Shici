import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, prepareListeningFixture;

WordEntry _wordWithSenses(int wordIndex, int count) {
  final original = makeWord(wordIndex);
  return WordEntry.fromJson({
    ...original.toJson(),
    'senses': [
      for (var senseIndex = 0; senseIndex < count; senseIndex++)
        {
          ...original.senses.single.toJson(),
          'id': 's$wordIndex-$senseIndex',
          'definition_zh': '词义$wordIndex-$senseIndex',
          'questions': [
            for (final question in original.senses.single.questions)
              {
                ...question.toJson(),
                'id': '${question.id}-sense$senseIndex',
                if (question.kind == QuizKind.meaning)
                  'answer': '词义$wordIndex-$senseIndex',
              },
          ],
        },
    ],
  });
}

void main() {
  final now = DateTime.utc(2026, 10, 28, 12);
  late Directory temp;
  late AppRepository repo;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-quota-tail-');
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'quota-tail-local',
      clock: () => now,
    );
    repo.setSetting('new_limit', 0, shared: true);
    repo.setSetting('review_limit', 0, shared: true);
  });

  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  Future<void> load(List<WordEntry> words, String version) async {
    await repo.loadContent(words, contentVersion: version);
    await installFixtureMedia(repo);
  }

  void finishGroup(StudySession session) {
    var transitions = 0;
    while (session.stage != SessionStage.result) {
      expect(
        ++transitions,
        lessThan(200),
        reason: 'A correct group must finish',
      );
      switch (session.stage) {
        case SessionStage.teaching:
          repo.advanceTeaching(session);
        case SessionStage.quiz:
          final question = session.currentQuestion!.question;
          prepareListeningFixture(repo, session, question.answer);
          final attempt = repo.submit(
            session,
            question.answer,
            meaningAnswer: question.meaningAnswer,
          );
          expect(attempt.outcome, AnswerOutcome.independent);
        case SessionStage.feedback:
          repo.advanceFeedback(session);
        case SessionStage.result:
          break;
      }
    }
    expect(session.suspended, isEmpty);
    final completed = repo.todayTasks().where((task) => task.completed);
    expect(
      completed.map((task) => task.senseId).toSet(),
      containsAll(session.senseIds),
    );
  }

  void expectDistinctWords(StudySession session) {
    final wordIds = session.senseIds
        .map((senseId) => repo.wordForSense(senseId)!.id)
        .toSet();
    expect(wordIds.length, session.senseIds.length);
  }

  void expectNoRepeatedQuestionToday() {
    final answers = repo.allEvents().where(
      (event) =>
          event.type == 'answer' && event.learningDay == repo.learningDay,
    );
    final keys = answers
        .map(
          (event) =>
              '${event.payload['sense_id']}|${event.payload['question_id']}',
        )
        .toList();
    expect(keys.toSet().length, keys.length);
    expect(
      answers.every((event) => event.payload['question_id'] is String),
      isTrue,
    );
  }

  void masterYesterday(Iterable<String> senseIds) {
    var sequence = 0;
    final events = [
      for (final senseId in senseIds)
        for (final kind in QuizKind.values)
          LearningEvent(
            eventId: 'history-$senseId-${kind.name}',
            deviceId: 'quota-tail-history',
            deviceSeq: ++sequence,
            generationId: repo.generationId,
            type: 'answer',
            utc: now.subtract(const Duration(days: 1)),
            learningDay: LearningEngine.dayAfter(repo.learningDay, -1),
            payload: {
              'word_id': repo.wordForSense(senseId)!.id,
              'sense_id': senseId,
              'kind': kind.name,
              'question_id': repo
                  .sense(senseId)!
                  .questions
                  .firstWhere((question) => question.kind == kind)
                  .id,
              'outcome': 'independent',
              'scoring_version': 6,
              'correctness': 'correct',
              'hinted': false,
              'target_disclosed': false,
              'feedback_revealed': false,
            },
          ),
    ];
    repo.mergeRemoteEvents(
      events.map((event) => event.toJson()).toList(),
      sequence,
    );
    for (final senseId in senseIds) {
      expect(repo.progress(senseId).initiallyComplete, isTrue);
      expect(
        repo.progress(senseId).due(now, learningDay: repo.learningDay),
        isTrue,
      );
    }
  }

  test(
    'six ordinary tasks balance into 3+3 without adding or repeating work',
    () async {
      await load(List.generate(6, makeWord), 'quota-tail-six-new');
      repo.setSetting('new_limit', 6, shared: true);
      repo.setSetting('group_size', 5, shared: true);
      repo.ensureTodayPlan();
      final originalTasks = repo.todayTasks().map((task) => task.id).toSet();
      expect(originalTasks, hasLength(6));

      final groups = <StudySession>[];
      for (var i = 0; i < 2; i++) {
        final session = repo.createSession(mode: 'new')!;
        groups.add(session);
        expect(session.senseIds, hasLength(3));
        expectDistinctWords(session);
        expect(session.manualContinuation, isFalse);
        finishGroup(session);
      }

      expect(groups.map((group) => group.senseIds.length), [3, 3]);
      final scheduled = groups.expand((group) => group.senseIds).toList();
      expect(scheduled.toSet(), hasLength(6));
      expect(scheduled, hasLength(6));
      expect(repo.todayTasks().map((task) => task.id).toSet(), originalTasks);
      expect(repo.todayTasks().every((task) => task.completed), isTrue);
      expect(repo.createSession(mode: 'new'), isNull);
      expect(repo.todayTasks().map((task) => task.id).toSet(), originalTasks);
      expectNoRepeatedQuestionToday();
    },
  );

  test(
    'existing A3+B+C+D review backlog spreads A across three two-word groups',
    () async {
      await load([
        _wordWithSenses(0, 3),
        for (var i = 1; i <= 3; i++) makeWord(i),
      ], 'quota-tail-polysemy-review');
      final senseIds = repo.words
          .expand((word) => word.senses)
          .map((sense) => sense.id)
          .toSet();
      masterYesterday(senseIds);
      repo.setSetting('review_limit', 6, shared: true);
      repo.setSetting('group_size', 3, shared: true);
      repo.ensureTodayPlan();
      final originalTasks = repo.todayTasks().map((task) => task.id).toSet();
      expect(originalTasks, hasLength(6));
      expect(repo.todayTasks().every((task) => task.kind == 'review'), isTrue);

      final groups = <StudySession>[];
      for (var i = 0; i < 3; i++) {
        final session = repo.createSession(mode: 'review')!;
        groups.add(session);
        expect(session.senseIds, hasLength(2));
        expectDistinctWords(session);
        expect(
          session.senseIds.where((id) => repo.wordForSense(id)!.id == 'w0'),
          hasLength(1),
        );
        expect(session.reviewOnly, isTrue);
        expect(session.manualContinuation, isFalse);
        finishGroup(session);
      }

      final scheduled = groups.expand((group) => group.senseIds).toList();
      expect(scheduled.toSet(), senseIds);
      expect(scheduled, hasLength(senseIds.length));
      expect(repo.todayTasks().map((task) => task.id).toSet(), originalTasks);
      expect(repo.todayTasks().every((task) => task.completed), isTrue);
      expect(repo.createSession(mode: 'review'), isNull);
      expect(repo.createSession(mode: 'new'), isNull);
      expect(repo.todayTasks().map((task) => task.id).toSet(), originalTasks);
      expectNoRepeatedQuestionToday();
    },
  );

  test('explicit extra creates a distinct-word group and respects the next-sense gate', () async {
    await load([
      _wordWithSenses(0, 2),
      for (var i = 1; i <= 4; i++) makeWord(i),
    ], 'quota-tail-explicit-extra');
    repo.setSetting('new_limit', 1, shared: true);
    repo.setSetting('group_size', 3, shared: true);
    repo.ensureTodayPlan();
    expect(repo.todayTasks().map((task) => task.senseId), ['s0-0']);
    final first = repo.createSession(mode: 'new')!;
    finishGroup(first);
    expect(repo.todayTasks().every((task) => task.completed), isTrue);
    expect(repo.progress('s0-0').initiallyComplete, isTrue);
    expect(LearningEngine.eligibleNextSense(repo.progress('s0-0')), isFalse);
    expect(repo.progress('s0-1').initiallyComplete, isFalse);

    // Normal entry respects the completed quota; only the explicit request
    // below may allocate additional tasks.
    final initialTaskIds = repo.todayTasks().map((task) => task.id).toSet();
    expect(repo.createSession(mode: 'new'), isNull);
    expect(repo.todayTasks().map((task) => task.id).toSet(), initialTaskIds);

    final extra = repo.createSession(mode: 'new', extra: true)!;
    expect(extra.manualContinuation, isTrue);
    expect(extra.senseIds, hasLength(3));
    expectDistinctWords(extra);
    expect(extra.senseIds.toSet(), {'s1', 's2', 's3'});
    expect(extra.senseIds, isNot(contains('s0-0')));
    expect(extra.senseIds, isNot(contains('s0-1')));
    expect(repo.todayTasks(), hasLength(4));
    final explicitlyExpandedIds = repo
        .todayTasks()
        .map((task) => task.id)
        .toSet();
    finishGroup(extra);

    expect(repo.todayTasks().every((task) => task.completed), isTrue);
    expect(repo.createSession(mode: 'new'), isNull);
    expect(
      repo.todayTasks().map((task) => task.id).toSet(),
      explicitlyExpandedIds,
    );
    expect(repo.progress('s4').initiallyComplete, isFalse);
    expect(repo.progress('s0-1').initiallyComplete, isFalse);
    expectNoRepeatedQuestionToday();
  });
}
