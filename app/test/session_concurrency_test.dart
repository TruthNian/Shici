// An old screen may keep its typed draft, but cannot save it over a group that
// another device has advanced or claim it observed that newer group snapshot.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord;

void main() {
  late Directory temp;
  late AppRepository source, peer;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shici-session-cas-');
    Future<AppRepository> open(String id) async {
      final repo = await AppRepository.init(
        '${temp.path}/$id',
        '${temp.path}/media-$id',
        deviceId: id,
        clock: () => DateTime.utc(2026, 10, 25, 3),
      );
      await repo.loadContent(List.generate(5, makeWord));
      return repo;
    }

    source = await open('session-cas-source');
    peer = await open('session-cas-peer');
  });
  tearDown(() async {
    source.close();
    peer.close();
    await temp.delete(recursive: true);
  });

  String stored(AppRepository repo, String id) =>
      repo.db.select('SELECT json FROM sessions WHERE id=?', [
            id,
          ]).single['json']
          as String;

  int localSessionEvents(AppRepository repo) => repo
      .allEvents()
      .where(
        (event) =>
            event.deviceId == repo.deviceId && event.type == 'session_saved',
      )
      .length;

  for (final operation in ['draft', 'submit', 'hint']) {
    test('stale $operation cannot roll back a remotely advanced cursor', () {
      final group = source.createBlindTestSession()!;
      peer.mergeRemoteEvents(
        source.allEvents().map((e) => e.toJson()).toList(),
        1,
      );
      final stale = peer.sessionById(group.id)!;
      expect(stale.index, 0);
      final first = group.currentQuestion!.question;
      source.submit(group, first.answer);
      peer.mergeRemoteEvents(
        source.allEvents().map((e) => e.toJson()).toList(),
        2,
      );
      final expected = stored(peer, group.id);
      final answers = peer
          .allEvents()
          .where((event) => event.type == 'answer')
          .length;
      final snapshots = localSessionEvents(peer);
      stale.draft = 'keep this local unsent draft';
      final matcher = isA<SessionChangedException>().having(
        (error) => error.sessionId,
        'sessionId',
        group.id,
      );
      if (operation == 'draft') {
        expect(() => peer.saveSession(stale, sync: true), throwsA(matcher));
      } else if (operation == 'submit') {
        expect(() => peer.submit(stale, first.answer), throwsA(matcher));
      } else {
        expect(() => peer.markHint(stale), throwsA(matcher));
      }
      expect(stored(peer, group.id), expected);
      expect(
        localSessionEvents(peer),
        snapshots,
        reason: 'The stale UI must not publish a new snapshot that falsely observes the remote head.',
      );
      expect(
        peer.allEvents().where((event) => event.type == 'answer').length,
        answers,
      );
      expect(stale.draft, 'keep this local unsent draft');
      final current = peer.sessionById(group.id)!;
      expect(current.index, 1);
      current.draft = 'a new draft for the current item';
      peer.saveSession(current);
      expect(peer.sessionById(group.id)!.index, 1);
      expect(peer.sessionById(group.id)!.draft, current.draft);
    });
  }

  test('an unbound reconstructed object with an existing id cannot claim the current winner', () {
    final group = source.createBlindTestSession()!;
    final detached = StudySession.fromJson(group.toJson());
    final expected = stored(source, group.id);
    expect(
      () => source.saveSession(detached, sync: true),
      throwsA(isA<SessionChangedException>()),
    );
    expect(stored(source, group.id), expected);
    final current = source.sessionById(group.id)!;
    current.draft = 'observed through the repository';
    source.saveSession(current, sync: true);
    source.saveSession(current);
    expect(source.sessionById(group.id)!.draft, current.draft);
  });

  test(
    'a rolled-back snapshot cannot leave an apparently valid object token',
    () {
      final group = source.createBlindTestSession()!;
      final expected = stored(source, group.id);
      final snapshots = localSessionEvents(source);
      source.db.execute('''
      CREATE TRIGGER fail_session_commit BEFORE UPDATE ON meta
      WHEN NEW.key LIKE 'active_session_winner:%'
      BEGIN SELECT RAISE(ABORT,'isolated session rollback'); END;
    ''');
      group.draft = 'this transaction will roll back';
      expect(() => source.saveSession(group, sync: true), throwsA(anything));
      source.db.execute('DROP TRIGGER fail_session_commit');
      expect(stored(source, group.id), expected);
      expect(localSessionEvents(source), snapshots);
      expect(
        () => source.saveSession(group),
        throwsA(isA<SessionChangedException>()),
      );
      final current = source.sessionById(group.id)!;
      expect(jsonDecode(expected)['draft'], current.draft);
      current.draft = 'saved after reading the committed state';
      source.saveSession(current, sync: true);
      source.saveSession(current);
      expect(localSessionEvents(source), snapshots + 1);
      expect(source.sessionById(group.id)!.draft, current.draft);
    },
  );
}
