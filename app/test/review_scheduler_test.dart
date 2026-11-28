import 'package:flutter_test/flutter_test.dart';
import 'package:shici/domain/review_scheduler.dart';

final class _Candidate {
  final String id;
  final String word;
  final int priority;
  const _Candidate(this.id, this.word, {this.priority = 1});
}

List<_Candidate> _order(
  Iterable<_Candidate> candidates, {
  Map<String, int> scheduled = const {},
}) => ReviewScheduler.order(
  candidates,
  wordIdOf: (candidate) => candidate.word,
  priorityOf: (candidate) => candidate.priority,
  alreadyScheduledPerWord: scheduled,
);

void main() {
  test(
    'a polysemous word cannot occupy the first ten equal-priority slots',
    () {
      final candidates = [
        for (var sense = 0; sense < 10; sense++) _Candidate('a-$sense', 'a'),
        for (var word = 0; word < 10; word++)
          _Candidate('other-$word', 'w$word'),
      ];
      final ordered = _order(candidates);
      expect(ordered.take(11).map((candidate) => candidate.word).toSet(), {
        'a',
        for (var word = 0; word < 10; word++) 'w$word',
      });
      expect(ordered.map((candidate) => candidate.id), [
        'a-0',
        for (var word = 0; word < 10; word++) 'other-$word',
        for (var sense = 1; sense < 10; sense++) 'a-$sense',
      ]);
      expect(ordered, unorderedEquals(candidates));
    },
  );

  test('explicit weak priority is stronger than word coverage', () {
    const candidates = [
      _Candidate('normal-b', 'b'),
      _Candidate('weak-a-1', 'a', priority: 0),
      _Candidate('weak-a-2', 'a', priority: 0),
      _Candidate('weak-c', 'c', priority: 0),
      _Candidate('normal-c', 'c'),
    ];
    expect(
      _order(candidates, scheduled: {'a': 3}).map((candidate) => candidate.id),
      ['weak-c', 'weak-a-1', 'weak-a-2', 'normal-b', 'normal-c'],
    );
  });

  test('existing today assignments count toward coverage without mutation', () {
    const candidates = [
      _Candidate('a-2', 'a'),
      _Candidate('a-3', 'a'),
      _Candidate('b-1', 'b'),
      _Candidate('c-1', 'c'),
    ];
    final scheduled = {'a': 1};
    final ordered = _order(candidates, scheduled: scheduled);
    expect(ordered.map((candidate) => candidate.id), [
      'b-1',
      'c-1',
      'a-2',
      'a-3',
    ]);
    expect(scheduled, {'a': 1});
    expect(candidates.first.id, 'a-2');
  });

  test('taking quota prefixes and resuming produces the same fair order', () {
    final candidates = [
      for (var sense = 0; sense < 10; sense++)
        for (var word = 0; word < 120; word++)
          _Candidate('$word-$sense', 'w$word', priority: word < 5 ? 0 : 1),
    ];
    final full = _order(candidates);
    expect(full, hasLength(1200));
    expect(full.map((candidate) => candidate.id).toSet(), hasLength(1200));
    expect(full, unorderedEquals(candidates));
    for (final quota in [1, 1000]) {
      final prefix = full.take(quota).toList();
      final assignedIds = prefix.map((candidate) => candidate.id).toSet();
      final counts = <String, int>{};
      for (final candidate in prefix) {
        counts[candidate.word] = (counts[candidate.word] ?? 0) + 1;
      }
      final resumed = _order(
        candidates.where((candidate) => !assignedIds.contains(candidate.id)),
        scheduled: counts,
      );
      expect(
        [...prefix, ...resumed].map((candidate) => candidate.id),
        full.map((candidate) => candidate.id),
        reason: 'An existing daily prefix must not reshuffle the remainder.',
      );
    }
  });

  test(
    'coverage ties retain candidate urgency order and input is untouched',
    () {
      const candidates = [
        _Candidate('oldest', 'c'),
        _Candidate('middle', 'b'),
        _Candidate('newest', 'a'),
      ];
      expect(_order(candidates), candidates);
      expect(_order(candidates), _order(candidates));
      expect(_order(const <_Candidate>[]), isEmpty);
    },
  );
}
