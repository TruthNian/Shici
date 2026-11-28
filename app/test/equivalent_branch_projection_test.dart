import 'package:flutter_test/flutter_test.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

LearningEvent event(
  String id,
  int sequence,
  String type,
  Map<String, dynamic> payload,
) => LearningEvent(
  eventId: id,
  deviceId: 'equivalent-branch',
  deviceSeq: sequence,
  generationId: 'active',
  type: type,
  utc: DateTime.utc(2026, 11, 5, 1, 0, sequence),
  learningDay: '2026-11-05',
  payload: payload,
);

LearningEvent mapping(
  String source,
  String target,
  int sequence, {
  bool preserve = true,
}) => event('mapping-$sequence', sequence, 'content_migration', {
  'sense_map': {
    source: [target],
  },
  'preserve_sense_ids': preserve ? [source] : <String>[],
  'content_version': 'v$sequence',
});

List<LearningEvent> passes(String sense, {int sequence = 1}) => [
  for (final kind in QuizKind.values)
    event('pass-$sense-${kind.name}', sequence + kind.index, 'answer', {
      'sense_id': sense,
      'word_id': 'word',
      'kind': kind.name,
      'outcome': 'independent',
      'scoring_version': 6,
      'feedback_revealed': false,
    }),
];

Map<String, SenseProgress> project(
  List<LearningEvent> events,
  List<String> current,
) => LearningEngine.project(
  [
    WordEntry(
      id: 'word',
      lemma: 'audit',
      senses: [for (final id in current) SenseEntry(id: id)],
    ),
  ],
  events,
  'active',
);

void main() {
  test('the same mixed migration package is idempotent across devices', () {
    final migration = <String, dynamic>{
      'sense_map': {
        'a': ['b'],
        'b': ['c', 'd'],
      },
      'preserve_sense_ids': ['a'],
      'content_version': 'same-package',
    };
    final events = [
      ...passes('a'),
      event('first-package', 4, 'content_migration', migration),
    ];
    expect(project(events, ['b', 'c', 'd'])['b']!.initiallyComplete, isTrue);
    events.add(
      event('second-device-package', 5, 'content_migration', {
        ...migration,
        'sense_map': {
          'b': ['d', 'c'],
          'a': ['b'],
        },
      }),
    );
    expect(project(events, ['b', 'c', 'd'])['b']!.initiallyComplete, isTrue);
    expect(project(events, ['b', 'c', 'd'])['c']!.initiallyComplete, isFalse);
  });

  test(
    'same-version different preservation facts still apply their barrier',
    () {
      final events = [
        ...passes('a'),
        event('preserved', 4, 'content_migration', {
          'sense_map': {
            'a': ['b'],
          },
          'preserve_sense_ids': ['a'],
          'content_version': 'same-label',
        }),
        event('changed', 5, 'content_migration', {
          'sense_map': {
            'a': ['b'],
          },
          'preserve_sense_ids': <String>[],
          'content_version': 'same-label',
        }),
      ];
      expect(project(events, ['b'])['b']!.initiallyComplete, isFalse);
    },
  );

  test(
    'a late copy of a revoked version promise cannot reconnect changed epochs',
    () {
      final events = [
        mapping('a', 'b', 2),
        for (final kind in QuizKind.values)
          event('old-b-${kind.name}', kind.index + 3, 'answer', {
            'sense_id': 'b',
            'word_id': 'word',
            'kind': kind.name,
            'outcome': 'independent',
            'scoring_version': 6,
            'feedback_revealed': false,
            'content_version': 'v2',
          }),
        // All repeated versions of a promise must be retired by the barrier.
        mapping('a', 'b', 6),
        event('changed-meaning', 7, 'content_migration', {
          'sense_map': {
            'b': ['c'],
          },
          'preserve_sense_ids': <String>[],
          'verify_sense_ids': ['c'],
          'content_version': 'v7',
        }),
        mapping('c', 'a', 8),
        event('late-copy-v2', 9, 'content_migration', {
          'sense_map': {
            'a': ['b'],
          },
          'preserve_sense_ids': ['a'],
          'content_version': 'v2',
        }),
      ];
      final aliases = LearningEngine.senseAliases(
        events,
        availableSenseIds: {'a'},
      );
      expect(LearningEngine.resolveSense('c', aliases), 'a');
      expect(LearningEngine.resolveSense('b', aliases), 'b');
      final p = project(events, ['a'])['a']!;
      expect(p.initiallyComplete, isFalse);
      expect(p.passedKinds, isEmpty);
      expect(p.requiresFullVerification, isTrue);
      expect(p.disputedIds, {'changed-meaning'});
    },
  );

  test(
    'a late equivalent branch retains the side branch verification version',
    () {
      final events = [
        event('verify-original', 1, 'content_migration', {
          'verify_sense_ids': ['a'],
          'content_version': 'v1',
        }),
        mapping('a', 'b', 2),
        for (final kind in QuizKind.values)
          event('verified-b-${kind.name}', kind.index + 3, 'answer', {
            'sense_id': 'b',
            'word_id': 'word',
            'kind': kind.name,
            'outcome': 'independent',
            'scoring_version': 6,
            'feedback_revealed': false,
            'content_version': 'v2',
          }),
        mapping('a', 'c', 6),
      ];
      final progress = project(events, ['c'])['c']!;
      expect(progress.initiallyComplete, isTrue);
      expect(progress.requiresFullVerification, isFalse);
      expect(progress.disputedIds, isEmpty);
    },
  );

  test(
    'repeated versions of one preserved edge retain earlier valid verification',
    () {
      final events = [
        event('verify-original', 1, 'content_migration', {
          'verify_sense_ids': ['a'],
          'content_version': 'v1',
        }),
        mapping('a', 'b', 2),
        for (final kind in QuizKind.values)
          event('verified-b-${kind.name}', kind.index + 3, 'answer', {
            'sense_id': 'b',
            'word_id': 'word',
            'kind': kind.name,
            'outcome': 'independent',
            'scoring_version': 6,
            'feedback_revealed': false,
            'content_version': 'v2',
          }),
        mapping('a', 'b', 6),
        mapping('a', 'c', 7),
      ];
      final p = project(events, ['c'])['c']!;
      expect(p.requiresFullVerification, isFalse);
      expect(p.disputedIds, isEmpty);
    },
  );

  test('a late equivalent branch cannot hide the current equivalent route', () {
    final events = [
      ...passes('a'),
      mapping('a', 'c', 4),
      // An older device can upload an equivalent rename after this device has
      // already installed another package. Its absent target is not current.
      mapping('a', 'b', 5),
    ];
    final p = project(events, ['c'])['c']!;
    expect(p.hasCompletedInitialLearning, isTrue);
    expect(p.passedKinds, QuizKind.values.toSet());
    expect(p.answers, hasLength(3));
  });

  test('evidence on either explicitly equivalent branch reaches the sole current identity', () {
    final events = [
      mapping('a', 'b', 1),
      ...passes('b', sequence: 2),
      mapping('a', 'c', 5),
    ];
    expect(project(events, ['c'])['c']!.hasCompletedInitialLearning, isTrue);
  });

  test('two live identities in a branch are ambiguous and are not merged', () {
    final events = [...passes('a'), mapping('a', 'b', 4), mapping('a', 'c', 5)];
    final progress = project(events, ['b', 'c']);
    expect(progress['b']!.hasCompletedInitialLearning, isFalse);
    expect(progress['c']!.hasCompletedInitialLearning, isFalse);
    expect(progress['b']!.answers, isEmpty);
    expect(progress['c']!.answers, isEmpty);
  });

  test(
    'a nonpreserving source remap severs its earlier equivalent branches',
    () {
      final events = [
        ...passes('a'),
        mapping('a', 'b', 4),
        mapping('a', 'c', 5),
        mapping('a', 'd', 6, preserve: false),
      ];
      expect(project(events, ['c'])['c']!.hasCompletedInitialLearning, isFalse);
    },
  );

  test(
    'a changed intermediate identity cannot reconnect old evidence in reverse',
    () {
      final events = [
        ...passes('a'),
        mapping('a', 'b', 4),
        mapping('b', 'c', 5, preserve: false),
        mapping('b', 'd', 6),
      ];
      expect(project(events, ['d'])['d']!.hasCompletedInitialLearning, isFalse);
    },
  );

  test('an unchanged self mapping keeps a real equivalent identity', () {
    final events = [
      mapping('a', 'b', 1),
      ...passes('b', sequence: 2),
      mapping('a', 'a', 5),
    ];
    expect(project(events, ['a'])['a']!.hasCompletedInitialLearning, isTrue);
  });

  test('barriers cannot revoke a preserved edge in the same migration by key order', () {
    for (final reversed in [false, true]) {
      final entries = <String, dynamic>{
        'a': ['b'],
        'b': ['c'],
      }.entries.toList();
      final events = [
        ...passes('a'),
        event('same-package', 4, 'content_migration', {
          'sense_map': Map.fromEntries(reversed ? entries.reversed : entries),
          'preserve_sense_ids': ['a'],
        }),
      ];
      expect(project(events, ['b', 'c'])['b']!.initiallyComplete, isTrue);
      expect(project(events, ['b', 'c'])['c']!.initiallyComplete, isFalse);
    }
  });

  test('an ambiguous branch never transfers a different current sense pass or error', () {
    final events = [
      mapping('a', 'b', 1),
      mapping('a', 'c', 2),
      ...passes('b', sequence: 3),
      event('real-error-c', 6, 'answer', {
        'sense_id': 'c',
        'word_id': 'word',
        'kind': 'recall',
        'outcome': 'incorrect',
        'scoring_version': 6,
        'feedback_revealed': false,
      }),
    ];
    final progress = project(events, ['b', 'c']);
    expect(progress['b']!.initiallyComplete, isTrue);
    expect(progress['b']!.weak, isFalse);
    expect(progress['c']!.initiallyComplete, isFalse);
    expect(progress['c']!.passedKinds, isEmpty);
    expect(progress['c']!.unresolvedFailureIds, {'real-error-c'});
  });

  test('legacy exposure uses the same current branch as the progress fold', () {
    final events = [
      mapping('a', 'c', 1),
      mapping('a', 'b', 2),
      event('lookup', 3, 'lookup_revealed', {'word_id': 'word'}),
      for (var index = 0; index < 3; index++)
        event('old-answer-$index', index + 4, 'answer', {
          'sense_id': 'a',
          'word_id': 'other-word',
          'kind': 'meaning',
          'outcome': 'incorrect',
          'feedback_revealed': false,
        }),
      event('legacy-answer-c', 7, 'answer', {
        'sense_id': 'c',
        'word_id': 'word',
        'kind': 'recall',
        'outcome': 'independent',
        'feedback_revealed': false,
      }),
    ];
    final outcomes = LearningEngine.effectiveOutcomes(
      events,
      availableSenseIds: {'c'},
    );
    // a and c are the same sense; its three old answers cannot be counted as
    // three other senses to manufacture an independent legacy answer.
    expect(outcomes['legacy-answer-c'], AnswerOutcome.hinted);
    expect(project(events, ['c'])['c']!.passedKinds, isEmpty);
    expect(outcomes['old-answer-0'], AnswerOutcome.incorrect);
  });
}
