import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'pairing_link.dart';
import 'session_frame_upload.dart';
import 'upload_batch.dart';

const syncProtocol = 3;
const defaultSyncEndpoint = String.fromEnvironment('SHICI_SYNC_ENDPOINT');

/// Repository owns SQLite transactions; network completion never moves the
/// durable cursor before the downloaded events have committed.
abstract interface class SyncRepository {
  int get cursor;
  int get pendingCount;
  String get generationId;
  String? get pendingRemoteGeneration;
  String? get pendingPairingGeneration;
  Future<void> preparePairingWorkspace(Map<String, dynamic> workspace);
  Future<void> finishPairingWorkspace(Map<String, dynamic> workspace);
  Future<List<Map<String, dynamic>>> pendingEvents({int limit = 50});
  Future<void> acknowledgeEvents(List<String> ids);
  Future<void> mergeRemoteEvents(
    List<Map<String, dynamic>> events,
    int cursor, {
    Map<String, dynamic>? workspace,
  });
}

/// Keeps the domain/data layer independent of the transport implementation.
class RepositorySyncAdapter implements SyncRepository {
  RepositorySyncAdapter(this.repository);
  final dynamic repository;

  Future<T> _whenWritable<T>(FutureOr<T> Function() operation) async {
    // A native worker may hold a short adoption transaction. Keep networking
    // and WAL reads live, but apply downloaded/acknowledged state afterwards.
    // Recheck after every wait: another window may open before this continuation.
    while (repository.isWriting as bool) {
      await (repository.writesReady as Future<void>);
    }
    return operation();
  }

  @override
  int get cursor => repository.cursor as int;
  @override
  int get pendingCount => repository.pendingCount as int;
  @override
  String get generationId => repository.generationId as String;
  @override
  String? get pendingRemoteGeneration =>
      repository.pendingRemoteGeneration as String?;
  @override
  String? get pendingPairingGeneration =>
      repository.pendingPairingGeneration as String?;
  @override
  Future<void> preparePairingWorkspace(Map<String, dynamic> workspace) =>
      _whenWritable<void>(() {
        repository.preparePairingWorkspace(workspace);
      });
  @override
  Future<void> finishPairingWorkspace(Map<String, dynamic> workspace) =>
      _whenWritable<void>(() {
        repository.finishPairingWorkspace(workspace);
      });
  @override
  Future<List<Map<String, dynamic>>> pendingEvents({int limit = 50}) async =>
      List<Map<String, dynamic>>.from(
        await repository.pendingEvents(limit: limit) as List,
      );
  @override
  Future<void> acknowledgeEvents(List<String> ids) => _whenWritable<void>(() {
    repository.acknowledgeEvents(ids);
  });
  @override
  Future<void> mergeRemoteEvents(
    List<Map<String, dynamic>> events,
    int cursor, {
    Map<String, dynamic>? workspace,
  }) => _whenWritable<void>(() {
    repository.mergeRemoteEvents(events, cursor, workspace: workspace);
  });
}

class DeviceCredentials {
  const DeviceCredentials({
    required this.deviceId,
    required this.token,
    this.endpoint = defaultSyncEndpoint,
    this.workspaceId = 'main',
  });
  final String deviceId, token, endpoint, workspaceId;
  Map<String, dynamic> toJson() => {
    'device_id': deviceId,
    'token': token,
    'endpoint': endpoint,
    'workspace_id': workspaceId,
  };
  factory DeviceCredentials.fromJson(Map<String, dynamic> value) {
    if (value['endpoint'] != null && value['endpoint'] is! String ||
        value['device_id'] is! String ||
        value['token'] is! String ||
        value['workspace_id'] != null && value['workspace_id'] is! String) {
      throw const FormatException('设备凭据格式不合法');
    }
    final endpoint = normalizeSyncEndpoint(
      value['endpoint'] as String? ?? defaultSyncEndpoint,
    );
    final id = value['device_id'] as String? ?? '';
    final token = value['token'] as String? ?? '';
    if (!RegExp(r'^[A-Za-z0-9._:-]{1,128}$').hasMatch(id) ||
        token.length < 32 ||
        token.length > 256 ||
        RegExp(r'\s').hasMatch(token) ||
        !RegExp(r'^[A-Za-z0-9._:-]{1,128}$')
            .hasMatch(value['workspace_id'] as String? ?? 'main')) {
      throw const FormatException('设备凭据不完整');
    }
    return DeviceCredentials(
      deviceId: id,
      token: token,
      endpoint: endpoint,
      workspaceId: value['workspace_id'] as String? ?? 'main',
    );
  }
}

/// Injectable transport keeps protocol/race tests entirely off real services.
class SyncHttpReply {
  const SyncHttpReply(this.status, this.body);
  final int status;
  final Map<String, dynamic> body;
}

typedef SyncRequest = Future<SyncHttpReply> Function(
  String method,
  Uri uri,
  Map<String, String> headers,
  Map<String, dynamic>? body,
);

class _CredentialsChanged implements Exception {}

class SyncApiException implements Exception {
  const SyncApiException(this.status, this.code, [this.body = const {}]);
  final int status;
  final String code;
  final Map<String, dynamic> body;
  @override
  String toString() => '同步错误 $status：$code';
}

// Created only for HTTP error replies. Local ACK/repository validation may
// also use 5xx codes, but must terminate without entering the read fallback.
class _ServerApiException extends SyncApiException {
  const _ServerApiException(super.status, super.code, super.body);
}

class _PendingPairingClaim {
  const _PendingPairingClaim(this.value);
  final Map<String, dynamic> value;
  String get id => value['claim_id'] as String;
  String get endpoint => value['endpoint'] as String;
  String get deviceId => value['device_id'] as String;
  String get token => value['device_token'] as String;
  String get code => value['code'] as String;
  String? get workspaceId => value['workspace_id'] as String?;
}

typedef _EventPage = ({
  Map<String, dynamic> workspace,
  List<Map<String, dynamic>> events,
  int cursor,
  int? head,
  bool more,
});

class SyncService extends ChangeNotifier {
  SyncService({
    required this.repository,
    FlutterSecureStorage? storage,
    HttpClient? client,
    SyncRequest? request,
  }) : _storage = storage ?? const FlutterSecureStorage(),
       _client = client ?? HttpClient(),
       // Keep the public injection name for isolated transport tests.
       // ignore: prefer_initializing_formals
       _request = request {
    // Bound connection creation with the SDK deadline as well as our waiting
    // deadline. This does not guarantee immediate release of a stalled TLS
    // handshake. Later request/response cleanup stays scoped to each operation.
    _client.connectionTimeout = const Duration(seconds: 10);
  }
  final SyncRepository repository;
  final FlutterSecureStorage _storage;
  final HttpClient _client;
  final SyncRequest? _request;
  static const _credentialKey = bool.fromEnvironment('SHICI_QA')
      ? 'shici.sync.device.v1.qa'
      : 'shici.sync.device.v1';
  DeviceCredentials? _credentials;
  int _credentialEpoch = 0;
  bool _credentialTransition = false;
  Future<void>? _credentialPersistence;
  DeviceCredentials? get credentials => _credentials;
  bool get paired => _credentials != null;
  bool get hasPendingPairing => _pendingClaim != null;
  String? get pendingPairingDeviceId => _pendingClaim?.deviceId;
  (String, String)? _lastScope;
  String? get boundEndpoint => _credentials?.endpoint ?? _lastScope?.$1;
  String? get _boundWorkspace => _credentials?.workspaceId ?? _lastScope?.$2;
  String get pairingEndpoint =>
      boundEndpoint ?? _pendingClaim?.endpoint ?? defaultSyncEndpoint;
  _PendingPairingClaim? _pendingClaim;
  String get _pendingClaimKey => '$_credentialKey.pending_claim.v1';
  String get _lastScopeKey => '$_credentialKey.last_scope.v1';
  bool syncing = false;
  bool needsPairing = false;
  bool needsUpdate = false;
  String? error;
  DateTime? lastSync;
  int downloadedEvents = 0;
  Map<String, dynamic>? workspace;
  final Map<String, String> rejectedEvents = {};
  final Set<String> _recoveryRetried = {};
  int _recoveryPayloadBytes = 0;
  int _historySinglePayloadBytes = 0;
  // A small first upload also fits the structural Worker's CPU budget before
  // any authorized reply has advertised its current request limit.
  static const _defaultEventUploadBytes = 49152;
  int _eventUploadBytes = _defaultEventUploadBytes;
  final _sessionFrameUploads = SessionFrameUploads();
  Timer? _poll;
  bool _disposed = false, _again = false;
  int? _againEpoch, _forcedAgainEpoch;
  bool _claimingPair = false;
  int _failures = 0;
  DateTime? _nextTry;
  Future<void>? _flight;
  Future<void>? _uploadFlight;
  int? _uploadEpoch;

  String get statusText {
    if (needsUpdate) return '请更新应用；本地学习仍可继续';
    if (needsPairing) return '设备授权失效，请重新配对';
    if (!paired) return '未配对';
    if (syncing) {
      return downloadedEvents == 0
          ? '正在同步'
          : '正在同步 · 已接收 $downloadedEvents 条记录';
    }
    if (rejectedEvents.isNotEmpty) return '${rejectedEvents.length} 条记录待检查';
    if (error == 'invalid_service_data' ||
        error == 'local_merge_failed' ||
        error?.startsWith('invalid_') == true) {
      return '同步数据待检查；记录已保存在本机';
    }
    if (error == 'connection_timeout') return '连接超时；记录已保存在本机';
    if (error == 'dns_lookup_failed') return '同步服务地址解析失败；记录已保存在本机';
    if (error == 'connection_failed') return '暂时无法连接同步服务；记录已保存在本机';
    if (error == 'tls_certificate_verify_failed') return '安全证书校验失败；记录已保存在本机';
    if (error == 'tls_connection_closed') return '安全连接在建立时中断；记录已保存在本机';
    if (error == 'tls_handshake_failed') return '安全连接未能建立；记录已保存在本机';
    if (error != null) return '同步暂未完成；记录已保存在本机';
    if (repository.pendingPairingGeneration != null) {
      return '已有学习进度尚未接收完整，请继续同步';
    }
    if (repository.pendingRemoteGeneration != null) {
      return '学习进度尚未接入，请到设置确认';
    }
    if (repository.pendingCount > 0) {
      return '本地已保存 · ${repository.pendingCount} 条待上传';
    }
    if (lastSync == null) return '准备同步';
    return '已同步 ${lastSync!.toLocal().hour.toString().padLeft(2, '0')}:${lastSync!.toLocal().minute.toString().padLeft(2, '0')}';
  }

  Future<void> initialize({bool resumePending = true}) async {
    final epoch = _credentialEpoch;
    try {
      final text = await _storage.read(key: _credentialKey);
      _checkEpoch(epoch);
      if (text != null) {
        final value = jsonDecode(text);
        if (value is! Map<String, dynamic>) {
          throw const FormatException('设备凭据格式不合法');
        }
        _credentials = DeviceCredentials.fromJson(value);
        await _readRejectedEvents();
        _checkEpoch(epoch);
      } else {
        final scope = await _storage.read(key: _lastScopeKey);
        _checkEpoch(epoch);
        if (scope != null) {
          final value = jsonDecode(scope) as Map;
          _lastScope = (
            normalizeSyncEndpoint(value['endpoint'] as String),
            value['workspace_id'] as String,
          );
        }
      }
    } catch (_) {
      if (_disposed || epoch != _credentialEpoch) return;
      _credentials = null;
      needsPairing = true;
      error = '设备凭据不可用，请重新配对；本地记录仍保留';
    }
    _notify();
    try {
      final raw = await _storage.read(key: _pendingClaimKey);
      _checkEpoch(epoch);
      if (raw != null) {
        final value = Map<String, dynamic>.from(jsonDecode(raw) as Map);
        final candidate = DeviceCredentials.fromJson({
          ...value,
          'token': value['device_token'],
          'workspace_id': value['workspace_id'] ?? 'main',
        });
        if (value['claim_id'] is! String ||
            !RegExp(r'^[A-Za-z0-9._:-]{1,128}$')
                .hasMatch(value['claim_id'] as String) ||
            value['code'] is! String ||
            value['name'] is! String ||
            !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(candidate.token)) {
          throw const FormatException('配对恢复信息不可用');
        }
        if (_credentials != null &&
            _credentials!.token != candidate.token &&
            _credentials!.token != value['previous_token']) {
          // Another authorized install superseded this pending operation.
          await _persistCredentials(() async {
            _checkEpoch(epoch);
            await _storage.delete(key: _pendingClaimKey);
          });
          return;
        }
        _pendingClaim = _PendingPairingClaim(value);
        final claimId = _pendingClaim!.id;
        if (resumePending) {
          unawaited(
            resumePendingPairing().catchError((Object _) {
              if (!_disposed && _pendingClaim?.id == claimId) {
                error = 'pairing_incomplete';
                _notify();
              }
            }),
          );
        }
      }
    } catch (_) {
      if (!_disposed && epoch == _credentialEpoch) {
        error = 'pairing_recovery_unavailable';
        _notify();
      }
    }
  }

  /// Called only for an authorized first-device runtime import or a successful
  /// pairing response. Credentials never enter app assets, SQLite or backups.
  Future<void> installCredentials(
    DeviceCredentials credentials, {
    bool notify = true,
    bool preservePendingPairing = false,
  }) async {
    final normalized = DeviceCredentials.fromJson(credentials.toJson());
    final epoch = ++_credentialEpoch;
    _credentialTransition = true;
    try {
      await _persistCredentials(() async {
        await _storage.write(
          key: _credentialKey,
          value: jsonEncode(normalized.toJson()),
        );
        if (!preservePendingPairing) {
          // A failed write preserves the old pending claim. After a successful
          // write its token also invalidates stale claims across a cleanup crash.
          try {
            await _storage.delete(key: _pendingClaimKey);
          } catch (_) {}
        }
      });
      _checkEpoch(epoch);
      _credentials = normalized;
      if (!preservePendingPairing) _pendingClaim = null;
      rejectedEvents.clear();
      _recoveryRetried.clear();
      _recoveryPayloadBytes = 0;
      _historySinglePayloadBytes = 0;
      _eventUploadBytes = _defaultEventUploadBytes;
      _sessionFrameUploads.clear();
      await _readRejectedEvents();
      _checkEpoch(epoch);
      needsPairing = false;
      needsUpdate = false;
      error = null;
      _failures = 0;
      _nextTry = null;
      lastSync = null;
      workspace = null;
    } finally {
      if (epoch == _credentialEpoch) {
        _credentialTransition = false;
        if (notify) _notify();
      }
    }
  }

  Future<void> unpairLocal() async {
    final epoch = ++_credentialEpoch;
    _credentialTransition = true;
    final previous = _credentials;
    try {
      await _persistCredentials(() async {
        if (previous != null) {
          // The cursor and event log still belong to this server after revoke.
          await _storage.write(
            key: _lastScopeKey,
            value: jsonEncode({
              'endpoint': previous.endpoint,
              'workspace_id': previous.workspaceId,
            }),
          );
        }
        await _storage.delete(key: _pendingClaimKey);
        await _storage.delete(key: _credentialKey);
      });
      _checkEpoch(epoch);
      if (previous != null) {
        _lastScope = (previous.endpoint, previous.workspaceId);
      }
      _credentials = null;
      _pendingClaim = null;
      needsPairing = false;
      workspace = null;
      rejectedEvents.clear();
      _recoveryRetried.clear();
      _recoveryPayloadBytes = 0;
      _historySinglePayloadBytes = 0;
      _eventUploadBytes = _defaultEventUploadBytes;
      _sessionFrameUploads.clear();
      lastSync = null;
      error = null;
    } finally {
      if (epoch == _credentialEpoch) {
        _credentialTransition = false;
        _notify();
      }
    }
  }

  Future<void> _persistCredentials(Future<void> Function() operation) {
    // Platform storage calls can finish out of order. Preserve invocation order
    // on disk as well as the epoch guard on the in-memory identity. An idle
    // queue starts in the caller's zone, without a constructor-zone Future.
    final previous = _credentialPersistence;
    final persisted = previous == null
        ? Future<void>.sync(operation)
        : previous.then((_) => operation());
    late final Future<void> tail;
    void settled() {
      if (identical(_credentialPersistence, tail)) {
        _credentialPersistence = null;
      }
    }

    tail = persisted.then<void>(
      (_) => settled(),
      onError: (Object _) => settled(),
    );
    _credentialPersistence = tail;
    return persisted;
  }

  void setForeground(bool value) {
    _poll?.cancel();
    _poll = null;
    if (value && !_disposed) {
      unawaited(syncNow(force: true));
      _poll = Timer.periodic(
        // Answer/settings commits request sync through localSaved(). This is
        // the foreground fallback for remote changes and interrupted sends,
        // rather than a network/repository refresh every ten seconds.
        const Duration(minutes: 1),
        (_) => unawaited(syncNow()),
      );
    }
  }

  void localSaved() {
    if (_disposed) return;
    if (_flight != null) {
      // A successful flight catches saves made during its download. A failed
      // flight leaves them durable in outbox and consumes this automatic retry.
      _again = true;
      _againEpoch = _credentialEpoch;
      return;
    }
    unawaited(syncNow());
  }

  void networkRestored() {
    unawaited(syncNow(force: true));
  }

  bool _repositoryIdentityMatches() {
    final target = repository;
    if (_credentials != null &&
        target is RepositorySyncAdapter &&
        target.repository.deviceId != _credentials!.deviceId) {
      needsPairing = true;
      error = 'device_identity_mismatch';
      _notify();
      return false;
    }
    return true;
  }

  Future<void> syncNow({bool force = false}) {
    if (_disposed || _credentialTransition || _claimingPair) {
      return Future.value();
    }
    if (!_repositoryIdentityMatches()) return Future.value();
    if (!paired || needsPairing || needsUpdate) {
      return Future.value();
    }
    if (_flight != null) {
      if (force) _forcedAgainEpoch = _credentialEpoch;
      return _flight!;
    }
    if (!force && _nextTry != null && DateTime.now().isBefore(_nextTry!)) {
      return Future.value();
    }
    final completer = Completer<void>();
    final epoch = _credentialEpoch;
    _flight = completer.future;
    unawaited(() async {
      syncing = true;
      downloadedEvents = 0;
      _notify();
      try {
        do {
          _again = false;
          _againEpoch = null;
          if (_forcedAgainEpoch == epoch) _forcedAgainEpoch = null;
          try {
            await _upload(epoch);
          } on _ServerApiException catch (failure) {
            if (failure.status < 500 || failure.status >= 600) rethrow;
            // Writes can be unavailable while reads still work (for example,
            // full server storage). Receive the existing history without
            // treating it as an upload ACK or completing this sync attempt.
            // If that read also fails, its authorization/merge/transport error
            // takes precedence. Both paths retain the unsent local records.
            await _download(epoch);
            rethrow;
          }
          final joining = repository.pendingPairingGeneration != null;
          await _download(epoch);
          final recovered = await _retryCompatibleRejections(epoch);
          if (recovered ||
              joining && repository.pendingPairingGeneration == null) {
            await _upload(epoch);
          }
        } while (!_disposed &&
            (_again && _againEpoch == epoch || _forcedAgainEpoch == epoch));
        _checkEpoch(epoch);
        _failures = 0;
        _nextTry = null;
        error = null;
        lastSync = DateTime.now();
      } on _CredentialsChanged {
        // An old in-flight result may not acknowledge or merge after re-pairing.
      } on SyncApiException catch (e) {
        if (_disposed || epoch != _credentialEpoch) return;
        if (e.status == 401) needsPairing = true;
        if (e.status == 426) needsUpdate = true;
        error = e.code;
        _backoff();
      } on FormatException {
        if (_disposed || epoch != _credentialEpoch) return;
        error = 'invalid_service_data';
        _backoff();
      } on TimeoutException {
        if (_disposed || epoch != _credentialEpoch) return;
        error = 'connection_timeout';
        _backoff();
      } on SocketException catch (e) {
        if (_disposed || epoch != _credentialEpoch) return;
        // The Dart SDK identifies its DNS lookup failure with this prefix.
        // Inspect only to classify; never retain the message, hostname or OS data.
        error = e.message.startsWith('Failed host lookup:')
            ? 'dns_lookup_failed'
            : e.message.startsWith('HTTP connection timed out after ')
            ? 'connection_timeout'
            : 'connection_failed';
        _backoff();
      } on HandshakeException catch (e) {
        if (_disposed || epoch != _credentialEpoch) return;
        error = _handshakeFailureCode(e);
        _backoff();
      } catch (_) {
        if (_disposed || epoch != _credentialEpoch) return;
        // Unknown transport/repository/programming failures are not evidence
        // that the device network is unavailable.
        error = 'sync_incomplete';
        _backoff();
      } finally {
        syncing = false;
        _flight = null;
        final retryEpoch = _credentialEpoch;
        final retry =
            _again && _againEpoch == retryEpoch ||
            _forcedAgainEpoch == retryEpoch;
        _again = false;
        _againEpoch = null;
        _forcedAgainEpoch = null;
        _notify();
        completer.complete();
        // A restored network/manual action survives one failed flight. Its
        // identity must still be current, and a listener may already have
        // started the requested next flight during the completion notification.
        if (retry &&
            retryEpoch == _credentialEpoch &&
            _flight == null &&
            !_disposed &&
            paired &&
            !needsPairing &&
            !needsUpdate) {
          unawaited(syncNow(force: true));
        }
      }
    }());
    return completer.future;
  }

  String _handshakeFailureCode(HandshakeException exception) {
    // Native TLS details commonly live in osError.message, not message.
    // Match only known markers immediately; retain only the whitelist code.
    bool has(String marker) =>
        exception.message.contains(marker) ||
        (exception.osError?.message.contains(marker) ?? false);
    if (has('CERTIFICATE_VERIFY_FAILED')) {
      return 'tls_certificate_verify_failed';
    }
    if (has('Connection terminated during handshake') ||
        has('UNEXPECTED_EOF_WHILE_READING')) {
      return 'tls_connection_closed';
    }
    return 'tls_handshake_failed';
  }

  void _backoff() {
    // Automatic saves queued during the failed request must not defeat the
    // deadline below. Manual retry/network restoration can explicitly force it.
    _again = false;
    _againEpoch = null;
    _failures = (_failures + 1).clamp(1, 6);
    _nextTry = DateTime.now().add(
      Duration(seconds: (5 * (1 << _failures)).clamp(10, 300)),
    );
  }

  void _checkEpoch(int epoch) {
    if (_disposed || epoch != _credentialEpoch) throw _CredentialsChanged();
  }

  String get _rejectedKey =>
      '$_credentialKey.rejected.${_credentials!.workspaceId}.${_credentials!.deviceId}';

  Future<void> _readRejectedEvents() async {
    if (_credentials == null) return;
    final epoch = _credentialEpoch;
    final key = _rejectedKey;
    try {
      final raw = await _storage.read(key: key);
      if (_disposed || epoch != _credentialEpoch) return;
      if (raw == null) return;
      final value = jsonDecode(raw);
      if (value is Map) {
        final rejected = value['format'] == 2
            ? value['rejected_events']
            : value;
        if (rejected is! Map) return;
        for (final entry in rejected.entries) {
          if (entry.key is String && entry.value is String) {
            rejectedEvents[entry.key as String] = entry.value as String;
          }
        }
        if (value['format'] == 2 && value['recovery_retried'] is List) {
          _recoveryRetried.addAll(
            (value['recovery_retried'] as List).whereType<String>(),
          );
        }
      }
    } catch (_) {
      // Only the diagnostic list is discarded; all records remain in outbox.
    }
  }

  Future<void> retryRejectedEvents() async {
    final epoch = _credentialEpoch;
    rejectedEvents.clear();
    _recoveryRetried.clear();
    if (paired) await _storage.delete(key: _rejectedKey);
    _checkEpoch(epoch);
    _notify();
    await syncNow(force: true);
  }

  String _rejectionState(Map<String, String> rejected, Set<String> retried) =>
      jsonEncode({
        'format': 2,
        'rejected_events': rejected,
        'recovery_retried': retried.toList(),
      });

  Future<bool> _retryCompatibleRejections(int epoch) async {
    if (_recoveryPayloadBytes < 524288 || rejectedEvents.isEmpty) return false;
    final pending = await repository.pendingEvents(
      limit: rejectedEvents.length + 50,
    );
    _checkEpoch(epoch);
    final eligible = <String>{};
    const recoveryTypes = {'restore_point', 'generation_restored'};
    for (final event in pending) {
      final id = event['event_id'];
      if (id is! String ||
          rejectedEvents[id] != 'event_too_large' ||
          _recoveryRetried.contains(id) ||
          !_validRecoveryWire(event) ||
          event['device_id'] != _credentials?.deviceId) {
        continue;
      }
      final payload = event['payload'];
      if (payload is! Map) continue;
      var compatible = recoveryTypes.contains(event['type']);
      var budget = _recoveryPayloadBytes;
      if (event['type'] == 'history_imported' &&
          payload['format'] == 1 &&
          payload['events'] is List) {
        final originals = payload['events'] as List;
        compatible =
            originals.length == 1 &&
            originals.single is Map &&
            _validRecoveryWire(originals.single as Map) &&
            {
              ...recoveryTypes,
              'content_revision',
            }.contains((originals.single as Map)['type']) &&
            utf8
                    .encode(jsonEncode((originals.single as Map)['payload']))
                    .length <=
                _recoveryPayloadBytes;
        budget = _historySinglePayloadBytes;
      }
      final bytes = utf8.encode(jsonEncode(payload)).length;
      if (compatible && bytes > 131072 && bytes <= budget) {
        eligible.add(id);
      }
    }
    if (eligible.isEmpty) return false;
    final rejected = Map<String, String>.from(rejectedEvents)
      ..removeWhere((id, _) => eligible.contains(id));
    final retried = {..._recoveryRetried, ...eligible};
    await _storage.write(
      key: _rejectedKey,
      value: _rejectionState(rejected, retried),
    );
    _checkEpoch(epoch);
    rejectedEvents
      ..clear()
      ..addAll(rejected);
    _recoveryRetried
      ..clear()
      ..addAll(retried);
    return true;
  }

  bool _validRecoveryWire(Map event) {
    final id = RegExp(r'^[A-Za-z0-9._:-]{1,128}$');
    for (final key in ['event_id', 'device_id', 'generation_id', 'type']) {
      if (event[key] is! String || !id.hasMatch(event[key] as String)) {
        return false;
      }
    }
    return event['device_seq'] is int &&
        (event['device_seq'] as int) > 0 &&
        event['occurred_at'] is String &&
        DateTime.tryParse(event['occurred_at'] as String) != null &&
        event['learning_day'] is String &&
        RegExp(r'^\d{4}-\d{2}-\d{2}$')
            .hasMatch(event['learning_day'] as String) &&
        event['payload'] is Map;
  }

  List<String> _acknowledged(
    Map<String, dynamic> response,
    List<Map<String, dynamic>> sent,
  ) {
    final ids = response['event_ids'];
    final expected = sent.map((event) => event['event_id']).toSet();
    if (ids is! List ||
        ids.length != expected.length ||
        ids.any((id) => id is! String || !expected.remove(id))) {
      throw const SyncApiException(502, 'invalid_event_acknowledgement');
    }
    return List<String>.from(ids);
  }

  Future<void> _writeRepository(int epoch, Future<void> Function() operation) {
    final target = repository;
    if (target is RepositorySyncAdapter) {
      return target._whenWritable<void>(() {
        // The native adoption wait is an asynchronous boundary: pairing may
        // have changed while it was parked, after the HTTP response check.
        _checkEpoch(epoch);
        return operation();
      });
    }
    _checkEpoch(epoch);
    return operation();
  }

  Future<void> _upload(int epoch) async {
    _checkEpoch(epoch);
    if (_uploadEpoch == epoch && _uploadFlight != null) {
      await _uploadFlight;
      return;
    }
    final flight = _performUpload(epoch);
    _uploadEpoch = epoch;
    _uploadFlight = flight;
    try {
      await flight;
    } finally {
      if (identical(_uploadFlight, flight)) {
        _uploadFlight = null;
        _uploadEpoch = null;
      }
    }
  }

  Future<void> _performUpload(int epoch) async {
    var maxEvents = 50;
    while (!_disposed) {
      // Fetch beyond quarantined rows so a malformed event cannot block later
      // valid records; pending events remain durable for diagnosis/revision.
      final pending = await repository.pendingEvents(
        limit: rejectedEvents.length + 50,
      );
      _checkEpoch(epoch);
      final batch = chooseUploadBatch(
        pending.where(
          (event) => !rejectedEvents.containsKey(event['event_id']),
        ),
        maxBytes: _eventUploadBytes,
        maxEvents: maxEvents,
      );
      if (batch.isEmpty) return;
      try {
        final acknowledged = await _sendEvents(epoch, batch);
        _checkEpoch(epoch);
        await _writeRepository(
          epoch,
          () => repository.acknowledgeEvents(acknowledged),
        );
      } on SyncApiException catch (e) {
        _checkEpoch(epoch);
        if (e.status == 413 && e.code == 'batch_requires_smaller_upload') {
          // _api has already learned an authorized budget from this reply.
          // Also reduce the count so an absent/inconsistent hint cannot retry
          // this same batch forever. A batch-only rejection does not prove
          // any individual immutable event invalid, including a large restore.
          if (batch.length == 1) rethrow;
          maxEvents = batch.length ~/ 2;
          continue;
        }
        if (![400, 403, 409, 413].contains(e.status)) rethrow;
        for (final event in batch) {
          final id = event['event_id'] as String;
          try {
            final acknowledged = await _sendEvents(epoch, [event]);
            _checkEpoch(epoch);
            await _writeRepository(
              epoch,
              () => repository.acknowledgeEvents(acknowledged),
            );
          } on SyncApiException catch (single) {
            _checkEpoch(epoch);
            if (single.status == 413 &&
                single.code == 'batch_requires_smaller_upload') {
              rethrow;
            }
            if (![400, 403, 409, 413].contains(single.status)) rethrow;
            rejectedEvents[id] = single.code;
            await _storage.write(
              key: _rejectedKey,
              value: _rejectionState(rejectedEvents, _recoveryRetried),
            );
          }
        }
      }
    }
  }

  Future<List<String>> _sendEvents(
    int epoch,
    List<Map<String, dynamic>> batch,
  ) async {
    Future<List<String>> send() async {
      final SessionFrameBatch frame;
      try {
        frame = _sessionFrameUploads.prepare(batch);
      } on FormatException {
        throw const SyncApiException(400, 'invalid_session_frame');
      }
      final response = await _api(
        'POST',
        '/v1/events',
        body: frame.body,
        credentialEpoch: epoch,
      );
      _checkEpoch(epoch);
      final acknowledged = _acknowledged(response, batch);
      _sessionFrameUploads.acknowledge(frame);
      return acknowledged;
    }

    try {
      return await send();
    } on SyncApiException catch (error) {
      _checkEpoch(epoch);
      if (error.status != 409 || error.code != 'session_part_missing') rethrow;
      _sessionFrameUploads.clear();
      return send();
    }
  }

  Future<_EventPage> _eventPage(int epoch, int after, {int? through}) async {
    final boundary = through == null ? '' : '&through=$through';
    final response = await _api(
      'GET',
      '/v1/events?after=$after&limit=500$boundary',
      credentialEpoch: epoch,
    );
    final remote = Map<String, dynamic>.from(response['workspace'] as Map);
    remote['active_generation'] = remote['generation_id'];
    final events = (response['events'] as List).cast<Map<String, dynamic>>();
    final cursor = response['cursor'] as int;
    final head = response['head_cursor'] as int?;
    final more = response['has_more'] == true;
    var sequence = after;
    for (final event in events) {
      final seq = event['seq'];
      if (seq is! int ||
          seq <= sequence ||
          (through != null && seq > through)) {
        throw const FormatException('下载事件顺序不合法');
      }
      sequence = seq;
    }
    if (cursor != sequence ||
        more && events.isEmpty ||
        through != null && (head == null || head < through)) {
      throw const FormatException('下载游标不合法');
    }
    return (
      workspace: remote,
      events: events,
      cursor: cursor,
      head: head,
      more: more,
    );
  }

  Future<void> _storePage(
    int epoch,
    List<Map<String, dynamic>> events,
    int cursor,
    Map<String, dynamic> remote,
  ) async {
    try {
      await _writeRepository(
        epoch,
        () => repository.mergeRemoteEvents(events, cursor, workspace: remote),
      );
    } on _CredentialsChanged {
      rethrow;
    } catch (_) {
      throw const SyncApiException(503, 'local_merge_failed');
    }
    _checkEpoch(epoch);
    _rememberWorkspace(remote);
    downloadedEvents += events.length;
    _notify();
  }

  // The server describes an append-only prefix. Reads within that prefix may
  // finish in any order; SQLite only sees complete windows in cursor order.
  Future<bool> _catchUp(int epoch, _EventPage first) async {
    final rangeSize = (first.events.length * 3 ~/ 2).clamp(1, 40);
    const concurrentRanges = 16;
    final head = first.head!;
    final remote = first.workspace;
    var current = true;
    Future<_EventPage?> readRange(int after, int end) async {
      try {
        final page = await _eventPage(epoch, after, through: end);
        return page.workspace['workspace_id'] == remote['workspace_id'] &&
                page.workspace['revision'] == remote['revision']
            ? page
            : null;
      } on TimeoutException {
        return null;
      } on SocketException {
        return null;
      } on _ServerApiException catch (error) {
        if (error.status < 500) rethrow;
        return null;
      }
    }

    while (repository.cursor < head && !_disposed) {
      final after = repository.cursor;
      final end = min(head, after + rangeSize * concurrentRanges);
      final bounds = [
        for (var start = after; start < end; start += rangeSize)
          (start: start, end: min(start + rangeSize, end)),
      ];
      // Buffer only one bounded page per lane. Oversized single events can
      // advance without filling memory with every event in the whole window.
      final pages = await Future.wait([
        for (final range in bounds) readRange(range.start, range.end),
      ]);
      if (pages.any((page) => page == null)) return false;
      final events = <Map<String, dynamic>>[];
      for (var i = 0; i < pages.length; i++) {
        final boundary = bounds[i].end;
        var page = pages[i]!;
        current = current && page.head == head;
        while (page.more) {
          events.addAll(page.events);
          await _storePage(epoch, events, page.cursor, remote);
          events.clear();
          final next = await readRange(page.cursor, boundary);
          if (next == null) return false;
          page = next;
          current = current && page.head == head;
        }
        events.addAll(page.events);
      }
      await _storePage(epoch, events, end, remote);
    }
    return current && repository.cursor == head;
  }

  Future<void> _download(int epoch) async {
    var triedCatchUp = false;
    var retriedWorkspace = false;
    late final Map<String, dynamic> completedWorkspace;
    while (!_disposed) {
      final page = await _eventPage(epoch, repository.cursor);
      final remote = page.workspace;
      await _storePage(epoch, page.events, page.cursor, remote);
      var complete = !page.more;
      if (!complete &&
          !triedCatchUp &&
          page.events.length < 96 &&
          (page.head ?? page.cursor) - page.cursor >= 128) {
        triedCatchUp = true;
        complete = await _catchUp(epoch, page);
      }
      if (!complete) continue;
      if (repository.pendingPairingGeneration != null &&
          _hasNewerWorkspace(remote)) {
        if (retriedWorkspace) {
          throw const SyncApiException(503, 'workspace_history_incomplete');
        }
        retriedWorkspace = true;
        continue;
      }
      completedWorkspace = remote;
      break;
    }
    _checkEpoch(epoch);
    await _writeRepository(epoch, () {
      if (repository.pendingPairingGeneration != null &&
          _hasNewerWorkspace(completedWorkspace)) {
        throw const SyncApiException(503, 'workspace_history_incomplete');
      }
      return repository.finishPairingWorkspace(completedWorkspace);
    });
  }

  bool _hasNewerWorkspace(Map<String, dynamic> remote) {
    final observedRevision = workspace?['revision'];
    final downloadedRevision = remote['revision'];
    return observedRevision is num &&
        downloadedRevision is num &&
        observedRevision > downloadedRevision;
  }

  static bool _hasSharedBaseline(Map<String, dynamic> config) =>
      config['learning_timezone'] is String &&
      (config['learning_timezone'] as String).isNotEmpty &&
      config['day_start_hour'] is num &&
      (config['day_start_hour'] as num) >= 0 &&
      (config['day_start_hour'] as num) <= 23 &&
      config['learning_day_config_version'] is num &&
      config['new_limit'] is num &&
      config['review_limit'] is num &&
      config['group_size'] is num;

  Future<Map<String, dynamic>> createPairing({
    Map<String, dynamic>? sharedConfig,
  }) async {
    final epoch = _credentialEpoch;
    if (sharedConfig != null) {
      var remote = await fetchWorkspace();
      _checkEpoch(epoch);
      var config = Map<String, dynamic>.from(remote['config'] as Map);
      if (!_hasSharedBaseline(config)) {
        // The authorized existing device supplies the initial baseline. A new
        // device's local timezone cannot establish an older workspace's day.
        if (remote['generation_id'] != repository.generationId ||
            repository.pendingPairingGeneration != null) {
          throw StateError('请先接入云端当前学习进度，再生成配对码');
        }
        final baseline = <String, dynamic>{...sharedConfig, ...config};
        if (!_hasSharedBaseline(baseline)) {
          throw StateError('共享学习日设置不完整，暂时无法生成配对码');
        }
        try {
          remote = await registerGeneration(
            repository.generationId,
            expectedRevision: (remote['revision'] as num).toInt(),
            config: baseline,
          );
          _checkEpoch(epoch);
        } on SyncApiException catch (e) {
          _checkEpoch(epoch);
          if (e.status != 409) rethrow;
          // Another device may have published the baseline or restored a
          // branch while the request was in flight. Read its actual winner;
          // never overwrite a complete remote baseline with this snapshot.
          remote = await fetchWorkspace();
          _checkEpoch(epoch);
          config = Map<String, dynamic>.from(remote['config'] as Map);
          if (!_hasSharedBaseline(config)) rethrow;
        }
      }
    }
    return _api('POST', '/v1/pair', body: {}, credentialEpoch: epoch);
  }

  Future<void> cancelPairing(String id) async {
    await _api('DELETE', '/v1/pair?id=${Uri.encodeQueryComponent(id)}');
  }

  Future<void> claimPairing(
    String code,
    String name, {
    String? endpoint,
    String? deviceId,
    bool syncAfter = true,
  }) async {
    if (_claimingPair) throw StateError('设备正在配对，请稍候');
    if (_credentialTransition) throw StateError('设备凭据正在更新，请稍候');
    final link = PairingLink.read(code);
    final normalizedCode =
        link?.code ?? code.replaceAll(RegExp('[ -]'), '').toUpperCase();
    final destination = _pairingDestination(
      link?.endpoint ?? endpoint ?? pairingEndpoint,
    );
    final candidate = DeviceCredentials.fromJson(
      DeviceCredentials(
        deviceId:
            deviceId ??
            _credentials?.deviceId ??
            _pendingClaim?.deviceId ??
            'device-${_randomHex(16)}',
        token: _randomHex(32),
        endpoint: destination,
        workspaceId: _boundWorkspace ?? 'main',
      ).toJson(),
    );
    final history = _claimHistory(_pendingClaim);
    Map<String, dynamic>? selected;
    for (final saved in history) {
      if (saved['endpoint'] == candidate.endpoint &&
          saved['device_id'] == candidate.deviceId &&
          saved['code'] == normalizedCode) {
        selected = saved;
        break;
      }
    }
    selected ??= {
      'endpoint': candidate.endpoint,
      'workspace_id': _boundWorkspace,
      'device_id': candidate.deviceId,
      'code': normalizedCode,
      'name': name,
      'claim_id': 'claim-${_randomHex(24)}',
      'device_token': candidate.token,
      'previous_token': _credentials?.token,
    };
    final claim = _PendingPairingClaim({
      ...selected,
      'previous_claims': history
          .where((saved) => saved['claim_id'] != selected!['claim_id'])
          .toList(),
    });
    _claimingPair = true;
    final requestEpoch = _credentialEpoch;
    try {
      // Save the candidate before the server can consume the one-use code.
      // A lost reply/restart must retry this identity, never rotate its token.
      await _persistCredentials(() async {
        _checkEpoch(requestEpoch);
        await _storage.write(
          key: _pendingClaimKey,
          value: jsonEncode(claim.value),
        );
      });
      _checkEpoch(requestEpoch);
      _pendingClaim = claim;
      await _attemptPairingClaim(claim, requestEpoch);
    } finally {
      _claimingPair = false;
      _notify();
    }
    if (syncAfter) unawaited(syncNow(force: true));
  }

  String _pairingDestination(String value) {
    final endpoint = normalizeSyncEndpoint(value);
    final bound = boundEndpoint;
    if (bound != null && bound != endpoint) {
      throw StateError('此学习记录已连接 $bound，不能直接连接 $endpoint');
    }
    return endpoint;
  }

  /// The owner seeds the first device on the server. Verify that credential
  /// before enabling either uploads or workspace adoption on this profile.
  Future<void> connectFirstDevice({
    required String endpoint,
    required String deviceId,
    required String token,
    bool syncAfter = true,
  }) async {
    if (paired || _claimingPair || _credentialTransition || hasPendingPairing) {
      throw StateError('请先完成当前设备的配对');
    }
    final target = repository;
    if (target is RepositorySyncAdapter &&
        target.repository.deviceId != deviceId) {
      throw StateError('请在同步服务中使用本机设备 ID');
    }
    final candidate = DeviceCredentials.fromJson({
      'endpoint': _pairingDestination(endpoint),
      'device_id': deviceId,
      'token': token.trim(),
    });
    _claimingPair = true;
    final requestEpoch = _credentialEpoch;
    try {
      final response = await _api(
        'GET',
        '/v1/device-state',
        endpoint: candidate.endpoint,
        authorized: false,
        verificationToken: candidate.token,
        credentialEpoch: requestEpoch,
      );
      _checkEpoch(requestEpoch);
      final state = _validatedDeviceState(
        response,
        candidate.deviceId,
        workspaceId: _boundWorkspace,
      );
      if (state['device_seq'] != 0) {
        throw StateError('此设备 ID 已有云端记录，请使用配对码恢复设备连接');
      }
      final remote = state['workspace'] as Map<String, dynamic>;
      final epoch = ++_credentialEpoch;
      await _writeRepository(
        epoch,
        () => repository.preparePairingWorkspace(remote),
      );
      _checkEpoch(epoch);
      await installCredentials(
        DeviceCredentials(
          endpoint: candidate.endpoint,
          deviceId: candidate.deviceId,
          token: candidate.token,
          workspaceId: remote['workspace_id'] as String,
        ),
        notify: false,
      );
      _checkEpoch(epoch + 1);
      workspace = remote;
    } finally {
      _claimingPair = false;
      _notify();
    }
    if (syncAfter) unawaited(syncNow(force: true));
  }

  static String _randomHex(int bytes) {
    final random = Random.secure();
    return List.generate(
      bytes,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  List<Map<String, dynamic>> _claimHistory(_PendingPairingClaim? claim) {
    if (claim == null) return [];
    final values = [claim.value, ...?claim.value['previous_claims'] as List?];
    final seen = <String>{};
    return [
      for (final value in values)
        if (value is Map &&
            value['claim_id'] is String &&
            seen.add(value['claim_id'] as String))
          Map<String, dynamic>.from(value)..remove('previous_claims'),
    ];
  }

  Future<void> _attemptPairingClaim(
    _PendingPairingClaim claim,
    int epoch,
  ) async {
    try {
      await _completePairingClaim(claim, epoch);
    } on SyncApiException catch (error) {
      final history = _claimHistory(claim);
      if (epoch == _credentialEpoch &&
          _pendingClaim?.id == claim.id &&
          history.length > 1 &&
          ([400, 404, 409].contains(error.status) ||
              error.code == 'pairing_recovery_unsupported')) {
        // A rejected replacement must not destroy an earlier consumed claim.
        // Keep every candidate durably: an uncertain reply may already have
        // rotated the server token, so even the rejected candidate is retained.
        final fallback = _PendingPairingClaim({
          ...history[1],
          'previous_claims': [history.first, ...history.skip(2)],
        });
        await _persistCredentials(() async {
          _checkEpoch(epoch);
          await _storage.write(
            key: _pendingClaimKey,
            value: jsonEncode(fallback.value),
          );
        });
        _checkEpoch(epoch);
        _pendingClaim = fallback;
      }
      rethrow;
    }
  }

  Future<void> resumePendingPairing({bool syncAfter = true}) async {
    if (_claimingPair) throw StateError('设备正在配对，请稍候');
    if (_credentialTransition) throw StateError('设备凭据正在更新，请稍候');
    final claim = _pendingClaim;
    if (claim == null) return;
    final epoch = _credentialEpoch;
    _claimingPair = true;
    try {
      await _attemptPairingClaim(claim, epoch);
    } catch (_) {
      // The operation can advance its own epoch before persisting credentials.
      // A separate install/unpair clears or supersedes this durable claim.
      if (!_disposed &&
          !_credentialTransition &&
          _pendingClaim != null &&
          (epoch == _credentialEpoch || _pendingClaim?.id == claim.id)) {
        error = 'pairing_incomplete';
      }
      rethrow;
    } finally {
      _claimingPair = false;
      _notify();
    }
    if (syncAfter) unawaited(syncNow(force: true));
  }

  Future<Map<String, dynamic>> deviceIdentityState() async {
    final epoch = _credentialEpoch;
    final identity = _credentials;
    final response = await _api(
      'GET',
      '/v1/device-state',
      credentialEpoch: epoch,
    );
    _checkEpoch(epoch);
    if (identity == null) {
      throw const FormatException('设备身份恢复回复不合法');
    }
    final state = _validatedDeviceState(
      response,
      identity.deviceId,
      workspaceId: identity.workspaceId,
    );
    _rememberWorkspace(state['workspace'] as Map<String, dynamic>);
    return state;
  }

  static Map<String, dynamic> _validatedDeviceState(
    Map<String, dynamic> response,
    String deviceId, {
    String? workspaceId,
  }) {
    final sequence = response['device_seq'];
    final rawWorkspace = response['workspace'];
    if (response['device_id'] != deviceId ||
        sequence is! int ||
        sequence < 0 ||
        sequence > 9007199254740991 ||
        rawWorkspace is! Map) {
      throw const FormatException('设备身份恢复回复不合法');
    }
    final remote = Map<String, dynamic>.from(rawWorkspace);
    final generation = remote['generation_id'];
    final revision = remote['revision'];
    final remoteId = remote['workspace_id'];
    final validId = RegExp(r'^[A-Za-z0-9._:-]{1,128}$');
    if (remoteId is! String ||
        !validId.hasMatch(remoteId) ||
        workspaceId != null && remoteId != workspaceId ||
        generation is! String ||
        !validId.hasMatch(generation) ||
        revision is! int ||
        revision < 1 ||
        revision > 9007199254740991 ||
        remote['config'] is! Map) {
      throw const FormatException('设备身份恢复工作区不合法');
    }
    remote['active_generation'] = generation;
    return {'device_id': deviceId, 'device_seq': sequence, 'workspace': remote};
  }

  Future<void> _completePairingClaim(
    _PendingPairingClaim claim,
    int requestEpoch,
  ) async {
    final target = repository;
    if (target is RepositorySyncAdapter &&
        target.repository.deviceId != claim.deviceId) {
      throw StateError('配对身份与本机记录不一致，请先恢复设备身份再继续配对');
    }
    // Older protocol-2 workers ignore new claim fields. Probe before giving
    // them a one-use code, otherwise they can consume it with a random token.
    final health = await _api(
      'GET',
      '/health',
      endpoint: claim.endpoint,
      authorized: false,
      credentialEpoch: requestEpoch,
    );
    if (health['capabilities'] is! Map ||
        (health['capabilities'] as Map)['pairing_claim_idempotency'] != true) {
      throw const SyncApiException(503, 'pairing_recovery_unsupported');
    }
    final response = await _api(
      'POST',
      '/v1/pair/claim',
      body: {
        'code': claim.code,
        'name': claim.value['name'],
        'device_id': claim.deviceId,
        'claim_id': claim.id,
        'device_token': claim.token,
      },
      endpoint: claim.endpoint,
      authorized: false,
      credentialEpoch: requestEpoch,
    );
    _checkEpoch(requestEpoch);
    final remote = Map<String, dynamic>.from(response['workspace'] as Map);
    remote['active_generation'] = remote['generation_id'];
    if (response['device_id'] != claim.deviceId ||
        response['token'] != claim.token ||
        claim.workspaceId != null &&
            remote['workspace_id'] != claim.workspaceId) {
      throw const FormatException('配对回复与本机恢复请求不一致');
    }
    // The first claim has no known remote scope until its reply. Persist that
    // binding before changing the local workspace or exposing credentials.
    final bound = _PendingPairingClaim({
      ...claim.value,
      'workspace_id': remote['workspace_id'],
    });
    await _persistCredentials(() async {
      _checkEpoch(requestEpoch);
      await _storage.write(
        key: _pendingClaimKey,
        value: jsonEncode(bound.value),
      );
    });
    _checkEpoch(requestEpoch);
    _pendingClaim = bound;
    final credentials = DeviceCredentials.fromJson(
      DeviceCredentials(
        deviceId: response['device_id'] as String,
        token: response['token'] as String,
        endpoint: claim.endpoint,
        workspaceId: remote['workspace_id'] as String,
      ).toJson(),
    );
    // A crash after credentials are saved must not restart as a paired device
    // with no durable join marker. Invalidate older in-flight work first.
    final epoch = ++_credentialEpoch;
    await _writeRepository(
      epoch,
      () => repository.preparePairingWorkspace(remote),
    );
    _checkEpoch(epoch);
    final installedEpoch = _credentialEpoch + 1;
    await installCredentials(
      credentials,
      notify: false,
      preservePendingPairing: true,
    );
    _checkEpoch(installedEpoch);
    workspace = remote;
    await _persistCredentials(() async {
      _checkEpoch(installedEpoch);
      await _storage.delete(key: _pendingClaimKey);
    });
    _checkEpoch(installedEpoch);
    _pendingClaim = null;
  }

  Future<List<Map<String, dynamic>>> listDevices() async =>
      ((await _api('GET', '/v1/devices'))['devices'] as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
  Future<void> revokeDevice(String id) async {
    final epoch = _credentialEpoch;
    await _api(
      'DELETE',
      '/v1/devices/${Uri.encodeComponent(id)}',
      credentialEpoch: epoch,
    );
    _checkEpoch(epoch);
    if (_credentials?.deviceId == id) await unpairLocal();
  }

  Future<List<Map<String, dynamic>>> listRestorePoints() async {
    final epoch = _credentialEpoch;
    final points = <Map<String, dynamic>>[];
    final cursors = <String>{};
    final ids = <String>{};
    String? after;
    while (true) {
      final response = await _api(
        'GET',
        '/v1/restore-points?limit=50${after == null ? '' : '&after=${Uri.encodeQueryComponent(after)}'}',
        credentialEpoch: epoch,
      );
      _checkEpoch(epoch);
      final raw = response['points'];
      final more = response['has_more'];
      final next = response['next_cursor'];
      if (raw is! List ||
          more is! bool ||
          more &&
              (raw.isEmpty ||
                  next is! String ||
                  next.isEmpty ||
                  !cursors.add(next)) ||
          !more && next != null) {
        throw const FormatException('恢复点分页回复不完整');
      }
      for (final item in raw) {
        if (item is! Map ||
            item['point_id'] is! String ||
            !ids.add(item['point_id'] as String)) {
          throw const FormatException('恢复点分页记录重复或不合法');
        }
        points.add(Map<String, dynamic>.from(item));
      }
      if (!more) return points;
      after = next as String;
    }
  }

  Future<void> removeRestorePoint(String pointId) async {
    await _api('DELETE', '/v1/restore-points/${Uri.encodeComponent(pointId)}');
  }

  Future<void> createRestorePoint({
    required String pointId,
    required String generationId,
    required String sourceEventId,
  }) async {
    final epoch = _credentialEpoch;
    await _ensureUploaded(epoch);
    await _api(
      'POST',
      '/v1/restore-points/ref',
      body: {
        'point_id': pointId,
        'generation_id': generationId,
        'source_event_id': sourceEventId,
      },
      credentialEpoch: epoch,
    );
  }

  Future<void> _ensureUploaded(int epoch, {bool uploadOnly = false}) async {
    _checkEpoch(epoch);
    if (!_repositoryIdentityMatches()) {
      throw const SyncApiException(401, 'device_identity_mismatch');
    }
    if (!paired || needsPairing) {
      throw const SyncApiException(401, 'not_paired');
    }
    if (needsUpdate) {
      throw const SyncApiException(426, 'protocol_update_required');
    }
    if (uploadOnly) {
      // Publication may race an existing download; wait for its shared upload
      // stage without waiting for that download to consume the publication.
      await _upload(epoch);
    } else {
      await syncNow(force: true);
    }
    _checkEpoch(epoch);
    final pending = await repository.pendingEvents(limit: 1);
    _checkEpoch(epoch);
    if ((!uploadOnly && error != null) ||
        needsPairing ||
        needsUpdate ||
        rejectedEvents.isNotEmpty ||
        pending.isNotEmpty) {
      throw const SyncApiException(503, 'events_not_synced');
    }
  }

  /// Caller has already previewed and confirmed the restore. A different remote
  /// state keeps both local branches intact for an explicit choice.
  Future<Map<String, dynamic>> registerGeneration(
    String generationId, {
    required int expectedRevision,
    String? pointId,
    Map<String, dynamic>? config,
  }) async {
    final epoch = _credentialEpoch;
    final publicationScope = _credentials?.workspaceId;
    final publicationConfig = config == null
        ? null
        : Map<String, dynamic>.from(jsonDecode(jsonEncode(config)) as Map);
    String canonicalConfig(Object? value) {
      Object? sorted(Object? item) {
        if (item is Map) {
          if (item.keys.any((key) => key is! String)) {
            throw const FormatException('共享配置字段不合法');
          }
          final keys = item.keys.cast<String>().toList()..sort();
          return {for (final key in keys) key: sorted(item[key])};
        }
        if (item is List) return item.map(sorted).toList();
        return item;
      }

      return jsonEncode(sorted(value));
    }

    // A published generation must never become visible before the immutable
    // events it references, including when publication is initiated directly
    // from the conflict-resolution UI rather than background maintenance.
    await _ensureUploaded(epoch, uploadOnly: true);
    if (repository.generationId != generationId) {
      throw StateError('发布期间本地恢复分支已变化，请重试');
    }
    late final Map<String, dynamic> response;
    try {
      response = await _api(
        'PUT',
        '/v1/workspace',
        body: {
          'expected_revision': expectedRevision,
          'generation_id': generationId,
          'point_id': ?pointId,
          'config': ?publicationConfig,
        },
        credentialEpoch: epoch,
      );
    } on SyncApiException catch (conflict) {
      _checkEpoch(epoch);
      final completed = conflict.body['workspace'];
      if (conflict.status != 409 ||
          conflict.code != 'workspace_conflict' ||
          conflict.body['protocol'] != syncProtocol ||
          publicationConfig == null ||
          publicationScope == null ||
          repository.generationId != generationId ||
          completed is! Map ||
          completed['workspace_id'] != publicationScope ||
          completed['generation_id'] != generationId ||
          (completed.containsKey('active_generation') &&
              completed['active_generation'] != generationId) ||
          completed['revision'] is! int ||
          (completed['revision'] as int) <= expectedRevision ||
          completed['config'] is! Map ||
          completed['updated_at'] is! String ||
          DateTime.tryParse(completed['updated_at'] as String) == null) {
        rethrow;
      }
      final knownRevision = workspace?['revision'];
      if (knownRevision is num &&
          knownRevision > (completed['revision'] as int)) {
        rethrow;
      }
      var sameConfig = false;
      try {
        sameConfig =
            canonicalConfig(completed['config']) ==
            canonicalConfig(publicationConfig);
        if (knownRevision == completed['revision'] &&
            (workspace?['workspace_id'] != publicationScope ||
                workspace?['generation_id'] != generationId ||
                canonicalConfig(workspace?['config']) !=
                    canonicalConfig(publicationConfig))) {
          sameConfig = false;
        }
      } catch (_) {
        // An incomplete or malformed error body cannot prove completion.
        sameConfig = false;
      }
      if (!sameConfig) rethrow;
      // The CAS already committed before its reply was lost. Only this fully
      // matching state may acknowledge the captured branch; a real conflict
      // still reaches the caller without another write or a revision change.
      response = {'workspace': Map<String, dynamic>.from(completed)};
    }
    _checkEpoch(epoch);
    final remote = Map<String, dynamic>.from(response['workspace'] as Map);
    remote['active_generation'] = remote['generation_id'];
    _rememberWorkspace(remote);
    _notify();
    // A concurrent fetch may already have observed a later restore. Callers
    // validate this newest known workspace against their captured local branch.
    return workspace!;
  }

  Future<Map<String, dynamic>> fetchWorkspace() async {
    final epoch = _credentialEpoch;
    final response = await _api('GET', '/v1/workspace', credentialEpoch: epoch);
    _checkEpoch(epoch);
    final remote = Map<String, dynamic>.from(response['workspace'] as Map);
    remote['active_generation'] = remote['generation_id'];
    _rememberWorkspace(remote);
    return workspace!;
  }

  void _rememberWorkspace(Map<String, dynamic> remote) {
    final previousRevision = workspace?['revision'];
    final revision = remote['revision'];
    if (previousRevision is num &&
        revision is num &&
        revision < previousRevision) {
      return;
    }
    workspace = remote;
  }

  Future<Map<String, dynamic>> _api(
    String method,
    String path, {
    Map<String, dynamic>? body,
    String? endpoint,
    bool authorized = true,
    String? verificationToken,
    int? credentialEpoch,
  }) async {
    final epoch = credentialEpoch ?? _credentialEpoch;
    // The caller's flight may have been parked on local storage/repository
    // work. Check before selecting credentials or sending its captured events.
    _checkEpoch(epoch);
    if (authorized && _credentialTransition) throw _CredentialsChanged();
    if (authorized && _credentials == null) {
      throw const SyncApiException(401, 'not_paired');
    }
    final base = normalizeSyncEndpoint(
      endpoint ?? _credentials?.endpoint ?? defaultSyncEndpoint,
    );
    if (authorized && base != _credentials!.endpoint) {
      throw const FormatException('同步凭据与服务地址不一致');
    }
    final uri = Uri.parse('$base$path');
    final headers = <String, String>{
      'x-shici-protocol': '$syncProtocol',
      'x-shici-session-encoding': '1',
      if (authorized)
        'authorization': 'Bearer ${_credentials!.token}'
      else if (verificationToken != null)
        'authorization': 'Bearer $verificationToken',
    };
    final injected = _request;
    late final int status;
    late final Map<String, dynamic> value;
    if (injected != null) {
      final reply = await injected(
        method,
        uri,
        headers,
        body,
      ).timeout(const Duration(seconds: 25));
      status = reply.status;
      value = reply.body;
    } else {
      final request = await _openRequest(method, uri);
      try {
        // Connection establishment is another asynchronous boundary. Revoking
        // credentials while it was pending must prevent writing the old body.
        _checkEpoch(epoch);
      } on _CredentialsChanged {
        unawaited(request.done.then<void>((_) {}, onError: (Object _) {}));
        request.abort();
        rethrow;
      }
      request.followRedirects = false;
      headers.forEach(request.headers.set);
      request.headers.contentType = ContentType.json;
      if (body != null) request.write(jsonEncode(body));
      final response = await _receiveResponse(request);
      final text = await _readResponse(response);
      _checkEpoch(epoch);
      status = response.statusCode;
      try {
        value = jsonDecode(text) as Map<String, dynamic>;
      } catch (_) {
        // Proxies may return HTML or non-object JSON for a real 5xx. Preserve
        // the HTTP failure type so an unavailable upload still permits a pull,
        // without retaining untrusted response text as a diagnostic or body.
        if (status >= 500 && status < 600) {
          throw _ServerApiException(
            status,
            'invalid_service_response',
            const {},
          );
        }
        throw SyncApiException(status, 'invalid_service_response');
      }
    }
    _checkEpoch(epoch);
    final capabilities = value['capabilities'];
    if (authorized && capabilities is Map) {
      final budget = capabilities['event_upload_bytes'];
      if (budget is int && budget > 0) {
        // Retain the existing maximum wire budget; an oversized first record
        // still travels alone under chooseUploadBatch's recovery exception.
        _eventUploadBytes = budget.clamp(1024, 700000);
      }
    }
    if (authorized &&
        capabilities is Map &&
        capabilities['recovery_payload_bytes'] is int) {
      _recoveryPayloadBytes = (capabilities['recovery_payload_bytes'] as int)
          .clamp(0, 524288);
    }
    if (authorized &&
        capabilities is Map &&
        capabilities['history_single_payload_bytes'] is int) {
      _historySinglePayloadBytes =
          (capabilities['history_single_payload_bytes'] as int).clamp(
            0,
            589824,
          );
    }
    if (status >= 300) {
      if (authorized && status == 401 || status == 426) {
        needsPairing = status == 401;
        needsUpdate = status == 426;
        error = value['error'] as String? ?? 'service_error';
        _notify();
      }
      throw _ServerApiException(
        status,
        value['error'] as String? ?? 'service_error',
        value,
      );
    }
    if (value['protocol'] != syncProtocol) {
      needsUpdate = true;
      error = 'protocol_update_required';
      _notify();
      throw const SyncApiException(426, 'protocol_update_required');
    }
    final target = repository;
    if (authorized &&
        capabilities is Map &&
        capabilities['compact_session_records'] == true &&
        target is RepositorySyncAdapter &&
        target.repository.needsCompactSessionCapability) {
      await _writeRepository(
        epoch,
        target.repository.confirmCompactSessionCapability,
      );
    }
    return value;
  }

  Future<HttpClientRequest> _openRequest(String method, Uri uri) {
    var expired = false;
    return _client
        .openUrl(method, uri)
        .then((request) {
          if (expired) {
            // An OS lookup may finish after our waiting deadline. A request that
            // arrives late must not send data or leave an unused connection active.
            unawaited(request.done.then<void>((_) {}, onError: (Object _) {}));
            request.abort();
            throw TimeoutException('同步连接超时');
          }
          return request;
        })
        .timeout(
          const Duration(seconds: 10),
          onTimeout: () {
            expired = true;
            throw TimeoutException('同步连接超时');
          },
        );
  }

  Future<HttpClientResponse> _receiveResponse(HttpClientRequest request) {
    var expired = false;
    final waiting = request.close().then((response) {
      if (expired) {
        // abort() has no effect once request.done has completed. Discard any
        // response that raced with the deadline through its real subscription.
        unawaited(response.listen(null).cancel().catchError((Object _) {}));
        throw TimeoutException('同步响应超时');
      }
      return response;
    });
    return waiting.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        expired = true;
        final failure = TimeoutException('同步响应超时');
        request.abort(failure);
        throw failure;
      },
    );
  }

  Future<String> _readResponse(HttpClientResponse response) {
    final completed = Completer<String>();
    final output = StringBuffer();
    late final StreamSubscription<String> subscription;
    final deadline = Timer(const Duration(seconds: 15), () {
      if (completed.isCompleted) return;
      // Cancelling the response subscription disposes this HTTP connection,
      // without closing the shared client or its concurrent management calls.
      unawaited(subscription.cancel().catchError((Object _) {}));
      completed.completeError(TimeoutException('同步响应读取超时'));
    });
    subscription = response
        .transform(utf8.decoder)
        .listen(
          output.write,
          onError: (Object error, StackTrace stack) {
            deadline.cancel();
            if (!completed.isCompleted) completed.completeError(error, stack);
          },
          onDone: () {
            deadline.cancel();
            if (!completed.isCompleted) completed.complete(output.toString());
          },
          cancelOnError: true,
        );
    return completed.future;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
    _client.close(force: true);
    super.dispose();
  }
}
