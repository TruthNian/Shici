import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';

import 'learning_view_test_support.dart';
import 'package:shici/data/repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory temp;
  late AppController app;
  Completer<void>? paused;
  Completer<void>? pauseStarted;
  Completer<void>? seekStarted;
  var holdSeekCompletion = false;
  var failNextPreparation = false;
  var failNextResume = false;
  var suppressNativeProgress = false;
  var appDisposed = false;
  Completer<void>? positionQueried;
  Completer<int?>? nativePosition;
  String? eventChannel;
  final sources = <String>[];
  final calls = <MethodCall>[];

  Future<void> emitEvent(String event, [Object? value]) async {
    await messenger.handlePlatformMessage(
      eventChannel!,
      const StandardMethodCodec().encodeSuccessEnvelope({
        'event': event,
        'value': ?value,
      }),
      (_) {},
    );
  }

  setUp(() async {
    paused = null;
    pauseStarted = null;
    seekStarted = null;
    holdSeekCompletion = false;
    failNextPreparation = false;
    failNextResume = false;
    suppressNativeProgress = false;
    appDisposed = false;
    positionQueried = null;
    nativePosition = null;
    eventChannel = null;
    sources.clear();
    calls.clear();
    for (final name in [
      'xyz.luan/audioplayers.global',
      'xyz.luan/audioplayers.global/events',
    ]) {
      messenger.setMockMethodCallHandler(
        MethodChannel(name),
        (_) async => null,
      );
    }
    messenger.setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers'),
      (call) async {
        calls.add(call);
        final id = (call.arguments as Map)['playerId'];
        final channel = 'xyz.luan/audioplayers/events/$id';
        if (call.method == 'create') {
          eventChannel = channel;
          messenger.setMockMethodCallHandler(
            MethodChannel(channel),
            (_) async => null,
          );
        }
        if (call.method == 'pause' && pauseStarted?.isCompleted == false) {
          pauseStarted!.complete();
          await paused!.future;
        }
        if (call.method == 'setSourceUrl') {
          sources.add((call.arguments as Map)['url'] as String);
          if (failNextPreparation) {
            failNextPreparation = false;
            await messenger.handlePlatformMessage(
              channel,
              const StandardMethodCodec().encodeErrorEnvelope(
                code: 'isolated_preparation_failed',
                message: 'Synthetic native preparation failure',
              ),
              (_) {},
            );
          } else {
            await emitEvent('audio.onPrepared', true);
          }
        }
        if (call.method == 'seek') {
          if (seekStarted?.isCompleted == false) seekStarted!.complete();
          if (!holdSeekCompletion) await emitEvent('audio.onSeekComplete');
        }
        if (call.method == 'resume' && failNextResume) {
          failNextResume = false;
          await messenger.handlePlatformMessage(
            channel,
            const StandardMethodCodec().encodeErrorEnvelope(
              code: 'resume_decode_failure',
              message: 'Synthetic decode failure before resume returns',
            ),
            (_) {},
          );
          // Deliver the broadcast error before this synthetic native resume
          // returns; the separate test below covers errors delivered later.
          await Future<void>.delayed(Duration.zero);
        }
        if (call.method == 'getDuration') return 1000;
        if (call.method == 'getCurrentPosition') {
          if (positionQueried?.isCompleted == false) {
            positionQueried!.complete();
          }
          if (nativePosition != null) return nativePosition!.future;
          return suppressNativeProgress ? 0 : 1;
        }
        return null;
      },
    );
    temp = await Directory.systemTemp.createTemp('shici-audio-order-');
    final repo = await AppRepository.init(
      '${temp.path}/db',
      '${temp.path}/content',
    );
    for (final name in ['old.mp3', 'latest.mp3']) {
      await File('${repo.contentDir}/$name').writeAsBytes([1]);
    }
    app = AppController.forTesting(repo);
  });
  tearDown(() async {
    if (!appDisposed) await disposeLearningViewApp(app);
    await temp.delete(recursive: true);
  });

  test(
    'a delayed old pause cannot start old audio after the latest request',
    () async {
      paused = Completer<void>();
      pauseStarted = Completer<void>();
      final old = app.play('old.mp3');
      await pauseStarted!.future;
      final latest = app.play('latest.mp3');
      paused!.complete();
      expect(await old, isFalse);
      expect(await latest, isTrue);
      expect(sources, hasLength(1));
      expect(sources.single, endsWith('latest.mp3'));
      expect(calls.where((call) => call.method == 'resume'), hasLength(1));
    },
  );

  test(
    'replay retains its source and waits for seek completion before resume',
    () async {
      expect(await app.play('latest.mp3'), isTrue);
      expect(sources, hasLength(1));
      expect(calls.where((call) => call.method == 'resume'), hasLength(1));
      holdSeekCompletion = true;
      seekStarted = Completer<void>();
      var replayReturned = false;
      final replay = app.play('latest.mp3').then((started) {
        replayReturned = true;
        return started;
      });
      await seekStarted!.future;
      await Future<void>.delayed(Duration.zero);
      // The method-channel seek request has returned, but the native seek event
      // has not. Starting here could replay from the previous media position.
      expect(replayReturned, isFalse);
      expect(sources, hasLength(1));
      expect(calls.where((call) => call.method == 'resume'), hasLength(1));
      final seek = calls.singleWhere((call) => call.method == 'seek');
      expect((seek.arguments as Map)['position'], 0);
      await emitEvent('audio.onSeekComplete');
      expect(await replay, isTrue);
      expect(calls.where((call) => call.method == 'resume'), hasLength(2));
      final configured = calls.singleWhere(
        (call) => call.method == 'setReleaseMode',
      );
      expect((configured.arguments as Map)['releaseMode'], 'ReleaseMode.stop');
    },
  );

  test(
    'failed source preparation is released and the same file can retry',
    () async {
      failNextPreparation = true;
      await expectLater(
        app.play('latest.mp3'),
        throwsA(
          isA<PlatformException>().having(
            (error) => error.code,
            'code',
            'isolated_preparation_failed',
          ),
        ),
      );
      expect(calls.where((call) => call.method == 'release'), hasLength(1));
      expect(calls.where((call) => call.method == 'resume'), isEmpty);
      expect(await app.play('latest.mp3'), isTrue);
      expect(sources, hasLength(2));
      expect(sources.toSet(), hasLength(1));
      expect(calls.where((call) => call.method == 'seek'), isEmpty);
      expect(calls.where((call) => call.method == 'resume'), hasLength(1));
    },
  );

  test(
    'a decode error before resume returns cannot grant playback success',
    () async {
      failNextResume = true;
      await expectLater(app.play('latest.mp3'), throwsStateError);
      expect(calls.where((call) => call.method == 'release'), hasLength(1));
      expect(await app.play('latest.mp3'), isTrue);
      expect(sources, hasLength(2));
    },
  );

  test(
    'a late native decode error clears retained source before the next replay',
    () async {
      expect(await app.play('latest.mp3'), isTrue);
      await messenger.handlePlatformMessage(
        eventChannel!,
        const StandardMethodCodec().encodeErrorEnvelope(
          code: 'late_decode_failure',
          message: 'Synthetic decode failure after resume returned',
        ),
        (_) {},
      );
      await Future<void>.delayed(Duration.zero);
      expect(await app.play('latest.mp3'), isTrue);
      expect(calls.where((call) => call.method == 'release'), hasLength(1));
      expect(sources, hasLength(2));
      expect(calls.where((call) => call.method == 'seek'), isEmpty);
      expect(calls.where((call) => call.method == 'resume'), hasLength(2));
    },
  );

  test(
    'resume acknowledgement alone and an old completion do not prove a start',
    () async {
      suppressNativeProgress = true;
      positionQueried = Completer<void>();
      var returned = false;
      final playback = app.play('latest.mp3').then((started) {
        returned = true;
        return started;
      });
      await positionQueried!.future;
      await emitEvent('audio.onComplete', true);
      await Future<void>.delayed(const Duration(milliseconds: 35));
      expect(returned, isFalse);
      suppressNativeProgress = false;
      expect(await playback, isTrue);
    },
  );

  test(
    'native focus denial without an error cannot grant playback success',
    () async {
      suppressNativeProgress = true;
      await expectLater(app.play('latest.mp3'), throwsStateError);
      expect(calls.where((call) => call.method == 'release'), hasLength(1));
      suppressNativeProgress = false;
      expect(await app.play('latest.mp3'), isTrue);
      expect(sources, hasLength(2));
    },
  );

  test(
    'superseded startup cannot grant evidence when progress later appears',
    () async {
      suppressNativeProgress = true;
      positionQueried = Completer<void>();
      final old = app.play('old.mp3');
      await positionQueried!.future;
      final latest = app.play('latest.mp3');
      suppressNativeProgress = false;
      expect(await old, isFalse);
      expect(await latest, isTrue);
    },
  );

  test(
    'disposing during native startup cannot grant playback success',
    () async {
      suppressNativeProgress = true;
      positionQueried = Completer<void>();
      nativePosition = Completer<int?>();
      final playback = app.play('latest.mp3');
      await positionQueried!.future;
      app.dispose();
      appDisposed = true;
      nativePosition!.completeError(
        PlatformException(code: 'disposed_while_querying_position'),
      );
      expect(await playback, isFalse);
    },
  );

  test(
    'a failed audio request does not block the next valid request',
    () async {
      await expectLater(app.play('missing.mp3'), throwsStateError);
      expect(await app.play('latest.mp3'), isTrue);
      expect(sources, hasLength(1));
    },
  );
}
