import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/services/jellyfin_client.dart';

import '../test_helpers/backend_client_fixtures.dart';

void main() {
  const id = '0123456789abcdef0123456789abcdef';

  test('requests an authenticated availability check and returns the local stream', () async {
    late http.Request received;
    final client = JellyfinClient.forTesting(
      connection: testJellyfinConnection(baseUrl: 'https://jellyfin.jeansouza.dev', accessToken: 'token'),
      httpClient: MockClient((request) async {
        received = request;
        return http.Response('', 204);
      }),
    );
    expect(await client.fetchCasaThemeUrl(id), 'https://jellyfin.jeansouza.dev/CasaThemes/$id');
    expect(received.url.path, '/CasaThemes/$id/available');
    expect(received.headers['X-Emby-Token'], 'token');
    expect(received.url.query, isEmpty);
  });

  test('does not send a token to another host or over HTTP', () async {
    for (final base in ['https://other.example', 'http://jellyfin.jeansouza.dev']) {
      var called = false;
      final client = JellyfinClient.forTesting(
        connection: testJellyfinConnection(baseUrl: base),
        httpClient: MockClient((request) async {
          called = true;
          return http.Response('', 204);
        }),
      );
      expect(await client.fetchCasaThemeUrl(id), isNull);
      expect(called, isFalse);
    }
  });

  test('rejects malformed identifiers before making a request', () async {
    var called = false;
    final client = JellyfinClient.forTesting(
      connection: testJellyfinConnection(baseUrl: 'https://jellyfin.jeansouza.dev'),
      httpClient: MockClient((request) async {
        called = true;
        return http.Response('', 204);
      }),
    );
    expect(await client.fetchCasaThemeUrl('../other'), isNull);
    expect(called, isFalse);
  });
}
