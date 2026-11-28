import 'dart:convert';
import 'dart:isolate';

import 'package:sqlite3/sqlite3.dart';

import '../domain/models.dart';
import 'content_version_store.dart';

/// A disposable projection of immutable content. Learning and search need IDs,
/// definitions and admission flags, not every example, source and question.
/// The original version row remains the authority for backup and restoration.
class ContentIndex {
  static const _summaryVersion = 4;
  static void ensureSchema(Database db) {
    db.execute('''
      CREATE INDEX IF NOT EXISTS content_versions_identity
        ON content_versions(version,imported_at);
      CREATE TABLE IF NOT EXISTS content_index_sources (
        version TEXT PRIMARY KEY, source_bytes INTEGER NOT NULL,
        source_imported_at TEXT NOT NULL, metadata TEXT NOT NULL,
        summary_json TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS content_index_senses (
        version TEXT NOT NULL, sense_id TEXT NOT NULL, word_id TEXT NOT NULL,
        PRIMARY KEY(version,sense_id));
      CREATE TABLE IF NOT EXISTS content_index_words (
        version TEXT NOT NULL, word_id TEXT NOT NULL, json TEXT NOT NULL,
        PRIMARY KEY(version,word_id));
    ''');
  }

  static Future<List<WordEntry>?> read(
    Database db,
    String version,
    String metadata,
  ) async {
    final summary = _summary(db, version, metadata);
    if (summary == null) return null;
    return fromSummary(db, version, await _decodeSummary(summary));
  }

  /// For an existing background worker's consistent read transaction. Callers
  /// must not send these lazy entries or their database connection back to UI.
  static List<WordEntry>? readInWorker(
    Database db,
    String version,
    String metadata,
  ) {
    final summary = _summary(db, version, metadata);
    return summary == null
        ? null
        : fromSummary(db, version, jsonDecode(summary) as List);
  }

  /// Startup must not fetch a large SQLite TEXT value on the interface isolate.
  /// Return only its compact decoded projection; live entries retain the main
  /// connection, never the worker connection that is closed before returning.
  static Future<List<WordEntry>?> readFromPath(
    Database db,
    String path,
    String version,
    String metadata,
  ) async {
    final decoded = await _readSummaryFromPath(path, version, metadata);
    if (decoded == null) return null;
    final words = <WordEntry>[];
    for (var i = 0; i < decoded.length; i++) {
      words.add(IndexedWordEntry(db, version, jsonMap(decoded[i])));
      if ((i + 1) % 128 == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    return words;
  }

  static Future<List<dynamic>?> _readSummaryFromPath(
    String path,
    String version,
    String metadata,
  ) => Isolate.run(() {
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      final summary = _summary(db, version, metadata);
      return summary == null ? null : jsonDecode(summary) as List;
    } finally {
      db.close();
    }
  });

  static String? _summary(Database db, String version, String metadata) {
    final rows = db.select(
      '''
      SELECT i.summary_json FROM content_index_sources i
      JOIN content_versions c ON c.version=i.version
      WHERE i.version=? AND i.metadata=?
        AND i.source_imported_at=c.imported_at
    ''',
      [version, '$_summaryVersion:$metadata'],
    );
    if (rows.isEmpty) return null;
    return rows.single['summary_json'] as String;
  }

  static List<WordEntry> fromSummary(
    Database db,
    String version,
    List<dynamic> values,
  ) => values
      .map((value) => IndexedWordEntry(db, version, jsonMap(value)))
      .toList();

  // Keep the isolate closure in a scope containing only its string argument.
  static Future<List<dynamic>> _decodeSummary(String summary) =>
      Isolate.run(() => jsonDecode(summary) as List);

  static void store(
    Database db,
    String version,
    String metadata,
    List<WordEntry> words,
  ) {
    ContentVersionStore.enableSqlReads(db);
    final source = db
        .select(
          '''
      SELECT length(CAST(
        CASE WHEN typeof(json)='text' THEN json ELSE shici_content_text(json) END
        AS BLOB)) AS bytes,imported_at
      FROM content_versions WHERE version=?
    ''',
          [version],
        )
        .single;
    final summaries = <Map<String, dynamic>>[];
    db.execute('BEGIN');
    final insert = db.prepare('INSERT INTO content_index_words VALUES(?,?,?)');
    try {
      invalidate(db, version);
      db.execute('DELETE FROM content_index_words WHERE version=?', [version]);
      db.execute('DELETE FROM content_index_senses WHERE version=?', [version]);
      for (final word in words) {
        insert.execute([version, word.id, jsonEncode(word.toJson())]);
        for (final sense in word.senses) {
          db.execute('INSERT INTO content_index_senses VALUES(?,?,?)', [
            version,
            sense.id,
            word.id,
          ]);
        }
        summaries.add({
          'id': word.id,
          'lemma': word.lemma,
          'ipa_us': word.ipaUs,
          'ipa_uk': word.ipaUk,
          'audio_us': word.audioUs,
          'audio_uk': word.audioUk,
          'version': word.version,
          'forms': [
            ...jsonMap(word.modules['1'])['forms'] as List? ?? [],
            ...jsonMap(word.modules['1'])['spelling_variants'] as List? ?? [],
          ],
          'category': jsonMap(word.modules['12'])['category'],
          'senses': [
            for (final sense in word.senses)
              {
                'id': sense.id,
                'pos': sense.pos,
                'definition_zh': sense.definitionZh,
                'has_all_dimensions': sense.hasAllDimensions,
              },
          ],
        });
      }
      db.execute('INSERT INTO content_index_sources VALUES(?,?,?,?,?)', [
        version,
        source['bytes'],
        source['imported_at'],
        '$_summaryVersion:$metadata',
        jsonEncode(summaries),
      ]);
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    } finally {
      insert.close();
    }
  }

  /// Return one immutable historical word. Modern editions use the per-word
  /// index; pre-index editions fall back to SQLite JSON selection, transferring
  /// only the selected word instead of decoding the full edition in Dart.
  static WordEntry? readWordForSense(
    Database db,
    String version,
    String senseId, {
    void Function(String phase, int microseconds)? onTiming,
  }) {
    final watch = onTiming == null ? null : (Stopwatch()..start());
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
    onTiming?.call('indexed_word_sql', watch!.elapsedMicroseconds);
    watch?.reset();
    if (indexed.isNotEmpty) {
      final word = WordEntry.fromJson(
        jsonMap(jsonDecode(indexed.single['json'] as String)),
      );
      onTiming?.call('indexed_word_decode', watch!.elapsedMicroseconds);
      return word;
    }
    ContentVersionStore.enableSqlReads(db);
    final legacy = db.select(
      r'''
      SELECT word.value AS json FROM content_versions c,
        json_each(CASE WHEN typeof(c.json)='text' THEN c.json
          ELSE shici_content_text(c.json) END) word,
        json_each(word.value,'$.senses') sense
      WHERE c.version=? AND json_extract(sense.value,'$.id')=? LIMIT 1
    ''',
      [version, senseId],
    );
    onTiming?.call('legacy_word_sql', watch!.elapsedMicroseconds);
    watch?.reset();
    if (legacy.isEmpty) return null;
    final word = WordEntry.fromJson(
      jsonMap(jsonDecode(legacy.single['json'] as String)),
    );
    onTiming?.call('legacy_word_decode', watch!.elapsedMicroseconds);
    return word;
  }

  /// Resolve the exact historical working set for one content audit. Valid
  /// per-word indexes remain authoritative. Legacy/missing index IDs share one
  /// scan of their immutable edition instead of rescanning a 100 MB JSON value
  /// for every response; absent IDs are retained as explicit negative results.
  static Map<String, WordEntry?> readWordsForSenses(
    Database db,
    String version,
    Set<String> senseIds, {
    void Function(String phase, int microseconds)? onTiming,
  }) {
    if (senseIds.isEmpty) return {};
    final result = <String, WordEntry?>{for (final id in senseIds) id: null};
    final watch = onTiming == null ? null : (Stopwatch()..start());
    final indexed = db.select(
      '''SELECT s.sense_id,w.word_id,w.json FROM content_index_senses s
        JOIN content_index_words w ON w.version=s.version AND w.word_id=s.word_id
        JOIN content_index_sources i ON i.version=s.version
        JOIN content_versions c ON c.version=s.version
        WHERE s.version=? AND s.sense_id IN (SELECT value FROM json_each(?))
          AND i.source_imported_at=c.imported_at''',
      [version, jsonEncode(senseIds.toList())],
    );
    onTiming?.call('batch_indexed_sql', watch!.elapsedMicroseconds);
    watch?.reset();
    final decoded = <String, WordEntry>{};
    for (final row in indexed) {
      final word = decoded.putIfAbsent(
        row['word_id'] as String,
        () => WordEntry.fromJson(jsonMap(jsonDecode(row['json'] as String))),
      );
      result[row['sense_id'] as String] = word;
    }
    onTiming?.call('batch_indexed_decode', watch!.elapsedMicroseconds);
    final missing = {
      for (final entry in result.entries)
        if (entry.value == null) entry.key,
    };
    if (missing.isEmpty) return result;
    watch?.reset();
    ContentVersionStore.enableSqlReads(db);
    final legacy = db.select(
      r'''SELECT word.value AS json FROM content_versions c,
        json_each(CASE WHEN typeof(c.json)='text' THEN c.json
          ELSE shici_content_text(c.json) END) word
        WHERE c.version=? AND EXISTS (
          SELECT 1 FROM json_each(word.value,'$.senses') sense
          WHERE json_extract(sense.value,'$.id') IN (SELECT value FROM json_each(?)))
        ORDER BY CAST(word.key AS INTEGER)''',
      [version, jsonEncode(missing.toList())],
    );
    onTiming?.call('batch_legacy_sql', watch!.elapsedMicroseconds);
    watch?.reset();
    for (final row in legacy) {
      final word = WordEntry.fromJson(
        jsonMap(jsonDecode(row['json'] as String)),
      );
      for (final sense in word.senses) {
        if (missing.contains(sense.id) && result[sense.id] == null) {
          result[sense.id] = word;
        }
      }
    }
    onTiming?.call('batch_legacy_decode', watch!.elapsedMicroseconds);
    return result;
  }

  static void invalidate(Database db, String version) {
    // A currently open detail screen may still hold an IndexedWordEntry.
    // Keep its per-word row readable until the atomic rebuild replaces it;
    // only the startup projection is invalidated here.
    db.execute('DELETE FROM content_index_sources WHERE version=?', [version]);
  }
}

/// Same public model contract, with detailed fields decoded per word on demand.
class IndexedWordEntry implements WordEntry {
  final Database _db;
  final String _contentVersion;
  final Map<String, dynamic> _summary;
  WordEntry? _decoded;
  @override
  late final List<SenseEntry> senses = (_summary['senses'] as List)
      .map((value) => _IndexedSenseEntry(this, jsonMap(value)))
      .toList();

  IndexedWordEntry(this._db, this._contentVersion, this._summary);

  WordEntry get _full => _decoded ??= WordEntry.fromJson(
    jsonMap(
      jsonDecode(
        _db.select(
              'SELECT json FROM content_index_words WHERE version=? AND word_id=?',
              [_contentVersion, id],
            ).single['json']
            as String,
      ),
    ),
  );

  Set<String> get searchForms => {
    for (final value in _summary['forms'] as List)
      (jsonMap(value)['form'] ?? '').toString().toLowerCase(),
  };
  String get category => (_summary['category'] ?? 'other').toString();
  @override
  String get id => _summary['id'] as String;
  @override
  String get lemma => _summary['lemma'] as String;
  @override
  String get ipaUs => _summary['ipa_us'] as String;
  @override
  String get ipaUk => _summary['ipa_uk'] as String;
  @override
  String get audioUs => _summary['audio_us'] as String;
  @override
  String get audioUk => _summary['audio_uk'] as String;
  @override
  int get version => _summary['version'] as int;
  @override
  Map<String, dynamic> get modules => _full.modules;
  @override
  List<dynamic> get sources => _full.sources;
  @override
  String get etymology => _full.etymology;
  @override
  Map<String, dynamic> toJson() => _full.toJson();
}

class _IndexedSenseEntry implements SenseEntry {
  final IndexedWordEntry _word;
  final Map<String, dynamic> _summary;
  late final SenseEntry _full = _word._full.senses.firstWhere(
    (sense) => sense.id == id,
  );
  _IndexedSenseEntry(this._word, this._summary);

  @override
  String get id => _summary['id'] as String;
  @override
  String get pos => _summary['pos'] as String;
  @override
  String get definitionEn => _full.definitionEn;
  @override
  String get definitionZh => _summary['definition_zh'] as String;
  @override
  bool? get teaching => _full.teaching;
  @override
  List<String> get tags => _full.tags;
  @override
  String? get sourceSenseId => _full.sourceSenseId;
  @override
  int? get version => _full.version;
  @override
  bool get hasAllDimensions => _summary['has_all_dimensions'] as bool;
  @override
  List<Map<String, dynamic>> get examples => _full.examples;
  @override
  List<String> get collocations => _full.collocations;
  @override
  List<Map<String, dynamic>> get collocationsZh => _full.collocationsZh;
  @override
  List<QuizQuestion> get questions => _full.questions;
  @override
  Map<String, String> get pronunciation => _full.pronunciation;
  @override
  String? get ipaUs => _full.ipaUs;
  @override
  String? get ipaUk => _full.ipaUk;
  @override
  String? get audioUs => _full.audioUs;
  @override
  String? get audioUk => _full.audioUk;
  @override
  Map<String, dynamic> toJson() => _full.toJson();
}
