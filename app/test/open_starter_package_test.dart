import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/platform/content_package.dart';

void main() {
  const bundle = String.fromEnvironment('SHICI_STARTER_PACKAGE');
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'xyz.luan/audioplayers.global',
      'xyz.luan/audioplayers.global/events',
      'xyz.luan/audioplayers',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (call) async {
        if (call.method == 'create') {
          final id = (call.arguments as Map)['playerId'];
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$id'),
            (_) async => null,
          );
        }
        return null;
      });
    }
  });

  test(
    'the starter upgrades the bundled demo and can be studied offline',
    skip: bundle.isEmpty
        ? 'Run the starter builder and supply its ZIP.'
        : false,
    () async {
      final workspace = await Directory.systemTemp.createTemp('shici-starter-');
      addTearDown(() => workspace.delete(recursive: true));
      final contentDir = '${workspace.path}/content';
      final demo = await ContentPackage.installFile(
        'assets/content-package.zip',
        contentDir,
      );
      final repo = await AppRepository.init(
        '${workspace.path}/data',
        contentDir,
      );
      final app = AppController.forTesting(repo);
      addTearDown(app.dispose);
      expect(repo.words.length, 6);
      final demoSession = repo.createBlindTestSession(size: 4)!;
      final meaning = demoSession.questions.firstWhere(
        (item) => item.question.kind == QuizKind.meaning,
      );
      demoSession.questions
        ..remove(meaning)
        ..insert(0, meaning);
      repo.saveSession(demoSession, sync: true);
      final originalAnswer = repo.submit(demoSession, meaning.question.answer);
      expect(
        repo
            .allEvents()
            .singleWhere((e) => e.eventId == originalAnswer.eventId)
            .payload['correctness'],
        AnswerCorrectness.correct.name,
      );
      final originalEvents = {
        for (final event in repo.allEvents())
          if (event.type == 'answer') event.eventId: event.encode(),
      };
      expect(originalEvents, isNotEmpty);

      final archive = ZipDecoder().decodeBytes(
        await File(bundle).readAsBytes(),
      );
      final manifest = jsonMap(
        jsonDecode(utf8.decode(archive.findFile('manifest.json')!.content)),
      );
      expect(
        manifest['snapshot_sha256'],
        ContentPackage.semanticSnapshotSha256(manifest),
      );
      await app.importContentFile(bundle);
      expect(repo.contentVersion, isNot(demo.version));
      expect(repo.words.length, 72);
      expect(
        repo.words.map((word) => word.id),
        containsAll(demo.words.map((word) => word.id)),
      );
      final after = {for (final e in repo.allEvents()) e.eventId: e.encode()};
      for (final event in originalEvents.entries) {
        expect(after[event.key], event.value);
      }
      final senses = repo.words.expand((word) => word.senses).toList();
      expect(senses.length, 86);
      expect(senses.every((sense) => sense.hasAllDimensions), isTrue);
      expect(
        senses.expand((sense) => sense.questions).length,
        manifest['question_count'],
      );
      for (final word in repo.words) {
        expect(
          File(ContentPackage.resolveMediaPath(contentDir, word.audioUs))
              .existsSync(),
          isTrue,
        );
        expect(word.audioUk, isEmpty);
        for (final sense in word.senses) {
          for (final question in sense.questions.where(
            (q) => q.kind == QuizKind.listening,
          )) {
            expect(question.answer, word.lemma);
            expect(
              question.meaningChoices
                  .where((value) => value == sense.definitionZh)
                  .length,
              1,
            );
            expect(question.meaningAnswer, sense.definitionZh);
            expect(
              File(ContentPackage.resolveMediaPath(contentDir, question.audio))
                  .existsSync(),
              isTrue,
            );
          }
        }
      }

      final session = repo.createSession(
        mode: 'new',
        senseId: 'starter-take-transport',
        directTest: true,
      )!;
      final target = session.questions.indexWhere(
        (q) => q.question.kind == QuizKind.listening,
      );
      expect(target, greaterThanOrEqualTo(0));
      session.index = target;
      session.stage = SessionStage.quiz;
      repo.saveSession(session, sync: true);
      final question = session.currentQuestion!.question;
      repo.markListeningPlayed(session);
      repo.lockListeningAnswer(session, 'take');
      repo.markListeningContextPlayed(session);
      final result = repo.submit(
        session,
        'take',
        meaningAnswer: question.meaningAnswer,
      );
      expect(
        repo
            .allEvents()
            .singleWhere((e) => e.eventId == result.eventId)
            .payload['correctness'],
        AnswerCorrectness.correct.name,
      );
    },
  );
}
