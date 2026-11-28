import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord;

void main() {
  test(
    'sparse progress retains alias, included and migration-only evidence',
    () {
      final words = List.generate(4, makeWord);
      final now = DateTime.utc(2026, 10, 21, 5);
      LearningEvent event(
        String id,
        String type,
        Map<String, dynamic> payload, {
        String generation = 'current',
        int sequence = 1,
      }) => LearningEvent(
        eventId: id,
        deviceId: 'peer',
        deviceSeq: sequence,
        generationId: generation,
        type: type,
        utc: now.add(Duration(seconds: sequence)),
        learningDay: '2026-10-21',
        payload: payload,
      );
      final events = [
        event('migration', 'content_migration', {
          'sense_map': {
            'old-s0': ['s0'],
          },
          'preserve_sense_ids': ['old-s0'],
          'verify_sense_ids': ['s2', 'retired'],
          'content_version': 'new',
        }),
        event(
          'included-answer',
          'answer',
          {
            'word_id': 'w0',
            'sense_id': 'old-s0',
            'kind': 'recall',
            'outcome': 'independent',
            'feedback_revealed': false,
          },
          generation: 'old',
          sequence: 2,
        ),
        event('review-only', 'review_completed', {
          'sense_id': 's1',
          'evidence_ids': <String>[],
        }, sequence: 3),
        event(
          'excluded-answer',
          'answer',
          {
            'word_id': 'w3',
            'sense_id': 's3',
            'kind': 'recall',
            'outcome': 'incorrect',
            'feedback_revealed': false,
          },
          generation: 'old',
          sequence: 4,
        ),
      ];
      final full = LearningEngine.project(
        words,
        events,
        'current',
        includedIds: {'included-answer'},
      );
      final sparse = LearningEngine.project(
        words,
        events,
        'current',
        includedIds: {'included-answer'},
        includeUntouched: false,
      );
      expect(full.keys, ['s0', 's1', 's2', 's3']);
      expect(sparse.keys, ['s0', 's1', 's2']);
      expect(
        sparse['s0']!.independent[QuizKind.recall]!.single.eventId,
        'included-answer',
      );
      expect(sparse['s1']!.validReviews, isEmpty);
      expect(sparse['s2']!.requiresFullVerification, isTrue);
      expect(sparse['s2']!.disputedIds, {'migration'});
      expect(full['s3']!.answers, isEmpty);
      expect(full['s3']!.pendingReview, isFalse);
      expect(sparse.containsKey('retired'), isFalse);
    },
  );

  test(
    'untouched alias fallback and retired retry keep historical identities',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'shici-sparse-progress-',
      );
      final now = DateTime.utc(2026, 10, 21, 5);
      final repo = await AppRepository.init(
        '${temp.path}/data',
        '${temp.path}/content',
        deviceId: 'local',
        clock: () => now,
      );
      try {
        await repo.loadContent(List.generate(4, makeWord));
        LearningEvent remote(
          String id,
          String type,
          int sequence,
          Map<String, dynamic> payload,
        ) => LearningEvent(
          eventId: id,
          deviceId: 'peer',
          deviceSeq: sequence,
          generationId: repo.generationId,
          type: type,
          utc: now.add(Duration(seconds: sequence)),
          learningDay: repo.learningDay,
          payload: payload,
        );
        repo.mergeRemoteEvents([
          remote('alias', 'content_migration', 1, {
            'sense_map': {
              'old-s3': ['s3'],
            },
            'preserve_sense_ids': ['old-s3'],
          }).toJson(),
          remote('retired-failure', 'answer', 2, {
            'word_id': 'retired-word',
            'sense_id': 'retired',
            'kind': 'recall',
            'outcome': 'incorrect',
            'feedback_revealed': false,
          }).toJson(),
        ], 1);
        expect(repo.progressMap.containsKey('s3'), isFalse);
        expect(repo.progress('old-s3').senseId, 's3');
        expect(repo.progress('old-s3').wordId, 'w3');
        expect(
          repo.retryState('old-s3', QuizKind.recall).consecutiveFailures,
          isEmpty,
        );
        expect(
          repo
              .retryState('retired', QuizKind.recall)
              .consecutiveFailures
              .single
              .eventId,
          'retired-failure',
        );
      } finally {
        repo.close();
        await temp.delete(recursive: true);
      }
    },
  );
}
