// The cache must speed up scrolling without hiding lookup exposure from past
// clock-skewed answers or from the next blind submission.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart'
    show makeWord, blindFixtureStartingWith;

void main() {
  test('lookup cache keeps future exposure and still reassesses a backdated lookup', () async {
    final temp = await Directory.systemTemp.createTemp('shici-lookup-cache-');
    final base = DateTime.utc(2026, 10, 13, 3);
    var now = base;
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'lookup-cache-local',
      clock: () => now,
    );
    try {
      await repo.loadContent(List.generate(6, makeWord));
      final original = LearningEvent(
        eventId: 'lookup-cache-peer-answer',
        deviceId: 'lookup-cache-peer',
        deviceSeq: 1,
        generationId: repo.generationId,
        type: 'answer',
        utc: base.add(const Duration(seconds: 10)),
        learningDay: repo.learningDay,
        payload: {
          'word_id': 'w0',
          'sense_id': 's0',
          'kind': 'recall',
          'question_id': 'q-0-recall-0',
          'outcome': 'independent',
          'feedback_revealed': false,
        },
      );
      repo.mergeRemoteEvents([original.toJson()], 1);
      expect(repo.progress('s0').independent[QuizKind.recall], hasLength(1));

      now = base.add(const Duration(seconds: 5));
      repo.registerLookup('w0');
      expect(repo.progress('s0').independent[QuizKind.recall], isEmpty);
      expect(
        repo.allEvents().firstWhere((event) => event.eventId == original.eventId)
            .payload['outcome'],
        'independent',
      );

      now = base.add(const Duration(seconds: 20));
      final beforeLookup = repo.progressMap;
      repo.registerLookup('w1');
      expect(identical(repo.progressMap, beforeLookup), isTrue);
      // Rows revealed in one frame frequently share the same millisecond;
      // device sequence still places the second exposure after the prefix.
      repo.registerLookup('w2');
      expect(identical(repo.progressMap, beforeLookup), isTrue);
      repo.mergeRemoteEvents([], 2);
      repo.mergeRemoteEvents([original.toJson()], 3);
      expect(identical(repo.progressMap, beforeLookup), isTrue);

      now = base.add(const Duration(seconds: 21));
      final session = blindFixtureStartingWith(repo, 's1');
      final question = session.currentQuestion!.question;
      expect(repo.submit(session, question.answer).outcome, AnswerOutcome.hinted);
      expect(
        repo.allEvents().where(
          (event) => event.type == 'lookup_revealed' &&
              event.payload['word_id'] == 'w1',
        ),
        hasLength(1),
      );

      // Equal-time cross-device UTC/id order may put a lookup before an
      // existing peer answer even though local sequence continues forward.
      now = base.add(const Duration(seconds: 30));
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'zz-peer-equal-time-answer',
          deviceId: original.deviceId,
          deviceSeq: 2,
          generationId: repo.generationId,
          type: 'answer',
          utc: now,
          learningDay: repo.learningDay,
          payload: {
            'word_id': 'w3',
            'sense_id': 's3',
            'kind': 'recall',
            'question_id': 'q-3-recall-0',
            'outcome': 'independent',
            'feedback_revealed': false,
          },
        ).toJson(),
      ], 4);
      expect(repo.progress('s3').independent[QuizKind.recall], hasLength(1));
      repo.registerLookup('w3');
      expect(repo.progress('s3').independent[QuizKind.recall], isEmpty);
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });
}
