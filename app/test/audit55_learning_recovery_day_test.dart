import 'package:flutter_test/flutter_test.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

LearningEvent _event(
  String id,
  int sequence,
  String day,
  String type,
  Map<String, dynamic> payload,
) => LearningEvent(
  eventId: id,
  deviceId: 'audit55-learning',
  deviceSeq: sequence,
  generationId: 'active',
  type: type,
  learningDay: day,
  utc: DateTime.parse('${day}T08:00:00Z').add(Duration(seconds: sequence)),
  payload: payload,
);

Map<String, dynamic> _answer(
  QuizKind kind, {
  String outcome = 'independent',
  String session = 'review-group',
  List<String> resolves = const [],
}) => {
  'sense_id': 'sense',
  'word_id': 'word',
  'kind': kind.name,
  'session_id': session,
  'scoring_version': 6,
  'outcome': outcome,
  'correctness': outcome == 'incorrect' ? 'incorrect' : 'correct',
  'hinted': false,
  'target_disclosed': false,
  'feedback_revealed': false,
  'resolves_failure_ids': resolves,
};

List<LearningEvent> _history({
  String successDay = '2026-10-22',
  bool sameSession = false,
}) => [
  for (final kind in QuizKind.values)
    _event(
      'initial-${kind.name}',
      kind.index + 1,
      '2026-10-20',
      'answer',
      _answer(kind, session: 'initial'),
    ),
  _event(
    'failed-recall',
    4,
    '2026-10-21',
    'answer',
    _answer(
      QuizKind.recall,
      outcome: 'incorrect',
      session: sameSession ? 'review-group' : 'yesterday-group',
    ),
  ),
  _event(
    'rechecked-recall',
    5,
    successDay,
    'answer',
    _answer(QuizKind.recall, resolves: ['failed-recall']),
  ),
  _event('review', 6, successDay, 'review_completed', {
    'sense_id': 'sense',
    'session_id': 'review-group',
    'required_kinds': ['recall'],
    'evidence_ids': ['rechecked-recall'],
    'failure_ids': ['failed-recall'],
    // The stored flag describes a causal resolution. Its learning-day
    // qualification must be derived from immutable answers on replay.
    'recovered': true,
  }),
];

SenseProgress _project(List<LearningEvent> events) => LearningEngine.project(
  [
    WordEntry(
      id: 'word',
      lemma: 'audit',
      senses: [SenseEntry(id: 'sense')],
    ),
  ],
  events,
  'active',
)['sense']!;

void main() {
  for (final sameSession in [false, true]) {
    test(
      'next-day independent check advances after an older failure; sameSession=$sameSession',
      () {
        final history = _history(sameSession: sameSession);
        final raw = history.map((event) => event.encode()).toList();
        final progress = _project(history);
        expect(progress.weak, isFalse);
        expect(progress.validReviews, hasLength(1));
        expect(progress.reviewRecovered(history.last), isFalse);
        expect(progress.reviewLevel, 1);
        expect(progress.dueLearningDay, '2026-10-25');
        expect(progress.reviewDay(history.last), '2026-10-22');
        expect(
          progress.effectiveOutcomes['failed-recall'],
          AnswerOutcome.incorrect,
        );
        expect(history.map((event) => event.encode()), raw);
      },
    );
  }

  test('same-day recovery still requires the following learning-day check', () {
    final history = _history(successDay: '2026-10-21');
    final progress = _project(history);
    expect(progress.weak, isFalse);
    expect(progress.reviewRecovered(history.last), isTrue);
    expect(progress.reviewLevel, 0);
    expect(progress.dueLearningDay, '2026-10-22');
  });

  test(
    'a later failure in a resumed session cannot downgrade an earlier review',
    () {
      final history = _history();
      final later = _event(
        'later-failure',
        7,
        '2026-10-23',
        'answer',
        _answer(QuizKind.meaning, outcome: 'incorrect'),
      );
      final progress = _project([...history, later]);
      expect(progress.weak, isTrue);
      expect(progress.reviewRecovered(history.last), isFalse);
      expect(progress.reviewLevel, 1);
      // The new unresolved failure has its own next-day obligation.
      expect(progress.dueLearningDay, '2026-10-24');
    },
  );

  test('next-day confirmation counts toward the existing next-sense gate', () {
    final history = _history();
    final answer = _event(
      'later-check',
      7,
      '2026-10-27',
      'answer',
      _answer(QuizKind.meaning, session: 'later-group'),
    );
    final review = _event('later-review', 8, '2026-10-27', 'review_completed', {
      'sense_id': 'sense',
      'session_id': 'later-group',
      'required_kinds': ['meaning'],
      'evidence_ids': [answer.eventId],
      'failure_ids': <String>[],
    });
    final progress = _project([...history, answer, review]);
    expect(progress.validReviews, hasLength(2));
    expect(LearningEngine.eligibleNextSense(progress), isTrue);
    expect(progress.reviewLevel, 2);
  });

  test('legacy recovery flags without causal fields retain their conservative meaning', () {
    final history = _history(successDay: '2026-10-21');
    final legacyAnswer = _answer(QuizKind.recall)
      ..remove('session_id')
      ..remove('resolves_failure_ids');
    final answer = _event(
      'rechecked-recall',
      5,
      '2026-10-21',
      'answer',
      legacyAnswer,
    );
    final review = _event(
      'legacy-review',
      7,
      '2026-10-21',
      'review_completed',
      {
        'sense_id': 'sense',
        'required_kinds': ['recall'],
        'evidence_ids': ['rechecked-recall'],
        'recovered': true,
      },
    );
    final progress = _project([...history.take(3), answer, review]);
    expect(progress.reviewRecovered(review), isTrue);
    expect(progress.reviewLevel, 0);
  });
}
