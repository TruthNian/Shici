import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/content_index.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord;

void main() {
  test('historical word identity checks use covering metadata and reject stale indexed content', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-version-identity-',
    );
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
    );
    var closed = false;
    try {
      final word = makeWord(0);
      const version = 'historical-large-row';
      // The failure depends on an overflow row and its query plan, not on
      // repeatedly parsing tens of megabytes of otherwise unused padding.
      final historicalSource = jsonEncode([
        {
          ...word.toJson(),
          'modules': {'history': '旧版大词库内容' * 4096},
        },
      ]);
      final pageSize =
          repo.db.select('PRAGMA page_size').single['page_size'] as int;
      expect(utf8.encode(historicalSource).length, greaterThan(pageSize * 3));
      repo.db.execute('INSERT INTO content_versions VALUES(?,?,?)', [
        version,
        historicalSource,
        '2026-10-01T00:00:00.000Z',
      ]);
      ContentIndex.store(repo.db, version, '{}', [word]);
      // Simulate a profile created by earlier releases. Startup upgrades only
      // the access path; the old content row and imported-at remain unchanged.
      repo.db.execute('DROP INDEX content_versions_identity');
      repo.close();
      closed = true;
      final reopened = await AppRepository.init(
        '${temp.path}/data',
        '${temp.path}/content',
      );
      try {
        const query = '''SELECT w.json FROM content_index_senses s
          JOIN content_index_words w ON w.version=s.version AND w.word_id=s.word_id
          JOIN content_index_sources i ON i.version=s.version
          JOIN content_versions c ON c.version=s.version
          WHERE s.version=? AND s.sense_id=? AND i.source_imported_at=c.imported_at''';
        final plan = reopened.db.select('EXPLAIN QUERY PLAN $query', [
          version,
          's0',
        ]);
        expect(
          plan.any(
            (row) => (row['detail'] as String).contains(
              'COVERING INDEX content_versions_identity',
            ),
          ),
          isTrue,
          reason: 'The immutable edition JSON can be 100 MB; a word lookup must not traverse its overflow row to read imported_at.',
        );
        expect(
          ContentIndex.readWordForSense(reopened.db, version, 's0')!.lemma,
          word.lemma,
        );
        final indexedBatch = ContentIndex.readWordsForSenses(
          reopened.db,
          version,
          {'s0', 'missing'},
        );
        expect(
          indexedBatch['s0']!.toJson(),
          ContentIndex.readWordForSense(reopened.db, version, 's0')!.toJson(),
        );
        expect(indexedBatch.containsKey('missing'), isTrue);
        expect(indexedBatch['missing'], isNull);
        final stale = WordEntry.fromJson({
          ...word.toJson(),
          'lemma': 'stale-index',
        });
        reopened.db.execute(
          'UPDATE content_index_words SET json=? WHERE version=? AND word_id=?',
          [jsonEncode(stale.toJson()), version, word.id],
        );
        reopened.db.execute(
          'UPDATE content_versions SET imported_at=? WHERE version=?',
          ['2026-10-02T00:00:00.000Z', version],
        );
        expect(reopened.db.select(query, [version, 's0']), isEmpty);
        expect(
          ContentIndex.readWordForSense(reopened.db, version, 's0')!.lemma,
          word.lemma,
          reason: 'A faster index must retain the existing source-identity guard and fall back to the authoritative edition.',
        );
        final staleBatch = ContentIndex.readWordsForSenses(
          reopened.db,
          version,
          {'s0', 'missing'},
        );
        expect(
          staleBatch['s0']!.toJson(),
          ContentIndex.readWordForSense(reopened.db, version, 's0')!.toJson(),
        );
        expect(staleBatch['missing'], isNull);
      } finally {
        reopened.close();
      }
    } finally {
      if (!closed) repo.close();
      await temp.delete(recursive: true);
    }
  });

  test('one audit resolves repeated legacy responses once and caches missing sources', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-review-working-set-',
    );
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
    );
    try {
      final words = List.generate(6, makeWord);
      await repo.loadContent(words, contentVersion: 'current-indexed');
      repo.db.execute('INSERT INTO content_versions VALUES(?,?,?)', [
        'old-legacy',
        jsonEncode(words.map((word) => word.toJson()).toList()),
        '2026-10-01T00:00:00.000Z',
      ]);
      repo.mergeRemoteEvents([
        for (var i = 0; i < 12; i++)
          LearningEvent(
            eventId: 'old-answer-$i',
            deviceId: 'old-peer',
            deviceSeq: i + 1,
            generationId: repo.generationId,
            type: 'answer',
            utc: DateTime.utc(2026, 10, 1).add(Duration(seconds: i)),
            learningDay: '2026-10-01',
            payload: {
              'content_version': i.isEven ? 'old-legacy' : 'absent-edition',
              'sense_id': 's${i % 3}',
              'word_id': 'w${i % 3}',
              'question_id': 'q-${i % 3}-recall-0',
              'kind': 'recall',
              'raw_answer': 'word${i % 3}',
              'outcome': 'independent',
            },
          ).toJson(),
      ], 1);
      final source = File('${temp.path}/words.json');
      await source.writeAsString(
        jsonEncode(words.map((word) => word.toJson()).toList()),
      );
      final timing = <String, int>{};
      await repo.loadContentFile(
        source.path,
        contentVersion: 'new-edition',
        onImportTiming: (phase, elapsed) =>
            timing[phase] = elapsed.inMilliseconds,
      );
      expect(
        timing['worker_review_batch_legacy_sql_calls_count'],
        2,
        reason: 'Each of the two requested historical editions is scanned at most once.',
      );
      expect(timing['worker_review_legacy_word_sql_calls_count'] ?? 0, 0);
      expect(timing['worker_review_import_source_cache_calls_count'], 6);
      expect(timing['worker_review_import_source_absent_calls_count'], 6);
      expect(
        repo.db
            .select("SELECT count(*) AS n FROM events WHERE type='answer'")
            .single['n'],
        12,
      );
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });
}
