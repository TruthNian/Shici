import 'dart:convert';

import 'package:unorm_dart/unorm_dart.dart' as unorm;

enum QuizKind { recall, meaning, listening }

enum AnswerOutcome { independent, incorrect, hinted, alternative, disputed }

/// Whether the response matches its frozen input, separately from whether it
/// can demonstrate independent retrieval.
enum AnswerCorrectness { correct, incorrect, alternative }

enum SessionStage { teaching, quiz, feedback, result }

String outcomeLabel(AnswerOutcome value) => switch (value) {
  AnswerOutcome.independent => '独立通过',
  AnswerOutcome.incorrect => '待复测',
  AnswerOutcome.hinted => '待独立复测',
  AnswerOutcome.alternative => '合理替代表达',
  AnswerOutcome.disputed => '争议暂挂',
};

String kindLabel(QuizKind value) => switch (value) {
  QuizKind.recall => '回忆运用',
  QuizKind.meaning => '语境理解',
  QuizKind.listening => '听音识词',
};

Map<String, dynamic> jsonMap(Object? value) =>
    value is Map ? Map<String, dynamic>.from(value) : <String, dynamic>{};
List<String> stringList(Object? value) =>
    value is List ? value.map((e) => e.toString()).toList() : <String>[];

class WordEntry {
  final String id, lemma, ipaUs, ipaUk, audioUs, audioUk;
  final List<SenseEntry> senses;
  final Map<String, dynamic> modules;
  final List<dynamic> sources;
  final int version;

  WordEntry({
    required this.id,
    required this.lemma,
    this.ipaUs = '',
    this.ipaUk = '',
    this.audioUs = '',
    this.audioUk = '',
    required this.senses,
    this.modules = const {},
    this.sources = const [],
    this.version = 1,
  });

  factory WordEntry.fromJson(Map<String, dynamic> j) => WordEntry(
    id: j['id'].toString(),
    lemma: j['lemma'].toString(),
    ipaUs: (j['ipa_us'] ?? '').toString(),
    ipaUk: (j['ipa_uk'] ?? '').toString(),
    audioUs: (j['audio_us'] ?? '').toString(),
    audioUk: (j['audio_uk'] ?? '').toString(),
    senses: (j['senses'] as List? ?? [])
        .map((e) => SenseEntry.fromJson(jsonMap(e)))
        .toList(),
    modules: jsonMap(j['modules']),
    sources: j['sources'] as List? ?? [],
    version: (j['version'] as num?)?.toInt() ?? 1,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'lemma': lemma,
    'ipa_us': ipaUs,
    'ipa_uk': ipaUk,
    'audio_us': audioUs,
    'audio_uk': audioUk,
    'senses': senses.map((e) => e.toJson()).toList(),
    'modules': modules,
    'sources': sources,
    'version': version,
  };

  String get etymology =>
      (modules['etymology'] ?? modules['history'] ?? '').toString();
}

/// Shared by full and lazily indexed entries without loading the whole word.
extension SensePronunciationReading on WordEntry {
  String ipaForSense(SenseEntry? sense, String accent) {
    final own = accent == 'uk' ? sense?.ipaUk : sense?.ipaUs;
    return own?.trim().isNotEmpty == true
        ? own!
        : (accent == 'uk' ? ipaUk : ipaUs);
  }

  /// A missing distinct pronunciation must never borrow another reading.
  String audioForSense(SenseEntry? sense, String accent) {
    final own = accent == 'uk' ? sense?.audioUk : sense?.audioUs;
    if (own?.trim().isNotEmpty == true) return own!;
    final ownIpa = (accent == 'uk' ? sense?.ipaUk : sense?.ipaUs)?.trim() ?? '';
    final mainIpa = (accent == 'uk' ? ipaUk : ipaUs).trim();
    if (ownIpa.isNotEmpty && ownIpa != mainIpa) return '';
    return accent == 'uk' ? audioUk : audioUs;
  }
}

class SenseEntry {
  final String id, pos, definitionEn, definitionZh;
  final List<Map<String, dynamic>> examples;
  final List<String> collocations;
  final List<Map<String, dynamic>> collocationsZh;
  final List<QuizQuestion> questions;
  final Map<String, String> pronunciation;
  final bool? teaching;
  final List<String> tags;
  final String? sourceSenseId;
  final int? version;
  SenseEntry({
    required this.id,
    this.pos = '',
    this.definitionEn = '',
    this.definitionZh = '',
    this.examples = const [],
    this.collocations = const [],
    this.collocationsZh = const [],
    this.questions = const [],
    this.pronunciation = const {},
    this.teaching,
    this.tags = const [],
    this.sourceSenseId,
    this.version,
  });
  factory SenseEntry.fromJson(Map<String, dynamic> j) => SenseEntry(
    id: j['id'].toString(),
    pos: (j['pos'] ?? '').toString(),
    definitionEn: (j['definition_en'] ?? '').toString(),
    definitionZh: (j['definition_zh'] ?? '').toString(),
    examples: (j['examples'] as List? ?? []).map(jsonMap).toList(),
    collocations: stringList(j['collocations']),
    collocationsZh: (j['collocations_zh'] as List? ?? []).map(jsonMap).toList(),
    questions: (j['questions'] as List? ?? [])
        .map((e) => QuizQuestion.fromJson(jsonMap(e)))
        .toList(),
    pronunciation: jsonMap(j['pronunciation'])
        .map((key, value) => MapEntry(key, value.toString())),
    teaching: j['teaching'] is bool ? j['teaching'] as bool : null,
    tags: stringList(j['tags']),
    sourceSenseId: j['source_sense_id']?.toString(),
    version: (j['version'] as num?)?.toInt(),
  );
  Map<String, dynamic> toJson() => {
    'id': id,
    'pos': pos,
    'definition_en': definitionEn,
    'definition_zh': definitionZh,
    'examples': examples,
    'collocations': collocations,
    if (collocationsZh.isNotEmpty) 'collocations_zh': collocationsZh,
    'questions': questions.map((e) => e.toJson()).toList(),
    if (pronunciation.isNotEmpty) 'pronunciation': pronunciation,
    if (teaching != null) 'teaching': teaching,
    if (tags.isNotEmpty) 'tags': tags,
    if (sourceSenseId != null) 'source_sense_id': sourceSenseId,
    if (version != null) 'version': version,
  };
  String? get ipaUs => pronunciation['ipa_us'];
  String? get ipaUk => pronunciation['ipa_uk'];
  String? get audioUs => pronunciation['audio_us'];
  String? get audioUk => pronunciation['audio_uk'];
  bool get hasAllDimensions =>
      teaching != false &&
      QuizKind.values.every(
        (k) => questions.any((q) => q.kind == k && q.hasAnswerableChoices),
      );
}

class QuizQuestion {
  final String id, prompt, answer, audio, feedback;
  final QuizKind kind;
  final String? context;
  final String? supportZh;
  final List<String> choices, accepted, alternatives;
  final Map<String, List<String>> acceptedByAccent;
  final int version;
  final bool caseSensitive, ignoreTerminalPunctuation;
  final String? meaningAnswer;
  final List<String> meaningChoices;
  QuizQuestion({
    required this.id,
    required this.kind,
    required this.prompt,
    required this.answer,
    this.context,
    this.supportZh,
    this.audio = '',
    this.feedback = '',
    this.choices = const [],
    this.accepted = const [],
    this.acceptedByAccent = const {},
    this.alternatives = const [],
    this.version = 1,
    this.caseSensitive = false,
    this.ignoreTerminalPunctuation = false,
    this.meaningAnswer,
    this.meaningChoices = const [],
  });
  factory QuizQuestion.fromJson(Map<String, dynamic> j) => QuizQuestion(
    id: j['id'].toString(),
    kind: QuizKind.values.firstWhere(
      (e) => e.name == j['kind'],
      orElse: () => QuizKind.recall,
    ),
    prompt: (j['prompt'] ?? '').toString(),
    answer: (j['answer'] ?? '').toString(),
    context: j['context']?.toString(),
    supportZh: j['support_zh']?.toString(),
    audio: (j['audio'] ?? '').toString(),
    feedback: (j['feedback'] ?? '').toString(),
    choices: stringList(j['choices']),
    accepted: stringList(j['accepted']),
    acceptedByAccent: jsonMap(j['accepted_by_accent'])
        .map((accent, values) => MapEntry(accent, stringList(values))),
    alternatives: stringList(j['alternatives']),
    version: (j['version'] as num?)?.toInt() ?? 1,
    caseSensitive: j['case_sensitive'] == true,
    ignoreTerminalPunctuation: j['ignore_terminal_punctuation'] == true,
    meaningAnswer: j['meaning_answer']?.toString(),
    meaningChoices: stringList(j['meaning_choices']),
  );

  /// The same explicit normalization is used for scoring and option integrity.
  String normalizeAnswer(String value) {
    var normalized = unorm.nfc(value).trim().replaceAll(RegExp(r'\s+'), ' ');
    normalized = normalized.replaceAll('\u00a0', ' ').replaceAll('\u2019', "'");
    if (!caseSensitive) normalized = normalized.toLowerCase();
    if (ignoreTerminalPunctuation) {
      normalized = normalized
          .replaceFirst(RegExp(r'[.!?。！？]+$'), '')
          .trimRight();
    }
    return normalized;
  }

  /// A presented choice set must offer an answer accepted as correct. Legacy
  /// listening without either meaning field remains a single-stage question.
  bool get hasAnswerableChoices {
    bool offersCorrectAnswer(List<String> options, Iterable<String> answers) {
      final normalized = options.map(normalizeAnswer).toList();
      final validAnswers = answers
          .map(normalizeAnswer)
          .where((a) => a.isNotEmpty)
          .toSet();
      return normalized.isNotEmpty &&
          normalized.every((option) => option.isNotEmpty) &&
          normalized.toSet().length == normalized.length &&
          normalized.any(validAnswers.contains);
    }

    if (choices.isNotEmpty &&
        !offersCorrectAnswer(choices, [answer, ...accepted])) {
      return false;
    }
    if (meaningAnswer != null || meaningChoices.isNotEmpty) {
      return offersCorrectAnswer(meaningChoices, [meaningAnswer ?? '']);
    }
    return true;
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    'prompt': prompt,
    'answer': answer,
    if (context != null && context!.isNotEmpty) 'context': context,
    if (supportZh != null && supportZh!.isNotEmpty) 'support_zh': supportZh,
    'audio': audio,
    'feedback': feedback,
    'choices': choices,
    'accepted': accepted,
    if (acceptedByAccent.isNotEmpty) 'accepted_by_accent': acceptedByAccent,
    'alternatives': alternatives,
    'version': version,
    'case_sensitive': caseSensitive,
    'ignore_terminal_punctuation': ignoreTerminalPunctuation,
    if (meaningAnswer != null) 'meaning_answer': meaningAnswer,
    if (meaningChoices.isNotEmpty) 'meaning_choices': meaningChoices,
  };
}

class LearningEvent {
  final String eventId, deviceId, generationId, type, learningDay;
  final int deviceSeq;
  final DateTime utc;
  final Map<String, dynamic> payload;
  LearningEvent({
    required this.eventId,
    required this.deviceId,
    required this.generationId,
    required this.type,
    required this.learningDay,
    required this.deviceSeq,
    required this.utc,
    required this.payload,
  });
  factory LearningEvent.fromJson(Map<String, dynamic> j) {
    // The server envelope's payload contains the complete immutable event.
    if (j['type'] == null &&
        j['payload'] is Map &&
        jsonMap(j['payload'])['type'] != null) {
      return LearningEvent.fromJson(jsonMap(j['payload']));
    }
    return LearningEvent(
      eventId: (j['event_id'] ?? j['eventId']).toString(),
      deviceId: (j['device_id'] ?? j['deviceId'] ?? '').toString(),
      generationId: (j['generation_id'] ?? j['epoch'] ?? 'initial').toString(),
      type: (j['type'] ?? 'answer').toString(),
      learningDay: (j['learning_day'] ?? '').toString(),
      deviceSeq: (j['device_seq'] as num?)?.toInt() ?? 0,
      utc:
          DateTime.tryParse((j['occurred_at'] ?? j['utc'] ?? '').toString())
              ?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      payload: jsonMap(j['payload']),
    );
  }
  Map<String, dynamic> toJson() => {
    'event_id': eventId,
    'device_id': deviceId,
    'device_seq': deviceSeq,
    'generation_id': generationId,
    'type': type,
    'occurred_at': utc.toIso8601String(),
    'learning_day': learningDay,
    'payload': payload,
  };
  Map<String, dynamic> toWire() => {
    'event_id': eventId,
    'epoch': generationId,
    'payload': toJson(),
  };
  String encode() => jsonEncode(toJson());
}

class TaskEntry {
  final String id, generationId, learningDay, senseId, wordId;
  String kind;
  bool started, completed, practiceOnly;
  TaskEntry({
    required this.id,
    required this.generationId,
    required this.learningDay,
    required this.senseId,
    required this.wordId,
    this.kind = 'new',
    this.started = false,
    this.completed = false,
    this.practiceOnly = false,
  });
  factory TaskEntry.fromJson(Map<String, dynamic> j) => TaskEntry(
    id: j['id'].toString(),
    generationId: j['generation_id'].toString(),
    learningDay: j['learning_day'].toString(),
    senseId: j['sense_id'].toString(),
    wordId: j['word_id'].toString(),
    kind: (j['kind'] ?? 'new').toString(),
    started: j['started'] == true,
    completed: j['completed'] == true,
    practiceOnly: j['practice_only'] == true,
  );
  Map<String, dynamic> toJson() => {
    'id': id,
    'generation_id': generationId,
    'learning_day': learningDay,
    'sense_id': senseId,
    'word_id': wordId,
    'kind': kind,
    'started': started,
    'completed': completed,
    if (practiceOnly) 'practice_only': true,
  };
}

/// A task is one sense, regardless of its questions or group size.
class DailyStudyLimits {
  static const defaultPerKind = 100;
  static const maxTotal = 1000;
  final int newLimit, reviewLimit;
  const DailyStudyLimits(this.newLimit, this.reviewLimit);

  static bool isValid(int newLimit, int reviewLimit) =>
      newLimit >= 0 && reviewLimit >= 0 && newLimit + reviewLimit <= maxTotal;

  factory DailyStudyLimits.fromSettings(Map<String, dynamic> settings) {
    int read(String key) {
      final value = settings[key];
      return (value is num && value.isFinite ? value.toInt() : defaultPerKind)
          .clamp(0, maxTotal);
    }

    final fresh = read('new_limit');
    // Old peers may send individually valid settings whose sum exceeds the
    // budget. Apply the same deterministic safe pair in UI and scheduling.
    return DailyStudyLimits(
      fresh,
      read('review_limit').clamp(0, maxTotal - fresh),
    );
  }
}

class SessionQuestion {
  final String senseId, wordId;
  final QuizQuestion question;
  final bool retry;
  final bool spacingHelper;
  final String? gradingContentVersion;
  SessionQuestion({
    required this.senseId,
    required this.wordId,
    required this.question,
    this.retry = false,
    this.spacingHelper = false,
    this.gradingContentVersion,
  });
  factory SessionQuestion.fromJson(Map<String, dynamic> j) => SessionQuestion(
    senseId: j['sense_id'].toString(),
    wordId: j['word_id'].toString(),
    question: QuizQuestion.fromJson(jsonMap(j['question'])),
    retry: j['retry'] == true,
    spacingHelper: j['spacing_helper'] == true,
    gradingContentVersion: j['grading_content_version']?.toString(),
  );
  Map<String, dynamic> toJson() => {
    'sense_id': senseId,
    'word_id': wordId,
    'question': question.toJson(),
    'retry': retry,
    if (spacingHelper) 'spacing_helper': true,
    if (gradingContentVersion != null)
      'grading_content_version': gradingContentVersion,
  };
}

class AttemptResult {
  final String eventId, senseId, questionId, rawAnswer;
  final AnswerOutcome outcome;
  final bool recovered;
  final String feedback;
  AttemptResult({
    required this.eventId,
    required this.senseId,
    required this.questionId,
    required this.rawAnswer,
    required this.outcome,
    this.recovered = false,
    this.feedback = '',
  });
  factory AttemptResult.fromJson(Map<String, dynamic> j) => AttemptResult(
    eventId: j['event_id'].toString(),
    senseId: j['sense_id'].toString(),
    questionId: j['question_id'].toString(),
    rawAnswer: (j['raw_answer'] ?? '').toString(),
    outcome: AnswerOutcome.values.firstWhere(
      (e) => e.name == j['outcome'],
      orElse: () => AnswerOutcome.disputed,
    ),
    recovered: j['recovered'] == true,
    feedback: (j['feedback'] ?? '').toString(),
  );
  Map<String, dynamic> toJson() => {
    'event_id': eventId,
    'sense_id': senseId,
    'question_id': questionId,
    'raw_answer': rawAnswer,
    'outcome': outcome.name,
    'recovered': recovered,
    'feedback': feedback,
  };
}

/// The word is frozen before meaning choices are exposed. A question may occur
/// again later in a group, so this state belongs to its index as well as its id.
class ListeningResponse {
  bool playbackStarted, contextPlaybackStarted, legacyExposed, conflict;
  String? lockedAnswer;
  String? wordAudioPath, wordAudioSha256, wordAudioAccent;
  ListeningResponse({
    this.playbackStarted = false,
    this.contextPlaybackStarted = false,
    this.legacyExposed = false,
    this.conflict = false,
    this.lockedAnswer,
    this.wordAudioPath,
    this.wordAudioSha256,
    this.wordAudioAccent,
  });
  factory ListeningResponse.fromJson(Map<String, dynamic> j) =>
      ListeningResponse(
        playbackStarted: j['playback_started'] == true,
        contextPlaybackStarted: j['context_playback_started'] == true,
        legacyExposed: j['legacy_exposed'] == true,
        conflict: j['conflict'] == true,
        lockedAnswer: j['locked_answer'] is String
            ? j['locked_answer'] as String
            : null,
        wordAudioPath: j['word_audio_path'] as String?,
        wordAudioSha256: j['word_audio_sha256'] as String?,
        wordAudioAccent: j['word_audio_accent'] as String?,
      );
  Map<String, dynamic> toJson() => {
    'playback_started': playbackStarted,
    'context_playback_started': contextPlaybackStarted,
    'legacy_exposed': legacyExposed,
    'conflict': conflict,
    if (lockedAnswer != null) 'locked_answer': lockedAnswer,
    if (wordAudioPath != null) 'word_audio_path': wordAudioPath,
    if (wordAudioSha256 != null) 'word_audio_sha256': wordAudioSha256,
    if (wordAudioAccent != null) 'word_audio_accent': wordAudioAccent,
  };
}

class StudySession {
  final String id, generationId, learningDay;
  final List<String> senseIds, lessonSenseIds;
  final List<SessionQuestion> questions;
  final bool directTest;
  final bool blindTest;
  bool targetDisclosed;
  String? targetDisclosureSource;
  final Set<String> playedListeningQuestions;
  final Map<String, ListeningResponse> listeningResponses;
  final bool manualContinuation;
  final String? contentVersion;
  SessionStage stage;
  int index, lessonIndex;
  String draft, meaningDraft;
  bool hinted;
  AttemptResult? lastAttempt;
  final List<AttemptResult> attempts;
  final Map<String, int> revealedAt;
  final Map<String, String> revealedAtEventIds;
  final Map<String, int> retryCounts;
  final List<String> suspended;
  final List<String> reviewSenseIds;
  final Map<String, List<QuizKind>> requiredKindsBySense;
  final Set<String> spacingHelperSenseIds;

  /// Identity of the teaching content actually displayed and advanced. A
  /// restored group may have a different frozen version from the local catalog.
  final Map<String, String> completedLessonFingerprints;
  StudySession({
    required this.id,
    required this.generationId,
    required this.learningDay,
    required this.senseIds,
    required this.lessonSenseIds,
    required this.questions,
    this.directTest = false,
    this.blindTest = false,
    this.targetDisclosed = false,
    this.targetDisclosureSource,
    Set<String>? playedListeningQuestions,
    Map<String, ListeningResponse>? listeningResponses,
    this.manualContinuation = false,
    this.contentVersion,
    this.stage = SessionStage.teaching,
    this.index = 0,
    this.lessonIndex = 0,
    this.draft = '',
    this.meaningDraft = '',
    this.hinted = false,
    this.lastAttempt,
    List<AttemptResult>? attempts,
    Map<String, int>? revealedAt,
    Map<String, String>? revealedAtEventIds,
    Map<String, int>? retryCounts,
    List<String>? suspended,
    List<String>? reviewSenseIds,
    Map<String, List<QuizKind>>? requiredKindsBySense,
    Set<String>? spacingHelperSenseIds,
    Map<String, String>? completedLessonFingerprints,
  }) : playedListeningQuestions = playedListeningQuestions ?? {},
       listeningResponses = listeningResponses ?? {},
       attempts = attempts ?? [],
       revealedAt = revealedAt ?? {},
       revealedAtEventIds = revealedAtEventIds ?? {},
       retryCounts = retryCounts ?? {},
       suspended = suspended ?? [],
       reviewSenseIds = reviewSenseIds ?? [],
       requiredKindsBySense = requiredKindsBySense ?? {},
       spacingHelperSenseIds = spacingHelperSenseIds ?? {},
       completedLessonFingerprints = completedLessonFingerprints ?? {};
  SessionQuestion? get currentQuestion =>
      index < questions.length ? questions[index] : null;
  bool get reviewOnly =>
      !blindTest &&
      senseIds.isNotEmpty &&
      senseIds.every(reviewSenseIds.contains);
  bool matchesStudyMode(String mode) =>
      !blindTest &&
      (mode == 'practice'
          ? targetDisclosed
          : !targetDisclosed && (mode == 'review' ? reviewOnly : !reviewOnly));
  String? get currentLesson =>
      lessonIndex < lessonSenseIds.length ? lessonSenseIds[lessonIndex] : null;
  String get listeningResponseKey =>
      '$index|${currentQuestion?.question.id ?? ''}';
  ListeningResponse? get listeningResponse =>
      currentQuestion?.question.kind == QuizKind.listening
      ? listeningResponses[listeningResponseKey]
      : null;
  static Map<String, ListeningResponse> listeningResponsesFromJson(
    Map<String, dynamic> j,
  ) {
    final responses = jsonMap(j['listening_responses']).map(
      (key, value) => MapEntry(key, ListeningResponse.fromJson(jsonMap(value))),
    );
    // Old listening screens exposed meaning choices before typing. Only the
    // currently displayed quiz is affected; unseen future questions are fresh.
    if (j['listening_protocol_version'] != 1 && j['stage'] == 'quiz') {
      final index = (j['index'] as num?)?.toInt() ?? 0;
      final questions = j['questions'] as List? ?? [];
      if (index >= 0 && index < questions.length) {
        final question = jsonMap(jsonMap(questions[index])['question']);
        if (question['kind'] == 'listening') {
          (responses['$index|${question['id']}'] ??= ListeningResponse())
                  .legacyExposed =
              true;
        }
      }
    }
    return responses;
  }

  static bool _singleTargetTeaching(Map<String, dynamic> j) =>
      j['blind_test'] != true &&
      stringList(j['lesson_sense_ids']).isNotEmpty &&
      (j['questions'] as List? ?? [])
              .map((q) => jsonMap(q)['word_id'].toString())
              .toSet()
              .length ==
          1;

  factory StudySession.fromJson(Map<String, dynamic> j) => StudySession(
    id: j['id'].toString(),
    generationId: j['generation_id'].toString(),
    learningDay: j['learning_day'].toString(),
    senseIds: stringList(j['sense_ids']),
    lessonSenseIds: stringList(j['lesson_sense_ids']),
    questions: (j['questions'] as List? ?? [])
        .map((e) => SessionQuestion.fromJson(jsonMap(e)))
        .toList(),
    directTest: j['direct_test'] == true,
    blindTest: j['blind_test'] == true,
    targetDisclosed:
        j['target_disclosed'] == true ||
        (!j.containsKey('target_disclosed') &&
            (_singleTargetTeaching(j) ||
                j['direct_test'] == true &&
                    stringList(j['sense_ids']).length == 1)),
    targetDisclosureSource:
        j['target_disclosure_source']?.toString() ??
        (!j.containsKey('target_disclosed') && _singleTargetTeaching(j)
            ? 'single_target_teaching'
            : null) ??
        (!j.containsKey('target_disclosed') &&
                j['direct_test'] == true &&
                stringList(j['sense_ids']).length == 1
            ? 'legacy_single_target'
            : null),
    playedListeningQuestions: stringList(j['played_listening_questions'])
        .toSet(),
    listeningResponses: listeningResponsesFromJson(j),
    manualContinuation: j['manual_continuation'] == true,
    contentVersion: j['content_version']?.toString(),
    stage: SessionStage.values.firstWhere(
      (e) => e.name == j['stage'],
      orElse: () => SessionStage.teaching,
    ),
    index: (j['index'] as num?)?.toInt() ?? 0,
    lessonIndex: (j['lesson_index'] as num?)?.toInt() ?? 0,
    draft: (j['draft'] ?? '').toString(),
    meaningDraft: (j['meaning_draft'] ?? '').toString(),
    hinted: j['hinted'] == true,
    lastAttempt: j['last_attempt'] == null
        ? null
        : AttemptResult.fromJson(jsonMap(j['last_attempt'])),
    attempts: (j['attempts'] as List? ?? [])
        .map((e) => AttemptResult.fromJson(jsonMap(e)))
        .toList(),
    revealedAt: jsonMap(j['revealed_at'])
        .map((k, v) => MapEntry(k, (v as num).toInt())),
    revealedAtEventIds: jsonMap(j['revealed_at_event_ids'])
        .map((k, v) => MapEntry(k, v.toString())),
    retryCounts: jsonMap(j['retry_counts'])
        .map((k, v) => MapEntry(k, (v as num).toInt())),
    suspended: stringList(j['suspended']),
    reviewSenseIds: stringList(j['review_sense_ids']),
    requiredKindsBySense: jsonMap(j['required_kinds_by_sense']).map(
      (id, value) => MapEntry(
        id,
        QuizKind.values
            .where((k) => stringList(value).contains(k.name))
            .toList(),
      ),
    ),
    spacingHelperSenseIds: stringList(j['spacing_helper_sense_ids']).toSet(),
    completedLessonFingerprints: {
      for (final entry in jsonMap(j['completed_lesson_fingerprints']).entries)
        if (entry.value is String) entry.key: entry.value as String,
    },
  );
  Map<String, dynamic> toJson() => {
    'id': id,
    'generation_id': generationId,
    'learning_day': learningDay,
    'sense_ids': senseIds,
    'lesson_sense_ids': lessonSenseIds,
    'questions': questions.map((e) => e.toJson()).toList(),
    'direct_test': directTest,
    'blind_test': blindTest,
    'target_disclosed': targetDisclosed,
    if (targetDisclosureSource != null)
      'target_disclosure_source': targetDisclosureSource,
    'played_listening_questions': playedListeningQuestions.toList(),
    'listening_protocol_version': 1,
    'listening_responses': {
      for (final entry in listeningResponses.entries)
        entry.key: entry.value.toJson(),
    },
    'manual_continuation': manualContinuation,
    if (contentVersion != null) 'content_version': contentVersion,
    'stage': stage.name,
    'index': index,
    'lesson_index': lessonIndex,
    'draft': draft,
    'meaning_draft': meaningDraft,
    'hinted': hinted,
    'last_attempt': lastAttempt?.toJson(),
    'attempts': attempts.map((e) => e.toJson()).toList(),
    'revealed_at': revealedAt,
    if (revealedAtEventIds.isNotEmpty)
      'revealed_at_event_ids': revealedAtEventIds,
    'retry_counts': retryCounts,
    'suspended': suspended,
    'review_sense_ids': reviewSenseIds,
    'required_kinds_by_sense': requiredKindsBySense.map(
      (id, kinds) => MapEntry(id, kinds.map((k) => k.name).toList()),
    ),
    if (spacingHelperSenseIds.isNotEmpty)
      'spacing_helper_sense_ids': spacingHelperSenseIds.toList(),
    if (completedLessonFingerprints.isNotEmpty)
      'completed_lesson_fingerprints': completedLessonFingerprints,
  };
}

class AbilityRetryState {
  final List<LearningEvent> consecutiveFailures;
  final LearningEvent? remedialCompleted;
  final int automaticRetestCount;
  final bool needsTeaching;
  const AbilityRetryState({
    required this.consecutiveFailures,
    required this.remedialCompleted,
    required this.automaticRetestCount,
    required this.needsTeaching,
  });
  bool get automaticExhausted =>
      remedialCompleted != null && automaticRetestCount >= 1;
}

class SenseProgress {
  final String senseId, wordId;
  final Map<QuizKind, List<LearningEvent>> independent;
  final Map<QuizKind, List<LearningEvent>> failures;
  final List<LearningEvent> answers;
  final Set<String> unresolvedFailureIds;
  final Set<String> disputedIds;
  final DateTime? firstCompletedAt, lastComprehensiveAt, dueAt;

  /// Historical routing fact only: the original response records once covered
  /// all abilities. Later input corrections may invalidate their independent
  /// evidence without making the learner new to this sense again.
  final DateTime? recordedInitialCompletionAt;
  final String? recordedInitialCompletionLearningDay;
  final int reviewLevel;
  final List<LearningEvent> validReviews;
  final Map<String, AnswerOutcome> effectiveOutcomes;
  final Map<String, bool> effectiveReviewRecovery;
  final Map<String, String> effectiveReviewLearningDays;
  final Map<String, DateTime> effectiveReviewTimes;
  final String? firstCompletedLearningDay, lastComprehensiveLearningDay;
  final String? dueLearningDay;
  SenseProgress({
    required this.senseId,
    required this.wordId,
    required this.independent,
    required this.failures,
    required this.answers,
    required this.unresolvedFailureIds,
    required this.disputedIds,
    this.firstCompletedAt,
    this.recordedInitialCompletionAt,
    this.recordedInitialCompletionLearningDay,
    this.lastComprehensiveAt,
    this.dueAt,
    this.reviewLevel = 0,
    this.validReviews = const [],
    this.effectiveOutcomes = const {},
    this.effectiveReviewRecovery = const {},
    this.effectiveReviewLearningDays = const {},
    this.effectiveReviewTimes = const {},
    this.firstCompletedLearningDay,
    this.lastComprehensiveLearningDay,
    this.dueLearningDay,
  });
  bool get initiallyComplete => firstCompletedAt != null;

  /// Does not grant mastery, a review interval, or independent answer evidence.
  bool get hasCompletedInitialLearning =>
      initiallyComplete || recordedInitialCompletionAt != null;
  bool get needsInitialRecheck =>
      hasCompletedInitialLearning && !initiallyComplete;
  bool reviewRecovered(LearningEvent review) =>
      effectiveReviewRecovery[review.eventId] ??
      review.payload['recovered'] == true;
  String reviewDay(LearningEvent review) =>
      effectiveReviewLearningDays[review.eventId] ?? review.learningDay;
  DateTime reviewTime(LearningEvent review) =>
      effectiveReviewTimes[review.eventId] ?? review.utc;
  bool get weak => unresolvedFailureIds.isNotEmpty;
  bool get pendingReview => disputedIds.isNotEmpty || weak;
  Set<QuizKind> get passedKinds => independent.entries
      .where((e) => e.value.isNotEmpty)
      .map((e) => e.key)
      .toSet();
  Set<QuizKind> get weakKinds => QuizKind.values
      .where(
        (k) =>
            failures[k]!.any((e) => unresolvedFailureIds.contains(e.eventId)),
      )
      .toSet();
  Set<QuizKind> get pendingKinds => QuizKind.values
      .where(
        (kind) => answers.any(
          (answer) =>
              disputedIds.contains(answer.eventId) &&
              answer.payload['kind'] == kind.name,
        ),
      )
      .toSet();
  bool get requiresFullVerification => disputedIds
      .difference(answers.map((answer) => answer.eventId).toSet())
      .isNotEmpty;
  bool due(DateTime now, {String? learningDay}) =>
      initiallyComplete &&
      (learningDay != null && dueLearningDay != null
          ? learningDay.compareTo(dueLearningDay!) >= 0
          : dueAt == null || !dueAt!.isAfter(now));
}

/// Today's task accounting without cumulative history/review diagnostics.
class TodayLearningStats {
  final int todayTasks,
      todayAnswers,
      newTasks,
      reviewTasks,
      knownTasks,
      pendingKnownTasks,
      completedTasks;
  const TodayLearningStats({
    required this.todayTasks,
    required this.todayAnswers,
    required this.newTasks,
    required this.reviewTasks,
    required this.knownTasks,
    required this.pendingKnownTasks,
    required this.completedTasks,
  });

  int get confirmedKnownTasks => knownTasks;
  int get plannedKnownTasks => knownTasks + pendingKnownTasks;
}

class WordMistakeSummary {
  final String wordId;
  final int count;
  final DateTime lastMistakeAt;
  final Map<String, int> senseCounts;
  final Map<QuizKind, int> kindCounts;
  final bool pending;
  const WordMistakeSummary({
    required this.wordId,
    required this.count,
    required this.lastMistakeAt,
    required this.senseCounts,
    required this.kindCounts,
    required this.pending,
  });
}

class LearningStats {
  final int verifiedWords,
      totalWords,
      todayTasks,
      todayAnswers,
      newTasks,
      reviewTasks,
      knownTasks,
      pendingKnownTasks,
      completedTasks,
      weakSenses,
      pendingSenses,
      archivedEvents;
  final Map<QuizKind, Map<AnswerOutcome, int>> dimensions;

  /// Response mistakes can overlap non-independent evidence in [dimensions].
  final Map<QuizKind, int> trueErrors;

  /// The exact pending set used by both the review total and its rows.
  final List<SenseProgress> reviewSenses;
  final Set<String> comprehensiveReviewSenseIds;
  final List<WordMistakeSummary> mistakeWords;
  LearningStats({
    required this.verifiedWords,
    required this.totalWords,
    required this.todayTasks,
    required this.todayAnswers,
    required this.newTasks,
    required this.reviewTasks,
    required this.knownTasks,
    required this.pendingKnownTasks,
    required this.completedTasks,
    required this.weakSenses,
    required this.pendingSenses,
    required this.archivedEvents,
    required this.dimensions,
    this.trueErrors = const {},
    this.reviewSenses = const [],
    this.comprehensiveReviewSenseIds = const {},
    this.mistakeWords = const [],
  });

  /// A planned confirmation is not evidence that the learner already knows it.
  int get confirmedKnownTasks => knownTasks;
  int get plannedKnownTasks => knownTasks + pendingKnownTasks;
}

class RestorePoint {
  final String id, reason, generationId;
  final DateTime createdAt;
  final int eventCount;
  final Map<String, dynamic> manifest;
  RestorePoint({
    required this.id,
    required this.reason,
    required this.generationId,
    required this.createdAt,
    required this.eventCount,
    required this.manifest,
  });
  factory RestorePoint.fromJson(Map<String, dynamic> j) => RestorePoint(
    id: j['id'].toString(),
    reason: j['reason'].toString(),
    generationId: j['generation_id'].toString(),
    createdAt: DateTime.parse(j['created_at'].toString()),
    eventCount: (j['event_count'] as num).toInt(),
    manifest: jsonMap(j['manifest']),
  );
  Map<String, dynamic> toJson() => {
    'id': id,
    'reason': reason,
    'generation_id': generationId,
    'created_at': createdAt.toIso8601String(),
    'event_count': eventCount,
    'manifest': manifest,
  };
}

class BackupPreview {
  final DateTime createdAt;
  final int events, words, mediaFiles;
  final String generationId;
  BackupPreview({
    required this.createdAt,
    required this.events,
    required this.words,
    required this.mediaFiles,
    required this.generationId,
  });
}
