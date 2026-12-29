import 'dart:convert';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/services/live_tv_proxy_client.dart';

void main() {
  const base = 'https://proxy-tv.jeansouza.dev';
  test('resolves exact Jellyfin ID without forwarding credentials', () async {
    final calls = <http.Request>[];
    final client = LiveTvProxyClient(
      baseUri: Uri.parse(base),
      client: MockClient((request) async {
        calls.add(request);
        if (request.url.path == '/api/v1/channels') {
          return http.Response(
            jsonEncode([
              {'id': 'canal.br', 'jellyfinId': 'AABB'},
            ]),
            200,
          );
        }
        return http.Response(jsonEncode({'url': '$base/stream/channels/canal.br/index.m3u8'}), 200);
      }),
    );
    expect(await client.resolve('aa-bb'), Uri.parse('$base/stream/channels/canal.br/index.m3u8'));
    expect(calls.map((r) => r.url.path), ['/api/v1/channels', '/api/v1/channels/canal.br/play']);
    for (final r in calls) {
      expect(r.headers.keys.map((k) => k.toLowerCase()), isNot(contains('authorization')));
      expect(r.headers.keys.map((k) => k.toLowerCase()), isNot(contains('x-emby-token')));
    }
  });
  test('does not choose an unknown or ambiguous identity', () async {
    var count = 0;
    final client = LiveTvProxyClient(
      baseUri: Uri.parse(base),
      client: MockClient((request) async {
        count++;
        return http.Response(
          jsonEncode([
            {'id': 'one', 'jellyfinId': 'aa-bb'},
            {'id': 'two', 'jellyfinId': 'AABB'},
          ]),
          200,
        );
      }),
    );
    expect(await client.resolve('aabb'), isNull);
    expect(await client.resolve('unknown'), isNull);
    expect(count, 2);
  });
  test('does not accept a foreign playback URL or unavailable source', () async {
    for (final status in [200, 503]) {
      final client = LiveTvProxyClient(
        baseUri: Uri.parse(base),
        client: MockClient((request) async {
          if (request.url.path == '/api/v1/channels') return http.Response('[{"id":"one","jellyfinId":"aa"}]', 200);
          return http.Response('{"url":"https://evil.example/stream.m3u8"}', status);
        }),
      );
      expect(await client.resolve('aa'), isNull);
    }
  });
  test('network exceptions and deadline cause fallback', () async {
    final failed = LiveTvProxyClient(
      baseUri: Uri.parse(base),
      client: MockClient((_) async => throw Exception('offline')),
    );
    expect(await failed.resolve('aa'), isNull);
    final slow = LiveTvProxyClient(
      baseUri: Uri.parse(base),
      timeout: const Duration(milliseconds: 10),
      client: MockClient((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return http.Response('[]', 200);
      }),
    );
    expect(await slow.resolve('aa'), isNull);
  });
  test('timeout does not start playback resolution after late catalog response', () async {
    final catalog = Completer<http.Response>();
    var count = 0;
    final client = LiveTvProxyClient(
      baseUri: Uri.parse(base),
      timeout: const Duration(milliseconds: 10),
      client: MockClient((_) {
        count++;
        return catalog.future;
      }),
    );
    final result = client.resolve('aa');
    expect(await result, isNull);
    catalog.complete(http.Response('[{"id":"one","jellyfinId":"aa"}]', 200));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(count, 1);
  });
  test('accepts an encoded channel identity containing accents and slash', () async {
    const id = 'São.Paulo/SP..Cultura.HD.br';
    final client = LiveTvProxyClient(
      baseUri: Uri.parse(base),
      client: MockClient((request) async {
        if (request.url.path == '/api/v1/channels') {
          return http.Response(
            jsonEncode([
              {'id': id, 'jellyfinId': 'aa'},
            ]),
            200,
          );
        }
        return http.Response(
          jsonEncode({'url': '$base/stream/channels/S%C3%A3o.Paulo%2FSP..Cultura.HD.br/index.m3u8'}),
          200,
        );
      }),
    );
    expect(await client.resolve('aa'), isNotNull);
  });
}
