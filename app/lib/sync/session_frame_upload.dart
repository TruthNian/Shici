import 'dart:convert';

import 'package:crypto/crypto.dart';

class SessionFrameBatch {
  const SessionFrameBatch(this.events, this.parts);

  final List<Map<String, dynamic>> events;
  final Map<String, String> parts;

  Map<String, dynamic> get body => {
    'events': events,
    'parts': parts.entries.map((entry) => [entry.key, entry.value]).toList(),
  };
}

/// This representation only crosses the upload boundary. Outbox events and
/// their IDs remain the same after a retry, a rollback, or restoring a backup.
class SessionFrameUploads {
  static const _definitionFields = [
    'questions',
    'sense_ids',
    'lesson_sense_ids',
    'required_kinds_by_sense',
    'review_sense_ids',
    'spacing_helper_sense_ids',
    'direct_test',
    'blind_test',
    'content_version',
  ];
  static const _detailFields = ['completed_lesson_fingerprints'];
  static const _attemptsPerPart = 4;
  final _known = <String>{};
  final _recentIds = <String, String>{};

  void clear() {
    _known.clear();
    _recentIds.clear();
  }

  void acknowledge(SessionFrameBatch batch) {
    _known.addAll(batch.parts.keys);
    while (_known.length > 2048) {
      _known.remove(_known.first);
    }
  }

  static String _canonical(Object? value) {
    if (value is List) return '[${value.map(_canonical).join(',')}]';
    if (value is Map) {
      final keys = value.keys.cast<String>().toList()..sort();
      return '{${keys.map((key) => '${jsonEncode(key)}:${_canonical(value[key])}').join(',')}}';
    }
    return jsonEncode(value);
  }

  SessionFrameBatch prepare(List<Map<String, dynamic>> batch) {
    final parts = <String, String>{};
    String reference(Map value) {
      final text = _canonical(value);
      final id =
          _recentIds.remove(text) ??
          sha256
              .convert(utf8.encode('shici-session-field-v1\u0000$text'))
              .toString();
      _recentIds[text] = id;
      if (_recentIds.length > 32) _recentIds.remove(_recentIds.keys.first);
      if (!_known.contains(id)) parts[id] = text;
      return id;
    }

    final events = <Map<String, dynamic>>[];
    for (final event in batch) {
      final payload = event['payload'];
      final original = payload is Map ? payload['session'] : null;
      if (event['type'] != 'session_saved' ||
          payload is Map && payload['session_encoding'] == 1) {
        events.add(event);
        continue;
      }
      if (original is! Map) {
        throw const FormatException('Invalid study session event');
      }
      final attempts = original['attempts'];
      final splitAttempts =
          attempts is List &&
          attempts.length <= 256 &&
          attempts.every((attempt) => attempt is Map);
      final session = Map<String, dynamic>.from(original);
      final definition = {
        for (final key in _definitionFields)
          if (session.containsKey(key)) key: session.remove(key),
      };
      final last = session['last_attempt'];
      final attemptIds = splitAttempts
          ? [
              for (var i = 0; i < attempts.length; i += _attemptsPerPart)
                reference({
                  'attempts': attempts.skip(i).take(_attemptsPerPart).toList(),
                }),
            ]
          : null;
      if (attemptIds != null) session.remove('attempts');
      final Object? lastId = last is! Map
          ? null
          : splitAttempts &&
                attempts.isNotEmpty &&
                jsonEncode(attempts.last) == jsonEncode(last)
          ? true
          : reference(last);
      if (lastId != null) session.remove('last_attempt');
      final details = {
        for (final key in _detailFields)
          if (session.containsKey(key)) key: session[key],
      };
      String? detailId;
      if (utf8.encode(jsonEncode(details)).length > 256) {
        for (final key in details.keys) {
          session.remove(key);
        }
        detailId = reference(details);
      }
      events.add({
        ...event,
        'payload': [
          {...payload as Map, 'session': session},
          reference(definition),
          attemptIds,
          lastId,
          detailId,
        ],
      });
    }
    return SessionFrameBatch(events, parts);
  }
}
