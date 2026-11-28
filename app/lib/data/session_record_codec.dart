import '../domain/models.dart';

/// Stores a session once, then records only fields changed by each action.
/// The session exposed to projections and backup logic stays lossless.
class SessionRecordCodec {
  static const _encoding = 'session_encoding';
  static const _base = 'session_base';
  static const _prefixes = 'session_prefixes';
  static const _unset = 'session_unset';
  static const legacyWireKey = 'session_legacy_wire';
  static const _controlFields = {_encoding, _base, _prefixes, _unset};
  static const _route = {
    'id',
    'generation_id',
    'learning_day',
    'stage',
    'index',
    'content_version',
  };
  static const _lists = {'questions', 'attempts'};

  static bool isEncoded(LearningEvent event) =>
      event.type == 'session_saved' && event.payload.containsKey(_encoding);

  static LearningEvent encode(LearningEvent event, LearningEvent? previous) {
    if (event.type != 'session_saved') return event;
    if (event.payload.keys.any(_controlFields.contains)) _invalid();
    final session = _session(event);
    _validateRoute(event, session);
    final payload = {...event.payload, _encoding: 1};
    if (previous == null) return _withPayload(event, payload);

    final prior = _sameGroupBase(event, session, previous);
    final changes = <String, dynamic>{};
    final prefixes = <String, int>{};
    final unset = [
      for (final key in prior.keys)
        if (!session.containsKey(key)) key,
    ];
    for (final entry in session.entries) {
      final key = entry.key;
      final next = entry.value;
      final before = prior[key];
      if (_lists.contains(key) && next is List && before is List) {
        var prefix = 0;
        while (prefix < next.length &&
            prefix < before.length &&
            _sameValue(next[prefix], before[prefix])) {
          prefix++;
        }
        if (prefix == next.length && prefix == before.length) continue;
        if (prefix > 0) prefixes[key] = prefix;
        changes[key] = next.sublist(prefix);
      } else if (_route.contains(key) ||
          !prior.containsKey(key) ||
          !_sameValue(next, before)) {
        changes[key] = next;
      }
    }

    return _withPayload(event, {
      ...payload,
      'session': changes,
      _base: previous.eventId,
      if (prefixes.isNotEmpty) _prefixes: prefixes,
      if (unset.isNotEmpty) _unset: unset,
    });
  }

  /// [loadExpanded] resolves the immutable base ID in the same storage snapshot.
  /// Recursive resolvers must detect revisiting an ID before fetching its base.
  static LearningEvent expand(
    LearningEvent stored,
    LearningEvent Function(String eventId) loadExpanded,
  ) {
    if (!isEncoded(stored)) return stored;
    final payload = stored.payload;
    if (payload[_encoding] is! int || payload[_encoding] != 1) _invalid();
    final changes = _session(stored);
    _validateRoute(stored, changes);
    Map<String, dynamic> session = changes;

    if (payload.containsKey(_base)) {
      final baseId = payload[_base];
      if (baseId is! String || baseId.isEmpty || baseId == stored.eventId) {
        _invalid();
      }
      final base = loadExpanded(baseId);
      if (base.eventId != baseId) _invalid();
      final prior = _sameGroupBase(stored, changes, base);
      session = {...prior, ...changes};
      final prefixes = payload.containsKey(_prefixes)
          ? _object(payload[_prefixes])
          : const <String, dynamic>{};
      for (final entry in prefixes.entries) {
        final key = entry.key;
        final prefix = entry.value;
        final before = prior[key];
        final after = changes[key];
        if (!_lists.contains(key) ||
            prefix is! int ||
            before is! List ||
            after is! List ||
            prefix <= 0 ||
            prefix > before.length) {
          _invalid();
        }
        session[key] = [...before.take(prefix), ...after];
      }

      if (payload.containsKey(_unset)) {
        final unset = payload[_unset];
        if (unset is! List) _invalid();
        final removed = <String>{};
        for (final key in unset) {
          if (key is! String ||
              changes.containsKey(key) ||
              !session.containsKey(key) ||
              !removed.add(key)) {
            _invalid();
          }
          session.remove(key);
        }
      }
      // A compact row exposes its own content version to SQL consumers.
      if (session.containsKey('content_version') !=
          changes.containsKey('content_version')) {
        _invalid();
      }
    } else if (payload.containsKey(_prefixes) || payload.containsKey(_unset)) {
      _invalid();
    }

    return _withPayload(stored, {
      for (final entry in payload.entries)
        if (!_controlFields.contains(entry.key) && entry.key != legacyWireKey)
          entry.key: entry.value,
      'session': session,
    });
  }

  static Map<String, dynamic> _object(Object? value) {
    if (value is! Map<String, dynamic>) _invalid();
    return value;
  }

  static Map<String, dynamic> _session(LearningEvent event) =>
      _object(event.payload['session']);

  static void _validateRoute(
    LearningEvent event,
    Map<String, dynamic> session,
  ) {
    final id = session['id'];
    final index = session['index'];
    final stage = session['stage'];
    final version = session['content_version'];
    if (id is! String ||
        id.isEmpty ||
        session['generation_id'] != event.generationId ||
        session['learning_day'] is! String ||
        stage is! String ||
        !SessionStage.values.any((value) => value.name == stage) ||
        index is! int ||
        index < 0 ||
        (version != null && version is! String)) {
      _invalid();
    }
    for (final key in _lists) {
      if (session.containsKey(key) && session[key] is! List) _invalid();
    }
  }

  static Map<String, dynamic> _sameGroupBase(
    LearningEvent event,
    Map<String, dynamic> session,
    LearningEvent base,
  ) {
    if (base.type != event.type ||
        isEncoded(base) ||
        base.eventId == event.eventId ||
        base.generationId != event.generationId ||
        (base.deviceId == event.deviceId &&
            base.deviceSeq >= event.deviceSeq)) {
      _invalid();
    }
    final prior = _session(base);
    if (prior['id'] != session['id'] ||
        prior['generation_id'] != session['generation_id']) {
      _invalid();
    }
    return prior;
  }

  static bool _sameValue(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_sameValue(a[i], b[i])) return false;
      }
      return true;
    }
    if (a is Map && b is Map) {
      return a.length == b.length &&
          a.entries.every(
            (entry) =>
                b.containsKey(entry.key) &&
                _sameValue(entry.value, b[entry.key]),
          );
    }
    return a.runtimeType == b.runtimeType && a == b;
  }

  static LearningEvent _withPayload(
    LearningEvent source,
    Map<String, dynamic> payload,
  ) => LearningEvent(
    eventId: source.eventId,
    deviceId: source.deviceId,
    generationId: source.generationId,
    type: source.type,
    learningDay: source.learningDay,
    deviceSeq: source.deviceSeq,
    utc: source.utc,
    payload: payload,
  );

  static Never _invalid() =>
      throw const FormatException('Invalid compact study session record');
}
