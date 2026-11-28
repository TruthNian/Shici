import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

class FileExport {
  /// The caller owns the source file and disposes it after save/cancel/failure.
  /// Android sends only its path to the existing native copy thread.
  static Future<bool> saveFile(File source, String name, String mime) async {
    if (name.isEmpty ||
        name.contains('/') ||
        name.contains('\\') ||
        name == '.' ||
        name == '..') {
      throw const FormatException('导出文件名不合法');
    }
    if (!await source.exists()) throw const FileSystemException('导出文件不存在');
    if (Platform.isAndroid) {
      final result = await const MethodChannel('dev.shici.app/files')
          .invokeMethod<String>('exportFile', {
            'source': source.path,
            'name': name,
            'mime': mime,
          });
      return result != null;
    }
    final location = await getSaveLocation(suggestedName: name);
    if (location == null) return false;
    await writeFileAtomically(location.path, source);
    return true;
  }

  static Future<void> writeFileAtomically(
    String destination,
    File source,
  ) async {
    final target = File(destination);
    final operation = await target.parent.createTemp('.shici-export-');
    final staging = File('${operation.path}/complete');
    try {
      final sink = staging.openWrite();
      try {
        await sink.addStream(source.openRead());
        await sink.flush();
      } finally {
        await sink.close();
      }
      await staging.rename(target.path);
    } finally {
      if (await operation.exists()) await operation.delete(recursive: true);
    }
  }

  static Future<bool> save(Uint8List bytes, String name, String mime) async {
    if (name.isEmpty ||
        name.contains('/') ||
        name.contains('\\') ||
        name == '.' ||
        name == '..') {
      throw const FormatException('导出文件名不合法');
    }
    if (Platform.isAndroid) {
      final temporary = await getTemporaryDirectory();
      final operation = await temporary.createTemp('shici-export-');
      final file = File('${operation.path}/$name');
      try {
        await file.writeAsBytes(bytes, flush: true);
        final result = await const MethodChannel('dev.shici.app/files')
            .invokeMethod<String>('exportFile', {
              'source': file.path,
              'name': name,
              'mime': mime,
            });
        return result != null;
      } finally {
        if (await operation.exists()) await operation.delete(recursive: true);
      }
    }
    final location = await getSaveLocation(suggestedName: name);
    if (location == null) return false;
    await writeAtomically(location.path, bytes);
    return true;
  }

  /// A failed export may not truncate an existing good backup. Write beside
  /// the selected destination and replace it only after the complete flush.
  static Future<void> writeAtomically(
    String destination,
    Uint8List bytes,
  ) async {
    final target = File(destination);
    final operation = await target.parent.createTemp('.shici-export-');
    final staging = File('${operation.path}/complete');
    try {
      await staging.writeAsBytes(bytes, flush: true);
      await staging.rename(target.path);
    } finally {
      if (await operation.exists()) await operation.delete(recursive: true);
    }
  }
}
