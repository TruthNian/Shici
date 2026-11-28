import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/app_controller.dart';
import 'package:shici/main.dart';
import 'package:shici/sync/sync_service.dart';

void main() {
  testWidgets(
    'startup authorization recovery can re-pair without clearing data',
    (tester) async {
      final requests = <Map<String, String?>>[];
      final retry = Completer<AppController>();
      await tester.pumpWidget(
        BootstrapApp(
          openApp: ({onStatus, startupPairingCode, startupDeviceName}) {
            requests.add({
              'code': startupPairingCode,
              'name': startupDeviceName,
            });
            if (startupPairingCode == null) {
              return Future<AppController>.error(
                const StartupIdentityRecoveryException(
                  SyncApiException(401, 'invalid_token'),
                ),
              );
            }
            return retry.future;
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('设备尚未配对或授权已失效，请重新配对。'), findsOneWidget);
      await tester.tap(find.text('重新配对'));
      await tester.pumpAndSettle();
      expect(find.textContaining('本机记录与设备身份将保留'), findsOneWidget);
      await tester.enterText(
        find.byType(TextField).at(0),
        ' ABCDEF0123456789 ',
      );
      await tester.enterText(find.byType(TextField).at(1), '手机');
      await tester.tap(find.text('配对并重试'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(requests, [
        {'code': null, 'name': null},
        {'code': 'ABCDEF0123456789', 'name': '手机'},
      ]);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('ordinary startup errors retain retry without pairing actions', (
    tester,
  ) async {
    await tester.pumpWidget(
      BootstrapApp(
        openApp: ({onStatus, startupPairingCode, startupDeviceName}) =>
            Future<AppController>.error(StateError('无法读取词库')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('重新配对'), findsNothing);
    expect(find.text('无法读取词库'), findsOneWidget);
  });
}
