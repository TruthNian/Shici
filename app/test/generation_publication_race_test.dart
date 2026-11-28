import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/sync/sync_service.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

Map<String, dynamic> workspace(String generation, int revision) => {
  'workspace_id': 'publication-audit',
  'generation_id': generation,
  'revision': revision,
  'config': {'new_limit': revision},
};
SyncHttpReply reply(Map<String, dynamic> body) =>
    SyncHttpReply(200, {'protocol': syncProtocol, ...body});
SyncHttpReply download(
  Map<String, dynamic> remote, {
  List<Map<String, dynamic>> events = const [],
}) => reply({
  'events': events,
  'cursor': events.isEmpty ? 0 : 1,
  'has_more': false,
  'workspace': remote,
});
Future<void> pair(SyncService service, AppRepository repo) =>
    service.installCredentials(
      DeviceCredentials(
        deviceId: repo.deviceId,
        token: 'x' * 64,
        endpoint: 'https://isolated.test',
        workspaceId: 'publication-audit',
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late AppRepository repo;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('shici-publication-');
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'audit-publisher',
      clock: () => DateTime.utc(2026, 10, 21, 3),
    );
  });
  tearDown(() async {
    // The controller's read worker closes its SQLite handle after disposal.
    // On Windows deletion may precede that close; this wait is cleanup only.
    for (var attempt = 0; ; attempt++) {
      try {
        await temp.delete(recursive: true);
        break;
      } on FileSystemException {
        if (attempt == 19) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  test(
    'a publication reply for A leaves a newer local restore B pending',
    () async {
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
      await repo.loadContent([makeWord(0)]);
      await installFixtureMedia(repo);
      final point = repo.createRestorePoint(reason: 'audit');
      repo.restorePoint(point.id, confirmed: true);
      final generationA = repo.generationId;
      repo.setSetting('cloud_points', [
        for (final point in repo.restorePoints()) point.id,
      ]);
      final started = Completer<void>(),
          publishReply = Completer<SyncHttpReply>();
      final maintenanceBarrier = Completer<void>();
      final restoreReply = Completer<SyncHttpReply>();
      var published = '';
      var remote = workspace(generationA, 1);
      final app = AppController.forTesting(
        repo,
        syncRequest: (method, uri, headers, body) async {
          if (method == 'POST' && uri.path == '/v1/events') {
            return reply({
              'event_ids': [
                for (final e in body!['events'] as List) e['event_id'],
              ],
            });
          }
          if (method == 'GET' && uri.path == '/v1/events') {
            return download(remote);
          }
          if (method == 'PUT' && uri.path == '/v1/workspace') {
            published = body!['generation_id'] as String;
            started.complete();
            return publishReply.future;
          }
          if (method == 'POST' && uri.path == '/v1/restore-points/ref') {
            maintenanceBarrier.complete();
            return restoreReply.future;
          }
          throw StateError('Unexpected $method $uri');
        },
      );
      try {
        await pair(app.sync, repo);
        app.firstFrameReady();
        app.setForeground(false);
        await started.future.timeout(const Duration(seconds: 10));
        repo.restorePoint(point.id, confirmed: true);
        final generationB = repo.generationId;
        final baseRevision = repo.generationBaseRevision;
        expect(generationB, isNot(generationA));
        repo.setSetting('cloud_points', [
          for (final point in repo.restorePoints()) point.id,
        ]);
        // A new point makes the next maintenance POST a deterministic barrier:
        // generationPublished has already run by the time this request begins.
        repo.createRestorePoint(reason: 'publication_barrier');
        remote = workspace(generationA, 2);
        publishReply.complete(reply({'workspace': remote}));
        await maintenanceBarrier.future.timeout(const Duration(seconds: 10));
        expect(published, generationA);
        expect(repo.generationId, generationB);
        expect(repo.generationNeedsPublish, isTrue);
        expect(repo.generationBaseRevision, baseRevision);
        expect(repo.pendingRemoteGeneration, generationA);
      } finally {
        if (!restoreReply.isCompleted) restoreReply.complete(reply({}));
        await Future<void>.delayed(Duration.zero);
        await app.ensureLearningView();
        while (repo.isWriting) {
          await repo.writesReady;
        }
        app.dispose();
      }
    },
  );

  test(
    'a delayed event page commits events without undoing a newer publication',
    () async {
      repo.resetLearning(confirmed: true);
      final generation = repo.generationId;
      final getStarted = Completer<void>(), oldGet = Completer<SyncHttpReply>();
      final service = SyncService(
        repository: RepositorySyncAdapter(repo),
        request: (method, uri, headers, body) async {
          if (method == 'POST') {
            return reply({
              'event_ids': [
                for (final e in body!['events'] as List) e['event_id'],
              ],
            });
          }
          if (method == 'PUT') {
            return reply({'workspace': workspace(generation, 2)});
          }
          getStarted.complete();
          return oldGet.future;
        },
      );
      try {
        await pair(service, repo);
        final flight = service.syncNow();
        await getStarted.future;
        final acknowledgement = await service.registerGeneration(
          generation,
          expectedRevision: 1,
        );
        expect(
          repo.generationPublished(
            acknowledgement,
            expectedGenerationId: generation,
          ),
          isTrue,
        );
        oldGet.complete(
          download(
            workspace('initial', 1),
            events: [
              {
                ...LearningEvent(
                  eventId: 'late-page-event',
                  deviceId: 'peer',
                  deviceSeq: 1,
                  generationId: 'initial',
                  type: 'lookup_revealed',
                  utc: DateTime.utc(2026, 10, 21),
                  learningDay: repo.learningDay,
                  payload: {'word_id': 'synthetic'},
                ).toJson(),
                'seq': 1,
              },
            ],
          ),
        );
        await flight;
        expect(service.error, isNull);
        expect(repo.cursor, 1);
        expect(
          repo.allEvents().any((event) => event.eventId == 'late-page-event'),
          isTrue,
        );
        expect(repo.workspaceRevision, 2);
        expect(repo.pendingRemoteGeneration, isNull);
        expect(repo.generationNeedsPublish, isFalse);
        expect(service.workspace!['generation_id'], generation);
        expect(service.workspace!['revision'], 2);
      } finally {
        service.dispose();
        repo.close();
      }
    },
  );

  for (final readRoute in ['events', 'workspace']) {
    test(
      'a late PUT cannot erase a newer remote branch learned through GET $readRoute',
      () async {
        repo.resetLearning(confirmed: true);
        final generation = repo.generationId;
        final baseRevision = repo.generationBaseRevision;
        final putStarted = Completer<void>(),
            oldPut = Completer<SyncHttpReply>();
        final service = SyncService(
          repository: RepositorySyncAdapter(repo),
          request: (method, uri, headers, body) async {
            if (method == 'POST') {
              return reply({
                'event_ids': [
                  for (final e in body!['events'] as List) e['event_id'],
                ],
              });
            }
            if (method == 'PUT') {
              putStarted.complete();
              return oldPut.future;
            }
            final remote = workspace('remote-newer-branch', 3);
            return uri.path == '/v1/workspace'
                ? reply({'workspace': remote})
                : download(remote);
          },
        );
        try {
          await pair(service, repo);
          final publication = service.registerGeneration(
            generation,
            expectedRevision: 1,
          );
          await putStarted.future;
          if (readRoute == 'events') {
            await service.syncNow();
            expect(repo.pendingRemoteGeneration, 'remote-newer-branch');
          } else {
            await service.fetchWorkspace();
            // A settings fetch updates only the transport cache. Publication
            // must still pass that newer observation to the durable repository.
            expect(repo.workspaceRevision, lessThan(3));
          }
          oldPut.complete(reply({'workspace': workspace(generation, 2)}));
          final acknowledgement = await publication;
          expect(acknowledgement['revision'], 3);
          expect(
            repo.generationPublished(
              acknowledgement,
              expectedGenerationId: generation,
            ),
            isFalse,
          );
          expect(repo.workspaceRevision, 3);
          expect(repo.pendingRemoteGeneration, 'remote-newer-branch');
          expect(repo.generationNeedsPublish, isTrue);
          expect(repo.generationBaseRevision, baseRevision);
          expect(service.workspace!['revision'], 3);
        } finally {
          service.dispose();
          repo.close();
        }
      },
    );
  }

  test('a successful PUT reporting a later remote branch does not acknowledge the requested branch', () {
    try {
      repo.resetLearning(confirmed: true);
      final generation = repo.generationId;
      final baseRevision = repo.generationBaseRevision;
      expect(
        repo.generationPublished(
          workspace('superseding-branch', 3),
          expectedGenerationId: generation,
        ),
        isFalse,
      );
      expect(repo.generationNeedsPublish, isTrue);
      expect(repo.pendingRemoteGeneration, 'superseding-branch');
      expect(repo.workspaceRevision, 3);
      expect(repo.generationBaseRevision, baseRevision);
    } finally {
      repo.close();
    }
  });
}
