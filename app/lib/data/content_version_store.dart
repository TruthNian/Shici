import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

/// Immutable vocabulary arrays stored as UTF-8 TEXT or gzip BLOB.
///
/// Treat encoding as a storage detail. Source text and version identity are
/// identical after decoding, including the original ordering of words.
abstract final class ContentVersionStore {
  static final _registered = Expando<bool>();

  static String text(Object? value) => switch (value) {
    String source => source,
    Uint8List compressed => utf8.decode(gzip.decode(compressed)),
    _ => throw const FormatException('词库版本存储格式不受支持'),
  };

  /// Register only for SQL fallback reads. Indexed words bypass this function.
  static void enableSqlReads(Database database) {
    if (_registered[database] == true) return;
    database.createFunction(
      functionName: 'shici_content_text',
      argumentCount: const AllowedArgumentCount(1),
      deterministic: true,
      function: (arguments) => text(arguments[0]),
    );
    _registered[database] = true;
  }
}
