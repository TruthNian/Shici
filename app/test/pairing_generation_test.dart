import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('fresh claim persists a study guard, joins only after full history, keeps the current dictionary and old input locks', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-pair-generation-',
    );
    var now = DateTime.utc(2026, 10, 19, 13);
    final source = await AppRepository.init(
      '${temp.path}/source',
      '${temp.path}/source-media',
      deviceId: 'fixture-source',
      clock: () => now,
    );
    var fresh = await AppRepository.init(
      '${temp.path}/fresh',
      '${temp.path}/fresh-media',
      deviceId: 'fixture-fresh',
      clock: () => now,
    );
    try {
      await source.loadContent(
        List.generate(6, makeWord),
        contentVersion: 'old-reset-dictionary',
      );
      await installFixtureMedia(source);
      source.mergeRemoteEvents([
        LearningEvent(
          eventId: 'fixture-old-answer',
          deviceId: 'fixture-old-device',
          deviceSeq: 1,
          generationId: 'initial',
          type: 'answer',
          learningDay: source.learningDay,
          utc: now.subtract(const Duration(days: 1)),
          payload: {
            'word_id': 'w0',
            'sense_id': 's0',
            'kind': 'recall',
            'question_id': 'q-0-recall-0',
            'outcome': 'independent',
            'feedback_revealed': false,
          },
        ).toJson(),
      ], 1);
      source.resetLearning(confirmed: true);
      source.generationPublished({
        'generation_id': source.generationId,
        'revision': 3,
      }, expectedGenerationId: source.generationId);
      final group = source.createBlindTestSession(size: 3)!;
      final listening = group.questions.firstWhere(
        (q) => q.question.kind == QuizKind.listening,
      );
      group.questions
        ..remove(listening)
        ..insert(0, listening);
      source.saveSession(group, sync: true);
      source.markListeningPlayed(group);
      source.lockListeningAnswer(group, listening.question.answer);
      final workspace = {
        'generation_id': source.generationId,
        'revision': 3,
        'config': source.sharedSettings,
      };
      await fresh.loadContent(
        List.generate(6, makeWord),
        contentVersion: 'new-v36-dictionary',
      );
      await installFixtureMedia(fresh);
      fresh.ensureTodayPlan(newLimit: 6);
      fresh.registerLookup('w5');
      expect(fresh.canJoinRemoteGeneration, isTrue);
      fresh.preparePairingWorkspace(workspace);
      expect(fresh.pendingPairingGeneration, source.generationId);
      final before = fresh.allEvents().length;
      expect(() => fresh.createSession(), throwsStateError);
      expect(() => fresh.createBlindTestSession(), throwsStateError);
      expect(() => fresh.prioritizeSense('s0'), throwsStateError);
      expect(() => fresh.saveSession(group, sync: true), throwsStateError);
      expect(fresh.allEvents().length, before);
      expect(() => fresh.finishPairingWorkspace(workspace), throwsStateError);
      expect(fresh.pendingPairingGeneration, source.generationId);
      fresh.close();
      fresh = await AppRepository.init(
        '${temp.path}/fresh',
        '${temp.path}/fresh-media',
        clock: () => now,
      );
      expect(fresh.pendingPairingGeneration, source.generationId);
      expect(
        () => fresh.submit(group, listening.question.answer),
        throwsStateError,
      );
      fresh.mergeRemoteEvents(
        source.allEvents().map((e) => e.toJson()).toList(),
        500,
        workspace: workspace,
      );
      now = now.add(const Duration(days: 1));
      final beforeFinishRevision = fresh.viewRevision;
      fresh.finishPairingWorkspace(workspace);
      expect(fresh.generationId, source.generationId);
      expect(fresh.pendingPairingGeneration, isNull);
      expect(fresh.pendingRemoteGeneration, isNull);
      expect(fresh.viewRevision, greaterThan(beforeFinishRevision));
      expect(fresh.stats().todayTasks, greaterThan(0));
      expect(fresh.contentVersion, 'new-v36-dictionary');
      expect(
        fresh
            .progress('s0')
            .answers
            .where((e) => e.eventId == 'fixture-old-answer'),
        isEmpty,
      );
      expect(
        fresh.archivedEvents().any((e) => e.eventId == 'fixture-old-answer'),
        isTrue,
      );
      expect(
        fresh.loadSession()!.listeningResponse!.lockedAnswer,
        listening.question.answer,
      );
      expect(fresh.loadSession()!.listeningResponse!.playbackStarted, isTrue);
      expect(
        fresh.allEvents().where(
          (e) => e.deviceId == 'fixture-fresh' && e.type == 'archive_migrated',
        ),
        hasLength(1),
      );
      expect(fresh.generationNeedsPublish, isFalse);
    } finally {
      source.close();
      fresh.close();
      await temp.delete(recursive: true);
    }
  });

  test('a fresh same-name initial claim blocks learning until its first history download finishes', () async {
    final temp = await Directory.systemTemp.createTemp('shici-initial-pair-');
    final now = DateTime.utc(2026, 10, 19, 13);
    final source = await AppRepository.init(
      '${temp.path}/source',
      '${temp.path}/source-media',
      deviceId: 'fixture-source',
      clock: () => now,
    );
    var fresh = await AppRepository.init(
      '${temp.path}/fresh',
      '${temp.path}/fresh-media',
      deviceId: 'fixture-fresh',
      clock: () => now,
    );
    try {
      await source.loadContent(List.generate(6, makeWord));
      await installFixtureMedia(source);
      final group = source.createBlindTestSession(size: 3)!;
      await fresh.loadContent(List.generate(6, makeWord));
      await installFixtureMedia(fresh);
      final workspace = {
        'generation_id': 'initial',
        'revision': 0,
        'config': source.sharedSettings,
      };
      expect(fresh.generationId, 'initial');
      fresh.preparePairingWorkspace(workspace);
      expect(fresh.pendingPairingGeneration, 'initial');
      expect(fresh.pendingRemoteGeneration, isNull);
      expect(() => fresh.createSession(), throwsStateError);
      expect(() => fresh.createBlindTestSession(), throwsStateError);
      expect(() => fresh.saveSession(group, sync: true), throwsStateError);
      fresh.close();
      fresh = await AppRepository.init(
        '${temp.path}/fresh',
        '${temp.path}/fresh-media',
        clock: () => now,
      );
      expect(fresh.pendingPairingGeneration, 'initial');
      fresh.mergeRemoteEvents(
        source.allEvents().map((event) => event.toJson()).toList(),
        100,
        workspace: workspace,
      );
      final beforeFinishRevision = fresh.viewRevision;
      fresh.finishPairingWorkspace(workspace);
      expect(fresh.pendingPairingGeneration, isNull);
      expect(fresh.pendingRemoteGeneration, isNull);
      expect(fresh.generationId, 'initial');
      expect(fresh.viewRevision, greaterThan(beforeFinishRevision));
      expect(fresh.loadSession()!.id, group.id);
      expect(fresh.stats().todayTasks, greaterThan(0));
      expect(() => fresh.resumeSession(group.id), returnsNormally);
    } finally {
      source.close();
      fresh.close();
      await temp.delete(recursive: true);
    }
  });

  test('confirmed joining treats a fully retired old group like the existing unfinished-group view', () async {
    final temp = await Directory.systemTemp.createTemp('shici-retired-pair-');
    final now = DateTime.utc(2026, 10, 19, 13);
    final source = await AppRepository.init(
      '${temp.path}/source',
      '${temp.path}/source-media',
      deviceId: 'fixture-source',
      clock: () => now,
    );
    final local = await AppRepository.init(
      '${temp.path}/local',
      '${temp.path}/local-media',
      deviceId: 'fixture-local',
      clock: () => now,
    );
    try {
      await source.loadContent(List.generate(6, makeWord));
      source.resetLearning(confirmed: true);
      source.generationPublished({
        'generation_id': source.generationId,
        'revision': 3,
      }, expectedGenerationId: source.generationId);
      await local.loadContent(List.generate(6, makeWord));
      await installFixtureMedia(local);
      final group = local.createBlindTestSession(size: 3)!;
      final originalGroupEvents = local
          .allEvents()
          .where((event) => event.type == 'session_saved')
          .map((event) => event.encode())
          .toList();
      expect(local.unfinishedSessions(), isNotEmpty);
      final remaining = List.generate(6, makeWord)
          .where((word) => !group.senseIds.contains(word.senses.single.id))
          .toList();
      await local.loadContent(
        remaining,
        contentVersion: 'fixture-retired-targets',
      );
      expect(local.unfinishedSessions(), isEmpty);
      local.mergeRemoteEvents(
        source.allEvents().map((event) => event.toJson()).toList(),
        100,
      );
      local.joinRemoteGeneration(
        source.generationId,
        confirmedLocalMigration: true,
        workspaceConfig: source.sharedSettings,
      );
      expect(local.generationId, source.generationId);
      expect(local.contentVersion, 'fixture-retired-targets');
      expect(
        local
            .allEvents()
            .where(
              (event) =>
                  event.type == 'session_saved' &&
                  event.deviceId == 'fixture-local',
            )
            .map((event) => event.encode())
            .toList(),
        originalGroupEvents,
      );
      expect(local.unfinishedSessions(), isEmpty);
    } finally {
      source.close();
      local.close();
      await temp.delete(recursive: true);
    }
  });

  test('a device with its own study cannot silently join or get an automatic claim marker', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-nonpristine-pair-',
    );
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'fixture-has-learning',
    );
    try {
      await repo.loadContent(List.generate(6, makeWord));
      repo.createBlindTestSession();
      expect(repo.canJoinRemoteGeneration, isFalse);
      final generation = repo.generationId;
      final before = repo.allEvents().map((e) => e.encode()).toList();
      final workspace = {
        'generation_id': 'fixture-other-active-generation',
        'revision': 3,
        'config': repo.sharedSettings,
      };
      repo.db.execute('INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)', [
        'pairing_join_generation',
        'stale-illegal-join-marker',
      ]);
      final beforePrepareRevision = repo.viewRevision;
      repo.preparePairingWorkspace(workspace);
      expect(repo.pendingPairingGeneration, isNull);
      expect(repo.viewRevision, greaterThan(beforePrepareRevision));
      expect(repo.pendingRemoteGeneration, 'fixture-other-active-generation');
      expect(
        () => repo.joinRemoteGeneration('fixture-other-active-generation'),
        throwsStateError,
      );
      expect(
        () => repo.joinRemoteGeneration(
          'fixture-other-active-generation',
          confirmedLocalMigration: true,
        ),
        throwsStateError,
      );
      repo.finishPairingWorkspace(workspace);
      expect(repo.generationId, generation);
      expect(repo.allEvents().map((e) => e.encode()).toList(), before);
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });
}
