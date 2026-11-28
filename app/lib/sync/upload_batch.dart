import 'dart:convert';

/// Exact JSON UTF-8 accounting, including array separators and envelope. One
/// oversized event is sent alone so the server can identify it; it is retained
/// locally on rejection instead of blocking later valid records.
List<Map<String, dynamic>> chooseUploadBatch(
  Iterable<Map<String, dynamic>> pending, {
  int maxEvents = 50,
  int maxBytes = 700000,
}) {
  final result = <Map<String, dynamic>>[];
  var bytes = utf8.encode('{"events":[]}').length;
  for (final event in pending) {
    if (result.length >= maxEvents) break;
    final addition =
        utf8.encode(jsonEncode(event)).length + (result.isEmpty ? 0 : 1);
    if (result.isNotEmpty && bytes + addition >= maxBytes) break;
    result.add(event);
    bytes += addition;
  }
  return result;
}
