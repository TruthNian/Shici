// Explicit V1 contracts, isolated stores/transport/temp files only.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/platform/content_package.dart';
import 'package:shici/platform/device_time_zone.dart';
import 'package:shici/platform/file_export.dart';
import 'package:shici/platform/network_monitor.dart';
import 'package:shici/sync/sync_service.dart';

class MemoryRepo implements SyncRepository {
  @override
  int get pendingCount => pending.length;
  @override
  int cursor = 0;
  @override
  String generationId = 'initial';
  @override
  String? pendingRemoteGeneration;
  @override
  String? pendingPairingGeneration;
  Map<String, dynamic>? preparedWorkspace;
  Map<String, dynamic>? finishedWorkspace;
  @override
  Future<void> preparePairingWorkspace(Map<String, dynamic> workspace) async {
    preparedWorkspace = workspace;
    final remote = workspace['generation_id'] as String;
    if (remote != generationId) {
      pendingRemoteGeneration = remote;
      pendingPairingGeneration = remote;
    }
  }

  @override
  Future<void> finishPairingWorkspace(Map<String, dynamic> workspace) async {
    finishedWorkspace = workspace;
    if (pendingPairingGeneration != null) {
      generationId = workspace['generation_id'] as String;
      pendingRemoteGeneration = null;
      pendingPairingGeneration = null;
    }
  }

  final pending = <Map<String, dynamic>>[];
  final downloaded = <Map<String, dynamic>>[];
  bool failMerge = false;
  @override
  Future<List<Map<String, dynamic>>> pendingEvents({int limit = 50}) async =>
      pending.take(limit).toList();
  @override
  Future<void> acknowledgeEvents(List<String> ids) async =>
      pending.removeWhere((e) => ids.contains(e['event_id']));
  @override
  Future<void> mergeRemoteEvents(
    List<Map<String, dynamic>> events,
    int value, {
    Map<String, dynamic>? workspace,
  }) async {
    if (failMerge) throw StateError('isolated transaction failure');
    downloaded.addAll(events);
    cursor = value;
  }
}

Map<String, dynamic> wire(String id) => {
  'event_id': id,
  'device_id': 'qa-device',
  'device_seq': 1,
  'generation_id': 'initial',
  'type': 'answer',
  'occurred_at': '2026-10-12T00:00:00.000Z',
  'learning_day': '2026-10-12',
  'payload': {'synthetic': true},
};
SyncHttpReply reply(Map<String, dynamic> body, {int status = 200}) =>
    SyncHttpReply(status, {'protocol': syncProtocol, ...body});
SyncHttpReply emptyDownload() => reply({
  'events': [],
  'cursor': 0,
  'has_more': false,
  'workspace': {
    'workspace_id': 'qa',
    'generation_id': 'initial',
    'revision': 1,
    'config': {},
  },
});
Future<SyncService> makeService(MemoryRepo repo, SyncRequest request) async {
  final service = SyncService(repository: repo, request: request);
  await service.installCredentials(
    DeviceCredentials(
      deviceId: 'qa-device',
      token: 'x' * 64,
      workspaceId: 'qa',
      endpoint: 'https://isolated.test',
    ),
  );
  return service;
}

List<int> contentZip({
  Object version = 1,
  bool lookup = false,
  bool duplicateAudio = false,
  Map<String, List<String>>? senseMigrations,
}) {
  final media = <String, List<int>>{
    'audio/us.mp3': [1, 2],
    'audio/uk.mp3': [3, 4],
    'audio/listen0.mp3': [5, 6],
    'audio/listen1.mp3': duplicateAudio ? [5, 6] : [7, 8],
  };
  final word = {
    'id': 'test',
    'lemma': 'test',
    'ipa_us': 'test',
    'ipa_uk': 'test',
    'audio_us': 'audio/us.mp3',
    'audio_uk': 'audio/uk.mp3',
    'sources': [
      {'id': 'synthetic'},
    ],
    'senses': [
      {
        'id': 'test-core',
        'definition_zh': '测试',
        'definition_en': 'test',
        'questions': [
          for (final kind in ['recall', 'meaning', 'listening'])
            for (var i = 0; i < 2; i++)
              {
                'id': '$kind-$i',
                'kind': kind,
                'prompt': kind == 'listening'
                    ? 'Listen without showing the sentence.'
                    : 'Independent $kind context $i',
                'answer': 'test',
                'audio': kind == 'listening' ? 'audio/listen$i.mp3' : '',
                'meaning_answer': kind == 'listening' ? '测试' : null,
                'meaning_choices': kind == 'listening'
                    ? ['测试', '选项2', '选项3']
                    : [],
              },
        ],
      },
      if (lookup)
        {
          'id': 'test-lookup',
          'teaching': false,
          'definition_zh': '仅查阅',
          'questions': [],
          'pronunciation': {
            'ipa_us': 'lookup',
            'ipa_uk': 'lookup',
            'audio_us': '',
            'audio_uk': '',
          },
        },
    ],
  };
  final files = <String, List<int>>{
    'words.json': utf8.encode(jsonEncode([word])),
    ...media,
  };
  final archive = Archive();
  for (final entry in files.entries) {
    archive.add(ArchiveFile(entry.key, entry.value.length, entry.value));
  }
  final manifest = utf8.encode(
    jsonEncode({
      'format': 'shici-content',
      'format_version': 1,
      'version': version,
      'word_count': 1,
      'sense_migrations': ?senseMigrations,
      'files': {
        for (final entry in files.entries)
          entry.key: sha256.convert(entry.value).toString(),
      },
    }),
  );
  archive.add(ArchiveFile('manifest.json', manifest.length, manifest));
  return ZipEncoder().encode(archive);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  for (final fallback in ['none', 'temporary error', 'new revision']) {
    test(
      'bounded history downloads preserve ordered commits ($fallback)',
      () async {
        final repo = MemoryRepo();
        final received = [
          for (var seq = 1; seq <= 348; seq++)
            if (seq % 5 != 0) {...wire('bounded-$seq'), 'seq': seq},
        ];
        var active = 0;
        var parallel = 0;
        var failedOnce = false;
        var emptyTail = false;
        var revision = 1;
        final service = await makeService(repo, (method, uri, _, _) async {
          expect(method, 'GET');
          final after = int.parse(uri.queryParameters['after']!);
          final through = int.tryParse(uri.queryParameters['through'] ?? '');
          emptyTail = emptyTail || (after == 348 && through == null);
          if (through != null) {
            active++;
            if (active > parallel) parallel = active;
            await Future<void>.delayed(Duration.zero);
            active--;
            if (!failedOnce && fallback != 'none' && through > 64) {
              failedOnce = true;
              if (fallback == 'temporary error') {
                return reply({'error': 'service_error'}, status: 503);
              }
              revision = 2;
            }
            // No part of a window becomes durable until every lane completes.
            expect(repo.cursor, lessThanOrEqualTo(after));
          }
          final candidates = received.where((e) {
            final seq = e['seq'] as int;
            return seq > after && (through == null || seq <= through);
          }).toList();
          final limit = through != null
              ? 15
              : after == 0
              ? 4
              : 30;
          final events = candidates.take(limit).toList();
          return reply({
            'events': events,
            'cursor': events.isEmpty ? after : events.last['seq'],
            'head_cursor': 348,
            'has_more': candidates.length > events.length,
            'workspace': {
              'workspace_id': 'qa',
              'generation_id': 'initial',
              'revision': revision,
              'config': {},
            },
          });
        });
        addTearDown(service.dispose);
        await service.syncNow(force: true);
        expect(service.error, isNull);
        expect(parallel, greaterThan(1));
        expect(repo.cursor, 348);
        expect(repo.downloaded, received);
        expect(repo.finishedWorkspace?['revision'], revision);
        expect(failedOnce, fallback != 'none');
        expect(emptyTail, isFalse);
      },
    );
  }

  test('corrupt credential shape does not prevent offline startup', () async {
    FlutterSecureStorage.setMockInitialValues({'shici.sync.device.v1': '[]'});
    final service = SyncService(repository: MemoryRepo());
    addTearDown(service.dispose);
    await service.initialize();
    expect(service.paired, false);
    expect(service.needsPairing, true);
  });
  test('pairing returns after credentials persist while history download continues', () async {
    final repo = MemoryRepo();
    final download = Completer<SyncHttpReply>();
    final started = Completer<void>();
    final remoteWorkspace = {
      'workspace_id': 'qa',
      'generation_id': 'restored-active',
      'revision': 3,
      'config': <String, dynamic>{},
    };
    final service = SyncService(
      repository: repo,
      request: (method, uri, headers, body) async {
        if (uri.path == '/health') {
          return reply({
            'capabilities': {'pairing_claim_idempotency': true},
          });
        }
        if (method == 'POST' && uri.path == '/v1/pair/claim') {
          return reply({
            'device_id': body!['device_id'],
            'token': body['device_token'],
            'workspace': remoteWorkspace,
          });
        }
        expect(method, 'GET');
        expect(uri.path, '/v1/events');
        expect(uri.queryParameters['limit'], '500');
        started.complete();
        return download.future;
      },
    );
    addTearDown(service.dispose);
    try {
      await service
          .claimPairing(
            '123456',
            'isolated Windows',
            endpoint: 'https://isolated.test',
            deviceId: 'paired-device',
          )
          .timeout(const Duration(seconds: 2));
      await started.future;
      expect(repo.preparedWorkspace!['generation_id'], 'restored-active');
      expect(repo.pendingPairingGeneration, 'restored-active');
      expect(download.isCompleted, false);
      expect(service.paired, true);
      expect(service.syncing, true);
      expect(service.lastSync, isNull);
      expect(service.statusText, startsWith('正在同步'));
      expect(service.statusText, isNot(startsWith('已同步')));
      expect(repo.generationId, 'initial');
      expect(repo.finishedWorkspace, isNull);
      final persisted = SyncService(repository: MemoryRepo());
      try {
        await persisted.initialize();
        expect(persisted.paired, true);
        expect(persisted.credentials!.deviceId, 'paired-device');
        expect(persisted.credentials!.workspaceId, 'qa');
      } finally {
        persisted.dispose();
      }
    } finally {
      if (!download.isCompleted) {
        download.complete(
          reply({...emptyDownload().body, 'workspace': remoteWorkspace}),
        );
      }
      await service.syncNow();
    }
    expect(service.lastSync, isNotNull);
    expect(service.error, isNull);
    expect(repo.generationId, 'restored-active');
    expect(repo.pendingPairingGeneration, isNull);
  });
  test(
    'a downloaded but unadopted learning branch is not labelled synced',
    () async {
      final repo = MemoryRepo();
      final service = await makeService(
        repo,
        (_, _, _, _) async => emptyDownload(),
      );
      addTearDown(service.dispose);
      await service.syncNow();
      repo.pendingRemoteGeneration = 'another-generation';
      expect(service.statusText, '学习进度尚未接入，请到设置确认');
      expect(service.statusText, isNot(startsWith('已同步')));
      repo.pendingRemoteGeneration = null;
      repo.pending.add(wire('saved-after-download'));
      expect(service.statusText, '本地已保存 · 1 条待上传');
    },
  );
  test('download progress retains committed pages and retries from the durable cursor', () async {
    final local = wire('local-existing');
    final repo = MemoryRepo()..downloaded.add(local);
    final secondPage = Completer<SyncHttpReply>();
    final secondStarted = Completer<void>();
    final retryPage = Completer<SyncHttpReply>();
    final retryStarted = Completer<void>();
    final afterValues = <String?>[];
    final limits = <String?>[];
    var afterFirstCalls = 0;
    SyncHttpReply page(String id, int cursor, {bool more = false}) => reply({
      'events': [
        {...wire(id), 'seq': cursor},
      ],
      'cursor': cursor,
      'has_more': more,
      'workspace': emptyDownload().body['workspace'],
    });
    final service = await makeService(repo, (method, uri, headers, body) async {
      expect(method, 'GET');
      afterValues.add(uri.queryParameters['after']);
      limits.add(uri.queryParameters['limit']);
      if (uri.queryParameters['after'] == '0') {
        return page('remote-first', 1, more: true);
      }
      expect(uri.queryParameters['after'], '1');
      if (afterFirstCalls++ == 0) {
        secondStarted.complete();
        return secondPage.future;
      }
      retryStarted.complete();
      return retryPage.future;
    });
    addTearDown(() {
      if (!secondPage.isCompleted) secondPage.complete(emptyDownload());
      if (!retryPage.isCompleted) retryPage.complete(emptyDownload());
      service.dispose();
    });
    final first = service.syncNow();
    await secondStarted.future;
    expect(repo.cursor, 1);
    expect(service.downloadedEvents, 1);
    expect(service.statusText, '正在同步 · 已接收 1 条记录');
    expect(service.lastSync, isNull);
    secondPage.completeError(TimeoutException('isolated next-page failure'));
    await first;
    expect(service.paired, true);
    expect(service.error, 'connection_timeout');
    expect(service.lastSync, isNull);
    expect(repo.cursor, 1);
    expect(repo.downloaded.first, same(local));
    expect(repo.downloaded.map((event) => event['event_id']), [
      'local-existing',
      'remote-first',
    ]);

    final retry = service.syncNow(force: true);
    await retryStarted.future;
    expect(service.downloadedEvents, 0);
    expect(service.lastSync, isNull);
    retryPage.complete(page('remote-second', 2));
    await retry;
    expect(afterValues, ['0', '1', '1']);
    expect(limits, everyElement('500'));
    expect(repo.cursor, 2);
    expect(repo.downloaded.map((event) => event['event_id']), [
      'local-existing',
      'remote-first',
      'remote-second',
    ]);
    expect(service.downloadedEvents, 1);
    expect(service.error, isNull);
    expect(service.paired, true);
    expect(service.lastSync, isNotNull);
    expect(service.statusText, startsWith('已同步'));
  });
  test(
    'single-flight coalesces saved events without parallel uploads',
    () async {
      final repo = MemoryRepo()..pending.add(wire('a'));
      final gate = Completer<void>();
      var posts = 0, active = 0, maximum = 0;
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        active++;
        if (active > maximum) maximum = active;
        if (method == 'POST') {
          posts++;
          await gate.future;
          active--;
          return reply({
            'event_ids': ['a'],
          });
        }
        active--;
        return emptyDownload();
      });
      addTearDown(service.dispose);
      final first = service.syncNow(force: true);
      await Future<void>.delayed(Duration.zero);
      final second = service.syncNow(force: true);
      gate.complete();
      await Future.wait([first, second]);
      expect(posts, 1);
      expect(maximum, 1);
      expect(repo.pending, isEmpty);
    },
  );
  test(
    'wrong server acknowledgement retains every local event and terminates',
    () async {
      final repo = MemoryRepo()..pending.add(wire('a'));
      var posts = 0;
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        posts++;
        return reply({
          'event_ids': ['not-sent'],
        });
      });
      addTearDown(service.dispose);
      await service.syncNow();
      expect(posts, 1);
      expect(repo.pending.single['event_id'], 'a');
      expect(service.error, 'invalid_event_acknowledgement');
    },
  );
  test('rejected event survives restart and manual retry sends the unchanged event', () async {
    final repo = MemoryRepo()..pending.addAll([wire('bad'), wire('good')]);
    var pointPosts = 0, badPosts = 0;
    var serverAcceptsBad = false;
    final originalJson = jsonEncode(repo.pending.first);
    final sentBadJson = <String>[];
    Future<SyncHttpReply> transport(
      String method,
      Uri uri,
      Map<String, String> headers,
      Map<String, dynamic>? body,
    ) async {
      if (uri.path == '/v1/restore-points/ref') {
        pointPosts++;
        return reply({});
      }
      if (method == 'GET') return emptyDownload();
      final events = body!['events'] as List;
      if (events.length > 1) {
        return reply({'error': 'event_conflict'}, status: 409);
      }
      if (events.single['event_id'] == 'bad') {
        badPosts++;
        sentBadJson.add(jsonEncode(events.single));
        return serverAcceptsBad
            ? reply({
                'event_ids': ['bad'],
              })
            : reply({'error': 'event_too_large'}, status: 413);
      }
      return reply({
        'event_ids': ['good'],
      });
    }

    final service = await makeService(repo, transport);
    await service.syncNow();
    expect(repo.pending.length, 1);
    expect(service.rejectedEvents.keys, ['bad']);
    service.dispose();
    final restarted = SyncService(repository: repo, request: transport);
    addTearDown(restarted.dispose);
    await restarted.initialize();
    final before = badPosts;
    await restarted.syncNow();
    expect(badPosts, before);
    await expectLater(
      restarted.createRestorePoint(
        pointId: 'test',
        generationId: 'initial',
        sourceEventId: 'test-source',
      ),
      throwsA(isA<SyncApiException>()),
    );
    expect(pointPosts, 0);

    // A repaired backend alone must not silently clear the durable rejection.
    // The explicit UI retry uses this method and resends the original event.
    serverAcceptsBad = true;
    await restarted.syncNow(force: true);
    expect(badPosts, before);
    expect(jsonEncode(repo.pending.single), originalJson);
    await restarted.retryRejectedEvents();
    expect(badPosts, before + 1);
    expect(sentBadJson, everyElement(originalJson));
    expect(repo.pending, isEmpty);
    expect(restarted.rejectedEvents, isEmpty);
    expect(restarted.error, isNull);

    final afterRetry = SyncService(repository: repo, request: transport);
    addTearDown(afterRetry.dispose);
    await afterRetry.initialize();
    expect(afterRetry.rejectedEvents, isEmpty);
  });
  test('a stalled page cannot loop or advance the durable cursor', () async {
    final repo = MemoryRepo();
    var gets = 0;
    final service = await makeService(repo, (method, uri, headers, body) async {
      gets++;
      final data = emptyDownload().body;
      data['has_more'] = true;
      return SyncHttpReply(200, data);
    });
    addTearDown(service.dispose);
    await service.syncNow();
    expect(gets, 1);
    expect(repo.cursor, 0);
    expect(service.error, 'invalid_service_data');
  });
  for (final failure in <(String, Object, String)>[
    ('timeout', TimeoutException('private diagnostic'), 'connection_timeout'),
    (
      'DNS',
      const SocketException("Failed host lookup: 'private.example'"),
      'dns_lookup_failed',
    ),
    (
      'connection',
      const SocketException('Connection refused: private diagnostic'),
      'connection_failed',
    ),
    (
      'native connection timeout',
      const SocketException(
        'HTTP connection timed out after private diagnostic',
      ),
      'connection_timeout',
    ),
    (
      'TLS',
      const HandshakeException('private certificate diagnostic'),
      'tls_handshake_failed',
    ),
    (
      'TLS certificate verification',
      const HandshakeException(
        'Handshake error in client',
        OSError('CERTIFICATE_VERIFY_FAILED: private certificate diagnostic', 1),
      ),
      'tls_certificate_verify_failed',
    ),
    (
      'TLS connection closed',
      const HandshakeException('Connection terminated during handshake'),
      'tls_connection_closed',
    ),
    (
      'TLS unexpected EOF',
      const HandshakeException(
        'Handshake error in client',
        OSError('UNEXPECTED_EOF_WHILE_READING: private diagnostic', 1),
      ),
      'tls_connection_closed',
    ),
    ('unknown', StateError('private local diagnostic'), 'sync_incomplete'),
  ]) {
    test(
      'sync failure classification ${failure.$1} preserves outbox and retry',
      () async {
        final repo = MemoryRepo()..pending.add(wire('retained'));
        var fail = true, requests = 0;
        final service = await makeService(repo, (
          method,
          uri,
          headers,
          body,
        ) async {
          requests++;
          if (fail) throw failure.$2;
          return method == 'POST'
              ? reply({
                  'event_ids': ['retained'],
                })
              : emptyDownload();
        });
        addTearDown(service.dispose);
        await service.syncNow();
        expect(service.error, failure.$3);
        expect(repo.pending.single['event_id'], 'retained');
        expect(repo.cursor, 0);
        expect(service.lastSync, isNull);
        expect(service.needsPairing, false);
        final beforeRetry = requests;
        await service.syncNow();
        expect(requests, beforeRetry); // The existing backoff still applies.
        fail = false;
        await service.syncNow(force: true);
        expect(repo.pending, isEmpty);
        expect(service.error, isNull);
        expect(service.lastSync, isNotNull);
      },
    );
  }
  test(
    'merge transaction failure retains the old cursor for a retry',
    () async {
      final repo = MemoryRepo()..failMerge = true;
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        final data = emptyDownload().body;
        data['events'] = [
          {...wire('remote'), 'seq': 1},
        ];
        data['cursor'] = 1;
        return SyncHttpReply(200, data);
      });
      addTearDown(service.dispose);
      await service.syncNow();
      expect(repo.cursor, 0);
      expect(service.error, 'local_merge_failed');
      expect(service.downloadedEvents, 0);
      repo.failMerge = false;
      await service.syncNow(force: true);
      expect(repo.cursor, 1);
      expect(repo.downloaded.length, 1);
      expect(service.downloadedEvents, 1);
    },
  );
  test('an in-flight download cannot merge after local unpair', () async {
    final repo = MemoryRepo();
    final gate = Completer<SyncHttpReply>();
    final service = await makeService(
      repo,
      (method, uri, headers, body) => gate.future,
    );
    addTearDown(service.dispose);
    final flight = service.syncNow();
    await Future<void>.delayed(Duration.zero);
    await service.unpairLocal();
    final data = emptyDownload().body;
    data['events'] = [
      {...wire('old-auth'), 'seq': 1},
    ];
    data['cursor'] = 1;
    gate.complete(SyncHttpReply(200, data));
    await flight;
    expect(repo.downloaded, isEmpty);
    expect(service.workspace, isNull);
    expect(service.lastSync, isNull);
    expect(service.needsPairing, false);
  });
  test(
    'authorization and protocol errors update direct management state',
    () async {
      final service = await makeService(
        MemoryRepo(),
        (method, uri, headers, body) async =>
            reply({'error': 'unauthorized'}, status: 401),
      );
      addTearDown(service.dispose);
      await expectLater(
        service.listDevices(),
        throwsA(isA<SyncApiException>()),
      );
      expect(service.needsPairing, true);
      expect(service.statusText, contains('重新配对'));
    },
  );
  group('content installation and complete export', () {
    late Directory temp;
    setUp(
      () async =>
          temp = await Directory.systemTemp.createTemp('shici-platform-test-'),
    );
    tearDown(() async => temp.delete(recursive: true));
    test(
      'hidden listening prompts use independent audio; activation is deferred',
      () async {
        final installed = await ContentPackage.install(
          contentZip(lookup: true),
          temp.path,
          activate: false,
        );
        expect(await File('${temp.path}/words.json').exists(), false);
        expect(
          installed.words.single.senses.last
              .toJson()['pronunciation']['audio_us'],
          '',
        );
        await ContentPackage.activate(installed, temp.path);
        expect(
          (await ContentPackage.activeEdition(temp.path))?.version,
          installed.version,
        );
      },
    );
    test('unpacking does not audit the listening repertoire', () async {
      final imported = await ContentPackage.install(
        contentZip(duplicateAudio: true),
        temp.path,
      );
      expect(
        (await ContentPackage.activeEdition(temp.path))?.version,
        imported.version,
      );
    });
    test('version path traversal is rejected before writing', () async {
      await expectLater(
        ContentPackage.install(contentZip(version: '../../escape'), temp.path),
        throwsFormatException,
      );
      expect(await Directory('${temp.path}/versions').exists(), false);
    });
    test(
      'unpacking passes migration identifiers to repository adoption',
      () async {
        final installed = await ContentPackage.install(
          contentZip(
            senseMigrations: {
              'old-sense': ['test-core'],
            },
          ),
          temp.path,
          activate: false,
        );
        expect(installed.senseMigrations, {
          'old-sense': ['test-core'],
        });
        expect(await ContentPackage.activeEdition(temp.path), isNull);
      },
    );
    test('concurrent same-version installation and missing-file repair retain activation', () async {
      final bytes = contentZip();
      final installed = await Future.wait([
        ContentPackage.install(bytes, temp.path),
        ContentPackage.install(bytes, temp.path),
      ]);
      expect(installed[0].version, installed[1].version);
      final active = (await ContentPackage.activeEdition(temp.path))?.version;
      final audio = File(
        '${temp.path}/${installed.first.words.single.audioUs}',
      );
      await audio.delete();
      await ContentPackage.install(bytes, temp.path, activate: false);
      expect(await audio.exists(), true);
      expect((await ContentPackage.activeEdition(temp.path))?.version, active);
    });
    test(
      'full export replaces only after complete bytes and removes staging',
      () async {
        final target = File('${temp.path}/backup.zip');
        await target.writeAsBytes([1, 2]);
        await FileExport.writeAtomically(
          target.path,
          Uint8List.fromList([3, 4, 5]),
        );
        expect(await target.readAsBytes(), [3, 4, 5]);
        expect((await temp.list().toList()).length, 1);
        final directory = Directory('${temp.path}/blocked.zip');
        await directory.create();
        await expectLater(
          FileExport.writeAtomically(directory.path, Uint8List.fromList([7])),
          throwsA(isA<FileSystemException>()),
        );
        expect(await target.readAsBytes(), [3, 4, 5]);
        expect((await temp.list().toList()).length, 2);
      },
    );
  });
  test('Windows reads its actual IANA zone; an unknown ID has visible UTC fallback', () async {
    if (!Platform.isWindows) return;
    final actual = await DeviceTimeZone.readWindows();
    expect(actual.iana, isNotNull);
    expect(actual.systemId, isNotEmpty);
    final unknown = DeviceTimeZone.fromWindowsId('synthetic-unknown');
    expect(unknown.initialZone, 'UTC');
    expect(unknown.warning, isNotNull);
  });
  test(
    'foreground network recovery notifies once and stops in background',
    () async {
      var snapshot = 'offline', notifications = 0;
      final monitor = ForegroundNetworkMonitor(
        onRestored: () => notifications++,
        interval: const Duration(milliseconds: 5),
        snapshotReader: () async => snapshot,
      );
      addTearDown(monitor.dispose);
      monitor.setForeground(true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      snapshot = 'online:changed-interface';
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(notifications, 1);
      monitor.setForeground(false);
      snapshot = 'online:another-interface';
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(notifications, 1);
    },
  );
}
