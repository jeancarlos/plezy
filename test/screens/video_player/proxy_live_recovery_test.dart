import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:fake_async/fake_async.dart';
import 'package:plezy/media/live_tv_support.dart';
import 'package:plezy/screens/video_player/proxy_live_session.dart';

void main() {
  test('direct session never opens a tuner and allows one fallback', () async {
    var fallbacks = 0;
    final session = ProxyLiveSession(Uri.parse('https://proxy.example/live.m3u8'), () async {
      fallbacks++;
      return null;
    });
    expect(await session.streamUrlAt(), 'https://proxy.example/live.m3u8');
    expect(await session.streamUrlAt(offsetSeconds: 1), isNull);
    expect(fallbacks, 0);
    await session.reportTimeline(state: 'playing', positionMs: 0, durationMs: 0);
    await session.recover(directStream: true, directStreamAudio: true);
    await session.recover(directStream: false, directStreamAudio: false);
    expect(fallbacks, 1);
    await session.discard();
    expect(session.backgroundPolicy, LiveTvBackgroundPolicy.stopAndExit);
  });
  test('stopping during recovery releases late session', () async {
    final gate = Completer<LiveTvPlaybackSession?>();
    final session = ProxyLiveSession(Uri.parse('https://proxy.example/live.m3u8'), () => gate.future);
    final future = session.recover(directStream: true, directStreamAudio: true);
    await session.reportTimeline(state: 'stopped', positionMs: 0, durationMs: 0);
    var discarded = false;
    final late = ProxyLiveSession(Uri.parse('https://proxy.example/other.m3u8'), () async {
      discarded = true;
      return null;
    });
    gate.complete(late);
    expect(await future, isNull);
    expect(await late.streamUrlAt(), isNull);
    expect(discarded, isFalse);
  });
  test('a failed direct open falls back once', () async {
    var attempts = 0;
    final replacement = ProxyLiveSession(Uri.parse('https://proxy.example/fallback.m3u8'), () async => null);
    final direct = ProxyLiveSession(Uri.parse('https://proxy.example/live.m3u8'), () async => replacement);
    final result = await openProxyLiveWithFallback(
      session: direct,
      isCurrent: () => true,
      open: (uri) async {
        attempts++;
        if (attempts == 1) throw StateError('open failed');
        return true;
      },
    );
    expect(result.session, same(replacement));
    expect(result.opened, isTrue);
    expect(attempts, 2);
  });
  test('a stuck direct open falls back without waiting for it', () async {
    final stuck = Completer<bool>();
    final replacement = ProxyLiveSession(Uri.parse('https://proxy.example/fallback.m3u8'), () async => null);
    final direct = ProxyLiveSession(Uri.parse('https://proxy.example/live.m3u8'), () async => replacement);
    var calls = 0;
    final result = await openProxyLiveWithFallback(
      session: direct,
      isCurrent: () => true,
      openTimeout: const Duration(milliseconds: 10),
      open: (_) => ++calls == 1 ? stuck.future : Future.value(true),
    );
    expect(result.session, same(replacement));
    expect(calls, 2);
    stuck.complete(true);
  });
  test('a timed out open cannot later replace the fallback', () async {
    final options = Completer<void>();
    var generation = 0;
    var active = '';
    final replacement = ProxyLiveSession(Uri.parse('https://proxy.example/fallback.m3u8'), () async => null);
    final direct = ProxyLiveSession(Uri.parse('https://proxy.example/live.m3u8'), () async => replacement);
    final result = await openProxyLiveWithFallback(
      session: direct,
      isCurrent: () => true,
      openTimeout: const Duration(milliseconds: 10),
      cancelOpen: () => generation++,
      open: (url) async {
        final mine = ++generation;
        if (url.contains('live.m3u8')) await options.future;
        if (mine != generation) return false;
        active = url;
        return true;
      },
    );
    expect(result.opened, isTrue);
    options.complete();
    await Future<void>.delayed(Duration.zero);
    expect(active, 'https://proxy.example/fallback.m3u8');
  });
  test('ExoPlayer override applies only to resolved Android live proxy', () {
    expect(selectProxyLiveExoPlayer(preferred: false, android: true, live: true, proxyAvailable: true), isTrue);
    expect(selectProxyLiveExoPlayer(preferred: false, android: true, live: false, proxyAvailable: true), isFalse);
    expect(selectProxyLiveExoPlayer(preferred: false, android: false, live: true, proxyAvailable: true), isFalse);
    expect(selectProxyLiveExoPlayer(preferred: false, android: true, live: true, proxyAvailable: false), isFalse);
    expect(selectProxyLiveExoPlayer(preferred: true, android: true, live: false, proxyAvailable: false), isTrue);
  });
  test('first frame deadline recovers only while the open is current', () {
    fakeAsync((clock) {
      var current = true;
      var recovered = 0;
      armProxyFirstFrameDeadline(
        timeout: const Duration(seconds: 8),
        isCurrent: () => current,
        recover: () => recovered++,
      );
      clock.elapse(const Duration(seconds: 7));
      expect(recovered, 0);
      clock.elapse(const Duration(seconds: 1));
      expect(recovered, 1);
      armProxyFirstFrameDeadline(
        timeout: const Duration(seconds: 8),
        isCurrent: () => current,
        recover: () => recovered++,
      );
      current = false;
      clock.elapse(const Duration(seconds: 8));
      expect(recovered, 1);
    });
  });
}
