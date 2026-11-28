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
    if (raw is! Map ||
        snapshot.containsKey('events') ||
        raw['schema'] != 1 ||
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

  static Map<String, dynamic> expand(
    Database db,
    Map<String, dynamic> snapshot,
  ) {
    final reference = checkedCapture(db, snapshot);
    if (reference == null) return snapshot;
    final metadata = {...snapshot}..remove(captureKey);
    return {
      ...metadata,
      'events': [
        for (final row in db.select(
          'SELECT json FROM events WHERE rowid<=? ORDER BY occurred_at,event_id',
          [reference['max_rowid']],
        ))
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
    final metadata = {...snapshot}..remove(captureKey);
    final json = jsonEncode(metadata);
    write(json.substring(0, json.length - 1));
    write(metadata.isEmpty ? '"events":[' : ',"events":[');
    var count = 0;
    final statement = db.prepare(
      'SELECT rowid FROM events WHERE rowid<=? ORDER BY occurred_at,event_id',
    );
    try {
      final rows = statement.selectCursor([reference['max_rowid']]);
      while (rows.moveNext()) {
        if (count++ != 0) write(',');
        writeEvent(rows.current['rowid'] as int);
      }
    } finally {
      statement.close();
    }
    if (count != reference['event_count']) {
      throw StateError('导出期间恢复点的原始事件发生变化，请重新导出');
    }
    write(']}');
  }
}
