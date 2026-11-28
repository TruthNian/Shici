import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/legacy_feedback_index.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Database db;
  setUp(() {
    db = sqlite3.openInMemory();
    db.execute('''
      CREATE TABLE events(event_id TEXT PRIMARY KEY,generation_id TEXT,
        type TEXT,occurred_at TEXT,json TEXT);
      CREATE INDEX events_type_order ON events(type,occurred_at,event_id);
    ''');
    LegacyFeedbackIndex.ensureSchema(db);
  });
  tearDown(() => db.close());

  void event(
    String id,
    String type,
    Map<String, dynamic> payload, {
    String generation = 'current',
  }) {
    db.execute('INSERT INTO events VALUES(?,?,?,?,?)', [
      id,
      generation,
      type,
      '2026-11-13T00:00:00Z',
      jsonEncode({'payload': payload}),
    ]);
  }

  const oldAnswer = {
    'kind': 'meaning',
    'outcome': 'independent',
    'scoring_version': 1,
  };
  bool pending(List<String> included) =>
      db.select(LegacyFeedbackIndex.pendingQuery, [
        'current',
        jsonEncode(included),
        'current',
        jsonEncode(included),
        't03-feedback-spacing-v2',
      ]).isNotEmpty;

  test('repair guard keeps generation inclusion, NULL IDs and modern evidence distinct', () {
    event('modern', 'answer', {...oldAnswer, 'scoring_version': 3});
    event('recall', 'answer', {...oldAnswer, 'kind': 'recall'});
    event('archived', 'answer', oldAnswer, generation: 'older');
    event('active', 'answer', oldAnswer);
    event('included', 'answer', oldAnswer, generation: 'older');
    event('nullable-fix', 'evidence_correction', {
      'repair_id': 't03-feedback-spacing-v2',
      'event_ids': [null, 'unknown'],
    });
    expect(
      pending(['included']),
      isTrue,
      reason: 'A NULL in one repair cannot hide a still-unrepaired answer',
    );
    event('active-fix', 'evidence_correction', {
      'repair_id': 't03-feedback-spacing-v2',
      'event_ids': ['active'],
    });
    expect(pending(['included']), isTrue);
    event('imported-fix', 'evidence_correction', {
      'repair_id': 't03-feedback-spacing-v2',
      'event_ids': ['included'],
    }, generation: 'older');
    expect(
      pending(['included']),
      isTrue,
      reason: 'An excluded archived correction cannot change active evidence',
    );
    expect(pending(['included', 'imported-fix']), isFalse);
    expect(
      pending([]),
      isFalse,
      reason:
          'Modern answers and unrelated archived/recall answers need no repair',
    );
  });

  test(
    'startup guard uses only legacy candidates and folds correction IDs once',
    () {
      for (var i = 0; i < 400; i++) {
        event('modern-$i', 'answer', {...oldAnswer, 'scoring_version': 3});
      }
      event('legacy', 'answer', oldAnswer);
      event('fixed', 'evidence_correction', {
        'repair_id': 't03-feedback-spacing-v2',
        'event_ids': ['legacy'],
      });
      final plan = db.select(
        'EXPLAIN QUERY PLAN ${LegacyFeedbackIndex.pendingQuery}',
        ['current', '[]', 'current', '[]', 't03-feedback-spacing-v2'],
      );
      final details = plan.map((row) => row['detail'].toString()).join('\n');
      expect(details, contains('events_legacy_feedback_candidates'));
      expect(
        details,
        isNot(contains('CORRELATED')),
        reason: 'The repair array must not be reparsed for every old answer',
      );
      expect(pending([]), isFalse);
    },
  );
}
