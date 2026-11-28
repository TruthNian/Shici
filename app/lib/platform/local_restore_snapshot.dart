import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

class _DigestResult implements Sink<Digest> {
  Digest? digest;
  @override
  void add(Digest value) => digest = value;
  @override
  void close() {}
}

/// Local checkpoints reference append-only event rows. The reference is never
/// a portable snapshot: export expands it, and external imports reject it.
class LocalRestoreSnapshot {
  static const captureKey = 'local_event_capture';
  static const _retirementKey = 'content_retirements:';
  static const _revisionKey = 'restore_retirement_revision:';
  static const _historyKey = 'restore_retirement_history:';

  /// An older edition can be reactivated with a different retirement list.
  /// Keep the previous declaration only when it actually changes.
  static void writeRetirementDeclaration(
    Database db,
    String version,
    String value,
  ) {
    final key = '$_retirementKey$version';
    final previous = db.select('SELECT value FROM meta WHERE key=?', [key]);
    if (previous.isNotEmpty) {
      final old = previous.single['value'] as String;
      if (old == value) return;
      final revision = _retirementRevision(db, 'main', version);
      db.execute('INSERT INTO meta VALUES (?,?)', [
        '$_historyKey$revision:$version',
        old,
      ]);
      db.execute(
        'INSERT INTO meta VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value',
        ['$_revisionKey$version', '${revision + 1}'],
      );
    }
    db.execute(
      'INSERT INTO meta VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value',
      [key, value],
    );
  }

  static int _retirementRevision(Database db, String schema, String version) {
    final row = db.select('SELECT value FROM $schema.meta WHERE key=?', [
      '$_revisionKey$version',
    ]).firstOrNull;
    return row == null ? 0 : int.parse(row['value'] as String);
  }

  /// Prepared restore points can capture the metadata from a read-only source
  /// database. Use a reference only if the declarations still match exactly.
  static Map<String, dynamic> compactRetirements(
    Database db,
    Map<String, dynamic> snapshot, {
    bool attachedSource = false,
  }) {
    final declarations = snapshot['content_retirements'];
    final capture = snapshot[captureKey];
    if (declarations is! Map || declarations.isEmpty || capture is! Map) {
      return snapshot;
    }
    final schema = attachedSource ? 'restore_source' : 'main';
    final references = <String, int>{};
    final inline = <String, Object?>{};
    for (final entry in declarations.entries) {
      final version = entry.key as String;
      final row = db.select('SELECT value FROM $schema.meta WHERE key=?', [
        '$_retirementKey$version',
      ]).firstOrNull;
      if (row == null ||
          jsonEncode(jsonDecode(row['value'] as String)) !=
              jsonEncode(entry.value)) {
        inline[version] = entry.value;
      } else {
        references[version] = _retirementRevision(db, schema, version);
      }
    }
    if (references.isEmpty) return snapshot;
    final prior = capture['retirement_revisions'] as Map?;
    return {
      for (final entry in snapshot.entries)
        if (entry.key != 'content_retirements') entry.key: entry.value,
      if (inline.isNotEmpty) 'content_retirements': inline,
      captureKey: {
        ...capture,
        'schema': 2,
        'retirement_revisions': {...?prior, ...references},
      },
    };
  }

  static Map<String, dynamic> _expandMetadata(
    Database db,
    Map<String, dynamic> snapshot,
    Map<String, dynamic> reference,
  ) {
    final metadata = {...snapshot}..remove(captureKey);
    if (!reference.containsKey('retirement_revisions')) return metadata;
    final revisions = reference['retirement_revisions'];
    final inline = metadata['content_retirements'] ?? const {};
    if (revisions is! Map ||
        inline is! Map ||
        revisions.entries.any(
          (entry) =>
              entry.key is! String ||
              inline.containsKey(entry.key) ||
              entry.value is! int ||
              entry.value < 0,
        )) {
      throw const FormatException('本机恢复点的词库退休声明引用无效');
    }
    metadata['content_retirements'] = {
      ...inline,
      for (final entry in revisions.entries)
        entry.key: _readRetirement(db, entry.key as String, entry.value as int),
    };
    return metadata;
  }

  static Object? _readRetirement(Database db, String version, int revision) {
    final key = _retirementRevision(db, 'main', version) == revision
        ? '$_retirementKey$version'
        : '$_historyKey$revision:$version';
    final row = db.select('SELECT value FROM meta WHERE key=?', [
      key,
    ]).firstOrNull;
    if (row == null) throw StateError('恢复点的词库退休声明缺失，原记录已保留');
    return jsonDecode(row['value'] as String);
  }

  /// A portable point can name events that arrived in a different order in
  /// this installation. Reuse the originals if their complete bytes match.
  /// Points containing missing or different originals remain self-contained.
  static Map<String, dynamic> compactInline(
    Database db,
    Map<String, dynamic> snapshot,
  ) {
    final events = snapshot['events'];
    if (events is! List) return snapshot;
    final ids = <String>{};
    final lookup = db.prepare('SELECT json FROM events WHERE event_id=?');
    try {
      for (final event in events) {
        final id = event is Map ? event['event_id'] : null;
        if (id is! String || !ids.add(id)) return snapshot;
        final rows = lookup.select([id]);
        if (rows.isEmpty || rows.single['json'] != jsonEncode(event)) {
          return snapshot;
        }
      }
    } finally {
      lookup.close();
    }
    final metadata = {...snapshot}..remove('events');
    return {
      ...metadata,
      captureKey: {'schema': 2, 'event_ids': ids.toList()},
    };
  }

  static Map<String, dynamic> capture(
    Database db, {
    String source = 'events',
    int? maxRowid,
  }) {
    // Only internal table identifiers, never a filename or imported value.
    if (!RegExp(r'^(?:[a-z_]+\.)?events$').hasMatch(source)) {
      throw ArgumentError.value(source, 'source');
    }
    final boundary =
        maxRowid ??
        db.select('SELECT coalesce(max(rowid),0) AS n FROM $source').single['n']
            as int;
    final output = _DigestResult();
    final digest = sha256.startChunkedConversion(output);
    var count = 0;
    var lastRowid = 0;
    final statement = db.prepare(
      'SELECT rowid,event_id FROM $source WHERE rowid<=? ORDER BY rowid',
    );
    try {
      final rows = statement.selectCursor([boundary]);
      while (rows.moveNext()) {
        final row = rows.current;
        lastRowid = row['rowid'] as int;
        digest.add(
          utf8.encode('${jsonEncode([lastRowid, row['event_id']])}\n'),
        );
        count++;
      }
    } finally {
      statement.close();
      digest.close();
    }
    if (lastRowid != boundary) {
      throw StateError('恢复点的原始事件边界已缺失');
    }
    return {
      'schema': 1,
      'max_rowid': boundary,
      'event_count': count,
      'event_ids_sha256': output.digest.toString(),
    };
  }

  /// Counts plus the exact rowid/identity digest retain holes, reused sequence
  /// numbers and insertion order. Late arrivals cannot enter an older point.
  static Map<String, dynamic>? checkedCapture(
    Database db,
    Map<String, dynamic> snapshot,
  ) {
    if (!snapshot.containsKey(captureKey)) return null;
    final raw = snapshot[captureKey];
    if (raw is! Map || snapshot.containsKey('events')) {
      throw const FormatException('本机恢复点的事件引用无效');
    }
    if (raw['schema'] == 2 && raw.containsKey('event_ids')) {
      final ids = raw['event_ids'];
      if (ids is! List ||
          ids.any((id) => id is! String || id.isEmpty) ||
          ids.toSet().length != ids.length) {
        throw const FormatException('本机恢复点的事件编号无效');
      }
      final count = db.select(
        'SELECT count(*) AS n FROM json_each(?) ids JOIN events e ON e.event_id=ids.value',
        [jsonEncode(ids)],
      ).single['n'];
      if (count != ids.length) {
        throw StateError('恢复点引用的原始事件不完整，原记录已保留');
      }
      return Map<String, dynamic>.from(raw);
    }
    if (!const [1, 2].contains(raw['schema']) ||
        raw['max_rowid'] is! int ||
        (raw['max_rowid'] as int) < 0 ||
        raw['event_count'] is! int ||
        (raw['event_count'] as int) < 0 ||
        raw['event_ids_sha256'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$')
            .hasMatch(raw['event_ids_sha256'] as String)) {
      throw const FormatException('本机恢复点的事件引用无效');
    }
    final actual = capture(db, maxRowid: raw['max_rowid'] as int);
    if (actual['event_count'] != raw['event_count'] ||
        actual['event_ids_sha256'] != raw['event_ids_sha256']) {
      throw StateError('恢复点引用的原始事件不完整，原记录已保留');
    }
    return Map<String, dynamic>.from(raw);
  }

  /// A caller that needs only selected sessions can apply more filters.
  static (String, Object?) eventFilter(Map<String, dynamic> reference) =>
      reference.containsKey('event_ids')
      ? (
          'event_id IN (SELECT value FROM json_each(?))',
          jsonEncode(reference['event_ids']),
        )
      : ('rowid<=?', reference['max_rowid']);

  static (String, List<Object?>) _orderedEvents(
    Map<String, dynamic> reference,
    String column,
  ) => reference.containsKey('event_ids')
      ? (
          'SELECT e.$column FROM json_each(?) ids JOIN events e ON e.event_id=ids.value '
              'ORDER BY CAST(ids.key AS INTEGER)',
          [jsonEncode(reference['event_ids'])],
        )
      : (
          'SELECT $column FROM events WHERE rowid<=? ORDER BY occurred_at,event_id',
          [reference['max_rowid']],
        );

  static Map<String, dynamic> expand(
    Database db,
    Map<String, dynamic> snapshot,
  ) {
    final reference = checkedCapture(db, snapshot);
    if (reference == null) return snapshot;
    final metadata = _expandMetadata(db, snapshot, reference);
    final (sql, args) = _orderedEvents(reference, 'json');
    return {
      ...metadata,
      'events': [
        for (final row in db.select(sql, args))
          jsonDecode(row['json'] as String),
      ],
    };
  }

  /// Keep portable backups self-contained without assembling the entire
  /// historical event JSON in Dart memory. The caller copies each original
  /// event cell verbatim, preserving large/legacy payload bytes.
  static void writeExpanded(
    Database db,
    Map<String, dynamic> snapshot, {
    required void Function(String) write,
    required void Function(int) writeEvent,
  }) {
    final reference = checkedCapture(db, snapshot);
    if (reference == null) {
      throw const FormatException('恢复点没有本机事件引用');
    }
    final metadata = _expandMetadata(db, snapshot, reference);
    final json = jsonEncode(metadata);
    write(json.substring(0, json.length - 1));
    write(metadata.isEmpty ? '"events":[' : ',"events":[');
    final (sql, args) = _orderedEvents(reference, 'rowid');
    var count = 0;
    final statement = db.prepare(sql);
    try {
      final rows = statement.selectCursor(args);
      while (rows.moveNext()) {
        if (count++ != 0) write(',');
        writeEvent(rows.current['rowid'] as int);
      }
    } finally {
      statement.close();
    }
    final expected = reference.containsKey('event_ids')
        ? (reference['event_ids'] as List).length
        : reference['event_count'];
    if (count != expected) {
      throw StateError('导出期间恢复点的原始事件发生变化，请重新导出');
    }
    write(']}');
  }
}
