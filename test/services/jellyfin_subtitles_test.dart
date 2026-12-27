import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/exceptions/media_server_exceptions.dart';
import 'package:plezy/services/jellyfin_api_cache.dart';
import 'package:plezy/models/jellyfin/jellyfin_subtitle_operation.dart';
import 'package:plezy/services/jellyfin_client.dart';
import 'package:plezy/utils/app_logger.dart';
import 'package:plezy/utils/media_server_http_client.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/http_fixtures.dart';

const _base = 'https://jellyfin.test/home/jf';
const _candidate = '11111111-1111-4111-8111-111111111111';
const _operation = '22222222-2222-4222-8222-222222222222';
const _empty = {'state': 'results', 'candidates': []};

JellyfinClient _client(MockClientHandler handler) {
  final client = testJellyfinClient(
    connection: testJellyfinConnection(baseUrl: _base),
    handler: handler,
  );
  addTearDown(client.close);
  return client;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('fresh subtitle playback metadata', () {
    setUp(() {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      JellyfinApiCache.initialize(db);
      addTearDown(db.close);
    });

    http.Response item(List<String> sources, {String id = 'episode', bool stale = false}) => jsonResponse({
      'Id': id,
      'Type': 'Episode',
      'MediaSources': [
        for (final source in sources)
          {
            'Id': source,
            'MediaStreams': [
              if (!stale) {'Type': 'Subtitle', 'Index': 7, 'IsExternal': true},
            ],
          },
      ],
    });

    test('forceRefresh bypasses fresh rows and pending requests, retaining the requested source', () async {
      final started = Completer<void>();
      final old = Completer<http.Response>();
      var gets = 0;
      final client = _client((request) async {
        expect(request.url.path, '/home/jf/Users/user-1/Items/episode');
        expect(request.headers['X-Emby-Token'], 'token');
        switch (++gets) {
          case 1:
            return item(['a'], stale: true);
          case 2:
            started.complete();
            return old.future;
          default:
            return item(['b', 'a']);
        }
      });
      await client.fetchItem('episode');
      final pending = client.fetchItem('episode');
      await started.future;
      final bundle = await client.fetchPlaybackBundle('episode', sourceId: 'a', forceRefresh: true);
      old.complete(item(['a'], stale: true));
      await pending;
      expect(bundle!.selectedSourceIndex, 1);
      expect((bundle.selectedSource['MediaStreams'] as List).single['Index'], 7);
      expect((await client.fetchPlaybackBundle('episode', sourceId: 'a'))!.selectedSourceIndex, 1);
      expect(gets, 3);
    });

    test('forceRefresh rejects malformed source IDs and redirects with stale payloads', () async {
      final client = _client((request) async {
        expect(request.followRedirects, isFalse);
        return http.Response(
          item(['b', 'a']).body,
          302,
          headers: {'content-type': 'application/json', 'location': 'https://elsewhere.test'},
        );
      });
      expect(await client.fetchPlaybackBundle('episode', sourceId: 'a', forceRefresh: true), isNull);
      expect(await client.fetchPlaybackBundle('episode', sourceId: ' a', forceRefresh: true), isNull);
      expect(await client.fetchPlaybackBundle('episode', forceRefresh: true), isNull);
    });

    test('forceRefresh has no source, item, offline or transport fallback', () async {
      final replies = [
        item(['a']),
        item(['b']),
        item(['a', 'a']),
        item(['a'], id: 'another'),
      ];
      final client = _client((_) async {
        if (replies.isEmpty) throw http.ClientException('offline');
        return replies.removeAt(0);
      });
      await client.fetchItem('episode');
      Future<Object?> refresh() => client.fetchPlaybackBundle('episode', sourceId: 'a', forceRefresh: true);
      expect(await refresh(), isNull);
      expect(await refresh(), isNull);
      expect(await refresh(), isNull);
      client.setOfflineMode(true);
      expect(await refresh(), isNull);
      client.setOfflineMode(false);
      await expectLater(refresh(), throwsA(isA<MediaServerHttpException>()));
    });
  });

  test('sessionOnlyAndNoReplay', () async {
    final requests = <http.Request>[];
    final replies = [
      jsonResponse({
        'state': 'results',
        'candidates': [
          {
            'candidateId': _candidate,
            'language': 'pt-BR',
            'release': 'WEB-DL',
            'provider': 'Exemplo',
            'score': 96,
            'format': 'srt',
            'forced': false,
            'hearingImpaired': true,
            'raw': 'private-option',
          },
        ],
      }),
      jsonResponse({'state': 'pending', 'operationId': _operation}, status: 202),
      jsonResponse({'state': 'ready', 'mediaSourceId': 'source-a', 'streamIndex': 7}),
    ];
    final client = _client((request) async {
      requests.add(request);
      return replies.removeAt(0);
    });
    final results = await client.searchBazarrSubtitles('item/1?', 'source a&b', 'pt-BR');
    expect(results.state, JellyfinSubtitleState.results);
    final candidate = results.candidates.single;
    expect(candidate.language, 'pt-BR');
    expect(candidate.provider, 'Exemplo');
    expect(candidate.release, 'WEB-DL');
    expect(candidate.score, 96);
    expect(candidate.format, 'srt');
    expect(candidate.forced, isFalse);
    expect(candidate.hearingImpaired, isTrue);
    final pending = await client.downloadBazarrSubtitle(candidate.candidateId);
    expect(pending.state, JellyfinSubtitleState.pending);
    expect(pending.operationId, _operation);
    final ready = await client.getBazarrStatus(pending.operationId!);
    expect(ready.state, JellyfinSubtitleState.ready);
    expect(ready.mediaSourceId, 'source-a');
    expect(ready.streamIndex, 7);

    expect(requests.map((r) => r.url.host).toSet(), {'jellyfin.test'});
    expect(requests.map((r) => r.method), ['GET', 'POST', 'GET']);
    expect(requests.map((r) => r.headers['X-Emby-Token']), everyElement('token'));
    expect(requests.first.url.pathSegments, ['home', 'jf', 'Bazarr', 'Search', 'item/1?']);
    expect(requests.first.url.queryParameters, {'mediaSourceId': 'source a&b', 'language': 'pt-BR'});
    expect(requests[1].url.toString(), '$_base/Bazarr/Download');
    expect(jsonDecode(requests[1].body), {'candidateId': _candidate});
    expect(requests.last.url.toString(), '$_base/Bazarr/Status/$_operation');
    expect(MemoryLogOutput.getLogs().map((e) => e.message).join(), isNot(contains('private-option')));
  });

  test('subtitle requests stop at Jellyfin on redirects, including a POST 303', () async {
    final requests = <http.Request>[];
    final client = _client((request) async {
      requests.add(request);
      final status = request.method == 'POST' ? 303 : 302;
      return http.Response('', status, headers: {'Location': 'https://elsewhere.test/subtitle'});
    });

    final search = await client.searchBazarrSubtitles('item', 'source', 'pt-BR');
    final download = await client.downloadBazarrSubtitle(_candidate);
    final status = await client.getBazarrStatus(_operation);
    expect(search.state, JellyfinSubtitleState.failed);
    expect(download.state, JellyfinSubtitleState.unknown);
    expect(status.state, JellyfinSubtitleState.failed);
    expect(client.bazarrRouteMissing, isFalse);
    expect(requests.map((r) => r.method), ['GET', 'POST', 'GET']);
    expect(requests.map((r) => r.url.host), everyElement('jellyfin.test'));
    expect(requests.map((r) => r.followRedirects), everyElement(isFalse));
  });

  test('lost download response never retries on a fallback endpoint', () async {
    var downloadPosts = 0;
    var probes = 0;
    final client = JellyfinClient.forTesting(
      connection: testJellyfinConnection(baseUrl: _base, baseUrls: [_base, 'https://alt.test']),
      httpClient: MockClient((request) async {
        if (request.method == 'POST') downloadPosts++;
        throw TimeoutException('lost response');
      }),
      endpointProbeHttpClientFactory: () => MockClient((_) async {
        probes++;
        return jsonResponse({'Id': 'srv-1'});
      }),
    );
    addTearDown(client.close);
    final result = await client.downloadBazarrSubtitle(_candidate);
    expect(result.state, JellyfinSubtitleState.unknown);
    expect(downloadPosts, 1);
    expect(probes, 0);
  });

  test('missingRouteIsNotMissingItem', () async {
    final replies = [
      jsonResponse({'code': 'item_not_found'}, status: 404),
      http.Response('', 404),
      http.Response('<html>Proxy</html>', 404, headers: {'X-Response-Time-ms': '2'}),
      jsonResponse(_empty),
      http.Response('', 404, headers: {'X-Response-Time-ms': '61.4461'}),
    ];
    final client = _client((_) async => replies.removeAt(0));
    Future<JellyfinSubtitleOperation> search() => client.searchBazarrSubtitles('item', 'source', 'pt-BR');
    expect((await search()).code, 'item_not_found');
    for (var i = 0; i < 2; i++) {
      expect((await search()).state, JellyfinSubtitleState.failed);
      expect(client.bazarrRouteMissing, isFalse);
    }
    final empty = await search();
    expect(empty.state, JellyfinSubtitleState.results);
    expect(empty.candidates, isEmpty);
    expect((await search()).code, 'route_missing');
    expect(client.bazarrRouteMissing, isTrue);
    expect((await search()).code, 'route_missing');
    final newSession = _client((_) async => jsonResponse(_empty));
    expect(newSession.bazarrRouteMissing, isFalse);
    expect((await newSession.searchBazarrSubtitles('item', 'source', 'pt-BR')).state, JellyfinSubtitleState.results);
  });

  test('search timeout and access errors leave manual search available', () async {
    final replies = [
      http.Response('', 401),
      http.Response('', 403),
      jsonResponse({'code': 'selection_invalidated'}, status: 409),
      jsonResponse({'code': 'candidate_expired'}, status: 410),
      jsonResponse({'code': 'bazarr_unavailable'}, status: 503),
    ];
    final client = _client((_) async {
      if (replies.isEmpty) throw TimeoutException('search');
      return replies.removeAt(0);
    });
    for (final code in [
      'session_required',
      'permission_denied',
      'selection_invalidated',
      'candidate_expired',
      'bazarr_unavailable',
      'timeout',
    ]) {
      final error = await client.searchBazarrSubtitles('item', 'source', 'pt-BR');
      expect(error.state, JellyfinSubtitleState.failed);
      expect(error.code, code);
      expect(client.bazarrRouteMissing, isFalse);
    }
  });

  test('asynchronous results leave absent display fields unknown', () async {
    final replies = [
      jsonResponse({'state': 'searching', 'operationId': _operation}, status: 202),
      jsonResponse({
        'state': 'results',
        'candidates': [
          {'candidateId': _candidate, 'language': 'pt'},
        ],
      }),
    ];
    final client = _client((_) async => replies.removeAt(0));
    final search = await client.searchBazarrSubtitles('item', 'source', 'pt');
    expect(search.state, JellyfinSubtitleState.searching);
    final candidate = (await client.getBazarrStatus(search.operationId!)).candidates.single;
    expect(candidate.language, 'pt');
    expect(candidate.score, isNull);
    expect(candidate.release, isNull);
    expect(candidate.provider, isNull);
    expect(candidate.format, isNull);
    expect(candidate.forced, isNull);
    expect(candidate.hearingImpaired, isNull);
  });

  test('status distinguishes each outcome without inventing a playable track', () async {
    for (final (state, code) in [
      (JellyfinSubtitleState.refreshing, null),
      (JellyfinSubtitleState.failed, 'download_rejected'),
      (JellyfinSubtitleState.saved, 'track_ambiguous'),
      (JellyfinSubtitleState.unknown, 'confirmation_timeout'),
    ]) {
      final client = _client(
        (_) async => jsonResponse({'state': state.name, 'code': ?code, if (code == null) 'operationId': _operation}),
      );
      final status = await client.getBazarrStatus(_operation);
      expect(status.state, state);
      expect(status.code, code);
      expect(status.streamIndex, isNull);
    }
  });

  test('rejects malformed results and unconfirmed ready', () async {
    for (final body in [
      {'state': 'results'},
      {
        'state': 'results',
        'candidates': [
          {'language': 'pt-BR'},
        ],
      },
      {'state': 'ready', 'streamIndex': 7},
      {'state': 'ready', 'mediaSourceId': '   ', 'streamIndex': 0},
      {'state': 'ready', 'mediaSourceId': 'source-a'},
      {'state': 'ready', 'mediaSourceId': 'source-a', 'streamIndex': -1},
      {'state': 'ready', 'mediaSourceId': 'source-a', 'streamIndex': 1.5},
      {'state': 'pending', 'operationId': 'different'},
      {'state': 'ready', 'mediaSourceId': 'source-a', 'streamIndex': 7, 'operationId': 'different'},
    ]) {
      final client = _client((_) async => jsonResponse(body));
      final result = await client.getBazarrStatus(_operation);
      expect(result.state, JellyfinSubtitleState.failed, reason: body.toString());
      expect(result.streamIndex, isNull);
    }
  });

  test('ambiguous POST responses require checking the tracks', () async {
    for (final response in [
      http.Response('', 502),
      jsonResponse({'code': 'upstream_timeout'}, status: 408),
      jsonResponse({'code': 'upstream_error'}, status: 502),
      http.Response('<html>Proxy</html>', 200),
      jsonResponse({'state': 'pending'}, status: 202),
      jsonResponse({'state': 'ready', 'mediaSourceId': 'source-a', 'streamIndex': 0}),
    ]) {
      final client = _client((_) async => response);
      expect((await client.downloadBazarrSubtitle(_candidate)).state, JellyfinSubtitleState.unknown);
    }
  });

  test('offline and Emby connections never call the plugin', () async {
    var calls = 0;
    Future<http.Response> handler(http.Request request) async {
      calls++;
      return jsonResponse(_empty);
    }

    final emby = testEmbyClient(handler: handler);
    addTearDown(emby.close);
    final offline = _client(handler)..setOfflineMode(true);
    for (final client in [emby, offline]) {
      expect((await client.searchBazarrSubtitles('item', 'source', 'pt-BR')).code, 'unsupported');
      expect((await client.downloadBazarrSubtitle(_candidate)).code, 'unsupported');
      expect((await client.getBazarrStatus(_operation)).code, 'unsupported');
    }
    expect(calls, 0);
  });

  test('cancelled searches cannot suppress search in this session', () async {
    final abort = AbortController();
    final client = _client((_) async {
      abort.abort();
      return http.Response('', 404, headers: {'x-response-time-ms': '10'});
    });
    await client.searchBazarrSubtitles('item', 'source', 'pt-BR', abort: abort);
    expect(client.bazarrRouteMissing, isFalse);
  });
}
