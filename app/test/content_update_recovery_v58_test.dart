import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

List<WordEntry> _edition(String senseId) {
  final word = makeWord(0).toJson();
  final sense = jsonMap((word['senses'] as List).single);
  word['senses'] = [
    {
      ...sense,
      'id': senseId,
      'pos': 'noun',
      'definition_en': 'a stable meaning',
    },
  ];
  return [WordEntry.fromJson(word), makeWord(1), makeWord(2)];
}

LearningEvent _oldAnswer(AppRepository repo, String sourceVersion) =>
    LearningEvent(
      eventId: 'late-old-answer',
      deviceId: 'old-peer',
      deviceSeq: 1,
      generationId: repo.generationId,
      type: 'answer',
      utc: DateTime.utc(2026, 11, 19, 2),
      learningDay: repo.learningDay,
      payload: {
        'word_id': 'w0',
        'sense_id': 'old',
        'question_id': 'q-0-recall-0',
        'question_version': 1,
        'content_version': sourceVersion,
        'kind': 'recall',
        'raw_answer': 'word0',
        'outcome': 'independent',
        'feedback_revealed': false,
      },
    );

void main() {
  late Directory temp;
  late AppRepository repo;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-content-recovery-v58-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'content-recovery-v58',
      clock: () => DateTime.utc(2026, 11, 20, 3),
    );
  });

  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  test('fresh full content ignores historical sources without publishing migrations', () async {
    await repo.loadContent(
      _edition('new'),
      contentVersion: 'full-v3',
      senseMigrations: {
        'old': ['new'],
        'skipped': ['new'],
      },
    );
    expect(repo.contentVersion, 'full-v3');
    expect(
      repo.allEvents().where((event) => event.type == 'content_migration'),
      isEmpty,
    );
  });

  test(
    'skipped sources do not turn a preserved local rename into a merge barrier',
    () async {
      await repo.loadContent(_edition('old'), contentVersion: 'source-v1');
      await installFixtureMedia(repo);
      await repo.loadContent(
        _edition('new'),
        contentVersion: 'full-v3',
        senseMigrations: {
          'old': ['new'],
          'skipped': ['new'],
        },
      );
      final migration = repo.allEvents().singleWhere(
        (event) => event.type == 'content_migration',
      );
      expect(migration.payload['sense_map'], {
        'old': ['new'],
      });
      expect(migration.payload['preserve_sense_ids'], ['old']);
      expect(migration.payload['verify_sense_ids'], isEmpty);
      expect(repo.sense('old')!.id, 'new');
    },
  );

  test('even unused migration declarations require valid targets on fresh and same-current imports', () async {
    await expectLater(
      repo.loadContent(
        _edition('new'),
        contentVersion: 'full-v3',
        senseMigrations: {
          'unknown': ['missing'],
        },
      ),
      throwsA(isA<FormatException>()),
    );
    await repo.loadContent(_edition('new'), contentVersion: 'full-v3');
    await expectLater(
      repo.loadContent(
        _edition('new'),
        contentVersion: 'full-v3',
        senseMigrations: {
          'unknown': ['missing'],
        },
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test(
    'a learned current source still requires migration or explicit retirement',
    () async {
      await repo.loadContent(_edition('old'), contentVersion: 'source-v1');
      final answer = _oldAnswer(repo, 'source-v1');
      repo.mergeRemoteEvents([answer.toJson()], 1);
      await expectLater(
        repo.loadContent(_edition('new'), contentVersion: 'full-v3'),
        throwsA(isA<FormatException>()),
      );
      expect(repo.contentVersion, 'source-v1');
      expect(repo.answerById(answer.eventId)!.encode(), answer.encode());
    },
  );

  test('same-current repair migrates a late historical source using its frozen word identity once', () async {
    await repo.loadContent(_edition('old'), contentVersion: 'source-v1');
    await installFixtureMedia(repo);
    await repo.loadContent(_edition('new'), contentVersion: 'full-v3');
    final answer = _oldAnswer(repo, 'source-v1');
    repo.mergeRemoteEvents([answer.toJson()], 1);
    await expectLater(
      repo.loadContent(
        _edition('new'),
        contentVersion: 'full-v3',
        senseMigrations: {
          'old': ['s1'],
        },
      ),
      throwsA(isA<FormatException>()),
    );
    final migrations = {
      'old': ['new'],
      'skipped': ['new'],
    };
    await repo.loadContent(
      _edition('new'),
      contentVersion: 'full-v3',
      senseMigrations: migrations,
    );
    final migration = repo.allEvents().singleWhere(
      (event) => event.type == 'content_migration',
    );
    expect(migration.payload['sense_map'], {
      'old': ['new'],
    });
    expect(migration.payload['preserve_sense_ids'], ['old']);
    expect(repo.sense('old')!.id, 'new');
    expect(repo.answerById(answer.eventId)!.encode(), answer.encode());
    await repo.loadContent(
      _edition('new'),
      contentVersion: 'full-v3',
      senseMigrations: migrations,
    );
    expect(
      repo.allEvents().where((event) => event.type == 'content_migration'),
      hasLength(1),
    );
  });

  test(
    'staged file commit publishes only the prepared applicable migrations',
    () async {
      await repo.loadContent(_edition('old'), contentVersion: 'source-v1');
      await installFixtureMedia(repo);
      final source = File('${temp.path}/full-v3-words.json');
      await source.writeAsString(
        jsonEncode(_edition('new').map((word) => word.toJson()).toList()),
      );
      await repo.loadContentFile(
        source.path,
        contentVersion: 'full-v3',
        senseMigrations: {
          'old': ['new'],
          'skipped': ['new'],
        },
      );
      final migration = repo.allEvents().singleWhere(
        (event) => event.type == 'content_migration',
      );
      expect(migration.payload['sense_map'], {
        'old': ['new'],
      });
      expect(migration.payload['preserve_sense_ids'], ['old']);
      expect(migration.payload['verify_sense_ids'], isEmpty);
    },
  );

  test('a repeated split is deduplicated within its edition and reconsidered for a new edition', () async {
    await repo.loadContent(_edition('old'), contentVersion: 'source-v1');
    await installFixtureMedia(repo);
    repo.mergeRemoteEvents([_oldAnswer(repo, 'source-v1').toJson()], 1);
    List<WordEntry> splitEdition(String definition) {
      final words = _edition('old');
      final word = words.first.toJson();
      final source = words.first.senses.single.toJson();
      word['senses'] = [
        source,
        {
          ...source,
          'id': 'split',
          'definition_en': definition,
          'questions': [
            for (final question in source['questions'] as List)
              {...jsonMap(question), 'id': '${jsonMap(question)['id']}-split'},
          ],
        },
      ];
      return [WordEntry.fromJson(word), ...words.skip(1)];
    }

    final migrations = {
      'old': ['old', 'split'],
    };
    final split = splitEdition('a distinct split meaning');
    await repo.loadContent(
      split,
      contentVersion: 'split-v2',
      senseMigrations: migrations,
    );
    await repo.loadContent(
      split,
      contentVersion: 'split-v2',
      senseMigrations: migrations,
    );
    expect(
      repo.allEvents().where((event) => event.type == 'content_migration'),
      hasLength(1),
    );
    await repo.loadContent(
      splitEdition('a corrected distinct split meaning'),
      contentVersion: 'split-v3',
      senseMigrations: migrations,
    );
    final events = repo
        .allEvents()
        .where((event) => event.type == 'content_migration')
        .toList();
    expect(events, hasLength(2));
    expect(
      events.last.payload['verify_sense_ids'],
      containsAll(['old', 'split']),
    );
  });
}
