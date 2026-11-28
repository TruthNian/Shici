import 'dart:convert';
import 'dart:math';

import 'models.dart';

class _Exposure {
  final int position;
  final DateTime? utc;
  final String deviceId;
  const _Exposure(this.position, this.utc, this.deviceId);
}

class _PreservedSenseLink {
  final String target;
  const _PreservedSenseLink(this.target);
}

/// Pure rules: raw answers/events are retained; projections are disposable.
class LearningEngine {
  static const reviewIntervals = [1, 3, 7, 14, 30, 60];

  /// A full check restarts at a real failure or evidence amendment. Both live
  /// settlement and recovery use this boundary; recovery stops at the original
  /// group's last answer so later work cannot manufacture an earlier pass.
  static Map<QuizKind, LearningEvent> roundEvidence(
    Iterable<LearningEvent> events,
    Map<String, AnswerOutcome> outcomes, {
    String? throughAnswerId,
  }) {
    final result = <QuizKind, LearningEvent>{};
    for (final event in causalOrder(events.toList())) {
      if (event.type != 'answer' ||
          isTrueFailure(event, outcomes[event.eventId])) {
        result.clear();
      } else if (outcomes[event.eventId] == AnswerOutcome.independent &&
          event.payload['hinted'] != true &&
          event.payload['target_disclosed'] != true &&
          event.payload['spacing_helper'] != true) {
        final kind = QuizKind.values
            .where((k) => k.name == event.payload['kind'])
            .firstOrNull;
        if (kind != null) result[kind] = event;
      }
      if (event.eventId == throughAnswerId) return result;
    }
    return throughAnswerId == null ? result : {};
  }

  static AnswerCorrectness correctness(
    QuizQuestion question,
    String answer, {
    String? meaningAnswer,
    String? wordAudioAccent,
  }) => switch (evaluate(
    question,
    answer,
    meaningAnswer: meaningAnswer,
    wordAudioAccent: wordAudioAccent,
  )) {
    AnswerOutcome.independent => AnswerCorrectness.correct,
    AnswerOutcome.alternative => AnswerCorrectness.alternative,
    _ => AnswerCorrectness.incorrect,
  };

  /// A hint removes independent evidence, not an observable mistake. Disputed
  /// input cannot prove a failure; unknown old hinted input stays unknown.
  static bool isTrueFailure(LearningEvent answer, AnswerOutcome? effective) =>
      effective == AnswerOutcome.incorrect ||
      effective == AnswerOutcome.hinted &&
          (answer.payload['correctness'] == AnswerCorrectness.incorrect.name ||
              answer.payload['outcome'] == AnswerOutcome.incorrect.name);

  /// A later response can outlive short-term exposure, but clock gaps without
  /// a reliable observation boundary must never manufacture independence.
  static bool exposureExpired(
    DateTime? exposedAt,
    DateTime answeredAt, {
    DateTime? asOf,
    String? exposureDeviceId,
    String? answerDeviceId,
    bool mixedCheck = false,
  }) =>
      mixedCheck &&
      exposureDeviceId != null &&
      exposureDeviceId.isNotEmpty &&
      exposureDeviceId == answerDeviceId &&
      exposedAt != null &&
      asOf != null &&
      exposedAt.millisecondsSinceEpoch > 0 &&
      answeredAt.millisecondsSinceEpoch > 0 &&
      !exposedAt.isAfter(asOf) &&
      !answeredAt.isAfter(asOf) &&
      answeredAt.difference(exposedAt) >= const Duration(hours: 24);

  /// Version 6 judges the submitted response without an interleaving penalty.
  /// Version 5 has explicit facts sufficient to repair interval-only downgrades.
  static bool usesResponsePolicy(Map<String, dynamic> payload) {
    if (payload['blind_test'] == true) return false;
    final version = int.tryParse('${payload['scoring_version']}') ?? 0;
    return version >= 6 ||
        version == 5 &&
            payload.containsKey('hinted') &&
            payload.containsKey('target_disclosed') &&
            AnswerCorrectness.values.any(
              (value) => value.name == payload['correctness'],
            );
  }

  static AnswerOutcome responseOutcome(Map<String, dynamic> payload) {
    final original = AnswerOutcome.values.firstWhere(
      (outcome) => outcome.name == payload['outcome'],
      orElse: () => AnswerOutcome.disputed,
    );
    if (original == AnswerOutcome.hinted &&
        usesResponsePolicy(payload) &&
        payload['hinted'] == false &&
        payload['target_disclosed'] == false &&
        payload['answer_contaminated'] == true &&
        payload['spacing_helper'] != true &&
        jsonMap(payload['listening_response'])['legacy_exposed'] != true &&
        payload['correctness'] == AnswerCorrectness.correct.name) {
      return AnswerOutcome.independent;
    }
    return original;
  }

  static Map<String, String> senseAliases(
    List<LearningEvent> active, {
    Set<String>? availableSenseIds,
  }) => _senseAliases(
    _preservedSenseLinks(active, availableSenseIds: availableSenseIds),
    availableSenseIds: availableSenseIds,
  );

  static Map<String, _PreservedSenseLink> _preservedSenseLinks(
    List<LearningEvent> active, {
    Set<String>? availableSenseIds,
    Map<String, Set<String>>? preservedVersionsBySense,
  }) {
    final edges = <String, Map<String, Set<String?>>>{};
    final revoked = <(String, String, String?)>{};
    final appliedPackages = <String>{};
    (String, String, String?) promise(
      String source,
      String target,
      String? version,
    ) {
      return source.compareTo(target) < 0
          ? (source, target, version)
          : (target, source, version);
    }

    final migrations = causalOrder(
      active.where((event) => event.type == 'content_migration').toList(),
    );
    for (final event in migrations) {
      final map = jsonMap(event.payload['sense_map']);
      final preserved = stringList(event.payload['preserve_sense_ids']).toSet();
      final rawVersion = event.payload['content_version'];
      final version = rawVersion is String ? rawVersion : null;
      if (version != null && version.isNotEmpty) {
        final sources = map.keys.toList()..sort();
        final signature = jsonEncode([
          version,
          for (final source in sources)
            [
              source,
              stringList(map[source])..sort(),
              preserved.contains(source),
            ],
        ]);
        // Several devices can import the same immutable package. Its own
        // changed-identity barriers must not revoke its preserved relations on
        // replay, nor may a late old copy revive relations changed afterward.
        if (!appliedPackages.add(signature)) continue;
      }
      // Apply the old-identity barriers before adding this package's promises.
      // JSON key order cannot revoke a valid preserved edge in the same update.
      for (final source in map.keys) {
        final target = stringList(map[source]);
        if (!preserved.contains(source) || target.length != 1) {
          // A changed identity starts a different meaning epoch. Sever both
          // directions, so an earlier equivalence cannot reconnect the changed
          // identity through another device's branch or a later preserved edge.
          final outgoing = edges.remove(source);
          for (final edge
              in outgoing?.entries ??
                  const <MapEntry<String, Set<String?>>>[]) {
            for (final version in edge.value) {
              revoked.add(promise(source, edge.key, version));
            }
          }
          for (final entry in edges.entries) {
            final incoming = entry.value.remove(source);
            if (incoming != null) {
              for (final version in incoming) {
                revoked.add(promise(entry.key, source, version));
              }
            }
          }
        }
      }
      for (final source in map.keys) {
        final target = stringList(map[source]);
        if (preserved.contains(source) &&
            target.length == 1 &&
            source != target.single) {
          // An unchanged self mapping adds no edge or semantic barrier.
          // An offline copy of the same old-version promise cannot reconnect
          // a relation already severed by a changed-meaning migration.
          if (!revoked.contains(promise(source, target.single, version))) {
            ((edges[source] ??= {})[target.single] ??= {}).add(version);
          }
        }
      }
    }
    final adjacent = <String, Map<String, Set<String?>>>{};
    for (final entry in edges.entries) {
      for (final target in entry.value.entries) {
        (adjacent[entry.key] ??= {})[target.key] = target.value;
        (adjacent[target.key] ??= {})[entry.key] = target.value;
      }
    }
    final links = <String, _PreservedSenseLink>{};
    final visited = <String>{};
    for (final source in adjacent.keys) {
      if (visited.contains(source)) continue;
      final component = <String>{};
      final queue = [source];
      for (var index = 0; index < queue.length; index++) {
        final id = queue[index];
        if (!component.add(id)) continue;
        queue.addAll(adjacent[id]!.keys.where((id) => !component.contains(id)));
      }
      visited.addAll(component);
      final visiting = <String>{}, checked = <String>{};
      bool cyclic(String id) {
        if (visiting.contains(id)) return true;
        if (!checked.add(id)) return false;
        visiting.add(id);
        if ((edges[id]?.keys ?? const <String>[]).any(cyclic)) return true;
        visiting.remove(id);
        return false;
      }

      // As before, a cyclic migration does not establish a terminal identity.
      if (component.any(cyclic)) continue;
      final candidates = availableSenseIds == null
          ? component.where((id) => edges[id]?.isNotEmpty != true).toList()
          : component.where(availableSenseIds.contains).toList();
      if (candidates.isEmpty ||
          availableSenseIds != null && candidates.length != 1) {
        continue;
      }
      // Without a catalog only equivalence grouping is needed (exposure folds).
      // Choose a stable representative. With a catalog, two live identities
      // remain separate rather than arbitrarily merging their progress.
      candidates.sort();
      final terminal = candidates.first;
      final compatibleVersions = <String>{
        for (final id in component)
          for (final versions in edges[id]?.values ?? const <Set<String?>>[])
            for (final version in versions) ?version,
      };
      for (final id in component) {
        preservedVersionsBySense?[id] = compatibleVersions;
      }
      final routed = <String>{terminal};
      final route = [terminal];
      for (var index = 0; index < route.length; index++) {
        final id = route[index];
        for (final neighbor in adjacent[id]!.entries) {
          if (!routed.add(neighbor.key)) continue;
          links[neighbor.key] = _PreservedSenseLink(id);
          route.add(neighbor.key);
        }
      }
    }
    return links;
  }

  static Map<String, String> _senseAliases(
    Map<String, _PreservedSenseLink> links, {
    Set<String>? availableSenseIds,
  }) {
    final aliases = <String, String>{};
    for (final source in links.keys) {
      final visited = <String>{};
      var target = source;
      while (links.containsKey(target) && visited.add(target)) {
        target = links[target]!.target;
      }
      // Validate the final identity, not each intermediate ID. Intermediate
      // equivalent identities commonly disappear after another content update.
      // Cycles prove no terminal identity and must not manufacture evidence.
      if (visited.contains(target) ||
          availableSenseIds != null && !availableSenseIds.contains(target)) {
        continue;
      }
      aliases[source] = target;
    }
    return aliases;
  }

  static String resolveSense(String id, Map<String, String> aliases) {
    final visited = <String>{};
    while (aliases.containsKey(id) && visited.add(id)) {
      id = aliases[id]!;
    }
    return id;
  }

  static String dayAfter(String learningDay, int days) =>
      DateTime.parse('${learningDay}T00:00:00Z')
          .add(Duration(days: days))
          .toIso8601String()
          .substring(0, 10);

  /// One effective evidence definition is shared by progress and statistics.
  /// Original answers remain unchanged; amendments are immutable later events.
  static Map<String, AnswerOutcome> effectiveOutcomes(
    List<LearningEvent> active, {
    bool reassessExposure = true,
    DateTime? asOf,
    Set<String>? availableSenseIds,
    bool Function(LearningEvent revision, LearningEvent answer)?
    contentRevisionApplies,
  }) {
    final ordered = causalOrder(active);
    final answers = {
      for (final event in ordered.where((e) => e.type == 'answer'))
        event.eventId: event,
    };
    final result = {
      for (final answer in answers.values)
        answer.eventId: responseOutcome(answer.payload),
    };
    for (final event in ordered) {
      final ids = event.type == 'content_revision'
          ? stringList(event.payload['affected_event_ids'])
          : stringList(event.payload['event_ids']);
      if (![
        'dispute',
        'content_revision',
        'evidence_correction',
      ].contains(event.type)) {
        continue;
      }
      final amended = event.type == 'evidence_correction'
          ? AnswerOutcome.values.firstWhere(
              (o) => o.name == event.payload['outcome'],
              orElse: () => AnswerOutcome.disputed,
            )
          : AnswerOutcome.disputed;
      for (final id in ids) {
        final answer = answers[id];
        if (answer == null) continue;
        // A content amendment describes changed input in its author's edition.
        // Repository consumers can resolve the immutable source/current input;
        // explicit disputes and unscoped legacy folds retain their old meaning.
        if (event.type == 'content_revision' &&
            contentRevisionApplies != null &&
            !contentRevisionApplies(event, answer)) {
          continue;
        }
        result[id] =
            amended == AnswerOutcome.independent &&
                (answer.payload['hinted'] == true ||
                    answer.payload['target_disclosed'] == true ||
                    responseOutcome(answer.payload) == AnswerOutcome.hinted)
            ? AnswerOutcome.hinted
            : amended;
      }
    }
    // Reassess a late offline exposure against the answer's original prefix.
    // A later correction cannot turn exposed recall into independent evidence.
    if (reassessExposure) {
      for (final id in _contaminatedAnswerIdsInOrder(
        active,
        ordered,
        asOf: asOf,
        availableSenseIds: availableSenseIds,
      )) {
        // Match evaluate: exposed input is neither independent evidence nor a
        // true failure. A dispute still takes priority over a hint.
        if (result[id] != AnswerOutcome.disputed) {
          result[id] = AnswerOutcome.hinted;
        }
      }
    }
    // Late offline locks must also invalidate a pass saved before that device
    // synchronized. Whole-session winners cannot select the favorable spelling.
    final locks = <String, Set<String>>{};
    final wordInputs = <String, Set<String>>{};
    final conflicts = <String>{};
    String responseKey(LearningEvent event, String sessionId, String key) =>
        '${event.generationId}|$sessionId|$key';
    void collect(String key, Map<String, dynamic> response) {
      if (response['locked_answer'] is String) {
        (locks[key] ??= {}).add(response['locked_answer'] as String);
      }
      if (response['conflict'] == true) conflicts.add(key);
      if (response['word_audio_sha256'] is String) {
        (wordInputs[key] ??= {}).add(response['word_audio_sha256'] as String);
      }
    }

    for (final event in ordered) {
      if (event.type == 'session_saved') {
        final session = jsonMap(event.payload['session']);
        for (final entry in jsonMap(session['listening_responses']).entries) {
          collect(
            responseKey(event, session['id'].toString(), entry.key),
            jsonMap(entry.value),
          );
        }
      } else if (event.type == 'answer' &&
          event.payload['listening_response_key'] is String) {
        collect(
          responseKey(
            event,
            event.payload['session_id'].toString(),
            event.payload['listening_response_key'] as String,
          ),
          jsonMap(event.payload['listening_response']),
        );
      }
    }
    for (final answer in answers.values) {
      final key = answer.payload['listening_response_key'];
      if (answer.payload['kind'] != 'listening' || key is! String) continue;
      final identity = responseKey(
        answer,
        answer.payload['session_id'].toString(),
        key,
      );
      if (conflicts.contains(identity) ||
          (locks[identity]?.length ?? 0) > 1 ||
          (wordInputs[identity]?.length ?? 0) > 1) {
        result[answer.eventId] = AnswerOutcome.disputed;
      }
    }
    return result;
  }

  static String normalize(String value, QuizQuestion question) =>
      question.normalizeAnswer(value);

  /// Device sequences preserve local causality even when two timestamps match.
  /// Across devices, choose the UTC/id minimum among their next causal events.
  static List<LearningEvent> causalOrder(List<LearningEvent> events) {
    final devices = <String, List<LearningEvent>>{};
    for (final event in events) {
      devices.putIfAbsent(event.deviceId, () => []).add(event);
    }
    for (final device in devices.values) {
      device.sort((a, b) {
        final sequence = a.deviceSeq.compareTo(b.deviceSeq);
        return sequence != 0 ? sequence : compareEvents(a, b);
      });
    }
    final offsets = {for (final id in devices.keys) id: 0};
    final result = <LearningEvent>[];
    while (result.length < events.length) {
      final heads = [
        for (final id in devices.keys)
          if (offsets[id]! < devices[id]!.length) devices[id]![offsets[id]!],
      ]..sort(compareEvents);
      final next = heads.first;
      result.add(next);
      offsets[next.deviceId] = offsets[next.deviceId]! + 1;
    }
    return result;
  }

  static bool revealsAnswer(LearningEvent event) => event.type == 'answer'
      ? event.payload['feedback_revealed'] != false
      : [
          'hint_revealed',
          'lookup_revealed',
          'feedback_revealed',
        ].contains(event.type);

  /// Submission and projection share the same immutable event-prefix rule.
  /// A word's latest exposure is sufficient: every older exposure has at least
  /// as many intervening other-sense answers. Future events cannot clear it.
  static Set<String> contaminatedAnswerIds(
    List<LearningEvent> active, {
    DateTime? asOf,
    Set<String>? availableSenseIds,
  }) => _contaminatedAnswerIdsInOrder(
    active,
    causalOrder(active),
    asOf: asOf,
    availableSenseIds: availableSenseIds,
  );

  // The outcome fold has already established this same causal order. Keep the
  // public entry point ordered too, without sorting the whole prefix twice.
  static Set<String> _contaminatedAnswerIdsInOrder(
    List<LearningEvent> active,
    List<LearningEvent> ordered, {
    DateTime? asOf,
    Set<String>? availableSenseIds,
  }) {
    final aliases = senseAliases(active, availableSenseIds: availableSenseIds);
    final exposedAt = <String, Map<String, _Exposure>>{};
    final sensePositions = <String, List<int>>{};
    final contaminated = <String>{};
    String? groupKey(LearningEvent event, [String? sessionId]) {
      final id = sessionId ?? event.payload['session_id']?.toString();
      return id == null || id.isEmpty ? null : '${event.generationId}|$id';
    }

    final blindGroups = <String>{};
    final blindSpellings = <String, Map<String, Map<String, _Exposure>>>{};
    void recordExposure(
      Map<String, _Exposure> target,
      LearningEvent event,
      int position,
    ) {
      final prior = target[event.deviceId];
      final utc =
          event.utc.millisecondsSinceEpoch <= 0 ||
              prior?.utc != null && event.utc.isBefore(prior!.utc!)
          ? null
          : event.utc;
      target[event.deviceId] = _Exposure(position, utc, event.deviceId);
    }

    void exposeSpelling(
      String group,
      String word,
      LearningEvent event,
      int position,
    ) {
      final spellings = blindSpellings.putIfAbsent(group, () => {});
      recordExposure(spellings.putIfAbsent(word, () => {}), event, position);
    }

    final hintedQuestions = <String>{};
    String? assistedQuestionKey(LearningEvent event) {
      final group = groupKey(event);
      final question = event.payload['question_id'];
      if (group == null || question is! String || question.isEmpty) return null;
      return '$group|$question|${event.payload['question_position'] ?? 'legacy'}';
    }

    final seenMeaningAnswers = <String, LearningEvent>{};
    var answerCount = 0;
    for (final event in ordered) {
      final wordId = (event.payload['word_id'] ?? '').toString();
      final group = groupKey(event);
      if (event.type == 'hint_revealed') {
        final key = assistedQuestionKey(event);
        if (key != null) hintedQuestions.add(key);
      }
      if (event.type == 'answer') {
        final key = assistedQuestionKey(event);
        if (key != null && hintedQuestions.contains(key)) {
          contaminated.add(event.eventId);
        }
        final kind = event.payload['kind'];
        if (group != null && event.payload['blind_test'] == true) {
          blindGroups.add(group);
        }
        if (group != null && blindGroups.contains(group)) {
          final spellings = blindSpellings.putIfAbsent(group, () => {});
          // Meaning's English input discloses the target form. Spacing cannot
          // make that same group's later spelling task an initial blind probe.
          if (['recall', 'listening'].contains(kind) &&
              spellings.containsKey(wordId) &&
              spellings[wordId]!.values.any(
                (exposure) => !exposureExpired(
                  exposure.utc,
                  event.utc,
                  asOf: asOf,
                  exposureDeviceId: exposure.deviceId,
                  answerDeviceId: event.deviceId,
                  mixedCheck:
                      event.payload['mixed_check'] == true &&
                      event.payload['target_disclosed'] != true,
                ),
              )) {
            contaminated.add(event.eventId);
          }
          if (kind == 'meaning' && wordId.isNotEmpty) {
            exposeSpelling(group, wordId, event, answerCount);
          }
        }
        if (kind == 'meaning') seenMeaningAnswers[event.eventId] = event;
        final senseId = resolveSense(
          event.payload['sense_id'].toString(),
          aliases,
        );
        final positions = sensePositions.putIfAbsent(senseId, () => []);
        for (final exposure
            in usesResponsePolicy(event.payload)
                ? const <_Exposure>[]
                : exposedAt[wordId]?.values ?? const <_Exposure>[]) {
          var first = 0, end = positions.length;
          while (first < end) {
            final middle = (first + end) ~/ 2;
            if (positions[middle] <= exposure.position) {
              first = middle + 1;
            } else {
              end = middle;
            }
          }
          final otherAnswers =
              answerCount - exposure.position - (positions.length - first);
          if (otherAnswers < 3 &&
              !exposureExpired(
                exposure.utc,
                event.utc,
                asOf: asOf,
                exposureDeviceId: exposure.deviceId,
                answerDeviceId: event.deviceId,
                mixedCheck:
                    event.payload['mixed_check'] == true &&
                    event.payload['target_disclosed'] != true,
              )) {
            contaminated.add(event.eventId);
          }
        }
        positions.add(++answerCount);
      } else if (event.type == 'session_saved') {
        final session = jsonMap(event.payload['session']);
        final savedGroup = groupKey(event, session['id']?.toString());
        if (savedGroup != null && session['blind_test'] == true) {
          blindGroups.add(savedGroup);
        }
        if (savedGroup != null && blindGroups.contains(savedGroup)) {
          blindSpellings.putIfAbsent(savedGroup, () => {});
          final meanings = <String, String>{};
          for (final item in session['questions'] as List? ?? []) {
            final question = jsonMap(item);
            final input = jsonMap(question['question']);
            final word = (question['word_id'] ?? '').toString();
            if (input['kind'] == 'meaning' && word.isNotEmpty) {
              meanings[input['id'].toString()] = word;
            }
          }
          // A restored group gets a new ID but retains its real prior attempts.
          // Inherit their input exposure only when this snapshot is reached;
          // a future snapshot must never invalidate an earlier blind answer.
          for (final item in session['attempts'] as List? ?? []) {
            final attempt = jsonMap(item);
            final original =
                seenMeaningAnswers[attempt['event_id']?.toString()];
            final word = meanings[attempt['question_id']?.toString()];
            if (word != null &&
                original?.payload['word_id'] == word &&
                original?.payload['question_id'] == attempt['question_id'] &&
                original?.payload['sense_id'] == attempt['sense_id']) {
              exposeSpelling(savedGroup, word, original!, answerCount);
            }
          }
          // The saved active meaning question is a public written input too,
          // even when its answer has not arrived from that device yet.
          final questions = session['questions'] as List? ?? [];
          final index = (session['index'] as num?)?.toInt() ?? 0;
          if (session['stage'] == 'quiz' &&
              index >= 0 &&
              index < questions.length) {
            final input = jsonMap(jsonMap(questions[index])['question']);
            final word = meanings[input['id']?.toString()];
            if (word != null) {
              exposeSpelling(savedGroup, word, event, answerCount);
            }
          }
        }
      }
      // An answer reveals feedback only after that answer has been assessed.
      if (wordId.isNotEmpty && revealsAnswer(event)) {
        recordExposure(
          exposedAt.putIfAbsent(wordId, () => {}),
          event,
          answerCount,
        );
      }
    }
    return contaminated;
  }

  static AbilityRetryState abilityRetryState(
    List<LearningEvent> active,
    String senseId,
    QuizKind kind,
    String learningDay, {
    Set<String>? availableSenseIds,
    Map<String, String>? aliases,
    Map<String, AnswerOutcome>? senseOutcomes,
    DateTime? asOf,
    bool Function(LearningEvent revision, LearningEvent answer)?
    contentRevisionApplies,
  }) {
    // The current sense's progress already contains the same effective answer
    // evidence. Reuse it instead of reassessing every historical answer again.
    final outcomes =
        senseOutcomes ??
        effectiveOutcomes(
          active,
          asOf: asOf,
          availableSenseIds: availableSenseIds,
          contentRevisionApplies: contentRevisionApplies,
        );
    final resolvedAliases =
        aliases ?? senseAliases(active, availableSenseIds: availableSenseIds);
    final ordered = causalOrder(
      active
          .where(
            (event) =>
                event.learningDay == learningDay &&
                resolveSense(
                      event.payload['sense_id'].toString(),
                      resolvedAliases,
                    ) ==
                    senseId &&
                event.payload['kind'] == kind.name &&
                ['answer', 'remedial_completed'].contains(event.type),
          )
          .toList(),
    );
    final answers = ordered.where((e) => e.type == 'answer').toList();
    final trueFailures = {
      for (final answer in answers)
        if (isTrueFailure(answer, outcomes[answer.eventId])) answer.eventId,
    };
    final failures = <LearningEvent>[];
    for (final answer in answers) {
      if (outcomes[answer.eventId] == AnswerOutcome.independent) {
        failures.clear();
      } else if (isTrueFailure(answer, outcomes[answer.eventId])) {
        failures.add(answer);
      }
      // Correct/unknown hints, alternatives and disputes cannot claim recall.
    }
    final remedials = ordered.where((event) {
      if (event.type != 'remedial_completed') return false;
      final refs = stringList(event.payload['trigger_failure_ids']).toSet();
      final required = event.payload['reason'] == 'direct_test' ? 1 : 2;
      return refs.length >= required && trueFailures.containsAll(refs);
    }).toList();
    final remedialIds = remedials.map((e) => e.eventId).toSet();
    final currentFailures = failures.map((e) => e.eventId).toSet();
    final alreadyTaught = remedials.any(
      (event) =>
          stringList(event.payload['trigger_failure_ids'])
              .where(currentFailures.contains)
              .length >=
          2,
    );
    return AbilityRetryState(
      consecutiveFailures: failures,
      remedialCompleted: remedials.lastOrNull,
      automaticRetestCount: answers
          .where(
            (answer) =>
                answer.payload['automatic_retest'] == true &&
                remedialIds.contains(answer.payload['remedial_event_id']),
          )
          .length,
      needsTeaching: failures.length >= 2 && !alreadyTaught,
    );
  }

  static AnswerOutcome evaluate(
    QuizQuestion question,
    String answer, {
    bool hinted = false,
    bool disputed = false,
    String? meaningAnswer,
    String? wordAudioAccent,
  }) {
    if (disputed || !question.hasAnswerableChoices) {
      return AnswerOutcome.disputed;
    }
    if (hinted) return AnswerOutcome.hinted;
    final input = normalize(answer, question);
    if ([
      question.answer,
      ...question.accepted,
      if (question.kind == QuizKind.listening &&
          (wordAudioAccent == 'us' || wordAudioAccent == 'uk'))
        ...question.acceptedByAccent[wordAudioAccent] ?? const <String>[],
    ].any((e) => normalize(e, question) == input)) {
      if (question.kind == QuizKind.listening &&
          question.meaningAnswer != null &&
          normalize(meaningAnswer ?? '', question) !=
              normalize(question.meaningAnswer!, question)) {
        return AnswerOutcome.incorrect;
      }
      return AnswerOutcome.independent;
    }
    if (question.alternatives.any((e) => normalize(e, question) == input)) {
      return AnswerOutcome.alternative;
    }
    return AnswerOutcome.incorrect;
  }

  static Map<String, SenseProgress> project(
    List<WordEntry> words,
    List<LearningEvent> events,
    String generationId, {
    Set<String> includedIds = const {},
    bool includeUntouched = true,
    DateTime? asOf,
    Map<String, AnswerOutcome>? answerOutcomes,
    Set<String>? availableSenseIds,
    Set<String> compatibleVerificationEvidenceIds = const {},
    bool Function(LearningEvent revision, LearningEvent answer)?
    contentRevisionApplies,
  }) {
    final active =
        events
            .where(
              (e) =>
                  e.generationId == generationId ||
                  includedIds.contains(e.eventId),
            )
            .toList()
          ..sort(compareEvents);
    final catalogSenseIds =
        availableSenseIds ??
        {
          for (final word in words)
            for (final sense in word.senses) sense.id,
        };
    final outcomes =
        answerOutcomes ??
        effectiveOutcomes(
          active,
          asOf: asOf,
          availableSenseIds: catalogSenseIds,
          contentRevisionApplies: contentRevisionApplies,
        );
    final preservedVersionsBySense = <String, Set<String>>{};
    final preservedLinks = _preservedSenseLinks(
      active,
      availableSenseIds: catalogSenseIds,
      preservedVersionsBySense: preservedVersionsBySense,
    );
    final aliases = _senseAliases(
      preservedLinks,
      availableSenseIds: catalogSenseIds,
    );
    String currentSense(String id) {
      final visited = <String>{};
      while (aliases.containsKey(id) && visited.add(id)) {
        id = aliases[id]!;
      }
      return id;
    }

    final grouped = <String, List<LearningEvent>>{};
    final migrationsBySense = <String, List<(LearningEvent, Set<String>)>>{};
    final reviewsBySense = <String, List<LearningEvent>>{};
    // Index the ordered log once instead of rescanning it for every sense.
    for (final event in active) {
      if (event.type == 'answer') {
        grouped
            .putIfAbsent(
              currentSense(event.payload['sense_id'].toString()),
              () => [],
            )
            .add(event);
      } else if (event.type == 'content_migration') {
        // The obligation follows only explicitly equivalent later identities;
        // a changed meaning or split has no preserved link to traverse.
        final versionsBySense = <String, Set<String>>{};
        for (final original in stringList(event.payload['verify_sense_ids'])) {
          final id = currentSense(original);
          final versions = versionsBySense.putIfAbsent(
            id,
            () => {
              if (event.payload['content_version'] is String)
                event.payload['content_version'] as String,
            },
          );
          versions.addAll(preservedVersionsBySense[original] ?? const {});
        }
        for (final entry in versionsBySense.entries) {
          migrationsBySense.putIfAbsent(entry.key, () => []).add((
            event,
            entry.value,
          ));
        }
      } else if (event.type == 'review_completed') {
        reviewsBySense
            .putIfAbsent(
              currentSense(event.payload['sense_id'].toString()),
              () => [],
            )
            .add(event);
      }
    }
    final result = <String, SenseProgress>{};
    for (final word in words) {
      for (final sense in word.senses) {
        // Repository callers can supply the ordinary empty state on demand.
        // Keep migration-only and review-only senses: they may carry evidence
        // without an answer, including required content verification.
        if (!includeUntouched &&
            !grouped.containsKey(sense.id) &&
            !migrationsBySense.containsKey(sense.id) &&
            !reviewsBySense.containsKey(sense.id)) {
          continue;
        }
        final answers = grouped[sense.id] ?? [];
        final independent = {
          for (final k in QuizKind.values) k: <LearningEvent>[],
        };
        final failures = {
          for (final k in QuizKind.values) k: <LearningEvent>[],
        };
        final unresolved = <String>{};
        final pending = <String>{};
        final migrationChecks = migrationsBySense[sense.id] ?? [];
        final resolvedFailures = <String>{};
        final resolvedDisputes = <String>{};
        final kinds = <QuizKind>{};
        final recordedKinds = <QuizKind>{};
        DateTime? firstComplete, lastComprehensive;
        DateTime? recordedInitialComplete;
        String? firstDay, comprehensiveDay;
        String? recordedInitialDay;
        for (final event in answers) {
          final kind = QuizKind.values.firstWhere(
            (e) => e.name == event.payload['kind'],
            orElse: () => QuizKind.recall,
          );
          final outcome = outcomes[event.eventId] ?? AnswerOutcome.disputed;
          // Retain only the fact that this same sense once completed its initial
          // route. This deliberately uses the recorded response policy, while
          // current evidence below still respects every correction and dispute.
          // Named practice, hints and spacing helpers cannot establish it.
          if (event.payload['kind'] == kind.name &&
              event.payload['word_id'] == word.id &&
              responseOutcome(event.payload) == AnswerOutcome.independent &&
              event.payload['hinted'] != true &&
              event.payload['target_disclosed'] != true &&
              event.payload['spacing_helper'] != true) {
            recordedKinds.add(kind);
            if (recordedInitialComplete == null && recordedKinds.length == 3) {
              recordedInitialComplete = event.utc;
              recordedInitialDay = event.learningDay;
            }
          }
          switch (outcome) {
            case AnswerOutcome.independent:
              independent[kind]!.add(event);
              kinds.add(kind);
              // Resolve only failures actually observed when this recheck was made.
              resolvedFailures.addAll(
                stringList(event.payload['resolves_failure_ids']),
              );
              resolvedDisputes.addAll(
                stringList(event.payload['resolves_dispute_ids']),
              );
              if (firstComplete == null && kinds.length == 3) {
                firstComplete = event.utc;
                firstDay = event.learningDay;
              }
            case AnswerOutcome.incorrect:
              failures[kind]!.add(event);
              unresolved.add(event.eventId);
            case AnswerOutcome.disputed:
              pending.add(event.eventId);
            case AnswerOutcome.hinted:
              if (isTrueFailure(event, outcome)) {
                failures[kind]!.add(event);
                unresolved.add(event.eventId);
              }
            case AnswerOutcome.alternative:
              break;
          }
        }
        // Causal references, rather than device clock order, decide resolution.
        // Only references to actual same-sense/ability failures can be removed.
        final validResolved = <String>{};
        final validDisputes = <String>{};
        for (final kind in QuizKind.values) {
          for (final success in independent[kind]!) {
            final refs = stringList(success.payload['resolves_failure_ids'])
                .toSet();
            validResolved.addAll(
              failures[kind]!
                  .where((f) => refs.contains(f.eventId))
                  .map((f) => f.eventId),
            );
            final disputeRefs = stringList(
              success.payload['resolves_dispute_ids'],
            ).toSet();
            validDisputes.addAll(
              answers
                  .where(
                    (a) =>
                        a.payload['kind'] == kind.name &&
                        disputeRefs.contains(a.eventId),
                  )
                  .map((a) => a.eventId),
            );
          }
        }
        unresolved.removeAll(validResolved.intersection(resolvedFailures));
        pending.removeAll(validDisputes.intersection(resolvedDisputes));
        for (final (migration, compatibleVersions) in migrationChecks) {
          // Original IDs and their still-valid side-branch version union were
          // indexed above. Do not rescan every package target for each sense.
          final freshKinds = answers
              .where(
                (event) =>
                    (compatibleVersions.contains(
                          event.payload['content_version'],
                        ) ||
                        compatibleVerificationEvidenceIds.contains(
                          event.eventId,
                        )) &&
                    outcomes[event.eventId] == AnswerOutcome.independent,
              )
              .map((event) => event.payload['kind'])
              .toSet();
          if (freshKinds.length < 3) pending.add(migration.eventId);
        }
        var reviewLevel = 0;
        DateTime? due = firstComplete?.add(const Duration(days: 1));
        String? dueDay = firstDay == null ? null : dayAfter(firstDay, 1);
        final reviews = reviewsBySense[sense.id] ?? [];
        final validReviews = <LearningEvent>[];
        final reviewRecovery = <String, bool>{};
        final reviewLearningDays = <String, String>{};
        final reviewTimes = <String, DateTime>{};
        final byReviewDay = <String, List<LearningEvent>>{};
        if (firstComplete != null) {
          lastComprehensive = firstComplete;
          comprehensiveDay = firstDay;
        }
        for (final review in reviews) {
          final evidenceIds = stringList(review.payload['evidence_ids'])
              .toSet();
          final evidence = answers
              .where((e) => evidenceIds.contains(e.eventId))
              .toList();
          final kindsPresent = evidence
              .map((e) => e.payload['kind'].toString())
              .toSet();
          final requiredKinds = stringList(review.payload['required_kinds']);
          if (evidence.isEmpty) continue;
          // Closing a feedback page is not a fresh retrieval. Attribute the
          // qualification to the last actual answer, preserving raw events.
          final lastAnswer = evidence.reduce((a, b) {
            final day = a.learningDay.compareTo(b.learningDay);
            return day > 0 || (day == 0 && a.utc.isAfter(b.utc)) ? a : b;
          });
          final reviewDay = lastAnswer.learningDay;
          final valid =
              firstDay != null &&
              reviewDay.compareTo(firstDay) > 0 &&
              evidence.isNotEmpty &&
              requiredKinds.isNotEmpty &&
              evidence.length == evidenceIds.length &&
              evidence.every(
                (e) => outcomes[e.eventId] == AnswerOutcome.independent,
              ) &&
              requiredKinds.every(kindsPresent.contains) &&
              (review.payload['comprehensive'] != true ||
                  kindsPresent.length == 3);
          if (!valid) continue;
          final failureIds = {
            ...stringList(review.payload['failure_ids']),
            for (final answer in evidence)
              ...stringList(answer.payload['resolves_failure_ids']),
          };
          final sessions = {
            if (review.payload['session_id'] != null)
              review.payload['session_id'].toString(),
            for (final answer in evidence)
              if (answer.payload['session_id'] != null)
                answer.payload['session_id'].toString(),
          };
          final related = answers
              .where(
                // Resolving an older failure is the next-day confirmation,
                // not another same-day recovery. A resumed group and explicit
                // failure references can span learning days; neither should
                // downgrade a qualified check on a different day.
                (answer) => answer.learningDay == reviewDay,
              )
              .toList();
          final hasCausalData =
              review.payload.containsKey('failure_ids') ||
              failureIds.isNotEmpty ||
              sessions.isNotEmpty;
          reviewRecovery[review.eventId] =
              related.any(
                (answer) => isTrueFailure(answer, outcomes[answer.eventId]),
              ) ||
              (!hasCausalData && review.payload['recovered'] == true);
          validReviews.add(review);
          reviewLearningDays[review.eventId] = reviewDay;
          reviewTimes[review.eventId] = lastAnswer.utc;
          byReviewDay.putIfAbsent(reviewDay, () => []).add(review);
        }
        final reviewDays = byReviewDay.keys.toList()..sort();
        for (final day in reviewDays) {
          final dayReviews = byReviewDay[day]!
            ..sort((a, b) {
              final time = reviewTimes[a.eventId]!.compareTo(
                reviewTimes[b.eventId]!,
              );
              return time != 0 ? time : compareEvents(a, b);
            });
          final last = dayReviews.last;
          // Two devices on one learning day are one interval advancement.
          // Same-day recovery keeps the next-day check even if another device passed.
          if (dayReviews.any((e) => reviewRecovery[e.eventId] == true)) {
            due = reviewTimes[last.eventId]!.add(const Duration(days: 1));
            dueDay = dayAfter(day, 1);
          } else {
            reviewLevel = min(reviewLevel + 1, reviewIntervals.length - 1);
            due = reviewTimes[last.eventId]!.add(
              Duration(days: reviewIntervals[reviewLevel]),
            );
            dueDay = dayAfter(day, reviewIntervals[reviewLevel]);
            final comprehensive = dayReviews
                .where((e) => e.payload['comprehensive'] == true)
                .lastOrNull;
            if (comprehensive != null) {
              lastComprehensive = reviewTimes[comprehensive.eventId];
              comprehensiveDay = day;
            }
          }
        }
        if (unresolved.isNotEmpty && answers.isNotEmpty) {
          final nextDay = answers.last.utc.add(const Duration(days: 1));
          if (due == null || nextDay.isBefore(due)) due = nextDay;
          final nextLearningDay = dayAfter(answers.last.learningDay, 1);
          if (dueDay == null || nextLearningDay.compareTo(dueDay) < 0) {
            dueDay = nextLearningDay;
          }
        }
        result[sense.id] = SenseProgress(
          senseId: sense.id,
          wordId: word.id,
          independent: independent,
          failures: failures,
          answers: answers,
          unresolvedFailureIds: unresolved,
          disputedIds: pending,
          firstCompletedAt: firstComplete,
          recordedInitialCompletionAt: recordedInitialComplete,
          recordedInitialCompletionLearningDay: recordedInitialDay,
          lastComprehensiveAt: lastComprehensive,
          dueAt: due,
          dueLearningDay: dueDay,
          reviewLevel: reviewLevel,
          validReviews: validReviews,
          effectiveOutcomes: {
            for (final answer in answers)
              answer.eventId: outcomes[answer.eventId]!,
          },
          effectiveReviewRecovery: reviewRecovery,
          effectiveReviewLearningDays: reviewLearningDays,
          effectiveReviewTimes: reviewTimes,
          firstCompletedLearningDay: firstDay,
          lastComprehensiveLearningDay: comprehensiveDay,
        );
      }
    }
    return result;
  }

  static int compareEvents(LearningEvent a, LearningEvent b) {
    final time = a.utc.compareTo(b.utc);
    return time != 0 ? time : a.eventId.compareTo(b.eventId);
  }

  static bool needsComprehensive(
    SenseProgress progress,
    DateTime now, {
    String? learningDay,
  }) {
    if (progress.lastComprehensiveAt == null ||
        (learningDay != null && progress.lastComprehensiveLearningDay != null
            ? learningDay.compareTo(
                    dayAfter(progress.lastComprehensiveLearningDay!, 30),
                  ) >=
                  0
            : now.difference(progress.lastComprehensiveAt!).inDays >= 30)) {
      return true;
    }
    for (final kind in QuizKind.values) {
      final byDay = <String, bool>{};
      for (final event in progress.answers.where(
        (e) =>
            e.payload['kind'] == kind.name &&
            (progress.lastComprehensiveLearningDay == null ||
                e.learningDay.compareTo(
                      progress.lastComprehensiveLearningDay!,
                    ) >
                    0),
      )) {
        if (isTrueFailure(event, progress.effectiveOutcomes[event.eventId])) {
          byDay[event.learningDay] = true;
        }
        if (progress.effectiveOutcomes[event.eventId] ==
            AnswerOutcome.independent) {
          byDay.putIfAbsent(event.learningDay, () => false);
        }
      }
      final days = byDay.keys.toList()..sort();
      if (days.reversed.take(3).where((day) => byDay[day]!).length >= 2) {
        return true;
      }
    }
    return false;
  }

  static List<QuizKind> requiredKinds(
    SenseProgress progress,
    DateTime now, {
    String? learningDay,
  }) {
    if (progress.requiresFullVerification) {
      return [QuizKind.recall, QuizKind.meaning, QuizKind.listening];
    }
    if (!progress.initiallyComplete) {
      return QuizKind.values
          .where(
            (kind) =>
                progress.independent[kind]!.isEmpty ||
                progress.weakKinds.contains(kind) ||
                progress.pendingKinds.contains(kind),
          )
          .toList();
    }
    if (needsComprehensive(progress, now, learningDay: learningDay)) {
      return [...QuizKind.values];
    }
    final pending = progress.pendingKinds.toList();
    final weak = progress.weakKinds.toList();
    final rotation = progress.validReviews
        .map(progress.reviewDay)
        .toSet()
        .length;
    if (weak.isNotEmpty) {
      final other = QuizKind.values
          .where((kind) => !weak.contains(kind))
          .toList();
      return {
        ...pending,
        ...weak,
        if (other.isNotEmpty && !pending.any(other.contains))
          other[rotation % other.length],
      }.toList();
    }
    if (pending.isNotEmpty) return pending;
    return [QuizKind.values[rotation % 3]];
  }

  static bool eligibleNextSense(SenseProgress progress) {
    if (progress.firstCompletedAt == null) return false;
    final qualified = progress.validReviews
        .where((e) => !progress.reviewRecovered(e))
        .toList();
    final recoveryDays = progress.validReviews
        .where(progress.reviewRecovered)
        .map(progress.reviewDay)
        .toSet();
    qualified.removeWhere((e) => recoveryDays.contains(progress.reviewDay(e)));
    final days = qualified.map(progress.reviewDay).toSet();
    final distant = qualified.any(
      (e) => progress.firstCompletedLearningDay != null
          ? progress
                    .reviewDay(e)
                    .compareTo(
                      dayAfter(progress.firstCompletedLearningDay!, 7),
                    ) >=
                0
          : progress
                    .reviewTime(e)
                    .difference(progress.firstCompletedAt!)
                    .inDays >=
                7,
    );
    return days.length >= 2 && distant;
  }

  /// Admission only: retain question selection for the actual session. An
  /// indexed sense already certifies an answerable question for every kind,
  /// so an untouched day needs no full word/question decoding.
  static bool hasAvailableQuestion(
    SenseEntry sense,
    QuizKind kind,
    SenseProgress progress,
    String day,
  ) {
    final todayAnswers = progress.answers.where((e) => e.learningDay == day);
    if (todayAnswers.isEmpty && sense.hasAllDimensions) return true;
    final todayIds = todayAnswers
        .map((e) => e.payload['question_id'].toString())
        .toSet();
    return sense.questions.any(
      (q) =>
          q.kind == kind && q.hasAnswerableChoices && !todayIds.contains(q.id),
    );
  }

  static QuizQuestion? chooseQuestion(
    SenseEntry sense,
    QuizKind kind,
    SenseProgress progress,
    String day, {
    bool retry = false,
  }) {
    final todayIds = progress.answers
        .where((e) => e.learningDay == day)
        .map((e) => e.payload['question_id'].toString())
        .toSet();
    final questions = sense.questions
        .where((q) => q.kind == kind && q.hasAnswerableChoices)
        .toList();
    questions.sort((a, b) {
      final aEvents = progress.answers.where(
        (e) => e.payload['question_id'] == a.id,
      );
      final bEvents = progress.answers.where(
        (e) => e.payload['question_id'] == b.id,
      );
      if (aEvents.isEmpty != bEvents.isEmpty) return aEvents.isEmpty ? -1 : 1;
      if (aEvents.isEmpty) return a.id.compareTo(b.id);
      return aEvents.last.utc.compareTo(bEvents.last.utc);
    });
    for (final question in questions) {
      // Same-day independent evidence never reuses an already revealed item.
      if (!todayIds.contains(question.id)) return question;
    }
    return null;
  }

  static List<SessionQuestion> orderQuestions(
    List<SessionQuestion> questions, {
    int seed = 0,
    Map<String, List<QuizKind>> priorityKindsBySense = const {},
    bool independentRoundOrder = false,
    Set<String> initiallyExposedSenseIds = const {},
  }) {
    final random = Random(seed);
    final senseOrder = questions.map((q) => q.senseId).toSet().toList()
      ..shuffle(random);
    final result = <SessionQuestion>[];
    if (independentRoundOrder) {
      if (senseOrder.length < 4) {
        throw ArgumentError('盲测至少需要四个不同词');
      }
      // Both spelling probes precede meaning's written English input. Each
      // round keeps a fresh order and three other-sense questions at boundaries.
      final lastPosition = <String, int>{};
      for (final kind in [
        QuizKind.recall,
        QuizKind.listening,
        QuizKind.meaning,
      ]) {
        final candidates =
            senseOrder
                .where(
                  (id) => questions.any(
                    (q) => q.senseId == id && q.question.kind == kind,
                  ),
                )
                .toList()
              ..shuffle(random);
        final ordered = <String>[];
        bool arrange() {
          if (ordered.length == candidates.length) return true;
          for (final id in candidates) {
            if (ordered.contains(id)) continue;
            final previous = lastPosition[id];
            if (previous != null &&
                result.length + ordered.length - previous - 1 < 3) {
              continue;
            }
            ordered.add(id);
            if (arrange()) return true;
            ordered.removeLast();
          }
          return false;
        }

        // Blind creation supplies every dimension for at least four words.
        // Retain a defined order for a caller's sparse later dimension rather
        // than inventing filler questions; answer scoring remains authoritative.
        if (!arrange()) {
          ordered
            ..clear()
            ..addAll(candidates);
        }
        for (final id in ordered) {
          for (final item in questions.where(
            (q) => q.senseId == id && q.question.kind == kind,
          )) {
            lastPosition[id] = result.length;
            result.add(item);
          }
        }
      }
      return result;
    }
    // Build the usual ability rounds first so already-spaced groups retain
    // their existing seeded order.
    final priorities = {
      for (final senseId in senseOrder)
        senseId: [
          ...priorityKindsBySense[senseId] ?? [],
          ...QuizKind.values.where(
            (kind) => !(priorityKindsBySense[senseId] ?? []).contains(kind),
          ),
        ],
    };
    for (var round = 0; round < QuizKind.values.length; round++) {
      for (final senseId in senseOrder) {
        final kind = priorities[senseId]![round];
        result.addAll(
          questions.where(
            (q) => q.senseId == senseId && q.question.kind == kind,
          ),
        );
      }
    }
    final wordBySense = {
      for (final question in questions) question.senseId: question.wordId,
    };
    final initiallyExposedWords = {
      for (final id in initiallyExposedSenseIds)
        if (wordBySense[id] != null) wordBySense[id]!,
    };
    final lastPosition = <String, int>{
      for (final id in initiallyExposedWords) id: -1,
    };
    var alreadySpaced = true;
    for (var index = 0; index < result.length; index++) {
      final previous = lastPosition[result[index].wordId];
      if (previous != null && index - previous - 1 < 3) alreadySpaced = false;
      lastPosition[result[index].wordId] = index;
    }
    if (alreadySpaced) return result;

    // Sparse required abilities can leave short rounds. Keep each sense's
    // priority order and retain three other words between repeats when possible.
    // Seeded sense order breaks ties; no completed ability is added for spacing.
    final bySense = {
      for (final senseId in senseOrder)
        senseId: result.where((q) => q.senseId == senseId).toList(),
    };
    final wordCounts = <String, int>{};
    for (final question in result) {
      wordCounts.update(
        question.wordId,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
    }
    List<SessionQuestion> bestEffortOrder() {
      final offsets = {for (final senseId in senseOrder) senseId: 0};
      final remainingByWord = Map<String, int>.of(wordCounts);
      final positions = <String, int>{
        for (final id in initiallyExposedWords) id: -1,
      };
      final ordered = <SessionQuestion>[];
      while (ordered.length < result.length) {
        final available = senseOrder
            .where((id) => offsets[id]! < bySense[id]!.length)
            .toList();
        final differentWords = available.where(
          (id) => positions[wordBySense[id]] != ordered.length - 1,
        );
        final candidates = differentWords.isNotEmpty
            ? differentWords
            : available;
        final nextSense = candidates.reduce((first, second) {
          final firstWord = wordBySense[first]!;
          final secondWord = wordBySense[second]!;
          final count = remainingByWord[firstWord]!.compareTo(
            remainingByWord[secondWord]!,
          );
          if (count != 0) return count > 0 ? first : second;
          return (positions[firstWord] ?? -result.length - 1) <=
                  (positions[secondWord] ?? -result.length - 1)
              ? first
              : second;
        });
        final next = bySense[nextSense]![offsets[nextSense]!];
        ordered.add(next);
        offsets[nextSense] = offsets[nextSense]! + 1;
        remainingByWord[next.wordId] = remainingByWord[next.wordId]! - 1;
        positions[next.wordId] = ordered.length - 1;
      }
      return ordered;
    }

    final mostQuestions = wordCounts.values.reduce(max);
    final mostFrequent = wordCounts.values
        .where((count) => count == mostQuestions)
        .length;
    // These longest chains alone need this many positions. A smaller group
    // cannot fit that interval. Still avoid adjacent words when the actual
    // pending questions allow it, instead of reverting to sparse ability rounds.
    if ((mostQuestions - 1) * 4 + mostFrequent > result.length) {
      return bestEffortOrder();
    }
    final offsets = {for (final senseId in senseOrder) senseId: 0};
    final spaced = <SessionQuestion>[];
    lastPosition.clear();
    lastPosition.addAll({for (final id in initiallyExposedWords) id: -1});
    while (spaced.length < result.length) {
      String? nextSense;
      var largestRemaining = 0;
      for (final senseId in senseOrder) {
        final remaining = bySense[senseId]!.length - offsets[senseId]!;
        final previous = lastPosition[wordBySense[senseId]];
        if (remaining > largestRemaining &&
            (previous == null || spaced.length - previous - 1 >= 3)) {
          nextSense = senseId;
          largestRemaining = remaining;
        }
      }
      if (nextSense == null) return bestEffortOrder();
      spaced.add(bySense[nextSense]![offsets[nextSense]!]);
      offsets[nextSense] = offsets[nextSense]! + 1;
      lastPosition[wordBySense[nextSense]!] = spaced.length - 1;
    }
    return spaced;
  }
}
