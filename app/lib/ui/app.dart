import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app_controller.dart';
import '../data/repository.dart'
    show
        BlindAssessmentCapacityException,
        StudyEntryState,
        SessionChangedException,
        RepoWriteInProgressException;
import '../domain/learning_engine.dart';
import '../domain/models.dart';
import '../platform/file_export.dart';
import '../platform/file_import.dart';
import '../runtime_mode.dart';
import '../sync/pairing_link.dart';
import '../sync/sync_service.dart';
import 'sync_connection.dart';

const shiciLocalizations = [
  GlobalMaterialLocalizations.delegate,
  GlobalWidgetsLocalizations.delegate,
  GlobalCupertinoLocalizations.delegate,
];

ThemeData shiciTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final scheme = ColorScheme.fromSeed(
    seedColor: const Color(0xff7d6b9e),
    brightness: brightness,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: dark
        ? const Color(0xff24212e)
        : const Color(0xfff3f1f7),
    cardTheme: CardThemeData(
      color: dark ? const Color(0xff302c3b) : Colors.white,
      elevation: 0,
      margin: const EdgeInsets.only(bottom: 16),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
    ),
    appBarTheme: AppBarTheme(
      centerTitle: false,
      backgroundColor: Colors.transparent,
      elevation: 0,
      systemOverlayStyle: dark
          ? SystemUiOverlayStyle.light
          : SystemUiOverlayStyle.dark,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: scheme.surfaceContainerLow,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: BorderSide.none,
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(48, 50),
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
    ),
    textTheme: Typography.material2021().black
        .apply(bodyColor: scheme.onSurface, displayColor: scheme.onSurface)
        .copyWith(
          bodyMedium: TextStyle(
            fontSize: 16,
            height: 1.5,
            color: scheme.onSurface,
          ),
        ),
  );
}

class ShiciApp extends StatefulWidget {
  final AppController app;
  const ShiciApp({super.key, required this.app});
  @override
  State<ShiciApp> createState() => _ShiciAppState();
}

class _ShiciAppState extends State<ShiciApp> with WidgetsBindingObserver {
  static const _pairingLinks = MethodChannel('dev.shici.app/pairing');
  bool _handlingPairingLink = false;
  final homeKey = GlobalKey<_HomeScreenState>();
  late final ThemeData lightTheme = shiciTheme(Brightness.light);
  late final ThemeData darkTheme = shiciTheme(Brightness.dark);
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isAndroid) {
      _pairingLinks.setMethodCallHandler((call) async {
        if (call.method == 'pairingLinkReceived') await _openPairingLink();
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        widget.app.firstFrameReady();
        if (Platform.isAndroid) unawaited(_openPairingLink());
      }
    });
  }

  Future<void> _openPairingLink() async {
    final context = homeKey.currentContext;
    if (_handlingPairingLink || context == null || !context.mounted) return;
    _handlingPairingLink = true;
    try {
      final link = await _pairingLinks.invokeMethod<String>('takePairingLink');
      if (link == null || !context.mounted) return;
      final operation = await showSyncConnection(
        context,
        widget.app.sync,
        widget.app.repo.deviceId,
        link: link,
      );
      if (operation != null && context.mounted) {
        await runAction(context, operation, success: '设备已连接，历史记录正在同步');
      }
    } finally {
      _handlingPairingLink = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    widget.app.setForeground(state == AppLifecycleState.resumed);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (Platform.isAndroid) _pairingLinks.setMethodCallHandler(null);
    widget.app.setForeground(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.app,
    child: HomeScreen(key: homeKey, app: widget.app),
    builder: (_, child) {
      final mode = widget.app.repo.localSettings['theme'];
      return MaterialApp(
        title: appTitle,
        locale: const Locale('zh', 'CN'),
        supportedLocales: const [Locale('zh', 'CN')],
        localizationsDelegates: shiciLocalizations,
        debugShowCheckedModeBanner: false,
        builder: (context, page) => Stack(
          children: [
            AbsorbPointer(
              absorbing: widget.app.repo.isWriting,
              child: ExcludeFocus(
                // Searching only updates an in-memory query. A background
                // backup must not close its IME and discard composed Chinese.
                // Mutating routes retain the normal write focus barrier.
                excluding:
                    widget.app.repo.isWriting &&
                    homeKey.currentState?.isLibrarySearchFocused != true,
                child: page ?? const SizedBox.shrink(),
              ),
            ),
            if (widget.app.repo.isWriting) ...[
              const Positioned.fill(
                child: ModalBarrier(dismissible: false, color: Colors.black38),
              ),
              const Positioned.fill(
                child: Center(
                  child: Card(
                    child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircularProgressIndicator(),
                          SizedBox(height: 16),
                          Text('正在完成数据更新…'),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
        theme: lightTheme,
        darkTheme: darkTheme,
        themeMode: mode == 'light'
            ? ThemeMode.light
            : mode == 'dark'
            ? ThemeMode.dark
            : ThemeMode.system,
        home: child,
      );
    },
  );
}

/// Keep the last rendered learning page while its replacement is prepared.
/// A rebuild must never turn a cold history projection into synchronous UI work.
class PreparedLearningView extends StatefulWidget {
  final AppController app;
  final WidgetBuilder builder;
  final bool busy;
  final Object? viewKey;
  final bool readyWithoutProjection;
  const PreparedLearningView({
    super.key,
    required this.app,
    required this.builder,
    this.busy = false,
    this.viewKey,
    this.readyWithoutProjection = false,
  });

  @override
  State<PreparedLearningView> createState() => _PreparedLearningViewState();
}

class _PreparedLearningViewState extends State<PreparedLearningView> {
  Widget? readyPage;
  Object? readyViewKey;
  bool requested = false;

  void requestPreparation() {
    if (requested || widget.app.learningViewError != null) return;
    requested = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        await widget.app.ensureLearningView();
      } catch (_) {
        // The controller retains the error. The page offers an explicit retry.
      } finally {
        requested = false;
        if (mounted) setState(() {});
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final failed =
        app.learningViewError != null && !widget.readyWithoutProjection;
    final blocked =
        failed ||
        widget.busy ||
        (!widget.readyWithoutProjection &&
            (app.learningViewPreparing || !app.repo.learningViewIsCurrent));
    if (!blocked && !failed) {
      if (readyPage == null ||
          widget.viewKey == null ||
          readyViewKey != widget.viewKey) {
        readyPage = widget.builder(context);
        readyViewKey = widget.viewKey;
      }
    } else if (!widget.busy && !failed) {
      requestPreparation();
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        AbsorbPointer(
          absorbing: blocked || failed,
          child: ExcludeFocus(
            excluding: blocked || failed,
            child: readyPage ?? const SizedBox.expand(),
          ),
        ),
        if (failed)
          ColoredBox(
            color: Theme.of(context).colorScheme.surface.withValues(alpha: .94),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('学习记录暂未整理完成，原记录已保留。'),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: () => runAction(context, () async {
                      await app.ensureLearningView();
                    }),
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          )
        else if (blocked)
          if (readyPage == null)
            const Center(child: CircularProgressIndicator())
          else
            const Align(
              alignment: Alignment.topCenter,
              child: LinearProgressIndicator(),
            ),
      ],
    );
  }
}

Future<void> runAction(
  BuildContext context,
  FutureOr<void> Function() action, {
  String? success,
}) async {
  try {
    await action();
    if (context.mounted && success != null) message(context, success);
  } catch (e) {
    if (context.mounted) {
      message(context, userFacingError(e));
    }
  }
}

Future<void> _withStudyInteraction(
  AppController app,
  Future<void> Function() action,
) async {
  // Take the lease before entry preparation can yield to a ready backup.
  // Awaiting navigation keeps it through dialogs and the whole study route.
  final release = app.beginStudyInteraction();
  try {
    await action();
  } finally {
    release();
  }
}

String userFacingError(Object? error, {String fallback = '操作未完成，请重试。'}) {
  if (error is SyncApiException) {
    if (error.status == 401) return '设备尚未配对或授权已失效，请重新配对。';
    if (error.status == 426) return '请更新应用后再同步，本地学习仍可继续。';
    return switch (error.code) {
      'invalid_pairing_code' ||
      'pairing_unavailable' => '配对码无效或已过期，请在已配对设备上重新生成。',
      'pairing_rate_limited' => '操作过于频繁，请稍后重试。',
      'pairing_recovery_unsupported' => '同步服务尚未更新，配对码未被使用，请稍后重试。',
      'events_not_synced' => '记录尚未上传完成，请先同步后重试。',
      'generation_conflict' => '其他设备已更新恢复分支，请先同步再确认。',
      _ => '同步未完成，请稍后重试；学习记录保留在本机。',
    };
  }
  if (error is SocketException || error is TimeoutException) {
    return '连接未完成，请检查网络后重试。';
  }
  if (error is HandshakeException) return '无法建立安全连接，请检查网络后重试。';
  if (error is FileSystemException) return '无法读写文件，请检查保存位置及剩余空间。';
  final detail = error.toString().replaceFirst(
    RegExp(
      r'^(StateError|Bad state|FormatException|Invalid argument\(s\)):\s*',
    ),
    '',
  );
  return RegExp(r'[\u3400-\u9fff]').hasMatch(detail) ? detail : fallback;
}

void message(BuildContext context, String text) =>
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
Future<bool> confirm(
  BuildContext context,
  String title,
  String text, {
  String action = '确认',
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: Text(text),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: Text(action),
          ),
        ],
      ),
    ) ??
    false;
String dateLabel(DateTime time) {
  final t = time.toLocal();
  return '${t.month}/${t.day} ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
}

Widget panel(List<Widget> children) => Card(
  child: Padding(
    padding: const EdgeInsets.all(22),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    ),
  ),
);
Widget titleLine(String title, {String? subtitle}) => Padding(
  padding: const EdgeInsets.only(bottom: 16),
  child: Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        title,
        style: const TextStyle(fontSize: 23, fontWeight: FontWeight.w600),
      ),
      if (subtitle != null)
        Padding(padding: const EdgeInsets.only(top: 6), child: Text(subtitle)),
    ],
  ),
);
Widget metric(String value, String label) => Column(
  crossAxisAlignment: CrossAxisAlignment.start,
  children: [
    Text(
      value,
      style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w600),
    ),
    const SizedBox(height: 4),
    Text(label),
  ],
);

bool matchesHomeStudyMode(StudySession group, String mode) => mode == 'today'
    ? group.matchesStudyMode('new') || group.matchesStudyMode('review')
    : group.matchesStudyMode(mode);

Future<StudySession?> chooseUnfinishedGroup(
  BuildContext context,
  AppController app, {
  bool blindOnly = false,
  String? mode,
  String? senseId,
}) async {
  final groups = app.repo
      .unfinishedSessions()
      .where((group) => !blindOnly || group.blindTest)
      .where((group) => mode == null || matchesHomeStudyMode(group, mode))
      .where((group) => senseId == null || group.senseIds.contains(senseId))
      .toList();
  if (groups.isEmpty) return null;
  if (groups.length == 1) {
    final active = app.repo.loadSession();
    return active?.id == groups.single.id
        ? active
        : app.repo.resumeSession(groups.single.id);
  }
  final selected = await showDialog<String>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: const Text('继续哪个小组'),
      content: SizedBox(
        width: 480,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 420),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final group in groups)
                  ListTile(
                    key: ValueKey('unfinished-${group.id}'),
                    title: Text(
                      group.blindTest
                          ? '词汇盲测'
                          : group.senseIds
                                .map(
                                  (id) =>
                                      app.repo.sessionSenseLemma(group, id) ??
                                      '已修订词条',
                                )
                                .toSet()
                                .join('、'),
                    ),
                    subtitle: Text(
                      group.blindTest
                          ? '${group.learningDay} · 已答 ${group.attempts.length} 题'
                          : '${group.learningDay} · ${group.stage == SessionStage.teaching ? '学习 ${group.lessonIndex + 1}/${group.lessonSenseIds.length}' : '${group.stage == SessionStage.feedback
                                      ? '作答反馈'
                                      : group.targetDisclosed
                                      ? '练习'
                                      : '检验'} ${group.index + 1}/${group.questions.length}'}',
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.pop(dialog, group.id),
                  ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialog),
          child: const Text('取消'),
        ),
      ],
    ),
  );
  return selected == null ? null : app.repo.resumeSession(selected);
}

Future<StudySession?> createBlindSessionWithCapacityChoice(
  BuildContext context,
  AppController app,
) async {
  if (!await app.ensureLearningView() || !context.mounted) return null;
  try {
    final session = app.repo.createBlindTestSession();
    if (session == null && context.mounted) {
      message(context, '暂时没有足够的可用混合题目，可先学习或复习。');
    }
    return session;
  } on BlindAssessmentCapacityException {
    if (context.mounted) {
      message(context, '今日已达到1000个义项任务上限，已开始的任务会保留，可明日再测。');
    }
    return null;
  }
}

class HomeScreen extends StatefulWidget {
  final AppController app;
  const HomeScreen({super.key, required this.app});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int page = 0;
  String query = '';
  bool startingStudy = false;
  final searchController = TextEditingController();
  final searchFocus = FocusNode();
  final libraryScrollController = ScrollController();
  List<WordEntry>? librarySourceWords;
  List<WordEntry> libraryResults = const [];
  String? libraryResultsQuery;
  final List<String> libraryVisibleWords = [];
  bool libraryExposureScheduled = false;
  AppController get app => widget.app;
  bool get isLibrarySearchFocused => page == 1 && searchFocus.hasFocus;
  @override
  void initState() {
    super.initState();
    searchController.addListener(libraryTextChanged);
  }

  void libraryTextChanged() {
    final editing = searchController.value;
    // Candidate composition is not a committed query. Scanning the whole
    // dictionary for every intermediate pinyin syllable wastes input frames.
    // A controller listener also catches commits which only change composing.
    if (editing.composing.isValid && !editing.composing.isCollapsed) return;
    libraryQueryChanged(editing.text);
  }

  @override
  void dispose() {
    searchController.dispose();
    searchFocus.dispose();
    libraryScrollController.dispose();
    super.dispose();
  }

  void libraryQueryChanged(String value) {
    if (query == value) return;
    if (libraryScrollController.hasClients) {
      libraryScrollController.jumpTo(0);
    }
    setState(() => query = value);
  }

  void libraryWordBecameVisible(String wordId) {
    libraryVisibleWords.add(wordId);
    if (libraryExposureScheduled) return;
    libraryExposureScheduled = true;
    // All visible rows in this frame keep their individual exposure facts,
    // but commit together after the frame rather than blocking it per row.
    scheduleMicrotask(() {
      libraryExposureScheduled = false;
      final visible = List<String>.of(libraryVisibleWords);
      libraryVisibleWords.clear();
      if (mounted && visible.isNotEmpty) {
        app.recordVisibleWordExposures(visible);
      }
    });
  }

  Future<void> runStudyStart(Future<void> Function() action) async {
    if (startingStudy) return;
    startingStudy = true;
    try {
      await _withStudyInteraction(app, () => runAction(context, action));
    } finally {
      startingStudy = false;
    }
  }

  Future<void> start({
    String mode = 'today',
    String? sense,
    bool direct = false,
    bool extra = false,
  }) async {
    String? redirect;
    await runStudyStart(() async {
      if (!await app.ensureLearningView() || !mounted) return;
      StudySession? session;
      final unfinished = app.repo
          .unfinishedSessions()
          .where((group) => sense != null || matchesHomeStudyMode(group, mode))
          .toList();
      final matchingGroup =
          sense != null &&
          unfinished.any(
            (group) => !group.blindTest && group.senseIds.contains(sense),
          );
      if (sense != null && unfinished.isNotEmpty && !matchingGroup) {
        final continueOld = await confirm(
          context,
          '有未完成的小组',
          '保留当前小组并继续学习。完成后可开始这个词。',
          action: '继续小组',
        );
        if (!continueOld) return;
      }
      if (unfinished.isNotEmpty) {
        if (!mounted) return;
        session = await chooseUnfinishedGroup(
          context,
          app,
          mode: sense == null ? mode : null,
          senseId: matchingGroup ? sense : null,
        );
        if (session == null) return;
      }
      if (session == null) {
        if (mode == 'practice') {
          if (mounted) message(context, '当前没有未完练习。');
          return;
        }
        if (!await app.ensureLearningView() || !mounted) return;
        if (sense != null) {
          app.repo.prioritizeSense(sense, extra: extra, directTest: direct);
        }
        var selectedMode = mode;
        if (sense == null && mode == 'today') {
          final learning = app.repo.studyEntryState(
            mode: 'new',
            allowExhausted: extra,
          );
          final review = app.repo.studyEntryState(
            mode: 'review',
            allowExhausted: extra,
          );
          selectedMode = learning.canStart
              ? 'new'
              : review.canStart
              ? 'review'
              : 'new';
        }
        session = app.repo.createSession(
          mode: selectedMode,
          senseId: sense,
          directTest: direct,
          extra: extra,
        );
      }
      app.saved();
      if (!await app.ensureLearningView() || !mounted) return;
      if (session == null) {
        if (app.repo.todayTasks().length >= DailyStudyLimits.maxTotal) {
          if (mounted) message(context, '今日已达到1000个义项任务上限，可继续已有任务。');
          return;
        }
        if (mounted) redirect = await explainUnavailableEntry(mode);
        return;
      }
      if (mounted) {
        await Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => StudyScreen(app: app, session: session!),
          ),
        );
      }
      if (mounted) setState(() {});
    });
    if (!mounted || redirect == null) return;
    if (redirect == 'library') {
      setState(() => page = 1);
    } else if (redirect == 'blind') {
      await startBlindTest();
    } else {
      final parts = redirect!.split(':');
      await start(mode: parts.first, extra: parts.length > 1);
    }
  }

  Future<String?> explainUnavailableEntry(String mode) {
    final learning = app.repo.studyEntryState(mode: 'new');
    final review = app.repo.studyEntryState(mode: 'review');
    final states = mode == 'today'
        ? [learning, review]
        : [mode == 'review' ? review : learning];
    final remaining = states.fold<int>(0, (n, s) => n + s.remaining);
    final unfinished = app.repo.unfinishedSessions();
    final retryLearning =
        learning.remaining > 0 &&
        !learning.canStart &&
        app.repo.studyEntryState(mode: 'new', allowExhausted: true).canStart;
    final retryReview =
        review.remaining > 0 &&
        !review.canStart &&
        app.repo.studyEntryState(mode: 'review', allowExhausted: true).canStart;
    String countReason(int Function(StudyEntryState) count, String reason) {
      final total = states.fold<int>(0, (n, s) => n + count(s));
      return total > 0 ? '$total 项$reason' : '';
    }

    final reasons = [
      countReason((s) => s.inProgress, '在未完成的小组中，请继续对应小组。'),
      countReason((s) => s.retryLimited, '已达到今天的自动复测上限，可主动再做已有任务或明日继续。'),
      countReason((s) => s.noQuestions, '当前没有可用的新题，未完成任务仍会保留。'),
      countReason((s) => s.notDue, '尚未到复习时间。'),
    ]..removeWhere((text) => text.isEmpty);
    final heading = remaining > 0
        ? '还有 $remaining 项未完成'
        : mode == 'review'
        ? '当前没有待复习任务'
        : mode == 'new'
        ? '当前没有待学习任务'
        : app.repo.todayTasks().isEmpty
        ? '今日暂无安排'
        : '今日任务已完成';
    return showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(heading),
        content: Text(
          reasons.isEmpty
              ? remaining > 0
                    ? '这些任务暂未能组题，仍保留在今日安排中。可以先查阅词条。'
                    : '可从下方选择其他学习入口。'
              : reasons.join('\n'),
        ),
        actions: [
          if (mode != 'new' && learning.canStart)
            TextButton(
              onPressed: () => Navigator.pop(c, 'new'),
              child: const Text('开始待学习任务'),
            ),
          if (mode != 'review' && review.canStart)
            TextButton(
              onPressed: () => Navigator.pop(c, 'review'),
              child: const Text('开始待复习任务'),
            ),
          if (unfinished.any((group) => group.matchesStudyMode('practice')))
            TextButton(
              onPressed: () => Navigator.pop(c, 'practice'),
              child: const Text('继续练习'),
            ),
          if (unfinished.any((group) => group.blindTest))
            TextButton(
              onPressed: () => Navigator.pop(c, 'blind'),
              child: const Text('继续词汇盲测'),
            ),
          if (retryReview && mode != 'new')
            TextButton(
              onPressed: () => Navigator.pop(c, 'review:retry'),
              child: const Text('继续已有复习任务'),
            ),
          if (retryLearning && mode != 'review')
            TextButton(
              onPressed: () => Navigator.pop(c, 'new:retry'),
              child: const Text('继续已有学习任务'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(c, 'library'),
            child: const Text('去词库'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> startBlindTest() async {
    await runStudyStart(() async {
      if (!await app.ensureLearningView() || !mounted) return;
      final unfinished = app.repo
          .unfinishedSessions()
          .where((group) => group.blindTest)
          .toList();
      final session = unfinished.isEmpty
          ? await createBlindSessionWithCapacityChoice(context, app)
          : await chooseUnfinishedGroup(context, app, blindOnly: true);
      if (session == null) {
        return;
      }
      app.saved();
      if (!await app.ensureLearningView() || !mounted) return;
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => StudyScreen(app: app, session: session),
        ),
      );
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: app,
    builder: (_, child) {
      final wide = MediaQuery.sizeOf(context).width >= 820;
      final viewKey = (
        app.repo,
        page,
        app.repo.viewRevision,
        app.repo.learningDay,
      );
      final body = switch (page) {
        1 => library(),
        2 => PreparedLearningView(
          app: app,
          viewKey: viewKey,
          builder: (_) => stats(),
        ),
        3 => SettingsScreen(app: app, embedded: true),
        _ => PreparedLearningView(
          app: app,
          viewKey: viewKey,
          builder: (_) => home(),
        ),
      };
      return Scaffold(
        appBar: AppBar(
          title: const Text(
            appTitle,
            style: TextStyle(fontWeight: FontWeight.w600),
          ),
          actions: [
            ListenableBuilder(
              listenable: app.sync,
              builder: (_, _) => IconButton(
                tooltip: '同步',
                onPressed: () =>
                    runAction(context, () => app.sync.syncNow(force: true)),
                icon: Icon(
                  app.sync.syncing ? Icons.sync : Icons.cloud_outlined,
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
        ),
        body: wide
            ? Row(
                children: [
                  NavigationRail(
                    selectedIndex: page,
                    labelType: NavigationRailLabelType.all,
                    onDestinationSelected: (i) => setState(() => page = i),
                    destinations: const [
                      NavigationRailDestination(
                        icon: Icon(Icons.home_outlined),
                        label: Text('学习'),
                      ),
                      NavigationRailDestination(
                        icon: Icon(Icons.menu_book_outlined),
                        label: Text('词库'),
                      ),
                      NavigationRailDestination(
                        icon: Icon(Icons.insights_outlined),
                        label: Text('回顾'),
                      ),
                      NavigationRailDestination(
                        icon: Icon(Icons.tune_outlined),
                        label: Text('设置'),
                      ),
                    ],
                  ),
                  Expanded(child: body),
                ],
              )
            : body,
        bottomNavigationBar: wide
            ? null
            : NavigationBar(
                selectedIndex: page,
                onDestinationSelected: (i) => setState(() => page = i),
                destinations: const [
                  NavigationDestination(
                    icon: Icon(Icons.home_outlined),
                    label: '学习',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.menu_book_outlined),
                    label: '词库',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.insights_outlined),
                    label: '回顾',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.tune_outlined),
                    label: '设置',
                  ),
                ],
              ),
      );
    },
  );
  Widget scroll(List<Widget> children) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 1000),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: children,
      ),
    ),
  );
  Widget home() {
    if (app.repo.pendingPairingGeneration != null) {
      return scroll([
        titleLine('正在接收已有学习进度'),
        panel([
          const Text('接收完成后即可学习，避免重复学习已经掌握的词。现在可以先查阅词库。'),
          const SizedBox(height: 12),
          ListenableBuilder(
            listenable: app.sync,
            builder: (_, _) => Text(app.sync.statusText),
          ),
          const SizedBox(height: 12),
          TextButton(
            onPressed: () =>
                runAction(context, () => app.sync.syncNow(force: true)),
            child: const Text('继续同步'),
          ),
        ]),
      ]);
    }
    final snapshot = app.repo.homeSnapshot();
    final s = snapshot.stats;
    final unfinished = snapshot.unfinished;
    final learningGroups = unfinished
        .where((group) => matchesHomeStudyMode(group, 'today'))
        .toList();
    final learningEntry = snapshot.learningEntry;
    final reviewEntry = snapshot.reviewEntry;
    final remaining = learningEntry.remaining + reviewEntry.remaining;
    final hiddenBlindSenses = unfinished
        .where((group) => group.blindTest)
        .expand((group) => group.senseIds)
        .toSet();
    final tasks = snapshot.tasks
        .where((task) => !hiddenBlindSenses.contains(task.senseId))
        .toList();
    final completedTasks = tasks.where((task) => task.completed).toList();
    final pendingReviewTasks = tasks
        .where(
          (task) =>
              !task.completed &&
              (task.kind == 'review' ||
                  app.repo.progress(task.senseId).initiallyComplete),
        )
        .length;
    final anonymousTasks =
        tasks.length - completedTasks.length - pendingReviewTasks;
    final blindPanel = panel([
      titleLine('先测已会词', subtitle: '从整个词库混合出题，通过的义项直接进入复习。'),
      const SizedBox(height: 12),
      FilledButton.tonal(
        onPressed: startBlindTest,
        child: Text(hiddenBlindSenses.isEmpty ? '开始词汇盲测' : '继续词汇盲测'),
      ),
    ]);
    return scroll([
      titleLine(
        learningGroups.isEmpty ? '今日学习' : '接着上次的位置',
        subtitle: '学习日 ${snapshot.learningDay}',
      ),
      if (!unfinished.any((group) => !group.blindTest)) blindPanel,
      panel([
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            metric('${s.completedTasks}/${s.todayTasks}', '今日义项任务'),
            metric('${s.todayAnswers}', '今日答题次数'),
          ],
        ),
        const SizedBox(height: 22),
        LinearProgressIndicator(
          value: s.todayTasks == 0 ? 0 : s.completedTasks / s.todayTasks,
        ),
        const SizedBox(height: 20),
        Text(
          '新学 ${s.newTasks}  ·  复习 ${s.reviewTasks}  ·  确认已会 ${s.confirmedKnownTasks}'
          '${s.pendingKnownTasks > 0 ? '  ·  待测 ${s.pendingKnownTasks}' : ''}',
        ),
        const SizedBox(height: 24),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            onPressed: learningGroups.isEmpty && remaining == 0
                ? null
                : () => start(),
            icon: Icon(
              learningGroups.isEmpty
                  ? Icons.play_arrow_rounded
                  : Icons.arrow_forward_rounded,
            ),
            label: Text(
              learningGroups.isEmpty
                  ? remaining == 0
                        ? s.todayTasks == 0
                              ? '今日暂无安排'
                              : '今日任务已完成'
                        : learningEntry.canStart
                        ? '开始一组学习'
                        : reviewEntry.canStart
                        ? '开始一组复习'
                        : '查看未完成任务'
                  : learningGroups.length == 1
                  ? '继续未完小组'
                  : '继续未完小组（${learningGroups.length}）',
            ),
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            TextButton(
              onPressed: () => start(mode: 'review'),
              child: const Text('复习'),
            ),
            if (unfinished.any((group) => group.matchesStudyMode('practice')))
              TextButton(
                onPressed: () => start(mode: 'practice'),
                child: const Text('继续练习'),
              ),
            TextButton(
              onPressed: () => start(extra: remaining == 0),
              child: const Text('主动继续'),
            ),
            TextButton(onPressed: dailyLimits, child: const Text('调整今日量')),
          ],
        ),
      ]),
      if (unfinished.any((group) => !group.blindTest)) blindPanel,
      ListenableBuilder(
        listenable: app.sync,
        builder: (_, _) => panel([
          Row(
            children: [
              Icon(
                app.sync.paired
                    ? Icons.cloud_done_outlined
                    : Icons.cloud_off_outlined,
                size: 19,
              ),
              const SizedBox(width: 10),
              Expanded(child: Text(app.sync.statusText)),
            ],
          ),
          const SizedBox(height: 8),
          Text('本地已保存 · 待上传 ${app.repo.pendingCount} 条'),
          if (app.sync.lastSync != null)
            Text('最近同步 ${dateLabel(app.sync.lastSync!)}'),
          if (app.repo.pendingRemoteGeneration != null)
            const Text('本机尚未接入云端当前学习进度，请到设置处理。'),
        ]),
      ),
      titleLine('今日安排', subtitle: '同一义项的三关和重试合为一个任务'),
      if (tasks.isNotEmpty)
        Card(
          child: Column(
            children: [
              todayTaskEntry('待学习或确认', anonymousTasks, 'new'),
              todayTaskEntry('待复习', pendingReviewTasks, 'review'),
              todayTaskEntry('查看已完成任务', completedTasks.length, 'completed'),
            ],
          ),
        ),
      if (tasks.isEmpty && hiddenBlindSenses.isEmpty)
        panel([const Text('今日没有安排。可调整每日量或在词库选择急需的词。')]),
    ]);
  }

  Widget todayTaskEntry(String label, int count, String filter) => ListTile(
    key: ValueKey('today-task-entry-$filter'),
    title: Text(filter == 'completed' ? label : '$label $count 项'),
    subtitle: Text('$count 个义项 · 查看内容'),
    trailing: const Icon(Icons.chevron_right),
    onTap: () => Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _TodayTaskListPage(
          app: app,
          filter: filter,
          title: label,
          onStudy: (task) => start(sense: task.senseId),
        ),
      ),
    ),
  );

  Future<void> dailyLimits() async {
    final limits = DailyStudyLimits.fromSettings(app.repo.sharedSettings);
    final newInput = TextEditingController(text: '${limits.newLimit}');
    final reviewInput = TextEditingController(text: '${limits.reviewLimit}');
    var saving = false;
    final route = DialogRoute<void>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (c, state) {
          final newLimit = int.tryParse(newInput.text);
          final reviewLimit = int.tryParse(reviewInput.text);
          final valid =
              newLimit != null &&
              reviewLimit != null &&
              DailyStudyLimits.isValid(newLimit, reviewLimit);
          final total = newLimit == null || reviewLimit == null
              ? null
              : newLimit + reviewLimit;
          return AlertDialog(
            title: const Text('每日义项任务量'),
            content: SizedBox(
              width: 360,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      key: const ValueKey('daily-new-limit'),
                      controller: newInput,
                      enabled: !saving,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: const InputDecoration(labelText: '新学义项'),
                      onChanged: (_) => state(() {}),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      key: const ValueKey('daily-review-limit'),
                      controller: reviewInput,
                      enabled: !saving,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: const InputDecoration(labelText: '复习义项'),
                      onChanged: (_) => state(() {}),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      total == null
                          ? '请填写两个非负整数。'
                          : '每日合计 $total / ${DailyStudyLimits.maxTotal} 个义项',
                      key: const ValueKey('daily-limit-total'),
                      style: valid
                          ? null
                          : TextStyle(color: Theme.of(c).colorScheme.error),
                    ),
                    if (total != null && !valid) const Text('新学和复习合计不能超过1000。'),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      children: [
                        for (final value in [
                          DailyStudyLimits.defaultPerKind,
                          300,
                          500,
                        ])
                          ActionChip(
                            label: Text('各$value'),
                            onPressed: saving
                                ? null
                                : () => state(() {
                                    newInput.text = '$value';
                                    reviewInput.text = '$value';
                                  }),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    const Text('已开始的任务保留；未完成不强制累加到明天。'),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: saving ? null : () => Navigator.pop(c),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const ValueKey('save-daily-limits'),
                onPressed: !valid || saving
                    ? null
                    : () async {
                        state(() => saving = true);
                        await runAction(context, () async {
                          app.repo.setDailyLimits(newLimit, reviewLimit);
                          app.saved();
                          if (!await app.ensureLearningView()) return;
                          app.repo.ensureTodayPlan();
                          app.saved();
                          if (c.mounted) Navigator.pop(c);
                        });
                        if (c.mounted) state(() => saving = false);
                      },
                child: Text(saving ? '正在保存…' : '保存'),
              ),
            ],
          );
        },
      ),
    );
    try {
      await Navigator.of(context).push(route);
    } finally {
      await route.completed;
      newInput.dispose();
      reviewInput.dispose();
    }
  }

  Widget library() {
    final source = app.repo.words;
    if (!identical(librarySourceWords, source) ||
        libraryResultsQuery != query) {
      librarySourceWords = source;
      libraryResultsQuery = query;
      libraryResults = app.repo.searchWords(query);
    }
    final words = libraryResults;
    final scaler = MediaQuery.textScalerOf(context);
    // Every preview has one headword and at most two summary lines. An extent
    // avoids measuring variable cards during long flings; scaling still leaves
    // space for the same text rather than clipping larger system fonts.
    final rowExtent = max(
      112.0,
      scaler.scale(21) * 1.25 + scaler.scale(14) * 1.35 * 2 + 44,
    ).ceilToDouble();
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1000),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
              child: titleLine(
                '词库',
                subtitle: '${source.length} 个不同词 · 词条资料离线查阅',
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: TextField(
                controller: searchController,
                focusNode: searchFocus,
                key: const ValueKey('library-search'),
                keyboardType: TextInputType.text,
                autocorrect: false,
                // Android otherwise requests VISIBLE_PASSWORD, preventing
                // some keyboards from offering Chinese composition.
                enableSuggestions: true,
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search),
                  hintText: '搜索英文或中文含义',
                  suffixIcon: searchController.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清空搜索',
                          onPressed: () {
                            searchController.clear();
                            libraryQueryChanged('');
                          },
                          icon: const Icon(Icons.close),
                        ),
                ),
              ),
            ),
            const SizedBox(height: 18),
            if (words.isEmpty)
              const Padding(
                padding: EdgeInsets.all(20),
                child: Text('没有找到匹配词条。'),
              ),
            Expanded(
              child: ListView.builder(
                key: const PageStorageKey('library-list'),
                controller: libraryScrollController,
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
                itemExtent: rowExtent,
                itemCount: words.length,
                itemBuilder: (context, index) {
                  final w = words[index];
                  return _VisibleWordExposure(
                    key: ValueKey('library-$query-${w.id}'),
                    app: app,
                    wordId: w.id,
                    onVisible: libraryWordBecameVisible,
                    child: Card(
                      child: ListTile(
                        isThreeLine: true,
                        title: Text(
                          w.lemma,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 21, height: 1.25),
                        ),
                        subtitle: Text(
                          w.senses.firstOrNull?.definitionZh ?? '',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 14, height: 1.35),
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () async {
                          await Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => WordScreen(app: app, word: w),
                            ),
                          );
                          if (mounted) setState(() {});
                        },
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget stats() {
    final s = app.repo.stats();
    final headers = <Widget>[
      titleLine('回顾', subtitle: '累计作答与当前待复核'),
      panel([
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            metric('${s.verifiedWords}', '已验证不同词'),
            metric('${s.totalWords}', '词库不同词'),
          ],
        ),
        const SizedBox(height: 18),
        const Text('至少一个义项有有效的三维通过记录。同词只计一次；之后答错不扣减，题目纠错后可能需要重新核验。'),
      ]),
      const Text('累计作答包含重试。非独立作答中也可能有已确认错误。'),
      const SizedBox(height: 16),
      for (final kind in QuizKind.values)
        panel([
          titleLine(kindLabel(kind)),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              metric(
                '${s.dimensions[kind]![AnswerOutcome.independent]}',
                '独立作答',
              ),
              metric('${s.trueErrors[kind] ?? 0}', '已确认错误'),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            '非独立作答 ${s.dimensions[kind]![AnswerOutcome.hinted]} · 合理替代 ${s.dimensions[kind]![AnswerOutcome.alternative]} · 争议记录 ${s.dimensions[kind]![AnswerOutcome.disputed]}',
          ),
          const SizedBox(height: 6),
          Text(
            '累计作答 ${s.dimensions[kind]!.values.fold<int>(0, (a, b) => a + b)} 次',
          ),
        ]),
      Card(
        child: ListTile(
          key: const ValueKey('mistake-ranking-entry'),
          leading: const Icon(Icons.format_list_numbered),
          title: const Text('答错次数排行'),
          subtitle: Text(
            s.mistakeWords.isEmpty
                ? '暂无已确认的答错记录'
                : '${s.mistakeWords.length} 个词 · 查看义项并针对性学习',
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => _MistakeRankingPage(
                app: app,
                onStudy: (senseId) => start(sense: senseId, extra: true),
              ),
            ),
          ),
        ),
      ),
      titleLine(
        '薄弱与待复核',
        subtitle: '${s.pendingSenses} 个待复核义项，其中 ${s.weakSenses} 个薄弱义项',
      ),
    ];
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1000),
        child: ListView.builder(
          key: const PageStorageKey('review-list'),
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
          itemCount: headers.length + max(1, s.reviewSenses.length),
          itemBuilder: (context, index) {
            if (index < headers.length) return headers[index];
            if (s.reviewSenses.isEmpty) {
              return panel([const Text('当前没有待复核义项。')]);
            }
            final p = s.reviewSenses[index - headers.length];
            return Card(
              child: ListTile(
                key: ValueKey('review-sense-${p.senseId}'),
                title: Text(app.repo.word(p.wordId)?.lemma ?? p.wordId),
                subtitle: Text(
                  [
                    app.repo.sense(p.senseId)?.definitionZh ?? p.senseId,
                    if (p.weakKinds.isNotEmpty)
                      '答错待复核：${p.weakKinds.map(kindLabel).join('、')}',
                    if (p.pendingKinds.isNotEmpty)
                      '争议待复核：${p.pendingKinds.map(kindLabel).join('、')}',
                    if (p.requiresFullVerification) '内容修订后需完整复核',
                    if (s.comprehensiveReviewSenseIds.contains(p.senseId))
                      '需要三维全面复核',
                    if (p.weakKinds.isEmpty &&
                        p.pendingKinds.isEmpty &&
                        !p.requiresFullVerification &&
                        !s.comprehensiveReviewSenseIds.contains(p.senseId))
                      '记录待复核',
                  ].join('\n'),
                ),
                trailing: const Icon(Icons.arrow_forward),
                onTap: () => start(sense: p.senseId, extra: true),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Long plans and rankings build only visible rows. Word exposures in one
/// frame are saved together, just as they are in the library list.
class _PreparedWordListPage extends StatefulWidget {
  final AppController app;
  final String title;
  final Widget Function(BuildContext, ValueChanged<String>) builder;
  const _PreparedWordListPage({
    required this.app,
    required this.title,
    required this.builder,
  });
  @override
  State<_PreparedWordListPage> createState() => _PreparedWordListPageState();
}

class _PreparedWordListPageState extends State<_PreparedWordListPage> {
  final visibleWords = <String>[];
  bool exposureScheduled = false;

  void wordBecameVisible(String wordId) {
    visibleWords.add(wordId);
    if (exposureScheduled) return;
    exposureScheduled = true;
    scheduleMicrotask(() {
      exposureScheduled = false;
      final shown = List<String>.of(visibleWords);
      visibleWords.clear();
      if (mounted && shown.isNotEmpty) {
        widget.app.recordVisibleWordExposures(shown);
      }
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.title)),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1000),
        child: ListenableBuilder(
          listenable: widget.app,
          builder: (_, _) => PreparedLearningView(
            app: widget.app,
            viewKey: (
              widget.app.repo,
              widget.app.repo.viewRevision,
              widget.app.repo.learningDay,
            ),
            builder: (context) => widget.builder(context, wordBecameVisible),
          ),
        ),
      ),
    ),
  );
}

class _TodayTaskListPage extends StatelessWidget {
  final AppController app;
  final String filter, title;
  final Future<void> Function(TaskEntry) onStudy;
  const _TodayTaskListPage({
    required this.app,
    required this.filter,
    required this.title,
    required this.onStudy,
  });

  @override
  Widget build(BuildContext context) => _PreparedWordListPage(
    app: app,
    title: title,
    builder: (context, onVisible) {
      final hidden = app.repo
          .unfinishedSessions()
          .where((group) => group.blindTest)
          .expand((group) => group.senseIds)
          .toSet();
      final tasks = app.repo
          .todayTasks()
          .where((task) {
            if (hidden.contains(task.senseId)) return false;
            if (filter == 'completed') return task.completed;
            if (task.completed) return false;
            final review =
                task.kind == 'review' ||
                app.repo.progress(task.senseId).initiallyComplete;
            return filter == 'review' ? review : !review;
          })
          .toList(growable: false);
      if (tasks.isEmpty) {
        return const Center(child: Text('当前没有这类任务。'));
      }
      return ListView.builder(
        key: PageStorageKey('today-task-list-$filter'),
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        itemCount: tasks.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            return Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: Text('${tasks.length} 个义项 · 点击词条查看内容'),
            );
          }
          final task = tasks[index - 1];
          final word = app.repo.word(task.wordId);
          final definition = app.repo.sense(task.senseId)?.definitionZh ?? '';
          return _VisibleWordExposure(
            key: ValueKey('today-task-${task.id}'),
            app: app,
            wordId: task.wordId,
            onVisible: onVisible,
            child: Card(
              child: ListTile(
                leading: Icon(
                  task.completed
                      ? task.practiceOnly
                            ? Icons.history_edu_outlined
                            : Icons.check_circle_outline
                      : task.started
                      ? Icons.play_circle_outline
                      : Icons.radio_button_unchecked,
                ),
                title: Text(word?.lemma ?? task.wordId),
                subtitle: Text(
                  [
                    definition,
                    if (task.practiceOnly)
                      '今日练习已结束，待巩固'
                    else if (task.completed)
                      '已完成'
                    else if (task.started)
                      '进行中',
                  ].where((text) => text.isNotEmpty).join('\n'),
                ),
                onTap: word == null
                    ? null
                    : () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => WordScreen(app: app, word: word),
                        ),
                      ),
                trailing: task.completed
                    ? const Icon(Icons.menu_book_outlined)
                    : TextButton(
                        key: ValueKey('study-task-${task.senseId}'),
                        onPressed: () => onStudy(task),
                        child: Text(
                          task.started
                              ? '继续'
                              : filter == 'review'
                              ? '复习'
                              : '学习',
                        ),
                      ),
              ),
            ),
          );
        },
      );
    },
  );
}

class _MistakeRankingPage extends StatelessWidget {
  final AppController app;
  final Future<void> Function(String) onStudy;
  const _MistakeRankingPage({required this.app, required this.onStudy});

  @override
  Widget build(BuildContext context) => _PreparedWordListPage(
    app: app,
    title: '答错次数排行',
    builder: (context, onVisible) {
      final ranking = app.repo.stats().mistakeWords;
      if (ranking.isEmpty) {
        return const Center(child: Text('暂无已确认的答错记录。'));
      }
      return ListView.builder(
        key: const PageStorageKey('mistake-ranking-list'),
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        itemCount: ranking.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            return const Padding(
              padding: EdgeInsets.only(bottom: 16),
              child: Text('按累计真实答错次数排序。已经巩固的词仍保留历史次数。'),
            );
          }
          final entry = ranking[index - 1];
          return _VisibleWordExposure(
            key: ValueKey('mistake-word-${entry.wordId}'),
            app: app,
            wordId: entry.wordId,
            onVisible: onVisible,
            child: Card(
              child: ListTile(
                leading: Text('$index'),
                title: Text(app.repo.word(entry.wordId)?.lemma ?? entry.wordId),
                subtitle: Text(
                  '${entry.count} 次答错 · ${entry.pending ? '待巩固' : '当前无待复核错误'}\n'
                  '最近答错 ${dateLabel(entry.lastMistakeAt)}',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => _MistakeWordPage(
                      app: app,
                      wordId: entry.wordId,
                      onStudy: onStudy,
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      );
    },
  );
}

class _MistakeWordPage extends StatelessWidget {
  final AppController app;
  final String wordId;
  final Future<void> Function(String) onStudy;
  const _MistakeWordPage({
    required this.app,
    required this.wordId,
    required this.onStudy,
  });

  @override
  Widget build(BuildContext context) => _PreparedWordListPage(
    app: app,
    title: app.repo.word(wordId)?.lemma ?? wordId,
    builder: (context, _) {
      final entry = app.repo
          .stats()
          .mistakeWords
          .where((entry) => entry.wordId == wordId)
          .firstOrNull;
      if (entry == null) {
        return const Center(child: Text('当前没有这个词的有效答错记录。'));
      }
      final senses = entry.senseCounts.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      return ListView.builder(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        itemCount: senses.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            final word = app.repo.word(wordId);
            return panel([
              Text(
                '累计答错 ${entry.count} 次 · ${entry.pending ? '待巩固' : '当前无待复核错误'}',
              ),
              const SizedBox(height: 8),
              Text(
                [
                  for (final kind in QuizKind.values)
                    '${kindLabel(kind)} ${entry.kindCounts[kind] ?? 0} 次',
                ].join(' · '),
              ),
              if (word != null)
                TextButton.icon(
                  onPressed: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => WordScreen(app: app, word: word),
                    ),
                  ),
                  icon: const Icon(Icons.menu_book_outlined),
                  label: const Text('查看词条'),
                ),
            ]);
          }
          final sense = senses[index - 1];
          final progress = app.repo.progress(sense.key);
          return Card(
            child: ListTile(
              key: ValueKey('mistake-sense-${sense.key}'),
              title: Text(app.repo.sense(sense.key)?.definitionZh ?? sense.key),
              subtitle: Text(
                '${sense.value} 次答错 · '
                '${progress.pendingReview || progress.needsInitialRecheck ? '待巩固' : '当前无待复核错误'}',
              ),
              trailing: TextButton(
                onPressed: () => onStudy(sense.key),
                child: const Text('针对性学习'),
              ),
            ),
          );
        },
      );
    },
  );
}

// A list can build cached rows beyond its viewport. Only a row that actually
// enters the visible viewport reveals its word; a continuous appearance is one
// exposure, while returning after scrolling away or leaving the page is new.
class _VisibleWordExposure extends StatefulWidget {
  final AppController app;
  final String wordId;
  final Widget child;
  final ValueChanged<String>? onVisible;
  const _VisibleWordExposure({
    super.key,
    required this.app,
    required this.wordId,
    required this.child,
    this.onVisible,
  });
  @override
  State<_VisibleWordExposure> createState() => _VisibleWordExposureState();
}

class _VisibleWordExposureState extends State<_VisibleWordExposure> {
  ScrollPosition? position;
  bool visible = false, scheduled = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = Scrollable.maybeOf(context)?.position;
    if (next != position) {
      position?.removeListener(scheduleCheck);
      position = next;
      position?.addListener(scheduleCheck);
    }
    scheduleCheck();
  }

  void scheduleCheck() {
    if (scheduled) return;
    scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scheduled = false;
      if (!mounted) return;
      final row = context.findRenderObject();
      final viewport = row == null ? null : RenderAbstractViewport.maybeOf(row);
      final viewportBox = viewport is RenderBox ? viewport as RenderBox : null;
      final shown =
          ModalRoute.of(context)?.isCurrent != false &&
          row is RenderBox &&
          row.hasSize &&
          viewportBox != null &&
          viewportBox.hasSize &&
          (row.localToGlobal(Offset.zero) & row.size).overlaps(
            viewportBox.localToGlobal(Offset.zero) & viewportBox.size,
          );
      if (shown && !visible) {
        visible = true;
        if (widget.onVisible case final onVisible?) {
          onVisible(widget.wordId);
        } else {
          widget.app.repo.registerLookup(widget.wordId);
          widget.app.saved(refreshView: false, syncImmediately: false);
        }
      } else if (!shown) {
        visible = false;
      }
    });
  }

  @override
  void dispose() {
    position?.removeListener(scheduleCheck);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    scheduleCheck();
    return widget.child;
  }
}

Future<void> showQuickLookup(
  BuildContext context,
  AppController app,
  String token,
) async {
  final word = app.repo.lexicalLookup(token);
  if (word != null) {
    final study = context.findAncestorStateOfType<_StudyScreenState>();
    if (study != null &&
        identical(study.app, app) &&
        !study.recordTargetLookup(word.id)) {
      return;
    }
    app.repo.registerLookup(word.id);
    app.saved(refreshView: false, syncImmediately: false);
  }
  final found = word;
  final shownSense = found?.senses.firstOrNull;
  final spokenForm = found == null || shownSense == null
      ? null
      : senseReadingForm(found, shownSense);
  String shownAudio() =>
      found?.audioForSense(
        shownSense,
        app.repo.localSettings['accent'] == 'uk' ? 'uk' : 'us',
      ) ??
      '';
  final openFull = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(found?.lemma ?? token),
      content: found == null
          ? const Text('本地词库暂没有这个词的资料。')
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${posLabel(found.senses.first.pos)} · ${found.senses.first.definitionZh}',
                ),
                const SizedBox(height: 8),
                Text(found.senses.first.definitionEn),
                const SizedBox(height: 12),
                if (spokenForm != null) Text('本义读音 $spokenForm'),
                Text(
                  app.repo.localSettings['accent'] == 'uk'
                      ? found.ipaForSense(shownSense, 'uk')
                      : found.ipaForSense(shownSense, 'us'),
                ),
                TextButton.icon(
                  onPressed: shownAudio().isEmpty
                      ? null
                      : () => runAction(c, () => app.play(shownAudio())),
                  icon: const Icon(Icons.volume_up_outlined),
                  label: const Text('播放词音'),
                ),
              ],
            ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(c, false),
          child: const Text('返回学习'),
        ),
        if (found != null)
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('完整词条'),
          ),
      ],
    ),
  );
  if (openFull == true && found != null && context.mounted) {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => WordScreen(app: app, word: found),
      ),
    );
  }
}

class LookupText extends StatefulWidget {
  final String text;
  final AppController app;
  final TextStyle? style;
  const LookupText(this.text, {super.key, required this.app, this.style});
  @override
  State<LookupText> createState() => _LookupTextState();
}

class _LookupTextState extends State<LookupText> {
  static final wordPattern = RegExp(
    r"[A-Za-z\u00c0-\u024f\u0300-\u036f]+(?:['’][A-Za-z\u00c0-\u024f\u0300-\u036f]+)*",
  );
  static final englishTokenPattern = RegExp(r"^[A-Za-z]+(?:['’][A-Za-z]+)*$");
  final List<TapGestureRecognizer> recognizers = [];
  List<InlineSpan> spans = [];
  @override
  void initState() {
    super.initState();
    tokenize();
  }

  @override
  void didUpdateWidget(LookupText old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text) tokenize();
  }

  void tokenize() {
    for (final r in recognizers) {
      r.dispose();
    }
    recognizers.clear();
    spans = [];
    var end = 0;
    for (final match in wordPattern.allMatches(widget.text)) {
      if (match.start > end) {
        spans.add(TextSpan(text: widget.text.substring(end, match.start)));
      }
      final token = match.group(0)!;
      // Etymologies include complete Latin words such as adaptāre. They are
      // explanatory text, not the English adapt/re fragments a lookup expects.
      if (!englishTokenPattern.hasMatch(token)) {
        spans.add(TextSpan(text: token));
        end = match.end;
        continue;
      }
      final r = TapGestureRecognizer()
        ..onTap = () => showQuickLookup(context, widget.app, token);
      recognizers.add(r);
      spans.add(TextSpan(text: token, recognizer: r));
      end = match.end;
    }
    if (end < widget.text.length) {
      spans.add(TextSpan(text: widget.text.substring(end)));
    }
  }

  @override
  void dispose() {
    for (final r in recognizers) {
      r.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      Text.rich(TextSpan(children: spans), style: widget.style);
}

/// A distinct inflected reading is labelled only by explicit route metadata or
/// an existing form which shares its exact audio, never guessed from IPA.
String? senseReadingForm(WordEntry word, SenseEntry sense) {
  final explicit = sense.pronunciation['spoken_form']?.trim();
  if (explicit != null && explicit.isNotEmpty) {
    return explicit.toLowerCase() == word.lemma.toLowerCase() ? null : explicit;
  }
  final identity = jsonMap(word.modules['1']);
  Iterable<dynamic> items(Object? value) => value is List ? value : const [];
  final readings = [
    ...items(identity['forms']),
    for (final group in items(identity['forms_by_pos']))
      ...items(jsonMap(group)['forms']),
    ...items(identity['irregular_pronunciation']),
  ];
  final matches = <String>{};
  for (final value in readings) {
    final form = jsonMap(value);
    final reading = {...form, ...jsonMap(form['pronunciation'])};
    final name = form['form']?.toString().trim() ?? '';
    if (name.isEmpty || name.toLowerCase() == word.lemma.toLowerCase()) {
      continue;
    }
    if (['us', 'uk'].any((accent) {
      final audio = sense.pronunciation['audio_$accent'];
      return audio != null &&
          audio.isNotEmpty &&
          audio == reading['audio_$accent'];
    })) {
      matches.add(name);
    }
  }
  return matches.length == 1 ? matches.single : null;
}

/// Source reading notes are reference text, not a binding to the main clip.
List<String> pronunciationReadingNotes(
  Object? value, {
  required Iterable<String> retainedPos,
}) {
  if (value is! List) return const [];
  String canonicalPos(String value) {
    final normalized = value.trim().toLowerCase();
    return posLabel(const {'n': 'noun', 'v': 'verb'}[normalized] ?? normalized);
  }

  final keptPos = retainedPos
      .expand((value) => value.split('/'))
      .map(canonicalPos)
      .toSet();
  final result = <String>{};
  for (final raw in value) {
    final reading = jsonMap(raw);
    final tags =
        stringList(reading['tags'])
            .map((tag) => tag.trim().toLowerCase())
            .where((tag) => tag.isNotEmpty)
            .toSet()
            .toList()
          ..sort();
    // Keep the exclusion used by reviewed pronunciation routes, including
    // rejected historical/dialectal source readings from the original import.
    if (tags.any(
      (tag) => const {
        'rare',
        'uncommon',
        'archaic',
        'obsolete',
        'dated',
        'historical',
        'nonstandard',
        'non-standard',
        'dialectal',
        'proscribed',
      }.contains(tag.toLowerCase()),
    )) {
      continue;
    }
    final positions = (reading['pos'] ?? '')
        .toString()
        .split('/')
        .map(canonicalPos)
        .where((value) => value.isNotEmpty)
        .toSet();
    if (positions.isEmpty || !positions.every(keptPos.contains)) continue;
    final rawNote = (reading['note'] ?? '').toString().trim();
    final note = RegExp(r'[\u3400-\u9fff]').hasMatch(rawNote) ? rawNote : '';
    // Most readings are unselected source variants. Expose only authored
    // Chinese guidance or common weak/strong forms, never the raw source prose.
    if (note.isEmpty && !tags.contains('weak') && !tags.contains('strong')) {
      continue;
    }
    final pos = positions.join('／');
    final form = (reading['spoken_form'] ?? '').toString().trim();
    final roles = stringList(reading['grammatical_roles']).map(usageLabel);
    final specific = ['us', 'uk'].where(
      (accent) => (reading['ipa_$accent'] ?? '').toString().trim().isNotEmpty,
    );
    for (final accent
        in specific.isEmpty
            ? [(reading['accent'] ?? '').toString().trim().toLowerCase()]
            : specific) {
      final ipa =
          (specific.isEmpty ? reading['ipa'] : reading['ipa_$accent'])
              ?.toString()
              .trim() ??
          '';
      if (ipa.isEmpty) continue;
      final labels = <String>{
        if (form.isNotEmpty) form,
        if (pos.isNotEmpty) pos,
        if (accent.isNotEmpty)
          const {'us': '美音', 'uk': '英音'}[accent] ?? usageLabel(accent),
        ...tags.map((tag) => _usageLabelsFolded[tag] ?? tag),
        ...roles,
      };
      result.add(
        [
          if (labels.isNotEmpty) labels.join(' · '),
          ipa,
          if (note.isNotEmpty) note,
        ].join(' · '),
      );
    }
  }
  return result.toList();
}

Widget pronunciationControl(
  BuildContext context,
  AppController app, {
  required String label,
  required String audio,
}) => audio.isEmpty
    ? Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Text(label),
      )
    : OutlinedButton.icon(
        onPressed: () => runAction(context, () => app.play(audio)),
        icon: const Icon(Icons.volume_up_outlined, size: 18),
        label: Text(label),
      );

class WordCard extends StatelessWidget {
  final AppController app;
  final WordEntry word;
  final SenseEntry sense;
  final bool compact;
  final bool showWord,
      showDefinition,
      showEnglishDefinition,
      showExamples,
      showUntranslatedExamples,
      showCollocations,
      showEtymology,
      showPronunciation,
      showUsageTags;
  final int? exampleLimit;
  const WordCard({
    super.key,
    required this.app,
    required this.word,
    required this.sense,
    this.compact = false,
    this.showWord = true,
    this.showDefinition = true,
    this.showEnglishDefinition = true,
    this.showExamples = true,
    this.showUntranslatedExamples = false,
    this.exampleLimit,
    this.showCollocations = true,
    this.showEtymology = true,
    this.showPronunciation = true,
    this.showUsageTags = true,
  });
  String ipaFor(String accent) => word.ipaForSense(sense, accent);
  String audioFor(String accent) => word.audioForSense(sense, accent);
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (showWord) ...[
        Text(
          word.lemma,
          style: const TextStyle(
            fontFamily: 'serif',
            fontSize: 46,
            height: 1.15,
          ),
        ),
        const SizedBox(height: 16),
      ],
      if (showPronunciation && senseReadingForm(word, sense) != null)
        Text('本义读音 ${senseReadingForm(word, sense)}'),
      if (showPronunciation)
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final accent
                in app.repo.localSettings['accent'] == 'uk'
                    ? ['uk', 'us']
                    : ['us', 'uk'])
              if (ipaFor(accent).isNotEmpty || audioFor(accent).isNotEmpty)
                pronunciationControl(
                  context,
                  app,
                  audio: audioFor(accent),
                  label:
                      '${accent == 'uk' ? '英' : '美'} ${ipaFor(accent)}${accent == app.repo.localSettings['accent'] ? ' · 默认' : ''}',
                ),
          ],
        ),
      if (showPronunciation) const SizedBox(height: 22),
      if (showWord || (showUsageTags && sense.tags.isNotEmpty))
        Text(
          [
            if (showWord) posLabel(sense.pos),
            if (showUsageTags) ...sense.tags.map(usageLabel),
          ].join(' · '),
          style: TextStyle(color: Theme.of(context).colorScheme.primary),
        ),
      if (showDefinition && sense.definitionZh.isNotEmpty) ...[
        const SizedBox(height: 8),
        Text(
          sense.definitionZh,
          style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w500),
        ),
      ],
      if (showEnglishDefinition &&
          sense.definitionEn.isNotEmpty &&
          (!compact || sense.definitionZh.isEmpty)) ...[
        const SizedBox(height: 8),
        LookupText(
          sense.definitionEn,
          app: app,
          style: const TextStyle(fontSize: 18, height: 1.5),
        ),
      ],
      if (showCollocations && sense.collocations.isNotEmpty) ...[
        const SizedBox(height: 22),
        const Text('常用搭配', style: TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 8),
        for (final phrase in sense.collocations.take(
          compact ? 3 : sense.collocations.length,
        ))
          collocationLine(app, sense, phrase),
      ],
      for (final ex
          in (showExamples
                  ? sense.examples.where(
                      (e) =>
                          showWord ||
                          showUntranslatedExamples ||
                          (e['zh'] ?? '').toString().isNotEmpty,
                    )
                  : <Map<String, dynamic>>[])
              .take(exampleLimit ?? (compact ? 2 : sense.examples.length))) ...[
        const SizedBox(height: 18),
        LookupText(
          (ex['en'] ?? '').toString(),
          app: app,
          style: const TextStyle(fontSize: 19, height: 1.5),
        ),
        if ((ex['zh'] ?? '').toString().isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(ex['zh'].toString()),
          ),
      ],
      if (showEtymology && teachingEtymology(word).isNotEmpty) ...[
        const SizedBox(height: 18),
        Text(teachingEtymology(word)['summary']?.toString() ?? ''),
        if (teachingEtymology(word)['detail'] != null)
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: const Text('词源与历史'),
            children: [moduleView(teachingEtymology(word)['detail'], app: app)],
          ),
      ],
    ],
  );
}

Widget collocationLine(AppController app, SenseEntry sense, String phrase) {
  final translation = sense.collocationsZh
      .where((entry) => entry['en'] == phrase)
      .map((entry) => (entry['zh'] ?? '').toString())
      .where((text) => text.isNotEmpty)
      .firstOrNull;
  return Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        LookupText(phrase, app: app),
        if (translation != null) Text(translation),
      ],
    ),
  );
}

const _fieldNames = {
  'forms': '词形',
  'form': '词形',
  'tags': '用法',
  'pos': '词性',
  'summary': '摘要',
  'etymology': '词源',
  'text': '说明',
  'notes': '说明',
  'examples': '例句',
  'en': '英文',
  'zh': '中文',
  'links': '关联',
  'media': '音频',
  'type': '素材类型',
  'accent': '口音',
  'engine': '合成工具',
  'voice': '声音',
  'model_license': '模型许可',
  'dataset_license': '素材许可',
  'source_url': '来源',
  'checked_date': '核查日期',
  'path': '文件',
  'collocations': '搭配',
  'phrases': '短语',
  'synonyms': '近义词',
  'antonyms': '反义词',
  'source': '来源',
  'license': '许可',
  'url': '链接',
  'scope': '支持范围',
  'author': '作者',
  'attribution': '署名',
  'definition': '含义',
  'phrase': '短语',
  'meaning_zh': '含义',
  'example_en': '例句',
  'example_zh': '释义',
  'word_list': '词表',
  'spelling_variants': '拼写变体',
  'label': '说明',
  'detail': '演变说明',
  'source_material': '词源原始资料',
  'sense_id': '对应义项',
  'definition_zh': '中文含义',
  'definition_en': '英文释义',
  'usage_notes': '用法说明',
  'usage_tags': '用法与语域',
  'headword': '词头',
  'word': '相关词',
  'relation': '关系',
  'readings': '读音',
  'ipa': '音标',
  'note': '读音说明',
  'language': '语言',
  'additional_source_url': '补充来源',
};

String posLabel(String value) =>
    const {
      'noun': '名词',
      'verb': '动词',
      'adj': '形容词',
      'adjective': '形容词',
      'adv': '副词',
      'adverb': '副词',
      'pron': '代词',
      'pronoun': '代词',
      'prep': '介词',
      'preposition': '介词',
      'postposition': '后置词',
      'conj': '连词',
      'conjunction': '连词',
      'det': '限定词',
      'determiner': '限定词',
      'intj': '感叹词',
      'interjection': '感叹词',
      'num': '数词',
      'numeral': '数词',
      'article': '冠词',
      'proper-noun': '专有名词',
      'name': '专有名词',
      'phrase': '短语',
      'prefix': '前缀',
      'suffix': '后缀',
      'abbrev': '缩写',
      'abbreviation': '缩写',
      'contraction': '缩约形式',
      'particle': '小品词',
      'symbol': '符号',
    }[value] ??
    value;
Map<String, dynamic> teachingEtymology(WordEntry word) {
  final history = jsonMap(word.modules['5']);
  if (history['language'] == 'en') return {};
  return {
    for (final key in ['summary', 'detail'])
      if (history[key] != null &&
          history[key] != '' &&
          (history[key] is! List || (history[key] as List).isNotEmpty))
        key: history[key],
  };
}

const _usageLabels = {
  'transitive': '及物',
  'particle': '小品词',
  'New-England': '美国新英格兰地区用法',
  'dialectal': '方言用法',
  'intransitive': '不及物',
  'countable': '可数',
  'uncountable': '不可数',
  'formal': '正式',
  'informal': '非正式',
  'colloquial': '口语',
  'figurative': '比喻',
  'technical': '专业',
  'weak': '弱读',
  'strong': '强读',
  'General-American': '美式通用音',
  'Received-Pronunciation': '英式标准音',
  'synonyms': '近义词',
  'antonyms': '反义词',
  'related': '相关词',
  'derived': '派生词及表达',
  'ambitransitive': '可及物或不及物',
  'ditransitive': '可接双宾语',
  'not-comparable': '一般不用比较级',
  'comparable': '可用于比较',
  'no-comparative': '无比较级',
  'comparative': '比较级',
  'superlative': '最高级',
  'positive': '原级',
  'singular': '单数',
  'plural': '复数',
  'singular-only': '只用单数',
  'plural-only': '只用复数',
  'in-plural': '常用于复数',
  'plural-normally': '通常用复数',
  'present': '现在时',
  'past': '过去时',
  'participle': '分词',
  'past-participle': '过去分词',
  'present-participle': '现在分词',
  'base': '原形',
  'present-subjunctive': '现在虚拟式',
  'past-subjunctive': '过去虚拟式',
  'lexicalized': '固定含义',
  'third-person': '第三人称',
  'first-person': '第一人称',
  'second-person': '第二人称',
  'infinitive': '不定式',
  'imperative': '祈使',
  'passive': '被动',
  'attributive': '用于名词前修饰',
  'predicative': '作表语',
  'postpositional': '后置',
  'copulative': '系动词',
  'reflexive': '反身用法',
  'reciprocal': '相互动作',
  'stative': '表示状态',
  'catenative': '后接非限定动词',
  'ergative': '可用事物作主语表状态变化',
  'impersonal': '无人称用法',
  'collective': '集合含义',
  'invariable': '形式不变',
  'capitalized': '首字母大写',
  'in-compounds': '用于复合词',
  'with-definite-article': '通常与定冠词 the 连用',
  'with-to': '与 to 连用',
  'with-of': '与 of 连用',
  'with-on': '与 on 连用',
  'with-up': '与 up 连用',
  'with-down': '与 down 连用',
  'in-certain-phrases': '用于特定短语',
  'noun-from-verb': '由动词形成的名词',
  'usually': '通常',
  'often': '常见',
  'sometimes': '有时',
  'especially': '尤其',
  'also': '也可',
  'broadly': '广义',
  'specifically': '特指',
  'generally': '一般',
  'general': '一般',
  'standard': '标准用法',
  'uncommon': '不常见',
  'rare': '罕见',
  'slang': '俚语',
  'jargon': '行业用语',
  'regional': '地区用法',
  'literary': '文学用语',
  'poetic': '诗歌用语',
  'idiomatic': '习惯表达',
  'figuratively': '比喻义',
  'literally': '字面义',
  'metonymically': '转喻义',
  'synecdoche': '借部分指整体或反向借代',
  'rhetoric': '修辞用法',
  'humorous': '幽默用语',
  'ironic': '反讽',
  'sarcastic': '讽刺',
  'euphemistic': '委婉表达',
  'derogatory': '贬义',
  'offensive': '冒犯性用语',
  'vulgar': '粗俗用语',
  'slur': '侮辱性称呼',
  'childish': '儿童用语',
  'familiar': '亲昵或熟人用语',
  'endearing': '表示亲昵',
  'gender-neutral': '不区分性别',
  'emphatic': '强调',
  'intensifier': '加强语气',
  'neologism': '新词',
  'physical': '实体含义',
  'material': '物质含义',
  'relational': '表示关系',
  'mildly': '程度较轻',
  'excessive': '程度过强',
  'agent': '动作执行者',
  'US': '美式',
  'UK': '英式',
  'British': '英式',
  'English': '英语',
  'North-American': '北美用法',
  'Southern-US': '美国南部用法',
  'Australia': '澳大利亚用法',
  'Australian': '澳大利亚用法',
  'Canada': '加拿大用法',
  'Canadian': '加拿大用法',
  'New-Zealand': '新西兰用法',
  'Ireland': '爱尔兰用法',
  'Scotland': '苏格兰用法',
  'England': '英格兰用法',
  'Wales': '威尔士用法',
  'Northern-UK': '英国北部用法',
  'Northern-England': '英格兰北部用法',
  'West-Midlands': '英国西米德兰兹用法',
  'Singapore': '新加坡用法',
  'Singlish': '新加坡英语',
  'India': '印度用法',
  'South-Asia': '南亚用法',
  'Hong-Kong': '香港用法',
  'Malaysia': '马来西亚用法',
  'Manglish': '马来西亚英语',
  'Philippines': '菲律宾用法',
  'South-Africa': '南非用法',
  'Nigeria': '尼日利亚用法',
  'Jamaica': '牙买加用法',
  'Caribbean': '加勒比地区用法',
  'Commonwealth': '英联邦用法',
  'Oxford': '牛津用法',
  'Multicultural-London-English': '伦敦多文化英语',
  'Cockney': '伦敦方言',
  'Geordie': '英格兰东北部方言',
  'Appalachia': '美国阿巴拉契亚地区用法',
  'Pennsylvania': '美国宾夕法尼亚州用法',
  'Virginia': '美国弗吉尼亚州用法',
  'Maine': '美国缅因州用法',
  'New-York-City': '纽约市用法',
  'Canadian-Prairies': '加拿大草原地区用法',
  'Newfoundland': '加拿大纽芬兰用法',
  'British-Columbia': '加拿大不列颠哥伦比亚用法',
  'Quebec': '加拿大魁北克用法',
  'European-Union': '欧盟用法',
  'Europe': '欧洲用法',
  'Germany': '德国用法',
  'Austrian': '奥地利用法',
  'Japan': '日本用法',
  'Myanmar': '缅甸用法',
  'Kenya': '肯尼亚用法',
  'Israel': '以色列用法',
  'Internet': '互联网用语',
  'Unix': 'Unix 系统用语',
  'Hinduism': '印度教用语',
  'Judaism': '犹太教用语',
  'Mormonism': '摩门教用语',
  'New-Age': '新时代运动用语',
  'British-Royal-Navy': '英国皇家海军用语',
  'abbreviation': '缩写',
  'adjective': '形容词',
  'adverb': '副词',
  'West': '西部地区用法',
  'Western': '西部地区用法',
  'Northeastern': '东北部地区用法',
  'mixed': '混合用法',
  'sequence': '顺序',
  'universal': '通用',
  'alternative': '变体',
  'alternative-spelling': '拼写变体',
  'canonical': '规范词形',
  'romanization': '罗马字转写',
  'subjunctive': '虚拟式',
  'pronunciation-spelling': '按发音形成的写法',
  'clipping': '截短形式',
  'contraction': '缩略形式',
  'common': '常见',
  'hypercorrect': '矫枉过正的形式',
  'Northumbria': '英格兰诺森布里亚用法',
  'Yorkshire': '英格兰约克郡用法',
  'Northern-Ireland': '北爱尔兰用法',
  'African-American-Vernacular-English': '非裔美国人英语',
  'China': '中国地区用法',
  'Russia': '俄罗斯地区用法',
  'Southern': '南部地区用法',
  'Early': '早期',
  'Modern': '现代',
};

String usageLabel(String value) => _usageLabels[value] ?? value;
final _usageLabelsFolded = {
  for (final entry in _usageLabels.entries)
    entry.key.toLowerCase(): entry.value,
};

Widget moduleView(dynamic value, {AppController? app, String? field}) {
  if (value == null ||
      value == '' ||
      value is List && value.isEmpty ||
      value is Map && value.isEmpty) {
    return const SizedBox.shrink();
  }
  if (value is Map) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final e in value.entries.where(
          (e) =>
              e.key != 'title' &&
              e.value != null &&
              e.value != '' &&
              !(e.key == 'type' && e.value.toString().contains('原创教学例句')),
        ))
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _fieldNames[e.key] ?? e.key.toString(),
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 3),
                moduleView(e.value, app: app, field: e.key.toString()),
              ],
            ),
          ),
      ],
    );
  }
  if (value is List) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: value
          .map(
            (v) => Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: moduleView(v, app: app, field: field),
            ),
          )
          .toList(),
    );
  }
  final text = field == 'pos'
      ? posLabel(value.toString())
      : field == 'tags' || field == 'relation'
      ? usageLabel(value.toString())
      : value.toString();
  return app == null || text.startsWith('https://')
      ? SelectableText(text, style: const TextStyle(height: 1.5))
      : LookupText(text, app: app, style: const TextStyle(height: 1.5));
}

class WordScreen extends StatefulWidget {
  final AppController app;
  final WordEntry word;
  const WordScreen({super.key, required this.app, required this.word});
  @override
  State<WordScreen> createState() => _WordScreenState();
}

class _WordScreenState extends State<WordScreen> {
  bool startingStudy = false;
  AppController get app => widget.app;
  WordEntry get word => app.repo.word(widget.word.id) ?? widget.word;
  Set<String> get coveredReferences =>
      stringList(jsonMap(word.modules['3'])['covered_reference_ids']).toSet();
  List<SenseEntry> get teachingSenses =>
      word.senses.where((sense) => sense.hasAllDimensions).toList();
  List<SenseEntry> get explainedSenses => [
    ...teachingSenses,
    ...referenceSenses,
  ];
  List<SenseEntry> get referenceSenses => word.senses
      .where(
        (sense) =>
            !sense.hasAllDimensions &&
            sense.definitionZh.isNotEmpty &&
            !coveredReferences.contains(sense.id),
      )
      .toList();
  List<SenseEntry> get originalSenses => word.senses
      .where(
        (sense) =>
            !sense.hasAllDimensions &&
            sense.definitionZh.isEmpty &&
            !coveredReferences.contains(sense.id),
      )
      .toList();

  @override
  void initState() {
    super.initState();
    app.repo.registerLookup(word.id);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        app.saved(refreshView: false, syncImmediately: false);
        // Definitions, pronunciation and usage are already offline. Prepare
        // optional progress labels without blocking access to the dictionary.
        unawaited(
          app.ensureLearningView().then<void>(
            (_) {
              if (mounted) setState(() {});
            },
            onError: (Object error, StackTrace stack) {
              // The controller retains the preparation error for learning.
              // Dictionary content stays available independently of it.
            },
          ),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: app,
    builder: (context, _) => wordPage(context),
  );

  Widget wordPage(BuildContext context) {
    final current = word;
    final senses = [...explainedSenses, ...originalSenses];
    final modules = current.modules.entries
        .where(
          (e) =>
              e.key != '2' &&
              e.key != '3' &&
              e.key != '11' &&
              hasModuleContent(e.key, e.value),
        )
        .toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('词条'),
        actions: [
          IconButton(
            tooltip: '报告内容问题',
            onPressed: () => report(context, app, current.id),
            icon: const Icon(Icons.flag_outlined),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: ListView.builder(
            padding: const EdgeInsets.all(20),
            itemCount: 5 + senses.length + modules.length,
            itemBuilder: (context, index) {
              if (index == 0) {
                return Text(
                  current.lemma,
                  style: const TextStyle(
                    fontFamily: 'serif',
                    fontSize: 46,
                    height: 1.15,
                  ),
                );
              }
              if (index == 1) return const SizedBox(height: 20);
              if (index == 2) {
                return panel([wordModule('2', current.modules['2'])]);
              }
              if (index == 3) return titleLine('含义与用法');
              final senseIndex = index - 4;
              if (senseIndex < senses.length) {
                return senseTile(senses[senseIndex], senseIndex + 1);
              }
              final moduleIndex = senseIndex - senses.length - 1;
              if (moduleIndex < 0) return titleLine('词条资料');
              final entry = modules[moduleIndex];
              return Card(
                child: ExpansionTile(
                  key: PageStorageKey('${current.id}-module-${entry.key}'),
                  title: Text(
                    const {
                          '1': '词形',
                          '4': '含义联系',
                          '5': '词源与历史',
                          '6': '搭配与短语',
                          '7': '例句',
                          '8': '用法说明',
                          '9': '词义辨析',
                          '12': '使用场景',
                        }[entry.key] ??
                        jsonMap(entry.value)['title']?.toString() ??
                        entry.key,
                  ),
                  childrenPadding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                  expandedAlignment: Alignment.centerLeft,
                  expandedCrossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // ExpansionTile removes collapsed elements, but arguments
                    // otherwise eagerly construct the complete hidden module.
                    Builder(builder: (_) => wordModule(entry.key, entry.value)),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget senseTile(SenseEntry sense, int number) => Card(
    child: Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (sense.definitionZh.isEmpty)
            LookupText(
              '$number. ${sense.definitionEn}',
              app: app,
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w500),
            )
          else
            Text(
              '$number. ${sense.definitionZh}',
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w500),
            ),
          const SizedBox(height: 5),
          Text(
            senseStatus(sense),
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          WordCard(
            app: app,
            word: word,
            sense: sense,
            showWord: false,
            showDefinition: false,
            showEnglishDefinition: sense.definitionZh.isNotEmpty,
            showExamples: true,
            showUntranslatedExamples: true,
            exampleLimit: 2,
            showCollocations: true,
            showEtymology: false,
            showPronunciation: false,
            showUsageTags: false,
          ),
          if (sense.examples.length > 2)
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text('更多例句（${sense.examples.length - 2}）'),
              children: [
                for (final example in sense.examples.skip(2))
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        LookupText((example['en'] ?? '').toString(), app: app),
                        if ((example['zh'] ?? '').toString().isNotEmpty)
                          Text(example['zh'].toString()),
                      ],
                    ),
                  ),
              ],
            ),
        ],
      ),
    ),
  );

  String senseStatus(SenseEntry sense) {
    final metadata = jsonMap(
      jsonMap(jsonMap(word.modules['3'])['reference_metadata'])[sense.id],
    );
    final label = <String>{
      posLabel(sense.pos),
      ...stringList(metadata['topics_zh']),
      ...stringList(metadata['usage_labels_zh']),
      ...sense.tags.map(usageLabel),
    }.where((value) => value.isNotEmpty).join(' · ');
    if (!sense.hasAllDimensions) return '$label · 查阅义项';
    if (!app.repo.learningViewIsCurrent) return '$label · 正在更新进度';
    final progress = app.repo.progress(sense.id);
    final state = progress.weak
        ? '薄弱，需复核'
        : progress.pendingReview || progress.needsInitialRecheck
        ? '待复核'
        : progress.initiallyComplete
        ? '已完成初次检验'
        : '可学习';
    return '$label · $state';
  }

  bool hasModuleContent(String number, dynamic value) {
    final data = jsonMap(value);
    return switch (number) {
      '1' =>
        (data['forms'] as List? ?? []).isNotEmpty ||
            (data['irregular_pronunciation'] as List? ?? []).isNotEmpty ||
            (data['spelling_variants'] as List? ?? []).isNotEmpty,
      '5' => teachingEtymology(word).isNotEmpty,
      '10' => false,
      '6' => (data['phrases'] as List? ?? []).isNotEmpty,
      '7' => supplementaryExamples.isNotEmpty,
      '8' =>
        usageNotes(data).isNotEmpty ||
            usefulValue(humanFields(data, omit: {'usage_tags', 'usage_notes'})),
      '9' => (data['comparisons'] as List? ?? []).isNotEmpty,
      '11' => false,
      '12' => usefulValue(usageSceneFields(data)),
      _ => usefulValue(humanFields(data)),
    };
  }

  bool usefulValue(dynamic value) {
    if (value == null || value == '') return false;
    if (value is Map) return value.values.any(usefulValue);
    if (value is List) return value.any(usefulValue);
    return true;
  }

  List<({String text, String sense})> usageNotes(Map<String, dynamic> data) {
    final shown = <({String text, String sense})>[];
    for (final raw in data['usage_notes'] as List? ?? const []) {
      if (raw is String) {
        if (raw.trim().isNotEmpty) shown.add((text: raw, sense: ''));
        continue;
      }
      if (raw is! Map) continue;
      final text = [
        raw['text'],
        raw['note_zh'],
      ].whereType<String>().where((text) => text.trim().isNotEmpty).firstOrNull;
      if (text != null) {
        shown.add((
          text: text,
          sense: senseDefinition(raw['sense_id']?.toString()),
        ));
      }
    }
    return shown;
  }

  Widget wordModule(String number, dynamic value) {
    final data = jsonMap(value);
    switch (number) {
      case '1':
        final groups = (data['forms_by_pos'] as List? ?? [])
            .map(jsonMap)
            .toList();
        final forms = (data['forms'] as List? ?? []).map(jsonMap).toList();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (groups.isNotEmpty)
              for (final group in groups) ...[
                Text(
                  (group['pos_zh'] ?? posLabel((group['pos'] ?? '').toString()))
                      .toString(),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                for (final form in (group['forms'] as List? ?? []).map(jsonMap))
                  formLine(form),
                const SizedBox(height: 12),
              ]
            else
              for (final form in forms) formLine(form),
            for (final reading
                in (data['irregular_pronunciation'] as List? ?? []).map(
                  jsonMap,
                ))
              formReading(reading),
            for (final variant in (data['spelling_variants'] as List? ?? []))
              if (variant is String)
                LookupText('拼写变体：$variant', app: app)
              else
                moduleView(humanFields(variant), app: app),
          ],
        );
      case '2':
        final shown = <String>{};
        final readingNotes = pronunciationReadingNotes(
          data['readings'],
          retainedPos: word.senses.map((sense) => sense.pos),
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final sense in explainedSenses)
              if (shown.add(
                '${word.ipaForSense(sense, 'us')}|${word.ipaForSense(sense, 'uk')}|${word.audioForSense(sense, 'us')}|${word.audioForSense(sense, 'uk')}',
              ))
                Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('${posLabel(sense.pos)} · ${sense.definitionZh}'),
                      if (senseReadingForm(word, sense) != null)
                        Text('本义读音 ${senseReadingForm(word, sense)}'),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final accent in ['us', 'uk'])
                            if (word.ipaForSense(sense, accent).isNotEmpty)
                              pronunciationControl(
                                context,
                                app,
                                audio: word.audioForSense(sense, accent),
                                label:
                                    '${accent == 'uk' ? '英' : '美'} ${word.ipaForSense(sense, accent)}',
                              ),
                        ],
                      ),
                    ],
                  ),
                ),
            if (readingNotes.isNotEmpty) ...[
              const Text('其他读音', style: TextStyle(fontWeight: FontWeight.w600)),
              for (final text in readingNotes)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(text, style: const TextStyle(height: 1.5)),
                ),
            ],
          ],
        );
      case '5':
        return moduleView(teachingEtymology(word), app: app);
      case '6':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final phrase in (data['phrases'] as List? ?? []).map(
              jsonMap,
            )) ...[
              LookupText(
                (phrase['phrase'] ?? '').toString(),
                app: app,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              Text(
                (phrase['definition_zh'] ?? phrase['meaning_zh'] ?? '')
                    .toString(),
              ),
              if ((phrase['usage_note_zh'] ?? '').toString().isNotEmpty)
                Text(phrase['usage_note_zh'].toString()),
              if ((phrase['example_en'] ?? '').toString().isNotEmpty) ...[
                const SizedBox(height: 6),
                LookupText(phrase['example_en'].toString(), app: app),
                Text((phrase['example_zh'] ?? '').toString()),
              ],
              const SizedBox(height: 16),
            ],
          ],
        );
      case '7':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final example in supplementaryExamples)
              Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LookupText((example['en'] ?? '').toString(), app: app),
                    const SizedBox(height: 6),
                    Text(example['zh'].toString()),
                  ],
                ),
              ),
          ],
        );
      case '8':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final entry in usageNotes(data))
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  entry.sense.isEmpty
                      ? entry.text
                      : '${entry.sense}：${entry.text}',
                ),
              ),
            moduleView(
              humanFields(data, omit: {'usage_tags', 'usage_notes'}),
              app: app,
            ),
          ],
        );
      case '9':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final entry in (data['comparisons'] as List? ?? []).map(
              jsonMap,
            ))
              Padding(
                padding: const EdgeInsets.only(bottom: 18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LookupText(
                      '${word.lemma} / ${entry['word'] ?? ''}',
                      app: app,
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '${entry['sense_zh'] ?? senseDefinition(entry['sense_id']?.toString())} / ${entry['other_sense_zh'] ?? ''}',
                    ),
                    const SizedBox(height: 8),
                    Text(
                      (entry['difference_zh'] ?? '').toString(),
                      style: const TextStyle(height: 1.5),
                    ),
                    for (final example
                        in (entry['examples'] as List? ?? []).map(jsonMap)) ...[
                      const SizedBox(height: 8),
                      LookupText((example['en'] ?? '').toString(), app: app),
                      Text((example['zh'] ?? '').toString()),
                    ],
                  ],
                ),
              ),
          ],
        );
      case '12':
        return moduleView(usageSceneFields(data), app: app);
      case '10':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final sense in word.senses.where(
              (sense) => sense.hasAllDimensions,
            ))
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: OutlinedButton(
                  onPressed: () => _start(context, sense.id, true),
                  child: Text(
                    '练习：${sense.definitionZh.isEmpty ? sense.definitionEn : sense.definitionZh}',
                  ),
                ),
              ),
          ],
        );
      default:
        return moduleView(humanFields(data), app: app);
    }
  }

  Widget formLine(Map<String, dynamic> form) {
    final lexicalized = stringList(form['tags']).contains('lexicalized');
    final definition = (form['definition_zh'] ?? '').toString();
    final example = (form['examples'] as List? ?? []).map(jsonMap).firstOrNull;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LookupText(
            '${stringList(form['roles_zh']).isEmpty ? stringList(form['tags']).map(usageLabel).join('、') : stringList(form['roles_zh']).join('、')}：${form['form'] ?? ''}',
            app: app,
          ),
          if (lexicalized) ...[
            if (definition.isNotEmpty) Text(definition),
            formReading({
              ...form,
              ...jsonMap(form['pronunciation']),
            }, showForm: false),
            if (example != null) ...[
              LookupText((example['en'] ?? '').toString(), app: app),
              if ((example['zh'] ?? '').toString().isNotEmpty)
                Text(example['zh'].toString()),
            ],
          ],
        ],
      ),
    );
  }

  Widget formReading(
    Map<String, dynamic> reading, {
    bool showForm = true,
  }) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showForm)
          Text(
            '${reading['form'] ?? ''} · ${stringList(reading['grammatical_roles']).map(usageLabel).join('、')}',
          ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final accent in ['us', 'uk'])
              if ((reading['ipa_$accent'] ?? '').toString().isNotEmpty)
                pronunciationControl(
                  context,
                  app,
                  audio: (reading['audio_$accent'] ?? '').toString(),
                  label:
                      '${accent == 'uk' ? '英' : '美'} ${reading['ipa_$accent']}',
                ),
          ],
        ),
      ],
    ),
  );

  List<Map<String, dynamic>> get supplementaryExamples {
    final displayed = word.senses
        .expand((sense) => sense.examples)
        .map((example) => example['en'])
        .toSet();
    return (jsonMap(word.modules['7'])['examples'] as List? ?? [])
        .map(jsonMap)
        .where(
          (example) =>
              (example['zh'] ?? '').toString().isNotEmpty &&
              !displayed.contains(example['en']),
        )
        .toList();
  }

  Map<String, dynamic> usageSceneFields(Map<String, dynamic> data) {
    final fields = jsonMap(
      humanFields(
        data,
        omit: {
          'word_list',
          'category',
          'classification_scope',
          'selection_type',
        },
      ),
    );
    if (fields.containsKey('tags')) {
      fields['tags'] = stringList(fields['tags'])
          .where((tag) => tag != '通用／学术／工作场景')
          .map(usageLabel)
          .toList();
    }
    return fields;
  }

  String senseDefinition(String? id) {
    final sense = word.senses.where((s) => s.id == id).firstOrNull;
    return sense == null
        ? ''
        : sense.definitionZh.isEmpty
        ? sense.definitionEn
        : sense.definitionZh;
  }

  dynamic humanFields(dynamic value, {Set<String> omit = const {}}) {
    if (value is List) return value.map((v) => humanFields(v)).toList();
    if (value is! Map) return value;
    return {
      for (final e in value.entries)
        if (!omit.contains(e.key) &&
            !{
              'title',
              'sense_ids',
              'question_ids',
              'sha256',
              'input_sha256',
              'pipeline_version',
              'creator',
              'selection_type',
              'path',
              'type',
              'source_ipa',
              'support_scope',
            }.contains(e.key))
          e.key == 'sense_id' ? 'definition' : e.key: e.key == 'sense_id'
              ? senseDefinition(e.value?.toString())
              : humanFields(e.value),
    };
  }

  Future<void> _start(BuildContext context, String sense, bool direct) async {
    if (startingStudy) return;
    startingStudy = true;
    try {
      await _withStudyInteraction(
        app,
        () => runAction(context, () async {
          if (!await app.ensureLearningView() || !context.mounted) return;
          StudySession? session;
          if (app.repo.unfinishedSessions().isNotEmpty) {
            if (!await confirm(
              context,
              '有未完成的小组',
              '先继续现有小组；完成后可选择新的义项。',
              action: '继续',
            )) {
              return;
            }
            if (!context.mounted) return;
            session = await chooseUnfinishedGroup(context, app);
            if (session == null) return;
          } else {
            if (!await app.ensureLearningView() || !context.mounted) return;
            var extra = false;
            try {
              app.repo.prioritizeSense(sense, directTest: direct);
            } on StateError catch (error) {
              if (!error.message.contains('今日安排已满')) rethrow;
              if (!context.mounted ||
                  !await confirm(
                    context,
                    '今日安排已满',
                    '可以主动加学这个义项，已经开始的小组和已有学习记录会保留。',
                    action: '主动加学',
                  )) {
                return;
              }
              extra = true;
              if (!await app.ensureLearningView() || !context.mounted) return;
              app.repo.prioritizeSense(sense, directTest: direct, extra: true);
            }
            session = app.repo.createSession(
              senseId: sense,
              directTest: direct,
              extra: extra,
            );
          }
          app.saved();
          if (!await app.ensureLearningView() || !context.mounted) return;
          if (session == null) {
            throw StateError('当前义项缺少完整检验或今日没有可替换任务');
          }
          if (context.mounted) {
            await Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => StudyScreen(app: app, session: session!),
              ),
            );
          }
        }),
      );
    } finally {
      startingStudy = false;
    }
  }
}

Future<void> report(
  BuildContext context,
  AppController app,
  String wordId, {
  String? senseId,
  String? questionId,
  String? eventId,
}) async {
  final note = TextEditingController();
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(eventId == null ? '报告内容问题' : '判分有争议'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            eventId == null
                ? '可报告释义、例句、音频或题目问题。'
                : '保留原回答与判定，将这次作答移出独立通过和真实错误统计。',
          ),
          const SizedBox(height: 16),
          TextField(
            controller: note,
            maxLines: 3,
            decoration: const InputDecoration(hintText: '说明可留空'),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(c, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(c, true),
          child: const Text('提交报告'),
        ),
      ],
    ),
  );
  if (confirmed == true) {
    app.repo.reportIssue(
      wordId: wordId,
      senseId: senseId,
      questionId: questionId,
      eventId: eventId,
      note: note.text,
    );
    app.saved();
  }
  note.dispose();
}

class StudyScreen extends StatefulWidget {
  final AppController app;
  final StudySession session;
  const StudyScreen({super.key, required this.app, required this.session});
  @override
  State<StudyScreen> createState() => _StudyScreenState();
}

class _StudyScreenState extends State<StudyScreen> with WidgetsBindingObserver {
  final answer = TextEditingController();
  final focus = FocusNode();
  final studyKeyboardFocus = FocusNode(skipTraversal: true);
  final primaryActionFocus = FocusNode();
  Timer? draftTimer;
  bool showChoices = false;
  String? meaning;
  String? preparedQuestion;
  String? interruptedDraft;
  bool sessionUpdated = false;
  bool sessionUnavailable = false;
  bool waitingToSave = false;
  bool preparingStudyView = false;
  bool studyActionRunning = false;
  String? feedbackDisplayKey;
  String feedbackDisplay = '';
  late StudySession activeSession;
  late final VoidCallback releaseStudyInteraction;
  AppController get app => widget.app;
  StudySession get session => activeSession;
  bool activeSense(String id) => app.repo.sense(id)?.hasAllDimensions == true;
  int get activeQuestionCount =>
      session.questions.where((q) => activeSense(q.senseId)).length;
  int get activeQuestionNumber =>
      session.questions
          .take(session.index)
          .where((q) => activeSense(q.senseId))
          .length +
      1;
  int get activeLessonCount => session.lessonSenseIds.where(activeSense).length;
  int get activeLessonNumber =>
      session.lessonSenseIds
          .take(session.lessonIndex)
          .where(activeSense)
          .length +
      1;
  @override
  void initState() {
    super.initState();
    // Direct navigation also owns a lease, independently of the entry helper.
    releaseStudyInteraction = app.beginStudyInteraction();
    activeSession = widget.session;
    WidgetsBinding.instance.addObserver(this);
    answer.text = session.draft;
    meaning = session.meaningDraft.isEmpty ? null : session.meaningDraft;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    draftTimer?.cancel();
    releaseStudyInteraction();
    answer.dispose();
    focus.dispose();
    studyKeyboardFocus.dispose();
    primaryActionFocus.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      resumeFromSavedProgress();
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      draftTimer?.cancel();
      saveProgress();
    }
  }

  void resumeFromSavedProgress() {
    // The foreground controller catches up in the background. A delayed
    // network completion must not replace input entered after this resume.
    final saved = app.repo.sessionById(session.id);
    if (saved != null && saved.generationId == app.repo.generationId) {
      setState(() {
        activeSession = saved;
        preparedQuestion = null;
      });
    }
  }

  void adoptUpdatedSession() {
    draftTimer?.cancel();
    if (session.stage == SessionStage.quiz && answer.text.isNotEmpty) {
      interruptedDraft = answer.text;
    }
    final saved = app.repo.sessionById(session.id);
    sessionUnavailable = saved == null;
    if (saved != null) activeSession = saved;
    preparedQuestion = null;
    sessionUpdated = true;
  }

  bool sessionAction(VoidCallback action) {
    if (app.repo.isWriting) {
      saveProgress();
      return false;
    }
    try {
      action();
      return true;
    } on SessionChangedException {
      if (mounted) setState(adoptUpdatedSession);
      return false;
    }
  }

  bool recordTargetLookup(String wordId) {
    if (session.stage != SessionStage.quiz ||
        session.currentQuestion?.wordId != wordId) {
      return true;
    }
    final recorded = sessionAction(() => app.repo.markHint(session));
    if (recorded && mounted) setState(() {});
    return recorded;
  }

  bool saveProgress() {
    if (sessionUnavailable) return false;
    if (app.repo.isWriting) {
      if (!waitingToSave) {
        waitingToSave = true;
        unawaited(
          app.repo.writesReady.then((_) {
            waitingToSave = false;
            if (mounted) saveProgress();
          }),
        );
      }
      return false;
    }
    return sessionAction(() => app.repo.saveSession(session));
  }

  void leaveStudy() {
    if (studyActionRunning) return;
    draftTimer?.cancel();
    if (saveProgress()) Navigator.pop(context);
  }

  bool get canLockListening =>
      !studyActionRunning &&
      !sessionUnavailable &&
      session.stage == SessionStage.quiz &&
      session.currentQuestion?.question.kind == QuizKind.listening &&
      session.currentQuestion?.question.hasAnswerableChoices == true &&
      session.listeningResponse?.playbackStarted == true &&
      session.listeningResponse?.lockedAnswer == null;

  bool get canSubmitQuiz {
    if (studyActionRunning ||
        sessionUnavailable ||
        session.stage != SessionStage.quiz) {
      return false;
    }
    final question = session.currentQuestion?.question;
    if (question == null ||
        !question.hasAnswerableChoices ||
        question.kind == QuizKind.meaning && !showChoices ||
        question.meaningAnswer != null && meaning == null) {
      return false;
    }
    final response = session.listeningResponse;
    return question.kind != QuizKind.listening ||
        response?.playbackStarted == true &&
            response?.lockedAnswer != null &&
            response?.contextPlaybackStarted == true;
  }

  KeyEventResult handleStudyKey(FocusNode node, KeyEvent event) {
    final playbackKey = event.logicalKey == LogicalKeyboardKey.f2;
    if (event.logicalKey != LogicalKeyboardKey.enter &&
        event.logicalKey != LogicalKeyboardKey.numpadEnter &&
        !playbackKey) {
      return KeyEventResult.ignored;
    }
    if (ModalRoute.of(context)?.isCurrent != true ||
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isAltPressed ||
        HardwareKeyboard.instance.isMetaPressed ||
        HardwareKeyboard.instance.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    // Let the platform finish its candidate selection. In particular, the
    // Windows input action below must not turn that confirmation into a quiz.
    if (focus.hasPrimaryFocus &&
        answer.value.composing.isValid &&
        !answer.value.composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    final primary = FocusManager.instance.primaryFocus;
    final editable = primary?.context
        ?.findAncestorWidgetOfExactType<EditableText>();
    if (editable != null && editable.controller != answer) {
      return KeyEventResult.ignored;
    }
    if (playbackKey) {
      final question = session.currentQuestion?.question;
      if (sessionUnavailable ||
          session.stage != SessionStage.quiz ||
          question?.kind != QuizKind.listening ||
          question?.hasAnswerableChoices != true) {
        return KeyEventResult.ignored;
      }
      if (event is KeyRepeatEvent) return KeyEventResult.handled;
      if (event is! KeyDownEvent) return KeyEventResult.ignored;
      unawaited(playListeningQuestion());
      return KeyEventResult.handled;
    }
    // A held key must not activate the newly displayed Continue/next question,
    // including when a normal Tab-focused button owns the primary focus.
    if (event is KeyRepeatEvent) return KeyEventResult.handled;
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (primary != focus &&
        primary != studyKeyboardFocus &&
        primary != primaryActionFocus) {
      return KeyEventResult.ignored;
    }
    unawaited(primaryStudyAction());
    return KeyEventResult.handled;
  }

  Future<void> primaryStudyAction() async {
    if (studyActionRunning || sessionUnavailable) return;
    switch (session.stage) {
      case SessionStage.teaching:
        final id = session.currentLesson;
        if (id != null &&
            app.repo.displayWordForSessionSense(session, id) != null) {
          await advanceTeaching();
        }
      case SessionStage.quiz:
        final question = session.currentQuestion?.question;
        if (question != null && !question.hasAnswerableChoices) {
          await skipUnanswerableQuestion();
        } else if (question?.kind == QuizKind.meaning && !showChoices) {
          setState(() => showChoices = true);
        } else if (question?.kind == QuizKind.listening &&
            session.listeningResponse?.lockedAnswer == null) {
          await lockListening();
        } else {
          await submit();
        }
      case SessionStage.feedback:
        await continueFeedback();
      case SessionStage.result:
        break;
    }
  }

  bool get hasEditableQuestion {
    final question = session.currentQuestion?.question;
    return session.stage == SessionStage.quiz &&
        question != null &&
        question.hasAnswerableChoices &&
        !(question.kind == QuizKind.meaning && !showChoices) &&
        !(question.choices.isNotEmpty && question.kind != QuizKind.listening) &&
        !(question.kind == QuizKind.listening &&
            session.listeningResponse?.lockedAnswer != null);
  }

  void restoreStudyKeyboardFocus() {
    if (Theme.of(context).platform != TargetPlatform.windows) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (hasEditableQuestion && focus.context != null) {
        focus.requestFocus();
      } else if (studyKeyboardFocus.context != null) {
        studyKeyboardFocus.requestFocus();
      }
    });
  }

  Future<void> advanceTeaching() => studyAction(() {
    app.repo.advanceTeaching(session);
    app.saved(refreshView: false, syncImmediately: false);
    setState(() {});
  });

  Future<void> continueFeedback() async {
    if (studyActionRunning || session.stage != SessionStage.feedback) return;
    await studyAction(() {
      app.repo.advanceFeedback(session);
      app.saved(refreshView: false);
      setState(() {});
    });
  }

  Future<void> skipUnanswerableQuestion() async {
    if (studyActionRunning ||
        session.stage != SessionStage.quiz ||
        session.currentQuestion?.question.hasAnswerableChoices != false) {
      return;
    }
    await studyAction(() {
      draftTimer?.cancel();
      app.repo.submit(
        session,
        answer.text,
        meaningAnswer: meaning,
        disputed: true,
        listeningSkipped:
            session.currentQuestion?.question.kind == QuizKind.listening,
        deferPlan: true,
      );
      app.saved(refreshView: false);
      focus.unfocus();
      setState(() {});
    });
  }

  Future<void> studyAction(
    FutureOr<void> Function() action, {
    bool requiresLearningView = true,
  }) async {
    if (studyActionRunning) return;
    final original = session;
    final originalIndex = session.index;
    final originalStage = session.stage;
    setState(() {
      studyActionRunning = true;
      preparingStudyView =
          app.repo.isWriting ||
          requiresLearningView && app.learningViewPreparing;
    });
    await runAction(context, () async {
      try {
        if (app.repo.isWriting) {
          await app.repo.writesReady;
          if (!mounted) return;
        }
        if (requiresLearningView && !await app.ensureLearningView()) return;
        if (!mounted) return;
        if (!identical(session, original) ||
            session.index != originalIndex ||
            session.stage != originalStage ||
            !app.repo.sessionIsCurrent(original)) {
          setState(adoptUpdatedSession);
          return;
        }
        // Dialogs and native playback may remain open; they are not data
        // preparation. Reentrancy stays blocked without an endless spinner.
        setState(() => preparingStudyView = false);
        await action();
      } on SessionChangedException {
        if (mounted) setState(adoptUpdatedSession);
      } on RepoWriteInProgressException {
        await app.repo.writesReady;
        if (mounted) setState(adoptUpdatedSession);
      } finally {
        try {
          if (mounted) {
            if (session.stage == SessionStage.feedback) {
              unawaited(
                app.ensureLearningView().then<void>(
                  (_) {
                    if (mounted) setState(() {});
                  },
                  onError: (Object error, StackTrace stack) {
                    // The saved answer remains visible. Continue offers the normal
                    // preparation retry; a background failure is not a failed save.
                  },
                ),
              );
            } else if (requiresLearningView) {
              setState(() {
                // Continue retains its saved feedback until the next question
                // has passed preparation. Replaying audio on the same quiz
                // does not replace that already usable page with a loader.
                preparingStudyView =
                    originalStage == SessionStage.feedback ||
                    app.learningViewPreparing;
              });
              await app.ensureLearningView();
            }
          }
        } finally {
          if (mounted) {
            setState(() {
              studyActionRunning = false;
              preparingStudyView = false;
            });
            if (session.stage != originalStage ||
                session.index != originalIndex) {
              restoreStudyKeyboardFocus();
            }
          }
        }
      }
    });
  }

  void prepare() {
    if (app.repo.isWriting) return;
    if (!app.repo.sessionIsCurrent(session)) adoptUpdatedSession();
    if (sessionUnavailable) return;
    if (app.repo.reconcileSessionContent(session)) {
      draftTimer?.cancel();
      preparedQuestion = null;
      if (session.stage == SessionStage.result) {
        app.repo.completeSession(session);
      } else {
        app.repo.saveSession(session);
      }
    }
    final id = '${session.index}|${session.currentQuestion?.question.id ?? ''}';
    if (preparedQuestion != id) {
      preparedQuestion = id;
      answer.text = session.draft;
      showChoices = session.draft.isNotEmpty;
      meaning = session.meaningDraft.isEmpty ? null : session.meaningDraft;
    }
  }

  Future<void> submit() async {
    if (!canSubmitQuiz) return;
    final submittedAnswer = answer.text;
    final submittedMeaning = meaning;
    if (submittedAnswer.trim().isEmpty) {
      message(context, '先填写答案。');
      return;
    }
    final q = session.currentQuestion?.question;
    if (q?.meaningAnswer != null && submittedMeaning == null) {
      message(context, '请选择语境含义。');
      return;
    }
    await studyAction(() {
      draftTimer?.cancel();
      app.repo.submit(
        session,
        submittedAnswer,
        meaningAnswer: submittedMeaning,
        deferPlan: true,
      );
      app.saved(refreshView: false);
      focus.unfocus();
      setState(() {});
    });
  }

  Future<void> lockListening() async {
    if (!canLockListening) return;
    final submittedAnswer = answer.text;
    if (submittedAnswer.trim().isEmpty) {
      message(context, '先填写答案。');
      return;
    }
    await studyAction(() {
      draftTimer?.cancel();
      app.repo.lockListeningAnswer(session, submittedAnswer);
      app.saved(refreshView: false);
      focus.unfocus();
      setState(() => meaning = null);
      restoreStudyKeyboardFocus();
    }, requiresLearningView: false);
  }

  Future<void> playListeningQuestion() async {
    if (studyActionRunning ||
        sessionUnavailable ||
        session.stage != SessionStage.quiz) {
      return;
    }
    final current = session.currentQuestion;
    if (current == null ||
        current.question.kind != QuizKind.listening ||
        !current.question.hasAnswerableChoices) {
      return;
    }
    final q = current.question;
    final operationSession = session;
    final currentIndex = session.index;
    final locked = session.listeningResponse?.lockedAnswer != null;
    final sourceWord = app.repo.listeningWordForSessionSense(
      session,
      current.senseId,
    );
    final sourceSense = sourceWord?.senses
        .where((sense) => sense.id == current.senseId)
        .firstOrNull;
    final uk = app.repo.localSettings['accent'] == 'uk';
    final wordAudio =
        sourceWord?.audioForSense(sourceSense, uk ? 'uk' : 'us') ?? '';
    // Busy playback temporarily disables Lock/Submit. Move its keyboard focus
    // to the study container first, so Flutter does not send it to an old radio.
    // Restore it only if the user has not moved focus during native preparation.
    final restorePrimary = primaryActionFocus.hasPrimaryFocus;
    if (restorePrimary) studyKeyboardFocus.requestFocus();
    await studyAction(() async {
      final started = await app.play(locked ? q.audio : wordAudio);
      if (started &&
          mounted &&
          identical(session, operationSession) &&
          session.stage == SessionStage.quiz &&
          session.currentQuestion?.question.id == q.id &&
          session.index == currentIndex) {
        if (locked) {
          app.repo.markListeningContextPlayed(operationSession);
        } else {
          app.repo.markListeningPlayed(
            operationSession,
            audioPath: wordAudio,
            audioAccent: uk ? 'uk' : 'us',
          );
        }
        app.saved(refreshView: false, syncImmediately: false);
        setState(() {});
      }
    }, requiresLearningView: false);
    if (restorePrimary && mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            identical(session, operationSession) &&
            session.stage == SessionStage.quiz &&
            session.index == currentIndex &&
            session.currentQuestion?.question.id == q.id &&
            ModalRoute.of(context)?.isCurrent == true &&
            studyKeyboardFocus.hasPrimaryFocus &&
            primaryActionFocus.canRequestFocus) {
          primaryActionFocus.requestFocus();
        }
      });
    }
  }

  String quizPrompt(QuizQuestion question) {
    if (question.kind == QuizKind.listening) {
      return '先听单词并输入英语答案，锁定后再听句子，选择它在句中的含义。';
    }
    if (session.blindTest && question.kind == QuizKind.recall) {
      // A semantic cue defines the retrieval task; the English target remains
      // hidden. Removing that cue makes many authored clozes underdetermined.
      return question.prompt
          .replaceFirst('用本义项目标词填空（', '根据语境填词，表达“')
          .replaceFirst('）：\n', '”：\n');
    }
    return question.prompt
        .replaceFirst('用本义项目标词填空', '填入单词')
        .replaceFirst(
          '听完整句子，输入正在检验的目标词，再回想并核对它在这句话中的含义；文字和释义在提交后显示。',
          '听句子，输入合适的单词并选择它的意思。',
        );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: app,
    builder: (context, _) {
      // Session adoption and question binding do not read the history projection.
      // Do this for feedback too: a synced winner must not leave an old feedback
      // page permanently attached to a session it no longer represents.
      prepare();
      final attempt = session.lastAttempt;
      final current = session.currentQuestion;
      final savedFeedback =
          session.stage == SessionStage.feedback &&
          attempt != null &&
          current != null &&
          attempt.questionId == current.question.id &&
          attempt.senseId == current.senseId &&
          !app.repo.isWriting &&
          app.repo.sessionIsCurrent(session);
      // A frozen quiz already contains its prompt, choices and listening lock.
      // Refreshing unrelated progress must not take away its keyboard or wait
      // for the whole history before starting its local audio. Submission and
      // Continue explicitly prepare the progress they actually need.
      final savedQuiz =
          session.stage == SessionStage.quiz &&
          current != null &&
          !app.repo.isWriting &&
          app.repo.sessionIsCurrent(session);
      // Keep this parent mounted across submit, writes and Continue. Its cached
      // page keeps the saved feedback visible while the next question prepares.
      return PreparedLearningView(
        app: app,
        busy: preparingStudyView && !savedFeedback,
        readyWithoutProjection: savedFeedback || savedQuiz,
        builder: studyPage,
      );
    },
  );

  Widget studyPage(BuildContext context) {
    if (!app.repo.learningViewIsCurrent &&
        session.stage != SessionStage.feedback &&
        session.stage != SessionStage.quiz) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(
            runAction(context, () async {
              await app.ensureLearningView();
            }),
          );
        }
      });
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (sessionUnavailable) {
      return Scaffold(
        appBar: AppBar(title: const Text('学习进度已更新')),
        body: Center(
          child: FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('返回今日安排，继续当前进度'),
          ),
        ),
      );
    }
    return Focus(
      focusNode: studyKeyboardFocus,
      autofocus:
          Theme.of(context).platform != TargetPlatform.windows ||
          !hasEditableQuestion,
      onKeyEvent: handleStudyKey,
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, result) {
          // Resolve a remote conflict while this route still owns its draft.
          // A save after didPop cannot keep input in a State being destroyed.
          if (!didPop) leaveStudy();
        },
        child: Scaffold(
          appBar: AppBar(
            title: Text(
              session.blindTest
                  ? session.stage == SessionStage.result
                        ? '盲测结果'
                        : '词汇盲测 · 已答 ${session.attempts.where((a) => activeSense(a.senseId)).length}/$activeQuestionCount 题'
                  : switch (session.stage) {
                      SessionStage.teaching =>
                        '学习 · $activeLessonNumber/$activeLessonCount',
                      SessionStage.quiz =>
                        '${kindLabel(session.currentQuestion?.question.kind ?? QuizKind.recall)} · $activeQuestionNumber/$activeQuestionCount',
                      SessionStage.feedback => '作答反馈',
                      SessionStage.result => '小组结果',
                    },
            ),
            actions: [
              TextButton(onPressed: leaveStudy, child: const Text('稍后继续')),
            ],
          ),
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 850),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 10, 20, 32),
                children: [
                  if (sessionUpdated)
                    panel([
                      const Text('本组进度已更新，已恢复到最新位置。'),
                      if (interruptedDraft != null)
                        TextButton(
                          onPressed: () => showDialog<void>(
                            context: context,
                            builder: (c) => AlertDialog(
                              title: const Text('更新前的未提交输入'),
                              content: SelectableText(interruptedDraft!),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(c),
                                  child: const Text('关闭'),
                                ),
                              ],
                            ),
                          ),
                          child: const Text('查看保留的输入'),
                        ),
                    ]),
                  ...switch (session.stage) {
                    SessionStage.teaching => teaching(),
                    SessionStage.quiz => quiz(),
                    SessionStage.feedback => feedback(),
                    SessionStage.result => result(),
                  },
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> teaching() {
    final id = session.currentLesson ?? '';
    final word = app.repo.displayWordForSessionSense(session, id);
    final sense = word?.senses.where((sense) => sense.id == id).firstOrNull;
    if (word == null || sense == null) {
      return [const Text('这次学习所需内容版本缺失，请回到设置导入完整备份。')];
    }
    final required =
        session.requiredKindsBySense[id]?.toSet() ??
        session.questions
            .where((q) => q.senseId == id)
            .map((q) => q.question.kind)
            .toSet();
    return [
      panel(
        required.length == QuizKind.values.length
            ? [WordCard(app: app, word: word, sense: sense, compact: true)]
            : focusedLesson(word, sense, required),
      ),
      TextButton.icon(
        onPressed: () => Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => WordScreen(app: app, word: word),
          ),
        ),
        icon: const Icon(Icons.menu_book_outlined),
        label: const Text('查看完整词条'),
      ),
      const SizedBox(height: 12),
      FilledButton(
        focusNode: primaryActionFocus,
        onPressed: studyActionRunning ? null : advanceTeaching,
        child: Text(
          session.lessonIndex + 1 < session.lessonSenseIds.length
              ? '下一个义项'
              : session.targetDisclosed
              ? '开始练习'
              : '开始检验',
        ),
      ),
    ];
  }

  List<Widget> focusedLesson(
    WordEntry word,
    SenseEntry sense,
    Set<QuizKind> required,
  ) {
    final planned = session.questions.where((q) => q.senseId == sense.id);
    final plannedContexts = planned.map((q) => q.question.context).toSet();
    // Use supporting material outside this session's test contexts rather
    // than consuming a formal listening variant as teaching material.
    final example = sense.examples
        .where((entry) => !plannedContexts.contains(entry['en']?.toString()))
        .firstOrNull;
    final sentence = (example?['en'] ?? '').toString();
    final translation = (example?['zh'] ?? '').toString();
    final accent = app.repo.localSettings['accent'] == 'uk' ? 'uk' : 'us';
    final audio = word.audioForSense(sense, accent);
    return [
      titleLine('补学：${required.map(kindLabel).join('、')}'),
      Text(
        word.lemma,
        style: const TextStyle(fontFamily: 'serif', fontSize: 32),
      ),
      if (required.contains(QuizKind.listening) &&
          senseReadingForm(word, sense) != null)
        Text('本义读音 ${senseReadingForm(word, sense)}'),
      if (required.contains(QuizKind.meaning) ||
          required.contains(QuizKind.recall))
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Text(sense.definitionZh, style: const TextStyle(fontSize: 22)),
        ),
      if (required.contains(QuizKind.listening))
        Wrap(
          spacing: 8,
          children: [
            if (audio.isNotEmpty)
              OutlinedButton.icon(
                onPressed: () => studyAction(
                  () => app.play(audio),
                  requiresLearningView: false,
                ),
                icon: const Icon(Icons.volume_up_outlined),
                label: const Text('播放词音'),
              ),
          ],
        ),
      if (required.contains(QuizKind.recall) && sense.collocations.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: collocationLine(app, sense, sense.collocations.first),
        ),
      if (sentence.isNotEmpty) ...[
        const SizedBox(height: 12),
        LookupText(sentence, app: app),
        if (translation.isNotEmpty) Text(translation),
      ],
    ];
  }

  List<Widget> quiz() {
    final current = session.currentQuestion;
    if (current == null) {
      return [
        FilledButton(
          onPressed: studyActionRunning
              ? null
              : () => studyAction(() {
                  app.repo.completeSession(session);
                  app.saved(refreshView: false);
                  setState(() {});
                }),
          child: const Text('查看结果'),
        ),
      ];
    }
    final q = current.question;
    if (!q.hasAnswerableChoices) {
      return [
        panel([
          const Text('这道题选项不完整，跳过不会记错。'),
          const SizedBox(height: 18),
          FilledButton(
            focusNode: primaryActionFocus,
            onPressed: studyActionRunning ? null : skipUnanswerableQuestion,
            child: const Text('跳过此题'),
          ),
        ]),
      ];
    }
    final currentIndex = session.index;
    final listening = q.kind == QuizKind.listening;
    final response = session.listeningResponse;
    final locked = response?.lockedAnswer != null;
    final playbackStarted = response?.playbackStarted == true;
    final contextStarted = response?.contextPlaybackStarted == true;
    final seed = (session.id + q.id).codeUnits.fold<int>(
      0,
      (a, b) => ((a * 31) + b) & 0x7fffffff,
    );
    final choices = List<String>.from(q.choices)..shuffle(Random(seed));
    final meanings = List<String>.from(q.meaningChoices)
      ..shuffle(Random(seed + 1));
    return [
      if (session.targetDisclosed)
        const Padding(
          padding: EdgeInsets.only(bottom: 12),
          child: Text('本次为单词练习，不能据此确认掌握。'),
        ),
      panel([
        LookupText(
          quizPrompt(q),
          app: app,
          style: const TextStyle(fontSize: 21, height: 1.6),
        ),
        if (!listening && q.supportZh?.trim().isNotEmpty == true) ...[
          const SizedBox(height: 12),
          Text(q.supportZh!, style: const TextStyle(fontSize: 17, height: 1.6)),
        ],
        if (q.kind == QuizKind.listening) ...[
          const SizedBox(height: 22),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: playListeningQuestion,
              icon: const Icon(Icons.volume_up_rounded),
              label: Text(locked ? '播放句子' : '播放单词'),
            ),
          ),
          if (Theme.of(context).platform == TargetPlatform.windows)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text('F2：播放／重播当前语音'),
            ),
          if (app.repo.listeningWordInputNeedsReview(session)) ...[
            const SizedBox(height: 12),
            const Text('本题已使用旧词音，英语输入保持。完成本组后可在词库复听修正音，后续听辨复核使用新音。'),
          ],
        ],
        const SizedBox(height: 24),
        if (q.kind == QuizKind.meaning && !showChoices) ...[
          OutlinedButton(
            focusNode: primaryActionFocus,
            onPressed: () => setState(() => showChoices = true),
            child: const Text('我已回想，核对含义'),
          ),
        ] else if (q.choices.isNotEmpty && !listening) ...[
          for (final choice in choices)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: SizedBox(
                width: double.infinity,
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    alignment: Alignment.centerLeft,
                    backgroundColor: answer.text == choice
                        ? Theme.of(context).colorScheme.primaryContainer
                        : null,
                  ),
                  onPressed: () => sessionAction(() {
                    answer.text = choice;
                    session.draft = choice;
                    app.repo.saveSession(session);
                    setState(() {});
                  }),
                  child: Text(choice),
                ),
              ),
            ),
        ] else
          TextField(
            controller: answer,
            focusNode: focus,
            autofocus: Theme.of(context).platform == TargetPlatform.windows,
            autocorrect: false,
            enableSuggestions: false,
            textInputAction: TextInputAction.done,
            keyboardType: TextInputType.text,
            readOnly: listening && locked,
            decoration: InputDecoration(
              labelText: listening && locked ? '已锁定的英语答案' : '你的答案',
              hintText: '输入英文单词',
            ),
            // Windows Enter belongs to the physical-key handler above. Its
            // IME may send an editing action after committing a candidate;
            // that action must never be a second submit/lock entry point.
            onEditingComplete: () {},
            onSubmitted: (_) {
              if (Theme.of(context).platform == TargetPlatform.windows ||
                  session.stage != SessionStage.quiz ||
                  session.index != currentIndex ||
                  session.currentQuestion?.question.id != q.id) {
                return;
              }
              unawaited(listening && !locked ? lockListening() : submit());
            },
            onChanged: listening && locked
                ? null
                : (v) {
                    session.draft = v;
                    draftTimer?.cancel();
                    draftTimer = Timer(
                      const Duration(milliseconds: 350),
                      saveProgress,
                    );
                  },
          ),
        if (listening && !locked) ...[
          const SizedBox(height: 18),
          FilledButton(
            focusNode: primaryActionFocus,
            onPressed: canLockListening ? lockListening : null,
            child: const Text('锁定英语答案'),
          ),
        ],
        if (q.meaningAnswer != null &&
            (!listening || (locked && contextStarted))) ...[
          const SizedBox(height: 18),
          const Text('结合听到的语境，选择含义：'),
          RadioGroup<String>(
            groupValue: meaning,
            onChanged: (v) => sessionAction(() {
              session.meaningDraft = v ?? '';
              app.repo.saveSession(session);
              setState(() => meaning = v);
            }),
            child: Column(
              children: [
                for (final choice in meanings)
                  RadioListTile<String>(title: Text(choice), value: choice),
              ],
            ),
          ),
        ],
        const SizedBox(height: 22),
        if ((!listening || locked) &&
            (q.kind != QuizKind.meaning || showChoices))
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              focusNode: primaryActionFocus,
              onPressed: canSubmitQuiz ? submit : null,
              child: const Text('提交答案'),
            ),
          ),
      ]),
      Wrap(
        spacing: 8,
        children: [
          if (session.blindTest)
            TextButton(
              onPressed: listening && !playbackStarted
                  ? null
                  : () => studyAction(() {
                      draftTimer?.cancel();
                      if (listening) {
                        app.repo.skipListeningAnswer(session, deferPlan: true);
                      } else {
                        app.repo.submit(session, '', deferPlan: true);
                      }
                      app.saved(refreshView: false);
                      focus.unfocus();
                      setState(() {});
                    }),
              child: const Text('想不起来，下一题'),
            ),
          if (!session.blindTest)
            TextButton(
              onPressed: () => studyAction(() async {
                app.repo.markHint(session);
                final hintText =
                    '目标答案：${q.answer}\n${app.repo.feedbackForSessionQuestion(session, current)}';
                app.saved(refreshView: false);
                setState(() {});
                await showDialog(
                  context: context,
                  builder: (c) => AlertDialog(
                    title: const Text('本题提示'),
                    content: Text(hintText),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(c),
                        child: const Text('返回作答'),
                      ),
                    ],
                  ),
                );
              }),
              child: const Text('看提示'),
            ),
          if (!session.blindTest)
            TextButton(
              onPressed: () => studyAction(() async {
                app.repo.markHint(session);
                app.saved(refreshView: false);
                setState(() {});
                final word = app.repo.word(current.wordId);
                if (word != null) {
                  await Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => WordScreen(app: app, word: word),
                    ),
                  );
                }
              }),
              child: const Text('查词'),
            ),
          TextButton(
            onPressed: () => studyAction(() async {
              final targetSession = session;
              final targetIndex = session.index;
              if (await confirm(
                context,
                '题目有问题',
                '本题暂挂，保留争议记录，不记真实错误。',
                action: '暂挂并继续',
              )) {
                if (!mounted) return;
                if (!identical(session, targetSession) ||
                    session.index != targetIndex) {
                  return;
                }
                app.repo.submit(
                  targetSession,
                  answer.text,
                  disputed: true,
                  meaningAnswer: meaning,
                  deferPlan: true,
                );
                app.saved(refreshView: false);
                setState(() {});
              }
            }),
            child: const Text('暂挂'),
          ),
        ],
      ),
      if (session.hinted)
        const Padding(
          padding: EdgeInsets.only(top: 8),
          child: Text('已查看本题提示或目标词条，本题不计独立通过。'),
        ),
      if (listening && response?.legacyExposed == true)
        const Padding(
          padding: EdgeInsets.only(top: 8),
          child: Text('这道旧草稿曾可能显示含义选项，本次作答不计独立通过。'),
        ),
      if (listening && response?.conflict == true)
        const Padding(
          padding: EdgeInsets.only(top: 8),
          child: Text('不同设备锁定了不同答案，本题保留为争议，需重新检验。'),
        ),
    ];
  }

  List<Widget> feedback() {
    final attempt = session.lastAttempt!;
    final current = session.currentQuestion!;
    final question = current.question;
    final displayKey =
        '${attempt.eventId}|${app.repo.contentVersion}|${attempt.feedback}';
    if (feedbackDisplayKey != displayKey) {
      feedbackDisplayKey = displayKey;
      final enriched = app.repo.feedbackForSessionQuestion(session, current);
      // Retain diagnostics already saved with the attempt, including a content
      // dispute, while restoring compatible Chinese additions to its sentence.
      feedbackDisplay =
          question.feedback.isNotEmpty &&
              attempt.feedback.endsWith(question.feedback)
          ? '${attempt.feedback.substring(0, attempt.feedback.length - question.feedback.length)}$enriched'
          : attempt.feedback.isEmpty
          ? enriched
          : attempt.feedback;
    }
    final saved = app.repo.answerById(attempt.eventId)?.payload ?? const {};
    final rawAnswer = saved['raw_answer']?.toString() ?? attempt.rawAnswer;
    final meaningAnswer = saved['meaning_answer']?.toString();
    final audioAccent = jsonMap(
      saved['listening_response'],
    )['word_audio_accent']?.toString();
    final skipped = saved['listening_skipped'] == true;
    final listening = question.kind == QuizKind.listening;
    final responseComplete =
        !listening ||
        question.meaningAnswer == null ||
        saved.containsKey('meaning_answer');
    // Correctness and independent evidence are separate. In particular, hints
    // take priority in evaluate(), so a hinted record alone cannot say correct.
    final correctness = LearningEngine.evaluate(
      question,
      skipped ? '' : rawAnswer,
      meaningAnswer: meaningAnswer,
      wordAudioAccent: audioAccent,
    );
    final englishCorrectness = listening
        ? LearningEngine.evaluate(
            question,
            skipped ? '' : rawAnswer,
            meaningAnswer: question.meaningAnswer,
            wordAudioAccent: audioAccent,
          )
        : null;
    final meaningCorrect =
        question.meaningAnswer != null &&
        LearningEngine.normalize(meaningAnswer ?? '', question) ==
            LearningEngine.normalize(question.meaningAnswer!, question);
    // The transaction has already saved this answer. Showing its correctness
    // must not wait for the whole-history learning projection to be rebuilt.
    final effective = app.repo.learningViewIsCurrent
        ? app.repo
                  .progress(current.senseId)
                  .effectiveOutcomes[attempt.eventId] ??
              attempt.outcome
        : attempt.outcome;
    final heading = effective == AnswerOutcome.disputed
        ? '作答已保存，待复核'
        : !responseComplete
        ? '作答已保存'
        : switch (correctness) {
            AnswerOutcome.independent => '回答正确',
            AnswerOutcome.alternative => '合理替代表达',
            _ => '回答需更正',
          };
    final englishStatus = skipped
        ? '已跳过'
        : englishCorrectness == AnswerOutcome.independent
        ? '正确'
        : englishCorrectness == AnswerOutcome.alternative
        ? '合理替代表达'
        : audioAccent == null &&
              question.acceptedByAccent.values.any(
                (answers) => answers.any(
                  (answer) =>
                      LearningEngine.normalize(answer, question) ==
                      LearningEngine.normalize(rawAnswer, question),
                ),
              )
        ? '原词音口音未记录，需复核'
        : '需更正';
    return [
      panel([
        Icon(
          responseComplete &&
                  correctness == AnswerOutcome.independent &&
                  effective != AnswerOutcome.disputed
              ? Icons.check_circle_outline
              : Icons.info_outline,
          size: 38,
          color: Theme.of(context).colorScheme.primary,
        ),
        const SizedBox(height: 18),
        titleLine(heading),
        if (listening) ...[
          Text(
            '英语答案：${rawAnswer.isEmpty ? '（未填写）' : rawAnswer}（$englishStatus）',
          ),
          if (question.meaningAnswer != null)
            Text(
              !saved.containsKey('meaning_answer')
                  ? '所选含义：未记录，需复核'
                  : '所选含义：${meaningAnswer?.isNotEmpty == true ? meaningAnswer : '（未选择）'}（${skipped
                        ? '已跳过'
                        : meaningCorrect
                        ? '正确'
                        : '需更正'}）',
            ),
        ] else
          Text('你的答案：${rawAnswer.isEmpty ? '（未填写）' : rawAnswer}'),
        if (question.meaningAnswer != null)
          Text(
            effective == AnswerOutcome.disputed
                ? '原题所列含义：${question.meaningAnswer}（此题待复核）'
                : '本句正确含义：${question.meaningAnswer}',
          ),
        if (effective == AnswerOutcome.disputed && effective != attempt.outcome)
          const Text('这次作答的判定已更新，原回答已保留。'),
        const SizedBox(height: 18),
        LookupText(
          feedbackDisplay,
          app: app,
          style: const TextStyle(fontSize: 21, height: 1.6),
        ),
        const SizedBox(height: 20),
        const Text('作答已保存到本机。'),
      ]),
      FilledButton(
        focusNode: primaryActionFocus,
        onPressed: studyActionRunning ? null : continueFeedback,
        child: const Text('继续'),
      ),
      TextButton(
        onPressed: () => studyAction(() async {
          await report(
            context,
            app,
            current.wordId,
            senseId: current.senseId,
            questionId: current.question.id,
            eventId: attempt.eventId,
          );
          if (mounted) {
            // report() already disputes the explicitly captured event. A
            // remote advance during that dialog must not dispute a newer
            // lastAttempt through the mutable active-session getter.
            setState(() {});
          }
        }),
        child: const Text('对此判分有争议'),
      ),
    ];
  }

  List<Widget> result() => [
    titleLine(
      session.blindTest ? '盲测完成' : '这一组已结束',
      subtitle: session.blindTest
          ? '三维通过的义项进入复习，其余保留待补学。可继续盲测其他词。'
          : session.targetDisclosed
          ? '练习已保存。混合盲测会从全词库抽取尚未确认掌握的义项。'
          : '独立通过、回忆恢复与待复核分别记录',
    ),
    for (final id in session.senseIds.where(
      (id) => app.repo.sense(id)?.hasAllDimensions == true,
    ))
      panel([
        Text(
          app.repo.wordForSense(id)?.lemma ?? id,
          style: const TextStyle(fontSize: 29, fontFamily: 'serif'),
        ),
        const SizedBox(height: 14),
        for (final kind in QuizKind.values)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Expanded(child: Text(kindLabel(kind))),
                Text(_resultLabel(id, kind)),
              ],
            ),
          ),
        if (session.blindTest)
          ExpansionTile(
            title: const Text('查看本词作答'),
            children: [
              for (final attempt in session.attempts.where(
                (a) => a.senseId == id,
              ))
                if (session.questions
                        .where(
                          (q) =>
                              q.question.id == attempt.questionId &&
                              q.senseId == attempt.senseId,
                        )
                        .firstOrNull
                    case final question?)
                  ListTile(
                    title: Text(
                      '${kindLabel(question.question.kind)} · ${attempt.rawAnswer.isEmpty ? '未能作答' : attempt.rawAnswer}',
                    ),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          app.repo.feedbackForSessionQuestion(
                            session,
                            question,
                          ),
                        ),
                        TextButton(
                          key: ValueKey('blind-dispute-${attempt.eventId}'),
                          onPressed: () async {
                            await report(
                              context,
                              app,
                              question.wordId,
                              senseId: attempt.senseId,
                              questionId: attempt.questionId,
                              eventId: attempt.eventId,
                            );
                            if (mounted) setState(() {});
                          },
                          child: const Text('对此判分有争议'),
                        ),
                      ],
                    ),
                  ),
            ],
          ),
      ]),
    if (session.suspended.any(
      (key) => app.repo.sense(key.split('|').first)?.hasAllDimensions == true,
    ))
      panel([
        Text(
          '${session.suspended.where((key) => app.repo.sense(key.split('|').first)?.hasAllDimensions == true).length} 项尚未完成，已保留到后续任务。',
        ),
      ]),
    if (session.targetDisclosed)
      FilledButton.tonal(
        onPressed: () => _withStudyInteraction(
          app,
          () => studyAction(() async {
            final mixed = await createBlindSessionWithCapacityChoice(
              context,
              app,
            );
            if (mixed == null) {
              return;
            }
            app.saved(refreshView: false);
            if (!mounted) return;
            await Navigator.pushReplacement(
              context,
              MaterialPageRoute(
                builder: (_) => StudyScreen(app: app, session: mixed),
              ),
            );
          }),
        ),
        child: const Text('进入混合盲测'),
      ),
    FilledButton(onPressed: leaveStudy, child: const Text('返回今日安排')),
  ];
  String _resultLabel(String id, QuizKind kind) {
    final attempts = session.attempts
        .where(
          (a) =>
              a.senseId == id &&
              session.questions.any(
                (q) => q.question.id == a.questionId && q.question.kind == kind,
              ),
        )
        .toList();
    if (attempts.isEmpty) return '本组未测';
    final latest = attempts.last;
    final progress = app.repo.progress(id);
    final effective =
        progress.effectiveOutcomes[latest.eventId] ?? latest.outcome;
    if (effective == AnswerOutcome.hinted &&
        app.repo.answerById(latest.eventId)?.payload['spacing_helper'] ==
            true) {
      return '已做间隔复习';
    }
    var recovered = latest.recovered;
    if (effective == AnswerOutcome.independent) {
      final answer = app.repo.answerById(latest.eventId);
      if (answer != null &&
          answer.payload.containsKey('resolves_failure_ids')) {
        // Old saved groups may carry the previous cross-day recovery flag.
        // Derive presentation from the immutable causal records, without
        // rewriting an old answer or trusting its obsolete session snapshot.
        final resolved = stringList(answer.payload['resolves_failure_ids'])
            .toSet();
        recovered = progress.failures[kind]!.any(
          (failure) =>
              failure.learningDay == answer.learningDay &&
              resolved.contains(failure.eventId),
        );
      }
    }
    return switch (effective) {
      AnswerOutcome.independent => recovered ? '回忆恢复' : '独立通过',
      AnswerOutcome.disputed => '争议待复核',
      AnswerOutcome.hinted => session.targetDisclosed ? '已练习 · 待混合检验' : '待独立复测',
      AnswerOutcome.alternative => '合理替代 · 待复测',
      AnswerOutcome.incorrect => '待复测',
    };
  }
}

class SettingsScreen extends StatefulWidget {
  final AppController app;
  final bool embedded;
  const SettingsScreen({super.key, required this.app, this.embedded = false});
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  AppController get app => widget.app;
  bool busy = false;
  Future<void> perform(FutureOr<void> Function() fn, {String? success}) async {
    setState(() => busy = true);
    await runAction(context, fn, success: success);
    if (mounted) setState(() => busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final body = ListenableBuilder(
      listenable: app,
      builder: (_, child) {
        final settings = app.repo.localSettings;
        final sharedSettings = app.repo.sharedSettings;
        // Build only visible settings sections. In particular, opening settings
        // must not construct the offscreen data/history controls and their data.
        final sections = <Widget Function()>[
          () => titleLine('设置'),
          () => panel([
            const Text('外观'),
            const SizedBox(height: 12),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'system', label: Text('系统')),
                ButtonSegment(value: 'light', label: Text('浅色')),
                ButtonSegment(value: 'dark', label: Text('深色')),
              ],
              selected: {settings['theme']?.toString() ?? 'system'},
              onSelectionChanged: (v) => app.setting('theme', v.first),
            ),
            const SizedBox(height: 24),
            const Text('默认词音'),
            const SizedBox(height: 12),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'us', label: Text('美式')),
                ButtonSegment(value: 'uk', label: Text('英式')),
              ],
              selected: {settings['accent']?.toString() ?? 'us'},
              onSelectionChanged: (v) => app.setting('accent', v.first),
            ),
          ]),
          () => panel([
            titleLine('共享学习日'),
            Text(
              '${sharedSettings['learning_timezone']} · 每天 ${sharedSettings['day_start_hour']}:00 换日',
            ),
            const SizedBox(height: 8),
            const Text('旅行不自动改变。修改从下个学习日生效。'),
            if (app.timeZoneWarning != null) Text(app.timeZoneWarning!),
            TextButton(onPressed: learningDay, child: const Text('修改学习日')),
          ]),
          () => ListenableBuilder(
            listenable: app.sync,
            builder: (_, _) => panel([
              titleLine('设备同步', subtitle: app.sync.statusText),
              if (app.sync.boundEndpoint case final endpoint?)
                SelectableText(endpoint),
              Text('待上传 ${app.repo.pendingCount} 条 · 答题后同步，每分钟兜底'),
              if (app.maintenanceError != null) Text(app.maintenanceError!),
              if (app.restorePointError != null) Text(app.restorePointError!),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                children: [
                  FilledButton.tonal(
                    onPressed: busy
                        ? null
                        : () => perform(() => app.sync.syncNow(force: true)),
                    child: const Text('立即同步'),
                  ),
                  if (app.sync.rejectedEvents.isNotEmpty)
                    OutlinedButton(
                      onPressed: busy || app.sync.syncing
                          ? null
                          : () => perform(app.sync.retryRejectedEvents),
                      child: const Text('重试待检查记录'),
                    ),
                  if (app.sync.paired && !app.sync.needsPairing)
                    OutlinedButton(
                      onPressed: busy ? null : pairingCode,
                      child: const Text('添加另一设备'),
                    ),
                  if (!app.sync.paired || app.sync.needsPairing)
                    OutlinedButton(
                      onPressed: busy ? null : claimCode,
                      child: Text(app.sync.paired ? '重新配对' : '输入配对码'),
                    ),
                  if (!app.sync.paired && !app.sync.hasPendingPairing)
                    OutlinedButton(
                      onPressed: busy
                          ? null
                          : () => claimCode(firstDevice: true),
                      child: const Text('连接首台设备'),
                    ),
                  if (app.sync.hasPendingPairing &&
                      app.sync.pendingPairingDeviceId == app.repo.deviceId)
                    OutlinedButton(
                      onPressed: busy
                          ? null
                          : () => perform(
                              app.sync.resumePendingPairing,
                              success: '配对已恢复，历史记录正在同步',
                            ),
                      child: const Text('继续配对'),
                    ),
                  TextButton(
                    onPressed: busy ? null : devices,
                    child: const Text('管理设备'),
                  ),
                ],
              ),
            ]),
          ),
          () => panel([
            titleLine('内容与数据'),
            Text(
              '${app.repo.words.length} 个词 · 内容版本 ${app.repo.contentVersion}',
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton(
                  onPressed: busy ? null : () => importFile(content: true),
                  child: const Text('导入内容包'),
                ),
                OutlinedButton(
                  onPressed: busy
                      ? null
                      : () => perform(() async {
                          final backup = await app.repo.exportBackupFile();
                          try {
                            final saved = await FileExport.saveFile(
                              backup.file,
                              'shici-backup-${DateTime.now().millisecondsSinceEpoch}.zip',
                              'application/zip',
                            );
                            if (saved && context.mounted) {
                              message(context, '完整备份已保存，包含词条和音频。');
                            }
                          } finally {
                            await backup.dispose();
                          }
                        }),
                  child: const Text('导出完整备份'),
                ),
                OutlinedButton(
                  onPressed: busy ? null : () => importFile(content: false),
                  child: const Text('恢复完整备份'),
                ),
                OutlinedButton(
                  onPressed: busy
                      ? null
                      : () => perform(() async {
                          await FileExport.save(
                            Uint8List.fromList(
                              utf8.encode('\uFEFF${app.repo.exportCsv()}'),
                            ),
                            'shici-statistics.csv',
                            'text/csv',
                          );
                        }),
                  child: const Text('导出统计 CSV'),
                ),
                TextButton(
                  onPressed: busy ? null : restorePoints,
                  child: const Text('记录恢复点'),
                ),
                if (app.repo.unfinishedSessions() case final groups
                    when groups.isNotEmpty)
                  TextButton(
                    onPressed: busy ? null : removeUnfinishedGroups,
                    child: Text('移除未完小组（${groups.length}）'),
                  ),
                TextButton(
                  onPressed: busy ? null : archives,
                  child: Text('恢复前记录 ${app.repo.archivedEventCount()} 条'),
                ),
              ],
            ),
            const SizedBox(height: 10),
            const Text('云端恢复点保存记录范围和版本清单。完整词条与音频由本地完整备份保存。'),
          ]),
          if (app.repo.pendingRemoteGeneration != null ||
              app.repo.generationNeedsPublish)
            () => panel([
              titleLine(
                app.repo.generationId == 'initial' ? '学习进度待接入' : '恢复分支待确认',
              ),
              const Text('本机记录已保存。接入已有进度时保留当前词库；恢复操作会先保存快照。'),
              const SizedBox(height: 12),
              if (app.repo.pendingRemoteGeneration != null &&
                  app.repo.pendingPairingGeneration == null &&
                  app.repo.generationId == 'initial')
                FilledButton.tonal(
                  onPressed: busy ? null : joinLearningWorkspace,
                  child: const Text('接入云端并保留本机学习'),
                ),
              if (app.repo.pendingRemoteGeneration != null)
                FilledButton.tonal(
                  onPressed: () => perform(() async {
                    if (await confirm(
                      context,
                      '应用另一设备的恢复',
                      '先保存当前快照，再应用云端当前代次。旧代次作答仍可查阅。',
                      action: '应用恢复',
                    )) {
                      app.repo.applyRemoteGeneration(
                        app.repo.pendingRemoteGeneration!,
                        confirmed: true,
                      );
                      app.saved();
                    }
                  }),
                  child: const Text('应用云端恢复'),
                ),
              if (app.repo.generationNeedsPublish)
                TextButton(
                  onPressed: () => perform(() async {
                    if (await confirm(
                      context,
                      '使用本地恢复分支',
                      '将本地恢复代次设为云端当前代次，其他设备需确认后应用。',
                      action: '使用本地分支',
                    )) {
                      final workspace = await app.sync.fetchWorkspace();
                      final generation = app.repo.generationId;
                      final result = await app.sync.registerGeneration(
                        generation,
                        expectedRevision: (workspace['revision'] as num)
                            .toInt(),
                        config: app.repo.sharedSettings,
                      );
                      if (!app.repo.generationPublished(
                        result,
                        expectedGenerationId: generation,
                      )) {
                        throw StateError('发布期间恢复分支已变化，请检查云端当前分支后重试');
                      }
                      app.saved();
                    }
                  }),
                  child: const Text('使用本地恢复分支'),
                ),
            ]),
          () => const SizedBox(height: 10),
          () => TextButton(
            onPressed: busy
                ? null
                : () => perform(() async {
                    if (await confirm(
                      context,
                      '重置学习进度',
                      '先保存恢复点，再建立新的恢复代次。词库保留，原学习记录进入历史。',
                      action: '重置',
                    )) {
                      app.repo.resetLearning(confirmed: true);
                      app.saved();
                    }
                  }),
            child: const Text('重置学习进度'),
          ),
          if (busy) () => const LinearProgressIndicator(),
          () => const SizedBox(height: 16),
          () => Center(child: Text('拾词 ${app.appVersion}')),
        ];
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 900),
            child: ListView.builder(
              key: const ValueKey('settings-sections'),
              padding: const EdgeInsets.all(20),
              itemCount: sections.length,
              itemBuilder: (_, index) => sections[index](),
            ),
          ),
        );
      },
    );
    return widget.embedded
        ? body
        : Scaffold(
            appBar: AppBar(title: const Text('设置')),
            body: body,
          );
  }

  Future<void> removeUnfinishedGroups() async => perform(() async {
    final generation = app.repo.generationId;
    final ids = app.repo.unfinishedSessions().map((group) => group.id).toList();
    if (ids.isEmpty) return;
    if (!await confirm(
      context,
      '移除未完小组',
      '将移除当前这 ${ids.length} 个未完小组，不会计为学习完成。已有作答和学习记录保留，其他小组不受影响。',
      action: '移除',
    )) {
      return;
    }
    final removed = app.repo.removeUnfinishedSessions(
      ids,
      expectedGenerationId: generation,
    );
    if (removed > 0) app.saved();
    if (mounted) message(context, '已移除 $removed 个未完小组');
  });

  Future<void> learningDay() async {
    final zone = TextEditingController(
      text: app.repo.sharedSettings['learning_timezone'].toString(),
    );
    int hour = (app.repo.sharedSettings['day_start_hour'] as num).toInt();
    await showDialog(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (context, state) => AlertDialog(
          title: const Text('共享学习日'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: zone,
                decoration: const InputDecoration(
                  labelText: 'IANA 时区，例如 Asia/Singapore',
                ),
              ),
              const SizedBox(height: 16),
              DropdownButtonFormField<int>(
                initialValue: hour,
                decoration: const InputDecoration(labelText: '换日小时'),
                items: List.generate(
                  24,
                  (i) => DropdownMenuItem(value: i, child: Text('$i:00')),
                ),
                onChanged: (v) => state(() => hour = v!),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => runAction(context, () {
                app.setting(
                  'learning_timezone',
                  zone.text.trim(),
                  shared: true,
                );
                app.setting('day_start_hour', hour, shared: true);
                app.timeZoneWarning = null;
                Navigator.pop(context);
              }),
              child: const Text('下个学习日生效'),
            ),
          ],
        ),
      ),
    );
    zone.dispose();
  }

  Future<void> pairingCode() async => perform(() async {
    final endpoint = app.sync.credentials!.endpoint;
    final pair = await app.sync.createPairing(
      sharedConfig: app.repo.sharedSettings,
    );
    final code = pair['code'].toString();
    final link = PairingLink(endpoint, code).toString();
    if (!mounted) return;
    await showDialog(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('添加另一设备'),
        content: SizedBox(
          width: 280,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              QrImageView(data: link, size: 190, backgroundColor: Colors.white),
              const SizedBox(height: 16),
              SelectableText(
                code,
                style: const TextStyle(fontSize: 30, letterSpacing: 3),
              ),
              const SizedBox(height: 12),
              SelectableText(endpoint),
              const SizedBox(height: 12),
              const Text('扫码打开链接，或在另一台设备的设置中粘贴链接。配对码一次有效，有效期 10 分钟。'),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: link));
              if (c.mounted) {
                ScaffoldMessenger.of(c)
                    .showSnackBar(const SnackBar(content: Text('已复制配对链接')));
              }
            },
            child: const Text('复制链接'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  });
  Future<void> claimCode({bool firstDevice = false}) async {
    final operation = await showSyncConnection(
      context,
      app.sync,
      app.repo.deviceId,
      firstDevice: firstDevice,
    );
    if (operation != null && mounted) {
      await perform(operation, success: '设备已连接，历史记录正在同步');
    }
  }

  Future<void> joinLearningWorkspace() async => perform(() async {
    final confirmed = await confirm(
      context,
      '接入已有学习进度',
      '将本机已完成的学习纳入云端当前进度，保留原记录与当前词库；不迁入其他设备的旧历史。本机有未完成小组时会保留并提示处理。',
      action: '接入并保留',
    );
    if (!confirmed) return;
    await app.sync.syncNow(force: true);
    if (app.sync.error != null ||
        app.sync.needsPairing ||
        app.sync.needsUpdate) {
      throw StateError('请先完成同步，再接入已有学习进度');
    }
    final workspace = app.sync.workspace;
    final generation = app.repo.pendingRemoteGeneration;
    if (workspace == null || generation == null) return;
    final workspaceRevision = workspace['revision'];
    await app.repo.createRestorePointAsync(reason: 'before_pairing_join');
    if (!mounted || app.repo.isClosed) return;
    if (app.repo.pendingRemoteGeneration != generation ||
        app.sync.workspace?['revision'] != workspaceRevision) {
      throw StateError('同步进度已变化，请重新接入已有学习进度');
    }
    app.repo.joinRemoteGeneration(
      generation,
      workspaceConfig: jsonMap(workspace['config']),
      confirmedLocalMigration: true,
    );
    app.saved();
    if (mounted) message(context, '已接入当前学习进度，本机记录已保留');
  });

  Future<void> devices() async => perform(() async {
    if (!app.sync.paired) throw StateError('请先输入另一设备显示的配对码');
    final list = await app.sync.listDevices();
    if (!mounted) return;
    await showDialog(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('已配对设备'),
        content: SizedBox(
          width: 420,
          child: ListView(
            shrinkWrap: true,
            children: list
                .map(
                  (device) => ListTile(
                    title: Text(device['name'].toString()),
                    subtitle: Text(
                      device['device_id'] == app.repo.deviceId ? '本设备' : '已授权',
                    ),
                    trailing: TextButton(
                      onPressed: () => runAction(c, () async {
                        if (await confirm(
                          c,
                          '撤销设备',
                          '该设备将无法同步，已保存的本地学习仍保留。',
                          action: '撤销',
                        )) {
                          await app.sync.revokeDevice(
                            device['device_id'].toString(),
                          );
                          if (c.mounted) Navigator.pop(c);
                        }
                      }),
                      child: const Text('撤销'),
                    ),
                  ),
                )
                .toList(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  });
  Future<void> importFile({required bool content}) async => perform(() async {
    final selected = await FileImport.openZip();
    if (selected == null) return;
    try {
      if (content) {
        await app.importContentFile(selected.file.path);
        if (mounted) message(context, '内容已更新：${app.repo.words.length} 个词');
      } else {
        final prepared = await app.repo.prepareBackupFile(selected.file.path);
        try {
          final preview = prepared.preview;
          if (!mounted) return;
          if (await confirm(
            context,
            '恢复完整备份',
            '${dateLabel(preview.createdAt)}\n${preview.words} 个词，${preview.events} 条记录，${preview.mediaFiles} 个媒体文件。\n先保存当前快照，再恢复为新代次；设备身份保留。',
            action: '恢复',
          )) {
            await app.repo.restorePreparedBackup(prepared, confirmed: true);
            app.saved();
            if (mounted) message(context, '备份已恢复');
          }
        } finally {
          await prepared.dispose();
        }
      }
    } finally {
      await selected.dispose();
    }
  });
  Future<void> restorePoints() async => perform(() async {
    final local = app.repo.restorePoints();
    List<Map<String, dynamic>> cloud = [];
    var cloudUnavailable = false;
    if (app.sync.paired) {
      try {
        cloud = await app.sync.listRestorePoints();
      } catch (_) {
        cloudUnavailable = true;
      }
    }
    if (!mounted) return;
    await showDialog(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('记录恢复点'),
        content: SizedBox(
          width: 480,
          child: ListView(
            shrinkWrap: true,
            children: [
              const Text('本地恢复点'),
              for (final p in local)
                ListTile(
                  title: Text(dateLabel(p.createdAt)),
                  subtitle: Text('${p.eventCount} 条记录'),
                  trailing: TextButton(
                    onPressed: () async {
                      if (await confirm(
                        c,
                        '恢复记录',
                        '先保存当前快照，再从该恢复点建立新代次。',
                        action: '恢复',
                      )) {
                        try {
                          app.repo.restorePoint(p.id, confirmed: true);
                          app.saved();
                          if (c.mounted) Navigator.pop(c);
                        } catch (e) {
                          if (c.mounted) message(c, e.toString());
                        }
                      }
                    },
                    child: const Text('恢复'),
                  ),
                ),
              const Divider(),
              const Text('云端记录清单（音频保存在本地备份）'),
              if (cloudUnavailable) const Text('云端清单暂未取得。本地恢复点仍可使用，联网后可重试。'),
              for (final p in cloud)
                ListTile(
                  title: Text(
                    jsonMap(p['manifest'])['created_at']?.toString() ??
                        p['point_id'].toString(),
                  ),
                  trailing: TextButton(
                    onPressed: () async {
                      if (await confirm(
                        c,
                        '恢复云端记录',
                        '需要本地已有全部事件和对应内容版本；缺少时先补齐。当前状态先建立恢复点。',
                        action: '恢复',
                      )) {
                        try {
                          await app.sync.syncNow(force: true);
                          app.repo.restoreCloudManifest(p, confirmed: true);
                          app.saved();
                          if (c.mounted) Navigator.pop(c);
                        } catch (e) {
                          if (c.mounted) message(c, e.toString());
                        }
                      }
                    },
                    child: const Text('恢复'),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('关闭'),
          ),
          FilledButton(
            onPressed: () => runAction(c, () async {
              await app.repo.createRestorePointAsync();
              app.saved();
              if (c.mounted) Navigator.pop(c);
            }),
            child: const Text('新建恢复点'),
          ),
        ],
      ),
    );
  });
  Future<void> archives() async {
    final events = app.repo.archivedEvents();
    await showDialog(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('恢复前记录'),
        content: SizedBox(
          width: 480,
          child: ListView(
            shrinkWrap: true,
            children: [
              const Text('这些记录已保留，尚未影响当前进度。完整备份包含历史。'),
              const SizedBox(height: 12),
              for (final e in events.where((e) => e.type == 'answer'))
                ListTile(
                  title: Text(
                    '${app.repo.word(e.payload['word_id'].toString())?.lemma ?? e.payload['word_id']} · ${e.payload['raw_answer']}',
                  ),
                  subtitle: Text(
                    '${dateLabel(e.utc)} · ${e.payload['outcome']}',
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('关闭'),
          ),
          if (events.isNotEmpty)
            FilledButton.tonal(
              onPressed: () => runAction(c, () async {
                if (await confirm(
                  c,
                  '迁入旧代次记录',
                  '将这 ${events.length} 条历史记录引用到当前进度。原回答保留，不生成伪造作答。',
                  action: '确认迁入',
                )) {
                  app.repo.migrateArchivedEvents(
                    events.map((e) => e.eventId).toList(),
                    confirmed: true,
                  );
                  app.saved();
                  if (c.mounted) Navigator.pop(c);
                }
              }),
              child: const Text('迁入当前代次'),
            ),
        ],
      ),
    );
  }
}
