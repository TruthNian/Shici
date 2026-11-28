import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'data/repository.dart';
import 'domain/models.dart';
import 'platform/content_package.dart';
import 'platform/device_time_zone.dart';
import 'platform/network_monitor.dart';
import 'platform/release_metadata.dart';
import 'runtime_mode.dart';
import 'sync/sync_service.dart';

class StartupIdentityRecoveryException implements Exception {
  const StartupIdentityRecoveryException(this.cause);
  final Object cause;
  @override
  String toString() => '设备连接尚未恢复，请联网重试或使用新配对码重新连接。';
}

class AppController extends ChangeNotifier {
  final AppRepository repo;
  final String appVersion;
  late final SyncService sync;
  final AudioPlayer audio = AudioPlayer();
  StreamSubscription<dynamic>? _audioEvents;
  StreamSubscription<dynamic>? _network;
  bool _maintaining = false;
  String? maintenanceError;
  String? timeZoneWarning;
  ForegroundNetworkMonitor? _desktopNetwork;
  Timer? _dayTimer;
  Timer? _savedNotification;
  Timer? _restoreTimer;
  bool _restoreRequested = false;
  int _studyInteractions = 0;
  bool _disposed = false;
  bool _firstFrameReady = false;
  bool _startupInitializing = false;
  Future<void>? _restoreFlight;
  Future<void>? _contentImportTail;
  String? restorePointError;
  bool _savedViewRefresh = false;
  bool _savedSyncScheduled = false;
  Completer<bool>? _learningViewCompletion;
  Future<void>? _learningNotificationFlight;
  bool _learningNotificationRequested = false;
  Future<bool>? _dayRefreshFlight;
  final Completer<bool> _closedLearningView = Completer<bool>();
  bool _initialPlanPending = false;
  Object? learningViewError;
  bool get learningViewPreparing =>
      !_disposed &&
      !repo.isClosed &&
      (_initialPlanPending ||
          _dayRefreshFlight != null ||
          !repo.learningViewIsCurrent);
  String? _observedDay;
  int _observedViewRevision = 0;
  int _playbackRequest = 0;
  Future<void> _playbackTail = Future<void>.value();
  bool _audioConfigured = false;
  bool _audioNeedsReset = false;
  String? _preparedAudioPath;
  AppController._(
    this.repo, {
    required this.appVersion,
    SyncRequest? syncRequest,
  }) {
    // No screen consumes playback position. Avoid an unused native query and
    // a scheduled animation frame for every frame while sound is playing.
    audio.positionUpdater = null;
    _audioEvents = audio.eventStream.listen(
      (_) {},
      onError: (Object error, StackTrace stack) {
        // Native decoding can fail after resume() has already returned. Reset
        // on the serialized playback queue, never from this event callback.
        _preparedAudioPath = null;
        _audioNeedsReset = true;
      },
    );
    _observedViewRevision = repo.viewRevision;
    _observedDay = repo.learningDay;
    sync = SyncService(
      repository: RepositorySyncAdapter(repo),
      request: syncRequest,
    );
    sync.addListener(_syncChanged);
    repo.onWriteWindowChanged = (writing) {
      if (_disposed) return;
      if (writing) {
        // The native write barrier must be visible before adoption begins.
        notifyListeners();
      } else {
        unawaited(_afterWriteWindow());
      }
    };
  }
  @visibleForTesting
  factory AppController.forTesting(
    AppRepository repository, {
    SyncRequest? syncRequest,
    bool prepareInitialPlan = false,
  }) {
    final app = AppController._(
      repository,
      appVersion: '开发版',
      syncRequest: syncRequest,
    );
    if (prepareInitialPlan) app._beginInitialLearningPlan();
    return app;
  }
  static Future<AppController> open({
    ValueChanged<String>? onStatus,
    String? startupPairingCode,
    String? startupDeviceName,
  }) async {
    onStatus?.call('正在读取学习记录…');
    final baseSupport = await getApplicationSupportDirectory();
    final support = isQaBuild
        ? Directory('${baseSupport.path}/qa')
        : baseSupport;
    await support.create(recursive: true);
    final content = '${support.path}/content';
    final release = await AppReleaseMetadata.load(rootBundle);
    final marker = File('${support.path}/bundled-content.sha256');
    File? bootstrap;
    DeviceCredentials? seed;
    if (Platform.isAndroid) {
      final external = await getExternalStorageDirectory();
      if (external != null) {
        bootstrap = File(
          '${external.path}${isQaBuild ? '/qa' : ''}/bootstrap.json',
        );
      }
    } else if (Platform.isWindows) {
      bootstrap = File('${support.path}/bootstrap.json');
    }
    if (bootstrap != null && await bootstrap.exists()) {
      seed = DeviceCredentials.fromJson(
        jsonMap(jsonDecode(await bootstrap.readAsString())),
      );
    }
    final existingDatabase = await File('${support.path}/shici.sqlite')
        .exists();
    // Existing profiles already own their shared learning timezone. A process
    // launch is only needed to seed a genuinely new database.
    final desktopZone = Platform.isWindows && !existingDatabase
        ? await DeviceTimeZone.readWindows()
        : null;
    final repo = await AppRepository.init(
      support.path,
      content,
      deviceId: seed?.deviceId,
      deferContentBootstrap: true,
      initialTimeZone: Platform.isAndroid
          ? await const MethodChannel('dev.shici.app/system')
                    .invokeMethod<String>('timeZone') ??
                'UTC'
          : desktopZone?.initialZone ?? 'UTC',
    );
    AppController? openedApp;
    try {
      repo.loadCompactSessionCapability();
      final app = AppController._(repo, appVersion: release.appVersion);
      openedApp = app;
      app._startupInitializing = true;
      final consumedBootstrap = await app.initializeStartupIdentity(
        seed: seed,
        onStatus: onStatus,
        startupPairingCode: startupPairingCode,
        startupDeviceName: startupDeviceName,
        consumeBootstrap: () async {
          final file = bootstrap;
          if (file != null && await file.exists()) {
            await file.delete();
          }
        },
      );
      if (consumedBootstrap) await bootstrap!.delete();
      await repo.loadBootstrapContent();
      repo.repairStartupEvidence();
      // An independently imported full/delta carrier may already have activated
      // the exact declared edition. Its semantic identity is separate from the
      // bundled ZIP digest; neither carrier needs installing again.
      final bundledIsActive =
          repo.words.isNotEmpty &&
          release.matchesInstalledVersion(repo.contentVersion);
      InstalledContent? bundledUpdate;
      if (bundledIsActive) {
        if (!await marker.exists() ||
            await marker.readAsString() != release.bundledContentSha256) {
          await marker.writeAsString(release.bundledContentSha256, flush: true);
        }
      } else {
        final bytes = await release.loadContentForProfile(
          rootBundle,
          marker,
          currentVersion: repo.contentVersion,
          hasContent: repo.words.isNotEmpty,
        );
        if (bytes != null) {
          onStatus?.call('正在安装离线词库与音频，首次打开需要片刻…');
          bundledUpdate = await ContentPackage.stage(bytes, content);
          if (release.bundledContentVersion != null &&
              bundledUpdate.version != release.bundledContentVersion) {
            throw StateError('内置词库编号与应用版本信息不一致，请重新安装应用。');
          }
        }
      }
      if (bundledUpdate != null) {
        onStatus?.call('正在导入词条…');
        await _loadInstalledContent(repo, bundledUpdate);
        await marker.writeAsString(release.bundledContentSha256, flush: true);
      }
      app.timeZoneWarning = existingDatabase ? null : desktopZone?.warning;
      if (Platform.isWindows) {
        app._desktopNetwork = ForegroundNetworkMonitor(
          onRestored: app.sync.networkRestored,
        );
      }
      if (Platform.isAndroid) {
        app._network = const EventChannel('dev.shici.app/network')
            .receiveBroadcastStream()
            .listen((value) {
              if (value == true && app._firstFrameReady) {
                app.sync.networkRestored();
              }
            }, onError: (_) {});
      }
      // Show the offline home first. Its post-frame callback starts catch-up
      // and restore-point maintenance without making them startup prerequisites.
      app._startupInitializing = false;
      app._beginInitialLearningPlan();
      app._dayTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        app.refreshLearningDay();
      });
      return app;
    } catch (_) {
      if (openedApp != null) {
        openedApp.dispose();
      } else {
        repo.close();
      }
      rethrow;
    }
  }

  /// Runs before content imports or the first local event on a recreated DB.
  /// Existing histories keep their offline startup and their original identity.
  Future<bool> initializeStartupIdentity({
    DeviceCredentials? seed,
    ValueChanged<String>? onStatus,
    Future<void> Function()? consumeBootstrap,
    String? startupPairingCode,
    String? startupDeviceName,
  }) async {
    if (_firstFrameReady) throw StateError('设备身份恢复必须在启动完成前进行');
    await sync.initialize(resumePending: false);
    final pendingId = sync.pendingPairingDeviceId;
    final recoveryId = repo.pendingDeviceSequenceRecovery;
    if (repo.hasStoredEvents && recoveryId == null) {
      if (seed != null && seed.deviceId != repo.deviceId ||
          pendingId != null && pendingId != repo.deviceId) {
        sync.needsPairing = true;
        sync.error = 'device_identity_mismatch';
        return false;
      }
      if (sync.credentials != null &&
          sync.credentials!.deviceId != repo.deviceId) {
        sync.needsPairing = true;
        sync.error = 'device_identity_mismatch';
        return false;
      }
      if (sync.hasPendingPairing) {
        unawaited(sync.resumePendingPairing(syncAfter: false).then((_) async {
          if (seed != null) await consumeBootstrap?.call();
          if (!_disposed && _firstFrameReady) unawaited(sync.syncNow(force: true));
        }).catchError((Object _) {
          // SyncService retains the durable claim and publishes its retry state.
        }));
        return false;
      }
      if (seed != null && sync.credentials == null) {
        await sync.installCredentials(seed);
      }
      return seed != null;
    }

    final pairingCode = startupPairingCode?.trim();
    final identity = recoveryId ?? pendingId ?? seed?.deviceId ??
        sync.credentials?.deviceId ??
        (pairingCode?.isNotEmpty == true ? repo.deviceId : null);
    if (identity == null) return false;
    try {
      if (seed != null && pendingId != null && seed.deviceId != pendingId) {
        throw StateError('待恢复配对与导入的设备身份不一致，请保留凭据后重试');
      }
      if (recoveryId != null &&
          (seed != null && seed.deviceId != recoveryId ||
           pendingId != null && pendingId != recoveryId ||
           sync.credentials != null && sync.credentials!.deviceId != recoveryId)) {
        throw StateError('待恢复设备身份与安全凭据不一致，请保留凭据并重试恢复');
      }
      repo.beginDeviceSequenceRecovery(identity);
      onStatus?.call('正在恢复已连接设备身份…');
      if (pairingCode?.isNotEmpty == true) {
        await sync.claimPairing(
          pairingCode!,
          startupDeviceName?.trim().isNotEmpty == true
              ? startupDeviceName!.trim() : '此设备',
          endpoint: sync.credentials?.endpoint ?? seed?.endpoint,
          deviceId: identity,
          syncAfter: false,
        );
      } else if (sync.hasPendingPairing) {
        await sync.resumePendingPairing(syncAfter: false);
      } else if (seed != null && sync.credentials?.deviceId != identity) {
        await sync.installCredentials(seed);
      }
      if (sync.credentials?.deviceId != identity) {
        throw StateError('设备凭据恢复尚未完成，请保留凭据后重试');
      }
      final state = await sync.deviceIdentityState();
      if (_disposed || repo.isClosed || sync.credentials?.deviceId != identity) {
        throw StateError('设备身份恢复已中断，请重试');
      }
      repo.preparePairingWorkspace(jsonMap(state['workspace']));
      repo.finishDeviceSequenceRecovery(identity, state['device_seq'] as int);
    } catch (error) {
      throw StartupIdentityRecoveryException(error);
    }
    return seed != null;
  }

  void setForeground(bool value) {
    if (_disposed) return;
    if (value && !_firstFrameReady) return;
    if (value) refreshLearningDay();
    _desktopNetwork?.setForeground(value);
    sync.setForeground(value);
    if (value) scheduleRestorePoint();
  }

  /// Warm the existing repository projection asynchronously. A superseded
  /// worker is retried; closed/disposed callers receive false, never a cold
  /// synchronous fallback. Routes can await this before building feedback.
  Future<bool> ensureLearningView() async {
    try {
      while (!_disposed && !repo.isClosed) {
        if (_initialPlanPending && _dayRefreshFlight == null) {
          refreshLearningDay();
        }
        final dayFlight = _dayRefreshFlight;
        if (dayFlight != null) {
          final ready = await Future.any<bool>([
            dayFlight,
            _closedLearningView.future,
          ]);
          if (_disposed || repo.isClosed) return false;
          if (!ready) {
            final error = learningViewError;
            if (error != null) throw error;
            return false;
          }
          continue;
        }
        if (!await _ensureRepositoryLearningView()) return false;
        if (_dayRefreshFlight != null ||
            _initialPlanPending ||
            !repo.learningViewIsCurrent) {
          continue;
        }
        return true;
      }
      return false;
    } catch (error) {
      _showLearningViewError(error);
      rethrow;
    }
  }

  Future<bool> _ensureRepositoryLearningView() {
    if (_disposed || repo.isClosed) return Future<bool>.value(false);
    final pending = _learningViewCompletion;
    if (pending != null) return pending.future;
    if (repo.learningViewIsCurrent) {
      if (learningViewError != null) {
        learningViewError = null;
        _requestLearningViewNotification();
      }
      return Future<bool>.value(true);
    }
    final completion = Completer<bool>();
    _learningViewCompletion = completion;
    unawaited(() async {
      var recovered = false;
      try {
        while (!_disposed && !repo.isClosed) {
          while (repo.isWriting && !_disposed && !repo.isClosed) {
            await repo.writesReady;
          }
          if (_disposed || repo.isClosed) break;
          final prepared = await repo.prepareLearningView();
          if (_disposed || repo.isClosed) break;
          // Recheck in this continuation: another merge can run between a
          // worker's successful adoption and the caller receiving its Future.
          if (!prepared || !repo.learningViewIsCurrent) continue;
          recovered = learningViewError != null;
          learningViewError = null;
          if (!completion.isCompleted) completion.complete(true);
          return;
        }
        if (!completion.isCompleted) completion.complete(false);
      } catch (error, stack) {
        _showLearningViewError(error);
        if (!completion.isCompleted) completion.completeError(error, stack);
      } finally {
        if (identical(_learningViewCompletion, completion)) {
          _learningViewCompletion = null;
        }
        if (recovered && !_disposed) _requestLearningViewNotification();
      }
    }());
    return completion.future;
  }

  /// Existing lifecycle/timer callers remain fire-and-forget and coalesce.
  /// Awaiting route callers use ensureLearningView for their own error path.
  void refreshLearningDay() {
    if (_disposed || repo.isClosed || _dayRefreshFlight != null) return;
    if (!_initialPlanPending &&
        _observedDay == repo.learningDay &&
        repo.learningViewIsCurrent) {
      return;
    }
    final completion = Completer<bool>();
    _dayRefreshFlight = completion.future;
    unawaited(() async {
      var ready = false;
      try {
        ready = await _refreshLearningDay();
        completion.complete(ready);
      } catch (error) {
        _showLearningViewError(error);
        completion.complete(false);
      } finally {
        if (identical(_dayRefreshFlight, completion.future)) {
          _dayRefreshFlight = null;
        }
        if (ready && !_disposed) _requestLearningViewNotification();
      }
    }());
  }

  void _beginInitialLearningPlan() {
    _observedDay = null;
    _initialPlanPending = true;
    refreshLearningDay();
  }

  Future<bool> _refreshLearningDay() async {
    // This internal preparation must not wait for its own day-refresh flight.
    if (!await _ensureRepositoryLearningView()) return false;
    while (!_disposed && !repo.isClosed) {
      if (repo.isWriting) {
        await repo.writesReady;
        if (!await _ensureRepositoryLearningView()) return false;
      }
      final day = repo.learningDay;
      if (_observedDay == day) return true;
      repo.ensureTodayPlan();
      if (!await _ensureRepositoryLearningView()) return false;
      if (day != repo.learningDay) continue;
      // A failed plan/preparation leaves the previous day observable, so the
      // next foreground/timer attempt can retry instead of silently skipping it.
      _observedDay = day;
      _initialPlanPending = false;
      saved();
      return true;
    }
    return false;
  }

  Future<void> _afterWriteWindow() async {
    if (_startupInitializing) return;
    refreshLearningDay();
    await _dayRefreshFlight;
    if (!_disposed) _requestLearningViewNotification();
  }

  void _showLearningViewError(Object error) {
    if (_disposed || identical(learningViewError, error)) return;
    learningViewError = error;
    // The UI renders the original error/retry state before reading projections.
    notifyListeners();
  }

  void _requestLearningViewNotification() {
    if (_disposed) return;
    _learningNotificationRequested = true;
    if (_learningNotificationFlight != null) return;
    _learningNotificationFlight = () async {
      try {
        do {
          _learningNotificationRequested = false;
          if (!await ensureLearningView()) return;
          if (_disposed) return;
          if (!repo.learningViewIsCurrent) {
            _learningNotificationRequested = true;
            continue;
          }
          // All requests received while preparing are represented by this
          // same current view; only a change during notification needs a pass.
          _learningNotificationRequested = false;
          _observedViewRevision = repo.viewRevision;
          notifyListeners();
        } while (_learningNotificationRequested && !_disposed);
      } catch (error) {
        _learningNotificationRequested = false;
        _showLearningViewError(error);
      } finally {
        _learningNotificationFlight = null;
      }
    }();
  }

  void _syncChanged() {
    if (_disposed || !_firstFrameReady) return;
    // Sync indicators listen directly; content refreshes after merging finishes.
    if (sync.syncing) return;
    if (_observedViewRevision != repo.viewRevision) {
      _requestLearningViewNotification();
    }
    if (sync.error == null && sync.paired) {
      unawaited(_maintain());
    }
  }

  Future<void> _maintain() async {
    if (_disposed || _maintaining) return;
    _maintaining = true;
    final errorBefore = maintenanceError;
    var publishedGeneration = false;
    try {
      while (repo.isWriting) {
        await repo.writesReady;
      }
      if (_disposed) return;
      if (repo.generationNeedsPublish) {
        final generation = repo.generationId;
        final remote = await sync.registerGeneration(
          generation,
          expectedRevision: repo.generationBaseRevision,
          config: repo.sharedSettings,
        );
        while (repo.isWriting) {
          await repo.writesReady;
        }
        if (_disposed) return;
        publishedGeneration = repo.generationPublished(
          remote,
          expectedGenerationId: generation,
        );
      }
      final uploaded = stringList(repo.localSettings['cloud_points']).toSet();
      for (final point in repo.pendingRestorePoints(uploaded)) {
        final source = repo.ensureRestorePointSourceEvent(point);
        try {
          await sync.createRestorePoint(
            pointId: point.id,
            generationId: point.generationId,
            sourceEventId: source,
          );
        } on SyncApiException catch (error) {
          if (error.status != 409 ||
              error.code != 'restore_point_source_missing') {
            rethrow;
          }
          // An imported history carrier may hold the only remote copy of
          // this point. Publish it once as a directly addressable event.
          final replacement = repo.ensureRestorePointSourceEvent(
            point,
            missingSource: source,
          );
          await sync.createRestorePoint(
            pointId: point.id,
            generationId: point.generationId,
            sourceEventId: replacement,
          );
        }
        while (repo.isWriting) {
          await repo.writesReady;
        }
        if (_disposed) return;
        uploaded.add(point.id);
        repo.setSetting('cloud_points', uploaded.toList());
      }
      maintenanceError = null;
    } catch (e) {
      maintenanceError = e is SyncApiException && e.status == 409
          ? '恢复分支发生冲突，请在数据设置中选择。'
          : '云端恢复点待补传';
    } finally {
      _maintaining = false;
      if (!_disposed &&
          (publishedGeneration || maintenanceError != errorBefore)) {
        _requestLearningViewNotification();
      }
    }
  }

  void firstFrameReady() {
    if (_disposed) return;
    _firstFrameReady = true;
    setForeground(true);
  }

  void scheduleRestorePoint() {
    if (_disposed || !_firstFrameReady) return;
    _restoreRequested = true;
    _scheduleRestorePointWhenIdle();
  }

  /// Covers study entry preparation as well as the displayed route. The
  /// returned release is idempotent so cancellation and route disposal can
  /// safely share ownership without starting maintenance between them.
  VoidCallback beginStudyInteraction() {
    if (_disposed) return () {};
    _studyInteractions++;
    _restoreTimer?.cancel();
    _restoreTimer = null;
    var released = false;
    return () {
      if (released) return;
      released = true;
      _studyInteractions--;
      _scheduleRestorePointWhenIdle();
    };
  }

  bool get _canCommitAutomaticRestorePoint =>
      !_disposed && !repo.isClosed && _studyInteractions == 0;

  @visibleForTesting
  Future<void>? get automaticRestorePointInFlight => _restoreFlight;

  void _scheduleRestorePointWhenIdle() {
    if (!_firstFrameReady ||
        !_restoreRequested ||
        !_canCommitAutomaticRestorePoint ||
        _restoreTimer != null ||
        _restoreFlight != null) {
      return;
    }
    _restoreTimer = Timer(Duration.zero, () {
      _restoreTimer = null;
      if (!_canCommitAutomaticRestorePoint) return;
      _restoreRequested = false;
      _restoreFlight = _runRestorePoint();
    });
  }

  Future<void> _runRestorePoint() async {
    final before = restorePointError;
    var deferred = false;
    try {
      await repo.automaticRestorePoint(
        canCommit: () {
          if (_canCommitAutomaticRestorePoint) return true;
          deferred = true;
          return false;
        },
      );
      if (!_disposed && !deferred) restorePointError = null;
    } catch (_) {
      if (!_disposed) restorePointError = '自动恢复点待重试；学习记录已保存在本机';
    } finally {
      _restoreFlight = null;
      if (deferred) _restoreRequested = true;
      _scheduleRestorePointWhenIdle();
      if (!_disposed && before != restorePointError) {
        _requestLearningViewNotification();
      }
    }
  }

  void saved({bool refreshView = true, bool syncImmediately = true}) {
    // A local-only save during paged sync must not claim remote changes as
    // displayed. Keep that pending revision for the sync-completion refresh.
    if (!refreshView && !sync.syncing) {
      _observedViewRevision = repo.viewRevision;
    }
    if (syncImmediately) _scheduleSavedSync();
    // Viewport exposure and other passive state is already durable in SQLite.
    // The next answer/foreground/minute catch-up uploads it; do not start a
    // network flight, backup job or app rebuild for every visible row.
    if (!refreshView && !syncImmediately) return;
    _savedViewRefresh |= refreshView;
    // Exposure events are saved immediately but don't change the visible
    // library or word page. Coalesce backup work and refresh only when needed.
    _savedNotification ??= Timer(Duration.zero, () {
      _savedNotification = null;
      final refresh = _savedViewRefresh;
      _savedViewRefresh = false;
      if (refresh) _requestLearningViewNotification();
      scheduleRestorePoint();
    });
  }

  void _scheduleSavedSync() {
    if (_disposed || _savedSyncScheduled) return;
    _savedSyncScheduled = true;
    // The answer is already committed. Let its feedback frame paint before
    // pendingEvents decodes outgoing snapshots on this isolate. Coalesce saves
    // in the same frame; durable outbox/foreground/minute recovery still own
    // retries if the process closes before this callback can run.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _savedSyncScheduled = false;
      if (!_disposed) sync.localSaved();
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  void recordVisibleWordExposures(Iterable<String> wordIds) {
    if (_disposed || repo.isClosed) return;
    final shown = wordIds.toSet();
    if (shown.isEmpty) return;
    if (repo.isWriting) {
      unawaited(
        repo.writesReady.then((_) => recordVisibleWordExposures(shown)),
      );
      return;
    }
    repo.registerLookups(shown);
    saved(refreshView: false, syncImmediately: false);
  }

  void setting(String key, dynamic value, {bool shared = false}) {
    repo.setSetting(key, value, shared: shared);
    saved();
  }

  Future<bool> _waitForPlaybackProgress(int request) async {
    // resume() acknowledges a platform command, not a native start. Android's
    // focus request can be denied without producing an error event. Check the
    // native media clock before granting listening evidence; the Dart playing
    // state is set optimistically by audioplayers and is not an acknowledgement.
    const timeout = Duration(seconds: 2);
    final elapsed = Stopwatch()..start();
    while (!_disposed && request == _playbackRequest) {
      if (_audioNeedsReset) throw StateError('音频播放失败，请重试');
      final remaining = timeout - elapsed.elapsed;
      if (remaining <= Duration.zero) {
        throw StateError('音频未能开始播放，请重试');
      }
      final position = await audio.getCurrentPosition().timeout(remaining);
      if (_disposed || request != _playbackRequest) return false;
      if (_audioNeedsReset) throw StateError('音频播放失败，请重试');
      if (position != null && position > Duration.zero) return true;
      // Query only during startup, not for every audio frame or full clip.
      // A completion event is deliberately not accepted: native events do not
      // identify their source, so a delayed old completion could prove nothing
      // about this request.
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return false;
  }

  Future<bool> play(String relative) {
    final request = ++_playbackRequest;
    final result = _playbackTail.then((_) async {
      if (_disposed || request != _playbackRequest) return false;
      if (relative.isEmpty) throw StateError('当前没有可播放音频');
      final file = File(
        ContentPackage.resolveMediaPath(repo.contentDir, relative),
      );
      if (!await file.exists()) throw StateError('音频文件缺失，请重新导入内容包');
      if (_disposed || request != _playbackRequest) return false;
      try {
        if (_audioNeedsReset) {
          await audio.release();
          _audioNeedsReset = false;
        }
        if (!_audioConfigured) {
          await audio.setReleaseMode(ReleaseMode.stop);
          _audioConfigured = true;
        }
        if (_disposed || request != _playbackRequest) return false;
        await audio.pause();
        if (_disposed || request != _playbackRequest) return false;
        if (_preparedAudioPath == file.path) {
          // Native stop() does not await Android's asynchronous seek. Await
          // the real seek completion before replay so the beginning is kept.
          await audio.seek(Duration.zero);
        } else {
          await audio.setSourceDeviceFile(file.path);
          _preparedAudioPath = file.path;
        }
        if (_disposed || request != _playbackRequest) return false;
        await audio.resume();
        if (_audioNeedsReset) throw StateError('音频播放失败，请重试');
        return await _waitForPlaybackProgress(request);
      } catch (_) {
        _preparedAudioPath = null;
        if (_disposed) return false;
        try {
          await audio.release();
          _audioNeedsReset = false;
        } catch (_) {
          _audioNeedsReset = true;
          // Keep the original failure; the next request prepares a fresh source.
        }
        if (request != _playbackRequest) return false;
        rethrow;
      }
    });
    // Native stop/source preparation is asynchronous. Serialize those commands
    // and skip superseded requests so an older completion cannot replay an old
    // word or grant listening evidence for audio that was never started.
    _playbackTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> importContent(List<int> bytes) => _queueContentImport(
    () => ContentPackage.stage(
      bytes,
      repo.contentDir,
      currentVersion: repo.contentVersion,
    ),
  );

  Future<void> importContentFile(String path) => _queueContentImport(
    () => ContentPackage.stageFile(
      path,
      repo.contentDir,
      currentVersion: repo.contentVersion,
    ),
  );

  Future<void> _queueContentImport(Future<InstalledContent> Function() stage) {
    Future<void> runImport() async {
      if (_disposed || repo.isClosed) throw StateError('应用已关闭');
      final installed = await stage();
      if (_disposed || repo.isClosed) throw StateError('应用已关闭');
      await _adoptContent(installed);
    }

    // Stage, database adoption and filesystem activation share one FIFO. A
    // later small carrier must not overtake an earlier large preparation.
    final previous = _contentImportTail;
    final operation = previous == null
        ? Future<void>.sync(runImport)
        : previous.then((_) => runImport());
    late final Future<void> tail;
    void settled() {
      if (identical(_contentImportTail, tail)) _contentImportTail = null;
    }

    // Keep failures on the caller's Future while allowing the next request to
    // run. Its stage closure reads the then-current delta baseline at the head.
    tail = operation.then<void>(
      (_) => settled(),
      onError: (Object _, StackTrace _) => settled(),
    );
    _contentImportTail = tail;
    return operation;
  }

  Future<void> _adoptContent(InstalledContent installed) async {
    await _loadInstalledContent(repo, installed);
    saved(refreshView: false);
    _beginInitialLearningPlan();
  }

  static Future<void> _loadInstalledContent(
    AppRepository repo,
    InstalledContent installed,
  ) async {
    final sourcePath = installed.sourceWordsPath;
    if (sourcePath != null) {
      await repo.loadContentFile(
        sourcePath,
        contentVersion: installed.version,
        expectedBaseVersion: installed.expectedBaseVersion,
        senseMigrations: installed.senseMigrations,
        retiredSenseIds: installed.retiredSenseIds,
        retiredWordIds: installed.retiredWordIds,
      );
    } else {
      await repo.loadContent(
        installed.words,
        contentVersion: installed.version,
        senseMigrations: installed.senseMigrations,
        retiredSenseIds: installed.retiredSenseIds,
        retiredWordIds: installed.retiredWordIds,
      );
    }
    await ContentPackage.activate(installed, repo.contentDir);
  }

  @override
  void dispose() {
    _disposed = true;
    if (!_closedLearningView.isCompleted) _closedLearningView.complete(false);
    final pendingView = _learningViewCompletion;
    if (pendingView != null && !pendingView.isCompleted) {
      pendingView.complete(false);
    }
    repo.onWriteWindowChanged = null;
    _playbackRequest++;
    _network?.cancel();
    _desktopNetwork?.dispose();
    _dayTimer?.cancel();
    _savedNotification?.cancel();
    _restoreTimer?.cancel();
    sync.removeListener(_syncChanged);
    sync.dispose();
    _audioEvents?.cancel();
    audio.dispose();
    repo.close();
    super.dispose();
  }
}
