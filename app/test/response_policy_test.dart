import 'package:flutter_test/flutter_test.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

LearningEvent item(
  String id,
  int seq,
  String type,
  Map<String, dynamic> payload,
) => LearningEvent(
  eventId: id,
  deviceId: 'test-device',
  deviceSeq: seq,
  generationId: 'initial',
  type: type,
  utc: DateTime.utc(2026, 10, 26, 6, 0, seq),
  learningDay: '2026-10-26',
  payload: payload,
);

Map<String, dynamic> oldAnswer() => {
  'session_id': 'ordinary-group',
  'question_id': 'listen-transaction',
  'word_id': 'transaction',
  'sense_id': 'transaction-trade',
  'kind': 'listening',
  'scoring_version': 5,
  'outcome': 'hinted',
  'correctness': 'correct',
  'hinted': false,
  'target_disclosed': false,
  'answer_contaminated': true,
  'feedback_revealed': false,
};

void main() {
  test(
    'interval-only correct response is restored without rewriting raw evidence',
    () {
      final answer = item('answer', 2, 'answer', oldAnswer());
      final raw = answer.encode();
      final feedback = item('earlier-feedback', 1, 'feedback_revealed', {
        'word_id': 'transaction',
      });
      expect(
        LearningEngine.effectiveOutcomes([feedback, answer])['answer'],
        AnswerOutcome.independent,
      );
      expect(answer.encode(), raw);
    },
  );

  test(
    'assistance and incomplete old evidence never become an independent pass',
    () {
      for (final amendment in <Map<String, dynamic>>[
        {'hinted': true},
        {'target_disclosed': true},
        {'spacing_helper': true},
        {'correctness': 'incorrect'},
        {'correctness': 'alternative'},
        {'blind_test': true},
        {
          'listening_response': {'legacy_exposed': true},
        },
      ]) {
        expect(
          LearningEngine.effectiveOutcomes([
            item('answer', 2, 'answer', {...oldAnswer(), ...amendment}),
          ])['answer'],
          AnswerOutcome.hinted,
          reason: '$amendment',
        );
      }
      final missing = oldAnswer()..remove('hinted');
      expect(
        LearningEngine.effectiveOutcomes([
          item('answer', 2, 'answer', missing),
        ])['answer'],
        AnswerOutcome.hinted,
      );
    },
  );

  test('real same-question hint and content dispute retain priority after old repair', () {
    final answer = item('answer', 2, 'answer', oldAnswer());
    final hint = item('hint', 1, 'hint_revealed', {
      'word_id': 'transaction',
      'session_id': 'ordinary-group',
      'question_id': 'listen-transaction',
    });
    expect(
      LearningEngine.effectiveOutcomes([hint, answer])['answer'],
      AnswerOutcome.hinted,
    );
    final revision = item('revision', 3, 'content_revision', {
      'affected_event_ids': ['answer'],
    });
    expect(
      LearningEngine.effectiveOutcomes([answer, revision])['answer'],
      AnswerOutcome.disputed,
    );
  });

  test('a hint for another occurrence and later automatic feedback do not downgrade a response', () {
    final answer = item('answer', 2, 'answer', {
      ...oldAnswer(),
      'scoring_version': 6,
      'question_position': 4,
      'outcome': 'independent',
      'answer_contaminated': false,
    });
    final otherHint = item('other-hint', 1, 'hint_revealed', {
      'word_id': 'transaction',
      'session_id': 'ordinary-group',
      'question_id': 'listen-transaction',
      'question_position': 1,
    });
    final later = item('later-feedback', 3, 'feedback_revealed', {
      'word_id': 'transaction',
    });
    final events = [later, answer, otherHint];
    expect(
      LearningEngine.effectiveOutcomes(events)['answer'],
      AnswerOutcome.independent,
    );
    expect(
      LearningEngine.effectiveOutcomes(events.reversed.toList())['answer'],
      AnswerOutcome.independent,
    );
  });
}
