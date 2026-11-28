import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

WordEntry _word(String sense, String meaning) => WordEntry(
  id: 'word',
  lemma: 'audit',
  senses: [
    SenseEntry(
      id: sense,
      pos: 'noun',
      definitionEn: meaning,
      definitionZh: '中文$meaning',
      questions: [
        for (final kind in QuizKind.values)
          QuizQuestion(
            id: 'audit-${kind.name}',
            kind: kind,
            prompt: 'A fixed ${kind.name} input',
            answer: kind == QuizKind.meaning ? '含义' : 'audit',
          ),
      ],
    ),
  ],
);

WordEntry _other(String marker) => WordEntry(
  id: 'other',
  lemma: 'other',
  senses: [SenseEntry(id: 'other-sense', definitionZh: marker)],
);

void main() {
  late Directory root;
  late AppRepository repo;
  final now = DateTime.utc(2026, 10, 28, 3);
  setUp(() async {
    root = await Directory.systemTemp.createTemp('shici-review-version-');
    repo = await AppRepository.init(
      '${root.path}/data',
      '${root.path}/media',
      clock: () => now,
      deviceId: 'review-local',
    );
    await repo.loadContent([
      _word('sense-a', 'old meaning'),
      _other('v3'),
    ], contentVersion: 'v3');
    repo.mergeRemoteEvents([
      LearningEvent(
        eventId: 'initial-old-meaning',
        deviceId: 'old-peer',
        deviceSeq: 1,
        generationId: 'initial',
        type: 'answer',
        learningDay: repo.learningDay,
        utc: now.subtract(const Duration(seconds: 1)),
        payload: {
          'word_id': 'word',
          'sense_id': 'sense-a',
          'kind': 'recall',
          'question_id': 'audit-recall',
          'raw_answer': 'audit',
          'content_version': 'v3',
          'outcome': 'independent',
          'scoring_version': 6,
          'feedback_revealed': false,
        },
      ).toJson(),
    ], 0);
    await repo.loadContent(
      [_word('sense-b', 'corrected meaning'), _other('v4')],
      contentVersion: 'v4',
      senseMigrations: {
        'sense-a': ['sense-b'],
      },
    );
    expect(repo.progress('sense-b').requiresFullVerification, isTrue);
    await repo.loadContent([
      _word('sense-b', 'corrected meaning'),
      _other('v5'),
    ], contentVersion: 'v5');
  });
  tearDown(() async {
    repo.close();
    await root.delete(recursive: true);
  });

  List<Map<String, dynamic>> answers({
    String version = 'v5',
    String sense = 'sense-b',
    bool missingQuestion = false,
  }) => [
    for (final kind in QuizKind.values)
      LearningEvent(
        eventId: '$version-${kind.name}',
        deviceId: 'review-peer',
        deviceSeq: kind.index + 1,
        generationId: 'initial',
        type: 'answer',
        learningDay: repo.learningDay,
        utc: now.add(Duration(seconds: kind.index + 1)),
        payload: {
          'word_id': 'word',
          'sense_id': sense,
          if (!missingQuestion) 'question_id': 'audit-${kind.name}',
          'kind': kind.name,
          'raw_answer': kind == QuizKind.meaning ? '含义' : 'audit',
          'content_version': version,
          'outcome': 'independent',
          'scoring_version': 6,
          'feedback_revealed': false,
          'correctness': 'correct',
          'hinted': false,
          'target_disclosed': false,
        },
      ).toJson(),
  ];

  test('unchanged later-package answers clear verification and stay cleared across another package', () async {
    repo.mergeRemoteEvents(answers(), 1);
    final original = {for (final e in repo.allEvents()) e.eventId: e.encode()};
    expect(repo.progress('sense-b').initiallyComplete, isTrue);
    expect(repo.progress('sense-b').requiresFullVerification, isFalse);
    await repo.loadContent([
      _word('sense-b', 'corrected meaning'),
      _other('v6'),
    ], contentVersion: 'v6');
    expect(
      repo.progress('sense-b').requiresFullVerification,
      isFalse,
      reason: 'An unrelated package change must not revive an already satisfied verification obligation.',
    );
    expect({
      for (final e in repo.allEvents())
        if (original.containsKey(e.eventId)) e.eventId: e.encode(),
    }, original);
    expect(await repo.prepareLearningView(), isTrue);
    expect(repo.progress('sense-b').requiresFullVerification, isFalse);
  });

  test('unknown retained input cannot certify verification from version labels alone', () {
    repo.mergeRemoteEvents(answers(version: 'missing-edition'), 1);
    expect(repo.progress('sense-b').passedKinds, QuizKind.values.toSet());
    expect(repo.progress('sense-b').requiresFullVerification, isTrue);
  });

  test('a source without an actual referenced question cannot certify verification', () {
    repo.mergeRemoteEvents(answers(missingQuestion: true), 1);
    expect(repo.progress('sense-b').passedKinds, QuizKind.values.toSet());
    expect(repo.progress('sense-b').requiresFullVerification, isTrue);
  });

  test('answers from the different old meaning cannot satisfy the corrected meaning', () {
    repo.mergeRemoteEvents(answers(version: 'v3', sense: 'sense-a'), 1);
    expect(repo.progress('sense-b').requiresFullVerification, isTrue);
    expect(repo.progress('sense-b').initiallyComplete, isFalse);
  });
}
