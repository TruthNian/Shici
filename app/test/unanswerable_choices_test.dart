import 'package:flutter_test/flutter_test.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

QuizQuestion _listening({
  String? meaningAnswer,
  List<String> meaningChoices = const [],
}) => QuizQuestion(
  id: 'have-listening',
  kind: QuizKind.listening,
  prompt: '听单词和句子',
  answer: 'have',
  accepted: ['have'],
  meaningAnswer: meaningAnswer,
  meaningChoices: meaningChoices,
);

void main() {
  test('missing correct meaning choice cannot penalize the learner even after a hint', () {
    final question = _listening(
      meaningAnswer: '与某人有亲属关系',
      meaningChoices: ['偶然遇见', '写信邀请', '暂时代替', '修理'],
    );
    expect(question.hasAnswerableChoices, isFalse);
    for (final hinted in [false, true]) {
      expect(
        LearningEngine.evaluate(
          question,
          'have',
          meaningAnswer: '偶然遇见',
          hinted: hinted,
        ),
        AnswerOutcome.disputed,
      );
    }
  });

  test('incomplete or visually duplicate meaning choices are unanswerable', () {
    final invalid = [
      _listening(meaningAnswer: '有'),
      _listening(meaningChoices: ['有', '借出', '移动']),
      _listening(meaningAnswer: ' ', meaningChoices: [' ', '借出', '移动']),
      _listening(meaningAnswer: '有', meaningChoices: ['有', ' 有 ', '移动']),
    ];
    for (final question in invalid) {
      expect(question.hasAnswerableChoices, isFalse);
      expect(
        LearningEngine.evaluate(question, 'have', meaningAnswer: '有'),
        AnswerOutcome.disputed,
      );
    }
  });

  test('ordinary choices must offer a scoring-accepted correct response', () {
    final question = QuizQuestion(
      id: 'meaning',
      kind: QuizKind.meaning,
      prompt: '句中意思',
      answer: '拥有',
      accepted: ['有'],
      choices: ['遇见', '修理', '出售', '寻找'],
    );
    expect(question.hasAnswerableChoices, isFalse);
    expect(LearningEngine.evaluate(question, '遇见'), AnswerOutcome.disputed);
  });

  test(
    'accepted normalizations are valid choices without changing scoring',
    () {
      final question = QuizQuestion(
        id: 'normalization',
        kind: QuizKind.meaning,
        prompt: '选择',
        answer: 'have',
        accepted: ['OWN'],
        choices: [' Own ', 'sell', 'repair'],
      );
      expect(question.hasAnswerableChoices, isTrue);
      expect(
        LearningEngine.evaluate(question, ' Own '),
        AnswerOutcome.independent,
      );
      expect(
        LearningEngine.evaluate(question, 'sell'),
        AnswerOutcome.incorrect,
      );
    },
  );

  test(
    'the actual have question remains answerable and scores its frozen answer',
    () {
      final question = _listening(
        meaningAnswer: '与某人有亲属关系',
        meaningChoices: ['与某人有亲属关系', '偶然遇见', '写信邀请', '暂时代替'],
      );
      expect(question.hasAnswerableChoices, isTrue);
      expect(
        LearningEngine.evaluate(question, 'have', meaningAnswer: '与某人有亲属关系'),
        AnswerOutcome.independent,
      );
      expect(
        LearningEngine.evaluate(question, 'have', meaningAnswer: '偶然遇见'),
        AnswerOutcome.incorrect,
      );
    },
  );

  test(
    'legacy listening with no meaning stage retains its existing contract',
    () {
      final question = _listening();
      expect(question.hasAnswerableChoices, isTrue);
      expect(
        LearningEngine.evaluate(question, 'have'),
        AnswerOutcome.independent,
      );
      expect(
        LearningEngine.evaluate(question, 'wrong'),
        AnswerOutcome.incorrect,
      );
    },
  );

  test('selection skips an invalid variant and returns null when none is answerable', () {
    final bad = QuizQuestion(
      id: 'a-bad',
      kind: QuizKind.listening,
      prompt: '听句子',
      answer: 'have',
      meaningAnswer: '有',
      meaningChoices: ['借出', '修理', '出售'],
    );
    final good = _listening(
      meaningAnswer: '有',
      meaningChoices: ['有', '借出', '修理'],
    );
    final sense = SenseEntry(id: 'sense', questions: [bad, good]);
    final progress = LearningEngine.project(
      [
        WordEntry(id: 'word', lemma: 'have', senses: [sense]),
      ],
      [],
      'initial',
    )['sense']!;
    expect(
      LearningEngine.chooseQuestion(
        sense,
        QuizKind.listening,
        progress,
        '2026-10-28',
      ),
      same(good),
    );
    expect(
      LearningEngine.chooseQuestion(
        SenseEntry(id: 'sense', questions: [bad]),
        QuizKind.listening,
        progress,
        '2026-10-28',
      ),
      isNull,
    );
  });
}
