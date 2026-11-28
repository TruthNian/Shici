import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shici/sync/sync_service.dart';

// The adapter's scheduling contract is independent of SQLite worker duration.
// Keep a controlled native-write window so a second adoption can race the
// continuation deterministically, without any real service or private database.
class ControlledWriteRepository {
  Completer<void>? _window;
  final calls = <String>[];
  final waitingForWrite = Completer<void>();
  bool hasPendingEvents = true;
  bool get isWriting => _window != null;
  Future<void> get writesReady {
    if (_window != null && !waitingForWrite.isCompleted) {
      waitingForWrite.complete();
    }
    return _window?.future ?? Future<void>.value();
  }

  int get cursor => 7;
  int get pendingCount => 1;
  String get generationId => 'initial';
  String get deviceId => 'controlled-device';
  String? get pendingRemoteGeneration => null;
  String? get pendingPairingGeneration => null;
  void hold() => _window = Completer<void>();
  void release({bool holdAgain = false}) {
    final prior = _window!;
    _window = holdAgain ? Completer<void>() : null;
    prior.complete();
  }

  void record(String name) {
    if (isWriting) throw StateError('overlapping native adoption');
    calls.add(name);
  }

  void preparePairingWorkspace(Map<String, dynamic> workspace) =>
      record('prepare');
  void finishPairingWorkspace(Map<String, dynamic> workspace) =>
      record('finish');
  void acknowledgeEvents(List<String> ids) => record('ack');
  void mergeRemoteEvents(
    List<Map<String, dynamic>> events,
    int cursor, {
    Map<String, dynamic>? workspace,
  }) => record('merge');
  List<Map<String, dynamic>> pendingEvents({int limit = 50}) => hasPendingEvents
      ? [
          {'event_id': 'pending-original'},
        ]
      : [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test(
    'adapter writes wait through every native window while reads stay live',
    () async {
      final repo = ControlledWriteRepository()..hold();
      final adapter = RepositorySyncAdapter(repo);
      final writes = [
        adapter.preparePairingWorkspace({'generation_id': 'initial'}),
        adapter.finishPairingWorkspace({'generation_id': 'initial'}),
        adapter.acknowledgeEvents(['event-1']),
        adapter.mergeRemoteEvents([], 8),
      ];
      expect(repo.calls, isEmpty);
      expect(adapter.cursor, 7);
      expect(await adapter.pendingEvents(), [
        {'event_id': 'pending-original'},
      ]);
      repo.release(holdAgain: true);
      await Future<void>.delayed(Duration.zero);
      expect(repo.calls, isEmpty);
      repo.release();
      await Future.wait(writes);
      expect(repo.calls, ['prepare', 'finish', 'ack', 'merge']);
    },
  );

  test('ready mutation has no empty await before its SQLite entry', () async {
    final repo = ControlledWriteRepository();
    final adapter = RepositorySyncAdapter(repo);
    final applied = adapter.acknowledgeEvents(['event-1']);
    // A new worker may take the next turn only after the synchronous mutation.
    repo.hold();
    expect(repo.calls, ['ack']);
    await applied;
    repo.release();
  });

  test('queued remote merge is cancelled after credentials change', () async {
    final repo = ControlledWriteRepository()
      ..hasPendingEvents = false
      ..hold();
    final received = Completer<void>();
    final service = SyncService(
      repository: RepositorySyncAdapter(repo),
      request: (method, uri, headers, body) async {
        expect(method, 'GET');
        expect(uri.path, '/v1/events');
        received.complete();
        return const SyncHttpReply(200, {
          'protocol': syncProtocol,
          'events': [],
          'cursor': 7,
          'has_more': false,
          'workspace': {
            'generation_id': 'initial',
            'revision': 1,
            'config': {},
          },
        });
      },
    );
    addTearDown(service.dispose);
    await service.installCredentials(
      DeviceCredentials(
        deviceId: 'controlled-device',
        token: List.filled(40, 'x').join(),
      ),
    );
    final syncing = service.syncNow();
    await received.future;
    await repo.waitingForWrite.future;
    expect(service.needsUpdate, isFalse);
    expect(service.error, isNull);
    expect(service.syncing, isTrue);
    expect(repo.calls, isEmpty);
    await service.unpairLocal();
    repo.release();
    await syncing;
    expect(repo.calls, isEmpty);
    expect(service.paired, isFalse);
    expect(service.error, isNull);
  });
}
