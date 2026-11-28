import 'package:flutter/material.dart';

import 'app_controller.dart';
import 'ui/app.dart';

typedef StartupAppOpener = Future<AppController> Function({
  ValueChanged<String>? onStatus,
  String? startupPairingCode,
  String? startupDeviceName,
});

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const BootstrapApp());
}

class BootstrapApp extends StatefulWidget {
  const BootstrapApp({super.key, this.openApp});
  final StartupAppOpener? openApp;
  @override
  State<BootstrapApp> createState() => _BootstrapAppState();
}

class _BootstrapAppState extends State<BootstrapApp> {
  late Future<AppController> opening;
  final status = ValueNotifier('正在读取学习记录…');

  Future<AppController> open({String? code, String? name}) =>
      (widget.openApp ?? AppController.open)(
        startupPairingCode: code,
        startupDeviceName: name,
        onStatus: (message) {
          if (mounted) status.value = message;
        },
      );

  Future<void> repairPairing(BuildContext context) async {
    final code = TextEditingController();
    final name = TextEditingController(text: '我的设备');
    try {
      final dialog = DialogRoute<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('重新连接学习空间'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('在另一台已配对设备上生成配对码。本机记录与设备身份将保留。'),
              const SizedBox(height: 16),
              TextField(
                controller: code,
                autofocus: true,
                autocorrect: false,
                decoration: const InputDecoration(labelText: '配对码或配对链接'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: name,
                decoration: const InputDecoration(labelText: '本设备名称'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                if (code.text.trim().isNotEmpty) {
                  Navigator.pop(dialogContext, true);
                }
              },
              child: const Text('配对并重试'),
            ),
          ],
        ),
      );
      final accepted = await Navigator.of(context).push(dialog);
      await dialog.completed;
      if (accepted == true && mounted) {
        final value = code.text.trim(), deviceName = name.text.trim();
        setState(() {
          opening = open(code: value, name: deviceName);
        });
      }
    } finally {
      code.dispose();
      name.dispose();
    }
  }

  @override
  void initState() {
    super.initState();
    opening = open();
  }

  @override
  void dispose() {
    status.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<AppController>(
    future: opening,
    builder: (context, state) {
      if (state.hasData) return ShiciApp(app: state.data!);
      final failed =
          state.connectionState == ConnectionState.done && state.hasError;
      return MaterialApp(
        title: '拾词',
        locale: const Locale('zh', 'CN'),
        supportedLocales: const [Locale('zh', 'CN')],
        localizationsDelegates: shiciLocalizations,
        debugShowCheckedModeBanner: false,
        theme: shiciTheme(Brightness.light),
        darkTheme: shiciTheme(Brightness.dark),
        home: Scaffold(
          body: SafeArea(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(28),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      failed ? '拾词启动遇到问题' : '拾词',
                      style: const TextStyle(fontSize: 30),
                    ),
                    const SizedBox(height: 24),
                    if (failed) ...[
                      Text(
                        userFacingError(
                          state.error is StartupIdentityRecoveryException
                              ? (state.error
                                        as StartupIdentityRecoveryException)
                                    .cause
                              : state.error,
                          fallback: '无法完成启动，请重试。',
                        ),
                      ),
                      const SizedBox(height: 18),
                      const Text('学习数据库保留，可重新尝试打开。'),
                      const SizedBox(height: 18),
                      Builder(
                        builder: (context) => Wrap(
                          spacing: 12,
                          children: [
                            FilledButton(
                              onPressed: () => setState(() {
                                opening = open();
                              }),
                              child: const Text('重试'),
                            ),
                            if (state.error is StartupIdentityRecoveryException)
                              OutlinedButton(
                                onPressed: () => repairPairing(context),
                                child: const Text('重新配对'),
                              ),
                          ],
                        ),
                      ),
                    ] else ...[
                      const LinearProgressIndicator(),
                      const SizedBox(height: 18),
                      ValueListenableBuilder(
                        valueListenable: status,
                        builder: (_, message, _) => Text(message),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
