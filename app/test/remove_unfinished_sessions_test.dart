import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart'
    show makeWord, installFixtureMedia, prepareListeningFixture;

void main() {
  late Directory temp;
  late AppRepository repo;
  final now = DateTime.utc(2026, 10, 20, 5);
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-remove-groups-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/media',
      deviceId: 'remove-local',
      clock: () => now,
    );
    await repo.loadContent(
      List.generate(6, makeWord),
      contentVersion: 'groups-v1',
    );
    await installFixtureMedia(repo);
  });
  tearDown(() async {
    repo.close();
    await temp.delete(recursive: true);
  });

  List<Map<String, dynamic>> rows(String table) => repo.db
      .select('SELECT * FROM $table ORDER BY rowid')
      .map((row) => Map<String, dynamic>.from(row))
      .toList();

  test('confirmed IDs close without fabricating learning or changing other groups and listening locks', () {
    final first = repo.createSession(senseId: 's0', directTest: true)!;
    final question = first.currentQuestion!.question;
    prepareListeningFixture(repo, first, question.answer);
    repo.submit(first, question.answer, meaningAnswer: question.meaningAnswer);
    first.listeningResponses['retained-lock'] = ListeningResponse(
      playbackStarted: true,
      contextPlaybackStarted: true,
      lockedAnswer: 'word0',
      wordAudioPath: 'audio/us0.mp3',
      wordAudioSha256: 'a' * 64,
      wordAudioAccent: 'us',
    );
    repo.saveSession(first, sync: true);
    final second = repo.createSession(senseId: 's1', directTest: true)!;
    final captured = [first.id, second.id];
    final other = repo.createSession(senseId: 's2', directTest: true)!;
    final done = repo.createSession(senseId: 's3', directTest: true)!;
    done.stage = SessionStage.result;
    repo.saveSession(done, sync: true);
    final old = {
      ...other.toJson(),
      'id': 'old-group',
      'generation_id': 'old-generation',
    };
    repo.db.execute('INSERT INTO sessions VALUES(?,?,?,?)', [
      'old-group',
      'old-generation',
      jsonEncode(old),
      now.toIso8601String(),
    ]);
    final beforeEvents = rows('events');
    final beforeTasks = rows('tasks');
    final beforeAnswers = beforeEvents
        .where((row) => row['type'] == 'answer')
        .toList();
    final beforeSessions = {for (final row in rows('sessions')) row['id']: row};
    final beforeFirst = repo.sessionById(first.id)!.toJson();

    expect(
      repo.removeUnfinishedSessions([
        ...captured,
        first.id,
        done.id,
        'old-group',
        'missing-group',
      ], expectedGenerationId: repo.generationId),
      2,
    );

    final afterEvents = rows('events');
    expect(afterEvents.take(beforeEvents.length).toList(), beforeEvents);
    expect(afterEvents.skip(beforeEvents.length).map((row) => row['type']), [
      'session_saved',
      'session_saved',
    ]);
    for (final row in afterEvents.skip(beforeEvents.length)) {
      final payload = jsonMap(jsonDecode(row['json'] as String)['payload']);
      expect(payload['cancelled'], isTrue);
      expect(payload['reason'], 'user');
      expect(jsonMap(payload['session'])['stage'], 'result');
    }
    expect(
      afterEvents.where((row) => row['type'] == 'answer').toList(),
      beforeAnswers,
    );
    expect(rows('tasks'), beforeTasks);
    final afterSessions = {for (final row in rows('sessions')) row['id']: row};
    for (final id in [other.id, done.id, 'old-group']) {
      expect(afterSessions[id], beforeSessions[id]);
    }
    final afterFirst = repo.sessionById(first.id)!.toJson();
    expect(afterFirst, {...beforeFirst, 'stage': 'result'});
    expect(repo.unfinishedSessions().map((group) => group.id), [other.id]);
    expect(
      repo.removeUnfinishedSessions(
        captured,
        expectedGenerationId: repo.generationId,
      ),
      0,
    );
  });

  test('closed session snapshots sync to a peer without learning-completion events', () async {
    final session = repo.createSession(senseId: 's0', directTest: true)!;
    final peer = await AppRepository.init(
      '${temp.path}/peer',
      '${temp.path}/peer-media',
      deviceId: 'remove-peer',
      clock: () => now,
    );
    try {
      await peer.loadContent(
        List.generate(6, makeWord),
        contentVersion: 'groups-v1',
      );
      peer.mergeRemoteEvents(
        repo.allEvents().map((event) => event.toJson()).toList(),
        1,
      );
      expect(peer.unfinishedSessions().single.id, session.id);
      final priorTasks = peer.db
          .select('SELECT * FROM tasks ORDER BY rowid')
          .map((row) => Map<String, dynamic>.from(row))
          .toList();
      final previousIds = repo
          .allEvents()
          .map((event) => event.eventId)
          .toSet();
      repo.removeUnfinishedSessions([
        session.id,
      ], expectedGenerationId: repo.generationId);
      final additions = repo
          .allEvents()
          .where((event) => !previousIds.contains(event.eventId))
          .toList();
      expect(additions.map((event) => event.type), ['session_saved']);
      peer.mergeRemoteEvents(
        additions.map((event) => event.toJson()).toList(),
        2,
      );
      expect(peer.unfinishedSessions(), isEmpty);
      expect(peer.loadSession(), isNull);
      expect(
        peer.db
            .select('SELECT * FROM tasks ORDER BY rowid')
            .map((row) => Map<String, dynamic>.from(row))
            .toList(),
        priorTasks,
      );
      expect(
        peer.allEvents().where((event) => event.type == 'answer'),
        isEmpty,
      );
    } finally {
      peer.close();
    }
  });

  test('generation changes after confirmation do not close any group', () {
    final session = repo.createSession(senseId: 's0', directTest: true)!;
    final before = rows('events');
    expect(
      () => repo.removeUnfinishedSessions([
        session.id,
      ], expectedGenerationId: 'a-different-generation'),
      throwsStateError,
    );
    expect(rows('events'), before);
    expect(repo.unfinishedSessions().single.id, session.id);
  });
}
