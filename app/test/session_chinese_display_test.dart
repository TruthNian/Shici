// Reproduces the retained V5 QA group losing V9 Chinese display additions.
// Only temporary profiles are used; no installed QA or user data is modified.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show installFixtureMedia;

// Export canonical JSON recursively sorts map keys, preserves list order, and
// hashes compact UTF-8. This fixed digest is also checked by production_words.
const _historySourceSha =
    'eb38c5727e4422798e1346836cdc7eae7c11a3257595fa2c013b80867f616a22';
const _historySource = [
  {
    'z': {
      'second': ['保留顺序', 2],
      'first': true,
    },
    'text': '源材料：café / 词源 ə',
    'source_line': 7,
    'a': null,
  },
  {
    'text': 'second record',
    'tags': ['late', 'early'],
  },
];

void main() {
  test('T03/E02: compatible Chinese additions reach an old unfinished group without changing its source or attempts', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-chinese-display-',
    );
    final repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
    );
    const context = 'This particular circumstance requires extra care.';
    const example = 'One circumstance made the task harder: the lack of time.';
    WordEntry content(
      String version, {
      bool translated = false,
      bool changedMeaning = false,
      String historySourceSha = _historySourceSha,
    }) => WordEntry(
      id: 'w-circumstance',
      lemma: 'circumstance',
      ipaUs: 'source-$version',
      audioUs: 'versions/$version/audio/us/circumstance.mp3',
      modules: {
        '5': {
          'language': translated ? 'zh' : 'en',
          'summary': translated ? '中文词源$version' : 'Original English history',
          'detail': translated ? ['中文细节$version'] : ['Original English detail'],
          if (translated)
            'source_material_sha256': historySourceSha
          else
            'source_material': _historySource,
        },
      },
      senses: [
        SenseEntry(
          id: 'w-circumstance-core',
          pos: 'noun',
          definitionEn: changedMeaning
              ? 'a different meaning'
              : 'a fact or condition connected with a situation',
          definitionZh: '情况；条件',
          collocations: ['particular circumstance', 'special circumstance'],
          collocationsZh: translated
              ? [
                  {'en': 'particular circumstance', 'zh': '具体情况'},
                  {'en': 'new phrase', 'zh': '不能套用的新搭配'},
                ]
              : [],
          examples: [
            {'en': example, 'zh': translated ? '有一种情况使任务更难：时间不足。' : ''},
          ],
          questions: [
            QuizQuestion(
              id: 'w-circumstance-core-recall-1',
              kind: QuizKind.recall,
              prompt: '用本义项目标词填空（情况；条件）：\nThis particular ____ requires extra care.',
              context: context,
              answer: 'circumstance',
              feedback:
                  '$context\n${translated ? '这种具体情况需要格外谨慎。\n目标词：circumstance · 情况；条件' : '这里表达：情况；条件。'}',
            ),
            QuizQuestion(
              id: 'w-circumstance-core-meaning-1',
              kind: QuizKind.meaning,
              prompt: '先回想，再核对句中 circumstance 的意思：\n$context',
              context: context,
              answer: '情况；条件',
              feedback: translated
                  ? '$context\n这种具体情况需要格外谨慎。\n目标词：circumstance · 情况；条件'
                  : 'circumstance 在此表示“情况；条件”。',
            ),
            QuizQuestion(
              id: 'w-circumstance-core-listening-1',
              kind: QuizKind.listening,
              prompt: '听完整句子，提交后显示文字。',
              context: translated
                  ? 'We considered every circumstance before deciding.'
                  : null,
              audio: 'versions/$version/audio/listening/circumstance-1.mp3',
              answer: 'circumstance',
              feedback: translated
                  ? 'We considered every circumstance before deciding.\n作决定前，我们考虑了每一种情况。\n目标词：circumstance · 情况；条件'
                  : '',
            ),
          ],
        ),
      ],
    );
    try {
      await repo.loadContent([content('5-old')], contentVersion: '5-old');
      await installFixtureMedia(repo);
      final started = repo.createSession(
        senseId: 'w-circumstance-core',
        directTest: true,
      )!;
      // The observed V5 QA snapshot predates explicit content_version. Its
      // immutable listening media path still identifies the correct source.
      final oldSnapshot = {...started.toJson()}..remove('content_version');
      repo.db.execute('UPDATE sessions SET json=? WHERE id=?', [
        jsonEncode(oldSnapshot),
        started.id,
      ]);
      final session = repo.sessionById(started.id)!;
      session.draft = 'circumstance';
      repo.submit(session, session.draft);
      final originalSession = jsonEncode(session.toJson());
      final originalAnswer = repo
          .allEvents()
          .singleWhere((event) => event.type == 'answer')
          .encode();
      final originalContent = repo.db.select(
        'SELECT json FROM content_versions WHERE version=?',
        ['5-old'],
      ).first['json'];
      await repo.loadContent([
        content('9-new', translated: true),
      ], contentVersion: '9-new');
      final display = repo.displayWordForSessionSense(
        session,
        'w-circumstance-core',
      )!;
      expect(display.senses.single.collocationsZh, [
        {'en': 'particular circumstance', 'zh': '具体情况'},
      ]);
      expect(display.senses.single.examples.single['zh'], '有一种情况使任务更难：时间不足。');
      expect(display.audioUs, 'versions/5-old/audio/us/circumstance.mp3');
      expect(display.ipaUs, 'source-5-old');
      expect(jsonMap(display.modules['5'])['summary'], '中文词源9-new');
      expect(jsonMap(display.modules['5'])['language'], 'zh');
      expect(
        jsonMap(
          repo
              .wordForSessionSense(session, 'w-circumstance-core')!
              .modules['5'],
        )['language'],
        'en',
      );
      expect(jsonMap(display.modules['5'])['detail'], ['中文细节9-new']);
      expect(jsonMap(display.modules['5'])['source_material'], _historySource);
      expect(
        display.senses.single.questions.map((question) => question.toJson()),
        repo
            .wordForSessionSense(session, 'w-circumstance-core')!
            .senses
            .single
            .questions
            .map((question) => question.toJson()),
      );
      expect(
        repo.feedbackForSessionQuestion(session, session.currentQuestion!),
        '$context\n这种具体情况需要格外谨慎。\n这里表达：情况；条件。',
      );
      final legacyRecall = SessionQuestion.fromJson({
        ...session.currentQuestion!.toJson(),
        'question': {...session.currentQuestion!.question.toJson()}
          ..remove('context'),
      });
      expect(
        repo.feedbackForSessionQuestion(session, legacyRecall),
        contains('这种具体情况需要格外谨慎。'),
      );
      final oldMeaning = session.questions.singleWhere(
        (item) => item.question.kind == QuizKind.meaning,
      );
      final legacyMeaning = SessionQuestion.fromJson({
        ...oldMeaning.toJson(),
        'question': {...oldMeaning.question.toJson()}..remove('context'),
      });
      expect(
        repo.feedbackForSessionQuestion(session, legacyMeaning),
        contains('这种具体情况需要格外谨慎。'),
      );
      final oldListening = session.questions.singleWhere(
        (item) => item.question.kind == QuizKind.listening,
      );
      expect(repo.feedbackForSessionQuestion(session, oldListening), '');
      expect(jsonEncode(session.toJson()), originalSession);
      expect(
        repo
            .allEvents()
            .singleWhere((event) => event.type == 'answer')
            .encode(),
        originalAnswer,
      );
      expect(
        repo.db.select('SELECT json FROM content_versions WHERE version=?', [
          '5-old',
        ]).first['json'],
        originalContent,
      );
      await installFixtureMedia(repo);
      final fingerprintSession = StudySession.fromJson({
        ...session.toJson(),
        'id': 'fingerprint-history-fixture',
        'content_version': '9-new',
      });
      final changedSentence = content(
        '10-new-sentence',
        translated: true,
      ).toJson();
      final changedQuestion =
          ((changedSentence['senses'] as List).single['questions'] as List)
                  .first
              as Map;
      changedQuestion['context'] =
          'This exceptional circumstance requires extra care.';
      changedQuestion['prompt'] =
          '用本义项目标词填空（情况；条件）：\nThis exceptional ____ requires extra care.';
      changedQuestion['feedback'] = 'This exceptional circumstance requires extra care.\n这种特殊情况需要格外谨慎。\n目标词：circumstance · 情况；条件';
      await repo.loadContent([
        WordEntry.fromJson(changedSentence),
      ], contentVersion: '10-new-sentence');
      expect(
        jsonMap(
          repo
              .displayWordForSessionSense(
                fingerprintSession,
                'w-circumstance-core',
              )!
              .modules['5'],
        )['summary'],
        '中文词源10-new-sentence',
      );
      expect(
        repo.feedbackForSessionQuestion(session, session.currentQuestion!),
        session.currentQuestion!.question.feedback,
      );
      expect(
        repo.feedbackForSessionQuestion(session, legacyRecall),
        legacyRecall.question.feedback,
      );
      await installFixtureMedia(repo);
      await repo.loadContent([
        content(
          '10-other-source',
          translated: true,
          historySourceSha: '0' * 64,
        ),
      ], contentVersion: '10-other-source');
      expect(
        jsonMap(
          repo
              .displayWordForSessionSense(session, 'w-circumstance-core')!
              .modules['5'],
        )['summary'],
        'Original English history',
      );
      expect(
        jsonMap(
          repo
              .displayWordForSessionSense(
                fingerprintSession,
                'w-circumstance-core',
              )!
              .modules['5'],
        )['summary'],
        '中文词源9-new',
      );
      await installFixtureMedia(repo);
      await repo.loadContent([
        content('10-other-meaning', translated: true, changedMeaning: true),
      ], contentVersion: '10-other-meaning');
      expect(
        repo
            .displayWordForSessionSense(session, 'w-circumstance-core')!
            .senses
            .single
            .collocationsZh,
        isEmpty,
      );
      expect(
        repo.feedbackForSessionQuestion(session, session.currentQuestion!),
        session.currentQuestion!.question.feedback,
      );
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });
}
