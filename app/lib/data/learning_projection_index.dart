import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import '../domain/models.dart';

/// Disposable, local-only derived data. Bump for changes to evidence folding,
/// legacy correctness derivation, catalog interpretation, source compatibility,
/// completion proofs or the encoding below. Evidence index editions also
/// participate directly in the catalog key.
class LearningProjectionIndex {
  static const version = 2;
  static void ensureSchema(Database db) => db.execute('''
    CREATE TABLE IF NOT EXISTS learning_projection_head(
      id INTEGER PRIMARY KEY CHECK(id=1),version INTEGER NOT NULL,
      stamp TEXT NOT NULL,catalog TEXT NOT NULL,progress_count INTEGER NOT NULL,
      proof_count INTEGER NOT NULL,media_count INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS learning_projection_base(
      id INTEGER PRIMARY KEY CHECK(id=1),file TEXT NOT NULL,patch_count INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS learning_projection_cells(
      kind TEXT NOT NULL,key TEXT NOT NULL,value TEXT NOT NULL,checksum TEXT NOT NULL,
      PRIMARY KEY(kind,key)) WITHOUT ROWID;
  ''');

  // A retained edition gaining a point index can change legacy correctness.
  static String catalog(Database db) => jsonEncode([
    db
        .select('SELECT schema_version FROM learning_event_state WHERE id=1')
        .firstOrNull?['schema_version'],
    for (final row in db.select(
      'SELECT version,source_bytes,source_imported_at '
      'FROM content_index_sources ORDER BY version',
    ))
      [row['version'], row['source_bytes'], row['source_imported_at']],
  ]);

  static List<String> _ids(Iterable<LearningEvent> events) =>
      events.map((e) => e.eventId).toList();
  static Map<String, dynamic> _kinds(
    Map<QuizKind, List<LearningEvent>> value,
  ) => value.map((k, events) => MapEntry(k.name, _ids(events)));
  static Map<String, String> _outcomes(Map<String, AnswerOutcome> values) =>
      values.map((id, value) => MapEntry(id, value.name));

  static Map<String, dynamic> _encode(SenseProgress p) => {
    'word': p.wordId,
    'answers': _ids(p.answers),
    'independent': _kinds(p.independent),
    'failures': _kinds(p.failures),
    'unresolved': p.unresolvedFailureIds.toList(),
    'disputed': p.disputedIds.toList(),
    'outcomes': _outcomes(p.effectiveOutcomes),
    'first': p.firstCompletedAt?.toIso8601String(),
    'initial': p.recordedInitialCompletionAt?.toIso8601String(),
    'initialDay': p.recordedInitialCompletionLearningDay,
    'last': p.lastComprehensiveAt?.toIso8601String(),
    'due': p.dueAt?.toIso8601String(),
    'level': p.reviewLevel,
    'reviews': _ids(p.validReviews),
    'recovery': p.effectiveReviewRecovery,
    'reviewDays': p.effectiveReviewLearningDays,
    'reviewTimes': p.effectiveReviewTimes.map(
      (id, t) => MapEntry(id, t.toIso8601String()),
    ),
    'firstDay': p.firstCompletedLearningDay,
    'lastDay': p.lastComprehensiveLearningDay,
    'dueDay': p.dueLearningDay,
  };

  static Map<String, AnswerOutcome> _readOutcomes(Object? value) =>
      (value as Map).cast<String, String>().map(
        (id, name) => MapEntry(id, AnswerOutcome.values.byName(name)),
      );

  static SenseProgress _decode(
    String id,
    Map p,
    Map<String, LearningEvent> events,
  ) {
    List<LearningEvent> list(Object? ids) => [
      for (final key in (ids as List).cast<String>()) events[key]!,
    ];
    Map<QuizKind, List<LearningEvent>> kinds(Map values) => {
      for (final k in QuizKind.values) k: list(values[k.name]),
    };
    DateTime? time(String field) =>
        p[field] == null ? null : DateTime.parse(p[field] as String);
    return SenseProgress(
      senseId: id,
      wordId: p['word'] as String,
      answers: list(p['answers']),
      independent: kinds(p['independent'] as Map),
      failures: kinds(p['failures'] as Map),
      unresolvedFailureIds: (p['unresolved'] as List).cast<String>().toSet(),
      disputedIds: (p['disputed'] as List).cast<String>().toSet(),
      effectiveOutcomes: _readOutcomes(p['outcomes']),
      firstCompletedAt: time('first'),
      recordedInitialCompletionAt: time('initial'),
      recordedInitialCompletionLearningDay: p['initialDay'] as String?,
      lastComprehensiveAt: time('last'),
      dueAt: time('due'),
      reviewLevel: p['level'] as int,
      validReviews: list(p['reviews']),
      effectiveReviewRecovery: Map<String, bool>.from(p['recovery'] as Map),
      effectiveReviewLearningDays: Map<String, String>.from(
        p['reviewDays'] as Map,
      ),
      effectiveReviewTimes: (p['reviewTimes'] as Map)
          .cast<String, String>()
          .map((id, t) => MapEntry(id, DateTime.parse(t))),
      firstCompletedLearningDay: p['firstDay'] as String?,
      lastComprehensiveLearningDay: p['lastDay'] as String?,
      dueLearningDay: p['dueDay'] as String?,
    );
  }

  static String _digest(String kind, String key, String encoded) => sha256
      .convert(utf8.encode('$kind:${key.length}:$key$encoded'))
      .toString();

  static final _name = RegExp(r'^[0-9a-f]{32}-[0-9a-f]{64}$');
  static Directory _directory(String dataDir) =>
      Directory('$dataDir/learning-projection-cache');
  static File _file(String dataDir, String key, String extension) {
    if (!_name.hasMatch(key)) {
      throw const FormatException('Invalid projection filename');
    }
    return File('${_directory(dataDir).path}/$key.$extension');
  }

  static ProjectionRows? read(
    Database db,
    String dataDir,
    String stamp,
    Map<String, LearningEvent> events,
    String? Function(String) audioDigest,
  ) {
    final heads = db.select(
      'SELECT h.*,b.file,b.patch_count FROM learning_projection_head h '
      'JOIN learning_projection_base b USING(id) WHERE h.id=1 AND h.version=? AND h.stamp=?',
      [version, stamp],
    );
    if (heads.isEmpty || heads.single['catalog'] != catalog(db)) return null;
    final head = heads.single, name = head['file'] as String;
    final bytes = _file(dataDir, name, 'base').readAsBytesSync();
    if (sha256.convert(bytes).toString() != name.substring(33)) return null;
    final base = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final progress = base['progress'] as Map<String, dynamic>,
        proofs = base['proof'] as Map<String, dynamic>,
        media = Map<String, String?>.from(base['media'] as Map);
    final cells = db.select('SELECT * FROM learning_projection_cells');
    if (cells.length != head['patch_count']) return null;
    for (final row in cells) {
      final kind = row['kind'] as String,
          key = row['key'] as String,
          encoded = row['value'] as String;
      if (_digest(kind, key, encoded) != row['checksum']) return null;
      final value = jsonDecode(encoded);
      switch (kind) {
        case 'progress':
          progress[key] = value;
        case 'proof':
          if (value == null) {
            proofs.remove(key);
          } else {
            proofs[key] = value;
          }
        case 'media':
          media[key] = value as String?;
        default:
          return null;
      }
    }
    if (progress.length != head['progress_count'] ||
        proofs.length != head['proof_count'] ||
        media.length != head['media_count']) {
      return null;
    }
    for (final item in media.entries) {
      if (audioDigest(item.key) != item.value) return null;
    }
    final decoded = progress.map(
      (id, p) => MapEntry(id, _decode(id, p as Map, events)),
    );
    final outcomes = _readOutcomes(base['other_outcomes']);
    for (final p in decoded.values) {
      outcomes.addAll(p.effectiveOutcomes);
    }
    return ProjectionRows(
      decoded,
      outcomes,
      proofs.map(
        (key, v) => MapEntry(key, (v as List).cast<Map<String, dynamic>>()),
      ),
      base['aliases'] == null
          ? null
          : Map<String, String>.from(base['aliases'] as Map),
      media,
    );
  }

  static List<List<String>> _cells(
    Map<String, SenseProgress> progress,
    Map<String, List<Map<String, dynamic>>> proofs,
    Map<String, String?> media,
    Map<String, Object?> metadata,
  ) {
    List<String> cell(String kind, String key, Object? value) {
      final encoded = jsonEncode(value);
      return [kind, key, encoded, _digest(kind, key, encoded)];
    }

    return [
      for (final e in progress.entries)
        cell('progress', e.key, _encode(e.value)),
      for (final e in proofs.entries) cell('proof', e.key, e.value),
      for (final e in media.entries) cell('media', e.key, e.value),
      for (final e in metadata.entries) cell('meta', e.key, e.value),
    ];
  }

  static void _put(Database db, List<List<String>> cells) {
    final put = db.prepare(
      'INSERT OR REPLACE INTO learning_projection_cells VALUES(?,?,?,?)',
    );
    try {
      for (final cell in cells) {
        put.execute(cell);
      }
    } finally {
      put.close();
    }
  }

  // The worker writes only to a new private file. It never takes a write lock
  // on the user's event database while foreground answers/drafts are saving.
  static String stage(String dataDir, ProjectionRows rows) {
    final other = Map.of(rows.outcomes);
    for (final p in rows.progress.values) {
      for (final id in p.effectiveOutcomes.keys) {
        other.remove(id);
      }
    }
    final bytes = utf8.encode(
      jsonEncode({
        'progress': rows.progress.map((key, p) => MapEntry(key, _encode(p))),
        'proof': rows.proofs,
        'media': rows.media,
        'aliases': rows.aliases,
        'other_outcomes': _outcomes(other),
      }),
    );
    final directory = _directory(dataDir)..createSync(recursive: true);
    // An interrupted worker may leave an unpublished temporary file. Published
    // files are retired exclusively by their publishing connection below.
    final cutoff = DateTime.now().subtract(const Duration(days: 1));
    for (final f in directory.listSync(followLinks: false).whereType<File>()) {
      final name = f.uri.pathSegments.last;
      if (name.endsWith('.pending') &&
          _name.hasMatch(name.substring(0, name.length - 8))) {
        try {
          if (f.lastModifiedSync().isBefore(cutoff)) f.deleteSync();
        } on FileSystemException {
          // Another worker or an open reader can win cleanup. Retry next publish.
        }
      }
    }
    final random = Random.secure();
    final nonce = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final name = '$nonce-${sha256.convert(bytes)}';
    final file = _file(dataDir, name, 'pending');
    try {
      file.writeAsBytesSync(bytes, flush: true);
    } catch (_) {
      discard(dataDir, name);
      rethrow;
    }
    return name;
  }

  static void discard(String dataDir, String name) {
    try {
      _file(dataDir, name, 'pending').deleteSync();
    } on FileSystemException {
      // Another worker or an open reader can win cleanup. Retry next publish.
    }
  }

  // Caller holds BEGIN IMMEDIATE on the application connection. Unique
  // names cannot be republished, so retired names can safely be unlinked
  // after commit. Even an interrupted publish only leaves disposable data.
  static List<String> publish(
    Database db,
    String dataDir,
    String name,
    String stamp,
    String catalogKey,
    int nProgress,
    int nProofs,
    int nMedia,
  ) {
    _file(
      dataDir,
      name,
      'pending',
    ).renameSync(_file(dataDir, name, 'base').path);
    final retired = <String>[];
    for (final f in _directory(
      dataDir,
    ).listSync(followLinks: false).whereType<File>()) {
      final file = f.uri.pathSegments.last;
      if (!file.endsWith('.base')) continue;
      final key = file.substring(0, file.length - 5);
      if (key != name && _name.hasMatch(key)) retired.add(key);
    }
    db.execute('DELETE FROM learning_projection_cells');
    db.execute(
      'INSERT OR REPLACE INTO learning_projection_head VALUES(1,?,?,?,?,?,?)',
      [version, stamp, catalogKey, nProgress, nProofs, nMedia],
    );
    db.execute(
      'INSERT OR REPLACE INTO learning_projection_base VALUES(1,?,0)',
      [name],
    );
    return retired;
  }

  static void retire(String dataDir, Iterable<String> names) {
    for (final name in names) {
      try {
        _file(dataDir, name, 'base').deleteSync();
      } on FileSystemException {
        // Another worker or an open reader can win cleanup. Retry next publish.
      }
    }
  }

  // A local response only changes one sense and its day proofs. Persist that
  // patch under a savepoint, including inside an enclosing answer transaction.
  static void patch(
    Database db, {
    required String from,
    required String to,
    required Map<String, SenseProgress> progress,
    required Map<String, List<Map<String, dynamic>>> proofs,
    required Iterable<String> removedProofs,
    required Map<String, String?> media,
    required int progressCount,
    required int proofCount,
    required int mediaCount,
  }) {
    db.execute('SAVEPOINT learning_projection_patch');
    try {
      db.execute(
        'UPDATE learning_projection_head SET stamp=?,progress_count=?,proof_count=?,media_count=? '
        'WHERE id=1 AND version=? AND stamp=?',
        [to, progressCount, proofCount, mediaCount, version, from],
      );
      if (db.updatedRows == 1) {
        final cells = _cells(progress, proofs, media, {});
        for (final key in removedProofs) {
          cells.add(['proof', key, 'null', _digest('proof', key, 'null')]);
        }
        if (cells.isNotEmpty) {
          _put(db, cells);
          db.execute(
            'UPDATE learning_projection_base SET patch_count=(SELECT count(*) FROM learning_projection_cells) WHERE id=1',
          );
        }
      }
      db.execute('RELEASE learning_projection_patch');
    } catch (_) {
      db.execute('ROLLBACK TO learning_projection_patch');
      db.execute('RELEASE learning_projection_patch');
      rethrow;
    }
  }
}

class ProjectionRows {
  final Map<String, SenseProgress> progress;
  final Map<String, AnswerOutcome> outcomes;
  final Map<String, List<Map<String, dynamic>>> proofs;
  final Map<String, String>? aliases;
  final Map<String, String?> media;
  const ProjectionRows(
    this.progress,
    this.outcomes,
    this.proofs,
    this.aliases,
    this.media,
  );
}
