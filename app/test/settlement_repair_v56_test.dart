import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/domain/learning_engine.dart';
import 'package:shici/domain/models.dart';

import 'domain_repository_test.dart' show makeWord, installFixtureMedia;

void main() {
  test('legacy result restores missing reviews after a later success without changing answers or the active group', () async {
    final temp = await Directory.systemTemp.createTemp(
      'shici-settlement-repair-v56-',
    );
    var now = DateTime.utc(2026, 11, 13, 12);
    final repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
      deviceId: 'repair-local',
      clock: () => now,
    );
    addTearDown(() async {
      repo.close();
      await temp.delete(recursive: true);
    });
    await repo.loadContent(
      List.generate(10, makeWord),
      contentVersion: 'repair-content',
    );
    await installFixtureMedia(repo);
    repo.setDailyLimits(0, 5);
    var seq = 0;
    LearningEvent event(
      String id,
      String type,
      Map<String, dynamic> payload, {
      int daysAgo = 0,
    }) => LearningEvent(
      eventId: id,
      deviceId: 'legacy-peer',
      deviceSeq: ++seq,
      generationId: repo.generationId,
      type: type,
      utc: now
          .subtract(Duration(days: daysAgo, seconds: 1))
          .add(Duration(microseconds: seq)),
      learningDay: LearningEngine.dayAfter(repo.learningDay, -daysAgo),
      payload: payload,
    );
    repo.mergeRemoteEvents([
      for (var i = 0; i < 5; i++)
        for (final kind in QuizKind.values)
          event('initial-$i-${kind.name}', 'answer', {
            'word_id': 'w$i',
            'sense_id': 's$i',
            'kind': kind.name,
            'question_id': 'q-$i-${kind.name}-0',
            'outcome': 'independent',
            'correctness': 'correct',
            'hinted': false,
            'target_disclosed': false,
            'feedback_revealed': false,
            'scoring_version': 6,
            'content_version': repo.contentVersion,
          }, daysAgo: 1).toJson(),
    ], 1);
    repo.ensureTodayPlan();
    expect(await repo.prepareLearningView(), isTrue);
    final session = repo.createSession(mode: 'review')!;
    while (true) {
      if (session.stage == SessionStage.feedback) {
        if (session.index == session.questions.length - 1) break;
        repo.advanceFeedback(session);
      } else {
        expect(session.stage, SessionStage.quiz);
        final question = session.currentQuestion!.question;
        now = now.add(const Duration(milliseconds: 1));
        repo.submit(session, question.answer, deferPlan: true);
      }
    }
    // Emulate the old client's final teaching path: it saved result but never
    // ran repository settlement. All answers above came through real submit.
    final legacy = StudySession.fromJson(session.toJson())
      ..index = session.questions.length
      ..stage = SessionStage.result;
    now = now.add(const Duration(seconds: 2));
    repo.mergeRemoteEvents([
      event('legacy-result', 'session_saved', {
        'session': legacy.toJson(),
      }).toJson(),
    ], 2);
    expect(repo.progress('s0').validReviews, isEmpty);
    now = DateTime.utc(2026, 11, 14, 12);
    final later = event('later-correct', 'answer', {
      'word_id': 'w0',
      'sense_id': 's0',
      'kind': 'meaning',
      'question_id': 'q-0-meaning-1',
      'outcome': 'independent',
      'correctness': 'correct',
      'hinted': false,
      'target_disclosed': false,
      'feedback_revealed': false,
      'scoring_version': 6,
      'content_version': repo.contentVersion,
      'session_id': 'later-group',
    });
    repo.mergeRemoteEvents([
      later.toJson(),
      event('later-review', 'review_completed', {
        'sense_id': 's0',
        'session_id': 'later-group',
        'required_kinds': ['meaning'],
        'evidence_ids': [later.eventId],
        'failure_ids': <String>[],
        'comprehensive': false,
        'recovered': false,
      }).toJson(),
    ], 3);
    expect(repo.progress('s0').validReviews, hasLength(1));
    final active = repo.createSession(mode: 'review')!;
    final activeWinner = repo.db.select("SELECT value FROM meta WHERE key=?", [
      'active_session_winner:${repo.generationId}',
    ]).single['value'];
    final oldSession = repo.db.select('SELECT json FROM sessions WHERE id=?', [
      legacy.id,
    ]).single['json'];
    final answers = {
      for (final e in repo.allEvents().where((e) => e.type == 'answer'))
        e.eventId: e.encode(),
    };
    expect(await repo.prepareLearningView(), isTrue);
    expect(
      repo
          .progress('s0')
          .validReviews
          .map(repo.progress('s0').reviewDay)
          .toSet(),
      {'2026-11-13', '2026-11-14'},
    );
    expect(repo.progress('s0').dueLearningDay, '2026-11-21');
    expect(repo.loadSession()!.id, active.id);
    expect(
      repo.db.select("SELECT value FROM meta WHERE key=?", [
        'active_session_winner:${repo.generationId}',
      ]).single['value'],
      activeWinner,
    );
    expect(
      repo.db.select('SELECT json FROM sessions WHERE id=?', [
        legacy.id,
      ]).single['json'],
      oldSession,
    );
    expect({
      for (final e in repo.allEvents().where((e) => e.type == 'answer'))
        e.eventId: e.encode(),
    }, answers);
    final count = repo
        .allEvents()
        .where((e) => e.type == 'review_completed')
        .length;
    expect(await repo.prepareLearningView(), isTrue);
    expect(
      repo.allEvents().where((e) => e.type == 'review_completed'),
      hasLength(count),
    );
  });
}
