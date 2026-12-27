enum JellyfinSubtitleState { searching, results, pending, refreshing, ready, saved, failed, unknown }

/// Display fields only. The server retains the provider-specific download data.
class JellyfinSubtitleCandidate {
  const JellyfinSubtitleCandidate({
    required this.candidateId,
    required this.language,
    this.release,
    this.provider,
    this.score,
    this.format,
    this.forced,
    this.hearingImpaired,
  });

  final String candidateId;
  final String language;
  final String? release;
  final String? provider;
  final int? score;
  final String? format;
  final bool? forced;
  final bool? hearingImpaired;

  factory JellyfinSubtitleCandidate.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) throw const FormatException('Invalid subtitle candidate');
    return JellyfinSubtitleCandidate(
      candidateId: _requiredString(value['candidateId']),
      language: _requiredString(value['language']),
      release: _optional<String>(value['release']),
      provider: _optional<String>(value['provider']),
      score: _optional<int>(value['score']),
      format: _optional<String>(value['format']),
      forced: _optional<bool>(value['forced']),
      hearingImpaired: _optional<bool>(value['hearingImpaired']),
    );
  }
}

class JellyfinSubtitleOperation {
  const JellyfinSubtitleOperation({
    required this.state,
    this.code,
    this.operationId,
    this.candidates = const [],
    this.mediaSourceId,
    this.streamIndex,
  });

  final JellyfinSubtitleState state;
  final String? code;
  final String? operationId;
  final List<JellyfinSubtitleCandidate> candidates;
  final String? mediaSourceId;
  final int? streamIndex;

  factory JellyfinSubtitleOperation.failed(String code) =>
      JellyfinSubtitleOperation(state: JellyfinSubtitleState.failed, code: code);

  static final _codePattern = RegExp(r'^[a-z][a-z0-9_]{0,63}$');

  /// Both HTTP errors and terminal operation states may contain a stable code.
  static String? readCode(Object? value) {
    if (value case {'code': final String code} when _codePattern.hasMatch(code)) return code;
    return null;
  }

  factory JellyfinSubtitleOperation.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) throw const FormatException('Invalid subtitle operation');
    final state = JellyfinSubtitleState.values.asNameMap()[value['state']];
    if (state == null) throw const FormatException('Unknown subtitle state');
    switch (state) {
      case JellyfinSubtitleState.searching:
      case JellyfinSubtitleState.pending:
      case JellyfinSubtitleState.refreshing:
        return JellyfinSubtitleOperation(state: state, operationId: _requiredString(value['operationId']));
      case JellyfinSubtitleState.results:
        final rows = value['candidates'];
        if (rows is! List) throw const FormatException('Missing subtitle candidates');
        return JellyfinSubtitleOperation(
          state: state,
          candidates: List.unmodifiable(rows.map(JellyfinSubtitleCandidate.fromJson)),
        );
      case JellyfinSubtitleState.ready:
        final index = value['streamIndex'];
        if (index is! int || index < 0) throw const FormatException('Invalid subtitle stream index');
        return JellyfinSubtitleOperation(
          state: state,
          mediaSourceId: _requiredString(value['mediaSourceId']),
          streamIndex: index,
        );
      case JellyfinSubtitleState.saved:
      case JellyfinSubtitleState.unknown:
      case JellyfinSubtitleState.failed:
        return JellyfinSubtitleOperation(state: state, code: readCode(value));
    }
  }
}

String _requiredString(Object? value) {
  if (value is String && value.trim().isNotEmpty) return value;
  throw const FormatException('Missing subtitle field');
}

T? _optional<T>(Object? value) => value is T ? value : null;
