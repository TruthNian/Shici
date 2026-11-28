import 'dart:async';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/sync/sync_service.dart';

const _scope = 'publish-recovery-space';
SyncHttpReply _reply(Map<String, dynamic> value, {int status = 200}) =>
    SyncHttpReply(status, {'protocol': syncProtocol, ...value});
Map<String, dynamic> _workspace(
  String generation,
  int revision,
  Map<String, dynamic> config,
) => {
  'workspace_id': _scope,
  'generation_id': generation,
  'revision': revision,
  'config': config,
  'updated_at': '2026-11-20T00:00:00.000Z',
};
SyncHttpReply _conflict(Map<String, dynamic> remote) =>
    _reply({'error': 'workspace_conflict', 'workspace': remote}, status: 409);
final _isConflict = isA<SyncApiException>()
    .having((error) => error.status, 'status', 409)
    .having((error) => error.code, 'code', 'workspace_conflict');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late AppRepository repo;
  late String generation;
  late Map<String, dynamic> config;
  SyncService? service;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('shici-publish-recovery-');
    repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'publish-recovery-device',
      clock: () => DateTime.utc(2026, 11, 20),
    );
    config = {
      ...repo.sharedSettings,
      'fixture_nested': {
        'second': 2,
        'first': [
          1,
          {'b': true, 'a': null},
        ],
      },
    };
    repo.mergeRemoteEvents(
      [],
      0,
      workspace: _workspace(repo.generationId, 1, config),
    );
    repo.resetLearning(confirmed: true);
    generation = repo.generationId;
    expect(repo.generationBaseRevision, 1);
    expect(repo.generationNeedsPublish, isTrue);
  });
  tearDown(() async {
    service?.dispose();
    service = null;
    repo.close();
    await temp.delete(recursive: true);
  });

  Future<SyncService> connect(SyncRequest request) async {
    final connected = SyncService(
      repository: RepositorySyncAdapter(repo),
      request: request,
    );
    service = connected;
    await connected.installCredentials(
      DeviceCredentials(
        deviceId: repo.deviceId,
        token: 'k' * 64,
        endpoint: 'https://isolated.test',
        workspaceId: _scope,
      ),
    );
    return connected;
  }

  SyncHttpReply acknowledge(Map<String, dynamic> body) => _reply({
    'event_ids': [
      for (final event in body['events'] as List) event['event_id'],
    ],
  });

  test('lost publication reply reconciles the same remote state and permits restore point upload', () async {
    var puts = 0, points = 0;
    late Map<String, dynamic> remote;
    final connected = await connect((method, uri, headers, body) async {
      if (method == 'POST' && uri.path == '/v1/events') {
        return acknowledge(body!);
      }
      if (method == 'PUT' && uri.path == '/v1/workspace') {
        puts++;
        if (puts == 1) {
          remote = _workspace(
            body!['generation_id'] as String,
            2,
            Map<String, dynamic>.from(body['config'] as Map),
          );
          throw TimeoutException('Committed publication response was lost');
        }
        expect(body!['expected_revision'], 1);
        // JSON object key order may differ after crossing the Worker.
        final reordered = {
          for (final key in config.keys.toList().reversed) key: config[key],
          'fixture_nested': {
            'first': [
              1,
              {'a': null, 'b': true},
            ],
            'second': 2,
          },
        };
        remote = _workspace(generation, 2, reordered);
        return _conflict(remote);
      }
      if (method == 'GET' && uri.path == '/v1/events') {
        return _reply({
          'events': [],
          'cursor': 0,
          'has_more': false,
          'workspace': remote,
        });
      }
      if (method == 'POST' && uri.path == '/v1/restore-points/ref') {
        points++;
        return _reply({'point_id': body!['point_id']}, status: 201);
      }
      throw StateError('Unexpected isolated request: $method $uri');
    });
    await expectLater(
      connected.registerGeneration(
        generation,
        expectedRevision: 1,
        config: config,
      ),
      throwsA(isA<TimeoutException>()),
    );
    // A complete download observes the committed branch, but does not by itself
    // acknowledge the pending publication or replace its captured CAS base.
    repo.mergeRemoteEvents([], 0, workspace: remote);
    expect(repo.generationNeedsPublish, isTrue);
    expect(repo.generationBaseRevision, 1);
    final completed = await connected.registerGeneration(
      generation,
      expectedRevision: repo.generationBaseRevision,
      config: config,
    );
    expect(
      repo.generationPublished(completed, expectedGenerationId: generation),
      isTrue,
    );
    expect(repo.generationNeedsPublish, isFalse);
    final point = repo.restorePoints().first;
    await connected.createRestorePoint(
      pointId: point.id,
      generationId: point.generationId,
      sourceEventId: repo.ensureRestorePointSourceEvent(point),
    );
    expect(points, 1);
    expect(puts, 2);
  });

  final invalidStates = <String, void Function(Map<String, dynamic>)>{
    'another workspace': (remote) => remote['workspace_id'] = 'other-space',
    'another generation': (remote) =>
        remote['generation_id'] = 'another-branch',
    'different configuration': (remote) => remote['config'] = {'new_limit': 7},
    'missing scope': (remote) => remote.remove('workspace_id'),
    'missing config': (remote) => remote.remove('config'),
    'missing timestamp': (remote) => remote.remove('updated_at'),
    'invalid timestamp': (remote) => remote['updated_at'] = 'not-a-time',
    'invalid revision': (remote) => remote['revision'] = '2',
  };
  for (final entry in invalidStates.entries) {
    test('409 with ${entry.key} keeps the publication pending', () async {
      final remote = _workspace(generation, 2, config);
      entry.value(remote);
      final connected = await connect((method, uri, headers, body) async {
        if (method == 'POST') return acknowledge(body!);
        if (method == 'PUT') return _conflict(remote);
        throw StateError('Unexpected $method $uri');
      });
      await expectLater(
        connected.registerGeneration(
          generation,
          expectedRevision: 1,
          config: config,
        ),
        throwsA(_isConflict),
      );
      expect(repo.generationNeedsPublish, isTrue);
      expect(repo.generationBaseRevision, 1);
      expect(connected.workspace, isNull);
    });
  }

  test(
    'a newer known workspace cannot be replaced by an older matching conflict',
    () async {
      final started = Completer<void>(), response = Completer<SyncHttpReply>();
      final connected = await connect((method, uri, headers, body) async {
        if (method == 'POST') return acknowledge(body!);
        if (method == 'PUT') {
          started.complete();
          return response.future;
        }
        if (method == 'GET') {
          return _reply({'workspace': _workspace('newer-branch', 3, config)});
        }
        throw StateError('Unexpected $method $uri');
      });
      final flight = connected.registerGeneration(
        generation,
        expectedRevision: 1,
        config: config,
      );
      await started.future;
      await connected.fetchWorkspace();
      response.complete(_conflict(_workspace(generation, 2, config)));
      await expectLater(flight, throwsA(_isConflict));
      expect(connected.workspace!['revision'], 3);
      expect(connected.workspace!['generation_id'], 'newer-branch');
      expect(repo.generationNeedsPublish, isTrue);
    },
  );

  test('another local restore while the reply waits cannot acknowledge the previous branch', () async {
    final started = Completer<void>(), response = Completer<SyncHttpReply>();
    final connected = await connect((method, uri, headers, body) async {
      if (method == 'POST') return acknowledge(body!);
      if (method == 'PUT') {
        started.complete();
        return response.future;
      }
      throw StateError('Unexpected $method $uri');
    });
    final flight = connected.registerGeneration(
      generation,
      expectedRevision: 1,
      config: config,
    );
    await started.future;
    repo.resetLearning(confirmed: true);
    final replacement = repo.generationId;
    response.complete(_conflict(_workspace(generation, 2, config)));
    await expectLater(flight, throwsA(_isConflict));
    expect(repo.generationId, replacement);
    expect(repo.generationNeedsPublish, isTrue);
    expect(connected.workspace, isNull);
  });

  test(
    'a credential epoch change discards even an otherwise matching conflict',
    () async {
      final started = Completer<void>(), response = Completer<SyncHttpReply>();
      final connected = await connect((method, uri, headers, body) async {
        if (method == 'POST') return acknowledge(body!);
        if (method == 'PUT') {
          started.complete();
          return response.future;
        }
        throw StateError('Unexpected $method $uri');
      });
      final flight = connected.registerGeneration(
        generation,
        expectedRevision: 1,
        config: config,
      );
      await started.future;
      await connected.installCredentials(
        DeviceCredentials(
          deviceId: repo.deviceId,
          token: 'n' * 64,
          endpoint: 'https://isolated.test',
          workspaceId: 'new-space',
        ),
      );
      response.complete(_conflict(_workspace(generation, 2, config)));
      await expectLater(flight, throwsA(anything));
      expect(connected.workspace, isNull);
      expect(repo.generationNeedsPublish, isTrue);
    },
  );

  test('a newer known revision of the same state still keeps an older conflict pending', () async {
    final started = Completer<void>(), response = Completer<SyncHttpReply>();
    final connected = await connect((method, uri, headers, body) async {
      if (method == 'POST') return acknowledge(body!);
      if (method == 'PUT') {
        started.complete();
        return response.future;
      }
      if (method == 'GET') {
        return _reply({'workspace': _workspace(generation, 3, config)});
      }
      throw StateError('Unexpected $method $uri');
    });
    final flight = connected.registerGeneration(
      generation,
      expectedRevision: 1,
      config: config,
    );
    await started.future;
    await connected.fetchWorkspace();
    response.complete(_conflict(_workspace(generation, 2, config)));
    await expectLater(flight, throwsA(_isConflict));
    expect(connected.workspace!['revision'], 3);
    expect(repo.generationNeedsPublish, isTrue);
  });

  test(
    'an incomplete error envelope or an unspecified config remains a conflict',
    () async {
      var missingProtocol = true;
      final connected = await connect((method, uri, headers, body) async {
        if (method == 'POST') return acknowledge(body!);
        if (!missingProtocol) {
          return _conflict(_workspace(generation, 2, config));
        }
        return SyncHttpReply(409, {
          'error': 'workspace_conflict',
          'workspace': _workspace(generation, 2, config),
        });
      });
      await expectLater(
        connected.registerGeneration(
          generation,
          expectedRevision: 1,
          config: config,
        ),
        throwsA(_isConflict),
      );
      missingProtocol = false;
      await expectLater(
        connected.registerGeneration(generation, expectedRevision: 1),
        throwsA(_isConflict),
      );
      expect(repo.generationNeedsPublish, isTrue);
    },
  );
}
