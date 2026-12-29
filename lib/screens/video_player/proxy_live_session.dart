import 'dart:async';

import '../../media/live_tv_support.dart';
import '../../media/media_source_info.dart';
import '../../models/livetv_capture_buffer.dart';

const proxyFirstFrameTimeout = Duration(
  seconds: int.fromEnvironment('LIVE_TV_FIRST_FRAME_TIMEOUT_SECONDS', defaultValue: 8),
);

/// A direct live stream owns no Jellyfin tuner or timeline session.
class ProxyLiveSession implements LiveTvPlaybackSession {
  final Uri url;
  final Future<LiveTvPlaybackSession?> Function() _fallback;
  bool _fallbackAttempted = false;
  bool _discarded = false;

  ProxyLiveSession(this.url, this._fallback);

  @override
  LiveProgramInfo get program => LiveProgramInfo.none;
  @override
  LiveTvBackgroundPolicy get backgroundPolicy => LiveTvBackgroundPolicy.stopAndExit;
  @override
  CaptureBuffer? get captureBuffer => null;
  @override
  List<MediaSubtitleTrack> get subtitleTracks => const [];
  @override
  bool get canTimeShift => false;
  @override
  Future<String?> streamUrlAt({int? offsetSeconds, MediaSubtitleTrack? subtitleTrack}) async =>
      !_discarded && offsetSeconds == null && subtitleTrack == null ? url.toString() : null;
  @override
  Future<LiveTimelineUpdate?> reportTimeline({
    required String state,
    required int positionMs,
    required int durationMs,
  }) async {
    if (state == 'stopped') _discarded = true;
    return null;
  }

  @override
  Future<void> discard() async {
    _discarded = true;
  }

  @override
  Future<LiveTvPlaybackSession?> recover({required bool directStream, required bool directStreamAudio}) async {
    if (_discarded || _fallbackAttempted) return null;
    _fallbackAttempted = true;
    final result = await _fallback();
    if (_discarded) {
      await result?.discard();
      return null;
    }
    return result;
  }
}

/// Attempts the direct open once, then hands a failed open to Jellyfin once.
Future<({LiveTvPlaybackSession session, bool opened})> openProxyLiveWithFallback({
  required LiveTvPlaybackSession session,
  required bool Function() isCurrent,
  required Future<bool> Function(String url) open,
  void Function()? cancelOpen,
  Duration openTimeout = proxyFirstFrameTimeout,
}) async {
  final url = await session.streamUrlAt();
  if (url == null || !isCurrent()) return (session: session, opened: false);
  try {
    final opened = await open(url).timeout(
      openTimeout,
      onTimeout: () {
        if (isCurrent()) cancelOpen?.call();
        throw TimeoutException('Live proxy open timed out');
      },
    );
    if (opened || session is! ProxyLiveSession || !isCurrent()) return (session: session, opened: opened);
  } catch (_) {
    if (session is! ProxyLiveSession || !isCurrent()) rethrow;
  }
  final fallback = await session.recover(directStream: false, directStreamAudio: false);
  if (fallback == null) throw StateError('Live TV fallback unavailable');
  if (!isCurrent()) {
    await fallback.discard();
    return (session: session, opened: false);
  }
  try {
    final fallbackUrl = await fallback.streamUrlAt();
    if (fallbackUrl == null || !isCurrent()) {
      await fallback.discard();
      return (session: session, opened: false);
    }
    final opened = await open(fallbackUrl);
    if (!opened || !isCurrent()) {
      await fallback.discard();
      return (session: session, opened: false);
    }
    await session.discard();
    return (session: fallback, opened: true);
  } catch (_) {
    await fallback.discard();
    rethrow;
  }
}

bool selectProxyLiveExoPlayer({
  required bool preferred,
  required bool android,
  required bool live,
  required bool proxyAvailable,
}) => preferred || (android && live && proxyAvailable);

void armProxyFirstFrameDeadline({
  required Duration timeout,
  required bool Function() isCurrent,
  required void Function() recover,
}) {
  Timer(timeout, () {
    if (isCurrent()) recover();
  });
}
