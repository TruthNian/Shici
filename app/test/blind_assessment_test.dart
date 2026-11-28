// Necessary contracts for the new blind assessment. All events, media and
// profiles here are synthetic and isolated from the installed applications.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, prepareListeningFixture;

WordEntry blindWord(int index) {
  final original = makeWord(index);
  final senses = original.senses.map(
    (sense) => {
      ...sense.toJson(),
      'questions': [
        for (final question in sense.questions.where(
          (q) => !q.id.endsWith('-2'),
        ))
          {
            ...question.toJson(),
            'context': 'Independent sentence ${question.id.split('-').last}',
          },
      ],
    },
  );
  return WordEntry.fromJson({
    ...original.toJson(),
    'senses': senses.toList(),
    'modules': {
      '12': {'category': index < 10 ? 'daily' : 'academic_work'},
    },
  });
}

void main() {
  late Directory temp;
  late AppRepository repo;
  final now = DateTime.utc(2026, 10, 13, 0);
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-blind-assessment-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'blind-fixture',
      clock: () => now,
    );
    await repo.loadContent(
      List.generate(20, blindWord),
      contentVersion: 'blind-v1',
    );
    repo.setSetting('new_limit', 4, shared: true);
    repo.setSetting('review_limit', 0, shared: true);
  });
  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  test('blind assessment samples the full mixed library and retains hidden session/playback state across reopen, sync and backup', () async {
    repo.mergeRemoteEvents([
      for (final kind in QuizKind.values)
        LearningEvent(
          eventId: 'already-passed-${kind.name}',
          deviceId: 'peer',
          deviceSeq: kind.index + 1,
          generationId: repo.generationId,
          type: 'answer',
          utc: now.subtract(const Duration(days: 1)),
          learningDay: LearningEngine.dayAfter(repo.learningDay, -1),
          payload: {
            'sense_id': 's0',
            'word_id': 'w0',
            'kind': kind.name,
            'question_id': 'q-0-${kind.name}-0',
            'outcome': 'independent',
            'feedback_revealed': false,
          },
        ).toJson(),
    ], 3);
    repo.createSession(senseId: 's1');
    final dailyIds = repo.todayTasks().map((t) => t.senseId).toSet();
    final session = repo.createBlindTestSession()!;
    expect(session.senseIds, hasLength(10));
    expect(session.blindTest, isTrue);
    expect(session.targetDisclosed, isFalse);
    expect(session.lessonSenseIds, isEmpty);
    expect(session.senseIds, isNot(contains('s0')));
    expect(session.senseIds, isNot(contains('s1')));
    expect(session.questions.map((q) => q.wordId).toSet(), hasLength(10));
    expect(session.senseIds.any((id) => !dailyIds.contains(id)), isTrue);
    final categories = session.senseIds.map(
      (id) => jsonMap(repo.wordForSense(id)!.modules['12'])['category'],
    );
    expect(categories.where((category) => category == 'daily'), hasLength(5));
    expect(
      categories.where((category) => category == 'academic_work'),
      hasLength(5),
    );
    session.draft = 'unfinished input';
    session.playedListeningQuestions.add('previously-started-sentence');
    repo.saveSession(session, sync: true);
    final saved = session.toJson();
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      clock: () => now,
    );
    expect(repo.resumeSession(session.id).toJson(), saved);

    final peer = await AppRepository.init(
      '${temp.path}/peer',
      '${temp.path}/peer-media',
      clock: () => now,
    );
    try {
      await peer.loadContent(
        List.generate(20, blindWord),
        contentVersion: 'blind-v1',
      );
      peer.mergeRemoteEvents(
        repo.allEvents().map((e) => e.toJson()).toList(),
        100,
      );
      expect(peer.sessionById(session.id)!.toJson(), saved);
    } finally {
      peer.close();
    }
    await installFixtureMedia(repo);
    final backup = await repo.exportBackup();
    final fresh = await AppRepository.init(
      '${temp.path}/fresh',
      '${temp.path}/fresh-media',
      clock: () => now,
    );
    try {
      await fresh.restoreBackup(backup, confirmed: true);
      final restored = fresh.loadSession()!;
      expect(restored.blindTest, isTrue);
      expect(restored.targetDisclosed, isFalse);
      expect(restored.draft, session.draft);
      expect(
        restored.playedListeningQuestions,
        session.playedListeningQuestions,
      );
      expect(
        restored.questions.map((q) => q.toJson()),
        session.questions.map((q) => q.toJson()),
      );
    } finally {
      fresh.close();
    }
    final legacyJson = {...saved}
      ..remove('blind_test')
      ..remove('target_disclosed')
      ..remove('target_disclosure_source')
      ..remove('played_listening_questions');
    final legacy = StudySession.fromJson(legacyJson);
    expect(legacy.blindTest, isFalse);
    expect(legacy.targetDisclosed, isFalse);
    expect(legacy.playedListeningQuestions, isEmpty);
    final oldSingle = StudySession.fromJson({
      ...legacyJson,
      'sense_ids': ['s0'],
    });
    expect(oldSingle.targetDisclosed, isTrue);
    expect(oldSingle.targetDisclosureSource, 'legacy_single_target');
  });

  test('blind rounds vary independently, prefer new contexts, defer feedback and skip verified senses in later new learning', () {
    final session = repo.createBlindTestSession()!;
    final initial = repo.stats();
    expect(initial.knownTasks, 0);
    expect(initial.confirmedKnownTasks, 0);
    expect(initial.pendingKnownTasks, 10);
    expect(initial.plannedKnownTasks, 10);
    expect(initial.completedTasks, 0);
    final questions = [...session.questions];
    final rounds = [
      for (final kind in QuizKind.values)
        questions
            .where((q) => q.question.kind == kind)
            .map((q) => q.senseId)
            .toList(),
    ];
    expect(
      questions.take(10).every((q) => q.question.kind == QuizKind.recall),
      isTrue,
    );
    expect(
      questions
          .skip(10)
          .take(10)
          .every((q) => q.question.kind == QuizKind.listening),
      isTrue,
    );
    expect(
      questions.skip(20).every((q) => q.question.kind == QuizKind.meaning),
      isTrue,
    );
    final ordered = LearningEngine.orderQuestions(
      questions,
      seed: 42,
      independentRoundOrder: true,
    );
    final orderedRounds = [
      for (final kind in QuizKind.values)
        ordered
            .where((q) => q.question.kind == kind)
            .map((q) => q.senseId)
            .toList(),
    ];
    expect(orderedRounds[1], isNot(orderedRounds[0]));
    expect(orderedRounds[2], isNot(orderedRounds[1]));
    final previous = <String, int>{};
    for (var index = 0; index < ordered.length; index++) {
      final last = previous[ordered[index].senseId];
      if (last != null) expect(index - last - 1, greaterThanOrEqualTo(3));
      previous[ordered[index].senseId] = index;
    }
    expect(rounds.every((round) => round.length == 10), isTrue);
    for (final id in session.senseIds) {
      final spellingProbe = questions.indexWhere(
        (q) => q.senseId == id && q.question.kind == QuizKind.listening,
      );
      final writtenInput = questions.indexWhere(
        (q) => q.senseId == id && q.question.kind == QuizKind.meaning,
      );
      expect(spellingProbe, lessThan(writtenInput));
      final byKind = {
        for (final item in questions.where((q) => q.senseId == id))
          item.question.kind: item.question.context,
      };
      expect(byKind[QuizKind.recall], isNot(byKind[QuizKind.meaning]));
      expect(byKind[QuizKind.meaning], isNot(byKind[QuizKind.listening]));
    }
    var count = 0;
    while (session.stage != SessionStage.result) {
      expect(session.stage, SessionStage.quiz);
      final q = session.currentQuestion!.question;
      if (q.kind == QuizKind.listening) {
        repo.markListeningPlayed(session);
        repo.lockListeningAnswer(session, q.answer);
        repo.markListeningContextPlayed(session);
      }
      expect(repo.submit(session, q.answer).outcome, AnswerOutcome.independent);
      count++;
      if (count == 1) {
        final partial = repo.stats();
        expect(partial.knownTasks, 0);
        expect(partial.confirmedKnownTasks, 0);
        expect(partial.pendingKnownTasks, 10);
        expect(partial.todayTasks, initial.todayTasks);
        expect(partial.newTasks, initial.newTasks);
        expect(partial.todayAnswers, 1);
        expect(partial.completedTasks, 0);
        expect(repo.exportCsv().split('\r\n'), hasLength(2));
      }
      expect(session.revealedAt, isEmpty);
      if (count < 30) {
        expect(session.stage, SessionStage.quiz);
        expect(
          repo.allEvents().where((e) => e.type == 'feedback_revealed'),
          isEmpty,
        );
      }
    }
    expect(count, 30);
    expect(
      repo
          .allEvents()
          .where((e) => e.type == 'answer')
          .every((e) => e.payload['feedback_revealed'] == false),
      isTrue,
    );
    expect(
      repo.allEvents().where((e) => e.type == 'feedback_revealed'),
      hasLength(10),
    );
    for (final id in session.senseIds) {
      expect(repo.progress(id).initiallyComplete, isTrue);
    }
    repo.ensureTodayPlan();
    expect(
      repo
          .todayTasks()
          .where((t) => t.kind == 'new')
          .any((t) => session.senseIds.contains(t.senseId)),
      isFalse,
    );
    expect(repo.stats().knownTasks, 10);
    expect(repo.stats().confirmedKnownTasks, 10);
    expect(repo.stats().pendingKnownTasks, 0);
    expect(repo.stats().plannedKnownTasks, 10);
    expect(repo.stats().completedTasks, 10);
  });

  test('blind tail uses only necessary real reviews and partial words keep passed abilities despite exhausted variants', () async {
    var scenarioNow = now;
    Future<AppRepository> fresh(String name) async {
      final fixture = await AppRepository.init(
        '${temp.path}/$name',
        '${temp.path}/$name-media',
        deviceId: name,
        clock: () => scenarioNow,
      );
      await fixture.loadContent(
        List.generate(6, makeWord),
        contentVersion: 'six-word-tail',
      );
      fixture.setSetting('new_limit', 0, shared: true);
      fixture.setSetting('review_limit', 0, shared: true);
      return fixture;
    }

    LearningEvent pass(
      AppRepository fixture,
      int word,
      QuizKind kind,
      int sequence, {
      int variant = 0,
      int daysAgo = 0,
    }) => LearningEvent(
      eventId: 'pass-$word-${kind.name}-$variant',
      deviceId: 'prior-valid-evidence',
      deviceSeq: sequence,
      generationId: fixture.generationId,
      type: 'answer',
      utc: scenarioNow.subtract(Duration(days: daysAgo)),
      learningDay: LearningEngine.dayAfter(fixture.learningDay, -daysAgo),
      payload: {
        'sense_id': 's$word',
        'word_id': 'w$word',
        'kind': kind.name,
        'question_id': 'q-$word-${kind.name}-$variant',
        'outcome': 'independent',
        'feedback_revealed': false,
      },
    );

    for (final remaining in [1, 2, 3]) {
      scenarioNow = now;
      final fixture = await fresh('tail-$remaining');
      try {
        var sequence = 0;
        fixture.mergeRemoteEvents([
          for (var word = 0; word < 6 - remaining; word++)
            for (final kind in QuizKind.values)
              pass(
                fixture,
                word,
                kind,
                ++sequence,
                daysAgo: remaining == 1 && word == 4 ? 0 : 1,
              ).toJson(),
        ], sequence);
        // The last target can use three due reviews while avoiding an occupied
        // review and a word already completed today. No filler is fabricated.
        StudySession? occupied;
        if (remaining == 1) occupied = fixture.createSession(senseId: 's0');
        if (remaining == 2) {
          scenarioNow = scenarioNow.add(const Duration(days: 1));
        }
        final targets = {
          for (var word = 6 - remaining; word < 6; word++) 's$word',
        };
        final beforeTasks = {
          for (final task in fixture.todayTasks())
            task.id: jsonEncode(task.toJson()),
        };
        final originalAnswers = {
          for (final event in fixture.allEvents().where(
            (e) => e.type == 'answer',
          ))
            event.eventId: event.encode(),
        };
        final initiallyKnown = fixture.stats().confirmedKnownTasks;
        final session = fixture.createBlindTestSession()!;
        final helpers = session.senseIds.toSet().difference(targets);
        expect(session.questions.map((q) => q.wordId).toSet(), hasLength(4));
        expect(session.senseIds.toSet(), containsAll(targets));
        expect(helpers, hasLength(4 - remaining));
        expect(session.reviewSenseIds.toSet(), helpers);
        expect(session.targetDisclosed, isFalse);
        expect(session.lessonSenseIds, isEmpty);
        if (occupied != null) {
          expect(session.senseIds, isNot(contains('s0')));
          expect(helpers, {'s1', 's2', 's3'});
          expect(fixture.sessionById(occupied.id)!.toJson(), occupied.toJson());
        }
        for (final id in helpers) {
          final p = fixture.progress(id);
          expect(p.due(scenarioNow, learningDay: fixture.learningDay), isTrue);
          expect(session.requiredKindsBySense[id], [QuizKind.recall]);
          expect(
            session.requiredKindsBySense[id],
            LearningEngine.requiredKinds(
              p,
              scenarioNow,
              learningDay: fixture.learningDay,
            ),
          );
          expect(
            fixture.todayTasks().singleWhere((task) => task.senseId == id).kind,
            'review',
          );
        }
        final afterCreation = {
          for (final task in fixture.todayTasks())
            task.id: jsonEncode(task.toJson()),
        };
        for (final entry in beforeTasks.entries) {
          expect(afterCreation[entry.key], entry.value);
        }
        final taskIds = fixture.todayTasks().map((task) => task.id).toSet();
        expect(taskIds, hasLength(fixture.todayTasks().length));
        final verifiedBefore = fixture.stats().verifiedWords;
        expect(verifiedBefore, 6 - remaining);
        while (session.stage != SessionStage.result) {
          final item = session.currentQuestion!;
          final before = fixture.stats().verifiedWords;
          prepareListeningFixture(fixture, session, item.question.answer);
          expect(
            fixture.submit(session, item.question.answer).outcome,
            AnswerOutcome.independent,
          );
          if (helpers.contains(item.senseId)) {
            expect(fixture.stats().verifiedWords, before);
          }
        }
        expect(fixture.stats().verifiedWords, verifiedBefore + remaining);
        expect(fixture.stats().confirmedKnownTasks, initiallyKnown + remaining);
        expect(
          fixture.allEvents().where((e) => e.type == 'review_completed'),
          hasLength(helpers.length),
        );
        expect(fixture.createBlindTestSession(), isNull);
        expect(fixture.todayTasks().map((task) => task.id).toSet(), taskIds);
        expect(fixture.todayTasks(), hasLength(taskIds.length));
        final afterAnswers = {
          for (final event in fixture.allEvents().where(
            (e) => e.type == 'answer',
          ))
            event.eventId: event.encode(),
        };
        for (final entry in originalAnswers.entries) {
          expect(afterAnswers[entry.key], entry.value);
        }
      } finally {
        fixture.close();
      }
    }

    scenarioNow = now;
    final partial = await fresh('partial-exhausted');
    try {
      partial.mergeRemoteEvents([
        for (var variant = 0; variant < 3; variant++)
          pass(
            partial,
            0,
            QuizKind.recall,
            variant + 1,
            variant: variant,
          ).toJson(),
        pass(partial, 0, QuizKind.listening, 4).toJson(),
      ], 4);
      scenarioNow = scenarioNow.add(const Duration(seconds: 1));
      expect(
        LearningEngine.chooseQuestion(
          partial.sense('s0')!,
          QuizKind.recall,
          partial.progress('s0'),
          partial.learningDay,
        ),
        isNull,
      );
      final priorAnswers = {
        for (final event in partial.allEvents().where(
          (e) => e.type == 'answer',
        ))
          event.eventId: event.encode(),
      };
      final session = partial.createBlindTestSession()!;
      expect(session.senseIds, contains('s0'));
      expect(session.requiredKindsBySense['s0'], [QuizKind.meaning]);
      expect(
        session.questions
            .where((q) => q.senseId == 's0')
            .map((q) => q.question.kind),
        [QuizKind.meaning],
      );
      while (session.stage != SessionStage.result) {
        final question = session.currentQuestion!.question;
        prepareListeningFixture(partial, session, question.answer);
        expect(
          partial.submit(session, question.answer).outcome,
          AnswerOutcome.independent,
        );
      }
      expect(partial.progress('s0').initiallyComplete, isTrue);
      final afterAnswers = {
        for (final event in partial.allEvents().where(
          (e) => e.type == 'answer',
        ))
          event.eventId: event.encode(),
      };
      for (final entry in priorAnswers.entries) {
        expect(afterAnswers[entry.key], entry.value);
      }
    } finally {
      partial.close();
    }
  });

  test('old blind spelling exposure survives spacing, late sync and restored group IDs without rewriting answers or order', () async {
    final old = repo.createBlindTestSession()!;
    final senseOrder = old.questions
        .where((q) => q.question.kind == QuizKind.recall)
        .map((q) => q.senseId)
        .toList();
    final questions = [...old.questions];
    // Simulate the previously released recall/meaning/listening saved plan.
    old.questions
      ..clear()
      ..addAll([
        for (final kind in QuizKind.values)
          for (final id in senseOrder)
            questions.singleWhere(
              (q) => q.senseId == id && q.question.kind == kind,
            ),
      ]);
    repo.saveSession(old, sync: true);
    final oldOrder = jsonEncode(old.toJson()['questions']);
    while (old.currentQuestion!.question.kind != QuizKind.listening) {
      repo.submit(old, old.currentQuestion!.question.answer);
    }
    final target = old.currentQuestion!;
    final meaning = repo.allEvents().firstWhere(
      (e) =>
          e.type == 'answer' &&
          e.payload['word_id'] == target.wordId &&
          e.payload['kind'] == 'meaning',
    );
    expect(meaning.payload['feedback_revealed'], false);
    expect(
      repo.progress(target.senseId).passedKinds,
      contains(QuizKind.recall),
    );
    final originals = {for (final e in repo.allEvents()) e.eventId: e.encode()};
    await installFixtureMedia(repo);
    final point = repo.createRestorePoint(reason: 'important');
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      clock: () => now,
    );
    final resumed = repo.loadSession()!;
    expect(jsonEncode(resumed.toJson()['questions']), oldOrder);
    void prepare(StudySession session) {
      repo.markListeningPlayed(session);
      repo.lockListeningAnswer(
        session,
        session.currentQuestion!.question.answer,
      );
      repo.markListeningContextPlayed(session);
    }

    prepare(resumed);
    final answer = repo.submit(
      resumed,
      resumed.currentQuestion!.question.answer,
    );
    expect(answer.outcome, AnswerOutcome.hinted);
    final causal = LearningEngine.causalOrder(repo.allEvents());
    final from = causal.indexWhere((e) => e.eventId == meaning.eventId);
    final to = causal.indexWhere((e) => e.eventId == answer.eventId);
    expect(
      causal
          .sublist(from + 1, to)
          .where(
            (e) =>
                e.type == 'answer' && e.payload['sense_id'] != target.senseId,
          )
          .length,
      greaterThanOrEqualTo(3),
    );
    expect(repo.stats().verifiedWords, 0);
    repo.restorePoint(point.id, confirmed: true);
    final restored = repo.loadSession()!;
    expect(restored.id, isNot(old.id));
    expect(jsonEncode(restored.toJson()['questions']), oldOrder);
    prepare(restored);
    expect(
      repo.submit(restored, restored.currentQuestion!.question.answer).outcome,
      AnswerOutcome.hinted,
    );
    for (final event in repo.allEvents().where(
      (e) => originals.containsKey(e.eventId),
    )) {
      expect(event.encode(), originals[event.eventId]);
    }

    final peer = await AppRepository.init(
      '${temp.path}/late-data',
      '${temp.path}/late-media',
      deviceId: 'peer',
      clock: () => now,
    );
    try {
      await peer.loadContent(
        List.generate(20, blindWord),
        contentVersion: 'blind-v1',
      );
      final remote = StudySession(
        id: 'old-client-group',
        generationId: peer.generationId,
        learningDay: peer.learningDay,
        senseIds: ['s0', 's1', 's2', 's3'],
        lessonSenseIds: [],
        directTest: true,
        blindTest: true,
        stage: SessionStage.quiz,
        questions: [
          for (final kind in QuizKind.values)
            for (var i = 0; i < 4; i++)
              SessionQuestion(
                senseId: 's$i',
                wordId: 'w$i',
                question: peer
                    .sense('s$i')!
                    .questions
                    .firstWhere((q) => q.kind == kind),
              ),
        ],
      );
      LearningEvent event(
        String id,
        int sequence,
        String type,
        Map<String, dynamic> payload,
      ) => LearningEvent(
        eventId: id,
        deviceId: 'old-client',
        deviceSeq: sequence,
        generationId: peer.generationId,
        type: type,
        learningDay: peer.learningDay,
        utc: now,
        payload: payload,
      );
      Map<String, dynamic> input(String kind, int index) => {
        'session_id': remote.id,
        'word_id': 'w$index',
        'sense_id': 's$index',
        'kind': kind,
        'question_id': peer
            .sense('s$index')!
            .questions
            .firstWhere((q) => q.kind.name == kind)
            .id,
        'raw_answer': kind == 'meaning' ? '词义$index' : 'word$index',
        'outcome': 'independent', 'feedback_revealed': false,
        // Old payloads may rely on the saved group to identify blind mode.
      };
      final published = event('late-meaning', 2, 'answer', input('meaning', 0));
      final listened = event(
        'old-independent-listening',
        6,
        'answer',
        input('listening', 0),
      );
      peer.mergeRemoteEvents([
        event('old-group', 1, 'session_saved', {
          'session': remote.toJson(),
        }).toJson(),
        for (var i = 1; i <= 3; i++)
          event('other-$i', i + 2, 'answer', input('recall', i)).toJson(),
        listened.toJson(),
      ], 5);
      expect(peer.progress('s0').passedKinds, contains(QuizKind.listening));
      final raw = peer
          .allEvents()
          .firstWhere((e) => e.eventId == listened.eventId)
          .encode();
      peer.mergeRemoteEvents([published.toJson()], 6);
      expect(
        peer.progress('s0').effectiveOutcomes[listened.eventId],
        AnswerOutcome.hinted,
      );
      expect(
        peer.progress('s0').passedKinds,
        isNot(contains(QuizKind.listening)),
      );
      expect(
        peer
            .allEvents()
            .firstWhere((e) => e.eventId == listened.eventId)
            .encode(),
        raw,
      );
      final laterRecall = event(
        'abnormal-later-recall',
        7,
        'answer',
        input('recall', 0),
      );
      peer.mergeRemoteEvents([laterRecall.toJson()], 7);
      expect(
        peer.progress('s0').effectiveOutcomes[laterRecall.eventId],
        AnswerOutcome.hinted,
      );
      final active = peer.allEvents();
      expect(
        LearningEngine.effectiveOutcomes(active.reversed.toList()),
        LearningEngine.effectiveOutcomes(active),
      );

      // A saved current meaning input is exposure even before its answer arrives;
      // a future snapshot is never applied retroactively to an earlier answer.
      remote.index = 4;
      Map<String, dynamic> group(String id) => {...remote.toJson(), 'id': id};
      Map<String, dynamic> listening(String id) => {
        ...input('listening', 0),
        'session_id': id,
        'blind_test': true,
      };
      final before = event('current-meaning', 10, 'session_saved', {
        'session': group('past-input'),
      });
      final afterInput = event(
        'after-current-meaning',
        11,
        'answer',
        listening('past-input'),
      );
      expect(
        LearningEngine.effectiveOutcomes([
          afterInput,
          before,
        ])[afterInput.eventId],
        AnswerOutcome.hinted,
      );
      final beforeInput = event(
        'before-future-meaning',
        12,
        'answer',
        listening('future-input'),
      );
      final future = event('future-meaning', 13, 'session_saved', {
        'session': group('future-input'),
      });
      expect(
        LearningEngine.effectiveOutcomes([
          future,
          beforeInput,
        ])[beforeInput.eventId],
        AnswerOutcome.independent,
      );
      final unknownMeaning = event('unclassified-meaning', 14, 'answer', {
        ...input('meaning', 0),
        'session_id': 'unknown-group',
      });
      final unknownListening = event('unclassified-listening', 15, 'answer', {
        ...input('listening', 0),
        'session_id': 'unknown-group',
      });
      final futureClassification = event(
        'later-blind-metadata',
        16,
        'session_saved',
        {'session': group('unknown-group')},
      );
      expect(
        LearningEngine.effectiveOutcomes([
          futureClassification,
          unknownListening,
          unknownMeaning,
        ])[unknownListening.eventId],
        AnswerOutcome.independent,
      );
      final afterClassification = event('after-blind-metadata', 17, 'answer', {
        ...input('listening', 0),
        'session_id': 'unknown-group',
      });
      expect(
        LearningEngine.effectiveOutcomes([
          afterClassification,
          futureClassification,
          unknownListening,
          unknownMeaning,
        ])[afterClassification.eventId],
        AnswerOutcome.hinted,
      );

      // A snapshot's attempt reference must resolve to an already reached real
      // meaning answer; future referenced answers do not seed past exposure.
      remote.index = 8;
      remote.attempts.add(
        AttemptResult(
          eventId: 'future-referenced-meaning',
          senseId: 's0',
          questionId: input('meaning', 0)['question_id'] as String,
          rawAnswer: '词义0',
          outcome: AnswerOutcome.independent,
        ),
      );
      final prematureReference = event(
        'premature-meaning-reference',
        18,
        'session_saved',
        {'session': group('future-reference')},
      );
      final beforeReference = event(
        'before-referenced-meaning',
        19,
        'answer',
        listening('future-reference'),
      );
      final referencedMeaning = event(
        'future-referenced-meaning',
        20,
        'answer',
        {
          ...input('meaning', 0),
          'session_id': 'future-reference',
          'blind_test': true,
        },
      );
      expect(
        LearningEngine.effectiveOutcomes([
          referencedMeaning,
          beforeReference,
          prematureReference,
        ])[beforeReference.eventId],
        AnswerOutcome.independent,
      );
    } finally {
      peer.close();
    }
  });

  test('blind failures defer remedial teaching, listening requires actual playback and later lookup still contaminates', () async {
    final session = repo.createBlindTestSession()!;
    final failedSense = session.currentQuestion!.senseId;
    expect(
      repo.submit(session, 'wrong answer').outcome,
      AnswerOutcome.incorrect,
    );
    expect(session.stage, SessionStage.quiz);
    expect(session.lessonSenseIds, isEmpty);
    expect(
      repo.todayTasks().singleWhere((t) => t.senseId == failedSense).kind,
      'remedial',
    );
    while (session.currentQuestion!.question.kind != QuizKind.listening) {
      final q = session.currentQuestion!.question;
      repo.submit(session, q.answer);
    }
    final before = repo.allEvents().where((e) => e.type == 'answer').length;
    final q = session.currentQuestion!.question;
    expect(() => repo.submit(session, q.answer), throwsStateError);
    expect(repo.allEvents().where((e) => e.type == 'answer').length, before);
    repo.markListeningPlayed(session);
    repo.lockListeningAnswer(session, q.answer);
    repo.markListeningContextPlayed(session);
    repo.registerLookup(session.currentQuestion!.wordId);
    expect(repo.submit(session, q.answer).outcome, AnswerOutcome.hinted);
    expect(session.stage, SessionStage.quiz);
    expect(session.lessonSenseIds, isEmpty);
    final unplayedNext = session.currentQuestion!.question;
    expect(unplayedNext.kind, QuizKind.listening);
    expect(
      repo.submit(session, '', disputed: true).outcome,
      AnswerOutcome.disputed,
    );
    expect(session.playedListeningQuestions, isNot(contains(unplayedNext.id)));

    // Build exactly the observed100 ordinary+10 pool-external confirmation
    // state through public planning APIs, without controlling random targets.
    var quotaNow = now;
    final quota = await AppRepository.init(
      '${temp.path}/quota',
      '${temp.path}/quota-media',
      clock: () => quotaNow,
    );
    try {
      await quota.loadContent(
        List.generate(110, blindWord),
        contentVersion: 'quota',
      );
      quota.setSetting('new_limit', 0, shared: true);
      quota.setSetting('review_limit', 0, shared: true);
      final blind = quota.createBlindTestSession()!;
      quotaNow = quotaNow.add(const Duration(seconds: 1));
      quota.setSetting('new_limit', 100, shared: true);
      quota.ensureTodayPlan();
      final protected = quota.createSession(mode: 'new')!;
      final original = {
        for (final event in quota.allEvents()) event.eventId: event.encode(),
      };
      final originalGeneration = quota.generationId;
      final before = quota.stats();
      expect(before.newTasks, 100);
      expect(before.pendingKnownTasks, 10);
      expect(before.todayTasks, 110);
      expect(
        quota
            .todayTasks()
            .where((t) => t.kind == 'new')
            .any((t) => blind.senseIds.contains(t.senseId)),
        isFalse,
      );
      while (blind.stage != SessionStage.result) {
        final question = blind.currentQuestion!.question;
        if (question.kind == QuizKind.listening) {
          quota.markListeningPlayed(blind);
        }
        final attempt = question.kind == QuizKind.listening
            ? quota.skipListeningAnswer(blind)
            : quota.submit(blind, '');
        expect(attempt.outcome, AnswerOutcome.incorrect);
        expect(quota.stats().newTasks, 100);
      }
      final after = quota.stats();
      expect(after.newTasks, 100);
      expect(after.todayTasks, 100);
      expect(after.todayAnswers, 30);
      expect(after.confirmedKnownTasks, 0);
      expect(after.pendingKnownTasks, 0);
      final remedial = quota
          .todayTasks()
          .where((t) => t.kind == 'remedial')
          .toList();
      expect(remedial, hasLength(10));
      expect(remedial.every((t) => t.started && !t.completed), isTrue);
      expect(remedial.map((t) => t.senseId).toSet(), blind.senseIds.toSet());
      for (final id in protected.senseIds) {
        expect(
          quota.todayTasks().singleWhere((t) => t.senseId == id).started,
          isTrue,
        );
      }
      final actual = {
        for (final event in quota.allEvents()) event.eventId: event.encode(),
      };
      for (final entry in original.entries) {
        expect(actual[entry.key], entry.value);
      }
      expect(quota.generationId, originalGeneration);
      expect(
        quota.allEvents().where((event) => event.type == 'answer'),
        hasLength(30),
      );
    } finally {
      quota.close();
    }
  });

  test('a selected single-word direct practice persistently discloses its target and cannot supply independent evidence', () {
    final session = repo.createSession(senseId: 's0', directTest: true)!;
    expect(session.requiredKindsBySense['s0'], QuizKind.values);
    expect(session.blindTest, isFalse);
    expect(session.targetDisclosed, isTrue);
    expect(session.targetDisclosureSource, 'selected_sense');
    while (session.stage != SessionStage.result) {
      if (session.stage == SessionStage.teaching) {
        repo.advanceTeaching(session);
        continue;
      }
      if (session.currentQuestion!.question.kind == QuizKind.listening) {
        repo.markListeningPlayed(session);
        repo.lockListeningAnswer(
          session,
          session.currentQuestion!.question.answer,
        );
        repo.markListeningContextPlayed(session);
      }
      final result = repo.submit(
        session,
        session.currentQuestion!.question.answer,
      );
      expect(result.outcome, AnswerOutcome.hinted);
      repo.advanceFeedback(session);
    }
    expect(repo.progress('s0').passedKinds, isEmpty);
    expect(repo.stats().completedTasks, 1);
    expect(
      repo
          .todayTasks()
          .singleWhere((task) => task.senseId == 's0')
          .practiceOnly,
      isTrue,
    );
    final restored = repo.sessionById(session.id)!;
    expect(restored.targetDisclosed, isTrue);
    expect(
      repo
          .allEvents()
          .where((e) => e.type == 'answer')
          .every((e) => e.payload['target_disclosed'] == true),
      isTrue,
    );
    expect(jsonEncode(restored.toJson()), contains('selected_sense'));
  });
}
