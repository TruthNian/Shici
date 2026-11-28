import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord;

final now = DateTime.utc(2026, 10, 25, 3);

Map<String, dynamic> progressSnapshot(Map<String, SenseProgress> source) =>
    source.map((id, p) => MapEntry(id, {
      'word': p.wordId,
      'answers': p.answers.map((e) => e.toJson()).toList(),
      'independent': p.independent.map((k, v) => MapEntry(k.name, v.map((e) => e.eventId).toList())),
      'failures': p.failures.map((k, v) => MapEntry(k.name, v.map((e) => e.eventId).toList())),
      'unresolved': p.unresolvedFailureIds,
      'disputed': p.disputedIds,
      'outcomes': p.effectiveOutcomes.map((k, v) => MapEntry(k, v.name)),
      'first': p.firstCompletedAt,
      'comprehensive': p.lastComprehensiveAt,
      'due': p.dueAt,
      'level': p.reviewLevel,
      'reviews': p.validReviews.map((e) => e.toJson()).toList(),
      'reviewRecovery': p.effectiveReviewRecovery,
      'reviewDays': p.effectiveReviewLearningDays,
      'reviewTimes': p.effectiveReviewTimes,
      'firstDay': p.firstCompletedLearningDay,
      'comprehensiveDay': p.lastComprehensiveLearningDay,
      'dueDay': p.dueLearningDay,
    }));

Map<String, dynamic> statsSnapshot(LearningStats s) => {
  'verified': s.verifiedWords, 'total': s.totalWords,
  'tasks': s.todayTasks, 'answers': s.todayAnswers,
  'new': s.newTasks, 'review': s.reviewTasks, 'known': s.knownTasks,
  'pendingKnown': s.pendingKnownTasks, 'completed': s.completedTasks,
  'weak': s.weakSenses, 'pending': s.pendingSenses, 'archived': s.archivedEvents,
  'dimensions': s.dimensions.map((k, v) => MapEntry(k.name, v.map((k, v) => MapEntry(k.name, v)))),
};

LearningEvent answerEvent(int sequence, QuizKind kind, {bool hinted = false}) {
  final q = makeWord(0).senses.single.questions.firstWhere((q) => q.kind == kind);
  return LearningEvent(
    eventId: 'prepared-answer-$sequence', deviceId: 'prepared-peer',
    deviceSeq: sequence, generationId: 'initial', type: 'answer',
    learningDay: '2026-10-25', utc: now.subtract(Duration(minutes: 30 - sequence)),
    payload: {
      'word_id': 'w0', 'sense_id': 's0', 'question_id': q.id,
      'kind': kind.name, 'raw_answer': hinted ? 'wrong' : q.answer,
      'outcome': hinted ? 'hinted' : 'independent',
      'feedback_revealed': false, 'scoring_version': 2,
      'content_version': 'prepared-view-v1', 'session_id': 'prepared-group',
    },
  );
}

void main() {
  late Directory root;
  late AppRepository repo;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('shici-prepared-view-');
    repo = await AppRepository.init('${root.path}/data', '${root.path}/content',
      deviceId: 'prepared-local', clock: () => now);
    await repo.loadContent(List.generate(5, makeWord), contentVersion: 'prepared-view-v1');
    repo.mergeRemoteEvents([
      answerEvent(1, QuizKind.meaning).toJson(),
      answerEvent(2, QuizKind.recall).toJson(),
      answerEvent(3, QuizKind.listening, hinted: true).toJson(),
    ], 1);
  });
  tearDown(() async {
    if (!repo.isClosed) repo.close();
    await root.delete(recursive: true);
  });

  test('prepared existing projections match synchronous rules and share one flight', () async {
    repo.ensureTodayPlan();
    final expectedProgress = progressSnapshot(repo.progressMap);
    final expectedStats = statsSnapshot(repo.stats());
    final originalHistory = repo.allEvents().map((e) => e.toJson()).toList();
    final oldProgress = repo.progressMap;
    final first = repo.prepareLearningView();
    final second = repo.prepareLearningView();
    expect(identical(first, second), isTrue);
    expect(await first, isTrue);
    expect(repo.learningViewIsCurrent, isTrue);
    expect(identical(oldProgress, repo.progressMap), isFalse);
    expect(progressSnapshot(repo.progressMap), expectedProgress);
    expect(statsSnapshot(repo.stats()), expectedStats);
    expect(repo.allEvents().map((e) => e.toJson()).toList(), originalHistory);
    final adopted = repo.progressMap;
    expect(await repo.prepareLearningView(), isTrue);
    expect(identical(adopted, repo.progressMap), isTrue,
      reason: 'A current warm view must not be recomputed/replaced.');
  });

  test('a new learning event during preparation cannot adopt the old prefix', () async {
    final preparing = repo.prepareLearningView();
    repo.registerLookup('w0');
    expect(await preparing, isFalse);
    expect(repo.learningViewIsCurrent, isFalse);
    expect(await repo.prepareLearningView(), isTrue);
    expect(repo.learningViewIsCurrent, isTrue);
  });

  test('generation change during preparation cannot adopt the old generation', () async {
    final preparing = repo.prepareLearningView();
    repo.resetLearning(confirmed: true);
    expect(await preparing, isFalse);
    expect(repo.learningViewIsCurrent, isFalse);
    expect(await repo.prepareLearningView(), isTrue);
    expect(repo.progressMap.values.any((p) => p.answers.isNotEmpty), isFalse);
  });

  test('closing during preparation cancels without reading the closed handle', () async {
    final preparing = repo.prepareLearningView();
    repo.close();
    expect(await preparing, isFalse);
    expect(repo.learningViewIsCurrent, isFalse);
    expect(await repo.prepareLearningView(), isFalse);
  });

  test('transport-only empty synchronization does not starve preparation', () async {
    final preparing = repo.prepareLearningView();
    repo.mergeRemoteEvents([], 2);
    repo.acknowledgeEvents(repo.pendingEvents().map((e) => e['event_id'].toString()).toList());
    expect(await preparing, isTrue);
    expect(repo.learningViewIsCurrent, isTrue);
  });
}
