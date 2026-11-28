import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

WordEntry _recoveryWord() => WordEntry(
  id: 'word',
  lemma: 'bank',
  senses: [
    SenseEntry(
      id: 'sense',
      definitionZh: '银行',
      questions: [
        for (final kind in QuizKind.values)
          for (var variant = 0; variant < 3; variant++)
            QuizQuestion(
              id: '${kind.name}-$variant',
              kind: kind,
              prompt: 'Context $variant',
              answer: kind == QuizKind.meaning ? '银行' : 'bank',
            ),
      ],
    ),
  ],
);

void main() {
  for (final scenario in [
    (name: 'same-day recovery', nextDayAnswer: false, nextDayFeedback: false),
    (
      name: 'next-day answer in the same group',
      nextDayAnswer: true,
      nextDayFeedback: false,
    ),
    (
      name: 'same-day answer with next-day feedback',
      nextDayAnswer: false,
      nextDayFeedback: true,
    ),
  ]) {
    test(
      'repository preserves recovery qualification for ${scenario.name}',
      () async {
        final dir = await Directory('${Directory.current.path}/.dart_tool')
            .createTemp('audit55-recovery-');
        var now = DateTime.utc(2026, 10, 21, 8);
        AppRepository? repo;
        try {
          repo = await AppRepository.init(
            '${dir.path}/data',
            '${dir.path}/content',
            deviceId: 'local',
            clock: () => now,
          );
          await repo.loadContent([_recoveryWord()], contentVersion: 'v1');
          repo.mergeRemoteEvents([
            for (final kind in QuizKind.values)
              LearningEvent(
                eventId: 'initial-${kind.name}',
                deviceId: 'peer',
                deviceSeq: kind.index + 1,
                generationId: repo.generationId,
                type: 'answer',
                utc: DateTime.utc(2026, 10, 20, 8, kind.index),
                learningDay: '2026-10-20',
                payload: {
                  'word_id': 'word',
                  'sense_id': 'sense',
                  'kind': kind.name,
                  'question_id': '${kind.name}-0',
                  'content_version': 'v1',
                  'outcome': 'independent',
                  'correctness': 'correct',
                  'raw_answer': kind == QuizKind.meaning ? '银行' : 'bank',
                  'scoring_version': 6,
                  'hinted': false,
                  'target_disclosed': false,
                },
              ).toJson(),
          ], 1);
          final session = repo.createSession(mode: 'review')!;
          expect(session.questions.map((q) => q.question.kind), [
            QuizKind.recall,
          ]);
          final failed = repo.submit(session, 'wrong');
          expect(failed.outcome, AnswerOutcome.incorrect);
          repo.advanceFeedback(session);
          expect(session.stage, SessionStage.quiz);
          if (scenario.nextDayAnswer) now = now.add(const Duration(days: 1));
          final passed = repo.submit(
            session,
            session.currentQuestion!.question.answer,
          );
          expect(passed.outcome, AnswerOutcome.independent);
          expect(passed.recovered, !scenario.nextDayAnswer);
          final answer = repo.answerById(passed.eventId)!;
          expect(
            answer.payload['resolves_failure_ids'],
            contains(failed.eventId),
          );
          expect(answer.payload['recovered'], !scenario.nextDayAnswer);
          if (scenario.nextDayFeedback) now = now.add(const Duration(days: 1));
          repo.advanceFeedback(session);
          expect(session.stage, SessionStage.result);
          final review = repo.allEvents().lastWhere(
            (event) => event.type == 'review_completed',
          );
          expect(review.payload['failure_ids'], contains(failed.eventId));
          expect(review.payload['recovered'], !scenario.nextDayAnswer);
          final progress = repo.progress('sense');
          expect(progress.reviewRecovered(review), !scenario.nextDayAnswer);
          expect(
            progress.reviewDay(review),
            scenario.nextDayAnswer ? '2026-10-22' : '2026-10-21',
          );
          expect(progress.reviewLevel, scenario.nextDayAnswer ? 1 : 0);
          expect(
            progress.dueLearningDay,
            scenario.nextDayAnswer ? '2026-10-25' : '2026-10-22',
          );
          expect(progress.unresolvedFailureIds, isEmpty);
        } finally {
          repo?.close();
          await dir.delete(recursive: true);
        }
      },
    );
  }
}
