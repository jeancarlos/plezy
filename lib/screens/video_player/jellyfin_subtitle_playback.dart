import 'dart:async';

import '../../media/media_backend.dart';
import '../../mpv/mpv.dart';
import '../../mpv/player/platform/player_android.dart';
import '../../mpv/player/player_native.dart';
import '../../services/jellyfin_client.dart';
import '../../services/playback_session.dart';
import '../../services/track_selection_service.dart';
import '../../services/playback_initialization_types.dart';
import '../../widgets/video_controls/models/track_controls_state.dart';
import 'playback_transition_gate.dart';

/// A direct-play audio switch can be local to the player. The stream id
/// negotiated at open may no longer describe the playing audio.
({int? sourceStreamId, AudioTrack track})? jellyfinSubtitleReloadAudio(PlaybackSession? session, PlayerState state) {
  if (session == null || session.refreshedSubtitles == null || session.isTranscoding) return null;
  final tracks = session.mediaInfo!.audioTracks;
  if (tracks.any((track) => track.isExternal)) return null;
  final playing = state.trackListSelection.audio ?? state.track.audio;
  if (playing == null || playing.id == 'auto' || playing.id == 'no') return null;
  final source = playingSourceAudioTrack(
    selectedMpvTrack: playing,
    mpvTracks: state.tracks.audio,
    sourceTracks: tracks,
  );
  return (sourceStreamId: source?.id, track: playing);
}

/// Captured alongside the controls. The committed session may change while a
/// request is pending, even if the same player and the same file are reused.
class JellyfinSubtitlePlayback {
  JellyfinSubtitlePlayback({
    required this.session,
    required this.player,
    required this.currentSession,
    required this.activeClient,
    required this.pageActive,
    required this.transitionGate,
    required this.onCatalogChanged,
    required this.onSelected,
  });

  final PlaybackSession session;
  final Player player;
  final PlaybackSession? Function() currentSession;
  final JellyfinClient? Function() activeClient;
  final bool Function() pageActive;
  final PlaybackTransitionGate transitionGate;
  final void Function(PlaybackSession) onCatalogChanged;
  final Future<void> Function(SubtitleTrack, {int? sourceStreamId}) onSelected;

  bool get _current {
    final client = session.reportingClient;
    final active = currentSession();
    return client is JellyfinClient &&
        client.backend == MediaBackend.jellyfin &&
        client.serverId == session.metadata.serverId &&
        client.connection.accessToken.isNotEmpty &&
        !client.isOfflineMode &&
        !player.disposed &&
        !session.isOffline &&
        !session.context.usesLocalMedia &&
        session.metadata.backend == MediaBackend.jellyfin &&
        session.mediaSourceId != null &&
        session.mediaSourceId == session.mediaInfo?.mediaSourceId &&
        identical(active?.context, session.context) &&
        active?.mediaSourceId == session.mediaSourceId &&
        identical(activeClient(), client);
  }

  // Leaving the sheet cancels work until the first native command. Once
  // ExoPlayer starts preparing, the playback session owns restoration.
  bool get _canStart => _current && pageActive();

  Future<void> refresh() async {
    await _refreshCatalog();
  }

  Future<ExternalSubtitleCatalog?> _refreshCatalog() async {
    if (!_canStart) return null;
    final client = session.reportingClient! as JellyfinClient;
    final active = currentSession()!;
    final catalog = await client.fetchExternalSubtitleCatalog(
      session.metadata.id,
      session.mediaSourceId!,
      previousIndexes: {
        for (final track in active.mediaInfo!.subtitleTracks)
          if (track.isExternalFile) track.id,
      },
    );
    if (!_canStart) return null;
    if (catalog == null) throw StateError('Subtitle catalog unavailable');
    onCatalogChanged(currentSession()!.withExternalSubtitles(catalog));
    return catalog;
  }

  Future<SubtitleDownloadApplyOutcome> ready(
    String serverId,
    String itemId,
    String mediaSourceId,
    int streamIndex,
  ) async {
    if (!_canStart ||
        session.metadata.serverId != serverId ||
        session.metadata.id != itemId ||
        session.mediaSourceId != mediaSourceId) {
      return SubtitleDownloadApplyOutcome.superseded;
    }
    try {
      final catalog = await _refreshCatalog();
      if (catalog == null || !_canStart) return SubtitleDownloadApplyOutcome.superseded;
      final active = currentSession()!;
      final sidecar = catalog.sidecars.where((row) => row.sourceStreamId == streamIndex).singleOrNull;
      final uri = sidecar?.track.uri;
      final selection = active.subtitleSelection;
      if (uri == null ||
          !active.mediaInfo!.subtitleTracks.any((row) => row.id == streamIndex && row.isExternalFile) ||
          (active.isTranscoding && !selection.isOff && selection.primarySidecar == null)) {
        return SubtitleDownloadApplyOutcome.unavailable;
      }
      final lease = transitionGate.tryAcquire(PlaybackTransition.switchingSource);
      if (lease == null) return SubtitleDownloadApplyOutcome.busy;
      bool owns() => _current && transitionGate.owns(lease);
      try {
        final engine = player;
        final audio = engine.state.trackListSelection.audio ?? engine.state.track.audio;
        final prior = engine.state.trackListSelection.subtitle;
        bool audioPreserved() => audio == null || engine.state.trackListSelection.audio == audio;
        SubtitleTrack? exact() => engine.state.tracks.subtitle
            .where((track) => track.isExternal && !track.isContainer && track.uri == uri)
            .singleOrNull;
        if (exact() == null) {
          if (engine.state.tracks.subtitle.any((row) => row.uri == uri)) {
            return SubtitleDownloadApplyOutcome.unavailable;
          }
          final track = sidecar!.track;
          if (engine is PlayerAndroid) {
            await engine.attachExternalSubtitle(track);
          } else if (engine is PlayerNative && !engine.audioOnly) {
            await engine.command(['sub-add', uri, 'select', track.title ?? 'External', track.language ?? 'und']);
          } else {
            return SubtitleDownloadApplyOutcome.unavailable;
          }
          if (!owns()) return SubtitleDownloadApplyOutcome.superseded;
          await _waitFor(engine.streams.tracks, () => !owns() || exact() != null);
          if (!owns()) return SubtitleDownloadApplyOutcome.superseded;
          // ExoPlayer re-prepares the same URI. Restore a dropped audio
          // override only if the identical track survived preparation.
          if (audio != null && !audioPreserved() && engine.state.tracks.audio.contains(audio)) {
            await engine.selectAudioTrack(audio);
            if (!owns()) return SubtitleDownloadApplyOutcome.superseded;
            await _waitFor(engine.streams.tracks, () => !owns() || audioPreserved());
            if (!owns()) return SubtitleDownloadApplyOutcome.superseded;
          }
        }
        Future<SubtitleDownloadApplyOutcome> restore() async {
          // Never treat a default chosen during preparation as the download.
          if (prior != null && engine.state.tracks.subtitle.contains(prior)) {
            await engine.selectSubtitleTrack(prior);
          } else if (prior == null || prior.id == SubtitleTrack.off.id) {
            await engine.selectSubtitleTrack(SubtitleTrack.off);
          }
          return owns() ? SubtitleDownloadApplyOutcome.unavailable : SubtitleDownloadApplyOutcome.superseded;
        }

        final native = exact();
        if (native == null || !audioPreserved()) return await restore();
        await engine.selectSubtitleTrack(native);
        if (!owns()) return SubtitleDownloadApplyOutcome.superseded;
        bool selected() =>
            audioPreserved() &&
            engine.state.trackListSelection.subtitle?.id == native.id &&
            engine.state.trackListSelection.subtitle?.uri == uri &&
            exact()?.id == native.id;
        await _waitFor(engine.streams.tracks, () => !owns() || selected());
        if (!owns()) return SubtitleDownloadApplyOutcome.superseded;
        if (!selected()) return await restore();
        await onSelected(native, sourceStreamId: streamIndex);
        if (!owns()) return SubtitleDownloadApplyOutcome.superseded;
        return selected() ? SubtitleDownloadApplyOutcome.applied : SubtitleDownloadApplyOutcome.unavailable;
      } finally {
        transitionGate.release(lease);
      }
    } catch (_) {
      // Native and transport exceptions can contain signed subtitle URIs.
      return _current ? SubtitleDownloadApplyOutcome.failed : SubtitleDownloadApplyOutcome.superseded;
    }
  }

  static Future<void> _waitFor<T>(Stream<T> events, bool Function() done) async {
    if (done()) return;
    final ready = Completer<void>();
    void finish() {
      if (!ready.isCompleted) ready.complete();
    }

    final subscription = events.listen((_) {
      if (done()) finish();
    }, onDone: finish);
    try {
      await ready.future.timeout(const Duration(seconds: 4), onTimeout: finish);
    } finally {
      await subscription.cancel();
    }
  }
}
