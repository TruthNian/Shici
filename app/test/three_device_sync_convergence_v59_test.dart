import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';
import 'package:shici/sync/sync_service.dart';

import 'domain_repository_test.dart'
    show
        makeWord,
        installFixtureMedia,
        prepareListeningFixture,
        completeBlindFixture;

// Exercises SQLite projections, transport ACKs and append-only pages with real
// services. Shared mock storage is not a model of platform credential isolation;
// each live service holds its own installed identity and distinct bearer token.

Object? sorted(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((key) => key.toString()).toList()..sort();
    return {for (final key in keys) key: sorted(value[key])};
  }
  if (value is List) return value.map(sorted).toList();
  return value;
}

String canonical(Object? value) => jsonEncode(sorted(value));

class StreamServer {
  final records = <Map<String, dynamic>>[];
  final byId = <String, Map<String, dynamic>>{};
  final calls = <String>[];
  final parts = <String, Map<String, dynamic>>{};
  final Map<String, dynamic> workspace;
  Completer<void>? received, ack;
  StreamServer(Map<String, dynamic> config)
    : workspace = {
        'workspace_id': 'three-device',
        'generation_id': 'initial',
        'revision': 1,
        'config': config,
      };
  void holdAck() {
    received = Completer<void>();
    ack = Completer<void>();
  }

  SyncHttpReply reply(Map<String, dynamic> data) => SyncHttpReply(200, {
    'protocol': syncProtocol,
    ...data,
    'capabilities': {
      'recovery_payload_bytes': 524288,
      'history_single_payload_bytes': 589824,
    },
  });
  Future<SyncHttpReply> request(
    String device,
    String method,
    Uri uri,
    Map<String, String> headers,
    Map<String, dynamic>? body,
  ) async {
    calls.add('$device $method ${uri.path}');
    expect(headers['authorization'], 'Bearer ${device.split('-').last * 64}');
    expect(uri.path, '/v1/events');
    if (method == 'POST') {
      final ids = <String>[];
      for (final entry in (body!['parts'] as List? ?? const [])) {
        parts[entry[0] as String] = Map<String, dynamic>.from(
          jsonDecode(entry[1] as String) as Map,
        );
      }
      for (final raw in body['events'] as List) {
        final event = Map<String, dynamic>.from(
          jsonDecode(jsonEncode(raw)) as Map,
        );
        final frame = event['payload'];
        if (frame is List) {
          Map<String, dynamic> part(Object? id) => parts[id as String]!;
          final payload = Map<String, dynamic>.from(frame[0] as Map);
          final session = Map<String, dynamic>.from(payload['session'] as Map)
            ..addAll(part(frame[1]));
          final attempts = frame[2] as List?;
          if (attempts != null) {
            session['attempts'] = [
              for (final id in attempts) ...(part(id)['attempts'] as List),
            ];
          }
          final last = frame[3];
          if (last == true) {
            session['last_attempt'] = (session['attempts'] as List).last;
          } else if (last is String) {
            session['last_attempt'] = part(last);
          }
          if (frame[4] != null) session.addAll(part(frame[4]));
          event['payload'] = {...payload, 'session': session};
        }
        expect(event['device_id'], device);
        final id = event['event_id'] as String;
        if (byId.containsKey(id)) {
          expect(canonical(event), canonical(byId[id]));
        } else {
          byId[id] = event;
          records.add({...event, 'seq': records.length + 1});
        }
        ids.add(id);
      }
      final gate = ack;
      if (gate != null) {
        ack = null;
        received!.complete();
        await gate.future;
      }
      return reply({'event_ids': ids});
    }
    expect(method, 'GET');
    final after = int.parse(uri.queryParameters['after']!);
    final page = records
        .where((event) => (event['seq'] as int) > after)
        .take(11)
        .toList();
    final cursor = page.isEmpty ? after : page.last['seq'] as int;
    return reply({
      'events': page,
      'cursor': cursor,
      'has_more': cursor < records.length,
      'workspace': workspace,
    });
  }
}

class Device {
  final AppRepository repo;
  final SyncService sync;
  DateTime now;
  Device(this.repo, this.sync, this.now);
}

Map<String, dynamic> visible(AppRepository repo) {
  final stats = repo.stats();
  final tasks = repo.todayTasks()..sort((a, b) => a.id.compareTo(b.id));
  final unfinished = repo.unfinishedSessions()
    ..sort((a, b) => a.id.compareTo(b.id));
  return {
    'settings': repo.sharedSettings,
    'progress': {
      for (final id in ['s0', 's1', 's2', 's3', 's4'])
        id: () {
          final p = repo.progress(id);
          return {
            'initial': p.initiallyComplete,
            'recorded': p.recordedInitialCompletionLearningDay,
            'passed': (p.passedKinds.map((kind) => kind.name).toList()..sort()),
            'weak': (p.unresolvedFailureIds.toList()..sort()),
            'pending': (p.disputedIds.toList()..sort()),
            'level': p.reviewLevel,
            'due': p.dueLearningDay,
            'reviews': (p.validReviews.map((event) => event.eventId).toList()
              ..sort()),
          };
        }(),
    },
    'tasks': tasks.map((task) => task.toJson()).toList(),
    'unfinished': unfinished
        .map(
          (group) => {
            'id': group.id,
            'stage': group.stage.name,
            'index': group.index,
            'draft': group.draft,
          },
        )
        .toList(),
    'sessions': {
      for (final row in repo.db.select(
        'SELECT id,json FROM sessions ORDER BY id',
      ))
        row['id'] as String: jsonDecode(row['json'] as String),
    },
    'stats': {
      'verified': stats.verifiedWords,
      'tasks': stats.todayTasks,
      'answers': stats.todayAnswers,
      'new': stats.newTasks,
      'review': stats.reviewTasks,
      'known': stats.knownTasks,
      'completed': stats.completedTasks,
      'weak': stats.weakSenses,
      'pending': stats.pendingSenses,
      'reviewIds': (stats.reviewSenses.map((p) => p.senseId).toList()..sort()),
      'dimensions': {
        for (final entry in stats.dimensions.entries)
          entry.key.name: {
            for (final item in entry.value.entries) item.key.name: item.value,
          },
      },
      'errors': {
        for (final item in stats.trueErrors.entries) item.key.name: item.value,
      },
    },
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late StreamServer server;
  final peers = <Device>[];
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('three-device-v70-');
    for (final id in ['device-a', 'device-b', 'device-c']) {
      var clock = DateTime.utc(2026, 11, 20, 8);
      Device? holder;
      final repo = await AppRepository.init(
        '${temp.path}/$id/db',
        '${temp.path}/$id/content',
        deviceId: id,
        clock: () => holder?.now ?? clock,
      );
      await repo.loadContent(
        List.generate(5, makeWord),
        contentVersion: 'three-v1',
      );
      await installFixtureMedia(repo);
      if (peers.isEmpty) server = StreamServer(repo.sharedSettings);
      final service = SyncService(
        repository: RepositorySyncAdapter(repo),
        request: (method, uri, headers, body) =>
            server.request(id, method, uri, headers, body),
      );
      await service.installCredentials(
        DeviceCredentials(
          deviceId: id,
          token: id.split('-').last * 64,
          endpoint: 'https://isolated.test',
          workspaceId: 'three-device',
        ),
      );
      holder = Device(repo, service, clock);
      peers.add(holder);
    }
  });
  tearDown(() async {
    for (final peer in peers) {
      peer.sync.dispose();
      peer.repo.close();
    }
    peers.clear();
    await temp.delete(recursive: true);
  });
  Future<void> sync(Device peer) async {
    await peer.sync.syncNow(force: true);
    expect(peer.sync.error, isNull, reason: peer.repo.deviceId);
  }

  Future<void> drain() async {
    for (var round = 0; round < 4; round++) {
      for (final peer in peers) {
        await sync(peer);
        for (var n = 0; n < 3; n++) {
          if (await peer.repo.prepareLearningView()) break;
        }
      }
      if (peers.every(
        (peer) =>
            peer.repo.pendingCount == 0 &&
            peer.repo.cursor == server.records.length,
      )) {
        return;
      }
    }
    fail(
      'Queues did not drain: ${peers.map((peer) => '${peer.repo.deviceId}:${peer.repo.pendingCount}/${peer.repo.cursor}').join(',')} stream=${server.records.length}',
    );
  }

  void sameVisible(String phase) {
    final expected = canonical(visible(peers.first.repo));
    for (final peer in peers.skip(1)) {
      expect(
        canonical(visible(peer.repo)),
        expected,
        reason: '$phase ${peer.repo.deviceId}',
      );
    }
    for (final peer in peers) {
      expect(peer.repo.pendingCount, 0);
      expect(peer.repo.cursor, server.records.length);
      expect(peer.sync.statusText, startsWith('已同步'));
    }
  }

  void correct(Device peer, StudySession session) {
    var count = 0;
    while (session.stage != SessionStage.result && count++ < 200) {
      if (session.stage == SessionStage.teaching) {
        peer.repo.advanceTeaching(session);
        continue;
      }
      if (session.stage == SessionStage.feedback) {
        peer.repo.advanceFeedback(session);
        continue;
      }
      final q = session.currentQuestion!.question;
      prepareListeningFixture(peer.repo, session, q.answer);
      peer.repo.submit(session, q.answer, meaningAnswer: q.meaningAnswer);
    }
    expect(session.stage, SessionStage.result);
  }

  test('three devices converge through ACK, learning, review, settings, and same-day late failure', () async {
    final a = peers[0], b = peers[1], c = peers[2];
    a.repo.setDailyLimits(5, 5);
    final initial = a.repo.createBlindTestSession(size: 5)!;
    completeBlindFixture(a.repo, initial);
    expect(a.repo.stats().verifiedWords, 5);
    final original = {
      for (final event in a.repo.allEvents())
        event.eventId: canonical(event.toJson()),
    };
    server.holdAck();
    final gate = server.ack!;
    final flight = sync(a);
    await server.received!.future;
    expect(a.repo.pendingCount, greaterThan(0));
    gate.complete();
    await flight;
    await drain();
    sameVisible('initial learning');
    for (final peer in peers) {
      expect(peer.repo.stats().verifiedWords, 5);
      for (final item in original.entries) {
        expect(
          canonical(
            peer.repo
                .allEvents()
                .singleWhere((event) => event.eventId == item.key)
                .toJson(),
          ),
          item.value,
        );
      }
    }
    for (final peer in peers) {
      peer.now = DateTime.utc(2026, 11, 21, 8);
      peer.repo.ensureTodayPlan();
    }
    final review = b.repo.createSession(mode: 'review')!;
    await sync(b);
    await sync(a);
    await sync(c);
    final lagging = c.repo.sessionById(review.id)!;
    final target = lagging.currentQuestion!.senseId;
    c.now = DateTime.utc(2026, 11, 21, 8, 1);
    prepareListeningFixture(c.repo, lagging, 'wrong');
    final failure = c.repo.submit(lagging, 'wrong');
    expect(failure.outcome, AnswerOutcome.incorrect);
    b.now = DateTime.utc(2026, 11, 21, 8, 5);
    correct(b, review);
    await sync(b);
    await sync(a);
    c.now = DateTime.utc(2026, 11, 21, 8, 10);
    c.repo.setSetting('group_size', 3, shared: true);
    await sync(c);
    await drain();
    sameVisible('late failure and shared setting');
    for (final peer in peers) {
      expect(peer.repo.sharedSettings['group_size'], 3);
      expect(
        peer.repo.progress(target).unresolvedFailureIds,
        contains(failure.eventId),
      );
      expect(
        peer.repo.stats().reviewSenses.map((p) => p.senseId),
        contains(target),
      );
    }
    // ignore: avoid_print
    print(
      'THREE_DEVICE_SUMMARY ${jsonEncode({'events': server.records.length, 'posts': server.calls.where((call) => call.contains('POST')).length, 'gets': server.calls.where((call) => call.contains('GET')).length, 'target': target, 'tasks': peers.map((p) => p.repo.stats().todayTasks).toList(), 'completed': peers.map((p) => p.repo.stats().completedTasks).toList(), 'weak': peers.map((p) => p.repo.stats().weakSenses).toList()})}',
    );
  });

  test('an offline draft cannot move a partially answered shared blind group backward', () async {
    final a = peers[0], b = peers[1];
    a.repo.setDailyLimits(5, 5);
    final group = a.repo.createBlindTestSession(size: 5)!;
    await sync(a);
    await sync(b);
    await sync(peers[2]);
    final lagging = b.repo.sessionById(group.id)!;
    a.now = DateTime.utc(2026, 11, 20, 8, 1);
    final first = group.currentQuestion!.question;
    prepareListeningFixture(a.repo, group, first.answer);
    a.repo.submit(group, first.answer, meaningAnswer: first.meaningAnswer);
    expect(group.index, 1);
    await sync(a);
    await sync(peers[2]);
    expect(peers[2].repo.sessionById(group.id)!.index, 1);
    b.now = DateTime.utc(2026, 11, 20, 8, 2);
    lagging.draft = 'offline old-position draft';
    b.repo.saveSession(lagging, sync: true);
    await sync(b);
    await drain();
    sameVisible('partial concurrent group');
    for (final peer in peers) {
      expect(
        peer.repo.sessionById(group.id)!.index,
        1,
        reason: 'A synchronized answer must retain its completed position when an offline peer uploads an older draft',
      );
    }
    // Seed historical wire originals whose head precedes its answer carrier.
    // The original answer has the real legacy shape: identifying fields but
    // no question_position. No existing event or database row is rewritten.
    final submitted = a.repo.allEvents().firstWhere(
      (event) => event.type == 'answer',
    );
    final legacyPayload = Map<String, dynamic>.from(submitted.payload)
      ..remove('question_position')
      ..['session_id'] = 'legacy-shared-group';
    final legacyAnswer = LearningEvent.fromJson({
      ...submitted.toJson(),
      'event_id': 'legacy-original-answer',
      'device_id': 'legacy-source',
      'device_seq': 2,
      'payload': legacyPayload,
    });
    final initialState = lagging.toJson()
      ..['id'] = 'legacy-shared-group'
      ..['draft'] = '';
    final attempt = a.repo.sessionById(group.id)!.attempts.first.toJson()
      ..['event_id'] = legacyAnswer.eventId;
    LearningEvent head(String id, int sequence, Map<String, dynamic> state) =>
        LearningEvent(
          eventId: id,
          deviceId: 'legacy-source',
          deviceSeq: sequence,
          generationId: a.repo.generationId,
          type: 'session_saved',
          utc: DateTime.utc(2026, 11, 20, 8, 1),
          learningDay: a.repo.learningDay,
          payload: {'session': state},
        );
    final oldHead = head('legacy-old-head', 1, initialState);
    final advancedHead = head('legacy-advanced-head', 3, {
      ...initialState,
      'index': 1,
      'attempts': [attempt],
      'last_attempt': attempt,
    });
    Future<void> carrier(
      String id,
      int sequence,
      List<LearningEvent> originals,
    ) async {
      final envelope = LearningEvent(
        eventId: id,
        deviceId: a.repo.deviceId,
        deviceSeq: sequence,
        generationId: a.repo.generationId,
        type: 'history_imported',
        utc: a.now,
        learningDay: a.repo.learningDay,
        payload: {
          'format': 1,
          'events': originals.map((event) => event.toJson()).toList(),
        },
      );
      await server.request(
        a.repo.deviceId,
        'POST',
        Uri.parse('https://isolated.test/v1/events'),
        {'authorization': 'Bearer ${'a' * 64}'},
        {
          'events': [envelope.toJson()],
        },
      );
    }

    await carrier('legacy-initial-carrier', 200, [oldHead]);
    await sync(b);
    await sync(peers[2]);
    final legacyDraft = b.repo.sessionById('legacy-shared-group')!;
    await carrier('legacy-head-carrier', 201, [advancedHead]);
    await sync(a);
    await sync(peers[2]);
    b.now = DateTime.utc(2026, 11, 20, 8, 4);
    legacyDraft.draft = 'offline legacy draft';
    b.repo.saveSession(legacyDraft, sync: true);
    await drain();
    expect(peers[2].repo.sessionById('legacy-shared-group')!.index, 0);
    await carrier('legacy-answer-carrier', 202, [legacyAnswer]);
    await drain();
    sameVisible('legacy head before its answer');
    for (final peer in peers) {
      final resolved = peer.repo.sessionById('legacy-shared-group')!;
      expect(resolved.index, 1);
      expect(
        resolved.attempts.map((attempt) => attempt.eventId),
        contains(legacyAnswer.eventId),
      );
      expect(
        peer.repo.answerById(legacyAnswer.eventId)!.encode(),
        legacyAnswer.encode(),
      );
    }
  });
  test('a later offline draft cannot reopen a completed group or hide the new active group', () async {
    final a = peers[0], b = peers[1];
    a.repo.setDailyLimits(5, 5);
    final group = a.repo.createBlindTestSession(size: 5)!;
    await sync(a);
    await sync(b);
    await sync(peers[2]);
    final lagging = b.repo.sessionById(group.id)!;
    a.now = DateTime.utc(2026, 11, 20, 8, 1);
    completeBlindFixture(a.repo, group);
    await sync(a);
    await sync(peers[2]);
    expect(peers[2].repo.sessionById(group.id)!.stage, SessionStage.result);
    a.now = DateTime.utc(2026, 11, 20, 8, 2);
    final next = a.repo.createSession(
      senseId: 's0',
      directTest: true,
      extra: true,
    )!;
    expect(next.stage, isNot(SessionStage.result));
    await sync(a);
    await sync(peers[2]);
    b.now = DateTime.utc(2026, 11, 20, 8, 3);
    lagging.draft = 'offline draft from an earlier question';
    b.repo.saveSession(lagging, sync: true);
    await sync(b);
    await drain();
    sameVisible('concurrent completed group');
    for (final peer in peers) {
      expect(peer.repo.stats().verifiedWords, 5);
      expect(
        peer.repo.sessionById(group.id)!.stage,
        SessionStage.result,
        reason: 'A completed group must not return to its original first question after all answers synchronized',
      );
      expect(
        peer.repo.loadSession()?.id,
        next.id,
        reason: 'The late draft of an old finished group must not hide the new unfinished group',
      );
    }
  });

  test('ordinary failure appends a real retry which an offline old draft cannot erase', () async {
    final a = peers[0], b = peers[1];
    a.repo.setDailyLimits(5, 5);
    final group = a.repo.createSession(mode: 'new', directTest: true)!;
    await sync(a);
    await sync(b);
    await sync(peers[2]);
    final lagging = b.repo.sessionById(group.id)!;
    final originalLength = group.questions.length;
    a.now = DateTime.utc(2026, 11, 20, 8, 1);
    prepareListeningFixture(a.repo, group, 'wrong');
    final failure = a.repo.submit(group, 'wrong');
    a.repo.advanceFeedback(group);
    expect(group.questions.length, greaterThan(originalLength));
    expect(group.questions.last.retry, isTrue);
    final advanced = group.toJson();
    await sync(a);
    await sync(peers[2]);
    b.now = DateTime.utc(2026, 11, 20, 8, 2);
    lagging.draft = 'old input before the failure';
    b.repo.saveSession(lagging, sync: true);
    await sync(b);
    await drain();
    sameVisible('ordinary retry prefix');
    for (final peer in peers) {
      final restored = peer.repo.sessionById(group.id)!;
      expect(restored.index, advanced['index']);
      expect(restored.questions.length, (advanced['questions'] as List).length);
      expect(restored.questions.last.retry, isTrue);
      expect(
        restored.attempts.map((attempt) => attempt.eventId),
        contains(failure.eventId),
      );
    }
  });

  test(
    'concurrent listening answers and both locks remain in the resolved group',
    () async {
      final a = peers[0], b = peers[1], c = peers[2];
      a.repo.setDailyLimits(5, 5);
      final group = a.repo.createBlindTestSession(size: 5)!;
      while (group.currentQuestion!.question.kind != QuizKind.listening) {
        final q = group.currentQuestion!.question;
        a.repo.submit(group, q.answer, meaningAnswer: q.meaningAnswer);
      }
      await sync(a);
      await sync(b);
      await sync(c);
      final other = b.repo.sessionById(group.id)!;
      final position = group.index, target = group.currentQuestion!.senseId;
      final q = group.currentQuestion!.question;
      a.now = DateTime.utc(2026, 11, 20, 8, 2);
      prepareListeningFixture(a.repo, group, q.answer);
      final first = a.repo.submit(
        group,
        q.answer,
        meaningAnswer: q.meaningAnswer,
      );
      await sync(a);
      await sync(c);
      final observed = c.repo.sessionById(group.id)!;
      b.now = DateTime.utc(2026, 11, 20, 8, 1);
      prepareListeningFixture(b.repo, other, 'wrong');
      final second = b.repo.submit(other, 'wrong');
      final originals = {
        first.eventId: a.repo.answerById(first.eventId)!.encode(),
        second.eventId: b.repo.answerById(second.eventId)!.encode(),
      };
      await sync(b);
      await drain();
      sameVisible('concurrent listening answers');
      expect(
        c.repo.sessionIsCurrent(observed),
        isFalse,
        reason: 'A newly merged attempt invalidates a previously observed object even when the selected raw head is unchanged',
      );
      for (final peer in peers) {
        final resolved = peer.repo.sessionById(group.id)!;
        expect(resolved.index, position + 1);
        expect(
          resolved.attempts.map((attempt) => attempt.eventId),
          containsAll(originals.keys),
        );
        expect(
          resolved.listeningResponses.values.any(
            (response) => response.conflict,
          ),
          isTrue,
        );
        expect(
          peer.repo.progress(target).disputedIds,
          containsAll(originals.keys),
        );
        for (final item in originals.entries) {
          expect(peer.repo.answerById(item.key)!.encode(), item.value);
        }
      }
    },
  );
}
