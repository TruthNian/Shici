import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/data/runtime_revision.dart';

import 'domain_repository_test.dart' show makeWord;

void main() {
  late Directory root;
  late AppRepository repo;
  final now = DateTime.utc(2026, 11, 21, 12);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('shici-local-preferences-');
    repo = await AppRepository.init(
      '${root.path}/db',
      '${root.path}/content',
      deviceId: 'local-preferences',
      clock: () => now,
    );
    await repo.loadContent([makeWord(0)], contentVersion: 'preferences-v1');
    expect(await repo.prepareLearningView(), isTrue);
  });

  tearDown(() async {
    repo.close();
    await root.delete(recursive: true);
  });

  int revision(String scope) => RuntimeRevision.read(repo.db, scope);

  Map<String, String> settingTriggers(String scope) => {
    for (final row in repo.db.select(
      "SELECT name,sql FROM sqlite_master WHERE type='trigger' "
      "AND name LIKE 'runtime_revision_settings_%_$scope' ORDER BY name",
    ))
      row['name'] as String: row['sql'] as String,
  };

  test(
    'local theme and accent preserve the prepared view and restore fences',
    () async {
      final content = revision('content_plan');
      final projection = repo.progressMap;
      final events = repo.allEvents().map((event) => event.encode()).toList();
      for (final key in ['theme', 'accent']) {
        var restore = revision('restore_plan');
        repo.setSetting(key, key == 'theme' ? 'dark' : 'uk');
        expect(revision('content_plan'), content);
        expect(revision('restore_plan'), restore + 1);
        expect(repo.learningViewIsCurrent, isTrue);

        restore = revision('restore_plan');
        repo.db.execute('DELETE FROM settings WHERE key=? AND shared=0', [key]);
        expect(revision('content_plan'), content);
        expect(revision('restore_plan'), restore + 1);
        expect(repo.learningViewIsCurrent, isTrue);

        restore = revision('restore_plan');
        repo.setSetting(key, key == 'theme' ? 'light' : 'us');
        expect(revision('content_plan'), content);
        expect(revision('restore_plan'), restore + 1);
        expect(repo.learningViewIsCurrent, isTrue);
      }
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
        reason: 'Preferences must not run a history worker.',
      );
      expect(identical(repo.progressMap, projection), isTrue);
      expect(repo.allEvents().map((event) => event.encode()), events);
    },
  );

  test(
    'preference changes cannot discard an in-flight learning snapshot',
    () async {
      repo.setSetting('new_limit', 12, shared: true);
      expect(repo.learningViewIsCurrent, isFalse);
      final preparing = repo.prepareLearningView();
      repo.setSetting('theme', 'dark');
      repo.setSetting('accent', 'uk');
      expect(await preparing, isTrue);
      expect(repo.learningViewIsCurrent, isTrue);
      expect(repo.sharedSettings['new_limit'], 12);
      expect(repo.localSettings['accent'], 'uk');
    },
  );

  test('shared preferences, plan settings and both UPDATE sides invalidate', () {
    void changesLearning(String sql, [List<Object?> arguments = const []]) {
      final content = revision('content_plan');
      final restore = revision('restore_plan');
      repo.db.execute(sql, arguments);
      expect(revision('content_plan'), content + 1, reason: sql);
      expect(revision('restore_plan'), restore + 1, reason: sql);
    }

    for (final (key, shared) in [
      ('theme', 1),
      ('accent', 1),
      ('group_size', 0),
      ('other-local-setting', 0),
    ]) {
      changesLearning('INSERT INTO settings VALUES(?,?,?)', [key, shared, '1']);
      changesLearning('UPDATE settings SET json=? WHERE key=? AND shared=?', [
        '2',
        key,
        shared,
      ]);
      changesLearning('DELETE FROM settings WHERE key=? AND shared=?', [
        key,
        shared,
      ]);
    }
    for (final key in [
      'new_limit',
      'review_limit',
      'group_size',
      'learning_timezone',
      'day_start_hour',
      'learning_day_config_version',
    ]) {
      changesLearning('UPDATE settings SET json=? WHERE key=? AND shared=1', [
        '999',
        key,
      ]);
    }

    // OLD relevance protects changes into the exempt set; NEW relevance
    // protects changes out of it, including changes to local/shared scope.
    changesLearning(
      "UPDATE settings SET shared=1 WHERE key='theme' AND shared=0",
    );
    changesLearning(
      "UPDATE settings SET shared=0 WHERE key='theme' AND shared=1",
    );
    changesLearning(
      "UPDATE settings SET key='learning-input' WHERE key='theme' AND shared=0",
    );
    changesLearning(
      "UPDATE settings SET key='theme' WHERE key='learning-input' AND shared=0",
    );

    final content = revision('content_plan');
    final restore = revision('restore_plan');
    repo.db.execute("DELETE FROM settings WHERE key='accent' AND shared=0");
    repo.db.execute(
      "UPDATE settings SET key='accent' WHERE key='theme' AND shared=0",
    );
    expect(revision('content_plan'), content);
    expect(revision('restore_plan'), restore + 2);
  });

  test(
    'legacy preference triggers upgrade atomically and stay stable on reopen',
    () {
      final expected = settingTriggers('content_plan');
      final restoreTriggers = settingTriggers('restore_plan');
      for (final entry in expected.entries) {
        var legacy = entry.value;
        for (final row in ['OLD', 'NEW']) {
          legacy = legacy.replaceAll(
            " AND NOT ($row.shared=0 AND $row.key IN ('theme','accent'))",
            '',
          );
        }
        expect(legacy, isNot(entry.value));
        repo.db.execute('DROP TRIGGER ${entry.key}');
        repo.db.execute(legacy);
      }
      final legacyTriggers = settingTriggers('content_plan');
      final content = revision('content_plan');
      final restore = revision('restore_plan');
      repo.db.execute('BEGIN IMMEDIATE');
      RuntimeRevision.ensureSchema(repo.db);
      expect(settingTriggers('content_plan'), expected);
      expect(settingTriggers('restore_plan'), restoreTriggers);
      repo.db.execute('ROLLBACK');
      expect(settingTriggers('content_plan'), legacyTriggers);
      expect(settingTriggers('restore_plan'), restoreTriggers);

      RuntimeRevision.ensureSchema(repo.db);
      expect(settingTriggers('content_plan'), expected);
      expect(revision('content_plan'), content);
      expect(revision('restore_plan'), restore);
      final schema = repo.db
          .select('PRAGMA schema_version')
          .single['schema_version'];
      RuntimeRevision.ensureSchema(repo.db);
      expect(
        repo.db.select('PRAGMA schema_version').single['schema_version'],
        schema,
      );
      expect(settingTriggers('restore_plan'), restoreTriggers);

      repo.setSetting('theme', 'dark');
      expect(revision('content_plan'), content);
      expect(revision('restore_plan'), restore + 1);
      expect(repo.learningViewIsCurrent, isTrue);
    },
  );
}
