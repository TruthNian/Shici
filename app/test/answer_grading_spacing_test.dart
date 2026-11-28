import 'package:flutter_test/flutter_test.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

SessionQuestion _item(int sense, QuizKind kind) => SessionQuestion(
  senseId: 's$sense',
  wordId: 'w$sense',
  question: QuizQuestion(
    id: 's$sense-${kind.name}',
    kind: kind,
    prompt: '',
    answer: kind == QuizKind.meaning ? '含义$sense' : 'word$sense',
  ),
);

List<String> _ids(List<SessionQuestion> questions) =>
    questions.map((q) => q.question.id).toList();

List<LearningEvent> _correctAnswers(List<SessionQuestion> ordered) => [
  for (var i = 0; i < ordered.length; i++)
    LearningEvent(
      eventId: 'answer-$i',
      deviceId: 'grading-spacing',
      deviceSeq: i + 1,
      generationId: 'grading-spacing',
      type: 'answer',
      learningDay: '2026-10-21',
      utc: DateTime.utc(2026, 10, 21, 0, 0, i),
      payload: {
        'word_id': ordered[i].wordId,
        'sense_id': ordered[i].senseId,
        'kind': ordered[i].question.kind.name,
        'outcome': LearningEngine.evaluate(
          ordered[i].question,
          ordered[i].question.answer,
        ).name,
        'feedback_revealed': true,
      },
    ),
];

List<SessionQuestion> _sparseQuestions() => [
  for (var sense = 0; sense < 4; sense++) _item(sense, QuizKind.recall),
  for (final sense in [4, 0, 1]) _item(sense, QuizKind.meaning),
  for (final sense in [2, 3, 4]) _item(sense, QuizKind.listening),
];

void main() {
  test(
    'sparse ordinary groups do not expose avoidably adjacent correct answers',
    () {
      // A valid arrangement exists without testing any already passed ability:
      // r0,r1,r2,r3,m4,m0,m1,l2,l3,l4.
      final questions = _sparseQuestions();
      for (final seed in [0, 1, 4, 31]) {
        final ordered = LearningEngine.orderQuestions(questions, seed: seed);
        expect(
          _ids(ordered),
          unorderedEquals(_ids(questions)),
          reason: 'seed $seed',
        );
        expect(
          LearningEngine.effectiveOutcomes(_correctAnswers(ordered)).values,
          everyElement(AnswerOutcome.independent),
          reason: 'seed $seed must keep three other answers after feedback',
        );
        expect(
          _ids(LearningEngine.orderQuestions(questions, seed: seed)),
          _ids(ordered),
          reason: 'the same seed must produce the same order',
        );
      }
    },
  );

  test(
    'sparse reordering preserves each sense priority and every question',
    () {
      final questions = _sparseQuestions();
      final priorities = {
        's0': [QuizKind.meaning, QuizKind.recall],
        's1': [QuizKind.meaning, QuizKind.recall],
        's2': [QuizKind.listening, QuizKind.recall],
        's3': [QuizKind.listening, QuizKind.recall],
        's4': [QuizKind.listening, QuizKind.meaning],
      };
      final ordered = LearningEngine.orderQuestions(
        questions,
        seed: 1,
        priorityKindsBySense: priorities,
      );
      expect(_ids(ordered), unorderedEquals(_ids(questions)));
      for (final entry in priorities.entries) {
        expect(
          ordered
              .where((q) => q.senseId == entry.key)
              .map((q) => q.question.kind),
          entry.value,
        );
      }
      expect(
        LearningEngine.effectiveOutcomes(_correctAnswers(ordered)).values,
        everyElement(AnswerOutcome.independent),
      );
    },
  );

  test(
    'a full thirty-question group retains its already spaced round order',
    () {
      final questions = [
        for (final kind in QuizKind.values)
          for (var sense = 0; sense < 10; sense++) _item(sense, kind),
      ];
      final ordered = LearningEngine.orderQuestions(questions, seed: 1);
      final firstRound = ordered.take(10).map((q) => q.senseId).toList();
      expect(_ids(ordered), unorderedEquals(_ids(questions)));
      for (var round = 0; round < QuizKind.values.length; round++) {
        final items = ordered.skip(round * 10).take(10);
        expect(items.map((q) => q.senseId), firstRound);
        expect(
          items.map((q) => q.question.kind),
          everyElement(QuizKind.values[round]),
        );
      }
      expect(
        LearningEngine.effectiveOutcomes(_correctAnswers(ordered)).values,
        everyElement(AnswerOutcome.independent),
      );
    },
  );

  test(
    'an impossible three-word group keeps all questions and the exposure guard',
    () {
      final questions = [
        for (final kind in QuizKind.values)
          for (var sense = 0; sense < 3; sense++) _item(sense, kind),
      ];
      final ordered = LearningEngine.orderQuestions(questions, seed: 1);
      expect(_ids(ordered), unorderedEquals(_ids(questions)));
      final firstRound = ordered.take(3).map((q) => q.senseId).toList();
      for (var round = 0; round < QuizKind.values.length; round++) {
        expect(
          ordered.skip(round * 3).take(3).map((q) => q.senseId),
          firstRound,
        );
      }
      final outcomes = LearningEngine.effectiveOutcomes(
        _correctAnswers(ordered),
      );
      expect(
        outcomes.values.where((o) => o == AnswerOutcome.independent),
        hasLength(3),
      );
      expect(
        outcomes.values.where((o) => o == AnswerOutcome.hinted),
        hasLength(6),
      );
    },
  );

  test(
    'explicit punctuation stripping also trims whitespace before the mark',
    () {
      final question = QuizQuestion(
        id: 'punctuation',
        kind: QuizKind.recall,
        prompt: '',
        answer: 'word',
        ignoreTerminalPunctuation: true,
      );
      for (final answer in ['word!', 'word !', ' word !  ']) {
        expect(
          LearningEngine.evaluate(question, answer),
          AnswerOutcome.independent,
        );
      }
      final strict = QuizQuestion(
        id: 'strict',
        kind: QuizKind.recall,
        prompt: '',
        answer: 'word',
      );
      expect(LearningEngine.evaluate(strict, 'word!'), AnswerOutcome.incorrect);
    },
  );
}
