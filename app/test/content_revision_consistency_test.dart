// Submitted responses remain immutable across import/sync. Unanswered positions
// may adopt a corrected grading key while preserving their original input.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

const _sense = 'w-absence-core';
const _recall = '$_sense-recall-1';

List<WordEntry> _edition({String change = ''}) {
  final word = WordEntry(
    id: 'w-absence',
    lemma: 'absence',
    ipaUs: '/ˈæb.səns/',
    ipaUk: '/ˈæb.səns/',
    audioUs: 'audio/us/absence.mp3',
    audioUk: 'audio/uk/absence.mp3',
    senses: [
      SenseEntry(
        id: _sense,
        pos: 'noun',
        definitionEn: change == 'definition'
            ? 'the fact that something does not exist'
            : 'not being in a place where you are expected',
        definitionZh: '缺席；不在',
        teaching: true,
        questions: [
          QuizQuestion(
            id: _recall,
            kind: QuizKind.recall,
            prompt: change == 'prompt'
                ? 'Leo will answer emails during my ____.'
                : 'Her ____ left the team without a goalkeeper.',
            context: change == 'prompt'
                ? 'Leo will answer emails during my absence.'
                : 'Her absence left the team without a goalkeeper.',
            answer: change == 'recall-key' ? 'presence' : 'absence',
            accepted: [
              change == 'recall-key' ? 'presence' : 'absence',
              if (change == 'accepted') 'absences',
            ],
            version: change == 'accepted' ? 2 : 1,
          ),
          QuizQuestion(
            id: '$_sense-meaning-1',
            kind: QuizKind.meaning,
            prompt:
                'Explain absence in: Please explain your absence yesterday.',
            answer: change == 'meaning-key' ? '不存在' : '缺席',
            accepted: [change == 'meaning-key' ? '不存在' : '缺席'],
            choices: ['缺席', '不存在', '出席'],
          ),
          QuizQuestion(
            id: '$_sense-listening-1',
            kind: QuizKind.listening,
            prompt:
                'Listen, lock the word, then identify its contextual meaning.',
            context: change == 'listening-context'
                ? 'The absence of light made the room dark.'
                : 'His absence from class was noticed.',
            answer: 'absence',
            accepted: ['absence'],
            audio: 'audio/listening/absence-1.mp3',
            meaningAnswer: '缺席',
            meaningChoices: ['缺席', '出席', '延迟'],
          ),
        ],
      ),
    ],
  );
  return [word, ...List.generate(4, (i) => makeWord(i + 1))];
}

StudySession _cold(AppRepository repo, QuizKind kind) {
  final session = repo.createBlindTestSession()!;
  final item = session.questions.firstWhere(
    (item) => item.senseId == _sense && item.question.kind == kind,
  );
  session.questions
    ..remove(item)
    ..insert(0, item);
  repo.saveSession(session, sync: true);
  return session;
}

AttemptResult _answer(AppRepository repo, StudySession session, String raw) {
  final question = session.currentQuestion!.question;
  if (question.kind == QuizKind.listening) {
    repo.markListeningPlayed(session);
    repo.lockListeningAnswer(session, raw);
    repo.markListeningContextPlayed(session);
  }
  return repo.submit(session, raw, meaningAnswer: question.meaningAnswer);
}

void main() {
  late Directory temp;
  final repos = <AppRepository>[];
  var sequence = 0;

  Future<AppRepository> open() async {
    final id = '${sequence++}';
    final repo = await AppRepository.init(
      '${temp.path}/data-$id',
      '${temp.path}/media-$id',
      deviceId: 'revision-consistency-$id',
      clock: () => DateTime.utc(2026, 10, 25, 3),
    );
    repos.add(repo);
    await repo.loadContent(_edition(), contentVersion: 'source-v1');
    await installFixtureMedia(repo);
    return repo;
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-revision-consistency-');
  });
  tearDown(() async {
    for (final repo in repos) {
      repo.close();
    }
    repos.clear();
    await temp.delete(recursive: true);
  });

  test(
    'paused canonical answer survives an accepted-inflection addition',
    () async {
      final repo = await open();
      final session = _cold(repo, QuizKind.recall);
      final frozen = session.currentQuestion!.question.toJson();
      await repo.loadContent(
        _edition(change: 'accepted'),
        contentVersion: 'new-v2',
      );
      final result = _answer(repo, session, 'absence');
      expect(result.outcome, AnswerOutcome.independent);
      expect(session.currentQuestion?.question.id == _recall, isFalse);
      final adopted = session.questions.first;
      expect(adopted.question.prompt, frozen['prompt']);
      expect(adopted.question.context, frozen['context']);
      expect(adopted.question.audio, frozen['audio']);
      expect(adopted.question.accepted, ['absence', 'absences']);
      expect(adopted.gradingContentVersion, 'new-v2');
      expect(repo.answerById(result.eventId)!.payload['stale_content'], isNull);
      expect(repo.progress(_sense).passedKinds, {QuizKind.recall});
    },
  );

  test(
    'paused newly accepted response uses a verified corrected grading key',
    () async {
      final repo = await open();
      final session = _cold(repo, QuizKind.recall);
      await repo.loadContent(
        _edition(change: 'accepted'),
        contentVersion: 'new-v2',
      );
      final result = _answer(repo, session, 'absences');
      expect(result.outcome, AnswerOutcome.independent);
      final saved = repo.answerById(result.eventId)!.payload;
      expect(saved['raw_answer'], 'absences');
      expect(saved['stale_content'], isNull);
      expect(saved['content_version'], 'source-v1');
      expect(saved['grading_content_version'], 'new-v2');
      expect(repo.progress(_sense).passedKinds, {QuizKind.recall});
    },
  );

  test(
    'paused changed presentation is detected even without a version increment',
    () async {
      final repo = await open();
      final session = _cold(repo, QuizKind.recall);
      await repo.loadContent(
        _edition(change: 'prompt'),
        contentVersion: 'new-v2',
      );
      final result = _answer(repo, session, 'absence');
      expect(result.outcome, AnswerOutcome.disputed);
      expect(
        repo.answerById(result.eventId)!.payload['original_outcome'],
        'independent',
      );
    },
  );

  for (final scenario in [
    (
      change: 'accepted',
      kind: QuizKind.recall,
      raw: 'absence',
      disputed: false,
    ),
    (
      change: 'accepted',
      kind: QuizKind.recall,
      raw: 'absences',
      disputed: true,
    ),
    (
      change: 'recall-key',
      kind: QuizKind.recall,
      raw: 'absence',
      disputed: true,
    ),
    (change: 'meaning-key', kind: QuizKind.meaning, raw: '缺席', disputed: true),
    (
      change: 'listening-context',
      kind: QuizKind.listening,
      raw: 'absence',
      disputed: true,
    ),
    (
      change: 'definition',
      kind: QuizKind.recall,
      raw: 'absence',
      disputed: true,
    ),
  ]) {
    test(
      'before/after import convergence for ${scenario.change}/${scenario.raw}',
      () async {
        final source = await open();
        final attempt = _answer(
          source,
          _cold(source, scenario.kind),
          scenario.raw,
        );
        final event = source.answerById(attempt.eventId)!;
        final original = event.encode();
        final early = await open(), late = await open();
        early.mergeRemoteEvents([event.toJson()], 1);
        await early.loadContent(
          _edition(change: scenario.change),
          contentVersion: 'new-v2',
        );
        await late.loadContent(
          _edition(change: scenario.change),
          contentVersion: 'new-v2',
        );
        late.mergeRemoteEvents([event.toJson()], 1);
        final expected = scenario.disputed
            ? AnswerOutcome.disputed
            : attempt.outcome;
        for (final repo in [early, late]) {
          expect(
            LearningEngine.effectiveOutcomes(repo.allEvents())[event.eventId],
            expected,
          );
          expect(repo.answerById(event.eventId)!.encode(), original);
          expect(
            repo.progress(_sense).passedKinds,
            expected == AnswerOutcome.independent ? {scenario.kind} : isEmpty,
          );
        }
        final revisions = late
            .allEvents()
            .where((e) => e.type == 'content_revision')
            .length;
        late.mergeRemoteEvents([event.toJson()], 2);
        expect(
          late.allEvents().where((e) => e.type == 'content_revision').length,
          revisions,
        );
      },
    );
  }

  test('missing source preserves sparse history; version alone never proves changed input', () async {
    final repo = await open();
    final events = [
      for (final row in [
        (id: 'unknown-old-edition', kind: 'recall', qid: _recall),
        (id: 'known-kind-change', kind: 'meaning', qid: _recall),
        (
          id: 'unverified-old-question',
          kind: 'recall',
          qid: 'unknown-question',
        ),
      ])
        LearningEvent(
          eventId: row.id,
          deviceId: 'missing-source-peer',
          deviceSeq: row.id == 'unknown-old-edition'
              ? 1
              : row.id == 'known-kind-change'
              ? 2
              : 3,
          generationId: repo.generationId,
          type: 'answer',
          utc: DateTime.utc(2026, 10, 25, 2),
          learningDay: repo.learningDay,
          payload: {
            'word_id': 'w-absence',
            'sense_id': _sense,
            'question_id': row.qid,
            'question_version': 99,
            'content_version': 'unavailable-old-package',
            'kind': row.kind,
            'raw_answer': 'absence',
            'outcome': 'independent',
            'feedback_revealed': false,
          },
        ),
    ];
    repo.mergeRemoteEvents(events.map((e) => e.toJson()).toList(), 3);
    final outcomes = LearningEngine.effectiveOutcomes(repo.allEvents());
    expect(outcomes['unknown-old-edition'], AnswerOutcome.independent);
    expect(outcomes['known-kind-change'], AnswerOutcome.disputed);
    expect(outcomes['unverified-old-question'], AnswerOutcome.independent);
    for (final event in events) {
      expect(repo.answerById(event.eventId)!.encode(), event.encode());
    }
  });
}
