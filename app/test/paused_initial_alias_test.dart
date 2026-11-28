import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, prepareListeningFixture;

void main() {
  late Directory temp;
  late AppRepository repo;
  final now = DateTime.utc(2026, 11, 5, 8);

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-paused-alias-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'local',
      clock: () => now,
    );
    await repo.loadContent(List.generate(3, makeWord), contentVersion: 'old');
    repo.setSetting('new_limit', 1, shared: true);
    repo.setSetting('review_limit', 0, shared: true);
  });

  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  Future<void> renameSense() async {
    final original = makeWord(0).toJson();
    original['senses'] = [
      {...jsonMap((original['senses'] as List).single), 'id': 'renamed-s0'},
    ];
    await repo.loadContent(
      [WordEntry.fromJson(original), makeWord(1), makeWord(2)],
      contentVersion: 'renamed',
      senseMigrations: {
        's0': ['renamed-s0'],
      },
    );
    expect(await repo.prepareLearningView(), isTrue);
  }

  test('a paused equivalent old identity holds the current task instead of creating a duplicate group', () async {
    final original = repo.createSession(mode: 'new')!;
    expect(original.senseIds, ['s0']);
    await renameSense();

    expect(repo.todayTasks().single.senseId, 'renamed-s0');
    expect(repo.unfinishedSessions().single.senseIds, ['s0']);
    final entry = repo.studyEntryState(mode: 'new');
    expect(entry.inProgress, 1);
    expect(entry.canStart, isFalse);
    expect(repo.createSession(mode: 'new'), isNull);
    expect(repo.unfinishedSessions(), hasLength(1));
  });

  test(
    'resuming an equivalent old identity reuses the completed introduction',
    () async {
      final original = repo.createSession(mode: 'new')!;
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'peer-introduction-completed',
          deviceId: 'peer',
          deviceSeq: 1,
          generationId: repo.generationId,
          type: 'session_saved',
          learningDay: repo.learningDay,
          utc: now.subtract(const Duration(minutes: 10)),
          payload: {
            'session': StudySession(
              id: 'completed-peer-introduction',
              generationId: repo.generationId,
              learningDay: repo.learningDay,
              contentVersion: 'old',
              senseIds: ['s0'],
              lessonSenseIds: ['s0'],
              lessonIndex: 1,
              questions: [],
              stage: SessionStage.result,
            ).toJson(),
          },
        ).toJson(),
      ], 1);
      await renameSense();

      final restored = repo.resumeSession(original.id);
      expect(restored.stage, SessionStage.quiz);
      expect(restored.lessonIndex, 1);
      expect(restored.senseIds, ['s0']);
      expect(restored.attempts, isEmpty);
      expect(repo.progress('renamed-s0').answers, isEmpty);
    },
  );

  test('answers in a frozen old identity retain current progress and canonical task proofs', () async {
    final original = repo.createSession(mode: 'new')!;
    repo.advanceTeaching(original);
    await renameSense();
    await installFixtureMedia(repo);
    final group = repo.resumeSession(original.id);
    var answered = 0;
    while (group.stage != SessionStage.result) {
      expect(group.stage, SessionStage.quiz);
      expect(repo.learningViewIsCurrent, isTrue);
      final question = group.currentQuestion!.question;
      prepareListeningFixture(repo, group, question.answer);
      final result = repo.submit(
        group,
        question.answer,
        meaningAnswer: question.meaningAnswer,
      );
      expect(result.outcome, AnswerOutcome.independent);
      expect(repo.learningViewIsCurrent, isTrue);
      expect(repo.progressMap.containsKey('s0'), isFalse);
      expect(repo.progress('renamed-s0').passedKinds, contains(question.kind));
      repo.advanceFeedback(group);
      expect(repo.learningViewIsCurrent, isTrue);
      expect(++answered, lessThanOrEqualTo(3));
    }
    expect(answered, 3);
    expect(repo.todayTasks().single.completed, isTrue);
    expect(repo.createSession(mode: 'new'), isNull);
    expect(
      repo.progress('renamed-s0').answers.map((e) => e.payload['sense_id']),
      everyElement('s0'),
    );
  });
}
