import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shici/sync/sync_service.dart';

import 'sync_platform_test.dart' show MemoryRepo;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SyncService service;
  setUp(() {
    // setUp executes outside the widget test's fake clock. An empty credential
    // queue must not retain a completed Future created in this earlier zone.
    service = SyncService(repository: MemoryRepo());
    addTearDown(service.dispose);
  });

  testWidgets('an idle credential queue starts in the current widget zone', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    var installed = false;
    unawaited(
      service
          .installCredentials(
            DeviceCredentials(
              deviceId: 'synthetic-zone-device',
              token: 'x' * 64,
              endpoint: 'https://isolated.test',
              workspaceId: 'synthetic-space',
            ),
          )
          .then<void>((_) {
            installed = true;
          }, onError: (Object _) {}),
    );
    await tester.pump();
    expect(
      installed,
      isTrue,
      reason: 'idle persistence must not wait for the constructor zone to run',
    );
    expect(service.paired, isTrue);

    var unpaired = false;
    unawaited(
      service.unpairLocal().then<void>((_) {
        unpaired = true;
      }, onError: (Object _) {}),
    );
    await tester.pump();
    expect(unpaired, isTrue);
    expect(service.paired, isFalse);
  });
}
