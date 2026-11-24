import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;
import 'dart:io';

import 'package:equatable/equatable.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_store.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_totp.dart';

/// Exhaustive outcome of refreshing a Spotify WebPlayer access token from a
/// raw `sp_dc` cookie without mutating active [SpotifyTokenStore] state.
@immutable
sealed class TokenRefreshOutcome extends Equatable {
  const TokenRefreshOutcome();

  @override
  List<Object?> get props => const <Object?>[];
}

/// Token refresh succeeded with a verified, non-anonymous access token.
@immutable
final class TokenRefreshSuccess extends TokenRefreshOutcome {
  final String accessToken;
  final int accessTokenExpiryMs;
  final String normalizedSpDc;
  final String? clientId;

  const TokenRefreshSuccess({
    required this.accessToken,
    required this.accessTokenExpiryMs,
    required this.normalizedSpDc,
    this.clientId,
  });

  @override
  List<Object?> get props => <Object?>[
        accessToken,
        accessTokenExpiryMs,
        normalizedSpDc,
        clientId,
      ];
}

/// Credentials are permanently invalid (HTTP 401/403 after TOTP cipher retry,
/// anonymous token returned, or structurally invalid `sp_dc`).
///
/// Mirrors Spotify Android `k18` permanent Login5 failure (`C2544zq.java:43-46`):
/// callers MUST prune this account from encrypted multi-account storage.
@immutable
final class TokenRefreshPermanentFailure extends TokenRefreshOutcome {
  final String reason;
  final int? statusCode;

  const TokenRefreshPermanentFailure({
    required this.reason,
    this.statusCode,
  });

  @override
  List<Object?> get props => <Object?>[reason, statusCode];
}

/// Transient network, timeout, offline, or server failure (HTTP 5xx/429,
/// socket error, timeout, or non-JSON gateway error).
///
/// Callers MUST NOT delete the stored account on transient failure.
@immutable
final class TokenRefreshTransientFailure extends TokenRefreshOutcome {
  final String reason;
  final int? statusCode;

  const TokenRefreshTransientFailure({
    required this.reason,
    this.statusCode,
  });

  @override
  List<Object?> get props => <Object?>[reason, statusCode];
}

/// Optional interface allowing test doubles implementing [SpotifyTokenRefresher]
/// to customize [refreshForSpDc] without breaking legacy fakes.
abstract interface class SpDcTokenRefresher {
  Future<TokenRefreshOutcome> refreshForSpDc(String rawSpDc);
}

/// Refreshes the Spotify Web Player access token using the `sp_dc` cookie + TOTP.
///
/// Flow:
/// 1. Fetch Spotify's server time to avoid clock skew.
/// 2. Generate TOTP codes (local + server time).
/// 3. Call `GET /api/token` with `Cookie: sp_dc=<raw>` + TOTP params.
/// 4. If 400/401/403 or anonymous -> cipher may be rotated -> refresh cipher -> retry once.
/// 5. Return exhaustive [TokenRefreshOutcome] (pure via `refreshForSpDc`) or
///    persist into active [SpotifyTokenStore] via [refresh].
class SpotifyTokenRefresher {
  final SpotifyTokenStore _tokenStore;
  final SpotifyTotp _totp;
  final bool _isConcreteRefresher = true;

  static const _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/146.0.0.0 Safari/537.36';
  static const int _defaultLifetimeMs = 3600000;

  SpotifyTokenRefresher({
    required SpotifyTokenStore tokenStore,
    SpotifyTotp? totp,
  })  : _tokenStore = tokenStore,
        _totp = switch (totp) {
          final providedTotp? => providedTotp,
          null => SpotifyTotp(),
        };

  /// Attempts to refresh the active session's access token from [_tokenStore]
  /// and persists the refreshed credentials on success.
  ///
  /// Returns the new access token on success, or `null` on failure.
  Future<String?> refresh() async {
    final storedSpDc = await _tokenStore.getSpDc();
    if (storedSpDc == null || storedSpDc.trim().isEmpty) {
      dev.log('TokenRefresh: No sp_dc cookie stored', name: 'Auth');
      return null;
    }

    final rawSpDc = SpotifyTokenStore.normalizeSpDcValue(storedSpDc);
    if (rawSpDc.length < 14) {
      final previewLen = storedSpDc.length < 20 ? storedSpDc.length : 20;
      final preview = storedSpDc.substring(0, previewLen);
      dev.log(
        'TokenRefresh: Invalid sp_dc format: $preview...',
        name: 'Auth',
      );
      return null;
    }

    // If legacy storage still held the `sp_dc=` prefix, rewrite the normalized
    // raw value cleanly so native C++ and Dart share a single unprefixed SSOT.
    if (storedSpDc != rawSpDc) {
      await _tokenStore.saveSpDc(rawSpDc);
    }

    final outcome = await _refreshForSpDcInternal(rawSpDc);
    return switch (outcome) {
      TokenRefreshSuccess(
        :final accessToken,
        :final accessTokenExpiryMs,
        :final clientId,
      ) =>
        () async {
          if (clientId case final validClientId?
              when validClientId.trim().isNotEmpty) {
            await _tokenStore.saveActiveClientId(validClientId.trim());
          }
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          final lifetimeMs = accessTokenExpiryMs > nowMs
              ? accessTokenExpiryMs - nowMs
              : _defaultLifetimeMs;
          await _tokenStore.saveAccessToken(
            accessToken,
            lifetimeMs: lifetimeMs,
          );
          dev.log(
            'TokenRefresh: Token saved, expires in ${lifetimeMs ~/ 60000} min',
            name: 'Auth',
          );
          return accessToken;
        }(),
      TokenRefreshPermanentFailure(:final reason, :final statusCode) => () async {
          dev.log(
            'TokenRefresh: Permanent auth failure (status=$statusCode): $reason',
            name: 'Auth',
          );
          return null;
        }(),
      TokenRefreshTransientFailure(:final reason, :final statusCode) => () async {
          dev.log(
            'TokenRefresh: Transient failure (status=$statusCode): $reason',
            name: 'Auth',
          );
          return null;
        }(),
    };
  }

  /// Pure, non-mutating refresh for an arbitrary [rawSpDc] cookie.
  ///
  /// NEVER mutates [_tokenStore]. Used to validate and refresh a target
  /// account BEFORE tearing down the currently active session.
  Future<TokenRefreshOutcome> _refreshForSpDcInternal(String rawSpDc) async {
    final normalizedSpDc = SpotifyTokenStore.normalizeSpDcValue(rawSpDc);
    if (normalizedSpDc.length < 14) {
      return const TokenRefreshPermanentFailure(
        reason: 'Invalid sp_dc cookie format',
      );
    }

    final cookieHeader =
        SpotifyTokenStore.formatSpDcCookieHeader(normalizedSpDc);

    await _totp.ensureFreshCipher();

    dev.log('TokenRefresh: Attempting pure refresh (attempt 1)...', name: 'Auth');
    final firstOutcome = await _attemptPureRefresh(
      cookieHeader: cookieHeader,
      normalizedSpDc: normalizedSpDc,
    );

    switch (firstOutcome) {
      case TokenRefreshSuccess():
        dev.log('TokenRefresh: Pure refresh succeeded on attempt 1', name: 'Auth');
        return firstOutcome;
      case TokenRefreshTransientFailure(:final statusCode):
        // Do not burn a second network timeout when offline / socket-failed /
        // rate-limited / server-5xx. Only retry with fresh cipher on 400.
        if (statusCode != 400) {
          return firstOutcome;
        }
      case TokenRefreshPermanentFailure():
        // 401/403 or anonymous may indicate a rotated TOTP cipher -> refresh
        // cipher and retry once before classifying as permanent failure.
        break;
    }

    dev.log(
      'TokenRefresh: Attempt 1 did not succeed, refreshing TOTP cipher...',
      name: 'Auth',
    );
    await _totp.refreshCipher();
    final secondOutcome = await _attemptPureRefresh(
      cookieHeader: cookieHeader,
      normalizedSpDc: normalizedSpDc,
    );
    switch (secondOutcome) {
      case TokenRefreshSuccess():
        dev.log('TokenRefresh: Pure refresh succeeded on attempt 2', name: 'Auth');
      case TokenRefreshPermanentFailure(:final reason, :final statusCode):
        dev.log(
          'TokenRefresh: Attempt 2 permanent failure (status=$statusCode): $reason',
          name: 'Auth',
        );
      case TokenRefreshTransientFailure(:final reason, :final statusCode):
        dev.log(
          'TokenRefresh: Attempt 2 transient failure (status=$statusCode): $reason',
          name: 'Auth',
        );
    }
    return secondOutcome;
  }

  /// Performs a single pure token refresh call without mutating [_tokenStore].
  Future<TokenRefreshOutcome> _attemptPureRefresh({
    required String cookieHeader,
    required String normalizedSpDc,
  }) async {
    try {
      final serverTimeMs = await _fetchServerTimeMs();
      final localTimeMs = DateTime.now().millisecondsSinceEpoch;
      final totpLocal = _totp.generate(localTimeMs);
      final totpServer = _totp.generate(serverTimeMs);
      final version = _totp.version;

      final url = Uri.parse('https://open.spotify.com/api/token').replace(
        queryParameters: <String, String>{
          'reason': 'init',
          'productType': 'web-player',
          'totp': totpLocal,
          'totpServer': totpServer,
          'totpVer': version.toString(),
          'ts': serverTimeMs.toString(),
        },
      );

      final response = await http.get(
        url,
        headers: <String, String>{
          'Cookie': cookieHeader,
          'User-Agent': _userAgent,
          'Accept': '*/*',
          'Referer': 'https://open.spotify.com/',
          'Origin': 'https://open.spotify.com',
          'sec-fetch-dest': 'empty',
          'sec-fetch-mode': 'cors',
          'sec-fetch-site': 'same-origin',
        },
      ).timeout(const Duration(seconds: 15));

      final statusCode = response.statusCode;
      if (statusCode == 401 || statusCode == 403) {
        return TokenRefreshPermanentFailure(
          reason: 'Spotify rejected sp_dc session (HTTP $statusCode)',
          statusCode: statusCode,
        );
      }
      if (statusCode != 200) {
        return TokenRefreshTransientFailure(
          reason: 'Spotify token endpoint returned HTTP $statusCode',
          statusCode: statusCode,
        );
      }

      final Object? decoded;
      try {
        decoded = jsonDecode(response.body);
      } on FormatException catch (error) {
        return TokenRefreshTransientFailure(
          reason: 'Malformed JSON from token endpoint: ${error.message}',
          statusCode: statusCode,
        );
      }

      if (decoded is! Map<String, Object?>) {
        return const TokenRefreshTransientFailure(
          reason: 'Unexpected non-object JSON payload from token endpoint',
          statusCode: 200,
        );
      }

      final accessToken = switch (decoded['accessToken']) {
        final String token => token.trim(),
        _ => '',
      };
      final isAnonymous = switch (decoded['isAnonymous']) {
        final bool flag => flag,
        _ => true,
      };

      if (accessToken.isEmpty || isAnonymous) {
        return const TokenRefreshPermanentFailure(
          reason: 'Spotify returned anonymous or empty access token',
          statusCode: 200,
        );
      }

      final clientId = switch (decoded['clientId']) {
        final String rawClientId when rawClientId.trim().isNotEmpty =>
          rawClientId.trim(),
        _ => null,
      };

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final expiresMs = switch (decoded['accessTokenExpirationTimestampMs']) {
        final int value when value > nowMs => value,
        final num value when value.toInt() > nowMs => value.toInt(),
        _ => nowMs + _defaultLifetimeMs,
      };

      return TokenRefreshSuccess(
        accessToken: accessToken,
        accessTokenExpiryMs: expiresMs,
        normalizedSpDc: normalizedSpDc,
        clientId: clientId,
      );
    } on TimeoutException catch (error) {
      return TokenRefreshTransientFailure(
        reason: 'Token refresh timed out: ${error.message}',
      );
    } on SocketException catch (error) {
      return TokenRefreshTransientFailure(
        reason: 'No internet connection: ${error.message}',
      );
    } on http.ClientException catch (error) {
      return TokenRefreshTransientFailure(
        reason: 'Network client failure: ${error.message}',
      );
    } on Object catch (error) {
      return TokenRefreshTransientFailure(
        reason: 'Unexpected token refresh error: $error',
      );
    }
  }

  /// Fetches Spotify's server time to avoid clock-skew TOTP failures.
  Future<int> _fetchServerTimeMs() async {
    try {
      final response = await http.head(
        Uri.parse('https://open.spotify.com/'),
        headers: const <String, String>{'User-Agent': _userAgent},
      ).timeout(const Duration(seconds: 15));

      final dateHeader = response.headers['date'];
      if (dateHeader != null) {
        final serverDate = HttpDate.parse(dateHeader);
        return serverDate.millisecondsSinceEpoch;
      }
    } on Object catch (error) {
      dev.log(
        'TokenRefresh: Server time HEAD failed, using local clock: $error',
        name: 'Auth',
      );
    }

    return DateTime.now().millisecondsSinceEpoch;
  }
}

/// Multi-account pure refresh extension on [SpotifyTokenRefresher].
///
/// Provided via extension so existing test doubles that use
/// `implements SpotifyTokenRefresher` remain 100% source-compatible while
/// test doubles that also implement [SpDcTokenRefresher] can customize outcomes.
extension SpotifyTokenRefresherMultiAccountExtension on SpotifyTokenRefresher {
  bool _isConcreteInstance() {
    try {
      return _isConcreteRefresher;
    } on NoSuchMethodError {
      return false;
    }
  }

  /// Returns `true` when this refresher supports pure non-mutating
  /// [refreshForSpDc] execution (all concrete [SpotifyTokenRefresher] instances
  /// and test doubles implementing [SpDcTokenRefresher]).
  bool get supportsPureSpDcRefresh =>
      this is SpDcTokenRefresher || _isConcreteInstance();

  /// Purely validates and refreshes an access token for [rawSpDc] WITHOUT
  /// mutating the active [SpotifyTokenStore].
  Future<TokenRefreshOutcome> refreshForSpDc(String rawSpDc) async {
    if (this case final SpDcTokenRefresher custom) {
      return custom.refreshForSpDc(rawSpDc);
    }
    if (_isConcreteInstance()) {
      return _refreshForSpDcInternal(rawSpDc);
    }
    // Source-compatibility path for legacy test fakes that only implement refresh().
    final normalized = SpotifyTokenStore.normalizeSpDcValue(rawSpDc);
    if (normalized.length < 14) {
      return const TokenRefreshPermanentFailure(
        reason: 'Invalid sp_dc cookie format',
      );
    }
    final refreshed = await refresh();
    if (refreshed != null && refreshed.isNotEmpty) {
      return TokenRefreshSuccess(
        accessToken: refreshed,
        accessTokenExpiryMs:
            DateTime.now().millisecondsSinceEpoch + 3600000,
        normalizedSpDc: normalized,
      );
    }
    return const TokenRefreshTransientFailure(
      reason: 'Legacy test double refresh returned null',
    );
  }
}
