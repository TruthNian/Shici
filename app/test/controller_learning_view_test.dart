import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'xyz.luan/audioplayers.global',
      'xyz.luan/audioplayers.global/events',
    ]) {
      messenger.setMockMethodCallHandler(
        MethodChannel(name),
        (_) async => null,
      );
    }
    messenger.setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers'),
      (call) async {
        if (call.method == 'create') {
          final id = (call.arguments as Map)['playerId'];
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$id'),
            (_) async => null,
          );
        }
        return null;
      },
    );
  });

  Future<(Directory, AppRepository, AppController)> fixture(String name) async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-controller-view-$name-',
    );
    final repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'controller-view-$name',
      clock: () => DateTime.utc(2026, 10, 25, 12),
    );
    await repo.loadContent([makeWord(0), makeWord(1)]);
    await installFixtureMedia(repo);
    repo.ensureTodayPlan(newLimit: 2, reviewLimit: 0);
    return (temp, repo, AppController.forTesting(repo));
  }

  test(
    'saved publishes only after the real repository view is current',
    () async {
      final (temp, repo, app) = await fixture('saved');
      try {
        expect(repo.learningViewIsCurrent, isFalse);
        final notified = Completer<void>();
        final currentAtNotification = <bool>[];
        app.addListener(() {
          currentAtNotification.add(repo.learningViewIsCurrent);
          if (!notified.isCompleted) notified.complete();
        });
        app.saved();
        await notified.future.timeout(const Duration(seconds: 10));
        expect(currentAtNotification, [true]);
        expect(app.learningViewPreparing, isFalse);
        expect(app.learningViewError, isNull);
        expect(repo.stats().todayTasks, 2);
      } finally {
        app.dispose();
        await temp.delete(recursive: true);
      }
    },
  );

  test('merge during preparation cannot notify an old view', () async {
    final (temp, repo, app) = await fixture('merge');
    try {
      final notified = Completer<void>();
      final observations = <(bool, int)>[];
      app.addListener(() {
        observations.add((
          repo.learningViewIsCurrent,
          (repo.sharedSettings['new_limit'] as num).toInt(),
        ));
        if (!notified.isCompleted) notified.complete();
      });
      final preparing = app.ensureLearningView();
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'controller-view-remote-limit',
          deviceId: 'controller-view-peer',
          deviceSeq: 1,
          generationId: repo.generationId,
          type: 'settings_changed',
          utc: DateTime.utc(2026, 10, 25, 12, 0, 1),
          learningDay: repo.learningDay,
          payload: {'key': 'new_limit', 'value': 63},
        ).toJson(),
      ], 1);
      app.saved();
      expect(await preparing.timeout(const Duration(seconds: 10)), isTrue);
      await notified.future.timeout(const Duration(seconds: 10));
      expect(observations, [(true, 63)]);
      expect(repo.learningViewIsCurrent, isTrue);
      expect(repo.cursor, 1);
      expect(app.learningViewError, isNull);
    } finally {
      app.dispose();
      await temp.delete(recursive: true);
    }
  });

  test('dispose releases callers without waiting for the native view worker', () async {
    final (temp, repo, app) = await fixture('close');
    var disposed = false;
    Future<bool>? worker;
    try {
      var notifications = 0;
      app.addListener(() => notifications++);
      final preparing = app.ensureLearningView();
      worker = repo.prepareLearningView();
      app.dispose();
      disposed = true;
      expect(await preparing.timeout(const Duration(seconds: 1)), isFalse);
      expect(notifications, 0);
      // The public wait is already released; allow the worker-owned read DB to
      // close before removing its temporary fixture directory.
      expect(await worker.timeout(const Duration(seconds: 10)), isFalse);
    } finally {
      if (!disposed) app.dispose();
      if (worker != null) await worker.catchError((Object _) => false);
      await temp.delete(recursive: true);
    }
  });

  test(
    'a warm projection stays gated until the initial daily plan is ready',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'shici-controller-initial-plan-',
      );
      final repo = await AppRepository.init(
        '${temp.path}/db',
        '${temp.path}/content',
        deviceId: 'controller-initial-plan',
        clock: () => DateTime.utc(2026, 10, 25, 12),
      );
      await repo.loadContent([makeWord(0), makeWord(1)]);
      await installFixtureMedia(repo);
      expect(await repo.prepareLearningView(), isTrue);
      expect(repo.todayTasks(), isEmpty);
      final app = AppController.forTesting(repo, prepareInitialPlan: true);
      try {
        // Returning the shell does not await plan creation, even when the prior
        // projection is already warm. Its pages must remain behind the gate.
        expect(repo.learningViewIsCurrent, isTrue);
        expect(app.learningViewPreparing, isTrue);
        expect(repo.todayTasks(), isEmpty);
        final observations = <(bool, bool, int)>[];
        final notified = Completer<void>();
        app.addListener(() {
          observations.add((
            app.learningViewPreparing,
            repo.learningViewIsCurrent,
            repo.todayTasks().length,
          ));
          if (!notified.isCompleted) notified.complete();
        });
        expect(await app.ensureLearningView(), isTrue);
        await notified.future.timeout(const Duration(seconds: 10));
        expect(app.learningViewPreparing, isFalse);
        expect(repo.todayTasks(), hasLength(2));
        expect(observations, everyElement((false, true, 2)));
      } finally {
        app.dispose();
        await temp.delete(recursive: true);
      }
    },
  );

  test(
    'direct preparation keeps the original error visible and can retry',
    () async {
      final (temp, repo, app) = await fixture('error-retry');
      final revisions = repo.db.select(
        'SELECT scope,revision FROM runtime_state_revision',
      );
      repo.db.execute('DROP TABLE runtime_state_revision');
      try {
        final errors = <Object?>[];
        app.addListener(() => errors.add(app.learningViewError));
        Object? failure;
        try {
          await app.ensureLearningView();
        } catch (error) {
          failure = error;
        }
        expect(failure, isNotNull);
        expect(identical(app.learningViewError, failure), isTrue);
        expect(errors, hasLength(1));
        expect(identical(errors.single, failure), isTrue);
        repo.db.execute(
          'CREATE TABLE runtime_state_revision(scope TEXT PRIMARY KEY,revision INTEGER NOT NULL)',
        );
        for (final row in revisions) {
          repo.db.execute('INSERT INTO runtime_state_revision VALUES(?,?)', [
            row['scope'],
            row['revision'],
          ]);
        }
        expect(await app.ensureLearningView(), isTrue);
        expect(app.learningViewError, isNull);
        expect(repo.learningViewIsCurrent, isTrue);
      } finally {
        app.dispose();
        await temp.delete(recursive: true);
      }
    },
  );
}
