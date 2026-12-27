import 'dart:async';

import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/focus/input_mode_tracker.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/media_source_info.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/services/jellyfin_client.dart';
import 'package:plezy/services/playback_subtitle_resolver.dart';
import 'package:plezy/services/playback_initialization_types.dart';
import 'package:plezy/widgets/overlay_sheet.dart';
import 'package:plezy/widgets/video_controls/models/track_controls_state.dart';
import 'package:plezy/widgets/video_controls/sheets/track_sheet.dart';
import 'package:provider/provider.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/multi_server_fixtures.dart';
import '../test_helpers/http_fixtures.dart';
import '../test_helpers/theme.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    LocaleSettings.setLocaleSync(AppLocale.en);
  });

  group('TrackSheet subtitle controls', () {
    testWidgets('jellyfinSearchByRemote', (tester) async {
      await tester.runAsync(() => LocaleSettings.setLocale(AppLocale.pt));
      addTearDown(() => LocaleSettings.setLocaleSync(AppLocale.en));
      final requests = <Uri>[];
      final client = testJellyfinClient(
        handler: (request) async {
          requests.add(request.url);
          if (requests.length == 1) return http.Response('', 403);
          return http.Response('', 404, headers: {'X-Response-Time-ms': '1'});
        },
      );
      final state = await _openJellyfinTracks(tester, client, testMultiServer(clients: [client]).provider);
      expect(find.text('Buscar legendas'), findsOneWidget);
      expect(requests, isEmpty);
      for (var i = 0; i < 2; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'TrackSheet_search');
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(requests.single.path, '/Bazarr/Search/123');
      expect(requests.single.queryParameters, {'mediaSourceId': 'source-a', 'language': 'pt-BR'});
      expect(find.text(t.videoControls.subtitlePermissionDenied), findsOneWidget);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'SubtitleSearch_language');
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.text('Português (Portugal)'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'SubtitleSearch_language');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'TrackSheet_search');
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.text(t.videoControls.subtitleSearchUnavailable), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.textContaining('Local'), findsOneWidget);
      expect(find.text('Buscar legendas'), findsNothing);
      expect(state.canSearchSubtitles, isFalse);
      expect(requests, hasLength(2));
    });

    testWidgets('manual refresh returns to the updated track list without another download', (tester) async {
      var posts = 0;
      int? selected;
      TrackControlsState? updated;
      final client = testJellyfinClient(
        handler: (request) async {
          if (request.method == 'POST') {
            posts++;
            return jsonResponse({'state': 'pending', 'operationId': 'operation'}, status: 202);
          }
          if (request.url.path.endsWith('/Status/operation')) return jsonResponse({'state': 'saved'});
          return jsonResponse({
            'state': 'results',
            'candidates': [
              {'candidateId': 'id', 'release': 'WEB-DL', 'language': 'pt-BR'},
            ],
          });
        },
      );
      await _openJellyfinTracks(
        tester,
        client,
        testMultiServer(clients: [client]).provider,
        current: () => updated,
        refresh: () async {
          updated = TrackControlsState(
            subtitleSearchSupported: false,
            sourceSubtitleTracks: [
              MediaSubtitleTrack(id: 7, title: 'Newly saved', selected: false, forced: false, external: true),
            ],
            sourceSubtitleSidecars: [
              PlaybackSubtitleSidecar(sourceStreamId: 7, track: SubtitleTrack.uri('https://jf.example.com/7.srt')),
            ],
            onSwitchSubtitle: (choice) async => selected = choice.sourceStreamId,
          );
        },
      );
      await tester.tap(find.text('Search Subtitles'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('WEB-DL'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      await tester.tap(find.text(t.videoControls.refreshSubtitleTracks));
      await tester.pumpAndSettle();
      expect(find.textContaining('Local'), findsOneWidget);
      expect(selected, isNull);
      await tester.tap(find.textContaining('Newly saved'));
      await tester.pumpAndSettle();
      expect(selected, 7);
      expect(posts, 1);
    });

    testWidgets('switching profiles before the first search never uses either session', (tester) async {
      final calls = <String>[];
      final original = testJellyfinClient(
        handler: (request) async {
          calls.add('original');
          return http.Response('', 403);
        },
      );
      addTearDown(original.close);
      final replacement = testJellyfinClient(
        connection: testJellyfinConnection(userId: 'other-profile'),
        handler: (request) async {
          calls.add('replacement');
          return http.Response('', 403);
        },
      );
      final servers = testMultiServer(clients: [original]);
      await _openJellyfinTracks(tester, original, servers.provider);
      servers.manager.debugRegisterClientForTesting(replacement);
      await tester.tap(find.text('Search Subtitles'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      expect(find.byType(TrackSheet), findsNothing);
    });

    test('only Jellyfin movies and episodes with an active source are eligible', () {
      final client = testJellyfinClient();
      addTearDown(client.close);
      bool eligible(MediaKind kind, {String? source = 'a', bool live = false, bool supported = true}) =>
          TrackControlsState(
            ratingKey: '123',
            serverId: 'srv-1',
            mediaSourceId: source,
            metadata: MediaItem.jellyfin(id: '123', serverId: 'srv-1', kind: kind),
            isLive: live,
            subtitleSearchSupported: supported,
            jellyfinClient: client,
          ).canSearchSubtitles;
      expect(eligible(MediaKind.movie), isTrue);
      expect(eligible(MediaKind.episode), isTrue);
      expect(eligible(MediaKind.clip), isFalse);
      expect(eligible(MediaKind.movie, source: null), isFalse);
      expect(eligible(MediaKind.movie, source: ' '), isFalse);
      expect(eligible(MediaKind.movie, live: true), isFalse);
      expect(eligible(MediaKind.movie, supported: false), isFalse);
    });

    testWidgets('shows subtitle search when Plex search is available without subtitle tracks', (tester) async {
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(
          audio: [
            AudioTrack(id: 'a1'),
            AudioTrack(id: 'a2'),
          ],
        ),
        track: const TrackSelection(
          audio: AudioTrack(id: 'a1'),
          subtitle: SubtitleTrack.off,
        ),
      );

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: const TrackControlsState(
          ratingKey: '123',
          serverId: 'plex-server',
          subtitleSearchSupported: true,
        ),
      );

      expect(find.text('Search Subtitles'), findsOneWidget);
    });

    testWidgets('hides subtitle search when external subtitle search is unsupported', (tester) async {
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(
          audio: [
            AudioTrack(id: 'a1'),
            AudioTrack(id: 'a2'),
          ],
        ),
        track: const TrackSelection(
          audio: AudioTrack(id: 'a1'),
          subtitle: SubtitleTrack.off,
        ),
      );

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: const TrackControlsState(
          ratingKey: '123',
          serverId: 'jellyfin-server',
          subtitleSearchSupported: false,
        ),
      );

      expect(find.text('Search Subtitles'), findsNothing);
    });

    testWidgets('keeps source stream zero distinct from turning subtitles off', (tester) async {
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(),
        track: const TrackSelection(subtitle: SubtitleTrack.off),
      );
      PlaybackSourceSubtitleChoice? switchedChoice;

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: TrackControlsState(
          isTranscoding: true,
          sourceSubtitleTracks: [MediaSubtitleTrack(id: 0, title: 'Stream zero', selected: false, forced: false)],
          selectedSubtitleChoice: const PlaybackSourceSubtitleChoice.off(),
          onSwitchSubtitle: (choice) async {
            switchedChoice = choice;
          },
          subtitleSearchSupported: false,
        ),
      );

      await tester.tap(find.text('Stream zero'));
      expect(switchedChoice, const PlaybackSourceSubtitleChoice.source(0));
    });

    testWidgets('does not tick a source row the engine is not playing', (tester) async {
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(),
        track: const TrackSelection(subtitle: SubtitleTrack.off),
      );

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: TrackControlsState(
          isTranscoding: true,
          sourceSubtitleTracks: [
            MediaSubtitleTrack(id: 1, languageCode: 'eng', codec: 'srt', selected: true, forced: false),
          ],
          selectedSubtitleChoice: null,
          onSwitchSubtitle: (_) async {},
          subtitleSearchSupported: false,
        ),
      );

      expect(_rowCheck('Off'), findsOneWidget);
      expect(_rowCheck('English'), findsNothing);
    });

    testWidgets('keeps the tick on a burned-in source subtitle with no native track', (tester) async {
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(),
        track: const TrackSelection(subtitle: SubtitleTrack.off),
      );

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: TrackControlsState(
          isTranscoding: true,
          sourceSubtitleTracks: [
            MediaSubtitleTrack(id: 1, languageCode: 'eng', codec: 'srt', selected: true, forced: false),
          ],
          selectedSubtitleChoice: const PlaybackSourceSubtitleChoice.source(1),
          sourceSubtitleSidecars: const [],
          onSwitchSubtitle: (_) async {},
          subtitleSearchSupported: false,
        ),
      );

      expect(_rowCheck('English'), findsOneWidget);
      expect(_rowCheck('Off'), findsNothing);
    });

    testWidgets('drops the tick when a sidecar-backed source subtitle never attached', (tester) async {
      const sidecarUri = 'https://example.test/source/never-attached.srt';
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(),
        track: const TrackSelection(subtitle: SubtitleTrack.off),
      );

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: TrackControlsState(
          isTranscoding: true,
          sourceSubtitleTracks: [
            MediaSubtitleTrack(id: 1, languageCode: 'eng', codec: 'srt', selected: true, forced: false),
          ],
          selectedSubtitleChoice: const PlaybackSourceSubtitleChoice.source(1),
          sourceSubtitleSidecars: [
            PlaybackSubtitleSidecar(
              sourceStreamId: 1,
              track: SubtitleTrack.uri(sidecarUri, title: 'English', codec: 'srt'),
            ),
          ],
          onSwitchSubtitle: (_) async {},
          subtitleSearchSupported: false,
        ),
      );

      expect(_rowCheck('Off'), findsOneWidget);
      expect(_rowCheck('English'), findsNothing);
    });

    testWidgets('keeps an unloaded source sidecar selectable', (tester) async {
      const remoteUri = 'https://example.test/source/remote.ass';
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(
          subtitle: [SubtitleTrack(id: 's1', language: 'eng', codec: 'srt')],
        ),
        track: const TrackSelection(
          subtitle: SubtitleTrack(id: 's1', language: 'eng', codec: 'srt'),
        ),
      );
      PlaybackSourceSubtitleChoice? switchedSourceChoice;

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: TrackControlsState(
          sourceSubtitleTracks: [
            MediaSubtitleTrack(id: 1, languageCode: 'eng', codec: 'srt', selected: true, forced: false),
            MediaSubtitleTrack(
              id: 2,
              title: 'Remote sidecar',
              codec: 'ass',
              external: true,
              selected: false,
              forced: false,
            ),
          ],
          selectedSubtitleChoice: const PlaybackSourceSubtitleChoice.source(1),
          sourceSubtitleSidecars: [
            PlaybackSubtitleSidecar(
              sourceStreamId: 2,
              track: SubtitleTrack.uri(remoteUri, title: 'Remote sidecar', codec: 'ass'),
            ),
          ],
          onSwitchSubtitle: (choice) async {
            switchedSourceChoice = choice;
          },
          subtitleSearchSupported: false,
        ),
      );

      expect(find.text('English'), findsOneWidget);
      expect(find.text('Remote sidecar'), findsOneWidget);

      await tester.tap(find.text('Remote sidecar'));
      expect(switchedSourceChoice, const PlaybackSourceSubtitleChoice.source(2));
    });

    testWidgets('a refreshed sidecar replaces the old selected file at a reused index', (tester) async {
      const uri = 'https://example.test/Videos/item/a/Subtitles/7/Stream.srt';
      const previous = SubtitleTrack(id: 's7', title: 'Former sidecar', codec: 'srt', isExternal: true, uri: uri);
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(subtitle: [previous]),
        track: const TrackSelection(subtitle: previous),
      );
      PlaybackSourceSubtitleChoice? switched;
      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: TrackControlsState(
          sourceSubtitleTracks: [
            MediaSubtitleTrack(
              id: 7,
              title: 'Current sidecar',
              codec: 'srt',
              external: true,
              selected: false,
              forced: false,
            ),
          ],
          selectedSubtitleChoice: const PlaybackSourceSubtitleChoice.source(7),
          sourceSubtitleSidecars: [
            PlaybackSubtitleSidecar(
              sourceStreamId: 7,
              replacedUris: const {uri},
              track: SubtitleTrack.uri('$uri?subtitleRefresh=updated', title: 'Current sidecar', codec: 'srt'),
            ),
          ],
          onSwitchSubtitle: (choice) async => switched = choice,
          subtitleSearchSupported: false,
        ),
      );
      expect(find.text('Former sidecar'), findsNothing);
      await tester.tap(find.text('Current sidecar'));
      expect(switched, const PlaybackSourceSubtitleChoice.source(7));
    });

    testWidgets('does not duplicate a previously attached sidecar after selecting an embedded track', (tester) async {
      const remoteUri = 'https://example.test/source/attached.ass';
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(
          subtitle: [
            SubtitleTrack(id: 's1', language: 'eng', codec: 'srt'),
            SubtitleTrack(id: 's2', title: 'Remote sidecar', codec: 'ass', isExternal: true, uri: remoteUri),
          ],
        ),
        track: const TrackSelection(
          subtitle: SubtitleTrack(id: 's1', language: 'eng', codec: 'srt'),
        ),
      );

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: TrackControlsState(
          sourceSubtitleTracks: [
            MediaSubtitleTrack(id: 1, languageCode: 'eng', codec: 'srt', selected: true, forced: false),
            MediaSubtitleTrack(
              id: 2,
              title: 'Remote sidecar',
              codec: 'ass',
              external: true,
              selected: false,
              forced: false,
            ),
          ],
          selectedSubtitleChoice: const PlaybackSourceSubtitleChoice.source(1),
          sourceSubtitleSidecars: [
            PlaybackSubtitleSidecar(
              sourceStreamId: 2,
              track: SubtitleTrack.uri(remoteUri, title: 'Remote sidecar', codec: 'ass'),
            ),
          ],
          onSwitchSubtitle: (_) async {},
          subtitleSearchSupported: false,
        ),
      );

      expect(find.text('Remote sidecar'), findsOneWidget);
    });

    testWidgets('keeps an unloaded source sidecar beside an unrelated downloaded subtitle', (tester) async {
      const sourceUri = 'https://example.test/source/unloaded.ass';
      const downloadedUri = 'file:///tmp/downloaded.srt';
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(
          subtitle: [
            SubtitleTrack(id: 's1', title: 'Embedded subtitle', codec: 'srt'),
            SubtitleTrack(
              id: 'downloaded',
              title: 'Downloaded subtitle',
              codec: 'srt',
              isExternal: true,
              uri: downloadedUri,
            ),
          ],
        ),
        track: const TrackSelection(
          subtitle: SubtitleTrack(id: 's1', title: 'Embedded subtitle', codec: 'srt'),
        ),
      );

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: TrackControlsState(
          sourceSubtitleTracks: [
            MediaSubtitleTrack(
              id: 2,
              title: 'Remote sidecar',
              codec: 'ass',
              external: true,
              selected: false,
              forced: false,
            ),
          ],
          selectedSubtitleChoice: const PlaybackSourceSubtitleChoice.source(1),
          sourceSubtitleSidecars: [
            PlaybackSubtitleSidecar(
              sourceStreamId: 2,
              track: SubtitleTrack.uri(sourceUri, title: 'Remote sidecar', codec: 'ass'),
            ),
          ],
          onSwitchSubtitle: (_) async {},
          subtitleSearchSupported: false,
        ),
      );

      expect(find.text('Downloaded subtitle'), findsOneWidget);
      expect(find.text('Remote sidecar'), findsOneWidget);
    });

    testWidgets('keeps a source sheet open until the async selection commits', (tester) async {
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(
          subtitle: [SubtitleTrack(id: 's1', language: 'eng', codec: 'srt')],
        ),
        track: const TrackSelection(
          subtitle: SubtitleTrack(id: 's1', language: 'eng', codec: 'srt'),
        ),
      );
      final selectionGate = Completer<void>();
      late BuildContext hostContext;

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(extensions: const [testMonoTokens]),
          home: OverlaySheetHost(
            child: Builder(
              builder: (context) {
                hostContext = context;
                return const Scaffold(body: SizedBox.expand());
              },
            ),
          ),
        ),
      );
      final sheetResult = OverlaySheetController.of(hostContext).show<void>(
        builder: (_) => SizedBox(
          height: 400,
          child: TrackSheet(
            player: player,
            trackControlsState: TrackControlsState(
              sourceSubtitleTracks: [
                MediaSubtitleTrack(id: 1, languageCode: 'eng', codec: 'srt', selected: true, forced: false),
                MediaSubtitleTrack(
                  id: 2,
                  title: 'Remote sidecar',
                  codec: 'ass',
                  external: true,
                  selected: false,
                  forced: false,
                ),
              ],
              selectedSubtitleChoice: const PlaybackSourceSubtitleChoice.source(1),
              sourceSubtitleSidecars: [
                PlaybackSubtitleSidecar(
                  sourceStreamId: 2,
                  track: SubtitleTrack.uri(
                    'https://example.test/source/pending.ass',
                    title: 'Remote sidecar',
                    codec: 'ass',
                  ),
                ),
              ],
              onSwitchSubtitle: (_) => selectionGate.future,
              subtitleSearchSupported: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Remote sidecar'));
      await tester.pump();

      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.text('Remote sidecar'), findsOneWidget);

      selectionGate.complete();
      await tester.pumpAndSettle();
      await sheetResult;

      expect(find.text('Remote sidecar'), findsNothing);
    });

    testWidgets('direct-play embedded selection stays on the native player path', (tester) async {
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(
          subtitle: [
            SubtitleTrack(id: 's1', language: 'eng', codec: 'srt'),
            SubtitleTrack(id: 's2', language: 'swe', codec: 'srt'),
          ],
        ),
        track: const TrackSelection(
          subtitle: SubtitleTrack(id: 's1', language: 'eng', codec: 'srt'),
        ),
      );
      PlaybackSourceSubtitleChoice? switchedSourceChoice;

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: TrackControlsState(
          sourceSubtitleTracks: [
            MediaSubtitleTrack(id: 1, languageCode: 'eng', selected: true, forced: false),
            MediaSubtitleTrack(id: 2, languageCode: 'swe', selected: false, forced: false),
          ],
          selectedSubtitleChoice: const PlaybackSourceSubtitleChoice.source(1),
          onSwitchSubtitle: (choice) async {
            switchedSourceChoice = choice;
          },
          subtitleSearchSupported: false,
        ),
      );

      await tester.tap(find.text('Swedish'));

      expect(player.lastSelectedSubtitle?.id, 's2');
      expect(switchedSourceChoice, isNull);
    });

    testWidgets('does not append source sidecars already loaded as primary and secondary tracks', (tester) async {
      const primaryUri = 'https://example.test/source/primary.ass';
      const secondaryUri = 'https://example.test/source/secondary.ass';
      final player = _FakeTrackSheetPlayer(
        supportsSecondarySubtitles: true,
        tracks: const Tracks(
          subtitle: [
            SubtitleTrack(id: 's1', title: 'Primary sidecar', codec: 'ass', isExternal: true, uri: primaryUri),
            SubtitleTrack(id: 's2', title: 'Secondary sidecar', codec: 'ass', isExternal: true, uri: secondaryUri),
          ],
        ),
        track: const TrackSelection(
          subtitle: SubtitleTrack(id: 's1', title: 'Primary sidecar', codec: 'ass', isExternal: true, uri: primaryUri),
          secondarySubtitle: SubtitleTrack(
            id: 's2',
            title: 'Secondary sidecar',
            codec: 'ass',
            isExternal: true,
            uri: secondaryUri,
          ),
        ),
      );

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: TrackControlsState(
          sourceSubtitleTracks: [
            MediaSubtitleTrack(
              id: 1,
              title: 'Primary sidecar',
              codec: 'ass',
              external: true,
              selected: true,
              forced: false,
            ),
            MediaSubtitleTrack(
              id: 2,
              title: 'Secondary sidecar',
              codec: 'ass',
              external: true,
              selected: false,
              forced: false,
            ),
          ],
          selectedSubtitleChoice: const PlaybackSourceSubtitleChoice.source(1),
          selectedSecondarySubtitleStreamId: 2,
          sourceSubtitleSidecars: [
            PlaybackSubtitleSidecar(
              sourceStreamId: 1,
              track: SubtitleTrack.uri(primaryUri, title: 'Primary sidecar', codec: 'ass'),
            ),
            PlaybackSubtitleSidecar(
              sourceStreamId: 2,
              track: SubtitleTrack.uri(secondaryUri, title: 'Secondary sidecar', codec: 'ass'),
            ),
          ],
          onSwitchSubtitle: (_) async {},
          subtitleSearchSupported: false,
        ),
      );

      expect(find.text('Primary sidecar'), findsOneWidget);
      expect(find.text('Secondary sidecar'), findsOneWidget);
    });
  });

  group('TrackSheet source audio controls', () {
    testWidgets('ticks the source row the engine is playing on a direct play', (tester) async {
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(
          audio: [
            AudioTrack(id: 'a1'),
            AudioTrack(id: 'a2'),
          ],
        ),
        track: const TrackSelection(
          audio: AudioTrack(id: 'a2'),
          subtitle: SubtitleTrack.off,
        ),
      );

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: TrackControlsState(
          sourceAudioTracks: [
            MediaAudioTrack(id: 1, title: 'Server default', selected: true),
            MediaAudioTrack(id: 2, title: 'External commentary', selected: false, external: true),
          ],
          selectedAudioStreamId: null,
          onSwitchAudioStreamId: (_) async {},
          subtitleSearchSupported: false,
        ),
      );

      expect(_rowCheck('External commentary'), findsOneWidget);
      expect(_rowCheck('Server default'), findsNothing);
    });

    testWidgets('keeps the server flag on a transcode, where mpv has no per-source track', (tester) async {
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(audio: [AudioTrack(id: 'a1')]),
        track: const TrackSelection(
          audio: AudioTrack(id: 'a1'),
          subtitle: SubtitleTrack.off,
        ),
      );

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: TrackControlsState(
          isTranscoding: true,
          sourceAudioTracks: [
            MediaAudioTrack(id: 1, title: 'Japanese stereo', selected: false),
            MediaAudioTrack(id: 2, title: 'English surround', selected: true),
          ],
          selectedAudioStreamId: null,
          onSwitchAudioStreamId: (_) async {},
          subtitleSearchSupported: false,
        ),
      );

      expect(_rowCheck('English surround'), findsOneWidget);
      expect(_rowCheck('Japanese stereo'), findsNothing);
    });
  });

  group('TrackSheet two-line labels', () {
    testWidgets('renders language as the primary line and tech detail below', (tester) async {
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(
          audio: [
            AudioTrack(id: 'a1', language: 'eng', codec: 'aac', channels: 2),
            AudioTrack(
              id: 'a2',
              title: 'Dolby Digital Plus 5.1 with Atmos',
              language: 'ta',
              codec: 'eac3',
              channels: 6,
            ),
          ],
        ),
        track: const TrackSelection(
          audio: AudioTrack(id: 'a1', language: 'eng', codec: 'aac', channels: 2),
          subtitle: SubtitleTrack.off,
        ),
      );

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: const TrackControlsState(subtitleSearchSupported: false),
      );

      expect(find.text('English'), findsOneWidget);
      expect(find.text('AAC · Stereo'), findsOneWidget);
      expect(find.text('Tamil'), findsOneWidget);
      expect(find.text('Dolby Digital Plus 5.1 with Atmos · E-AC3 · 5.1'), findsOneWidget);

      final englishTile = find.ancestor(of: find.text('English'), matching: find.byType(ListTile));
      final tamilTile = find.ancestor(of: find.text('Tamil'), matching: find.byType(ListTile));
      expect(tester.getSemantics(englishTile).getSemanticsData().flagsCollection.isSelected, Tristate.isTrue);
      expect(tester.getSemantics(tamilTile).getSemanticsData().flagsCollection.isSelected, Tristate.isFalse);
    });

    testWidgets('tells a DTS-HD MA track from its DTS core by mpv codec-profile (#2603)', (tester) async {
      // mpv's demuxer calls both tracks `dts` with the same layout and title;
      // only the profile separates them.
      const ma = AudioTrack(
        id: 'a1',
        title: 'Surround 5.1',
        language: 'eng',
        codec: 'dts',
        codecProfile: 'DTS-HD MA',
        channels: 6,
      );
      final player = _FakeTrackSheetPlayer(
        tracks: const Tracks(
          audio: [
            ma,
            AudioTrack(
              id: 'a2',
              title: 'Surround 5.1',
              language: 'eng',
              codec: 'dts',
              codecProfile: 'DTS',
              channels: 6,
            ),
          ],
        ),
        track: const TrackSelection(audio: ma, subtitle: SubtitleTrack.off),
      );

      await _pumpTrackSheet(
        tester,
        player: player,
        trackControlsState: const TrackControlsState(subtitleSearchSupported: false),
      );

      expect(find.text('Surround 5.1 · DTS-HD MA · 5.1'), findsOneWidget);
      expect(find.text('Surround 5.1 · DTS · 5.1'), findsOneWidget);
    });
  });

  group('TrackControlsState.hasSubtitleControls', () {
    test('counts source subtitles only when source switching is available', () {
      final sourceSubtitle = MediaSubtitleTrack(id: 1, selected: false, forced: false);

      expect(
        TrackControlsState(
          isTranscoding: true,
          sourceSubtitleTracks: [sourceSubtitle],
        ).hasSubtitleControls(const Tracks()),
        isFalse,
      );
      expect(
        TrackControlsState(
          isTranscoding: true,
          sourceSubtitleTracks: [sourceSubtitle],
          onSwitchSubtitle: (_) async {},
        ).hasSubtitleControls(const Tracks()),
        isTrue,
      );
    });

    test('live server-side tracks enable the source column without a transcode flag', () {
      // A Plex live session delivers subtitles by rebuilding the stream with
      // the chosen track burned in (DVB bitmap subtitles, issue #1983).
      final liveTrack = MediaSubtitleTrack(id: 92, codec: 'dvb_subtitle', selected: false, forced: false);
      final state = TrackControlsState(isLive: true, sourceSubtitleTracks: [liveTrack], onSwitchSubtitle: (_) async {});
      expect(state.canUseSourceSubtitles, isTrue);
      expect(state.hasSubtitleControls(const Tracks()), isTrue);

      // A live stream exposing none keeps the native list so in-band CEA
      // captions stay client-rendered (issue #1590).
      const withoutTracks = TrackControlsState(isLive: true, subtitleSearchSupported: false);
      expect(withoutTracks.canUseSourceSubtitles, isFalse);
      expect(withoutTracks.hasSubtitleControls(const Tracks()), isFalse);
    });

    test('counts direct-play source sidecars without replacing native tracks', () {
      const sourceUri = 'https://example.test/source/available.ass';
      final sourceSidecar = MediaSubtitleTrack(id: 1, external: true, selected: false, forced: false);
      final state = TrackControlsState(
        sourceSubtitleTracks: [sourceSidecar],
        sourceSubtitleSidecars: [
          PlaybackSubtitleSidecar(sourceStreamId: sourceSidecar.id, track: SubtitleTrack.uri(sourceUri)),
        ],
        onSwitchSubtitle: (_) async {},
      );

      expect(state.canUseSourceSubtitles, isFalse);
      expect(state.directPlaySourceSidecars, [sourceSidecar]);
      expect(state.hasSubtitleControls(const Tracks()), isTrue);
    });

    test('does not misclassify a Jellyfin external-delivery embedded row as a sidecar', () {
      final sourceTrack = MediaSubtitleTrack(id: 1, usesExternalDelivery: true, selected: false, forced: false);
      final state = TrackControlsState(sourceSubtitleTracks: [sourceTrack], onSwitchSubtitle: (_) async {});

      expect(state.directPlaySourceSidecars, isEmpty);
    });

    test('ignores player subtitle placeholders', () {
      const state = TrackControlsState(subtitleSearchSupported: false);

      expect(state.hasSubtitleControls(const Tracks(subtitle: [SubtitleTrack.auto, SubtitleTrack.off])), isFalse);
      expect(state.hasSubtitleControls(const Tracks(subtitle: [SubtitleTrack(id: 's1')])), isTrue);
    });
  });
}

Future<TrackControlsState> _openJellyfinTracks(
  WidgetTester tester,
  JellyfinClient client,
  MultiServerProvider provider, {
  TrackControlsState? Function()? current,
  Future<void> Function()? refresh,
}) async {
  final player = _FakeTrackSheetPlayer(
    tracks: const Tracks(
      subtitle: [SubtitleTrack(id: 's1', title: 'Local')],
    ),
    track: const TrackSelection(subtitle: SubtitleTrack.off),
  );
  final state = TrackControlsState(
    metadata: const MediaItem.jellyfin(id: '123', kind: MediaKind.episode, serverId: 'srv-1'),
    ratingKey: '123',
    serverId: 'srv-1',
    mediaSourceId: 'source-a',
    jellyfinClient: client,
    currentSubtitleControls: current,
    onRefreshSubtitleTracks: refresh,
  );
  await tester.pumpWidget(
    ChangeNotifierProvider<MultiServerProvider>.value(
      value: provider,
      child: InputModeTracker(
        child: MaterialApp(
          theme: ThemeData(extensions: const [testMonoTokens]),
          home: OverlaySheetHost(
            child: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () => OverlaySheetController.of(context).show<void>(
                    builder: (_) => TrackSheet(player: player, trackControlsState: state),
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.sendKeyEvent(LogicalKeyboardKey.tab);
  await tester.pumpAndSettle();
  await tester.sendKeyEvent(LogicalKeyboardKey.enter);
  await tester.pumpAndSettle();
  return state;
}

/// The selection tick on the row whose primary label is [label].
Finder _rowCheck(String label) => find.descendant(
  of: find.ancestor(of: find.text(label), matching: find.byType(ListTile)).first,
  matching: find.byIcon(Symbols.check_rounded),
);

Future<void> _pumpTrackSheet(
  WidgetTester tester, {
  required Player player,
  required TrackControlsState trackControlsState,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(extensions: const [testMonoTokens]),
      home: OverlaySheetHost(
        child: Scaffold(
          body: SizedBox(
            width: 700,
            height: 400,
            child: TrackSheet(player: player, trackControlsState: trackControlsState),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

class _FakeTrackSheetPlayer implements Player {
  _FakeTrackSheetPlayer({
    required Tracks tracks,
    required TrackSelection track,
    this.supportsSecondarySubtitles = false,
  }) : _state = PlayerState(tracks: tracks, track: track),
       _streams = PlayerStreams(
         playing: const Stream<bool>.empty(),
         completed: const Stream<bool>.empty(),
         buffering: const Stream<bool>.empty(),
         position: const Stream<Duration>.empty(),
         duration: const Stream<Duration>.empty(),
         seekable: const Stream<bool>.empty(),
         buffer: const Stream<Duration>.empty(),
         volume: const Stream<double>.empty(),
         rate: const Stream<double>.empty(),
         tracks: const Stream<Tracks>.empty(),
         track: const Stream<TrackSelection>.empty(),
         log: const Stream<PlayerLog>.empty(),
         error: const Stream<PlayerError>.empty(),
         audioDevice: const Stream<AudioDevice>.empty(),
         audioDevices: const Stream<List<AudioDevice>>.empty(),
         bufferRanges: const Stream<List<BufferRange>>.empty(),
         playbackRestart: const Stream<void>.empty(),
         backendSwitched: const Stream<void>.empty(),
       );

  final PlayerState _state;
  final PlayerStreams _streams;
  SubtitleTrack? lastSelectedSubtitle;

  @override
  final bool supportsSecondarySubtitles;

  @override
  PlayerState get state => _state;

  @override
  PlayerStreams get streams => _streams;

  @override
  Future<void> selectSubtitleTrack(SubtitleTrack track) async {
    lastSelectedSubtitle = track;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
