import 'package:flutter_test/flutter_test.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

LearningEvent _event(
  String id,
  int sequence,
  String type,
  Map<String, dynamic> payload, {
  String generation = 'active',
}) => LearningEvent(
  eventId: id,
  deviceId: 'initial-learning-routing',
  deviceSeq: sequence,
  generationId: generation,
  type: type,
  utc: DateTime.utc(2026, 10, 20, 8, 0, sequence),
  learningDay: '2026-10-20',
  payload: payload,
);

List<LearningEvent> _passes({
  String sense = 'sense-a',
  String generation = 'active',
  Map<String, dynamic> listeningFields = const {},
}) => [
  for (final kind in QuizKind.values)
    _event('passed-${kind.name}', kind.index + 1, 'answer', {
      'sense_id': sense,
      'word_id': 'word',
      'kind': kind.name,
      'outcome': 'independent',
      'scoring_version': 6,
      'hinted': false,
      'target_disclosed': false,
      if (kind == QuizKind.listening) ...listeningFields,
    }, generation: generation),
];

LearningEvent _revision() => _event('revision', 4, 'content_revision', {
  'affected_event_ids': [
    for (final kind in QuizKind.values) 'passed-${kind.name}',
  ],
  'content_version': 'corrected-input',
});

LearningEvent _rename(
  String source,
  List<String> targets,
  int sequence, {
  bool preserve = true,
}) => _event('rename-$sequence', sequence, 'content_migration', {
  'sense_map': {source: targets},
  'preserve_sense_ids': preserve ? [source] : <String>[],
});

SenseProgress _project(
  List<LearningEvent> events, {
  String sense = 'sense-a',
  Set<String> included = const {},
}) => LearningEngine.project(
  [
    WordEntry(
      id: 'word',
      lemma: 'audit',
      senses: [SenseEntry(id: sense, definitionZh: '用于检查路由的义项')],
    ),
  ],
  events,
  'active',
  includedIds: included,
)[sense]!;

void main() {
  test(
    'corrected inputs require a recheck without making initial learning new',
    () {
      final events = [..._passes(), _revision()];
      final before = events.map((event) => event.encode()).toList();
      final progress = _project(events);

      expect(progress.hasCompletedInitialLearning, isTrue);
      expect(progress.needsInitialRecheck, isTrue);
      expect(progress.recordedInitialCompletionAt, events[2].utc);
      expect(progress.recordedInitialCompletionLearningDay, '2026-10-20');
      expect(progress.initiallyComplete, isFalse);
      expect(progress.firstCompletedAt, isNull);
      expect(progress.passedKinds, isEmpty);
      expect(progress.validReviews, isEmpty);
      expect(progress.dueAt, isNull);
      expect(LearningEngine.eligibleNextSense(progress), isFalse);
      expect(
        LearningEngine.requiredKinds(progress, DateTime.utc(2026, 10, 29)),
        QuizKind.values,
      );
      expect(progress.effectiveOutcomes.values.toSet(), {
        AnswerOutcome.disputed,
      });
      expect(events.map((event) => event.encode()).toList(), before);
    },
  );

  test('partial initial attempts do not claim a completed initial route', () {
    final progress = _project([_passes()[0], _passes()[1]]);
    expect(progress.hasCompletedInitialLearning, isFalse);
    expect(progress.needsInitialRecheck, isFalse);
    expect(progress.recordedInitialCompletionAt, isNull);
    expect(progress.passedKinds, {QuizKind.recall, QuizKind.meaning});
    expect(LearningEngine.requiredKinds(progress, DateTime.utc(2026, 10, 29)), [
      QuizKind.listening,
    ]);
  });

  for (final excludedFields in <Map<String, dynamic>>[
    {'outcome': 'hinted', 'hinted': true},
    {'target_disclosed': true},
    {'spacing_helper': true},
    {'outcome': 'incorrect'},
    {'word_id': 'different-word'},
    {'kind': 'unknown-kind'},
  ]) {
    test(
      'assisted or failed dimension is not historical completion: $excludedFields',
      () {
        final progress = _project([
          ..._passes(listeningFields: excludedFields),
          _revision(),
        ]);
        expect(progress.hasCompletedInitialLearning, isFalse);
        expect(progress.needsInitialRecheck, isFalse);
        expect(progress.passedKinds, isEmpty);
      },
    );
  }

  test(
    'only active or explicitly included history supplies initial routing',
    () {
      final answers = _passes(generation: 'excluded-history');
      final events = [...answers, _revision()];
      final excluded = _project(events);
      expect(excluded.hasCompletedInitialLearning, isFalse);
      expect(excluded.answers, isEmpty);

      final included = _project(
        events,
        included: answers.map((event) => event.eventId).toSet(),
      );
      expect(included.hasCompletedInitialLearning, isTrue);
      expect(included.needsInitialRecheck, isTrue);
      expect(included.passedKinds, isEmpty);
    },
  );

  test(
    'explicit equivalent chained identities retain the historical route',
    () {
      final progress = _project([
        ..._passes(),
        _revision(),
        _rename('sense-a', ['sense-b'], 5),
        _rename('sense-b', ['sense-c'], 6),
      ], sense: 'sense-c');
      expect(progress.hasCompletedInitialLearning, isTrue);
      expect(progress.needsInitialRecheck, isTrue);
      expect(progress.passedKinds, isEmpty);
      expect(progress.answers, hasLength(3));
    },
  );

  test('changed or split meanings do not inherit historical completion', () {
    for (final targets in [
      ['sense-b'],
      ['sense-b', 'sense-c'],
    ]) {
      final progress = _project([
        ..._passes(),
        _revision(),
        _rename('sense-a', targets, 5, preserve: false),
      ], sense: 'sense-b');
      expect(progress.hasCompletedInitialLearning, isFalse);
      expect(progress.answers, isEmpty);
    }
  });

  test(
    'historical routing respects the existing corrected response policy',
    () {
      final progress = _project([
        ..._passes(
          listeningFields: {
            'outcome': 'hinted',
            'scoring_version': 5,
            'hinted': false,
            'target_disclosed': false,
            'answer_contaminated': true,
            'correctness': 'correct',
          },
        ),
        _revision(),
      ]);
      expect(progress.hasCompletedInitialLearning, isTrue);
      expect(progress.needsInitialRecheck, isTrue);
      expect(progress.initiallyComplete, isFalse);
      expect(progress.passedKinds, isEmpty);
    },
  );
}
