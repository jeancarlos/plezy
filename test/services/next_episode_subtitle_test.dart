import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/services/file_info_parser.dart';
import 'package:plezy/services/jellyfin_api_cache.dart';
import 'package:plezy/services/next_episode_subtitle.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/http_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const current = MediaItem.jellyfin(
    id: 'e1',
    serverId: 'srv-1',
    libraryId: 'regular',
    grandparentId: 'series',
    kind: MediaKind.episode,
  );
  final next = current.copyWith(id: 'e2');
  const reader = JellyfinFileInfoStreamReader();
  final stream = <String, dynamic>{
    'Type': 'Subtitle',
    'Language': 'por',
    'IsExternal': true,
    'Path': 'E1.pt-BR.srt',
    'Index': 4,
  };
  final selected = subtitlePreferenceForNext(reader.toSubtitleTrack(stream, 4))!;

  test('preserves region and flags, skips unknown language', () {
    expect(selected.language, 'pt-BR');
    expect(subtitlePreferenceForNext(reader.toSubtitleTrack({'Language': 'und'}, 1)), isNull);
    expect(subtitlePreferenceForNext(reader.toSubtitleTrack({'Language': 'pob'}, 1)), selected);
    expect(
      subtitlePreferenceForNext(reader.toSubtitleTrack({'Language': 'por', 'Title': 'Português (Brasil)'}, 1)),
      selected,
    );
    expect(subtitlePreferenceForNext(reader.toSubtitleTrack({'Language': 'pt-PT'}, 1)), isNot(selected));
    expect(
      subtitlePreferenceForNext(reader.toSubtitleTrack({...stream, 'IsForced': true, 'IsHearingImpaired': true}, 1)),
      (language: 'pt-BR', forced: true, hearingImpaired: true),
    );
  });

  late List<String> requests;
  late List<Object?> streams;
  late bool active, appeared, watched, multiple, lostReply, switched, changedSource;
  late Future<void> Function(MediaItem? target) run;
  late List<Map<String, dynamic>> candidates;
  late List<Object?> posts;
  late int pendingChecks;
  setUp(() {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    JellyfinApiCache.initialize(db);
    addTearDown(db.close);
    final queued = NextEpisodeSubtitle();
    requests = [];
    streams = [
      {'Type': 'Video', 'Index': 0},
    ];
    active = true;
    appeared = watched = multiple = lostReply = switched = changedSource = false;
    candidates = [
      {'language': 'pt-PT', 'candidateId': 'wrong', 'score': 100},
      {'language': 'pt-BR', 'candidateId': 'sdh', 'hearingImpaired': true, 'score': 98},
      {'language': 'pt-BR', 'candidateId': 'forced', 'forced': true, 'score': 97},
      {'language': 'pt-BR', 'candidateId': 'low', 'score': 40},
      {'language': 'pt-BR', 'candidateId': 'best', 'score': 93},
    ];
    posts = [];
    pendingChecks = 0;
    run = (target) async {
      // Reconnect between attempts, including after losing a POST response.
      final client = testJellyfinClient(
        connection: testJellyfinConnection(baseUrl: 'http://127.0.0.1'),
        handler: (request) async {
          final path = request.url.path;
          requests.add(path);
          if (path == '/Users/user-1/Items/e2') {
            return jsonResponse({
              'Id': 'e2',
              'Type': 'Episode',
              'SeriesId': 'series',
              'UserData': {'Played': watched, 'PlayCount': watched ? 1 : 0},
              'MediaSources': [
                {
                  'Id': changedSource && requests.contains('/Bazarr/Status/scan') ? 'different' : 's2',
                  'MediaStreams': streams,
                },
                if (multiple) {'Id': 'alt', 'MediaStreams': streams},
              ],
            });
          }
          if (path == '/Bazarr/Search/e2') {
            expect(request.url.queryParameters, {'language': 'pt-BR', 'mediaSourceId': 's2'});
            return jsonResponse({'state': 'searching', 'operationId': 'scan'}, status: 202);
          }
          if (path == '/Bazarr/Status/scan') {
            if (pendingChecks-- > 0) return jsonResponse({'state': 'searching', 'operationId': 'scan'});
            if (switched) active = false;
            if (appeared) streams.add(stream);
            return jsonResponse({'state': 'results', 'candidates': candidates});
          }
          if (path == '/Bazarr/Download') {
            posts.add(jsonDecode(request.body));
            if (lostReply) return jsonResponse({}, status: 502);
            return jsonResponse({'state': 'pending', 'operationId': 'save'}, status: 202);
          }
          if (path == '/Bazarr/Status/save') {
            streams.add(stream);
            return jsonResponse({'state': 'ready', 'mediaSourceId': 's2', 'streamIndex': 4});
          }
          throw StateError(path);
        },
      );
      addTearDown(client.close);
      await queued.prepare(
        client: client,
        current: current,
        next: target,
        preference: selected,
        stillCurrent: () => active,
        pollInterval: Duration.zero,
      );
    };
  });

  test('one episode only, one POST, warm the new stream for playback', () async {
    await Future.wait([run(next), run(next)]);
    await run(next);
    expect(posts, [
      {'candidateId': 'best'},
    ]);
    expect(requests.where((p) => p.contains('/Search/')), hasLength(1));
    expect(requests.last, '/Users/user-1/Items/e2');
    expect(requests, contains('/Bazarr/Status/save'));
  });
  test('ignores end of queue, already watched, different show, server or library', () async {
    for (final item in [
      null,
      current,
      next.copyWith(viewCount: 1),
      next.copyWith(grandparentId: 'other'),
      next.copyWith(serverId: 'other'),
      next.copyWith(libraryId: 'anime'),
      next.copyWith(kind: MediaKind.movie),
    ]) {
      await run(item);
    }
    expect(requests, isEmpty);
  });
  for (final external in [true, false]) {
    test('no search for already available subtitle (external=$external)', () async {
      streams.add({'Type': 'Subtitle', 'Language': 'pob', 'IsExternal': external});
      await run(next);
      expect(requests, hasLength(1));
    });
  }
  test('does not overwrite a subtitle added during search', () async {
    appeared = true;
    await run(next);
    expect(requests, contains('/Bazarr/Status/scan'));
    expect(posts, isEmpty);
  });
  test('a slow search still submits exactly once after 35 checks', () async {
    pendingChecks = 34;
    await run(next);
    expect(requests.where((path) => path == '/Bazarr/Status/scan'), hasLength(35));
    expect(posts, hasLength(1));
  });
  test('ambiguous POST is not retried even on a new track event', () async {
    lostReply = true;
    await run(next);
    await run(next);
    expect(posts, hasLength(1));
  });
  test('a different source after search invalidates the result', () async {
    changedSource = true;
    await run(next);
    expect(requests, contains('/Bazarr/Status/scan'));
    expect(posts, isEmpty);
  });
  test('changed profile or disabled subtitles abort a pending search', () async {
    switched = true;
    await run(next);
    expect(requests.last, '/Bazarr/Status/scan');
    expect(posts, isEmpty);
  });
  test('empty media information cannot confirm a missing subtitle', () async {
    streams.clear();
    await run(next);
    expect(requests, hasLength(1));
  });
  test('a forced pt-BR or regular pt-PT does not cover regular pt-BR', () async {
    streams.addAll([
      {...stream, 'IsForced': true},
      {'Type': 'Subtitle', 'Language': 'pt-PT'},
    ]);
    await run(next);
    expect(posts, hasLength(1));
  });
  test('newly watched episode is skipped', () async {
    watched = true;
    await run(next);
    expect(requests, hasLength(1));
  });
  test('ambiguous version is skipped', () async {
    multiple = true;
    await run(next);
    expect(requests, hasLength(1));
  });
  test('selection or profile changes while fetching', () async {
    final pending = run(next);
    active = false;
    await pending;
    expect(requests.where((p) => p.contains('/Bazarr/')), isEmpty);
  });
  test('no fallback to another language, forced or SDH', () async {
    candidates.removeRange(3, 5);
    await run(next);
    expect(posts, isEmpty);
    expect(requests, contains('/Bazarr/Status/scan'));
  });
}
