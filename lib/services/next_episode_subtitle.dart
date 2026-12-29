import '../media/media_backend.dart';
import '../media/media_item.dart';
import '../media/media_item_types.dart';
import '../media/media_source_info.dart';
import '../models/jellyfin/jellyfin_subtitle_operation.dart';
import '../utils/language_codes.dart';
import 'file_info_parser.dart';
import 'jellyfin_client.dart';

typedef NextSubtitlePreference = ({String language, bool forced, bool hearingImpaired});

String? _language(String? value) {
  final code = value?.toLowerCase().trim().replaceAll('_', '-');
  if (code == null || code.isEmpty) return null;
  if (const ['pob', 'pb', 'ptb'].contains(code)) return 'pt-BR';
  final base = LanguageCodes.getIso6391Code(code);
  if (base == null) return null;
  final parts = code.split('-');
  if (parts.length == 1) return base;
  if (parts.length != 2 || !RegExp(r'^[a-z]{2}$').hasMatch(parts.last)) return null;
  return '$base-${parts.last.toUpperCase()}';
}

NextSubtitlePreference? subtitlePreferenceForNext(MediaSubtitleTrack track) {
  var language = _language(track.fileLanguageTag ?? track.languageCode ?? track.language);
  if (language == null) return null;
  final title = '${track.title ?? ''} ${track.displayTitle ?? ''}'.toLowerCase();
  if (language == 'pt') {
    if (RegExp(r'\b(brasil|brazil|brazilian|pt[-_ ]?br)\b').hasMatch(title)) language = 'pt-BR';
    if (RegExp(r'\b(portugal|pt[-_ ]?pt)\b').hasMatch(title)) language = 'pt-PT';
  }
  return (
    language: language,
    forced: track.forced,
    hearingImpaired: track.hearingImpaired || RegExp(r'\b(sdh|cc|hearing impaired)\b').hasMatch(title),
  );
}

/// Scoped to a player. Only the adjacent episode can be a download target.
/// The server owns the write, including when the response to POST is lost.
class NextEpisodeSubtitle {
  final _submitted = <(String, String, String, NextSubtitlePreference)>{};
  final _busy = <(String, String, String, NextSubtitlePreference)>{};

  Future<void> prepare({
    required JellyfinClient client,
    required MediaItem current,
    required MediaItem? next,
    required NextSubtitlePreference preference,
    required bool Function() stillCurrent,
    Duration pollInterval = const Duration(seconds: 2),
  }) async {
    if (next == null ||
        !current.isEpisode ||
        !next.isEpisode ||
        current.backend != MediaBackend.jellyfin ||
        next.backend != MediaBackend.jellyfin ||
        current.serverId != client.serverId ||
        next.serverId != client.serverId ||
        current.grandparentId == null ||
        current.grandparentId!.isEmpty ||
        next.grandparentId != current.grandparentId ||
        current.id == next.id ||
        next.id.isEmpty ||
        next.isWatched ||
        current.sharesFileWith(next) ||
        (current.libraryId != null && next.libraryId != null && current.libraryId != next.libraryId)) {
      return;
    }
    final key = (client.serverId, client.connection.userId, next.id, preference);
    bool active() => !client.isOfflineMode && !client.bazarrRouteMissing && stillCurrent();
    if (!active() || _submitted.contains(key) || !_busy.add(key)) return;

    Future<String?> missingSource() async {
      final detail = await client.fetchItem(next.id, forceRefresh: true);
      if (!active() ||
          detail == null ||
          detail.id != next.id ||
          !detail.isEpisode ||
          detail.isWatched ||
          detail.grandparentId != current.grandparentId ||
          current.sharesFileWith(detail)) {
        return null;
      }
      final raw = detail.raw;
      // Multiple cuts need a human choice. An absent stream list does not
      // establish that a subtitle is missing.
      if (raw case {
        'Id': final String id,
        'MediaSources': [{'Id': final String source, 'MediaStreams': final List streams}],
      } when id == next.id && source.isNotEmpty && streams.isNotEmpty) {
        const reader = JellyfinFileInfoStreamReader();
        for (final entry in streams) {
          if (entry is! Map<String, dynamic> || entry['Type'] is! String) return null;
          if (reader.typeOf(entry) != FileInfoStreamType.subtitle) continue;
          final found = subtitlePreferenceForNext(reader.toSubtitleTrack(entry, 0));
          if (found == preference) return null;
          // An unqualified Portuguese stream may already be the same file.
          if (found != null &&
              found.forced == preference.forced &&
              found.hearingImpaired == preference.hearingImpaired &&
              (found.language == preference.language.split('-').first ||
                  preference.language == found.language.split('-').first)) {
            return null;
          }
        }
        return source;
      }
      return null;
    }

    Future<JellyfinSubtitleOperation> settle(JellyfinSubtitleOperation op) async {
      // Provider searches can exceed a minute. Bound each phase to 90
      // sequential checks (three minutes at the normal interval).
      for (var i = 0; i < 90 && active() && op.operationId != null; i++) {
        await Future<void>.delayed(pollInterval);
        if (!active()) break;
        op = await client.getBazarrStatus(op.operationId!);
      }
      return op;
    }

    try {
      final source = await missingSource();
      if (source == null || !active()) return;
      final result = await settle(await client.searchBazarrSubtitles(next.id, source, preference.language));
      if (!active() || result.state != JellyfinSubtitleState.results) return;
      JellyfinSubtitleCandidate? best;
      for (final row in result.candidates) {
        if (_language(row.language) != preference.language ||
            (row.forced ?? false) != preference.forced ||
            (row.hearingImpaired ?? false) != preference.hearingImpaired) {
          continue;
        }
        if (best == null || (row.score ?? -1) > (best.score ?? -1)) best = row;
      }
      if (best == null || await missingSource() != source || !active()) return;
      _submitted.add(key);
      final saved = await settle(await client.downloadBazarrSubtitle(best.candidateId));
      if (active() && saved.state == JellyfinSubtitleState.ready && saved.mediaSourceId == source) {
        // Replace the primed, pre-download row before auto-advance.
        await client.fetchItem(next.id, forceRefresh: true);
      }
    } finally {
      _busy.remove(key);
    }
  }
}
