import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

class AppReleaseMetadata {
  final String appVersion;
  final String bundledContentSha256;
  final String? bundledContentVersion;

  const AppReleaseMetadata._(
    this.appVersion,
    this.bundledContentSha256,
    this.bundledContentVersion,
  );

  factory AppReleaseMetadata.parse(String source) {
    dynamic decoded;
    try {
      decoded = jsonDecode(source);
    } on FormatException {
      throw const FormatException('应用版本信息格式错误，请重新安装应用。');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('应用版本信息格式错误，请重新安装应用。');
    }
    final version = decoded['app_version'];
    final digest = decoded['bundled_content_sha256'];
    final contentVersion = decoded['bundled_content_version'];
    if (version is! String ||
        !RegExp(r'^\d+\.\d+\.\d+(?:\+\d+)?$').hasMatch(version) ||
        digest is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
      throw const FormatException('应用版本或内置词库校验信息无效，请重新安装应用。');
    }
    if (contentVersion != null &&
        (contentVersion is! String ||
            !RegExp(r'^[1-9][0-9]*-[0-9a-f]{16}$').hasMatch(contentVersion))) {
      throw const FormatException('内置词库编号无效，请重新安装应用。');
    }
    return AppReleaseMetadata._(version, digest, contentVersion as String?);
  }

  /// V1 identifies content by its carrier ZIP; V2 uses a semantic snapshot
  /// digest so a full package and its delta can identify the same edition.
  /// The ZIP digest is still independently verified before any installation.
  bool matchesInstalledVersion(String version) => bundledContentVersion != null
      ? version == bundledContentVersion
      : version.endsWith('-${bundledContentSha256.substring(0, 16)}');

  Future<Uint8List?> loadContentForProfile(
    AssetBundle bundle,
    File installedMarker, {
    required String currentVersion,
    required bool hasContent,
  }) async {
    if (hasContent) {
      int? edition(String value) {
        final match = RegExp(r'^([1-9][0-9]*)(?:-[0-9a-f]{16})?$')
            .firstMatch(value);
        return match == null ? null : int.tryParse(match.group(1)!);
      }

      final current = edition(currentVersion);
      final bundled = bundledContentVersion == null
          ? null
          : edition(bundledContentVersion!);
      // A missing marker is not a request to replace newer, same-edition,
      // or unidentifiable user content in the authoritative database.
      if (current == null || bundled == null || bundled <= current) return null;
    }
    // A marker belongs to a previous installation, not an empty/restored DB.
    return loadChangedContent(bundle, installedMarker, force: true);
  }

  static Future<AppReleaseMetadata> load(AssetBundle bundle) async {
    final String source;
    try {
      source = await bundle.loadString('assets/release.json');
    } catch (_) {
      throw StateError('无法读取应用版本信息，请重新安装应用。');
    }
    return AppReleaseMetadata.parse(source);
  }

  Future<Uint8List?> loadChangedContent(
    AssetBundle bundle,
    File installedMarker, {
    bool force = false,
  }) async {
    if (!force &&
        await installedMarker.exists() &&
        await installedMarker.readAsString() == bundledContentSha256) {
      return null;
    }
    final data = await bundle.load('assets/content-package.zip');
    final bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    if (!await _matchesDigest(bytes, bundledContentSha256)) {
      throw StateError('内置词库与应用版本信息不一致，请重新安装应用。');
    }
    // The controller writes the marker only after installation and activation.
    return bytes;
  }

  static Future<bool> _matchesDigest(Uint8List bytes, String expected) =>
      Isolate.run(() => sha256.convert(bytes).toString() == expected);
}
