import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

WordEntry _word({
  String? context,
  String? supportZh,
  String? listeningSupportZh,
  String meaningAnswer = '银行',
  List<String> meaningAccepted = const [],
}) => WordEntry(
  id: 'word',
  lemma: 'bank',
  senses: [
    SenseEntry(
      id: 'sense',
      definitionZh: '银行',
      questions: [
        for (final kind in QuizKind.values)
          for (final suffix in ['', '-fresh'])
            QuizQuestion(
              id: 'question-${kind.name}$suffix',
              kind: kind,
              prompt: 'Choose the financial institution',
              answer: kind == QuizKind.meaning ? meaningAnswer : 'bank',
              accepted: kind == QuizKind.meaning ? meaningAccepted : const [],
              context: kind == QuizKind.meaning ? context : null,
              supportZh: kind == QuizKind.meaning
                  ? supportZh
                  : kind == QuizKind.listening
                  ? listeningSupportZh
                  : null,
            ),
      ],
    ),
  ],
);

void main() {
  for (final change in [
    (
      name: 'adds context',
      before: _word(),
      after: _word(context: 'I deposited cash at the bank.'),
      affected: false,
    ),
    (
      name: 'removes context',
      before: _word(context: 'I deposited cash at the bank.'),
      after: _word(),
      affected: false,
    ),
    (
      name: 'changes Chinese support',
      before: _word(supportZh: '存款地点'),
      after: _word(supportZh: '经营存贷款的金融机构'),
      affected: true,
    ),
    (
      name: 'adds visible Chinese support',
      before: _word(),
      after: _word(supportZh: '经营存贷款的金融机构'),
      affected: true,
    ),
    (
      name: 'removes visible Chinese support',
      before: _word(supportZh: '存款地点'),
      after: _word(),
      affected: true,
    ),
    (
      name: 'retains evidence when hidden listening support changes',
      before: _word(listeningSupportZh: '存款地点'),
      after: _word(listeningSupportZh: '经营存贷款的金融机构'),
      affected: false,
    ),
    (
      name: 'retains a still-correct response after a grading-only correction',
      before: _word(),
      after: _word(meaningAnswer: '金融机构', meaningAccepted: ['银行']),
      affected: false,
    ),
    (
      name: 'normalizes absent and empty optional text',
      before: _word(),
      after: _word(context: '', supportZh: ''),
      affected: false,
    ),
  ]) {
    test(
      'content review ${change.name} without revising unaffected abilities',
      () async {
        final dir = await Directory('${Directory.current.path}/.dart_tool')
            .createTemp('shici-audit55-input-');
        AppRepository? repo;
        try {
          repo = await AppRepository.init(
            '${dir.path}/data',
            '${dir.path}/content',
            deviceId: 'local',
            clock: () => DateTime.utc(2026, 11, 14, 10),
          );
          await repo.loadContent([change.before], contentVersion: 'before');
          final introduction = repo.createSession(mode: 'new')!;
          expect(introduction.stage, SessionStage.teaching);
          repo.advanceTeaching(introduction);
          expect(introduction.completedLessonFingerprints.keys, ['sense']);
          // The retained completed introduction is a separate learning fact.
          // Peer answers below supply mastery without inventing a local score.
          introduction.stage = SessionStage.result;
          repo.saveSession(introduction, sync: true);
          final originals = [
            for (final kind in QuizKind.values)
              LearningEvent(
                eventId: 'answer-${kind.name}',
                deviceId: 'peer',
                deviceSeq: kind.index + 1,
                generationId: repo.generationId,
                type: 'answer',
                utc: DateTime.utc(2026, 11, 14, 9, kind.index),
                learningDay: repo.learningDay,
                payload: {
                  'word_id': 'word',
                  'sense_id': 'sense',
                  'question_id': 'question-${kind.name}',
                  'kind': kind.name,
                  'content_version': 'before',
                  'outcome': AnswerOutcome.independent.name,
                  'correctness': AnswerCorrectness.correct.name,
                  'raw_answer': kind == QuizKind.meaning ? '银行' : 'bank',
                  'scoring_version': 6,
                  'hinted': false,
                  'target_disclosed': false,
                },
              ),
          ];
          repo.mergeRemoteEvents(originals.map((e) => e.toJson()).toList(), 1);
          expect(repo.progress('sense').initiallyComplete, isTrue);
          await repo.loadContent([change.after], contentVersion: 'after');
          final revisions = repo.allEvents().where(
            (e) => e.type == 'content_revision',
          );
          expect(revisions, hasLength(change.affected ? 1 : 0));
          if (change.affected) {
            expect(revisions.single.payload['affected_event_ids'], [
              'answer-meaning',
            ]);
            final progress = repo.progress('sense');
            expect(progress.hasCompletedInitialLearning, isTrue);
            expect(progress.needsInitialRecheck, isTrue);
            expect(
              progress.effectiveOutcomes['answer-meaning'],
              AnswerOutcome.disputed,
            );
            expect(
              progress.effectiveOutcomes['answer-recall'],
              AnswerOutcome.independent,
            );
            expect(
              progress.effectiveOutcomes['answer-listening'],
              AnswerOutcome.independent,
            );
            final recheck = repo.createSession(mode: 'mixed')!;
            expect(recheck.lessonSenseIds, isEmpty);
            expect(recheck.stage, SessionStage.quiz);
            expect(recheck.questions.map((q) => q.question.kind), [
              QuizKind.meaning,
            ]);
          }
          for (final original in originals) {
            expect(
              repo.answerById(original.eventId)!.encode(),
              original.encode(),
            );
          }
        } finally {
          repo?.close();
          await dir.delete(recursive: true);
        }
      },
    );
  }
}
