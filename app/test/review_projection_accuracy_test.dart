import 'package:flutter_test/flutter_test.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

LearningEvent _event(
  String id,
  int seq,
  String type,
  Map<String, dynamic> payload, {
  DateTime? utc,
  String day = '2026-10-20',
}) => LearningEvent(
  eventId: id,
  deviceId: 'projection-audit-device',
  deviceSeq: seq,
  generationId: 'initial',
  type: type,
  utc: utc ?? DateTime.utc(2026, 10, 20, 8, 0, seq),
  learningDay: day,
  payload: payload,
);

WordEntry _word(String senseId) => WordEntry(
  id: 'word',
  lemma: 'audit',
  senses: [SenseEntry(id: senseId, definitionZh: '同一个未改义的义项')],
);

List<LearningEvent> _initialAnswers(String sense) => [
  for (final kind in QuizKind.values)
    _event('initial-${kind.name}', kind.index + 1, 'answer', {
      'sense_id': sense,
      'word_id': 'word',
      'kind': kind.name,
      'outcome': 'independent',
      'scoring_version': 6,
      'feedback_revealed': false,
    }),
];

LearningEvent _rename(
  String source,
  List<String> targets,
  int seq, {
  bool preserve = true,
  List<String> verify = const [],
}) => _event('migration-$seq', seq, 'content_migration', {
  'sense_map': {source: targets},
  'preserve_sense_ids': preserve ? [source] : <String>[],
  'verify_sense_ids': verify,
  'content_version': 'version-$seq',
});

void main() {
  test(
    'equivalent chained renames retain original evidence at current sense',
    () {
      final events = [
        ..._initialAnswers('sense-a'),
        _rename('sense-a', ['sense-b'], 4),
        _rename('sense-b', ['sense-c'], 5),
      ];
      final aliases = LearningEngine.senseAliases(
        events,
        availableSenseIds: {'sense-c'},
      );
      expect(LearningEngine.resolveSense('sense-a', aliases), 'sense-c');
      final progress = LearningEngine.project(
        [_word('sense-c')],
        events,
        'initial',
      )['sense-c']!;
      expect(progress.initiallyComplete, isTrue);
      expect(progress.passedKinds, QuizKind.values.toSet());
      expect(progress.answers.map((event) => event.eventId).toSet(), {
        'initial-recall',
        'initial-meaning',
        'initial-listening',
      });
    },
  );

  test('chained rename also retains qualified reviews and due dates', () {
    final reviewed = _event(
      'day-two-recall',
      4,
      'answer',
      {
        'sense_id': 'sense-a',
        'word_id': 'word',
        'kind': 'recall',
        'outcome': 'independent',
        'scoring_version': 6,
        'feedback_revealed': false,
      },
      utc: DateTime.utc(2026, 10, 21, 8),
      day: '2026-10-21',
    );
    final completed = _event(
      'review',
      5,
      'review_completed',
      {
        'sense_id': 'sense-a',
        'evidence_ids': ['day-two-recall'],
        'required_kinds': ['recall'],
      },
      utc: DateTime.utc(2026, 10, 21, 8, 1),
      day: '2026-10-21',
    );
    final events = [
      ..._initialAnswers('sense-a'),
      reviewed,
      completed,
      _rename('sense-a', ['sense-b'], 6),
      _rename('sense-b', ['sense-c'], 7),
    ];
    final progress = LearningEngine.project(
      [_word('sense-c')],
      events,
      'initial',
    )['sense-c']!;
    expect(progress.validReviews.map((event) => event.eventId), ['review']);
    expect(progress.reviewLevel, 1);
    expect(progress.dueLearningDay, '2026-10-24');
  });

  test(
    'a later semantic split does not carry old completion through its chain',
    () {
      final events = [
        ..._initialAnswers('sense-a'),
        _rename('sense-a', ['sense-b'], 4),
        _rename(
          'sense-b',
          ['sense-c', 'sense-d'],
          5,
          preserve: false,
          verify: ['sense-c', 'sense-d'],
        ),
      ];
      final progress = LearningEngine.project(
        [
          WordEntry(
            id: 'word',
            lemma: 'audit',
            senses: [
              SenseEntry(id: 'sense-c'),
              SenseEntry(id: 'sense-d'),
            ],
          ),
        ],
        events,
        'initial',
      );
      for (final sense in ['sense-c', 'sense-d']) {
        expect(progress[sense]!.initiallyComplete, isFalse);
        expect(progress[sense]!.requiresFullVerification, isTrue);
        expect(progress[sense]!.answers, isEmpty);
      }
    },
  );

  test(
    'a later changed meaning requires verification rather than inherited pass',
    () {
      final events = [
        ..._initialAnswers('sense-a'),
        _rename('sense-a', ['sense-b'], 4),
        _rename(
          'sense-b',
          ['sense-c'],
          5,
          preserve: false,
          verify: ['sense-c'],
        ),
      ];
      final progress = LearningEngine.project(
        [_word('sense-c')],
        events,
        'initial',
      )['sense-c']!;
      expect(progress.initiallyComplete, isFalse);
      expect(progress.requiresFullVerification, isTrue);
      expect(progress.answers, isEmpty);
    },
  );

  test('a required recheck follows a later equivalent rename without inheriting old meaning', () {
    final events = [
      ..._initialAnswers('sense-a'),
      _rename('sense-a', ['sense-b'], 4, preserve: false, verify: ['sense-b']),
      _rename('sense-b', ['sense-c'], 5),
    ];
    final progress = LearningEngine.project(
      [_word('sense-c')],
      events,
      'initial',
    )['sense-c']!;
    expect(progress.initiallyComplete, isFalse);
    expect(progress.answers, isEmpty);
    expect(progress.requiresFullVerification, isTrue);
    expect(progress.disputedIds, {'migration-4'});
  });

  test('three fresh checks after the equivalent rename clear its inherited verification', () {
    final events = [
      ..._initialAnswers('sense-a'),
      _rename('sense-a', ['sense-b'], 4, preserve: false, verify: ['sense-b']),
      _rename('sense-b', ['sense-c'], 5),
      for (final kind in QuizKind.values)
        _event('fresh-${kind.name}', kind.index + 6, 'answer', {
          'sense_id': 'sense-c',
          'word_id': 'word',
          'kind': kind.name,
          'outcome': 'independent',
          'scoring_version': 6,
          'feedback_revealed': false,
          'content_version': 'version-5',
        }),
    ];
    final progress = LearningEngine.project(
      [_word('sense-c')],
      events,
      'initial',
    )['sense-c']!;
    expect(progress.initiallyComplete, isTrue);
    expect(progress.requiresFullVerification, isFalse);
    expect(progress.disputedIds, isEmpty);
  });

  test('fresh checks in a later unchanged package clear an older migration obligation', () {
    final events = [
      ..._initialAnswers('sense-a'),
      _rename('sense-a', ['sense-b'], 4, preserve: false, verify: ['sense-b']),
      // The next package only updates unrelated content; sense-b has the same
      // meaning. No content_migration event is generated for unchanged IDs.
      for (final kind in QuizKind.values)
        _event('later-package-${kind.name}', kind.index + 5, 'answer', {
          'sense_id': 'sense-b',
          'word_id': 'word',
          'kind': kind.name,
          'outcome': 'independent',
          'scoring_version': 6,
          'feedback_revealed': false,
          'content_version': 'unrelated-content-update',
        }),
    ];
    final progress = LearningEngine.project(
      [_word('sense-b')],
      events,
      'initial',
      // The repository resolves actual retained source objects and certifies
      // equal meaning/input. A version label or timestamp alone is no proof.
      compatibleVerificationEvidenceIds: {
        for (final kind in QuizKind.values) 'later-package-${kind.name}',
      },
    )['sense-b']!;
    expect(progress.initiallyComplete, isTrue);
    expect(progress.requiresFullVerification, isFalse);
    expect(progress.disputedIds, isEmpty);
    final uncertified = LearningEngine.project(
      [_word('sense-b')],
      events,
      'initial',
    )['sense-b']!;
    expect(uncertified.requiresFullVerification, isTrue);
    expect(uncertified.disputedIds, {'migration-4'});
  });

  test('verified version compatibility never promotes incorrect evidence or an old different meaning', () {
    final events = [
      ..._initialAnswers('sense-a'),
      _rename('sense-a', ['sense-b'], 4, preserve: false, verify: ['sense-b']),
      for (final kind in QuizKind.values)
        _event('later-package-${kind.name}', kind.index + 5, 'answer', {
          'sense_id': 'sense-b',
          'word_id': 'word',
          'kind': kind.name,
          'outcome': kind == QuizKind.listening ? 'incorrect' : 'independent',
          'scoring_version': 6,
          'feedback_revealed': false,
          'content_version': 'unrelated-content-update',
        }),
    ];
    final progress = LearningEngine.project(
      [_word('sense-b')],
      events,
      'initial',
      compatibleVerificationEvidenceIds: {
        for (final event in events.where((event) => event.type == 'answer'))
          event.eventId,
      },
    )['sense-b']!;
    expect(progress.initiallyComplete, isFalse);
    expect(progress.requiresFullVerification, isTrue);
    expect(progress.weak, isTrue);
    expect(progress.answers.length, 3);
    expect(progress.passedKinds, {QuizKind.recall, QuizKind.meaning});
  });

  test('a retired terminal identity is not resolved into an unrelated current sense', () {
    final events = [
      ..._initialAnswers('sense-a'),
      _rename('sense-a', ['sense-b'], 4),
    ];
    final aliases = LearningEngine.senseAliases(
      events,
      availableSenseIds: {'unrelated'},
    );
    expect(LearningEngine.resolveSense('sense-a', aliases), isNot('unrelated'));
    final progress = LearningEngine.project(
      [_word('unrelated')],
      events,
      'initial',
    )['unrelated']!;
    expect(progress.initiallyComplete, isFalse);
    expect(progress.answers, isEmpty);
  });

  test('cyclic preserved IDs have no terminal alias', () {
    final aliases = LearningEngine.senseAliases(
      [
        _rename('sense-a', ['sense-b'], 4),
        _rename('sense-b', ['sense-a'], 5),
      ],
      availableSenseIds: {'sense-a'},
    );
    expect(aliases, isEmpty);
    expect(LearningEngine.resolveSense('sense-b', aliases), 'sense-b');
  });

  test(
    'an explicit later nonpreserving remap revokes an older equivalence',
    () {
      final events = [
        ..._initialAnswers('sense-a'),
        _rename('sense-a', ['sense-b'], 4),
        _rename(
          'sense-a',
          ['sense-c'],
          5,
          preserve: false,
          verify: ['sense-c'],
        ),
      ];
      final progress = LearningEngine.project(
        [
          WordEntry(
            id: 'word',
            lemma: 'audit',
            senses: [
              SenseEntry(id: 'sense-b'),
              SenseEntry(id: 'sense-c'),
            ],
          ),
        ],
        events,
        'initial',
      );
      expect(progress['sense-b']!.initiallyComplete, isFalse);
      expect(progress['sense-c']!.initiallyComplete, isFalse);
      expect(progress['sense-c']!.requiresFullVerification, isTrue);
    },
  );

  test('same-device correction causally after a dispute wins despite tied timestamps', () {
    final tied = DateTime.utc(2026, 10, 20, 8);
    final answer = _event('answer', 1, 'answer', {
      'sense_id': 'sense-a',
      'kind': 'recall',
      'outcome': 'independent',
      'feedback_revealed': false,
      'scoring_version': 6,
    }, utc: tied);
    final dispute = _event('z-dispute', 2, 'dispute', {
      'event_ids': ['answer'],
    }, utc: tied);
    final correction = _event('a-correction', 3, 'evidence_correction', {
      'event_ids': ['answer'],
      'outcome': 'independent',
    }, utc: tied);
    expect(
      LearningEngine.effectiveOutcomes([answer, dispute, correction])['answer'],
      AnswerOutcome.independent,
    );
    expect(
      LearningEngine.effectiveOutcomes([correction, dispute, answer])['answer'],
      AnswerOutcome.independent,
    );
  });
}
