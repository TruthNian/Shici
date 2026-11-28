import 'package:flutter_test/flutter_test.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

SessionQuestion _question(String word, String sense, QuizKind kind) =>
    SessionQuestion(
      wordId: word,
      senseId: sense,
      question: QuizQuestion(
        id: '$sense-${kind.name}',
        kind: kind,
        prompt: '',
        answer: word,
      ),
    );

void _expectOriginalQuestions(
  List<SessionQuestion> actual,
  List<SessionQuestion> original,
) {
  expect(actual.length, original.length);
  expect(
    actual.map((q) => q.question.id),
    unorderedEquals(original.map((q) => q.question.id)),
  );
  for (final question in actual) {
    expect(original.any((item) => identical(item, question)), isTrue);
  }
}

void _expectDifferentAdjacentWords(List<SessionQuestion> questions) {
  for (var index = 1; index < questions.length; index++) {
    expect(
      questions[index].wordId,
      isNot(questions[index - 1].wordId),
      reason: 'position $index must use another pending word when possible',
    );
  }
}

void main() {
  test('A3 B1 C1 tail avoids adjacent A without adding passed abilities', () {
    final questions = [
      for (final kind in QuizKind.values) _question('a', 'a-main', kind),
      _question('b', 'b-main', QuizKind.meaning),
      _question('c', 'c-main', QuizKind.listening),
    ];
    final priorities = {
      'a-main': [QuizKind.listening, QuizKind.recall, QuizKind.meaning],
    };
    for (var seed = 0; seed < 16; seed++) {
      final ordered = LearningEngine.orderQuestions(
        questions,
        seed: seed,
        priorityKindsBySense: priorities,
      );
      _expectOriginalQuestions(ordered, questions);
      _expectDifferentAdjacentWords(ordered);
      expect(
        ordered.where((q) => q.senseId == 'a-main').map((q) => q.question.kind),
        priorities['a-main'],
      );
      expect(
        LearningEngine.orderQuestions(
          questions,
          seed: seed,
          priorityKindsBySense: priorities,
        ).map((q) => q.question.id),
        ordered.map((q) => q.question.id),
      );
    }
  });

  test('different senses of the same word share the actual word spacing', () {
    final questions = [
      _question('a', 'a-first', QuizKind.recall),
      _question('a', 'a-second', QuizKind.meaning),
      _question('a', 'a-third', QuizKind.listening),
      _question('b', 'b-main', QuizKind.recall),
      _question('c', 'c-main', QuizKind.meaning),
    ];
    for (var seed = 0; seed < 16; seed++) {
      final ordered = LearningEngine.orderQuestions(questions, seed: seed);
      _expectOriginalQuestions(ordered, questions);
      _expectDifferentAdjacentWords(ordered);
    }
  });

  test('a real one-word tail keeps only its required questions', () {
    final questions = [
      for (final kind in QuizKind.values) _question('a', 'a-main', kind),
    ];
    final priorities = [QuizKind.listening, QuizKind.meaning, QuizKind.recall];
    final ordered = LearningEngine.orderQuestions(
      questions,
      seed: 7,
      priorityKindsBySense: {'a-main': priorities},
    );
    _expectOriginalQuestions(ordered, questions);
    expect(ordered.map((q) => q.wordId), everyElement('a'));
    expect(ordered.map((q) => q.question.kind), priorities);
  });
}
