// Focused V1 contract reproductions. Every database and media directory is
// temporary; these tests never open either installed application's profile.
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart'
    show
        makeWord,
        blindFixtureStartingWith,
        completeBlindFixture,
        prepareListeningFixture;

void main() {
  late Directory temp;
  late AppRepository repo;
  final now = DateTime.utc(2026, 10, 12, 0);
  Future<void> media(List<WordEntry> words, {AppRepository? target}) async {
    for (final word in words) {
      for (final name in {
        word.audioUs,
        word.audioUk,
        for (final sense in word.senses) ...[
          if (sense.audioUs != null) sense.audioUs!,
          if (sense.audioUk != null) sense.audioUk!,
          for (final question in sense.questions) question.audio,
        ],
      }..remove('')) {
        final file = File('${(target ?? repo).contentDir}/$name');
        await file.parent.create(recursive: true);
        await file.writeAsBytes([1]);
      }
    }
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-contract-audit-');
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'audit',
      clock: () => now,
    );
    await repo.loadContent(List.generate(6, makeWord));
    await media(repo.words);
  });
  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });
  List<Map<String, dynamic>> passes(int index, {String? day}) => [
    for (final kind in QuizKind.values)
      LearningEvent(
        eventId: 'passed-$index-${kind.name}',
        deviceId: 'peer',
        deviceSeq: index * 3 + kind.index + 1,
        generationId: repo.generationId,
        type: 'answer',
        learningDay: day ?? repo.learningDay,
        utc: now.subtract(const Duration(days: 1)),
        payload: {
          'sense_id': 's$index',
          'word_id': 'w$index',
          'kind': kind.name,
          'question_id': 'q-$index-${kind.name}-0',
          'outcome': 'independent',
          'feedback_revealed': false,
        },
      ).toJson(),
  ];

  test('E06/U01/U05: a real-scale Chinese upgrade and offline legacy revision restore preserve original evidence', () async {
    // Windows 1.0.4 produced 8,719 changed reference-sense IDs but only one
    // affected answer. This reproduces that upgrade, not a throughput test.
    List<WordEntry> edition(bool translated) => List.generate(6, (index) {
      final word = makeWord(index);
      if (index != 0) return word;
      final senses = word.senses.map((sense) => sense.toJson()).toList();
      if (translated) {
        final core = jsonMap(senses.first);
        final questions = (core['questions'] as List).map(jsonMap).toList();
        questions.first['answer'] = 'corrected-answer';
        core['questions'] = questions;
        senses[0] = core;
      }
      senses.addAll(
        List.generate(
          8719,
          (reference) => {
            'id':
                'w-lookup-ref-${reference.toRadixString(16).padLeft(12, '0')}',
            'pos': 'noun',
            'definition_en': 'Reference meaning $reference',
            'definition_zh': translated ? '参考义$reference' : '',
            'teaching': false,
          },
        ),
      );
      return WordEntry.fromJson({...word.toJson(), 'senses': senses});
    });

    await repo.loadContent(
      edition(false),
      contentVersion: 'large-reference-original',
    );
    final answer = passes(0).first;
    repo.mergeRemoteEvents([answer], 1);
    final originalJson = repo.db.select(
      'SELECT json FROM events WHERE event_id=?',
      [answer['event_id']],
    ).single['json'];
    await repo.loadContent(
      edition(true),
      contentVersion: 'large-reference-translated',
    );
    final revision = repo.allEvents().singleWhere(
      (event) => event.type == 'content_revision',
    );
    expect(
      utf8.encode(jsonEncode(revision.payload)).length,
      lessThanOrEqualTo(128 * 1024),
    );
    expect(revision.payload['affected_event_ids'], [answer['event_id']]);
    expect(revision.payload['content_version'], 'large-reference-translated');
    expect(revision.payload, isNot(contains('changed_sense_ids')));
    expect(revision.payload, isNot(contains('changed_question_ids')));
    expect(
      LearningEngine.effectiveOutcomes(repo.allEvents())[answer['event_id']],
      AnswerOutcome.disputed,
    );
    expect(
      repo.db.select('SELECT json FROM events WHERE event_id=?', [
        answer['event_id'],
      ]).single['json'],
      originalJson,
    );

    final legacy = LearningEvent(
      eventId: 'legacy-large-revision',
      deviceId: 'legacy-origin',
      deviceSeq: 119,
      generationId: repo.generationId,
      type: 'content_revision',
      learningDay: repo.learningDay,
      utc: now.add(const Duration(seconds: 3)),
      payload: {
        'affected_event_ids': [answer['event_id']],
        'content_version': 'large-reference-translated',
        'changed_sense_ids': List.generate(
          8719,
          (index) => 'w-lookup-ref-${index.toRadixString(16).padLeft(12, '0')}',
        ),
        'changed_question_ids': List.generate(
          408,
          (index) => 'w-target-core-recall-$index',
        ),
      },
    );
    repo.mergeRemoteEvents([legacy.toJson()], 2);
    final legacyJson = repo.db.select(
      'SELECT json FROM events WHERE event_id=?',
      [legacy.eventId],
    ).single['json'];
    final backup = await repo.exportBackup();
    final restored = await AppRepository.init(
      '${temp.path}/large-restore',
      '${temp.path}/large-restore-media',
      deviceId: 'fresh-offline-device',
      clock: () => now,
    );
    try {
      await restored.restoreBackup(backup, confirmed: true);
      expect(restored.deviceId, 'fresh-offline-device');
      for (final entry in {
        answer['event_id'].toString(): originalJson,
        legacy.eventId: legacyJson,
      }.entries) {
        expect(
          restored.db.select('SELECT json FROM events WHERE event_id=?', [
            entry.key,
          ]).single['json'],
          entry.value,
        );
      }
      final largeCarrier = restored.pendingEvents().singleWhere((event) {
        if (event['type'] != 'history_imported') return false;
        final originals = jsonMap(event['payload'])['events'] as List;
        return originals.any(
          (original) => jsonMap(original)['event_id'] == legacy.eventId,
        );
      });
      final payload = jsonMap(largeCarrier['payload']);
      expect(payload['events'], hasLength(1));
      expect(jsonMap((payload['events'] as List).single), legacy.toJson());
      final encoded = utf8.encode(jsonEncode(payload));
      expect(encoded.length, greaterThan(128 * 1024));
      expect(encoded.length, lessThanOrEqualTo(512 * 1024));
      expect(largeCarrier['device_id'], restored.deviceId);
      expect(
        LearningEngine.effectiveOutcomes(
          restored.allEvents(),
        )[answer['event_id']],
        AnswerOutcome.disputed,
      );
    } finally {
      restored.close();
    }
  });

  test('D07: first daily plan mixes practical and academic words before either category is exhausted', () async {
    final groupedWords = List.generate(12, (index) {
      final json = makeWord(index).toJson();
      json['modules'] = {
        '12': {'category': index < 8 ? 'academic_work' : 'daily'},
      };
      return WordEntry.fromJson(json);
    });
    await repo.loadContent(groupedWords, contentVersion: 'mixed-word-list');
    final tasks = repo.ensureTodayPlan(newLimit: 4, reviewLimit: 0);
    final categories = tasks.map(
      (task) =>
          jsonMap(repo.wordForSense(task.senseId)!.modules['12'])['category'],
    );
    expect(categories.where((value) => value == 'daily'), hasLength(2));
    expect(categories.where((value) => value == 'academic_work'), hasLength(2));
    expect(repo.allEvents().where((event) => event.type == 'answer'), isEmpty);
  });

  test('D07/D10: an old single-category plan becomes mixed while started and priority tasks remain intact', () async {
    final legacy = List.generate(12, makeWord);
    await repo.loadContent(legacy, contentVersion: 'legacy-word-list');
    await media(legacy);
    repo.setSetting('new_limit', 4, shared: true);
    repo.setSetting('review_limit', 0, shared: true);
    repo.ensureTodayPlan();
    final started = repo.createSession(senseId: 's0')!;
    final priority = repo.prioritizeSense('s6');
    final classified = legacy.map((word) {
      final json = word.toJson();
      json['modules'] = {
        '12': {
          'category': int.parse(word.id.substring(1)) < 8
              ? 'academic_work'
              : 'daily',
        },
      };
      return WordEntry.fromJson(json);
    }).toList();
    await repo.loadContent(classified, contentVersion: 'classified-word-list');
    final tasks = repo.ensureTodayPlan();
    expect(tasks, hasLength(4));
    expect(tasks.where((task) => task.senseId == 's0').single.started, isTrue);
    expect(tasks.where((task) => task.id == priority.id), hasLength(1));
    expect(
      tasks.where(
        (task) =>
            jsonMap(
              repo.wordForSense(task.senseId)!.modules['12'],
            )['category'] ==
            'daily',
      ),
      hasLength(2),
    );
    expect(repo.sessionById(started.id)!.senseIds, started.senseIds);
    expect(repo.allEvents().where((event) => event.type == 'answer'), isEmpty);
    final eventCount = repo.allEvents().length;
    repo.ensureTodayPlan();
    expect(repo.allEvents().length, eventCount);
  });

  test(
    'D07: the next group mixes categories in an upgraded legacy plan',
    () async {
      final legacy = List.generate(30, makeWord);
      await repo.loadContent(legacy, contentVersion: 'legacy-group-order');
      await media(legacy);
      repo.setSetting('new_limit', 20, shared: true);
      repo.setSetting('review_limit', 0, shared: true);
      repo.ensureTodayPlan();
      repo.mergeRemoteEvents([for (var i = 0; i < 5; i++) ...passes(i)], 1);
      await repo.loadContent(
        legacy.map((word) {
          final json = word.toJson();
          json['modules'] = {
            '12': {
              'category': int.parse(word.id.substring(1)) < 20
                  ? 'academic_work'
                  : 'daily',
            },
          };
          return WordEntry.fromJson(json);
        }).toList(),
        contentVersion: 'classified-group-order',
      );
      final group = repo.createSession(mode: 'new')!;
      final categories = group.senseIds
          .map(
            (id) => jsonMap(repo.wordForSense(id)!.modules['12'])['category'],
          )
          .toSet();
      expect(categories, {'academic_work', 'daily'});
      expect(group.senseIds, hasLength(5));
      expect(group.senseIds.toSet(), hasLength(5));
    },
  );

  test('T01/T05: partial initial learning preserves two independent dimensions and tests only the missing dimension', () {
    repo.mergeRemoteEvents(
      passes(0)
          .where((event) => jsonMap(event['payload'])['kind'] != 'meaning')
          .toList(),
      1,
    );
    // A named single-word practice now discloses the answer identity. Obtain
    // the missing evidence in a genuine mixed learning group instead.
    final session = repo.createSession(mode: 'new')!;
    expect(session.requiredKindsBySense['s0'], [QuizKind.meaning]);
    expect(
      session.questions
          .where((q) => q.senseId == 's0')
          .map((question) => question.question.kind),
      [QuizKind.meaning],
    );
    expect(repo.progress('s0').passedKinds, {
      QuizKind.recall,
      QuizKind.listening,
    });
    while (session.stage == SessionStage.teaching) {
      repo.advanceTeaching(session);
    }
    while (session.stage != SessionStage.result) {
      prepareListeningFixture(
        repo,
        session,
        session.currentQuestion!.question.answer,
      );
      repo.submit(session, session.currentQuestion!.question.answer);
      repo.advanceFeedback(session);
    }
    expect(session.stage, SessionStage.result);
    expect(repo.progress('s0').initiallyComplete, isTrue);
    expect(repo.stats().completedTasks, session.senseIds.length);
    expect(
      repo
          .allEvents()
          .where(
            (event) =>
                event.deviceId == repo.deviceId &&
                event.type == 'answer' &&
                event.payload['sense_id'] == 's0',
          )
          .map((event) => event.payload['kind']),
      ['meaning'],
    );
  });

  test('E01/E02: a disputed dimension is prioritized even when another independent question preserves initial completion', () {
    final oldDay = LearningEngine.dayAfter(repo.learningDay, -10);
    final yesterday = LearningEngine.dayAfter(repo.learningDay, -1);
    LearningEvent event(
      String id,
      String type,
      String day,
      Map<String, dynamic> payload,
      int sequence,
    ) => LearningEvent(
      eventId: id,
      deviceId: 'peer',
      deviceSeq: sequence,
      generationId: repo.generationId,
      type: type,
      learningDay: day,
      utc: now
          .subtract(const Duration(days: 1))
          .add(Duration(seconds: sequence)),
      payload: payload,
    );
    final extra = event('extra-listening', 'answer', oldDay, {
      'sense_id': 's0',
      'kind': 'listening',
      'question_id': 'q-0-listening-1',
      'outcome': 'independent',
    }, 10);
    final reviewed = event('routine-answer', 'answer', yesterday, {
      'sense_id': 's0',
      'kind': 'recall',
      'question_id': 'q-0-recall-1',
      'outcome': 'independent',
    }, 11);
    final complete = event('routine-complete', 'review_completed', yesterday, {
      'sense_id': 's0',
      'required_kinds': ['recall'],
      'evidence_ids': ['routine-answer'],
    }, 12);
    final disputed = event('disputed-listening', 'dispute', repo.learningDay, {
      'event_ids': ['passed-0-listening'],
    }, 13);
    repo.mergeRemoteEvents([
      ...passes(0, day: oldDay),
      extra.toJson(),
      reviewed.toJson(),
      complete.toJson(),
      disputed.toJson(),
    ], 1);
    expect(repo.progress('s0').initiallyComplete, isTrue);
    final session = repo.createSession(senseId: 's0')!;
    expect(session.requiredKindsBySense['s0'], [QuizKind.listening]);
    expect(session.currentQuestion!.question.kind, QuizKind.listening);
    final failed = event('unresolved-recall', 'answer', yesterday, {
      'sense_id': 's0',
      'kind': 'recall',
      'question_id': 'q-0-recall-0',
      'outcome': 'incorrect',
    }, 14);
    repo.mergeRemoteEvents([failed.toJson()], 2);
    final combined = repo.createSession(senseId: 's0')!;
    expect(combined.requiredKindsBySense['s0']!.toSet(), {
      QuizKind.listening,
      QuizKind.recall,
    });
    expect(combined.currentQuestion!.question.kind, QuizKind.listening);
  });

  test('D08/T07: direct test always checks all three abilities and an already learned sense remains review', () {
    final yesterday = LearningEngine.dayAfter(repo.learningDay, -1);
    repo.mergeRemoteEvents([
      ...passes(0, day: yesterday),
      ...passes(1),
      ...passes(2),
    ], 1);
    final session = repo.createSession(senseId: 's0', directTest: true)!;
    expect(session.requiredKindsBySense['s0'], QuizKind.values);
    while (session.stage != SessionStage.result) {
      prepareListeningFixture(
        repo,
        session,
        session.currentQuestion!.question.answer,
      );
      repo.submit(session, session.currentQuestion!.question.answer);
      repo.advanceFeedback(session);
    }
    expect(
      repo.todayTasks().singleWhere((task) => task.senseId == 's0').kind,
      'review',
    );
  });

  test('E01/T08: correcting completed evidence recalibrates task completion without rewriting original attempts', () {
    final session = blindFixtureStartingWith(repo, 's0');
    completeBlindFixture(repo, session);
    expect(repo.stats().completedTasks, session.senseIds.length);
    final answer = repo.allEvents().firstWhere(
      (event) =>
          event.type == 'answer' &&
          event.payload['sense_id'] == 's0' &&
          event.payload['kind'] == 'recall',
    );
    final original = answer.toJson();
    for (final outcome in ['disputed', 'independent']) {
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'correct-$outcome',
          deviceId: 'editor',
          deviceSeq: outcome == 'disputed' ? 1 : 2,
          generationId: repo.generationId,
          type: 'evidence_correction',
          learningDay: repo.learningDay,
          utc: now.add(Duration(seconds: outcome == 'disputed' ? 1 : 2)),
          payload: {
            'event_ids': [answer.eventId],
            'outcome': outcome,
          },
        ).toJson(),
      ], 1);
      final count = session.senseIds.length - (outcome == 'disputed' ? 1 : 0);
      expect(repo.stats().completedTasks, count);
      expect(repo.stats().verifiedWords, count);
      expect(
        repo.todayTasks().singleWhere((task) => task.senseId == 's0').completed,
        outcome == 'independent',
      );
      expect(
        repo
            .allEvents()
            .singleWhere((event) => event.eventId == answer.eventId)
            .toJson(),
        original,
      );
    }
  });

  test('E02/A08: the same V6 package enriches fields dropped by the old serializer without false version conflict', () async {
    final full = repo.words.map((word) => word.toJson()).toList();
    final sense = (full.first['senses'] as List).first as Map;
    sense['tags'] = ['informal'];
    sense['source_sense_id'] = 'source-s0';
    sense['version'] = 2;
    sense['collocations_zh'] = [
      {'en': 'use a word', 'zh': '使用一个词'},
    ];
    final entries = full.map(WordEntry.fromJson).toList();
    await repo.loadContent(entries, contentVersion: '6-same-package-digest');
    final originalBody =
        repo.db.select('SELECT json FROM content_versions WHERE version=?', [
              '6-same-package-digest',
            ]).first['json']
            as String;
    final legacy = jsonDecode(originalBody) as List;
    for (final word in legacy) {
      for (final entry in word['senses'] as List) {
        entry.remove('tags');
        entry.remove('source_sense_id');
        entry.remove('version');
        entry.remove('collocations_zh');
      }
    }
    final legacyBody = jsonEncode(legacy);
    repo.db.execute('UPDATE content_versions SET json=? WHERE version=?', [
      legacyBody,
      '6-same-package-digest',
    ]);
    repo.db.execute('DELETE FROM meta WHERE key=?', [
      'content_model_schema:6-same-package-digest',
    ]);
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      clock: () => now,
    );
    final point = repo.createRestorePoint();
    await repo.loadContent(entries, contentVersion: '6-same-package-digest');
    expect(repo.sense('s0')!.tags, ['informal']);
    expect(repo.sense('s0')!.collocationsZh.single['zh'], '使用一个词');
    expect(
      repo
          .restorePoints()
          .singleWhere((entry) => entry.id == point.id)
          .manifest['content_sha256'],
      sha256.convert(utf8.encode(legacyBody)).toString(),
    );
    expect(
      repo.db.select('SELECT json FROM content_versions WHERE version=?', [
        '6-same-package-digest',
      ]).first['json'],
      legacyBody,
    );
    repo.restoreCloudManifest(point.manifest, confirmed: true);
    expect(repo.sense('s0')!.tags, ['informal']);
    final peer = await AppRepository.init(
      '${temp.path}/v6-peer',
      '${temp.path}/v6-peer-media',
      clock: () => now,
    );
    try {
      await peer.loadContent(entries, contentVersion: '6-same-package-digest');
      await media(entries, target: peer);
      peer.mergeRemoteEvents(
        repo.allEvents().map((event) => event.toJson()).toList(),
        1,
      );
      peer.restoreCloudManifest(point.manifest, confirmed: true);
      expect(peer.sense('s0')!.tags, ['informal']);
      expect(peer.sense('s0')!.collocationsZh.single['zh'], '使用一个词');
    } finally {
      peer.close();
    }
    final bytes = await repo.exportBackup();
    final restored = await AppRepository.init(
      '${temp.path}/v6-restored',
      '${temp.path}/v6-restored-media',
      clock: () => now,
    );
    try {
      await restored.restoreBackup(bytes, confirmed: true);
      expect(restored.sense('s0')!.tags, ['informal']);
      expect(restored.sense('s0')!.sourceSenseId, 'source-s0');
      expect(restored.sense('s0')!.collocationsZh.single['zh'], '使用一个词');
      restored.restorePoint(point.id, confirmed: true);
      expect(restored.sense('s0')!.tags, ['informal']);
    } finally {
      restored.close();
    }
  });

  test('lookup: spelling variants and forms match without English definition noise', () async {
    final related = WordEntry.fromJson({
      ...makeWord(0).toJson(),
      'lemma': 'foundation',
      'senses': [
        {
          ...makeWord(0).senses.first.toJson(),
          'definition_en': 'a color or colour foundation',
          'definition_zh': '彩色底妆',
        },
      ],
    });
    final color = WordEntry.fromJson({
      ...makeWord(1).toJson(),
      'lemma': 'color',
      'modules': {
        '1': {
          'spelling_variants': [
            {'form': 'colour'},
          ],
          'forms': [
            {'form': 'colors'},
          ],
        },
      },
    });
    await repo.loadContent([
      related,
      color,
      makeWord(2),
    ], contentVersion: 'lookup');
    expect(repo.searchWords('color').map((word) => word.id), ['w1']);
    expect(repo.searchWords('colour').map((word) => word.id), ['w1']);
    expect(repo.searchWords('colors').first.id, 'w1');
    expect(repo.searchWords('彩色').map((word) => word.id), ['w0']);
    expect(repo.words.map((word) => word.id), ['w0', 'w1', 'w2']);
  });

  test('E02: an answer to an old active question retains original evidence when its input changes', () async {
    final session = blindFixtureStartingWith(repo, 's0');
    final original = session.currentQuestion!.question;
    final revised = repo.words.map((word) => word.toJson()).toList();
    final questions =
        ((revised.first['senses'] as List).first as Map)['questions'] as List;
    for (final question in questions) {
      if (question['id'] == original.id) {
        question['answer'] = 'changed-answer';
        // An unanswered position may adopt a corrected key for identical input.
        // This contract covers changed input, which must retain the old record.
        question['prompt'] = 'A revised prompt requiring a different answer';
      }
    }
    await repo.loadContent(
      revised.map(WordEntry.fromJson).toList(),
      contentVersion: '2',
    );
    final result = repo.submit(session, original.answer);
    expect(result.outcome, AnswerOutcome.disputed);
    final event = repo.allEvents().singleWhere(
      (event) => event.type == 'answer',
    );
    expect(event.payload['content_version'], '1');
    expect(event.payload['original_outcome'], 'independent');
    expect(event.payload['stale_content'], isTrue);
    repo.advanceFeedback(session);
    expect(repo.progress('s0').initiallyComplete, isFalse);
  });

  test('E03: unchanged rename preserves evidence and task identity but a split needs each new three-dimensional check', () async {
    repo.ensureTodayPlan();
    repo.mergeRemoteEvents(passes(0), 1);
    final original = repo.words.map((word) => word.toJson()).toList();
    final renamed = jsonMap((original.first['senses'] as List).first);
    renamed['id'] = 's0-renamed';
    original.first['senses'] = [renamed];
    await repo.loadContent(
      original.map(WordEntry.fromJson).toList(),
      contentVersion: '2',
      senseMigrations: {
        's0': ['s0-renamed'],
      },
    );
    expect(repo.progress('s0-renamed').initiallyComplete, isTrue);
    expect(repo.progress('s0').initiallyComplete, isTrue);
    expect(
      repo.todayTasks().where((task) => task.senseId == 's0-renamed').length,
      1,
    );
    expect(repo.todayTasks().where((task) => task.senseId == 's0'), isEmpty);
    final split = repo.words.map((word) => word.toJson()).toList();
    final left = {...renamed, 'id': 's0-left', 'definition_zh': '拆分左义'};
    final right = {
      ...renamed,
      'id': 's0-right',
      'definition_zh': '拆分右义',
      'questions': [
        for (final q in renamed['questions'] as List)
          {...jsonMap(q), 'id': '${q['id']}-right'},
      ],
    };
    split.first['senses'] = [left, right];
    await repo.loadContent(
      split.map(WordEntry.fromJson).toList(),
      contentVersion: '3',
      senseMigrations: {
        's0-renamed': ['s0-left', 's0-right'],
      },
    );
    expect(repo.progress('s0-left').initiallyComplete, isFalse);
    expect(repo.progress('s0-left').pendingReview, isTrue);
    expect(repo.progress('s0-right').initiallyComplete, isFalse);
    expect(repo.progress('s0-right').pendingReview, isTrue);
    expect(repo.allEvents().where((event) => event.type == 'answer').length, 3);
  });

  test('U05/U06: fresh-device backup restoration uploads authenticated history carriers and another peer recovers original evidence', () async {
    repo.mergeRemoteEvents(passes(0), 1);
    final source = repo
        .allEvents()
        .where((event) => event.type == 'answer')
        .toList();
    final bytes = await repo.exportBackup();
    final restored = await AppRepository.init(
      '${temp.path}/restored',
      '${temp.path}/restored-media',
      deviceId: 'restored-device',
      clock: () => now,
    );
    final third = await AppRepository.init(
      '${temp.path}/third',
      '${temp.path}/third-media',
      deviceId: 'third-device',
      clock: () => now,
    );
    try {
      await restored.restoreBackup(bytes, confirmed: true);
      final uploads = restored.pendingEvents(limit: 10000);
      expect(
        uploads.every((event) => event['device_id'] == 'restored-device'),
        isTrue,
      );
      final carriers = uploads
          .where((event) => event['type'] == 'history_imported')
          .toList();
      expect(carriers, isNotEmpty);
      expect(
        carriers.every(
          (event) =>
              utf8.encode(jsonEncode(event['payload'])).length <= 120 * 1024,
        ),
        isTrue,
      );
      expect(restored.deviceId, 'restored-device');
      expect(restored.progress('s0').initiallyComplete, isTrue);
      await third.loadContent(repo.words);
      await media(repo.words, target: third);
      third.mergeRemoteEvents(
        uploads,
        10,
        workspace: {'generation_id': restored.generationId, 'revision': 1},
      );
      third.applyRemoteGeneration(restored.generationId, confirmed: true);
      expect(third.progress('s0').initiallyComplete, isTrue);
      for (final original in source) {
        expect(
          third
              .allEvents()
              .singleWhere((event) => event.eventId == original.eventId)
              .toJson(),
          original.toJson(),
        );
      }
      expect(third.deviceId, 'third-device');
    } finally {
      restored.close();
      third.close();
    }
  });

  test('E02/U05: reopening after restoring old content does not reactivate a newer bootstrap manifest', () async {
    final old = repo.createRestorePoint();
    await repo.loadContent(repo.words, contentVersion: '2');
    await File('${repo.contentDir}/words.json').writeAsString(
      jsonEncode(repo.words.map((word) => word.toJson()).toList()),
    );
    await File('${repo.contentDir}/manifest.json')
        .writeAsString(jsonEncode({'version': '2'}));
    repo.restorePoint(old.id, confirmed: true);
    expect(repo.contentVersion, '1');
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      clock: () => now,
    );
    expect(repo.contentVersion, '1');
  });

  test('U05: resetting progress preserves pending learning-day settings across confirmed remote generation application', () async {
    var testNow = now;
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'audit',
      clock: () => testNow,
    );
    repo.mergeRemoteEvents(passes(0), 1);
    repo.setSetting('new_limit', 23, shared: true);
    repo.setSetting('review_limit', 0, shared: true);
    repo.setSetting('learning_timezone', 'Asia/Tokyo', shared: true);
    repo.setSetting('day_start_hour', 6, shared: true);
    final previousSession = repo.createSession(senseId: 's1')!;
    final oldGeneration = repo.generationId;
    final beforeSettings = repo.sharedSettings;
    Map<String, dynamic> pending(AppRepository target) {
      final rows = target.db.select(
        "SELECT value FROM meta WHERE key='pending_day_config'",
      );
      return rows.isEmpty
          ? {}
          : jsonMap(jsonDecode(rows.single['value'] as String));
    }

    final beforePending = pending(repo);
    expect(beforePending['learning_timezone'], 'Asia/Tokyo');
    expect(beforePending['day_start_hour'], 6);
    final originals = {
      for (final event in repo.allEvents()) event.eventId: event.encode(),
    };
    final peer = await AppRepository.init(
      '${temp.path}/reset-peer',
      '${temp.path}/reset-peer-content',
      deviceId: 'reset-peer',
      clock: () => testNow,
    );
    try {
      await peer.loadContent(repo.words, contentVersion: repo.contentVersion);
      await media(peer.words, target: peer);
      peer.mergeRemoteEvents(
        repo.allEvents().map((event) => event.toJson()).toList(),
        4,
        workspace: {'generation_id': oldGeneration, 'revision': 4},
      );
      expect(peer.progress('s0').initiallyComplete, isTrue);
      expect(pending(peer), beforePending);
      repo.resetLearning(confirmed: true);
      expect(repo.generationId, isNot(oldGeneration));
      expect(repo.sharedSettings, beforeSettings);
      expect(pending(repo), beforePending);
      expect(repo.stats().verifiedWords, 0);
      expect(repo.loadSession(), isNull);
      expect(repo.sessionById(previousSession.id), isNull);

      peer.mergeRemoteEvents(
        repo.allEvents().map((event) => event.toJson()).toList(),
        5,
        workspace: {'generation_id': repo.generationId, 'revision': 5},
      );
      // Downloading the reset preserves the peer's current branch until the
      // user confirms application, including its as-yet unapplied settings.
      expect(peer.generationId, oldGeneration);
      expect(peer.pendingRemoteGeneration, repo.generationId);
      expect(peer.progress('s0').initiallyComplete, isTrue);
      peer.applyRemoteGeneration(repo.generationId, confirmed: true);
      expect(peer.sharedSettings, beforeSettings);
      expect(pending(peer), beforePending);
      expect(peer.stats().verifiedWords, 0);
      expect(peer.loadSession(), isNull);
      expect(
        peer.allEvents().where((event) => event.type == 'answer'),
        hasLength(3),
      );

      testNow = testNow.add(const Duration(days: 1));
      repo.ensureTodayPlan(newLimit: 0, reviewLimit: 0);
      peer.ensureTodayPlan(newLimit: 0, reviewLimit: 0);
      expect(repo.sharedSettings['learning_timezone'], 'Asia/Tokyo');
      expect(repo.sharedSettings['day_start_hour'], 6);
      expect(peer.sharedSettings, repo.sharedSettings);
      expect(peer.learningDay, repo.learningDay);
      expect(pending(repo), isEmpty);
      expect(pending(peer), isEmpty);
      for (final target in [repo, peer]) {
        final retained = {
          for (final event in target.allEvents()) event.eventId: event.encode(),
        };
        for (final entry in originals.entries) {
          expect(retained[entry.key], entry.value);
        }
      }
    } finally {
      peer.close();
    }
  });

  test('M03/U06: confirmed same-day archived answers materialize one current task without cloning attempts', () {
    repo.mergeRemoteEvents(passes(0), 1);
    final ids = repo
        .allEvents()
        .where((event) => event.type == 'answer')
        .map((event) => event.eventId)
        .toList();
    repo.resetLearning(confirmed: true);
    expect(repo.stats().todayTasks, 0);
    repo.migrateArchivedEvents(ids, confirmed: true);
    expect(repo.stats().todayAnswers, 3);
    expect(repo.stats().todayTasks, 1);
    expect(repo.stats().completedTasks, 1);
    expect(repo.allEvents().where((event) => event.type == 'answer').length, 3);
  });

  test('A03: routine review tests weak ability first and rotates one other ability without treating untested as passed', () {
    repo.mergeRemoteEvents([
      ...passes(0),
      LearningEvent(
        eventId: 'weak-meaning',
        deviceId: 'peer',
        deviceSeq: 20,
        generationId: repo.generationId,
        type: 'answer',
        learningDay: repo.learningDay,
        utc: now,
        payload: {'sense_id': 's0', 'kind': 'meaning', 'outcome': 'incorrect'},
      ).toJson(),
    ], 1);
    final kinds = LearningEngine.requiredKinds(
      repo.progress('s0'),
      now,
      learningDay: repo.learningDay,
    );
    expect(kinds.first, QuizKind.meaning);
    expect(kinds.length, 2);
    expect(kinds.toSet().length, 2);
    final session = repo.createSession(senseId: 's0')!;
    expect(
      session.currentQuestion!.question.kind,
      QuizKind.meaning,
      reason: 'The actual group order must retain weak-first selection',
    );
  });

  test('A03: ability rotation continues after the review interval reaches sixty days', () {
    final initialDay = LearningEngine.dayAfter(repo.learningDay, -10);
    final events = passes(0, day: initialDay)
        .map(
          (event) => LearningEvent.fromJson({
            ...event,
            'occurred_at': now
                .subtract(const Duration(days: 10))
                .toIso8601String(),
          }),
        )
        .toList();
    for (var i = 1; i <= 6; i++) {
      final day = LearningEngine.dayAfter(initialDay, i);
      final ids = <String>[];
      for (final kind in QuizKind.values) {
        final id = 'review-$i-${kind.name}';
        ids.add(id);
        events.add(
          LearningEvent(
            eventId: id,
            deviceId: 'peer',
            deviceSeq: i * 10 + kind.index,
            generationId: repo.generationId,
            type: 'answer',
            learningDay: day,
            utc: now.subtract(Duration(days: 10 - i)),
            payload: {
              'sense_id': 's0',
              'kind': kind.name,
              'outcome': 'independent',
            },
          ),
        );
      }
      events.add(
        LearningEvent(
          eventId: 'review-completed-$i',
          deviceId: 'peer',
          deviceSeq: i * 10 + 4,
          generationId: repo.generationId,
          type: 'review_completed',
          learningDay: day,
          utc: now.subtract(Duration(days: 10 - i)),
          payload: {
            'sense_id': 's0',
            'evidence_ids': ids,
            'required_kinds': QuizKind.values.map((kind) => kind.name).toList(),
            'comprehensive': true,
          },
        ),
      );
    }
    final progress = LearningEngine.project(
      repo.words,
      events,
      repo.generationId,
    )['s0']!;
    expect(progress.reviewLevel, 5);
    expect(
      LearningEngine.requiredKinds(
        progress,
        now,
        learningDay: repo.learningDay,
      ),
      [QuizKind.recall],
    );
  });

  test('E01/A03: correcting a mistaken failure removes recovery-only interval while preserving original review JSON', () {
    final initialDay = LearningEngine.dayAfter(repo.learningDay, -10);
    final reviewDay = LearningEngine.dayAfter(repo.learningDay, -1);
    LearningEvent event(
      String id,
      String type,
      Map<String, dynamic> payload,
      int seq,
    ) => LearningEvent(
      eventId: id,
      deviceId: 'peer',
      deviceSeq: seq,
      generationId: repo.generationId,
      type: type,
      learningDay: reviewDay,
      utc: now.subtract(const Duration(days: 1)).add(Duration(seconds: seq)),
      payload: payload,
    );
    final failure = event('mistaken', 'answer', {
      'sense_id': 's0',
      'kind': 'meaning',
      'outcome': 'incorrect',
      'session_id': 'review-group',
    }, 100);
    final success = event('recheck', 'answer', {
      'sense_id': 's0',
      'kind': 'meaning',
      'outcome': 'independent',
      'session_id': 'review-group',
      'resolves_failure_ids': ['mistaken'],
    }, 101);
    final review = event('completed', 'review_completed', {
      'sense_id': 's0',
      'required_kinds': ['meaning'],
      'evidence_ids': ['recheck'],
      'failure_ids': ['mistaken'],
      'session_id': 'review-group',
      'recovered': true,
    }, 102);
    repo.mergeRemoteEvents([
      ...passes(0, day: initialDay),
      failure.toJson(),
      success.toJson(),
      review.toJson(),
    ], 1);
    expect(repo.progress('s0').reviewLevel, 0);
    expect(repo.progress('s0').dueLearningDay, repo.learningDay);
    final correction = event('correction', 'evidence_correction', {
      'event_ids': ['mistaken'],
      'outcome': 'alternative',
    }, 103);
    repo.mergeRemoteEvents([correction.toJson()], 2);
    expect(repo.progress('s0').reviewLevel, 1);
    expect(
      repo.progress('s0').dueLearningDay,
      LearningEngine.dayAfter(reviewDay, 3),
    );
    expect(repo.progress('s0').reviewRecovered(review), isFalse);
    expect(
      repo.allEvents().singleWhere((e) => e.eventId == review.eventId).toJson(),
      review.toJson(),
    );
  });

  test('U01/U06: parallel unfinished groups remain individually selectable at their original position', () async {
    final local = repo.createSession(senseId: 's0', directTest: true)!;
    repo.submit(local, local.currentQuestion!.question.answer);
    repo.advanceFeedback(local);
    final peer = await AppRepository.init(
      '${temp.path}/group-peer',
      '${temp.path}/group-peer-media',
      deviceId: 'group-peer',
      clock: () => now,
    );
    try {
      await peer.loadContent(repo.words);
      final remote = peer.createSession(senseId: 's1', directTest: true)!;
      peer.submit(remote, remote.currentQuestion!.question.answer);
      repo.mergeRemoteEvents(
        peer.allEvents().map((event) => event.toJson()).toList(),
        1,
      );
      expect(
        repo.unfinishedSessions().map((session) => session.id),
        containsAll([local.id, remote.id]),
      );
      final selected = repo.resumeSession(remote.id);
      expect(selected.index, remote.index);
      expect(selected.stage, SessionStage.feedback);
      expect(repo.sessionById(local.id)!.index, local.index);
      expect(repo.loadSession()!.id, remote.id);
      expect(
        repo.allEvents().where((event) => event.type == 'answer').length,
        2,
      );
      local.draft = 'a local-only partial answer';
      repo.saveSession(local);
      final point = repo.createRestorePoint();
      expect(point.manifest['session_event_ids'], hasLength(2));
      repo.restoreCloudManifest(
        point.manifest,
        confirmed: true,
        pointId: point.id,
      );
      expect(repo.unfinishedSessions(), hasLength(2));
      expect(
        repo
            .unfinishedSessions()
            .singleWhere((session) => session.senseIds.contains('s0'))
            .index,
        local.index,
      );
      expect(
        repo
            .unfinishedSessions()
            .singleWhere((session) => session.senseIds.contains('s0'))
            .draft,
        local.draft,
      );
      expect(repo.loadSession()!.senseIds, ['s1']);
      final backup = await repo.exportBackup();
      final restored = await AppRepository.init(
        '${temp.path}/groups-restored',
        '${temp.path}/groups-restored-media',
        deviceId: 'groups-restored',
        clock: () => now,
      );
      try {
        await restored.restoreBackup(backup, confirmed: true);
        expect(restored.unfinishedSessions(), hasLength(2));
        expect(
          restored
              .unfinishedSessions()
              .singleWhere((session) => session.senseIds.contains('s0'))
              .draft,
          local.draft,
        );
        expect(
          restored
              .unfinishedSessions()
              .singleWhere((session) => session.senseIds.contains('s1'))
              .stage,
          SessionStage.feedback,
        );
        expect(restored.loadSession()!.senseIds, ['s1']);
        expect(
          restored.allEvents().where((event) => event.type == 'answer'),
          hasLength(2),
        );
      } finally {
        restored.close();
      }
    } finally {
      peer.close();
    }
  });

  test('U01/A06: all parallel carryover groups retain their old day without scheduling duplicate new-day tasks', () async {
    final first = repo.createSession(senseId: 's0', directTest: true)!;
    final second = repo.createSession(senseId: 's1', directTest: true)!;
    final originalDay = repo.learningDay;
    repo.close();
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      clock: () => now.add(const Duration(days: 1)),
    );
    repo.ensureTodayPlan();
    expect(
      repo.unfinishedSessions().map((session) => session.id),
      containsAll([first.id, second.id]),
    );
    expect(
      repo.todayTasks().any((task) => ['s0', 's1'].contains(task.senseId)),
      isFalse,
    );
    expect(repo.resumeSession(first.id).learningDay, originalDay);
  });

  test('A08: a cloud point checks old content and word audio for an inactive unfinished group too', () async {
    List<WordEntry> versioned(String version) => List.generate(6, (index) {
      final json = makeWord(index).toJson();
      json['audio_us'] = 'versions/$version/${json['audio_us']}';
      json['audio_uk'] = 'versions/$version/${json['audio_uk']}';
      for (final sense in json['senses'] as List) {
        for (final question in sense['questions'] as List) {
          question['audio'] = 'versions/$version/${question['audio']}';
        }
      }
      return WordEntry.fromJson(json);
    });
    final oldWords = versioned('old-media');
    await repo.loadContent(oldWords, contentVersion: 'old-media');
    await media(oldWords);
    repo.createSession(senseId: 's0', directTest: true);
    final newWords = versioned('new-media');
    await repo.loadContent(newWords, contentVersion: 'new-media');
    await media(newWords);
    repo.createSession(senseId: 's1', directTest: true);
    final point = repo.createRestorePoint();
    expect(
      point.manifest['content_versions'],
      containsAll(['old-media', 'new-media']),
    );
    final missing = File('${repo.contentDir}/versions/old-media/audio/us0.mp3');
    await missing.delete();
    final generation = repo.generationId;
    final count = repo.restorePoints().length;
    expect(
      () => repo.restoreCloudManifest(point.manifest, confirmed: true),
      throwsStateError,
    );
    expect(repo.generationId, generation);
    expect(repo.restorePoints().length, count);
    await missing.writeAsBytes([1]);
    repo.restoreCloudManifest(point.manifest, confirmed: true);
    expect(
      repo.unfinishedSessions().map((session) => session.contentVersion),
      containsAll(['old-media', 'new-media']),
    );
    expect(repo.unfinishedSessions(), hasLength(2));
  });

  test('V11/E02: lookup pronunciation, usage tags and context survive serialization without revoking scoring evidence', () async {
    repo.mergeRemoteEvents(passes(0), 1);
    final entries = repo.words.map((word) => word.toJson()).toList();
    final sense = (entries.first['senses'] as List).first as Map;
    sense['tags'] = ['informal', 'computing'];
    sense['source_sense_id'] = 'source-0';
    sense['version'] = 2;
    sense['pronunciation'] = {
      'ipa_us': '',
      'audio_us': '',
      'ipa_uk': '',
      'audio_uk': '',
    };
    for (final question in sense['questions'] as List) {
      question['context'] = 'saved source context';
    }
    await repo.loadContent(
      entries.map(WordEntry.fromJson).toList(),
      contentVersion: 'metadata',
    );
    expect(repo.sense('s0')!.tags, ['informal', 'computing']);
    expect(repo.sense('s0')!.ipaUs, '');
    expect(repo.sense('s0')!.sourceSenseId, 'source-0');
    expect(repo.sense('s0')!.toJson()['version'], 2);
    expect(repo.sense('s0')!.questions.first.context, 'saved source context');
    expect(repo.progress('s0').initiallyComplete, isTrue);
  });

  test('E02/U05: changed same-version content is rejected before replacing a point dependency', () async {
    final point = repo.createRestorePoint();
    final count = repo.allEvents().length;
    final revised = repo.words.map((word) => word.toJson()).toList();
    final sense = (revised.first['senses'] as List).first as Map;
    sense['definition_zh'] = '另一释义';
    await expectLater(
      repo.loadContent(revised.map(WordEntry.fromJson).toList()),
      throwsFormatException,
    );
    expect(repo.sense('s0')!.definitionZh, '词义0');
    expect(repo.allEvents().length, count);
    expect(repo.restorePoints().single.id, point.id);
  });

  test('D10: a specified urgent sense replaces an unstarted task instead of silently increasing the plan', () {
    repo.setSetting('new_limit', 2, shared: true);
    repo.ensureTodayPlan();
    repo.createSession(senseId: 's5');
    expect(repo.todayTasks().length, 2);
    expect(repo.todayTasks().any((t) => t.senseId == 's5'), isTrue);
  });

  test('D03/D08: known confirmation preserves new and review slots below the daily cap', () async {
    await repo.loadContent(
      // Ten blind confirmations still leave one hundred unseen words.
      List.generate(210, makeWord),
      contentVersion: 'capacity',
    );
    repo.mergeRemoteEvents([
      for (var i = 100; i < 200; i++)
        ...passes(i, day: LearningEngine.dayAfter(repo.learningDay, -1)),
    ], 300);
    repo.ensureTodayPlan();
    expect(repo.stats().todayTasks, 200);
    final session = repo.createBlindTestSession()!;
    completeBlindFixture(repo, session);
    repo.ensureTodayPlan();
    expect(repo.stats().newTasks, 100);
    expect(repo.stats().knownTasks, session.senseIds.length);
    expect(repo.stats().reviewTasks, 100);
    expect(repo.stats().todayTasks, 200 + session.senseIds.length);
  });

  test('E02: deleting a scored question revokes only its evidence and preserves original answers', () async {
    repo.mergeRemoteEvents([...passes(0), ...passes(1)], 6);
    expect(repo.stats().verifiedWords, 2);
    final revised = repo.words.map((w) => w.toJson()).toList();
    final sense = (revised.first['senses'] as List).first as Map;
    (sense['questions'] as List).removeWhere((q) => q['id'] == 'q-0-recall-0');
    await repo.loadContent(
      revised.map((j) => WordEntry.fromJson(j)).toList(),
      contentVersion: '2',
    );
    expect(repo.progress('s0').pendingReview, isTrue);
    expect(repo.progress('s0').initiallyComplete, isFalse);
    expect(repo.progress('s1').initiallyComplete, isTrue);
    expect(
      repo
          .allEvents()
          .singleWhere((e) => e.eventId == 'passed-0-recall')
          .payload['outcome'],
      'independent',
    );
  });

  test('U01/U06: tied UTC session snapshots use device sequence and converge under reversed download', () async {
    final session = repo.createSession(senseId: 's0', directTest: true)!;
    repo.submit(session, session.currentQuestion!.question.answer);
    final expected = repo.loadSession()!.toJson();
    final events = repo.allEvents()
      ..sort((a, b) => a.deviceSeq.compareTo(b.deviceSeq));
    for (final reverse in [false, true]) {
      final peer = await AppRepository.init(
        '${temp.path}/peer-$reverse',
        '${temp.path}/peer-content-$reverse',
        clock: () => now,
      );
      try {
        await peer.loadContent(repo.words);
        peer.mergeRemoteEvents(
          (reverse ? events.reversed : events).map((e) => e.toJson()).toList(),
          1,
        );
        expect(peer.loadSession()!.toJson(), expected);
      } finally {
        peer.close();
      }
    }
  });

  test('A05/A06: the seventh shared learning day qualifies even before seven UTC days elapse', () {
    final firstUtc = DateTime.utc(2026, 10, 1, 15);
    final events = <LearningEvent>[
      for (final kind in QuizKind.values)
        LearningEvent(
          eventId: 'initial-${kind.name}',
          deviceId: 'peer',
          deviceSeq: kind.index + 1,
          generationId: repo.generationId,
          type: 'answer',
          learningDay: '2026-10-01',
          utc: firstUtc,
          payload: {
            'sense_id': 's0',
            'kind': kind.name,
            'outcome': 'independent',
          },
        ),
      for (final day in [2, 8]) ...[
        LearningEvent(
          eventId: 'answer-$day',
          deviceId: 'peer',
          deviceSeq: day * 10,
          generationId: repo.generationId,
          type: 'answer',
          learningDay: '2026-10-${day.toString().padLeft(2, '0')}',
          utc: DateTime.utc(2026, 10, day - 1, 20),
          payload: {
            'sense_id': 's0',
            'kind': 'recall',
            'outcome': 'independent',
          },
        ),
        LearningEvent(
          eventId: 'review-$day',
          deviceId: 'peer',
          deviceSeq: day * 10 + 1,
          generationId: repo.generationId,
          type: 'review_completed',
          learningDay: '2026-10-${day.toString().padLeft(2, '0')}',
          utc: DateTime.utc(2026, 10, day - 1, 20),
          payload: {
            'sense_id': 's0',
            'evidence_ids': ['answer-$day'],
            'required_kinds': ['recall'],
          },
        ),
      ],
    ];
    final progress = LearningEngine.project(
      repo.words,
      events,
      repo.generationId,
    )['s0']!;
    expect(LearningEngine.eligibleNextSense(progress), isTrue);
  });

  test('U05/A08: a missing point media dependency rejects local restore before changing generation or points', () async {
    final point = repo.createRestorePoint();
    await File('${repo.contentDir}/audio/us0.mp3').delete();
    final generation = repo.generationId;
    final points = repo.restorePoints().length;
    expect(
      () => repo.restorePoint(point.id, confirmed: true),
      throwsStateError,
    );
    expect(repo.generationId, generation);
    expect(repo.restorePoints().length, points);
  });

  test('U05/A08: a conflicting backup event cannot overwrite current media or add a pre-restore point', () async {
    repo.createSession(senseId: 's0', directTest: true);
    final archive = ZipDecoder().decodeBytes(await repo.exportBackup());
    final state = jsonMap(
      jsonDecode(utf8.decode(archive.findFile('state.json')!.content)),
    );
    final original = (state['events'] as List).first as Map;
    (original['payload'] as Map)['conflicting_copy'] = true;
    final edited = Archive();
    final hashes = <String, String>{};
    for (final file in archive.files.where((f) => f.name != 'manifest.json')) {
      final bytes = file.name == 'state.json'
          ? utf8.encode(jsonEncode(state))
          : file.name == 'media/audio/us0.mp3'
          ? <int>[9]
          : file.content;
      edited.add(ArchiveFile(file.name, bytes.length, bytes));
      hashes[file.name] = sha256.convert(bytes).toString();
    }
    final manifest = jsonMap(
      jsonDecode(utf8.decode(archive.findFile('manifest.json')!.content)),
    );
    manifest['files'] = hashes;
    final manifestBytes = utf8.encode(jsonEncode(manifest));
    edited.add(
      ArchiveFile('manifest.json', manifestBytes.length, manifestBytes),
    );
    final generation = repo.generationId;
    final points = repo.restorePoints().length;
    await expectLater(
      repo.restoreBackup(ZipEncoder().encode(edited), confirmed: true),
      throwsStateError,
    );
    expect(await File('${repo.contentDir}/audio/us0.mp3').readAsBytes(), [1]);
    expect(repo.generationId, generation);
    expect(repo.restorePoints().length, points);
  });
}
