import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';

/// The selection owns only Android's private streamed copy. User files selected
/// on desktop are never removed when the operation is finished or cancelled.
class ImportedFile {
  ImportedFile._(this.file, this._temporary);
  final File file;
  final bool _temporary;
  bool _disposed = false;

  Future<void> dispose() async {
    if (_disposed || !_temporary) return;
    await FileImport._channel.invokeMethod<void>('discardImport', {
      'path': file.path,
    });
    _disposed = true;
  }
}

class FileImport {
  static const _channel = MethodChannel('dev.shici.app/files');

  /// Android copies on a native worker and returns only a private file path.
  /// Callers must dispose the selection in finally after import/cancel/failure.
  static Future<ImportedFile?> openZip() async {
    if (Platform.isAndroid) {
      final path = await _channel.invokeMethod<String>('importFile');
      return path == null ? null : ImportedFile._(File(path), true);
    }
    final selection = await openFile(
      acceptedTypeGroups: [
        const XTypeGroup(
          label: 'ZIP',
          extensions: ['zip'],
          mimeTypes: ['application/zip'],
        ),
      ],
    );
    return selection == null
        ? null
        : ImportedFile._(File(selection.path), false);
  }
}
