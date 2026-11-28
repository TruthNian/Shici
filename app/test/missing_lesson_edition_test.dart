import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord;

void main() {
  late Directory temp;
  late AppRepository repo;
  final opened = <AppRepository>[];
  final now = DateTime.utc(2026, 11, 5, 8);

  Future<AppRepository> open(String name, {WordEntry? first}) async {
    final result = await AppRepository.init(
      '${temp.path}/$name',
      '${temp.path}/$name-media',
      deviceId: name,
      clock: () => now,
    );
    opened.add(result);
    await result.loadContent([
      first ?? makeWord(0),
      makeWord(1),
      makeWord(2),
    ], contentVersion: name);
    result.setSetting('new_limit', 1, shared: true);
    result.setSetting('review_limit', 0, shared: true);
    return result;
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-missing-lesson-');
    repo = await open('current44');
  });

  tearDown(() async {
    for (final item in opened) {
      item.close();
    }
    opened.clear();
    await temp.delete(recursive: true);
  });

  StudySession oldLesson({
    List<SessionQuestion>? questions,
    Map<String, String>? fingerprints,
    int completed = 1,
    SessionStage stage = SessionStage.result,
  }) => StudySession(
    id: 'old-remote-group',
    generationId: repo.generationId,
    learningDay: repo.learningDay,
    contentVersion: 'unavailable45',
    senseIds: ['s0'],
    lessonSenseIds: ['s0'],
    lessonIndex: completed,
    stage: stage,
    questions:
        questions ??
        [
          for (final q in repo.sense('s0')!.questions)
            SessionQuestion(senseId: 's0', wordId: 'w0', question: q),
        ],
    completedLessonFingerprints: fingerprints,
  );

  void mergeLesson(StudySession lesson) => repo.mergeRemoteEvents([
    LearningEvent(
      eventId: 'peer-completed-introduction',
      deviceId: 'peer',
      deviceSeq: 1,
      generationId: repo.generationId,
      type: 'session_saved',
      learningDay: repo.learningDay,
      utc: now.subtract(const Duration(minutes: 10)),
      payload: {'session': lesson.toJson()},
    ).toJson(),
  ], 1);

  test('legacy completed teaching with unavailable edition uses matching frozen semantic input', () {
    mergeLesson(oldLesson());
    final group = repo.createSession(mode: 'new')!;
    expect(group.lessonSenseIds, isEmpty);
    expect(group.stage, SessionStage.quiz);
    expect(group.questions, hasLength(3));
    expect(repo.progress('s0').answers, isEmpty);
    expect(repo.progress('s0').initiallyComplete, isFalse);
  });

  test(
    'focused listening meaning stage identifies the legacy taught meaning',
    () async {
      final first = makeWord(0).toJson();
      final sense = jsonMap((first['senses'] as List).single);
      sense['questions'] = [
        for (final q in makeWord(0).senses.single.questions)
          if (q.kind == QuizKind.listening)
            {
              ...q.toJson(),
              'meaning_answer': '词义0',
              'meaning_choices': ['词义0', '别的含义'],
            }
          else
            q.toJson(),
      ];
      first['senses'] = [sense];
      await repo.loadContent([
        WordEntry.fromJson(first),
        makeWord(1),
        makeWord(2),
      ], contentVersion: 'current44-focused');
      mergeLesson(
        oldLesson(
          questions: [
            for (final q in repo.sense('s0')!.questions)
              if (q.kind != QuizKind.meaning)
                SessionQuestion(senseId: 's0', wordId: 'w0', question: q),
          ],
        ),
      );
      expect(repo.createSession(mode: 'new')!.lessonSenseIds, isEmpty);
    },
  );

  test('word-only frozen inputs cannot identify a missing old meaning', () {
    mergeLesson(
      oldLesson(
        questions: [
          for (final q in repo.sense('s0')!.questions)
            if (q.kind != QuizKind.meaning)
              SessionQuestion(senseId: 's0', wordId: 'w0', question: q),
        ],
      ),
    );
    expect(repo.createSession(mode: 'new')!.lessonSenseIds, ['s0']);
  });

  test('a later completed snapshot can supply a semantic retry anchor absent from the representative', () {
    final questions = repo.sense('s0')!.questions;
    final early = oldLesson(
      questions: [
        for (final q in questions)
          if (q.kind != QuizKind.meaning)
            SessionQuestion(senseId: 's0', wordId: 'w0', question: q),
      ],
    );
    final later = oldLesson(
      questions: [
        ...early.questions,
        SessionQuestion(
          senseId: 's0',
          wordId: 'w0',
          retry: true,
          question: questions.firstWhere((q) => q.kind == QuizKind.meaning),
        ),
      ],
    );
    repo.mergeRemoteEvents([
      for (final (id, seq, snapshot) in [
        ('a-no-anchor', 1, early),
        ('z-semantic-retry', 2, later),
      ])
        LearningEvent(
          eventId: id,
          deviceId: 'peer',
          deviceSeq: seq,
          generationId: repo.generationId,
          type: 'session_saved',
          learningDay: repo.learningDay,
          utc: now.add(Duration(seconds: seq)),
          payload: {'session': snapshot.toJson()},
        ).toJson(),
    ], 2);
    expect(repo.createSession(mode: 'new')!.lessonSenseIds, isEmpty);
    expect(repo.progress('s0').answers, isEmpty);
  });

  test('a definite different-sense snapshot cannot be bypassed by a same-group matching retry', () async {
    final first = makeWord(0).toJson();
    final otherQuestion = QuizQuestion.fromJson({
      ...repo.sense('s0')!.questions.first.toJson(),
      'id': 'other-snapshot-meaning',
      'prompt': '用本义项目标词填空（另一个含义）：\nAn older context.',
      'feedback': '目标词：word0 · 另一个含义',
    });
    first['senses'] = [
      ...first['senses'] as List,
      {
        'id': 's0-other',
        'definition_zh': '另一个含义',
        'questions': [otherQuestion.toJson()],
      },
    ];
    await repo.loadContent([
      WordEntry.fromJson(first),
      makeWord(1),
      makeWord(2),
    ], contentVersion: 'snapshot-other-meaning');
    final unknown = oldLesson(
      questions: [
        for (final q in repo.sense('s0')!.questions)
          if (q.kind != QuizKind.meaning)
            SessionQuestion(senseId: 's0', wordId: 'w0', question: q),
      ],
    );
    repo.mergeRemoteEvents([
      for (final (id, seq, snapshot) in [
        ('a-unknown', 1, unknown),
        (
          'b-contradictory',
          2,
          oldLesson(
            questions: [
              SessionQuestion(
                senseId: 's0',
                wordId: 'w0',
                question: otherQuestion,
              ),
            ],
          ),
        ),
        ('z-current-match', 3, oldLesson()),
      ])
        LearningEvent(
          eventId: id,
          deviceId: 'peer',
          deviceSeq: seq,
          generationId: repo.generationId,
          type: 'session_saved',
          learningDay: repo.learningDay,
          utc: now.add(Duration(seconds: seq)),
          payload: {'session': snapshot.toJson()},
        ).toJson(),
    ], 3);
    expect(repo.createSession(mode: 'new')!.lessonSenseIds, ['s0']);
  });

  test('a recall template with complete matching glossary clauses identifies legacy teaching', () async {
    final first = makeWord(0).toJson();
    first['senses'] = [
      {
        ...jsonMap((first['senses'] as List).single),
        'definition_zh': '补充说明；词义0',
      },
    ];
    await repo.loadContent([
      WordEntry.fromJson(first),
      makeWord(1),
      makeWord(2),
    ], contentVersion: 'expanded-gloss');
    final q = repo
        .sense('s0')!
        .questions
        .firstWhere((q) => q.kind == QuizKind.recall);
    mergeLesson(
      oldLesson(
        questions: [
          SessionQuestion(
            senseId: 's0',
            wordId: 'w0',
            question: QuizQuestion.fromJson({
              ...q.toJson(),
              'prompt': '用本义项目标词填空（词义0）：\nAn earlier frozen context.',
              'feedback': 'An earlier frozen context.\n目标词：word0 · 词义0',
            }),
          ),
        ],
      ),
    );
    final group = repo.createSession(mode: 'new')!;
    expect(group.lessonSenseIds, isEmpty);
    expect(group.questions, hasLength(3));
    expect(repo.progress('s0').initiallyComplete, isFalse);
  });

  test('partial substrings and a contradictory glossary cue do not identify the old meaning', () {
    final q = repo
        .sense('s0')!
        .questions
        .firstWhere((q) => q.kind == QuizKind.recall);
    mergeLesson(
      oldLesson(
        questions: [
          SessionQuestion(
            senseId: 's0',
            wordId: 'w0',
            question: QuizQuestion.fromJson({
              ...q.toJson(),
              'prompt': '用本义项目标词填空（词义）：\nA word-form context.',
              'feedback': '目标词：word0 · 另外的含义',
            }),
          ),
        ],
      ),
    );
    expect(repo.createSession(mode: 'new')!.lessonSenseIds, ['s0']);
  });

  test(
    'a retry question still carries semantic identity without granting mastery',
    () {
      final q = repo
          .sense('s0')!
          .questions
          .firstWhere((q) => q.kind == QuizKind.recall);
      mergeLesson(
        oldLesson(
          questions: [
            SessionQuestion(
              senseId: 's0',
              wordId: 'w0',
              retry: true,
              question: QuizQuestion.fromJson({
                ...q.toJson(),
                'prompt': '用本义项目标词填空（词义0）：\nAn earlier retry context.',
                'feedback': '目标词：word0 · 词义0',
              }),
            ),
          ],
        ),
      );
      expect(repo.createSession(mode: 'new')!.lessonSenseIds, isEmpty);
      expect(repo.progress('s0').answers, isEmpty);
      expect(repo.progress('s0').initiallyComplete, isFalse);
    },
  );

  test('a rewritten auxiliary recall question does not discard a matching meaning anchor', () {
    mergeLesson(
      oldLesson(
        questions: [
          for (final q in repo.sense('s0')!.questions)
            SessionQuestion(
              senseId: 's0',
              wordId: 'w0',
              question: QuizQuestion.fromJson({
                ...q.toJson(),
                if (q.kind == QuizKind.recall)
                  'prompt': 'An older recall context without a glossary cue',
              }),
            ),
        ],
      ),
    );
    expect(repo.createSession(mode: 'new')!.lessonSenseIds, isEmpty);
  });

  test(
    'nested JSON map order does not change the frozen semantic input',
    () async {
      final first = makeWord(0).toJson();
      final target = jsonMap((first['senses'] as List).single);
      target['questions'] = [
        for (final q in makeWord(0).senses.single.questions)
          {
            ...q.toJson(),
            if (q.kind == QuizKind.meaning)
              'accepted_by_accent': {
                'us': ['词义0'],
                'uk': ['词义0'],
              },
          },
      ];
      first['senses'] = [target];
      await repo.loadContent([
        WordEntry.fromJson(first),
        makeWord(1),
        makeWord(2),
      ], contentVersion: 'nested-map');
      final q = repo
          .sense('s0')!
          .questions
          .firstWhere((q) => q.kind == QuizKind.meaning);
      mergeLesson(
        oldLesson(
          questions: [
            SessionQuestion(
              senseId: 's0',
              wordId: 'w0',
              question: QuizQuestion.fromJson({
                ...q.toJson(),
                'accepted_by_accent': {
                  'uk': ['词义0'],
                  'us': ['词义0'],
                },
              }),
            ),
          ],
        ),
      );
      expect(repo.createSession(mode: 'new')!.lessonSenseIds, isEmpty);
    },
  );

  test(
    'a known different meaning input overrides another matching question',
    () async {
      final first = makeWord(0).toJson();
      final otherQuestion = QuizQuestion.fromJson({
        ...repo.sense('s0')!.questions.first.toJson(),
        'id': 'other-meaning-question',
        'prompt': '用本义项目标词填空（另一个含义）：\nAn older context.',
        'feedback': '目标词：word0 · 另一个含义',
      });
      first['senses'] = [
        ...first['senses'] as List,
        {
          'id': 's0-other',
          'definition_zh': '另一个含义',
          'questions': [otherQuestion.toJson()],
        },
      ];
      await repo.loadContent([
        WordEntry.fromJson(first),
        makeWord(1),
        makeWord(2),
      ], contentVersion: 'known-other-meaning');
      mergeLesson(
        oldLesson(
          questions: [
            for (final q in repo.sense('s0')!.questions)
              SessionQuestion(senseId: 's0', wordId: 'w0', question: q),
            SessionQuestion(
              senseId: 's0',
              wordId: 'w0',
              question: otherQuestion,
            ),
          ],
        ),
      );
      expect(repo.createSession(mode: 'new')!.lessonSenseIds, ['s0']);
    },
  );

  test('changed semantic input or wrong word identity cannot reuse legacy teaching', () async {
    final original = repo.sense('s0')!.questions;
    mergeLesson(
      oldLesson(
        questions: [
          for (final q in original)
            SessionQuestion(
              senseId: 's0',
              wordId: 'w0',
              question: QuizQuestion.fromJson({
                ...q.toJson(),
                if (q.kind == QuizKind.meaning) 'answer': '不同的词义',
              }),
            ),
        ],
      ),
    );
    expect(repo.createSession(mode: 'new')!.lessonSenseIds, ['s0']);
    final other = await open('wrong-word');
    final lesson = oldLesson(
      questions: [
        for (final q in original)
          SessionQuestion(senseId: 's0', wordId: 'different-word', question: q),
      ],
    );
    other.mergeRemoteEvents([
      LearningEvent(
        eventId: 'wrong-word-lesson',
        deviceId: 'peer',
        deviceSeq: 1,
        generationId: other.generationId,
        type: 'session_saved',
        learningDay: other.learningDay,
        utc: now,
        payload: {
          'session': {...lesson.toJson(), 'generation_id': other.generationId},
        },
      ).toJson(),
    ], 1);
    expect(other.createSession(mode: 'new')!.lessonSenseIds, ['s0']);
  });

  test('actual fallback teaching records a fingerprint that survives absent editions on another device', () async {
    final pending = oldLesson(completed: 0, stage: SessionStage.teaching);
    mergeLesson(pending);
    await repo.prepareLearningView();
    final group = repo.resumeSession(pending.id);
    expect(group.contentVersion, 'unavailable45');
    repo.advanceTeaching(group);
    final fingerprint = group.completedLessonFingerprints['s0'];
    expect(fingerprint, startsWith('lesson-v1:'));
    final other = await open('receiver');
    final recorded = StudySession.fromJson({
      ...group.toJson(),
      'generation_id': other.generationId,
      'stage': 'result',
      'questions': <dynamic>[],
    });
    other.mergeRemoteEvents([
      LearningEvent(
        eventId: 'fingerprinted-lesson',
        deviceId: 'peer',
        deviceSeq: 1,
        generationId: other.generationId,
        type: 'session_saved',
        learningDay: other.learningDay,
        utc: now,
        payload: {'session': recorded.toJson()},
      ).toJson(),
    ], 1);
    final next = other.createSession(mode: 'new')!;
    expect(next.lessonSenseIds, isEmpty);
    expect(other.progress('s0').answers, isEmpty);
  });

  test('missing frozen edition with an equivalent renamed sense can display and advance its original lesson identity', () async {
    final pending = oldLesson(completed: 0, stage: SessionStage.teaching);
    mergeLesson(pending);
    final renamed = makeWord(0).toJson();
    renamed['senses'] = [
      {...jsonMap((renamed['senses'] as List).single), 'id': 'renamed-s0'},
    ];
    final renamedWord = WordEntry.fromJson(renamed);
    await repo.loadContent(
      [renamedWord, makeWord(1), makeWord(2)],
      contentVersion: 'renamed-current',
      senseMigrations: {
        's0': ['renamed-s0'],
      },
    );
    await repo.prepareLearningView();
    final group = repo.resumeSession(pending.id);
    expect(group.stage, SessionStage.teaching);
    expect(group.currentLesson, 's0');
    final displayed = repo.displayWordForSessionSense(group, 's0')!;
    expect(displayed.senses.single.id, 's0');
    expect(
      displayed.senses.single.definitionZh,
      repo.sense('renamed-s0')!.definitionZh,
    );
    expect(repo.wordForSense('s0')!.senses.single.id, 'renamed-s0');

    repo.advanceTeaching(group);
    expect(group.lessonIndex, 1);
    expect(group.stage, SessionStage.quiz);
    expect(group.senseIds, ['s0']);
    expect(group.completedLessonFingerprints.keys, ['s0']);
    expect(group.questions.every((item) => item.senseId == 's0'), isTrue);

    final receiver = await open('renamed-receiver', first: renamedWord);
    final currentLesson = receiver.createSession(mode: 'new')!;
    receiver.advanceTeaching(currentLesson);
    expect(
      group.completedLessonFingerprints['s0'],
      currentLesson.completedLessonFingerprints['renamed-s0'],
    );
  });

  test('a mismatched actual lesson fingerprint cannot fall through to matching legacy questions', () async {
    final first = makeWord(0).toJson();
    first['senses'] = [
      {
        ...jsonMap((first['senses'] as List).single),
        'definition_zh': '实质不同的新义',
      },
    ];
    final producer = await open(
      'different-meaning',
      first: WordEntry.fromJson(first),
    );
    final source = producer.createSession(mode: 'new')!;
    producer.advanceTeaching(source);
    mergeLesson(oldLesson(fingerprints: source.completedLessonFingerprints));
    expect(repo.createSession(mode: 'new')!.lessonSenseIds, ['s0']);
  });
}
