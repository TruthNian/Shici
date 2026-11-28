import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord;

void main() {
  late Directory temp;
  late AppRepository repo;
  final now = DateTime.utc(2026, 10, 19, 1);

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-view-revision-');
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'local',
      clock: () => now,
    );
    await repo.loadContent(List.generate(6, makeWord));
  });
  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  Map<String, dynamic> answer(String id) => LearningEvent(
    eventId: id,
    deviceId: 'peer',
    deviceSeq: 1,
    generationId: repo.generationId,
    type: 'answer',
    learningDay: repo.learningDay,
    utc: now,
    payload: {
      'word_id': 'w0',
      'sense_id': 's0',
      'kind': 'recall',
      'outcome': 'incorrect',
    },
  ).toJson();

  test('empty sync and acknowledgments retain views; actual events refresh statistics', () {
    final initial = repo.viewRevision;
    repo.mergeRemoteEvents([], 10);
    repo.acknowledgeEvents([]);
    expect(repo.viewRevision, initial);
    expect(repo.stats().todayAnswers, 0);

    final event = answer('peer-answer');
    repo.mergeRemoteEvents([event], 11);
    expect(repo.viewRevision, greaterThan(initial));
    expect(repo.stats().todayAnswers, 1);
    expect(repo.progress('s0').weak, isTrue);
    final inserted = repo.viewRevision;
    repo.mergeRemoteEvents([event], 12);
    expect(repo.viewRevision, inserted);
    expect(repo.stats().todayAnswers, 1);
    repo.mergeRemoteEvents(
      [],
      13,
      workspace: {'active_generation': 'another-generation', 'revision': 2},
    );
    expect(repo.viewRevision, greaterThan(inserted));
    expect(repo.pendingRemoteGeneration, 'another-generation');
  });

  test('failed event transaction discards cached uncommitted evidence', () {
    final initialEvents = repo.allEvents().length;
    expect(repo.stats().todayAnswers, 0);
    final event = answer('rolled-back-answer');
    expect(
      () => repo.mergeRemoteEvents([
        event,
        {
          ...event,
          'payload': {...event['payload'] as Map, 'outcome': 'independent'},
        },
      ], 20),
      throwsStateError,
    );
    expect(repo.allEvents().length, initialEvents);
    expect(repo.stats().todayAnswers, 0);
    expect(repo.progress('s0').weak, isFalse);
    repo.mergeRemoteEvents([event], 21);
    expect(repo.stats().todayAnswers, 1);
    expect(repo.progress('s0').weak, isTrue);
  });
}
