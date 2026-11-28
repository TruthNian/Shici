import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/platform/local_restore_snapshot.dart';
import 'package:sqlite3/sqlite3.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late AppRepository repo;
  late DateTime now;
  var closed = false;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-daily-worker-');
    now = DateTime.utc(2026, 10, 20, 5);
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      clock: () => now,
    );
    closed = false;
    await repo.loadContent([makeWord(0)], contentVersion: 'daily-worker-v1');
    await installFixtureMedia(repo);
    repo.ensureTodayPlan();
  });
  tearDown(() async {
    if (!closed) repo.close();
    await temp.delete(recursive: true);
  });

  test(
    'daily worker shares one flight and retains the content hash contract',
    () async {
      final originalRows = repo.db
          .select('SELECT * FROM events ORDER BY event_id')
          .map((row) => Map<String, dynamic>.from(row))
          .toList();
      final expectedHash = sha256
          .convert(
            utf8.encode(
              jsonEncode(repo.words.map((word) => word.toJson()).toList()),
            ),
          )
          .toString();
      final projection = repo.progressMap;
      final viewRevision = repo.viewRevision;
      final future = repo.automaticRestorePoint();
      expect(identical(future, repo.automaticRestorePoint()), isTrue);
      await future;
      final daily = repo
          .restorePoints()
          .where((point) => point.reason == 'daily')
          .toList();
      expect(daily, hasLength(1));
      expect(daily.single.manifest['content_sha256'], expectedHash);
      expect(identical(repo.progressMap, projection), isTrue);
      expect(repo.viewRevision, viewRevision);
      final ids = originalRows.map((row) => row['event_id']).toSet();
      expect(
        repo.db
            .select('SELECT * FROM events ORDER BY event_id')
            .where((row) => ids.contains(row['event_id']))
            .map((row) => Map<String, dynamic>.from(row))
            .toList(),
        originalRows,
      );
      await repo.automaticRestorePoint();
      expect(
        repo.restorePoints().where((point) => point.reason == 'daily'),
        hasLength(1),
      );
      final original = repo.allEvents().lastWhere(
        (e) => e.type == 'restore_point',
      );
      repo.mergeRemoteEvents([
        {
          ...original.toJson(),
          'event_id': 'peer-restore-point',
          'device_id': 'peer',
          'device_seq': 1,
        },
      ], repo.cursor + 1);
      expect(identical(repo.progressMap, projection), isTrue);
      expect(repo.viewRevision, viewRevision);
    },
  );

  test(
    'denied daily permission makes no write and legacy retry stays compatible',
    () async {
      final windows = <bool>[];
      repo.onWriteWindowChanged = windows.add;
      final eventCount = repo.allEvents().length;
      final pendingCount = repo.pendingCount;
      var permissionChecks = 0;
      await repo.automaticRestorePoint(
        canCommit: () {
          permissionChecks++;
          return false;
        },
      );
      expect(permissionChecks, 1);
      expect(windows, isEmpty);
      expect(repo.restorePoints(), isEmpty);
      expect(repo.allEvents(), hasLength(eventCount));
      expect(repo.pendingCount, pendingCount);
      expect(
        repo.db.select("SELECT value FROM meta WHERE key='daily_backup_day'"),
        isEmpty,
      );

      // Existing callers do not need an admission callback.
      await repo.automaticRestorePoint();
      expect(windows, [true, false]);
      expect(
        repo.restorePoints().where((point) => point.reason == 'daily'),
        hasLength(1),
      );
    },
  );

  test(
    'revoked permission discards a preparing daily point and can retry',
    () async {
      final windows = <bool>[];
      repo.onWriteWindowChanged = windows.add;
      final eventCount = repo.allEvents().length;
      final pendingCount = repo.pendingCount;
      var allowed = true;
      var permissionChecks = 0;
      bool canCommit() {
        permissionChecks++;
        return allowed;
      }

      // Hold the real preparation connection at its read, then revoke admission
      // after the worker has been launched. No synthetic worker replaces it.
      repo.db.execute('PRAGMA journal_mode=DELETE');
      repo.db.execute('BEGIN EXCLUSIVE');
      final pending = repo.automaticRestorePoint(canCommit: canCommit);
      expect(identical(pending, repo.automaticRestorePoint()), isTrue);
      try {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(permissionChecks, greaterThanOrEqualTo(2));
        expect(windows, isEmpty);
        allowed = false;
      } finally {
        repo.db.execute('COMMIT');
      }
      await pending;
      expect(permissionChecks, greaterThanOrEqualTo(3));
      expect(windows, isEmpty);
      expect(repo.restorePoints(), isEmpty);
      expect(repo.allEvents(), hasLength(eventCount));
      expect(repo.pendingCount, pendingCount);
      expect(
        repo.db.select("SELECT value FROM meta WHERE key='daily_backup_day'"),
        isEmpty,
      );

      allowed = true;
      await repo.automaticRestorePoint(canCommit: canCommit);
      await repo.automaticRestorePoint(canCommit: canCommit);
      expect(windows, [true, false]);
      expect(
        repo.restorePoints().where((point) => point.reason == 'daily'),
        hasLength(1),
      );
    },
  );

  test('closing during preparation leaves no daily write or disposed handle access', () async {
    final before = repo.restorePoints().length;
    final future = repo.automaticRestorePoint();
    repo.close();
    closed = true;
    await future;
    final check = sqlite3.open(
      '${temp.path}/data/shici.sqlite',
      mode: OpenMode.readOnly,
    );
    try {
      expect(
        check.select('SELECT COUNT(*) AS n FROM restore_points').single['n'],
        before,
      );
    } finally {
      check.close();
    }
  });

  test(
    'daily worker waits for a short exclusive lock without blocking the caller',
    () async {
      final originalRows = repo.db
          .select('SELECT * FROM events ORDER BY event_id')
          .map((row) => Map<String, dynamic>.from(row))
          .toList();
      // A deterministic lock on a disposable fixture exercises SQLite's busy
      // handler; ordinary production connections continue to use WAL.
      repo.db.execute('PRAGMA journal_mode=DELETE');
      repo.db.execute('BEGIN EXCLUSIVE');
      var completed = false;
      final future = repo.automaticRestorePoint();
      final observed = future.then((_) {
        completed = true;
      });
      try {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(completed, isFalse);
      } finally {
        repo.db.execute('COMMIT');
      }
      await observed;
      expect(
        repo.restorePoints().where((point) => point.reason == 'daily'),
        hasLength(1),
      );
      final ids = originalRows.map((row) => row['event_id']).toSet();
      expect(
        repo.db
            .select('SELECT * FROM events ORDER BY event_id')
            .where((row) => ids.contains(row['event_id']))
            .map((row) => Map<String, dynamic>.from(row))
            .toList(),
        originalRows,
      );
    },
  );

  test('a preparation from another generation is discarded without marking the day', () async {
    final future = repo.automaticRestorePoint();
    repo.db.execute(
      "UPDATE meta SET value='later-generation' WHERE key='generation_id'",
    );
    await future;
    expect(
      repo.restorePoints().where((point) => point.reason == 'daily'),
      isEmpty,
    );
    expect(
      repo.db.select("SELECT value FROM meta WHERE key='daily_backup_day'"),
      isEmpty,
    );
  });

  test(
    'day rollover discards a staged daily point and permits a fresh retry',
    () async {
      final day = repo.learningDay;
      final pending = repo.automaticRestorePoint();
      now = now.add(const Duration(days: 1));
      await pending;
      expect(repo.learningDay, isNot(day));
      expect(
        repo.restorePoints().where((point) => point.reason == 'daily'),
        isEmpty,
      );
      expect(
        repo.db.select("SELECT value FROM meta WHERE key='daily_backup_day'"),
        isEmpty,
      );
      await repo.automaticRestorePoint();
      expect(
        repo.restorePoints().where((point) => point.reason == 'daily'),
        hasLength(1),
      );
      expect(
        repo.db
            .select("SELECT value FROM meta WHERE key='daily_backup_day'")
            .single['value'],
        repo.learningDay,
      );
    },
  );

  test(
    'daily retention keeps seven points and preserves explicit manual points',
    () async {
      final manual = repo.createRestorePoint();
      for (var day = 0; day < 9; day++) {
        repo.registerLookup('w0');
        await repo.automaticRestorePoint();
        now = now.add(const Duration(days: 1));
      }
      expect(
        repo.restorePoints().where((point) => point.reason == 'daily'),
        hasLength(7),
      );
      expect(
        repo.restorePoints().any((point) => point.id == manual.id),
        isTrue,
      );
      for (final point in repo.restorePoints()) {
        final raw = jsonDecode(
          repo.db.select('SELECT snapshot FROM restore_points WHERE id=?', [
                point.id,
              ]).single['snapshot']
              as String,
        ) as Map<String, dynamic>;
        expect(raw.containsKey('events'), false);
        expect(raw.containsKey(LocalRestoreSnapshot.captureKey), true);
        expect(
          (LocalRestoreSnapshot.expand(repo.db, raw)['events'] as List).length,
          point.eventCount,
        );
      }
    },
  );
}
