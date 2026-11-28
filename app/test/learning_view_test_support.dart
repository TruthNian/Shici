import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';

/// Disposal stops new work immediately; an already running read-only isolate
/// still owns its SQLite connection until it returns. Drain that flight before
/// deleting a Windows fixture. On a closed repository this starts no new work.
Future<void> disposeLearningViewApp(AppController app) async {
  app.dispose();
  await app.repo.prepareLearningView();
}

/// Widget-started workers can have continuations in Flutter's fake async zone.
/// Close and drain the fixture while the binding can still pump that zone.
void Function(String, WidgetTesterCallback) learningViewFixtureTests(
  AppController Function() app,
) => (description, body) {
  testWidgets(description, (tester) async {
    try {
      await body(tester);
    } finally {
      final fixture = app();
      final release = fixture.beginStudyInteraction();
      try {
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        final backup = fixture.automaticRestorePointInFlight;
        final drained = Future.wait<void>([
          disposeLearningViewApp(fixture),
          ?backup,
        ]);
        release();
        var complete = false;
        drained.then<void>(
          (_) => complete = true,
          onError: (Object _, StackTrace _) => complete = true,
        );
        final elapsed = Stopwatch()..start();
        while (!complete && elapsed.elapsed < const Duration(seconds: 10)) {
          await tester.runAsync(() => Future<void>(() {}));
          await tester.pump(Duration.zero);
        }
        if (!complete) fail('Fixture workers did not release their readers.');
        await drained;
      }
    }
  });
};

/// Exercise the real asynchronous projection boundary. Building a word screen
/// can record a newly visible exposure, requiring another actual preparation.
Future<void> settleLearningView(WidgetTester tester, AppController app) async {
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed < const Duration(seconds: 10)) {
    await tester.pump();
    final prepared = await tester.runAsync(() async {
      // A dialog's completion can leave the existing flight with a fake-zone
      // continuation. Yield one real event turn if it is still pending, then
      // pump that continuation instead of deadlocking while awaiting it here.
      return Future.any<bool?>([
        app.ensureLearningView(),
        Future<bool?>.delayed(const Duration(milliseconds: 10), () => null),
      ]);
    });
    if (prepared == false) fail('The actual learning view could not prepare.');
    // Advance route/progress animation frames without trapping a native worker
    // behind pumpAndSettle's fake asynchronous zone; infinite frames still fail.
    await tester.pump(const Duration(milliseconds: 100));
    if (prepared == true &&
        app.repo.learningViewIsCurrent &&
        !tester.binding.hasScheduledFrame) {
      return;
    }
  }
  fail('Learning view did not reach a current prefix after widget updates.');
}
