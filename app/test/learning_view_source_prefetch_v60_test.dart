import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/content_index.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord;

void main() {
  late Directory temp;
  late AppRepository repo;
  final now = DateTime.utc(2026, 11, 20, 12);

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-projection-sources-');
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'projection-device',
      clock: () => now,
    );
    final words = List.generate(4, makeWord);
    await repo.loadContent(words, contentVersion: 'current');
    for (final version in ['legacy-a', 'indexed-with-holes-b']) {
      repo.db.execute('INSERT INTO content_versions VALUES(?,?,?)', [
        version,
        jsonEncode(words.take(3).map((word) => word.toJson()).toList()),
        '2026-10-01T00:00:00.000Z',
      ]);
    }
    ContentIndex.store(
      repo.db,
      'indexed-with-holes-b',
      '{}',
      words.take(3).toList(),
    );
    // A valid edition index is not proof that it covers each requested sense.
    repo.db.execute(
      "DELETE FROM content_index_senses WHERE version='indexed-with-holes-b' AND sense_id IN ('s0','s1')",
    );
  });
  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  List<LearningEvent> answers() => [
    for (var i = 0; i < 36; i++)
      LearningEvent(
        eventId: 'answer-$i',
        deviceId: 'retained-peer',
        deviceSeq: i + 1,
        generationId: repo.generationId,
        type: 'answer',
        utc: now.subtract(Duration(seconds: 100 - i)),
        learningDay: repo.learningDay,
        payload: {
          'content_version': i.isEven ? 'legacy-a' : 'indexed-with-holes-b',
          'sense_id': 's${[0, 1, 3][i % 3]}',
          'word_id': 'w${[0, 1, 3][i % 3]}',
          'question_id': 'q-${[0, 1, 3][i % 3]}-recall-0',
          'kind': 'recall',
          'raw_answer': 'word${[0, 1, 3][i % 3]}',
          'outcome': 'independent',
          'correctness': 'correct',
          'scoring_version': 6,
        },
      ),
  ];

  test('worker batches historical sources and checks each cross-edition answer once', () async {
    final original = answers();
    LearningEvent revision(
      int sequence,
      Object? version,
      List<LearningEvent> affected,
    ) => LearningEvent(
      eventId: 'revision-$sequence',
      deviceId: 'revision-peer',
      deviceSeq: sequence,
      generationId: repo.generationId,
      type: 'content_revision',
      utc: now,
      learningDay: repo.learningDay,
      payload: {
        'content_version': ?version,
        'affected_event_ids': affected.map((answer) => answer.eventId).toList(),
      },
    );
    final revisions = [
      revision(1, 'assessment-a', original),
      revision(2, 'legacy-a', [original[0]]),
      revision(3, 'assessment-b', original),
      revision(4, 123, [original[3]]),
      revision(5, null, [original[6]]),
    ];
    repo.mergeRemoteEvents(
      [...original, ...revisions].map((event) => event.toJson()).toList(),
      1,
    );
    final timings = <String, int>{};
    expect(
      await repo.prepareLearningView(
        onPreparationTiming: (phase, elapsed) {
          timings[phase] = (timings[phase] ?? 0) + elapsed.inMilliseconds;
        },
      ),
      isTrue,
    );
    expect(timings['review_batch_legacy_sql_calls_count'], 2);
    expect(timings['review_batch_indexed_sql_calls_count'], 2);
    expect(timings['review_legacy_word_sql_calls_count'] ?? 0, 0);
    expect(
      timings['review_import_source_absent_calls_count'],
      12,
      reason: 'Both cross-edition revisions share each absent answer check.',
    );
    expect(timings['review_word_input_calls_count'], 24);
    expect(repo.progress('s0').disputedIds, {
      for (final i in [0, 3, 6]) original[i].eventId,
    }, reason: 'Same-edition and unscoped retractions always apply.');
    expect(
      repo.progress('s3').disputedIds,
      original
          .where((event) => event.payload['sense_id'] == 's3')
          .map((event) => event.eventId)
          .toSet(),
    );
    final cached = <String>[];
    expect(
      await repo.prepareLearningView(
        onPreparationTiming: (phase, _) => cached.add(phase),
      ),
      isTrue,
    );
    expect(
      cached,
      isEmpty,
      reason: 'An already prepared outcome prefix does not repeat any source prefetch.',
    );

    final before = repo.db
        .select('SELECT count(*) AS n,max(rowid) AS last FROM events')
        .single;
    final report = await AppRepository.profileLearningViewReadOnly(
      databasePath: '${repo.dataDir}/shici.sqlite',
      contentDir: repo.contentDir,
      asOf: now,
    );
    expect(report['read_only'], isTrue);
    expect((report['lookup_calls'] as Map)['review_batch_legacy_sql'], 2);
    expect(
      repo.db
          .select('SELECT count(*) AS n,max(rowid) AS last FROM events')
          .single,
      before,
    );
    for (final event in [...original, ...revisions]) {
      expect(
        repo.db.select('SELECT json FROM events WHERE event_id=?', [
          event.eventId,
        ]).single['json'],
        event.encode(),
      );
    }
  });

  test('missing audio is cached only for one review and repaired files are read next time', () async {
    WordEntry audioWord(String prefix) {
      final json = makeWord(0).toJson();
      json['audio_us'] = json['audio_uk'] = 'versions/$prefix/clip.mp3';
      final sense = jsonMap((json['senses'] as List).single);
      sense['questions'] = [
        for (final question in sense['questions'] as List)
          {...jsonMap(question), 'audio': 'versions/$prefix/clip.mp3'},
      ];
      json['senses'] = [sense];
      return WordEntry.fromJson(json);
    }

    await repo.loadContent([
      audioWord('audio-current'),
    ], contentVersion: 'audio-current');
    repo.db.execute('INSERT INTO content_versions VALUES(?,?,?)', [
      'audio-old',
      jsonEncode([audioWord('audio-old').toJson()]),
      '2026-10-01T00:00:00.000Z',
    ]);
    final repairedBytes = [1, 2, 3];
    LearningEvent answer(int i, [Map<String, dynamic> overrides = const {}]) =>
        LearningEvent(
          eventId: 'audio-answer-$i',
          deviceId: 'audio-peer',
          deviceSeq: i + 1,
          generationId: repo.generationId,
          type: 'answer',
          utc: now.subtract(Duration(seconds: 100 - i)),
          learningDay: repo.learningDay,
          payload: {
            'content_version': 'audio-old',
            'sense_id': 's0',
            'word_id': 'w0',
            'question_id': 'q-0-listening-0',
            'kind': 'listening',
            'raw_answer': 'word0',
            'outcome': 'independent',
            'correctness': 'correct',
            'scoring_version': 6,
            ...overrides,
          },
        );
    Map<String, dynamic> incorrectResponse(List<int> playedBytes) => {
      'raw_answer': 'wrong',
      'outcome': 'incorrect',
      'correctness': 'incorrect',
      'listening_response': {
        'word_audio_path': 'versions/audio-old/clip.mp3',
        'word_audio_accent': 'us',
        'word_audio_sha256': sha256.convert(playedBytes).toString(),
      },
    };
    final original = [
      for (var i = 0; i < 12; i++) answer(i),
      answer(12, incorrectResponse(repairedBytes)),
      answer(13, incorrectResponse([4, 5, 6])),
      answer(14, {
        'grading_content_version': 'missing-edition',
        'question_version': 1,
      }),
    ];
    LearningEvent revision(int i) => LearningEvent(
      eventId: 'audio-revision-$i',
      deviceId: 'audio-revision-peer',
      deviceSeq: i,
      generationId: repo.generationId,
      type: 'content_revision',
      utc: now,
      learningDay: repo.learningDay,
      payload: {
        'content_version': 'assessment-$i',
        'affected_event_ids': original.map((event) => event.eventId).toList(),
      },
    );
    repo.mergeRemoteEvents(
      [...original, revision(1)].map((event) => event.toJson()).toList(),
      1,
    );
    expect(
      repo.progress('s0').disputedIds,
      original.map((event) => event.eventId).toSet(),
    );
    final report = await AppRepository.profileLearningViewReadOnly(
      databasePath: '${repo.dataDir}/shici.sqlite',
      contentDir: repo.contentDir,
      asOf: now,
    );
    final calls = report['lookup_calls'] as Map;
    expect(calls['review_audio_missing_file'], 2);
    expect(calls['review_audio_missing_cache'] as int, greaterThan(2));
    for (final version in ['audio-old', 'audio-current']) {
      final clip = File('${repo.contentDir}/versions/$version/clip.mp3');
      await clip.parent.create(recursive: true);
      await clip.writeAsBytes(repairedBytes);
    }
    repo.mergeRemoteEvents([revision(2).toJson()], 2);
    expect(
      repo.progress('s0').disputedIds,
      {original[13].eventId, original[14].eventId},
      reason: 'A later review reads repaired audio and retains distinct response inputs.',
    );
    expect(
      repo.progress('s0').effectiveOutcomes[original[12].eventId],
      AnswerOutcome.incorrect,
    );
    for (final event in original) {
      expect(repo.answerById(event.eventId)!.encode(), event.encode());
    }
  });

  test('ordinary projection does not prefetch historical editions without cross-edition revisions', () async {
    repo.mergeRemoteEvents(
      answers().map((event) => event.toJson()).toList(),
      1,
    );
    final timings = <String, int>{};
    expect(
      await repo.prepareLearningView(
        onPreparationTiming: (phase, elapsed) =>
            timings[phase] = elapsed.inMilliseconds,
      ),
      isTrue,
    );
    expect(timings['review_batch_legacy_sql_calls_count'] ?? 0, 0);
    expect(timings['review_legacy_word_sql_calls_count'] ?? 0, 0);
  });
}
