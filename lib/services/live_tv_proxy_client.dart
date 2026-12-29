import 'dart:convert';
import 'dart:async';

import 'package:http/http.dart' as http;

/// Resolves a Jellyfin channel by its explicit proxy identity without sending
/// Jellyfin credentials to the proxy or the broadcaster.
class LiveTvProxyClient {
  static final Uri defaultBaseUri = Uri.parse(
    const String.fromEnvironment('LIVE_TV_PROXY_URL', defaultValue: 'https://proxy-tv.jeansouza.dev'),
  );
  final Uri baseUri;
  final http.Client _client;
  final Duration timeout;

  LiveTvProxyClient({Uri? baseUri, http.Client? client, this.timeout = const Duration(seconds: 8)})
    : baseUri = baseUri ?? defaultBaseUri,
      _client = client ?? http.Client();

  void close() => _client.close();

  String _identity(String value) => value.toLowerCase().replaceAll('-', '');
  Uri _path(List<String> segments) => baseUri.replace(pathSegments: segments, query: null, fragment: null);

  Future<Uri?> resolve(String jellyfinChannelId) async {
    if (jellyfinChannelId.isEmpty || baseUri.scheme != 'https' || baseUri.host.isEmpty) return null;
    try {
      final abort = Completer<void>();
      return await _resolve(jellyfinChannelId, abort).timeout(
        timeout,
        onTimeout: () {
          abort.complete();
          return null;
        },
      );
    } catch (_) {
      return null;
    }
  }

  Future<http.Response> _get(Uri uri, Completer<void> abort) async {
    final request = http.AbortableRequest('GET', uri, abortTrigger: abort.future);
    return http.Response.fromStream(await _client.send(request));
  }

  Future<Uri?> _resolve(String jellyfinChannelId, Completer<void> abort) async {
    final catalog = await _get(_path(['api', 'v1', 'channels']), abort);
    if (abort.isCompleted) return null;
    if (catalog.statusCode != 200) return null;
    final rows = jsonDecode(catalog.body);
    if (rows is! List) return null;
    final matches = rows.whereType<Map<String, dynamic>>().where((row) {
      final identity = row['jellyfinId'];
      return identity is String && identity.isNotEmpty && _identity(identity) == _identity(jellyfinChannelId);
    }).toList();
    if (matches.length != 1) return null;
    final id = matches.single['id'];
    if (id is! String || id.isEmpty) return null;
    final response = await _get(_path(['api', 'v1', 'channels', id, 'play']), abort);
    if (abort.isCompleted) return null;
    if (response.statusCode != 200) return null;
    final result = jsonDecode(response.body);
    if (result is! Map<String, dynamic> || result['url'] is! String) return null;
    final uri = Uri.tryParse(result['url'] as String);
    final expected = _path(['stream', 'channels', id, 'index.m3u8']);
    return uri == expected ? uri : null;
  }
}
