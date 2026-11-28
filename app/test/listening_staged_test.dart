// Necessary regression cases for meaning-choice leakage and durable word locks.
// All profiles, events and media are isolated fixtures.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'blind_assessment_test.dart' show blindWord;
import 'domain_repository_test.dart' show installFixtureMedia;

WordEntry stagedWord(int index) {
  final word = blindWord(index);
  return WordEntry.fromJson({
    ...word.toJson(),
    'senses': [
      for (final sense in word.senses)
        {
          ...sense.toJson(),
          'questions': [
            for (final q in sense.questions)
              {
                ...q.toJson(),
                'support_zh': '保留的中文背景____。',
                if (q.kind == QuizKind.listening) ...{
                  'meaning_answer': sense.definitionZh,
                  'meaning_choices': [sense.definitionZh, '推迟', '取消', '隐藏'],
                },
              },
          ],
        },
    ],
  });
}

void main() {
  late Directory temp;
  late AppRepository repo;
  final now = DateTime.utc(2026, 10, 13, 2);
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-staged-listening-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'staged-phone',
      clock: () => now,
    );
    await repo.loadContent(
      List.generate(12, stagedWord),
      contentVersion: 'staged-v1',
    );
  });
  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  StudySession startListening() {
    final session = repo.createBlindTestSession()!;
    final listening = session.questions.firstWhere(
      (item) => item.question.kind == QuizKind.listening,
    );
    session.questions
      ..remove(listening)
      ..insert(0, listening);
    repo.saveSession(session, sync: true);
    return session;
  }

  test('listening requires playback and an immutable English lock before one final answer', () {
    final session = startListening();
    final q = session.currentQuestion!.question;
    expect(
      StudySession.fromJson(session.toJson())
          .currentQuestion!
          .question
          .supportZh,
      '保留的中文背景____。',
    );
    expect(() => repo.lockListeningAnswer(session, q.answer), throwsStateError);
    expect(
      () => repo.submit(session, q.answer, meaningAnswer: q.meaningAnswer),
      throwsStateError,
    );
    repo.markListeningPlayed(session);
    expect(
      () => repo.submit(session, q.answer, meaningAnswer: q.meaningAnswer),
      throwsStateError,
    );
    repo.lockListeningAnswer(session, q.answer);
    expect(repo.allEvents().where((e) => e.type == 'answer'), isEmpty);
    expect(
      () => repo.lockListeningAnswer(session, 'changed'),
      throwsStateError,
    );
    expect(
      () => repo.submit(session, 'changed', meaningAnswer: q.meaningAnswer),
      throwsStateError,
    );
    expect(
      () => repo.submit(session, q.answer, meaningAnswer: q.meaningAnswer),
      throwsStateError,
    );
    repo.markListeningContextPlayed(session);
    expect(() => repo.submit(session, q.answer), throwsStateError);
    final result = repo.submit(
      session,
      q.answer,
      meaningAnswer: q.meaningAnswer,
    );
    expect(result.outcome, AnswerOutcome.independent);
    final event = repo.allEvents().singleWhere((e) => e.type == 'answer');
    expect(event.payload['raw_answer'], q.answer);
    expect(
      jsonMap(event.payload['listening_response'])['playback_started'],
      isTrue,
    );
    expect(
      jsonMap(event.payload['listening_response'])['locked_answer'],
      q.answer,
    );
  });

  test('correct meaning cannot repair a wrong locked word and a repeated question starts fresh', () {
    final session = startListening();
    final first = session.currentQuestion!;
    session.questions.insert(1, first);
    repo.markListeningPlayed(session);
    repo.lockListeningAnswer(session, 'wrong-spelling');
    repo.markListeningContextPlayed(session);
    expect(
      repo
          .submit(
            session,
            'wrong-spelling',
            meaningAnswer: first.question.meaningAnswer,
          )
          .outcome,
      AnswerOutcome.incorrect,
    );
    expect(session.currentQuestion!.question.id, first.question.id);
    expect(session.listeningResponse, isNull);
    expect(
      () => repo.lockListeningAnswer(session, first.question.answer),
      throwsStateError,
    );
    repo.markListeningPlayed(session);
    repo.skipListeningAnswer(session);
    expect(repo.allEvents().where((e) => e.type == 'answer'), hasLength(2));
    expect(
      repo
          .allEvents()
          .singleWhere(
            (e) => e.type == 'answer' && e.payload['listening_skipped'] == true,
          )
          .payload['raw_answer'],
      '',
    );
  });

  test('locked word survives restart, device sync, full backup and cloud restore point', () async {
    final session = startListening();
    final q = session.currentQuestion!.question;
    repo.markListeningPlayed(session);
    repo.lockListeningAnswer(session, q.answer);
    session.meaningDraft = q.meaningAnswer!;
    repo.markListeningContextPlayed(session);
    repo.saveSession(session);
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      clock: () => now,
    );
    expect(
      repo.resumeSession(session.id).listeningResponse!.lockedAnswer,
      q.answer,
    );
    final peer = await AppRepository.init(
      '${temp.path}/peer',
      '${temp.path}/peer-media',
      deviceId: 'staged-peer',
      clock: () => now,
    );
    try {
      await peer.loadContent(repo.words, contentVersion: 'staged-v1');
      peer.mergeRemoteEvents(
        repo.allEvents().map((e) => e.toJson()).toList(),
        1,
      );
      expect(
        peer.resumeSession(session.id).listeningResponse!.lockedAnswer,
        q.answer,
      );
    } finally {
      peer.close();
    }
    await installFixtureMedia(repo);
    final backup = await repo.exportBackup();
    final restored = await AppRepository.init(
      '${temp.path}/restored',
      '${temp.path}/restored-media',
      clock: () => now,
    );
    try {
      await restored.restoreBackup(backup, confirmed: true);
      expect(restored.loadSession()!.listeningResponse!.lockedAnswer, q.answer);
      expect(restored.loadSession()!.meaningDraft, q.meaningAnswer);
    } finally {
      restored.close();
    }
    final point = repo.createRestorePoint();
    repo.restoreCloudManifest(
      point.manifest,
      confirmed: true,
      pointId: point.id,
    );
    final cloud = repo.loadSession()!;
    expect(cloud.listeningResponse!.lockedAnswer, q.answer);
    expect(cloud.listeningResponse!.contextPlaybackStarted, isTrue);
    expect(cloud.meaningDraft, q.meaningAnswer);
    expect(
      () => repo.submit(cloud, 'changed', meaningAnswer: q.meaningAnswer),
      throwsStateError,
    );
    expect(repo.allEvents().where((e) => e.type == 'answer'), isEmpty);
  });

  test('newer unlocked session cannot undo lock; conflicting offline locks are disputed', () {
    final session = startListening();
    final unlocked = session.toJson();
    final q = session.currentQuestion!.question;
    repo.markListeningPlayed(session);
    repo.lockListeningAnswer(session, q.answer);
    LearningEvent remote(int seq, Map<String, dynamic> state) => LearningEvent(
      eventId: 'staged-remote-$seq',
      deviceId: 'staged-remote',
      deviceSeq: seq,
      generationId: repo.generationId,
      type: 'session_saved',
      utc: now.add(Duration(minutes: seq)),
      learningDay: repo.learningDay,
      payload: {'session': state},
    );
    repo.markListeningContextPlayed(session);
    repo.mergeRemoteEvents([remote(1, unlocked).toJson()], 1);
    expect(
      repo.resumeSession(session.id).listeningResponse!.lockedAnswer,
      q.answer,
    );
    final firstPass = repo.submit(
      repo.resumeSession(session.id),
      q.answer,
      meaningAnswer: q.meaningAnswer,
    );
    expect(firstPass.outcome, AnswerOutcome.independent);
    final original = repo
        .allEvents()
        .singleWhere((e) => e.type == 'answer')
        .encode();
    final conflicting = StudySession.fromJson(unlocked);
    conflicting.listeningResponses[conflicting.listeningResponseKey] =
        ListeningResponse(
          playbackStarted: true,
          lockedAnswer: 'different-offline-answer',
        );
    repo.mergeRemoteEvents([remote(2, conflicting.toJson()).toJson()], 2);
    final merged = repo.resumeSession(session.id);
    expect(merged.listeningResponse!.lockedAnswer, q.answer);
    expect(merged.listeningResponse!.conflict, isTrue);
    expect(
      LearningEngine.effectiveOutcomes(repo.allEvents())[firstPass.eventId],
      AnswerOutcome.disputed,
    );
    expect(
      repo.progress(session.currentQuestion!.senseId).passedKinds,
      isNot(contains(QuizKind.listening)),
    );
    expect(
      repo.allEvents().singleWhere((e) => e.type == 'answer').encode(),
      original,
    );
    expect(
      repo
          .allEvents()
          .singleWhere((e) => e.type == 'answer')
          .payload['raw_answer'],
      q.answer,
    );
  });

  test('old displayed listening draft is retained but cannot create independent evidence', () {
    final source = startListening();
    final q = source.currentQuestion!.question;
    final oldJson =
        {
            ...source.toJson(),
            'draft': q.answer,
            'meaning_draft': q.meaningAnswer,
          }
          ..remove('listening_protocol_version')
          ..remove('listening_responses');
    // Simulate a persisted old-client row, then observe it through the same
    // repository read used by a real reopened screen (including its CAS base).
    repo.db.execute('UPDATE sessions SET json=? WHERE id=?', [
      jsonEncode(oldJson),
      source.id,
    ]);
    final legacy = repo.sessionById(source.id)!;
    expect(legacy.draft, q.answer);
    expect(legacy.listeningResponse!.legacyExposed, isTrue);
    expect(() => repo.lockListeningAnswer(legacy, q.answer), throwsStateError);
    repo.markListeningPlayed(legacy);
    repo.lockListeningAnswer(legacy, q.answer);
    repo.markListeningContextPlayed(legacy);
    expect(legacy.meaningDraft, '');
    expect(
      repo.submit(legacy, q.answer, meaningAnswer: q.meaningAnswer).outcome,
      AnswerOutcome.hinted,
    );
    final oldAnswer = repo
        .allEvents()
        .singleWhere((e) => e.type == 'answer')
        .encode();
    repo.saveSession(legacy, sync: true);
    expect(
      repo.allEvents().singleWhere((e) => e.type == 'answer').encode(),
      oldAnswer,
    );
    expect(legacy.listeningResponse, isNull);
  });

  test('one-word learning needs no filler; named practice remains disclosed and five-word flow stays valid', () async {
    repo.setSetting('group_size', 1, shared: true);
    final ordinary = repo.createSession(mode: 'new')!;
    expect(ordinary.senseIds, hasLength(1));
    expect(ordinary.targetDisclosed, isFalse);
    expect(StudySession.fromJson(ordinary.toJson()).targetDisclosed, isFalse);
    expect(repo.allEvents().where((e) => e.type == 'answer'), isEmpty);
    final single = repo.createSession(senseId: 's0')!;
    expect(single.stage, SessionStage.teaching);
    expect(single.targetDisclosed, isTrue);
    expect(single.targetDisclosureSource, 'selected_sense');
    while (single.stage == SessionStage.teaching) {
      repo.advanceTeaching(single);
    }
    final q = single.currentQuestion!.question;
    if (q.kind == QuizKind.listening) {
      repo.markListeningPlayed(single);
      repo.lockListeningAnswer(single, q.answer);
      repo.markListeningContextPlayed(single);
    }
    expect(
      repo.submit(single, q.answer, meaningAnswer: q.meaningAnswer).outcome,
      AnswerOutcome.hinted,
    );
    final mixed = await AppRepository.init(
      '${temp.path}/mixed',
      '${temp.path}/mixed-media',
      clock: () => now,
    );
    try {
      await mixed.loadContent(
        List.generate(12, stagedWord),
        contentVersion: 'staged-v1',
      );
      mixed.setSetting('group_size', 5, shared: true);
      mixed.setSetting('new_limit', 10, shared: true);
      final group = mixed.createSession(mode: 'new')!;
      expect(group.questions.map((item) => item.wordId).toSet(), hasLength(5));
      expect(group.targetDisclosed, isFalse);
    } finally {
      mixed.close();
    }
  });
}
