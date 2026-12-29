import 'dart:async';

import '../mpv/models.dart';
import '../mpv/player/player_native.dart';
import '../utils/app_logger.dart';
import 'jellyfin_client.dart';
import 'music/music_playback_service.dart';

/// Serializes the dedicated theme core across overlapping detail routes.
class DetailThemePlayback {
  /// A music session suppresses the detail theme only while actually
  /// playing; a paused or restored-but-not-yet-started track does not.
  static bool musicSuppressesTheme(MusicPlaybackService? music) =>
      music != null && music.isPlaying;

  static Future<void> _tail = Future.value();
  static DetailThemePlayback? _owner;
  static DetailThemePlayback? _pending;
  PlayerNative? _player;
  int _generation = 0;

  static Future<void> _enqueue(Future<void> Function() work) {
    final next = _tail.then((_) => work()).catchError((Object error, StackTrace stack) {
      appLogger.d('Detail theme playback failed', error: error, stackTrace: stack);
    });
    _tail = next;
    return next;
  }

  Future<void> start(JellyfinClient client, String itemId) async {
    final oldPending = _pending;
    if (oldPending != null && !identical(oldPending, this)) ++oldPending._generation;
    _pending = this;
    final generation = ++_generation;
    String? url;
    try {
      url = await client.fetchCasaThemeUrl(itemId);
    } catch (_) {
      if (identical(_pending, this) && generation == _generation) _pending = null;
      return;
    }
    if (url == null || generation != _generation) {
      if (identical(_pending, this) && generation == _generation) _pending = null;
      return;
    }
    await _enqueue(() async {
      if (generation != _generation) return;
      await _owner?._release();
      if (generation != _generation) return;
      if (identical(_pending, this)) _pending = null;
      _owner = this;
      final player = PlayerNative.theme();
      _player = player;
      try {
        await player.prepareTheme();
        await player.setVolume(55);
        if (generation != _generation) {
          await _release();
          return;
        }
        await player.open(Media(url!, headers: {'X-Emby-Token': client.connection.accessToken}));
        if (generation != _generation) await _release();
      } catch (_) {
        await _release();
        rethrow;
      }
    });
  }

  Future<void> stop() {
    ++_generation;
    if (identical(_pending, this)) _pending = null;
    return _enqueue(_release);
  }

  Future<void> _release() async {
    final player = _player;
    _player = null;
    if (identical(_owner, this)) _owner = null;
    if (player != null) await player.dispose();
  }

  static Future<void> stopCurrent() {
    final pending = _pending;
    final owner = _owner;
    if (pending != null) unawaited(pending.stop());
    return owner == null || identical(owner, pending) ? _enqueue(() async {}) : owner.stop();
  }
}
