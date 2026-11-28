// Necessary regressions for removing professional meanings: no erased answers,
// no shifted listening-lock keys, no continued retired questions, and lookup-only
// words accepted without fabricated teaching questions.
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/platform/content_package.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, blindFixtureStartingWith;

void main() {
  test('explicit retirement preserves history and old lock positions while skipping removed targets', () async {
    final temp = await Directory.systemTemp.createTemp('shici-retirement-');
    final repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'retirement-test',
      clock: () => DateTime.utc(2026, 10, 13, 6),
    );
    try {
      final original = List.generate(6, makeWord);
      await repo.loadContent(original, contentVersion: 'before-retirement');
      await installFixtureMedia(repo);
      final session = blindFixtureStartingWith(repo, 's0');
      final first = session.currentQuestion!;
      final historical = repo.submit(session, 'word0');
      expect(historical.outcome, AnswerOutcome.independent);
      final savedAnswer = repo
          .allEvents()
          .firstWhere((e) => e.eventId == historical.eventId)
          .encode();
      SessionQuestion question(String id, QuizKind kind) => session.questions
          .firstWhere((q) => q.senseId == id && q.question.kind == kind);
      final deletedListening = question('s0', QuizKind.listening);
      final keptListening = question('s1', QuizKind.listening);
      final deletedMeaning = question('s0', QuizKind.meaning);
      final keptRecall = question('s2', QuizKind.recall);
      session.questions
        ..clear()
        ..addAll([
          first,
          deletedListening,
          keptListening,
          deletedMeaning,
          keptRecall,
        ]);
      session.index = 1;
      repo.saveSession(session, sync: true);
      repo.markListeningPlayed(session);
      repo.lockListeningAnswer(session, 'word0');
      final removedLockKey = session.listeningResponseKey;
      final removedLock = jsonEncode(
        session.listeningResponses[removedLockKey]!.toJson(),
      );
      final locked = StudySession.fromJson({
        ...session.toJson(),
        'id': 'kept-locked-position',
        'index': 2,
      });
      repo.saveSession(locked, sync: true);
      repo.markListeningPlayed(locked);
      repo.lockListeningAnswer(locked, 'word1');
      final keptKey = locked.listeningResponseKey;
      final keptLock = jsonEncode(locked.listeningResponses[keptKey]!.toJson());
      final originalQuestions = jsonEncode(
        session.questions.map((q) => q.toJson()).toList(),
      );
      final point = repo.createRestorePoint(
        reason: 'before-professional-prune',
      );
      WordEntry lookupOnly(int n) => WordEntry.fromJson({
        ...original[n].toJson(),
        'version': 2,
        'senses': [
          SenseEntry(
            id: 's$n-reference',
            definitionEn: 'A retained ordinary meaning.',
            definitionZh: '保留的日常查阅义',
            teaching: false,
          ).toJson(),
        ],
      });
      final after = [
        original[1],
        WordEntry.fromJson({
          ...original[2].toJson(),
          'version': 2,
          'senses': [
            SenseEntry(
              id: 's2-reference',
              definitionZh: '先列的日常查阅义',
              teaching: false,
            ).toJson(),
            ...original[2].senses.map((s) => s.toJson()),
          ],
        }),
        lookupOnly(3),
        original[4],
        original[5],
      ];
      await expectLater(
        repo.loadContent(after, contentVersion: 'unapproved-deletion'),
        throwsFormatException,
      );
      await repo.loadContent(
        after,
        contentVersion: 'pruned-current',
        retiredSenseIds: {'s0', 's3'},
        retiredWordIds: {'w0'},
      );
      expect(repo.word('w0'), isNull);
      expect(repo.sense('s0'), isNull);
      expect(repo.word('w3')!.senses.single.hasAllDimensions, isFalse);
      expect(repo.todayTasks().map((t) => t.senseId), isNot(contains('s0')));
      expect(repo.todayTasks().map((t) => t.senseId), isNot(contains('s3')));
      expect(
        repo
            .allEvents()
            .firstWhere((e) => e.eventId == historical.eventId)
            .encode(),
        savedAnswer,
      );
      expect(
        LearningEngine.effectiveOutcomes(repo.allEvents())[historical.eventId],
        AnswerOutcome.independent,
      );
      final resumed = repo.resumeSession(session.id);
      expect(resumed.index, 2);
      expect(resumed.currentQuestion!.senseId, 's1');
      expect(
        jsonEncode(resumed.questions.map((q) => q.toJson()).toList()),
        originalQuestions,
      );
      expect(
        jsonEncode(resumed.listeningResponses[removedLockKey]!.toJson()),
        removedLock,
      );
      final kept = repo.resumeSession(locked.id);
      expect(kept.listeningResponseKey, keptKey);
      expect(jsonEncode(kept.listeningResponses[keptKey]!.toJson()), keptLock);
      repo.markListeningContextPlayed(kept);
      repo.submit(kept, 'word1');
      expect(kept.index, 4);
      expect(kept.currentQuestion!.senseId, 's2');
      expect(
        repo.allEvents().where(
          (e) => e.type == 'answer' && e.payload['sense_id'] == 's0',
        ),
        hasLength(1),
      );
      expect(repo.displayWordForSessionSense(kept, 's0'), isNull);
      final backup = await repo.exportBackupFile();
      try {
        final zip = ZipDecoder().decodeBytes(await backup.file.readAsBytes());
        final state = jsonMap(
          jsonDecode(utf8.decode(zip.findFile('state.json')!.content)),
        );
        expect(
          jsonMap(state['content_retirements']).containsKey('pruned-current'),
          isTrue,
        );
      } finally {
        await backup.dispose();
      }
      repo.restorePoint(point.id, confirmed: true);
      expect(
        repo.word('w0'),
        isNotNull,
        reason: 'An old point keeps its actual frozen catalog, not a rewritten pruned version.',
      );
      expect(
        repo
            .allEvents()
            .firstWhere((e) => e.eventId == historical.eventId)
            .encode(),
        savedAnswer,
      );
      expect(
        repo.unfinishedSessions().singleWhere((restored) =>
            restored.listeningResponses[keptKey]?.lockedAnswer == 'word1')
            .listeningResponses[keptKey]!.lockedAnswer,
        'word1',
      );
      final fresh = await AppRepository.init(
        '${temp.path}/fresh',
        '${temp.path}/fresh-media',
        deviceId: 'fresh-retirement-test',
      );
      try {
        await fresh.loadContent(
          after,
          contentVersion: 'fresh-pruned',
          retiredSenseIds: {'s0', 's3'},
          retiredWordIds: {'w0'},
        );
        expect(
          fresh.ensureTodayPlan().map((t) => t.senseId),
          contains('s2'),
          reason: 'A lookup first sense must not block the first actual teaching sense.',
        );
        expect(
          fresh.ensureTodayPlan().map((t) => t.senseId),
          isNot(contains('s3-reference')),
        );
      } finally {
        fresh.close();
      }
    } finally {
      repo.close();
      await temp.delete(recursive: true);
    }
  });

  test('package imports a lookup-only word with explicit retirement declarations and rejects overlapping IDs', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-retirement-package-',
    );
    try {
      List<int> package({bool overlap = false}) {
        final word = WordEntry(
          id: 'ordinary',
          lemma: 'ordinary',
          ipaUs: '/ˈɔrdənɛri/',
          ipaUk: '/ˈɔːdənəri/',
          audioUs: 'audio/us.mp3',
          audioUk: 'audio/uk.mp3',
          sources: [
            {'id': 'authored'},
          ],
          senses: [
            SenseEntry(
              id: 'ordinary-reference',
              teaching: false,
              definitionZh: '日常查阅义',
            ),
          ],
        );
        final files = <String, List<int>>{
          'words.json': utf8.encode(jsonEncode([word.toJson()])),
          'audio/us.mp3': [1],
          'audio/uk.mp3': [2],
        };
        final manifest = {
          'format': 'shici-content',
          'format_version': 1,
          'version': 30,
          'word_count': 1,
          'retired_sense_ids': ['retired-professional'],
          'retired_word_ids': [
            if (overlap) 'ordinary' else 'retired-technical-word',
          ],
          'files': {
            for (final e in files.entries)
              e.key: sha256.convert(e.value).toString(),
          },
        };
        final archive = Archive();
        for (final e in files.entries) {
          archive.addFile(ArchiveFile(e.key, e.value.length, e.value));
        }
        final bytes = utf8.encode(jsonEncode(manifest));
        archive.addFile(ArchiveFile('manifest.json', bytes.length, bytes));
        return ZipEncoder().encode(archive);
      }

      final installed = await ContentPackage.install(
        package(),
        temp.path,
        activate: false,
      );
      expect(installed.words.single.senses.single.hasAllDimensions, isFalse);
      expect(installed.retiredSenseIds, {'retired-professional'});
      expect(installed.retiredWordIds, {'retired-technical-word'});
      final overlap = await ContentPackage.stage(package(overlap: true), temp.path);
      final repo = await AppRepository.init('${temp.path}/db', temp.path);
      try {
        await expectLater(
          repo.loadContentFile(overlap.sourceWordsPath!,
            contentVersion: overlap.version,
            retiredSenseIds: overlap.retiredSenseIds,
            retiredWordIds: overlap.retiredWordIds),
          throwsFormatException,
        );
        expect(await ContentPackage.activeEdition(temp.path), isNull);
      } finally {
        repo.close();
      }
    } finally {
      await temp.delete(recursive: true);
    }
  });
}
