/// Canonical input for Worker URLs. Tokens are never put into these links.
String normalizeSyncEndpoint(String input) {
  final uri = Uri.tryParse(input.trim());
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.authority.contains('@') ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.pathSegments.any((segment) => segment == '.' || segment == '..')) {
    throw const FormatException('请输入 HTTPS 同步服务地址');
  }
  return uri.toString().replaceFirst(RegExp(r'/+$'), '');
}

class PairingLink {
  PairingLink(String endpoint, String code)
    : endpoint = normalizeSyncEndpoint(endpoint),
      code = code.replaceAll(RegExp('[ -]'), '').toUpperCase() {
    if (!RegExp(r'^[A-F0-9]{16}$').hasMatch(this.code)) {
      throw const FormatException('配对码无效');
    }
  }

  static const scheme = 'shici-sync';
  final String endpoint;
  final String code;

  static PairingLink? read(String input) {
    final text = input.trim();
    if (!text.toLowerCase().startsWith('$scheme:')) return null;
    final uri = Uri.tryParse(text);
    if (uri == null ||
        uri.host != 'pair' ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        uri.path.isNotEmpty ||
        uri.hasFragment ||
        uri.queryParametersAll.length != 2 ||
        uri.queryParametersAll['endpoint']?.length != 1 ||
        uri.queryParametersAll['code']?.length != 1) {
      throw const FormatException('拾词配对链接无效');
    }
    return PairingLink(
      uri.queryParameters['endpoint']!,
      uri.queryParameters['code']!,
    );
  }

  @override
  String toString() => Uri(
    scheme: scheme,
    host: 'pair',
    queryParameters: {'endpoint': endpoint, 'code': code},
  ).toString();
}
