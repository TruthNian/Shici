// Necessary regression for the reported V25 -> corrected word-audio update:
// revise only the heard dimension, preserve old locks/questions, and let an
// unseen old-group listening position use a compatible corrected word input.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord;

void main() {
  test(
    'E02 clearer word audio preserves correct evidence and frozen locks',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'shici-word-audio-revision-',
      );
      final repo = await AppRepository.init(
        '${temp.path}/data',
        '${temp.path}/content',
        deviceId: 'word-audio-regression',
        clock: () => DateTime.utc(2026, 10, 13, 3),
      );
      Future<List<WordEntry>> edition(
        String version, {
        bool corrected = false,
      }) async {
        final files = <String, String>{};
        final words = <WordEntry>[];
        for (final term in ['dinner', 'factor']) {
          final sid = 'w-$term-core';
          final audio = <String, String>{};
          for (final accent in ['us', 'uk']) {
            for (final suffix in ['', '-core']) {
              final relative = 'audio/$accent/$term$suffix.mp3';
              final bytes = [suffix.isNotEmpty && corrected ? 2 : 1];
              final file = File(
                '${repo.contentDir}/versions/$version/$relative',
              );
              await file.parent.create(recursive: true);
              await file.writeAsBytes(bytes);
              files[relative] = sha256.convert(bytes).toString();
              audio['$accent$suffix'] = 'versions/$version/$relative';
            }
          }
          final relative = 'audio/listening/$term-1.mp3';
          final sentence = File(
            '${repo.contentDir}/versions/$version/$relative',
          );
          await sentence.parent.create(recursive: true);
          await sentence.writeAsBytes([3]);
          files[relative] = sha256.convert([3]).toString();
          final zh = term == 'dinner' ? '晚餐；正餐' : '因素';
          words.add(
            WordEntry(
              id: 'w-$term',
              lemma: term,
              ipaUs: term == 'dinner' ? '/ˈdɪnɚ/' : '/ˈfæk.təɹ/',
              ipaUk: term == 'dinner' ? '/ˈdɪnə/' : '/ˈfæk.tə/',
              audioUs: audio['us']!,
              audioUk: audio['uk']!,
              senses: [
                SenseEntry(
                  id: sid,
                  pos: 'noun',
                  definitionEn: 'The unchanged meaning of $term',
                  definitionZh: zh,
                  teaching: true,
                  pronunciation: {
                    'audio_us': audio['us-core']!,
                    'audio_uk': audio['uk-core']!,
                    if (corrected) 'spoken_form': term,
                  },
                  questions: [
                    QuizQuestion(
                      id: '$sid-recall-1',
                      kind: QuizKind.recall,
                      prompt: 'One independent ____ context.',
                      answer: term,
                      accepted: [term],
                    ),
                    QuizQuestion(
                      id: '$sid-listening-1',
                      kind: QuizKind.listening,
                      prompt: 'Listen to the word, lock English, then listen to its context.',
                      answer: term,
                      accepted: [term],
                      audio: 'versions/$version/$relative',
                      meaningAnswer: zh,
                      meaningChoices: [zh, '其他含义甲', '其他含义乙'],
                    ),
                    QuizQuestion(
                      id: '$sid-meaning-1',
                      kind: QuizKind.meaning,
                      prompt: 'The $term context.',
                      answer: zh,
                      accepted: [zh],
                      choices: [zh, '其他含义甲', '其他含义乙'],
                    ),
                  ],
                ),
              ],
            ),
          );
        }
        await File('${repo.contentDir}/versions/$version/manifest.json')
            .writeAsString(jsonEncode({'files': files}));
        words.addAll(List.generate(3, (i) => makeWord(i + 1)));
        return words;
      }

      try {
        await repo.loadContent(await edition('v25'), contentVersion: 'v25');
        final session = repo.createBlindTestSession()!;
        final dinnerQuestions =
            session.questions
                .where((q) => q.senseId == 'w-dinner-core')
                .toList()
              ..sort(
                (a, b) =>
                    [QuizKind.recall, QuizKind.listening, QuizKind.meaning]
                        .indexOf(a.question.kind)
                        .compareTo(
                          [
                            QuizKind.recall,
                            QuizKind.listening,
                            QuizKind.meaning,
                          ].indexOf(b.question.kind),
                        ),
              );
        expect(dinnerQuestions, hasLength(3));
        session.questions
          ..removeWhere((q) => q.senseId == 'w-dinner-core')
          ..insertAll(0, dinnerQuestions);
        repo.saveSession(session, sync: true);
        StudySession pending(String id, String senseId) {
          final copy = StudySession.fromJson({...session.toJson(), 'id': id});
          final listening = copy.questions.firstWhere(
            (q) =>
                q.senseId == senseId && q.question.kind == QuizKind.listening,
          );
          copy.questions
            ..remove(listening)
            ..insert(0, listening);
          repo.saveSession(copy, sync: true);
          return copy;
        }

        final untouched = pending('unplayed-old-group', 'w-factor-core');
        final locked = pending('locked-old-group', 'w-dinner-core');
        repo.markListeningPlayed(locked);
        repo.lockListeningAnswer(locked, 'dinner');
        final lockedQuestion = jsonEncode(locked.currentQuestion!.toJson());
        final recall = repo.submit(session, 'dinner');
        repo.markListeningPlayed(session);
        repo.lockListeningAnswer(session, 'dinner');
        repo.markListeningContextPlayed(session);
        final listening = repo.submit(
          session,
          'dinner',
          meaningAnswer: '晚餐；正餐',
        );
        final meaning = repo.submit(session, '晚餐；正餐');
        expect([
          recall.outcome,
          listening.outcome,
          meaning.outcome,
        ], everyElement(AnswerOutcome.independent));
        final originalEvents = {
          for (final e in repo.allEvents().where((e) => e.type == 'answer'))
            e.eventId: e.encode(),
        };
        await repo.loadContent(
          await edition('same-bytes'),
          contentVersion: 'same-bytes',
        );
        expect(
          LearningEngine.effectiveOutcomes(repo.allEvents())[listening.eventId],
          AnswerOutcome.independent,
          reason: 'A version prefix change is not an acoustic input change.',
        );
        await repo.loadContent(
          await edition('v28', corrected: true),
          contentVersion: 'v28',
        );
        final outcomes = LearningEngine.effectiveOutcomes(repo.allEvents());
        expect(
          outcomes[listening.eventId],
          AnswerOutcome.independent,
          reason: 'A clearer word recording cannot revoke an unchanged correct response.',
        );
        expect(outcomes[recall.eventId], AnswerOutcome.independent);
        expect(outcomes[meaning.eventId], AnswerOutcome.independent);
        expect(repo.progress('w-dinner-core').passedKinds, {
          QuizKind.recall,
          QuizKind.meaning,
          QuizKind.listening,
        });
        expect(repo.progress('w-dinner-core').pendingReview, isFalse);
        expect(repo.progress('w-dinner-core').pendingKinds, isEmpty);
        for (final event in repo.allEvents().where(
          (e) => originalEvents.containsKey(e.eventId),
        )) {
          expect(event.encode(), originalEvents[event.eventId]);
        }
        // The phone remains on V25, so an old-input answer can arrive after the
        // desktop imports V28. The same correct response must remain valid.
        final oldAnswer = repo.allEvents().singleWhere(
          (e) => e.eventId == listening.eventId,
        );
        final lateJson = {
          ...oldAnswer.toJson(),
          'event_id': 'late-old-audio-fixture',
          'device_id': 'old-audio-peer-fixture',
          'device_seq': 1,
        };
        final latePayload = {...oldAnswer.payload};
        latePayload['listening_response'] =
            {...jsonMap(latePayload['listening_response'])}
              ..remove('word_audio_path')
              ..remove('word_audio_sha256')
              ..remove('word_audio_accent');
        lateJson['payload'] = latePayload;
        repo.mergeRemoteEvents([lateJson], 1);
        expect(
          LearningEngine.effectiveOutcomes(
            repo.allEvents(),
          )['late-old-audio-fixture'],
          isIn([AnswerOutcome.independent, AnswerOutcome.hinted]),
          reason: 'Exposure policy may still apply, but a voice update alone must not dispute a correct late response.',
        );
        expect(
          repo
              .allEvents()
              .singleWhere((e) => e.eventId == 'late-old-audio-fixture')
              .encode(),
          LearningEvent.fromJson(lateJson).encode(),
        );
        final correctedWord = repo.listeningWordForSessionSense(
          untouched,
          'w-factor-core',
        )!;
        expect(
          correctedWord.senses.single.audioUs,
          'versions/v28/audio/us/factor-core.mp3',
        );
        expect(
          repo
              .wordForSessionSense(untouched, 'w-factor-core')!
              .senses
              .single
              .audioUs,
          'versions/v25/audio/us/factor-core.mp3',
        );
        final teachingWord = repo.displayWordForSessionSense(
          untouched,
          'w-factor-core',
        )!;
        expect(
          teachingWord.senses.single.audioUs,
          'versions/v28/audio/us/factor-core.mp3',
        );
        expect(
          teachingWord.senses.single.audioUk,
          'versions/v28/audio/uk/factor-core.mp3',
        );
        expect(
          teachingWord.senses.single.pronunciation['spoken_form'],
          'factor',
        );
        final oldSentence = untouched.currentQuestion!.question.audio;
        repo.markListeningPlayed(untouched);
        repo.lockListeningAnswer(untouched, 'factor');
        repo.saveSession(untouched, sync: true);
        final resumed = repo.resumeSession(untouched.id);
        expect(resumed.listeningResponse!.lockedAnswer, 'factor');
        expect(
          jsonMap(resumed.listeningResponse!.toJson())['word_audio_path'],
          'versions/v28/audio/us/factor-core.mp3',
        );
        expect(resumed.currentQuestion!.question.audio, oldSentence);
        expect(resumed.contentVersion, 'v25');
        repo.markListeningContextPlayed(resumed);
        expect(
          repo.submit(resumed, 'factor', meaningAnswer: '因素').outcome,
          AnswerOutcome.independent,
        );
        final resumedOld = repo.resumeSession(locked.id);
        expect(resumedOld.listeningResponse!.lockedAnswer, 'dinner');
        expect(
          jsonEncode(resumedOld.currentQuestion!.toJson()),
          lockedQuestion,
        );
        final frozenWord = repo.listeningWordForSessionSense(
          resumedOld,
          'w-dinner-core',
        )!;
        expect(
          frozenWord.senses.single.audioUs,
          'versions/v25/audio/us/dinner-core.mp3',
        );
        final lockedBeforeTeaching = jsonEncode(resumedOld.toJson());
        final remedialWord = repo.displayWordForSessionSense(
          resumedOld,
          'w-dinner-core',
        )!;
        expect(
          remedialWord.senses.single.audioUs,
          'versions/v28/audio/us/dinner-core.mp3',
        );
        expect(
          jsonEncode(resumedOld.toJson()),
          lockedBeforeTeaching,
          reason: 'Updated teaching media cannot rewrite the frozen played input or English lock',
        );
        expect(
          () => repo.lockListeningAnswer(resumedOld, 'changed'),
          throwsStateError,
        );
        repo.markListeningContextPlayed(resumedOld);
        expect(
          repo.submit(resumedOld, 'dinner', meaningAnswer: '晚餐；正餐').outcome,
          isIn([AnswerOutcome.independent, AnswerOutcome.hinted]),
        );
        // A later Chinese display clarification cannot keep teaching on the
        // obsolete sound when its English meaning, POS and IPA are unchanged.
        final translated = await edition('v29', corrected: true);
        final dinnerIndex = translated.indexWhere(
          (word) => word.id == 'w-dinner',
        );
        final clarified = translated[dinnerIndex].toJson();
        clarified['senses'][0]['definition_zh'] = '晚餐；一天中的正餐';
        translated[dinnerIndex] = WordEntry.fromJson(clarified);
        await repo.loadContent(translated, contentVersion: 'v29');
        final frozenBeforeDisplay = jsonEncode(locked.toJson());
        final clarifiedTeaching = repo.displayWordForSessionSense(
          locked,
          'w-dinner-core',
        )!;
        expect(clarifiedTeaching.senses.single.definitionZh, '晚餐；一天中的正餐');
        expect(
          clarifiedTeaching.senses.single.audioUs,
          'versions/v29/audio/us/dinner-core.mp3',
        );
        expect(jsonEncode(locked.toJson()), frozenBeforeDisplay);
      } finally {
        repo.close();
        await temp.delete(recursive: true);
      }
    },
  );
}
