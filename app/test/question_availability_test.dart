import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/content_index.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';
import 'package:sqlite3/sqlite3.dart';

import 'domain_repository_test.dart' show makeWord;

const _day = '2026-11-20';

LearningEvent _answer(
  String? questionId, {
  String day = _day,
  String outcome = 'hinted',
}) => LearningEvent(
  eventId: '$day-$questionId-$outcome',
  deviceId: 'availability-local',
  deviceSeq: 1,
  generationId: 'availability-generation',
  type: 'answer',
  utc: DateTime.utc(2026, 11, 20, 12),
  learningDay: day,
  payload: {'question_id': ?questionId, 'kind': 'recall', 'outcome': outcome},
);

SenseProgress _progress(List<LearningEvent> answers) => SenseProgress(
  senseId: 's0',
  wordId: 'w0',
  independent: {for (final kind in QuizKind.values) kind: []},
  failures: {for (final kind in QuizKind.values) kind: []},
  answers: answers,
  unresolvedFailureIds: {},
  disputedIds: {},
);

void _expectSameAvailability(SenseEntry sense, SenseProgress progress) {
  for (final kind in QuizKind.values) {
    expect(
      LearningEngine.hasAvailableQuestion(sense, kind, progress, _day),
      LearningEngine.chooseQuestion(sense, kind, progress, _day) != null,
      reason: kind.name,
    );
  }
}

void main() {
  test('an untouched indexed sense needs no full word read', () {
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    var fullReads = 0;
    db.createFunction(
      functionName: 'availability_full_word',
      directOnly: false,
      function: (_) {
        fullReads++;
        return jsonEncode(makeWord(0).toJson());
      },
    );
    db.execute('''
      CREATE VIEW content_index_words AS SELECT
        'availability-v1' AS version, 'w0' AS word_id,
        availability_full_word() AS json
    ''');
    final word = IndexedWordEntry(db, 'availability-v1', {
      'id': 'w0',
      'senses': [
        {'id': 's0', 'has_all_dimensions': true},
      ],
    });
    final sense = word.senses.single;
    for (final answers in [
      <LearningEvent>[],
      [_answer('q-0-recall-0', day: '2026-11-19')],
    ]) {
      for (final kind in QuizKind.values) {
        expect(
          LearningEngine.hasAvailableQuestion(
            sense,
            kind,
            _progress(answers),
            _day,
          ),
          isTrue,
        );
      }
    }
    expect(fullReads, 0);

    // Any same-day answer forces the exact unused-ID predicate, even when its
    // ID is not in this sense. The view proves the read counter is active.
    expect(
      LearningEngine.hasAvailableQuestion(
        sense,
        QuizKind.recall,
        _progress([_answer('another-question')]),
        _day,
      ),
      isTrue,
    );
    expect(fullReads, 1);
  });

  test('fallback matches selection for used IDs and invalid choices', () {
    final sense = makeWord(0).senses.single;
    final partlyUsed = _progress([
      _answer('q-0-recall-0'),
      // The original predicate excludes IDs from every kind and outcome.
      for (var i = 0; i < 3; i++)
        _answer('q-0-meaning-$i', outcome: 'disputed'),
    ]);
    _expectSameAvailability(sense, partlyUsed);
    expect(
      LearningEngine.hasAvailableQuestion(
        sense,
        QuizKind.meaning,
        partlyUsed,
        _day,
      ),
      isFalse,
    );

    final allUsed = _progress([
      for (final question in sense.questions) _answer(question.id),
    ]);
    _expectSameAvailability(sense, allUsed);
    for (final kind in QuizKind.values) {
      expect(
        LearningEngine.hasAvailableQuestion(sense, kind, allUsed, _day),
        isFalse,
      );
    }

    final invalidChoices = SenseEntry(
      id: 's0',
      questions: [
        for (final kind in QuizKind.values)
          QuizQuestion(
            id: 'invalid-${kind.name}',
            kind: kind,
            prompt: '',
            answer: 'correct',
            choices: ['wrong', 'wrong'],
          ),
      ],
    );
    expect(invalidChoices.hasAllDimensions, isFalse);
    _expectSameAvailability(invalidChoices, _progress([]));
    for (final kind in QuizKind.values) {
      expect(
        LearningEngine.hasAvailableQuestion(
          invalidChoices,
          kind,
          _progress([]),
          _day,
        ),
        isFalse,
      );
    }

    // A false admission flag must fall back rather than reject valid questions.
    final noTeaching = SenseEntry(
      id: 's0',
      teaching: false,
      questions: sense.questions,
    );
    expect(noTeaching.hasAllDimensions, isFalse);
    _expectSameAvailability(noTeaching, _progress([]));
    expect(
      LearningEngine.hasAvailableQuestion(
        noTeaching,
        QuizKind.recall,
        _progress([]),
        _day,
      ),
      isTrue,
    );

    // Preserve the old toString rule for legacy missing question IDs.
    final legacy = SenseEntry(
      id: 's0',
      questions: [
        QuizQuestion(
          id: 'null',
          kind: QuizKind.recall,
          prompt: '',
          answer: 'correct',
        ),
      ],
    );
    _expectSameAvailability(legacy, _progress([_answer(null)]));
    expect(
      LearningEngine.hasAvailableQuestion(
        legacy,
        QuizKind.recall,
        _progress([_answer(null)]),
        _day,
      ),
      isFalse,
    );
  });

  test('home admission leaves untouched indexed words lazy', () async {
    final root = await Directory.systemTemp.createTemp('shici-home-admission-');
    late AppRepository repo;
    addTearDown(() async {
      repo.close();
      await root.delete(recursive: true);
    });
    Future<AppRepository> open() => AppRepository.init(
      '${root.path}/data',
      '${root.path}/content',
      deviceId: 'home-admission-local',
      clock: () => DateTime.utc(2026, 11, 20, 12),
    );
    repo = await open();
    await repo.loadContent(List.generate(3, makeWord));
    expect(await repo.prepareLearningView(), isTrue);
    expect(repo.ensureTodayPlan(newLimit: 3, reviewLimit: 0), hasLength(3));
    repo.close();
    repo = await open();
    expect(repo.words.first, isA<IndexedWordEntry>());
    expect(await repo.prepareLearningView(), isTrue);

    var fullReads = 0;
    repo.db.createFunction(
      functionName: 'home_full_word',
      directOnly: false,
      function: (args) {
        fullReads++;
        return args[0];
      },
    );
    // Wrap the real temporary-fixture rows; any foreground full-word read is
    // counted without changing their content or the compact summary.
    repo.db.execute('''
      ALTER TABLE content_index_words RENAME TO home_full_words;
      CREATE VIEW content_index_words AS
        SELECT version,word_id,home_full_word(json) AS json FROM home_full_words
    ''');
    final snapshot = repo.homeSnapshot();
    expect(snapshot.tasks, hasLength(3));
    expect(snapshot.learningEntry.remaining, 3);
    expect(snapshot.learningEntry.canStart, isTrue);
    expect(fullReads, 0);
    expect(
      LearningEngine.chooseQuestion(
        repo.sense('s0')!,
        QuizKind.recall,
        repo.progress('s0'),
        repo.learningDay,
      ),
      isNotNull,
    );
    expect(fullReads, 1);
  });
}
