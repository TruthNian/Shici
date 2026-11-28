import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import '../data/content_version_store.dart';
import '../domain/models.dart';
import 'content_package.dart';
import 'local_restore_snapshot.dart';

/// A single export operation owns its temporary file, including cancellation.
class BackupExportFile {
  const BackupExportFile(this.path);
  final String path;
  File get file => File(path);
  Future<void> dispose() async {
    final parent = file.parent;
    final root = Directory.systemTemp.absolute.path.replaceAll('\\', '/');
    final parentPath = parent.absolute.path.replaceAll('\\', '/');
    if (!parentPath.startsWith('$root/') ||
        !parentPath.split('/').last.startsWith('shici-backup-worker-') ||
        file.path.replaceAll('\\', '/').split('/').last != 'complete.zip') {
      throw StateError('备份临时文件位置不合法');
    }
    if (await parent.exists()) await parent.delete(recursive: true);
  }
}

/// One verified, privately extracted backup, reused across preview and restore.
class PreparedBackupImport {
  final String directory;
  final BackupPreview preview;
  PreparedBackupImport(this.directory, this.preview);
  Future<void> dispose() async {
    final path = Directory(directory).absolute.path.replaceAll('\\', '/');
    final root = Directory.systemTemp.absolute.path.replaceAll('\\', '/');
    if (!path.startsWith('$root/') ||
        !path.split('/').last.startsWith('shici-backup-import-')) {
      throw StateError('备份临时位置不合法');
    }
    final dir = Directory(directory);
    if (await dir.exists()) await dir.delete(recursive: true);
  }
}

class _FileBytes implements Sink<List<int>> {
  const _FileBytes(this.file);
  final RandomAccessFile file;

  @override
  void add(List<int> bytes) => file.writeFromSync(bytes);

  @override
  void close() {}
}

/// Runs in the export isolate. Large JSON entries and compression flow through
/// files; the UI never owns the full archive or all historical snapshots.
class BackupArchive {
  static bool _safe(String path) =>
      path.isNotEmpty &&
      !path.startsWith('/') &&
      !path.contains('\\') &&
      !path.contains(':') &&
      !path.split('/').contains('..');

  /// Runs only in a worker. Hash and extract once, with one decompressed entry
  /// alive at a time; the UI receives a directory and the small preview only.
  static Future<PreparedBackupImport> prepare(String path) async {
    final directory = await Directory.systemTemp.createTemp(
      'shici-backup-import-',
    );
    InputFileStream? input;
    var complete = false;
    try {
      // Opening a selected file can fail after it has been moved or removed.
      // The operation already owns its directory and must release it then too.
      input = InputFileStream(path);
      final archive = ZipDecoder().decodeStream(input, verify: true);
      final manifestFile = archive.findFile('manifest.json');
      if (manifestFile == null) throw const FormatException('缺少备份清单');
      final manifest = jsonMap(jsonDecode(utf8.decode(manifestFile.content)));
      if (manifest['format'] != 'shici-full-backup' ||
          manifest['format_version'] != 1) {
        throw const FormatException('备份格式不支持');
      }
      final hashes = jsonMap(manifest['files']);
      if (!hashes.containsKey('state.json') ||
          !hashes.containsKey('restore-points.json')) {
        throw const FormatException('备份清单缺少必要记录');
      }
      final seen = <String>{};
      var media = 0;
      for (final file in archive.files.where((file) => file.isFile)) {
        if (!_safe(file.name) || !seen.add(file.name.toLowerCase())) {
          throw const FormatException('备份路径不合法或重复');
        }
        final bytes = file.content;
        if (file.name != 'manifest.json' &&
            hashes[file.name] != sha256.convert(bytes).toString()) {
          throw FormatException('备份校验失败 ${file.name}');
        }
        final target = File('${directory.path}/${file.name}');
        await target.parent.create(recursive: true);
        await target.writeAsBytes(bytes);
        if (file.name.startsWith('media/')) media++;
        file.clear();
      }
      if (hashes.keys.any((name) => !seen.contains(name.toLowerCase()))) {
        throw const FormatException('备份缺少清单中的文件');
      }
      await validateMediaDirectory('${directory.path}/media');
      final preview = BackupPreview(
        createdAt: DateTime.parse(manifest['created_at'].toString()),
        events: (manifest['event_count'] as num).toInt(),
        words: (manifest['word_count'] as num).toInt(),
        mediaFiles: media,
        generationId: manifest['generation_id'].toString(),
      );
      complete = true;
      return PreparedBackupImport(directory.path, preview);
    } finally {
      try {
        await input?.close();
      } catch (_) {
        // A failed close cancels the return too: no caller owns the preview.
        complete = false;
        rethrow;
      } finally {
        if (!complete && await directory.exists()) {
          await directory.delete(recursive: true);
        }
      }
    }
  }

  static bool _sha(Object? value) =>
      value is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

  /// The backup transport digest cannot replace an edition's original file
  /// identities. A delta backup contains materialized logical files, so both
  /// full and delta installations use the same declaration keys here.
  static Future<Map<String, String>> _contentMediaHashes(
    String root,
    Iterable<String> paths,
  ) async {
    final versions = <String>{};
    for (final path in paths) {
      final parts = path.split('/');
      if (parts.length >= 3 && parts.first == 'versions') {
        versions.add(parts[1]);
      }
    }
    final result = <String, String>{};
    for (final version in versions) {
      // Older repositories also used arbitrary edition names and small audio
      // indexes. They carry no immutable package identity; collision protection
      // below still treats their files as legacy media.
      if (!RegExp(r'^[1-9][0-9]{0,8}-[0-9a-f]{16}$').hasMatch(version)) {
        continue;
      }
      final relative = 'versions/$version/manifest.json';
      final file = File('$root/$relative');
      if (!await file.exists()) continue; // Legacy backups had no declaration.
      final bytes = await file.readAsBytes();
      final manifest = jsonMap(jsonDecode(utf8.decode(bytes)));
      final format = manifest['format_version'];
      final edition = '${manifest['version']}';
      if (manifest['format'] != 'shici-content' ||
          (format != 1 && format != 2) ||
          !RegExp(r'^[1-9][0-9]{0,8}$').hasMatch(edition) ||
          !version.startsWith('$edition-')) {
        throw FormatException('备份内容清单与版本不符：$version');
      }
      if (format == 2) {
        final digest = ContentPackage.semanticSnapshotSha256(manifest);
        if (manifest['snapshot_sha256'] != digest ||
            version != '$edition-${digest.substring(0, 16)}') {
          throw FormatException('备份内容快照校验失败：$version');
        }
      }
      final files = manifest['files'];
      if (files is! Map || files.isEmpty || !files.containsKey('words.json')) {
        throw FormatException('备份内容文件清单缺失：$version');
      }
      final folded = <String>{};
      for (final entry in files.entries) {
        final name = entry.key;
        if (name is! String ||
            !_safe(name) ||
            name == 'manifest.json' ||
            name == ContentPackage.mediaSourcesName ||
            !folded.add(name.toLowerCase()) ||
            !_sha(entry.value)) {
          throw FormatException('备份内容文件清单不合法：$version');
        }
        result['versions/$version/$name'] = entry.value as String;
      }
      // Also detect a manifest changing between this capture and ZIP writing.
      result[relative] = sha256.convert(bytes).toString();
    }
    return result;
  }

  static bool _mediaMetadata(String path) =>
      path == 'words.json' ||
      path == 'manifest.json' ||
      RegExp(r'^versions/[^/]+/manifest\.json$').hasMatch(path);

  /// Validate all incoming bytes before touching the destination. Missing
  /// legacy declarations never authorize replacing an existing different clip.
  /// Matching original declarations can repair a damaged destination file.
  static Future<void> validateMediaDirectory(
    String root, {
    String? targetRoot,
  }) async {
    final directory = Directory(root);
    if (!await directory.exists()) return;
    final files = <String, File>{};
    await for (final entity in directory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final relative = entity.path
          .substring(directory.path.length + 1)
          .replaceAll('\\', '/');
      if (!_safe(relative)) throw const FormatException('备份媒体路径不合法');
      files[relative] = entity;
    }
    final expected = await _contentMediaHashes(root, files.keys);
    final retained = targetRoot == null
        ? const <String, String>{}
        : await _contentMediaHashes(targetRoot, files.keys);
    for (final entry in files.entries) {
      final digest = (await sha256.bind(entry.value.openRead()).first)
          .toString();
      final original = expected[entry.key];
      if (original != null && digest != original) {
        throw FormatException('备份媒体与原内容清单不符：${entry.key}');
      }
      if (targetRoot == null || _mediaMetadata(entry.key)) continue;
      final retainedHash = retained[entry.key];
      if (retainedHash != null && digest != retainedHash) {
        throw FormatException('备份媒体与已保留内容冲突：${entry.key}');
      }
      final target = File('$targetRoot/${entry.key}');
      if (await target.exists() && (original == null || retainedHash == null)) {
        final current = (await sha256.bind(target.openRead()).first).toString();
        if (current != digest) {
          throw FormatException('旧版备份媒体与本机文件冲突，原文件已保留：${entry.key}');
        }
      }
    }
  }

  /// Copy one immutable SQLite JSON value without creating a Dart String for
  /// the whole value. Byte chunks are concatenated verbatim: a UTF-8 character
  /// split across two chunks is never decoded or re-encoded separately.
  static void _copyJsonCell(
    Database db,
    String table,
    String column,
    int rowid,
    RandomAccessFile output, {
    bool compressed = false,
  }) {
    const chunkBytes = 4 * 1024 * 1024;
    final length = db.select(
      'SELECT length(CAST($column AS BLOB)) AS n FROM $table WHERE rowid=?',
      [rowid],
    );
    if (length.isEmpty || length.single['n'] is! int) {
      throw StateError('导出期间备份记录发生变化，请重新导出');
    }
    final bytes = length.single['n'] as int;
    final statement = db.prepare(
      'SELECT substr(CAST($column AS BLOB),?,?) AS part FROM $table WHERE rowid=?',
    );
    final sink = _FileBytes(output);
    final destination = compressed
        ? gzip.decoder.startChunkedConversion(sink)
        : sink;
    try {
      for (var offset = 1; offset <= bytes; offset += chunkBytes) {
        final part = statement.select([offset, chunkBytes, rowid]);
        final chunk = part.single['part'] as List<int>;
        if (chunk.isEmpty) throw StateError('备份记录读取不完整');
        destination.add(chunk);
      }
      destination.close();
    } finally {
      statement.close();
    }
  }

  /// Source rows have already passed the application's write/import checks.
  /// Export checks their captured references and required files, rather than
  /// rehydrating every historical answer/snapshot as if this were a restore.
  static void _checkStoredMedia(
    Database db,
    String table,
    String column,
    int rowid,
    Set<String> existing, {
    String jsonPath = r'$',
    String? legacyModuleVersion,
  }) {
    final source = table == 'content_versions'
        ? "CASE WHEN typeof(source.$column)='text' THEN source.$column "
              'ELSE shici_content_text(source.$column) END'
        : 'source.$column';
    final statement = db.prepare('''
      SELECT tree.atom AS path FROM $table source, json_tree($source, ?) tree
      WHERE source.rowid=? AND tree.type='text'
        AND tree.key IN ('audio','audio_us','audio_uk','word_audio_path')
        AND tree.atom!=''
        AND instr(tree.fullkey, '.source_audio_record.')=0
        AND instr(tree.fullkey, '.' || char(34) || 'source_audio_record' || char(34) || '.')=0
    ''');
    try {
      final cursor = statement.selectCursor([jsonPath, rowid]);
      while (cursor.moveNext()) {
        var path = cursor.current['path'] as String;
        if (legacyModuleVersion != null &&
            path.startsWith('audio/') &&
            !existing.contains(path)) {
          path = 'versions/$legacyModuleVersion/$path';
        }
        if (!_safe(path) || !existing.contains(path)) {
          throw StateError('缺少恢复所需的音频文件，请补齐对应内容后重新导出');
        }
      }
    } finally {
      statement.close();
    }
  }

  static Future<String> write(
    Map<String, dynamic> capture, {
    required Database sourceDatabase,
  }) async {
    final db = sourceDatabase;
    final operation = await Directory.systemTemp.createTemp(
      'shici-backup-worker-',
    );
    final target = File('${operation.path}/complete.zip');
    final output = OutputFileStream(target.path);
    final encoder = ZipEncoder()..startEncode(output, level: 1);
    var completed = false;
    try {
      final hashes = <String, String>{};
      var expectedMedia = <String, String>{};
      Future<void> addFile(String name, File file) async {
        if (!_safe(name)) throw const FormatException('备份路径不合法');
        final digest = (await sha256.bind(file.openRead()).first).toString();
        final expected = expectedMedia[name];
        if (expected != null && digest != expected) {
          throw StateError('音频或内容文件已损坏，请重新导入完整内容包后再导出：$name');
        }
        hashes[name] = digest;
        final input = InputFileStream(file.path);
        try {
          // archive 4's file-stream encoder writes deflate output directly to
          // disk. An ArchiveFile backed by bytes would buffer the whole entry.
          encoder.add(ArchiveFile.stream(name, input));
        } finally {
          input.closeSync();
        }
      }

      void addBytes(String name, List<int> bytes) {
        hashes[name] = sha256.convert(bytes).toString();
        encoder.add(ArchiveFile(name, bytes.length, bytes));
      }

      final snapshot = jsonMap(capture['snapshot']);
      final included = (capture['included_event_ids'] as List)
          .cast<String>()
          .toSet();
      final retainedIncluded = <String>[];
      final stateFile = File('${operation.path}/state.json');
      final state = stateFile.openSync(mode: FileMode.write);
      var eventCount = 0;
      try {
        state.writeStringSync('{');
        for (final entry in snapshot.entries) {
          if (entry.key == 'events' || entry.key == 'included_event_ids') {
            continue;
          }
          state.writeStringSync(
            '${jsonEncode(entry.key)}:${jsonEncode(entry.value)},',
          );
        }
        state.writeStringSync('"events":[');
        final statement = db.prepare('''
          SELECT rowid,event_id,generation_id,type,json_valid(json) AS valid FROM events
          WHERE rowid<=? ORDER BY occurred_at,event_id
        ''');
        try {
          final cursor = statement.selectCursor([capture['event_rowid']]);
          while (cursor.moveNext()) {
            final row = cursor.current;
            if (row['valid'] != 1) throw const FormatException('备份事件格式无效');
            if (eventCount++ != 0) state.writeStringSync(',');
            _copyJsonCell(db, 'events', 'json', row['rowid'] as int, state);
            if (row['generation_id'] != snapshot['generation_id'] &&
                row['type'] != 'history_imported' &&
                included.contains(row['event_id'])) {
              retainedIncluded.add(row['event_id'] as String);
            }
          }
        } finally {
          statement.close();
        }
        if (eventCount != capture['event_count']) {
          throw StateError('导出期间学习记录发生变化，请重新导出');
        }
        state.writeStringSync(
          '],"included_event_ids":${jsonEncode(retainedIncluded)}}',
        );
      } finally {
        state.closeSync();
      }
      await addFile('state.json', stateFile);
      await stateFile.delete();

      final versions = <String>{};
      final fullMediaVersions = <String>{
        snapshot['content_version'].toString(),
      };
      for (final source in capture['restore_sources'] as List) {
        final rows = db.select(
          r"SELECT json_extract(snapshot,'$.content_version') AS version FROM restore_points WHERE rowid=? AND id=?",
          [source['rowid'], source['id']],
        );
        if (rows.isEmpty) throw StateError('导出期间恢复点发生变化，请重新导出');
        fullMediaVersions.add(rows.single['version'].toString());
      }
      final existing = (capture['media_paths'] as List).cast<String>().toSet();
      expectedMedia = {
        for (final entry in (await _contentMediaHashes(
          capture['content_dir'] as String,
          existing,
        )).entries)
          'media/${entry.key}': entry.value,
      };
      final requirements = jsonMap(capture['session_requirements']);
      for (final path in stringList(requirements['media_paths'])) {
        if (!_safe(path) || !existing.contains(path)) {
          throw StateError('缺少恢复所需的音频文件，请补齐对应内容后重新导出');
        }
      }
      void checkCapturedMedia(Object? value) {
        if (value is Map) {
          for (final entry in value.entries) {
            if (entry.key == 'source_audio_record') continue;
            if (const [
                  'audio',
                  'audio_us',
                  'audio_uk',
                  'word_audio_path',
                ].contains(entry.key) &&
                entry.value is String &&
                (entry.value as String).isNotEmpty &&
                (!_safe(entry.value as String) ||
                    !existing.contains(entry.value))) {
              throw StateError('缺少恢复所需的音频文件，请补齐对应内容后重新导出');
            }
            checkCapturedMedia(entry.value);
          }
        } else if (value is List) {
          for (final item in value) {
            checkCapturedMedia(item);
          }
        }
      }

      for (final field in [
        'session',
        'sessions',
        'inline_sessions',
        'session_drafts',
      ]) {
        checkCapturedMedia(snapshot[field]);
      }
      ContentVersionStore.enableSqlReads(db);
      for (final source in capture['content_sources'] as List) {
        final rows = db.select(
          'SELECT rowid,typeof(json) AS storage FROM content_versions '
          'WHERE version=? AND imported_at=?',
          [source['version'], source['imported_at']],
        );
        if (rows.isEmpty) throw StateError('导出期间内容发生变化，请重新导出');
        versions.add(source['version'] as String);
        final rowid = rows.single['rowid'] as int;
        if (fullMediaVersions.contains(source['version'])) {
          _checkStoredMedia(
            db,
            'content_versions',
            'json',
            rowid,
            existing,
            legacyModuleVersion: source['version'] as String,
          );
        } else {
          final senses = stringList(
            jsonMap(requirements['words'])[source['version']],
          );
          if (senses.isNotEmpty) {
            final paths = db.select(
              r'''
              WITH selected_words AS (
                SELECT word.value AS json FROM content_versions source,
                  json_each(CASE WHEN typeof(source.json)='text' THEN source.json
                    ELSE shici_content_text(source.json) END) word
                WHERE source.rowid=? AND EXISTS (
                  SELECT 1 FROM json_each(word.value,'$.senses') sense
                  JOIN json_each(?) requested
                    ON json_extract(sense.value,'$.id')=requested.value
                )
              ), selected_senses AS (
                SELECT sense.value AS json FROM selected_words word,
                  json_each(word.json,'$.senses') sense
              )
              SELECT json_extract(json,'$.audio_us') AS path FROM selected_words
              UNION SELECT json_extract(json,'$.audio_uk') FROM selected_words
              UNION SELECT json_extract(json,'$.pronunciation.audio_us') FROM selected_senses
              UNION SELECT json_extract(json,'$.pronunciation.audio_uk') FROM selected_senses
              UNION SELECT json_extract(question.value,'$.audio')
                FROM selected_senses sense, json_each(sense.json,'$.questions') question
                WHERE json_extract(question.value,'$.kind')='listening'
            ''',
              [rowid, jsonEncode(senses)],
            );
            for (final row in paths) {
              final path = row['path'];
              if (path is String &&
                  path.isNotEmpty &&
                  (!_safe(path) || !existing.contains(path))) {
                throw StateError('缺少恢复所需的音频文件，请补齐对应内容后重新导出');
              }
            }
          }
        }
        final contentFile = File('${operation.path}/content.json');
        final content = contentFile.openSync(mode: FileMode.write);
        try {
          _copyJsonCell(
            db,
            'content_versions',
            'json',
            rowid,
            content,
            compressed: rows.single['storage'] == 'blob',
          );
        } finally {
          content.closeSync();
        }
        await addFile('content/${source['version']}/words.json', contentFile);
        await contentFile.delete();
      }
      if (!versions.contains(snapshot['content_version'])) {
        throw StateError('缺少当前内容版本，请补齐后重新导出');
      }
      if (!versions.containsAll(stringList(requirements['versions']))) {
        throw StateError('缺少小组所需的内容版本，请补齐后重新导出');
      }

      final root = Directory(capture['content_dir'] as String);
      final bootstrap = capture['bootstrap_stats'] as Map;
      void checkBootstrap(String name) {
        final expected = bootstrap[name] as Map?;
        if (expected == null) return;
        final file = File('${root.path}/$name');
        if (!file.existsSync() ||
            file.lengthSync() != expected['length'] ||
            file.lastModifiedSync().microsecondsSinceEpoch !=
                expected['modified']) {
          throw StateError('导出期间内容发生变化，请完成内容更新后重新导出备份');
        }
      }

      for (final name in bootstrap.keys.cast<String>()) {
        checkBootstrap(name);
      }
      for (final relative in existing) {
        if (!_safe(relative)) throw const FormatException('备份媒体路径不合法');
        final entity = File(
          ContentPackage.resolveMediaPath(root.path, relative),
        );
        final before = entity.statSync();
        await addFile('media/$relative', entity);
        final after = entity.statSync();
        if (before.size != after.size || before.modified != after.modified) {
          throw StateError('导出期间媒体发生变化，请完成内容操作后重新导出备份');
        }
      }
      for (final name in bootstrap.keys.cast<String>()) {
        checkBootstrap(name);
      }

      final pointsFile = File('${operation.path}/restore-points.json');
      final points = pointsFile.openSync(mode: FileMode.write);
      try {
        points.writeStringSync('[');
        var count = 0;
        for (final source in capture['restore_sources'] as List) {
          final rows = db.select(
            '''
            SELECT json_remove(json,'\$.snapshot') AS metadata,
              json_extract(snapshot,'\$.content_version') AS version
            FROM restore_points WHERE rowid=? AND id=?
          ''',
            [source['rowid'], source['id']],
          );
          if (rows.isEmpty) throw StateError('导出期间恢复点发生变化，请重新导出');
          if (!versions.contains(rows.single['version'])) {
            throw StateError('恢复点所需的内容版本缺失，请补齐后重新导出');
          }
          for (final jsonPath in const [
            r'$.session',
            r'$.sessions',
            r'$.inline_sessions',
            r'$.session_drafts',
          ]) {
            _checkStoredMedia(
              db,
              'restore_points',
              'snapshot',
              source['rowid'] as int,
              existing,
              jsonPath: jsonPath,
            );
          }
          final metadata = (rows.single['metadata'] as String).trimRight();
          if (!metadata.endsWith('}')) throw const FormatException('恢复点格式无效');
          if (count++ != 0) points.writeStringSync(',');
          points.writeStringSync(metadata.substring(0, metadata.length - 1));
          points.writeStringSync(
            metadata.length == 2 ? '"snapshot":' : ',"snapshot":',
          );
          final references = db.select(
            r"SELECT json_type(snapshot,'$.local_event_capture') AS kind FROM restore_points WHERE rowid=? AND id=?",
            [source['rowid'], source['id']],
          );
          if (references.single['kind'] == null) {
            _copyJsonCell(
              db,
              'restore_points',
              'snapshot',
              source['rowid'] as int,
              points,
            );
          } else {
            final snapshot = jsonMap(
              jsonDecode(
                db.select(
                      'SELECT snapshot FROM restore_points WHERE rowid=? AND id=?',
                      [source['rowid'], source['id']],
                    ).single['snapshot']
                    as String,
              ),
            );
            LocalRestoreSnapshot.writeExpanded(
              db,
              snapshot,
              write: points.writeStringSync,
              writeEvent: (rowid) =>
                  _copyJsonCell(db, 'events', 'json', rowid, points),
            );
          }
          points.writeStringSync('}');
        }
        points.writeStringSync(']');
      } finally {
        points.closeSync();
      }
      await addFile('restore-points.json', pointsFile);
      await pointsFile.delete();
      final manifest = {...capture['manifest'] as Map, 'files': hashes};
      addBytes('manifest.json', utf8.encode(jsonEncode(manifest)));
      encoder.endEncode();
      await output.close();
      completed = true;
      return target.path;
    } finally {
      if (!completed) {
        try {
          await output.close();
        } finally {
          await BackupExportFile(target.path).dispose();
        }
      }
    }
  }
}
