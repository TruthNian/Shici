import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';

import 'learning_view_test_support.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/ui/app.dart';

class DictionaryController extends ChangeNotifier implements AppController {
  @override
  final AppRepository repo;
  DictionaryController(this.repo);
  @override
  Future<bool> ensureLearningView() async => true;
  @override
  void saved({bool refreshView = true, bool syncImmediately = true}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

List<String> readingNotes(
  Object? value, {
  List<String> pos = const ['noun', 'verb', 'article', 'determiner', 'pronoun'],
}) => pronunciationReadingNotes(value, retainedPos: pos);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late AppRepository repo;
  late DictionaryController app;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-reading-display-');
    repo = await AppRepository.init('${temp.path}/db', '${temp.path}/content');
    app = DictionaryController(repo);
  });
  tearDown(() async {
    await disposeLearningViewApp(app);
    repo.close();
    await temp.delete(recursive: true);
  });

  test('reading notes retain accent and POS distinctions while removing duplicates', () {
    final rows = readingNotes([
      {
        'pos': 'noun',
        'ipa': '/same/',
        'tags': ['US', 'weak'],
        'note': '按语境弱读',
      },
      {
        'pos': 'noun',
        'ipa': '/same/',
        'tags': [' weak ', 'us', 'WEAK'],
        'note': '按语境弱读',
      },
      {
        'pos': 'noun',
        'ipa': '/same/',
        'tags': ['UK', 'weak'],
        'note': '按语境弱读',
      },
      {
        'pos': 'verb',
        'ipa': '/same/',
        'tags': ['US', 'weak'],
        'note': '按语境弱读',
      },
    ]);
    expect(rows, hasLength(3));
    expect(rows.where((row) => row.contains('名词')), hasLength(2));
    expect(rows.where((row) => row.contains('动词')), hasLength(1));
    expect(rows.where((row) => row.contains('英式')), hasLength(1));
    expect(rows.where((row) => row.contains('美式')), hasLength(2));
  });

  test(
    'explicit accent IPA and compound POS remain text-only reading notes',
    () {
      final rows = readingNotes([
        {
          'pos': 'determiner/pronoun',
          'ipa': '/strong/',
          'tags': ['strong'],
          'note': '首音节特别强调时可用。',
        },
        {
          'pos': 'verb',
          'ipa_us': '/past-us/',
          'ipa_uk': '/past-uk/',
          'grammatical_roles': ['past', 'past-participle'],
          'spoken_form': 'read',
          'audio_us': 'own.mp3',
          'note': '过去式与过去分词',
        },
      ]);
      expect(rows, hasLength(3));
      expect(rows.first, contains('限定词／代词'));
      expect(rows.first, contains('强读'));
      expect(rows[1], contains('美音'));
      expect(rows[1], contains('/past-us/'));
      expect(rows[2], contains('英音'));
      expect(rows[2], contains('过去时'));
      expect(rows.join(), isNot(contains('own.mp3')));
    },
  );

  test('rejected source routes and empty IPA stay hidden', () {
    expect(
      readingNotes([
        for (final tag in [
          'rare',
          'uncommon',
          'archaic',
          'obsolete',
          'dated',
          'historical',
          'nonstandard',
          'non-standard',
          'dialectal',
          'proscribed',
        ])
          {
            'ipa': '/rejected/',
            'tags': [tag],
          },
        {'ipa': '', 'note': '没有读音'},
      ]),
      isEmpty,
    );
    expect(readingNotes(null), isEmpty);
  });

  test(
    'unselected variants, English prose and removed POS are not restored',
    () {
      expect(
        readingNotes(
          [
            {
              'pos': 'noun',
              'ipa': '/regional/',
              'tags': ['Canada'],
              'note': 'source-only note',
            },
            {'pos': 'verb', 'ipa': '/removed/', 'note': '旧词性读法'},
            {
              'pos': 'noun',
              'ipa': '/weak/',
              'tags': ['WEAK'],
              'note': 'raw source prose',
            },
            {'pos': '', 'ipa': '/unbound/', 'note': '没有保留词性'},
          ],
          pos: ['noun'],
        ),
        ['名词 · 弱读 · /weak/'],
      );
    },
  );

  testWidgets(
    'dictionary exposes alternative IPA and usage without borrowed playback',
    (tester) async {
      await repo.loadContent([
        WordEntry(
          id: 'w-a',
          lemma: 'a',
          ipaUs: '/eɪ/',
          ipaUk: '/eɪ/',
          audioUs: 'audio/us/a.mp3',
          audioUk: 'audio/uk/a.mp3',
          senses: [
            SenseEntry(
              id: 's-a',
              pos: 'article',
              definitionEn: 'one',
              definitionZh: '一',
              teaching: false,
            ),
          ],
          modules: {
            '2': {
              'readings': [
                {
                  'pos': 'article',
                  'ipa': '/ə/',
                  'tags': ['weak'],
                  'note': '非强调时的常用弱式',
                },
                {
                  'pos': 'article',
                  'ipa': '/ə/',
                  'tags': ['weak'],
                  'note': '非强调时的常用弱式',
                },
                {
                  'pos': 'article',
                  'ipa': '/rejected/',
                  'tags': ['rare'],
                  'note': '不应重新显示',
                },
              ],
            },
          },
        ),
      ]);
      await tester.pumpWidget(
        MaterialApp(
          home: WordScreen(app: app, word: repo.word('w-a')!),
        ),
      );
      await tester.pump();
      expect(find.text('其他读音'), findsOneWidget);
      expect(find.textContaining('/ə/'), findsOneWidget);
      expect(find.textContaining('非强调时的常用弱式'), findsOneWidget);
      expect(find.textContaining('冠词'), findsWidgets);
      expect(find.textContaining('弱读'), findsOneWidget);
      expect(find.textContaining('/rejected/'), findsNothing);
      expect(find.widgetWithText(OutlinedButton, '美 /eɪ/'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '英 /eɪ/'), findsOneWidget);
      expect(find.byType(OutlinedButton), findsNWidgets(2));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
