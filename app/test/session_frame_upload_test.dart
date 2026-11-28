import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sync_platform_test.dart'
    show MemoryRepo, emptyDownload, makeService, reply, wire;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('restore publication sends only the synchronized source', () async {
    final posted = <String>[];
    final service = await makeService(MemoryRepo(), (
      method,
      uri,
      headers,
      body,
    ) async {
      if (method == 'GET') return emptyDownload();
      posted.add(uri.path);
      expect(body, {
        'point_id': 'point',
        'generation_id': 'initial',
        'source_event_id': 'source',
      });
      return reply({'point_id': 'point'}, status: 201);
    });
    addTearDown(service.dispose);
    await service.createRestorePoint(
      pointId: 'point',
      generationId: 'initial',
      sourceEventId: 'source',
    );
    expect(posted, ['/v1/restore-points/ref']);
  });

  test(
    'session upload shares the question plan and safely retries missing parts',
    () async {
      const workspace = {
        'workspace_id': 'qa',
        'generation_id': 'initial',
        'revision': 1,
        'config': <String, dynamic>{},
      };
      final question = {'version': 4, 'prompt': '固定题目 🧩' * 200};
      const attempt = {'event_id': 'answer-a', 'raw_answer': '作答'};
      Map<String, dynamic> event(int index) => {
        ...wire('session-$index'),
        'device_seq': index + 1,
        'type': 'session_saved',
        'payload': {
          'session': {
            'id': 'group',
            'index': index,
            'questions': [question],
            'attempts': index == 0 ? [] : [attempt],
            'last_attempt': index == 0 ? null : attempt,
          },
        },
      };
      final repo = MemoryRepo();
      final paths = <String>[];
      final sentParts = <List<dynamic>>[];
      final originals = [for (var i = 0; i < 3; i++) event(i)];
      final service = await makeService(repo, (
        method,
        uri,
        headers,
        body,
      ) async {
        if (uri.path == '/v1/workspace') {
          return reply({'workspace': workspace});
        }
        if (method == 'GET') return emptyDownload();
        paths.add(uri.path);
        final sent = (body!['events'] as List).single as Map;
        if (method == 'POST') {
          final parts = body['parts'] as List;
          sentParts.add(parts);
          final frame = sent['payload'] as List;
          final state = (frame[0] as Map)['session'] as Map;
          expect(state.containsKey('questions'), isFalse);
          expect(state.containsKey('attempts'), isFalse);
          for (final entry in parts.cast<List>()) {
            expect(
              entry[0],
              sha256
                  .convert(
                    utf8.encode('shici-session-field-v1\u0000${entry[1]}'),
                  )
                  .toString(),
            );
          }
          if (sent['device_seq'] == 3 && parts.isEmpty) {
            return reply({'error': 'session_part_missing'}, status: 409);
          }
        }
        return reply({
          'event_ids': [sent['event_id']],
        });
      });
      addTearDown(service.dispose);
      await service.fetchWorkspace();
      for (final original in originals) {
        final saved = jsonEncode(original);
        repo.pending.add(original);
        await service.syncNow(force: true);
        expect(repo.pending, isEmpty);
        expect(service.rejectedEvents, isEmpty);
        expect(jsonEncode(original), saved);
      }
      expect(paths, ['/v1/events', '/v1/events', '/v1/events', '/v1/events']);
      expect(sentParts.map((parts) => parts.length), [1, 1, 0, 2]);
    },
  );
}
