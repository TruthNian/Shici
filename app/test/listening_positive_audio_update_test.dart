import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show installFixtureMedia, makeWord;

const senseId = 'w-hand-crew';
const questionId = '$senseId-listening-1';

void main() {
  late Directory temp;
  late AppRepository repo;

  Future<List<WordEntry>> edition(
    String version, {
    String answer = 'hands',
    String definition = '人手；工作人员',
    int audioByte = 1,
    int sentenceByte = 9,
    String context = 'We need more hands to finish the job.',
    String? supportZh,
    List<String>? meaningChoices,
    int questionVersion = 1,
  }) async {
    final files = <String, String>{};
    final paths = <String, String>{};
    for (final accent in ['us', 'uk']) {
      final relative = 'audio/$accent/hands.mp3';
      final file = File('${repo.contentDir}/versions/$version/$relative');
      await file.parent.create(recursive: true);
      await file.writeAsBytes([audioByte]);
      files[relative] = sha256.convert([audioByte]).toString();
      paths[accent] = 'versions/$version/$relative';
    }
    const sentence = 'audio/listening/hands.mp3';
    final sentenceFile = File('${repo.contentDir}/versions/$version/$sentence');
    await sentenceFile.parent.create(recursive: true);
    await sentenceFile.writeAsBytes([sentenceByte]);
    files[sentence] = sha256.convert([sentenceByte]).toString();
    await File('${repo.contentDir}/versions/$version/manifest.json')
        .writeAsString(jsonEncode({'files': files}));
    return [
      WordEntry(
        id: 'w-hand',
        lemma: 'hand',
        ipaUs: '/hænd/',
        ipaUk: '/hænd/',
        audioUs: paths['us']!,
        audioUk: paths['uk']!,
        senses: [
          SenseEntry(
            id: senseId,
            pos: 'noun',
            definitionEn: 'workers available to help',
            definitionZh: definition,
            pronunciation: {
              'ipa_us': '/hændz/',
              'ipa_uk': '/hændz/',
              'audio_us': paths['us']!,
              'audio_uk': paths['uk']!,
            },
            questions: [
              QuizQuestion(
                id: '$senseId-recall-1',
                kind: QuizKind.recall,
                prompt: 'We need more ____ to finish the job.',
                answer: 'hands',
                accepted: ['hands'],
              ),
              QuizQuestion(
                id: questionId,
                kind: QuizKind.listening,
                prompt:
                    'Listen to the word, then select its contextual meaning.',
                context: context,
                supportZh: supportZh,
                version: questionVersion,
                answer: answer,
                accepted: [answer],
                audio: 'versions/$version/$sentence',
                meaningAnswer: definition,
                meaningChoices: meaningChoices ?? [definition, '物品', '方向'],
              ),
              QuizQuestion(
                id: '$senseId-meaning-1',
                kind: QuizKind.meaning,
                prompt: 'What does hands mean here?',
                answer: definition,
                accepted: [definition],
                choices: [definition, '物品', '方向'],
              ),
            ],
          ),
        ],
      ),
      ...List.generate(4, (index) => makeWord(index + 1)),
    ];
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-positive-voice-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'positive-voice-fixture',
      clock: () => DateTime.utc(2026, 11, 8, 2),
    );
  });
  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  Future<void> loadOld({String answer = 'hands'}) async {
    await repo.loadContent(
      await edition('voice-old', answer: answer),
      contentVersion: 'voice-old',
    );
    await installFixtureMedia(repo);
  }

  AttemptResult answerListening(String raw, {String meaning = '人手；工作人员'}) {
    final session = repo.createBlindTestSession()!;
    final item = session.questions.firstWhere(
      (entry) => entry.question.id == questionId,
    );
    session.questions
      ..remove(item)
      ..insert(0, item);
    repo.saveSession(session, sync: true);
    repo.markListeningPlayed(session);
    repo.lockListeningAnswer(session, raw);
    repo.markListeningContextPlayed(session);
    return repo.submit(session, raw, meaningAnswer: meaning);
  }

  for (final response in [
    (raw: 'hand', meaning: '人手；工作人员'),
    (raw: 'hands', meaning: '物品'),
  ]) {
    test(
      'a clearer voice cannot turn an old wrong response into a pass: $response',
      () async {
        await loadOld();
        final attempt = answerListening(
          response.raw,
          meaning: response.meaning,
        );
        expect(attempt.outcome, AnswerOutcome.incorrect);
        await repo.loadContent(
          await edition('voice-new', audioByte: 2),
          contentVersion: 'voice-new',
        );
        expect(
          repo.progress(senseId).effectiveOutcomes[attempt.eventId],
          AnswerOutcome.disputed,
        );
        expect(
          repo.progress(senseId).passedKinds,
          isNot(contains(QuizKind.listening)),
        );
      },
    );
  }

  for (final raw in ['hand', 'hands']) {
    test(
      'hands answer correction still requires a fresh check for old $raw',
      () async {
        await loadOld(answer: 'hand');
        final attempt = answerListening(raw);
        expect(
          attempt.outcome,
          raw == 'hand' ? AnswerOutcome.independent : AnswerOutcome.incorrect,
        );
        final before = repo
            .allEvents()
            .singleWhere((event) => event.eventId == attempt.eventId)
            .encode();
        await repo.loadContent(
          await edition('voice-new', audioByte: 2),
          contentVersion: 'voice-new',
        );
        expect(
          repo.progress(senseId).effectiveOutcomes[attempt.eventId],
          AnswerOutcome.disputed,
        );
        expect(
          repo
              .allEvents()
              .singleWhere((event) => event.eventId == attempt.eventId)
              .encode(),
          before,
        );
      },
    );
  }

  test(
    'a changed meaning cannot hide behind the positive-audio exception',
    () async {
      await loadOld();
      final attempt = answerListening('hands');
      expect(attempt.outcome, AnswerOutcome.independent);
      await repo.loadContent(
        await edition('voice-new', definition: '船员', audioByte: 2),
        contentVersion: 'voice-new',
      );
      expect(
        repo.progress(senseId).effectiveOutcomes[attempt.eventId],
        AnswerOutcome.disputed,
      );
    },
  );

  test(
    'legacy answers without raw input do not acquire the audio exception',
    () async {
      await loadOld();
      final attempt = answerListening('hands');
      final original = repo.allEvents().singleWhere(
        (event) => event.eventId == attempt.eventId,
      );
      final legacy = original.toJson();
      legacy['event_id'] = 'legacy-no-raw-audio';
      legacy['device_id'] = 'legacy-audio-peer';
      legacy['device_seq'] = 1;
      final payload = {...original.payload}
        ..remove('raw_answer')
        ..remove('meaning_answer');
      payload['scoring_version'] = 4;
      legacy['payload'] = payload;
      repo.mergeRemoteEvents([legacy], 1);
      await repo.loadContent(
        await edition('voice-new', audioByte: 2),
        contentVersion: 'voice-new',
      );
      expect(
        repo.progress(senseId).effectiveOutcomes[attempt.eventId],
        AnswerOutcome.independent,
      );
      expect(
        repo.progress(senseId).effectiveOutcomes['legacy-no-raw-audio'],
        AnswerOutcome.disputed,
      );
    },
  );
  StudySession pendingListening() {
    final session = repo.createBlindTestSession()!;
    final item = session.questions.firstWhere(
      (entry) => entry.question.id == questionId,
    );
    session.questions
      ..remove(item)
      ..insert(0, item);
    repo.saveSession(session, sync: true);
    return session;
  }

  Future<void> correctedEdition() async {
    await repo.loadContent(
      await edition('voice-new', questionVersion: 2, audioByte: 2),
      contentVersion: 'voice-new',
    );
  }

  for (final locked in [false, true]) {
    test(
      'pending old grading is corrected with lock=$locked and survives review',
      () async {
        await loadOld(answer: 'hand');
        var session = pendingListening();
        if (locked) {
          repo.markListeningPlayed(session);
          repo.lockListeningAnswer(session, 'hands');
        }
        final oldAudio = session.currentQuestion!.question.audio;
        final oldResponse = session.listeningResponse?.toJson();
        final originalEvents = {
          for (final event in repo.allEvents()) event.eventId: event.encode(),
        };
        await correctedEdition();
        session = repo.resumeSession(session.id);
        expect(session.contentVersion, 'voice-old');
        expect(session.currentQuestion!.gradingContentVersion, 'voice-new');
        expect(session.currentQuestion!.question.answer, 'hands');
        expect(session.currentQuestion!.question.audio, oldAudio);
        if (locked) expect(session.listeningResponse!.toJson(), oldResponse);
        for (final event in repo.allEvents()) {
          if (originalEvents.containsKey(event.eventId)) {
            expect(event.encode(), originalEvents[event.eventId]);
          }
        }
        final serialized = StudySession.fromJson(session.toJson());
        expect(serialized.currentQuestion!.gradingContentVersion, 'voice-new');
        repo.close();
        repo = await AppRepository.init(
          '${temp.path}/data',
          '${temp.path}/media',
          deviceId: 'positive-voice-fixture',
          clock: () => DateTime.utc(2026, 11, 8, 2),
        );
        session = repo.resumeSession(session.id);
        expect(session.currentQuestion!.gradingContentVersion, 'voice-new');
        if (!locked) {
          repo.markListeningPlayed(session);
          repo.lockListeningAnswer(session, 'hands');
        }
        repo.markListeningContextPlayed(session);
        final result = repo.submit(session, 'hands', meaningAnswer: '人手；工作人员');
        expect(
          result.outcome,
          isIn([AnswerOutcome.independent, AnswerOutcome.hinted]),
        );
        final answer = repo.allEvents().singleWhere(
          (e) => e.eventId == result.eventId,
        );
        expect(answer.payload['content_version'], 'voice-old');
        expect(answer.payload['grading_content_version'], 'voice-new');
        expect(answer.payload['question_version'], 2);
        if (locked) {
          final response = jsonMap(answer.payload['listening_response']);
          expect(response['word_audio_path'], oldResponse!['word_audio_path']);
          expect(response['locked_answer'], 'hands');
        }
        // A later package import and a late offline answer use the grading
        // edition, rather than resurrecting the original erroneous hand key.
        await repo.loadContent(
          await edition('voice-third', questionVersion: 2, audioByte: 3),
          contentVersion: 'voice-third',
        );
        expect(
          repo.progress(senseId).effectiveOutcomes[result.eventId],
          result.outcome,
        );
        final late = answer.toJson();
        late['event_id'] = 'late-corrected-hands-$locked';
        late['device_id'] = 'late-grading-peer';
        late['device_seq'] = 1;
        repo.mergeRemoteEvents([late], 1);
        expect(
          repo.progress(senseId).effectiveOutcomes[late['event_id']],
          result.outcome,
        );
        final unproven = answer.toJson();
        unproven['event_id'] = 'unknown-grading-edition-$locked';
        unproven['device_id'] = 'unknown-grading-peer';
        unproven['device_seq'] = 1;
        unproven['payload'] = {
          ...answer.payload,
          'grading_content_version': 'missing-edition',
        };
        repo.mergeRemoteEvents([unproven], 1);
        expect(
          repo.progress(senseId).effectiveOutcomes[unproven['event_id']],
          AnswerOutcome.disputed,
        );
      },
    );
  }

  test(
    'backup and cloud restore retain an intermediate grading edition',
    () async {
      await loadOld(answer: 'hand');
      var session = pendingListening();
      repo.markListeningPlayed(session);
      repo.lockListeningAnswer(session, 'hands');
      repo.markListeningContextPlayed(session);
      await correctedEdition();
      session = repo.resumeSession(session.id);
      final locked = session.listeningResponse!.toJson();
      await repo.loadContent(
        await edition('voice-third', questionVersion: 2, audioByte: 3),
        contentVersion: 'voice-third',
      );
      await installFixtureMedia(repo);
      final point = repo.createRestorePoint();
      expect(
        point.manifest['content_versions'],
        containsAll(['voice-old', 'voice-new', 'voice-third']),
      );
      final backup = await repo.exportBackup();
      final restored = await AppRepository.init(
        '${temp.path}/restored',
        '${temp.path}/restored-media',
        deviceId: 'restored-grading-fixture',
        clock: () => DateTime.utc(2026, 11, 8, 2),
      );
      try {
        await restored.restoreBackup(backup, confirmed: true);
        final resumed = restored.loadSession()!;
        expect(resumed.contentVersion, 'voice-old');
        expect(resumed.currentQuestion!.gradingContentVersion, 'voice-new');
        expect(resumed.listeningResponse!.toJson(), locked);
        expect(
          restored.submit(resumed, 'hands', meaningAnswer: '人手；工作人员').outcome,
          isIn([AnswerOutcome.independent, AnswerOutcome.hinted]),
        );
      } finally {
        restored.close();
      }
      repo.restoreCloudManifest(
        point.manifest,
        confirmed: true,
        pointId: point.id,
      );
      session = repo.loadSession()!;
      expect(session.currentQuestion!.gradingContentVersion, 'voice-new');
      expect(session.listeningResponse!.toJson(), locked);
      expect(
        repo.submit(session, 'hands', meaningAnswer: '人手；工作人员').outcome,
        isIn([AnswerOutcome.independent, AnswerOutcome.hinted]),
      );
    },
  );

  test(
    'an active locked question adopts grading at submit without another click',
    () async {
      await loadOld(answer: 'hand');
      final session = pendingListening();
      repo.markListeningPlayed(session);
      repo.lockListeningAnswer(session, 'hands');
      repo.markListeningContextPlayed(session);
      final locked = session.listeningResponse!.toJson();
      await correctedEdition();
      final result = repo.submit(session, 'hands', meaningAnswer: '人手；工作人员');
      expect(
        result.outcome,
        isIn([AnswerOutcome.independent, AnswerOutcome.hinted]),
      );
      final payload = repo.answerById(result.eventId)!.payload;
      expect(payload['grading_content_version'], 'voice-new');
      expect(payload['listening_response'], locked);
      expect(session.contentVersion, 'voice-old');
    },
  );

  for (final changedInput in [
    'meaning',
    'context',
    'support',
    'choices',
    'sentence',
  ]) {
    test('grading adoption rejects changed $changedInput input', () async {
      await loadOld(answer: 'hand');
      final session = pendingListening();
      repo.markListeningPlayed(session);
      repo.lockListeningAnswer(session, 'hands');
      final response = session.listeningResponse!.toJson();
      await repo.loadContent(
        await edition(
          'voice-new',
          questionVersion: 2,
          definition: changedInput == 'meaning' ? '船员' : '人手；工作人员',
          context: changedInput == 'context'
              ? 'All hands on deck.'
              : 'We need more hands to finish the job.',
          supportZh: changedInput == 'support' ? '需要更多人手。' : null,
          meaningChoices: changedInput == 'choices'
              ? ['人手；工作人员', '手掌', '手臂']
              : null,
          sentenceByte: changedInput == 'sentence' ? 8 : 9,
        ),
        contentVersion: 'voice-new',
      );
      final resumed = repo.resumeSession(session.id);
      expect(resumed.currentQuestion!.gradingContentVersion, isNull);
      expect(resumed.currentQuestion!.question.answer, 'hand');
      expect(resumed.listeningResponse!.toJson(), response);
    });
  }
}
