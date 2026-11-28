import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/data/runtime_revision.dart';
import 'package:shici/domain/models.dart';
import 'package:sqlite3/sqlite3.dart';

import 'domain_repository_test.dart' show makeWord;

void main() {
  late Directory root;
  late AppRepository repo;
  final now = DateTime.utc(2026, 11, 7, 12);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('shici-stamp-cache-');
    repo = await AppRepository.init(
      '${root.path}/db',
      '${root.path}/content',
      deviceId: 'stamp-local',
      clock: () => now,
    );
    await repo.loadContent(
      List.generate(6, makeWord),
      contentVersion: 'stamp-v1',
    );
    expect(await repo.prepareLearningView(), isTrue);
  });

  tearDown(() async {
    repo.close();
    await root.delete(recursive: true);
  });

  test('local stamp fields invalidate while unchanged and transport-only state stays warm', () async {
    final projection = repo.progressMap;
    for (var index = 0; index < 10; index++) {
      expect(repo.learningViewIsCurrent, isTrue);
    }
    repo.mergeRemoteEvents([], 2);
    expect(repo.learningViewIsCurrent, isTrue);
    expect(identical(repo.progressMap, projection), isTrue);

    for (final entry in {
      'generation_id': 'stamp-other-generation',
      'included_event_ids': '["stamp-included-id"]',
      'device_id': 'stamp-new-device',
      'content_version': 'stamp-v1',
    }.entries) {
      final original = repo.db.select('SELECT value FROM meta WHERE key=?', [
        entry.key,
      ]).single['value'];
      // Content is toggled temporarily to a missing edition only for the
      // freshness read; restore its original row before preparing the view.
      final changed = entry.key == 'content_version'
          ? 'stamp-missing'
          : entry.value;
      repo.db.execute('UPDATE meta SET value=? WHERE key=?', [
        changed,
        entry.key,
      ]);
      expect(repo.learningViewIsCurrent, isFalse, reason: entry.key);
      repo.db.execute('UPDATE meta SET value=? WHERE key=?', [
        original,
        entry.key,
      ]);
      expect(await repo.prepareLearningView(), isTrue);
    }
  });

  test(
    'remote restore configuration does not reprepare unchanged learning',
    () async {
      final projection = repo.progressMap;
      final originalEvents = repo.allEvents().map((e) => e.encode()).toList();
      final originalSettings = Map<String, dynamic>.of(repo.sharedSettings);
      final contentRevision = RuntimeRevision.read(repo.db, 'content_plan');
      var cursor = repo.cursor;
      for (final config in <Map<String, dynamic>>[
        {'new_limit': 31, 'review_limit': 52},
        {'review_limit': 52, 'new_limit': 31},
        {'new_limit': 43, 'review_limit': 65},
      ]) {
        final restoreRevision = RuntimeRevision.read(repo.db, 'restore_plan');
        repo.mergeRemoteEvents(
          [],
          ++cursor,
          workspace: {
            'revision': repo.workspaceRevision + 1,
            'active_generation': repo.generationId,
            'config': config,
          },
        );
        expect(RuntimeRevision.read(repo.db, 'content_plan'), contentRevision);
        expect(
          RuntimeRevision.read(repo.db, 'restore_plan'),
          greaterThan(restoreRevision),
        );
        expect(repo.learningViewIsCurrent, isTrue);
        expect(identical(repo.progressMap, projection), isTrue);
        final phases = <String>[];
        expect(
          await repo.prepareLearningView(
            onPreparationTiming: (phase, _) => phases.add(phase),
          ),
          isTrue,
        );
        expect(
          phases,
          isEmpty,
          reason: 'No unchanged history worker is needed.',
        );
        expect(repo.sharedSettings, originalSettings);
        expect(repo.allEvents().map((e) => e.encode()), originalEvents);
      }

      repo.setSetting('new_limit', 12, shared: true);
      expect(repo.learningViewIsCurrent, isFalse);
      expect(await repo.prepareLearningView(), isTrue);
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'stamp-real-answer',
          deviceId: 'stamp-peer',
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
            'feedback_revealed': false,
            'scoring_version': 6,
          },
        ).toJson(),
      ], ++cursor);
      expect(repo.learningViewIsCurrent, isFalse);
      final preparing = repo.prepareLearningView();
      // Foreground sync may finish while the initial history worker is running.
      // Future-restore metadata must not discard that exact learning snapshot.
      repo.mergeRemoteEvents(
        [],
        ++cursor,
        workspace: {
          'revision': repo.workspaceRevision + 1,
          'active_generation': repo.generationId,
          'config': {'new_limit': 43, 'review_limit': 77},
        },
      );
      expect(await preparing, isTrue);
      expect(repo.progress('s0').answers.map((e) => e.eventId), [
        'stamp-real-answer',
      ]);
    },
  );

  test(
    'installed legacy meta triggers upgrade without losing restore fences',
    () async {
      for (final operation in ['insert', 'update', 'delete']) {
        final name = 'runtime_revision_meta_${operation}_content_plan';
        final current =
            repo.db.select(
                  'SELECT sql FROM sqlite_master WHERE type=? AND name=?',
                  ['trigger', name],
                ).single['sql']
                as String;
        final legacy = current.replaceAll(",'remote_workspace_config'", '');
        expect(legacy, isNot(current));
        repo.db.execute('DROP TRIGGER $name');
        repo.db.execute(legacy);
      }
      final before = RuntimeRevision.read(repo.db, 'content_plan');
      // The upgrade must participate in an enclosing import transaction.
      repo.db.execute('BEGIN IMMEDIATE');
      RuntimeRevision.ensureSchema(repo.db);
      expect(
        repo.db
            .select(
              "SELECT count(*) AS n FROM sqlite_master WHERE type='trigger' "
              "AND name LIKE 'runtime_revision_meta_%_content_plan' "
              "AND instr(sql,'remote_workspace_config')>0",
            )
            .single['n'],
        3,
      );
      repo.db.execute('ROLLBACK');
      expect(
        repo.db
            .select(
              "SELECT count(*) AS n FROM sqlite_master WHERE type='trigger' "
              "AND name LIKE 'runtime_revision_meta_%_content_plan' "
              "AND instr(sql,'remote_workspace_config')>0",
            )
            .single['n'],
        0,
      );
      RuntimeRevision.ensureSchema(repo.db);
      final schemaVersion = repo.db
          .select('PRAGMA schema_version')
          .single['schema_version'];
      RuntimeRevision.ensureSchema(repo.db);
      expect(
        repo.db.select('PRAGMA schema_version').single['schema_version'],
        schemaVersion,
        reason: 'An unchanged schema must not recreate triggers on every open.',
      );
      expect(RuntimeRevision.read(repo.db, 'content_plan'), before);
      expect(repo.learningViewIsCurrent, isTrue);
      final restoreBefore = RuntimeRevision.read(repo.db, 'restore_plan');
      repo.mergeRemoteEvents(
        [],
        repo.cursor + 1,
        workspace: {
          'revision': repo.workspaceRevision + 1,
          'active_generation': repo.generationId,
          'config': {'new_limit': 32},
        },
      );
      expect(RuntimeRevision.read(repo.db, 'content_plan'), before);
      expect(
        RuntimeRevision.read(repo.db, 'restore_plan'),
        greaterThan(restoreBefore),
      );
      expect(repo.learningViewIsCurrent, isTrue);
      // Deleting metadata must keep the same distinction, and renaming it to a
      // current-learning key must still invalidate through the NEW-row filter.
      repo.db.execute("DELETE FROM meta WHERE key='remote_workspace_config'");
      expect(RuntimeRevision.read(repo.db, 'content_plan'), before);
      repo.db.execute(
        "INSERT INTO meta VALUES('remote_workspace_config','{}')",
      );
      expect(RuntimeRevision.read(repo.db, 'content_plan'), before);
      repo.db.execute(
        "UPDATE meta SET key='pending_remote_generation' WHERE key='remote_workspace_config'",
      );
      expect(
        RuntimeRevision.read(repo.db, 'content_plan'),
        greaterThan(before),
      );
      expect(repo.learningViewIsCurrent, isFalse);
    },
  );

  test('external restore reusing a revision cannot reuse another scope stamp', () async {
    final archived = LearningEvent(
      eventId: 'stamp-archived-answer',
      deviceId: 'stamp-peer',
      deviceSeq: 1,
      generationId: 'stamp-archived',
      type: 'answer',
      learningDay: repo.learningDay,
      utc: now,
      payload: {
        'word_id': 'w0',
        'sense_id': 's0',
        'kind': 'recall',
        'outcome': 'incorrect',
        'feedback_revealed': false,
        'scoring_version': 6,
      },
    );
    repo.mergeRemoteEvents([archived.toJson()], 3);
    expect(await repo.prepareLearningView(), isTrue);
    expect(repo.progress('s0').answers, isEmpty);
    final revision = RuntimeRevision.read(repo.db, 'content_plan');
    final other = sqlite3.open('${repo.dataDir}/shici.sqlite');
    try {
      other.execute('BEGIN IMMEDIATE');
      other.execute('UPDATE meta SET value=? WHERE key=?', [
        jsonEncode([archived.eventId]),
        'included_event_ids',
      ]);
      // Native replacement may restore a revision already seen by this handle.
      other.execute(
        "UPDATE runtime_state_revision SET revision=? WHERE scope='content_plan'",
        [revision],
      );
      other.execute('COMMIT');
    } finally {
      other.close();
    }
    expect(RuntimeRevision.read(repo.db, 'content_plan'), revision);
    expect(repo.learningViewIsCurrent, isFalse);
    expect(await repo.prepareLearningView(), isTrue);
    expect(repo.progress('s0').answers.map((event) => event.eventId), [
      archived.eventId,
    ]);
  });

  test('failed commit drops a transient stamp before its revision number is reused', () async {
    final revision = RuntimeRevision.read(repo.db, 'content_plan');
    final events = repo.allEvents().map((event) => event.encode()).toList();
    repo.db.execute('''
      CREATE TABLE stamp_parent(id INTEGER PRIMARY KEY);
      CREATE TABLE stamp_child(parent_id INTEGER,
        FOREIGN KEY(parent_id) REFERENCES stamp_parent(id) DEFERRABLE INITIALLY DEFERRED);
      CREATE TRIGGER stamp_deferred_failure AFTER INSERT ON events
      WHEN NEW.type='lookup_revealed' BEGIN
        UPDATE meta SET value='["rolled-back-only"]' WHERE key='included_event_ids';
        INSERT INTO stamp_child VALUES(1);
      END;
    ''');
    // Lookup's preserved-view transaction computes the new stamp before its
    // deferred foreign-key check fails at COMMIT.
    expect(() => repo.registerLookup('w0'), throwsA(isA<SqliteException>()));
    expect(RuntimeRevision.read(repo.db, 'content_plan'), revision);
    expect(repo.allEvents().map((event) => event.encode()), events);
    expect(
      repo.db
          .select("SELECT value FROM meta WHERE key='included_event_ids'")
          .single['value'],
      '[]',
    );
    repo.db.execute('DROP TRIGGER stamp_deferred_failure');
    // Reuse precisely the failed event+metadata transaction's revision without
    // reading the stamp at the intervening rolled-back revision.
    repo.db.execute("INSERT INTO meta VALUES('stamp-neutral-a','1')");
    repo.db.execute("INSERT INTO meta VALUES('stamp-neutral-b','1')");
    expect(RuntimeRevision.read(repo.db, 'content_plan'), revision + 2);
    expect(await repo.prepareLearningView(), isTrue);
    expect(repo.learningViewIsCurrent, isTrue);
  });
}
