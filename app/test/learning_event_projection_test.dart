// A read optimization must preserve the original evidence rules, including
// legacy result proofs, inherited blind inputs and late listening conflicts.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/learning_event_index.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';
import 'package:sqlite3/sqlite3.dart';

import 'domain_repository_test.dart' show makeWord;

final _start = DateTime.utc(2026, 10, 25, 3);
String _text(String text, int count) => List.filled(count, text).join();

LearningEvent _event(
  String id,
  int seq,
  String type,
  Map<String, dynamic> payload, {
  String generation = 'initial',
  String device = 'projection-peer',
}) => LearningEvent(
  eventId: id,
  deviceId: device,
  deviceSeq: seq,
  generationId: generation,
  type: type,
  utc: _start.add(Duration(seconds: seq)),
  learningDay: '2026-10-25',
  payload: payload,
);

Map<String, dynamic> _answer(
  String sense,
  String kind,
  String question, {
  String group = 'group',
  Map<String, dynamic>? response,
  String? key,
}) => {
  'word_id': 'w${sense.substring(1)}',
  'sense_id': sense,
  'kind': kind,
  'question_id': question,
  'outcome': 'independent',
  'feedback_revealed': false,
  'scoring_version': 2,
  'raw_answer': kind == 'meaning'
      ? '词义${sense.substring(1)}'
      : 'word${sense.substring(1)}',
  'session_id': group,
  'content_version': 'projection-v1',
  'listening_response': ?response,
  'listening_response_key': ?key,
};

Map<String, dynamic> _question(
  String sense,
  String kind, {
  bool retry = false,
}) => {
  'sense_id': sense,
  'word_id': 'w${sense.substring(1)}',
  'retry': retry,
  'question': {
    'id': 'q-${sense.substring(1)}-$kind-0',
    'kind': kind,
    'prompt': _text('presentation text ', 400),
    'answer': 'unused input',
    'feedback': _text('feedback text ', 400),
    'context': _text('context text ', 400),
  },
};

Map<String, dynamic> _session(
  String id, {
  String stage = 'quiz',
  bool blind = true,
}) => {
  'id': id,
  'generation_id': 'initial',
  'learning_day': '2026-10-25',
  'sense_ids': ['s0', 's1'],
  'stage': stage,
  'index': 0,
  'blind_test': blind,
  'questions': [
    _question('s0', 'meaning'),
    _question('s0', 'recall'),
    _question('s1', 'listening'),
  ],
  'attempts': [],
  'draft': _text('a large private draft ', 100),
};

Map<String, dynamic> _progress(Map<String, SenseProgress> source) => source.map(
  (id, p) => MapEntry(id, {
    'word': p.wordId,
    'independent': p.independent.map(
      (k, v) => MapEntry(k.name, v.map((e) => e.eventId).toList()),
    ),
    'failures': p.failures.map(
      (k, v) => MapEntry(k.name, v.map((e) => e.eventId).toList()),
    ),
    'answers': p.answers.map((e) => e.eventId).toList(),
    'unresolved': p.unresolvedFailureIds.toList()..sort(),
    'disputed': p.disputedIds.toList()..sort(),
    'effective': p.effectiveOutcomes.map((k, v) => MapEntry(k, v.name)),
    'reviews': p.validReviews.map((e) => e.eventId).toList(),
    'reviewLevel': p.reviewLevel,
    'first': p.firstCompletedAt?.toIso8601String(),
    'due': p.dueAt?.toIso8601String(),
    'comprehensive': p.lastComprehensiveAt?.toIso8601String(),
    'dueDay': p.dueLearningDay,
    'reviewRecovery': p.effectiveReviewRecovery,
    'reviewDays': p.effectiveReviewLearningDays,
    'reviewTimes': p.effectiveReviewTimes.map(
      (k, v) => MapEntry(k, v.toIso8601String()),
    ),
  }),
);

Map<String, dynamic> _stats(LearningStats stats) => {
  'verifiedWords': stats.verifiedWords,
  'totalWords': stats.totalWords,
  'todayTasks': stats.todayTasks,
  'todayAnswers': stats.todayAnswers,
  'newTasks': stats.newTasks,
  'reviewTasks': stats.reviewTasks,
  'knownTasks': stats.knownTasks,
  'pendingKnown': stats.pendingKnownTasks,
  'completed': stats.completedTasks,
  'weak': stats.weakSenses,
  'pending': stats.pendingSenses,
  'archived': stats.archivedEvents,
  'dimensions': stats.dimensions.map(
    (k, v) => MapEntry(k.name, v.map((k, v) => MapEntry(k.name, v))),
  ),
};

void main() {
  test('compact evidence preserves late locks, restored blind exposure and included history', () {
    final inherited = _session('restored-blind')
      ..['attempts'] = [
        {
          'event_id': 'old-meaning',
          'sense_id': 's0',
          'question_id': 'q-0-meaning-0',
        },
      ]
      ..['index'] = 1;
    final locked = _session('listen-group')
      ..['blind_test'] = false
      ..['listening_responses'] = {
        '2|q-1-listening-0': {
          'locked_answer': 'word1',
          'word_audio_sha256': 'same-input',
          'english_draft': _text('unused editable draft ', 200),
          'meaning_draft': _text('unused meaning draft ', 200),
          'word_audio_path': _text('unused presentation path ', 100),
          'playback_started': true,
        },
      };
    final conflict = {
      ...locked,
      'listening_responses': {
        '2|q-1-listening-0': {
          'locked_answer': 'different spelling',
          'word_audio_sha256': 'same-input',
        },
      },
    };
    final history = [
      _event(
        'old-meaning',
        1,
        'answer',
        _answer('s0', 'meaning', 'q-0-meaning-0', group: 'old-blind'),
        generation: 'old',
      ),
      _event('restore', 2, 'generation_restored', {
        'session': inherited,
        'tasks': [_text('large wrapper ', 1000)],
      }),
      _event('inherited', 3, 'session_saved', {'session': inherited}),
      _event(
        'inherited-recall',
        4,
        'answer',
        _answer('s0', 'recall', 'q-0-recall-0', group: 'restored-blind'),
      ),
      _event('first-lock', 5, 'session_saved', {'session': locked}),
      _event(
        'listening-pass',
        6,
        'answer',
        _answer(
          's1',
          'listening',
          'q-1-listening-0',
          group: 'listen-group',
          key: '2|q-1-listening-0',
          response: {
            'locked_answer': 'word1',
            'word_audio_sha256': 'same-input',
          },
        ),
      ),
      _event('late-lock', 7, 'session_saved', {
        'session': conflict,
      }, device: 'offline-peer'),
      _event('retained-wrapper', 8, 'history_imported', {
        'original_events': [for (var i = 0; i < 50; i++) inherited],
      }),
      _event('restore-point', 9, 'restore_point', {
        'point': {'large': _text('restored data ', 1000)},
      }),
      _event('visible-meaning', 10, 'session_saved', {
        'session': _session('new-blind-input'),
      }),
      _event(
        'visible-recall',
        11,
        'answer',
        _answer('s0', 'recall', 'q-0-recall-0', group: 'new-blind-input'),
      ),
      _event('scheduled', 12, 'task_scheduled', {
        'task': {'unused': _text('task source ', 200)},
      }),
      _event('lookup', 13, 'lookup_revealed', {
        'word_id': 'w2',
        'source': _text('lookup presentation ', 200),
      }),
      _event(
        'looked-up-answer',
        14,
        'answer',
        _answer('s2', 'recall', 'q-2-recall-0'),
      ),
    ];
    final included = {'old-meaning'};
    final compact = history.map(LearningEventIndex.compact).toList();
    final active = history
        .where(
          (e) => e.generationId == 'initial' || included.contains(e.eventId),
        )
        .toList();
    final compactActive = compact
        .where(
          (e) => e.generationId == 'initial' || included.contains(e.eventId),
        )
        .toList();
    final expected = LearningEngine.effectiveOutcomes(active);
    expect(expected['inherited-recall'], AnswerOutcome.hinted);
    expect(expected['listening-pass'], AnswerOutcome.disputed);
    expect(expected['visible-recall'], AnswerOutcome.hinted);
    expect(expected['looked-up-answer'], AnswerOutcome.hinted);
    expect(LearningEngine.effectiveOutcomes(compactActive), expected);
    expect(
      LearningEngine.contaminatedAnswerIds(compactActive),
      LearningEngine.contaminatedAnswerIds(active),
    );
    final words = List.generate(3, makeWord);
    expect(
      _progress(
        LearningEngine.project(
          words,
          compact,
          'initial',
          includedIds: included,
          answerOutcomes: expected,
        ),
      ),
      _progress(
        LearningEngine.project(
          words,
          history,
          'initial',
          includedIds: included,
        ),
      ),
    );
    expect(
      jsonEncode(compact.map((e) => e.toJson()).toList()).length,
      lessThan(
        jsonEncode(history.map((e) => e.toJson()).toList()).length ~/ 10,
      ),
    );
    expect(
      jsonMap(compact[2].payload['session']).containsKey('draft'),
      isFalse,
    );
    expect(jsonMap(history[2].payload['session']).containsKey('draft'), isTrue);
    final compactLock = jsonMap(compact[4].payload['session']);
    expect(compactLock['questions'], isEmpty);
    expect(compactLock['attempts'], isEmpty);
    expect(
      jsonMap(jsonMap(compactLock['listening_responses'])['2|q-1-listening-0']),
      {'locked_answer': 'word1', 'word_audio_sha256': 'same-input'},
    );
    expect(compact[11].payload, isEmpty);
    expect(compact[12].payload, {'word_id': 'w2'});
    expect(
      compact.map((e) => e.eventId).toList(),
      history.map((e) => e.eventId).toList(),
    );
  });

  test('repository result proofs and stats equal full history, including legacy required kinds and archives', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-learning-projection-',
    );
    final data = '${temp.path}/data';
    final media = '${temp.path}/media';
    var repo = await AppRepository.init(
      data,
      media,
      clock: () => _start,
      deviceId: 'projection-local',
    );
    try {
      await repo.loadContent(
        List.generate(4, makeWord),
        contentVersion: 'projection-v1',
      );
      repo.ensureTodayPlan();
      final answers = [
        for (var i = 0; i < QuizKind.values.length; i++)
          _event(
            'result-answer-$i',
            i + 1,
            'answer',
            _answer(
              's0',
              QuizKind.values[i].name,
              'q-0-${QuizKind.values[i].name}-0',
            ),
          ),
      ];
      final result = _session('legacy-result', stage: 'result', blind: false)
        ..['sense_ids'] = ['s0']
        ..['questions'] = [
          _question('s0', 'recall'),
          _question('s0', 'meaning'),
          _question('s0', 'listening', retry: true),
        ]
        ..['suspended'] = ['s0|listening']
        ..['attempts'] = [
          for (final event in answers)
            {
              'event_id': event.eventId,
              'sense_id': 's0',
              'question_id': event.payload['question_id'],
              'outcome': 'independent',
              'raw_answer': event.payload['raw_answer'],
            },
        ];
      repo.mergeRemoteEvents([
        ...answers.map((e) => e.toJson()),
        _event('result-proof', 5, 'session_saved', {
          'session': result,
        }).toJson(),
        _event(
          'archived-answer',
          6,
          'answer',
          _answer('s1', 'recall', 'q-1-recall-0'),
          generation: 'archived',
        ).toJson(),
        _event(
          'included-answer',
          7,
          'answer',
          _answer('s2', 'recall', 'q-2-recall-0'),
          generation: 'archived',
        ).toJson(),
        _event('retired-sense-answer', 8, 'answer', {
          ..._answer('s3', 'recall', 'retired-question'),
          'sense_id': 'retired-sense',
        }).toJson(),
      ], 1);
      repo.db.execute(
        "UPDATE meta SET value=? WHERE key='included_event_ids'",
        [
          jsonEncode(['included-answer']),
        ],
      );
      final originals = {
        for (final row in repo.db.select('SELECT event_id,json FROM events'))
          row['event_id']: row['json'],
      };
      repo.close();
      repo = await AppRepository.init(data, media, clock: () => _start);
      final compactTasks = repo.todayTasks().map((t) => t.toJson()).toList();
      final compactStats = _stats(repo.stats());
      final compactProgress = _progress(repo.progressMap);
      expect(compactStats['archived'], 1);
      expect(
        repo.todayTasks().singleWhere((t) => t.senseId == 's0').completed,
        isTrue,
      );
      repo.db.execute(
        'UPDATE learning_event_evidence SET json=(SELECT json FROM events WHERE events.event_id=learning_event_evidence.event_id)',
      );
      repo.close();
      repo = await AppRepository.init(data, media, clock: () => _start);
      expect(repo.todayTasks().map((t) => t.toJson()).toList(), compactTasks);
      expect(_stats(repo.stats()), compactStats);
      expect(_progress(repo.progressMap), compactProgress);
      expect({
        for (final row in repo.db.select('SELECT event_id,json FROM events'))
          row['event_id']: row['json'],
      }, originals);
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });

  test('old-store rebuild is disposable and rollback invalidates compact in-memory evidence', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-learning-index-migration-',
    );
    final data = '${temp.path}/data', media = '${temp.path}/media';
    var repo = await AppRepository.init(
      data,
      media,
      deviceId: 'migration-local',
      clock: () => _start,
    );
    try {
      await repo.loadContent(
        List.generate(4, makeWord),
        contentVersion: 'projection-v1',
      );
      repo.mergeRemoteEvents([
        _event(
          'retained-pass',
          1,
          'answer',
          _answer('s0', 'recall', 'q-0-recall-0'),
        ).toJson(),
      ], 1);
      final originals = {
        for (final row in repo.db.select('SELECT event_id,json FROM events'))
          row['event_id']: row['json'],
      };
      repo.close();
      final legacy = sqlite3.open('$data/shici.sqlite');
      legacy.execute(
        'DROP TABLE learning_event_evidence; DROP TABLE learning_event_state',
      );
      legacy.close();
      repo = await AppRepository.init(
        data,
        media,
        clock: () => _start.add(const Duration(minutes: 1)),
      );
      expect(LearningEventIndex.current(repo.db), isTrue);
      expect(repo.progress('s0').independent[QuizKind.recall], hasLength(1));
      final before = _progress(repo.progressMap);
      repo.db.execute(
        "CREATE TRIGGER abort_lookup AFTER INSERT ON events WHEN NEW.type='lookup_revealed' BEGIN SELECT RAISE(ABORT,'synthetic rollback'); END",
      );
      expect(() => repo.registerLookup('w0'), throwsA(anything));
      expect(_progress(repo.progressMap), before);
      expect({
        for (final row in repo.db.select('SELECT event_id,json FROM events'))
          row['event_id']: row['json'],
      }, originals);
      expect(
        LearningEventIndex.read(repo.db).map((e) => e.eventId).toSet(),
        originals.keys.toSet(),
      );
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });
}
