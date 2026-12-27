part of '../../jellyfin_client.dart';

enum _SubtitleRequest { search, download, status }

mixin _JellyfinSubtitleMethods on _JellyfinClientInternals {
  // A client belongs to one authenticated Jellyfin session. Never persist this
  // result or share it with the next login, even on the same server.
  bool _bazarrRouteMissing = false;
  bool get bazarrRouteMissing => _bazarrRouteMissing;

  Future<JellyfinSubtitleOperation> searchBazarrSubtitles(
    String itemId,
    String mediaSourceId,
    String language, {
    AbortController? abort,
  }) => _subtitleRequest(
    _SubtitleRequest.search,
    () => _http.get(
      '/Bazarr/Search/${_segment(itemId)}',
      queryParameters: {'mediaSourceId': mediaSourceId, 'language': language},
      allowEndpointFailover: false,
      followRedirects: false,
      abort: abort,
    ),
    abort: abort,
  );

  Future<JellyfinSubtitleOperation> downloadBazarrSubtitle(String candidateId) => _subtitleRequest(
    _SubtitleRequest.download,
    () => _http.post('/Bazarr/Download', body: {'candidateId': candidateId}, followRedirects: false),
  );

  Future<JellyfinSubtitleOperation> getBazarrStatus(String operationId, {AbortController? abort}) => _subtitleRequest(
    _SubtitleRequest.status,
    () => _http.get(
      '/Bazarr/Status/${_segment(operationId)}',
      allowEndpointFailover: false,
      followRedirects: false,
      abort: abort,
    ),
    operationId: operationId,
    abort: abort,
  );

  Future<JellyfinSubtitleOperation> _subtitleRequest(
    _SubtitleRequest request,
    Future<MediaServerResponse> Function() send, {
    String? operationId,
    AbortController? abort,
  }) async {
    if (dialect != MediaBrowserDialect.jellyfin || isOfflineMode) {
      return JellyfinSubtitleOperation.failed('unsupported');
    }
    if (_bazarrRouteMissing) return JellyfinSubtitleOperation.failed('route_missing');

    // A lost acknowledgement may mean the file is already being written.
    // No endpoint replay and no suggestion to submit that candidate again.
    JellyfinSubtitleOperation unconfirmed(String code) => request == _SubtitleRequest.download
        ? const JellyfinSubtitleOperation(state: JellyfinSubtitleState.unknown, code: 'download_unconfirmed')
        : JellyfinSubtitleOperation.failed(code);

    try {
      abort?.throwIfAborted();
      final response = await send();
      abort?.throwIfAborted();
      final status = response.statusCode;
      if (status >= 300 && status < 400) return unconfirmed('http_error');
      if (status >= 400) {
        if (status == 404 && _isMissingBazarrRoute(response)) {
          _bazarrRouteMissing = true;
          return JellyfinSubtitleOperation.failed('route_missing');
        }
        if (status == 401) return JellyfinSubtitleOperation.failed('session_required');
        if (status == 403) return JellyfinSubtitleOperation.failed('permission_denied');
        final code = JellyfinSubtitleOperation.readCode(response.data);
        // Only the plugin's documented rejection responses confirm failure.
        // A gateway can also send a JSON error after forwarding the POST.
        const serviceErrors = {
          'configuration_unavailable',
          'invalid_api_key',
          'bazarr_unavailable',
          'provider_throttled',
        };
        final rejected = switch (status) {
          400 || 404 || 409 || 410 => true,
          503 => serviceErrors.contains(code),
          _ => false,
        };
        if (rejected && code != null) return JellyfinSubtitleOperation.failed(code);
        return unconfirmed('http_error');
      }

      if (response.data case {'operationId': final id} when operationId != null && id != operationId) {
        return unconfirmed('invalid_response');
      }
      final result = JellyfinSubtitleOperation.fromJson(response.data);
      final valid = switch (request) {
        _SubtitleRequest.search =>
          (status == 200 && result.state == JellyfinSubtitleState.results) ||
              (status == 202 && result.state == JellyfinSubtitleState.searching),
        _SubtitleRequest.download => status == 202 && result.state == JellyfinSubtitleState.pending,
        _SubtitleRequest.status => status == 200,
      };
      return valid ? result : unconfirmed('invalid_response');
    } on FormatException {
      return unconfirmed('invalid_response');
    } on MediaServerHttpException catch (error) {
      return unconfirmed(switch (error.type) {
        MediaServerHttpErrorType.connectionTimeout || MediaServerHttpErrorType.receiveTimeout => 'timeout',
        MediaServerHttpErrorType.cancelled => 'cancelled',
        _ => 'http_error',
      });
    }
  }
}

// Jellyfin's unmatched route is empty, with its own timing header.
// An item lookup returns JSON. A proxy 404 alone is inconclusive.
bool _isMissingBazarrRoute(MediaServerResponse response) {
  if (response.data != null || response.effectiveUri != response.requestUri) return false;
  final headers = response.headers.map((key, value) => MapEntry(key.toLowerCase(), value));
  final milliseconds = double.tryParse(headers['x-response-time-ms'] ?? '');
  return milliseconds != null && milliseconds >= 0 && !headers.containsKey('content-type');
}
