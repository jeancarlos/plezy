import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/database/app_database.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/utils/platform_detector.dart';
import 'package:plezy/widgets/overlay_sheet.dart';
import 'package:plezy/widgets/video_controls/models/track_controls_state.dart';
import 'package:plezy/widgets/video_controls/sheets/subtitle_search_sheet.dart';
import 'package:provider/provider.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/http_fixtures.dart';
import '../test_helpers/multi_server_fixtures.dart';
import '../test_helpers/theme.dart';

void main() {
  group('resolveSubtitleSearchLanguageCode', () {
    test('prefers saved language over system language', () {
      expect(resolveSubtitleSearchLanguageCode(savedLanguageCode: 'fr', systemLocale: const Locale('nl')), 'fr');
    });

    test('normalizes saved locale or three-letter language', () {
      expect(resolveSubtitleSearchLanguageCode(savedLanguageCode: 'pt_BR', systemLocale: const Locale('nl')), 'pt');
      expect(resolveSubtitleSearchLanguageCode(savedLanguageCode: 'eng', systemLocale: const Locale('nl')), 'en');
    });

    test('falls back to system language when saved language is invalid', () {
      expect(resolveSubtitleSearchLanguageCode(savedLanguageCode: 'zz', systemLocale: const Locale('nl')), 'nl');
    });

    test('falls back to English when saved and system languages are invalid', () {
      expect(resolveSubtitleSearchLanguageCode(savedLanguageCode: 'zz', systemLocale: const Locale('xx')), 'en');
    });
  });

  group('Jellyfin search', () {
    setUp(() => LocaleSettings.setLocaleSync(AppLocale.en));

    testWidgets('lateSearchDoesNotReplaceNewLanguage', (tester) async {
      final old = Completer<http.Response>();
      String? activeLanguage;
      await _pumpJellyfin(tester, (request) async {
        activeLanguage = request.url.queryParameters['language'];
        return activeLanguage == 'pt-PT' ? old.future : _results;
      });
      await tester.tap(find.text('Português (Brasil)').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Português (Portugal)'));
      await tester.pump();
      expect(activeLanguage, 'pt-PT');
      await tester.tap(find.text('Português (Portugal)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Português (Brasil)'));
      await tester.pumpAndSettle();
      old.complete(jsonResponse({'state': 'results', 'candidates': []}));
      await tester.pumpAndSettle();
      expect(activeLanguage, 'pt-BR');
      expect(find.textContaining('WEB-DL'), findsOneWidget);
      expect(find.textContaining('Provider'), findsOneWidget);
      expect(find.textContaining('SRT'), findsOneWidget);
      expect(find.text('96%'), findsOneWidget);
      expect(find.textContaining('Forced'), findsOneWidget);
      expect(find.textContaining('Hearing impaired'), findsOneWidget);
      expect(
        tester.getTopLeft(find.textContaining('WEB-DL')).dy,
        lessThan(tester.getTopLeft(find.textContaining('Lower')).dy),
      );
    });

    testWidgets('a slow search polls serially and allows another GET after a network error', (tester) async {
      final firstStatus = Completer<http.Response>();
      final paths = <String>[];
      await _pumpJellyfin(tester, (request) async {
        paths.add(request.url.path);
        if (paths.length == 1) return jsonResponse({'state': 'searching', 'operationId': 'op'}, status: 202);
        if (paths.length == 2) return firstStatus.future;
        return jsonResponse({'state': 'results', 'candidates': []});
      });
      expect(find.text(t.videoControls.subtitleSearching), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 6));
      expect(paths, ['/Bazarr/Search/1', '/Bazarr/Status/op']);
      firstStatus.complete(http.Response('', 502));
      await tester.pumpAndSettle();
      expect(find.text(t.videoControls.subtitleServiceError), findsOneWidget);
      await tester.tap(find.text(t.common.refresh));
      await tester.pumpAndSettle();
      expect(paths, ['/Bazarr/Search/1', '/Bazarr/Status/op', '/Bazarr/Status/op']);
      expect(find.text(t.videoControls.noSubtitlesFound), findsOneWidget);
    });

    testWidgets('changing the playback session closes the sheet and ignores pending status', (tester) async {
      final session = ValueNotifier(true);
      addTearDown(session.dispose);
      final pending = Completer<http.Response>();
      var applied = false;
      var polls = 0;
      await _pumpJellyfin(
        tester,
        (request) async {
          if (request.method == 'POST') return _pending;
          if (!request.url.path.endsWith('Status/operation')) return _results;
          polls++;
          return pending.future;
        },
        session: session,
        ready: (_, _, _, _) async {
          applied = true;
          return SubtitleDownloadApplyOutcome.applied;
        },
      );
      await tester.tap(find.textContaining('WEB-DL'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      session.value = false;
      pending.complete(jsonResponse({'state': 'ready', 'mediaSourceId': 'source-a', 'streamIndex': 7}));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 10));
      expect(find.byType(SubtitleSearchSheet), findsNothing);
      expect(applied, isFalse);
      expect(polls, 1);
    });

    testWidgets('a mismatched source never activates a track', (tester) async {
      var applied = false;
      await _pumpJellyfin(
        tester,
        (request) async {
          if (request.method == 'POST') return _pending;
          if (request.url.path.endsWith('Status/operation')) {
            return jsonResponse({'state': 'ready', 'mediaSourceId': 'other', 'streamIndex': 7});
          }
          return _results;
        },
        ready: (_, _, _, _) async {
          applied = true;
          return SubtitleDownloadApplyOutcome.applied;
        },
      );
      await tester.tap(find.textContaining('WEB-DL'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(applied, isFalse);
      expect(find.text(t.videoControls.subtitleDownloaded), findsNothing);
    });

    testWidgets('losing visibility with results open blocks the download', (tester) async {
      final methods = <String>[];
      final provider = await _pumpJellyfin(tester, (request) async {
        methods.add(request.method);
        return request.method == 'POST' ? http.Response('', 403) : _results;
      });
      provider.setVisibleServerIds({});
      await tester.tap(find.textContaining('WEB-DL'));
      await tester.pumpAndSettle();
      expect(methods, ['GET']);
      expect(find.byType(SubtitleSearchSheet), findsNothing);
    });

    testWidgets('going offline before a status check stops polling', (tester) async {
      final paths = <String>[];
      final provider = await _pumpJellyfin(tester, (request) async {
        paths.add(request.url.path);
        if (request.method == 'POST') return _pending;
        return request.url.path.contains('Status') ? http.Response('', 403) : _results;
      });
      await tester.tap(find.textContaining('WEB-DL'));
      await tester.pump();
      provider.serverManager.debugMarkAccessDeniedForTesting(ServerId('srv-1'));
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(paths, ['/Bazarr/Search/1', '/Bazarr/Download']);
      expect(find.byType(SubtitleSearchSheet), findsNothing);
    });

    testWidgets('a status reply after losing visibility cannot activate a track', (tester) async {
      final status = Completer<http.Response>();
      var applied = false;
      final provider = await _pumpJellyfin(
        tester,
        (request) async {
          if (request.method == 'POST') return _pending;
          return request.url.path.contains('Status') ? status.future : _results;
        },
        ready: (_, _, _, _) async {
          applied = true;
          return SubtitleDownloadApplyOutcome.applied;
        },
      );
      await tester.tap(find.textContaining('WEB-DL'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      provider.setVisibleServerIds({});
      status.complete(jsonResponse({'state': 'ready', 'mediaSourceId': 'source-a', 'streamIndex': 7}));
      await tester.pumpAndSettle();
      expect(applied, isFalse);
      expect(find.byType(SubtitleSearchSheet), findsNothing);
    });

    for (final close in ['header', 'barrier']) {
      testWidgets('ready during the $close close animation cannot activate a track', (tester) async {
        final status = Completer<http.Response>();
        var applied = false;
        await _pumpJellyfin(
          tester,
          (request) async {
            if (request.method == 'POST') return _pending;
            return request.url.path.contains('Status') ? status.future : _results;
          },
          ready: (_, _, _, _) async {
            applied = true;
            return SubtitleDownloadApplyOutcome.applied;
          },
        );
        await tester.tap(find.textContaining('WEB-DL'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        if (close == 'header') {
          await tester.tap(find.byTooltip(t.common.close));
        } else {
          await tester.tapAt(const Offset(8, 8));
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.byType(SubtitleSearchSheet), findsOneWidget);
        status.complete(jsonResponse({'state': 'ready', 'mediaSourceId': 'source-a', 'streamIndex': 7}));
        await tester.pumpAndSettle();
        expect(applied, isFalse);
        expect(find.byType(SubtitleSearchSheet), findsNothing);
      });
    }

    testWidgets('doubleSelectDownloadsOnce', (tester) async {
      var downloadCalls = 0;
      var statusCalls = 0;
      final applied = <Object>[];
      await _pumpJellyfin(
        tester,
        (request) async {
          if (request.method == 'POST') {
            downloadCalls++;
            return _pending;
          }
          if (request.url.path.endsWith('Status/operation')) {
            statusCalls++;
            return statusCalls == 1
                ? jsonResponse({'state': 'refreshing', 'operationId': 'operation'})
                : jsonResponse({'state': 'ready', 'mediaSourceId': 'source-a', 'streamIndex': 7});
          }
          return _results;
        },
        ready: (server, item, source, index) async {
          applied.addAll([server, item, source, index]);
          return SubtitleDownloadApplyOutcome.applied;
        },
      );
      await tester.tap(find.textContaining('WEB-DL'));
      await tester.tap(find.textContaining('WEB-DL'));
      await tester.pump();
      expect(downloadCalls, 1);
      expect(find.text(t.videoControls.subtitleDownloading), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(statusCalls, 1);
      expect(find.text(t.videoControls.subtitleRefreshing), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(applied, ['srv-1', '1', 'source-a', 7]);
      expect(downloadCalls, 1);
    });

    testWidgets('stops after a minute and refreshes only the existing operation', (tester) async {
      final requests = <String>[];
      await _pumpJellyfin(tester, (request) async {
        requests.add(request.url.path);
        if (request.method == 'POST') return _pending;
        if (request.url.path.endsWith('Status/operation')) {
          return jsonResponse({'state': 'pending', 'operationId': 'operation'});
        }
        return _results;
      });
      await tester.tap(find.textContaining('WEB-DL'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 60));
      await tester.pumpAndSettle();
      final count = requests.length;
      await tester.pump(const Duration(minutes: 1));
      expect(requests, hasLength(count));
      await tester.tap(find.text(t.common.refresh));
      await tester.pump();
      expect(requests, hasLength(count + 1));
      expect(requests.last, '/Bazarr/Status/operation');
      await tester.pump(const Duration(seconds: 10));
      expect(requests, hasLength(count + 1));
      expect(requests.where((path) => path.endsWith('Download')), hasLength(1));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('saved and ready without an apply callback keep manual selection', (tester) async {
      var refreshed = 0;
      for (final result in [
        {'state': 'saved', 'code': 'track_ambiguous'},
        {'state': 'ready', 'mediaSourceId': 'source-a', 'streamIndex': 3},
      ]) {
        await _pumpJellyfin(
          tester,
          (request) async {
            if (request.method == 'POST') return _pending;
            return request.url.path.endsWith('Status/operation') ? jsonResponse(result) : _results;
          },
          refresh: () async {
            refreshed++;
          },
        );
        await tester.tap(find.textContaining('WEB-DL'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();
        await tester.tap(find.text(t.videoControls.refreshSubtitleTracks));
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox());
      }
      expect(refreshed, 2);
    });

    testWidgets('lost POST acknowledgement is never retried', (tester) async {
      var posts = 0;
      await _pumpJellyfin(tester, (request) async {
        if (request.method != 'POST') return _results;
        posts++;
        return http.Response('', 502);
      });
      await tester.tap(find.textContaining('WEB-DL'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(minutes: 1));
      expect(find.text(t.videoControls.subtitleUnconfirmed), findsOneWidget);
      expect(find.textContaining('WEB-DL'), findsNothing);
      expect(posts, 1);
    });
  });

  group('sheet geometry', () {
    setUp(() {
      LocaleSettings.setLocaleSync(AppLocale.en);
      // The 720 assertion below is the desktop-window ceiling, so pin both
      // gates it reads rather than inheriting the host OS.
      PlatformDetector.debugSetIsDesktopOSOverride(true);
      TvDetectionService.debugSetAppleTVOverride(false);
    });

    tearDown(() {
      PlatformDetector.debugSetIsDesktopOSOverride(null);
      TvDetectionService.debugSetAppleTVOverride(null);
    });

    testWidgets('search body keeps a stable height so the focused field cannot slide', (tester) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await _pumpSearchSheet(tester);

      // No MultiServerProvider, so the search resolves to no client and the
      // results area is empty. A shrink-wrapping body would collapse here.
      final emptyHeight = _sheetHeight(tester);
      final fieldTop = tester.getTopLeft(find.byType(TextField)).dy;
      expect(emptyHeight, 720, reason: 'search surface fills the windowed height ceiling');

      // Switching to the language picker and filtering it down to a couple of
      // matches must not move the geometry either.
      await tester.tap(find.text('English'));
      await tester.pumpAndSettle();
      expect(_sheetHeight(tester), emptyHeight);

      await tester.enterText(find.byType(TextField), 'zulu');
      await tester.pumpAndSettle();
      expect(find.text('Zulu'), findsOneWidget);
      expect(_sheetHeight(tester), emptyHeight, reason: 'per-keystroke match count must not resize the sheet');
      expect(tester.getTopLeft(find.byType(TextField)).dy, fieldTop);
    });
  });

  group('search error contract', () {
    late AppDatabase database;

    setUp(() {
      LocaleSettings.setLocaleSync(AppLocale.en);
      database = AppDatabase.forTesting(NativeDatabase.memory());
      PlexApiCache.initialize(database);
    });

    tearDown(() => database.close());

    testWidgets('HTTP 500 from searchSubtitles shows the sheet error state, not "no subtitles found"', (tester) async {
      final client = testPlexClient(serverId: ServerId('server'), handler: (_) async => http.Response('{}', 500));
      final provider = testMultiServer(clients: [client]).provider;

      await _pumpSearchSheet(tester, multiServer: provider);

      // [PlexClient._wrapListApiCall] rethrows HTTP failures; the sheet's
      // catch must render its error text instead of an empty-result state,
      // and that text is the localized reason, never the raw exception.
      expect(find.text(t.errors.searchFailed(error: t.errors.reasonServerError)), findsOneWidget);
      expect(find.textContaining('HTTP 500'), findsNothing);
      expect(find.text(t.videoControls.noSubtitlesFound), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    testWidgets('a download that never appears says it may have failed, not that it downloaded', (tester) async {
      final client = testPlexClient(
        serverId: ServerId('server'),
        handler: (request) async => http.Response(
          request.method == 'GET'
              ? '{"MediaContainer":{"Stream":[{"id":1,"key":"/sub/1","title":"Film.2024.srt","displayTitle":"English"}]}}'
              : '{}',
          200,
          headers: {'content-type': 'application/json'},
        ),
      );
      final provider = testMultiServer(clients: [client]).provider;

      await _pumpSearchSheet(
        tester,
        multiServer: provider,
        onSubtitleDownloaded: ({required serverId, required ratingKey}) async => SubtitleDownloadApplyOutcome.timedOut,
      );
      await tester.tap(find.text('Film.2024.srt'));
      await tester.pumpAndSettle();

      expect(find.text(t.videoControls.subtitleDownloadTimedOut), findsOneWidget);
      expect(find.text(t.videoControls.subtitleDownloadedNotApplied), findsNothing);
    });
  });
}

/// Height of the sheet box the host lays out, i.e. what the user sees.
double _sheetHeight(WidgetTester tester) {
  return tester.getSize(find.descendant(of: find.byType(OverlaySheetHost), matching: find.byType(AnimatedSize))).height;
}

Future<void> _pumpSearchSheet(
  WidgetTester tester, {
  MultiServerProvider? multiServer,
  Future<SubtitleDownloadApplyOutcome> Function({required String serverId, required String ratingKey})?
  onSubtitleDownloaded,
}) async {
  final app = MaterialApp(
    theme: ThemeData(extensions: const [testMonoTokens]),
    home: OverlaySheetHost(
      child: Builder(
        builder: (context) => Scaffold(
          body: ElevatedButton(
            onPressed: () => OverlaySheetController.of(context).show<void>(
              builder: (_) =>
                  SubtitleSearchSheet(ratingKey: '1', serverId: 'server', onSubtitleDownloaded: onSubtitleDownloaded),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await tester.pumpWidget(
    multiServer == null ? app : ChangeNotifierProvider<MultiServerProvider>.value(value: multiServer, child: app),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
}

http.Response get _results => jsonResponse({
  'state': 'results',
  'candidates': [
    {'candidateId': 'b', 'language': 'pt-BR', 'release': 'Lower', 'score': 40},
    {
      'candidateId': 'a',
      'language': 'pt-BR',
      'release': 'WEB-DL',
      'provider': 'Provider',
      'format': 'srt',
      'score': 96,
      'forced': true,
      'hearingImpaired': true,
    },
  ],
});

http.Response get _pending => jsonResponse({'state': 'pending', 'operationId': 'operation'}, status: 202);

Future<MultiServerProvider> _pumpJellyfin(
  WidgetTester tester,
  Future<http.Response> Function(http.Request) handler, {
  JellyfinSubtitleReady? ready,
  ValueNotifier<bool>? session,
  Future<void> Function()? refresh,
}) async {
  final client = testJellyfinClient(handler: handler);
  final provider = testMultiServer(clients: [client]).provider;
  await tester.pumpWidget(
    ChangeNotifierProvider<MultiServerProvider>.value(
      value: provider,
      child: MaterialApp(
        theme: ThemeData(extensions: const [testMonoTokens]),
        home: Scaffold(
          body: OverlaySheetHost(
            child: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => OverlaySheetController.of(context).show<void>(
                  builder: (_) => SubtitleSearchSheet(
                    ratingKey: '1',
                    serverId: 'srv-1',
                    mediaSourceId: 'source-a',
                    jellyfinClient: client,
                    onJellyfinSubtitleReady: ready,
                    subtitleSession: session,
                    onRefreshSubtitleTracks: refresh,
                  ),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump();
  return provider;
}
