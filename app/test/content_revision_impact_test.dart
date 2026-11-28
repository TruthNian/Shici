// E02: an alternatives-only correction must not revoke an answer whose actual
// classification remains valid. Reproduces the V16 -> V17 adverse recall repair
// with real repository submissions, isolated data/media and no installed app.
import 'dart:io';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

const _senseId = 'w-adverse-core';
const _questionId = '$_senseId-recall-1';

WordEntry _adverse({bool revised = false}) {
  const zh = '不利的；有害的';
  const sentence = 'The storm had an adverse effect on local transport.';
  return WordEntry(
    id: 'w-adverse',
    lemma: 'adverse',
    ipaUs: '/ədˈvɜːrs/',
    ipaUk: '/ədˈvɜːs/',
    audioUs: 'audio/us/adverse.mp3',
    audioUk: 'audio/uk/adverse.mp3',
    senses: [
      SenseEntry(
        id: _senseId,
        pos: 'adjective',
        definitionEn: 'having a negative or harmful effect',
        definitionZh: zh,
        teaching: true,
        questions: [
          QuizQuestion(
            id: _questionId,
            kind: QuizKind.recall,
            prompt:
                '用本义项目标词填空（$zh）：\nThe storm had an ____ effect on local transport.',
            context: sentence,
            answer: 'adverse',
            accepted: ['adverse'],
            // "an negative effect" is not grammatical. The lawful unfavorable
            // forms and the target remain unchanged by the actual V17 repair.
            alternatives: [
              if (!revised) 'negative',
              'unfavorable',
              'unfavourable',
            ],
            version: revised ? 3 : 2,
            feedback: '$sentence\n暴风雨对当地交通造成了不利影响。\n目标词：adverse · $zh',
          ),
          QuizQuestion(
            id: '$_senseId-meaning-1',
            kind: QuizKind.meaning,
            prompt: '先回想，再核对句中 adverse 的意思：\n$sentence',
            context: sentence,
            answer: zh,
            accepted: [zh],
            choices: [zh, '有利的', '精确的'],
            feedback: '$sentence\n目标词：adverse · $zh',
            version: 2,
          ),
          QuizQuestion(
            id: '$_senseId-listening-1',
            kind: QuizKind.listening,
            prompt: '听完整句子，输入正在检验的目标词，再回想并核对它在这句话中的含义；文字和释义在提交后显示。',
            context: 'Adverse weather forced the ship to remain in port.',
            answer: 'adverse',
            accepted: ['adverse'],
            audio: 'audio/listening/adverse-1.mp3',
            meaningAnswer: zh,
            meaningChoices: [zh, '有利的', '精确的'],
            feedback: 'Adverse weather forced the ship to remain in port.\n恶劣天气迫使船留在港内。',
            version: 2,
          ),
        ],
      ),
    ],
  );
}

void main() {
  late Directory temp;
  late AppRepository repo;
  List<WordEntry> edition({bool revised = false}) => [
    _adverse(revised: revised),
    ...List.generate(4, (index) => makeWord(index + 1)),
  ];

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-revision-impact-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'revision-impact-only',
      clock: () => DateTime.utc(2026, 10, 13, 1),
    );
    await repo.loadContent(edition(), contentVersion: 'impact-v16');
    await installFixtureMedia(repo);
  });
  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  StudySession startColdRecall() {
    final session = repo.createBlindTestSession()!;
    final current = session.questions.firstWhere(
      (item) => item.question.id == _questionId,
    );
    // Select the contract's first unseen recall in this headless fixture;
    // no word-page, hint or feedback event is created.
    session.questions
      ..remove(current)
      ..insert(0, current);
    repo.saveSession(session, sync: true);
    return session;
  }

  for (final scenario in [
    (
      name: 'correct target keeps its independent evidence',
      raw: 'adverse',
      oldOutcome: AnswerOutcome.independent,
      newGrade: AnswerOutcome.independent,
      effectiveOutcome: AnswerOutcome.independent,
    ),
    (
      name: 'retained lawful alternative keeps its alternative outcome',
      raw: 'unfavorable',
      oldOutcome: AnswerOutcome.alternative,
      newGrade: AnswerOutcome.alternative,
      effectiveOutcome: AnswerOutcome.alternative,
    ),
    (
      name: 'removed ungrammatical alternative alone requires rechecking',
      raw: 'negative',
      oldOutcome: AnswerOutcome.alternative,
      newGrade: AnswerOutcome.incorrect,
      effectiveOutcome: AnswerOutcome.disputed,
    ),
  ]) {
    test('E02 alternatives-only import: ${scenario.name}', () async {
      final session = startColdRecall();
      final originalQuestion = session.currentQuestion!.question;
      final attempt = repo.submit(session, scenario.raw);
      expect(attempt.outcome, scenario.oldOutcome);
      final originalJson = repo.db.select(
        'SELECT json FROM events WHERE event_id=?',
        [attempt.eventId],
      ).single['json'];

      await repo.loadContent(
        edition(revised: true),
        contentVersion: 'impact-v17',
      );
      final revisedQuestion = repo
          .sense(_senseId)!
          .questions
          .singleWhere((question) => question.id == _questionId);
      expect(revisedQuestion.prompt, originalQuestion.prompt);
      expect(revisedQuestion.answer, originalQuestion.answer);
      expect(revisedQuestion.accepted, originalQuestion.accepted);
      expect(revisedQuestion.alternatives, ['unfavorable', 'unfavourable']);
      expect(
        LearningEngine.evaluate(revisedQuestion, scenario.raw),
        scenario.newGrade,
      );
      expect(
        repo.db.select('SELECT json FROM events WHERE event_id=?', [
          attempt.eventId,
        ]).single['json'],
        originalJson,
      );

      final effective = LearningEngine.effectiveOutcomes(repo.allEvents());
      expect(
        effective[attempt.eventId],
        scenario.effectiveOutcome,
        reason: 'E02 revisits only changed evidence, not every answer to a versioned question.',
      );
      final affectedIds = {
        for (final revision in repo.allEvents().where(
          (event) => event.type == 'content_revision',
        ))
          ...stringList(revision.payload['affected_event_ids']),
      };
      if (scenario.newGrade == scenario.oldOutcome) {
        expect(affectedIds, isNot(contains(attempt.eventId)));
      } else {
        expect(affectedIds, {attempt.eventId});
      }
    });
  }

  test('E02 alternatives expansion revisits a previous failure without turning it into a fresh pass', () async {
    final missing = edition().map((word) {
      if (word.id != 'w-adverse') return word;
      final json = word.toJson();
      for (final question
          in (json['senses'] as List).first['questions'] as List) {
        if (question['id'] == _questionId) {
          question['alternatives'] = ['negative'];
        }
      }
      return WordEntry.fromJson(json);
    }).toList();
    await repo.loadContent(
      missing,
      contentVersion: 'impact-missing-alternative',
    );
    final attempt = repo.submit(startColdRecall(), 'unfavorable');
    expect(attempt.outcome, AnswerOutcome.incorrect);
    await repo.loadContent(
      edition(revised: true),
      contentVersion: 'impact-expanded',
    );
    expect(
      LearningEngine.evaluate(
        repo.sense(_senseId)!.questions.first,
        'unfavorable',
      ),
      AnswerOutcome.alternative,
    );
    expect(
      LearningEngine.effectiveOutcomes(repo.allEvents())[attempt.eventId],
      AnswerOutcome.disputed,
    );
    expect(repo.progress(_senseId).passedKinds, isEmpty);
  });

  test('E02 a real sentence revision still invalidates evidence even when the target matches', () async {
    final attempt = repo.submit(startColdRecall(), 'adverse');
    final changed = edition().map((word) {
      if (word.id != 'w-adverse') return word;
      final json = word.toJson();
      for (final question
          in (json['senses'] as List).first['questions'] as List) {
        if (question['id'] != _questionId) continue;
        question['prompt'] = '用本义项目标词填空（不利的；有害的）：\nThe company suffered an ____ reaction from investors.';
        question['context'] =
            'The company suffered an adverse reaction from investors.';
        question['version'] = 3;
      }
      return WordEntry.fromJson(json);
    }).toList();
    await repo.loadContent(changed, contentVersion: 'impact-new-context');
    expect(
      LearningEngine.evaluate(repo.sense(_senseId)!.questions.first, 'adverse'),
      AnswerOutcome.independent,
    );
    expect(
      LearningEngine.effectiveOutcomes(repo.allEvents())[attempt.eventId],
      AnswerOutcome.disputed,
    );
  });

  for (final changedBytes in [false, true]) {
    test(
      'E02 versioned listening media ${changedBytes ? 'changed bytes require recheck' : 'identical bytes preserve evidence'}',
      () async {
        const relative = 'audio/listening/adverse-1.mp3';
        Future<List<WordEntry>> withMedia(
          String version,
          List<int> bytes,
        ) async {
          final directory = Directory('${repo.contentDir}/versions/$version');
          final audio = File('${directory.path}/$relative');
          await audio.parent.create(recursive: true);
          await audio.writeAsBytes(bytes);
          await File('${directory.path}/manifest.json').writeAsString(
            jsonEncode({
              'files': {relative: sha256.convert(bytes).toString()},
            }),
          );
          return edition().map((word) {
            if (word.id != 'w-adverse') return word;
            final json = word.toJson();
            for (final question
                in (json['senses'] as List).first['questions'] as List) {
              if (question['id'] == '$_senseId-listening-1') {
                question['audio'] = 'versions/$version/$relative';
              }
            }
            return WordEntry.fromJson(json);
          }).toList();
        }

        await repo.loadContent(
          await withMedia('audio-old', [1]),
          contentVersion: 'impact-audio-old',
        );
        final session = startColdRecall();
        final listening = session.questions.firstWhere(
          (item) => item.question.id == '$_senseId-listening-1',
        );
        session.questions
          ..remove(listening)
          ..insert(0, listening);
        repo.markListeningPlayed(session);
        repo.lockListeningAnswer(session, 'adverse');
        repo.markListeningContextPlayed(session);
        final attempt = repo.submit(
          session,
          'adverse',
          meaningAnswer: '不利的；有害的',
        );
        expect(attempt.outcome, AnswerOutcome.independent);
        await repo.loadContent(
          await withMedia('audio-new', changedBytes ? [2] : [1]),
          contentVersion: 'impact-audio-new',
        );
        expect(
          LearningEngine.effectiveOutcomes(repo.allEvents())[attempt.eventId],
          changedBytes ? AnswerOutcome.disputed : AnswerOutcome.independent,
        );
      },
    );
  }
}
