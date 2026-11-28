import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/content_index.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord;

void main() {
  test('explicitly including an old answer rechecks current input after a generation reset', () async {
    final root = await Directory.systemTemp.createTemp('shici-review-reset-');
    final now = DateTime.utc(2026, 10, 28, 3);
    final repo = await AppRepository.init(
      '${root.path}/data',
      '${root.path}/media',
      clock: () => now,
      deviceId: 'review-local',
    );
    try {
      final before = makeWord(0);
      await repo.loadContent([before], contentVersion: 'review-old');
      ContentIndex.store(repo.db, 'review-old', '{}', [before]);
      final answer = LearningEvent(
        eventId: 'old-answer',
        deviceId: 'peer',
        deviceSeq: 1,
        generationId: repo.generationId,
        type: 'answer',
        learningDay: repo.learningDay,
        utc: now.subtract(const Duration(minutes: 1)),
        payload: {
          'word_id': 'w0',
          'sense_id': 's0',
          'question_id': 'q-0-recall-0',
          'kind': 'recall',
          'raw_answer': 'word0',
          'outcome': 'independent',
          'content_version': 'review-old',
          'feedback_revealed': false,
          'correctness': 'correct',
          'scoring_version': 6,
        },
      );
      repo.mergeRemoteEvents([answer.toJson()], 1);
      final raw = before.toJson();
      final sense = jsonMap((raw['senses'] as List).single);
      final questions = sense['questions'] as List;
      final question = jsonMap(questions.first);
      question['prompt'] = 'a corrected prompt for a different sentence';
      questions[0] = question;
      sense['questions'] = questions;
      raw['senses'] = [sense];
      await repo.loadContent([
        WordEntry.fromJson(raw),
      ], contentVersion: 'review-new');
      expect(
        repo.progress('s0').effectiveOutcomes[answer.eventId],
        AnswerOutcome.disputed,
      );
      repo.resetLearning(confirmed: true);
      expect(repo.progress('s0').answers, isEmpty);
      final originals = {
        for (final e in repo.allEvents()) e.eventId: e.encode(),
      };
      repo.migrateArchivedEvents([answer.eventId], confirmed: true);
      expect(
        repo.progress('s0').effectiveOutcomes[answer.eventId],
        AnswerOutcome.disputed,
        reason: 'Selecting the old answer alone must not revive input already replaced in the installed content.',
      );
      expect(
        repo
            .allEvents()
            .singleWhere((e) => e.eventId == answer.eventId)
            .encode(),
        answer.encode(),
      );
      expect({
        for (final e in repo.allEvents())
          if (originals.containsKey(e.eventId)) e.eventId: e.encode(),
      }, originals);
      expect(
        repo.allEvents().where(
          (e) =>
              e.generationId == repo.generationId &&
              e.type == 'content_revision' &&
              stringList(e.payload['affected_event_ids'])
                  .contains(answer.eventId),
        ),
        hasLength(1),
      );
    } finally {
      repo.close();
      await root.delete(recursive: true);
    }
  });

  test('inactive archived revision cannot suppress current input validation of a later imported answer', () async {
    final root = await Directory.systemTemp.createTemp('shici-review-sync-');
    final now = DateTime.utc(2026, 10, 28, 3);
    final repo = await AppRepository.init(
      '${root.path}/data',
      '${root.path}/media',
      clock: () => now,
      deviceId: 'review-local',
    );
    try {
      final before = makeWord(0);
      await repo.loadContent([before], contentVersion: 'review-old');
      ContentIndex.store(repo.db, 'review-old', '{}', [before]);
      final raw = before.toJson();
      final sense = jsonMap((raw['senses'] as List).single);
      final questions = sense['questions'] as List;
      final question = jsonMap(questions.first);
      question['prompt'] = 'a corrected prompt for a different sentence';
      questions[0] = question;
      sense['questions'] = questions;
      raw['senses'] = [sense];
      await repo.loadContent([
        WordEntry.fromJson(raw),
      ], contentVersion: 'review-new');

      LearningEvent record(
        String id,
        int seq,
        String type,
        Map<String, dynamic> payload,
      ) => LearningEvent(
        eventId: id,
        deviceId: 'archived-peer',
        deviceSeq: seq,
        generationId: 'retired-generation',
        type: type,
        learningDay: repo.learningDay,
        utc: now.subtract(Duration(minutes: 10 - seq)),
        payload: payload,
      );
      final answer = record('archived-answer', 1, 'answer', {
        'word_id': 'w0',
        'sense_id': 's0',
        'question_id': 'q-0-recall-0',
        'kind': 'recall',
        'raw_answer': 'word0',
        'outcome': 'independent',
        'content_version': 'review-old',
        'feedback_revealed': false,
        'correctness': 'correct',
        'scoring_version': 6,
      });
      final oldRevision = record('archived-revision', 2, 'content_revision', {
        'affected_event_ids': [answer.eventId],
        'content_version': 'review-new',
      });
      repo.mergeRemoteEvents([answer.toJson(), oldRevision.toJson()], 2);
      expect(repo.progress('s0').answers, isEmpty);
      final originals = {
        for (final e in repo.allEvents()) e.eventId: e.encode(),
      };
      repo.migrateArchivedEvents([answer.eventId], confirmed: true);
      expect(
        repo.progress('s0').effectiveOutcomes[answer.eventId],
        AnswerOutcome.disputed,
        reason: 'A correction excluded from the active generation cannot replace validation against current content.',
      );
      expect(
        repo
            .allEvents()
            .singleWhere((e) => e.eventId == answer.eventId)
            .encode(),
        answer.encode(),
      );
      expect({
        for (final e in repo.allEvents())
          if (originals.containsKey(e.eventId)) e.eventId: e.encode(),
      }, originals);
      expect(
        repo.allEvents().where(
          (e) =>
              e.generationId == repo.generationId &&
              e.type == 'content_revision' &&
              stringList(e.payload['affected_event_ids'])
                  .contains(answer.eventId),
        ),
        hasLength(1),
      );
    } finally {
      repo.close();
      await root.delete(recursive: true);
    }
  });
}
