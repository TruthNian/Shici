import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../domain/learning_engine.dart';
import '../domain/models.dart';
import '../domain/review_scheduler.dart';
import '../platform/backup_archive.dart';
import '../platform/content_package.dart';
import '../platform/local_restore_snapshot.dart';
import 'content_index.dart';
import 'content_version_store.dart';
import 'learning_event_index.dart';
import 'learning_projection_index.dart';
import 'legacy_feedback_index.dart';
import 'session_event_store.dart';
import 'session_index.dart';
import 'session_record_codec.dart';
import 'runtime_revision.dart';

/// Carries a private retry plan, never a learner-visible candidate list.
class BlindAssessmentCapacityException extends StateError {
  BlindAssessmentCapacityException._(Iterable<String> senseIds)
    : _senseIds = List.unmodifiable(senseIds),
      super('今日已达到1000个义项任务上限');
  final List<String> _senseIds;
}

/// A displayed group was changed elsewhere after this object was read.
/// Reload this exact group before writing; the caller may retain its draft.
class SessionChangedException extends StateError {
  final String sessionId;
  SessionChangedException(this.sessionId)
    : super('这个小组已有新的进度，请载入同一小组后继续；当前输入可保留。');
}

class RepoWriteInProgressException extends StateError {
  RepoWriteInProgressException() : super('正在完成内容更新，请稍候。');
}

/// Read-only entry availability, using the same candidates as group creation.
class StudyEntryState {
  final int remaining, inProgress, retryLimited, noQuestions, notDue;
  final List<TaskEntry> _available;
  final Set<String> _buildable;
  const StudyEntryState._(
    this.remaining,
    this.inProgress,
    this.retryLimited,
    this.noQuestions,
    this.notDue,
    this._available,
    this._buildable,
  );
  bool get canStart => _buildable.isNotEmpty;
}

/// One synchronous home read; task/session objects are never retained by a
/// repository cache or reused by a later call.
class HomeLearningSnapshot {
  final TodayLearningStats stats;
  final List<TaskEntry> tasks;
  final List<StudySession> unfinished;
  final StudyEntryState learningEntry, reviewEntry;
  final String learningDay;
  const HomeLearningSnapshot({
    required this.stats,
    required this.tasks,
    required this.unfinished,
    required this.learningEntry,
    required this.reviewEntry,
    required this.learningDay,
  });
}

/// Short-lived read memoization only. No scope survives a callback/await, and
/// only explicitly read-only entry points install it.
class _RepositoryReadScope {
  final metadata = <String, String?>{};
  Map<String, dynamic>? localSettings, sharedSettings;
  String? day, stamp, comprehensiveStamp;
}

class _SessionBinding {
  final String? winner;
  const _SessionBinding(this.winner);
}

/// Routes immutable compact evidence to the one sense/group being answered.
/// Normal local writes append to the ordered source. A late insertion, adopted
/// worker snapshot, generation switch or included-history change starts afresh.
class _LearningEvidenceLookup {
  final List<LearningEvent> source;
  final String generation, includedJson, localDevice;
  final Set<String> included;
  int consumed = 0;
  LearningEvent? lastSource;
  final active = <LearningEvent>[];
  final byId = <String, LearningEvent>{};
  final bySense = <String, List<LearningEvent>>{};
  final bySession = <String, List<LearningEvent>>{};
  final amendments = <String, List<LearningEvent>>{};
  final migrations = <LearningEvent>[];
  final deviceSequences = <String, int>{};
  DateTime? upperUtc;
  int localUpperSeq = 0;

  _LearningEvidenceLookup(
    this.source,
    this.generation,
    this.includedJson,
    this.localDevice,
  ) : included = stringList(jsonDecode(includedJson)).toSet();

  void consumeTail() {
    while (consumed < source.length) {
      final event = source[consumed++];
      lastSource = event;
      if (event.generationId != generation &&
          !included.contains(event.eventId)) {
        continue;
      }
      active.add(event);
      deviceSequences.update(
        event.deviceId,
        (previous) => max(previous, event.deviceSeq),
        ifAbsent: () => event.deviceSeq,
      );
      byId[event.eventId] = event;
      final senseId = event.payload['sense_id'];
      if (senseId != null) {
        (bySense[senseId.toString()] ??= []).add(event);
      }
      final sessionId = event.type == 'session_saved'
          ? jsonMap(event.payload['session'])['id']
          : event.payload['session_id'];
      if (sessionId != null) {
        (bySession[sessionId.toString()] ??= []).add(event);
      }
      if (const [
        'dispute',
        'content_revision',
        'evidence_correction',
      ].contains(event.type)) {
        for (final id in {
          ...stringList(event.payload['event_ids']),
          ...stringList(event.payload['affected_event_ids']),
        }) {
          (amendments[id] ??= []).add(event);
        }
      }
      if (event.type == 'content_migration') migrations.add(event);
      if (upperUtc == null || event.utc.isAfter(upperUtc!)) {
        upperUtc = event.utc;
      }
      if (event.deviceId == localDevice) {
        localUpperSeq = max(localUpperSeq, event.deviceSeq);
      }
    }
  }
}

/// Sendable existing in-memory projections only; never a lazy catalog or DB.
class _PreparedLearningView {
  final String stamp;
  final List<LearningEvent> events;
  final _LearningEvidenceLookup evidence;
  final Map<String, SenseProgress> progress;
  final Map<String, AnswerOutcome> outcomes;
  final Map<String, List<Map<String, dynamic>>> completions;
  final String? completionGeneration;
  final Map<String, String>? aliases;
  final DateTime? upperUtc;
  final LearningEvent? upperRemoteEvent;
  final int upperLocalSeq;
  final _SettlementRepair settlementRepair;
  final Map<String, String?> mediaInputs;
  final String? stagedProjection, projectionCatalog;
  final Map<String, int> timings;
  const _PreparedLearningView({
    required this.stamp,
    required this.events,
    required this.evidence,
    required this.progress,
    required this.outcomes,
    required this.completions,
    required this.completionGeneration,
    required this.aliases,
    required this.upperUtc,
    required this.upperRemoteEvent,
    required this.upperLocalSeq,
    required this.settlementRepair,
    required this.mediaInputs,
    required this.stagedProjection,
    required this.projectionCatalog,
    this.timings = const {},
  });
}

class _SettlementRepair {
  final String key;
  final int sourceRowid;
  final List<Map<String, dynamic>> writes;
  const _SettlementRepair(this.key, this.sourceRowid, this.writes);
}

class _WordSearchEntry {
  final WordEntry word;
  final String lemma;
  final Set<String> forms;
  _WordSearchEntry(this.word)
    : lemma = word.lemma.toLowerCase(),
      forms = word is IndexedWordEntry
          ? word.searchForms
          : {
              for (final form in [
                ...jsonMap(word.modules['1'])['forms'] as List? ?? [],
                ...jsonMap(word.modules['1'])['spelling_variants'] as List? ??
                    [],
              ])
                (jsonMap(form)['form'] ?? '').toString().toLowerCase(),
            };
}

/// Build a replacement view without exposing partially indexed content.
class _WordIndexes {
  final List<WordEntry> entries;
  final byId = <String, WordEntry>{};
  final bySense = <String, WordEntry>{};
  final senses = <String, SenseEntry>{};
  final search = <_WordSearchEntry>[];
  final lemmas = <String, WordEntry>{};
  final forms = <String, WordEntry>{};
  _WordIndexes(List<WordEntry> values) : entries = List.unmodifiable(values);

  void add(WordEntry word) {
    byId.putIfAbsent(word.id, () => word);
    for (final sense in word.senses) {
      bySense.putIfAbsent(sense.id, () => word);
      senses.putIfAbsent(sense.id, () => sense);
    }
    final entry = _WordSearchEntry(word);
    search.add(entry);
    lemmas.putIfAbsent(entry.lemma, () => word);
    for (final form in entry.forms) {
      forms.putIfAbsent(form, () => word);
    }
  }
}

/// Marker source: normal local persistence can reuse its folded immutable locks.
class _StoredSessionEvents extends Iterable<LearningEvent> {
  final String generation, sessionId;
  final List<LearningEvent> Function() read;
  _StoredSessionEvents(this.generation, this.sessionId, this.read);
  @override
  Iterator<LearningEvent> get iterator => read().iterator;
}

class _SessionLocks {
  final Map<String, ListeningResponse> responses;
  LearningEvent? last;
  _SessionLocks(this.responses, this.last);
}

class _ContentReviewProfile {
  final microseconds = <String, int>{};
  final calls = <String, int>{};
  void record(String phase, int elapsed) {
    microseconds[phase] = (microseconds[phase] ?? 0) + elapsed;
    calls[phase] = (calls[phase] ?? 0) + 1;
  }
}

class AppRepository {
  // Roll out the new wire representation with the matching Worker and devices.
  // A record's representation is immutable once it enters the outbox.
  static const _writeCompactSessions = bool.fromEnvironment(
    'SHICI_COMPACT_SESSION_RECORDS',
  );
  bool _compactSessionWrites = _writeCompactSessions;

  /// Normal launches wait for the bound Worker to advertise its decoder.
  /// Subsequent offline starts can continue using the acknowledged format.
  void loadCompactSessionCapability() {
    _compactSessionWrites =
        _writeCompactSessions && _meta('compact_session_records') == 'true';
  }

  bool get needsCompactSessionCapability =>
      _writeCompactSessions && !_compactSessionWrites;

  Future<void> confirmCompactSessionCapability() async {
    if (!needsCompactSessionCapability) return;
    _setMeta('compact_session_records', 'true');
    _compactSessionWrites = true;
  }

  final Database db;
  final String dataDir, contentDir;
  final DateTime Function() clock;
  _ContentReviewProfile? _contentReviewProfile;
  Map<String, Map<String, WordEntry?>>? _contentImportWords;
  Map<String, String?>? _contentReviewAudioDigests;
  List<WordEntry> _wordEntries = const [];
  Map<String, WordEntry> _wordsById = const {};
  Map<String, WordEntry> _wordsBySense = const {};
  Map<String, SenseEntry> _sensesById = const {};
  List<_WordSearchEntry> _searchEntries = const [];
  Map<String, WordEntry> _lemmaLookup = const {}, _formLookup = const {};
  String? _sessionEventGeneration;
  List<LearningEvent>? _sessionEventCache;
  final Map<String, _SessionLocks> _sessionLockCache = {};
  Expando<_SessionBinding> _sessionBindings = Expando<_SessionBinding>();
  final Map<String, String?> _sessionWinnerTokens = {};
  String? _sessionIncludedJson;
  Set<String> _sessionIncludedIds = const {};
  String? _taughtSensesStamp;
  final Map<String, bool> _taughtSensesCache = {};
  String? _comprehensiveRoundStamp;
  final Map<String, Map<QuizKind, LearningEvent>> _comprehensiveRoundCache = {};
  final Map<String, List<LearningEvent>> _comprehensiveRoundAmendments = {};
  String? _comprehensiveAmendmentStamp;
  final Set<String> _comprehensiveAmendmentReferences = {};
  final Set<StudySession> _pendingSessionBindings = {};
  String? _retainedLookupVersion;
  Map<String, WordEntry>? _retainedWordsBySense;
  List<LearningEvent>? _orderedEventCache;
  List<LearningEvent>? _learningEventCache;
  bool _backupExportInProgress = false;
  int _viewRevision = 0;

  /// Changes affecting learning views; sync cursors and upload acknowledgments
  /// deliberately do not invalidate the whole interface.
  int get viewRevision => _viewRevision;
  List<WordEntry> get _words => _wordEntries;
  set _words(List<WordEntry> entries) {
    final indexes = _WordIndexes(entries);
    for (final word in entries) {
      indexes.add(word);
    }
    _adoptWordIndexes(indexes);
  }

  Future<void> _activateWords(List<WordEntry> entries) async {
    if (_closed) return;
    final indexes = _WordIndexes(entries);
    for (var i = 0; i < entries.length; i++) {
      if (_closed) return;
      indexes.add(entries[i]);
      if ((i + 1) % 128 == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    if (!_closed) _adoptWordIndexes(indexes);
  }

  void _adoptWordIndexes(_WordIndexes indexes) {
    _wordEntries = indexes.entries;
    _wordsById = indexes.byId;
    _wordsBySense = indexes.bySense;
    _sensesById = indexes.senses;
    _availableSenseIds = indexes.senses.keys.toSet();
    _searchEntries = indexes.search;
    _lemmaLookup = indexes.lemmas;
    _formLookup = indexes.forms;
    _audioDigests.clear();
    _clearRetainedLookup();
    _senseAliasCache = null;
    _viewRevision++;
  }

  Map<String, SenseProgress>? _projection;
  DateTime? _projectionEventUpperUtc;
  LearningEvent? _projectionRemoteUpperEvent;
  int _projectionLocalUpperSeq = 0;
  Map<String, String>? _senseAliasCache;
  Map<String, List<Map<String, dynamic>>>? _taskCompletionCache;
  Map<String, AnswerOutcome> _taskOutcomeCache = {};
  String? _taskCompletionGeneration;
  final Map<String, String> _audioDigests = {};
  Future<void>? _automaticRestoreFlight;
  bool _manualRestoreInProgress = false;
  Future<bool>? _learningViewFlight;
  String? _preparedLearningViewStamp;
  Map<String, String?>? _projectionMedia;
  final _newProjectionMedia = <String, String?>{};
  bool _conflictingProjectionMedia = false;

  String? _cachedLearningViewStamp;
  int? _learningStampRevision, _learningStampDataVersion;
  _RepositoryReadScope? _readScope;
  _LearningEvidenceLookup? _learningEvidenceLookup;
  Set<String> _availableSenseIds = const {};
  bool _deferredLearningPlan = false;
  bool _closed = false;
  bool get isClosed => _closed;
  Completer<void>? _writeWindow;
  bool get isWriting => _writeWindow != null;
  Future<void> get writesReady => _writeWindow?.future ?? Future<void>.value();
  void Function(bool writing)? onWriteWindowChanged;

  Future<T> _withWriteWindow<T>(Future<T> Function() operation) async {
    if (_closed) throw StateError('应用已关闭');
    while (isWriting) {
      await writesReady;
      if (_closed) throw StateError('应用已关闭');
    }
    final gate = Completer<void>();
    _writeWindow = gate;
    onWriteWindowChanged?.call(true);
    try {
      await Future<void>.delayed(Duration.zero);
      if (_closed) throw StateError('应用已关闭');
      return await operation();
    } finally {
      _writeWindow = null;
      gate.complete();
      onWriteWindowChanged?.call(false);
    }
  }

  AppRepository._(this.db, this.dataDir, this.contentDir, this.clock);

  static Future<AppRepository> init(
    String dataDir,
    String contentDir, {
    String? deviceId,
    String initialTimeZone = 'Asia/Singapore',
    bool deferContentBootstrap = false,
    DateTime Function()? clock,
    void Function(String phase, Duration elapsed)? onInitializationTiming,
  }) async {
    final phaseTimer = onInitializationTiming == null
        ? null
        : (Stopwatch()..start());
    void timed(String phase) {
      if (phaseTimer == null) return;
      onInitializationTiming!(phase, phaseTimer.elapsed);
      phaseTimer.reset();
    }

    await Directory(dataDir).create(recursive: true);
    await Directory(contentDir).create(recursive: true);
    tzdata.initializeTimeZones();
    if (!tz.timeZoneDatabase.locations.containsKey(initialTimeZone)) {
      throw ArgumentError('设备时区无法识别，请选择有效的 IANA 时区');
    }
    final db = sqlite3.open('$dataDir/shici.sqlite');
    try {
      db.execute('PRAGMA journal_mode=WAL');
      db.execute('PRAGMA foreign_keys=ON');
      db.execute('''
      CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS events (
        event_id TEXT PRIMARY KEY, device_id TEXT NOT NULL, device_seq INTEGER NOT NULL,
        generation_id TEXT NOT NULL, type TEXT NOT NULL, occurred_at TEXT NOT NULL,
        learning_day TEXT NOT NULL, json TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS events_generation ON events(generation_id, occurred_at);
      CREATE TABLE IF NOT EXISTS outbox (event_id TEXT PRIMARY KEY REFERENCES events(event_id),
        retry_reason TEXT, retry_at TEXT);
      CREATE TABLE IF NOT EXISTS settings (key TEXT NOT NULL, shared INTEGER NOT NULL,
        json TEXT NOT NULL, PRIMARY KEY(key,shared));
      CREATE TABLE IF NOT EXISTS tasks (id TEXT PRIMARY KEY, generation_id TEXT NOT NULL,
        learning_day TEXT NOT NULL, sense_id TEXT NOT NULL, json TEXT NOT NULL,
        UNIQUE(generation_id,learning_day,sense_id));
      CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, generation_id TEXT NOT NULL,
        json TEXT NOT NULL, updated_at TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS restore_points (id TEXT PRIMARY KEY, created_at TEXT NOT NULL,
        json TEXT NOT NULL, snapshot TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS content_versions (version TEXT PRIMARY KEY, json TEXT NOT NULL,
        imported_at TEXT NOT NULL);
      PRAGMA user_version=1;
    ''');
      final repo = AppRepository._(
        db,
        dataDir,
        contentDir,
        clock ?? DateTime.now,
      );
      repo._setMetaIfAbsent('device_id', deviceId ?? repo._id('device'));
      repo._setMetaIfAbsent('generation_id', 'initial');
      repo._setMetaIfAbsent('device_seq', '0');
      repo._setMetaIfAbsent('cursor', '0');
      repo._setMetaIfAbsent('included_event_ids', '[]');
      for (final e in {
        'new_limit': DailyStudyLimits.defaultPerKind,
        'review_limit': DailyStudyLimits.defaultPerKind,
        'group_size': 5,
        'learning_timezone': initialTimeZone,
        'day_start_hour': 4,
        'learning_day_config_version': 1,
      }.entries) {
        repo._writeSettingIfAbsent(e.key, e.value, shared: true);
      }
      for (final e in {'theme': 'system', 'accent': 'us'}.entries) {
        repo._writeSettingIfAbsent(e.key, e.value, shared: false);
      }
      timed('database_and_settings');
      await _prepareStartupSchema('$dataDir/shici.sqlite');
      // Build the covering index off the interface isolate before recovering
      // this device's exact sequence across every generation. No new events
      // are authored until initialization returns.
      repo._recoverDeviceSequence();
      timed('runtime_and_session_schema');
      if (!SessionIndex.current(db)) {
        await SessionIndex.rebuild(
          '$dataDir/shici.sqlite',
          contentDir: contentDir,
        );
      }
      timed('session_evidence_index');
      final version = repo._meta('content_version');
      if (version != null) {
        final metadataJson = repo._meta('content_metadata:$version') ?? '{}';
        final indexed = await ContentIndex.readFromPath(
          db,
          '$dataDir/shici.sqlite',
          version,
          metadataJson,
        );
        timed('current_summary_read');
        if (indexed != null) {
          await repo._activateWords(indexed);
        } else {
          // Build this disposable edition index once, off the interface isolate.
          // Opening a second WAL connection keeps its large encode/write work
          // away from the loading animation; no learning rows are rewritten.
          await _buildContentIndex(
            '$dataDir/shici.sqlite',
            version,
            metadataJson,
          );
          timed('current_content_index_build');
          await repo._activateWords(
            await ContentIndex.readFromPath(
                  db,
                  '$dataDir/shici.sqlite',
                  version,
                  metadataJson,
                ) ??
                [],
          );
        }
      }
      timed('current_content_database_decode');
      if (!deferContentBootstrap) await repo.loadBootstrapContent();
      timed('bootstrap_files');
      repo._rebuildSharedSettingWinners();
      timed('shared_setting_winners');
      if (!repo._sessionWinnersCurrent()) {
        await _prepareStartupSessionWinners(
          '$dataDir/shici.sqlite',
          contentDir,
        );
      }
      timed('session_winners');
      repo._applyPendingDayConfig();
      timed('pending_day_config');
      if (!deferContentBootstrap) repo.repairStartupEvidence();
      timed('legacy_evidence_repair');
      return repo;
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  String get deviceId => _meta('device_id')!;
  String get generationId => _meta('generation_id')!;
  int get cursor => int.parse(_meta('cursor') ?? '0');
  String get contentVersion => _meta('content_version') ?? '0';
  bool get hasStoredEvents =>
      db.select('SELECT 1 FROM events LIMIT 1').isNotEmpty;
  String? get pendingDeviceSequenceRecovery =>
      _meta('device_sequence_recovery');

  void beginDeviceSequenceRecovery(String id) => _transaction(() {
    final pending = pendingDeviceSequenceRecovery;
    if (pending != null && pending != id) {
      throw StateError('待恢复设备身份与安全凭据不一致，请保留凭据并重试恢复');
    }
    if (hasStoredEvents) {
      if (pending == null || deviceId != id) {
        throw StateError('本机已有学习记录，不能自动重新绑定设备身份');
      }
      _recoverDeviceSequence();
    } else {
      bindDeviceId(id);
    }
    _setMeta('device_sequence_recovery', id);
  });

  void finishDeviceSequenceRecovery(String id, int sequence) => _transaction(
    () {
      if (sequence < 0 ||
          sequence > 9007199254740991 ||
          pendingDeviceSequenceRecovery != id ||
          deviceId != id) {
        throw StateError('设备身份恢复状态已改变，请重新恢复');
      }
      _raiseDeviceSequence(sequence);
      db.execute('DELETE FROM meta WHERE key=?', ['device_sequence_recovery']);
    },
  );

  void _ensureDeviceSequenceReady() {
    if (pendingDeviceSequenceRecovery != null) {
      throw StateError('正在恢复此设备身份，完成恢复后即可继续保存记录');
    }
  }

  /// Startup may postpone legacy disk adoption until a reused cloud identity's
  /// sequence has been recovered. The same import path serves both callers.
  Future<void> loadBootstrapContent() async {
    _ensureDeviceSequenceReady();
    if (_meta('content_version') != null) return;
    final activeEdition = await ContentPackage.activeEdition(contentDir);
    if (activeEdition != null) {
      await loadContentFile(
        activeEdition.sourceWordsPath!,
        contentVersion: activeEdition.version,
        retiredSenseIds: activeEdition.retiredSenseIds,
        retiredWordIds: activeEdition.retiredWordIds,
      );
      return;
    }
    final wordsFile = File('$contentDir/words.json');
    if (!await wordsFile.exists()) return;
    final decoded = jsonDecode(await wordsFile.readAsString());
    final list = decoded is List
        ? decoded
        : jsonMap(decoded)['words'] as List? ?? [];
    var installedVersion = decoded is Map
        ? (decoded['version'] ?? '1').toString()
        : '1';
    var retiredSenseIds = <String>{}, retiredWordIds = <String>{};
    final manifestFile = File('$contentDir/manifest.json');
    if (await manifestFile.exists()) {
      final manifest = jsonMap(jsonDecode(await manifestFile.readAsString()));
      retiredSenseIds = stringList(manifest['retired_sense_ids']).toSet();
      retiredWordIds = stringList(manifest['retired_word_ids']).toSet();
      installedVersion =
          (manifest['version'] ??
                  manifest['content_version'] ??
                  installedVersion)
              .toString();
    }
    await loadContent(
      list.map((e) => WordEntry.fromJson(jsonMap(e))).toList(),
      contentVersion: installedVersion,
      retiredSenseIds: retiredSenseIds,
      retiredWordIds: retiredWordIds,
    );
  }

  void repairStartupEvidence() {
    _ensureDeviceSequenceReady();
    _repairLegacyFeedbackEvidence();
  }

  void bindDeviceId(String id) {
    if (id.isEmpty || id.length > 128) throw ArgumentError('设备编号无效');
    if (id != deviceId) {
      if (db.select('SELECT 1 FROM events WHERE device_id=? LIMIT 1', [
        deviceId,
      ]).isNotEmpty) {
        throw StateError('已有本机事件，不能静默更换设备身份；请保留当前设备凭据或使用新安装');
      }
      _setMeta('device_id', id);
    }
    _recoverDeviceSequence();
  }

  void _raiseDeviceSequence(int sequence) {
    if (sequence > int.parse(_meta('device_seq') ?? '0')) {
      _setMeta('device_seq', '$sequence');
    }
  }

  void _recoverDeviceSequence() => _raiseDeviceSequence(
    db.select(
          'SELECT coalesce(max(device_seq),0) AS n FROM events WHERE device_id=?',
          [deviceId],
        ).single['n']
        as int,
  );

  int _snapshotDeviceSequence(Map<String, dynamic> snapshot) {
    var sequence = 0;
    for (final json in snapshot['events'] as List? ?? []) {
      final event = LearningEvent.fromJson(jsonMap(json));
      if (event.deviceId == deviceId) {
        sequence = max(sequence, event.deviceSeq);
      }
    }
    return sequence;
  }

  List<WordEntry> get words => _words;
  int get pendingCount =>
      (db.select('SELECT COUNT(*) AS n FROM outbox').first['n'] as int);
  String? get pendingRemoteGeneration => _meta('pending_remote_generation');
  int get workspaceRevision =>
      int.tryParse(_meta('workspace_revision') ?? '') ?? 0;
  int get generationBaseRevision =>
      int.tryParse(_meta('generation_base_revision') ?? '') ??
      workspaceRevision;
  DateTime? get lastSyncedAt =>
      DateTime.tryParse(_meta('last_synced_at') ?? '');
  Map<String, dynamic> get localSettings => _settings(false);
  Map<String, dynamic> get sharedSettings => _settings(true);
  String get learningDay {
    final scope = _readScope;
    final cached = scope?.day;
    if (cached != null) return cached;
    final settings = sharedSettings;
    tz.Location location;
    try {
      location = tz.getLocation(settings['learning_timezone'].toString());
    } catch (_) {
      location = tz.UTC;
    }
    final now = tz.TZDateTime.from(clock().toUtc(), location);
    final day = DateTime.utc(now.year, now.month, now.day).subtract(
      Duration(
        days: now.hour < (settings['day_start_hour'] as num).toInt() ? 1 : 0,
      ),
    );
    final result = day.toIso8601String().substring(0, 10);
    if (scope != null) scope.day = result;
    return result;
  }

  String? _meta(String key) {
    final scope = _readScope;
    if (scope != null && scope.metadata.containsKey(key)) {
      return scope.metadata[key];
    }
    final row = db.select('SELECT value FROM meta WHERE key=?', [key]);
    final result = row.isEmpty ? null : row.first['value'] as String;
    if (scope != null) scope.metadata[key] = result;
    return result;
  }

  T _withReadScope<T>(T Function() read) {
    if (_readScope != null) return read();
    _readScope = _RepositoryReadScope();
    try {
      return read();
    } finally {
      _readScope = null;
    }
  }

  void _setMeta(String key, String value) {
    if ([
      'generation_id',
      'included_event_ids',
      'content_version',
    ].contains(key)) {
      _comprehensiveAmendmentStamp = null;
    }
    if (key.startsWith('content_metadata:')) _clearRetainedLookup();
    if (const {
          'generation_id',
          'content_version',
          'included_event_ids',
          'pending_remote_generation',
          'pending_day_config',
          'pairing_join_generation',
        }.contains(key) &&
        _meta(key) != value) {
      _viewRevision++;
      if (key == 'generation_id' || key == 'included_event_ids') {
        _learningEventCache = null;
      }
    }
    db.execute(
      'INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value',
      [key, value],
    );
  }

  void _setMetaIfAbsent(String key, String value) => db.execute(
    'INSERT OR IGNORE INTO meta(key,value) VALUES(?,?)',
    [key, value],
  );
  String _id(String prefix) {
    final random = Random.secure();
    return '$prefix-${clock().toUtc().microsecondsSinceEpoch}-${List.generate(8, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
  }

  Map<String, dynamic> _settings(bool shared) {
    final scope = _readScope;
    final cached = shared ? scope?.sharedSettings : scope?.localSettings;
    if (cached != null) return cached;
    final result = {
      for (final row in db.select(
        'SELECT key,json FROM settings WHERE shared=?',
        [shared ? 1 : 0],
      ))
        row['key'] as String: jsonDecode(row['json'] as String),
    };
    if (scope != null) {
      if (shared) {
        scope.sharedSettings = result;
      } else {
        scope.localSettings = result;
      }
    }
    return result;
  }

  void _writeSettingIfAbsent(
    String key,
    dynamic value, {
    required bool shared,
  }) => db.execute(
    'INSERT OR IGNORE INTO settings(key,shared,json) VALUES(?,?,?)',
    [key, shared ? 1 : 0, jsonEncode(value)],
  );
  void _writeSetting(String key, dynamic value, {required bool shared}) {
    final encoded = jsonEncode(value);
    final old = db.select(
      'SELECT json FROM settings WHERE key=? AND shared=?',
      [key, shared ? 1 : 0],
    );
    if (old.isEmpty || old.first['json'] != encoded) _viewRevision++;
    db.execute(
      'INSERT INTO settings(key,shared,json) VALUES(?,?,?) ON CONFLICT(key,shared) DO UPDATE SET json=excluded.json',
      [key, shared ? 1 : 0, encoded],
    );
  }

  bool _writeStartedWithCurrentProjection = false;
  T _transaction<T>(
    T Function() run, {
    bool preservePreparedView = false,
    void Function()? finishPrepared,
  }) {
    if (isWriting) throw RepoWriteInProgressException();
    final preparedProgress = _projection;
    final preparedProofs = _taskCompletionCache;
    final preparedEvents = _learningEventCache;
    final preparedGeneration = generationId;
    final preparedContent = contentVersion;
    db.execute('BEGIN IMMEDIATE');
    try {
      // Revalidate under the write lock: a second open instance can commit
      // between a caller observing the prepared view and BEGIN IMMEDIATE.
      _writeStartedWithCurrentProjection =
          (preservePreparedView || finishPrepared != null) &&
          learningViewIsCurrent;
      final value = run();
      for (final session in _pendingSessionBindings) {
        _sessionBindings[session] = _SessionBinding(
          _sessionWinnerToken(session),
        );
      }
      if (_writeStartedWithCurrentProjection) finishPrepared?.call();
      if (_writeStartedWithCurrentProjection &&
          preservePreparedView &&
          identical(preparedProgress, _projection) &&
          identical(preparedProofs, _taskCompletionCache) &&
          identical(preparedEvents, _learningEventCache) &&
          preparedGeneration == generationId &&
          preparedContent == contentVersion &&
          _taskCompletionGeneration == generationId) {
        // Capture within the same write transaction. A neutral session edit
        // cannot adopt an unrelated change committed after this transaction.
        _advanceIndexedProjection(_learningViewStamp());
      }
      db.execute('COMMIT');
      _pendingSessionBindings.clear();
      return value;
    } catch (_) {
      if (!db.autocommit) db.execute('ROLLBACK');
      SessionEventStore.clear(db);
      _preparedLearningViewStamp = null;
      _projectionMedia = null;
      _newProjectionMedia.clear();
      // A failed transaction can have cached its uncommitted revision. The
      // next transaction may reuse that number for different state, while
      // PRAGMA data_version deliberately ignores this connection's writes.
      _cachedLearningViewStamp = null;
      _learningStampRevision = null;
      _learningStampDataVersion = null;
      _orderedEventCache = null;
      _learningEventCache = null;
      _projection = null;
      _senseAliasCache = null;
      _taskCompletionCache = null;
      _sessionEventGeneration = null;
      _sessionEventCache = null;
      _sessionLockCache.clear();
      _sessionBindings = Expando<_SessionBinding>();
      _sessionWinnerTokens.clear();
      _taughtSensesStamp = null;
      _taughtSensesCache.clear();
      _comprehensiveRoundStamp = null;
      _comprehensiveRoundCache.clear();
      _comprehensiveRoundAmendments.clear();
      _comprehensiveAmendmentStamp = null;
      _comprehensiveAmendmentReferences.clear();
      _pendingSessionBindings.clear();
      _clearRetainedLookup();
      rethrow;
    } finally {
      _writeStartedWithCurrentProjection = false;
    }
  }

  void setSetting(String key, dynamic value, {bool shared = false}) {
    if (shared && (key == 'new_limit' || key == 'review_limit')) {
      if (value is! int) throw ArgumentError('每日任务量必须为整数');
      final limits = DailyStudyLimits.fromSettings(sharedSettings);
      setDailyLimits(
        key == 'new_limit' ? value : limits.newLimit,
        key == 'review_limit' ? value : limits.reviewLimit,
      );
      return;
    }
    if (key == 'learning_timezone') {
      if (value is! String ||
          !tz.timeZoneDatabase.locations.containsKey(value)) {
        throw ArgumentError('学习时区无效，请使用有效的 IANA 时区名称');
      }
    }
    if (key == 'day_start_hour' && (value is! int || value < 0 || value > 23)) {
      throw ArgumentError('学习日开始时间必须为 0 至 23 的整数');
    }
    _transaction(() {
      if (shared && (key == 'learning_timezone' || key == 'day_start_hour')) {
        _append('settings_changed', {
          'pending_day_config': {key: value, 'after_day': learningDay},
        });
      } else {
        if (shared) {
          _append('settings_changed', {'key': key, 'value': value});
        } else {
          _writeSetting(key, value, shared: false);
        }
      }
    });
  }

  void setDailyLimits(int newLimit, int reviewLimit) {
    if (!DailyStudyLimits.isValid(newLimit, reviewLimit)) {
      throw ArgumentError('新学与复习合计必须在0至1000个义项任务之间');
    }
    _transaction(() {
      for (final entry in {
        'new_limit': newLimit,
        'review_limit': reviewLimit,
      }.entries) {
        if (sharedSettings[entry.key] != entry.value) {
          _append('settings_changed', {'key': entry.key, 'value': entry.value});
        }
      }
    });
  }

  static Map<String, dynamic> _sharedSettingChanges(LearningEvent event) {
    final delayed = jsonMap(event.payload['pending_day_config']);
    return delayed.isNotEmpty
        ? {
            for (final key in ['learning_timezone', 'day_start_hour'])
              if (delayed.containsKey(key)) key: delayed[key],
          }
        : event.payload['key'] != null
        ? {event.payload['key'].toString(): event.payload['value']}
        : <String, dynamic>{};
  }

  static Map<String, int> _settingClock(LearningEvent event) => {
    for (final entry in jsonMap(
      event.payload['observed_setting_heads'],
    ).entries)
      if (entry.value is num && (entry.value as num).toInt() > 0)
        entry.key: (entry.value as num).toInt(),
    event.deviceId: event.deviceSeq,
  };

  Map<String, int> _observedSettingHeads() {
    final heads = <String, int>{};
    for (final row in db.select(
      "SELECT json FROM events WHERE generation_id=? AND type='settings_changed'",
      [generationId],
    )) {
      final event = LearningEvent.fromJson(
        jsonMap(jsonDecode(row['json'] as String)),
      );
      for (final entry in _settingClock(event).entries) {
        heads[entry.key] = max(heads[entry.key] ?? 0, entry.value);
      }
    }
    return heads;
  }

  static LearningEvent _settingWinner(List<LearningEvent> candidates) {
    final latest = <String, LearningEvent>{};
    for (final event in candidates) {
      final previous = latest[event.deviceId];
      if (previous == null ||
          event.deviceSeq > previous.deviceSeq ||
          (event.deviceSeq == previous.deviceSeq &&
              LearningEngine.compareEvents(event, previous) > 0)) {
        latest[event.deviceId] = event;
      }
    }
    bool after(LearningEvent newer, LearningEvent older) {
      final a = _settingClock(newer), b = _settingClock(older);
      final devices = {...a.keys, ...b.keys};
      return devices.every((id) => (a[id] ?? 0) >= (b[id] ?? 0)) &&
          devices.any((id) => (a[id] ?? 0) > (b[id] ?? 0));
    }

    final heads = latest.values.toList();
    // An edit made after observing a remote setting wins even when this
    // device's clock runs behind it. For concurrent heads retain the legacy
    // UTC/id merge with same-device sequence constraints, including old events
    // whose later device sequence has an earlier wall-clock timestamp.
    final concurrentIds = heads
        .where((event) => !heads.any((other) => after(other, event)))
        .map((event) => event.eventId)
        .toSet();
    return LearningEngine.causalOrder(candidates)
        .lastWhere((event) => concurrentIds.contains(event.eventId));
  }

  void _rebuildSharedSettingWinners({Set<String>? keys}) {
    final candidates = <String, List<LearningEvent>>{};
    final rows = db.select(
      "SELECT json FROM events WHERE generation_id=? AND type='settings_changed' ORDER BY occurred_at,event_id",
      [generationId],
    );
    for (final row in rows) {
      final event = LearningEvent.fromJson(
        jsonMap(jsonDecode(row['json'] as String)),
      );
      for (final key in _sharedSettingChanges(event).keys) {
        if (keys == null || keys.contains(key)) {
          candidates.putIfAbsent(key, () => []).add(event);
        }
      }
    }
    for (final entry in candidates.entries) {
      final event = _settingWinner(entry.value);
      final key = entry.key;
      final value = _sharedSettingChanges(event)[key];
      final delayed = jsonMap(event.payload['pending_day_config']);
      _setMeta('setting_winner:$key', event.encode());
      if (delayed.isEmpty) {
        _writeSetting(key, value, shared: true);
      } else {
        final pending = jsonMap(
          jsonDecode(_meta('pending_day_config') ?? '{}'),
        );
        final after = jsonMap(pending['field_after_days']);
        if (_meta('applied_day_config:$key') == event.eventId) {
          pending.remove(key);
          after.remove(key);
        } else {
          pending[key] = value;
          after[key] = delayed['after_day'] ?? event.learningDay;
          pending['after_day'] = delayed['after_day'] ?? event.learningDay;
        }
        pending['field_after_days'] = after;
        _setMeta('pending_day_config', jsonEncode(pending));
      }
    }
  }

  void _applySharedSettingEvent(LearningEvent event) {
    if (event.type != 'settings_changed' ||
        event.generationId != generationId) {
      return;
    }
    _rebuildSharedSettingWinners(
      keys: _sharedSettingChanges(event).keys.toSet(),
    );
  }

  void _applyPendingDayConfig() {
    final pending = jsonMap(jsonDecode(_meta('pending_day_config') ?? '{}'));
    if (pending.isEmpty) return;
    final day = learningDay;
    final after = jsonMap(pending['field_after_days']);
    var changed = false;
    for (final key in ['learning_timezone', 'day_start_hour']) {
      final afterDay = (after[key] ?? pending['after_day'] ?? day).toString();
      if (pending.containsKey(key) && day.compareTo(afterDay) > 0) {
        _writeSetting(key, pending[key], shared: true);
        final winnerJson = _meta('setting_winner:$key');
        if (winnerJson != null) {
          _setMeta(
            'applied_day_config:$key',
            LearningEvent.fromJson(jsonMap(jsonDecode(winnerJson))).eventId,
          );
        }
        pending.remove(key);
        after.remove(key);
        changed = true;
      }
    }
    if (changed) {
      final settings = sharedSettings;
      final digest = sha256
          .convert(
            utf8.encode(
              _canonical([
                settings['learning_timezone'],
                settings['day_start_hour'],
              ]),
            ),
          )
          .toString();
      _writeSetting(
        'learning_day_config_version',
        int.parse(digest.substring(0, 12), radix: 16),
        shared: true,
      );
    }
    if (!pending.containsKey('learning_timezone') &&
        !pending.containsKey('day_start_hour')) {
      db.execute('DELETE FROM meta WHERE key=?', ['pending_day_config']);
    } else {
      pending['field_after_days'] = after;
      _setMeta('pending_day_config', jsonEncode(pending));
    }
  }

  String? _projectionAudioDigest(String path) {
    final digest = _audioDigest(path);
    final media = _projectionMedia;
    if (media != null) {
      if (!media.containsKey(path)) {
        media[path] = digest;
        _newProjectionMedia[path] = digest;
      } else if (media[path] != digest) {
        // One original result used two different identities. Never persist it
        // as if either identity alone were sufficient.
        _conflictingProjectionMedia = true;
      }
    }
    return digest;
  }

  String? _audioDigest(String path) {
    if (!_safeRelative(path) || !path.startsWith('versions/')) return null;
    final operation = _contentReviewAudioDigests;
    if (operation?.containsKey(path) == true) {
      final cached = operation![path];
      _contentReviewProfile?.record(
        cached == null ? 'audio_missing_cache' : 'audio_digest_cache',
        0,
      );
      return cached;
    }
    final cached = _audioDigests[path];
    if (cached != null) {
      _contentReviewProfile?.record('audio_digest_cache', 0);
      operation?[path] = cached;
      return cached;
    }
    // Clips are small. Read the actual clip, never the entire 40,000-file
    // package manifest during the first playback or draft lock merge.
    try {
      final profile = _contentReviewProfile;
      final watch = profile == null ? null : (Stopwatch()..start());
      final resolved = ContentPackage.resolveMediaPath(contentDir, path);
      profile?.record('audio_path_resolution', watch!.elapsedMicroseconds);
      watch?.reset();
      final bytes = File(resolved).readAsBytesSync();
      profile?.record('audio_file_read', watch!.elapsedMicroseconds);
      watch?.reset();
      final digest = sha256.convert(bytes).toString();
      profile?.record('audio_sha256', watch!.elapsedMicroseconds);
      if (_audioDigests.length >= 1024) {
        _audioDigests.remove(_audioDigests.keys.first);
      }
      operation?[path] = digest;
      return _audioDigests[path] = digest;
    } on FileSystemException {
      _contentReviewProfile?.record('audio_missing_file', 0);
      operation?[path] = null;
      return null;
    }
  }

  bool _sameAudio(String before, String after) {
    if (before == after) return true;
    final previous = _projectionAudioDigest(before),
        current = _projectionAudioDigest(after);
    return previous != null && current != null && previous == current;
  }

  static String _senseWordAudio(
    WordEntry word,
    SenseEntry sense,
    String accent,
  ) => word.audioForSense(sense, accent);

  WordEntry? _versionWordForSense(
    String version,
    String senseId, {
    Map<String, List<WordEntry>>? cache,
  }) {
    if (version == contentVersion) {
      return _wordsBySense[senseId];
    }
    return _retainedWordForSense(version, senseId);
  }

  // A manifest prefix change alone is never a changed word input. Modern
  // responses name the actual played file; legacy ones retain their source
  // package and are rechecked only when its known bytes really differ.
  bool _listeningInputChanged(
    Map<String, dynamic> payload,
    WordEntry targetWord,
    SenseEntry targetSense, {
    Map<String, List<WordEntry>>? cache,
  }) {
    final response = jsonMap(payload['listening_response']);
    final path = response['word_audio_path']?.toString();
    final accent = response['word_audio_accent']?.toString();
    if (path != null && (accent == 'us' || accent == 'uk')) {
      final before =
          response['word_audio_sha256']?.toString() ??
          _projectionAudioDigest(path);
      final after = _projectionAudioDigest(
        _senseWordAudio(targetWord, targetSense, accent!),
      );
      return before != null && after != null && before != after;
    }
    final version = payload['content_version']?.toString();
    final sourceId = payload['sense_id']?.toString();
    if (version == null || sourceId == null) return false;
    final source = _versionWordForSense(version, sourceId, cache: cache);
    final sense = source?.senses
        .where((sense) => sense.id == sourceId)
        .firstOrNull;
    if (source == null || sense == null || source.id != targetWord.id) {
      return false;
    }
    return ['us', 'uk'].any((accent) {
      final before = _projectionAudioDigest(
        _senseWordAudio(source, sense, accent),
      );
      final after = _projectionAudioDigest(
        _senseWordAudio(targetWord, targetSense, accent),
      );
      return before != null && after != null && before != after;
    });
  }

  /// Decide the impact on this response, not on every use of its question.
  /// Imports, resumed groups and late offline answers must use the same rule.
  /// The source question and raw response remain immutable; a change only
  /// requests a fresh check and never promotes an old failure into a pass.
  bool _answerNeedsContentReview(
    Map<String, dynamic> payload,
    WordEntry targetWord,
    SenseEntry targetSense, {
    WordEntry? sourceWord,
    QuizQuestion? sourceQuestion,
  }) {
    final profile = _contentReviewProfile;
    final watch = profile == null ? null : (Stopwatch()..start());
    final wordInputChanged =
        payload['kind'] == QuizKind.listening.name &&
        _listeningInputChanged(payload, targetWord, targetSense);
    profile?.record('word_input', watch!.elapsedMicroseconds);
    watch?.reset();
    final sourceId = payload['sense_id']?.toString();
    final sourceVersion = payload['content_version']?.toString();
    sourceWord ??= sourceVersion != null && sourceId != null
        ? _versionWordForSense(sourceVersion, sourceId)
        : null;
    profile?.record('source_word', watch!.elapsedMicroseconds);
    watch?.reset();
    final sourceSense =
        sourceWord?.senses.where((sense) => sense.id == sourceId).firstOrNull ??
        sourceWord?.senses
            .where((sense) => sense.id == _resolveSenseId(sourceId ?? ''))
            .firstOrNull;
    final questionId = payload['question_id']?.toString();
    sourceQuestion ??= sourceSense?.questions
        .where((question) => question.id == questionId)
        .firstOrNull;
    // The input edition records what was presented. A separately recorded
    // grading edition may correct an unsubmitted answer key, never the input.
    final gradingVersion = payload['grading_content_version']?.toString();
    if (gradingVersion != null && gradingVersion != sourceVersion) {
      final gradingWord = sourceId == null
          ? null
          : _versionWordForSense(gradingVersion, sourceId);
      final gradingSense = gradingWord?.senses
          .where((sense) => sense.id == sourceId)
          .firstOrNull;
      final gradingQuestion = gradingSense?.questions
          .where((question) => question.id == questionId)
          .firstOrNull;
      final inputQuestion = sourceSense?.questions
          .where((question) => question.id == questionId)
          .firstOrNull;
      if (sourceWord == null ||
          sourceSense == null ||
          gradingWord == null ||
          gradingSense == null ||
          inputQuestion == null ||
          gradingQuestion == null ||
          !_sameSenseInput(
            sourceWord,
            sourceSense,
            gradingWord,
            gradingSense,
          ) ||
          !_sameQuestionInput(inputQuestion, gradingQuestion) ||
          payload['question_version'] != gradingQuestion.version) {
        return true;
      }
      sourceQuestion = gradingQuestion;
    }
    final targetQuestion = targetSense.questions
        .where((question) => question.id == questionId)
        .firstOrNull;
    profile?.record('question_resolution', watch!.elapsedMicroseconds);
    watch?.reset();
    final sameQuestionAudio =
        sourceQuestion == null ||
        targetQuestion == null ||
        _sameAudio(sourceQuestion.audio, targetQuestion.audio);
    profile?.record('question_audio', watch!.elapsedMicroseconds);
    watch?.reset();
    final changed = _responseContentChanged(
      payload,
      sourceSense: sourceSense,
      targetSense: targetSense,
      sourceQuestion: sourceQuestion,
      targetQuestion: targetQuestion,
      sameWord: sourceWord == null || sourceWord.id == targetWord.id,
      sameQuestionAudio: sameQuestionAudio,
      wordInputChanged: wordInputChanged,
    );
    profile?.record('response_evaluation', watch!.elapsedMicroseconds);
    return changed;
  }

  /// Pure per-response semantics, also usable by an import worker. Callers
  /// resolve immutable source objects and actual media identities once.
  static bool _responseContentChanged(
    Map<String, dynamic> payload, {
    SenseEntry? sourceSense,
    required SenseEntry targetSense,
    QuizQuestion? sourceQuestion,
    required QuizQuestion? targetQuestion,
    bool sameWord = true,
    required bool sameQuestionAudio,
    required bool wordInputChanged,
  }) {
    if (!sameWord) return true;
    if (sourceSense != null &&
        (sourceSense.pos != targetSense.pos ||
            sourceSense.definitionEn != targetSense.definitionEn ||
            sourceSense.definitionZh != targetSense.definitionZh)) {
      return true;
    }
    final questionId = payload['question_id']?.toString();
    if (questionId == null || questionId.isEmpty) return wordInputChanged;
    // A retained source object proves deletion. An unknown legacy ID without
    // its source is not proof that a real question was removed.
    if (targetQuestion == null) {
      return sourceQuestion != null;
    }
    if (sourceQuestion == null) {
      // Missing old content is not itself proof that every old answer changed.
      // Preserve sparse history unless its recorded input is demonstrably
      // incompatible. In particular, do not rescore it as a new pass.
      final kind = payload['kind']?.toString();
      // A modern answer can name audio from an edition this peer never had.
      // Different bytes alone do not prove a different semantic task or a bad
      // response. Do not let an older peer publish a global revocation from
      // that missing context; an explicitly incompatible known kind still does.
      return kind != null && kind != targetQuestion.kind.name;
    }
    String optionSet(List<String> values) =>
        _canonical(values.toSet().toList()..sort());
    // Filling in an absent source sentence is compatible reference metadata;
    // the quiz renders prompt, not context. A changed known sentence still
    // changes the semantic task. Chinese support is visible before answering
    // non-listening questions, but is hidden throughout the listening quiz.
    final changedContext =
        sourceQuestion.context?.isNotEmpty == true &&
        targetQuestion.context?.isNotEmpty == true &&
        sourceQuestion.context != targetQuestion.context;
    String visibleSupport(QuizQuestion question) =>
        question.kind == QuizKind.listening
        ? ''
        : question.supportZh?.trim() ?? '';
    if (sourceQuestion.kind != targetQuestion.kind ||
        sourceQuestion.prompt != targetQuestion.prompt ||
        changedContext ||
        visibleSupport(sourceQuestion) != visibleSupport(targetQuestion) ||
        optionSet(sourceQuestion.choices) !=
            optionSet(targetQuestion.choices) ||
        optionSet(sourceQuestion.meaningChoices) !=
            optionSet(targetQuestion.meaningChoices) ||
        !sameQuestionAudio) {
      return true;
    }
    if (!wordInputChanged &&
        _scoringFingerprint(sourceQuestion) ==
            _scoringFingerprint(targetQuestion)) {
      return false;
    }
    if (!payload.containsKey('raw_answer') ||
        (sourceQuestion.kind == QuizKind.listening &&
            (sourceQuestion.meaningAnswer != null ||
                targetQuestion.meaningAnswer != null) &&
            !payload.containsKey('meaning_answer'))) {
      return true;
    }
    final raw = payload['listening_skipped'] == true
        ? ''
        : (payload['raw_answer'] ?? '').toString();
    final meaning = payload['meaning_answer']?.toString();
    final accent = jsonMap(
      payload['listening_response'],
    )['word_audio_accent']?.toString();
    final before = LearningEngine.evaluate(
      sourceQuestion,
      raw,
      meaningAnswer: meaning,
      wordAudioAccent: accent,
    );
    final after = LearningEngine.evaluate(
      targetQuestion,
      raw,
      meaningAnswer: meaning,
      wordAudioAccent: accent,
    );
    if (wordInputChanged) {
      // A clearer voice is not a new learning requirement. Keep a response
      // which was correct for its frozen input and is still correct under the
      // unchanged question/meaning. The original input, lock and outcome stay
      // immutable; this never upgrades an old failure into a pass.
      return sourceSense == null ||
          sourceQuestion.kind != QuizKind.listening ||
          before != AnswerOutcome.independent ||
          after != AnswerOutcome.independent;
    }
    return before != after;
  }

  Map<String, dynamic> _contentStoragePlan(
    String version,
    List<WordEntry> entries, {
    bool sameCurrent = false,
  }) {
    final existing = db.select(
      'SELECT imported_at FROM content_versions WHERE version=?',
      [version],
    );
    final metadata = jsonMap(
      jsonDecode(_meta('content_metadata:$version') ?? '{}'),
    );
    if (existing.isNotEmpty) {
      final additions = _compatibleContentMetadata(version, entries);
      if (additions == null) throw StateError('内容版本 $version 的资料不一致，原恢复点已保留');
      for (final key in ['senses', 'questions']) {
        final merged = jsonMap(metadata[key]);
        for (final entry in jsonMap(additions[key]).entries) {
          merged[entry.key] = {
            ...jsonMap(merged[entry.key]),
            ...jsonMap(entry.value),
          };
        }
        metadata[key] = merged;
      }
      if (additions['bind_module_audio'] == true) {
        metadata['bind_module_audio'] = true;
      }
    }
    return {
      'same_current': sameCurrent,
      'existing': existing.isNotEmpty,
      'content_json': jsonEncode(entries.map((word) => word.toJson()).toList()),
      'metadata_json': jsonEncode(metadata),
      'imported_at': existing.isEmpty
          ? clock().toUtc().toIso8601String()
          : existing.single['imported_at'],
    };
  }

  Map<String, dynamic> _planContentImport(
    List<WordEntry> entries, {
    required String contentVersion,
    Map<String, List<String>> senseMigrations = const {},
    Set<String> retiredSenseIds = const {},
    Set<String> retiredWordIds = const {},
    void Function(String phase)? onPlanPhase,
  }) {
    _validateWords(entries);
    final newWordIds = entries.map((word) => word.id).toSet();
    final newSenseIds = entries
        .expand((word) => word.senses)
        .map((sense) => sense.id)
        .toSet();
    for (final migration in senseMigrations.entries) {
      if (migration.key.trim().isEmpty ||
          migration.value.isEmpty ||
          migration.value.toSet().length != migration.value.length ||
          !migration.value.every(newSenseIds.contains)) {
        throw FormatException('义项迁移映射无效 ${migration.key}');
      }
    }
    if (retiredSenseIds.any(
          (id) => id.trim().isEmpty || newSenseIds.contains(id),
        ) ||
        retiredWordIds.any(
          (id) => id.trim().isEmpty || newWordIds.contains(id),
        )) {
      throw const FormatException('退休词或义项仍存在于当前词库');
    }
    final retired = {
      ...retiredSenseIds,
      for (final word in _words.where(
        (word) => retiredWordIds.contains(word.id),
      ))
        ...word.senses.map((sense) => sense.id),
    };
    if (retired.any(senseMigrations.containsKey)) {
      throw const FormatException('退休义项不能同时迁移到其他义项');
    }
    onPlanPhase?.call('validate_retirements');
    final retained = db.select(
      'SELECT 1 FROM content_versions WHERE version=?',
      [contentVersion],
    );
    if (retained.isNotEmpty) {
      final additions = _compatibleContentMetadata(contentVersion, entries);
      if (additions == null) {
        throw FormatException(
          '内容版本 $contentVersion 已存在不同资料，请使用新的版本编号；原版本和恢复点已保留',
        );
      }
    }
    final sameCurrent =
        retained.isNotEmpty && this.contentVersion == contentVersion;
    onPlanPhase?.call('retained_compatibility');
    final ids = <String>{};
    final senses = <String>{};
    final questions = <String>{};
    for (final word in entries) {
      if (!ids.add(word.id)) throw FormatException('重复词条编号 ${word.id}');
      for (final sense in word.senses) {
        if (!senses.add(sense.id)) throw FormatException('重复义项编号 ${sense.id}');
        for (final question in sense.questions) {
          if (!questions.add(question.id)) {
            throw FormatException('重复题目编号 ${question.id}');
          }
        }
      }
    }
    final affected = <String>{};
    final oldSenses = {
      for (final w in _words)
        for (final s in w.senses) s.id: s,
    };
    final newSenses = {
      for (final word in entries)
        for (final sense in word.senses) sense.id: sense,
    };
    onPlanPhase?.call('sense_indexes');
    if (retained.isEmpty) {
      // A sense ID is the stable identity carried by every answer. Reusing an
      // already migrated/retired ID for another meaning would reinterpret old
      // evidence before any alias traversal can protect it. Existing immutable
      // editions remain eligible for an explicit rollback.
      for (final migration in senseMigrations.entries) {
        if (migration.value.contains(migration.key)) continue;
        final previous = oldSenses[migration.key];
        final next = newSenses[migration.key];
        if (previous == null || next == null) continue;
        // The same package cannot move an old identity away and fill its slot
        // with another concept. Ordinary in-place content corrections retain
        // their existing response-review path instead of being a new identity.
        final beforeWord = _wordsBySense[migration.key]!;
        final afterWord = entries.singleWhere(
          (word) => word.senses.any((sense) => sense.id == migration.key),
        );
        if (beforeWord.id != afterWord.id ||
            beforeWord.lemma != afterWord.lemma ||
            previous.pos != next.pos ||
            previous.definitionEn != next.definitionEn ||
            previous.definitionZh != next.definitionZh) {
          throw FormatException('义项编号 ${migration.key} 已用于其他含义，请为新义项使用新编号');
        }
      }
      final introduced = newSenses.keys.toSet().difference(
        oldSenses.keys.toSet(),
      );
      if (introduced.isNotEmpty) {
        final reused = db
            .select(
              r'''SELECT DISTINCT source.key AS sense_id FROM events e
                JOIN json_each(e.json,'$.payload.sense_map') source
                WHERE e.type='content_migration'
                  AND source.key IN (SELECT value FROM json_each(?))''',
              [jsonEncode(introduced.toList())],
            )
            .map((row) => row['sense_id'] as String)
            .toSet();
        final incomingWords = {
          for (final word in entries)
            for (final sense in word.senses)
              if (introduced.contains(sense.id)) sense.id: word,
        };
        final retiredWordCandidates = <String>{};
        for (final row in db.select(
          "SELECT value FROM meta WHERE key LIKE 'content_retirements:%'",
        )) {
          final retirement = jsonMap(jsonDecode(row['value'] as String));
          reused.addAll(
            stringList(retirement['retired_sense_ids'])
                .where(introduced.contains),
          );
          final retiredWords = stringList(retirement['retired_word_ids'])
              .toSet();
          retiredWordCandidates.addAll(
            incomingWords.keys.where(
              (id) => retiredWords.contains(incomingWords[id]!.id),
            ),
          );
        }
        if (reused.isNotEmpty || retiredWordCandidates.isNotEmpty) {
          final requiredProof = {...reused};
          // A retired word may return with a genuinely fresh sense ID. Only
          // its previously used sense IDs need to match a historical meaning.
          reused.addAll(retiredWordCandidates);
          final seen = <String>{};
          final proven = <String>{};
          void checkHistorical(String version, String id) {
            if (proven.contains(id)) return;
            final previous = _retainedWordForSense(version, id);
            final previousSense = previous?.senses
                .where((sense) => sense.id == id)
                .firstOrNull;
            if (previous == null || previousSense == null) return;
            seen.add(id);
            final incoming = incomingWords[id]!;
            final next = newSenses[id]!;
            if (previous.id == incoming.id &&
                previous.lemma == incoming.lemma &&
                previousSense.pos == next.pos &&
                previousSense.definitionEn == next.definitionEn &&
                previousSense.definitionZh == next.definitionZh) {
              // In-place corrections and immutable-edition rollbacks are
              // allowed. One retained exact meaning proves this is a returning
              // identity; a different older wording cannot erase that proof.
              proven.add(id);
            }
          }

          // Modern editions answer the small (version, ID) lookup from retained
          // indexes. Ordinary new vocabulary never decodes historical packages.
          for (final row in db.select(
            '''SELECT s.version,s.sense_id FROM content_index_sources i
              JOIN content_versions c ON c.version=i.version
                AND c.imported_at=i.source_imported_at
              JOIN json_each(?) requested
              JOIN content_index_senses s
                ON s.version=i.version AND s.sense_id=requested.value
              ORDER BY c.imported_at DESC,c.rowid DESC,s.sense_id''',
            [jsonEncode(reused.toList())],
          )) {
            checkHistorical(
              row['version'] as String,
              row['sense_id'] as String,
            );
          }
          // Pre-index editions need their existing single-word SQL fallback,
          // only when an actually retired/migrated ID is being reintroduced.
          for (final row in db.select(
            '''SELECT c.version FROM content_versions c
              LEFT JOIN content_index_sources i ON i.version=c.version
                AND i.source_imported_at=c.imported_at
              WHERE i.version IS NULL ORDER BY c.imported_at DESC,c.rowid DESC''',
          )) {
            for (final id in reused) {
              checkHistorical(row['version'] as String, id);
            }
          }
          final changed = seen.difference(proven);
          if (changed.isNotEmpty) {
            throw FormatException(
              '义项编号 ${changed.join('、')} 已用于其他含义，请为新义项使用新编号',
            );
          }
          final unknown = requiredProof.difference(seen);
          if (unknown.isNotEmpty) {
            throw FormatException('无法核实旧义项编号 ${unknown.join('、')} 的含义，请使用新编号');
          }
        }
      }
    }
    onPlanPhase?.call('historical_identity_checks');
    final preserve = <String>{}, verify = <String>{};
    final answers = db
        .select(
          "SELECT json FROM events WHERE type='answer' ORDER BY occurred_at,event_id",
        )
        .map(
          (row) => LearningEvent.fromJson(
            jsonMap(jsonDecode(row['json'] as String)),
          ),
        )
        .toList();
    final included = stringList(jsonDecode(_meta('included_event_ids') ?? '[]'))
        .toSet();
    final activeAnswers = answers
        .where(
          (event) =>
              event.generationId == generationId ||
              included.contains(event.eventId),
        )
        .toList();
    final learned = activeAnswers
        .map((event) => _resolveSenseId(event.payload['sense_id'].toString()))
        .toSet();
    onPlanPhase?.call('read_answers_and_aliases');
    String migrationSignature(
      String version,
      String source,
      List<String> targets,
    ) => jsonEncode([version, source, targets.toList()..sort()]);
    final appliedMigrations = <String>{};
    for (final row in db.select(
      r'''SELECT json FROM events WHERE type='content_migration'
        AND (generation_id=? OR event_id IN (SELECT value FROM json_each(?)))''',
      [generationId, _meta('included_event_ids') ?? '[]'],
    )) {
      final event = LearningEvent.fromJson(
        jsonMap(jsonDecode(row['json'] as String)),
      );
      for (final migration in jsonMap(event.payload['sense_map']).entries) {
        appliedMigrations.add(
          migrationSignature(
            event.payload['content_version']?.toString() ?? '',
            migration.key,
            stringList(migration.value),
          ),
        );
      }
    }
    final applicableMigrations = <String, List<String>>{};
    final migrationSources = <String, WordEntry>{};
    for (final migration in senseMigrations.entries) {
      final sourceId = migration.key;
      if (migration.value.length == 1 && migration.value.single == sourceId) {
        continue;
      }
      final currentSource = oldSenses.containsKey(sourceId);
      final pendingHistory =
          !currentSource &&
          learned.contains(sourceId) &&
          _resolveSenseId(sourceId) == sourceId;
      if (!currentSource && !pendingHistory) continue;
      if ((sameCurrent || pendingHistory) &&
          appliedMigrations.contains(
            migrationSignature(contentVersion, sourceId, migration.value),
          )) {
        continue;
      }
      WordEntry? sourceWord = currentSource ? _wordsBySense[sourceId] : null;
      if (sourceWord == null) {
        // A late old-device answer can predate the current catalog. Resolve its
        // actual frozen meaning, never infer it from the new migration target.
        for (final answer in activeAnswers.reversed) {
          if (answer.payload['sense_id'] != sourceId) continue;
          for (final key in ['content_version', 'grading_content_version']) {
            final version = answer.payload[key]?.toString();
            if (version == null || version == this.contentVersion) continue;
            sourceWord = _retainedWordForSense(version, sourceId);
            if (sourceWord != null) break;
          }
          if (sourceWord != null) break;
        }
      }
      if (sourceWord == null) {
        throw FormatException('无法核实待迁移的已学习义项 $sourceId，请先补齐对应内容版本');
      }
      applicableMigrations[sourceId] = migration.value;
      migrationSources[sourceId] = sourceWord;
    }
    if (sameCurrent && applicableMigrations.isEmpty) {
      return _contentStoragePlan(contentVersion, entries, sameCurrent: true);
    }
    for (final entry in applicableMigrations.entries) {
      final sourceWord = migrationSources[entry.key]!;
      final oldWord = sourceWord.id;
      if (entry.value.any(
        (id) =>
            entries
                .singleWhere(
                  (word) => word.senses.any((sense) => sense.id == id),
                )
                .id !=
            oldWord,
      )) {
        throw const FormatException('义项迁移不能把不同词的学习记录合并');
      }
      final source = sourceWord.senses.singleWhere(
        (sense) => sense.id == entry.key,
      );
      final target = entry.value.length == 1
          ? newSenses[entry.value.single]
          : null;
      final incoming = applicableMigrations.values
          .where((ids) => target != null && ids.contains(target.id))
          .length;
      if (target != null &&
          incoming == 1 &&
          source.pos == target.pos &&
          source.definitionEn == target.definitionEn &&
          source.definitionZh == target.definitionZh) {
        preserve.add(entry.key);
      } else if (learned.contains(entry.key)) {
        verify.addAll(entry.value);
      }
    }
    final unmapped = oldSenses.keys
        .where(
          (id) =>
              !newSenses.containsKey(id) &&
              learned.contains(id) &&
              !retired.contains(id) &&
              !applicableMigrations.containsKey(id),
        )
        .toList();
    if (unmapped.isNotEmpty) {
      throw FormatException('已学习义项被删除而缺少迁移映射：${unmapped.join('、')}');
    }
    onPlanPhase?.call('migration_checks');
    final targetWords = {
      for (final word in entries)
        for (final sense in word.senses) sense.id: word,
    };
    final sourceIds = <String, Set<String>>{};
    for (final event in answers) {
      final sourceId = event.payload['sense_id'].toString();
      var targetId = _resolveSenseId(sourceId);
      if (preserve.contains(targetId)) {
        targetId = applicableMigrations[targetId]!.single;
      }
      if (newSenses.containsKey(targetId)) {
        for (final key in ['content_version', 'grading_content_version']) {
          final version = event.payload[key]?.toString();
          if (version != null && version != this.contentVersion) {
            (sourceIds[version] ??= {}).add(sourceId);
          }
        }
      }
    }
    final previousImportWords = _contentImportWords;
    _contentImportWords = _prefetchContentReviewWords(sourceIds);
    onPlanPhase?.call('response_source_prefetch');
    try {
      for (final event in answers) {
        final sourceId = event.payload['sense_id'].toString();
        var targetId = _resolveSenseId(sourceId);
        if (preserve.contains(targetId)) {
          targetId = applicableMigrations[targetId]!.single;
        }
        final targetSense = newSenses[targetId];
        // Explicit retirement and split migrations do not reinterpret the old
        // sense as an unrelated current one. Their migration checks stay intact.
        if (targetSense == null) continue;
        final version = event.payload['content_version']?.toString();
        if (_answerNeedsContentReview(
          event.payload,
          targetWords[targetId]!,
          targetSense,
          sourceWord: version == null || version == this.contentVersion
              ? _wordsBySense[_resolveSenseId(sourceId)]
              : null,
        )) {
          affected.add(event.eventId);
        }
      }
    } finally {
      _contentImportWords = previousImportWords;
    }
    onPlanPhase?.call('response_review');
    final storage = _contentStoragePlan(contentVersion, entries);
    onPlanPhase?.call('storage_plan');
    return {
      ...storage,
      'applicable_migrations': applicableMigrations,
      'preserve': preserve.toList(),
      'verify': verify.toList(),
      'affected': affected.toList(),
      'retirements_json': jsonEncode({
        'retired_sense_ids': retiredSenseIds.toList()..sort(),
        'retired_word_ids': retiredWordIds.toList()..sort(),
      }),
    };
  }

  Map<String, Map<String, WordEntry?>> _prefetchContentReviewWords(
    Map<String, Set<String>> requested,
  ) {
    final result = <String, Map<String, WordEntry?>>{};
    for (final entry in requested.entries) {
      final raw = ContentIndex.readWordsForSenses(
        db,
        entry.key,
        entry.value,
        onTiming: _contentReviewProfile?.record,
      );
      final originals = raw.values.whereType<WordEntry>().toSet().toList();
      final decorated = _contentWithMetadata(entry.key, originals);
      final translated = <WordEntry, WordEntry>{
        for (var index = 0; index < originals.length; index++)
          originals[index]: decorated[index],
      };
      result[entry.key] = {
        for (final word in raw.entries)
          word.key: word.value == null ? null : translated[word.value]!,
      };
    }
    return result;
  }

  void _commitContentPlan(
    Map<String, dynamic> plan,
    String version, {
    bool staged = false,
  }) {
    if (plan['existing'] != true) {
      if (staged) {
        db.execute(
          'INSERT INTO content_versions SELECT * FROM content_import_stage.content_versions',
        );
      } else {
        db.execute('INSERT INTO content_versions VALUES(?,?,?)', [
          version,
          plan['content_json'],
          plan['imported_at'],
        ]);
      }
    }
    _setMeta('content_metadata:$version', plan['metadata_json'] as String);
    _setMeta('content_model_schema:$version', '3');
    ContentIndex.invalidate(db, version);
    if (plan['same_current'] == true) return;
    LocalRestoreSnapshot.writeRetirementDeclaration(
      db,
      version,
      plan['retirements_json'] as String,
    );
    _setMeta('content_version', version);
    final migrations = jsonMap(plan['applicable_migrations'])
        .map((source, targets) => MapEntry(source, stringList(targets)));
    if (migrations.isNotEmpty) {
      _append('content_migration', {
        'content_version': version,
        'sense_map': migrations,
        'preserve_sense_ids': plan['preserve'],
        'verify_sense_ids': plan['verify'],
      });
    }
    if ((plan['affected'] as List).isNotEmpty) {
      _append('content_revision', {
        'affected_event_ids': plan['affected'],
        'content_version': version,
      });
    }
  }

  Future<void> loadContent(
    List<WordEntry> entries, {
    String contentVersion = '1',
    Map<String, List<String>> senseMigrations = const {},
    Set<String> retiredSenseIds = const {},
    Set<String> retiredWordIds = const {},
  }) async {
    final plan = _planContentImport(
      entries,
      contentVersion: contentVersion,
      senseMigrations: senseMigrations,
      retiredSenseIds: retiredSenseIds,
      retiredWordIds: retiredWordIds,
    );
    if (plan['same_current'] != true &&
        _words.isNotEmpty &&
        this.contentVersion != contentVersion) {
      createRestorePoint(reason: 'content_update');
    }
    _transaction(() => _commitContentPlan(plan, contentVersion));
    _words = _contentWithMetadata(contentVersion, entries);
    _learningEventCache = null;
    _projection = null;
    _senseAliasCache = null;
    if (plan['same_current'] != true) _reconcileSenseTasks();
  }

  String _contentPreparationToken() => jsonEncode([
    RuntimeRevision.read(db, 'content_plan'),
    // These local preferences are intentionally neutral to learning evidence,
    // but content/manual restore snapshots retain their actual current values.
    // Future restore metadata, ACKs and cloud-point bookkeeping remain neutral.
    for (final row in db.select(
      "SELECT key,json FROM settings WHERE shared=0 AND key IN ('theme','accent') ORDER BY key",
    ))
      [row['key'], row['json']],
  ]);

  int _restorePreparationToken() => RuntimeRevision.read(db, 'restore_plan');

  /// File imports never send the complete model through the UI isolate. A
  /// worker stages an immutable SQLite edition and validation result, followed
  /// by one guarded native transaction and a small summary activation.
  Future<void> loadContentFile(
    String path, {
    required String contentVersion,
    String? expectedBaseVersion,
    Map<String, List<String>> senseMigrations = const {},
    Set<String> retiredSenseIds = const {},
    Set<String> retiredWordIds = const {},
    void Function(String phase, Duration elapsed)? onImportTiming,
  }) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      final phase = onImportTiming == null ? null : (Stopwatch()..start());
      final prepared = await _prepareContentFile({
        'database_path': '$dataDir/shici.sqlite',
        'content_dir': contentDir,
        'source_path': path,
        'version': contentVersion,
        'expected_base_version': expectedBaseVersion,
        'migrations': senseMigrations,
        'retired_senses': retiredSenseIds.toList(),
        'retired_words': retiredWordIds.toList(),
        'now': clock().toUtc().toIso8601String(),
        'timing_requested': onImportTiming != null,
      });
      if (phase != null) {
        onImportTiming!('worker_preparation', phase.elapsed);
        for (final entry in jsonMap(prepared['timing_us']).entries) {
          onImportTiming(
            'worker_${entry.key}',
            Duration(microseconds: entry.value as int),
          );
        }
        phase.reset();
      }
      final staging = File(prepared['stage_path'] as String);
      try {
        final committed = await _withWriteWindow(() async {
          final committed = await _commitContentFile({
            'database_path': '$dataDir/shici.sqlite',
            'content_dir': contentDir,
            'stage_path': staging.path,
            'version': contentVersion,
            'expected_base_version': expectedBaseVersion,
            'migrations': senseMigrations,
            'expected_revision': prepared['expected_revision'],
            'plan': prepared['plan'],
            'point': prepared['point'],
            'now': clock().toUtc().toIso8601String(),
          });
          if (phase != null) {
            onImportTiming!('guarded_native_commit', phase.elapsed);
            phase.reset();
          }
          if (!committed) return false;
          // The worker's transaction is durable even if the window closed;
          // do not rebuild wrappers against a disposed main connection.
          if (_closed) return true;
          await _activateWords(
            ContentIndex.fromSummary(
              db,
              contentVersion,
              prepared['summary'] as List,
            ),
          );
          _projection = null;
          _senseAliasCache = null;
          _taskCompletionCache = null;
          _orderedEventCache = null;
          _learningEventCache = null;
          _sessionEventGeneration = null;
          _sessionEventCache = null;
          _sessionLockCache.clear();
          if (phase != null) {
            onImportTiming!('summary_activation', phase.elapsed);
          }
          return true;
        });
        if (committed) return;
      } finally {
        if (staging.parent.path
            .split(Platform.pathSeparator)
            .last
            .startsWith('shici-content-import-')) {
          await staging.parent.delete(recursive: true);
        }
      }
    }
    throw StateError('学习记录正在变化，请同步完成后重新导入内容');
  }

  static Future<bool> _commitContentFile(Map<String, dynamic> capture) =>
      Isolate.run(() => _commitContentFileWorker(capture));

  static bool _commitContentFileWorker(Map<String, dynamic> capture) {
    tzdata.initializeTimeZones();
    final db = sqlite3.open(capture['database_path'] as String);
    try {
      db.execute('PRAGMA foreign_keys=ON');
      db.execute('ATTACH DATABASE ? AS content_import_stage', [
        capture['stage_path'],
      ]);
      try {
        final live = AppRepository._(
          db,
          '',
          capture['content_dir'] as String,
          () => DateTime.parse(capture['now'] as String),
        );
        return live._transaction(() {
          if (live._contentPreparationToken() != capture['expected_revision']) {
            return false;
          }
          if (capture['expected_base_version'] != null &&
              live.contentVersion != capture['expected_base_version']) {
            throw StateError('导入期间基线内容已改变，请重新选择更新包');
          }
          final version = capture['version'] as String;
          final point = jsonMap(capture['point']);
          if (point.isNotEmpty) {
            db.execute(
              'INSERT INTO restore_points SELECT id,created_at,json,snapshot FROM content_import_stage.prepared_point',
            );
            live._append('restore_point', {'point': point});
          }
          final plan = jsonMap(capture['plan']);
          live._commitContentPlan(plan, version, staged: true);
          for (final table in [
            'content_index_words',
            'content_index_senses',
            'content_index_sources',
          ]) {
            db.execute('DELETE FROM $table WHERE version=?', [version]);
            db.execute(
              'INSERT INTO $table SELECT * FROM content_import_stage.$table',
            );
          }
          if (plan['same_current'] != true) {
            final summary = jsonDecode(
              db.select(
                    'SELECT summary_json FROM content_index_sources WHERE version=?',
                    [version],
                  ).single['summary_json']
                  as String,
            ) as List;
            live._words = ContentIndex.fromSummary(db, version, summary);
            live._reconcileSenseTasks();
          }
          return true;
        });
      } finally {
        db.execute('DETACH DATABASE content_import_stage');
      }
    } finally {
      db.close();
    }
  }

  static Future<Map<String, dynamic>> _prepareContentFile(
    Map<String, dynamic> capture,
  ) => Isolate.run(() => _prepareContentFileWorker(capture));

  static Future<Map<String, dynamic>> _prepareContentFileWorker(
    Map<String, dynamic> capture,
  ) async {
    final timing = capture['timing_requested'] == true
        ? (Stopwatch()..start())
        : null;
    final timingUs = <String, int>{};
    void mark(String phase) {
      if (timing == null) return;
      timingUs[phase] = timing.elapsedMicroseconds;
      timing.reset();
    }

    tzdata.initializeTimeZones();
    final readDb = sqlite3.open(
      capture['database_path'] as String,
      mode: OpenMode.readOnly,
    );
    Directory? directory;
    try {
      readDb.execute('PRAGMA query_only=ON');
      readDb.execute('BEGIN');
      final now = DateTime.parse(capture['now'] as String);
      final frozen = AppRepository._(
        readDb,
        '',
        capture['content_dir'] as String,
        () => now,
      );
      final previous = frozen.contentVersion;
      if (capture['expected_base_version'] != null &&
          previous != capture['expected_base_version']) {
        throw StateError('导入期间基线内容已改变，请重新选择更新包');
      }
      final oldMetadata = frozen._meta('content_metadata:$previous') ?? '{}';
      final indexed = await ContentIndex.read(readDb, previous, oldMetadata);
      if (indexed != null) {
        frozen._words = indexed;
      } else {
        final source = readDb.select(
          'SELECT json FROM content_versions WHERE version=?',
          [previous],
        );
        if (source.isNotEmpty) {
          frozen._words = _decodeContent(source.single['json'], oldMetadata);
        }
      }
      mark('read_index');
      final version = capture['version'] as String;
      final words = ContentPackage.readStagedWords(
        capture['source_path'] as String,
        version,
      );
      mark('read_staged_words');
      final migrations = (capture['migrations'] as Map).map(
        (key, value) => MapEntry(key.toString(), stringList(value)),
      );
      final planTiming = timing == null ? null : (Stopwatch()..start());
      final reviewProfile = timing == null ? null : _ContentReviewProfile();
      frozen._contentReviewProfile = reviewProfile;
      final plan = frozen._planContentImport(
        words,
        contentVersion: version,
        senseMigrations: migrations,
        retiredSenseIds: stringList(capture['retired_senses']).toSet(),
        retiredWordIds: stringList(capture['retired_words']).toSet(),
        onPlanPhase: planTiming == null
            ? null
            : (name) {
                timingUs['plan_$name'] = planTiming.elapsedMicroseconds;
                planTiming.reset();
              },
      );
      frozen._contentReviewProfile = null;
      if (reviewProfile != null) {
        for (final entry in reviewProfile.microseconds.entries) {
          timingUs['review_${entry.key}'] = entry.value;
        }
        for (final entry in reviewProfile.calls.entries) {
          // Existing diagnostic callbacks carry Duration; *_calls_count uses
          // its millisecond integer slot for an explicitly labelled count.
          timingUs['review_${entry.key}_calls_count'] = entry.value * 1000;
        }
      }
      mark('plan_content_import');
      Map<String, dynamic> pointJson = {};
      Map<String, dynamic>? pointSnapshot;
      int? pointEventRowid;
      int? pointEventCount;
      if (plan['same_current'] != true &&
          frozen._words.isNotEmpty &&
          previous != version) {
        // Capture identities/ranges from the event columns. Old session/backup
        // payloads can be hundreds of MB; they are copied as stored JSON below,
        // rather than decoded repeatedly to prepare one content restore point.
        final events = frozen._restoreEventHeaders();
        mark('restore_event_headers');
        pointSnapshot = frozen._restorePreparationSnapshot(events);
        mark('restore_snapshot_metadata');
        pointEventRowid =
            readDb
                    .select('SELECT coalesce(max(rowid),0) AS n FROM events')
                    .single['n']
                as int;
        pointEventCount = events.length;
        pointJson = frozen
            ._prepareRestorePoint('content_update', pointSnapshot, events)
            .toJson();
        mark('restore_manifest');
      }
      directory = await Directory.systemTemp.createTemp(
        'shici-content-import-',
      );
      final stagePath = '${directory.path}/prepared.sqlite';
      final staged = sqlite3.open(stagePath, uri: true);
      try {
        staged.execute(
          'CREATE TABLE content_versions(version TEXT PRIMARY KEY,json TEXT NOT NULL,imported_at TEXT NOT NULL)',
        );
        staged.execute(
          'CREATE TABLE prepared_point(id TEXT,created_at TEXT,json TEXT,snapshot TEXT)',
        );
        final original = readDb.select(
          'SELECT json FROM content_versions WHERE version=?',
          [version],
        );
        staged.execute('INSERT INTO content_versions VALUES(?,?,?)', [
          version,
          original.isEmpty ? plan['content_json'] : original.single['json'],
          plan['imported_at'],
        ]);
        ContentIndex.ensureSchema(staged);
        mark('stage_content_json');
        ContentIndex.store(
          staged,
          version,
          plan['metadata_json'] as String,
          _decorateContent(
            words,
            jsonMap(jsonDecode(plan['metadata_json'] as String)),
          ),
        );
        mark('store_content_index');
        if (pointSnapshot != null) {
          _storePreparedRestoreSnapshot(
            staged,
            capture['database_path'] as String,
            pointEventRowid!,
            pointEventCount!,
            pointJson,
            pointSnapshot,
          );
          mark('store_restore_snapshot');
        }
        final summary = jsonDecode(
          staged.select(
                'SELECT summary_json FROM content_index_sources WHERE version=?',
                [version],
              ).single['summary_json']
              as String,
        ) as List;
        plan.remove('content_json');
        mark('read_summary');
        return {
          'stage_path': stagePath,
          'plan': plan,
          'point': pointJson,
          // Read from this same frozen source transaction. Comparing only a
          // pre-worker local-value token would miss an A→B→A edit when B was
          // the value actually captured by the worker's restore snapshot.
          'expected_revision': frozen._contentPreparationToken(),
          'summary': summary,
          'timing_us': timingUs,
        };
      } finally {
        staged.close();
      }
    } catch (_) {
      if (directory != null && await directory.exists()) {
        await directory.delete(recursive: true);
      }
      rethrow;
    } finally {
      readDb.close();
    }
  }

  /// Only the private staging database is writable; its source attachment is
  /// mode=ro. Event rows are immutable. A captured rowid excludes later appends,
  /// a count check rejects missing rows, and the existing revision guard retries
  /// the whole preparation if settings/tasks/history changed before adoption.
  static void _storePreparedRestoreSnapshot(
    Database staged,
    String sourcePath,
    int eventRowid,
    int eventCount,
    Map<String, dynamic> point,
    Map<String, dynamic> snapshot,
  ) {
    final uri = Uri.file(
      sourcePath,
      windows: Platform.isWindows,
    ).replace(query: 'mode=ro');
    staged.execute('ATTACH DATABASE ? AS restore_source', [uri.toString()]);
    try {
      staged.execute('BEGIN');
      final count = staged.select(
        'SELECT count(*) AS n FROM restore_source.events WHERE rowid<=?',
        [eventRowid],
      ).single['n'];
      if (count != eventCount) {
        throw StateError('准备恢复点期间学习记录发生变化，请重新导入内容');
      }
      _insertLocalRestoreSnapshot(
        staged,
        point,
        snapshot,
        target: 'main.prepared_point',
        source: 'restore_source.events',
        eventRowid: eventRowid,
      );
      staged.execute('COMMIT');
    } catch (_) {
      staged.execute('ROLLBACK');
      rethrow;
    } finally {
      staged.execute('DETACH DATABASE restore_source');
    }
  }

  /// Future checkpoints store only metadata and an exact append-only capture.
  /// Existing inline snapshots remain untouched; portable export expands new
  /// references back into the established self-contained snapshot format.
  static void _insertLocalRestoreSnapshot(
    Database db,
    Map<String, dynamic> point,
    Map<String, dynamic> snapshot, {
    String target = 'restore_points',
    String source = 'events',
    int? eventRowid,
  }) {
    final metadata = {...snapshot}..remove('events');
    metadata[LocalRestoreSnapshot.captureKey] = LocalRestoreSnapshot.capture(
      db,
      source: source,
      maxRowid: eventRowid,
    );
    db.execute('INSERT INTO $target VALUES(?,?,?,?)', [
      point['id'],
      point['created_at'],
      jsonEncode(point),
      jsonEncode(
        LocalRestoreSnapshot.compactRetirements(
          db,
          metadata,
          attachedSource: source == 'restore_source.events',
        ),
      ),
    ]);
  }

  List<WordEntry> _contentWithMetadata(String version, List<WordEntry> words) {
    final overlay = jsonMap(
      jsonDecode(_meta('content_metadata:$version') ?? '{}'),
    );
    return _decorateContent(words, overlay);
  }

  static List<WordEntry> _decodeContent(Object? content, String metadata) =>
      _decorateContent(
        (jsonDecode(ContentVersionStore.text(content)) as List)
            .map((entry) => WordEntry.fromJson(jsonMap(entry)))
            .toList(),
        jsonMap(jsonDecode(metadata)),
      );

  static Future<void> _buildContentIndex(
    String databasePath,
    String version,
    String metadata,
  ) => Isolate.run(() {
    final indexDb = sqlite3.open(databasePath);
    try {
      final rows = indexDb.select(
        'SELECT json FROM content_versions WHERE version=?',
        [version],
      );
      if (rows.isNotEmpty) {
        ContentIndex.store(
          indexDb,
          version,
          metadata,
          _decodeContent(rows.first['json'], metadata),
        );
      }
    } finally {
      indexDb.close();
    }
  });

  static Future<void> _prepareStartupSchema(String databasePath) =>
      Isolate.run(() {
        final indexDb = sqlite3.open(databasePath);
        try {
          indexDb.execute(
            'CREATE INDEX IF NOT EXISTS events_device_sequence '
            'ON events(device_id,device_seq)',
          );
          RuntimeRevision.ensureSchema(indexDb);
          LearningProjectionIndex.ensureSchema(indexDb);
          LegacyFeedbackIndex.ensureSchema(indexDb);
          // Home needs only one day's answer count. Keep this covering query
          // independent of historical payload size; build off the UI isolate.
          indexDb.execute(
            'CREATE INDEX IF NOT EXISTS events_day_type_generation '
            'ON events(learning_day,type,generation_id,event_id)',
          );
          // Completed group snapshots can be large. The exact same predicate
          // as unfinishedSessions keeps them out of each home read entirely.
          indexDb.execute(r'''
            CREATE INDEX IF NOT EXISTS sessions_unfinished_order
            ON sessions(generation_id,updated_at DESC,id DESC)
            WHERE coalesce(json_extract(json,'$.stage'),'teaching')!='result'
          ''');
          SessionIndex.ensureSchema(indexDb);
          ContentIndex.ensureSchema(indexDb);
        } finally {
          indexDb.close();
        }
      });

  static Future<void> _prepareStartupSessionWinners(
    String databasePath,
    String contentDir,
  ) => Isolate.run(() {
    final indexDb = sqlite3.open(databasePath);
    try {
      final prepared = AppRepository._(
        indexDb,
        File(databasePath).parent.path,
        contentDir,
        DateTime.now,
      );
      // This is disposable metadata only. Batch its migration instead of one
      // commit per historical group; original events and sessions stay intact.
      prepared._transaction(prepared._rebuildSessionWinners);
    } finally {
      indexDb.close();
    }
  });

  static List<WordEntry> _decorateContent(
    List<WordEntry> words,
    Map<String, dynamic> overlay,
  ) {
    if (overlay.isEmpty) return words;
    final senses = jsonMap(overlay['senses']),
        questions = jsonMap(overlay['questions']);
    Map<String, dynamic> fields(Object? value, List<String> allowed) {
      final map = jsonMap(value);
      return {
        for (final field in allowed)
          if (map.containsKey(field)) field: map[field],
      };
    }

    return words.map((word) {
      final json = word.toJson();
      if (overlay['bind_module_audio'] == true) {
        ContentPackage.bindLegacyModuleAudio(json);
      }
      json['senses'] = [
        for (final sense in word.senses)
          {
            ...sense.toJson(),
            ...fields(senses[sense.id], [
              'tags',
              'source_sense_id',
              'version',
              'collocations_zh',
            ]),
            'questions': [
              for (final question in sense.questions)
                {
                  ...question.toJson(),
                  ...fields(questions[question.id], ['context']),
                },
            ],
          },
      ];
      return WordEntry.fromJson(json);
    }).toList();
  }

  /// Only fields discarded by previous released model serializers can be added.
  /// Existing meaning, scoring, media and already stored metadata stay immutable;
  /// the original version row and its hashes remain valid for earlier points.
  Map<String, dynamic>? _compatibleContentMetadata(
    String version,
    List<WordEntry> incoming, {
    bool incomingLegacy = false,
    bool incomingCollocationsLegacy = false,
  }) {
    final rows = db.select(
      'SELECT json FROM content_versions WHERE version=?',
      [version],
    );
    if (rows.isEmpty) return {};
    final existing = _contentWithMetadata(
      version,
      (jsonDecode(ContentVersionStore.text(rows.first['json'])) as List)
          .map((json) => WordEntry.fromJson(jsonMap(json)))
          .toList(),
    );
    final a = existing.map((word) => word.toJson()).toList();
    final b = incoming.map((word) => word.toJson()).toList();
    var bindModuleAudio = false;
    for (final word in a) {
      if (ContentPackage.bindLegacyModuleAudio(word)) bindModuleAudio = true;
    }
    for (final word in b) {
      ContentPackage.bindLegacyModuleAudio(word);
    }
    if (_canonical(a) == _canonical(b)) {
      return {if (bindModuleAudio) 'bind_module_audio': true};
    }
    if (a.length != b.length) return null;
    final schema =
        int.tryParse(_meta('content_model_schema:$version') ?? '') ?? 1;
    final existingLegacy = schema < 2;
    final senseAdds = <String, dynamic>{}, questionAdds = <String, dynamic>{};
    void fill(
      Map<String, dynamic> destination,
      Map<String, dynamic> source,
      List<String> fields,
      Map<String, dynamic>? additions,
      bool allowed,
    ) {
      if (!allowed) return;
      for (final field in fields) {
        if (!destination.containsKey(field) && source.containsKey(field)) {
          destination[field] = source[field];
          if (additions != null) additions[field] = source[field];
        }
      }
    }

    for (var i = 0; i < a.length; i++) {
      final left = a[i]['senses'] as List, right = b[i]['senses'] as List;
      if (left.length != right.length) return null;
      for (var j = 0; j < left.length; j++) {
        final x = jsonMap(left[j]), y = jsonMap(right[j]);
        final additions = <String, dynamic>{};
        fill(
          x,
          y,
          ['tags', 'source_sense_id', 'version'],
          additions,
          existingLegacy,
        );
        fill(
          y,
          x,
          ['tags', 'source_sense_id', 'version'],
          null,
          incomingLegacy,
        );
        fill(x, y, ['collocations_zh'], additions, schema < 3);
        fill(
          y,
          x,
          ['collocations_zh'],
          null,
          incomingLegacy || incomingCollocationsLegacy,
        );
        if (additions.isNotEmpty) senseAdds[x['id'].toString()] = additions;
        final qx = x['questions'] as List, qy = y['questions'] as List;
        if (qx.length != qy.length) return null;
        for (var k = 0; k < qx.length; k++) {
          final p = jsonMap(qx[k]), q = jsonMap(qy[k]);
          final qa = <String, dynamic>{};
          fill(p, q, ['context'], qa, existingLegacy);
          fill(q, p, ['context'], null, incomingLegacy);
          if (qa.isNotEmpty) questionAdds[p['id'].toString()] = qa;
          qx[k] = p;
          qy[k] = q;
        }
        left[j] = x;
        right[j] = y;
      }
    }
    if (_canonical(a) != _canonical(b)) return null;
    return {
      'senses': senseAdds,
      'questions': questionAdds,
      if (bindModuleAudio) 'bind_module_audio': true,
    };
  }

  void _storeContentVersion(
    String version,
    List<WordEntry> words, {
    bool incomingLegacy = false,
  }) {
    final rows = db.select('SELECT 1 FROM content_versions WHERE version=?', [
      version,
    ]);
    if (rows.isEmpty) {
      db.execute('INSERT INTO content_versions VALUES(?,?,?)', [
        version,
        jsonEncode(words.map((word) => word.toJson()).toList()),
        clock().toUtc().toIso8601String(),
      ]);
    } else {
      final additions = _compatibleContentMetadata(
        version,
        words,
        incomingLegacy: incomingLegacy,
      );
      if (additions == null) throw StateError('内容版本 $version 的资料不一致，原恢复点已保留');
      final previous = jsonMap(
        jsonDecode(_meta('content_metadata:$version') ?? '{}'),
      );
      for (final key in ['senses', 'questions']) {
        final merged = jsonMap(previous[key]);
        for (final entry in jsonMap(additions[key]).entries) {
          merged[entry.key] = {
            ...jsonMap(merged[entry.key]),
            ...jsonMap(entry.value),
          };
        }
        previous[key] = merged;
      }
      if (additions['bind_module_audio'] == true) {
        previous['bind_module_audio'] = true;
      }
      _setMeta('content_metadata:$version', jsonEncode(previous));
      ContentIndex.invalidate(db, version);
    }
    if (!incomingLegacy) _setMeta('content_model_schema:$version', '3');
  }

  /// Released serializers omitted these display-only fields. Match an exact
  /// historical serialization, keeping every meaning, answer and media path.
  bool _contentHashMatches(String contentJson, String expected) {
    bool matches(String value) =>
        sha256.convert(utf8.encode(value)).toString() == expected;
    if (matches(contentJson)) return true;
    final normalized = (jsonDecode(contentJson) as List)
        .map((raw) => WordEntry.fromJson(jsonMap(raw)).toJson())
        .toList();
    for (final word in normalized) {
      ContentPackage.bindLegacyModuleAudio(word);
    }
    if (matches(jsonEncode(normalized))) return true;
    final words = (jsonDecode(contentJson) as List)
        .map((json) => WordEntry.fromJson(jsonMap(json)).toJson())
        .toList();
    for (final word in words) {
      for (final sense in word['senses'] as List) {
        (sense as Map).remove('collocations_zh');
      }
    }
    if (matches(jsonEncode(words))) return true;
    for (final word in words) {
      for (final sense in word['senses'] as List) {
        (sense as Map).remove('tags');
        sense.remove('source_sense_id');
        sense.remove('version');
      }
    }
    if (matches(jsonEncode(words))) return true;
    for (final word in words) {
      for (final sense in word['senses'] as List) {
        for (final question in sense['questions'] as List) {
          (question as Map).remove('context');
        }
      }
    }
    return matches(jsonEncode(words));
  }

  WordEntry? word(String id) => _wordsById[id];

  /// Exact token lookup: lemma precedence and original form order are stable.
  WordEntry? lexicalLookup(String token) {
    final key = token.trim().toLowerCase().replaceAll('’', "'");
    return _lemmaLookup[key] ?? _formLookup[key];
  }

  String _wordCategory(WordEntry word) => word is IndexedWordEntry
      ? word.category
      : (jsonMap(word.modules['12'])['category'] ?? 'other').toString();
  WordEntry? wordForSense(String senseId) =>
      _wordsBySense[_resolveSenseId(senseId)];
  SenseEntry? sense(String id) => _sensesById[_resolveSenseId(id)];
  String _resolveSenseId(String id) => LearningEngine.resolveSense(
    id,
    _senseAliasCache ??= LearningEngine.senseAliases(
      db
          .select(
            r'''SELECT json FROM events WHERE type='content_migration'
        AND (generation_id=? OR event_id IN (SELECT value FROM json_each(?)))
        ORDER BY occurred_at,event_id''',
            [generationId, _meta('included_event_ids') ?? '[]'],
          )
          .map(
            (row) => LearningEvent.fromJson(
              jsonMap(jsonDecode(row['json'] as String)),
            ),
          )
          .toList(),
      availableSenseIds: _sensesById.keys.toSet(),
    ),
  );
  String _sessionContentVersion(StudySession session) {
    if (session.contentVersion != null) return session.contentVersion!;
    for (final question in session.questions) {
      final match = RegExp(r'^versions/([^/]+)/')
          .firstMatch(question.question.audio);
      if (match != null) return match.group(1)!;
    }
    return contentVersion;
  }

  WordEntry? wordForSessionSense(StudySession session, String senseId) {
    final version = _sessionContentVersion(session);
    if (version == contentVersion) return wordForSense(senseId);
    return _retainedWordForSense(version, senseId) ?? wordForSense(senseId);
  }

  /// Group selection only needs a title, never an old library's full details.
  String? sessionSenseLemma(StudySession session, String senseId) {
    final current = _wordsBySense[senseId];
    if (current != null) return current.lemma;
    for (final question in session.questions) {
      if (question.senseId == senseId) {
        final word = _wordsById[question.wordId];
        if (word != null) return word.lemma;
      }
    }
    return wordForSessionSense(session, senseId)?.lemma;
  }

  void _clearRetainedLookup() {
    _retainedLookupVersion = null;
    _retainedWordsBySense = null;
  }

  // Resuming a group reads several senses from one frozen content version.
  // Keep only that most recently used edition, never an unbounded version cache.
  WordEntry? _retainedWordForSense(String version, String senseId) {
    final imported = _contentImportWords?[version];
    if (imported != null && imported.containsKey(senseId)) {
      final word = imported[senseId];
      _contentReviewProfile?.record(
        word == null ? 'import_source_absent' : 'import_source_cache',
        0,
      );
      return word;
    }
    if (_retainedLookupVersion != version) {
      _retainedLookupVersion = version;
      _retainedWordsBySense = {};
    }
    final cached = _retainedWordsBySense![senseId];
    if (cached != null) {
      _contentReviewProfile?.record('retained_word_cache', 0);
      return cached;
    }
    final raw = ContentIndex.readWordForSense(
      db,
      version,
      senseId,
      onTiming: _contentReviewProfile?.record,
    );
    if (raw == null) return null;
    final word = _contentWithMetadata(version, [raw]).single;
    for (final sense in word.senses) {
      _retainedWordsBySense![sense.id] = word;
    }
    return word;
  }

  /// An unplayed listening position or teaching display may adopt compatible
  /// corrected word media. A quiz input which was already presented keeps its
  /// original audio and English lock. This never changes a saved question.
  WordEntry? listeningWordForSessionSense(
    StudySession session,
    String senseId, {
    bool preservePresentedInput = true,
  }) {
    final original = _versionWordForSense(
      _sessionContentVersion(session),
      senseId,
    );
    final source = original?.senses
        .where((sense) => sense.id == senseId)
        .firstOrNull;
    if (original == null || source == null) return null;
    final response = session.currentQuestion?.senseId == senseId
        ? session.listeningResponse
        : null;
    WordEntry withAudio(String us, String uk, {String? spokenForm}) =>
        WordEntry.fromJson({
          ...original.toJson(),
          'senses': [
            for (final sense in original.senses)
              if (sense.id == senseId)
                {
                  ...sense.toJson(),
                  'pronunciation': {
                    ...sense.pronunciation,
                    'audio_us': us,
                    'audio_uk': uk,
                    if (spokenForm?.trim().isNotEmpty == true)
                      'spoken_form': spokenForm,
                  },
                }
              else
                sense.toJson(),
          ],
        });
    if (preservePresentedInput && response?.playbackStarted == true) {
      final bound = response?.wordAudioPath;
      return bound == null ? original : withAudio(bound, bound);
    }
    final latest = word(original.id);
    final target = latest?.senses
        .where((sense) => sense.id == senseId)
        .firstOrNull;
    String ipa(WordEntry word, SenseEntry sense, String accent) {
      return word.ipaForSense(sense, accent);
    }

    if (latest == null ||
        target == null ||
        latest.lemma != original.lemma ||
        source.pos != target.pos ||
        source.definitionEn != target.definitionEn ||
        (source.definitionZh != target.definitionZh &&
            (preservePresentedInput || source.definitionEn.isEmpty)) ||
        ipa(original, source, 'us') != ipa(latest, target, 'us') ||
        ipa(original, source, 'uk') != ipa(latest, target, 'uk') ||
        (source.sourceSenseId?.isNotEmpty == true &&
            target.sourceSenseId?.isNotEmpty == true &&
            source.sourceSenseId != target.sourceSenseId)) {
      return original;
    }
    return withAudio(
      _senseWordAudio(latest, target, 'us'),
      _senseWordAudio(latest, target, 'uk'),
      spokenForm: target.pronunciation['spoken_form'],
    );
  }

  bool listeningWordInputNeedsReview(StudySession session) {
    final current = session.currentQuestion;
    if (current?.question.kind != QuizKind.listening ||
        session.listeningResponse?.playbackStarted != true) {
      return false;
    }
    final targetWord = wordForSense(current!.senseId);
    final targetSense = sense(current.senseId);
    if (targetWord == null || targetSense == null) return false;
    return _listeningInputChanged(
      {
        'content_version': _sessionContentVersion(session),
        'sense_id': current.senseId,
        'listening_response': session.listeningResponse!.toJson(),
      },
      targetWord,
      targetSense,
    );
  }

  /// Display-only Chinese additions and compatible corrected word media. The
  /// source getter remains authoritative for scoring and saved quiz inputs.
  WordEntry? displayWordForSessionSense(StudySession session, String senseId) {
    if (sense(senseId) == null) return null;
    final original = wordForSessionSense(session, senseId);
    if (original == null) return null;
    // An unavailable frozen edition falls back to today's equivalent identity.
    // Keep the requested ID only in this display projection: the teaching page
    // and its frozen question/context bindings still address that original ID.
    // Teaching may use corrected compatible media even when a prior quiz
    // input is frozen. This is a display projection; no session is rewritten.
    final media = listeningWordForSessionSense(
      session,
      senseId,
      preservePresentedInput: false,
    );
    final mediaSense = media?.senses
        .where((sense) => sense.id == senseId)
        .firstOrNull;
    final resolvedId = _resolveSenseId(senseId);
    final rebindFallback =
        senseId != resolvedId &&
        !original.senses.any((sense) => sense.id == senseId) &&
        original.senses.any((sense) => sense.id == resolvedId);
    final latest = word(original.id);
    if (latest == null || latest.lemma != original.lemma) return original;
    final compatible = <String, SenseEntry>{};
    final displaySenses = original.senses
        .where((source) => sense(source.id) != null)
        .map((source) {
          final target = sense(source.id);
          if (target == null || !_sameDisplayMeaning(source, target)) {
            return source;
          }
          compatible[source.id] = target;
          final translations = {
            for (final entry in source.collocationsZh)
              entry['en'].toString(): entry,
            for (final entry in target.collocationsZh)
              if (source.collocations.contains(entry['en']) &&
                  _hasChinese(entry['zh']))
                entry['en'].toString(): entry,
          };
          final examples = {
            for (final example in target.examples)
              if (_hasChinese(example['zh']))
                example['en'].toString(): example['zh'],
          };
          return SenseEntry.fromJson({
            ...source.toJson(),
            if (_hasChinese(target.definitionZh))
              'definition_zh': target.definitionZh,
            'collocations_zh': [
              for (final phrase in source.collocations)
                if (translations[phrase] != null) translations[phrase],
            ],
            'examples': [
              for (final example in source.examples)
                {
                  ...example,
                  if (examples[example['en']] != null)
                    'zh': examples[example['en']],
                },
            ],
          });
        })
        .toList();
    final modules = {...original.modules};
    if (latest.modules.containsKey('2')) {
      modules['2'] = latest.modules['2'];
    }
    // A translated history can be reused only when its actual source material
    // matches; the English evidence and source references remain the old ones.
    final oldHistory = jsonMap(original.modules['5']);
    final newHistory = jsonMap(latest.modules['5']);
    final oldSourceIdentity = _historySourceIdentity(oldHistory);
    if (compatible.containsKey(rebindFallback ? resolvedId : senseId) &&
        oldSourceIdentity != null &&
        oldSourceIdentity == _historySourceIdentity(newHistory)) {
      modules['5'] = {
        ...oldHistory,
        for (final key in ['summary', 'detail'])
          if (_hasChinese(newHistory[key])) key: newHistory[key],
        if (['summary', 'detail'].any((key) => _hasChinese(newHistory[key])))
          'language': 'zh',
      };
    }
    final reference = jsonMap(original.modules['3']);
    final oldMetadata = jsonMap(reference['reference_metadata']);
    final newMetadata = jsonMap(
      jsonMap(latest.modules['3'])['reference_metadata'],
    );
    for (final entry in compatible.entries) {
      final current = jsonMap(newMetadata[entry.value.id]);
      if (_hasChinese(current['topics_zh'])) {
        oldMetadata[entry.key] = {
          ...jsonMap(oldMetadata[entry.key]),
          'topics_zh': current['topics_zh'],
        };
      }
    }
    if (oldMetadata.isNotEmpty) {
      if (rebindFallback && oldMetadata.containsKey(resolvedId)) {
        oldMetadata[senseId] = oldMetadata[resolvedId];
      }
      modules['3'] = {...reference, 'reference_metadata': oldMetadata};
    }
    return WordEntry.fromJson({
      ...original.toJson(),
      'senses': [
        for (final sense in displaySenses)
          {
            ...sense.toJson(),
            if (sense.id == senseId && media != null && mediaSense != null)
              'pronunciation': {
                ...sense.pronunciation,
                'audio_us': _senseWordAudio(media, mediaSense, 'us'),
                'audio_uk': _senseWordAudio(media, mediaSense, 'uk'),
                if (mediaSense.pronunciation['spoken_form']
                        ?.trim()
                        .isNotEmpty ==
                    true)
                  'spoken_form': mediaSense.pronunciation['spoken_form'],
              },
            if (rebindFallback && sense.id == resolvedId) 'id': senseId,
          },
      ],
      'modules': modules,
    });
  }

  static bool _hasChinese(Object? value) =>
      value != null && RegExp(r'[\u3400-\u9fff]').hasMatch(value.toString());

  // Exported content omits the source prose but retains the same canonical
  // UTF-8 digest. Raw source is authoritative when present; missing identities
  // never make two histories compatible by accident.
  static String? _historySourceIdentity(Map<String, dynamic> history) {
    final raw = history['source_material'];
    if (raw is List && raw.isNotEmpty) {
      return sha256.convert(utf8.encode(_canonical(raw))).toString();
    }
    final digest = history['source_material_sha256'];
    if (digest is! String || !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(digest)) {
      return null;
    }
    return digest.toLowerCase();
  }

  static bool _sameDisplayMeaning(SenseEntry source, SenseEntry target) =>
      source.pos == target.pos &&
      source.definitionEn.isNotEmpty &&
      source.definitionEn == target.definitionEn &&
      (source.sourceSenseId == null ||
          target.sourceSenseId == null ||
          source.sourceSenseId == target.sourceSenseId);

  /// Supplements the original feedback with a matching whole-sentence Chinese
  /// translation. This never replaces the saved question or attempt feedback.
  String feedbackForSessionQuestion(
    StudySession session,
    SessionQuestion item,
  ) {
    final original = item.question;
    final source = wordForSessionSense(
      session,
      item.senseId,
    )?.senses.where((sense) => sense.id == item.senseId).firstOrNull;
    final target = sense(item.senseId);
    if (source == null ||
        target == null ||
        !_sameDisplayMeaning(source, target)) {
      return original.feedback;
    }
    final current = target.questions
        .where((question) => question.id == original.id)
        .firstOrNull;
    final context = current?.context;
    if (current == null ||
        current.kind != original.kind ||
        context == null ||
        context.isEmpty) {
      return original.feedback;
    }
    bool sameContext() {
      if (original.context?.isNotEmpty == true) {
        return original.context == context;
      }
      final feedbackLines = original.feedback.split('\n');
      if (feedbackLines.first == context) return true;
      // An old meaning prompt contains the complete sentence. A recall prompt
      // must reproduce it exactly when its one blank is filled with the original
      // answer. The shared hidden listening instruction is never such evidence.
      if (original.kind == QuizKind.listening ||
          original.prompt != current.prompt ||
          _scoringFingerprint(original) != _scoringFingerprint(current)) {
        return false;
      }
      final lines = original.prompt.split('\n');
      if (original.kind == QuizKind.meaning) return lines.contains(context);
      return lines.any(
        (line) =>
            line.split('____').length == 2 &&
            line.replaceFirst('____', original.answer) == context,
      );
    }

    if (!sameContext()) return original.feedback;
    final lines = current.feedback.split('\n');
    if (lines.length < 2 ||
        lines.first != context ||
        !_hasChinese(lines[1]) ||
        lines[1].startsWith('目标词：') ||
        lines[1].startsWith('这里表达：')) {
      return original.feedback;
    }
    final translation = lines[1];
    final previous = original.feedback.split('\n');
    if (previous.contains(translation)) return original.feedback;
    if (previous.first == context) {
      return [previous.first, translation, ...previous.skip(1)].join('\n');
    }
    return '$context\n$translation\n${original.feedback}';
  }

  static String _scoringFingerprint(QuizQuestion question) => _canonical([
    question.answer,
    question.accepted,
    if (question.kind == QuizKind.listening) question.acceptedByAccent,
    question.alternatives,
    question.kind.name,
    question.meaningAnswer,
    question.caseSensitive,
    question.ignoreTerminalPunctuation,
  ]);

  List<WordEntry> searchWords(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return words;
    int rank(_WordSearchEntry entry) {
      if (entry.lemma == q) return 0;
      if (entry.forms.contains(q)) return 1;
      if (entry.lemma.startsWith(q)) return 2;
      if (entry.lemma.contains(q)) return 3;
      if (entry.word.senses.any((sense) => sense.definitionZh.contains(q))) {
        return 4;
      }
      return 5;
    }

    // Buckets preserve source order within equal relevance without unstable sort.
    final buckets = List.generate(5, (_) => <WordEntry>[]);
    for (final entry in _searchEntries) {
      final relevance = rank(entry);
      if (relevance < buckets.length) buckets[relevance].add(entry.word);
    }
    return buckets.expand((bucket) => bucket).toList();
  }

  /// Read one immutable submitted response through the event primary key.
  /// Feedback must use the saved response, not a later session draft.
  LearningEvent? answerById(String eventId) {
    final rows = db.select(
      "SELECT json FROM events WHERE event_id=? AND type='answer'",
      [eventId],
    );
    if (rows.isEmpty) return null;
    return LearningEvent.fromJson(
      jsonMap(jsonDecode(rows.first['json'] as String)),
    );
  }

  List<LearningEvent> allEvents() => db
      .select('SELECT json FROM events ORDER BY occurred_at,event_id')
      .map((row) => SessionEventStore.read(db, row['json'] as String))
      .toList();
  List<LearningEvent> _orderedEvents() {
    final cached = _orderedEventCache;
    if (cached != null) return cached;
    final sessions = _sessionEventCache;
    if (sessions == null || sessions.isEmpty) {
      return _orderedEventCache = allEvents();
    }
    // Startup has already decoded current-generation session snapshots while
    // rebuilding winners. Events are immutable; reuse those same IDs rather
    // than decoding their large quiz payloads again. SQL still orders all rows.
    final parsedSessions = {for (final event in sessions) event.eventId: event};
    return _orderedEventCache = db
        .select(
          'SELECT event_id,json FROM events ORDER BY occurred_at,event_id',
        )
        .map(
          (row) =>
              parsedSessions[row['event_id']] ??
              SessionEventStore.read(db, row['json'] as String),
        )
        .toList();
  }

  LearningEvent _withDerivedCorrectness(
    LearningEvent event, {
    Map<String, QuizQuestion?>? questionCache,
    Set<String>? includedIds,
  }) {
    final payload = event.payload;
    if (event.type != 'answer' ||
        payload.containsKey('correctness') ||
        payload['outcome'] != AnswerOutcome.hinted.name ||
        payload['raw_answer'] is! String) {
      return event;
    }
    if (event.generationId != generationId &&
        !(includedIds ??
                stringList(jsonDecode(_meta('included_event_ids') ?? '[]'))
                    .toSet())
            .contains(event.eventId)) {
      return event;
    }
    final version = payload['content_version']?.toString();
    final senseId = payload['sense_id']?.toString();
    final questionId = payload['question_id']?.toString();
    if (version == null || senseId == null || questionId == null) return event;
    final key = '$version|$senseId|$questionId';
    QuizQuestion? source;
    if (questionCache?.containsKey(key) == true) {
      source = questionCache![key];
    } else {
      // Do not scan a retained edition's JSON on the foreground path. A legacy
      // unindexed hinted answer stays unknown until its source is available by
      // a real point index; no current-edition key is substituted for it.
      WordEntry? original;
      if (version == contentVersion) {
        original = _wordsBySense[senseId];
      } else {
        final indexed = db.select(
          '''
          SELECT w.json FROM content_index_senses s
          JOIN content_index_words w ON w.version=s.version AND w.word_id=s.word_id
          JOIN content_index_sources i ON i.version=s.version
          JOIN content_versions c ON c.version=s.version
          WHERE s.version=? AND s.sense_id=? AND i.source_imported_at=c.imported_at
        ''',
          [version, senseId],
        );
        if (indexed.isNotEmpty) {
          final raw = WordEntry.fromJson(
            jsonMap(jsonDecode(indexed.single['json'] as String)),
          );
          original = _contentWithMetadata(version, [raw]).single;
        }
      }
      source = original?.senses
          .where((s) => s.id == senseId)
          .firstOrNull
          ?.questions
          .where((q) => q.id == questionId)
          .firstOrNull;
      if (questionCache != null) {
        if (questionCache.length >= 128) {
          questionCache.remove(questionCache.keys.first);
        }
        questionCache[key] = source;
      }
    }
    if (source == null || payload['kind'] != source.kind.name) return event;
    final accent = jsonMap(
      payload['listening_response'],
    )['word_audio_accent']?.toString();
    if (source.kind == QuizKind.listening &&
        (source.meaningAnswer != null &&
                payload['listening_skipped'] != true &&
                payload['meaning_answer'] is! String ||
            source.acceptedByAccent.isNotEmpty &&
                accent != 'us' &&
                accent != 'uk')) {
      return event;
    }
    final correctness = LearningEngine.correctness(
      source,
      payload['listening_skipped'] == true
          ? ''
          : payload['raw_answer'] as String,
      meaningAnswer: payload['meaning_answer']?.toString(),
      wordAudioAccent: accent,
    );
    return LearningEvent(
      eventId: event.eventId,
      deviceId: event.deviceId,
      deviceSeq: event.deviceSeq,
      generationId: event.generationId,
      type: event.type,
      utc: event.utc,
      learningDay: event.learningDay,
      payload: {...payload, 'correctness': correctness.name},
    );
  }

  /// Prepare the same progress/completion projections off the UI isolate.
  /// Concurrent callers share one preparation. False means a real state change
  /// or close prevented adoption; callers must retry asynchronously, not fall
  /// back to calculating the cold view synchronously.
  Future<bool> prepareLearningView({
    void Function(String phase, Duration elapsed)? onPreparationTiming,
  }) {
    final running = _learningViewFlight;
    if (running != null) return running;
    late final Future<bool> flight;
    flight = _prepareLearningViewOnce(onPreparationTiming: onPreparationTiming)
        .whenComplete(() {
          if (identical(_learningViewFlight, flight)) {
            _learningViewFlight = null;
          }
        });
    _learningViewFlight = flight;
    return flight;
  }

  bool get learningViewIsCurrent =>
      !_closed &&
      !isWriting &&
      !_deferredLearningPlan &&
      _projection != null &&
      _taskCompletionCache != null &&
      _taskCompletionGeneration == generationId &&
      _preparedLearningViewStamp == _learningViewStamp();

  String _learningViewStamp() {
    final scope = _readScope;
    final scoped = scope?.stamp;
    if (scoped != null) return scoped;
    final revision = RuntimeRevision.read(db, 'content_plan');
    // A native import/restore uses another WAL connection. Its commit must
    // invalidate even if it restores an earlier/same revision number.
    final dataVersion =
        db.select('PRAGMA data_version').single['data_version'] as int;
    final cached = _cachedLearningViewStamp;
    if (cached != null &&
        _learningStampRevision == revision &&
        _learningStampDataVersion == dataVersion) {
      if (scope != null) scope.stamp = cached;
      return cached;
    }
    final stamp = jsonEncode([
      revision,
      generationId,
      _meta('included_event_ids') ?? '[]',
      contentVersion,
      deviceId,
    ]);
    _learningStampRevision = revision;
    _learningStampDataVersion = dataVersion;
    if (scope != null) scope.stamp = stamp;
    return _cachedLearningViewStamp = stamp;
  }

  Future<bool> _prepareLearningViewOnce({
    void Function(String phase, Duration elapsed)? onPreparationTiming,
  }) async {
    if (_closed) return false;
    while (isWriting) {
      await writesReady;
      if (_closed) return false;
    }
    final stamp = _learningViewStamp();
    if (_preparedLearningViewStamp == stamp &&
        _projection != null &&
        _taskCompletionCache != null &&
        _taskCompletionGeneration == generationId) {
      return _finishPreparedLearningPlan();
    }
    _PreparedLearningView? prepared;
    try {
      prepared = await _prepareLearningViewWorker(
        '$dataDir/shici.sqlite',
        contentDir,
        stamp,
        clock().toUtc(),
        collectTiming: onPreparationTiming != null,
      );
    } catch (_) {
      if (_closed) return false;
      rethrow;
    }
    if (prepared == null) return false;
    final staged = prepared.stagedProjection;
    void discardStage() {
      if (staged != null) LearningProjectionIndex.discard(dataDir, staged);
    }

    if (_closed || isWriting) {
      discardStage();
      return false;
    }
    for (final timing in prepared.timings.entries) {
      onPreparationTiming?.call(
        timing.key,
        Duration(microseconds: timing.value),
      );
    }
    // No await between validation and adoption: a local edit, remote page,
    // generation/content switch or restore cannot be overwritten by a stale
    // snapshot. Pure transport cursor/ack changes do not alter this stamp.
    if (stamp != prepared.stamp || _learningViewStamp() != stamp) {
      discardStage();
      return false;
    }
    if (staged != null) {
      // Only the owner publishes a pointer. Heavy encoding and file I/O have
      // already completed off-isolate without locking learning records.
      List<String> retired = const [];
      try {
        db.execute('BEGIN IMMEDIATE');
        try {
          if (_learningViewStamp() != stamp ||
              LearningProjectionIndex.catalog(db) !=
                  prepared.projectionCatalog) {
            db.execute('ROLLBACK');
            discardStage();
            return false;
          }
          retired = LearningProjectionIndex.publish(
            db,
            dataDir,
            staged,
            stamp,
            prepared.projectionCatalog!,
            prepared.progress.length,
            prepared.completions.length,
            prepared.mediaInputs.length,
          );
          db.execute('COMMIT');
        } catch (_) {
          if (!db.autocommit) db.execute('ROLLBACK');
          rethrow;
        }
        LearningProjectionIndex.retire(dataDir, retired);
      } on SqliteException {
        discardStage();
        LearningProjectionIndex.retire(dataDir, [staged]);
      } on FileSystemException {
        discardStage();
        LearningProjectionIndex.retire(dataDir, [staged]);
      }
    }
    // One transferred object graph preserves the source/list identity used by
    // incremental evidence routing; it contains no database or lazy catalog.
    assert(identical(prepared.evidence.source, prepared.events));
    _learningEventCache = prepared.events;
    _learningEvidenceLookup = prepared.evidence;
    _projection = prepared.progress;
    _taskOutcomeCache = prepared.outcomes;
    _taskCompletionCache = prepared.completions;
    _taskCompletionGeneration = prepared.completionGeneration;
    _senseAliasCache = prepared.aliases;
    _projectionEventUpperUtc = prepared.upperUtc;
    _projectionRemoteUpperEvent = prepared.upperRemoteEvent;
    _projectionLocalUpperSeq = prepared.upperLocalSeq;
    _preparedLearningViewStamp = stamp;
    _projectionMedia = prepared.mediaInputs;
    _newProjectionMedia.clear();
    _conflictingProjectionMedia = false;
    final repair = prepared.settlementRepair;
    if (repair.writes.isNotEmpty) {
      final accepted = _transaction(() {
        // Another SQLite connection can commit between read adoption and this
        // write lock. Never apply a plan to a different generation/content.
        if (_learningViewStamp() != stamp) return false;
        // Only missing proofs are appended. Old sessions and the active group
        // winner remain untouched; answers are always the original records.
        for (final write in repair.writes) {
          final payload = jsonMap(write['payload']);
          if (write['type'] == 'task_updated') {
            _upsertTask(TaskEntry.fromJson(jsonMap(payload['task'])));
          }
          _append(write['type'] as String, payload);
        }
        _setMeta(repair.key, '${repair.sourceRowid}');
        return true;
      });
      if (!accepted) return false;
      return _prepareLearningViewOnce(onPreparationTiming: onPreparationTiming);
    }
    if (_meta(repair.key) != '${repair.sourceRowid}') {
      final accepted = _transaction(() {
        if (_learningViewStamp() != stamp) return false;
        _setMeta(repair.key, '${repair.sourceRowid}');
        return true;
      }, preservePreparedView: true);
      if (!accepted) return false;
    }
    return _finishPreparedLearningPlan();
  }

  bool _finishPreparedLearningPlan() {
    if (_deferredLearningPlan) {
      _deferredLearningPlan = false;
      try {
        // This point already has current progress/completions. Replenishing
        // blind-confirmation slots must not synchronously build them during
        // answer submission. A restart independently prepares its initial plan.
        ensureTodayPlan();
      } catch (_) {
        _deferredLearningPlan = true;
        rethrow;
      }
    }
    return learningViewIsCurrent;
  }

  void _advanceIndexedProjection(
    String stamp, {
    Map<String, SenseProgress> progress = const {},
    Map<String, List<Map<String, dynamic>>> proofs = const {},
    Iterable<String> removedProofs = const [],
  }) {
    final from = _preparedLearningViewStamp;
    _preparedLearningViewStamp = stamp;
    final media = _projectionMedia;
    if (from == null ||
        from == stamp ||
        !_writeStartedWithCurrentProjection ||
        db.autocommit ||
        media == null ||
        _conflictingProjectionMedia ||
        _projectionEventUpperUtc?.isAfter(clock().toUtc()) == true) {
      return;
    }
    try {
      LearningProjectionIndex.patch(
        db,
        from: from,
        to: stamp,
        progress: progress,
        proofs: proofs,
        removedProofs: removedProofs,
        media: _newProjectionMedia,
        progressCount: _projection!.length,
        proofCount: _taskCompletionCache!.length,
        mediaCount: media.length,
      );
      _newProjectionMedia.clear();
    } on SqliteException {
      // An isolated cache statement failure leaves its older stamp in place.
      // A failure that aborts the outer transaction also fails its COMMIT.
    }
  }

  static Future<_PreparedLearningView?> _prepareLearningViewWorker(
    String path,
    String contentDir,
    String stamp,
    DateTime asOf, {
    bool collectTiming = false,
    bool useIndex = true,
    bool writeIndex = true,
  }) => Isolate.run(() {
    final watch = collectTiming ? (Stopwatch()..start()) : null;
    final timings = <String, int>{};
    void mark(String phase) {
      if (watch == null) return;
      timings[phase] = watch.elapsedMicroseconds;
      watch.reset();
    }

    final readDb = sqlite3.open(path, mode: OpenMode.readOnly);

    try {
      readDb.execute('PRAGMA busy_timeout=3000');
      readDb.execute('PRAGMA query_only=ON');
      readDb.execute('PRAGMA temp_store=MEMORY');
      readDb.execute('BEGIN');
      final frozen = AppRepository._(
        readDb,
        File(path).parent.path,
        contentDir,
        () => asOf,
      );
      final profile = collectTiming ? _ContentReviewProfile() : null;
      frozen._contentReviewProfile = profile;
      final result = frozen._withReadScope(() {
        if (frozen._learningViewStamp() != stamp) return null;
        final version = frozen._meta('content_version');
        if (version != null) {
          final metadata = frozen._meta('content_metadata:$version') ?? '{}';
          var words = ContentIndex.readInWorker(readDb, version, metadata);
          if (words == null) {
            // The compatible in-memory import API can leave its current catalog
            // unindexed until reopen. Decode that authoritative edition only in
            // this read-only worker, never as a foreground fallback.
            final source = readDb.select(
              'SELECT json FROM content_versions WHERE version=?',
              [version],
            );
            if (source.isEmpty) throw StateError('学习内容尚未准备完成');
            words = _decodeContent(source.single['json'], metadata);
          }
          frozen._words = words;
        }
        mark('read_words');
        final evidence = frozen._learningEvidence();
        final clockSafe = evidence.upperUtc?.isAfter(asOf) != true;
        ProjectionRows? cached;
        if (clockSafe && useIndex) {
          try {
            cached = LearningProjectionIndex.read(
              readDb,
              frozen.dataDir,
              stamp,
              evidence.byId,
              frozen._audioDigest,
            );
          } catch (_) {
            // Old schema, damaged rows, invalid references or unavailable
            // media can only invalidate this optional optimization.
          }
        }
        frozen._projectionMedia = cached?.media ?? {};
        if (cached != null) {
          frozen._projection = cached.progress;
          frozen._taskOutcomeCache = cached.outcomes;
          frozen._taskCompletionCache = cached.proofs;
          frozen._taskCompletionGeneration = frozen.generationId;
          frozen._senseAliasCache = cached.aliases;
          frozen._projectionEventUpperUtc = evidence.upperUtc;
          frozen._projectionLocalUpperSeq = evidence.localUpperSeq;
          for (final event in evidence.active) {
            if (event.deviceId != evidence.localDevice &&
                (frozen._projectionRemoteUpperEvent == null ||
                    LearningEngine.compareEvents(
                          event,
                          frozen._projectionRemoteUpperEvent!,
                        ) >
                        0)) {
              frozen._projectionRemoteUpperEvent = event;
            }
          }
          mark('projection_index_hit');
        }
        final progress = frozen.progressMap;
        mark('progress');
        final completions = frozen._taskCompletions();
        mark('completions');
        mark('evidence');
        final repair = frozen._planMissingSettlements();
        mark('settlements');
        if (profile != null) {
          for (final entry in profile.microseconds.entries) {
            timings['review_${entry.key}'] = entry.value;
          }
          for (final entry in profile.calls.entries) {
            timings['review_${entry.key}_calls_count'] = entry.value * 1000;
          }
        }
        String? staged, catalogKey;
        if (cached == null &&
            clockSafe &&
            writeIndex &&
            !frozen._conflictingProjectionMedia) {
          catalogKey = LearningProjectionIndex.catalog(readDb);
          try {
            staged = LearningProjectionIndex.stage(
              frozen.dataDir,
              ProjectionRows(
                progress,
                frozen._taskOutcomeCache,
                completions,
                frozen._senseAliasCache,
                frozen._projectionMedia!,
              ),
            );
            mark('projection_index_store');
          } on FileSystemException {
            // Disk full or inaccessible cache folder: the frozen result remains usable.
          }
        }
        return _PreparedLearningView(
          stamp: stamp,
          events: frozen._learningEventCache!,
          evidence: evidence,
          progress: progress,
          outcomes: frozen._taskOutcomeCache,
          completions: completions,
          completionGeneration: frozen._taskCompletionGeneration,
          aliases: frozen._senseAliasCache,
          upperUtc: frozen._projectionEventUpperUtc,
          upperRemoteEvent: frozen._projectionRemoteUpperEvent,
          upperLocalSeq: frozen._projectionLocalUpperSeq,
          settlementRepair: repair,
          mediaInputs: frozen._projectionMedia!,
          stagedProjection: staged,
          projectionCatalog: catalogKey,
          timings: timings,
        );
      });
      readDb.execute('ROLLBACK');
      return result;
    } finally {
      // Read transaction and all lazy entries die with this worker connection.
      readDb.close();
    }
  });

  /// Runs the exact preparation worker without adopting its projections or
  /// applying its settlement plan. Diagnostics contain timings, counts and a
  /// one-way result digest, never raw learning records or identifiers.
  static Future<Map<String, Object>> profileLearningViewReadOnly({
    required String databasePath,
    required String contentDir,
    DateTime? asOf,
    bool reusePersistedProjection = false,
  }) async {
    final clock = (asOf ?? DateTime.now()).toUtc();
    final readDb = sqlite3.open(databasePath, mode: OpenMode.readOnly);
    late final String stamp;
    try {
      readDb.execute('PRAGMA query_only=ON');
      readDb.execute('PRAGMA temp_store=MEMORY');
      final frozen = AppRepository._(
        readDb,
        File(databasePath).parent.path,
        contentDir,
        () => clock,
      );
      stamp = frozen._learningViewStamp();
    } finally {
      readDb.close();
    }
    final watch = Stopwatch()..start();
    final prepared = await _prepareLearningViewWorker(
      databasePath,
      contentDir,
      stamp,
      clock,
      collectTiming: true,
      useIndex: reusePersistedProjection,
      writeIndex: false,
    );
    final elapsed = watch.elapsedMilliseconds;
    String digest(Object value) =>
        sha256.convert(utf8.encode(_canonical(value))).toString();
    return {
      'read_only': true,
      'snapshot_current': prepared != null,
      'elapsed_ms': elapsed,
      if (prepared != null) ...{
        'event_count': prepared.events.length,
        'progress_count': prepared.progress.length,
        'planned_settlement_writes': prepared.settlementRepair.writes.length,
        // Only irreversible summaries leave this diagnostic. Hashing happens
        // after the measured worker and never on the application startup path.
        'result_sha256': digest({
          'outcomes': prepared.outcomes.map(
            (id, value) => MapEntry(id, value.name),
          ),
          'completions': prepared.completions,
          'aliases': prepared.aliases,
          'settlement_writes': prepared.settlementRepair.writes,
          'progress': prepared.progress.map(
            (id, p) => MapEntry(id, {
              'sense_id': p.senseId,
              'word_id': p.wordId,
              'answers': p.answers.map((event) => event.toJson()).toList(),
              'independent': p.independent.map(
                (kind, events) =>
                    MapEntry(kind.name, events.map((e) => e.eventId).toList()),
              ),
              'failures': p.failures.map(
                (kind, events) =>
                    MapEntry(kind.name, events.map((e) => e.eventId).toList()),
              ),
              'unresolved': p.unresolvedFailureIds.toList()..sort(),
              'disputed': p.disputedIds.toList()..sort(),
              'outcomes': p.effectiveOutcomes.map(
                (id, value) => MapEntry(id, value.name),
              ),
              'first': p.firstCompletedAt?.toIso8601String(),
              'recorded_initial': p.recordedInitialCompletionAt
                  ?.toIso8601String(),
              'recorded_initial_day': p.recordedInitialCompletionLearningDay,
              'comprehensive': p.lastComprehensiveAt?.toIso8601String(),
              'due': p.dueAt?.toIso8601String(),
              'review_level': p.reviewLevel,
              'reviews': p.validReviews.map((event) => event.toJson()).toList(),
              'review_recovery': p.effectiveReviewRecovery,
              'review_days': p.effectiveReviewLearningDays,
              'review_times': p.effectiveReviewTimes.map(
                (id, value) => MapEntry(id, value.toIso8601String()),
              ),
              'first_day': p.firstCompletedLearningDay,
              'comprehensive_day': p.lastComprehensiveLearningDay,
              'due_day': p.dueLearningDay,
            }),
          ),
        }),
        'timings_us': {
          for (final entry in prepared.timings.entries)
            if (!entry.key.endsWith('_calls_count')) entry.key: entry.value,
        },
        'lookup_calls': {
          for (final entry in prepared.timings.entries)
            if (entry.key.endsWith('_calls_count'))
              entry.key.substring(0, entry.key.length - '_calls_count'.length):
                  entry.value ~/ 1000,
        },
      },
    };
  }

  List<LearningEvent> _learningEvents() {
    if (_learningEventCache != null) return _learningEventCache!;
    final questions = <String, QuizQuestion?>{};
    final included = stringList(jsonDecode(_meta('included_event_ids') ?? '[]'))
        .toSet();
    final generation = generationId;
    return _learningEventCache = LearningEventIndex.read(db)
        .map(
          (event) =>
              event.generationId == generation ||
                  included.contains(event.eventId)
              ? _withDerivedCorrectness(
                  event,
                  questionCache: questions,
                  includedIds: included,
                )
              : event,
        )
        .toList();
  }

  List<LearningEvent> archivedEvents() {
    final included = stringList(jsonDecode(_meta('included_event_ids') ?? '[]'))
        .toSet();
    final currentGeneration = generationId;
    return _orderedEvents()
        .where(
          (e) =>
              e.generationId != currentGeneration &&
              !included.contains(e.eventId),
        )
        .toList();
  }

  /// Displaying an archive total must not decode every immutable event payload.
  /// Keep the same generation/history scope as [archivedEvents].
  int archivedEventCount() =>
      db
              .select(
                '''SELECT COUNT(*) AS n FROM events WHERE generation_id!=?
              AND event_id NOT IN (SELECT value FROM json_each(?))''',
                [generationId, _meta('included_event_ids') ?? '[]'],
              )
              .single['n']
          as int;

  /// Package labels alone cannot prove that a later answer checked the meaning
  /// introduced by a migration. Certify only its retained, matching input; this
  /// supplements verification eligibility without changing any answer outcome.
  Set<String> _compatibleVerificationEvidenceIds(
    Iterable<LearningEvent> active,
    Map<String, AnswerOutcome> outcomes,
  ) {
    final verificationIds = <String>{
      for (final event in active)
        if (event.type == 'content_migration')
          ...stringList(event.payload['verify_sense_ids']),
    };
    // Ordinary answer/settlement projections need no historical source lookup.
    if (verificationIds.isEmpty) return const {};
    final targets = verificationIds.map(_resolveSenseId).toSet();
    final sources = <String, WordEntry?>{};
    final compatible = <String>{};
    for (final event in active) {
      if (event.type != 'answer' ||
          outcomes[event.eventId] != AnswerOutcome.independent) {
        continue;
      }
      final payload = event.payload;
      final sourceId = payload['sense_id'];
      final version = payload['content_version'];
      final questionId = payload['question_id'];
      if (sourceId is! String || version is! String || questionId is! String) {
        continue;
      }
      final targetId = _resolveSenseId(sourceId);
      if (!targets.contains(targetId)) continue;
      final targetWord = wordForSense(targetId), targetSense = sense(targetId);
      if (targetWord == null || targetSense == null) continue;
      final sourceKey = jsonEncode([version, sourceId]);
      final sourceWord = sources.containsKey(sourceKey)
          ? sources[sourceKey]
          : (sources[sourceKey] = _versionWordForSense(version, sourceId));
      final sourceSense = sourceWord?.senses
          .where((sense) => sense.id == sourceId)
          .firstOrNull;
      if (sourceWord == null ||
          sourceWord.id != targetWord.id ||
          payload['word_id'] != sourceWord.id ||
          sourceSense == null ||
          sourceSense.pos != targetSense.pos ||
          sourceSense.definitionEn != targetSense.definitionEn ||
          sourceSense.definitionZh != targetSense.definitionZh) {
        continue;
      }
      final sourceQuestion = sourceSense.questions
          .where((question) => question.id == questionId)
          .firstOrNull;
      if (sourceQuestion == null ||
          payload['kind'] != sourceQuestion.kind.name ||
          _answerNeedsContentReview(
            payload,
            targetWord,
            targetSense,
            sourceWord: sourceWord,
            sourceQuestion: sourceQuestion,
          )) {
        continue;
      }
      compatible.add(event.eventId);
    }
    return compatible;
  }

  Map<String, SenseProgress> get progressMap {
    if (_projection != null) return _projection!;
    final profile = _contentReviewProfile;
    final watch = profile == null ? null : (Stopwatch()..start());
    void mark(String phase) {
      if (watch == null) return;
      profile!.record('progress_$phase', watch.elapsedMicroseconds);
      watch.reset();
    }

    final events = _learningEvents();
    mark('events');
    final included = stringList(jsonDecode(_meta('included_event_ids') ?? '[]'))
        .toSet();
    _projectionEventUpperUtc = null;
    _projectionRemoteUpperEvent = null;
    _projectionLocalUpperSeq = 0;
    final localDeviceId = deviceId;
    final currentGeneration = generationId;
    for (final event in events) {
      if (event.generationId != currentGeneration &&
          !included.contains(event.eventId)) {
        continue;
      }
      if (_projectionEventUpperUtc == null ||
          event.utc.isAfter(_projectionEventUpperUtc!)) {
        _projectionEventUpperUtc = event.utc;
      }
      if (event.deviceId == localDeviceId) {
        _projectionLocalUpperSeq = max(
          _projectionLocalUpperSeq,
          event.deviceSeq,
        );
      } else if (_projectionRemoteUpperEvent == null ||
          LearningEngine.compareEvents(event, _projectionRemoteUpperEvent!) >
              0) {
        _projectionRemoteUpperEvent = event;
      }
    }
    final asOf = clock().toUtc();
    final active = events
        .where(
          (event) =>
              event.generationId == currentGeneration ||
              included.contains(event.eventId),
        )
        .toList();
    mark('active_prefix');
    // Progress, task completion and statistics read one evidence definition for
    // this same event prefix. The projection's existing invalidation owns it.
    _taskOutcomeCache = _effectiveAnswerOutcomes(active, asOf: asOf);
    mark('outcomes');
    final compatible = _compatibleVerificationEvidenceIds(
      active,
      _taskOutcomeCache,
    );
    mark('verification');
    final projected = LearningEngine.project(
      _words,
      events,
      currentGeneration,
      includedIds: included,
      includeUntouched: false,
      asOf: asOf,
      answerOutcomes: _taskOutcomeCache,
      compatibleVerificationEvidenceIds: compatible,
    );
    mark('projection');
    return _projection = projected;
  }

  Map<String, AnswerOutcome> _effectiveAnswerOutcomes(
    List<LearningEvent> events, {
    bool reassessExposure = true,
    DateTime? asOf,
  }) {
    final crossEditionApplicability = <String, bool>{};
    final answers = {
      for (final event in events)
        if (event.type == 'answer') event.eventId: event,
    };
    final reviewed = <String, LearningEvent>{};
    for (final revision in events) {
      if (revision.type != 'content_revision' ||
          revision.payload['content_version'] is! String) {
        continue;
      }
      for (final id in stringList(revision.payload['affected_event_ids'])) {
        final answer = answers[id];
        if (answer != null &&
            answer.payload['content_version'] is String &&
            answer.payload['content_version'] !=
                revision.payload['content_version']) {
          reviewed[id] = answer;
        }
      }
    }
    return _withContentReviewSources(
      reviewed.values,
      () => LearningEngine.effectiveOutcomes(
        events,
        reassessExposure: reassessExposure,
        asOf: asOf,
        availableSenseIds: _availableSenseIds,
        contentRevisionApplies: (revision, answer) => _contentRevisionApplies(
          revision,
          answer,
          crossEditionApplicability: crossEditionApplicability,
        ),
      ),
    );
  }

  T _withContentReviewSources<T>(
    Iterable<LearningEvent> answers,
    T Function() operation,
  ) {
    final requested = <String, Set<String>>{};
    for (final answer in answers) {
      final sourceId = answer.payload['sense_id'];
      if (sourceId is! String ||
          !_sensesById.containsKey(_resolveSenseId(sourceId))) {
        continue;
      }
      for (final key in ['content_version', 'grading_content_version']) {
        final version = answer.payload[key];
        if (version is String &&
            version != contentVersion &&
            _contentImportWords?[version]?.containsKey(sourceId) != true) {
          (requested[version] ??= {}).add(sourceId);
        }
      }
    }
    final loaded = requested.isEmpty
        ? const <String, Map<String, WordEntry?>>{}
        : _prefetchContentReviewWords(requested);
    final previous = _contentImportWords;
    final previousAudio = _contentReviewAudioDigests;
    _contentReviewAudioDigests ??= {};
    _contentImportWords = {
      ...?previous,
      for (final entry in loaded.entries)
        entry.key: {...?previous?[entry.key], ...entry.value},
    };
    try {
      // Keep explicit nulls for this operation too: an absent historical word
      // must not cause another full edition scan for every affected answer.
      return operation();
    } finally {
      _contentImportWords = previous;
      _contentReviewAudioDigests = previousAudio;
    }
  }

  bool _contentRevisionApplies(
    LearningEvent revision,
    LearningEvent answer, {
    Map<String, bool>? crossEditionApplicability,
  }) {
    final revisionVersion = revision.payload['content_version'];
    if (revisionVersion is! String) return true;
    final payload = answer.payload;
    final sourceId = payload['sense_id'], version = payload['content_version'];
    if (sourceId is! String || version is! String) return true;
    // An amendment within the answer's own edition is an explicit retraction,
    // even if today's package bytes have not changed. Compatibility recovery
    // applies to another edition's input assessment, not to that retraction.
    if (revisionVersion == version) return true;

    bool compareCurrentContent() {
      final targetId = _resolveSenseId(sourceId);
      final targetWord = wordForSense(targetId), targetSense = sense(targetId);
      if (targetWord == null || targetSense == null) return true;
      final sourceWord = _versionWordForSense(version, sourceId);
      final sourceQuestion = sourceWord?.senses
          .where((sense) => sense.id == sourceId)
          .firstOrNull
          ?.questions
          .where((question) => question.id == payload['question_id'])
          .firstOrNull;
      // Preserve an explicit historical amendment when its source is unavailable;
      // absence alone cannot establish compatibility with another edition.
      if (sourceQuestion == null) return true;
      return _answerNeedsContentReview(
        payload,
        targetWord,
        targetSense,
        sourceWord: sourceWord,
        sourceQuestion: sourceQuestion,
      );
    }

    // Each cross-edition amendment compares this answer to the same catalog.
    return crossEditionApplicability?.putIfAbsent(
          answer.eventId,
          compareCurrentContent,
        ) ??
        compareCurrentContent();
  }

  _LearningEvidenceLookup _learningEvidence() {
    final source = _learningEvents();
    final generation = generationId;
    final included = _meta('included_event_ids') ?? '[]';
    final localDevice = deviceId;
    var lookup = _learningEvidenceLookup;
    if (lookup == null ||
        !identical(lookup.source, source) ||
        lookup.generation != generation ||
        lookup.includedJson != included ||
        lookup.localDevice != localDevice ||
        lookup.consumed > source.length ||
        lookup.consumed > 0 &&
            !identical(source[lookup.consumed - 1], lookup.lastSource)) {
      lookup = _learningEvidenceLookup = _LearningEvidenceLookup(
        source,
        generation,
        included,
        localDevice,
      );
    }
    lookup.consumeTail();
    return lookup;
  }

  List<LearningEvent> _activeLearningEvents() =>
      List<LearningEvent>.of(_learningEvidence().active);

  List<LearningEvent> _senseLearningEvidence(
    _LearningEvidenceLookup lookup,
    String senseId,
  ) {
    final resolved = _resolveSenseId(senseId);
    final aliases = _senseAliasCache ?? const <String, String>{};
    final sources = {
      resolved,
      for (final id in aliases.keys)
        if (_resolveSenseId(id) == resolved) id,
    };
    if (sources.length == 1) return lookup.bySense[resolved] ?? const [];
    return [
      for (final id in sources)
        ...lookup.bySense[id] ?? const <LearningEvent>[],
    ]..sort(LearningEngine.compareEvents);
  }

  void _repairLegacyFeedbackEvidence() {
    const repairId = 't03-feedback-spacing-v2';
    final possible = db.select(LegacyFeedbackIndex.pendingQuery, [
      generationId,
      _meta('included_event_ids') ?? '[]',
      generationId,
      _meta('included_event_ids') ?? '[]',
      repairId,
    ]);
    if (possible.isEmpty) return;
    final active = _activeLearningEvents();
    // Preserve the existing immutable legacy correction and pre-repair point;
    // the new disposable exposure projection must not hide its candidates.
    final repaired = {
      for (final event in active)
        if (event.type == 'evidence_correction' &&
            event.payload['repair_id'] == repairId)
          ...stringList(event.payload['event_ids']),
    };
    final answers = active.where((event) => event.type == 'answer').toList();
    final candidates = answers.where((answer) {
      final payload = answer.payload;
      final version = payload['scoring_version'] == null
          ? 1
          : int.tryParse(payload['scoring_version'].toString());
      return version != null &&
          version <= 1 &&
          payload['outcome'] == 'independent' &&
          ['meaning', 'listening'].contains(payload['kind']) &&
          !repaired.contains(answer.eventId);
    }).toList();
    candidates.removeWhere((answer) {
      final wordId = (answer.payload['word_id'] ?? '').toString();
      final senseId = (answer.payload['sense_id'] ?? '').toString();
      if (wordId.isEmpty || senseId.isEmpty) return true;
      final resolved = _resolveSenseId(senseId);
      return answers.any(
        (other) =>
            other.deviceId != answer.deviceId &&
            _resolveSenseId(other.payload['sense_id'].toString()) != resolved,
      );
    });
    if (candidates.isEmpty) return;
    final outcomes = _effectiveAnswerOutcomes(
      active,
      reassessExposure: false,
      asOf: clock().toUtc(),
    );
    final affected = <String>[];
    for (final answer in candidates) {
      final payload = answer.payload;
      final version = payload['scoring_version'] == null
          ? 1
          : int.tryParse(payload['scoring_version'].toString());
      if (version == null ||
          version > 1 ||
          payload['outcome'] != 'independent' ||
          outcomes[answer.eventId] != AnswerOutcome.independent ||
          !['meaning', 'listening'].contains(payload['kind']) ||
          repaired.contains(answer.eventId)) {
        continue;
      }
      final wordId = (payload['word_id'] ?? '').toString();
      final senseId = (payload['sense_id'] ?? '').toString();
      if (wordId.isEmpty || senseId.isEmpty) continue;
      final resolved = _resolveSenseId(senseId);
      // A remote clock does not prove whether those answers were already
      // known between exposure and submission. Preserve ambiguous evidence.
      if (answers.any(
        (other) =>
            other.deviceId != answer.deviceId &&
            _resolveSenseId(other.payload['sense_id'].toString()) != resolved,
      )) {
        continue;
      }
      final exposures = active.where(
        (event) =>
            event.deviceId == answer.deviceId &&
            event.deviceSeq < answer.deviceSeq &&
            event.payload['word_id'] == wordId &&
            LearningEngine.revealsAnswer(event),
      );
      if (exposures.isEmpty) continue;
      final latest = exposures.reduce(
        (left, right) => left.deviceSeq > right.deviceSeq ? left : right,
      );
      final intervening = answers
          .where(
            (other) =>
                other.deviceId == answer.deviceId &&
                other.deviceSeq > latest.deviceSeq &&
                other.deviceSeq < answer.deviceSeq &&
                _resolveSenseId(other.payload['sense_id'].toString()) !=
                    resolved,
          )
          .length;
      if (intervening < 3) affected.add(answer.eventId);
    }
    if (affected.isEmpty) return;
    final point = createRestorePoint(reason: 'important');
    _transaction(() {
      _append('evidence_correction', {
        'event_ids': affected,
        'outcome': 'hinted',
        'scoring_version': 2,
        'repair_id': repairId,
        'reason': '刚看过反馈后连续作答，需间隔复核',
        'pre_repair_point_id': point.id,
      });
    });
  }

  AbilityRetryState retryState(String senseId, QuizKind kind) {
    final resolved = _resolveSenseId(senseId);
    if (!_sensesById.containsKey(resolved)) {
      return _retryStateForEvents(resolved, kind, _activeLearningEvents());
    }
    return _retryStateForEvents(
      resolved,
      kind,
      _senseLearningEvidence(_learningEvidence(), resolved),
    );
  }

  /// Read one unchanged prefix while choosing a group. Reuse the existing
  /// retry fold with just its relevant day/sense events, rather than scanning
  /// the entire history once for every candidate and ability.
  AbilityRetryState Function(String, QuizKind) _retryStatesForCurrentPrefix() {
    final active = _activeLearningEvents();
    final day = learningDay;
    final asOf = clock().toUtc();
    final grouped = <String, List<LearningEvent>>{};
    for (final event in active) {
      if (event.learningDay == day &&
          (event.type == 'answer' || event.type == 'remedial_completed')) {
        final id = _resolveSenseId(event.payload['sense_id'].toString());
        (grouped[id] ??= []).add(event);
      }
    }
    final states = <String, AbilityRetryState>{};
    return (String id, QuizKind kind) {
      final resolved = _resolveSenseId(id);
      return states.putIfAbsent('$resolved|${kind.name}', () {
        if (!_sensesById.containsKey(resolved)) {
          return _retryStateForEvents(resolved, kind, active);
        }
        return LearningEngine.abilityRetryState(
          grouped[resolved] ?? const [],
          resolved,
          kind,
          day,
          aliases: _senseAliasCache,
          senseOutcomes: progress(resolved).effectiveOutcomes,
          asOf: asOf,
        );
      });
    };
  }

  AbilityRetryState _retryStateForEvents(
    String senseId,
    QuizKind kind,
    List<LearningEvent> events,
  ) {
    final resolved = _resolveSenseId(senseId);
    return LearningEngine.abilityRetryState(
      events,
      resolved,
      kind,
      learningDay,
      asOf: clock().toUtc(),
      aliases: _senseAliasCache,
      contentRevisionApplies: _contentRevisionApplies,
      // A retired/unknown ID has no current progress row. Preserve the pure
      // historical rule in that case rather than supplying an empty outcome.
      senseOutcomes: _sensesById.containsKey(resolved)
          ? progress(resolved).effectiveOutcomes
          : null,
    );
  }

  SenseProgress progress(String senseId) {
    final resolved = _resolveSenseId(senseId);
    return progressMap[resolved] ??
        SenseProgress(
          senseId: resolved,
          wordId: _wordsBySense[resolved]?.id ?? '',
          independent: {for (final k in QuizKind.values) k: []},
          failures: {for (final k in QuizKind.values) k: []},
          answers: [],
          unresolvedFailureIds: {},
          disputedIds: {},
        );
  }

  LearningEvent _append(
    String type,
    Map<String, dynamic> payload, {
    String? eventId,
    DateTime? utc,
  }) {
    _ensureDeviceSequenceReady();
    final seq = int.parse(_meta('device_seq') ?? '0') + 1;
    final event = LearningEvent(
      eventId: eventId ?? _id('e-$deviceId'),
      deviceId: deviceId,
      generationId: generationId,
      type: type,
      learningDay: learningDay,
      deviceSeq: seq,
      utc: utc ?? clock().toUtc(),
      payload: {
        ...payload,
        if (type == 'settings_changed')
          'observed_setting_heads': _observedSettingHeads(),
        if (type == 'session_saved')
          'observed_session_heads': _observedSessionHeads(generationId),
        'learning_day_config_version':
            sharedSettings['learning_day_config_version'],
      },
    );
    // A new local lookup after the entire projected causal event prefix
    // cannot change past answers. Its exposure still remains in the event log
    // for future submissions. Local equal-time events retain sequence order;
    // a remote equal-time event must also precede it by UTC/id. Clock-skewed
    // and remote exposures keep normal retrospective contamination rules.
    final afterPreparedPrefix =
        _projection != null &&
        event.deviceSeq > _projectionLocalUpperSeq &&
        (_projectionEventUpperUtc == null ||
            !event.utc.isBefore(_projectionEventUpperUtc!)) &&
        (_projectionRemoteUpperEvent == null ||
            LearningEngine.compareEvents(event, _projectionRemoteUpperEvent!) >
                0);
    final preservesPastEvidence =
        const [
          'task_scheduled',
          'task_cancelled',
          'task_replaced',
          'remedial_completed',
        ].contains(type) ||
        type == 'task_updated' && payload['completion'] is! Map ||
        type == 'restore_point' ||
        afterPreparedPrefix &&
            (const [
                  'lookup_revealed',
                  'hint_revealed',
                  'feedback_revealed',
                ].contains(type) ||
                type == 'session_saved' &&
                    _sessionPreservesPastEvidence(event));
    _insertEvent(
      event,
      storedEvent: _compactSessionWrites && type == 'session_saved'
          ? SessionEventStore.encodeNext(db, event)
          : null,
      preservePastEvidence: preservesPastEvidence,
    );
    db.execute('INSERT INTO outbox(event_id) VALUES(?)', [event.eventId]);
    if (type == 'settings_changed') _applySharedSettingEvent(event);
    if (type == 'session_saved') _applySessionEvent(event);
    if (type == 'task_cancelled' || type == 'task_replaced') {
      _recordTaskCancellation(event);
    }
    if (preservesPastEvidence && type != 'restore_point') {
      if (_projectionEventUpperUtc == null ||
          event.utc.isAfter(_projectionEventUpperUtc!)) {
        _projectionEventUpperUtc = event.utc;
      }
      _projectionLocalUpperSeq = max(_projectionLocalUpperSeq, event.deviceSeq);
    } else if (!preservesPastEvidence) {
      _projection = null;
    }
    return event;
  }

  bool _sessionPreservesPastEvidence(LearningEvent event) {
    final saved = jsonMap(event.payload['session']);
    if (saved['stage'] == SessionStage.result.name) return false;
    return _sessionLocksPreservePastEvidence(event.generationId, saved);
  }

  bool _sessionLocksPreservePastEvidence(
    String generation,
    Map<String, dynamic> saved,
  ) {
    final id = saved['id']?.toString();
    if (id == null || _learningEventCache == null) return false;
    final prior = _sessionLockCache[_sessionLockKey(generation, id)];
    final changedKeys = <String>{};
    for (final entry in jsonMap(saved['listening_responses']).entries) {
      final incoming = jsonMap(entry.value);
      final previous = prior?.responses[entry.key];
      if (incoming['locked_answer'] != previous?.lockedAnswer ||
          incoming['word_audio_sha256'] != previous?.wordAudioSha256 ||
          (incoming['conflict'] == true) != (previous?.conflict == true)) {
        changedKeys.add(entry.key);
      }
    }
    // A new lock on an unanswered position cannot revise past outcomes.
    // Changed locks/audio on a position already answered take the full path.
    if (changedKeys.isEmpty) return true;
    return !(_learningEvidence().bySession[id] ?? const <LearningEvent>[]).any(
      (existing) =>
          existing.type == 'answer' &&
          existing.generationId == generation &&
          existing.payload['session_id'] == id &&
          changedKeys.contains(existing.payload['listening_response_key']),
    );
  }

  bool _insertEvent(
    LearningEvent event, {
    LearningEvent? storedEvent,
    bool preservePastEvidence = false,
  }) {
    final bytes = (storedEvent ?? event).encode();
    final old = db.select('SELECT json FROM events WHERE event_id=?', [
      event.eventId,
    ]);
    if (old.isNotEmpty) {
      // The server commonly echoes our exact immutable bytes. Only differing
      // encodings need the recursive canonical comparison/conflict guard.
      if (old.first['json'] == bytes) {
        if (event.deviceId == deviceId) _raiseDeviceSequence(event.deviceSeq);
        return false;
      }
      final original = SessionEventStore.read(db, old.first['json'] as String);
      if (_canonical(original.toJson()) != _canonical(event.toJson())) {
        throw StateError('事件编号内容冲突 ${event.eventId}');
      }
      if (event.deviceId == deviceId) _raiseDeviceSequence(event.deviceSeq);
      return false;
    }
    if ([
          'dispute',
          'content_revision',
          'evidence_correction',
          'content_migration',
        ].contains(event.type) ||
        event.type == 'answer' &&
            _comprehensiveAmendmentReferences.contains(event.eventId)) {
      _comprehensiveAmendmentStamp = null;
    }
    db.execute('INSERT INTO events VALUES(?,?,?,?,?,?,?,?)', [
      event.eventId,
      event.deviceId,
      event.deviceSeq,
      event.generationId,
      event.type,
      event.utc.toIso8601String(),
      event.learningDay,
      bytes,
    ]);
    SessionIndex.record(db, event, contentDir: contentDir);
    if (event.type == 'answer' && event.payload['session_id'] is String) {
      final rowid = db.select('SELECT rowid FROM events WHERE event_id=?', [
        event.eventId,
      ]).single['rowid'];
      _setMeta('session_answer_revision:${event.generationId}', '$rowid');
    }
    if (event.deviceId == deviceId) _raiseDeviceSequence(event.deviceSeq);
    final learning = _learningEventCache;
    if (learning != null) {
      final compact = _withDerivedCorrectness(
        LearningEventIndex.compact(event),
      );
      var low = 0, high = learning.length;
      while (low < high) {
        final middle = (low + high) ~/ 2;
        if (LearningEngine.compareEvents(learning[middle], compact) <= 0) {
          low = middle + 1;
        } else {
          high = middle;
        }
      }
      learning.insert(low, compact);
    }
    if (event.type == 'session_saved') _extendSessionLocks(event);
    final cached = _orderedEventCache;
    if (cached != null) {
      // Events are immutable and inserted only here. Keep already decoded
      // history when a lookup/draft arrives instead of rereading the whole log.
      final timestamp = event.utc.toIso8601String();
      var low = 0, high = cached.length;
      while (low < high) {
        final middle = (low + high) ~/ 2;
        final prior = cached[middle];
        final time = prior.utc.toIso8601String().compareTo(timestamp);
        final order = time != 0 ? time : prior.eventId.compareTo(event.eventId);
        if (order <= 0) {
          low = middle + 1;
        } else {
          high = middle;
        }
      }
      cached.insert(low, event);
    }
    if (event.type == 'session_saved' &&
        _sessionEventGeneration == event.generationId &&
        _sessionEventCache != null) {
      final values = _sessionEventCache!;
      var low = 0, high = values.length;
      while (low < high) {
        final middle = (low + high) ~/ 2;
        if (LearningEngine.compareEvents(values[middle], event) <= 0) {
          low = middle + 1;
        } else {
          high = middle;
        }
      }
      values.insert(low, event);
    }
    // Backup bookkeeping changes no learning evidence or visible task totals.
    if (event.type != 'restore_point') {
      _viewRevision++;
      if (!preservePastEvidence) _taskCompletionCache = null;
    }
    if (event.type == 'content_migration' || event.type == 'archive_migrated') {
      _senseAliasCache = null;
    }
    return true;
  }

  static String _canonical(Object? value) {
    Object? sorted(Object? item) {
      if (item is Map) {
        final keys = item.keys.map((e) => e.toString()).toList()..sort();
        return {for (final k in keys) k: sorted(item[k])};
      }
      if (item is List) return item.map(sorted).toList();
      return item;
    }

    return jsonEncode(sorted(value));
  }

  List<Map<String, dynamic>> pendingEvents({int limit = 50}) => db
      .select(
        'SELECT events.json FROM outbox JOIN events USING(event_id) ORDER BY events.device_seq LIMIT ?',
        [limit],
      )
      .map(
        (row) => SessionEventStore.wire(
          db,
          jsonMap(jsonDecode(row['json'] as String)),
        ),
      )
      .toList();
  void acknowledgeEvents(List<String> ids) => _transaction(() {
    for (final id in ids) {
      _setMeta('cloud_known:$id', 'true');
      final rows = db.select('SELECT type,json FROM events WHERE event_id=?', [
        id,
      ]);
      if (rows.isNotEmpty && rows.first['type'] == 'history_imported') {
        final payload = jsonMap(
          jsonMap(jsonDecode(rows.first['json'] as String))['payload'],
        );
        for (final original in payload['events'] as List? ?? []) {
          _setMeta('cloud_known:${jsonMap(original)['event_id']}', 'true');
        }
      }
      db.execute('DELETE FROM outbox WHERE event_id=?', [id]);
    }
  });
  void markRetry(String reason) => db.execute(
    'UPDATE outbox SET retry_reason=?,retry_at=?',
    [reason, clock().toUtc().toIso8601String()],
  );
  void mergeRemoteEvents(
    List<Map<String, dynamic>> events,
    int cursor, {
    Map<String, dynamic>? workspace,
  }) {
    var insertedEvent = false;
    final answerCandidates = <LearningEvent>[];
    final sessionHeads = <String, LearningEvent>{};
    final answerSessions = <String>{};
    var aliasesChanged = false;
    var canExtend = false;
    final prefix = _learningEvidenceLookup;
    final prefixLength = prefix?.consumed ?? 0;
    final firstPrefixEnd = prefix?.lastSource;
    final previousProgress = _projection;
    final previousAliases = _senseAliasCache;
    final previousProofs = _taskCompletionCache;
    final previousOutcomes = _taskOutcomeCache;
    final appendedSequences = <String, int>{};
    LearningEvent? previousEvent;

    void inserted(LearningEvent event) {
      if (event.type != 'restore_point') insertedEvent = true;
      if (event.type == 'answer') answerCandidates.add(event);
      if (event.generationId == generationId) {
        if (event.type == 'answer' && event.payload['session_id'] is String) {
          answerSessions.add(event.payload['session_id'] as String);
        }
        if (event.type == 'session_saved') {
          sessionHeads[jsonMap(event.payload['session'])['id'].toString()] =
              event;
        }
      }
      if (event.type == 'content_migration' ||
          event.type == 'archive_migrated') {
        aliasesChanged = true;
      }
    }

    _transaction(
      () {
        canExtend =
            _writeStartedWithCurrentProjection &&
            prefix != null &&
            identical(prefix.source, _learningEventCache) &&
            prefix.generation == generationId &&
            prefix.includedJson == (_meta('included_event_ids') ?? '[]') &&
            prefix.source.length == prefix.consumed &&
            (prefix.consumed == 0 ||
                identical(prefix.source.last, prefix.lastSource)) &&
            prefix.upperUtc?.isAfter(clock().toUtc()) != true &&
            pendingPairingGeneration == null &&
            pendingRemoteGeneration == null;
        previousEvent = prefix?.lastSource;
        final downloaded = <LearningEvent>[];
        for (final json in events) {
          final stored = LearningEvent.fromJson(json);
          if (SessionRecordCodec.isEncoded(stored)) {
            final known = db.select(
              'SELECT json FROM events WHERE event_id=?',
              [stored.eventId],
            );
            if (known.isNotEmpty &&
                _canonical(jsonDecode(known.single['json'] as String)) ==
                    _canonical(stored.toJson())) {
              // The unchanged transport representation proves the same event.
              // In particular, a self-echo need not replay its parent chain.
              if (stored.deviceId == deviceId) {
                _raiseDeviceSequence(stored.deviceSeq);
              }
              _setMeta('cloud_known:${stored.eventId}', 'true');
              continue;
            }
          }
          final event = SessionEventStore.expand(db, stored);
          final canAppend =
              canExtend && _canAppendSyncedLearningEvent(event, prefix!);
          // A successful upload is normally echoed by the following download.
          // Validate every immutable ID, but replay derived tasks/settings/session
          // winners only for newly inserted events. The original transaction has
          // already applied an existing event, including its listening locks.
          if (_insertEvent(
            event,
            storedEvent: stored,
            preservePastEvidence: canAppend,
          )) {
            inserted(event);
            downloaded.add(event);
            if (event.type != 'restore_point') {
              final last = previousEvent;
              final priorSequence =
                  appendedSequences[event.deviceId] ??
                  prefix?.deviceSequences[event.deviceId] ??
                  0;
              canExtend =
                  canAppend &&
                  event.deviceSeq > priorSequence &&
                  (last == null ||
                      LearningEngine.compareEvents(event, last) > 0);
              if (canExtend) {
                previousEvent = event;
                appendedSequences[event.deviceId] = event.deviceSeq;
              }
            }
          }
          _setMeta('cloud_known:${event.eventId}', 'true');
          if (event.type == 'history_imported') {
            if (event.payload['format'] != 1 ||
                event.payload['events'] is! List) {
              throw const FormatException('历史导入事件格式不支持，请更新应用');
            }
            for (final original in event.payload['events'] as List) {
              final packed = LearningEvent.fromJson(jsonMap(original));
              final imported = SessionEventStore.expand(db, packed);
              if (imported.type == 'history_imported') {
                throw const FormatException('历史导入载体不能嵌套');
              }
              if (_insertEvent(imported, storedEvent: packed)) {
                inserted(imported);
              }
              _setMeta('cloud_known:${imported.eventId}', 'true');
            }
          }
        }
        // Store the complete page before reading any derived task evidence. A
        // task update between two answers must not rebuild the historical
        // projection for every intermediate prefix on the interface isolate.
        final archiveEvents = downloaded
            .where(
              (event) =>
                  event.generationId == generationId &&
                  event.type == 'archive_migrated',
            )
            .toList();
        // Every capture in this page refers to the same already-stored immutable
        // history. Decode it once, while retaining each capture's hole checks.
        final captureEvents = archiveEvents.isEmpty ? null : _orderedEvents();
        for (final event in archiveEvents) {
          final included = {
            ...stringList(jsonDecode(_meta('included_event_ids') ?? '[]')),
            ..._eventsFromCapture(
              event.payload,
              rangeKey: 'source_event_ranges',
              extraKey: 'extra_source_event_ids',
              legacyKey: 'source_event_ids',
              capturedEvents: captureEvents,
            ).map((e) => e.eventId),
          };
          _setMeta('included_event_ids', jsonEncode(included.toList()));
        }
        canExtend = canExtend && answerCandidates.length <= 1;
        if (insertedEvent && !canExtend) {
          _projection = null;
          _taskCompletionCache = null;
        }
        final settingKeys = <String>{};
        for (final event in downloaded) {
          if (event.generationId != generationId) continue;
          if (event.type == 'task_scheduled') {
            _recordTaskRevival(event);
            _upsertTask(TaskEntry.fromJson(jsonMap(event.payload['task'])));
          }
          if (event.type == 'task_updated') {
            _upsertTask(TaskEntry.fromJson(jsonMap(event.payload['task'])));
          }
          if (event.type == 'settings_changed') {
            settingKeys.addAll(_sharedSettingChanges(event).keys);
          }
          if (event.type == 'task_replaced' || event.type == 'task_cancelled') {
            _recordTaskCancellation(event);
          }
          if (event.type == 'session_saved') {
            sessionHeads[jsonMap(event.payload['session'])['id'].toString()] =
                event;
          }
        }
        if (settingKeys.isNotEmpty) {
          _rebuildSharedSettingWinners(keys: settingKeys);
        }
        for (final id in answerSessions) {
          if (sessionHeads.containsKey(id)) continue;
          final heads = SessionIndex.heads(db, generationId, sessionId: id);
          if (heads.isNotEmpty) sessionHeads[id] = heads.last;
        }
        // Only the final winner/merged listening locks for each changed group
        // are observable after the transaction. Replaying every historical draft
        // snapshot here repeatedly merges the same growing event prefix.
        for (final event in sessionHeads.values) {
          _applySessionEvent(event, updateActiveWinner: false);
        }
        if (sessionHeads.isNotEmpty) {
          _setMeta(
            'active_session_winner:$generationId',
            _activeSessionWinner(generationId).encode(),
          );
        }
        _setMeta('cursor', '${max(this.cursor, cursor)}');
        _setMeta('last_synced_at', clock().toUtc().toIso8601String());
        if (workspace != null) _rememberRemoteWorkspace(workspace);
      },
      finishPrepared: () {
        if (!insertedEvent || !canExtend) return;
        if (pendingRemoteGeneration != null ||
            (prefixLength > 0 &&
                !identical(prefix!.source[prefixLength - 1], firstPrefixEnd))) {
          _projection = null;
          _taskCompletionCache = null;
          return;
        }
        final lookup = _learningEvidence();
        final asOf = clock().toUtc();
        final answer = answerCandidates.singleOrNull;
        if (!identical(lookup, prefix) ||
            lookup.upperUtc?.isAfter(asOf) == true ||
            (answer != null &&
                (previousAliases == null ||
                    !_canExtendSyncedAnswer(
                      lookup,
                      answer,
                      previousProofs!,
                    )))) {
          _projection = null;
          _taskCompletionCache = null;
          return;
        }
        if (answer != null) {
          _extendPreparedAnswer(
            answerId: answer.eventId,
            sessionId: answer.payload['session_id'] as String,
            senseId: answer.payload['sense_id'] as String,
            blindTest: false,
            beforeProgress: previousProgress!,
            beforeProofs: previousProofs!,
            beforeOutcomes: previousOutcomes,
          );
          if (identical(_projection, previousProgress)) {
            _projection = null;
            _taskCompletionCache = null;
            return;
          }
        }
        final repair = _planMissingSettlements();
        if (repair.writes.isNotEmpty) {
          _projection = null;
          _taskCompletionCache = null;
          return;
        }
        if (_meta(repair.key) != '${repair.sourceRowid}') {
          _setMeta(repair.key, '${repair.sourceRowid}');
        }
        _projectionEventUpperUtc = lookup.upperUtc;
        _projectionLocalUpperSeq = lookup.localUpperSeq;
        // A restore-point event can be later than the incoming change and
        // appears in the full worker's bounds too.
        for (final event in lookup.source.skip(prefixLength)) {
          if (event.generationId != lookup.generation ||
              event.deviceId == lookup.localDevice) {
            continue;
          }
          final previous = _projectionRemoteUpperEvent;
          if (previous == null ||
              LearningEngine.compareEvents(event, previous) > 0) {
            _projectionRemoteUpperEvent = event;
          }
        }
        _advanceIndexedProjection(_learningViewStamp());
      },
    );
    _applyPendingDayConfig();
    if (insertedEvent) {
      if (aliasesChanged) {
        _senseAliasCache = null;
        _reviseListeningWordInputs();
        _reconcileSenseTasks();
      } else if (answerCandidates.isNotEmpty) {
        _reviseListeningWordInputs(candidates: answerCandidates);
      }
    }
  }

  bool _canAppendSyncedLearningEvent(
    LearningEvent event,
    _LearningEvidenceLookup prefix,
  ) {
    if (event.type == 'restore_point') return true;
    if (event.generationId != prefix.generation) return false;
    switch (event.type) {
      case 'answer':
        return event.payload['blind_test'] != true &&
            LearningEngine.usesResponsePolicy(event.payload) &&
            event.payload['session_id'] is String &&
            event.payload['sense_id'] is String;
      case 'session_saved':
        final session = jsonMap(event.payload['session']);
        final id = session['id'];
        return id is String &&
            session['blind_test'] != true &&
            session['stage'] != SessionStage.result.name &&
            _sessionLocksPreservePastEvidence(event.generationId, session);
      case 'task_updated':
        return event.payload['completion'] is! Map;
      case 'task_scheduled':
      case 'task_cancelled':
      case 'task_replaced':
      case 'remedial_completed':
      case 'hint_revealed':
      case 'feedback_revealed':
      case 'lookup_revealed':
        return true;
      default:
        return false;
    }
  }

  bool _canExtendSyncedAnswer(
    _LearningEvidenceLookup lookup,
    LearningEvent answer,
    Map<String, List<Map<String, dynamic>>> previousProofs,
  ) {
    final senseId = _resolveSenseId(answer.payload['sense_id'] as String);
    if (sense(senseId) == null ||
        !QuizKind.values.any((kind) => kind.name == answer.payload['kind']) ||
        _senseLearningEvidence(lookup, senseId).any(
          (event) =>
              event.type == 'review_completed' &&
              stringList(event.payload['evidence_ids'])
                  .contains(answer.eventId),
        )) {
      return false;
    }
    final group = lookup.bySession[answer.payload['session_id']] ?? const [];
    if (group.any(
      (event) =>
          event.generationId == answer.generationId &&
          event.type == 'answer' &&
          event.payload['blind_test'] == true,
    )) {
      return false;
    }
    final original = (answer.payload['original_task_id'] ?? '')
        .toString()
        .split('|');
    // Completed-group proofs can incorporate all answers for that day, or
    // name a not-yet-delivered answer. Leave these cases to the complete fold.
    for (final day in {
      answer.learningDay,
      if (original.length == 3) original[1],
    }) {
      final proofs = previousProofs['$generationId|$day|$senseId'] ?? const [];
      if (proofs.any((proof) => proof['day_answers'] != true)) return false;
    }
    return !previousProofs.values.any(
      (proofs) => proofs.any(
        (proof) =>
            proof['day_answers'] != true &&
            (proof['evidence'] as List?)?.contains(answer.eventId) == true,
      ),
    );
  }

  // Keep the existing merge entry point, but apply the same complete response
  // impact rule as import and resumed submission. Old devices can upload any
  // ability after its question, meaning or actual audio was corrected.
  void _reviseListeningWordInputs({Iterable<LearningEvent>? candidates}) {
    final affected = _contentReviewAnswerIds(candidates: candidates);
    if (affected.isNotEmpty) {
      _transaction(() => _appendContentInputRevision(affected));
    }
  }

  List<String> _contentReviewAnswerIds({Iterable<LearningEvent>? candidates}) {
    final lookup = _learningEvidence();
    final review = (candidates ?? lookup.source)
        .where(
          (event) =>
              event.type == 'answer' &&
              !(lookup.amendments[event.eventId] ?? const []).any(
                (revision) =>
                    revision.type == 'content_revision' &&
                    stringList(revision.payload['affected_event_ids'])
                        .contains(event.eventId),
              ),
        )
        .toList();
    return _withContentReviewSources(review, () {
      final affected = <String>[];
      for (final event in review) {
        final id = _resolveSenseId(event.payload['sense_id'].toString());
        final targetWord = wordForSense(id), targetSense = sense(id);
        if (targetWord != null &&
            targetSense != null &&
            _answerNeedsContentReview(event.payload, targetWord, targetSense)) {
          affected.add(event.eventId);
        }
      }
      return affected;
    });
  }

  // The caller owns the write transaction; shared by ordinary synchronization
  // and explicitly confirmed history activation without opening a nested one.
  void _appendContentInputRevision(List<String> affected) =>
      _append('content_revision', {
        'affected_event_ids': affected,
        'content_version': contentVersion,
        'reason': 'late_content_input_changed',
      });

  List<TaskEntry> todayTasks() => _withReadScope(_readTodayTasks);

  List<TaskEntry> _readTodayTasks() => db
      .select(
        'SELECT json FROM tasks WHERE generation_id=? AND learning_day=? ORDER BY rowid',
        [generationId, learningDay],
      )
      .map(
        (row) => _effectiveTask(
          TaskEntry.fromJson(jsonMap(jsonDecode(row['json'] as String))),
        ),
      )
      .where((task) => sense(task.senseId)?.hasAllDimensions == true)
      .toList();
  TaskEntry? _storedTaskById(String id) {
    id = _canonicalTaskId(id);
    final row = db.select('SELECT json FROM tasks WHERE id=?', [id]);
    return row.isEmpty
        ? null
        : TaskEntry.fromJson(jsonMap(jsonDecode(row.first['json'] as String)));
  }

  TaskEntry? _taskById(String id) {
    final task = _storedTaskById(id);
    return task == null ? null : _effectiveTask(task);
  }

  Map<String, dynamic>? _completionProof(
    Iterable<String> required,
    Iterable<String> evidence,
    Map<String, String> answerKinds,
    Map<String, AnswerOutcome> outcomes, {
    bool dayAnswers = false,
    bool practiceComplete = false,
  }) {
    final kinds = required.toSet();
    if (kinds.isEmpty) return null;
    final ids = evidence.toSet().toList();
    return {
      if (dayAnswers) 'day_answers': true,
      if (practiceComplete) 'practice_complete': true,
      'required': kinds.toList(),
      'evidence': ids,
      'attempted': ids
          .map((id) => answerKinds[id])
          .whereType<String>()
          .toSet()
          .toList(),
      'passed': ids
          .where((id) => outcomes[id] == AnswerOutcome.independent)
          .map((id) => answerKinds[id])
          .whereType<String>()
          .toSet()
          .toList(),
    };
  }

  Map<String, List<Map<String, dynamic>>> _taskCompletions() {
    if (_taskCompletionCache != null &&
        _taskCompletionGeneration == generationId) {
      return _taskCompletionCache!;
    }
    final active = _activeLearningEvents();
    // Building progress also supplies the complete outcome map, including
    // retired/unknown senses that have no current progress row.
    progressMap;
    final answerKinds = {
      for (final event in active.where((event) => event.type == 'answer'))
        event.eventId: event.payload['kind'].toString(),
    };
    final proofs = <String, List<Map<String, dynamic>>>{};
    final resultSessions = <StudySession>[];
    String key(String day, String sense) =>
        '$generationId|$day|${_resolveSenseId(sense)}';
    void add(
      String day,
      String sense,
      Iterable<String> required,
      Iterable<String> evidence, {
      bool practiceComplete = false,
    }) {
      final proof = _completionProof(
        required,
        evidence,
        answerKinds,
        _taskOutcomeCache,
        practiceComplete: practiceComplete,
      );
      if (proof != null) {
        proofs.putIfAbsent(key(day, sense), () => []).add(proof);
      }
    }

    final dayAnswers = <String, List<String>>{};
    for (final event in active) {
      if (event.type == 'answer') {
        final original = (event.payload['original_task_id'] ?? '')
            .toString()
            .split('|');
        for (final day in {
          event.learningDay,
          if (original.length == 3) original[1],
        }) {
          dayAnswers
              .putIfAbsent(
                key(day, event.payload['sense_id'].toString()),
                () => [],
              )
              .add(event.eventId);
        }
      }
      if (event.type == 'task_updated' && event.payload['completion'] is Map) {
        final task = jsonMap(event.payload['task']);
        final completion = jsonMap(event.payload['completion']);
        add(
          task['learning_day'].toString(),
          task['sense_id'].toString(),
          stringList(completion['required_kinds']),
          stringList(completion['evidence_ids']),
        );
      }
      if (event.type == 'review_completed') {
        final p = progress(
          _resolveSenseId(event.payload['sense_id'].toString()),
        );
        final qualified = p.validReviews
            .where((review) => review.eventId == event.eventId)
            .firstOrNull;
        if (qualified != null) {
          add(
            p.reviewDay(qualified),
            event.payload['sense_id'].toString(),
            stringList(event.payload['required_kinds']),
            stringList(event.payload['evidence_ids']),
          );
        }
      }
      if (event.type == 'session_saved') {
        final saved = jsonMap(event.payload['session']);
        if (saved['stage'] != SessionStage.result.name ||
            event.payload['cancelled'] == true) {
          continue;
        }
        resultSessions.add(StudySession.fromJson(saved));
      }
    }
    for (final session in resultSessions) {
      for (final senseId in session.senseIds) {
        if (session.spacingHelperSenseIds.contains(senseId)) continue;
        final required =
            session.requiredKindsBySense[senseId]
                ?.map((kind) => kind.name)
                .toSet() ??
            {
              ...session.questions
                  .where(
                    (question) =>
                        question.senseId == senseId && !question.retry,
                  )
                  .map((question) => question.question.kind.name),
              ...QuizKind.values
                  .where(
                    (kind) =>
                        session.suspended.contains('$senseId|${kind.name}'),
                  )
                  .map((kind) => kind.name),
            };
        add(
          session.learningDay,
          senseId,
          required,
          {
            ...session.attempts
                .where((attempt) => attempt.senseId == senseId)
                .map((attempt) => attempt.eventId),
            ...dayAnswers[key(session.learningDay, senseId)] ??
                const <String>[],
          },
          practiceComplete:
              !session.blindTest &&
              session.index >= session.questions.length &&
              session.lessonIndex >= session.lessonSenseIds.length,
        );
      }
    }
    for (final entry in dayAnswers.entries) {
      proofs
          .putIfAbsent(entry.key, () => [])
          .add(
            _completionProof(
              QuizKind.values.map((kind) => kind.name),
              entry.value,
              answerKinds,
              _taskOutcomeCache,
              dayAnswers: true,
            )!,
          );
    }
    _taskCompletionGeneration = generationId;
    return _taskCompletionCache = proofs;
  }

  TaskEntry _effectiveTask(TaskEntry task) {
    if (task.generationId != generationId) return task;
    final proofs = _taskCompletions()[_canonicalTaskId(task.id)] ?? [];
    final p = progress(task.senseId);
    task.practiceOnly = false;
    final practiceComplete = proofs.any(
      (proof) =>
          proof['practice_complete'] == true &&
          stringList(proof['required']).isNotEmpty &&
          stringList(proof['required'])
              .every(stringList(proof['attempted']).contains),
    );
    // A peer can supply older mastery after today's new task was scheduled.
    // Classify it from that evidence even without any completion proof today.
    final initialDay =
        p.recordedInitialCompletionLearningDay ?? p.firstCompletedLearningDay;
    if (p.hasCompletedInitialLearning &&
        initialDay != null &&
        initialDay.compareTo(task.learningDay) < 0) {
      task.kind = 'review';
    } else if (task.kind == 'known' &&
        !p.initiallyComplete &&
        (p.weak || practiceComplete)) {
      task.kind = 'remedial';
    }
    // First mastery can span days and arrive through answer sync before the
    // peer's final session snapshot. Its three-dimensional projection is
    // already sufficient evidence for today's new task, even if today's
    // fallback proof contains only the final ability.
    if (task.kind != 'review' &&
        p.initiallyComplete &&
        p.firstCompletedLearningDay == task.learningDay &&
        !p.pendingReview) {
      task.completed = true;
      return task;
    }
    if (task.kind == 'review' &&
        task.learningDay == learningDay &&
        _continuesComprehensiveRound(p)) {
      // Generic old result/day proofs may contain passes from before the
      // failure which restarted this full check. Use the same round boundary
      // as dispatch and settlement, rather than reviving those stale passes.
      final currentRound = _comprehensiveRoundEvidence(task.senseId);
      task.completed = QuizKind.values.every(currentRound.containsKey);
      task.practiceOnly = !task.completed && practiceComplete;
      task.completed = task.completed || practiceComplete;
      return task;
    }
    if (proofs.isEmpty && !task.completed) return task;
    task.completed =
        (task.kind == 'review' || p.initiallyComplete) &&
        proofs.any(
          (proof) =>
              stringList(proof['required']).isNotEmpty &&
              stringList(proof['required'])
                  .every(stringList(proof['passed']).contains),
        );
    task.practiceOnly = !task.completed && practiceComplete;
    task.completed = task.completed || practiceComplete;
    return task;
  }

  String _canonicalTaskId(String id) {
    if (!id.startsWith('$generationId|')) return id;
    final parts = id.split('|');
    if (parts.length != 3) return id;
    return '${parts[0]}|${parts[1]}|${_resolveSenseId(parts[2])}';
  }

  void _reconcileSenseTasks() {
    final tasks = db.select('SELECT json FROM tasks WHERE generation_id=?', [
      generationId,
    ]);
    for (final row in tasks) {
      final task = TaskEntry.fromJson(
        jsonMap(jsonDecode(row['json'] as String)),
      );
      final target = _resolveSenseId(task.senseId);
      if (target == task.senseId) continue;
      db.execute('DELETE FROM tasks WHERE id=?', [task.id]);
      _upsertTask(
        TaskEntry.fromJson({
          ...task.toJson(),
          'sense_id': target,
          'id': '${task.generationId}|${task.learningDay}|$target',
        }),
      );
    }
  }

  bool _taskCancelled(String id) {
    final cancelled = stringList(
      jsonDecode(_meta('task_cancelled:$id') ?? '[]'),
    ).toSet();
    final revived = stringList(jsonDecode(_meta('task_revived:$id') ?? '[]'))
        .toSet();
    return cancelled.difference(revived).isNotEmpty;
  }

  void _recordTaskCancellation(LearningEvent event) {
    final id = _canonicalTaskId(
      (event.payload['task_id'] ?? event.payload['removed_task_id']).toString(),
    );
    final cancelled = {
      ...stringList(jsonDecode(_meta('task_cancelled:$id') ?? '[]')),
      event.eventId,
    };
    _setMeta('task_cancelled:$id', jsonEncode(cancelled.toList()));
    final task = _taskById(id);
    if (_taskCancelled(id) &&
        task != null &&
        !task.started &&
        !task.completed) {
      db.execute('DELETE FROM tasks WHERE id=?', [id]);
    }
  }

  void _recordTaskRevival(LearningEvent event) {
    final id = _canonicalTaskId(
      jsonMap(event.payload['task'])['id'].toString(),
    );
    final revived = {
      ...stringList(jsonDecode(_meta('task_revived:$id') ?? '[]')),
      ...stringList(event.payload['revives_cancel_event_ids']),
    };
    if (revived.isNotEmpty) {
      _setMeta('task_revived:$id', jsonEncode(revived.toList()));
    }
  }

  void _cancelTask(TaskEntry task, {String reason = 'quota_lowered'}) =>
      _append('task_cancelled', {
        'task_id': task.id,
        'sense_id': task.senseId,
        'reason': reason,
      });

  void _upsertTask(TaskEntry task) {
    if (task.generationId == generationId) {
      final target = _resolveSenseId(task.senseId);
      if (target != task.senseId) {
        task = TaskEntry.fromJson({
          ...task.toJson(),
          'sense_id': target,
          'id': '${task.generationId}|${task.learningDay}|$target',
        });
      }
    }
    // Merge durable monotonic flags, not a full-history presentation. Public
    // reads still pass through _effectiveTask and recheck completion evidence.
    final previous = _storedTaskById(task.id);
    if (previous != null) {
      task.started = task.started || previous.started;
      task.completed = task.completed || previous.completed;
      const priority = {'new': 0, 'known': 1, 'review': 2, 'remedial': 3};
      if ((priority[previous.kind] ?? 0) > (priority[task.kind] ?? 0)) {
        task.kind = previous.kind;
      }
    }
    if (_taskCancelled(task.id) && !task.started && !task.completed) return;
    db.execute(
      'INSERT INTO tasks VALUES(?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET json=excluded.json',
      [
        task.id,
        task.generationId,
        task.learningDay,
        task.senseId,
        jsonEncode(task.toJson()),
      ],
    );
  }

  TaskEntry _ensureTask(
    String senseId, {
    String kind = 'new',
    String? taskDay,
  }) {
    senseId = _resolveSenseId(senseId);
    final day = taskDay ?? learningDay;
    final id = '$generationId|$day|$senseId';
    final old = _taskById(id);
    if (old != null) return old;
    final task = TaskEntry(
      id: id,
      generationId: generationId,
      learningDay: day,
      senseId: senseId,
      wordId: wordForSense(senseId)!.id,
      kind: kind,
    );
    final cancelled = stringList(
      jsonDecode(_meta('task_cancelled:$id') ?? '[]'),
    );
    final payload = {
      'task': task.toJson(),
      'revives_cancel_event_ids': cancelled,
    };
    _recordTaskRevival(
      LearningEvent(
        eventId: 'local-schedule',
        deviceId: deviceId,
        generationId: generationId,
        type: 'task_scheduled',
        learningDay: learningDay,
        deviceSeq: 0,
        utc: clock().toUtc(),
        payload: payload,
      ),
    );
    _upsertTask(task);
    _append('task_scheduled', payload);
    return task;
  }

  List<TaskEntry> ensureTodayPlan({int? newLimit, int? reviewLimit}) {
    _applyPendingDayConfig();
    final carryover = unfinishedSessions()
        .where((session) => session.learningDay != learningDay)
        .expand((session) => session.senseIds)
        .map(_resolveSenseId)
        .toSet();
    final settings = sharedSettings;
    final limits = DailyStudyLimits.fromSettings({
      ...settings,
      'new_limit': newLimit ?? settings['new_limit'],
      'review_limit': reviewLimit ?? settings['review_limit'],
    });
    final limitNew = limits.newLimit;
    final limitReview = limits.reviewLimit;
    _transaction(() {
      // A continued group belongs to its original day. A concurrent device may
      // have already scheduled a same-sense shadow task for today.
      for (final task in todayTasks()) {
        if (task.kind == 'review' && !task.started && !task.completed) {
          final p = progress(task.senseId);
          if (!p.due(clock().toUtc(), learningDay: learningDay) &&
              !p.weak &&
              !p.pendingReview &&
              !p.needsInitialRecheck &&
              _storedTaskById(task.id)?.kind != 'review') {
            // Older peer history can show that a scheduled new word was
            // already mastered and is not due. Remove that stale allocation;
            // an explicitly scheduled review/practice retains its own intent.
            _cancelTask(task, reason: 'mastery_not_due');
            continue;
          }
        }
        if (carryover.contains(task.senseId) &&
            !task.started &&
            !task.completed) {
          _cancelTask(task, reason: 'carryover_session');
        }
      }
      for (final category in ['new', 'review']) {
        final tasks = todayTasks();
        final count = tasks
            .where(
              (t) => category == 'new'
                  ? t.kind == 'new' || t.kind == 'remedial'
                  : t.kind == 'review',
            )
            .length;
        final limit = category == 'new' ? limitNew : limitReview;
        final cancelable = tasks
            .where((t) => t.kind == category && !t.started && !t.completed)
            .toList()
            .reversed;
        for (final task in cancelable.take(max(0, count - limit))) {
          _cancelTask(task);
        }
      }
    }, preservePreparedView: true);
    var existing = todayTasks();
    final assigned = {...existing.map((e) => e.senseId), ...carryover};
    var newCount = existing
        .where((t) => t.kind == 'new' || t.kind == 'remedial')
        .length;
    final reviewCount = existing.where((t) => t.kind == 'review').length;
    String categoryOf(String id) => _wordCategory(wordForSense(id)!);
    final plannedCategories = existing
        .where((task) => task.kind == 'new' || task.kind == 'remedial')
        .map((task) => categoryOf(task.senseId))
        .where((category) => category == 'daily' || category == 'academic_work')
        .toSet();
    final noRoomForCandidates =
        existing.length >= DailyStudyLimits.maxTotal &&
        (newCount >= limitNew ||
            !existing.any(
              (task) =>
                  task.kind == 'review' && !task.started && !task.completed,
            ));
    if ((noRoomForCandidates ||
            newCount >= limitNew && reviewCount >= limitReview) &&
        plannedCategories.length != 1) {
      // A full, already mixed plan needs no new candidates. In particular, do
      // not materialize and scan the entire dictionary for each new group.
      return todayTasks();
    }
    final candidatesNew = <String>[];
    final candidatesReview = <SenseProgress>[];
    // Untouched senses have no persisted projection. Their default flags are
    // false; selecting a bounded plan must not allocate an empty progress
    // object (and six lists) for every dictionary candidate on each pass.
    final candidateProgress = progressMap;
    SenseProgress? recordedProgress(String id) =>
        candidateProgress[_resolveSenseId(id)];
    bool eligiblePreviousSense(String id) {
      final previous = recordedProgress(id);
      return previous != null && LearningEngine.eligibleNextSense(previous);
    }

    for (final word in _words) {
      for (var i = 0; i < word.senses.length; i++) {
        final sense = word.senses[i];
        if (!sense.hasAllDimensions || assigned.contains(sense.id)) continue;
        final p = recordedProgress(sense.id);
        if (p != null && p.hasCompletedInitialLearning) {
          if (p.due(clock().toUtc(), learningDay: learningDay) ||
              p.weak ||
              p.pendingReview ||
              p.needsInitialRecheck) {
            candidatesReview.add(p);
          }
        } else if (!word.senses
                .take(i)
                .any((previous) => previous.hasAllDimensions) ||
            eligiblePreviousSense(
              word.senses
                  .take(i)
                  .where((previous) => previous.hasAllDimensions)
                  .last
                  .id,
            )) {
          candidatesNew.add(sense.id);
          break;
        }
      }
    }
    // Upgrade older plans that predate category-aware selection. Keep every
    // started/remedial task and every explicitly prioritized target.
    if (plannedCategories.length == 1) {
      final present = plannedCategories.single;
      final missing = present == 'daily' ? 'academic_work' : 'daily';
      final availableOther = candidatesNew
          .where((id) => categoryOf(id) == missing)
          .length;
      final priorities = _activeLearningEvents()
          .where(
            (event) =>
                event.type == 'task_replaced' &&
                event.learningDay == learningDay,
          )
          .map(
            (event) => _resolveSenseId(
              (event.payload['requested_sense_id'] ?? '').toString(),
            ),
          )
          .toSet();
      final replaceable = existing
          .where(
            (task) =>
                task.kind == 'new' &&
                !task.started &&
                !task.completed &&
                !progress(task.senseId).weak &&
                !priorities.contains(task.senseId) &&
                categoryOf(task.senseId) == present,
          )
          .toList()
          .reversed;
      final replaceCount = min(
        min(newCount ~/ 2, availableOther),
        replaceable.length,
      );
      if (replaceCount > 0) {
        _transaction(() {
          for (final task in replaceable.take(replaceCount)) {
            _cancelTask(task, reason: 'mix_word_categories');
          }
        }, preservePreparedView: true);
        existing = todayTasks();
        newCount = existing
            .where((task) => task.kind == 'new' || task.kind == 'remedial')
            .length;
      }
    }
    if (limitNew > newCount) {
      final categoryCounts = <String, int>{
        'daily': 0,
        'academic_work': 0,
        'other': 0,
      };
      for (final task in existing.where(
        (task) => task.kind == 'new' || task.kind == 'remedial',
      )) {
        final category = categoryOf(task.senseId);
        final bucket = categoryCounts.containsKey(category)
            ? category
            : 'other';
        categoryCounts[bucket] = categoryCounts[bucket]! + 1;
      }
      // D07: source-file order must not make learners finish one category first.
      // Mix within each priority band, so actual weakness still comes first.
      final mixedNew = <String>[];
      for (final weak in [true, false]) {
        final buckets = <String, List<String>>{
          'daily': [],
          'academic_work': [],
          'other': [],
        };
        for (final id in candidatesNew.where(
          (id) => (recordedProgress(id)?.weak ?? false) == weak,
        )) {
          final category = _wordCategory(wordForSense(id)!);
          (buckets[category] ?? buckets['other']!).add(id);
        }
        final positions = {for (final key in buckets.keys) key: 0};
        var remaining = buckets.values.fold<int>(
          0,
          (total, list) => total + list.length,
        );
        while (remaining > 0) {
          String? next;
          for (final key in buckets.keys) {
            if (positions[key]! >= buckets[key]!.length) continue;
            if (next == null || categoryCounts[key]! < categoryCounts[next]!) {
              next = key;
            }
          }
          final key = next!;
          mixedNew.add(buckets[key]![positions[key]!]);
          positions[key] = positions[key]! + 1;
          categoryCounts[key] = categoryCounts[key]! + 1;
          remaining--;
        }
      }
      candidatesNew
        ..clear()
        ..addAll(mixedNew);
    }
    candidatesReview.sort((a, b) {
      if (a.weak != b.weak) return a.weak ? -1 : 1;
      if (a.dueLearningDay != null && b.dueLearningDay != null) {
        final day = a.dueLearningDay!.compareTo(b.dueLearningDay!);
        if (day != 0) return day;
      }
      return (a.dueAt ?? DateTime(1970)).compareTo(b.dueAt ?? DateTime(1970));
    });
    final scheduledPerWord = <String, int>{};
    for (final task in todayTasks()) {
      scheduledPerWord.update(task.wordId, (n) => n + 1, ifAbsent: () => 1);
    }
    final fairReviews = ReviewScheduler.order(
      candidatesReview,
      wordIdOf: (p) => p.wordId,
      priorityOf: (p) => p.weak ? 0 : 1,
      alreadyScheduledPerWord: scheduledPerWord,
    );
    _transaction(() {
      var room = max(0, DailyStudyLimits.maxTotal - todayTasks().length);
      final wantedNew = min(max(0, limitNew - newCount), candidatesNew.length);
      // Known confirmations occupy total capacity, but do not replace the
      // reserved new-learning slots. Drop only unstarted review allocations.
      if (wantedNew > room) {
        final replaceable = todayTasks()
            .where(
              (task) =>
                  task.kind == 'review' && !task.started && !task.completed,
            )
            .toList()
            .reversed;
        for (final task in replaceable.take(wantedNew - room)) {
          _cancelTask(task, reason: 'reserve_new_after_known');
          room++;
        }
      }
      for (final id in candidatesNew.take(
        max(0, min(limitNew - newCount, room)),
      )) {
        _ensureTask(id);
        room--;
      }
      for (final p in fairReviews.take(
        max(0, min(limitReview - reviewCount, room)),
      )) {
        _ensureTask(p.senseId, kind: 'review');
        room--;
      }
    }, preservePreparedView: true);
    return todayTasks();
  }

  /// D10: replace an unstarted low-priority task, preserving the active group.
  TaskEntry prioritizeSense(
    String senseId, {
    bool extra = false,
    bool directTest = false,
  }) {
    _ensurePairingReadyForLearning();
    senseId = _resolveSenseId(senseId);
    if (sense(senseId) == null) throw ArgumentError('词库中没有此义项');
    if (!sense(senseId)!.hasAllDimensions) {
      throw StateError('此义项尚无完整三维教学材料，请先导入对应内容包');
    }
    final existing = todayTasks()
        .where((t) => t.senseId == senseId)
        .firstOrNull;
    if (existing != null) return existing;
    late TaskEntry result;
    _transaction(() {
      final tasks = todayTasks();
      final replaced = tasks
          .where((t) => !t.started && !t.completed && t.kind == 'new')
          .lastOrNull;
      if (tasks.length >= DailyStudyLimits.maxTotal &&
          (extra || replaced == null)) {
        throw StateError('今日已达到1000个义项任务上限');
      }
      if (!extra && replaced != null) {
        _append('task_replaced', {
          'removed_task_id': replaced.id,
          'requested_sense_id': senseId,
        });
      } else if (!extra &&
          (tasks.length >= DailyStudyLimits.maxTotal ||
              (!directTest &&
                  !progress(senseId).hasCompletedInitialLearning &&
                  tasks
                          .where((t) => t.kind == 'new' || t.kind == 'remedial')
                          .length >=
                      DailyStudyLimits.fromSettings(sharedSettings)
                          .newLimit))) {
        throw StateError('今日安排已满，可选择主动额外学习');
      }
      result = _ensureTask(
        senseId,
        kind: progress(senseId).hasCompletedInitialLearning
            ? 'review'
            : directTest
            ? 'known'
            : 'new',
      );
    });
    return result;
  }

  String _sessionWinnerKey(StudySession session) =>
      'session_winner:${session.generationId}:${session.id}';

  String? _sessionWinnerToken(StudySession session) {
    final key = _sessionWinnerKey(session);
    return _sessionWinnerTokens.putIfAbsent(key, () {
      final binding = _meta(
        'session_binding:${session.generationId}:${session.id}',
      );
      if (binding != null) return binding;
      final encoded = _meta(key);
      return encoded == null
          ? null
          : jsonMap(jsonDecode(encoded))['event_id']?.toString();
    });
  }

  void _bindSession(StudySession session) =>
      _sessionBindings[session] = _SessionBinding(_sessionWinnerToken(session));

  /// Checks this already-observed object without adopting a newer winner.
  /// Ordinary UI reads hit only the cached small token, never the group JSON.
  bool sessionIsCurrent(StudySession session) {
    final binding = _sessionBindings[session];
    return binding != null &&
        session.generationId == generationId &&
        binding.winner == _sessionWinnerToken(session);
  }

  void _ensureSessionCurrent(StudySession session) {
    final binding = _sessionBindings[session];
    final current = _sessionWinnerToken(session);
    if (session.generationId != generationId ||
        (binding != null && binding.winner != current) ||
        (binding == null &&
            (current != null ||
                db.select('SELECT 1 FROM sessions WHERE id=?', [
                  session.id,
                ]).isNotEmpty))) {
      throw SessionChangedException(session.id);
    }
  }

  StudySession? sessionById(String id) {
    final rows = db.select(
      'SELECT json FROM sessions WHERE id=? AND generation_id=?',
      [id, generationId],
    );
    if (rows.isEmpty) return null;
    final session = StudySession.fromJson(
      jsonMap(jsonDecode(rows.first['json'] as String)),
    );
    reconcileSessionContent(session);
    _bindSession(session);
    return session;
  }

  List<StudySession> unfinishedSessions() => db
      .select(
        r"SELECT json FROM sessions WHERE generation_id=? AND coalesce(json_extract(json,'$.stage'),'teaching')!='result' ORDER BY updated_at DESC,id DESC",
        [generationId],
      )
      .map((row) {
        final session = StudySession.fromJson(
          jsonMap(jsonDecode(row['json'] as String)),
        );
        reconcileSessionContent(session);
        _bindSession(session);
        return session;
      })
      .where((session) => session.stage != SessionStage.result)
      .toList();

  /// Close only the groups explicitly confirmed by the user. A closed group
  /// is not evidence of learning: answers, tasks and review proofs stay intact.
  int removeUnfinishedSessions(
    Iterable<String> sessionIds, {
    required String expectedGenerationId,
  }) {
    if (expectedGenerationId != generationId) {
      throw StateError('学习进度已切换，请重新选择未完小组');
    }
    _ensurePairingReadyForLearning();
    return _transaction(() {
      var removed = 0;
      for (final id in sessionIds.toSet()) {
        final rows = db.select(
          'SELECT json FROM sessions WHERE id=? AND generation_id=?',
          [id, expectedGenerationId],
        );
        if (rows.isEmpty) continue;
        final session = jsonMap(jsonDecode(rows.first['json'] as String));
        if (session['stage'] == SessionStage.result.name) continue;
        session['stage'] = SessionStage.result.name;
        _append('session_saved', {
          'session': session,
          'cancelled': true,
          'reason': 'user',
        });
        removed++;
      }
      return removed;
    });
  }

  StudySession resumeSession(String id) {
    _ensurePairingReadyForLearning();
    final session = sessionById(id);
    if (session == null || session.stage == SessionStage.result) {
      throw StateError('此学习组已结束或属于旧恢复代次，请选择未完成的小组');
    }
    saveSession(session, sync: true);
    return session;
  }

  StudySession? loadSession() {
    var finishedActive = false;
    final winner = _meta('active_session_winner:$generationId');
    if (winner != null) {
      final event = LearningEvent.fromJson(jsonMap(jsonDecode(winner)));
      final id = jsonMap(event.payload['session'])['id'].toString();
      final rows = db.select('SELECT json FROM sessions WHERE id=?', [id]);
      if (rows.isNotEmpty) {
        final session = StudySession.fromJson(
          jsonMap(jsonDecode(rows.first['json'] as String)),
        );
        reconcileSessionContent(session);
        _bindSession(session);
        if (session.stage != SessionStage.result) return session;
        finishedActive = true;
      }
    }
    // A late draft can make an old raw head the latest active event while its
    // resolved group is already finished. Continue the actual unfinished group.
    if (finishedActive) return unfinishedSessions().firstOrNull;
    final row = db.select(
      'SELECT json FROM sessions WHERE generation_id=? ORDER BY updated_at DESC,id DESC LIMIT 1',
      [generationId],
    );
    if (row.isEmpty) return null;
    final session = StudySession.fromJson(
      jsonMap(jsonDecode(row.first['json'] as String)),
    );
    reconcileSessionContent(session);
    _bindSession(session);
    return session.stage == SessionStage.result ? null : session;
  }

  Map<String, int> _sessionClock(LearningEvent event) => {
    for (final entry in jsonMap(
      event.payload['observed_session_heads'],
    ).entries)
      if (entry.value is num) entry.key: (entry.value as num).toInt(),
    event.deviceId: event.deviceSeq,
  };

  Map<String, int> _observedSessionHeads(String generation) =>
      SessionIndex.clock(db, generation);

  LearningEvent _activeSessionWinner(String generation) =>
      _sessionWinner(SessionIndex.heads(db, generation));

  List<LearningEvent> _concurrentSessionHeads(Iterable<LearningEvent> events) {
    final latestByDevice = <String, LearningEvent>{};
    for (final event in events) {
      final prior = latestByDevice[event.deviceId];
      if (prior == null ||
          event.deviceSeq > prior.deviceSeq ||
          (event.deviceSeq == prior.deviceSeq &&
              LearningEngine.compareEvents(event, prior) > 0)) {
        latestByDevice[event.deviceId] = event;
      }
    }
    bool after(LearningEvent newer, LearningEvent older) {
      final a = _sessionClock(newer), b = _sessionClock(older);
      final devices = {...a.keys, ...b.keys};
      return devices.every((device) => (a[device] ?? 0) >= (b[device] ?? 0)) &&
          devices.any((device) => (a[device] ?? 0) > (b[device] ?? 0));
    }

    final heads = latestByDevice.values.toList();
    return heads
        .where((head) => !heads.any((other) => after(other, head)))
        .toList();
  }

  LearningEvent? _sessionAttemptAnswer(
    Map<String, dynamic> saved,
    Map<String, dynamic> attempt,
    Map<String, LearningEvent?> answers,
  ) {
    final id = attempt['event_id'];
    if (id is! String) return null;
    final answer = answers.putIfAbsent(id, () => answerById(id));
    if (answer == null || answer.type != 'answer') return null;
    final sameOrigin =
        answer.generationId == saved['generation_id'] &&
        answer.payload['session_id'] == saved['id'];
    if (!sameOrigin) {
      final included = _meta('included_event_ids') ?? '[]';
      if (_sessionIncludedJson != included) {
        _sessionIncludedJson = included;
        _sessionIncludedIds = stringList(jsonDecode(included)).toSet();
      }
      // Confirmed restore copies have a new group/generation identity while
      // retaining the explicitly included original answer identities.
      if (saved['generation_id'] != generationId ||
          !_sessionIncludedIds.contains(answer.eventId)) {
        return null;
      }
    }
    if (answer.payload['sense_id'] != attempt['sense_id'] ||
        answer.payload['question_id'] != attempt['question_id'] ||
        answer.payload['raw_answer'] != attempt['raw_answer']) {
      return null;
    }
    return answer;
  }

  (int, int, int, int) _verifiedSessionFrontier(
    LearningEvent event,
    Map<String, LearningEvent?> answers,
    Set<int> pendingListeningConflicts,
  ) {
    final saved = jsonMap(event.payload['session']);
    if (event.payload['cancelled'] == true) return (0x3fffffff, 0, 0, 0);
    final questions = saved['questions'] as List? ?? const [];
    final index = (saved['index'] as num?)?.toInt() ?? 0;
    if (index < 0 || index > questions.length) return (-1, 0, 0, 0);
    final positions = <int>{};
    final failures = <(LearningEvent, int)>[];
    for (final raw in saved['attempts'] as List? ?? const []) {
      final answer = _sessionAttemptAnswer(saved, jsonMap(raw), answers);
      if (answer == null) continue;
      var position = answer.payload['question_position'];
      if (position is! int) {
        final matching = <int>[
          for (var i = 0; i < questions.length; i++)
            if (jsonMap(questions[i])['word_id'] == answer.payload['word_id'] &&
                jsonMap(questions[i])['sense_id'] ==
                    answer.payload['sense_id'] &&
                jsonMap(jsonMap(questions[i])['question'])['id'] ==
                    answer.payload['question_id'] &&
                jsonMap(jsonMap(questions[i])['question'])['kind'] ==
                    answer.payload['kind'])
              i,
        ];
        if (matching.length != 1) continue;
        position = matching.single;
      }
      if (position < 0 || position >= questions.length) continue;
      final item = jsonMap(questions[position]),
          question = jsonMap(item['question']);
      if (answer.payload['word_id'] == item['word_id'] &&
          answer.payload['sense_id'] == item['sense_id'] &&
          answer.payload['question_id'] == question['id'] &&
          answer.payload['kind'] == question['kind'] &&
          !pendingListeningConflicts.contains(position)) {
        positions.add(position);
        if (jsonMap(raw)['outcome'] != AnswerOutcome.independent.name) {
          failures.add((answer, position));
        }
      }
    }
    final lessons = stringList(saved['lesson_sense_ids']);
    final lessonIndex = (saved['lesson_index'] as num?)?.toInt() ?? 0;
    // Legacy sessions already record advanced teaching cursors without the
    // newer fingerprint field. Retain that historical teaching fact.
    final taught = lessonIndex.clamp(0, lessons.length);
    var answered = 0;
    for (final position in positions.where((position) => position < index)) {
      answered = max(answered, position + 1);
    }
    // A real answer at a later frozen position proves reaching that position,
    // even when earlier items were legitimately skipped using another group's
    // evidence. Never require those skipped items to acquire invented answers.
    var pendingRetries = 0;
    for (var i = index; i < questions.length; i++) {
      final item = jsonMap(questions[i]), question = jsonMap(item['question']);
      if (item['retry'] == true &&
          failures.any(
            (failure) =>
                failure.$1.payload['word_id'] == item['word_id'] &&
                failure.$1.payload['sense_id'] == item['sense_id'] &&
                failure.$1.payload['kind'] == question['kind'] &&
                failure.$2 < i,
          )) {
        pendingRetries++;
      }
    }
    final result = saved['stage'] == SessionStage.result.name;
    final provenResult =
        result &&
        index == questions.length &&
        answered == questions.length &&
        taught == lessons.length &&
        (questions.isNotEmpty || lessons.isNotEmpty);
    final submitted =
        saved['stage'] == SessionStage.feedback.name &&
        positions.contains(index);
    return (
      max(answered * 2, submitted ? index * 2 + 1 : 0),
      taught,
      pendingRetries,
      provenResult ? 1 : 0,
    );
  }

  LearningEvent _sessionWinner(
    Iterable<LearningEvent> events, {
    Map<String, LearningEvent?>? answers,
  }) {
    final concurrent = _concurrentSessionHeads(events);
    answers ??= <String, LearningEvent?>{};
    final sameGroup = concurrent.every(
      (event) =>
          jsonMap(event.payload['session'])['id'] ==
          jsonMap(concurrent.first.payload['session'])['id'],
    );
    if (sameGroup && concurrent.length > 1) {
      final locks = <String, ListeningResponse>{};
      for (final event in concurrent) {
        _foldListeningResponses(locks, _eventListeningResponses(event));
      }
      final pendingListeningConflicts = <int>{};
      for (final event in concurrent) {
        final saved = jsonMap(event.payload['session']);
        final questions = saved['questions'] as List? ?? const [];
        final index = (saved['index'] as num?)?.toInt() ?? 0;
        if (saved['stage'] != SessionStage.quiz.name ||
            index < 0 ||
            index >= questions.length) {
          continue;
        }
        final question = jsonMap(jsonMap(questions[index])['question']);
        final key = '$index|${question['id']}';
        if (question['kind'] == QuizKind.listening.name &&
            _eventListeningResponses(event)[key]?.lockedAnswer != null &&
            locks[key]?.conflict == true) {
          pendingListeningConflicts.add(index);
        }
      }
      final frontier = {
        for (final event in concurrent)
          event.eventId: _verifiedSessionFrontier(
            event,
            answers,
            pendingListeningConflicts,
          ),
      };
      int compare(LearningEvent a, LearningEvent b) {
        final x = frontier[a.eventId]!, y = frontier[b.eventId]!;
        for (final pair in [
          (x.$1, y.$1),
          (x.$2, y.$2),
          (x.$3, y.$3),
          (x.$4, y.$4),
        ]) {
          final order = pair.$1.compareTo(pair.$2);
          if (order != 0) return order;
        }
        return LearningEngine.compareEvents(a, b);
      }

      return (concurrent..sort(compare)).last;
    }
    return (concurrent..sort(LearningEngine.compareEvents)).last;
  }

  void _mergeSessionAttempts(
    StudySession session,
    Iterable<LearningEvent> candidates,
    Map<String, LearningEvent?> answers,
  ) {
    final saved = session.toJson();
    final merged = {
      for (final attempt in session.attempts) attempt.eventId: attempt,
    };
    for (final event in LearningEngine.causalOrder(candidates.toList())) {
      final other = jsonMap(event.payload['session']);
      if (other['id'] != saved['id'] ||
          other['generation_id'] != saved['generation_id']) {
        continue;
      }
      for (final raw in other['attempts'] as List? ?? const []) {
        final attempt = jsonMap(raw);
        if (_sessionAttemptAnswer(other, attempt, answers) != null) {
          merged[attempt['event_id'].toString()] = AttemptResult.fromJson(
            attempt,
          );
        }
      }
      for (final key in stringList(other['suspended'])) {
        if (!session.suspended.contains(key)) session.suspended.add(key);
      }
    }
    final order = LearningEngine.causalOrder([
      for (final id in merged.keys) ?answers[id],
    ]);
    final rank = {for (var i = 0; i < order.length; i++) order[i].eventId: i};
    final attempts = merged.values.toList()
      ..sort(
        (a, b) => (rank[a.eventId] ?? -1).compareTo(rank[b.eventId] ?? -1),
      );
    session.attempts
      ..clear()
      ..addAll(attempts);
  }

  bool _sessionWinnersCurrent() {
    final generation = generationId;
    final revision = SessionIndex.generationStamp(db, generation);
    final stamp = _sessionProjectionStamp(generation, revision);
    final key = 'session_winner_projection:$generation';
    return _meta(key) == stamp &&
        (revision == 0 || _meta('active_session_winner:$generation') != null);
  }

  String _sessionProjectionStamp(String generation, [int? revision]) =>
      'v59.1:${revision ?? SessionIndex.generationStamp(db, generation)}:${_meta('session_answer_revision:$generation') ?? '0'}';

  void _rebuildSessionWinners() {
    if (_sessionWinnersCurrent()) return;
    final generation = generationId;
    final stamp = _sessionProjectionStamp(generation);
    final key = 'session_winner_projection:$generation';
    // A versioned, disposable projection also repairs sessions previously
    // rolled back by concurrent drafts. Normal reopens reuse this stamp.
    for (final id in SessionIndex.groups(db, generation)) {
      final heads = SessionIndex.heads(db, generation, sessionId: id);
      _applySessionEvent(
        heads.last,
        persist: true,
        candidates: heads,
        updateActiveWinner: false,
      );
    }
    final heads = SessionIndex.heads(db, generation);
    if (heads.isNotEmpty) {
      _setMeta(
        'active_session_winner:$generation',
        _sessionWinner(heads).encode(),
      );
    }
    _setMeta(key, stamp);
  }

  List<LearningEvent> _generationSessionEvents(String generation) {
    if (_sessionEventGeneration == generation && _sessionEventCache != null) {
      return _sessionEventCache!;
    }
    _sessionEventGeneration = generation;
    _sessionLockCache.clear();
    return _sessionEventCache = db
        .select(
          "SELECT json FROM events WHERE generation_id=? AND type='session_saved' ORDER BY occurred_at,event_id",
          [generation],
        )
        .map((row) => SessionEventStore.read(db, row['json'] as String))
        .toList();
  }

  void _applySessionEvent(
    LearningEvent event, {
    bool persist = true,
    List<LearningEvent>? candidates,
    bool updateActiveWinner = true,
  }) {
    final incoming = jsonMap(event.payload['session']);
    candidates ??= SessionIndex.heads(
      db,
      event.generationId,
      sessionId: incoming['id'].toString(),
    );
    candidates = candidates
        .where(
          (candidate) =>
              jsonMap(candidate.payload['session'])['id'] == incoming['id'],
        )
        .toList();
    final answers = <String, LearningEvent?>{};
    final winner = _sessionWinner(candidates, answers: answers);
    final saved = jsonMap(winner.payload['session']);
    final sessionId = saved['id'].toString();
    final sessionGeneration = saved['generation_id'].toString();
    final encodedWinner = winner.encode();
    final key = 'session_winner:$sessionGeneration:$sessionId';
    final previous = _meta(key);
    _setMeta(key, encodedWinner);
    final groupRevision = db.select(
      'SELECT coalesce(max(source_rowid),0) AS n FROM session_index_events WHERE generation_id=? AND session_id=?',
      [sessionGeneration, sessionId],
    ).single['n'];
    var projectionChanged = false;
    if (persist) {
      // Both ordinary adoption and the one-time projection upgrade preserve
      // every valid concurrent attempt and the historical listening-lock merge.
      final session = StudySession.fromJson(saved);
      final stored = db.select('SELECT json FROM sessions WHERE id=?', [
        session.id,
      ]);
      StudySession? priorSession;
      if (stored.isNotEmpty) {
        priorSession = StudySession.fromJson(
          jsonMap(jsonDecode(stored.first['json'] as String)),
        );
        if (previous == encodedWinner &&
            priorSession.index == session.index &&
            priorSession.stage == session.stage) {
          // Answer-only adoption must retain input saved locally since the
          // selected immutable snapshot, while still merging new evidence.
          session.draft = priorSession.draft;
          session.meaningDraft = priorSession.meaningDraft;
          session.hinted = priorSession.hinted;
          session.listeningResponses.addAll(priorSession.listeningResponses);
        }
      }
      _mergeSessionAttempts(session, candidates, answers);
      _mergeListeningResponses(session, _sessionEvents(session));
      final encodedSession = jsonEncode(session.toJson());
      projectionChanged =
          priorSession == null ||
          stored.first['json'] != encodedSession &&
              _canonical(priorSession.toJson()) != _canonical(session.toJson());
      if (previous != encodedWinner ||
          stored.isEmpty ||
          stored.first['json'] != encodedSession) {
        _persistSession(session, updatedAt: winner.utc, authoritative: true);
      }
    }
    final bindingKey = 'session_binding:$sessionGeneration:$sessionId';
    final priorBinding = _meta(bindingKey);
    final binding =
        previous != encodedWinner || projectionChanged || priorBinding == null
        ? '${winner.eventId}|$groupRevision|${_meta('session_answer_revision:$sessionGeneration') ?? '0'}'
        : priorBinding;
    if (binding != priorBinding) _setMeta(bindingKey, binding);
    _sessionWinnerTokens[key] = binding;
    if (updateActiveWinner) {
      final activeKey = 'active_session_winner:$sessionGeneration';
      _setMeta(activeKey, _activeSessionWinner(sessionGeneration).encode());
    }
    _setMeta(
      'session_winner_projection:$sessionGeneration',
      _sessionProjectionStamp(sessionGeneration),
    );
  }

  Iterable<LearningEvent> _sessionEvents(StudySession session) =>
      _StoredSessionEvents(
        session.generationId,
        session.id,
        () => SessionIndex.events(db, session.generationId, session.id),
      );

  String _sessionLockKey(String generation, String id) => '$generation|$id';

  void _foldListeningResponses(
    Map<String, ListeningResponse> merged,
    Map<String, ListeningResponse> responses,
  ) {
    for (final entry in responses.entries) {
      final target = merged[entry.key] ??= ListeningResponse();
      final incoming = entry.value;
      if (!target.playbackStarted && incoming.playbackStarted) {
        target.wordAudioPath = incoming.wordAudioPath;
        target.wordAudioSha256 = incoming.wordAudioSha256;
        target.wordAudioAccent = incoming.wordAudioAccent;
      } else if (target.wordAudioPath != null &&
          incoming.wordAudioPath != null) {
        final before =
            target.wordAudioSha256 ?? _audioDigest(target.wordAudioPath!);
        final after =
            incoming.wordAudioSha256 ?? _audioDigest(incoming.wordAudioPath!);
        if (before != null && after != null && before != after) {
          target.conflict = true;
        }
      }
      target.playbackStarted |= incoming.playbackStarted;
      target.contextPlaybackStarted |= incoming.contextPlaybackStarted;
      target.legacyExposed |= incoming.legacyExposed;
      target.conflict |= incoming.conflict;
      if (incoming.lockedAnswer != null) {
        if (target.lockedAnswer != null &&
            target.lockedAnswer != incoming.lockedAnswer) {
          target.conflict = true;
        }
        target.lockedAnswer ??= incoming.lockedAnswer;
      }
    }
  }

  Map<String, ListeningResponse> _eventListeningResponses(
    LearningEvent event,
  ) => StudySession.listeningResponsesFromJson(
    jsonMap(event.payload['session']),
  );

  void _extendSessionLocks(LearningEvent event) {
    final id = jsonMap(event.payload['session'])['id'].toString();
    final key = _sessionLockKey(event.generationId, id);
    final cached = _sessionLockCache[key];
    if (cached == null) return;
    if (cached.last != null &&
        LearningEngine.compareEvents(event, cached.last!) < 0) {
      // A late event can change which first lock/audio was presented. Rebuild
      // only this group from the immutable sequence, never reuse a wrong fold.
      _sessionLockCache.remove(key);
      return;
    }
    _foldListeningResponses(cached.responses, _eventListeningResponses(event));
    cached.last = event;
  }

  void _mergeListeningResponses(
    StudySession session,
    Iterable<LearningEvent> events,
  ) {
    Map<String, ListeningResponse> history;
    if (events is _StoredSessionEvents) {
      final key = _sessionLockKey(events.generation, events.sessionId);
      var cached = _sessionLockCache[key];
      if (cached == null) {
        final stored = SessionIndex.locks(
          db,
          events.generation,
          events.sessionId,
          contentDir: contentDir,
        );
        final folded = stored == null
            ? <String, ListeningResponse>{}
            : jsonMap(jsonDecode(stored['json'] as String)).map(
                (key, value) =>
                    MapEntry(key, ListeningResponse.fromJson(jsonMap(value))),
              );
        final last = stored == null
            ? null
            : LearningEvent(
                eventId: stored['event_id'] as String,
                deviceId: '',
                deviceSeq: 0,
                generationId: events.generation,
                type: 'session_saved',
                learningDay: '',
                utc: DateTime.parse(stored['occurred_at'] as String),
                payload: const {},
              );
        if (_sessionLockCache.length >= 16) {
          _sessionLockCache.remove(_sessionLockCache.keys.first);
        }
        cached = _sessionLockCache[key] = _SessionLocks(folded, last);
      }
      history = cached.responses;
    } else {
      history = {};
      final ordered =
          events
              .where(
                (event) =>
                    jsonMap(event.payload['session'])['id'] == session.id,
              )
              .toList()
            ..sort(LearningEngine.compareEvents);
      for (final event in ordered) {
        _foldListeningResponses(history, _eventListeningResponses(event));
      }
    }
    // Local, not-yet-published locks never mutate the immutable-history cache.
    final merged = <String, ListeningResponse>{};
    _foldListeningResponses(merged, history);
    _foldListeningResponses(merged, session.listeningResponses);
    session.listeningResponses
      ..clear()
      ..addAll(merged);
    final locked = session.listeningResponse?.lockedAnswer;
    if (locked != null) session.draft = locked;
  }

  void _persistSession(
    StudySession session, {
    DateTime? updatedAt,
    bool authoritative = false,
  }) {
    if (!authoritative) _ensureSessionCurrent(session);
    _mergeListeningResponses(session, _sessionEvents(session));
    db.execute(
      'INSERT INTO sessions VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET json=excluded.json,updated_at=excluded.updated_at',
      [
        session.id,
        session.generationId,
        jsonEncode(session.toJson()),
        (updatedAt ?? clock().toUtc()).toIso8601String(),
      ],
    );
    if (!authoritative) _pendingSessionBindings.add(session);
  }

  void saveSession(StudySession session, {bool sync = false}) {
    _ensurePairingReadyForLearning();
    _ensureSessionCurrent(session);
    if (session.stage == SessionStage.result && _sessionWasCancelled(session)) {
      return;
    }
    if (session.stage == SessionStage.result) {
      _saveStudyTransition(session);
      return;
    }
    _transaction(() {
      _persistSession(session);
      if (sync) _append('session_saved', {'session': session.toJson()});
    }, preservePreparedView: true);
  }

  /// Every normal result is settled by the repository. Closing an unfinished
  /// group uses its separate cancelled event and never calls this operation.
  void completeSession(StudySession session) {
    _ensurePairingReadyForLearning();
    _ensureSessionCurrent(session);
    if (_sessionWasCancelled(session)) return;
    reconcileSessionContent(session);
    if (session.stage != SessionStage.result) {
      if (session.currentQuestion != null ||
          session.stage == SessionStage.teaching &&
              session.currentLesson != null) {
        throw StateError('这组仍有未完成的学习内容');
      }
      session.stage = SessionStage.result;
    }
    saveSession(session, sync: true);
  }

  bool _sessionWasCancelled(StudySession session) {
    final rows = db.select(
      "SELECT json_extract(value,'\$.payload.cancelled') AS cancelled FROM meta WHERE key=?",
      [_sessionWinnerKey(session)],
    );
    return rows.isNotEmpty && rows.single['cancelled'] == 1;
  }

  bool _isAutomaticLearningSense(StudySession session, String senseId) =>
      !session.blindTest &&
      !session.directTest &&
      !session.targetDisclosed &&
      !session.spacingHelperSenseIds.contains(senseId);

  bool _isOrdinaryInitialSense(StudySession session, String senseId) =>
      _isAutomaticLearningSense(session, senseId) &&
      !session.reviewSenseIds.contains(senseId);

  bool _initialQuestionAlreadySatisfied(
    StudySession session,
    SessionQuestion item,
  ) {
    if (item.spacingHelper || !_isOrdinaryInitialSense(session, item.senseId)) {
      return false;
    }
    // Read paths can run before background projection preparation. They must
    // not turn restoring a group into a foreground replay of the learning log.
    if (_projection == null) return false;
    if (session.stage == SessionStage.quiz &&
        identical(item, session.currentQuestion) &&
        (session.draft.isNotEmpty ||
            session.meaningDraft.isNotEmpty ||
            session.hinted ||
            session.listeningResponse?.playbackStarted == true ||
            session.listeningResponse?.lockedAnswer != null)) {
      // A network update may skip future work, never replace input or a
      // listening response the learner has already started on this screen.
      return false;
    }
    final p = progress(_resolveSenseId(item.senseId));
    final kind = item.question.kind;
    return !p.requiresFullVerification &&
        !p.weakKinds.contains(kind) &&
        !p.pendingKinds.contains(kind) &&
        p.independent[kind]!.isNotEmpty;
  }

  bool _reviewQuestionAlreadySatisfied(
    StudySession session,
    SessionQuestion item,
  ) {
    if (_projection == null ||
        session.directTest ||
        session.blindTest ||
        session.targetDisclosed ||
        item.spacingHelper ||
        !session.reviewSenseIds.contains(item.senseId)) {
      return false;
    }
    if (session.stage == SessionStage.quiz &&
        identical(item, session.currentQuestion) &&
        (session.draft.isNotEmpty ||
            session.meaningDraft.isNotEmpty ||
            session.hinted ||
            session.listeningResponse?.playbackStarted == true ||
            session.listeningResponse?.lockedAnswer != null)) {
      return false;
    }
    final p = progress(_resolveSenseId(item.senseId));
    final kind = item.question.kind;
    // Historical initial mastery routes through review after its evidence is
    // corrected. Reuse the still-valid/restored abilities just as the initial
    // route does, including when the final remote answer restores mastery.
    // An actual due review starts after that completion day and still needs
    // fresh review evidence below.
    if ((p.needsInitialRecheck ||
            (p.firstCompletedLearningDay != null &&
                p.firstCompletedLearningDay!.compareTo(session.learningDay) >=
                    0)) &&
        !p.requiresFullVerification &&
        !p.weakKinds.contains(kind) &&
        !p.pendingKinds.contains(kind) &&
        p.independent[kind]!.isNotEmpty) {
      return true;
    }
    return _completedRequiredReviewSince(p, session.learningDay) ||
        session.learningDay == learningDay &&
            _comprehensiveRoundEvidence(_resolveSenseId(item.senseId))
                .containsKey(item.question.kind);
  }

  /// Advance cursors only: question positions, past attempts and index-keyed
  /// listening locks remain frozen for historical lookup and restore points.
  /// A different synchronized group can finish initial learning without ever
  /// changing this group's snapshot. Do not teach or test its passed abilities
  /// again; explicit practice and the group's actual review work stay intact.
  bool reconcileSessionContent(StudySession session) {
    if (session.generationId != generationId ||
        session.stage == SessionStage.result) {
      return false;
    }
    final oldIndex = session.index, oldLesson = session.lessonIndex;
    final oldStage = session.stage;
    bool available(String id) => sense(id)?.hasAllDimensions == true;
    final automaticLessons =
        _projection != null && session.stage == SessionStage.teaching
        ? session.lessonSenseIds
              .skip(session.lessonIndex)
              .where((id) => _isAutomaticLearningSense(session, id))
              .toSet()
        : const <String>{};
    final taught = _previouslyTaughtSenses(automaticLessons);
    bool needsLesson(String id) {
      if (!available(id)) return false;
      if (!_isAutomaticLearningSense(session, id)) return true;
      if (_projection == null) return true;
      final p = progress(_resolveSenseId(id));
      // Retain real error-triggered teaching. A passed dimension alone is not
      // proof that the introduction was read, and never suppresses a lesson.
      final needsRemedial = p.weakKinds.any(
        (kind) => retryState(_resolveSenseId(id), kind).needsTeaching,
      );
      return needsRemedial || (!p.initiallyComplete && !taught.contains(id));
    }

    while (session.currentLesson != null &&
        !needsLesson(session.currentLesson!)) {
      session.lessonIndex++;
    }
    if (session.stage == SessionStage.teaching &&
        session.currentLesson == null) {
      session.stage = SessionStage.quiz;
    }
    if (session.stage == SessionStage.feedback &&
        session.currentQuestion != null &&
        !available(session.currentQuestion!.senseId)) {
      session.index++;
      session.stage = SessionStage.quiz;
    }
    while (session.currentQuestion != null &&
        (!available(session.currentQuestion!.senseId) ||
            session.stage == SessionStage.quiz &&
                (_initialQuestionAlreadySatisfied(
                      session,
                      session.currentQuestion!,
                    ) ||
                    _reviewQuestionAlreadySatisfied(
                      session,
                      session.currentQuestion!,
                    )))) {
      session.index++;
    }
    if (session.stage == SessionStage.quiz && session.currentQuestion == null) {
      session.stage = SessionStage.result;
    }
    final changed =
        oldIndex != session.index ||
        oldLesson != session.lessonIndex ||
        oldStage != session.stage;
    if (changed) {
      session.draft = '';
      session.meaningDraft = '';
      session.hinted = false;
    }
    _adoptPendingGrading(session);
    return changed;
  }

  static bool _sameSenseInput(
    WordEntry beforeWord,
    SenseEntry before,
    WordEntry afterWord,
    SenseEntry after,
  ) =>
      beforeWord.id == afterWord.id &&
      beforeWord.lemma == afterWord.lemma &&
      before.id == after.id &&
      before.pos == after.pos &&
      before.definitionEn == after.definitionEn &&
      before.definitionZh == after.definitionZh;

  bool _sameQuestionInput(QuizQuestion before, QuizQuestion after) {
    String options(List<String> values) =>
        _canonical(values.toSet().toList()..sort());
    return before.id == after.id &&
        before.kind == after.kind &&
        before.prompt == after.prompt &&
        before.context == after.context &&
        before.supportZh == after.supportZh &&
        options(before.choices) == options(after.choices) &&
        options(before.meaningChoices) == options(after.meaningChoices) &&
        _sameAudio(before.audio, after.audio);
  }

  /// Correct only the grading of an unanswered position. Its original visible
  /// input, media, playback and English lock remain frozen, including after sync.
  bool _adoptPendingGrading(StudySession session) {
    final item = session.currentQuestion;
    if (session.stage != SessionStage.quiz || item == null) return false;
    final inputVersion = _sessionContentVersion(session);
    final gradingVersion = item.gradingContentVersion ?? inputVersion;
    if (gradingVersion == contentVersion) return false;
    final inputWord = _versionWordForSense(inputVersion, item.senseId);
    final inputSense = inputWord?.senses
        .where((sense) => sense.id == item.senseId)
        .firstOrNull;
    final beforeWord = gradingVersion == inputVersion
        ? inputWord
        : _versionWordForSense(gradingVersion, item.senseId);
    final beforeSense = beforeWord?.senses
        .where((sense) => sense.id == item.senseId)
        .firstOrNull;
    final before = beforeSense?.questions
        .where((question) => question.id == item.question.id)
        .firstOrNull;
    final afterWord = wordForSense(item.senseId);
    final afterSense = sense(item.senseId);
    final after = afterSense?.questions
        .where((question) => question.id == item.question.id)
        .firstOrNull;
    if (inputWord == null ||
        inputSense == null ||
        beforeWord == null ||
        beforeSense == null ||
        before == null ||
        afterWord == null ||
        afterSense == null ||
        after == null ||
        item.wordId != inputWord.id ||
        !_sameSenseInput(inputWord, inputSense, beforeWord, beforeSense) ||
        !_sameSenseInput(inputWord, inputSense, afterWord, afterSense) ||
        !_sameQuestionInput(item.question, before) ||
        !_sameQuestionInput(item.question, after) ||
        _scoringFingerprint(item.question) != _scoringFingerprint(before) ||
        _scoringFingerprint(before) == _scoringFingerprint(after)) {
      return false;
    }
    final corrected = QuizQuestion.fromJson({
      ...item.question.toJson(),
      for (final key in [
        'answer',
        'accepted',
        'accepted_by_accent',
        'alternatives',
        'version',
        'case_sensitive',
        'ignore_terminal_punctuation',
        'meaning_answer',
      ])
        key: after.toJson()[key],
    });
    session.questions[session.index] = SessionQuestion(
      senseId: item.senseId,
      wordId: item.wordId,
      question: corrected,
      retry: item.retry,
      spacingHelper: item.spacingHelper,
      gradingContentVersion: contentVersion,
    );
    return true;
  }

  void _reconcileBeforeInput(StudySession session) {
    _ensurePairingReadyForLearning();
    _ensureSessionCurrent(session);
    final before = session.currentQuestion;
    if (reconcileSessionContent(session)) {
      saveSession(session, sync: true);
      throw StateError('学习进度或内容已更新，请继续当前题目');
    }
    if (!identical(before, session.currentQuestion)) {
      saveSession(session, sync: true);
    }
  }

  /// Samples the whole eligible library without revealing a target list or
  /// teaching first. The saved questions keep the same order across pauses,
  /// restarts and device sync; the next group is sampled independently.
  StudySession? createBlindTestSession({
    int size = 10,
    bool extra = false,
    BlindAssessmentCapacityException? retry,
  }) {
    _ensurePairingReadyForLearning();
    ensureTodayPlan();
    final stateFor = _retryStatesForCurrentPrefix();
    final random = Random.secure();
    final occupiedWords = {
      for (final session in unfinishedSessions())
        for (final item in session.questions) item.wordId,
    };
    final queues = <String, List<SenseEntry>>{};
    for (final word in _words) {
      if (occupiedWords.contains(word.id)) continue;
      final candidate = word.senses.where((s) {
        if (retry != null && !retry._senseIds.contains(s.id)) return false;
        if (!s.hasAllDimensions) return false;
        final p = progress(s.id);
        if (p.hasCompletedInitialLearning) return false;
        return _canCreateBlindQuestions(s, p, retryStateFor: stateFor);
      }).firstOrNull;
      if (candidate == null) continue;
      final category = _wordCategory(word);
      (queues[category] ??= []).add(candidate);
    }
    for (final queue in queues.values) {
      queue.shuffle(random);
    }
    final selectedSenses = <SenseEntry>[];
    final categoryCounts = <String, int>{};
    final categoryOrder = queues.keys.toList()..shuffle(random);
    while (selectedSenses.length < size.clamp(5, 10)) {
      final eligible = categoryOrder.where((key) => queues[key]!.isNotEmpty);
      if (eligible.isEmpty) break;
      final category = eligible.reduce(
        (a, b) => (categoryCounts[a] ?? 0) <= (categoryCounts[b] ?? 0) ? a : b,
      );
      selectedSenses.add(queues[category]!.removeLast());
      categoryCounts[category] = (categoryCounts[category] ?? 0) + 1;
    }
    if (selectedSenses.isEmpty) return null;
    final existing = todayTasks();
    if (selectedSenses.length < 4) {
      final selectedWords = selectedSenses
          .map((s) => wordForSense(s.id)!.id)
          .toSet();
      final existingBySense = {for (final task in existing) task.senseId: task};
      final now = clock().toUtc();
      final helpers = <SenseProgress>[];
      for (final word in _words) {
        if (occupiedWords.contains(word.id) ||
            selectedWords.contains(word.id)) {
          continue;
        }
        for (final s in word.senses) {
          if (retry != null && !retry._senseIds.contains(s.id)) continue;
          if (!s.hasAllDimensions) continue;
          final p = progress(s.id);
          if (p.initiallyComplete) helpers.add(p);
        }
      }
      bool needsReview(SenseProgress p) =>
          p.due(now, learningDay: learningDay) || p.weak || p.pendingReview;
      helpers.sort((a, b) {
        final aCompleted = existingBySense[a.senseId]?.completed == true;
        final bCompleted = existingBySense[b.senseId]?.completed == true;
        if (aCompleted != bCompleted) return aCompleted ? 1 : -1;
        final aDue = needsReview(a);
        final bDue = needsReview(b);
        if (aDue != bDue) return aDue ? -1 : 1;
        if (a.weak != b.weak) return a.weak ? -1 : 1;
        if (a.dueLearningDay != null && b.dueLearningDay != null) {
          final day = a.dueLearningDay!.compareTo(b.dueLearningDay!);
          if (day != 0) return day;
        }
        return (a.dueAt ?? DateTime(1970)).compareTo(b.dueAt ?? DateTime(1970));
      });
      for (final p in helpers) {
        final wordId = wordForSense(p.senseId)!.id;
        if (selectedWords.contains(wordId)) continue;
        final s = sense(p.senseId)!;
        if (!_canCreateBlindQuestions(s, p)) continue;
        selectedSenses.add(s);
        selectedWords.add(wordId);
        if (selectedSenses.length == 4) break;
      }
    }
    if (selectedSenses.length < 4) return null;
    final selectedIds = selectedSenses.map((s) => s.id).toSet();
    final extraTasks = selectedIds
        .where((id) => !existing.any((task) => task.senseId == id))
        .length;
    final removeCount = max(
      0,
      existing.length + extraTasks - DailyStudyLimits.maxTotal,
    );
    final prioritized = _activeLearningEvents()
        .where(
          (event) =>
              event.type == 'task_replaced' && event.learningDay == learningDay,
        )
        .map(
          (event) =>
              _resolveSenseId(event.payload['requested_sense_id'].toString()),
        )
        .toSet();
    final replaceable = existing.where(
      (task) =>
          !task.started &&
          !task.completed &&
          (task.kind == 'new' || task.kind == 'review') &&
          !selectedIds.contains(task.senseId) &&
          !prioritized.contains(task.senseId),
    );
    if (replaceable.length < removeCount) {
      throw BlindAssessmentCapacityException._(selectedIds);
    }
    final selected = <TaskEntry>[];
    _transaction(() {
      for (final task in replaceable.toList().reversed.take(removeCount)) {
        _cancelTask(task, reason: 'blind_assessment_capacity');
      }
      for (final s in selectedSenses) {
        selected.add(
          _ensureTask(
            s.id,
            kind: progress(s.id).initiallyComplete ? 'review' : 'known',
          ),
        );
      }
    }, preservePreparedView: true);
    return _createSessionForTasks(
      selected,
      directTest: true,
      blindTest: true,
      extra: extra,
      questionSeed: random.nextInt(1 << 31),
    );
  }

  bool _canCreateBlindQuestions(
    SenseEntry sense,
    SenseProgress p, {
    AbilityRetryState Function(String, QuizKind)? retryStateFor,
  }) {
    // Unseen admitted words need no history replay. Partial words and review
    // helpers need usable questions only for the abilities actually required.
    if (p.answers.isEmpty) return true;
    final required = LearningEngine.requiredKinds(
      p,
      clock().toUtc(),
      learningDay: learningDay,
    );
    return required.isNotEmpty &&
        required.every((kind) {
          final state = (retryStateFor ?? retryState)(sense.id, kind);
          return !state.needsTeaching &&
              !state.automaticExhausted &&
              LearningEngine.chooseQuestion(sense, kind, p, learningDay) !=
                  null;
        });
  }

  QuizQuestion? _chooseBlindQuestion(
    SenseEntry sense,
    QuizKind kind,
    SenseProgress p,
    List<String> usedContexts,
  ) {
    String context(QuizQuestion q) =>
        (q.context?.isNotEmpty == true ? q.context! : q.prompt)
            .trim()
            .toLowerCase()
            .replaceAll(RegExp(r'\s+'), ' ');
    final available = sense.questions.where((q) => q.kind == kind).toList();
    final unseenContext = available
        .where((q) => !usedContexts.contains(context(q)))
        .toList();
    final notLastContext = available
        .where((q) => usedContexts.isEmpty || context(q) != usedContexts.last)
        .toList();
    for (final choices in [unseenContext, notLastContext, available]) {
      if (choices.isEmpty) continue;
      final selected = LearningEngine.chooseQuestion(
        SenseEntry.fromJson({
          ...sense.toJson(),
          'questions': choices.map((q) => q.toJson()).toList(),
        }),
        kind,
        p,
        learningDay,
      );
      if (selected != null) {
        usedContexts.add(context(selected));
        return selected;
      }
    }
    return null;
  }

  StudyEntryState studyEntryState({
    required String mode,
    bool allowExhausted = false,
    bool directTest = false,
  }) => _withReadScope(
    () => _studyEntryState(
      mode: mode,
      allowExhausted: allowExhausted,
      directTest: directTest,
      tasks: todayTasks(),
      unfinished: unfinishedSessions(),
    ),
  );

  StudyEntryState _studyEntryState({
    required String mode,
    bool allowExhausted = false,
    bool directTest = false,
    required List<TaskEntry> tasks,
    required List<StudySession> unfinished,
  }) {
    if (mode != 'new' && mode != 'review') {
      throw ArgumentError.value(mode, 'mode');
    }
    final inProgress = unfinished
        .expand((session) => session.senseIds)
        .map(_resolveSenseId)
        .toSet();
    final retryStates = <String, AbilityRetryState>{};
    AbilityRetryState stateFor(String id, QuizKind kind) =>
        retryStates.putIfAbsent('$id|${kind.name}', () => retryState(id, kind));
    final available = <TaskEntry>[];
    final buildable = <String>{};
    var remaining = 0, held = 0, retryLimited = 0, noQuestions = 0, notDue = 0;
    for (final task in tasks) {
      if (task.completed && !(allowExhausted && task.practiceOnly) ||
          (task.kind == 'review') != (mode == 'review')) {
        continue;
      }
      final p = progress(task.senseId);
      remaining++;
      // A late mastery proof can reclassify an old new-learning allocation.
      // Until the plan reconciles it, an unfinished task still exists and must
      // not be hidden as a completed day or bypassed by generic extra learning.
      // A same-day correction retains the original new-learning quota slot,
      // but may still need its missing check. Do not silently add another word.
      if (mode == 'new' &&
          p.hasCompletedInitialLearning &&
          !p.needsInitialRecheck) {
        continue;
      }
      if (inProgress.contains(task.senseId)) {
        held++;
        continue;
      }
      if (mode == 'review' &&
          !p.due(clock().toUtc(), learningDay: learningDay) &&
          !p.weak &&
          !p.pendingReview &&
          !p.needsInitialRecheck) {
        notDue++;
        continue;
      }
      final entry = sense(task.senseId);
      if (entry == null) {
        noQuestions++;
        continue;
      }
      final required = _sessionRequiredKinds(
        task.senseId,
        directTest: directTest,
      );
      final carried = _comprehensiveRoundEvidence(
        task.senseId,
        directTest: directTest,
      );
      final freshKinds = required
          .where(
            (kind) =>
                !carried.containsKey(kind) &&
                LearningEngine.hasAvailableQuestion(
                  entry,
                  kind,
                  p,
                  learningDay,
                ),
          )
          .toList();
      final hasQuestion = freshKinds.any(
        (kind) =>
            allowExhausted || !stateFor(task.senseId, kind).automaticExhausted,
      );
      if (!hasQuestion) {
        if (!allowExhausted && freshKinds.isNotEmpty) {
          retryLimited++;
        } else {
          noQuestions++;
        }
      }
      // Preserve a blocked dimension in a partly usable unstarted group, but
      // never create a wholly unusable/teaching-only group or let it hide later
      // usable tasks. Started tasks still require a fresh available question.
      if (!task.started || hasQuestion) available.add(task);
      if (hasQuestion) buildable.add(task.id);
    }
    final taskOrder = {
      for (var i = 0; i < available.length; i++) available[i].id: i,
    };
    available.sort((a, b) {
      final aBuildable = buildable.contains(a.id);
      final bBuildable = buildable.contains(b.id);
      if (aBuildable != bBuildable) return aBuildable ? -1 : 1;
      final aWeak = progress(a.senseId).weak;
      final bWeak = progress(b.senseId).weak;
      return aWeak == bWeak
          ? taskOrder[a.id]!.compareTo(taskOrder[b.id]!)
          : (aWeak ? -1 : 1);
    });
    return StudyEntryState._(
      remaining,
      held,
      retryLimited,
      noQuestions,
      notDue,
      available,
      buildable,
    );
  }

  List<TaskEntry> _selectStudyGroup(StudyEntryState entry, int groupSize) {
    if (!entry.canStart) return [];
    final byWord = <String, List<TaskEntry>>{};
    for (final task in entry._available) {
      if (entry._buildable.contains(task.id)) {
        (byWord[task.wordId] ??= []).add(task);
      }
    }
    final total = byWord.values.fold<int>(0, (n, tasks) => n + tasks.length);
    // Every word needs a separate group for each of its remaining senses.
    // Spread that load now, and balance the last groups instead of taking 5+1.
    final groups = max(
      (total + groupSize - 1) ~/ groupSize,
      byWord.values.map((tasks) => tasks.length).reduce(max),
    );
    final target = (total + groups - 1) ~/ groups;
    final selected = <TaskEntry>[];
    final seenWords = <String>{};
    final categoryCounts = <String, int>{};
    while (selected.length < target) {
      List<TaskEntry>? next;
      for (final tasks in byWord.values) {
        if (seenWords.contains(tasks.first.wordId)) continue;
        if (next == null) {
          next = tasks;
          continue;
        }
        final candidate = tasks.first, current = next.first;
        final candidateWeak = progress(candidate.senseId).weak;
        final currentWeak = progress(current.senseId).weak;
        final category = _wordCategory(wordForSense(candidate.senseId)!);
        final currentCategory = _wordCategory(wordForSense(current.senseId)!);
        final mustSpread = tasks.length >= groups;
        final currentMustSpread = next.length >= groups;
        if (mustSpread && !currentMustSpread ||
            mustSpread == currentMustSpread &&
                (candidateWeak && !currentWeak ||
                    candidateWeak == currentWeak &&
                        (categoryCounts[category] ?? 0) <
                            (categoryCounts[currentCategory] ?? 0))) {
          next = tasks;
        }
      }
      if (next == null) break;
      final task = next.first;
      selected.add(task);
      seenWords.add(task.wordId);
      final category = _wordCategory(wordForSense(task.senseId)!);
      categoryCounts[category] = (categoryCounts[category] ?? 0) + 1;
    }
    // Keep the existing treatment of unstarted tasks with a blocked dimension:
    // they may accompany usable work, but cannot create a teaching-only group.
    for (final task in entry._available) {
      if (selected.length >= groupSize) break;
      if (!entry._buildable.contains(task.id) && seenWords.add(task.wordId)) {
        selected.add(task);
      }
    }
    return selected;
  }

  List<TaskEntry> _extraNewGroup(int groupSize, {required bool directTest}) {
    final tasks = todayTasks();
    final room = max(0, DailyStudyLimits.maxTotal - tasks.length);
    if (room == 0) return [];
    groupSize = min(groupSize, room);
    final assigned = tasks.map((task) => task.senseId).toSet();
    final seenToday = tasks.map((task) => task.wordId).toSet();
    final inProgress = unfinishedSessions()
        .expand((session) => session.senseIds)
        .map(_resolveSenseId)
        .toSet();
    final heldWords = inProgress.map((id) => wordForSense(id)?.id).toSet();
    final unseenWords = <String>[], seenWords = <String>[];
    for (final word in _words) {
      if (heldWords.contains(word.id)) continue;
      SenseEntry? previous;
      for (final sense in word.senses.where((s) => s.hasAllDimensions)) {
        if (!assigned.contains(sense.id) &&
            !progress(sense.id).hasCompletedInitialLearning &&
            (previous == null ||
                LearningEngine.eligibleNextSense(progress(previous.id)))) {
          (seenToday.contains(word.id) ? seenWords : unseenWords).add(sense.id);
          break;
        }
        previous = sense;
      }
      if (unseenWords.length >= groupSize) break;
    }
    // Only explicit continuation reaches here. It adds one real mixed group,
    // following the same next-sense gate as the ordinary daily plan.
    final chosen = [...unseenWords, ...seenWords].take(groupSize).toList();
    return _transaction(
      () => [
        for (final id in chosen)
          _ensureTask(id, kind: directTest ? 'known' : 'new'),
      ],
    );
  }

  StudySession? createSession({
    String mode = 'mixed',
    String? senseId,
    bool directTest = false,
    bool extra = false,
  }) {
    _ensurePairingReadyForLearning();
    ensureTodayPlan();
    List<TaskEntry> selected;
    if (senseId != null) {
      if (sense(senseId) == null) return null;
      final requested = prioritizeSense(
        senseId,
        extra: extra,
        directTest: directTest,
      );
      selected = [requested];
    } else {
      final last = _meta('last_group_kind') ?? 'review';
      final preferred = mode == 'mixed'
          ? (last == 'new' ? 'review' : 'new')
          : mode;
      var entry = studyEntryState(
        mode: preferred,
        allowExhausted: extra,
        directTest: directTest,
      );
      if (!entry.canStart && mode == 'mixed') {
        entry = studyEntryState(
          mode: preferred == 'review' ? 'new' : 'review',
          allowExhausted: extra,
          directTest: directTest,
        );
      }
      final groupSize = (sharedSettings['group_size'] as num).toInt().clamp(
        1,
        10,
      );
      selected = _selectStudyGroup(entry, groupSize);
      if (selected.isEmpty &&
          extra &&
          mode != 'review' &&
          todayTasks().every((task) => task.completed)) {
        selected = _extraNewGroup(groupSize, directTest: directTest);
      }
      if (selected.isEmpty) return null;
    }
    final questionSeed = clock().microsecondsSinceEpoch;
    return _createSessionForTasks(
      selected,
      directTest: directTest,
      extra: extra,
      groupKind: senseId == null
          ? (selected.first.kind == 'review' ? 'review' : 'new')
          : null,
      targetDisclosed: senseId != null,
      targetDisclosureSource: senseId != null ? 'selected_sense' : null,
      questionSeed: questionSeed,
    );
  }

  List<QuizKind> _sessionRequiredKinds(
    String senseId, {
    required bool directTest,
    bool blindTest = false,
  }) {
    if (directTest && !blindTest) return [...QuizKind.values];
    final p = progress(senseId);
    final now = clock().toUtc();
    final required = LearningEngine.requiredKinds(
      p,
      now,
      learningDay: learningDay,
    );
    if (blindTest ||
        !p.initiallyComplete ||
        !p.weak ||
        p.requiresFullVerification ||
        LearningEngine.needsComprehensive(p, now, learningDay: learningDay)) {
      return required;
    }
    // A blocked weak ability must not keep generating a different question for
    // an auxiliary ability already independently passed today. This narrows only
    // the weak-review helper; failures, disputes and full checks stay required.
    final weak = p.weakKinds, pending = p.pendingKinds;
    return required
        .where(
          (kind) =>
              weak.contains(kind) ||
              pending.contains(kind) ||
              !p.independent[kind]!.any(
                (event) => event.learningDay == learningDay,
              ),
        )
        .toList();
  }

  /// A comprehensive check can span small groups when one ability is blocked.
  /// Its independent answers remain useful until a new failure or amendment
  /// starts another round. Keep the full required plan; carry real evidence
  /// into settlement instead of making the learner answer passed abilities again.
  Map<QuizKind, LearningEvent> _comprehensiveRoundEvidence(
    String senseId, {
    bool directTest = false,
    bool blindTest = false,
  }) {
    final p = progress(senseId);
    if (!_continuesComprehensiveRound(
      p,
      directTest: directTest,
      blindTest: blindTest,
    )) {
      return const {};
    }
    final scope = _readScope;
    final stamp =
        scope?.comprehensiveStamp ?? '$learningDay|${_learningViewStamp()}';
    if (scope != null) scope.comprehensiveStamp = stamp;
    if (_comprehensiveRoundStamp != stamp) {
      _comprehensiveRoundStamp = stamp;
      _comprehensiveRoundCache.clear();
    }
    final amendmentStamp = '$generationId|$learningDay|$contentVersion';
    if (_comprehensiveAmendmentStamp != amendmentStamp) {
      _comprehensiveAmendmentStamp = amendmentStamp;
      _comprehensiveRoundAmendments.clear();
      _comprehensiveAmendmentReferences.clear();
      final active = _activeLearningEvents();
      final answerSenses = {
        for (final event in active)
          if (event.type == 'answer')
            event.eventId: _resolveSenseId(
              event.payload['sense_id'].toString(),
            ),
      };
      for (final event in active) {
        if (event.learningDay != learningDay) continue;
        final affected = <String>{};
        if ([
          'dispute',
          'content_revision',
          'evidence_correction',
        ].contains(event.type)) {
          for (final id in stringList(
            event.payload[event.type == 'content_revision'
                ? 'affected_event_ids'
                : 'event_ids'],
          )) {
            _comprehensiveAmendmentReferences.add(id);
            final sense = answerSenses[id];
            if (sense != null) affected.add(sense);
          }
        } else if (event.type == 'content_migration') {
          affected.addAll(
            stringList(event.payload['verify_sense_ids']).map(_resolveSenseId),
          );
        }
        for (final id in affected) {
          (_comprehensiveRoundAmendments[id] ??= []).add(event);
        }
      }
    }
    final id = _resolveSenseId(senseId);
    return _comprehensiveRoundCache.putIfAbsent(id, () {
      return LearningEngine.roundEvidence([
        ...p.answers.where((e) => e.learningDay == learningDay),
        ..._comprehensiveRoundAmendments[id] ?? const <LearningEvent>[],
      ], p.effectiveOutcomes);
    });
  }

  bool _continuesComprehensiveRound(
    SenseProgress p, {
    bool directTest = false,
    bool blindTest = false,
  }) =>
      !directTest &&
      !blindTest &&
      p.initiallyComplete &&
      !p.requiresFullVerification &&
      LearningEngine.needsComprehensive(
        p,
        clock().toUtc(),
        learningDay: learningDay,
      );

  // A peer can finish an ordinary daily review as well as a comprehensive one.
  // Its settled queue needs no replay; a single check still cannot satisfy a
  // due comprehensive round or an unresolved failure/amendment.
  // A paused group can receive the peer's completion on a later learning day.
  // Match the group's original review window, while retaining any work that
  // has become due again or was invalidated after that completion.
  bool _completedRequiredReviewSince(SenseProgress p, String fromDay) =>
      !p.weak &&
      !p.pendingReview &&
      !p.due(clock().toUtc(), learningDay: learningDay) &&
      !LearningEngine.needsComprehensive(
        p,
        clock().toUtc(),
        learningDay: learningDay,
      ) &&
      p.validReviews.any((e) => p.reviewDay(e).compareTo(fromDay) >= 0);

  /// An introduction and a successful ability check are different facts.
  /// Query small retained lesson fields once per group, never whole quiz logs.
  String _lessonFingerprint(WordEntry word, SenseEntry sense) =>
      'lesson-v1:${sha256.convert(utf8.encode(jsonEncode(['lesson-v1', word.id, word.lemma, sense.pos, sense.definitionEn, sense.definitionZh])))}';

  Set<String> _previouslyTaughtSenses(Set<String> targets) {
    if (targets.isEmpty) return const {};
    final requested = targets;
    // Frozen groups retain their original identities after an equivalent
    // content migration. Query/cache the current identities, then return the
    // caller's frozen IDs so its lesson cursor can recognize the same fact.
    final resolved = {for (final id in requested) id: _resolveSenseId(id)};
    targets = resolved.values.toSet();
    final stamp = _learningViewStamp();
    if (_taughtSensesStamp != stamp) {
      _taughtSensesStamp = stamp;
      _taughtSensesCache.clear();
    }
    targets = targets
        .where((id) => !_taughtSensesCache.containsKey(id))
        .toSet();
    if (targets.isEmpty) {
      return requested
          .where((id) => _taughtSensesCache[resolved[id]] == true)
          .toSet();
    }
    final sourceIds = {
      ...targets,
      for (final entry in _senseAliasCache!.entries)
        if (targets.contains(entry.value)) entry.key,
    };
    final sourceWords = <String, WordEntry?>{};
    WordEntry? sourceWordFor(String? version, String sourceId) {
      if (version == null || version.isEmpty) return null;
      final key = jsonEncode([version, sourceId]);
      return sourceWords.containsKey(key)
          ? sourceWords[key]
          : (sourceWords[key] = _versionWordForSense(version, sourceId));
    }

    bool sameContent(String sourceId, String? version, String targetId) {
      if (version == null || version.isEmpty) return false;
      if (version == contentVersion && sourceId == targetId) return true;
      final targetWord = wordForSense(targetId), target = sense(targetId);
      final sourceWord = sourceWordFor(version, sourceId);
      final source = sourceWord?.senses
          .where((item) => item.id == sourceId)
          .firstOrNull;
      return sourceWord != null &&
          targetWord != null &&
          source != null &&
          target != null &&
          sourceWord.id == targetWord.id &&
          source.pos == target.pos &&
          source.definitionEn == target.definitionEn &&
          source.definitionZh == target.definitionZh;
    }

    final legacyQuestions = <String, List<SessionQuestion>>{};
    String questionInput(QuizQuestion question) => _canonical(
      question.toJson()
        ..remove('id')
        ..remove('audio'),
    );
    int legacyInputEvidence(String eventId, String sourceId, String targetId) {
      final word = wordForSense(targetId), target = sense(targetId);
      if (word == null ||
          target == null ||
          progress(targetId).requiresFullVerification) {
        return 0;
      }
      // Older devices could show their local word while resuming a group from
      // an unavailable edition. Its version label therefore cannot identify
      // the lesson actually read. Consult only that completed source snapshot
      // for matching semantic inputs or explicit glossary text. A rewritten
      // auxiliary question alone does not prove the meaning changed.
      final previous = legacyQuestions.putIfAbsent(eventId, () {
        final event = SessionEventStore.find(db, eventId);
        final questions = jsonMap(event?.payload['session'])['questions'];
        if (questions is! List) return [];
        return questions
            .map((item) => SessionQuestion.fromJson(jsonMap(item)))
            .toList();
      });
      final questions = previous
          .where((item) => item.senseId == sourceId)
          .toList();
      if (questions.isEmpty) return 0;
      if (questions.any((item) => item.wordId != word.id)) return -1;
      final currentInputs = target.questions.map(questionInput).toSet();
      String normalizeClause(String value) => value
          .replaceAll(RegExp(r'\s+'), '')
          .replaceFirst(RegExp(r'[。.!！?？]+$'), '');
      Set<String> clauses(String value) => value
          .split(RegExp('[;；]'))
          .map(normalizeClause)
          .where((part) => part.isNotEmpty)
          .toSet();
      final currentClauses = clauses(target.definitionZh);
      final otherMeanings = [
        for (final other in word.senses)
          if (other.id != target.id)
            (
              clauses: clauses(other.definitionZh),
              inputs: other.questions.map(questionInput).toSet(),
            ),
      ];
      int explicitCue(QuizQuestion question) {
        final prompt = RegExp(r'^用本义项目标词填空[（(]([^）)]+)[）)][：:]')
            .firstMatch(question.prompt.trim());
        final feedback = RegExp(
          '^目标词[：:]\\s*${RegExp.escape(word.lemma)}\\s*[·—]\\s*(.+)\$',
          multiLine: true,
        ).firstMatch(question.feedback);
        final cues = [prompt?.group(1), feedback?.group(1)]
            .whereType<String>()
            .map(clauses)
            .where((parts) => parts.isNotEmpty)
            .toList();
        // Match complete glossary clauses, never arbitrary Chinese substrings.
        // Extra synonymous wording or reordered clauses need not reteach the
        // same earlier concept; all new ability checks remain required.
        if (cues.isEmpty) return 0;
        final input = questionInput(question);
        if (!currentInputs.contains(input) &&
            otherMeanings.any(
              (other) =>
                  other.inputs.contains(input) &&
                  cues.any(other.clauses.containsAll),
            )) {
          // A known different sense/input is contrary evidence. Wording that
          // merely differs from today's glossary can still be synonymous;
          // treat that as unknown instead of inventing a contradiction.
          return -1;
        }
        return cues.any(currentClauses.containsAll) ? 1 : 0;
      }

      var semanticAnchor = false;
      for (final item in questions) {
        final q = item.question;
        final exact = currentInputs.contains(questionInput(q));
        final cue = explicitCue(q);
        if (cue < 0) return -1;
        // Word-only recall/listening inputs never identify a meaning. Recall
        // templates with explicit matching glossary text do provide that fact.
        semanticAnchor =
            semanticAnchor ||
            cue > 0 ||
            exact &&
                (q.kind == QuizKind.meaning && q.answer.trim().isNotEmpty ||
                    q.kind == QuizKind.listening &&
                        q.meaningAnswer?.trim().isNotEmpty == true);
      }
      return semanticAnchor ? 1 : 0;
    }

    final includedLessonEventIds = stringList(
      jsonDecode(_meta('included_event_ids') ?? '[]'),
    ).toSet();
    bool matchingLegacyInput(
      String eventId,
      String? sessionId,
      String sourceId,
      String? version,
      String targetId,
    ) {
      if (progress(targetId).requiresFullVerification) return false;
      final first = legacyInputEvidence(eventId, sourceId, targetId);
      if (first != 0) return first > 0;
      if (sessionId == null) return false;
      var matched = false;
      for (final candidate in SessionIndex.legacyCompletedLessonSnapshots(
        db,
        generationId,
        sessionId,
        sourceId,
        version,
        includedEventIds: includedLessonEventIds,
      )) {
        if (candidate == eventId) continue;
        final evidence = legacyInputEvidence(candidate, sourceId, targetId);
        // A definite different-sense input cannot be overridden by another
        // snapshot merely sharing this group's ID and word form.
        if (evidence < 0) return false;
        matched |= evidence > 0;
      }
      return matched;
    }

    final taught = <String>{};
    for (final lesson in SessionIndex.completedLessons(
      db,
      generationId,
      sourceIds,
      includedEventIds: includedLessonEventIds,
    )) {
      final targetId = _resolveSenseId(lesson.senseId);
      if (taught.contains(targetId)) continue;
      final word = wordForSense(targetId), target = sense(targetId);
      final fingerprint = lesson.fingerprint;
      final matches = fingerprint != null
          ? word != null &&
                target != null &&
                fingerprint == _lessonFingerprint(word, target)
          : sameContent(lesson.senseId, lesson.contentVersion, targetId) ||
                sourceWordFor(lesson.contentVersion, lesson.senseId) == null &&
                    matchingLegacyInput(
                      lesson.eventId,
                      lesson.sessionId,
                      lesson.senseId,
                      lesson.contentVersion,
                      targetId,
                    );
      if (matches) {
        taught.add(targetId);
      }
    }
    // A successful blind initial check can finish the initial route without a
    // lesson. A corrected question must not force that learner into first study.
    for (final targetId in targets.difference(taught)) {
      final p = progress(targetId);
      if (!p.hasCompletedInitialLearning) continue;
      final passedSameContent = <String>{};
      for (final answer in p.answers) {
        if (LearningEngine.responseOutcome(answer.payload) !=
                AnswerOutcome.independent ||
            answer.payload['word_id'] != p.wordId ||
            answer.payload['hinted'] == true ||
            answer.payload['target_disclosed'] == true ||
            answer.payload['spacing_helper'] == true) {
          continue;
        }
        if (sameContent(
          answer.payload['sense_id'].toString(),
          answer.payload['content_version'] as String?,
          targetId,
        )) {
          final kind = answer.payload['kind'];
          if (QuizKind.values.any((value) => value.name == kind)) {
            passedSameContent.add(kind as String);
          }
        }
      }
      if (passedSameContent.length == QuizKind.values.length) {
        taught.add(targetId);
      }
    }
    for (final id in targets) {
      _taughtSensesCache[id] = taught.contains(id);
    }
    return requested
        .where((id) => _taughtSensesCache[resolved[id]] == true)
        .toSet();
  }

  StudySession? _createSessionForTasks(
    List<TaskEntry> selected, {
    bool directTest = false,
    bool extra = false,
    bool blindTest = false,
    String? groupKind,
    bool targetDisclosed = false,
    String? targetDisclosureSource,
    int? questionSeed,
  }) {
    final stateFor = _retryStatesForCurrentPrefix();
    final questions = <SessionQuestion>[];
    final lessons = <String>[];
    final suspended = <String>[];
    final requiredBySense = <String, List<QuizKind>>{};
    final taught = directTest
        ? const <String>{}
        : _previouslyTaughtSenses(selected.map((task) => task.senseId).toSet());
    for (final task in selected) {
      final s = sense(task.senseId)!;
      final p = progress(s.id);
      final usedContexts = <String>[];
      if (!directTest && !p.initiallyComplete && !taught.contains(s.id)) {
        lessons.add(s.id);
      }
      final required = _sessionRequiredKinds(
        s.id,
        directTest: directTest,
        blindTest: blindTest,
      );
      requiredBySense[s.id] = required;
      final carried = _comprehensiveRoundEvidence(
        s.id,
        directTest: directTest,
        blindTest: blindTest,
      );
      for (final kind in required) {
        if (carried.containsKey(kind)) continue;
        final state = stateFor(s.id, kind);
        if (state.automaticExhausted && !extra) {
          suspended.add('${s.id}|${kind.name}');
          continue;
        }
        if (!blindTest && state.needsTeaching && !lessons.contains(s.id)) {
          lessons.add(s.id);
        }
        final question = blindTest
            ? _chooseBlindQuestion(s, kind, p, usedContexts)
            : LearningEngine.chooseQuestion(s, kind, p, learningDay);
        if (question != null) {
          questions.add(
            SessionQuestion(
              senseId: s.id,
              wordId: task.wordId,
              question: question,
              retry: p.answers.any(
                (e) =>
                    e.learningDay == learningDay &&
                    e.payload['kind'] == kind.name,
              ),
            ),
          );
        } else {
          suspended.add('${s.id}|${kind.name}');
        }
      }
    }
    if (questions.isEmpty && lessons.isEmpty) return null;
    final session = StudySession(
      id: _id('session'),
      generationId: generationId,
      learningDay: learningDay,
      senseIds: selected.map((t) => t.senseId).toList(),
      lessonSenseIds: lessons,
      questions: LearningEngine.orderQuestions(
        questions,
        seed: questionSeed ?? clock().microsecondsSinceEpoch,
        independentRoundOrder: blindTest,
        priorityKindsBySense: {
          for (final task in selected)
            if (!directTest)
              task.senseId: {
                ...progress(task.senseId).pendingKinds,
                ...progress(task.senseId).weakKinds,
              }.toList(),
        },
      ),
      directTest: directTest,
      blindTest: blindTest,
      targetDisclosed: targetDisclosed,
      targetDisclosureSource: targetDisclosureSource,
      manualContinuation: extra,
      contentVersion: contentVersion,
      stage: lessons.isEmpty ? SessionStage.quiz : SessionStage.teaching,
      suspended: suspended,
      requiredKindsBySense: requiredBySense,
      reviewSenseIds: selected
          .where(
            (t) => t.kind == 'review' || progress(t.senseId).initiallyComplete,
          )
          .map((t) => t.senseId)
          .toList(),
    );
    _transaction(() {
      if (groupKind != null) _setMeta('last_group_kind', groupKind);
      for (final task in selected) {
        if (directTest &&
            !progress(task.senseId).initiallyComplete &&
            task.kind != 'remedial') {
          task.kind = 'known';
        }
        task.started = true;
        _upsertTask(task);
        _append('task_updated', {'task': task.toJson()});
      }
      _persistSession(session);
      if (targetDisclosed) {
        for (final task in selected) {
          _append('hint_revealed', {
            'session_id': session.id,
            'word_id': task.wordId,
            'sense_id': task.senseId,
            'reason': targetDisclosureSource ?? 'selected_target',
          });
        }
      }
      _append('session_saved', {'session': session.toJson()});
    }, preservePreparedView: true);
    return session;
  }

  void advanceTeaching(StudySession session) {
    _ensurePairingReadyForLearning();
    _ensureSessionCurrent(session);
    if (session.stage != SessionStage.teaching ||
        _sessionWasCancelled(session)) {
      return;
    }
    if (reconcileSessionContent(session)) {
      saveSession(session, sync: true);
      return;
    }
    final senseId = session.currentLesson;
    if (senseId != null) {
      final displayedWord = displayWordForSessionSense(session, senseId);
      final displayedSense = displayedWord?.senses
          .where((sense) => sense.id == senseId)
          .firstOrNull;
      if (displayedWord == null || displayedSense == null) {
        throw StateError('这次学习所需内容版本缺失，请先导入完整内容');
      }
      // Record what this device actually displayed, including a local fallback
      // for a remote edition it does not own. A version label is not that fact.
      session.completedLessonFingerprints[senseId] = _lessonFingerprint(
        displayedWord,
        displayedSense,
      );
    }
    _transaction(() {
      if (senseId != null) {
        for (final kind in QuizKind.values) {
          final state = retryState(senseId, kind);
          final directRemedial =
              session.directTest &&
              !session.reviewSenseIds.contains(senseId) &&
              state.consecutiveFailures.isNotEmpty &&
              state.remedialCompleted == null;
          if (state.needsTeaching || directRemedial) {
            _append('remedial_completed', {
              'session_id': session.id,
              'sense_id': senseId,
              'word_id': wordForSense(senseId)!.id,
              'kind': kind.name,
              'reason': state.needsTeaching
                  ? 'consecutive_errors'
                  : 'direct_test',
              'trigger_failure_ids': state.consecutiveFailures
                  .map((e) => e.eventId)
                  .toList(),
            });
          }
        }
      }
      session.lessonIndex++;
      if (session.lessonIndex >= session.lessonSenseIds.length) {
        _skipExhaustedRetests(session);
        session.stage = session.index >= session.questions.length
            ? SessionStage.result
            : SessionStage.quiz;
      }
      _writeStudyTransition(session);
    }, preservePreparedView: true);
  }

  void markHint(StudySession session) {
    _ensurePairingReadyForLearning();
    _ensureSessionCurrent(session);
    session.hinted = true;
    final current = session.currentQuestion;
    if (current != null) {
      session.revealedAt[current.senseId] = session.attempts.length;
    }
    _transaction(() {
      if (current != null) {
        final exposure = _append('hint_revealed', {
          'word_id': current.wordId,
          'sense_id': current.senseId,
          'question_id': current.question.id,
          'question_position': session.index,
          'session_id': session.id,
        });
        session.revealedAtEventIds[current.senseId] = exposure.eventId;
      }
      _persistSession(session);
    }, preservePreparedView: true);
  }

  void registerLookup(String wordId) {
    registerLookups([wordId]);
  }

  void registerLookups(Iterable<String> wordIds) {
    final shown = wordIds.where((id) => word(id) != null).toSet();
    if (shown.isEmpty) return;
    _transaction(() {
      for (final id in shown) {
        _append('lookup_revealed', {'word_id': id});
      }
    }, preservePreparedView: true);
  }

  /// Called only after starting the target word's audio succeeds. This is the
  /// listening question's input, never evidence that the learner heard it all.
  void markListeningPlayed(
    StudySession session, {
    String? audioPath,
    String? audioAccent,
  }) {
    _reconcileBeforeInput(session);
    if (session.generationId != generationId ||
        session.stage != SessionStage.quiz ||
        session.currentQuestion?.question.kind != QuizKind.listening) {
      throw StateError('当前没有可播放的听音题');
    }
    final current = session.currentQuestion!;
    final word = listeningWordForSessionSense(session, current.senseId);
    final sense = word?.senses
        .where((sense) => sense.id == current.senseId)
        .firstOrNull;
    final preferredAccent = localSettings['accent'] == 'uk' ? 'uk' : 'us';
    final actual =
        audioPath ??
        (word != null && sense != null
            ? _senseWordAudio(word, sense, preferredAccent)
            : null);
    // The callback reports the file actually started. Derive its accent from
    // that path, rather than a preference which could change during playback.
    final accent = (audioAccent == 'us' || audioAccent == 'uk')
        ? audioAccent!
        : actual == null
        ? preferredAccent
        : RegExp(r'(?:^|/)audio/(us|uk)/').firstMatch(actual)?.group(1) ??
              preferredAccent;
    final response =
        session.listeningResponses[session.listeningResponseKey] ??=
            ListeningResponse();
    if (!response.playbackStarted && actual != null) {
      response.wordAudioPath = actual;
      response.wordAudioSha256 = _audioDigest(actual);
      response.wordAudioAccent = accent;
    }
    session.playedListeningQuestions.add(current.question.id);
    response.playbackStarted = true;
    saveSession(session, sync: true);
  }

  void lockListeningAnswer(
    StudySession session,
    String answer, {
    bool skip = false,
  }) {
    _reconcileBeforeInput(session);
    if (session.generationId != generationId ||
        session.stage != SessionStage.quiz ||
        session.currentQuestion?.question.kind != QuizKind.listening) {
      throw StateError('当前没有可锁定的听辨题');
    }
    _mergeListeningResponses(session, _sessionEvents(session));
    final response = session.listeningResponse;
    if (response?.playbackStarted != true) {
      throw StateError('请先播放单词，再锁定英语答案');
    }
    if (response!.lockedAnswer != null) {
      if (response.lockedAnswer != answer) throw StateError('英语答案已锁定，不能改写');
      return;
    }
    if (answer.trim().isEmpty && !skip) throw StateError('先填写英语答案');
    response.lockedAnswer = answer;
    session.draft = answer;
    session.meaningDraft = '';
    saveSession(session, sync: true);
  }

  void markListeningContextPlayed(StudySession session) {
    _reconcileBeforeInput(session);
    if (session.generationId != generationId ||
        session.stage != SessionStage.quiz ||
        session.currentQuestion?.question.kind != QuizKind.listening) {
      throw StateError('当前没有可播放的听辨例句');
    }
    _mergeListeningResponses(session, _sessionEvents(session));
    final response = session.listeningResponse;
    if (response?.lockedAnswer == null) throw StateError('先锁定英语答案，再播放句子');
    response!.contextPlaybackStarted = true;
    saveSession(session, sync: true);
  }

  AttemptResult skipListeningAnswer(
    StudySession session, {
    bool deferPlan = false,
  }) {
    if (session.listeningResponse?.lockedAnswer == null) {
      lockListeningAnswer(session, '', skip: true);
    }
    return submit(
      session,
      session.listeningResponse!.lockedAnswer!,
      listeningSkipped: true,
      deferPlan: deferPlan,
    );
  }

  AttemptResult submit(
    StudySession session,
    String answer, {
    bool hinted = false,
    bool disputed = false,
    bool listeningSkipped = false,
    String? meaningAnswer,
    bool deferPlan = false,
  }) {
    _reconcileBeforeInput(session);
    if (session.generationId != generationId) {
      throw StateError('此学习组属于旧恢复代次，请返回首页');
    }
    if (session.stage != SessionStage.quiz || session.currentQuestion == null) {
      throw StateError('当前没有可提交题目');
    }
    final current = session.currentQuestion!;
    final q = current.question;
    final spacingHelper =
        current.spacingHelper ||
        session.spacingHelperSenseIds.contains(current.senseId);
    if (q.kind == QuizKind.listening) {
      _mergeListeningResponses(session, _sessionEvents(session));
      final response = session.listeningResponse;
      if (!disputed) {
        if (response?.playbackStarted != true ||
            response?.lockedAnswer == null) {
          throw StateError('请先播放单词并锁定英语答案');
        }
        if (answer != response!.lockedAnswer && !response.conflict) {
          throw StateError('英语答案已锁定，不能改写');
        }
        if (!listeningSkipped && !response.contextPlaybackStarted) {
          throw StateError('请先播放句子，再选择含义并提交');
        }
        if (answer.trim().isNotEmpty &&
            q.meaningAnswer != null &&
            !listeningSkipped &&
            (meaningAnswer == null || meaningAnswer.trim().isEmpty)) {
          throw StateError('请选择语境含义');
        }
      }
      // A dispute is allowed before playback/locking but cannot create a pass.
      // Once locked, even dispute records retain the original English response.
      answer = response?.lockedAnswer ?? answer;
      disputed |= response?.conflict == true;
    }
    final p = progress(current.senseId);
    final isRetest =
        current.retry ||
        p.answers.any(
          (event) =>
              event.learningDay == learningDay &&
              event.payload['kind'] == q.kind.name,
        );
    // Use the exact saved answer identity as the causal cutoff, including when
    // another device has an event at the same UTC instant.
    final answerId = _id('e-$deviceId');
    final answerUtc = clock().toUtc();
    final mixedCheck =
        !session.targetDisclosed &&
        session.questions.map((item) => item.wordId).toSet().length >= 4;
    final answerBoundary = LearningEvent(
      eventId: answerId,
      deviceId: deviceId,
      deviceSeq: int.parse(_meta('device_seq') ?? '0') + 1,
      generationId: generationId,
      type: 'answer',
      learningDay: learningDay,
      utc: answerUtc,
      payload: {
        'session_id': session.id,
        'question_id': q.id,
        'kind': q.kind.name,
        'blind_test': session.blindTest,
        'word_id': current.wordId,
        'sense_id': current.senseId,
        'feedback_revealed': false,
        'scoring_version': 6,
        'question_position': session.index,
        'mixed_check': mixedCheck,
      },
    );
    // Presentation order is the application's responsibility. Previous feedback
    // or a lookup in another question cannot turn this correct response into a
    // failed independent attempt. Initial blind probes still protect disclosure.
    final contaminated =
        session.targetDisclosed ||
        session.blindTest &&
            LearningEngine.contaminatedAnswerIds(
              [..._activeLearningEvents(), answerBoundary],
              asOf: answerUtc,
              availableSenseIds: _availableSenseIds,
            ).contains(answerId);
    final originalOutcome = LearningEngine.evaluate(
      q,
      listeningSkipped ? '' : answer,
      hinted:
          hinted ||
          spacingHelper ||
          session.hinted ||
          contaminated ||
          session.listeningResponse?.legacyExposed == true,
      disputed: disputed,
      meaningAnswer: meaningAnswer,
      wordAudioAccent: session.listeningResponse?.wordAudioAccent,
    );
    final correctness = LearningEngine.correctness(
      q,
      listeningSkipped ? '' : answer,
      meaningAnswer: meaningAnswer,
      wordAudioAccent: session.listeningResponse?.wordAudioAccent,
    );
    final sourceWord = wordForSessionSense(session, current.senseId);
    final targetSense = sense(current.senseId);
    final targetWord = wordForSense(current.senseId);
    final stale =
        targetWord == null ||
        targetSense == null ||
        _answerNeedsContentReview(
          {
            'content_version': _sessionContentVersion(session),
            if (current.gradingContentVersion != null)
              'grading_content_version': current.gradingContentVersion,
            'sense_id': current.senseId,
            'question_id': q.id,
            'question_version': q.version,
            'kind': q.kind.name,
            'raw_answer': answer,
            'meaning_answer': meaningAnswer,
            if (listeningSkipped) 'listening_skipped': true,
            'listening_response': session.listeningResponse?.toJson(),
          },
          targetWord,
          targetSense,
          sourceWord: sourceWord,
          sourceQuestion: q,
        );
    final outcome = stale ? AnswerOutcome.disputed : originalOutcome;
    final retryBefore = retryState(current.senseId, q.kind);
    final automaticRetest =
        isRetest &&
        !session.manualContinuation &&
        retryBefore.remedialCompleted != null &&
        !retryBefore.needsTeaching;
    final resolvedFailures = outcome == AnswerOutcome.independent
        ? p.failures[q.kind]!
              .where((e) => p.unresolvedFailureIds.contains(e.eventId))
              .toList()
        : <LearningEvent>[];
    final resolves = resolvedFailures.map((event) => event.eventId).toList();
    final recovered = resolvedFailures.any(
      (event) => event.learningDay == answerBoundary.learningDay,
    );
    final preparedBeforeAnswer = learningViewIsCurrent;
    final progressBeforeAnswer = _projection;
    final proofsBeforeAnswer = _taskCompletionCache;
    final outcomesBeforeAnswer = _taskOutcomeCache;
    final prefixBeforeAnswer = _projectionEventUpperUtc;
    final localSeqBeforeAnswer = _projectionLocalUpperSeq;
    final remoteBeforeAnswer = _projectionRemoteUpperEvent;
    late AttemptResult result;
    void extendPreparedAnswerIfSafe() {
      if (_writeStartedWithCurrentProjection &&
          preparedBeforeAnswer &&
          progressBeforeAnswer != null &&
          proofsBeforeAnswer != null &&
          identical(outcomesBeforeAnswer, _taskOutcomeCache) &&
          answerBoundary.deviceSeq > localSeqBeforeAnswer &&
          (prefixBeforeAnswer == null ||
              !answerUtc.isBefore(prefixBeforeAnswer)) &&
          (remoteBeforeAnswer == null ||
              LearningEngine.compareEvents(answerBoundary, remoteBeforeAnswer) >
                  0)) {
        _extendPreparedAnswer(
          answerId: result.eventId,
          sessionId: session.id,
          senseId: result.senseId,
          blindTest: session.blindTest,
          beforeProgress: progressBeforeAnswer,
          beforeProofs: proofsBeforeAnswer,
          beforeOutcomes: outcomesBeforeAnswer,
        );
      }
    }

    _transaction(() {
      // Resolve task presentation while its evidence is still warm. Looking it
      // up after appending the answer used to rebuild all progress synchronously
      // inside the save transaction, then invalidate that result again below.
      final task = session.spacingHelperSenseIds.contains(current.senseId)
          ? null
          : targetSense == null
          ? _taskById('$generationId|${session.learningDay}|${current.senseId}')
          : _ensureTask(current.senseId, taskDay: session.learningDay);
      final event = _append(
        'answer',
        {
          'session_id': session.id,
          'original_task_id':
              '$generationId|${session.learningDay}|${current.senseId}',
          'word_id': current.wordId,
          'sense_id': current.senseId,
          'question_id': q.id,
          'question_version': q.version,
          'question_position': session.index,
          'content_version': _sessionContentVersion(session),
          if (current.gradingContentVersion != null)
            'grading_content_version': current.gradingContentVersion,
          if (stale) 'stale_content': true,
          if (stale) 'original_outcome': originalOutcome.name,
          'scoring_version': 6,
          'kind': q.kind.name,
          'raw_answer': answer,
          'meaning_answer': meaningAnswer,
          if (q.kind == QuizKind.listening) ...{
            'listening_protocol_version': 1,
            'listening_response_key': session.listeningResponseKey,
            'listening_response': session.listeningResponse?.toJson(),
            if (listeningSkipped) 'listening_skipped': true,
          },
          'outcome': outcome.name,
          'correctness': correctness.name,
          'mixed_check': mixedCheck,
          if (spacingHelper) 'spacing_helper': true,
          'hinted':
              hinted ||
              spacingHelper ||
              session.hinted ||
              session.listeningResponse?.legacyExposed == true,
          'answer_contaminated': contaminated,
          'target_disclosed': session.targetDisclosed,
          if (session.targetDisclosureSource != null)
            'target_disclosure_source': session.targetDisclosureSource,
          'blind_test': session.blindTest,
          'feedback_revealed': !session.blindTest,
          'retry': isRetest,
          'manual_continuation': session.manualContinuation,
          'automatic_retest': automaticRetest,
          'remedial_event_id': automaticRetest
              ? retryBefore.remedialCompleted!.eventId
              : null,
          'resolves_failure_ids': resolves,
          'resolves_dispute_ids': outcome == AnswerOutcome.independent
              ? p.answers
                    .where(
                      (e) =>
                          p.disputedIds.contains(e.eventId) &&
                          e.payload['kind'] == q.kind.name,
                    )
                    .map((e) => e.eventId)
                    .toList()
              : <String>[],
          'recovered': recovered,
        },
        eventId: answerId,
        utc: answerUtc,
      );
      result = AttemptResult(
        eventId: event.eventId,
        senseId: current.senseId,
        questionId: q.id,
        rawAnswer: answer,
        outcome: outcome,
        recovered: recovered,
        feedback: stale
            ? '此题来自已修订的内容，作答已保留；请按新版题目复核。${q.feedback}'
            : q.feedback,
      );
      session.attempts.add(result);
      session.lastAttempt = result;
      if (!session.blindTest) {
        session.revealedAt[current.senseId] = session.attempts.length;
        session.revealedAtEventIds[current.senseId] = event.eventId;
        session.stage = SessionStage.feedback;
        session.draft = answer;
      }
      if (task != null &&
          session.directTest &&
          !p.initiallyComplete &&
          outcome != AnswerOutcome.independent) {
        task.kind = 'remedial';
        _upsertTask(task);
        _append('task_updated', {'task': task.toJson()});
      }
      if (session.blindTest) {
        if (outcome != AnswerOutcome.independent) {
          final key = '${current.senseId}|${q.kind.name}';
          if (!session.suspended.contains(key)) session.suspended.add(key);
        }
        session.index++;
        session.draft = '';
        session.meaningDraft = '';
        session.hinted = false;
        reconcileSessionContent(session);
        if (session.currentQuestion == null) {
          session.stage = SessionStage.result;
          // The last blind answer is saved in this transaction too. Extend its
          // exact evidence before result/task settlement; otherwise settlement
          // synchronously replays the entire history on the submission thread.
          extendPreparedAnswerIfSafe();
          _finishSession(session);
          for (final senseId in session.senseIds) {
            _append('feedback_revealed', {
              'session_id': session.id,
              'sense_id': senseId,
              'word_id': wordForSessionSense(session, senseId)!.id,
              'reason': 'blind_test_result',
            });
          }
        }
      }
      _persistSession(session);
      _append('session_saved', {'session': session.toJson()});
    }, finishPrepared: extendPreparedAnswerIfSafe);
    // Failed confirmations consume new-learning slots immediately; successful
    // partial answers must not expand the plan before a sense is confirmed.
    // Replan after the save commits, without nesting its SQLite transactions.
    if (session.blindTest &&
        (result.outcome != AnswerOutcome.independent ||
            session.stage == SessionStage.result)) {
      if (deferPlan) {
        _deferredLearningPlan = true;
      } else {
        ensureTodayPlan();
      }
    }
    return result;
  }

  void _extendPreparedAnswer({
    required String answerId,
    required String sessionId,
    required String senseId,
    required bool blindTest,
    required Map<String, SenseProgress> beforeProgress,
    required Map<String, List<Map<String, dynamic>>> beforeProofs,
    required Map<String, AnswerOutcome> beforeOutcomes,
  }) {
    final stamp = _learningViewStamp();
    final targetId = _resolveSenseId(senseId);
    final lookup = _learningEvidence();
    final answer = lookup.byId[answerId];
    if (answer == null) return;
    final group = lookup.bySession[sessionId] ?? const <LearningEvent>[];
    final responseKey = answer.payload['listening_response_key'];
    if (responseKey != null &&
        group.any(
          (e) =>
              e.type == 'answer' &&
              e.eventId != answer.eventId &&
              e.generationId == answer.generationId &&
              e.payload['session_id'] == sessionId &&
              e.payload['listening_response_key'] == responseKey,
        )) {
      return;
    }
    final localEvidence = <LearningEvent>[
      answer,
      ...lookup.amendments[answer.eventId] ?? const <LearningEvent>[],
    ];
    for (final e in group) {
      if (e.type == 'session_saved') {
        final saved = jsonMap(e.payload['session']);
        if (e.generationId == answer.generationId && saved['id'] == sessionId) {
          if (!blindTest && saved['blind_test'] == true) return;
          localEvidence.add(e);
        }
      } else if (e.type == 'hint_revealed' &&
          e.generationId == answer.generationId &&
          e.payload['session_id'] == sessionId) {
        localEvidence.add(e);
      }
    }
    // Version 6 ordinary answers ignore other-question exposure. Exact hints,
    // this group's complete listening locks and explicit amendments still use
    // the same pure engine as a full replay.
    final outcomes = <String, AnswerOutcome>{
      ...beforeOutcomes,
      ..._effectiveAnswerOutcomes(
        localEvidence,
        // The blind submission just assessed its complete causal prefix. A
        // session-only exposure replay would omit intervening other-word
        // answers and could falsely downgrade that result. Locks and explicit
        // amendments still use the original engine below.
        reassessExposure: !blindTest,
        asOf: clock().toUtc(),
      ),
    };
    final targetSense = sense(targetId);
    final targetWord = wordForSense(targetId);
    if (targetSense == null || targetWord == null) return;
    final relevant = <LearningEvent>[
      ...lookup.migrations,
      ..._senseLearningEvidence(
        lookup,
        targetId,
      ).where((e) => const ['answer', 'review_completed'].contains(e.type)),
    ];
    final changed = LearningEngine.project(
      [
        WordEntry(
          id: targetWord.id,
          lemma: targetWord.lemma,
          senses: [targetSense],
        ),
      ],
      relevant,
      generationId,
      includedIds: stringList(jsonDecode(_meta('included_event_ids') ?? '[]'))
          .toSet(),
      includeUntouched: false,
      asOf: clock().toUtc(),
      answerOutcomes: outcomes,
      availableSenseIds: _availableSenseIds,
      compatibleVerificationEvidenceIds: _compatibleVerificationEvidenceIds(
        relevant,
        outcomes,
      ),
    );
    final progress = changed[targetId];
    if (progress == null) return;
    final proofs = <String, List<Map<String, dynamic>>>{...beforeProofs};
    final original = (answer.payload['original_task_id'] ?? '')
        .toString()
        .split('|');
    for (final day in {
      answer.learningDay,
      if (original.length == 3) original[1],
    }) {
      final key = '$generationId|$day|$targetId';
      final evidence = progress.answers.where((e) {
        final task = (e.payload['original_task_id'] ?? '').toString().split(
          '|',
        );
        return e.learningDay == day || task.length == 3 && task[1] == day;
      }).toList();
      proofs[key] = [
        ...?beforeProofs[key]?.where((proof) => proof['day_answers'] != true),
        _completionProof(
          QuizKind.values.map((kind) => kind.name),
          evidence.map((e) => e.eventId),
          {for (final e in evidence) e.eventId: e.payload['kind'].toString()},
          outcomes,
          dayAnswers: true,
        )!,
      ];
    }
    if (stamp != _learningViewStamp()) return;
    _projection = {...beforeProgress, ...changed};
    _taskOutcomeCache = outcomes;
    _taskCompletionCache = proofs;
    _taskCompletionGeneration = generationId;
    _projectionEventUpperUtc = lookup.upperUtc;
    _projectionLocalUpperSeq = lookup.localUpperSeq;
    _advanceIndexedProjection(
      stamp,
      progress: changed,
      proofs: {
        for (final day in {
          answer.learningDay,
          if (original.length == 3) original[1],
        })
          '$generationId|$day|$targetId':
              proofs['$generationId|$day|$targetId']!,
      },
    );
  }

  void _skipExhaustedRetests(StudySession session) {
    while (session.currentQuestion != null) {
      final current = session.currentQuestion!;
      if (sense(current.senseId)?.hasAllDimensions != true) {
        session.index++;
        continue;
      }
      if (_initialQuestionAlreadySatisfied(session, current) ||
          _reviewQuestionAlreadySatisfied(session, current)) {
        session.index++;
        continue;
      }
      if (session.manualContinuation) break;
      if (current.retry &&
          !current.spacingHelper &&
          !session.spacingHelperSenseIds.contains(current.senseId)) {
        final latest = session.attempts
            .where(
              (attempt) =>
                  attempt.senseId == current.senseId &&
                  session.questions.any(
                    (question) =>
                        question.question.id == attempt.questionId &&
                        question.question.kind == current.question.kind,
                  ),
            )
            .lastOrNull;
        if (latest?.outcome == AnswerOutcome.hinted &&
            progress(current.senseId).effectiveOutcomes[latest!.eventId] ==
                AnswerOutcome.independent) {
          final original = answerById(latest.eventId)?.payload;
          if (original != null &&
              original['scoring_version'] == 5 &&
              LearningEngine.responseOutcome(original) ==
                  AnswerOutcome.independent) {
            // This dimension already has a valid pass from this group. Skip
            // only an unstarted retry derived from the old interval defect;
            // preserve its frozen position and every immutable answer.
            session.index++;
            continue;
          }
        }
      }
      if (!retryState(
        current.senseId,
        current.question.kind,
      ).automaticExhausted) {
        break;
      }
      final key = '${current.senseId}|${current.question.kind.name}';
      if (!session.suspended.contains(key)) session.suspended.add(key);
      session.index++;
    }
  }

  void advanceFeedback(StudySession session) {
    _ensurePairingReadyForLearning();
    _ensureSessionCurrent(session);
    if (reconcileSessionContent(session)) {
      saveSession(session, sync: true);
      return;
    }
    if (session.stage != SessionStage.feedback) return;
    final current = session.currentQuestion!;
    final attempt = session.lastAttempt!;
    if (sense(current.senseId) == null) {
      final key = '${current.senseId}|${current.question.kind.name}';
      if (!session.suspended.contains(key)) session.suspended.add(key);
      session.index++;
      session.stage = SessionStage.quiz;
      session.draft = '';
      session.meaningDraft = '';
      reconcileSessionContent(session);
      saveSession(session, sync: true);
      return;
    }
    final effectiveOutcome =
        progress(current.senseId).effectiveOutcomes[attempt.eventId] ??
        attempt.outcome;
    if (effectiveOutcome != AnswerOutcome.independent &&
        !_initialQuestionAlreadySatisfied(session, current) &&
        !current.spacingHelper &&
        !session.spacingHelperSenseIds.contains(current.senseId)) {
      final key = '${current.senseId}|${current.question.kind.name}';
      final state = retryState(current.senseId, current.question.kind);
      final allowed = !state.automaticExhausted || session.manualContinuation;
      final next = LearningEngine.chooseQuestion(
        sense(current.senseId)!,
        current.question.kind,
        progress(current.senseId),
        learningDay,
        retry: true,
      );
      if (!session.blindTest && next != null && allowed) {
        session.questions.add(
          SessionQuestion(
            senseId: current.senseId,
            wordId: current.wordId,
            question: next,
            retry: true,
          ),
        );
        session.retryCounts[key] = (session.retryCounts[key] ?? 0) + 1;
      } else if (!session.suspended.contains(key)) {
        session.suspended.add(key);
      }
      if (!session.blindTest &&
          allowed &&
          (state.needsTeaching ||
              (session.directTest &&
                  !session.reviewSenseIds.contains(current.senseId))) &&
          !session.lessonSenseIds
              .skip(session.lessonIndex)
              .contains(current.senseId)) {
        session.lessonSenseIds.add(current.senseId);
        session.stage = SessionStage.teaching;
      }
    }
    session.index++;
    session.draft = '';
    session.meaningDraft = '';
    session.hinted = false;
    if (session.stage != SessionStage.teaching) {
      _skipExhaustedRetests(session);
      session.stage = session.index < session.questions.length
          ? SessionStage.quiz
          : SessionStage.result;
    }
    _saveStudyTransition(session);
  }

  void _saveStudyTransition(StudySession session) {
    final retainSettlement =
        !session.blindTest &&
        session.stage == SessionStage.result &&
        learningViewIsCurrent &&
        sessionIsCurrent(session);
    final beforeProgress = _projection;
    final beforeOutcomes = _taskOutcomeCache;
    final beforeEvents = _learningEventCache;
    final settlementEvents = <LearningEvent>[];
    final beforeContent = contentVersion;
    final beforeUpperUtc = _projectionEventUpperUtc;
    final beforeRemote = _projectionRemoteUpperEvent;
    final beforeLocalSeq = _projectionLocalUpperSeq;
    var unchangedLocks = false;
    _transaction(
      () {
        unchangedLocks = _writeStudyTransition(
          session,
          settlementEvents: settlementEvents,
          checkLocks: retainSettlement,
        );
      },
      preservePreparedView: true,
      finishPrepared: () {
        if (retainSettlement &&
            unchangedLocks &&
            beforeProgress != null &&
            beforeEvents != null) {
          _retainPreparedSettlement(
            session,
            beforeProgress,
            beforeOutcomes,
            beforeEvents,
            settlementEvents,
            beforeContent,
            beforeUpperUtc,
            beforeRemote,
            beforeLocalSeq,
          );
        }
      },
    );
  }

  /// Caller owns the transaction, including any teaching/retry changes.
  bool _writeStudyTransition(
    StudySession session, {
    List<LearningEvent>? settlementEvents,
    bool checkLocks = false,
  }) {
    if (session.stage == SessionStage.result && _sessionWasCancelled(session)) {
      return false;
    }
    if (session.stage == SessionStage.result) {
      _finishSession(session, settlementEvents: settlementEvents);
    }
    _persistSession(session);
    final unchangedLocks =
        checkLocks &&
        _sessionLocksPreservePastEvidence(
          session.generationId,
          session.toJson(),
        );
    final event = _append('session_saved', {'session': session.toJson()});
    settlementEvents?.add(event);
    return unchangedLocks;
  }

  /// Closing an ordinary group writes task/review proofs, not new answers.
  /// Keep its already evaluated answer prefix and reproject only its senses.
  /// Task-proof reconstruction stays on the original shared implementation.
  void _retainPreparedSettlement(
    StudySession session,
    Map<String, SenseProgress> beforeProgress,
    Map<String, AnswerOutcome> beforeOutcomes,
    List<LearningEvent> beforeEvents,
    List<LearningEvent> added,
    String? beforeContent,
    DateTime? beforeUpperUtc,
    LearningEvent? beforeRemote,
    int beforeLocalSeq,
  ) {
    if (session.blindTest ||
        session.stage != SessionStage.result ||
        session.generationId != generationId ||
        beforeContent != contentVersion ||
        !sessionIsCurrent(session) ||
        !identical(beforeEvents, _learningEventCache) ||
        added.isEmpty ||
        !identical(beforeOutcomes, _taskOutcomeCache)) {
      return;
    }
    var lastSeq = beforeLocalSeq;
    for (final event in added) {
      if (event.deviceId != deviceId ||
          event.generationId != session.generationId ||
          event.deviceSeq <= lastSeq ||
          beforeUpperUtc != null && event.utc.isBefore(beforeUpperUtc) ||
          beforeRemote != null &&
              LearningEngine.compareEvents(event, beforeRemote) <= 0) {
        return;
      }
      lastSeq = event.deviceSeq;
      if (event.type == 'session_saved') {
        final saved = jsonMap(event.payload['session']);
        if (saved['id'] != session.id ||
            saved['stage'] != SessionStage.result.name ||
            saved['blind_test'] == true) {
          return;
        }
      } else if (event.type == 'task_updated') {
        if (jsonMap(event.payload['completion'])['session_id'] != session.id) {
          return;
        }
      } else if (event.type != 'review_completed' ||
          event.payload['session_id'] != session.id) {
        return;
      }
    }
    final stamp = _learningViewStamp();
    final lookup = _learningEvidence();
    final targetSenses = session.senseIds.map(_resolveSenseId).toSet();
    final words = <WordEntry>[];
    final relevant = <String, LearningEvent>{
      for (final event in lookup.migrations) event.eventId: event,
    };
    for (final id in targetSenses) {
      final target = sense(id), word = wordForSense(id);
      if (target == null || word == null) return;
      words.add(WordEntry(id: word.id, lemma: word.lemma, senses: [target]));
      for (final event in _senseLearningEvidence(lookup, id)) {
        if (const ['answer', 'review_completed'].contains(event.type)) {
          relevant[event.eventId] = event;
        }
      }
    }
    final relevantEvents = relevant.values.toList();
    final changed = LearningEngine.project(
      words,
      relevantEvents,
      generationId,
      includedIds: lookup.included,
      includeUntouched: false,
      asOf: clock().toUtc(),
      answerOutcomes: beforeOutcomes,
      availableSenseIds: _availableSenseIds,
      compatibleVerificationEvidenceIds: _compatibleVerificationEvidenceIds(
        relevantEvents,
        beforeOutcomes,
      ),
    );
    _projection = {...beforeProgress, ...changed};
    final previousProofs = _taskCompletionCache;
    _taskCompletionCache = null;
    _taskCompletions();
    if (stamp != _learningViewStamp()) return;
    _projectionEventUpperUtc = lookup.upperUtc;
    _projectionLocalUpperSeq = lookup.localUpperSeq;
    // Settlement can add a proof for each member on more than one learning
    // day. Other senses have exactly the same source events.
    bool affected(String key) {
      final daySeparator = key.indexOf('|', generationId.length + 1);
      return daySeparator >= 0 &&
          targetSenses.contains(key.substring(daySeparator + 1));
    }

    final proofs = _taskCompletionCache!;
    _advanceIndexedProjection(
      stamp,
      progress: changed,
      proofs: {
        for (final key in proofs.keys.where(affected)) key: proofs[key]!,
      },
      removedProofs:
          previousProofs?.keys.where(
            (key) => affected(key) && !proofs.containsKey(key),
          ) ??
          const [],
    );
  }

  _SettlementRepair _planMissingSettlements() {
    final included = _meta('included_event_ids') ?? '[]';
    final inclusion = sha256
        .convert(utf8.encode(included))
        .toString()
        .substring(0, 16);
    final key =
        'session-settlement-v56:$generationId:$contentVersion:$inclusion';
    final upper =
        db.select('SELECT coalesce(max(rowid),0) AS n FROM events').single['n']
            as int;
    var after = int.tryParse(_meta(key) ?? '') ?? 0;
    if (after > upper) after = 0;
    if (after == upper) return _SettlementRepair(key, upper, const []);
    final ids = db
        .select(
          'SELECT DISTINCT session_id FROM session_index_events '
          'WHERE generation_id=? AND source_rowid>? AND source_rowid<=?',
          [generationId, after, upper],
        )
        .map((r) => r['session_id'] as String)
        .toSet();
    // Amendments reference original answers rather than re-saving their group.
    // Read their compact evidence, not large historical session payloads.
    final amendments = db
        .select(
          '''
      SELECT e.event_id FROM events e
      WHERE e.rowid>? AND e.rowid<=? AND e.type IN
        ('dispute','content_revision','evidence_correction')
    ''',
          [after, upper],
        )
        .map((r) => r['event_id'] as String)
        .toSet();
    if (amendments.isNotEmpty) {
      final lookup = _learningEvidence();
      for (final entry in lookup.amendments.entries) {
        if (entry.value.any((e) => amendments.contains(e.eventId))) {
          final id = lookup.byId[entry.key]?.payload['session_id'];
          if (id != null) ids.add(id.toString());
        }
      }
    }
    final writes = <Map<String, dynamic>>[];
    for (final id in ids) {
      final winner = db.select(
        '''
        SELECT value FROM meta WHERE key=?
        AND json_extract(value,'\$.payload.session.stage')='result'
        AND coalesce(json_extract(value,'\$.payload.cancelled'),0)=0
      ''',
        ['session_winner:$generationId:$id'],
      );
      if (winner.isEmpty) continue;
      final event = LearningEvent.fromJson(
        jsonMap(jsonDecode(winner.single['value'] as String)),
      );
      final stored = db.select(
        'SELECT json FROM sessions WHERE id=? AND generation_id=?',
        [id, generationId],
      );
      final session = StudySession.fromJson(
        stored.isEmpty
            ? jsonMap(event.payload['session'])
            : jsonMap(jsonDecode(stored.single['json'] as String)),
      );
      _finishSession(session, restoring: true, plannedWrites: writes);
    }
    return _SettlementRepair(key, upper, writes);
  }

  void _finishSession(
    StudySession session, {
    List<LearningEvent>? settlementEvents,
    bool restoring = false,
    List<Map<String, dynamic>>? plannedWrites,
  }) {
    final active = _activeLearningEvents();
    progressMap;
    final outcomes = _taskOutcomeCache;
    final settlementProgress = {
      for (final id in session.senseIds) id: progress(id),
    };
    // Evaluate the entire group's task state before writing its first update.
    // Interleaving reads with task_updated made each later task reproject the
    // same complete history after the previous task invalidated it.
    final tasks = {
      for (final id in session.senseIds)
        id: _taskById('$generationId|${session.learningDay}|$id'),
    };
    final attemptIds = session.attempts
        .map((attempt) => attempt.eventId)
        .toSet();
    final attemptLearningDays = <String, String>{};
    final answerKinds = <String, QuizKind>{};
    final settlementSenseIds = session.senseIds.map(_resolveSenseId).toSet();
    final trueFailureIds = <String>{};
    final failureDaysBySense = <String, Set<String>>{};
    for (final event in active) {
      if (event.type != 'answer') continue;
      final kind = QuizKind.values
          .where((k) => k.name == event.payload['kind'])
          .firstOrNull;
      if (kind != null) answerKinds[event.eventId] = kind;
      if (attemptIds.contains(event.eventId)) {
        attemptLearningDays[event.eventId] = event.learningDay;
      }
      if (LearningEngine.isTrueFailure(event, outcomes[event.eventId])) {
        trueFailureIds.add(event.eventId);
        final id = _resolveSenseId(event.payload['sense_id'].toString());
        if (settlementSenseIds.contains(id)) {
          (failureDaysBySense[id] ??= {}).add(event.learningDay);
        }
      }
    }
    final comprehensiveRounds = {
      for (final id in session.senseIds)
        if (session.reviewSenseIds.contains(id) &&
            !restoring &&
            session.learningDay == learningDay &&
            _continuesComprehensiveRound(
              progress(id),
              directTest: session.directTest,
              blindTest: session.blindTest,
            ))
          id: _comprehensiveRoundEvidence(
            id,
            directTest: session.directTest,
            blindTest: session.blindTest,
          ),
    };
    if (restoring &&
        !session.directTest &&
        !session.blindTest &&
        !session.targetDisclosed) {
      final lookup = _learningEvidence();
      for (final id in session.reviewSenseIds) {
        if ((session.requiredKindsBySense[id]?.length ?? 0) != 3) continue;
        final p = settlementProgress[id];
        if (p == null) continue;
        final ids = session.attempts
            .where((a) => a.senseId == id)
            .map((a) => a.eventId)
            .toSet();
        final last = LearningEngine.causalOrder(
          p.answers.where((e) => ids.contains(e.eventId)).toList(),
        ).lastOrNull;
        final amendments = <String, LearningEvent>{};
        for (final answer in p.answers) {
          for (final event
              in lookup.amendments[answer.eventId] ?? const <LearningEvent>[]) {
            amendments[event.eventId] = event;
          }
        }
        for (final event in lookup.migrations) {
          if (stringList(event.payload['verify_sense_ids'])
              .map(_resolveSenseId)
              .contains(_resolveSenseId(id))) {
            amendments[event.eventId] = event;
          }
        }
        comprehensiveRounds[id] = last == null
            ? {}
            : LearningEngine.roundEvidence(
                [
                  ...p.answers.where((e) => e.learningDay == last.learningDay),
                  ...amendments.values.where(
                    (e) => e.learningDay == last.learningDay,
                  ),
                ],
                outcomes,
                throughAnswerId: last.eventId,
              );
      }
    }
    final settledSenses = {
      if (restoring)
        for (final event in active)
          if (event.type == 'task_updated' &&
              jsonMap(event.payload['completion'])['session_id'] == session.id)
            _resolveSenseId(
              jsonMap(event.payload['task'])['sense_id'].toString(),
            ),
    };
    final alreadyCompletedReviews = {
      for (final id in session.reviewSenseIds)
        if (progress(id).validReviews
                .any((e) => e.payload['session_id'] == session.id) ||
            !restoring &&
                !session.directTest &&
                !session.blindTest &&
                !session.targetDisclosed &&
                _completedRequiredReviewSince(
                  progress(id),
                  session.learningDay,
                ))
          id,
    };
    for (final id in session.senseIds) {
      if (settledSenses.contains(_resolveSenseId(id))) continue;
      if (alreadyCompletedReviews.contains(id)) continue;
      if (session.spacingHelperSenseIds.contains(id)) continue;
      if (sense(id)?.hasAllDimensions != true) continue;
      final task = tasks[id];
      if (task == null) continue;
      final attempts = session.attempts.where((a) => a.senseId == id).toList();
      final required =
          session.requiredKindsBySense[id]?.toSet() ??
          {
            // Old installed session JSON has no plan field. Preserve its missing
            // dimensions recorded in suspended, rather than narrowing the plan.
            ...session.questions
                .where((q) => q.senseId == id && !q.retry)
                .map((q) => q.question.kind),
            ...QuizKind.values.where(
              (kind) => session.suspended.contains('$id|${kind.name}'),
            ),
          };
      final carried =
          comprehensiveRounds[id] ?? const <QuizKind, LearningEvent>{};
      final evidenceIds = {
        ...carried.values.map((event) => event.eventId),
        if (!comprehensiveRounds.containsKey(id))
          ...attempts
              .where((a) => outcomes[a.eventId] == AnswerOutcome.independent)
              .map((a) => a.eventId),
      };
      final passed = {
        ...carried.keys,
        if (!comprehensiveRounds.containsKey(id))
          ...attempts
              .where((a) => outcomes[a.eventId] == AnswerOutcome.independent)
              .map((a) => answerKinds[a.eventId])
              .whereType<QuizKind>()
              .toSet(),
      };
      final success = required.isNotEmpty && required.every(passed.contains);
      final practiceEvidence = {
        ...attempts.map((a) => a.eventId),
        if (!restoring)
          ...settlementProgress[id]!.answers
              .where((e) => e.learningDay == session.learningDay)
              .map((e) => e.eventId),
      };
      final attemptedKinds = practiceEvidence
          .map((id) => answerKinds[id])
          .whereType<QuizKind>()
          .toSet();
      final practiceComplete =
          !session.blindTest &&
          session.index >= session.questions.length &&
          session.lessonIndex >= session.lessonSenseIds.length &&
          required.isNotEmpty &&
          required.every(
            (kind) => passed.contains(kind) || attemptedKinds.contains(kind),
          );
      task.completed = success || practiceComplete;
      task.practiceOnly = !success && practiceComplete;
      if (success &&
          session.directTest &&
          task.kind != 'remedial' &&
          !session.reviewSenseIds.contains(id) &&
          passed.length == 3) {
        task.kind = 'known';
      }
      final completion = {
        'required_kinds': required.map((kind) => kind.name).toList(),
        'evidence_ids': {
          ...evidenceIds,
          ...attempts.map((attempt) => attempt.eventId),
          if (practiceComplete) ...practiceEvidence,
        }.toList(),
        'session_id': session.id,
        if (practiceComplete) 'practice_complete': true,
      };
      final prior = active
          .where(
            (e) =>
                e.type == 'task_updated' &&
                jsonMap(e.payload['completion'])['session_id'] == session.id &&
                jsonMap(e.payload['task'])['id'] == task.id,
          )
          .lastOrNull;
      final previous = prior == null
          ? null
          : jsonMap(prior.payload['completion']);
      final unchanged =
          previous != null &&
          _canonical({
                ...completion,
                'required_kinds': stringList(completion['required_kinds'])
                  ..sort(),
                'evidence_ids': stringList(completion['evidence_ids'])..sort(),
              }) ==
              _canonical({
                ...previous,
                'required_kinds': stringList(previous['required_kinds'])
                  ..sort(),
                'evidence_ids': stringList(previous['evidence_ids'])..sort(),
              }) &&
          _canonical(jsonMap(prior!.payload['task'])) ==
              _canonical(task.toJson());
      if (!unchanged) {
        final payload = {'task': task.toJson(), 'completion': completion};
        if (plannedWrites != null) {
          plannedWrites.add({'type': 'task_updated', 'payload': payload});
        } else {
          _upsertTask(task);
          final event = _append('task_updated', payload);
          settlementEvents?.add(event);
        }
      }
      if (success && session.reviewSenseIds.contains(id)) {
        // Attribute recovery to the last qualifying answer's learning day,
        // even when this group's earlier failure or feedback crossed midnight.
        // Success has a nonempty required/passed set, and every passed kind
        // comes from one of these immutable answers. This is bounded by the
        // group's evidence rather than scanning history again for every sense.
        final evidenceDays = [
          ...carried.values.map((event) => event.learningDay),
          if (!comprehensiveRounds.containsKey(id))
            ...attempts
                .where((a) => outcomes[a.eventId] == AnswerOutcome.independent)
                .map((a) => attemptLearningDays[a.eventId]!),
        ];
        final reviewDay = evidenceDays.reduce(
          (left, right) => left.compareTo(right) >= 0 ? left : right,
        );
        final payload = {
          'sense_id': id,
          'session_id': session.id,
          'failure_ids': {
            for (final event in active.where(
              (event) =>
                  event.type == 'answer' &&
                  _resolveSenseId(event.payload['sense_id'].toString()) ==
                      _resolveSenseId(id),
            ))
              if (event.payload['session_id'] == session.id &&
                  trueFailureIds.contains(event.eventId))
                event.eventId,
            for (final attempt in attempts)
              ...stringList(
                active
                    .where((event) => event.eventId == attempt.eventId)
                    .firstOrNull
                    ?.payload['resolves_failure_ids'],
              ),
          }.toList(),
          'evidence_ids': evidenceIds.toList(),
          'comprehensive': passed.length == 3,
          'required_kinds': required.map((k) => k.name).toList(),
          'recovered':
              failureDaysBySense[_resolveSenseId(id)]?.contains(reviewDay) ??
              false,
        };
        if (plannedWrites != null) {
          plannedWrites.add({'type': 'review_completed', 'payload': payload});
        } else {
          final reviewEvent = _append('review_completed', payload);
          settlementEvents?.add(reviewEvent);
        }
      }
    }
  }

  void reportIssue({
    required String wordId,
    String? senseId,
    String? questionId,
    String category = 'content',
    String note = '',
    String? eventId,
  }) {
    _transaction(() {
      _append('issue_report', {
        'word_id': wordId,
        'sense_id': senseId,
        'question_id': questionId,
        'category': category,
        'note': note,
        'content_version': contentVersion,
        'event_id': eventId,
      });
      if (eventId != null) {
        _append('dispute', {
          'event_ids': [eventId],
        });
      }
    });
  }

  void disputeAttempt(StudySession session, {String note = ''}) {
    _ensureSessionCurrent(session);
    final attempt = session.lastAttempt;
    if (attempt == null) return;
    reportIssue(
      wordId:
          wordForSessionSense(session, attempt.senseId)?.id ??
          session.questions
              .firstWhere((question) => question.senseId == attempt.senseId)
              .wordId,
      senseId: attempt.senseId,
      questionId: attempt.questionId,
      category: 'scoring',
      note: note,
      eventId: attempt.eventId,
    );
    final corrected = AttemptResult(
      eventId: attempt.eventId,
      senseId: attempt.senseId,
      questionId: attempt.questionId,
      rawAnswer: attempt.rawAnswer,
      outcome: AnswerOutcome.disputed,
      feedback: attempt.feedback,
    );
    session.lastAttempt = corrected;
    final index = session.attempts.indexWhere(
      (a) => a.eventId == attempt.eventId,
    );
    if (index >= 0) session.attempts[index] = corrected;
    saveSession(session, sync: true);
  }

  /// Home uses today's allocations and answers, never cumulative diagnostics.
  /// Count the source rows through a covering day/type index; answer outcome,
  /// retired sense and transport status do not change whether it was answered.
  TodayLearningStats todayStats() =>
      _withReadScope(() => _todayStats(todayTasks()));

  HomeLearningSnapshot homeSnapshot() => _withReadScope(() {
    final day = learningDay;
    final tasks = todayTasks();
    final unfinished = unfinishedSessions();
    return HomeLearningSnapshot(
      stats: _todayStats(tasks),
      tasks: List.unmodifiable(tasks),
      unfinished: List.unmodifiable(unfinished),
      learningEntry: _studyEntryState(
        mode: 'new',
        tasks: tasks,
        unfinished: unfinished,
      ),
      reviewEntry: _studyEntryState(
        mode: 'review',
        tasks: tasks,
        unfinished: unfinished,
      ),
      learningDay: day,
    );
  });

  TodayLearningStats _todayStats(List<TaskEntry> tasks) {
    final known = tasks.where((task) => task.kind == 'known').toList();
    final confirmedKnown = known
        .where(
          (task) => task.completed && progress(task.senseId).initiallyComplete,
        )
        .length;
    final answers =
        db
                .select(
                  '''SELECT COUNT(*) AS n FROM events
      WHERE learning_day=? AND type='answer'
        AND (generation_id=? OR event_id IN (SELECT value FROM json_each(?)))''',
                  [
                    learningDay,
                    generationId,
                    _meta('included_event_ids') ?? '[]',
                  ],
                )
                .single['n']
            as int;
    return TodayLearningStats(
      todayTasks: tasks.length,
      todayAnswers: answers,
      newTasks: tasks
          .where((task) => task.kind == 'new' || task.kind == 'remedial')
          .length,
      reviewTasks: tasks.where((task) => task.kind == 'review').length,
      knownTasks: confirmedKnown,
      pendingKnownTasks: known.length - confirmedKnown,
      completedTasks: tasks.where((task) => task.completed).length,
    );
  }

  LearningStats stats() => _withReadScope(_readStats);

  LearningStats _readStats() {
    final tasks = todayTasks();
    final today = _todayStats(tasks);
    final active = _activeLearningEvents();
    final archived = archivedEventCount();
    final dimensions = {
      for (final k in QuizKind.values)
        k: {for (final o in AnswerOutcome.values) o: 0},
    };
    // todayTasks already rebuilds completion proofs after any evidence change.
    // Statistics use that same effective-evidence projection, rather than
    // sorting and interpreting the entire event log again on every rebuild.
    _taskCompletions();
    final outcomes = _taskOutcomeCache;
    final day = learningDay;
    final now = clock().toUtc();
    final trueErrors = {for (final kind in QuizKind.values) kind: 0};
    final errorCounts = <String, int>{};
    final lastErrors = <String, DateTime>{};
    final errorsBySense = <String, Map<String, int>>{};
    final errorsByKind = <String, Map<QuizKind, int>>{};
    for (final e in active.where((e) => e.type == 'answer')) {
      final kind = QuizKind.values.firstWhere(
        (k) => k.name == e.payload['kind'],
        orElse: () => QuizKind.recall,
      );
      final outcome = outcomes[e.eventId] ?? AnswerOutcome.disputed;
      dimensions[kind]![outcome] = dimensions[kind]![outcome]! + 1;
      if (LearningEngine.isTrueFailure(e, outcome)) {
        trueErrors[kind] = trueErrors[kind]! + 1;
        final senseId = _resolveSenseId(e.payload['sense_id'].toString());
        final wordId =
            wordForSense(senseId)?.id ?? e.payload['word_id']?.toString();
        if (wordId == null || word(wordId) == null) continue;
        errorCounts.update(wordId, (n) => n + 1, ifAbsent: () => 1);
        if (lastErrors[wordId] == null || e.utc.isAfter(lastErrors[wordId]!)) {
          lastErrors[wordId] = e.utc;
        }
        (errorsBySense[wordId] ??= {}).update(
          senseId,
          (n) => n + 1,
          ifAbsent: () => 1,
        );
        (errorsByKind[wordId] ??= {}).update(
          kind,
          (n) => n + 1,
          ifAbsent: () => 1,
        );
      }
    }
    final projectedProgress = progressMap;
    final comprehensiveReviewSenseIds = <String>{
      for (final p in projectedProgress.values)
        if (p.initiallyComplete &&
            LearningEngine.needsComprehensive(p, now, learningDay: day))
          p.senseId,
    };
    final reviewSenses = projectedProgress.values
        .where(
          (p) =>
              p.pendingReview ||
              p.needsInitialRecheck ||
              comprehensiveReviewSenseIds.contains(p.senseId),
        )
        .toList(growable: false);
    final pendingWords = reviewSenses.map((p) => p.wordId).toSet();
    final mistakeWords =
        [
          for (final entry in errorCounts.entries)
            WordMistakeSummary(
              wordId: entry.key,
              count: entry.value,
              lastMistakeAt: lastErrors[entry.key]!,
              senseCounts: Map.unmodifiable(errorsBySense[entry.key]!),
              kindCounts: Map.unmodifiable(errorsByKind[entry.key]!),
              pending: pendingWords.contains(entry.key),
            ),
        ]..sort((a, b) {
          final count = b.count.compareTo(a.count);
          if (count != 0) return count;
          final recent = b.lastMistakeAt.compareTo(a.lastMistakeAt);
          return recent != 0 ? recent : a.wordId.compareTo(b.wordId);
        });
    return LearningStats(
      verifiedWords: projectedProgress.values
          .where((p) => p.initiallyComplete)
          .map((p) => p.wordId)
          .toSet()
          .length,
      totalWords: _words.length,
      todayTasks: today.todayTasks,
      todayAnswers: today.todayAnswers,
      newTasks: today.newTasks,
      reviewTasks: today.reviewTasks,
      knownTasks: today.knownTasks,
      pendingKnownTasks: today.pendingKnownTasks,
      completedTasks: today.completedTasks,
      weakSenses: reviewSenses.where((p) => p.weak).length,
      pendingSenses: reviewSenses.length,
      archivedEvents: archived,
      dimensions: dimensions,
      trueErrors: trueErrors,
      reviewSenses: reviewSenses,
      comprehensiveReviewSenseIds: comprehensiveReviewSenseIds,
      mistakeWords: mistakeWords,
    );
  }

  Map<String, dynamic> _generationSettingsSnapshot([
    Map<String, dynamic>? snapshot,
  ]) => {
    'shared_settings': snapshot == null
        ? sharedSettings
        : jsonMap(snapshot['shared_settings']),
    'pending_day_config': snapshot == null
        ? jsonMap(jsonDecode(_meta('pending_day_config') ?? '{}'))
        : jsonMap(snapshot['pending_day_config']),
  };

  void _applyGenerationSettingsSnapshot(
    Map<String, dynamic> snapshot, {
    Map<String, dynamic> fallbackSharedSettings = const {},
  }) {
    // A generation carries both the effective settings and changes scheduled
    // for the next learning day. Old-generation winners cannot override it.
    final captured = _generationSettingsSnapshot(snapshot);
    db.execute(
      "DELETE FROM meta WHERE key LIKE 'setting_winner:%' OR key LIKE 'applied_day_config:%' OR key='pending_day_config'",
    );
    final shared = jsonMap(captured['shared_settings']);
    final settings = shared.isNotEmpty ? shared : fallbackSharedSettings;
    for (final entry in settings.entries) {
      _writeSetting(entry.key, entry.value, shared: true);
    }
    final pending = jsonMap(captured['pending_day_config']);
    if (pending.isNotEmpty) {
      _setMeta('pending_day_config', jsonEncode(pending));
    }
  }

  /// Restore manifests need event identities and sequence ranges, never the
  /// large immutable payloads. Keep those payloads solely in their source rows.
  List<LearningEvent> _restoreEventHeaders() => db
      .select(
        'SELECT event_id,device_id,device_seq,generation_id,type,occurred_at,'
        'learning_day FROM events ORDER BY occurred_at,event_id',
      )
      .map((row) => LearningEvent.fromJson({...row, 'payload': const {}}))
      .toList();

  Map<String, dynamic> _restorePreparationSnapshot(
    List<LearningEvent> headers,
  ) {
    final snapshot = _snapshot(events: const []);
    final included = stringList(jsonDecode(_meta('included_event_ids') ?? '[]'))
        .toSet();
    snapshot['included_event_ids'] = [
      for (final event in headers)
        if (event.generationId != generationId &&
            event.type != 'history_imported' &&
            included.contains(event.eventId))
          event.eventId,
    ];
    // loadSession/unfinishedSessions have already merged the immutable hearing
    // locks through SessionIndex. Only these groups' heads are needed to select
    // cloud references; unrelated old quiz and backup payloads stay untouched.
    final sessions = <String, Map<String, dynamic>>{
      for (final raw in snapshot['sessions'] as List? ?? [])
        jsonMap(raw)['id'].toString(): jsonMap(raw),
      if (snapshot['session'] != null)
        jsonMap(snapshot['session'])['id'].toString(): jsonMap(
          snapshot['session'],
        ),
    };
    snapshot['events'] = [
      for (final session in sessions.values)
        for (final event in SessionIndex.heads(
          db,
          session['generation_id'].toString(),
          sessionId: session['id'].toString(),
        ))
          event.toJson(),
    ];
    return snapshot;
  }

  Map<String, dynamic> _snapshot({List<LearningEvent>? events}) {
    final capturedEvents = events ?? allEvents();
    final included = stringList(jsonDecode(_meta('included_event_ids') ?? '[]'))
        .toSet();
    final session = loadSession();
    final sessions = unfinishedSessions();
    final tasks = {for (final task in todayTasks()) task.id: task};
    for (final pending in sessions) {
      for (final senseId in pending.senseIds) {
        final id = '$generationId|${pending.learningDay}|$senseId';
        final task = _taskById(id);
        if (task != null) tasks[id] = task;
      }
    }
    return {
      'generation_id': generationId,
      'included_event_ids': capturedEvents
          .where(
            (event) =>
                event.generationId != generationId &&
                included.contains(event.eventId) &&
                event.type != 'history_imported',
          )
          .map((event) => event.eventId)
          .toList(),
      'events': capturedEvents.map(_wireHistoryEvent).toList(),
      ..._generationSettingsSnapshot(),
      'local_settings': localSettings,
      'content_version': contentVersion,
      'content_retirements': {
        for (final row in db.select(
          "SELECT key,value FROM meta WHERE key LIKE 'content_retirements:%'",
        ))
          (row['key'] as String).substring('content_retirements:'.length):
              jsonDecode(row['value'] as String),
      },
      'tasks': tasks.values.map((e) => e.toJson()).toList(),
      'session': session?.toJson(),
      'sessions': sessions.map((pending) => pending.toJson()).toList(),
      'active_session_id': session?.id,
      'content_metadata': {
        for (final row in db.select(
          "SELECT key,value FROM meta WHERE key LIKE 'content_metadata:%'",
        ))
          (row['key'] as String).substring('content_metadata:'.length):
              jsonDecode(row['value'] as String),
      },
      'content_model_schemas': {
        for (final row in db.select(
          "SELECT key,value FROM meta WHERE key LIKE 'content_model_schema:%'",
        ))
          (row['key'] as String).substring('content_model_schema:'.length):
              row['value'],
      },
    };
  }

  List<LearningEvent> _packedSnapshotEvents(Map<String, dynamic> snapshot) =>
      (snapshot['events'] as List? ?? [])
          .map((json) => LearningEvent.fromJson(jsonMap(json)))
          .toList();

  Iterable<LearningEvent> _expandSnapshotEvents(List<LearningEvent> records) {
    final history = {for (final event in records) event.eventId: event};
    final resolved = <String, LearningEvent>{};
    return records.map(
      (event) => SessionEventStore.expand(
        db,
        event,
        history: history,
        resolvedHistory: resolved,
      ),
    );
  }

  Map<String, dynamic> _wireHistoryEvent(LearningEvent event) {
    if (event.type != 'session_saved') return event.toJson();
    final rows = db.select('SELECT json FROM events WHERE event_id=?', [
      event.eventId,
    ]);
    return rows.isEmpty
        ? event.toJson()
        : jsonMap(jsonDecode(rows.single['json'] as String));
  }

  List<Map<String, dynamic>> _snapshotSessions(Map<String, dynamic> snapshot) {
    final sessions = <String, Map<String, dynamic>>{};
    void add(Map<String, dynamic> json) {
      if (json.isNotEmpty) sessions[json['id'].toString()] = json;
    }

    for (final json in snapshot['sessions'] as List? ?? []) {
      add(jsonMap(json));
    }
    for (final json in snapshot['inline_sessions'] as List? ?? []) {
      add(jsonMap(json));
    }
    add(jsonMap(snapshot['session']));
    final rawEvents = snapshot['events'] is List
        ? _expandSnapshotEvents(_packedSnapshotEvents(snapshot)).toList()
        : allEvents();
    final answers = <String, LearningEvent?>{
      for (final event in rawEvents)
        if (event.type == 'answer' && event.payload['session_id'] is String)
          event.eventId: event,
    };
    for (final id in stringList(snapshot['session_ids'])) {
      final candidates = rawEvents
          .where(
            (event) =>
                event.type == 'session_saved' &&
                jsonMap(event.payload['session'])['id'] == id,
          )
          .toList();
      if (candidates.isEmpty) {
        if (!sessions.containsKey(id)) {
          throw StateError('恢复所需小组 $id 尚未同步，请先补齐状态');
        }
      } else {
        add(
          jsonMap(
            _sessionWinner(candidates, answers: answers).payload['session'],
          ),
        );
      }
    }
    for (final id in stringList(snapshot['session_event_ids'])) {
      final event = rawEvents.where((event) => event.eventId == id).firstOrNull;
      if (event == null) throw StateError('恢复所需小组状态尚未同步，请先补齐事件 $id');
      final json = jsonMap(event.payload['session']);
      if (json.isEmpty) throw const FormatException('恢复小组引用没有会话状态');
      add(json);
    }
    final drafts = jsonMap(snapshot['session_drafts']);
    for (final entry in drafts.entries) {
      if (sessions.containsKey(entry.key)) {
        final patch = jsonMap(entry.value);
        sessions[entry.key] = {
          ...sessions[entry.key]!,
          if (patch.containsKey('draft')) 'draft': patch['draft'].toString(),
          if (patch.containsKey('meaning_draft'))
            'meaning_draft': patch['meaning_draft'].toString(),
          if (patch.containsKey('listening_protocol_version'))
            'listening_protocol_version': patch['listening_protocol_version'],
          if (patch.containsKey('listening_responses'))
            'listening_responses': patch['listening_responses'],
        };
      }
    }
    return sessions.values.map((json) {
      final session = StudySession.fromJson(json);
      _mergeSessionAttempts(
        session,
        rawEvents.where((event) => event.type == 'session_saved'),
        answers,
      );
      _mergeListeningResponses(session, rawEvents);
      return session.toJson();
    }).toList();
  }

  Map<String, dynamic> _cloudSessionCapture(Map<String, dynamic> snapshot) {
    final rawEvents = _expandSnapshotEvents(_packedSnapshotEvents(snapshot))
        .toList();
    final ids = <String>[];
    final inline = <Map<String, dynamic>>[];
    final drafts = <String, dynamic>{};
    for (final session in _snapshotSessions(snapshot)) {
      final candidates = rawEvents
          .where(
            (event) =>
                event.type == 'session_saved' &&
                jsonMap(event.payload['session'])['id'] == session['id'],
          )
          .toList();
      if (candidates.isEmpty) {
        inline.add(session);
      } else {
        ids.add(_sessionWinner(candidates).eventId);
        drafts[session['id'].toString()] = {
          'draft': session['draft'] ?? '',
          'meaning_draft': session['meaning_draft'] ?? '',
          'listening_protocol_version': session['listening_protocol_version'],
          'listening_responses': session['listening_responses'],
        };
      }
    }
    return {
      'session_event_ids': ids,
      'session_drafts': drafts,
      if (inline.isNotEmpty) 'inline_sessions': inline,
      'active_session_id': snapshot['active_session_id'],
    };
  }

  // Known contiguous spans preserve holes: late old-device events never enter
  // a captured restore point just because their sequence is below a maximum.
  Map<String, dynamic> _eventCapture(List<LearningEvent> events) {
    final grouped = <String, List<LearningEvent>>{};
    final extras = <String>[];
    for (final event in events) {
      if (event.deviceSeq <= 0) {
        extras.add(event.eventId);
        continue;
      }
      grouped
          .putIfAbsent(
            jsonEncode([event.deviceId, event.generationId]),
            () => [],
          )
          .add(event);
    }
    final ranges = <Map<String, dynamic>>[];
    for (final group in grouped.values) {
      group.sort((a, b) => a.deviceSeq.compareTo(b.deviceSeq));
      final multiplicity = <int, int>{};
      for (final event in group) {
        multiplicity[event.deviceSeq] =
            (multiplicity[event.deviceSeq] ?? 0) + 1;
      }
      final unique = group.where((e) {
        if (multiplicity[e.deviceSeq]! > 1) {
          extras.add(e.eventId);
          return false;
        }
        return true;
      }).toList();
      Map<String, dynamic>? current;
      for (final event in unique) {
        if (current != null &&
            event.deviceSeq == (current['to_seq'] as int) + 1) {
          current['to_seq'] = event.deviceSeq;
        } else {
          current = {
            'device_id': event.deviceId,
            'generation_id': event.generationId,
            'from_seq': event.deviceSeq,
            'to_seq': event.deviceSeq,
          };
          ranges.add(current);
        }
      }
    }
    ranges.sort((a, b) => _canonical(a).compareTo(_canonical(b)));
    extras.sort();
    return {'ranges': ranges, 'extra_ids': extras};
  }

  List<LearningEvent> _eventsFromCapture(
    Map<String, dynamic> manifest, {
    String rangeKey = 'event_ranges',
    String extraKey = 'extra_event_ids',
    String legacyKey = 'event_ids',
    List<LearningEvent>? capturedEvents,
  }) {
    final all = capturedEvents ?? allEvents();
    final ids = {
      ...stringList(manifest[legacyKey]),
      ...stringList(manifest[extraKey]),
    };
    for (final entry in manifest[rangeKey] as List? ?? []) {
      final range = jsonMap(entry);
      final from = (range['from_seq'] as num?)?.toInt() ?? 0;
      final to = (range['to_seq'] as num?)?.toInt() ?? -1;
      if (from <= 0 || to < from) throw const FormatException('恢复点事件范围无效');
      final selected = all
          .where(
            (e) =>
                e.deviceId == range['device_id'] &&
                e.generationId == range['generation_id'] &&
                e.deviceSeq >= from &&
                e.deviceSeq <= to,
          )
          .toList();
      if (selected.length != to - from + 1 ||
          selected.map((e) => e.deviceSeq).toSet().length != selected.length) {
        throw StateError(
          '恢复所需历史事件尚未补齐，请先同步；设备 ${range['device_id']} 序号 $from–$to',
        );
      }
      ids.addAll(selected.map((e) => e.eventId));
    }
    final selected = all.where((e) => ids.contains(e.eventId)).toList();
    final missing = ids.difference(selected.map((e) => e.eventId).toSet());
    if (missing.isNotEmpty) {
      throw StateError('恢复所需 ${missing.length} 条历史事件尚未补齐，请先同步');
    }
    return selected;
  }

  Set<String> _sessionMedia(Map<String, dynamic> snapshot) => {
    for (final session in _snapshotSessions(snapshot)) ...[
      for (final entry in session['questions'] as List? ?? [])
        if ((jsonMap(jsonMap(entry)['question'])['audio'] ?? '')
            .toString()
            .isNotEmpty)
          jsonMap(jsonMap(entry)['question'])['audio'].toString(),
      for (final response in jsonMap(session['listening_responses']).values)
        if ((jsonMap(response)['word_audio_path'] ?? '').toString().isNotEmpty)
          jsonMap(response)['word_audio_path'].toString(),
    ],
  };

  Set<String> _requiredContentVersions(Map<String, dynamic> snapshot) {
    final versions = {snapshot['content_version'].toString()};
    for (final session in _snapshotSessions(snapshot)) {
      versions.add(
        _sourceVersionForSession(
          session,
          snapshot['content_version'].toString(),
        ),
      );
      for (final entry in session['questions'] as List? ?? []) {
        final grading = jsonMap(entry)['grading_content_version']?.toString();
        if (grading != null && grading.isNotEmpty) versions.add(grading);
      }
    }
    final versionPath = RegExp(r'^versions/([^/]+)/');
    for (final audio in _sessionMedia(snapshot)) {
      final match = versionPath.firstMatch(audio);
      if (match != null) versions.add(match.group(1)!);
    }
    return versions;
  }

  String _sourceVersionForSession(
    Map<String, dynamic> session,
    String fallback,
  ) {
    if (session['content_version'] != null) {
      return session['content_version'].toString();
    }
    for (final entry in session['questions'] as List? ?? []) {
      final match = RegExp(r'^versions/([^/]+)/').firstMatch(
        (jsonMap(jsonMap(entry)['question'])['audio'] ?? '').toString(),
      );
      if (match != null) return match.group(1)!;
    }
    return fallback;
  }

  static void _validateWords(List<WordEntry> words) {
    final wordIds = <String>{}, senseIds = <String>{}, questionIds = <String>{};
    for (final word in words) {
      if (word.id.isEmpty || word.id == 'null' || !wordIds.add(word.id)) {
        throw FormatException('词条编号无效或重复 ${word.id}');
      }
      for (final sense in word.senses) {
        if (sense.id.isEmpty || sense.id == 'null' || !senseIds.add(sense.id)) {
          throw FormatException('义项编号无效或重复 ${sense.id}');
        }
        for (final question in sense.questions) {
          if (question.id.isEmpty ||
              question.id == 'null' ||
              !questionIds.add(question.id)) {
            throw FormatException('题目编号无效或重复 ${question.id}');
          }
        }
      }
    }
  }

  void _validateSnapshot(
    Map<String, dynamic> snapshot, {
    Map<String, List<WordEntry>> retainedContent = const {},
    Map<String, List<WordEntry>>? decodedContent,
    bool Function(String)? mediaExists,
    Set<String>? storedEventIds,
  }) {
    if (snapshot.containsKey(LocalRestoreSnapshot.captureKey)) {
      throw const FormatException('外部快照不能引用本机事件');
    }
    for (final retained in retainedContent.entries) {
      final decorated = _decorateContent(
        retained.value,
        jsonMap(jsonMap(snapshot['content_metadata'])[retained.key]),
      );
      final incomingSchema =
          int.tryParse(
            jsonMap(
                  snapshot['content_model_schemas'],
                )[retained.key]?.toString() ??
                '',
          ) ??
          1;
      if (_compatibleContentMetadata(
            retained.key,
            decorated,
            incomingLegacy: incomingSchema < 2,
            incomingCollocationsLegacy: incomingSchema < 3,
          ) ==
          null) {
        throw StateError('备份内容版本 ${retained.key} 与已保留版本不一致，请先核查版本；当前恢复点未改变');
      }
    }
    final versions = <String, List<WordEntry>>{};
    for (final version in _requiredContentVersions(snapshot)) {
      final retained = retainedContent[version] ?? decodedContent?[version];
      if (retained != null) {
        versions[version] = retained;
      } else {
        final rows = db.select(
          'SELECT json FROM content_versions WHERE version=?',
          [version],
        );
        if (rows.isEmpty) throw StateError('缺少内容版本 $version，请先补齐对应内容包或完整备份');
        versions[version] = (jsonDecode(
          ContentVersionStore.text(rows.first['json']),
        ) as List).map((entry) => WordEntry.fromJson(jsonMap(entry))).toList();
      }
      decodedContent?[version] = versions[version]!;
      _validateWords(versions[version]!);
    }
    final events = <String, LearningEvent>{};
    final packedEvents = _packedSnapshotEvents(snapshot);
    final rawIdentities = <String, LearningEvent>{};
    for (final event in packedEvents) {
      final prior = rawIdentities[event.eventId];
      if (prior != null &&
          _canonical(prior.toJson()) != _canonical(event.toJson())) {
        throw StateError('备份中事件编号内容冲突 ${event.eventId}');
      }
      rawIdentities[event.eventId] = event;
    }
    for (final event in _expandSnapshotEvents(packedEvents)) {
      if (event.eventId.isEmpty || event.eventId == 'null') {
        throw const FormatException('备份事件编号无效');
      }
      final prior = events[event.eventId];
      if (prior != null &&
          _canonical(prior.toJson()) != _canonical(event.toJson())) {
        throw StateError('备份中事件编号内容冲突 ${event.eventId}');
      }
      events[event.eventId] = event;
      final existing = db.select('SELECT json FROM events WHERE event_id=?', [
        event.eventId,
      ]);
      if (existing.isNotEmpty &&
          _canonical(
                SessionEventStore.read(
                  db,
                  existing.first['json'] as String,
                ).toJson(),
              ) !=
              _canonical(event.toJson())) {
        throw StateError('事件编号内容冲突 ${event.eventId}');
      }
    }
    if (!(storedEventIds ?? events.keys.toSet()).containsAll(
      stringList(snapshot['included_event_ids']),
    )) {
      throw const FormatException('备份缺少已纳入的历史事件');
    }
    for (final config in [
      jsonMap(snapshot['shared_settings']),
      jsonMap(snapshot['pending_day_config']),
    ]) {
      if (config.containsKey('learning_timezone') &&
          !tz.timeZoneDatabase.locations.containsKey(
            config['learning_timezone'],
          )) {
        throw const FormatException('恢复配置的学习时区无效');
      }
      final hour = config['day_start_hour'];
      if (hour != null && (hour is! int || hour < 0 || hour > 23)) {
        throw const FormatException('恢复配置的学习日开始时间无效');
      }
    }
    for (final json in _snapshotSessions(snapshot)) {
      final session = StudySession.fromJson(json);
      if (session.index < 0 ||
          session.index > session.questions.length ||
          session.lessonIndex < 0 ||
          session.lessonIndex > session.lessonSenseIds.length ||
          (session.stage == SessionStage.quiz &&
              session.currentQuestion == null)) {
        throw const FormatException('恢复会话的题序位置无效');
      }
    }
    _checkRestoreMedia(snapshot, [
      ...versions[snapshot['content_version'].toString()]!,
      for (final session in _snapshotSessions(snapshot))
        ...versions[_sourceVersionForSession(
              session,
              snapshot['content_version'].toString(),
            )]!
            .where(
              (word) => word.senses.any(
                (sense) => stringList(session['sense_ids']).contains(sense.id),
              ),
            ),
    ], mediaExists: mediaExists);
  }

  void _checkRestoreMedia(
    Map<String, dynamic> snapshot,
    List<WordEntry> restoredWords, {
    bool Function(String)? mediaExists,
  }) {
    final required = {
      ..._sessionMedia(snapshot),
      for (final word in restoredWords) ...[
        word.audioUs,
        word.audioUk,
        for (final sense in word.senses) ...[
          if (sense.audioUs != null) sense.audioUs!,
          if (sense.audioUk != null) sense.audioUk!,
          for (final question in sense.questions)
            if (question.kind == QuizKind.listening) question.audio,
        ],
      ],
    }..remove('');
    final missing = required
        .where(
          (audio) =>
              !_safeRelative(audio) ||
              !(mediaExists?.call(audio) ??
                  File(ContentPackage.resolveMediaPath(contentDir, audio))
                      .existsSync()),
        )
        .toList();
    if (missing.isNotEmpty) {
      throw StateError(
        '缺少恢复所需的 ${missing.length} 个音频文件（${missing.take(2).join('、')}），'
        '请先补齐对应版本的内容包或完整备份，再恢复此点',
      );
    }
  }

  RestorePoint createRestorePoint({
    String reason = 'manual',
    int minimumDeviceSeq = 0,
  }) {
    if (_words.isEmpty &&
        db.select('SELECT version FROM content_versions WHERE version=?', [
          contentVersion,
        ]).isEmpty) {
      db.execute('INSERT INTO content_versions VALUES(?,?,?)', [
        contentVersion,
        '[]',
        clock().toUtc().toIso8601String(),
      ]);
    }
    return _transaction(() {
      // A validated same-identity backup can contain a prefix not stored yet.
      // Its safety snapshot must already follow that prefix, not reuse a seq
      // which will collide when the original immutable events are inserted.
      _raiseDeviceSequence(minimumDeviceSeq);
      final events = _restoreEventHeaders();
      final snapshot = _restorePreparationSnapshot(events);
      final point = _prepareRestorePoint(reason, snapshot, events);
      _insertLocalRestoreSnapshot(db, point.toJson(), snapshot);
      _append('restore_point', {'point': point.toJson()});
      return point;
    });
  }

  RestorePoint _prepareRestorePoint(
    String reason,
    Map<String, dynamic> snapshot,
    List<LearningEvent> capturedEvents,
  ) {
    final events = capturedEvents
        .where((event) => event.type != 'history_imported')
        .toList();
    final capture = _eventCapture(events);
    final included = stringList(snapshot['included_event_ids']).toSet();
    final activeCapture = _eventCapture(
      events
          .where(
            (e) =>
                e.generationId == generationId || included.contains(e.eventId),
          )
          .toList(),
    );
    return RestorePoint(
      id: _id('point'),
      reason: reason,
      generationId: generationId,
      createdAt: clock().toUtc(),
      eventCount: events.length,
      manifest: {
        'generation_id': generationId,
        'format_version': 2,
        'event_count': events.length,
        'event_ranges': capture['ranges'],
        'extra_event_ids': capture['extra_ids'],
        'active_event_ranges': activeCapture['ranges'],
        'extra_included_event_ids': activeCapture['extra_ids'],
        ..._generationSettingsSnapshot(snapshot),
        'content_version': contentVersion,
        'content_versions': _requiredContentVersions(snapshot).toList()..sort(),
        ..._cloudSessionCapture(snapshot),
        'tasks': snapshot['tasks'],
        'session': snapshot['session'],
        // An automatic pre-update snapshot already retains the exact edition
        // and its SQLite content. Do not hash the entire old dictionary just
        // to import the next one.
        if (reason != 'content_update')
          'content_sha256':
              _storedCanonicalContentHash() ??
              sha256
                  .convert(
                    utf8.encode(
                      jsonEncode(_words.map((w) => w.toJson()).toList()),
                    ),
                  )
                  .toString(),
        'media_cloud_backup': false,
      },
    );
  }

  String? _storedCanonicalContentHash() {
    final version = contentVersion;
    if ((int.tryParse(_meta('content_model_schema:$version') ?? '') ?? 1) < 3) {
      return null;
    }
    final overlay = jsonMap(
      jsonDecode(_meta('content_metadata:$version') ?? '{}'),
    );
    if (jsonMap(overlay['senses']).isNotEmpty ||
        jsonMap(overlay['questions']).isNotEmpty ||
        overlay['bind_module_audio'] == true) {
      return null;
    }
    final rows = db.select(
      'SELECT json FROM content_versions WHERE version=?',
      [version],
    );
    return rows.isEmpty
        ? null
        : sha256
              .convert(
                utf8.encode(ContentVersionStore.text(rows.single['json'])),
              )
              .toString();
  }

  List<RestorePoint> pendingRestorePoints(
    Set<String> uploadedIds, {
    int limit = 4,
  }) => db
      .select(
        'SELECT json FROM restore_points '
        'WHERE id NOT IN (SELECT value FROM json_each(?)) '
        'ORDER BY created_at DESC,id DESC LIMIT ?',
        [jsonEncode(uploadedIds.toList()), max(0, limit)],
      )
      .map(
        (row) =>
            RestorePoint.fromJson(jsonMap(jsonDecode(row['json'] as String))),
      )
      .toList();

  String ensureRestorePointSourceEvent(
    RestorePoint point, {
    String? missingSource,
  }) => _transaction(() {
    final source =
        db
                .select(
                  r"""SELECT event_id FROM events
          WHERE type='restore_point' AND json_extract(json,'$.payload.point.id')=?
          ORDER BY rowid DESC LIMIT 1""",
                  [point.id],
                )
                .firstOrNull?['event_id']
            as String?;
    if (source != null && source != missingSource) return source;
    return _append('restore_point', {'point': point.toJson()}).eventId;
  });

  List<RestorePoint> restorePoints() => db
      .select('SELECT json FROM restore_points ORDER BY created_at DESC')
      .map(
        (row) =>
            RestorePoint.fromJson(jsonMap(jsonDecode(row['json'] as String))),
      )
      .toList();

  /// Daily maintenance may prepare off-thread while the caller remains idle.
  /// The first caller's permission is retained by a shared flight, including
  /// when another caller joins without a callback. Denial leaves it retryable.
  Future<void> automaticRestorePoint({bool Function()? canCommit}) {
    if (_closed) return Future.value();
    if (_manualRestoreInProgress) return Future.value();
    if (canCommit?.call() == false) return Future.value();
    final flight = _automaticRestoreFlight;
    if (flight != null) return flight;
    final day = learningDay;
    if (_meta('daily_backup_day') == day) return Future.value();
    // The fast check must not decode every historical point on every lookup.
    final latest = db.select(
      'SELECT json FROM restore_points ORDER BY created_at DESC LIMIT 1',
    );
    final currentEventCount =
        db
                .select(
                  "SELECT COUNT(*) AS total FROM events WHERE type!='history_imported'",
                )
                .first['total']
            as int;
    if (latest.isNotEmpty &&
        currentEventCount <=
            RestorePoint.fromJson(
                  jsonMap(jsonDecode(latest.single['json'] as String)),
                ).eventCount +
                1) {
      return Future.value();
    }
    final result = _createAutomaticRestorePoint(day, canCommit: canCommit);
    _automaticRestoreFlight = result;
    result.then<void>(
      (_) {
        if (identical(_automaticRestoreFlight, result)) {
          _automaticRestoreFlight = null;
        }
      },
      onError: (Object _, StackTrace _) {
        if (identical(_automaticRestoreFlight, result)) {
          _automaticRestoreFlight = null;
        }
      },
    );
    return result;
  }

  /// Explicit UI creation uses the same immutable staged snapshot as daily
  /// backups. Neither the historical JSON nor its durable insert reaches UI.
  Future<RestorePoint> createRestorePointAsync({
    String reason = 'manual',
  }) async {
    if (_closed) throw StateError('应用已关闭');
    if (_manualRestoreInProgress) throw StateError('恢复点正在创建，请等待完成');
    _manualRestoreInProgress = true;
    try {
      final automatic = _automaticRestoreFlight;
      if (automatic != null) {
        try {
          await automatic;
        } catch (_) {
          // An earlier automatic failure must not prevent an explicit retry.
        }
      }
      for (var attempt = 0; attempt < 3; attempt++) {
        while (isWriting) {
          await writesReady;
        }
        if (_closed) throw StateError('应用已关闭');
        if (_words.isEmpty &&
            db.select('SELECT version FROM content_versions WHERE version=?', [
              contentVersion,
            ]).isEmpty) {
          db.execute('INSERT INTO content_versions VALUES(?,?,?)', [
            contentVersion,
            '[]',
            clock().toUtc().toIso8601String(),
          ]);
        }
        final capture = {
          ..._restorePointCapture(reason),
          'guard_revision': true,
        };
        final prepared = await _runRestorePointPreparation(capture);
        if (prepared == null) continue;
        try {
          if (_closed) throw StateError('应用已关闭');
          final committed = await _withWriteWindow(
            () => _commitPreparedRestorePoint({
              ...capture,
              ...prepared,
              'commit_now': clock().toUtc().toIso8601String(),
            }),
          );
          if (committed) {
            if (!_closed) _orderedEventCache = null;
            return RestorePoint.fromJson(jsonMap(prepared['point']));
          }
        } finally {
          await _disposePreparedRestorePoint(prepared['stage_path'] as String);
        }
      }
      throw StateError('创建期间学习记录发生变化，请重新创建恢复点');
    } finally {
      _manualRestoreInProgress = false;
    }
  }

  Map<String, dynamic> _restorePointCapture(String reason) => {
    'database_path': '$dataDir/shici.sqlite',
    'content_dir': contentDir,
    'generation_id': generationId,
    'content_version': contentVersion,
    'metadata': _meta('content_metadata:$contentVersion') ?? '{}',
    'learning_day': learningDay,
    'created_at': clock().toUtc().toIso8601String(),
    'reason': reason,
  };

  Future<void> _createAutomaticRestorePoint(
    String day, {
    bool Function()? canCommit,
  }) async {
    final capture = _restorePointCapture('daily');
    if (capture['learning_day'] != day) return;
    // An immediate close cancels before opening another WAL connection.
    await Future<void>.delayed(Duration.zero);
    if (_closed || canCommit?.call() == false) return;
    final prepared = await _runRestorePointPreparation(capture);
    if (prepared == null) return;
    try {
      if (_closed || canCommit?.call() == false) return;
      while (isWriting) {
        await writesReady;
      }
      // Recheck after waiting for another adoption. No await may separate this
      // permission check from acquiring our own write window.
      if (_closed || canCommit?.call() == false) return;
      final committed = await _withWriteWindow(
        () => _commitPreparedRestorePoint({
          ...capture,
          ...prepared,
          'commit_now': clock().toUtc().toIso8601String(),
        }),
      );
      if (committed && !_closed) {
        // A neutral restore_point event changes no learning projections. Its
        // source rows/indexes were committed by the worker; only the optional
        // full-history cache must be reread if a later caller requests it.
        _orderedEventCache = null;
      }
    } finally {
      await _disposePreparedRestorePoint(prepared['stage_path'] as String);
    }
  }

  static Future<void> _disposePreparedRestorePoint(String path) async {
    final directory = File(path).parent.absolute;
    final root = Directory.systemTemp.absolute.path.replaceAll('\\', '/');
    final absolute = directory.path.replaceAll('\\', '/');
    if (!absolute.startsWith('$root/') ||
        !absolute.split('/').last.startsWith('shici-restore-point-')) {
      throw StateError('恢复点临时文件位置不合法');
    }
    if (await directory.exists()) await directory.delete(recursive: true);
  }

  static Future<Map<String, dynamic>?> _runRestorePointPreparation(
    Map<String, dynamic> capture,
  ) => Isolate.run(() => _prepareRestorePointWorker(capture));

  /// The worker returns a small point manifest and a private staging path.
  /// Complete inline history remains inside SQLite throughout preparation.
  static Future<Map<String, dynamic>?> _prepareRestorePointWorker(
    Map<String, dynamic> capture,
  ) async {
    tzdata.initializeTimeZones();
    final readDb = sqlite3.open(
      capture['database_path'] as String,
      mode: OpenMode.readOnly,
    );
    Directory? directory;
    try {
      readDb.execute('PRAGMA busy_timeout=3000');
      readDb.execute('PRAGMA query_only=ON');
      readDb.execute('BEGIN');
      final now = DateTime.parse(capture['created_at'] as String);
      final frozen = AppRepository._(
        readDb,
        '',
        capture['content_dir'] as String,
        () => now,
      );
      final version = capture['content_version'] as String;
      if (!frozen._restorePointCaptureIsCurrent(capture)) return null;
      final metadata = capture['metadata'] as String;
      final indexed = await ContentIndex.read(readDb, version, metadata);
      if (indexed != null) {
        // The index already joins the immutable edition identity. Do not fetch
        // its full TEXT payload merely to check that the row exists.
        frozen._words = indexed;
      } else {
        final source = readDb.select(
          'SELECT json FROM content_versions WHERE version=?',
          [version],
        );
        if (source.isEmpty) return null;
        frozen._words = _decodeContent(source.single['json'], metadata);
      }
      final headers = frozen._restoreEventHeaders();
      final snapshot = frozen._restorePreparationSnapshot(headers);
      if (capture['reason'] == 'daily') {
        // Local immutable IDs are already verified on insertion. Validate the
        // captured settings/content/groups/media without rebuilding every old
        // quiz and backup payload for per-event conflict comparisons.
        frozen._validateSnapshot(
          snapshot,
          storedEventIds: headers.map((event) => event.eventId).toSet(),
          decodedContent: {version: frozen._words},
        );
      }
      final point = frozen._prepareRestorePoint(
        capture['reason'] as String,
        snapshot,
        headers,
      );
      final eventRowid =
          readDb
                  .select('SELECT coalesce(max(rowid),0) AS n FROM events')
                  .single['n']
              as int;
      directory = await Directory.systemTemp.createTemp('shici-restore-point-');
      final stagePath = '${directory.path}/prepared.sqlite';
      final staged = sqlite3.open(stagePath, uri: true);
      try {
        staged.execute(
          'CREATE TABLE prepared_point(id TEXT,created_at TEXT,json TEXT,snapshot TEXT)',
        );
        _storePreparedRestoreSnapshot(
          staged,
          capture['database_path'] as String,
          eventRowid,
          headers.length,
          point.toJson(),
          snapshot,
        );
      } finally {
        staged.close();
      }
      return {
        'point': point.toJson(),
        'stage_path': stagePath,
        if (capture['guard_revision'] == true)
          'expected_revision': frozen._contentPreparationToken(),
      };
    } catch (_) {
      if (directory != null) {
        await _disposePreparedRestorePoint('${directory.path}/prepared.sqlite');
      }
      rethrow;
    } finally {
      readDb.close();
    }
  }

  bool _restorePointCaptureIsCurrent(Map<String, dynamic> capture) =>
      generationId == capture['generation_id'] &&
      contentVersion == capture['content_version'] &&
      (_meta('content_metadata:$contentVersion') ?? '{}') ==
          capture['metadata'] &&
      learningDay == capture['learning_day'];

  static Future<bool> _commitPreparedRestorePoint(
    Map<String, dynamic> capture,
  ) => Isolate.run(() {
    tzdata.initializeTimeZones();
    final db = sqlite3.open(capture['database_path'] as String);
    try {
      db.execute('PRAGMA busy_timeout=3000');
      db.execute('PRAGMA foreign_keys=ON');
      db.execute('ATTACH DATABASE ? AS prepared_restore', [
        capture['stage_path'],
      ]);
      try {
        final live = AppRepository._(
          db,
          '',
          capture['content_dir'] as String,
          () => DateTime.parse(capture['commit_now'] as String),
        );
        return live._transaction(() {
          if (!live._restorePointCaptureIsCurrent(capture)) return false;
          final revision = capture['expected_revision'];
          if (revision != null && live._contentPreparationToken() != revision) {
            return false;
          }
          final day = capture['learning_day'] as String;
          final daily = capture['reason'] == 'daily';
          if (daily && live._meta('daily_backup_day') == day) return false;
          db.execute(
            'INSERT INTO restore_points SELECT id,created_at,json,snapshot '
            'FROM prepared_restore.prepared_point',
          );
          live._append('restore_point', {'point': capture['point']});
          if (daily) {
            live._setMeta('daily_backup_day', day);
            db.execute(
              r"DELETE FROM restore_points WHERE id IN (SELECT id FROM restore_points WHERE json_extract(json,'$.reason')='daily' ORDER BY created_at DESC,id DESC LIMIT -1 OFFSET 7)",
            );
          }
          return true;
        });
      } finally {
        db.execute('DETACH DATABASE prepared_restore');
      }
    } finally {
      db.close();
    }
  });

  /// Capture all database values before yielding. Later sync/restore points
  /// cannot change the state, manifests or retained content of this export.
  Future<BackupExportFile> exportBackupFile() async {
    if (_backupExportInProgress) throw StateError('完整备份正在导出，请等待完成');
    _backupExportInProgress = true;
    try {
      return await _exportBackupFileOnce();
    } finally {
      _backupExportInProgress = false;
    }
  }

  Future<BackupExportFile> _exportBackupFileOnce() async {
    // Freeze mutable, small UI state before yielding. Events and content are
    // immutable: a rowid/version capture lets the worker read their original
    // values without copying every quiz and historical library on this isolate.
    final snapshot = _snapshot(events: const []);
    final capture = <String, dynamic>{
      'snapshot': snapshot,
      'included_event_ids': stringList(
        jsonDecode(_meta('included_event_ids') ?? '[]'),
      ),
      'database_path': '$dataDir/shici.sqlite',
      'event_count': db.select('SELECT count(*) AS n FROM events').single['n'],
      'event_rowid': db
          .select('SELECT coalesce(max(rowid),0) AS n FROM events')
          .single['n'],
      'content_dir': contentDir,
      'content_sources': [
        for (final row in db.select(
          'SELECT version,imported_at FROM content_versions',
        ))
          {'version': row['version'], 'imported_at': row['imported_at']},
      ],
      'restore_sources': [
        for (final row in db.select(
          'SELECT rowid,id FROM restore_points ORDER BY created_at DESC',
        ))
          {'rowid': row['rowid'], 'id': row['id']},
      ],
      'media_roots': [
        if (Directory(contentDir).existsSync())
          for (final entity in Directory(
            contentDir,
          ).listSync(followLinks: false))
            {'path': entity.path, 'directory': entity is Directory},
      ],
      'manifest': {
        'format': 'shici-full-backup',
        'format_version': 1,
        'created_at': clock().toUtc().toIso8601String(),
        'generation_id': snapshot['generation_id'],
        'word_count': _words.length,
        'content_version': snapshot['content_version'],
      },
      'bootstrap_stats': {
        for (final name in ['words.json', 'manifest.json'])
          if (File('$contentDir/$name').existsSync())
            name: {
              'length': File('$contentDir/$name').lengthSync(),
              'modified': File('$contentDir/$name')
                  .lastModifiedSync()
                  .microsecondsSinceEpoch,
            },
      },
    };
    return BackupExportFile(await _runBackupExport(capture));
  }

  /// Compatibility for small callers/tests. The actual UI exports a file and
  /// never materializes a complete large ZIP in the application isolate.
  Future<Uint8List> exportBackup() async {
    final backup = await exportBackupFile();
    try {
      return await backup.file.readAsBytes();
    } finally {
      await backup.dispose();
    }
  }

  // A static entry point cannot capture this repository or its native handle.
  static Future<String> _runBackupExport(Map<String, dynamic> capture) =>
      Isolate.run(() => _exportBackupWorker(capture));

  /// Resolve precisely the same frozen groups as restore validation, without
  /// decoding unrelated historical events or nested backup payloads.
  Map<String, dynamic> _backupSessionRequirements(
    Map<String, dynamic> snapshot,
    List<dynamic> restoreSources,
  ) {
    final words = <String, Set<String>>{};
    final media = <String>{};
    final versions = <String>{};
    void collect(Map<String, dynamic> value) {
      final sessions = _snapshotSessions(value);
      final resolved = {...value, 'sessions': sessions};
      versions.addAll(_requiredContentVersions(resolved));
      media.addAll(_sessionMedia(resolved));
      for (final session in sessions) {
        final version = _sourceVersionForSession(
          session,
          value['content_version'].toString(),
        );
        words
            .putIfAbsent(version, () => {})
            .addAll(stringList(session['sense_ids']));
      }
    }

    collect(snapshot);
    for (final source in restoreSources) {
      final rows = db.select(
        r"SELECT json_remove(snapshot,'$.events') AS metadata FROM restore_points WHERE rowid=? AND id=?",
        [source['rowid'], source['id']],
      );
      if (rows.isEmpty) throw StateError('导出期间恢复点发生变化，请重新导出');
      final value = jsonMap(jsonDecode(rows.single['metadata'] as String));
      final localCapture = LocalRestoreSnapshot.checkedCapture(db, value);
      final ids = <String>{
        ...stringList(value['session_ids']),
        for (final item in value['sessions'] as List? ?? [])
          jsonMap(item)['id'].toString(),
        for (final item in value['inline_sessions'] as List? ?? [])
          jsonMap(item)['id'].toString(),
        if (value['session'] != null)
          jsonMap(value['session'])['id'].toString(),
      };
      final eventIds = stringList(value['session_event_ids']);
      final events = <String, Map<String, dynamic>>{};
      void readSessionEvents() {
        final (filter, boundary) = localCapture == null
            ? ('', null)
            : LocalRestoreSnapshot.eventFilter(localCapture);
        final selected = localCapture == null
            ? db.select(
                r'''SELECT event.value AS json FROM restore_points point,
            json_each(point.snapshot,'$.events') event
            WHERE point.rowid=? AND point.id=? AND (
              json_extract(event.value,'$.event_id') IN (SELECT value FROM json_each(?))
              OR json_extract(event.value,'$.payload.session.id') IN (SELECT value FROM json_each(?)))''',
                [
                  source['rowid'],
                  source['id'],
                  jsonEncode(eventIds),
                  jsonEncode(ids.toList()),
                ],
              )
            : db.select(
                '''SELECT json FROM events WHERE $filter AND ('''
                r'''event_id IN (SELECT value FROM json_each(?))
                  OR (type='session_saved' AND json_extract(json,'$.payload.session.id')
                    IN (SELECT value FROM json_each(?))))''',
                [boundary, jsonEncode(eventIds), jsonEncode(ids.toList())],
              );
        for (final row in selected) {
          final event = jsonMap(jsonDecode(row['json'] as String));
          events[event['event_id'].toString()] = event;
        }
      }

      if (ids.isNotEmpty || eventIds.isNotEmpty) {
        readSessionEvents();
        final referencedIds = {
          for (final event in events.values)
            if (jsonMap(jsonMap(event['payload'])['session']).isNotEmpty)
              jsonMap(jsonMap(event['payload'])['session'])['id'].toString(),
        };
        if (!ids.containsAll(referencedIds)) {
          ids.addAll(referencedIds);
          readSessionEvents();
        }
      }
      value['events'] = events.values.toList();
      collect(value);
    }
    return {
      'words': {
        for (final entry in words.entries) entry.key: entry.value.toList(),
      },
      'media_paths': media.toList(),
      'versions': versions.toList(),
    };
  }

  static Future<String> _exportBackupWorker(
    Map<String, dynamic> capture,
  ) async {
    tzdata.initializeTimeZones();
    final readDb = sqlite3.open(
      capture['database_path'] as String,
      mode: OpenMode.readOnly,
    );
    try {
      readDb.execute('PRAGMA query_only=ON');
      readDb.execute('BEGIN');
      final snapshot = jsonMap(capture['snapshot']);
      for (final config in [
        jsonMap(snapshot['shared_settings']),
        jsonMap(snapshot['pending_day_config']),
      ]) {
        if (config.containsKey('learning_timezone') &&
            !tz.timeZoneDatabase.locations.containsKey(
              config['learning_timezone'],
            )) {
          throw const FormatException('恢复配置的学习时区无效');
        }
        final hour = config['day_start_hour'];
        if (hour != null && (hour is! int || hour < 0 || hour > 23)) {
          throw const FormatException('恢复配置的学习日开始时间无效');
        }
      }
      for (final value in [
        ...snapshot['sessions'] as List? ?? [],
        if (snapshot['session'] != null) snapshot['session'],
      ]) {
        final session = StudySession.fromJson(jsonMap(value));
        if (session.index < 0 ||
            session.index > session.questions.length ||
            session.lessonIndex < 0 ||
            session.lessonIndex > session.lessonSenseIds.length ||
            (session.stage == SessionStage.quiz &&
                session.currentQuestion == null)) {
          throw const FormatException('恢复会话的题序位置无效');
        }
      }
      final versions = <String>{};
      for (final source in capture['content_sources'] as List) {
        final rows = readDb.select(
          'SELECT version FROM content_versions WHERE version=? AND imported_at=?',
          [source['version'], source['imported_at']],
        );
        if (rows.isEmpty) throw StateError('导出期间内容发生变化，请重新导出');
        versions.add(source['version'] as String);
      }
      for (final source in capture['restore_sources'] as List) {
        if (readDb.select(
          'SELECT 1 FROM restore_points WHERE rowid=? AND id=?',
          [source['rowid'], source['id']],
        ).isEmpty) {
          throw StateError('导出期间恢复点发生变化，请重新导出');
        }
      }
      final count = readDb.select(
        'SELECT count(*) AS n FROM events WHERE rowid<=?',
        [capture['event_rowid']],
      ).single['n'];
      if (count != capture['event_count']) {
        throw StateError('导出期间学习记录发生变化，请重新导出');
      }
      capture['session_requirements'] =
          AppRepository._(
            readDb,
            '',
            capture['content_dir'] as String,
            DateTime.now,
          )._backupSessionRequirements(
            snapshot,
            capture['restore_sources'] as List,
          );
      final root = capture['content_dir'] as String;
      final media = <String>[];
      void include(File entity) {
        final relative = entity.path
            .substring(root.length + 1)
            .replaceAll('\\', '/');
        if (relative.startsWith('versions/')) {
          final parts = relative.split('/');
          if (parts.length < 3 || !versions.contains(parts[1])) return;
        }
        if (relative.endsWith('.next') ||
            relative.contains('/.staging-') ||
            relative.contains('/.previous/') ||
            relative.endsWith('/${ContentPackage.mediaSourcesName}')) {
          return;
        }
        media.add(relative);
      }

      for (final item in capture['media_roots'] as List) {
        if (item['directory'] == true) {
          for (final entity in Directory(
            item['path'] as String,
          ).listSync(recursive: true, followLinks: false)) {
            if (entity is File) include(entity);
          }
        } else {
          include(File(item['path'] as String));
        }
      }
      for (final version in versions) {
        media.addAll(ContentPackage.reusedMediaPaths(root, version));
      }
      capture['media_paths'] = media.toSet().toList();
      capture['manifest'] = {
        ...capture['manifest'] as Map,
        'event_count': count,
      };
      // These are already validated immutable local records, not an untrusted
      // restore request. Rebuilding every historical object graph here used
      // multiple gigabytes. Copy their original JSON in bounded chunks; check
      // capture references/media before publishing. Restore still performs its
      // complete semantic/conflict validation when the backup is imported.
      return await BackupArchive.write(capture, sourceDatabase: readDb);
    } finally {
      readDb.close();
    }
  }

  static bool _safeRelative(String name) =>
      name.isNotEmpty &&
      !name.startsWith('/') &&
      !name.contains('\\') &&
      !name.contains(':') &&
      !name.split('/').contains('..');
  Archive _checkedArchive(List<int> bytes) {
    final archive = ZipDecoder().decodeBytes(bytes, verify: true);
    final manifestFile = archive.findFile('manifest.json');
    if (manifestFile == null) throw const FormatException('缺少备份清单');
    final manifest = jsonMap(
      jsonDecode(utf8.decode(manifestFile.content as List<int>)),
    );
    if (manifest['format'] != 'shici-full-backup' ||
        manifest['format_version'] != 1) {
      throw const FormatException('备份格式不支持');
    }
    final checksums = jsonMap(manifest['files']);
    if (!checksums.containsKey('state.json') ||
        !checksums.containsKey('restore-points.json')) {
      throw const FormatException('备份清单缺少必要记录');
    }
    for (final file in archive.files) {
      if (!_safeRelative(file.name)) throw const FormatException('备份包含非法路径');
      if (file.name != 'manifest.json' &&
          file.isFile &&
          !checksums.containsKey(file.name)) {
        throw FormatException('备份文件未列入校验清单 ${file.name}');
      }
    }
    for (final entry in jsonMap(manifest['files']).entries) {
      final file = archive.findFile(entry.key);
      if (file == null ||
          sha256.convert(file.content as List<int>).toString() != entry.value) {
        throw FormatException('备份校验失败 ${entry.key}');
      }
    }
    return archive;
  }

  Future<PreparedBackupImport> prepareBackupFile(String path) =>
      Isolate.run(() => BackupArchive.prepare(path));

  /// Confirmation consumes the already verified directory. All semantic restore
  /// work runs against a worker-owned SQLite backup; the live DB is adopted only
  /// if no local or remote state has changed while preparing it.
  Future<void> restorePreparedBackup(
    PreparedBackupImport prepared, {
    required bool confirmed,
  }) async {
    if (!confirmed) throw StateError('恢复需要明确确认');
    while (isWriting) {
      await writesReady;
    }
    final token = _restorePreparationToken();
    final result = await _prepareBackupRestore({
      'database_path': '$dataDir/shici.sqlite',
      'content_dir': contentDir,
      'directory': prepared.directory,
      'now': clock().toUtc().toIso8601String(),
    });
    try {
      await _withWriteWindow(() async {
        Map<String, dynamic>? replaced;
        var committed = false;
        try {
          replaced = await _runReplacePreparedMedia(
            prepared.directory,
            contentDir,
          );
          if (_closed) throw StateError('应用已关闭');
          committed = await _commitBackupRestore({
            ...result,
            'database_path': '$dataDir/shici.sqlite',
            'content_dir': contentDir,
            'expected_revision': token,
            'now': clock().toUtc().toIso8601String(),
          });
          if (!committed) throw StateError('准备期间学习记录已变化，原进度已保留，请重新恢复');
          // The durable restore and its media stay adopted after close; only
          // the now-unused main-isolate view activation is cancelled.
          if (_closed) return;
          await _activateWords(
            ContentIndex.fromSummary(
              db,
              result['version'] as String,
              result['summary'] as List,
            ),
          );
          _orderedEventCache = null;
          _learningEventCache = null;
          _projection = null;
          _taskCompletionCache = null;
          _sessionEventGeneration = null;
          _sessionEventCache = null;
          _sessionLockCache.clear();
          _sessionBindings = Expando<_SessionBinding>();
          _sessionWinnerTokens.clear();
          _pendingSessionBindings.clear();
          _audioDigests.clear();
          _senseAliasCache = null;
        } finally {
          if (replaced != null) {
            if (!committed) await _runRollbackPreparedMedia(replaced);
            final rollback = Directory(replaced['rollback_dir'] as String);
            if (await rollback.exists()) await rollback.delete(recursive: true);
          }
        }
      });
    } finally {
      final stage = File(result['stage_path'] as String).parent;
      if (await stage.exists()) await stage.delete(recursive: true);
    }
  }

  static Future<bool> _commitBackupRestore(Map<String, dynamic> capture) =>
      Isolate.run(() => _commitBackupRestoreWorker(capture));

  static bool _commitBackupRestoreWorker(Map<String, dynamic> capture) {
    tzdata.initializeTimeZones();
    final db = sqlite3.open(capture['database_path'] as String);
    try {
      db.execute('PRAGMA foreign_keys=ON');
      db.execute('ATTACH DATABASE ? AS backup_restore_stage', [
        capture['stage_path'],
      ]);
      try {
        final live = AppRepository._(
          db,
          '',
          capture['content_dir'] as String,
          () => DateTime.parse(capture['now'] as String),
        );
        return live._transaction(() {
          if (RuntimeRevision.read(db, 'restore_plan') !=
              capture['expected_revision']) {
            return false;
          }
          // Source events and editions are immutable. Their original rows stay
          // byte-for-byte; only missing originals and new restore events enter.
          for (final table in ['events', 'content_versions']) {
            final id = table == 'events' ? 'event_id' : 'version';
            db.execute(
              'INSERT INTO $table SELECT s.* FROM backup_restore_stage.$table s '
              'WHERE NOT EXISTS(SELECT 1 FROM main.$table m WHERE m.$id=s.$id) ORDER BY s.rowid',
            );
          }
          final currentWorkspaceRevision = live.workspaceRevision;
          for (final table in [
            'meta',
            'settings',
            'tasks',
            'sessions',
            'restore_points',
            'session_index_events',
            'session_index_heads',
            'session_index_clocks',
            'session_index_state',
            'session_index_responses',
            'session_index_locks',
            'learning_event_evidence',
            'learning_event_state',
          ]) {
            final info = db.select('PRAGMA main.table_info($table)');
            final columns = [for (final row in info) row['name'] as String];
            final keys = [
              for (final row in info)
                if ((row['pk'] as int) > 0) row['name'] as String,
            ];
            final matches = keys
                .map((column) => 'm.$column=s.$column')
                .join(' AND ');
            String relevant(String alias) => table == 'meta'
                ? "$alias.key NOT IN ('cursor','last_synced_at','workspace_revision') AND $alias.key NOT LIKE 'cloud_known:%'"
                : table == 'settings'
                ? "$alias.key!='cloud_points'"
                : '1';
            final equals = columns
                .map((column) => 'm.$column IS s.$column')
                .join(' AND ');
            db.execute(
              'DELETE FROM main.$table AS m WHERE (${relevant('m')}) AND NOT EXISTS '
              '(SELECT 1 FROM backup_restore_stage.$table s WHERE $matches)',
            );
            db.execute(
              'INSERT OR REPLACE INTO main.$table SELECT s.* FROM backup_restore_stage.$table s '
              'WHERE (${relevant('s')}) AND NOT EXISTS(SELECT 1 FROM main.$table m WHERE $matches AND $equals)',
            );
          }
          // Keep newly acknowledged old events acknowledged, adding only this
          // worker's genuinely new restore bookkeeping to the current outbox.
          db.execute(
            'INSERT OR IGNORE INTO outbox SELECT o.* FROM backup_restore_stage.outbox o '
            'JOIN backup_restore_stage.events e ON e.event_id=o.event_id WHERE e.rowid>?',
            [capture['base_event_rowid']],
          );
          live._setMeta('workspace_revision', '$currentWorkspaceRevision');
          live._setMeta(
            'generation_base_revision',
            '$currentWorkspaceRevision',
          );
          final version = capture['version'] as String;
          for (final table in [
            'content_index_words',
            'content_index_senses',
            'content_index_sources',
          ]) {
            db.execute('DELETE FROM main.$table WHERE version=?', [version]);
            db.execute(
              'INSERT INTO main.$table SELECT * FROM backup_restore_stage.$table WHERE version=?',
              [version],
            );
          }
          return true;
        });
      } finally {
        db.execute('DETACH DATABASE backup_restore_stage');
      }
    } finally {
      db.close();
    }
  }

  static Future<Map<String, dynamic>> _prepareBackupRestore(
    Map<String, dynamic> capture,
  ) => Isolate.run(() => _prepareBackupRestoreWorker(capture));

  static Future<Map<String, dynamic>> _prepareBackupRestoreWorker(
    Map<String, dynamic> capture,
  ) async {
    tzdata.initializeTimeZones();
    final directory = await Directory(capture['directory'] as String)
        .createTemp('.adoption-');
    final path = '${directory.path}/restored.sqlite';
    final original = sqlite3.open(
      capture['database_path'] as String,
      mode: OpenMode.readOnly,
    );
    final staged = sqlite3.open(path);
    var connectionsClosed = false;
    try {
      await original.backup(staged, nPage: 256).drain<void>();
      final baseEventRowid = staged
          .select('SELECT coalesce(max(rowid),0) AS n FROM events')
          .single['n'];
      final now = DateTime.parse(capture['now'] as String);
      final frozen = AppRepository._(
        staged,
        directory.path,
        capture['content_dir'] as String,
        () => now,
      );
      final previous = frozen.contentVersion;
      final oldMetadata = frozen._meta('content_metadata:$previous') ?? '{}';
      frozen._words =
          await ContentIndex.read(staged, previous, oldMetadata) ?? [];
      if (frozen._words.isEmpty) {
        final rows = staged.select(
          'SELECT json FROM content_versions WHERE version=?',
          [previous],
        );
        if (rows.isNotEmpty) {
          frozen._words = _decodeContent(rows.single['json'], oldMetadata);
        }
      }
      final root = capture['directory'] as String;
      final snapshot = jsonMap(
        jsonDecode(await File('$root/state.json').readAsString()),
      );
      final version = snapshot['content_version'].toString();
      // Validate each incoming edition before storing it in this disposable DB.
      // No complete list of all old WordEntry models remains resident.
      final content = Directory('$root/content');
      if (!await content.exists()) throw const FormatException('缺少恢复需要的内容版本');
      for (final entity in content.listSync(followLinks: false)) {
        if (entity is! Directory) continue;
        final source = File('${entity.path}/words.json');
        if (!await source.exists()) continue;
        final edition = entity.path.split(Platform.pathSeparator).last;
        final words = (jsonDecode(await source.readAsString()) as List)
            .map((json) => WordEntry.fromJson(jsonMap(json)))
            .toList();
        final schema =
            int.tryParse(
              jsonMap(snapshot['content_model_schemas'])[edition]?.toString() ??
                  '',
            ) ??
            1;
        final decorated = _decorateContent(
          words,
          jsonMap(jsonMap(snapshot['content_metadata'])[edition]),
        );
        if (frozen._compatibleContentMetadata(
              edition,
              decorated,
              incomingLegacy: schema < 2,
              incomingCollocationsLegacy: schema < 3,
            ) ==
            null) {
          throw StateError('备份内容版本 $edition 与已保留版本不一致');
        }
        frozen._storeContentVersion(edition, words, incomingLegacy: true);
      }
      final mediaRoot = Directory('$root/media');
      final media = <String>{
        if (await mediaRoot.exists())
          for (final entity in mediaRoot.listSync(
            recursive: true,
            followLinks: false,
          ))
            if (entity is File)
              entity.path
                  .substring(mediaRoot.path.length + 1)
                  .replaceAll('\\', '/'),
      };
      final decoded = <String, List<WordEntry>>{};
      frozen._validateSnapshot(
        snapshot,
        decodedContent: decoded,
        mediaExists: media.contains,
      );
      var incomingSequence = frozen._snapshotDeviceSequence(snapshot);
      final pointRecords = jsonDecode(
        await File('$root/restore-points.json').readAsString(),
      ) as List;
      final retainedPoints = <Map<String, dynamic>>[];
      for (final record in pointRecords) {
        final json = jsonMap(record);
        if (json['snapshot'] == null) continue;
        final point = RestorePoint.fromJson(json);
        final pointSnapshot = jsonMap(json['snapshot']);
        frozen._validateSnapshot(
          pointSnapshot,
          decodedContent: decoded,
          mediaExists: media.contains,
        );
        incomingSequence = max(
          incomingSequence,
          frozen._snapshotDeviceSequence(pointSnapshot),
        );
        retainedPoints.add({
          'point': point.toJson(),
          'snapshot': pointSnapshot,
        });
        while (decoded.length > 2) {
          decoded.remove(decoded.keys.first);
        }
      }
      frozen.createRestorePoint(
        reason: 'before_restore',
        minimumDeviceSeq: incomingSequence,
      );
      final row = staged.select(
        'SELECT json FROM content_versions WHERE version=?',
        [version],
      );
      if (row.isEmpty) throw const FormatException('缺少恢复需要的内容版本');
      final restored = _decodeContent(
        row.single['json'],
        jsonEncode(jsonMap(jsonMap(snapshot['content_metadata'])[version])),
      );
      frozen._restoreSnapshot(
        snapshot,
        contentVersion: version,
        restoredWords: restored,
        retainedPoints: retainedPoints,
      );
      final metadata = frozen._meta('content_metadata:$version') ?? '{}';
      ContentIndex.store(staged, version, metadata, frozen._words);
      final summary = jsonDecode(
        staged.select(
              'SELECT summary_json FROM content_index_sources WHERE version=?',
              [version],
            ).single['summary_json']
            as String,
      ) as List;
      return {
        'stage_path': path,
        'version': version,
        'summary': summary,
        'base_event_rowid': baseEventRowid,
      };
    } catch (_) {
      staged.close();
      original.close();
      connectionsClosed = true;
      if (await directory.exists()) await directory.delete(recursive: true);
      rethrow;
    } finally {
      if (!connectionsClosed) {
        staged.close();
        original.close();
      }
    }
  }

  static Future<Map<String, dynamic>> _runReplacePreparedMedia(
    String source,
    String targetRoot,
  ) => Isolate.run(() => _replacePreparedMedia(source, targetRoot));

  static Future<void> _runRollbackPreparedMedia(
    Map<String, dynamic> replacements,
  ) => Isolate.run(() => _rollbackPreparedMedia(replacements));

  static Future<Map<String, dynamic>> _replacePreparedMedia(
    String source,
    String targetRoot,
  ) async {
    await BackupArchive.validateMediaDirectory(
      '$source/media',
      targetRoot: targetRoot,
    );
    final rollback = await Directory(source).createTemp('.media-rollback-');
    final replacements = <Map<String, dynamic>>[];
    final result = <String, dynamic>{
      'rollback_dir': rollback.path,
      'files': replacements,
    };
    try {
      final root = Directory('$source/media');
      if (!await root.exists()) return result;
      for (final entity in root.listSync(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final relative = entity.path.substring(root.path.length + 1);
        final target = File('$targetRoot/$relative');
        await target.parent.create(recursive: true);
        String? previous;
        if (await target.exists()) {
          final backup = File('${rollback.path}/$relative');
          await backup.parent.create(recursive: true);
          await target.copy(backup.path);
          previous = backup.path;
        }
        replacements.add({'target': target.path, 'previous': previous});
        final next = await entity.copy('${target.path}.restore-next');
        await next.rename(target.path);
      }
      return result;
    } catch (_) {
      await _rollbackPreparedMedia(result);
      if (await rollback.exists()) await rollback.delete(recursive: true);
      rethrow;
    }
  }

  static Future<void> _rollbackPreparedMedia(
    Map<String, dynamic> replaced,
  ) async {
    for (final entry in (replaced['files'] as List).reversed) {
      final target = File(entry['target'] as String);
      if (entry['previous'] == null) {
        if (await target.exists()) await target.delete();
      } else {
        await File(entry['previous'] as String).copy(target.path);
      }
      final next = File('${target.path}.restore-next');
      if (await next.exists()) await next.delete();
    }
  }

  BackupPreview previewBackup(List<int> bytes) {
    final archive = _checkedArchive(bytes);
    final j = jsonMap(
      jsonDecode(
        utf8.decode(archive.findFile('manifest.json')!.content as List<int>),
      ),
    );
    return BackupPreview(
      createdAt: DateTime.parse(j['created_at'].toString()),
      events: (j['event_count'] as num).toInt(),
      words: (j['word_count'] as num).toInt(),
      mediaFiles: archive.files
          .where((f) => f.name.startsWith('media/'))
          .length,
      generationId: j['generation_id'].toString(),
    );
  }

  Future<void> restoreBackup(List<int> bytes, {required bool confirmed}) async {
    if (!confirmed) throw StateError('恢复需要明确确认');
    final archive = _checkedArchive(bytes);
    final snapshot = jsonMap(
      jsonDecode(
        utf8.decode(archive.findFile('state.json')!.content as List<int>),
      ),
    );
    final version = snapshot['content_version'].toString();
    final retainedContent = <String, List<WordEntry>>{};
    final contentPath = RegExp(r'^content/(.+)/words\.json$');
    for (final file in archive.files.where((file) => file.isFile)) {
      final match = contentPath.firstMatch(file.name);
      if (match == null) continue;
      retainedContent[match.group(1)!] = (jsonDecode(
        utf8.decode(file.content as List<int>),
      ) as List).map((e) => WordEntry.fromJson(jsonMap(e))).toList();
    }
    final restoredWords = retainedContent[version];
    if (restoredWords == null) {
      throw const FormatException('缺少恢复需要的内容版本');
    }
    final retainedPoints = <Map<String, dynamic>>[];
    bool mediaExists(String relative) =>
        archive.findFile('media/$relative')?.isFile == true;
    _validateSnapshot(
      snapshot,
      retainedContent: retainedContent,
      mediaExists: mediaExists,
    );
    var incomingSequence = _snapshotDeviceSequence(snapshot);
    final pointRecords = jsonDecode(
      utf8.decode(
        archive.findFile('restore-points.json')!.content as List<int>,
      ),
    ) as List;
    for (final record in pointRecords) {
      final pointJson = jsonMap(record);
      // Older exported lists contained metadata only. Do not fabricate a
      // restorable snapshot for those records.
      if (pointJson['snapshot'] == null) continue;
      final point = RestorePoint.fromJson(pointJson);
      final pointSnapshot = jsonMap(pointJson['snapshot']);
      _validateSnapshot(
        pointSnapshot,
        retainedContent: retainedContent,
        mediaExists: mediaExists,
      );
      incomingSequence = max(
        incomingSequence,
        _snapshotDeviceSequence(pointSnapshot),
      );
      final pointVersion = pointSnapshot['content_version'].toString();
      if (!retainedContent.containsKey(pointVersion)) {
        throw FormatException('备份缺少恢复点 ${point.id} 的内容版本 $pointVersion');
      }
      final events = (pointSnapshot['events'] as List? ?? [])
          .map((e) => LearningEvent.fromJson(jsonMap(e)))
          .toList();
      final eventIds = events.map((e) => e.eventId).toSet();
      if (!eventIds.containsAll(
        stringList(pointSnapshot['included_event_ids']),
      )) {
        throw FormatException('备份缺少恢复点 ${point.id} 的引用事件');
      }
      retainedPoints.add({'point': point.toJson(), 'snapshot': pointSnapshot});
    }
    final staging = Directory('$dataDir/restore-media-${_id('tmp')}');
    await staging.create(recursive: true);
    final replaced = <String, String?>{};
    try {
      for (final file in archive.files.where(
        (f) => f.name.startsWith('media/') && f.isFile,
      )) {
        final relative = file.name.substring(6);
        final target = File('${staging.path}/$relative');
        await target.parent.create(recursive: true);
        await target.writeAsBytes(file.content as List<int>);
      }
      await BackupArchive.validateMediaDirectory(
        staging.path,
        targetRoot: contentDir,
      );
      createRestorePoint(
        reason: 'before_restore',
        minimumDeviceSeq: incomingSequence,
      );
      final stagedFiles = await staging
          .list(recursive: true, followLinks: false)
          .toList();
      for (final entity in stagedFiles) {
        if (entity is File) {
          final relative = entity.path.substring(staging.path.length + 1);
          final target = File('$contentDir/$relative');
          await target.parent.create(recursive: true);
          if (await target.exists()) {
            final previous = File('${staging.path}/.previous/$relative');
            await previous.parent.create(recursive: true);
            await target.copy(previous.path);
            replaced[target.path] = previous.path;
          } else {
            replaced[target.path] = null;
          }
          await entity.copy(target.path);
        }
      }
      _restoreSnapshot(
        snapshot,
        contentVersion: version,
        restoredWords: restoredWords,
        retainedContent: retainedContent,
        retainedPoints: retainedPoints,
      );
    } catch (_) {
      for (final entry in replaced.entries.toList().reversed) {
        if (entry.value == null) {
          final target = File(entry.key);
          if (await target.exists()) await target.delete();
        } else {
          await File(entry.value!).copy(entry.key);
        }
      }
      rethrow;
    } finally {
      await staging.delete(recursive: true);
    }
  }

  void restoreCloudManifest(
    Map<String, dynamic> point, {
    required bool confirmed,
    String? pointId,
  }) {
    if (!confirmed) throw StateError('恢复需要明确确认');
    final manifest = point['manifest'] is Map
        ? jsonMap(point['manifest'])
        : point;
    final downloaded = _eventsFromCapture(manifest);
    final versions = stringList(manifest['content_versions']);
    final version = (manifest['content_version'] ?? versions.firstOrNull ?? '')
        .toString();
    final neededVersions = {
      ...versions,
      ..._requiredContentVersions({...manifest, 'content_version': version}),
    };
    final retained = <String, String>{};
    for (final needed in neededVersions) {
      final rows = db.select(
        'SELECT json FROM content_versions WHERE version=?',
        [needed],
      );
      if (rows.isEmpty) {
        throw StateError('缺少内容版本 $needed，请先补齐对应内容包或完整备份，再恢复此点');
      }
      retained[needed] = ContentVersionStore.text(rows.first['json']);
    }
    final contentJson = retained[version]!;
    if (manifest['content_sha256'] != null &&
        !_contentHashMatches(
          contentJson,
          manifest['content_sha256'].toString(),
        )) {
      throw StateError('保留内容与恢复点校验不一致，请先补齐对应内容版本');
    }
    final sourceGeneration =
        (manifest['generation_id'] ?? point['generation_id'] ?? 'initial')
            .toString();
    final snapshot = {
      'generation_id': sourceGeneration,
      'included_event_ids': manifest['active_event_ranges'] != null
          ? _eventsFromCapture(
              manifest,
              rangeKey: 'active_event_ranges',
              extraKey: 'extra_included_event_ids',
              legacyKey: 'included_event_ids',
            ).map((e) => e.eventId).toList()
          : stringList(manifest['included_event_ids']),
      'events': downloaded.map(_wireHistoryEvent).toList(),
      'shared_settings': jsonMap(manifest['shared_settings']),
      'local_settings': localSettings,
      'content_version': version,
      'tasks': manifest['tasks'] ?? [],
      'session': manifest['session'],
      'session_event_ids': manifest['session_event_ids'] ?? [],
      'session_drafts': manifest['session_drafts'] ?? {},
      'inline_sessions': manifest['inline_sessions'] ?? [],
      'active_session_id': manifest['active_session_id'],
      'pending_day_config': manifest['pending_day_config'] ?? {},
    };
    final restoredWords = (jsonDecode(contentJson) as List)
        .map((e) => WordEntry.fromJson(jsonMap(e)))
        .toList();
    _checkRestoreMedia(snapshot, restoredWords);
    _validateSnapshot(snapshot);
    createRestorePoint(
      reason: 'before_cloud_restore',
      minimumDeviceSeq: _snapshotDeviceSequence(snapshot),
    );
    _restoreSnapshot(
      snapshot,
      contentVersion: version,
      restoredWords: restoredWords,
      pointId: pointId ?? point['point_id']?.toString(),
    );
  }

  void restorePoint(String pointId, {required bool confirmed}) {
    if (!confirmed) throw StateError('恢复需要明确确认');
    final rows = db.select('SELECT snapshot FROM restore_points WHERE id=?', [
      pointId,
    ]);
    if (rows.isEmpty) throw StateError('恢复点不存在');
    final snapshot = LocalRestoreSnapshot.expand(
      db,
      jsonMap(jsonDecode(rows.first['snapshot'] as String)),
    );
    final version = snapshot['content_version'].toString();
    final content = db.select(
      'SELECT json FROM content_versions WHERE version=?',
      [version],
    );
    if (content.isEmpty) throw StateError('缺少恢复需要的内容版本，请先导入完整备份');
    _validateSnapshot(snapshot);
    createRestorePoint(
      reason: 'before_restore',
      minimumDeviceSeq: _snapshotDeviceSequence(snapshot),
    );
    _restoreSnapshot(
      snapshot,
      contentVersion: version,
      restoredWords: (jsonDecode(
        ContentVersionStore.text(content.first['json']),
      ) as List).map((e) => WordEntry.fromJson(jsonMap(e))).toList(),
      pointId: pointId,
    );
  }

  void _restoreSnapshot(
    Map<String, dynamic> snapshot, {
    required String contentVersion,
    required List<WordEntry> restoredWords,
    String? pointId,
    Map<String, List<WordEntry>> retainedContent = const {},
    List<Map<String, dynamic>> retainedPoints = const [],
  }) {
    final sourceSessions = _snapshotSessions(snapshot);
    final activeSourceId =
        snapshot['active_session_id'] ?? jsonMap(snapshot['session'])['id'];
    final beforeWords = _words;
    _words = restoredWords;
    _projection = null;
    _senseAliasCache = null;
    try {
      _transaction(() {
        for (final entry in retainedContent.entries) {
          _storeContentVersion(entry.key, entry.value, incomingLegacy: true);
        }
        final records = _packedSnapshotEvents(snapshot);
        final events = _expandSnapshotEvents(records).toList();
        for (var i = 0; i < events.length; i++) {
          _insertEvent(events[i], storedEvent: records[i]);
        }
        final prior = generationId;
        final baseRevision = workspaceRevision;
        final generation = _id('generation');
        final sourceGen = snapshot['generation_id'].toString();
        final included = {
          ...stringList(snapshot['included_event_ids']),
          ...events
              .where(
                (e) =>
                    e.generationId == sourceGen && e.type != 'history_imported',
              )
              .map((e) => e.eventId),
        };
        _setMeta('generation_id', generation);
        _appendHistoryImports(events);
        for (final entry in jsonMap(snapshot['content_retirements']).entries) {
          final key = 'content_retirements:${entry.key}';
          final existing = _meta(key);
          if (existing != null &&
              _canonical(jsonDecode(existing)) != _canonical(entry.value)) {
            throw StateError('旧内容版本的退休声明不一致，当前恢复点保持');
          }
          _setMeta(key, jsonEncode(entry.value));
        }
        for (final record in retainedPoints) {
          final point = RestorePoint.fromJson(jsonMap(record['point']));
          final pointSnapshot = LocalRestoreSnapshot.compactRetirements(
            db,
            LocalRestoreSnapshot.compactInline(db, jsonMap(record['snapshot'])),
          );
          db.execute('INSERT OR REPLACE INTO restore_points VALUES(?,?,?,?)', [
            point.id,
            point.createdAt.toIso8601String(),
            jsonEncode(point.toJson()),
            jsonEncode(pointSnapshot),
          ]);
        }
        _applyGenerationSettingsSnapshot(snapshot);
        _setMeta('included_event_ids', jsonEncode(included.toList()));
        _setMeta('content_version', contentVersion);
        _setMeta('generation_needs_publish', 'true');
        _setMeta('generation_base_revision', '$baseRevision');
        _storeContentVersion(
          contentVersion,
          restoredWords,
          incomingLegacy: true,
        );
        for (final entry in jsonMap(snapshot['content_metadata']).entries) {
          final current = jsonMap(
            jsonDecode(_meta('content_metadata:${entry.key}') ?? '{}'),
          );
          final incoming = jsonMap(entry.value);
          for (final key in ['senses', 'questions']) {
            final merged = jsonMap(current[key]);
            for (final item in jsonMap(incoming[key]).entries) {
              merged[item.key] = {
                ...jsonMap(merged[item.key]),
                ...jsonMap(item.value),
              };
            }
            current[key] = merged;
          }
          if (incoming['bind_module_audio'] == true) {
            current['bind_module_audio'] = true;
          }
          _setMeta('content_metadata:${entry.key}', jsonEncode(current));
        }
        for (final entry in jsonMap(
          snapshot['content_model_schemas'],
        ).entries) {
          final incoming = int.tryParse(entry.value.toString()) ?? 1;
          final existing =
              int.tryParse(_meta('content_model_schema:${entry.key}') ?? '') ??
              1;
          if (incoming > existing) {
            _setMeta('content_model_schema:${entry.key}', '$incoming');
          }
        }
        for (final e in jsonMap(snapshot['local_settings']).entries) {
          _writeSetting(e.key, e.value, shared: false);
        }
        for (final entry in snapshot['tasks'] as List? ?? []) {
          final json = jsonMap(entry);
          json['generation_id'] = generation;
          json['id'] =
              '$generation|${json['learning_day']}|${json['sense_id']}';
          _upsertTask(TaskEntry.fromJson(json));
        }
        final restoredSessions = <StudySession>[];
        for (final source in sourceSessions) {
          final json = {...source};
          json['generation_id'] = generation;
          json['id'] = _id('restored-session');
          restoredSessions.add(StudySession.fromJson(json));
        }
        // Publish each group as its own metadata event; the active group goes last.
        // This preserves multiple groups without one oversized restore payload.
        final orderedSessions = [
          for (var index = 0; index < sourceSessions.length; index++)
            if (sourceSessions[index]['id'] != activeSourceId)
              restoredSessions[index],
          for (var index = 0; index < sourceSessions.length; index++)
            if (sourceSessions[index]['id'] == activeSourceId)
              restoredSessions[index],
        ];
        for (final session in orderedSessions) {
          _persistSession(session);
          _append('session_saved', {'session': session.toJson()});
        }
        final activeCapture = _eventCapture(
          allEvents().where((e) => included.contains(e.eventId)).toList(),
        );
        _append('generation_restored', {
          'previous_generation_id': prior,
          'source_generation_id': sourceGen,
          'point_id': pointId,
          'included_event_ranges': activeCapture['ranges'],
          'extra_included_event_ids': activeCapture['extra_ids'],
          'content_version': contentVersion,
          ..._generationSettingsSnapshot(),
          'tasks': snapshot['tasks'] ?? [],
          'session': loadSession()?.toJson(),
          'session_ids': restoredSessions.map((session) => session.id).toList(),
          'active_session_id': loadSession()?.id,
        });
      });
    } catch (_) {
      _words = beforeWords;
      _projection = null;
      _senseAliasCache = null;
      rethrow;
    }
    _words = _contentWithMetadata(contentVersion, restoredWords);
    _projection = null;
    _senseAliasCache = null;
    _reconcileSenseTasks();
  }

  bool get generationNeedsPublish =>
      _meta('generation_needs_publish') == 'true';

  String? get pendingPairingGeneration => _meta('pairing_join_generation');

  void _ensurePairingReadyForLearning() {
    if (pendingPairingGeneration != null) {
      throw StateError('正在接入已有学习进度，完成首次同步后即可开始学习');
    }
  }

  /// Persist claim metadata before exposing the paired screen or starting sync.
  /// The marker survives restart and blocks new learning in the default branch.
  void preparePairingWorkspace(Map<String, dynamic> workspace) {
    final generation =
        (workspace['active_generation'] ?? workspace['generation_id'])
            ?.toString();
    if (generation == null || generation.isEmpty) {
      throw const FormatException('配对工作区缺少活动学习进度');
    }
    final canJoin = canJoinRemoteGeneration;
    final previousMarker = pendingPairingGeneration;
    _transaction(() {
      _setMeta(
        'workspace_revision',
        '${workspace['revision'] ?? workspaceRevision}',
      );
      _setMeta(
        'remote_workspace_config',
        jsonEncode(jsonMap(workspace['config'])),
      );
      if (generation != generationId) {
        _setMeta('pending_remote_generation', generation);
      } else {
        db.execute('DELETE FROM meta WHERE key=?', [
          'pending_remote_generation',
        ]);
      }
      if (canJoin) {
        // Even two default "initial" branches need the first complete cloud
        // history before this device may create its own learning groups.
        _setMeta('pairing_join_generation', generation);
      } else {
        db.execute('DELETE FROM meta WHERE key=?', ['pairing_join_generation']);
      }
    });
    if (previousMarker != null && pendingPairingGeneration == null) {
      _viewRevision++;
    }
  }

  /// Called after all history pages commit, using the latest server workspace.
  /// Existing devices without the claim marker retain explicit restore choices.
  void finishPairingWorkspace(Map<String, dynamic> workspace) {
    if (pendingPairingGeneration == null) return;
    final generation =
        (workspace['active_generation'] ?? workspace['generation_id'])
            ?.toString();
    if (generation == null || generation.isEmpty) {
      throw const FormatException('同步工作区缺少活动学习进度');
    }
    joinRemoteGeneration(
      generation,
      workspaceConfig: jsonMap(workspace['config']),
    );
    _transaction(() {
      _setMeta(
        'workspace_revision',
        '${workspace['revision'] ?? workspaceRevision}',
      );
      _setMeta(
        'remote_workspace_config',
        jsonEncode(jsonMap(workspace['config'])),
      );
      db.execute('DELETE FROM meta WHERE key=?', ['pairing_join_generation']);
    });
    _viewRevision++;
  }

  bool _rememberRemoteWorkspace(Map<String, dynamic> workspace) {
    final revision =
        (workspace['revision'] as num?)?.toInt() ?? workspaceRevision;
    // Event downloads and workspace requests can finish in a different order.
    // Old metadata must not undo a newer restore choice; its events still commit.
    if (revision < workspaceRevision) return false;
    final remoteGen =
        (workspace['active_generation'] ?? workspace['generation_id'])
            ?.toString();
    if (remoteGen != null && remoteGen != generationId) {
      _setMeta('pending_remote_generation', remoteGen);
    } else if (remoteGen == generationId && pendingRemoteGeneration != null) {
      db.execute('DELETE FROM meta WHERE key=?', ['pending_remote_generation']);
      _viewRevision++;
    }
    _setMeta('workspace_revision', '$revision');
    _setMeta('remote_workspace_config', jsonEncode(workspace['config'] ?? {}));
    return true;
  }

  bool generationPublished(
    Map<String, dynamic> workspace, {
    required String expectedGenerationId,
  }) => _transaction(() {
    // Publication can complete after a second local restore. Its response only
    // acknowledges the captured branch, never a newer local or remote branch.
    if (!_rememberRemoteWorkspace(workspace) ||
        generationId != expectedGenerationId ||
        (workspace['active_generation'] ?? workspace['generation_id']) !=
            expectedGenerationId) {
      return false;
    }
    _setMeta('generation_needs_publish', 'false');
    db.execute('DELETE FROM meta WHERE key=?', ['generation_base_revision']);
    return true;
  });

  /// A fresh installation may have scheduled tasks or lookup exposure, but must
  /// never silently abandon an answer, presented study group, or local restore.
  bool get canJoinRemoteGeneration {
    if (generationNeedsPublish) return false;
    const bootstrapEvents = {
      'task_scheduled',
      'task_cancelled',
      'lookup_revealed',
      'settings_changed',
      'restore_point',
      'content_revision',
      'content_migration',
    };
    return db
        .select('SELECT type FROM events WHERE device_id=?', [deviceId])
        .every((row) => bootstrapEvents.contains(row['type']));
  }

  /// Called only after the first complete history download. Joining an existing
  /// workspace is different from restoring its old content package: retain the
  /// installed dictionary, adopt the active learning branch, and replay its
  /// immutable history. A device with its own learning must resolve explicitly.
  void joinRemoteGeneration(
    String generation, {
    Map<String, dynamic> workspaceConfig = const {},
    bool confirmedLocalMigration = false,
  }) {
    if (generation == generationId) {
      // Literal "initial" does not mean that a new device has already adopted
      // this workspace's shared day/settings. Only its durable first-join
      // marker permits applying the remote baseline; ordinary reconnects must
      // not replay a stale baseline over later shared edits.
      if (pendingPairingGeneration != null && workspaceConfig.isNotEmpty) {
        _transaction(() {
          _applyGenerationSettingsSnapshot(
            const {},
            fallbackSharedSettings: workspaceConfig,
          );
          _rebuildSharedSettingWinners();
        });
      }
      ensureTodayPlan();
      return;
    }
    final migratingLocal = !canJoinRemoteGeneration && confirmedLocalMigration;
    if (!canJoinRemoteGeneration && !migratingLocal) {
      throw StateError('本机已有学习记录，不能自动切换学习进度；请保留记录并明确选择合并方式');
    }
    final events = _orderedEvents();
    final localBranch = events
        .where(
          (event) =>
              event.deviceId == deviceId &&
              event.generationId == generationId &&
              event.type != 'history_imported',
        )
        .toList();
    if (migratingLocal) {
      if (generationId != 'initial' || generationNeedsPublish) {
        throw StateError('此分支不能作为新设备接入修复迁入，请保留记录并使用明确的恢复流程');
      }
      final ownGroups = localBranch
          .where((event) => event.type == 'session_saved')
          .map((event) => jsonMap(event.payload['session'])['id'])
          .toSet();
      final candidates = _generationSessionEvents(generationId);
      if (ownGroups.any((id) {
        final winner = _sessionWinner(
          candidates.where(
            (event) => jsonMap(event.payload['session'])['id'] == id,
          ),
        );
        final session = StudySession.fromJson(
          jsonMap(winner.payload['session']),
        );
        reconcileSessionContent(session);
        return session.stage != SessionStage.result;
      })) {
        throw StateError('本机仍有未完成小组，请保留进度并先处理这些小组，再接入已有学习进度');
      }
    }
    final branch = events
        .where((event) => event.generationId == generation)
        .toList();
    final restore = branch
        .where((event) => event.type == 'generation_restored')
        .lastOrNull;
    if (generation != 'initial' && restore == null) {
      throw StateError('活动学习进度尚未完整下载，请先完成同步');
    }
    final included = <String>{
      if (restore != null)
        ..._eventsFromCapture(
          restore.payload,
          rangeKey: 'included_event_ranges',
          extraKey: 'extra_included_event_ids',
          legacyKey: 'included_event_ids',
        ).map((event) => event.eventId),
      for (final event in branch.where(
        (event) => event.type == 'archive_migrated',
      ))
        ..._eventsFromCapture(
          event.payload,
          rangeKey: 'source_event_ranges',
          extraKey: 'extra_source_event_ids',
          legacyKey: 'source_event_ids',
        ).map((source) => source.eventId),
    };
    final localToMigrate = migratingLocal
        ? localBranch
              .where((event) => !included.contains(event.eventId))
              .toList()
        : <LearningEvent>[];
    // Preserve this fresh device's own reading/automatic correction evidence;
    // sharing the old literal "initial" name does not admit other old devices.
    final carry = migratingLocal
        ? <LearningEvent>[]
        : events
              .where(
                (event) =>
                    event.deviceId == deviceId &&
                    event.generationId != generation &&
                    !included.contains(event.eventId) &&
                    (event.type == 'lookup_revealed' ||
                        event.type == 'content_revision' ||
                        event.type == 'content_migration'),
              )
              .toList();
    included.addAll(carry.map((event) => event.eventId));
    _transaction(() {
      _setMeta('generation_id', generation);
      _setMeta('included_event_ids', jsonEncode(included.toList()));
      _projection = null;
      _senseAliasCache = null;
      _taskCompletionCache = null;
      _applyGenerationSettingsSnapshot(
        restore?.payload ?? {},
        fallbackSharedSettings: workspaceConfig,
      );
      for (final value in restore?.payload['tasks'] as List? ?? []) {
        final task = jsonMap(value);
        task['generation_id'] = generation;
        task['id'] = '$generation|${task['learning_day']}|${task['sense_id']}';
        _upsertTask(TaskEntry.fromJson(task));
      }
      if (restore?.payload['session'] != null) {
        _persistSession(
          StudySession.fromJson(jsonMap(restore!.payload['session'])),
          authoritative: true,
        );
      }
      final sessionHeads = <String, LearningEvent>{};
      for (final event in branch) {
        if (event.type == 'task_scheduled' || event.type == 'task_updated') {
          if (event.type == 'task_scheduled') _recordTaskRevival(event);
          _upsertTask(TaskEntry.fromJson(jsonMap(event.payload['task'])));
        }
        if (event.type == 'task_cancelled' || event.type == 'task_replaced') {
          _recordTaskCancellation(event);
        }
        if (event.type == 'session_saved') {
          sessionHeads[jsonMap(event.payload['session'])['id'].toString()] =
              event;
        }
      }
      _rebuildSharedSettingWinners();
      for (final event in sessionHeads.values) {
        _applySessionEvent(event, updateActiveWinner: false);
      }
      if (sessionHeads.isNotEmpty) {
        _setMeta(
          'active_session_winner:$generation',
          _activeSessionWinner(generation).encode(),
        );
      }
      if (carry.isNotEmpty) {
        final capture = _eventCapture(carry);
        _append('archive_migrated', {
          'source_event_ranges': capture['ranges'],
          'extra_source_event_ids': capture['extra_ids'],
        });
      }
      if (localToMigrate.isNotEmpty) _includeArchivedOriginals(localToMigrate);
      _setMeta('generation_needs_publish', 'false');
      db.execute('DELETE FROM meta WHERE key=?', ['pending_remote_generation']);
      db.execute('DELETE FROM meta WHERE key=?', ['generation_base_revision']);
    });
    _projection = null;
    _senseAliasCache = null;
    _applyPendingDayConfig();
    _reconcileSenseTasks();
    ensureTodayPlan();
  }

  void applyRemoteGeneration(String generation, {required bool confirmed}) {
    if (!confirmed) throw StateError('应用另一设备的恢复需要明确确认');
    final restore = allEvents()
        .where(
          (e) =>
              e.generationId == generation && e.type == 'generation_restored',
        )
        .lastOrNull;
    if (restore == null) throw StateError('恢复信息尚未同步，请先同步补齐');
    final included = _eventsFromCapture(
      restore.payload,
      rangeKey: 'included_event_ranges',
      extraKey: 'extra_included_event_ids',
      legacyKey: 'included_event_ids',
    ).map((e) => e.eventId).toList();
    final missing = included.toSet().difference(
      allEvents().map((e) => e.eventId).toSet(),
    );
    if (missing.isNotEmpty) {
      throw StateError('恢复所需历史尚未同步，请先补齐 ${missing.length} 条事件');
    }
    final version = (restore.payload['content_version'] ?? contentVersion)
        .toString();
    final content = db.select(
      'SELECT json FROM content_versions WHERE version=?',
      [version],
    );
    if (content.isEmpty) {
      throw StateError('缺少恢复需要的内容版本 $version，请先导入完整备份或保留内容包');
    }
    _validateSnapshot({
      ...restore.payload,
      'content_version': version,
      'included_event_ids': included,
      'events': db
          .select('SELECT json FROM events ORDER BY occurred_at,event_id')
          .map((row) => jsonMap(jsonDecode(row['json'] as String)))
          .toList(),
    });
    createRestorePoint(reason: 'before_remote_restore');
    final beforeWords = _words;
    _words = _contentWithMetadata(
      version,
      (jsonDecode(ContentVersionStore.text(content.first['json'])) as List)
          .map((json) => WordEntry.fromJson(jsonMap(json)))
          .toList(),
    );
    _projection = null;
    _senseAliasCache = null;
    try {
      _transaction(() {
        _setMeta('generation_id', generation);
        _applyGenerationSettingsSnapshot(
          restore.payload,
          fallbackSharedSettings: jsonMap(
            jsonDecode(_meta('remote_workspace_config') ?? '{}'),
          ),
        );
        _setMeta('included_event_ids', jsonEncode(included));
        _setMeta('content_version', version);
        for (final taskJson in restore.payload['tasks'] as List? ?? []) {
          final json = jsonMap(taskJson);
          json['generation_id'] = generation;
          json['id'] =
              '$generation|${json['learning_day']}|${json['sense_id']}';
          _upsertTask(TaskEntry.fromJson(json));
        }
        if (restore.payload['session'] != null) {
          _persistSession(
            StudySession.fromJson(jsonMap(restore.payload['session'])),
            authoritative: true,
          );
        }
        for (final event in allEvents().where(
          (e) => e.generationId == generation,
        )) {
          _applySharedSettingEvent(event);
          if (event.type == 'task_scheduled' || event.type == 'task_updated') {
            if (event.type == 'task_scheduled') _recordTaskRevival(event);
            final task = TaskEntry.fromJson(jsonMap(event.payload['task']));
            final previous = _taskById(task.id);
            task.completed = task.completed || previous?.completed == true;
            task.started = task.started || previous?.started == true;
            _upsertTask(task);
          }
          if (event.type == 'task_cancelled' || event.type == 'task_replaced') {
            _recordTaskCancellation(event);
          }
          if (event.type == 'archive_migrated') {
            final included = {
              ...stringList(jsonDecode(_meta('included_event_ids') ?? '[]')),
              ..._eventsFromCapture(
                event.payload,
                rangeKey: 'source_event_ranges',
                extraKey: 'extra_source_event_ids',
                legacyKey: 'source_event_ids',
              ).map((e) => e.eventId),
            };
            _setMeta('included_event_ids', jsonEncode(included.toList()));
          }
          if (event.type == 'session_saved') {
            _applySessionEvent(event);
          }
        }
        db.execute('DELETE FROM meta WHERE key=?', [
          'pending_remote_generation',
        ]);
        _setMeta('generation_needs_publish', 'false');
        db.execute('DELETE FROM meta WHERE key=?', [
          'generation_base_revision',
        ]);
      });
    } catch (_) {
      _words = beforeWords;
      _projection = null;
      _senseAliasCache = null;
      rethrow;
    }
    _projection = null;
    _applyPendingDayConfig();
    _senseAliasCache = null;
    _reconcileSenseTasks();
  }

  void _appendHistoryImports(List<LearningEvent> events) {
    const limit = 120 * 1024;
    const recoveryLimit = 512 * 1024;
    const singleCarrierLimit = 576 * 1024;
    var batch = <Map<String, dynamic>>[];
    Map<String, dynamic> payload(List<Map<String, dynamic>> values) => {
      'format': 1,
      'events': values,
      'learning_day_config_version':
          sharedSettings['learning_day_config_version'],
    };
    final originals = <String, Map<String, dynamic>>{
      for (final event in events)
        if (event.type != 'history_imported' &&
            _meta('cloud_known:${event.eventId}') != 'true')
          event.eventId: SessionEventStore.wire(db, _wireHistoryEvent(event)),
    };
    final remaining = {...originals};
    final visiting = <String>{};
    final order = <String>[];
    // Source timestamps can run backwards. Sequence the ancestor ahead of
    // its patch so a fresh device can adopt one upload page at a time.
    void visit(String id) {
      final original = remaining[id];
      if (original == null) return;
      if (!visiting.add(id)) {
        throw const FormatException('学习小组事件引用存在循环');
      }
      final base = jsonMap(original['payload'])['session_base'];
      if (base is String) visit(base);
      visiting.remove(id);
      remaining.remove(id);
      order.add(id);
    }

    for (final id in originals.keys) {
      visit(id);
    }
    for (final id in order) {
      final json = originals[id]!;
      final event = LearningEvent.fromJson(json);
      final singlePayload = payload([json]);
      final singleBytes = utf8.encode(jsonEncode(singlePayload)).length;
      if (singleBytes > limit) {
        final recovery = const {
          'content_revision',
          'restore_point',
          'generation_restored',
        }.contains(event.type);
        if (!recovery ||
            utf8.encode(jsonEncode(event.payload)).length > recoveryLimit ||
            singleBytes > singleCarrierLimit) {
          throw StateError('历史事件 ${event.eventId} 超出单条同步大小，请先处理此记录');
        }
        if (batch.isNotEmpty) {
          _append('history_imported', payload(batch));
          batch = [];
        }
        // Carry one valid recovery original intact, allowing space for its
        // immutable header. Ordinary events retain the 120 KiB batch budget.
        _append('history_imported', singlePayload);
        continue;
      }
      if (batch.isNotEmpty &&
          utf8.encode(jsonEncode(payload([...batch, json]))).length > limit) {
        _append('history_imported', payload(batch));
        batch = [];
      }
      batch.add(json);
    }
    if (batch.isNotEmpty) _append('history_imported', payload(batch));
  }

  void migrateArchivedEvents(List<String> eventIds, {required bool confirmed}) {
    if (!confirmed) throw StateError('迁入旧端事件需要再次确认');
    final archived = archivedEvents().map((e) => e.eventId).toSet();
    if (!eventIds.every(archived.contains)) throw ArgumentError('包含非归档事件');
    final originals = allEvents()
        .where(
          (event) =>
              eventIds.contains(event.eventId) &&
              event.type != 'history_imported',
        )
        .toList();
    _transaction(() => _includeArchivedOriginals(originals));
    _projection = null;
  }

  // Shared by explicit archived-history recovery and the confirmed repair of a
  // new device that already learned in its default branch. Caller owns the
  // transaction and has scoped/confirmed the original immutable events.
  void _includeArchivedOriginals(List<LearningEvent> originals) {
    _appendHistoryImports(originals);
    final included = {
      ...stringList(jsonDecode(_meta('included_event_ids') ?? '[]')),
      ...originals.map((event) => event.eventId),
    };
    _setMeta('included_event_ids', jsonEncode(included.toList()));
    final capture = _eventCapture(originals);
    _append('archive_migrated', {
      'source_event_ranges': capture['ranges'],
      'extra_source_event_ids': capture['extra_ids'],
    });
    // Inclusion can revive an answer whose old correction remains archived.
    // Recheck the now-active immutable input before constructing any task proof.
    final affected = _contentReviewAnswerIds(candidates: originals);
    if (affected.isNotEmpty) _appendContentInputRevision(affected);
    _projection = null;
    final answeredToday = originals
        .where(
          (event) => event.type == 'answer' && event.learningDay == learningDay,
        )
        .map((event) => _resolveSenseId(event.payload['sense_id'].toString()))
        .toSet();
    for (final senseId in answeredToday) {
      if (sense(senseId) == null) continue;
      final p = progress(senseId);
      final task = _ensureTask(
        senseId,
        kind:
            p.firstCompletedLearningDay != null &&
                p.firstCompletedLearningDay!.compareTo(learningDay) < 0
            ? 'review'
            : 'new',
      );
      task.started = true;
      final todayKinds = p.answers
          .where(
            (event) =>
                event.learningDay == learningDay &&
                p.effectiveOutcomes[event.eventId] == AnswerOutcome.independent,
          )
          .map((event) => event.payload['kind'].toString())
          .toSet();
      task.completed = QuizKind.values.every(
        (kind) => todayKinds.contains(kind.name),
      );
      _upsertTask(task);
      _append('task_updated', {
        'task': task.toJson(),
        'migrated_answer_ids': originals
            .where(
              (event) =>
                  event.type == 'answer' &&
                  _resolveSenseId(event.payload['sense_id'].toString()) ==
                      senseId,
            )
            .map((event) => event.eventId)
            .toList(),
      });
    }
    _projection = null;
  }

  void resetLearning({required bool confirmed}) {
    if (!confirmed) throw StateError('重置需要明确确认');
    createRestorePoint(reason: 'before_reset');
    _transaction(() {
      final old = generationId;
      final baseRevision = workspaceRevision;
      final settingsSnapshot = _generationSettingsSnapshot();
      _setMeta('generation_id', _id('generation'));
      _applyGenerationSettingsSnapshot(settingsSnapshot);
      _setMeta('included_event_ids', '[]');
      _setMeta('generation_needs_publish', 'true');
      _setMeta('generation_base_revision', '$baseRevision');
      _append('generation_restored', {
        'previous_generation_id': old,
        'included_event_ids': [],
        'reset': true,
        'content_version': contentVersion,
        ...settingsSnapshot,
      });
    });
    _projection = null;
  }

  String exportCsv() {
    String cell(Object? value) =>
        '"${(value ?? '').toString().replaceAll('"', '""')}"';
    final lines = [
      'event_id,device_id,generation_id,occurred_at,learning_day,word_id,sense_id,kind,question_id,raw_answer,outcome,active',
    ];
    final included = stringList(jsonDecode(_meta('included_event_ids') ?? '[]'))
        .toSet();
    for (final event in allEvents().where((e) => e.type == 'answer')) {
      final p = event.payload;
      lines.add(
        [
          event.eventId,
          event.deviceId,
          event.generationId,
          event.utc.toIso8601String(),
          event.learningDay,
          p['word_id'],
          p['sense_id'],
          p['kind'],
          p['question_id'],
          p['raw_answer'],
          p['outcome'],
          event.generationId == generationId ||
              included.contains(event.eventId),
        ].map(cell).join(','),
      );
    }
    return '\uFEFF${lines.join('\r\n')}';
  }

  void close() {
    _closed = true;
    db.close();
  }
}
