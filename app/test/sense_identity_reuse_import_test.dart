import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/content_index.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord;

WordEntry editionWord(
  String senseId, {
  String definitionZh = '原来的常用义',
  String definitionEn = 'the original common meaning',
  String pos = 'noun',
  String lemma = 'word0',
}) {
  final original = makeWord(0).toJson();
  original['lemma'] = lemma;
  original['senses'] = [
    {
      ...jsonMap((original['senses'] as List).single),
      'id': senseId,
      'pos': pos,
      'definition_en': definitionEn,
      'definition_zh': definitionZh,
    },
  ];
  return WordEntry.fromJson(original);
}

void main() {
  late Directory temp;
  late AppRepository repo;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-stable-sense-id-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'identity-writer',
      clock: () => DateTime.utc(2026, 11, 5, 9),
    );
  });

  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  Future<void> load(WordEntry first, String version, {String? previousId}) =>
      repo.loadContent(
        [first, makeWord(1), makeWord(2)],
        contentVersion: version,
        senseMigrations: previousId == null
            ? const {}
            : {
                previousId: [first.senses.single.id],
              },
      );

  test(
    'the real import writer rejects a changed meaning reusing a migrated ID',
    () async {
      await load(editionWord('a'), 'v1');
      await load(editionWord('b'), 'v2', previousId: 'a');
      await load(
        editionWord('c', definitionZh: '完全不同的新义'),
        'v3',
        previousId: 'b',
      );
      final before = repo.allEvents().map((e) => e.encode()).toList();
      await expectLater(
        load(editionWord('a', definitionZh: '完全不同的新义'), 'v4', previousId: 'c'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('新编号'),
          ),
        ),
      );
      expect(repo.contentVersion, 'v3');
      expect(repo.sense('c')!.definitionZh, '完全不同的新义');
      expect(repo.allEvents().map((e) => e.encode()).toList(), before);
    },
  );

  test(
    'the staged import writer enforces the same identity contract',
    () async {
      await load(editionWord('a'), 'v1');
      await load(editionWord('b'), 'v2', previousId: 'a');
      final source = File('${temp.path}/reused.json');
      await source.writeAsString(
        jsonEncode([
          editionWord('a', definitionZh: '不同的新义').toJson(),
          makeWord(1).toJson(),
          makeWord(2).toJson(),
        ]),
      );
      await expectLater(
        repo.loadContentFile(
          source.path,
          contentVersion: 'staged-v3',
          senseMigrations: {
            'b': ['a'],
          },
        ),
        throwsA(isA<FormatException>()),
      );
      expect(repo.contentVersion, 'v2');
    },
  );

  test('an identical migrated meaning may return under the same ID', () async {
    await load(editionWord('a'), 'v1');
    await load(editionWord('b'), 'v2', previousId: 'a');
    await load(editionWord('a'), 'v3', previousId: 'b');
    expect(repo.contentVersion, 'v3');
  });

  test(
    'a corrected meaning can return without matching its obsolete wording',
    () async {
      await load(editionWord('a'), 'v1');
      final corrected = editionWord('a', definitionZh: '纠正后的常用义');
      await load(corrected, 'v2');
      await load(
        editionWord('b', definitionZh: '纠正后的常用义'),
        'v3',
        previousId: 'a',
      );
      await load(corrected, 'v4', previousId: 'b');
      expect(repo.contentVersion, 'v4');
    },
  );

  test(
    'a preserved meaning from an explicit edition rollback can return',
    () async {
      final original = editionWord('a');
      await load(original, 'v1');
      await load(editionWord('a', definitionZh: '纠正后的常用义'), 'v2');
      await load(original, 'v1');
      await load(editionWord('b'), 'v3', previousId: 'a');
      await load(original, 'v4', previousId: 'b');
      expect(repo.contentVersion, 'v4');
    },
  );

  test('one package cannot move an identity away and reuse its slot for another meaning', () async {
    WordEntry combined(String firstId, String secondId) {
      final first = editionWord(firstId).toJson();
      final second = editionWord(
        secondId,
        definitionZh: '另一种含义',
      ).senses.single.toJson();
      second['questions'] = [
        for (final question in second['questions'] as List)
          {...jsonMap(question), 'id': '${jsonMap(question)['id']}-second'},
      ];
      first['senses'] = [...first['senses'] as List, second];
      return WordEntry.fromJson(first);
    }

    await load(combined('a', 'b'), 'v1');
    await expectLater(
      repo.loadContent(
        [combined('b', 'c'), makeWord(1), makeWord(2)],
        contentVersion: 'v2',
        senseMigrations: {
          'a': ['b'],
          'b': ['c'],
        },
      ),
      throwsA(isA<FormatException>()),
    );
    expect(repo.contentVersion, 'v1');
  });

  test(
    'an ordinary in-place definition correction keeps its response-review path',
    () async {
      await load(editionWord('a'), 'v1');
      await load(editionWord('a', definitionZh: '经纠正的常用义'), 'v2');
      expect(repo.contentVersion, 'v2');
      expect(repo.sense('a')!.definitionZh, '经纠正的常用义');
    },
  );

  for (final byWord in [false, true]) {
    test(
      'retired ${byWord ? 'word' : 'sense'} IDs cannot be reused for a new meaning',
      () async {
        await load(editionWord('a'), 'v1');
        await repo.loadContent(
          [makeWord(1), makeWord(2)],
          contentVersion: 'retired',
          retiredSenseIds: byWord ? const {} : {'a'},
          retiredWordIds: byWord ? {'w0'} : const {},
        );
        await expectLater(
          load(editionWord('a', definitionZh: '不同的新义'), 'v3'),
          throwsA(isA<FormatException>()),
        );
        expect(repo.contentVersion, 'retired');
      },
    );
  }

  test('retained per-word indexes prove an identical retired meaning without decoding legacy editions', () async {
    await load(editionWord('a'), 'v1');
    ContentIndex.store(repo.db, 'v1', '{}', repo.words);
    await repo.loadContent(
      [makeWord(1), makeWord(2)],
      contentVersion: 'retired',
      retiredSenseIds: {'a'},
    );
    await load(editionWord('a'), 'v3');
    expect(repo.contentVersion, 'v3');
  });

  test(
    'a retired word can return with a fresh ID for a different meaning',
    () async {
      await load(editionWord('a'), 'v1');
      await repo.loadContent(
        [makeWord(1), makeWord(2)],
        contentVersion: 'retired',
        retiredWordIds: {'w0'},
      );
      await load(editionWord('fresh', definitionZh: '另一个常用义项'), 'v3');
      expect(repo.contentVersion, 'v3');
      expect(repo.sense('fresh')!.definitionZh, '另一个常用义项');
    },
  );

  test(
    'an existing immutable edition remains available for rollback',
    () async {
      final original = editionWord('a');
      await load(original, 'v1');
      await load(
        editionWord('b', definitionZh: '不同的新义'),
        'v2',
        previousId: 'a',
      );
      await load(original, 'v1', previousId: 'b');
      expect(repo.contentVersion, 'v1');
      expect(
        repo.sense('a')!.definitionZh,
        original.senses.single.definitionZh,
      );
    },
  );

  test(
    'brand new vocabulary is not blocked by unrelated retired identities',
    () async {
      await load(editionWord('a'), 'v1');
      await load(editionWord('b'), 'v2', previousId: 'a');
      await load(
        editionWord('fresh', definitionZh: '全新的有用义项'),
        'v3',
        previousId: 'b',
      );
      expect(repo.contentVersion, 'v3');
    },
  );
}
