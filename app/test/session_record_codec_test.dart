import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/session_record_codec.dart';
import 'package:shici/domain/models.dart';

LearningEvent event(
  int sequence, {
  String? id,
  String device = 'desktop',
  String generation = 'initial',
  Map<String, dynamic> changes = const {},
  Set<String> omit = const {},
}) {
  final session = {
    'id': 'group-one',
    'generation_id': generation,
    'learning_day': '2026-11-27',
    'stage': 'quiz',
    'index': 0,
    'content_version': 'v1',
    'questions': [
      {'id': 'q1', 'prompt': 'example prompt'},
      {'id': 'q2', 'prompt': 'another question'},
    ],
    'attempts': [],
    'last_attempt': null,
    ...changes,
  }..removeWhere((key, value) => omit.contains(key));
  return LearningEvent(
    eventId: id ?? 'event-$sequence',
    deviceId: device,
    generationId: generation,
    type: 'session_saved',
    learningDay: '2026-11-28',
    deviceSeq: sequence,
    utc: DateTime.utc(2026, 11, 28, 1, 0, sequence),
    payload: {
      'session': session,
      'observed_session_heads': {'desktop': sequence - 1},
    },
  );
}

LearningEvent storedCopy(LearningEvent event, Map<String, dynamic> changes) =>
    LearningEvent.fromJson({
      ...event.toJson(),
      'payload': {...event.payload, ...changes},
    });

LearningEvent roundTrip(
  LearningEvent encoded,
  LearningEvent Function(String) load,
) => SessionRecordCodec.expand(
  LearningEvent.fromJson(jsonMap(jsonDecode(encoded.encode()))),
  load,
);

void main() {
  final attempt = {'event_id': 'answer-1', 'feedback': 'correct'};

  test('untouched legacy events never look up a base', () {
    final original = event(1);
    expect(
      SessionRecordCodec.expand(original, (_) => throw StateError('base')),
      same(original),
    );
  });

  test('an opening record stores the ordered questions once', () {
    final original = event(1);
    final encoded = SessionRecordCodec.encode(original, null);
    expect(encoded.payload['session_encoding'], 1);
    expect(encoded.payload.containsKey('session_base'), isFalse);
    expect(
      roundTrip(encoded, (_) => throw StateError('base')).toJson(),
      original.toJson(),
    );
  });

  test('a later answer stores its new attempt and routing fields', () {
    final original = event(
      1,
      changes: {
        'attempts': [attempt],
      },
    );
    final second = {'event_id': 'answer-2', 'feedback': 'try again'};
    final next = event(
      2,
      changes: {
        'stage': 'feedback',
        'index': 1,
        'attempts': [attempt, second],
        'last_attempt': second,
      },
    );
    final encoded = SessionRecordCodec.encode(next, original);
    expect(encoded.payload['session_base'], original.eventId);
    expect(encoded.payload['observed_session_heads'], {'desktop': 1});
    expect(encoded.payload['session_prefixes'], {'attempts': 1});
    expect(encoded.payload['session'], {
      'id': 'group-one',
      'generation_id': 'initial',
      'learning_day': '2026-11-27',
      'stage': 'feedback',
      'index': 1,
      'content_version': 'v1',
      'attempts': [second],
      'last_attempt': second,
    });
    expect(roundTrip(encoded, (_) => original).toJson(), next.toJson());
  });

  test('a changed tail and an emptied tail each round trip', () {
    final original = event(
      1,
      changes: {
        'attempts': [attempt],
      },
    );
    final originalQuestions =
        jsonMap(original.payload['session'])['questions'] as List<dynamic>;
    final trimmed = event(
      2,
      changes: {
        'questions': [originalQuestions.first],
        'attempts': [],
      },
    );
    final trimmedEncoded = SessionRecordCodec.encode(trimmed, original);
    expect(trimmedEncoded.payload['session_prefixes'], {'questions': 1});
    expect(jsonMap(trimmedEncoded.payload['session'])['questions'], isEmpty);
    expect(
      roundTrip(trimmedEncoded, (_) => original).toJson(),
      trimmed.toJson(),
    );

    final replacement = event(
      3,
      changes: {
        'questions': [
          originalQuestions.first,
          {'id': 'q3'},
        ],
      },
    );
    final replacementEncoded = SessionRecordCodec.encode(replacement, original);
    expect(replacementEncoded.payload['session_prefixes'], {'questions': 1});
    expect(
      roundTrip(replacementEncoded, (_) => original).toJson(),
      replacement.toJson(),
    );
  });

  test('an omitted field differs from an explicitly null field', () {
    final original = event(1, changes: {'hint': 'old', 'custom': null});
    final next = event(
      2,
      changes: {'hint': null},
      omit: {'content_version', 'custom'},
    );
    final encoded = SessionRecordCodec.encode(next, original);
    expect(encoded.payload['session_unset'], ['content_version', 'custom']);
    expect(jsonMap(encoded.payload['session']).containsKey('hint'), isTrue);
    expect(jsonMap(encoded.payload['session'])['hint'], isNull);
    expect(roundTrip(encoded, (_) => original).toJson(), next.toJson());
  });

  test('a resumed group may reference a base from another device', () {
    final original = event(100);
    final next = event(1, id: 'on-phone', device: 'phone');
    final encoded = SessionRecordCodec.encode(next, original);
    expect(roundTrip(encoded, (_) => original).toJson(), next.toJson());
  });

  test('rejects a bad or future base and malformed prefixes', () {
    final original = event(1);
    final next = event(
      2,
      changes: {
        'attempts': [attempt],
      },
    );
    final encoded = SessionRecordCodec.encode(next, original);
    expect(
      () => roundTrip(encoded, (_) => event(1, changes: {'id': 'wrong-group'})),
      throwsFormatException,
    );
    expect(
      () => roundTrip(encoded, (_) => event(3, id: original.eventId)),
      throwsFormatException,
    );
    expect(
      () => roundTrip(
        storedCopy(encoded, {'session_base': encoded.eventId}),
        (_) => throw StateError('self-reference'),
      ),
      throwsFormatException,
    );
    expect(
      () => roundTrip(
        storedCopy(encoded, {
          'session_prefixes': {'attempts': 10},
        }),
        (_) => original,
      ),
      throwsFormatException,
    );
  });
}
