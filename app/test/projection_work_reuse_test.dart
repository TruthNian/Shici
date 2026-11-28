import 'dart:collection';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

class _CountedIds extends ListBase<String> {
  _CountedIds(this.values);
  final List<String> values;
  int reads = 0;
  @override
  int get length => values.length;
  @override
  set length(int value) => throw UnsupportedError('Immutable fixture');
  @override
  String operator [](int index) {
    reads++;
    return values[index];
  }

  @override
  void operator []=(int index, String value) =>
      throw UnsupportedError('Immutable fixture');
}

LearningEvent _event(
  String id,
  int seq,
  String type,
  Map<String, dynamic> payload, {
  String device = 'local',
  DateTime? utc,
}) => LearningEvent(
  eventId: id,
  deviceId: device,
  deviceSeq: seq,
  generationId: 'active',
  type: type,
  utc: utc ?? DateTime.utc(2026, 11, 21, 1, 0, seq),
  learningDay: '2026-11-21',
  payload: payload,
);

Map<String, dynamic> _answer(String sense, QuizKind kind, String version) => {
  'sense_id': sense,
  'word_id': 'word',
  'kind': kind.name,
  'content_version': version,
  'outcome': 'independent',
  'scoring_version': 6,
  'feedback_revealed': false,
};

void main() {
  test('verification unions remain partitioned after multiple originals alias to one sense', () {
    final events = [
      _event('verify', 1, 'content_migration', {
        'verify_sense_ids': ['a', 'b', 'd', 'a', 'z'],
        'content_version': 'needs-verification',
      }),
      for (final (source, target, version, sequence) in [
        ('a', 'b', 'branch-ab', 2),
        ('b', 'c', 'branch-bc', 3),
        ('d', 'c', 'branch-dc', 4),
      ])
        _event('rename-$source', sequence, 'content_migration', {
          'sense_map': {
            source: [target],
          },
          'preserve_sense_ids': [source],
          'content_version': version,
        }),
      for (final (sense, kind, version, sequence) in [
        ('a', QuizKind.recall, 'branch-ab', 5),
        ('b', QuizKind.meaning, 'branch-bc', 6),
        ('d', QuizKind.listening, 'branch-dc', 7),
        ('z', QuizKind.recall, 'branch-ab', 8),
        ('z', QuizKind.meaning, 'branch-bc', 9),
        ('z', QuizKind.listening, 'branch-dc', 10),
      ])
        _event(
          'answer-$sequence',
          sequence,
          'answer',
          _answer(sense, kind, version),
        ),
    ];
    final originals = events.map((event) => event.encode()).toList();
    final progress = LearningEngine.project(
      [
        WordEntry(
          id: 'word',
          lemma: 'audit',
          senses: [
            SenseEntry(id: 'c'),
            SenseEntry(id: 'z'),
          ],
        ),
      ],
      events,
      'active',
    );
    expect(progress['c']!.initiallyComplete, isTrue);
    expect(progress['c']!.disputedIds, isEmpty);
    expect(progress['c']!.answers.map((e) => e.eventId).toSet(), {
      'answer-5',
      'answer-6',
      'answer-7',
    });
    expect(progress['z']!.initiallyComplete, isTrue);
    expect(
      progress['z']!.disputedIds,
      {'verify'},
      reason:
          'A different resolved sense must not inherit the branch versions.',
    );
    expect(events.map((event) => event.encode()), originals);
  });

  test('wide migration verification reads its source targets a bounded number of times', () {
    const count = 256;
    final ids = _CountedIds(List.generate(count, (index) => 'sense-$index'));
    final progress = LearningEngine.project(
      [
        WordEntry(
          id: 'word',
          lemma: 'audit',
          senses: [
            for (var index = 0; index < count; index++)
              SenseEntry(id: 'sense-$index'),
          ],
        ),
      ],
      [
        _event('wide-verify', 1, 'content_migration', {
          'verify_sense_ids': ids,
          'content_version': 'changed-edition',
        }),
      ],
      'active',
      includeUntouched: false,
      answerOutcomes: const {},
    );
    expect(progress, hasLength(count));
    expect(
      progress.values.every((p) => p.disputedIds.contains('wide-verify')),
      isTrue,
    );
    expect(
      ids.reads,
      lessThanOrEqualTo(2 * count),
      reason: 'Do not rescan all package targets for every target sense.',
    );
  });

  test('shared causal order retains public exposure results and late lock disputes', () {
    final now = DateTime.utc(2026, 11, 21, 1);
    final events = [
      _event('lookup', 1, 'lookup_revealed', {
        'word_id': 'legacy-word',
      }, utc: now.add(const Duration(minutes: 10))),
      _event('legacy-answer', 2, 'answer', {
        ..._answer('legacy', QuizKind.recall, 'v1'),
        'word_id': 'legacy-word',
        'scoring_version': 4,
      }, utc: now.subtract(const Duration(minutes: 10))),
      _event('hint', 3, 'hint_revealed', {
        'word_id': 'hint-word',
        'session_id': 'hint-group',
        'question_id': 'hint-question',
      }, utc: now.add(const Duration(minutes: 8))),
      _event('hint-answer', 4, 'answer', {
        ..._answer('hint', QuizKind.recall, 'v1'),
        'word_id': 'hint-word',
        'session_id': 'hint-group',
        'question_id': 'hint-question',
      }, utc: now.subtract(const Duration(minutes: 8))),
      _event('lock-answer', 5, 'answer', {
        ..._answer('lock', QuizKind.listening, 'v1'),
        'session_id': 'lock-group',
        'listening_response_key': '0|q',
        'listening_response': {'locked_answer': 'first'},
      }),
      _event(
        'late-lock',
        1,
        'session_saved',
        {
          'session': {
            'id': 'lock-group',
            'listening_responses': {
              '0|q': {'locked_answer': 'second'},
            },
          },
        },
        device: 'offline-peer',
        utc: now.add(const Duration(hours: 1)),
      ),
    ];
    final originals = events.map((e) => e.encode()).toList();
    final orders = [
      events,
      events.reversed.toList(),
      [events[4], events[1], events[5], events[3], events[0], events[2]],
    ];
    for (final input in orders) {
      final contaminated = LearningEngine.contaminatedAnswerIds(
        input,
        asOf: now.add(const Duration(days: 1)),
      );
      expect(contaminated, containsAll(['legacy-answer', 'hint-answer']));
      final unexposed = LearningEngine.effectiveOutcomes(
        input,
        reassessExposure: false,
      );
      final expected = {
        for (final entry in unexposed.entries)
          entry.key:
              contaminated.contains(entry.key) &&
                  entry.value != AnswerOutcome.disputed
              ? AnswerOutcome.hinted
              : entry.value,
      };
      final actual = LearningEngine.effectiveOutcomes(
        input,
        asOf: now.add(const Duration(days: 1)),
      );
      expect(actual, expected);
      expect(actual['legacy-answer'], AnswerOutcome.hinted);
      expect(actual['hint-answer'], AnswerOutcome.hinted);
      expect(actual['lock-answer'], AnswerOutcome.disputed);
    }
    expect(events.map((event) => event.encode()), originals);
  });
}
