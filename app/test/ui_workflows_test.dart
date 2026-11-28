// These cases exercise the actual widgets for I01/I02, T03/T04, and A06.
// A separate temporary repository ensures no diagnostic answers reach users.
import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/sync/sync_service.dart';
import 'package:shici/ui/app.dart';

import 'learning_view_test_support.dart';
import 'domain_repository_test.dart' show makeWord;

class ReadCountingList<T> extends ListBase<T> {
  final List<T> values;
  int reads = 0;
  ReadCountingList(this.values);
  @override
  int get length => values.length;
  @override
  set length(int value) => values.length = value;
  @override
  T operator [](int index) {
    reads++;
    return values[index];
  }

  @override
  void operator []=(int index, T value) => values[index] = value;
}

class LookupPlaybackProbe extends ChangeNotifier implements AppController {
  final AppController inner;
  final played = <String>[];
  LookupPlaybackProbe(this.inner);
  @override
  AppRepository get repo => inner.repo;
  @override
  VoidCallback beginStudyInteraction() => inner.beginStudyInteraction();
  @override
  void saved({bool refreshView = true, bool syncImmediately = true}) =>
      inner.saved(refreshView: refreshView, syncImmediately: syncImmediately);
  @override
  Future<bool> play(String path) async {
    played.add(path);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory temp;
  late AppRepository repo;
  late AppController app;
  Completer<SyncHttpReply>? downloadGate;
  Completer<void>? audioPauseGate;
  Completer<void>? audioPauseEntered;
  Completer<void>? audioResumeEntered;
  var audioResumed = false;
  final audioSources = <String>[];
  var now = DateTime.utc(2026, 10, 11, 19, 50); // 03:50 in shared zone.
  final fixtureTest = learningViewFixtureTests(() => app);
  setUp(() async {
    audioPauseGate = null;
    audioPauseEntered = null;
    audioResumeEntered = null;
    audioResumed = false;
    audioSources.clear();
    for (final channel in [
      'xyz.luan/audioplayers.global',
      'xyz.luan/audioplayers.global/events',
    ]) {
      messenger.setMockMethodCallHandler(
        MethodChannel(channel),
        (_) async => null,
      );
    }
    messenger.setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers'),
      (call) async {
        final id = (call.arguments as Map)['playerId'];
        if (call.method == 'create') {
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$id'),
            (_) async => null,
          );
        }
        if (call.method == 'pause' && audioPauseGate != null) {
          if (!audioPauseEntered!.isCompleted) audioPauseEntered!.complete();
          await audioPauseGate!.future;
        }
        if (call.method == 'setSourceUrl') {
          audioSources.add((call.arguments as Map)['url'] as String);
          await messenger.handlePlatformMessage(
            'xyz.luan/audioplayers/events/$id',
            const StandardMethodCodec().encodeSuccessEnvelope({
              'event': 'audio.onPrepared',
              'value': true,
            }),
            (_) {},
          );
        }
        if (call.method == 'resume') {
          audioResumed = true;
          if (audioResumeEntered?.isCompleted == false) {
            audioResumeEntered!.complete();
          }
        }
        if (call.method == 'getDuration') return 1000;
        if (call.method == 'getCurrentPosition') return 1;
        return null;
      },
    );
    now = DateTime.utc(2026, 10, 11, 19, 50);
    downloadGate = null;
    temp = await Directory.systemTemp.createTemp('shici-ui-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'ui-only',
      clock: () => now,
    );
    await repo.loadContent(List.generate(6, makeWord));
    // These tests do not decode audio. Supply every referenced file so daily
    // restore points have a complete temporary media set.
    for (final word in repo.words) {
      final paths = {
        word.audioUs,
        word.audioUk,
        for (final sense in word.senses)
          for (final question in sense.questions) question.audio,
      };
      for (final path in paths.where((path) => path.isNotEmpty)) {
        final file = File('${repo.contentDir}/$path');
        await file.parent.create(recursive: true);
        await file.writeAsBytes([1]);
      }
    }
    repo.ensureTodayPlan();
    app = AppController.forTesting(
      repo,
      syncRequest: (method, uri, headers, body) async {
        if (method == 'POST' && uri.path == '/v1/events') {
          return SyncHttpReply(200, {
            'protocol': syncProtocol,
            'event_ids': [
              for (final event in body!['events'] as List) event['event_id'],
            ],
          });
        }
        if (method == 'GET' &&
            uri.path == '/v1/events' &&
            downloadGate != null) {
          return downloadGate!.future;
        }
        throw StateError('Unexpected isolated request: $method ${uri.path}');
      },
    );
  });
  tearDown(() async {
    await temp.delete(recursive: true);
  });

  Future<void> waitForNative(
    WidgetTester tester,
    Completer<void> entered,
    String operation,
  ) async {
    final elapsed = Stopwatch()..start();
    // The widget action and these gates belong to the fake zone, while
    // File.exists/native channel calls need real event turns. Awaiting a
    // gate entirely inside runAsync prevents its fake microtasks running.
    while (!entered.isCompleted && elapsed.elapsedMilliseconds < 5000) {
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
    }
    expect(
      entered.isCompleted,
      isTrue,
      reason: 'Native $operation was not reached',
    );
  }

  for (final pendingReview in [false, true]) {
    fixtureTest(
      'home resumes unfinished review or starts new learning: review=$pendingReview',
      (tester) async {
        repo.mergeRemoteEvents([
          for (var i = 4; i < 6; i++)
            for (final kind in QuizKind.values)
              LearningEvent(
                eventId: 'old-known-$i-${kind.name}',
                deviceId: 'known-peer',
                deviceSeq: i * 3 + kind.index,
                generationId: repo.generationId,
                type: 'answer',
                utc: now.subtract(const Duration(days: 1)),
                learningDay: LearningEngine.dayAfter(repo.learningDay, -1),
                payload: {
                  'word_id': 'w$i',
                  'sense_id': 's$i',
                  'kind': kind.name,
                  'question_id': 'q-$i-${kind.name}-0',
                  'content_version': repo.contentVersion,
                  'outcome': 'independent',
                  'raw_answer': repo
                      .sense('s$i')!
                      .questions
                      .firstWhere((q) => q.kind == kind)
                      .answer,
                  'feedback_revealed': false,
                  'scoring_version': 6,
                  'hinted': false,
                  'target_disclosed': false,
                },
              ).toJson(),
        ], 1);
        repo.ensureTodayPlan();
        final review = pendingReview
            ? repo.createSession(mode: 'review')!
            : null;
        if (review != null) expect(review.reviewOnly, isTrue);
        repo.db.execute(
          "INSERT INTO meta(key,value) VALUES('last_group_kind','new') ON CONFLICT(key) DO UPDATE SET value='new'",
        );
        await tester.runAsync(app.ensureLearningView);
        await tester.pumpWidget(ShiciApp(app: app));
        await settleLearningView(tester, app);
        final entryLabel = pendingReview ? '继续未完小组' : '开始一组学习';
        await tester.ensureVisible(find.text(entryLabel));
        await tester.pump();
        await tester.tap(find.text(entryLabel));
        await settleLearningView(tester, app);
        final active = repo.loadSession()!;
        if (review != null) {
          expect(active.id, review.id);
          expect(active.reviewOnly, isTrue);
          expect(active.senseIds.toSet(), {'s4', 's5'});
          expect(repo.sessionById(review.id)!.attempts, isEmpty);
          expect(
            repo.unfinishedSessions().map((s) => s.id),
            contains(review.id),
          );
        } else {
          expect(active.reviewSenseIds, isEmpty);
          expect(active.senseIds.toSet().intersection({'s4', 's5'}), isEmpty);
          expect(active.lessonSenseIds, isNotEmpty);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  for (final resumePractice in [false, true]) {
    fixtureTest('named practice has a separate resume entry: $resumePractice', (
      tester,
    ) async {
      final practice = repo.createSession(senseId: 's0')!;
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(ShiciApp(app: app));
      await settleLearningView(tester, app);
      final entry = find.text(resumePractice ? '继续练习' : '开始一组学习');
      await tester.ensureVisible(entry);
      await tester.pump();
      await tester.tap(entry);
      await settleLearningView(tester, app);
      final active = repo.loadSession()!;
      if (resumePractice) {
        expect(active.id, practice.id);
        expect(active.targetDisclosed, isTrue);
      } else {
        expect(active.id, isNot(practice.id));
        expect(active.senseIds, isNot(contains('s0')));
        expect(active.targetDisclosed, isFalse);
        expect(repo.sessionById(practice.id)!.attempts, isEmpty);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  fixtureTest('cold learning rebuild keeps input without reading a cold view', (
    tester,
  ) async {
    await tester.runAsync(app.ensureLearningView);
    var pageBuilds = 0;
    late StateSetter rebuild;
    final input = TextEditingController();
    addTearDown(input.dispose);
    await tester.runAsync(app.ensureLearningView);
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return ListenableBuilder(
              listenable: app,
              builder: (_, _) => PreparedLearningView(
                app: app,
                builder: (_) {
                  expect(repo.learningViewIsCurrent, isTrue);
                  pageBuilds++;
                  return Scaffold(body: TextField(controller: input));
                },
              ),
            );
          },
        ),
      ),
    );
    await settleLearningView(tester, app);
    await tester.enterText(find.byType(TextField), 'unfinished answer');
    final previousField = tester.element(find.byType(TextField));
    final previousBuilds = pageBuilds;
    repo.mergeRemoteEvents([
      LearningEvent(
        eventId: 'cold-view-peer-exposure',
        deviceId: 'cold-peer',
        deviceSeq: 1,
        generationId: repo.generationId,
        type: 'lookup_revealed',
        utc: now.subtract(const Duration(seconds: 1)),
        learningDay: repo.learningDay,
        payload: {'word_id': 'w0'},
      ).toJson(),
    ], 1);
    expect(repo.learningViewIsCurrent, isFalse);
    rebuild(() {});
    await tester.pump();
    expect(pageBuilds, previousBuilds);
    expect(input.text, 'unfinished answer');
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(tester.element(find.byType(TextField)), same(previousField));
    await settleLearningView(tester, app);
    expect(repo.learningViewIsCurrent, isTrue);
    expect(input.text, 'unfinished answer');
    expect(tester.element(find.byType(TextField)), same(previousField));
    expect(tester.takeException(), isNull);
  });

  fixtureTest(
    'V11: meanings show Chinese scope and English directly without per-sense actions',
    (tester) async {
      final json = repo.word('w0')!.toJson();
      (json['senses'] as List).add({
        'id': 'w0-regional-reference',
        'pos': 'noun',
        'definition_en': 'A point of uncertainty.',
        'definition_zh': '（印度用法）疑问；需要解答的问题',
        'tags': ['countable', 'India'],
        'examples': [],
        'collocations': [],
        'questions': [],
        'version': 1,
      });
      await repo.loadContent([
        WordEntry.fromJson(json),
        ...repo.words.where((word) => word.id != 'w0'),
      ], contentVersion: 'ui-usage-scope');
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: WordScreen(app: app, word: repo.word('w0')!),
        ),
      );
      await settleLearningView(tester, app);
      await tester.scrollUntilVisible(find.text('名词 · 可数 · 印度用法 · 查阅义项'), 250);
      expect(find.text('名词 · 可数 · 印度用法 · 查阅义项'), findsOneWidget);
      expect(find.text('A point of uncertainty.'), findsOneWidget);
      expect(find.text('更多含义'), findsNothing);
      expect(find.text('英文解释'), findsNothing);
      expect(find.text('学习这个义项'), findsNothing);
      expect(find.text('单词练习'), findsNothing);
      expect(find.text('可数、印度用法'), findsNothing);
      expect(repo.allEvents().where((e) => e.type == 'answer'), isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  fixtureTest(
    'dictionary renders before history preparation and defers collapsed module bodies',
    (tester) async {
      final phrases = ReadCountingList<Map<String, dynamic>>([
        {'phrase': 'word0 in a useful phrase', 'definition_zh': '惰性模块释义哨兵'},
      ]);
      await repo.loadContent([
        for (final word in repo.words)
          if (word.id == 'w0')
            WordEntry.fromJson({
              ...word.toJson(),
              'modules': {
                '6': {'phrases': phrases},
              },
            })
          else
            word,
      ], contentVersion: 'lazy-word-details');
      final word = repo.word('w0')!;
      phrases.reads = 0;
      expect(repo.learningViewIsCurrent, isFalse);
      await tester.pumpWidget(
        MaterialApp(
          home: WordScreen(app: app, word: word),
        ),
      );
      // First paint must display local content even while the real history
      // worker has not been given an asynchronous completion turn.
      expect(find.text('word0'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await settleLearningView(tester, app);
      await tester.scrollUntilVisible(find.text('搭配与短语'), 250);
      expect(phrases.reads, 0);
      await tester.tap(find.text('搭配与短语'));
      await tester.pumpAndSettle();
      expect(phrases.reads, greaterThan(0));
      expect(find.text('惰性模块释义哨兵'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  fixtureTest(
    'V02: phrase lookup shows its Chinese meaning and bilingual example',
    (tester) async {
      final words = repo.words.map((word) {
        if (word.id != 'w0') return word;
        final json = word.toJson();
        json['modules'] = {
          '6': {
            'phrases': [
              {
                'phrase': 'take advantage of',
                'definition_zh': '利用机会或资源；也可指利用、剥削别人的弱点',
                'example_en': 'Take advantage of the free workshop.',
                'example_zh': '利用免费的工作坊。',
              },
            ],
          },
        };
        return WordEntry.fromJson(json);
      }).toList();
      await repo.loadContent(words, contentVersion: 'ui-phrases');
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: WordScreen(app: app, word: repo.word('w0')!),
        ),
      );
      await settleLearningView(tester, app);
      await tester.scrollUntilVisible(find.text('搭配与短语'), 300);
      await settleLearningView(tester, app);
      await tester.runAsync(() => tester.tap(find.text('搭配与短语')));
      await settleLearningView(tester, app);
      expect(find.text('利用机会或资源；也可指利用、剥削别人的弱点'), findsOneWidget);
      expect(find.text('利用免费的工作坊。'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  fixtureTest(
    'quick lookup uses the displayed sense IPA and audio in both accents',
    (tester) async {
      final probe = LookupPlaybackProbe(app);
      final json = repo.word('w0')!.toJson();
      json['lemma'] = 'upgrade';
      json['ipa_us'] = '/əpˈɡɹeɪd/';
      json['ipa_uk'] = '/əpˈɡɹeɪd/';
      json['senses'][0]['pos'] = 'noun';
      json['senses'][0]['definition_zh'] = '升级后的改进版本';
      json['senses'][0]['pronunciation'] = {
        'ipa_us': '/ˈʌp.ɡɹeɪd/',
        'ipa_uk': '/ˈʌp.ɡɹeɪd/',
        'audio_us': 'audio/us/upgrade-noun.mp3',
        'audio_uk': 'audio/uk/upgrade-noun.mp3',
      };
      await repo.loadContent([
        WordEntry.fromJson(json),
        ...repo.words.where((word) => word.id != 'w0'),
      ], contentVersion: 'lookup-sense-pronunciation');
      for (final accent in ['us', 'uk']) {
        final path = 'audio/$accent/upgrade-noun.mp3';
        final file = File('${repo.contentDir}/$path');
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync([1]);
        repo.setSetting('accent', accent);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showQuickLookup(context, probe, 'upgrade'),
                  child: const Text('查词'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('查词'));
        await tester.pumpAndSettle();
        expect(find.text('名词 · 升级后的改进版本'), findsOneWidget);
        expect(find.text('/ˈʌp.ɡɹeɪd/'), findsOneWidget);
        expect(find.text('/əpˈɡɹeɪd/'), findsNothing);
        await tester.tap(find.text('播放词音'));
        await tester.pumpAndSettle();
        expect(probe.played.last.replaceAll('\\', '/'), endsWith(path));
        await tester.tap(find.text('返回学习'));
        await tester.pumpAndSettle();
      }
    },
  );

  fixtureTest(
    'quick lookup labels a distinct plural reading without changing the lemma',
    (tester) async {
      final probe = LookupPlaybackProbe(app);
      final json = repo.word('w0')!.toJson();
      json['lemma'] = 'refreshment';
      json['ipa_us'] = '/ɹɪˈfɹɛʃ.mənt/';
      json['senses'][0]['pos'] = 'noun';
      json['senses'][0]['definition_zh'] = '茶点；点心与饮料';
      json['senses'][0]['pronunciation'] = {
        'ipa_us': '/ɹɪˈfɹɛʃ.mənts/',
        'audio_us': 'audio/us/refreshments.mp3',
        'spoken_form': 'refreshments',
      };
      await repo.loadContent([
        WordEntry.fromJson(json),
        ...repo.words.where((word) => word.id != 'w0'),
      ], contentVersion: 'lookup-plural-reading');
      repo.setSetting('accent', 'us');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showQuickLookup(context, probe, 'refreshment'),
                child: const Text('查词'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('查词'));
      await tester.pumpAndSettle();
      expect(find.text('refreshment'), findsOneWidget);
      expect(find.text('本义读音 refreshments'), findsOneWidget);
      expect(find.text('/ɹɪˈfɹɛʃ.mənts/'), findsOneWidget);
      await tester.tap(find.text('播放词音'));
      await tester.pumpAndSettle();
      expect(probe.played, ['audio/us/refreshments.mp3']);
      await tester.tap(find.text('返回学习'));
      await tester.pumpAndSettle();
    },
  );

  fixtureTest(
    'read past pronunciation uses its own audio and plain missing IPA',
    (tester) async {
      const pastAudio = 'audio/us/read-past-expansion-02-d-4f61892fba5e.mp3';
      final json = repo.word('w0')!.toJson();
      json['lemma'] = 'read';
      json['ipa_us'] = '/riːd/';
      json['ipa_uk'] = '/riːd/';
      json['modules'] = {
        '1': {
          'forms': [],
          'irregular_pronunciation': [
            {
              'form': 'read',
              'grammatical_roles': ['past', 'past-participle'],
              'ipa_us': '/ɹɛd/',
              'ipa_uk': '/ɹɛd/',
              'audio_us': pastAudio,
              'audio_uk': '',
              'form_id': 'w-read-form-past',
            },
          ],
        },
      };
      await repo.loadContent([
        WordEntry.fromJson(json),
        ...repo.words.where((word) => word.id != 'w0'),
      ], contentVersion: 'ui-read-form-pronunciation');
      final file = File('${repo.contentDir}/$pastAudio');
      await tester.runAsync(() async {
        await file.parent.create(recursive: true);
        await file.writeAsBytes([1]);
      });
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: WordScreen(app: app, word: repo.word('w0')!),
        ),
      );
      await settleLearningView(tester, app);
      await tester.scrollUntilVisible(find.text('词形'), 250);
      await tester.tap(find.text('词形'));
      await settleLearningView(tester, app);
      final pastButton = find.widgetWithText(OutlinedButton, '美 /ɹɛd/');
      expect(pastButton, findsOneWidget);
      expect(find.text('英 /ɹɛd/'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '英 /ɹɛd/'), findsNothing);
      await tester.ensureVisible(pastButton);
      await tester.pump();
      audioResumeEntered = Completer<void>();
      await tester.tap(pastButton);
      await waitForNative(tester, audioResumeEntered!, 'read past resume');
      await settleLearningView(tester, app);
      expect(audioSources, [endsWith(pastAudio)]);
      expect(audioSources.single, isNot(endsWith(repo.word('w0')!.audioUs)));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  fixtureTest(
    'lexicalized valuables shows meaning example and its own controls',
    (tester) async {
      const usAudio =
          'audio/us/valuables-expansion-04-members-b-81be12737df6.mp3';
      const ukAudio =
          'audio/uk/valuables-expansion-04-members-b-4a7344367633.mp3';
      final json = repo.word('w0')!.toJson();
      json['lemma'] = 'valuable';
      json['modules'] = {
        '1': {
          'forms': [
            {
              'form': 'valuables',
              'tags': ['plural', 'lexicalized'],
              'definition_zh': '贵重物品',
              'ipa_us': '/ˈvæljuəblz/',
              'ipa_uk': '/ˈvæljuəblz/',
              'examples': [
                {
                  'en': 'Please keep your valuables with you on the train.',
                  'zh': '在火车上请把贵重物品随身携带。',
                },
              ],
              'pronunciation': {
                'ipa_us': '/ˈvæljuəblz/',
                'ipa_uk': '/ˈvæljuəblz/',
                'audio_us': usAudio,
                'audio_uk': ukAudio,
              },
            },
            {
              'form': 'more valuable',
              'roles_zh': ['比较级'],
              'tags': ['comparative'],
              // Even when an ordinary form has media, this list stays compact.
              'pronunciation': {
                'ipa_us': '/mɔːr ˈvæljuəbəl/',
                'ipa_uk': '/mɔː ˈvæljuəbəl/',
                'audio_us': 'audio/us/more-valuable.mp3',
                'audio_uk': 'audio/uk/more-valuable.mp3',
              },
            },
          ],
        },
      };
      await repo.loadContent([
        WordEntry.fromJson(json),
        ...repo.words.where((word) => word.id != 'w0'),
      ], contentVersion: 'ui-lexicalized-form');
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: WordScreen(app: app, word: repo.word('w0')!),
        ),
      );
      await settleLearningView(tester, app);
      await tester.scrollUntilVisible(find.text('词形'), 250);
      await tester.tap(find.text('词形'));
      await settleLearningView(tester, app);
      expect(find.text('贵重物品'), findsOneWidget);
      expect(
        find.text('Please keep your valuables with you on the train.'),
        findsOneWidget,
      );
      expect(find.text('在火车上请把贵重物品随身携带。'), findsOneWidget);
      expect(
        find.widgetWithText(OutlinedButton, '美 /ˈvæljuəblz/'),
        findsOneWidget,
      );
      expect(
        find.widgetWithText(OutlinedButton, '英 /ˈvæljuəblz/'),
        findsOneWidget,
      );
      expect(find.text('比较级：more valuable'), findsOneWidget);
      expect(find.text('美 /mɔːr ˈvæljuəbəl/'), findsNothing);
      expect(find.text('英 /mɔː ˈvæljuəbəl/'), findsNothing);
      expect(audioSources, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  fixtureTest(
    'I02: Latin etymology words do not open misleading English fragment lookups',
    (tester) async {
      Widget lookup(String text) => MaterialApp(
        home: Scaffold(
          body: Center(child: LookupText(text, app: app)),
        ),
      );
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(lookup('adaptāre'));
      await tester.runAsync(() => tester.tap(find.text('adaptāre')));
      await settleLearningView(tester, app);
      expect(find.byType(AlertDialog), findsNothing);
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(lookup("don't"));
      await tester.runAsync(() => tester.tap(find.text("don't")));
      await settleLearningView(tester, app);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text("don't"), findsNWidgets(2));
      expect(repo.allEvents().where((e) => e.type == 'answer'), isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  fixtureTest(
    'I02: search text, results and clear action survive changing tabs',
    (tester) async {
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(ShiciApp(app: app));
      await settleLearningView(tester, app);
      await tester.runAsync(() => tester.tap(find.text('词库')));
      await settleLearningView(tester, app);
      final field = find.byKey(const ValueKey('library-search'));
      await tester.enterText(field, 'word0');
      await settleLearningView(tester, app);
      expect(find.widgetWithText(ListTile, 'word0'), findsOneWidget);
      expect(find.text('word5'), findsNothing);
      await tester.runAsync(() => tester.tap(find.text('学习')));
      await settleLearningView(tester, app);
      await tester.runAsync(() => tester.tap(find.text('词库')));
      await settleLearningView(tester, app);
      expect(tester.widget<TextField>(field).controller!.text, 'word0');
      await tester.runAsync(() => tester.tap(find.byTooltip('清空搜索')));
      await settleLearningView(tester, app);
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      expect(find.text('word1'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  fixtureTest('library search stays above a long scrolling result list', (
    tester,
  ) async {
    await repo.loadContent(
      List.generate(120, makeWord),
      contentVersion: 'ui-long-library',
    );
    await tester.runAsync(app.ensureLearningView);
    await tester.pumpWidget(ShiciApp(app: app));
    await settleLearningView(tester, app);
    await tester.tap(find.text('词库'));
    await settleLearningView(tester, app);
    final field = find.byKey(const ValueKey('library-search'));
    final list = find.byKey(const PageStorageKey('library-list'));
    final searchTop = tester.getTopLeft(field);
    final searchElement = tester.element(field);
    final initiallyExposed = repo
        .allEvents()
        .where((event) => event.type == 'lookup_revealed')
        .map((event) => event.payload['word_id'])
        .toSet();
    expect(initiallyExposed, isNot(contains('w119')));
    expect(initiallyExposed.length, lessThan(10));
    await tester.fling(list, const Offset(0, -2400), 6000);
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.getTopLeft(field), searchTop);
    expect(tester.element(field), same(searchElement));
    expect(field.hitTestable(), findsOneWidget);
    await tester.enterText(field, 'word119');
    await settleLearningView(tester, app);
    expect(find.widgetWithText(ListTile, 'word119'), findsOneWidget);
    expect(tester.getTopLeft(field), searchTop);
    expect(tester.takeException(), isNull);
  });

  fixtureTest(
    'library accepts Chinese keyboard composition without resetting it',
    (tester) async {
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(ShiciApp(app: app));
      await settleLearningView(tester, app);
      await tester.tap(find.text('词库'));
      await settleLearningView(tester, app);
      final field = find.byKey(const ValueKey('library-search'));
      await tester.showKeyboard(field);
      expect(tester.testTextInput.setClientArgs!['enableSuggestions'], isTrue);
      expect(
        (tester.testTextInput.setClientArgs!['inputType'] as Map)['name'],
        'TextInputType.text',
      );
      const composing = TextEditingValue(
        text: 'ci',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      );
      tester.testTextInput.updateEditingValue(composing);
      await tester.pump();
      // Pinyin candidate edits keep the last committed result set instead of
      // doing a full dictionary search on each input-method intermediate.
      expect(find.widgetWithText(ListTile, 'word0'), findsOneWidget);
      final controller = tester.widget<TextField>(field).controller!;
      final searchFocus = tester.widget<TextField>(field).focusNode!;
      final editable = find.descendant(
        of: field,
        matching: find.byType(EditableText),
      );
      final editableState = tester.state<EditableTextState>(editable);
      expect(controller.value, composing);
      final originalWriteCallback = repo.onWriteWindowChanged;
      final writeWindows = <bool>[];
      repo.onWriteWindowChanged = (writing) {
        writeWindows.add(writing);
        originalWriteCallback?.call(writing);
      };
      // An unrelated app notification cannot destroy the active IME client.
      app.setting('accent', 'uk');
      await settleLearningView(tester, app);
      repo.onWriteWindowChanged = originalWriteCallback;
      expect(
        writeWindows,
        isEmpty,
        reason:
            'Changing local pronunciation preference must not rebuild history.',
      );
      expect(tester.state<EditableTextState>(editable), same(editableState));
      expect(searchFocus.hasFocus, isTrue);
      expect(controller.value, composing);
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '词义0',
          selection: TextSelection.collapsed(offset: 3),
        ),
      );
      await settleLearningView(tester, app);
      expect(controller.text, '词义0');
      expect(find.widgetWithText(ListTile, 'word0'), findsOneWidget);
      expect(find.widgetWithText(ListTile, 'word1'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  for (final usageShape in ['string', 'note_zh', 'legacy_notes']) {
    fixtureTest('usage module renders the shipped $usageShape shape', (
      tester,
    ) async {
      const oneNote =
          '替代名词的 one/ones 通常用于可数事物：a red one / the red ones；不可数名词一般不用 one 代替。';
      const discoverNote = '可接名词、that从句或why/how等疑问词从句；侧重先前不知道的事。';
      const approveNote = '同意某人的做法常用 approve of；正式批准某事可直接接宾语。';
      final json = repo.word('w0')!.toJson();
      json['modules'] = {
        '8': switch (usageShape) {
          'string' => {
            'usage_notes': [oneNote],
          },
          'note_zh' => {
            'usage_notes': [
              {'sense_id': 's0', 'note_zh': discoverNote},
            ],
          },
          _ => {
            'notes': [
              {'sense_id': 's0', 'text': approveNote},
            ],
          },
        },
      };
      await repo.loadContent([
        WordEntry.fromJson(json),
        ...repo.words.where((word) => word.id != 'w0'),
      ], contentVersion: 'ui-usage-$usageShape');
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: WordScreen(app: app, word: repo.word('w0')!),
        ),
      );
      await settleLearningView(tester, app);
      await tester.scrollUntilVisible(find.text('用法说明'), 250);
      await tester.tap(find.text('用法说明'));
      await settleLearningView(tester, app);
      switch (usageShape) {
        case 'string':
          expect(find.text(oneNote), findsOneWidget);
        case 'note_zh':
          expect(find.text('词义0：$discoverNote'), findsOneWidget);
        default:
          expect(find.text(approveNote), findsOneWidget);
      }
      expect(find.text('：'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  fixtureTest(
    'A06: foreground day change prepares current day without reopening',
    (tester) async {
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(ShiciApp(app: app));
      await settleLearningView(tester, app);
      app.refreshLearningDay();
      final oldDay = repo.learningDay;
      now = now.add(const Duration(minutes: 15));
      app.refreshLearningDay();
      await settleLearningView(tester, app);
      expect(repo.learningDay, isNot(oldDay));
      expect(repo.todayTasks(), hasLength(6));
      expect(find.text('0/6'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  fixtureTest(
    'A06: invalid time zone stays in editable dialog and shows error',
    (tester) async {
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(ShiciApp(app: app));
      await settleLearningView(tester, app);
      await tester.runAsync(() => tester.tap(find.text('设置')));
      await settleLearningView(tester, app);
      await tester.ensureVisible(find.text('修改学习日'));
      await settleLearningView(tester, app);
      await tester.runAsync(() => tester.tap(find.text('修改学习日')));
      await settleLearningView(tester, app);
      await tester.enterText(find.byType(TextField), 'Mars/Invalid');
      await tester.runAsync(() => tester.tap(find.text('下个学习日生效')));
      await settleLearningView(tester, app);
      expect(find.text('下个学习日生效'), findsOneWidget);
      expect(find.textContaining('学习时区无效'), findsOneWidget);
      expect(repo.sharedSettings['learning_timezone'], 'Asia/Singapore');
      expect(tester.takeException(), isNull);
    },
  );

  fixtureTest(
    'warm listening playback keeps the input usable until native start',
    (tester) async {
      final session = repo.createSession(directTest: true)!;
      final item = session.questions.firstWhere(
        (question) => question.question.kind == QuizKind.listening,
      );
      session.questions
        ..remove(item)
        ..insert(0, item);
      repo.saveSession(session, sync: true);
      expect(session.currentQuestion!.question.kind, QuizKind.listening);
      final source = repo.listeningWordForSessionSense(session, item.senseId)!;
      final sense = source.senses.firstWhere((s) => s.id == item.senseId);
      final uk = repo.localSettings['accent'] == 'uk';
      final ownAudio = uk ? sense.audioUk : sense.audioUs;
      final wordAudio = ownAudio?.trim().isNotEmpty == true
          ? ownAudio!
          : uk
          ? source.audioUk
          : source.audioUs;
      expect(wordAudio, isNotEmpty);
      expect(File('${repo.contentDir}/$wordAudio').existsSync(), isTrue);
      expect(
        File('${repo.contentDir}/${item.question.audio}').existsSync(),
        isTrue,
      );
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: app, session: session),
        ),
      );
      await settleLearningView(tester, app);
      expect(repo.learningViewIsCurrent, isTrue);
      expect(app.learningViewPreparing, isFalse);
      await tester.ensureVisible(find.text('播放单词'));
      await tester.pump();
      audioPauseGate = Completer<void>();
      audioPauseEntered = Completer<void>();
      audioResumeEntered = Completer<void>();
      try {
        await tester.tap(find.text('播放单词'));
        await waitForNative(tester, audioPauseEntered!, 'pause for $wordAudio');
        await tester.pump();
        final input = find.widgetWithText(TextField, '你的答案');
        expect(input, findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        expect(audioResumed, isFalse);
        expect(session.listeningResponse?.playbackStarted ?? false, isFalse);
        await tester.ensureVisible(input);
        await tester.enterText(input, 'partial');
        expect(tester.widget<TextField>(input).controller!.text, 'partial');
        expect(session.draft, 'partial');
        expect(session.listeningResponse?.playbackStarted ?? false, isFalse);
        audioPauseGate!.complete();
        await waitForNative(
          tester,
          audioResumeEntered!,
          'resume for $wordAudio',
        );
        await settleLearningView(tester, app);
        expect(audioResumed, isTrue);
        expect(session.listeningResponse!.playbackStarted, isTrue);
        expect(tester.widget<TextField>(input).controller!.text, 'partial');
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        if (!audioPauseGate!.isCompleted) audioPauseGate!.complete();
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  fixtureTest(
    'T03: submit, feedback and keyboard draft continuation use durable state',
    (tester) async {
      final session = repo.createSession(directTest: true)!;
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: app, session: session),
        ),
      );
      await settleLearningView(tester, app);
      var unrelatedRefreshes = 0;
      app.addListener(() => unrelatedRefreshes++);
      final q = session.currentQuestion!.question;
      expect(q.kind, QuizKind.recall);
      await tester.enterText(find.byType(TextField), q.answer);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settleLearningView(tester, app);
      expect(session.stage, SessionStage.feedback);
      expect(unrelatedRefreshes, 0);
      expect(find.text('回答正确'), findsOneWidget);
      expect(find.text('作答已保存到本机。'), findsOneWidget);
      expect(repo.loadSession()!.lastAttempt!.rawAnswer, q.answer);
      expect(repo.stats().todayAnswers, 1);
      expect(tester.takeException(), isNull);
    },
  );

  // Reproduce the reported false "hinted" result through the real prompt tap.
  // Unknown/context lookups must not disclose this target; its own lookup must.
  for (final lookupCase in ['unknown', 'context', 'target']) {
    fixtureTest(
      'I01: $lookupCase prompt lookup records only the displayed word',
      (tester) async {
        const lemmas = ['alpha', 'beta', 'gamma', 'delta', 'epsilon', 'zeta'];
        await tester.runAsync(() async {
          await repo.loadContent([
            for (var i = 0; i < lemmas.length; i++)
              WordEntry.fromJson({
                ...makeWord(i).toJson(),
                'lemma': lemmas[i],
                'senses': [
                  {
                    ...makeWord(i).senses.single.toJson(),
                    'questions': [
                      for (final q in makeWord(i).senses.single.questions)
                        {
                          ...q.toJson(),
                          'answer': q.kind == QuizKind.meaning
                              ? '词义$i'
                              : lemmas[i],
                          'prompt': switch (lookupCase) {
                            'target' => lemmas[i],
                            'context' => lemmas[i == 0 ? 1 : 0],
                            _ => 'unlistedtoken',
                          },
                        },
                    ],
                  },
                ],
              }),
          ], contentVersion: 'prompt-lookup-regression');
        });
        final session = repo.createSession(directTest: true)!;
        expect(session.targetDisclosed, isFalse);
        final current = session.currentQuestion!;
        final contextWord = repo.words.firstWhere(
          (w) => w.id != current.wordId,
        );
        final token = switch (lookupCase) {
          'target' => repo.word(current.wordId)!.lemma,
          'context' => contextWord.lemma,
          _ => 'unlistedtoken',
        };
        await tester.runAsync(app.ensureLearningView);
        await tester.pumpWidget(
          MaterialApp(
            home: StudyScreen(app: app, session: session),
          ),
        );
        await settleLearningView(tester, app);
        await tester.runAsync(() => tester.tap(find.text(token)));
        await settleLearningView(tester, app);
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(session.hinted, lookupCase == 'target');
        final lookups = repo.allEvents().where(
          (e) => e.type == 'lookup_revealed',
        );
        expect(
          lookups.map((e) => e.payload['word_id']),
          lookupCase == 'unknown'
              ? isEmpty
              : [lookupCase == 'target' ? current.wordId : contextWord.id],
        );
        expect(
          repo
              .allEvents()
              .where((e) => e.type == 'hint_revealed')
              .map((e) => e.payload['word_id']),
          lookupCase == 'target' ? [current.wordId] : isEmpty,
        );
        await tester.runAsync(() => tester.tap(find.text('返回学习')));
        await settleLearningView(tester, app);
        await tester.enterText(find.byType(TextField), current.question.answer);
        await tester.runAsync(() => tester.tap(find.text('提交答案')));
        await settleLearningView(tester, app);
        expect(
          session.lastAttempt!.outcome,
          lookupCase == 'target'
              ? AnswerOutcome.hinted
              : AnswerOutcome.independent,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  fixtureTest(
    'U01: resuming an open study page adopts merged saved position and answer',
    (tester) async {
      final original = repo.createSession(directTest: true)!;
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: app, session: original),
        ),
      );
      await settleLearningView(tester, app);
      final current = original.currentQuestion!;
      final q = current.question;
      await tester.enterText(find.byType(TextField), 'wor');
      await tester.pump(const Duration(milliseconds: 400));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      final remoteSession = StudySession.fromJson(original.toJson());
      final attempt = AttemptResult(
        eventId: 'remote-answer',
        senseId: current.senseId,
        questionId: q.id,
        rawAnswer: q.answer,
        outcome: AnswerOutcome.independent,
      );
      remoteSession.stage = SessionStage.feedback;
      remoteSession.lastAttempt = attempt;
      remoteSession.attempts.add(attempt);
      remoteSession.draft = q.answer;
      LearningEvent remote(
        String id,
        int seq,
        String type,
        Map<String, dynamic> payload,
      ) => LearningEvent(
        eventId: id,
        deviceId: 'remote-ui',
        deviceSeq: seq,
        generationId: repo.generationId,
        type: type,
        learningDay: repo.learningDay,
        utc: now.add(const Duration(minutes: 1)),
        payload: payload,
      );
      repo.mergeRemoteEvents([
        remote('remote-answer', 1, 'answer', {
          'session_id': original.id,
          'word_id': current.wordId,
          'sense_id': current.senseId,
          'question_id': q.id,
          'question_version': q.version,
          'content_version': original.contentVersion,
          'kind': q.kind.name,
          'raw_answer': q.answer,
          'outcome': 'independent',
        }).toJson(),
        remote('remote-session', 2, 'session_saved', {
          'session': remoteSession.toJson(),
        }).toJson(),
      ], 2);
      expect(original.stage, SessionStage.quiz);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settleLearningView(tester, app);
      expect(find.text('作答已保存到本机。'), findsOneWidget);
      expect(find.text('你的答案：${q.answer}'), findsOneWidget);
      expect(repo.stats().todayAnswers, 1);
      expect(tester.takeException(), isNull);
    },
  );

  fixtureTest('U01: late foreground sync cannot replace newly typed input', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    await app.sync.installCredentials(
      DeviceCredentials(
        deviceId: repo.deviceId,
        token: 'x' * 64,
        endpoint: 'https://isolated.test',
        workspaceId: 'resume-race',
      ),
    );
    final session = repo.createSession(directTest: true)!;
    await tester.runAsync(app.ensureLearningView);
    await tester.pumpWidget(
      MaterialApp(
        home: StudyScreen(app: app, session: session),
      ),
    );
    await settleLearningView(tester, app);
    await tester.enterText(find.byType(TextField), 'saved-partial');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    downloadGate = Completer<SyncHttpReply>();
    final sync = app.sync.syncNow(force: true);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'new-input-after-resume');
    // Complete before the 350ms local draft debounce. The old async resume
    // replaced this new text with the previous saved snapshot at this point.
    downloadGate!.completeError(TimeoutException('isolated delayed reply'));
    await tester.pump();
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'new-input-after-resume',
    );
    await tester.pump(const Duration(milliseconds: 400));
    await sync;
    expect(repo.sessionById(session.id)!.draft, 'new-input-after-resume');
    expect(tester.takeException(), isNull);
  });

  for (final trigger in ['draft-debounce', 'system-back']) {
    fixtureTest('U01: remote advance preserves typed input through $trigger', (
      tester,
    ) async {
      final original = repo.createSession(directTest: true)!;
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: app, session: original),
        ),
      );
      await settleLearningView(tester, app);
      await tester.enterText(find.byType(TextField), 'my-unsubmitted-draft');
      final current = original.currentQuestion!;
      final q = current.question;
      final remoteSession = StudySession.fromJson(original.toJson());
      final attempt = AttemptResult(
        eventId: 'active-remote-answer',
        senseId: current.senseId,
        questionId: q.id,
        rawAnswer: q.answer,
        outcome: AnswerOutcome.independent,
      );
      remoteSession.stage = SessionStage.feedback;
      remoteSession.lastAttempt = attempt;
      remoteSession.attempts.add(attempt);
      remoteSession.draft = q.answer;
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'active-remote-answer',
          deviceId: 'active-remote',
          deviceSeq: 1,
          generationId: repo.generationId,
          type: 'answer',
          learningDay: repo.learningDay,
          utc: now.add(const Duration(minutes: 1)),
          payload: {
            'session_id': original.id,
            'word_id': current.wordId,
            'sense_id': current.senseId,
            'question_id': q.id,
            'question_version': q.version,
            'content_version': original.contentVersion,
            'kind': q.kind.name,
            'raw_answer': q.answer,
            'outcome': 'independent',
          },
        ).toJson(),
        LearningEvent(
          eventId: 'active-remote-session',
          deviceId: 'active-remote',
          deviceSeq: 2,
          generationId: repo.generationId,
          type: 'session_saved',
          learningDay: repo.learningDay,
          utc: now.add(const Duration(minutes: 1)),
          payload: {'session': remoteSession.toJson()},
        ).toJson(),
      ], 2);
      final countBeforeDraftSave = repo.allEvents().length;
      if (trigger == 'system-back') {
        await tester.binding.handlePopRoute();
        await tester.pump();
      } else {
        await tester.pump(const Duration(milliseconds: 400));
      }
      await settleLearningView(tester, app);
      expect(repo.sessionById(original.id)!.stage, SessionStage.feedback);
      expect(repo.allEvents().length, countBeforeDraftSave);
      expect(find.text('作答已保存到本机。'), findsOneWidget);
      await tester.runAsync(() => tester.tap(find.text('查看保留的输入')));
      await settleLearningView(tester, app);
      expect(find.text('my-unsubmitted-draft'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  fixtureTest(
    'E02: visible feedback changes after scoring revision and keeps raw answer',
    (tester) async {
      final session = repo.createSession(directTest: true)!;
      final current = session.currentQuestion!;
      final q = current.question;
      repo.submit(session, q.answer);
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(
        MaterialApp(
          home: StudyScreen(app: app, session: session),
        ),
      );
      await settleLearningView(tester, app);
      final words = repo.words.map((word) {
        final json = word.toJson();
        for (final sense in json['senses'] as List) {
          for (final question in sense['questions'] as List) {
            if (question['id'] == q.id) {
              question['version'] = q.version + 1;
              question['answer'] = '${q.answer}-corrected';
            }
          }
        }
        return WordEntry.fromJson(json);
      }).toList();
      await repo.loadContent(words, contentVersion: 'ui-corrected');
      await tester.runAsync(() async {
        app.saved();
        await app.ensureLearningView();
      });
      await settleLearningView(tester, app);
      expect(find.textContaining('原回答已保留'), findsOneWidget);
      expect(find.text('你的答案：${q.answer}'), findsOneWidget);
      expect(repo.allEvents().where((e) => e.type == 'answer'), hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );

  fixtureTest(
    'U01: merged unfinished groups offer a choice and reopen selected draft',
    (tester) async {
      final original = repo.createSession(directTest: true)!;
      original.draft = 'original draft';
      repo.saveSession(original);
      final json = original.toJson();
      json['id'] = 'another-offline-group';
      json['draft'] = 'other draft';
      repo.mergeRemoteEvents([
        LearningEvent(
          eventId: 'offline-group-saved',
          deviceId: 'other-device',
          deviceSeq: 1,
          generationId: repo.generationId,
          type: 'session_saved',
          learningDay: repo.learningDay,
          utc: now.add(const Duration(minutes: 1)),
          payload: {'session': json},
        ).toJson(),
      ], 1);
      await tester.runAsync(app.ensureLearningView);
      await tester.pumpWidget(ShiciApp(app: app));
      await settleLearningView(tester, app);
      await tester.runAsync(() => tester.tap(find.text('继续未完小组（2）')));
      await settleLearningView(tester, app);
      expect(find.text('继续哪个小组'), findsOneWidget);
      await tester.runAsync(
        () => tester.tap(find.byKey(ValueKey('unfinished-${original.id}'))),
      );
      await settleLearningView(tester, app);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'original draft',
      );
      expect(repo.allEvents().where((e) => e.type == 'answer'), isEmpty);
      expect(repo.loadSession()!.id, original.id);
      expect(tester.takeException(), isNull);
    },
  );
}
