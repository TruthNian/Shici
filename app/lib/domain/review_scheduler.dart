import 'dart:collection';

/// Orders eligible review items without changing their learning evidence.
///
/// Callers rank candidates by urgency first and exclude already assigned
/// items. A lower [priorityOf] value wins before any word-coverage preference.
/// Within one priority, words with fewer assignments today get the next slot;
/// ties retain the input order (for example, oldest due date first).
abstract final class ReviewScheduler {
  static List<T> order<T>(
    Iterable<T> rankedCandidates, {
    required String Function(T) wordIdOf,
    required int Function(T) priorityOf,
    Map<String, int> alreadyScheduledPerWord = const {},
  }) {
    final priorities = SplayTreeMap<int, List<_ReviewCandidate<T>>>();
    var index = 0;
    for (final candidate in rankedCandidates) {
      (priorities[priorityOf(candidate)] ??= []).add(
        _ReviewCandidate(candidate, wordIdOf(candidate), index++),
      );
    }
    final scheduled = <String, int>{
      for (final entry in alreadyScheduledPerWord.entries)
        entry.key: entry.value < 0 ? 0 : entry.value,
    };
    final result = <T>[];
    for (final candidates in priorities.values) {
      // The nth remaining sense of a word belongs to its nth coverage round.
      // Assigning that round before sorting avoids rescanning all word queues
      // for every emitted item. All candidates are preserved; callers take
      // the prefix that fits their quota.
      for (final candidate in candidates) {
        final previous = scheduled[candidate.wordId] ?? 0;
        candidate.round = previous;
        scheduled[candidate.wordId] = previous + 1;
      }
      candidates.sort((a, b) {
        final round = a.round.compareTo(b.round);
        return round != 0 ? round : a.index.compareTo(b.index);
      });
      result.addAll(candidates.map((candidate) => candidate.value));
    }
    return result;
  }
}

final class _ReviewCandidate<T> {
  final T value;
  final String wordId;
  final int index;
  int round = 0;

  _ReviewCandidate(this.value, this.wordId, this.index);
}
