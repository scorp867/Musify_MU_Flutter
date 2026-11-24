import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../../domain/exceptions/betamax_error_code.dart';
import '../../domain/exceptions/betamax_exception.dart';
import '../../domain/models/betamax_config.dart';
import 'json_parsing_utils.dart';
import 'spotify_json_manifest.dart';

/// Asynchronous cancellation token for in-flight manifest requests.
final class ManifestRequestCancelToken {
  bool _isCancelled = false;
  final Completer<void> _cancelledCompleter = Completer<void>();

  bool get isCancelled => _isCancelled;
  Future<void> get onCancel => _cancelledCompleter.future;

  void cancel() {
    if (_isCancelled) {
      return;
    }
    _isCancelled = true;
    _cancelledCompleter.complete();
  }
}

/// Callback providing current Spotify OAuth bearer token & optional client token.
typedef BetamaxAuthHeaderProvider = Future<BetamaxAuthCredentials> Function();

/// Immutable auth credentials attached to Betamax spclient requests.
final class BetamaxAuthCredentials {
  const BetamaxAuthCredentials({
    required this.accessToken,
    this.clientToken,
  });

  final String accessToken;
  final String? clientToken;
}

/// HTTP manifest client mirroring `p199p.fs81` + `p199p.k4g` + `p199p.t5f0`.
final class SpotifyManifestClient {
  SpotifyManifestClient({
    required http.Client httpClient,
    required BetamaxAuthHeaderProvider authHeaderProvider,
    BetamaxConfig config = const BetamaxConfig(),
    String Function()? requestIdGenerator,
  }) : _httpClient = httpClient,
       _authHeaderProvider = authHeaderProvider,
       _config = config,
       _requestIdGenerator = requestIdGenerator ?? _defaultRequestIdGenerator;

  final http.Client _httpClient;
  final BetamaxAuthHeaderProvider _authHeaderProvider;
  final BetamaxConfig _config;
  final String Function() _requestIdGenerator;

  /// Exact `p199p.t5f0.f226024a` reason-string to [BetamaxErrorCode] map.
  static const Map<String, BetamaxErrorCode> reasonToErrorCode =
      <String, BetamaxErrorCode>{
        'CATALOGUE_RESTRICTED': BetamaxErrorCode.errorCatalogueRestricted,
        'COUNTRY_RESTRICTED': BetamaxErrorCode.errorCountryRestricted,
        'geoLocation': BetamaxErrorCode.errorGeorestricted,
        'GEO_RESTRICTED': BetamaxErrorCode.errorGeorestricted,
        'MANIFEST_DELETED': BetamaxErrorCode.errorManifestDeleted,
        'UNAVAILABLE': BetamaxErrorCode.errorUnavailable,
        'UNSUPPORTED_CLIENT_VERSION':
            BetamaxErrorCode.errorUnsupportedClientVersion,
        'UNSUPPORTED_PLATFORM_VERSION':
            BetamaxErrorCode.errorUnsupportedPlatformVersion,
      };

  static String _defaultRequestIdGenerator() =>
      const Uuid().v4().replaceAll('-', '');

  /// Fetches and parses a [SpotifyJsonManifest] for [sourceId] (raw ID or `spotify-video://...`).
  Future<SpotifyJsonManifest> fetchManifest(
    String sourceId, {
    Duration? timeout,
    ManifestRequestCancelToken? cancelToken,
  }) async {
    if (cancelToken != null && cancelToken.isCancelled) {
      throw const ManifestLoadException(
        errorCode: BetamaxErrorCode.errorPlaybackKilled,
        message: 'Manifest request was cancelled before dispatch',
      );
    }

    final uri = _config.buildManifestUri(sourceId, type: 'json');
    final credentials = await _authHeaderProvider();

    if (cancelToken != null && cancelToken.isCancelled) {
      throw const ManifestLoadException(
        errorCode: BetamaxErrorCode.errorPlaybackKilled,
        message: 'Manifest request was cancelled before HTTP dispatch',
      );
    }

    final requestId = _requestIdGenerator().replaceAll('-', '');
    final clientToken = credentials.clientToken;
    final headers = <String, String>{
      'Authorization': 'Bearer ${credentials.accessToken}',
      'Accept': 'application/json;charset=UTF-8',
      'X-rid': requestId,
      if (clientToken != null && clientToken.isNotEmpty)
        'client-token': clientToken,
    };

    final effectiveTimeout =
        timeout ?? Duration(milliseconds: _config.manifestRequestTimeoutMs);

    final http.Response response;
    try {
      final requestFuture = _httpClient
          .get(uri, headers: headers)
          .timeout(effectiveTimeout);

      if (cancelToken != null) {
        response = await Future.any<http.Response>(<Future<http.Response>>[
          requestFuture,
          cancelToken.onCancel.then<http.Response>(
            (_) => throw const ManifestLoadException(
              errorCode: BetamaxErrorCode.errorPlaybackKilled,
              message: 'Manifest request was cancelled while in flight',
            ),
          ),
        ]);
      } else {
        response = await requestFuture;
      }
    } on ManifestLoadException {
      rethrow;
    } on TimeoutException catch (error) {
      throw ManifestLoadException(
        errorCode: BetamaxErrorCode.errorNetworkConnectionTimeout,
        message: 'Manifest request timed out after ${effectiveTimeout.inMilliseconds}ms',
        cause: error,
      );
    } on SocketException catch (error) {
      throw ManifestLoadException(
        errorCode: BetamaxErrorCode.errorNetworkConnectionFailed,
        message: 'Manifest network connection failed: ${error.message}',
        cause: error,
      );
    } on http.ClientException catch (error) {
      throw ManifestLoadException(
        errorCode: BetamaxErrorCode.errorNetworkConnectionFailed,
        message: 'Manifest HTTP client failure: ${error.message}',
        cause: error,
      );
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw mapHttpFailure(
        statusCode: response.statusCode,
        responseBody: response.body,
      );
    }

    try {
      final decoded = jsonDecode(response.body);
      final map = JsonParsingUtils.requireMap(decoded, 'SpotifyJsonManifest');
      return SpotifyJsonManifest.fromJson(map);
    } on FormatException catch (error) {
      throw ManifestLoadException(
        errorCode: BetamaxErrorCode.errorUnavailable,
        message: 'Failed to parse SpotifyJsonManifest: ${error.message}',
        cause: error,
        httpStatusCode: response.statusCode,
      );
    }
  }

  /// Maps an HTTP error status & optional JSON error body to [ManifestLoadException]
  /// matching Spotify's `t5f0` table and HTTP status semantics.
  static ManifestLoadException mapHttpFailure({
    required int statusCode,
    required String responseBody,
  }) {
    final extractedReason = _extractReason(responseBody);
    final mappedByReason = extractedReason == null
        ? null
        : reasonToErrorCode[extractedReason];

    final BetamaxErrorCode errorCode;
    if (mappedByReason != null) {
      errorCode = mappedByReason;
    } else if (statusCode == 408 || statusCode == 504) {
      errorCode = BetamaxErrorCode.errorNetworkConnectionTimeout;
    } else if (statusCode == 410) {
      errorCode = BetamaxErrorCode.errorGone;
    } else if (statusCode == 451) {
      errorCode = BetamaxErrorCode.errorGeorestricted;
    } else if (statusCode == 403 || statusCode == 404) {
      errorCode = BetamaxErrorCode.errorUnavailable;
    } else if (statusCode >= 500) {
      errorCode = BetamaxErrorCode.errorUnavailable;
    } else {
      errorCode = BetamaxErrorCode.errorUnknown;
    }

    return ManifestLoadException(
      errorCode: errorCode,
      message:
          'Manifest HTTP $statusCode${extractedReason == null ? '' : ' ($extractedReason)'}',
      httpStatusCode: statusCode,
      reasonCode: extractedReason,
    );
  }

  static String? _extractReason(String responseBody) {
    final trimmed = responseBody.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<Object?, Object?>) {
        return null;
      }
      final directReason = decoded['reason'];
      if (directReason is String && directReason.isNotEmpty) {
        return directReason;
      }
      final errorObj = decoded['error'];
      if (errorObj is Map<Object?, Object?>) {
        final nestedReason = errorObj['reason'];
        if (nestedReason is String && nestedReason.isNotEmpty) {
          return nestedReason;
        }
        final nestedCode = errorObj['code'];
        if (nestedCode is String && nestedCode.isNotEmpty) {
          return nestedCode;
        }
      }
      final message = decoded['message'];
      if (message is String && reasonToErrorCode.containsKey(message)) {
        return message;
      }
      return null;
    } on FormatException {
      return null;
    }
  }
}
