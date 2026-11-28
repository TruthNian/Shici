import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show installFixtureMedia, makeWord;

const benchmarkHistory = int.fromEnvironment('SHICI_SYNC_BENCHMARK_HISTORY');
const baseline = bool.fromEnvironment('SHICI_SYNC_BENCHMARK_BASELINE');
final start = DateTime.utc(2026, 11, 27, 7);
final now = start.add(const Duration(hours: 5));
const version = 'sync-latency-v1';

LearningEvent event(
  int sequence,
  String type,
  Map<String, dynamic> payload, {
  DateTime? time,
  String device = 'peer',
}) => LearningEvent(
  eventId: '$device-$sequence',
  deviceId: device,
  deviceSeq: sequence,
  generationId: 'initial',
  type: type,
  utc: time ?? start.add(Duration(milliseconds: sequence)),
  learningDay: '2026-11-27',
  payload: payload,
);

LearningEvent answer(int sequence, {DateTime? time, String device = 'peer'}) =>
    event(
      sequence,
      'answer',
      {
        'session_id': 'group-$device',
        'word_id': 'w0',
        'sense_id': 's0',
        'question_id': 'q-0-meaning-0',
        'question_position': 0,
        'kind': 'meaning',
        'raw_answer': '词义0',
        'content_version': version,
        'outcome': 'independent',
        'correctness': 'correct',
        'scoring_version': 6,
        'hinted': false,
        'target_disclosed': false,
      },
      time: time,
      device: device,
    );

void main() {
  late Directory root;
  late AppRepository repo;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('shici-sync-latency-');
    repo = await AppRepository.init(
      '${root.path}/data',
      '${root.path}/content',
      deviceId: 'receiver',
      clock: () => now,
    );
    await repo.loadContent(List.generate(6, makeWord), contentVersion: version);
    await installFixtureMedia(repo);
  });

  tearDown(() async {
    repo.close();
    await root.delete(recursive: true);
  });

  Future<void> checkAgainstReplay() async {
    Future<Map<String, Object>> probe(bool cached) =>
        AppRepository.profileLearningViewReadOnly(
          databasePath: '${repo.dataDir}/shici.sqlite',
          contentDir: repo.contentDir,
          asOf: now,
          reusePersistedProjection: cached,
        );
    final cached = await probe(true);
    final replayed = await probe(false);
    expect(
      (cached['timings_us'] as Map).containsKey('projection_index_hit'),
      isTrue,
    );
    expect(cached['result_sha256'], replayed['result_sha256']);
  }

  test(
    'one incoming answer updates the warm view and matches a full replay',
    () async {
      repo.mergeRemoteEvents([answer(1).toJson()], 1);
      for (var i = 2; i <= benchmarkHistory; i += 500) {
        final end = (i + 500).clamp(0, benchmarkHistory + 1);
        final history = [
          for (var j = i; j < end; j++)
            event(j, 'lookup_revealed', {
              'word_id': 'w${j % 6}',
            }, device: j.isEven ? 'peer' : 'third').toJson(),
        ];
        repo.mergeRemoteEvents(history, end - 1);
      }
      expect(await repo.prepareLearningView(), isTrue);

      final measurements = <Map<String, int>>[];
      for (var i = 0; i < (benchmarkHistory == 0 ? 1 : 12); i++) {
        final sequence = benchmarkHistory + i * 2 + 2;
        final hint = event(sequence, 'hint_revealed', {
          'session_id': 'group-peer',
          'word_id': 'w0',
          'sense_id': 's0',
          'question_id': 'q-0-meaning-0',
          'question_position': 0,
        });
        final incoming = answer(sequence + 1);
        final watch = Stopwatch()..start();
        repo.mergeRemoteEvents([
          hint.toJson(),
          incoming.toJson(),
        ], sequence + 1);
        final merged = watch.elapsedMicroseconds;
        if (!baseline) expect(repo.learningViewIsCurrent, isTrue);
        expect(await repo.prepareLearningView(), isTrue);
        expect(
          repo.progress('s0').effectiveOutcomes[incoming.eventId],
          AnswerOutcome.hinted,
        );
        measurements.add({
          'merge_us': merged,
          'visible_us': watch.elapsedMicroseconds,
        });
      }
      if (benchmarkHistory != 0) {
        // This stopwatch starts when the download page has reached the client.
        // Setup and verification replays are excluded.
        stdout.writeln(
          jsonEncode({'history': benchmarkHistory, 'samples': measurements}),
        );
      }
      await checkAgainstReplay();
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test(
    'answer and its ordinary session snapshot are visible in one commit',
    () async {
      repo.mergeRemoteEvents([answer(1).toJson()], 1);
      expect(await repo.prepareLearningView(), isTrue);
      final incoming = answer(2);
      final question = makeWord(0).senses.single.questions.first;
      final session = StudySession(
        id: 'group-peer',
        generationId: 'initial',
        learningDay: incoming.learningDay,
        senseIds: ['s0'],
        lessonSenseIds: [],
        questions: [
          SessionQuestion(wordId: 'w0', senseId: 's0', question: question),
        ],
        stage: SessionStage.feedback,
        contentVersion: version,
        attempts: [
          AttemptResult(
            eventId: incoming.eventId,
            senseId: 's0',
            questionId: question.id,
            rawAnswer: question.answer,
            outcome: AnswerOutcome.independent,
            recovered: false,
            feedback: '',
          ),
        ],
      );
      repo.mergeRemoteEvents([
        incoming.toJson(),
        event(3, 'session_saved', {'session': session.toJson()}).toJson(),
      ], 3);
      if (!baseline) expect(repo.learningViewIsCurrent, isTrue);
      expect(await repo.prepareLearningView(), isTrue);
      expect(
        repo.progress('s0').effectiveOutcomes[incoming.eventId],
        AnswerOutcome.independent,
      );
      await checkAgainstReplay();
    },
  );

  test('a late hint still invalidates an earlier independent answer', () async {
    final submitted = answer(2);
    repo.mergeRemoteEvents([submitted.toJson()], 1);
    expect(await repo.prepareLearningView(), isTrue);
    expect(
      repo.progress('s0').effectiveOutcomes[submitted.eventId],
      AnswerOutcome.independent,
    );
    final lateHint = event(1, 'hint_revealed', {
      'session_id': 'group-peer',
      'word_id': 'w0',
      'sense_id': 's0',
      'question_id': 'q-0-meaning-0',
      'question_position': 0,
    });
    repo.mergeRemoteEvents([lateHint.toJson()], 2);
    expect(repo.learningViewIsCurrent, isFalse);
    expect(await repo.prepareLearningView(), isTrue);
    expect(
      repo.progress('s0').effectiveOutcomes[submitted.eventId],
      AnswerOutcome.hinted,
    );
    await checkAgainstReplay();
  });
}
