import 'dart:async';
import '../../../media/ids.dart';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';

import '../../../focus/focusable_button.dart';
import '../../../focus/focusable_text_field.dart';
import '../../../focus/input_mode_tracker.dart';
import '../../../i18n/strings.g.dart';
import '../../../mixins/controller_disposer_mixin.dart';
import '../../../models/plex/plex_subtitle_search_result.dart';
import '../../../models/jellyfin/jellyfin_subtitle_operation.dart';
import '../../../providers/multi_server_provider.dart';
import '../../../services/jellyfin_client.dart';
import '../../../utils/media_server_http_client.dart';
import '../../../services/settings_service.dart';
import '../../../utils/error_message_utils.dart';
import '../../../utils/language_codes.dart';
import '../../../utils/provider_extensions.dart';
import '../../../utils/snackbar_helper.dart';
import '../../../widgets/app_icon.dart';
import '../../../widgets/focusable_list_tile.dart';
import '../../../widgets/overlay_sheet.dart';
import '../../../widgets/pill_input_decoration.dart';
import 'base_video_control_sheet.dart';
import '../../loading_indicator_box.dart';
import '../models/track_controls_state.dart';

@visibleForTesting
String resolveSubtitleSearchLanguageCode({String? savedLanguageCode, required Locale systemLocale}) {
  return LanguageCodes.getIso6391Code(savedLanguageCode ?? '') ??
      LanguageCodes.getIso6391Code(systemLocale.languageCode) ??
      'en';
}

const _portuguese = [
  (code: 'pt-BR', name: 'Português (Brasil)'),
  (code: 'pt-PT', name: 'Português (Portugal)'),
  (code: 'pt', name: 'Português'),
];

String _languageLabel(String code) =>
    _portuguese.where((entry) => entry.code == code).firstOrNull?.name ?? LanguageCodes.getDisplayName(code);

class SubtitleSearchSheet extends StatefulWidget {
  final String ratingKey;
  final String serverId;
  final String? mediaTitle;
  final String? mediaSourceId;
  final JellyfinClient? jellyfinClient;
  final ValueNotifier<bool>? subtitleSession;
  final JellyfinSubtitleReady? onJellyfinSubtitleReady;
  final Future<void> Function()? onRefreshSubtitleTracks;
  final Future<SubtitleDownloadApplyOutcome> Function({required String serverId, required String ratingKey})?
  onSubtitleDownloaded;

  const SubtitleSearchSheet({
    super.key,
    required this.ratingKey,
    required this.serverId,
    this.mediaTitle,
    this.mediaSourceId,
    this.jellyfinClient,
    this.subtitleSession,
    this.onJellyfinSubtitleReady,
    this.onRefreshSubtitleTracks,
    this.onSubtitleDownloaded,
  });

  @override
  State<SubtitleSearchSheet> createState() => _SubtitleSearchSheetState();
}

class _SubtitleSearchSheetState extends State<SubtitleSearchSheet> with ControllerDisposerMixin {
  String _languageCode = 'en';
  String _languageName = 'English';
  late final _titleController = createTextEditingController();
  final _languageFocusNode = FocusNode(debugLabel: 'SubtitleSearch_language');
  final _titleFocusNode = FocusNode(debugLabel: 'SubtitleSearch_title');
  final _firstResultFocusNode = FocusNode(debugLabel: 'SubtitleSearch_firstResult');
  Timer? _debounceTimer;

  List<PlexSubtitleSearchResult>? _results;
  bool _isSearching = false;
  String? _error;
  String? _downloadingKey;
  int _searchGeneration = 0;

  bool _showLanguagePicker = false;

  bool get _isJellyfin => widget.mediaSourceId != null;
  Listenable? _closeStarted;
  bool _leaving = false;
  AbortController? _abort;
  Timer? _poll;
  Timer? _deadline;
  String? _statusId;
  bool _download = false;
  JellyfinSubtitleOperation? _operation;
  List<JellyfinSubtitleCandidate> _candidates = const [];

  @override
  void initState() {
    super.initState();
    if (widget.subtitleSession?.value == false) {
      _sessionEnded();
      return;
    }
    widget.subtitleSession?.addListener(_sessionEnded);
    _initDefaultLanguage();
    WidgetsBinding.instance.addPostFrameCallback((_) => _search());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_isJellyfin) return;
    final closing = OverlaySheetController.of(context).closeStarted;
    if (identical(closing, _closeStarted)) return;
    _closeStarted?.removeListener(_leave);
    _closeStarted = closing..addListener(_leave);
  }

  void _initDefaultLanguage() {
    if (_isJellyfin) {
      final saved = SettingsService.instanceOrNull?.read(SettingsService.subtitleSearchLanguage);
      final tag = saved?.replaceAll('_', '-').toLowerCase();
      _languageCode =
          _portuguese.where((entry) => entry.code.toLowerCase() == tag).firstOrNull?.code ??
          LanguageCodes.getIso6391Code(saved ?? '') ??
          'pt-BR';
      _languageName = _languageLabel(_languageCode);
      return;
    }
    final code = resolveSubtitleSearchLanguageCode(
      savedLanguageCode: SettingsService.instanceOrNull?.read(SettingsService.subtitleSearchLanguage),
      systemLocale: WidgetsBinding.instance.platformDispatcher.locale,
    );
    final name = LanguageCodes.getLanguageName(code);
    if (name == null) return;
    _languageCode = code;
    _languageName = name;
  }

  @override
  void dispose() {
    _closeStarted?.removeListener(_leave);
    widget.subtitleSession?.removeListener(_sessionEnded);
    _cancelSearch();
    _debounceTimer?.cancel();
    _languageFocusNode.dispose();
    _titleFocusNode.dispose();
    _firstResultFocusNode.dispose();
    super.dispose();
  }

  void _cancelSearch() {
    ++_searchGeneration;
    _abort?.abort();
    _poll?.cancel();
    _deadline?.cancel();
  }

  void _leave() {
    _leaving = true;
    _cancelSearch();
  }

  void _sessionEnded() {
    _leave();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) OverlaySheetController.of(context).close();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _search() async {
    if (!mounted || widget.subtitleSession?.value == false) return;
    if (_isJellyfin) return _startJellyfin();
    final generation = ++_searchGeneration;
    setState(() {
      _isSearching = true;
      _error = null;
    });

    try {
      final client = context.tryGetPlexClientForServer(ServerId(widget.serverId));
      if (client == null) {
        if (!mounted || generation != _searchGeneration) return;
        setState(() => _isSearching = false);
        return;
      }
      final title = _titleController.text.trim();
      final language = _languageCode;
      final results = await client.searchSubtitles(
        widget.ratingKey,
        language: language,
        title: title.isEmpty ? null : title,
      );
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _results = results;
        _isSearching = false;
      });
    } catch (e) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _error = t.errors.searchFailed(error: localizedErrorReason(e));
        _isSearching = false;
      });
    }
  }

  bool _current(int generation) {
    if (!mounted || _leaving || generation != _searchGeneration || widget.subtitleSession?.value == false) {
      return false;
    }
    // Even the first GET must belong to the profile that opened the track menu.
    // A server can remain registered while hidden from the current profile.
    final provider = context.read<MultiServerProvider?>();
    final server = ServerId(widget.serverId);
    final client = widget.jellyfinClient;
    if (client == null ||
        client.isOfflineMode ||
        provider == null ||
        !provider.isServerOnline(server) ||
        !identical(client, provider.getClientForServer(server))) {
      _sessionEnded();
      return false;
    }
    return true;
  }

  Future<void> _startJellyfin({String? candidateId, String? resumeId}) async {
    if (!_current(_searchGeneration) || (_download && resumeId == null)) return;
    if (resumeId != null && _isSearching) return;
    final client = widget.jellyfinClient!;
    _cancelSearch();
    final generation = _searchGeneration;
    final abort = _abort = AbortController();
    setState(() {
      _error = null;
      _candidates = const [];
      _statusId = resumeId;
      if (resumeId == null) {
        _operation = null;
        _download = candidateId != null;
      }
      _isSearching = true;
    });

    if (resumeId != null) return _checkStatus(generation, resumeId, manual: true);
    final result = candidateId != null
        ? await client.downloadBazarrSubtitle(candidateId)
        : await client.searchBazarrSubtitles(widget.ratingKey, widget.mediaSourceId!, _languageCode, abort: abort);
    if (_current(generation)) _receive(generation, result);
  }

  Future<void> _checkStatus(int generation, String id, {bool manual = false}) async {
    if (!_current(generation)) return;
    final result = await widget.jellyfinClient!.getBazarrStatus(id, abort: _abort);
    if (_current(generation)) _receive(generation, result, manual: manual);
  }

  void _receive(int generation, JellyfinSubtitleOperation result, {bool manual = false}) {
    final id = result.operationId;
    if (id != null &&
        (_download
            ? result.state != JellyfinSubtitleState.searching
            : result.state == JellyfinSubtitleState.searching)) {
      setState(() {
        _operation = result;
        _statusId = id;
        _isSearching = !manual;
      });
      if (manual) return;
      // Schedule after each response, so a slow GET never overlaps the next one.
      if (_deadline?.isActive != true) {
        _deadline = Timer(const Duration(minutes: 1), () {
          if (!_current(generation)) return;
          _cancelSearch();
          setState(() => _isSearching = false);
        });
      }
      _poll = Timer(const Duration(seconds: 2), () => _checkStatus(generation, id));
      return;
    }
    _deadline?.cancel();
    final transient =
        result.state == JellyfinSubtitleState.failed &&
        const {'timeout', 'http_error', 'invalid_response'}.contains(result.code);
    setState(() {
      _isSearching = false;
      _operation = result;
      if (!transient) _statusId = null;
      switch (result.state) {
        case JellyfinSubtitleState.results when !_download:
          _candidates = result.candidates.toList()
            ..sort((a, b) {
              if (a.language != b.language) {
                if (a.language == _languageCode) return -1;
                if (b.language == _languageCode) return 1;
                return a.language.compareTo(b.language);
              }
              return (b.score ?? -1).compareTo(a.score ?? -1);
            });
        case JellyfinSubtitleState.ready when _download:
          if (result.mediaSourceId == widget.mediaSourceId) {
            _isSearching = true;
          } else {
            _error = t.videoControls.subtitleUnconfirmed;
          }
        case JellyfinSubtitleState.saved || JellyfinSubtitleState.unknown when _download:
          break;
        default:
          _error = _failureMessage(result.code);
      }
    });
    if (_isSearching) unawaited(_applyReady(generation, result));
  }

  Future<void> _applyReady(int generation, JellyfinSubtitleOperation result) async {
    SubtitleDownloadApplyOutcome? outcome;
    try {
      outcome = await widget.onJellyfinSubtitleReady?.call(
        widget.serverId,
        widget.ratingKey,
        result.mediaSourceId!,
        result.streamIndex!,
      );
    } catch (_) {
      outcome = SubtitleDownloadApplyOutcome.failed;
    }
    if (!mounted || !_current(generation)) return;
    if (outcome == SubtitleDownloadApplyOutcome.applied || outcome == SubtitleDownloadApplyOutcome.superseded) {
      if (outcome == SubtitleDownloadApplyOutcome.applied) {
        showSuccessSnackBar(context, t.videoControls.subtitleDownloaded);
      }
      OverlaySheetController.of(context).close();
      return;
    }
    setState(() => _isSearching = false);
  }

  Future<void> _refreshTracks() async {
    if (_isSearching || !_current(_searchGeneration)) return;
    final generation = _searchGeneration;
    setState(() => _isSearching = true);
    try {
      await widget.onRefreshSubtitleTracks?.call();
      if (mounted && _current(generation)) OverlaySheetController.of(context).pop();
    } catch (_) {
      if (_current(generation)) setState(() => _isSearching = false);
    }
  }

  String _failureMessage(String? code) {
    final labels = t.videoControls;
    return switch (code) {
      'route_missing' || 'unsupported' => labels.subtitleSearchUnavailable,
      'permission_denied' => labels.subtitlePermissionDenied,
      'session_required' => labels.subtitleSessionExpired,
      'candidate_expired' ||
      'candidate_not_found' ||
      'selection_invalidated' ||
      'operation_expired' ||
      'operation_not_found' ||
      'invalid_selection' => labels.subtitleExpired,
      'library_conflict' ||
      'library_unmapped' ||
      'instance_disabled' ||
      'source_ambiguous' ||
      'configuration_unavailable' ||
      'path_mismatch' ||
      'catalog_ambiguous' => labels.subtitleConflict,
      'catalog_not_found' || 'item_not_found' => labels.subtitleNoMatch,
      'subtitle_exists' || 'destination_unknown' => labels.subtitleExists,
      'provider_throttled' => labels.subtitleThrottled,
      'download_rejected' => labels.subtitleDownloadFailed,
      'download_in_progress' => labels.subtitleUnconfirmed,
      _ => labels.subtitleServiceError,
    };
  }

  void _onTitleChanged(String _) {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(milliseconds: 500), _search);
  }

  void _showLanguagePickerView() {
    setState(() => _showLanguagePicker = true);
    OverlaySheetController.of(context).refocus();
  }

  void _hideLanguagePickerView() {
    setState(() => _showLanguagePicker = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _languageFocusNode.requestFocus();
    });
  }

  void _focusFirstResult() {
    if ((_candidates.isNotEmpty || (_results?.isNotEmpty ?? false)) && !_isSearching && _error == null) {
      _firstResultFocusNode.requestFocus();
    }
  }

  Future<void> _submitSearchAndFocusFirstResult() async {
    _debounceTimer?.cancel();
    await _search();
    if (!mounted || !InputModeTracker.isKeyboardMode(context, listen: false)) return;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _focusFirstResult();
    });
  }

  void _onLanguageSelected(String code, String name) {
    _debounceTimer?.cancel();
    setState(() {
      _languageCode = code;
      _languageName = name;
      _showLanguagePicker = false;
    });
    final settings = SettingsService.instanceOrNull;
    if (settings != null) {
      unawaited(settings.write(SettingsService.subtitleSearchLanguage, code));
    }
    OverlaySheetController.of(context).refocus();
    _search();
  }

  Future<void> _downloadSubtitle(PlexSubtitleSearchResult result) async {
    if (_downloadingKey != null) return;
    setState(() => _downloadingKey = result.key);

    try {
      final client = context.tryGetPlexClientForServer(ServerId(widget.serverId));
      if (client == null) {
        if (!mounted) return;
        setState(() => _downloadingKey = null);
        return;
      }
      final success = await client.downloadSubtitle(
        widget.ratingKey,
        key: result.key,
        codec: result.codec ?? 'srt',
        language: result.languageCode ?? _languageCode,
        hearingImpaired: result.hearingImpaired,
        forced: result.forced,
        providerTitle: result.providerTitle ?? '',
      );

      if (!mounted) return;

      if (success) {
        final outcome =
            await widget.onSubtitleDownloaded?.call(serverId: widget.serverId, ratingKey: widget.ratingKey) ??
            SubtitleDownloadApplyOutcome.unavailable;
        if (!mounted) return;
        if (outcome == SubtitleDownloadApplyOutcome.applied) {
          showSuccessSnackBar(context, t.videoControls.subtitleDownloaded);
          OverlaySheetController.of(context).close();
        } else {
          showErrorSnackBar(
            context,
            outcome == SubtitleDownloadApplyOutcome.timedOut
                ? t.videoControls.subtitleDownloadTimedOut
                : t.videoControls.subtitleDownloadedNotApplied,
          );
          setState(() => _downloadingKey = null);
        }
      } else {
        showErrorSnackBar(context, t.videoControls.subtitleDownloadFailed);
        setState(() => _downloadingKey = null);
      }
    } catch (e) {
      if (!mounted) return;
      showErrorSnackBar(context, t.videoControls.subtitleDownloadFailed);
      setState(() => _downloadingKey = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_showLanguagePicker) {
      return _LanguagePickerView(
        currentCode: _languageCode,
        regionalPortuguese: _isJellyfin,
        onSelected: _onLanguageSelected,
        onBack: _hideLanguagePickerView,
      );
    }

    final fillColor = Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.08);
    final hasResults = (_candidates.isNotEmpty || (_results?.isNotEmpty ?? false)) && !_isSearching && _error == null;

    return BaseVideoControlSheet(
      title: t.videoControls.searchSubtitles,
      icon: Symbols.search_rounded,
      onBack: () {
        _leave();
        OverlaySheetController.of(context).pop();
      },
      // Deliberately fills the sheet's height cap instead of hugging content.
      // Overlay sheets are bottom-anchored, so a content-driven height would
      // move the search field on every state transition — spinner, results,
      // error, empty — while the user is still typing in it. A search surface
      // needs a stable frame; the results list normally fills it anyway.
      child: Column(
        children: [
          if (!_download)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  FocusableButton(
                    focusNode: _languageFocusNode,
                    onPressed: _showLanguagePickerView,
                    onNavigateRight: _isJellyfin ? null : _titleFocusNode.requestFocus,
                    onNavigateDown: hasResults ? _focusFirstResult : null,
                    autoScroll: false,
                    child: Material(
                      color: fillColor,
                      borderRadius: pillInputRadius,
                      child: InkWell(
                        borderRadius: pillInputRadius,
                        canRequestFocus: false,
                        onTap: _showLanguagePickerView,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          child: Row(
                            mainAxisSize: .min,
                            children: [
                              Text(_languageName),
                              const SizedBox(width: 2),
                              const AppIcon(Symbols.arrow_drop_down_rounded, size: 20),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (!_isJellyfin) const SizedBox(width: 8),
                  if (!_isJellyfin)
                    Expanded(
                      child: FocusableTextField(
                        controller: _titleController,
                        focusNode: _titleFocusNode,
                        tvTextInputPresentation: TvTextInputPresentation.flutterOverlay,
                        decoration: pillInputDecoration(
                          context,
                          hintText: widget.mediaTitle ?? t.metadataEdit.title,
                          prefixIcon: const AppIcon(Symbols.search_rounded, size: 20),
                        ),
                        onChanged: _onTitleChanged,
                        textInputAction: TextInputAction.search,
                        onSubmitted: (_) => unawaited(_submitSearchAndFocusFirstResult()),
                        onSelect: () => unawaited(_submitSearchAndFocusFirstResult()),
                        onNavigateLeft: _languageFocusNode.requestFocus,
                        onNavigateDown: hasResults ? _focusFirstResult : null,
                      ),
                    ),
                ],
              ),
            ),
          Expanded(child: _isJellyfin ? _buildJellyfinResults() : _buildResults()),
        ],
      ),
    );
  }

  Widget _buildJellyfinResults() {
    final labels = t.videoControls;
    final state = _operation?.state;
    if (_isSearching) {
      final message = !_download
          ? labels.subtitleSearching
          : state == null || state == JellyfinSubtitleState.pending
          ? labels.subtitleDownloading
          : labels.subtitleRefreshing;
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 12,
          children: [const CircularProgressIndicator(), Text(message)],
        ),
      );
    }
    final id = _statusId;
    if (id != null) {
      return _notice(_error ?? labels.subtitleStillPending, t.common.refresh, () => _startJellyfin(resumeId: id));
    }
    if (_error != null) return _notice(_error!);
    if (_download) {
      return _notice(
        state == JellyfinSubtitleState.unknown ? labels.subtitleUnconfirmed : labels.subtitleDownloadedNotApplied,
        widget.onRefreshSubtitleTracks == null ? labels.tracksButton : labels.refreshSubtitleTracks,
        _refreshTracks,
      );
    }
    if (_candidates.isEmpty) return _notice(labels.noSubtitlesFound);
    return ListView.builder(
      itemCount: _candidates.length,
      itemBuilder: (context, index) {
        final row = _candidates[index];
        final label = _languageLabel(row.language);
        final details = [
          row.release,
          row.provider,
          row.format?.toUpperCase(),
          if (row.hearingImpaired == true) labels.subtitleHearingImpaired,
        ].nonNulls.join(' · ');
        return FocusableListTile(
          focusNode: index == 0 ? _firstResultFocusNode : null,
          title: Text(row.forced == true ? labels.forcedTrack(label: label) : label),
          subtitle: details.isEmpty ? null : Text(details, maxLines: 2, overflow: TextOverflow.ellipsis),
          trailing: row.score == null ? null : Text('${row.score}%'),
          onTap: () => _startJellyfin(candidateId: row.candidateId),
        );
      },
    );
  }

  Widget _notice(String text, [String? action, VoidCallback? onPressed]) => Center(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 12,
        children: [
          Text(text, textAlign: TextAlign.center),
          if (action != null) FilledButton(autofocus: true, onPressed: onPressed, child: Text(action)),
        ],
      ),
    ),
  );

  Widget _buildResults() {
    if (_isSearching) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ),
      );
    }

    if (_results == null) {
      return const SizedBox.shrink();
    }

    if (_results!.isEmpty) {
      return Center(
        child: Text(
          t.videoControls.noSubtitlesFound,
          style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      );
    }

    return ListView.builder(
      itemCount: _results!.length,
      itemBuilder: (context, index) {
        final result = _results![index];
        final isDownloading = _downloadingKey == result.key;
        final colorScheme = Theme.of(context).colorScheme;

        Widget? trailing;
        if (isDownloading) {
          trailing = const LoadingIndicatorBox(size: 20);
        } else {
          final trailingChildren = <Widget>[];
          if (result.perfectMatch) {
            trailingChildren.add(const AppIcon(Symbols.star_rounded, fill: 1, color: Color(0xFFCC7B19), size: 16));
          }
          if (result.score != null) {
            trailingChildren.add(
              Text(
                result.score!.toInt().toString(),
                style: TextStyle(fontSize: 12, color: colorScheme.onSurfaceVariant),
              ),
            );
          }
          if (trailingChildren.isNotEmpty) {
            trailing = Row(mainAxisSize: .min, spacing: 4, children: trailingChildren);
          }
        }

        return FocusableListTile(
          focusNode: index == 0 ? _firstResultFocusNode : null,
          title: Text(result.title ?? result.displayTitle ?? t.common.unknown, maxLines: 1, overflow: .ellipsis),
          subtitle: Text(
            result.displayTitle ?? '',
            maxLines: 1,
            overflow: .ellipsis,
            style: TextStyle(color: colorScheme.onSurfaceVariant),
          ),
          trailing: trailing,
          onTap: isDownloading ? null : () => _downloadSubtitle(result),
        );
      },
    );
  }
}

class _LanguagePickerView extends StatefulWidget {
  final String currentCode;
  final bool regionalPortuguese;
  final void Function(String code, String name) onSelected;
  final VoidCallback onBack;

  const _LanguagePickerView({
    required this.regionalPortuguese,
    required this.currentCode,
    required this.onSelected,
    required this.onBack,
  });

  @override
  State<_LanguagePickerView> createState() => _LanguagePickerViewState();
}

class _LanguagePickerViewState extends State<_LanguagePickerView> with ControllerDisposerMixin {
  late final _filterController = createTextEditingController();
  final _filterFocusNode = FocusNode(debugLabel: 'SubtitleLanguage_filter');
  final _firstLanguageFocusNode = FocusNode(debugLabel: 'SubtitleLanguage_firstResult');
  late List<({String code, String name})> _allLanguages;
  List<({String code, String name})> _filteredLanguages = [];

  @override
  void initState() {
    super.initState();
    _allLanguages = LanguageCodes.getAllLanguages();
    if (widget.regionalPortuguese) {
      _allLanguages.removeWhere((entry) => entry.code == 'pt');
      _allLanguages.insertAll(0, _portuguese);
    }
    _filteredLanguages = _allLanguages;
  }

  @override
  void dispose() {
    _filterFocusNode.dispose();
    _firstLanguageFocusNode.dispose();
    super.dispose();
  }

  void _focusFirstLanguage() {
    if (_filteredLanguages.isNotEmpty) {
      _firstLanguageFocusNode.requestFocus();
    }
  }

  void _focusFirstLanguageAfterSubmit() {
    if (!InputModeTracker.isKeyboardMode(context)) return;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _focusFirstLanguage();
    });
  }

  void _onFilterChanged(String query) {
    final lower = query.toLowerCase();
    setState(() {
      if (lower.isEmpty) {
        _filteredLanguages = _allLanguages;
      } else {
        _filteredLanguages = _allLanguages.where((l) {
          return l.name.toLowerCase().contains(lower) || l.code.toLowerCase().contains(lower);
        }).toList();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return BaseVideoControlSheet(
      title: t.videoControls.language,
      icon: Symbols.language_rounded,
      onBack: widget.onBack,
      // Fills the height cap for the same reason as the search body: the filter
      // field is autofocused and refilters on every keystroke, so a
      // content-driven height would slide the field the user is typing in.
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: FocusableTextField(
              controller: _filterController,
              focusNode: _filterFocusNode,
              tvTextInputPresentation: TvTextInputPresentation.flutterOverlay,
              autofocus: true,
              decoration: pillInputDecoration(
                context,
                hintText: t.videoControls.searchLanguages,
                prefixIcon: const AppIcon(Symbols.search_rounded, size: 20),
              ),
              onChanged: _onFilterChanged,
              onSubmitted: (_) => _focusFirstLanguageAfterSubmit(),
              onSelect: _focusFirstLanguageAfterSubmit,
              onNavigateDown: _filteredLanguages.isNotEmpty ? _focusFirstLanguage : null,
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: _filteredLanguages.length,
              itemBuilder: (context, index) {
                final lang = _filteredLanguages[index];
                final isSelected = lang.code == widget.currentCode;
                return FocusableListTile(
                  focusNode: index == 0 ? _firstLanguageFocusNode : null,
                  title: Text(
                    lang.name,
                    style: TextStyle(color: isSelected ? Theme.of(context).colorScheme.primary : null),
                  ),
                  trailing: isSelected
                      ? AppIcon(Symbols.check_rounded, fill: 1, color: Theme.of(context).colorScheme.primary)
                      : null,
                  onTap: () => widget.onSelected(lang.code, lang.name),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
