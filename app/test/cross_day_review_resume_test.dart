import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, prepareListeningFixture;

void main() {
  late Directory temp;
  late AppRepository repo;
  var now = DateTime.utc(2026, 11, 5, 8);
  var sequence = 0;

  Map<String, dynamic> answer(QuizKind kind, DateTime at) => LearningEvent(
    eventId: 'peer-answer-${++sequence}',
    deviceId: 'peer',
    deviceSeq: sequence,
    generationId: repo.generationId,
    learningDay: at.toIso8601String().substring(0, 10),
    utc: at,
    type: 'answer',
    payload: {
      'session_id': 'peer-group',
      'sense_id': 's0',
      'word_id': 'w0',
      'kind': kind.name,
      'question_id': 'q-0-${kind.name}-2',
      'outcome': 'independent',
      'feedback_revealed': false,
      'scoring_version': 6,
      'hinted': false,
      'target_disclosed': false,
      'content_version': 'resume-v1',
    },
  ).toJson();

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-cross-day-review-');
    now = DateTime.utc(2026, 11, 5, 8);
    sequence = 0;
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'local',
      clock: () => now,
    );
    await repo.loadContent(
      List.generate(5, makeWord),
      contentVersion: 'resume-v1',
    );
    await installFixtureMedia(repo);
    repo.setSetting('new_limit', 0, shared: true);
    repo.setSetting('review_limit', 1, shared: true);
    repo.mergeRemoteEvents([
      for (final kind in QuizKind.values)
        answer(kind, now.subtract(const Duration(days: 1, minutes: 20))),
    ], 1);
  });

  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  for (final (started, elapsedDays, invalidation) in [
    (false, 1, 'none'),
    (true, 1, 'none'),
    (false, 3, 'none'),
    (false, 1, 'failure'),
    (false, 1, 'revision'),
  ]) {
    test(
      'a peer review retires only stale untouched work; started=$started, days=$elapsedDays, invalidation=$invalidation',
      () async {
        final group = repo.createSession(mode: 'review')!;
        expect(group.questions, hasLength(1));
        if (started) {
          group.draft = 'keep my answer';
          repo.saveSession(group);
        }
        final reviewedAt = now.add(const Duration(minutes: 1));
        final evidence = answer(
          group.currentQuestion!.question.kind,
          reviewedAt,
        );
        final completion = LearningEvent(
          eventId: 'peer-review-completed',
          deviceId: 'peer',
          deviceSeq: ++sequence,
          generationId: repo.generationId,
          learningDay: repo.learningDay,
          utc: reviewedAt,
          type: 'review_completed',
          payload: {
            'session_id': 'peer-group',
            'sense_id': 's0',
            'required_kinds': [group.currentQuestion!.question.kind.name],
            'evidence_ids': [evidence['event_id']],
            'comprehensive': false,
          },
        ).toJson();
        now = now.add(Duration(days: elapsedDays));
        final invalidatingEvents = <Map<String, dynamic>>[];
        if (invalidation == 'failure') {
          final failure = answer(
            group.currentQuestion!.question.kind,
            now.subtract(const Duration(minutes: 1)),
          );
          failure['payload'] = {
            ...jsonMap(failure['payload']),
            'outcome': 'incorrect',
          };
          invalidatingEvents.add(failure);
        } else if (invalidation == 'revision') {
          invalidatingEvents.add(
            LearningEvent(
              eventId: 'revoked-review-evidence',
              deviceId: 'peer',
              deviceSeq: ++sequence,
              generationId: repo.generationId,
              learningDay: repo.learningDay,
              utc: now,
              type: 'content_revision',
              payload: {
                'affected_event_ids': [evidence['event_id']],
                'content_version': 'resume-v1',
              },
            ).toJson(),
          );
        }
        repo.mergeRemoteEvents([
          evidence,
          completion,
          ...invalidatingEvents,
        ], 2);
        await repo.prepareLearningView();
        final progress = repo.progress('s0');
        expect(
          progress.validReviews,
          hasLength(invalidation == 'revision' ? 0 : 1),
        );
        if (invalidation == 'none') {
          expect(
            progress.due(now, learningDay: repo.learningDay),
            elapsedDays >= 3,
          );
        } else {
          expect(progress.pendingReview, isTrue);
        }
        final originalEvents = repo.allEvents().map((e) => e.encode()).toList();

        final restored = repo.sessionById(group.id)!;
        expect(
          restored.stage,
          started || elapsedDays >= 3 || invalidation != 'none'
              ? SessionStage.quiz
              : SessionStage.result,
        );
        expect(restored.attempts, isEmpty);
        if (started) expect(restored.draft, 'keep my answer');
        expect(
          repo.allEvents().map((e) => e.encode()).toList(),
          originalEvents,
        );
        if (started) {
          final question = restored.currentQuestion!.question;
          prepareListeningFixture(repo, restored, question.answer);
          repo.submit(restored, question.answer);
          repo.advanceFeedback(restored);
          expect(restored.stage, SessionStage.result);
          // Keeping the learner's draft must not credit an unnecessary second
          // review on the new day or advance the next interval twice.
          expect(
            repo.allEvents().where((e) => e.type == 'review_completed'),
            hasLength(1),
          );
          expect(repo.progress('s0').reviewLevel, 1);
          expect(repo.progress('s0').dueLearningDay, progress.dueLearningDay);
        }
      },
    );
  }
}
