import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';

import '../domain/models.dart';

class InstalledContent {
  final String version;
  final List<WordEntry> words;
  final String? sourceWordsPath;
  final String? expectedBaseVersion;
  final Map<String, List<String>> senseMigrations;
  final Set<String> retiredSenseIds, retiredWordIds;
  InstalledContent(
    this.version,
    this.words, {
    this.sourceWordsPath,
    this.expectedBaseVersion,
    this.senseMigrations = const {},
    this.retiredSenseIds = const {},
    this.retiredWordIds = const {},
  });
}

/// Media is immutable by package digest; old answers can retain old versions.
class ContentPackage {
  static final _operations = <String, Future<void>>{};
  static const _activeEditionName = '.active-version';
  static const mediaSourcesName = '.media-sources.json';
  static final _mediaSources = <String, Map<String, dynamic>>{};
  static final _invalidPathCharacters = RegExp(r'[<>"|?*\x00-\x1f]');
  static final _reservedPathComponent = RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)',
    caseSensitive: false,
  );

  /// Content identity is independent of ZIP layout, compression and timestamp.
  static String semanticSnapshotSha256(Map<String, dynamic> manifest) {
    final snapshot = <String, dynamic>{
      'snapshot_schema': 1,
      for (final key in const [
        'package_id',
        'version',
        'word_count',
        'question_count',
        'audio_count',
        'family_count',
        'license',
        'attribution',
        'files',
      ])
        key: manifest[key],
      'retired_sense_ids': manifest['retired_sense_ids'] ?? const [],
      'retired_word_ids': manifest['retired_word_ids'] ?? const [],
      'sense_migrations': manifest['sense_migrations'] ?? const {},
    };
    Object? canonical(Object? value) {
      if (value is Map) {
        final keys = value.keys.cast<String>().toList()
          ..sort((a, b) {
            final x = utf8.encode(a), y = utf8.encode(b);
            for (var i = 0; i < x.length && i < y.length; i++) {
              if (x[i] != y[i]) return x[i].compareTo(y[i]);
            }
            return x.length.compareTo(y.length);
          });
        return {for (final key in keys) key: canonical(value[key])};
      }
      if (value is List) return value.map(canonical).toList();
      return value;
    }

    return sha256
        .convert(utf8.encode(jsonEncode(canonical(snapshot))))
        .toString();
  }

  static Map<String, dynamic> _readMediaSources(String root, String version) {
    final key = '${Directory(root).absolute.path}|$version';
    final cached = _mediaSources.remove(key);
    if (cached != null) {
      _mediaSources[key] = cached;
      return cached;
    }
    final file = File('$root/versions/$version/$mediaSourcesName');
    final decoded = file.existsSync()
        ? jsonDecode(file.readAsStringSync())
        : null;
    final result = decoded is Map<String, dynamic>
        ? decoded
        : <String, dynamic>{};
    _mediaSources[key] = result;
    while (_mediaSources.length > 2) {
      _mediaSources.remove(_mediaSources.keys.first);
    }
    return result;
  }

  static String _validatedMediaSource(String name, Object? value) {
    if (!_safe(name) ||
        value is! String ||
        !_safe(value) ||
        !value.startsWith('versions/') ||
        value.split('/').length < 4) {
      throw const FormatException('复用音频映射不合法');
    }
    return value;
  }

  /// Logical version paths stay identical for full and delta installations.
  /// A delta's map points directly to a real immutable file, never another map.
  static String resolveMediaPath(String root, String relative) {
    if (!_safe(relative)) throw const FormatException('音频路径不合法');
    final direct = File('$root/$relative');
    if (direct.existsSync()) return direct.path;
    final match = RegExp(r'^versions/([^/]+)/(.+)$').firstMatch(relative);
    if (match == null) return direct.path;
    final sources = _readMediaSources(root, match.group(1)!);
    final name = match.group(2)!;
    final value = sources[name];
    if (value == null && !sources.containsKey(name)) return direct.path;
    final source = _validatedMediaSource(name, value);
    return File('$root/$source').path;
  }

  /// Virtual files are included in full backups under their logical names.
  static Set<String> reusedMediaPaths(String root, String version) {
    final paths = <String>{};
    for (final entry in _readMediaSources(root, version).entries) {
      _validatedMediaSource(entry.key, entry.value);
      paths.add('versions/$version/${entry.key}');
    }
    return paths;
  }

  static void _bindModuleAudio(Object? value, String prefix) {
    if (value is Map) {
      for (final key in value.keys.toList()) {
        // Provenance keeps the remote source filename, not a playable asset.
        if (key == 'source_audio_record') continue;
        final item = value[key];
        final audio =
            key == 'audio' ||
            key == 'audio_us' ||
            key == 'audio_uk' ||
            key == 'path' && item is String && item.startsWith('audio/');
        if (audio && item is String && item.isNotEmpty) {
          if (item.startsWith('versions/')) continue;
          value[key] = '$prefix/$item';
        } else {
          _bindModuleAudio(item, prefix);
        }
      }
    } else if (value is List) {
      for (final item in value) {
        _bindModuleAudio(item, prefix);
      }
    }
  }

  /// Upgrade only legacy unqualified module-media locators, not teaching data.
  static bool bindLegacyModuleAudio(Map<String, dynamic> word) {
    final match = RegExp(r'^(versions/[^/]+)/')
        .firstMatch(word['audio_us']?.toString() ?? '');
    if (match == null) return false;
    final before = jsonEncode(word['modules']);
    final modules = jsonDecode(before);
    _bindModuleAudio(modules, match.group(1)!);
    final changed = before != jsonEncode(modules);
    if (changed) word['modules'] = modules;
    return changed;
  }

  static Future<T> _serialized<T>(String root, Future<T> Function() action) {
    final key = Directory(root).absolute.path.toLowerCase();
    final previous = _operations[key] ?? Future<void>.value();
    final result = previous.then((_) => action());
    final tail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _operations[key] = tail;
    unawaitedCleanup() async {
      await tail;
      if (identical(_operations[key], tail)) _operations.remove(key);
    }

    unawaitedCleanup();
    return result;
  }

  static bool _safe(String path) =>
      path.isNotEmpty &&
      !path.startsWith('/') &&
      !path.contains('\\') &&
      !path.contains(':') &&
      !path
          .split('/')
          .any(
            (part) =>
                part == '..' ||
                part == '.' ||
                part.isEmpty ||
                part.endsWith('.') ||
                part.endsWith(' ') ||
                _invalidPathCharacters.hasMatch(part) ||
                _reservedPathComponent.hasMatch(part),
          );

  static Future<InstalledContent> install(
    List<int> bytes,
    String root, {
    bool activate = true,
    String? currentVersion,
  }) => _serialized(
    root,
    () => Isolate.run(
      () => _install(
        bytes,
        root,
        activate: activate,
        currentVersion: currentVersion,
      ),
    ),
  );

  static Future<InstalledContent> installFile(
    String path,
    String root, {
    bool activate = true,
    String? currentVersion,
  }) => _serialized(
    root,
    () => Isolate.run(
      () => _installFile(
        path,
        root,
        activate: activate,
        currentVersion: currentVersion,
      ),
    ),
  );

  static Future<InstalledContent> stage(
    List<int> bytes,
    String root, {
    String? currentVersion,
  }) => _serialized(
    root,
    () => Isolate.run(
      () => _install(
        bytes,
        root,
        activate: false,
        retainWords: false,
        currentVersion: currentVersion,
      ),
    ),
  );

  /// Production file import returns only immutable paths and small metadata.
  /// The full model remains in workers instead of crossing the UI isolate.
  static Future<InstalledContent> stageFile(
    String path,
    String root, {
    String? currentVersion,
  }) => _serialized(
    root,
    () => Isolate.run(
      () => _installFile(
        path,
        root,
        activate: false,
        retainWords: false,
        currentVersion: currentVersion,
      ),
    ),
  );

  static Future<InstalledContent> _installFile(
    String path,
    String root, {
    required bool activate,
    bool retainWords = true,
    String? currentVersion,
  }) async {
    final input = InputFileStream(path);
    try {
      return await _installArchive(
        ZipDecoder().decodeStream(input),
        () async => (await sha256.bind(File(path).openRead()).first).toString(),
        root,
        activate: activate,
        retainWords: retainWords,
        currentVersion: currentVersion,
      );
    } finally {
      await input.close();
    }
  }

  static Future<InstalledContent> _install(
    List<int> bytes,
    String root, {
    required bool activate,
    bool retainWords = true,
    String? currentVersion,
  }) async {
    final zip = ZipDecoder().decodeBytes(bytes);
    return _installArchive(
      zip,
      () => sha256.convert(bytes).toString(),
      root,
      activate: activate,
      retainWords: retainWords,
      currentVersion: currentVersion,
    );
  }

  static final _editionName = RegExp(r'^[1-9][0-9]{0,8}-[0-9a-f]{16}$');

  static String _edition(Object? number, Object? identity) {
    if (identity is! String || identity.length < 16) {
      throw const FormatException('内容包缺少版本标识');
    }
    final edition = '$number-${identity.substring(0, 16)}';
    if (!_editionName.hasMatch(edition)) {
      throw const FormatException('内容包版本无法识别');
    }
    return edition;
  }

  static InstalledContent _installed(
    String root,
    String edition,
    Map<String, dynamic> manifest, {
    String? base,
    List<WordEntry> words = const [],
  }) => InstalledContent(
    edition,
    words,
    sourceWordsPath: '$root/versions/$edition/words.json',
    expectedBaseVersion: base,
    senseMigrations: jsonMap(manifest['sense_migrations'])
        .map((id, values) => MapEntry(id, stringList(values))),
    retiredSenseIds: stringList(manifest['retired_sense_ids']).toSet(),
    retiredWordIds: stringList(manifest['retired_word_ids']).toSet(),
  );

  static Future<InstalledContent> _installArchive(
    Archive zip,
    FutureOr<String> Function() legacyIdentity,
    String root, {
    required bool activate,
    bool retainWords = true,
    String? currentVersion,
  }) async {
    final manifestFile = zip.findFile('manifest.json');
    final wordsFile = zip.findFile('words.json');
    if (manifestFile == null || wordsFile == null) {
      throw const FormatException('请选择拾词内容包');
    }
    final manifest = jsonMap(jsonDecode(utf8.decode(manifestFile.content)));
    final schema = manifest['format_version'];
    if (manifest['format'] != 'shici-content' || (schema != 1 && schema != 2)) {
      throw const FormatException('无法读取此格式的内容包');
    }
    final delta = schema == 2 && manifest['package_type'] == 'delta';
    // V2 packages carry their edition identity. The immutable path of a legacy
    // package still uses its historical whole-ZIP identifier.
    final edition = _edition(
      manifest['version'],
      schema == 2 ? manifest['snapshot_sha256'] : await legacyIdentity(),
    );
    final destination = Directory('$root/versions/$edition');
    final existing = await destination.exists();
    if (delta && existing) {
      final installed = _installed(
        root,
        edition,
        manifest,
        base: currentVersion,
        words: retainWords
            ? readStagedWords('${destination.path}/words.json', edition)
            : const [],
      );
      if (activate) await _activate(installed, root);
      return installed;
    }

    final reused = <String, String>{};
    if (delta) {
      final base = jsonMap(manifest['base']);
      final sourceEdition = _edition(base['version'], base['snapshot_sha256']);
      final source = currentVersion;
      if (source == null ||
          !await _hasBaseEdition(root, source, sourceEdition)) {
        throw FormatException('请使用适用于当前词库的更新包（此包从 V${base['version']} 更新）');
      }
      // Reused media keep their existing locations. No media file is opened
      // just to build the next edition's locators.
      final sources = _readMediaSources(root, source);
      final payload = zip.files.map((file) => file.name).toSet();
      for (final name in jsonMap(manifest['files']).keys) {
        if (payload.contains(name)) continue;
        reused[name] = _validatedMediaSource(
          name,
          sources[name] ?? 'versions/$source/$name',
        );
      }
    }

    final names = <String>{};
    final files = zip.files
        .where((file) => file.isFile)
        .toList(growable: false);
    for (final file in files) {
      if (!_safe(file.name) ||
          file.name.toLowerCase() == mediaSourcesName ||
          !names.add(file.name.toLowerCase())) {
        throw const FormatException('内容包中的文件无法安全解包');
      }
    }
    final versions = Directory('$root/versions');
    await versions.create(recursive: true);
    final staging = await versions.createTemp('.staging-$edition-');
    try {
      final parents = files
          .map((file) => File('${staging.path}/${file.name}').parent.path)
          .toSet();
      for (final parent in parents) {
        await Directory(parent).create(recursive: true);
      }
      await _forFiles(files, (file) async {
        await File('${staging.path}/${file.name}').writeAsBytes(file.content);
        file.clear();
      });
      if (reused.isNotEmpty) {
        await File('${staging.path}/$mediaSourcesName')
            .writeAsString(jsonEncode(reused));
      }

      // New editions are parsed once by the repository. When replacing an
      // existing edition, read the candidate before replacing its old files.
      final words = retainWords || existing
          ? readStagedWords('${staging.path}/words.json', edition)
          : const <WordEntry>[];
      await _replaceEdition(staging, destination);
      _mediaSources.remove('${Directory(root).absolute.path}|$edition');
      final installed = _installed(
        root,
        edition,
        manifest,
        base: delta ? currentVersion : null,
        words: retainWords ? words : const [],
      );
      if (activate) await _activate(installed, root);
      return installed;
    } finally {
      if (await staging.exists()) await staging.delete(recursive: true);
    }
  }

  static Future<bool> _hasBaseEdition(
    String root,
    String installed,
    String required,
  ) async {
    if (!_editionName.hasMatch(installed)) return false;
    final folder = Directory('$root/versions/$installed');
    if (installed == required) return folder.exists();
    // V1 names use ZIP identity, while old V1-to-V2 deltas name the
    // logical manifest identity. Only this legacy format needs the manifest.
    if (installed.split('-').first != required.split('-').first) return false;
    final manifest = File('${folder.path}/manifest.json');
    if (!await manifest.exists()) return false;
    return jsonMap(
          jsonDecode(await manifest.readAsString()),
        )['format_version'] ==
        1;
  }

  static Future<void> _replaceEdition(
    Directory staging,
    Directory destination,
  ) async {
    Directory? previous;
    try {
      if (await destination.exists()) {
        previous = await destination.rename('${staging.path}.previous');
      }
      await staging.rename(destination.path);
    } catch (_) {
      if (previous != null) await previous.rename(destination.path);
      rethrow;
    }
    if (previous != null) await previous.delete(recursive: true);
  }

  /// Keep filesystem work bounded. Waiting for every worker also prevents a
  /// failed write from racing staging cleanup or an atomic directory rename.
  static Future<void> _forFiles(
    List<ArchiveFile> files,
    Future<void> Function(ArchiveFile file) action,
  ) async {
    var next = 0;
    Object? failure;
    StackTrace? failureTrace;
    Future<void> worker() async {
      while (failure == null && next < files.length) {
        final file = files[next++];
        try {
          await action(file);
        } catch (error, trace) {
          failure ??= error;
          failureTrace ??= trace;
        }
      }
    }

    await Future.wait(List.generate(4, (_) => worker()));
    if (failure != null) Error.throwWithStackTrace(failure!, failureTrace!);
  }

  /// Call after repository activation succeeds. Bootstrap files never precede
  /// a failed import's database commit.
  static Future<void> activate(InstalledContent installed, String root) =>
      _serialized(root, () => Isolate.run(() => _activate(installed, root)));

  /// Bind the archive-local media names to the installed edition.
  static List<WordEntry> readStagedWords(String path, String version) {
    final entries = jsonDecode(File(path).readAsStringSync()) as List;
    final prefix = 'versions/$version/';
    for (final raw in entries) {
      final word = raw as Map<String, dynamic>;
      _bindModuleAudio(word['modules'], 'versions/$version');
      for (final key in ['audio_us', 'audio_uk']) {
        final media = word[key] as String?;
        if (media != null && media.isNotEmpty) word[key] = '$prefix$media';
      }
      for (final rawSense in word['senses'] as List) {
        final sense = rawSense as Map<String, dynamic>;
        final pronunciation = sense['pronunciation'];
        if (pronunciation is Map) {
          for (final key in ['audio_us', 'audio_uk']) {
            if (pronunciation[key] != null &&
                pronunciation[key].toString().isNotEmpty) {
              pronunciation[key] = '$prefix${pronunciation[key]}';
            }
          }
        }
        for (final question in sense['questions'] as List? ?? []) {
          if ((question['audio'] ?? '').toString().isNotEmpty) {
            question['audio'] = '$prefix${question['audio']}';
          }
        }
      }
    }
    return entries.map((raw) => WordEntry.fromJson(jsonMap(raw))).toList();
  }

  static Future<InstalledContent?> activeEdition(String root) async {
    final file = File('$root/$_activeEditionName');
    if (!await file.exists()) return null;
    final edition = (await file.readAsString()).trim();
    if (!_editionName.hasMatch(edition)) {
      throw const FormatException('无法识别已启用的词库版本');
    }
    final manifest = jsonMap(
      jsonDecode(
        await File('$root/versions/$edition/manifest.json').readAsString(),
      ),
    );
    return _installed(root, edition, manifest);
  }

  static Future<void> _activate(InstalledContent installed, String root) async {
    final next = File('$root/$_activeEditionName.next');
    await next.writeAsString(installed.version, flush: true);
    await next.rename('$root/$_activeEditionName');
  }
}
