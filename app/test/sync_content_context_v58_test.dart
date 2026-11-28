import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

WordEntry _word(String version, {String? prompt}) {
  final word = makeWord(0).toJson();
  word['audio_us'] = 'versions/$version/us.mp3';
  word['audio_uk'] = 'versions/$version/uk.mp3';
  if (prompt != null) {
    final sense = jsonMap((word['senses'] as List).single);
    sense['questions'] = [
      for (final value in sense['questions'] as List)
        {...jsonMap(value), 'prompt': prompt},
    ];
    word['senses'] = [sense];
  }
  return WordEntry.fromJson(word);
}

void main() {
  late Directory root;
  final repositories = <AppRepository>[];
  final now = DateTime.utc(2026, 11, 20, 8);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('shici-sync-content-v58-');
  });
  tearDown(() async {
    for (final repo in repositories) {
      repo.close();
    }
    repositories.clear();
    await root.delete(recursive: true);
  });

  Future<AppRepository> open(
    String id,
    String version, {
    String? prompt,
  }) async {
    final repo = await AppRepository.init(
      '${root.path}/$id/db',
      '${root.path}/$id/content',
      deviceId: id,
      clock: () => now,
    );
    repositories.add(repo);
    await repo.loadContent([
      _word(version, prompt: prompt),
    ], contentVersion: version);
    await installFixtureMedia(repo);
    if (version == 'v2') {
      await File('${repo.contentDir}/${repo.words.single.audioUs}')
          .writeAsBytes([2]);
    }
    return repo;
  }

  List<LearningEvent> answers(AppRepository repo, String version) => [
    for (final kind in QuizKind.values)
      LearningEvent(
        eventId: '$version-${kind.name}',
        deviceId: 'answer-device',
        deviceSeq: kind.index + 1,
        generationId: repo.generationId,
        type: 'answer',
        utc: now.subtract(Duration(minutes: 10 - kind.index)),
        learningDay: repo.learningDay,
        payload: {
          'word_id': 'w0',
          'sense_id': 's0',
          'kind': kind.name,
          'question_id': 'q-0-${kind.name}-0',
          'content_version': version,
          'raw_answer': kind == QuizKind.meaning ? '词义0' : 'word0',
          'outcome': 'independent',
          'correctness': 'correct',
          'scoring_version': 6,
          'hinted': false,
          'target_disclosed': false,
          if (kind == QuizKind.listening)
            'listening_response': {
              'word_audio_path': 'versions/$version/us.mp3',
              'word_audio_sha256': sha256.convert([
                version == 'v2' ? 2 : 1,
              ]).toString(),
              'word_audio_accent': 'us',
              'playback_started': true,
              'locked_answer': 'word0',
            },
        },
      ),
  ];

  LearningEvent revision(
    AppRepository repo,
    String id,
    Iterable<String> affected, {
    String? version,
  }) => LearningEvent(
    eventId: id,
    deviceId: 'old-revision-device',
    deviceSeq: 1,
    generationId: repo.generationId,
    type: 'content_revision',
    utc: now.subtract(const Duration(minutes: 1)),
    learningDay: repo.learningDay,
    payload: {
      'affected_event_ids': affected.toList(),
      'content_version': ?version,
    },
  );

  test('new audio answers survive an old peer round trip and old erroneous revisions heal', () async {
    final newer = await open('newer', 'v2');
    final older = await open('older', 'v1');
    final original = answers(newer, 'v2');
    final page = original.map((event) => event.toJson()).toList();
    newer.ensureTodayPlan();
    older.ensureTodayPlan();
    newer.mergeRemoteEvents(page, 1);
    expect(newer.progress('s0').initiallyComplete, isTrue);
    older.mergeRemoteEvents(page, 1);
    expect(
      older.allEvents().where((event) => event.type == 'content_revision'),
      isEmpty,
      reason: 'Unknown source content and different audio bytes alone do not prove a changed answer.',
    );

    // Older releases already emitted this revision. Recompute its applicability
    // without rewriting it or manufacturing a global evidence correction.
    final oldError = revision(older, 'old-audio-revision', [
      'v2-listening',
    ], version: 'v1');
    older.mergeRemoteEvents([oldError.toJson()], 2);
    newer.mergeRemoteEvents([
      ...older.allEvents().map((event) => event.toJson()),
    ], 3);
    expect(newer.progress('s0').initiallyComplete, isTrue);
    expect(newer.todayTasks().single.completed, isTrue);
    expect(newer.stats().reviewSenses, isEmpty);
    await newer.prepareLearningView();
    expect(newer.progress('s0').initiallyComplete, isTrue);

    await older.loadContent([_word('v2')], contentVersion: 'v2');
    await installFixtureMedia(older);
    await File('${older.contentDir}/${older.words.single.audioUs}')
        .writeAsBytes([2]);
    expect(older.progress('s0').initiallyComplete, isTrue);
    expect(older.todayTasks().single.completed, isTrue);
    expect(older.stats().reviewSenses, isEmpty);
    for (final repo in [newer, older]) {
      for (final event in original) {
        expect(repo.answerById(event.eventId)!.encode(), event.encode());
      }
      expect(
        repo
            .allEvents()
            .singleWhere((event) => event.eventId == oldError.eventId)
            .encode(),
        oldError.encode(),
      );
    }
  });

  test('actual forward input changes still require review and explicit disputes remain effective', () async {
    final repo = await open('forward', 'v1');
    final original = answers(repo, 'v1');
    repo.ensureTodayPlan();
    repo.mergeRemoteEvents(original.map((event) => event.toJson()).toList(), 1);
    expect(repo.progress('s0').initiallyComplete, isTrue);
    await repo.loadContent([
      _word('v2', prompt: 'A materially different context'),
    ], contentVersion: 'v2');
    expect(repo.progress('s0').initiallyComplete, isFalse);
    expect(
      repo.progress('s0').disputedIds,
      containsAll(original.map((event) => event.eventId)),
    );
    expect(repo.todayTasks().single.completed, isFalse);
    expect(repo.stats().reviewSenses, isNotEmpty);
    await repo.prepareLearningView();
    expect(repo.progress('s0').initiallyComplete, isFalse);

    final explicit = await open('explicit', 'v2');
    final current = answers(explicit, 'v2');
    explicit.mergeRemoteEvents([
      ...current.map((event) => event.toJson()),
      revision(explicit, 'unscoped-legacy-revision', ['v2-recall']).toJson(),
      LearningEvent(
        eventId: 'explicit-dispute',
        deviceId: 'disputing-device',
        deviceSeq: 1,
        generationId: explicit.generationId,
        type: 'dispute',
        utc: now,
        learningDay: explicit.learningDay,
        payload: {
          'event_ids': ['v2-meaning'],
        },
      ).toJson(),
    ], 2);
    expect(
      explicit.progress('s0').disputedIds,
      containsAll(['v2-recall', 'v2-meaning']),
    );
  });

  test('a newer question absent on an older peer is not revoked from different audio alone', () async {
    final older = await open('old-question-peer', 'v1');
    final modern = answers(older, 'v2').last;
    final answer = LearningEvent.fromJson({
      ...modern.toJson(),
      'payload': {
        ...modern.payload,
        'question_id': 'new-v2-listening-question',
      },
    });
    older.mergeRemoteEvents([answer.toJson()], 1);
    expect(
      older.allEvents().where((event) => event.type == 'content_revision'),
      isEmpty,
    );
    expect(older.progress('s0').passedKinds, contains(QuizKind.listening));
    expect(older.answerById(answer.eventId)!.encode(), answer.encode());
  });

  test('a same-edition retraction survives an earlier compatible cross-edition amendment', () async {
    final repo = await open('same-edition-retraction', 'v2');
    final original = answers(repo, 'v2');
    repo.ensureTodayPlan();
    final otherEdition = revision(
      repo,
      'a-other-edition-assessment',
      original.map((event) => event.eventId),
      version: 'v1',
    );
    final explicit = LearningEvent.fromJson({
      ...revision(repo, 'z-explicit-same-edition', [
        'v2-recall',
      ], version: 'v2').toJson(),
      'device_seq': 2,
    });
    repo.mergeRemoteEvents([
      ...original.map((event) => event.toJson()),
      otherEdition.toJson(),
      explicit.toJson(),
    ], 1);
    void check() {
      final progress = repo.progress('s0');
      expect(progress.initiallyComplete, isFalse);
      expect(progress.disputedIds, {'v2-recall'});
      expect(progress.passedKinds, {QuizKind.meaning, QuizKind.listening});
      expect(repo.todayTasks().single.completed, isFalse);
      expect(repo.stats().reviewSenses, isNotEmpty);
    }

    check();
    await repo.prepareLearningView();
    check();
    for (final event in [...original, otherEdition, explicit]) {
      expect(
        repo
            .allEvents()
            .singleWhere((stored) => stored.eventId == event.eventId)
            .encode(),
        event.encode(),
      );
    }
  });
}
