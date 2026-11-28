import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/data/repository.dart';
import 'package:shici/ui/app.dart';

import 'learning_view_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final channels = <String>{};
  late Directory temp;
  late AppRepository repo;
  late AppController app;

  setUp(() async {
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
        if (call.method == 'create') {
          final id = (call.arguments as Map)['playerId'];
          final name = 'xyz.luan/audioplayers/events/$id';
          channels.add(name);
          messenger.setMockMethodCallHandler(
            MethodChannel(name),
            (_) async => null,
          );
        }
        return null;
      },
    );
    temp = await Directory.systemTemp.createTemp('shici-settings-ui-');
    repo = await AppRepository.init(
      '${temp.path}/data',
      '${temp.path}/content',
      deviceId: 'settings-test',
    );
    app = AppController.forTesting(repo);
  });

  tearDown(() async {
    await disposeLearningViewApp(app);
    await temp.delete(recursive: true);
    for (final name in [
      ...channels,
      'xyz.luan/audioplayers',
      'xyz.luan/audioplayers.global',
      'xyz.luan/audioplayers.global/events',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), null);
    }
    channels.clear();
  });

  testWidgets('settings lazily mounts sections and keeps scroll on updates', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(420, 500);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(home: SettingsScreen(app: app)));
    final list = find.byKey(const ValueKey('settings-sections'));
    final widget = tester.widget<ListView>(list);
    expect(widget.childrenDelegate, isA<SliverChildBuilderDelegate>());
    expect(find.text('导出完整备份'), findsNothing);

    await tester.scrollUntilVisible(
      find.text('导出完整备份'),
      250,
      scrollable: find.descendant(of: list, matching: find.byType(Scrollable)),
    );
    expect(find.text('恢复前记录 0 条'), findsOneWidget);
    final scrollable = tester.state<ScrollableState>(
      find.descendant(of: list, matching: find.byType(Scrollable)),
    );
    final offset = scrollable.position.pixels;
    app.setting('accent', 'uk');
    await settleLearningView(tester, app);
    expect(scrollable.position.pixels, offset);
    expect(find.text('导出完整备份'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'settings controls reflect notifications without parent rebuild',
    (tester) async {
      await tester.pumpWidget(MaterialApp(home: SettingsScreen(app: app)));
      final accent = find.byWidgetPredicate(
        (widget) =>
            widget is SegmentedButton<String> &&
            widget.segments.any((segment) => segment.value == 'uk'),
      );
      expect(tester.widget<SegmentedButton<String>>(accent).selected, {'us'});
      app.setting('accent', 'uk');
      await settleLearningView(tester, app);
      expect(tester.widget<SegmentedButton<String>>(accent).selected, {'uk'});
      expect(tester.takeException(), isNull);
    },
  );
}
