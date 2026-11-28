import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/content_index.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, prepareListeningFixture;

void main() {
  late Directory root;
  late AppRepository repo;
  late DateTime now;
  var seq = 0;

  setUp(() async {
    seq = 0;
    now = DateTime.utc(2026, 10, 29, 6);
    root = await Directory.systemTemp.createTemp('shici-repeat-learning-');
    repo = await AppRepository.init(
      '${root.path}/data',
      '${root.path}/media',
      clock: () => now,
      deviceId: 'local',
    );
    final words = [for (var i = 0; i < 3; i++) makeWord(i)];
    await repo.loadContent(words, contentVersion: 'original');
    ContentIndex.store(repo.db, 'original', '{}', words);
    repo.setSetting('new_limit', 1, shared: true);
    repo.setSetting('review_limit', 1, shared: true);
  });

  tearDown(() async {
    repo.close();
    await root.delete(recursive: true);
  });

  LearningEvent event(
    String type,
    Map<String, dynamic> payload, {
    int daysAgo = 1,
  }) => LearningEvent(
    eventId: 'remote-${++seq}',
    deviceId: 'peer',
    deviceSeq: seq,
    generationId: repo.generationId,
    type: type,
    utc: now.subtract(Duration(days: daysAgo, seconds: 100 - seq)),
    learningDay: LearningEngine.dayAfter(repo.learningDay, -daysAgo),
    payload: payload,
  );

  void merge(List<LearningEvent> events) =>
      repo.mergeRemoteEvents(events.map((e) => e.toJson()).toList(), seq);

  List<LearningEvent> passed({int word = 0}) => [
    for (final kind in QuizKind.values)
      event('answer', {
        'word_id': 'w$word',
        'sense_id': 's$word',
        'kind': kind.name,
        'question_id': 'q-$word-${kind.name}-0',
        'content_version': 'original',
        'raw_answer': kind == QuizKind.meaning ? '词义$word' : 'word$word',
        'outcome': 'independent',
        'correctness': 'correct',
        'scoring_version': 6,
        'hinted': false,
        'target_disclosed': false,
        'feedback_revealed': false,
      }),
  ];

  void taught({String version = 'original', int completed = 1}) {
    merge([
      event('session_saved', {
        'session': StudySession(
          id: 'previous-teaching',
          generationId: repo.generationId,
          learningDay: LearningEngine.dayAfter(repo.learningDay, -1),
          senseIds: ['s0'],
          lessonSenseIds: ['s0'],
          questions: [],
          contentVersion: version,
          lessonIndex: completed,
          stage: SessionStage.result,
        ).toJson(),
      }),
    ]);
  }

  test(
    'a corrected old question goes to recheck, preserving real new capacity',
    () async {
      // A peer can deliver old acquisition after an allocation already exists.
      repo.ensureTodayPlan();
      final old = passed();
      merge([
        ...old,
        event('content_revision', {
          'affected_event_ids': [old.last.eventId],
          'reason': 'corrected_input',
        }, daysAgo: 0),
      ]);
      expect(repo.progress('s0').initiallyComplete, isFalse);
      expect(repo.progress('s0').needsInitialRecheck, isTrue);
      final plan = repo.ensureTodayPlan();
      expect(plan.singleWhere((t) => t.senseId == 's0').kind, 'review');
      expect(plan.where((t) => t.kind == 'new').length, 1);
      expect(plan.singleWhere((t) => t.kind == 'new').senseId, isNot('s0'));
      final session = repo.createSession(mode: 'review')!;
      expect(session.reviewOnly, isTrue);
      expect(
        session.lessonSenseIds,
        isEmpty,
        reason: 'A prior successful blind route also needs no first lesson.',
      );
      expect(session.questions.map((q) => q.question.kind), [
        QuizKind.listening,
      ]);
      expect(
        repo.progress('s0').initiallyComplete,
        isFalse,
        reason: 'Routing cannot revive invalid evidence.',
      );
      expect(
        repo.todayTasks().singleWhere((t) => t.senseId == 's0').completed,
        isFalse,
      );
      await installFixtureMedia(repo);
      final q = session.currentQuestion!.question;
      prepareListeningFixture(repo, session, q.answer);
      repo.submit(session, q.answer, meaningAnswer: q.meaningAnswer);
      repo.advanceFeedback(session);
      expect(session.stage, SessionStage.result);
      expect(repo.progress('s0').initiallyComplete, isTrue);
      expect(
        repo.todayTasks().singleWhere((t) => t.senseId == 's0').kind,
        'review',
      );
      expect(
        repo.todayTasks().singleWhere((t) => t.senseId == 's0').completed,
        isTrue,
      );
    },
  );

  test('completed introduction is not repeated for missing ability checks', () {
    taught();
    final original = passed();
    merge(original.take(2).toList());
    final session = repo.createSession(mode: 'new')!;
    expect(session.senseIds, ['s0']);
    expect(session.lessonSenseIds, isEmpty);
    expect(session.stage, SessionStage.quiz);
    expect(session.questions.map((q) => q.question.kind), [QuizKind.listening]);
    expect(repo.progress('s0').initiallyComplete, isFalse);
  });

  test('same-day correction remains reachable without adding a new quota slot', () {
    repo.ensureTodayPlan();
    final old = passed()
        .map(
          (e) => LearningEvent.fromJson({
            ...e.toJson(),
            'learning_day': repo.learningDay,
            'occurred_at': now
                .subtract(const Duration(minutes: 2))
                .toIso8601String(),
          }),
        )
        .toList();
    merge([
      ...old,
      event('content_revision', {
        'affected_event_ids': [old.last.eventId],
      }, daysAgo: 0),
    ]);
    expect(repo.progress('s0').needsInitialRecheck, isTrue);
    repo.ensureTodayPlan();
    expect(
      repo.todayTasks().singleWhere((t) => t.senseId == 's0').kind,
      'new',
    );
    expect(repo.todayTasks(), hasLength(1));
    expect(repo.studyEntryState(mode: 'new').canStart, isTrue);
    final session = repo.createSession(mode: 'new')!;
    expect(session.senseIds, ['s0']);
    expect(session.lessonSenseIds, isEmpty);
    expect(session.questions.map((q) => q.question.kind), [QuizKind.listening]);
  });

  test('unread introduction still appears', () {
    taught(completed: 0);
    final session = repo.createSession(mode: 'new')!;
    expect(session.lessonSenseIds, ['s0']);
    expect(session.stage, SessionStage.teaching);
  });

  test('question-only revisions preserve the completed introduction', () async {
    taught();
    final words = [for (var i = 0; i < 3; i++) makeWord(i)];
    final raw = words.first.toJson();
    final senses = raw['senses'] as List;
    final sense = jsonMap(senses.first);
    final qs = sense['questions'] as List;
    qs[0] = {...jsonMap(qs[0]), 'prompt': 'Corrected question input'};
    senses[0] = {...sense, 'questions': qs};
    await repo.loadContent([
      WordEntry.fromJson(raw),
      ...words.skip(1),
    ], contentVersion: 'questions-corrected');
    expect(repo.createSession(mode: 'new')!.lessonSenseIds, isEmpty);
  });

  test('a genuinely changed definition still needs an introduction', () async {
    taught();
    final words = [for (var i = 0; i < 3; i++) makeWord(i)];
    final raw = words.first.toJson();
    raw['senses'] = [
      {...jsonMap((raw['senses'] as List).first), 'definition_zh': '实质不同的新义'},
    ];
    await repo.loadContent([
      WordEntry.fromJson(raw),
      ...words.skip(1),
    ], contentVersion: 'meaning-changed');
    expect(repo.createSession(mode: 'new')!.lessonSenseIds, ['s0']);
  });

  test('reset does not inherit completed introductions', () {
    taught();
    repo.resetLearning(confirmed: true);
    expect(repo.createSession(mode: 'new')!.lessonSenseIds, ['s0']);
  });

  test(
    'one pass under a changed meaning cannot reuse old initial completion',
    () async {
      merge(passed());
      final words = [for (var i = 0; i < 3; i++) makeWord(i)];
      final raw = words.first.toJson();
      raw['senses'] = [
        {...jsonMap((raw['senses'] as List).first), 'definition_zh': '实质不同的新义'},
      ];
      final changed = [WordEntry.fromJson(raw), ...words.skip(1)];
      await repo.loadContent(changed, contentVersion: 'new-meaning');
      ContentIndex.store(repo.db, 'new-meaning', '{}', changed);
      // Keep old completion only as history, and revoke its current evidence.
      merge([
        event('content_revision', {
          'affected_event_ids': repo
              .progress('s0')
              .answers
              .where((e) => e.payload['content_version'] == 'original')
              .map((e) => e.eventId)
              .toList(),
        }, daysAgo: 0),
        event('answer', {
          'word_id': 'w0',
          'sense_id': 's0',
          'kind': 'recall',
          'question_id': 'q-0-recall-0',
          'content_version': 'new-meaning',
          'raw_answer': 'word0',
          'outcome': 'independent',
          'correctness': 'correct',
          'scoring_version': 6,
          'hinted': false,
          'target_disclosed': false,
        }, daysAgo: 0),
      ]);
      expect(repo.progress('s0').needsInitialRecheck, isTrue);
      final group = repo.createSession(mode: 'review')!;
      expect(group.lessonSenseIds, ['s0']);
    },
  );

  test('actual repeated errors still cause focused teaching', () {
    taught();
    merge([
      for (var i = 0; i < 2; i++)
        event('answer', {
          'word_id': 'w0',
          'sense_id': 's0',
          'kind': 'recall',
          'question_id': 'q-0-recall-$i',
          'outcome': 'incorrect',
          'correctness': 'incorrect',
          'scoring_version': 6,
          'hinted': false,
          'target_disclosed': false,
        }, daysAgo: 0),
    ]);
    expect(repo.retryState('s0', QuizKind.recall).needsTeaching, isTrue);
    expect(repo.createSession(mode: 'new')!.lessonSenseIds, ['s0']);
  });
}
