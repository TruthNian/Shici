import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

QuizQuestion doQuestion() => QuizQuestion.fromJson({
  'id': 'do-listening',
  'kind': 'listening',
  'prompt': '听音识词',
  'answer': 'do',
  'accepted': ['do'],
  'accepted_by_accent': {
    'us': ['dew', 'due'],
    'uk': <String>[],
  },
  'meaning_answer': '做；进行',
  'meaning_choices': ['做；进行', '露水', '到期的'],
});

List<WordEntry> edition({bool acceptUsHomophones = true}) => [
  WordEntry.fromJson({
    ...makeWord(0).toJson(),
    'lemma': 'do',
    'audio_us': 'audio/us/do.mp3',
    'audio_uk': 'audio/uk/do.mp3',
    'senses': [
      {
        ...makeWord(0).senses.single.toJson(),
        'questions': [
          for (final q in makeWord(0).senses.single.questions)
            {
              ...q.toJson(),
              if (q.kind == QuizKind.listening) ...{
                'answer': 'do',
                'accepted': ['do'],
                if (acceptUsHomophones)
                  'accepted_by_accent': {
                    'us': ['dew', 'due'],
                  },
                'meaning_answer': '做；进行',
                'meaning_choices': ['做；进行', '露水', '到期的'],
                'version': acceptUsHomophones ? 1 : 2,
              },
            },
        ],
      },
    ],
  }),
  ...List.generate(5, (i) => makeWord(i + 1)),
];

void main() {
  test('accent homophones roundtrip, stay listening-only and keep meaning required', () {
    final q = doQuestion();
    expect(QuizQuestion.fromJson(q.toJson()).acceptedByAccent, {
      'us': ['dew', 'due'],
      'uk': <String>[],
    });
    expect(
      QuizQuestion(
        id: 'old',
        kind: QuizKind.recall,
        prompt: 'x',
        answer: 'x',
      ).toJson().containsKey('accepted_by_accent'),
      isFalse,
    );
    for (final spelling in ['dew', 'due']) {
      expect(
        LearningEngine.evaluate(
          q,
          spelling,
          wordAudioAccent: 'us',
          meaningAnswer: '做；进行',
        ),
        AnswerOutcome.independent,
      );
      expect(
        LearningEngine.evaluate(
          q,
          spelling,
          wordAudioAccent: 'us',
          meaningAnswer: '露水',
        ),
        AnswerOutcome.incorrect,
      );
      for (final accent in ['uk', null, 'unknown']) {
        expect(
          LearningEngine.evaluate(
            q,
            spelling,
            wordAudioAccent: accent,
            meaningAnswer: '做；进行',
          ),
          AnswerOutcome.incorrect,
        );
      }
      for (final kind in [QuizKind.recall, QuizKind.meaning]) {
        expect(
          LearningEngine.evaluate(
            QuizQuestion.fromJson({...q.toJson(), 'kind': kind.name}),
            spelling,
            wordAudioAccent: 'us',
            meaningAnswer: '做；进行',
          ),
          AnswerOutcome.incorrect,
        );
      }
    }
    final peace = QuizQuestion(
      id: 'peace-listening',
      kind: QuizKind.listening,
      prompt: '听音识词',
      answer: 'peace',
      accepted: ['peace', 'piece'],
      meaningAnswer: '和平',
      meaningChoices: ['和平', '一块', '战争'],
    );
    for (final accent in ['us', 'uk', null]) {
      expect(
        LearningEngine.evaluate(
          peace,
          'piece',
          wordAudioAccent: accent,
          meaningAnswer: '和平',
        ),
        AnswerOutcome.independent,
      );
      expect(
        LearningEngine.evaluate(
          peace,
          'piece',
          wordAudioAccent: accent,
          meaningAnswer: '一块',
        ),
        AnswerOutcome.incorrect,
      );
    }
  });

  for (final scenario in [
    (accent: 'us', meaning: '做；进行', outcome: AnswerOutcome.independent),
    (accent: 'us', meaning: '露水', outcome: AnswerOutcome.incorrect),
    (accent: 'uk', meaning: '做；进行', outcome: AnswerOutcome.incorrect),
  ]) {
    test(
      'locked ${scenario.accent} do/dew with ${scenario.meaning} and content-rule revision',
      () async {
        final temp = await Directory.systemTemp.createTemp(
          'shici-accent-grading-',
        );
        final repo = await AppRepository.init(
          '${temp.path}/data',
          '${temp.path}/content',
          deviceId: 'accent-local',
          clock: () => DateTime.utc(2026, 10, 21, 5),
        );
        try {
          await repo.loadContent(edition(), contentVersion: 'accent-v1');
          await installFixtureMedia(repo);
          final session = repo.createBlindTestSession()!;
          final listening = session.questions.firstWhere(
            (item) =>
                item.senseId == 's0' &&
                item.question.kind == QuizKind.listening,
          );
          session.questions
            ..remove(listening)
            ..insert(0, listening);
          repo.saveSession(session, sync: true);
          final oldPending = StudySession.fromJson({
            ...session.toJson(),
            'id': 'old-accent-rule-pending',
          });
          final oldPendingDew = StudySession.fromJson({
            ...session.toJson(),
            'id': 'old-accent-rule-pending-dew',
          });
          repo.markListeningPlayed(
            session,
            audioPath: 'audio/${scenario.accent}/do.mp3',
            audioAccent: scenario.accent,
          );
          repo.lockListeningAnswer(session, 'dew');
          // A later preference change must not change the input already heard.
          repo.setSetting('accent', scenario.accent == 'us' ? 'uk' : 'us');
          repo.markListeningContextPlayed(session);
          final attempt = repo.submit(
            session,
            'dew',
            meaningAnswer: scenario.meaning,
          );
          expect(attempt.outcome, scenario.outcome);
          final original = repo.db.select(
            'SELECT json FROM events WHERE event_id=?',
            [attempt.eventId],
          ).single['json'];
          final event = repo.allEvents().singleWhere(
            (e) => e.eventId == attempt.eventId,
          );
          expect(
            jsonMap(event.payload['listening_response'])['word_audio_accent'],
            scenario.accent,
          );
          await expectLater(
            repo.loadContent(
              edition(acceptUsHomophones: false),
              contentVersion: 'accent-v1',
            ),
            throwsFormatException,
          );
          await repo.loadContent(
            edition(acceptUsHomophones: false),
            contentVersion: 'accent-v2',
          );
          expect(
            repo.db.select('SELECT json FROM events WHERE event_id=?', [
              attempt.eventId,
            ]).single['json'],
            original,
          );
          final effective = repo
              .progress('s0')
              .effectiveOutcomes[attempt.eventId];
          expect(
            effective,
            scenario.outcome == AnswerOutcome.independent
                ? AnswerOutcome.disputed
                : AnswerOutcome.incorrect,
          );
          if (scenario.outcome == AnswerOutcome.independent) {
            // Removing another accepted spelling does not change this concrete
            // canonical response or the original question/audio it was given.
            repo.markListeningPlayed(
              oldPending,
              audioPath: 'audio/us/do.mp3',
              audioAccent: 'us',
            );
            repo.lockListeningAnswer(oldPending, 'do');
            repo.markListeningContextPlayed(oldPending);
            expect(
              repo.submit(oldPending, 'do', meaningAnswer: '做；进行').outcome,
              AnswerOutcome.independent,
            );
            // An unanswered position uses the corrected acceptance rules. Its
            // original input and locked spelling remain unchanged.
            repo.markListeningPlayed(
              oldPendingDew,
              audioPath: 'audio/us/do.mp3',
              audioAccent: 'us',
            );
            repo.lockListeningAnswer(oldPendingDew, 'dew');
            repo.markListeningContextPlayed(oldPendingDew);
            expect(
              repo.submit(oldPendingDew, 'dew', meaningAnswer: '做；进行').outcome,
              AnswerOutcome.incorrect,
            );
          }
        } finally {
          repo.close();
          await temp.delete(recursive: true);
        }
      },
    );
  }
}
