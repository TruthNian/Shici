import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/ui/app.dart';

import 'pronunciation_reading_display_test.dart' show DictionaryController;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late AppRepository repo;
  late DictionaryController app;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-audit55-pos-');
    repo = await AppRepository.init('${temp.path}/db', '${temp.path}/content');
    app = DictionaryController(repo);
  });

  tearDown(() async {
    app.dispose();
    repo.close();
    await temp.delete(recursive: true);
  });

  // These POS values occur in the authored wanna and ago entries. Keep the
  // source classification; only its presentation needs a Chinese label.
  for (final fixture in [
    (
      lemma: 'wanna',
      pos: 'contraction',
      label: '缩约形式',
      definition: '想要（做某事，want to的口语缩约形式）',
    ),
    (lemma: 'ago', pos: 'postposition', label: '后置词', definition: '以前；距今'),
  ]) {
    testWidgets('${fixture.lemma} displays a Chinese POS without changing it', (
      tester,
    ) async {
      final word = WordEntry(
        id: 'w-${fixture.lemma}',
        lemma: fixture.lemma,
        senses: [
          SenseEntry(
            id: 's-${fixture.lemma}',
            pos: fixture.pos,
            definitionZh: fixture.definition,
            definitionEn: '',
            teaching: false,
          ),
        ],
      );
      await repo.loadContent([word]);
      await tester.pumpWidget(
        MaterialApp(
          home: WordScreen(app: app, word: word),
        ),
      );
      await tester.pump();

      expect(
        find.text('${fixture.label} · ${fixture.definition}'),
        findsOneWidget,
      );
      expect(find.text('${fixture.label} · 查阅义项'), findsOneWidget);
      expect(find.textContaining(fixture.pos), findsNothing);
      expect(repo.word(word.id)!.senses.single.pos, fixture.pos);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
