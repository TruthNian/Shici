import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord;
import 'prepared_learning_view_test.dart' show progressSnapshot;

void main() {
  final base = DateTime.utc(2026, 10, 25, 12);
  late DateTime now;
  late Directory root;
  late AppRepository repo;
  setUp(() async {
    now = base;
    root = await Directory.systemTemp.createTemp('shici-plan-cache-');
    repo = await AppRepository.init(
      '${root.path}/data',
      '${root.path}/content',
      deviceId: 'plan-local',
      clock: () => now,
    );
    await repo.loadContent(
      List.generate(5, makeWord),
      contentVersion: 'plan-v1',
    );
    repo.mergeRemoteEvents([
      LearningEvent(
        eventId: 'prior-local-answer',
        deviceId: 'plan-local',
        deviceSeq: 1,
        generationId: repo.generationId,
        type: 'answer',
        utc: base,
        learningDay: repo.learningDay,
        payload: {
          'word_id': 'w0',
          'sense_id': 's0',
          'kind': 'recall',
          'question_id': 'q-0-recall-0',
          'raw_answer': 'word0',
          'outcome': 'independent',
          'feedback_revealed': false,
          'content_version': 'plan-v1',
          'scoring_version': 5,
        },
      ).toJson(),
    ], 1);
    // Synthetic history is this installation's earlier local sequence.
    repo.db.execute("UPDATE meta SET value='100' WHERE key='device_seq'");
    expect(await repo.prepareLearningView(), isTrue);
  });
  tearDown(() async {
    repo.close();
    await root.delete(recursive: true);
  });

  test(
    'scheduling and cancellation retain adopted progress and proof objects',
    () async {
      final projection = repo.progressMap;
      final original = repo
          .allEvents()
          .singleWhere((e) => e.eventId == 'prior-local-answer')
          .encode();
      for (final count in [1, 2, 1]) {
        expect(
          repo.ensureTodayPlan(newLimit: count, reviewLimit: 0),
          hasLength(count),
        );
        expect(identical(projection, repo.progressMap), isTrue);
        // ensureTodayPlan rebases only when both original adopted objects survived;
        // this proves completion proofs were not rebuilt while returning the plan.
        expect(repo.learningViewIsCurrent, isTrue);
        expect(await repo.prepareLearningView(), isTrue);
        expect(identical(projection, repo.progressMap), isTrue);
      }
      expect(repo.allEvents().any((e) => e.type == 'task_cancelled'), isTrue);
      expect(
        repo
            .allEvents()
            .singleWhere((e) => e.eventId == 'prior-local-answer')
            .encode(),
        original,
      );
    },
  );

  test(
    'rollback scheduling does not lower the existing exposure watermark',
    () {
      final projection = repo.progressMap;
      now = base.subtract(const Duration(hours: 2));
      repo.ensureTodayPlan(newLimit: 1, reviewLimit: 0);
      expect(identical(projection, repo.progressMap), isTrue);
      expect(repo.learningViewIsCurrent, isTrue);
      now = base.subtract(const Duration(hours: 1));
      repo.registerLookup('w0');
      expect(
        identical(projection, repo.progressMap),
        isFalse,
        reason: 'A lookup before the original maximum UTC must retain the conservative invalidation.',
      );
    },
  );

  test(
    'late remote exposure still invalidates and reassesses the original prefix',
    () {
      final projection = repo.progressMap;
      repo.ensureTodayPlan(newLimit: 1, reviewLimit: 0);
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'late-remote-lookup',
          deviceId: 'plan-remote',
          deviceSeq: 1,
          generationId: repo.generationId,
          type: 'lookup_revealed',
          utc: base.subtract(const Duration(minutes: 1)),
          learningDay: repo.learningDay,
          payload: {'word_id': 'w0'},
        ).toJson(),
      ], 2);
      expect(repo.learningViewIsCurrent, isFalse);
      expect(identical(projection, repo.progressMap), isFalse);
      expect(
        repo.progress('s0').effectiveOutcomes['prior-local-answer'],
        AnswerOutcome.hinted,
      );
    },
  );

  test('local draft and neutral synchronized snapshot retain the prepared evidence', () async {
    final session = repo.createSession(directTest: true)!;
    expect(await repo.prepareLearningView(), isTrue);
    final projection = repo.progressMap;
    final eventCount = repo.allEvents().length;
    session.draft = 'a real unsent draft';
    repo.saveSession(session);
    expect(repo.learningViewIsCurrent, isTrue);
    expect(identical(projection, repo.progressMap), isTrue);
    expect(repo.allEvents(), hasLength(eventCount));
    expect(repo.sessionById(session.id)!.draft, session.draft);
    expect(await repo.prepareLearningView(), isTrue);
    expect(identical(projection, repo.progressMap), isTrue);
    repo.saveSession(session, sync: true);
    expect(repo.learningViewIsCurrent, isTrue);
    expect(identical(projection, repo.progressMap), isTrue);
    expect(repo.allEvents(), hasLength(eventCount + 1));
    expect(
      progressSnapshot(repo.progressMap),
      progressSnapshot(
        LearningEngine.project(
          repo.words,
          repo.allEvents(),
          repo.generationId,
          includeUntouched: false,
          asOf: now,
        ),
      ),
    );
  });
}
