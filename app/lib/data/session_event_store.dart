import 'dart:collection';
import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import '../domain/models.dart';
import 'session_record_codec.dart';

/// The events table retains the exact wire representation. Readers which need
/// the historical session model resolve its immutable predecessor here.
class SessionEventStore {
  static final _caches =
      Expando<LinkedHashMap<String, (String, LearningEvent)>>();

  static void clear(Database db) => _caches[db] = null;

  static LearningEvent read(Database db, String source) {
    final stored = LearningEvent.fromJson(jsonMap(jsonDecode(source)));
    return expand(db, stored, source: source);
  }

  static LearningEvent? find(Database db, String id) {
    final rows = db.select('SELECT json FROM events WHERE event_id=?', [id]);
    if (rows.isEmpty) return null;
    return read(db, rows.single['json'] as String);
  }

  static Map<String, dynamic> wire(Database db, Map<String, dynamic> json) {
    final payload = jsonMap(json['payload']);
    if (payload[SessionRecordCodec.legacyWireKey] != true) return json;
    // Historical uploads keep their original cloud fingerprint when the
    // local storage copy is compacted.
    return {
      ...json,
      'payload': expand(db, LearningEvent.fromJson(json)).payload,
    };
  }

  static LearningEvent expand(
    Database db,
    LearningEvent stored, {
    String? source,
    Map<String, LearningEvent>? history,
    Map<String, LearningEvent>? resolvedHistory,
  }) {
    if (!SessionRecordCodec.isEncoded(stored)) return stored;
    final cache = _caches[db] ??=
        LinkedHashMap<String, (String, LearningEvent)>();
    final chain = <(LearningEvent, String)>[];
    final visited = <String>{};
    var current = stored;
    var packed = source ?? stored.encode();

    while (SessionRecordCodec.isEncoded(current)) {
      final resolved = resolvedHistory?[current.eventId];
      if (resolved != null) {
        current = resolved;
        break;
      }
      // Backup entries are untrusted and may reuse a real event ID. A cached
      // expansion is safe only for the same source and database context.
      final hit = history == null ? cache[current.eventId] : null;
      if (hit != null && hit.$1 == packed) {
        current = hit.$2;
        break;
      }
      if (!visited.add(current.eventId)) {
        throw const FormatException('学习小组事件引用存在循环');
      }
      chain.add((current, packed));
      final base = current.payload['session_base'];
      if (base == null) break;
      if (base is! String) {
        throw const FormatException('学习小组事件引用无效');
      }
      if (history != null) {
        final predecessor = history[base];
        if (predecessor == null) {
          throw const FormatException('备份缺少学习小组事件引用');
        }
        current = predecessor;
        packed = predecessor.encode();
      } else {
        final rows = db.select('SELECT json FROM events WHERE event_id=?', [
          base,
        ]);
        if (rows.isEmpty) {
          throw const FormatException('缺少学习小组的上一条事件');
        }
        packed = rows.single['json'] as String;
        current = LearningEvent.fromJson(jsonMap(jsonDecode(packed)));
      }
    }
    for (final (event, raw) in chain.reversed) {
      current = SessionRecordCodec.expand(event, (_) => current);
      resolvedHistory?[event.eventId] = current;
      if (history == null) {
        cache.remove(event.eventId);
        cache[event.eventId] = (raw, current);
        if (cache.length > 24) cache.remove(cache.keys.first);
      }
    }
    return current;
  }

  static LearningEvent encodeNext(Database db, LearningEvent event) {
    final session = jsonMap(event.payload['session']);
    final rows = db.select(
      '''
      SELECT e.json
      FROM session_index_heads h JOIN events e ON e.event_id=h.event_id
      WHERE h.generation_id=? AND h.scope=? AND (
        h.device_id=? OR EXISTS (
          SELECT 1 FROM meta WHERE key='cloud_known:'||h.event_id AND value='true'
        )
      )
      ORDER BY h.device_id=? DESC,e.occurred_at DESC,e.event_id DESC
      LIMIT 1
      ''',
      [
        event.generationId,
        'session:${session['id']}',
        event.deviceId,
        event.deviceId,
      ],
    );
    final previous = rows.isEmpty
        ? null
        : read(db, rows.single['json'] as String);
    return SessionRecordCodec.encode(event, previous);
  }
}
