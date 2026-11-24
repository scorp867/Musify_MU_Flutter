import 'dart:convert';
import 'dart:developer' as dev;
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/core/network/priority/network_priority.dart';
import 'package:musify_mu/core/network/result/network_result.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_store.dart';
import 'package:musify_mu/core/network/spotify/transport/spotify_transport.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';

/// Optional interface allowing test doubles implementing [SpotifyProfileFetcher]
/// to customize [fetchProfileWithToken] without breaking legacy fakes.
abstract interface class TokenProfileFetcher {
  Future<SpotifyUser?> fetchProfileWithToken(String accessToken);
}

/// Fetches a Spotify user's profile using Pathfinder (`profileAttributes`).
///
/// Supports both:
/// - [fetchProfile]: fetches and caches the active session's profile via the
///   managed [SpotifyTransport].
/// - `fetchProfileWithToken(accessToken)`: pure, non-mutating profile fetch for
///   verifying newly captured login tokens BEFORE mutating active
///   [SpotifyTokenStore] or [RuntimeContext].
class SpotifyProfileFetcher {
  final SpotifyTransport _transport;
  final SpotifyTokenStore _tokenStore;
  final RuntimeContext _ctx;
  final Future<String?> Function()? _clientTokenProvider;
  final bool _isConcreteFetcher = true;

  static const _profileHashV1 =
      '53bcb064f6cd18c23f752bc324a791194d20df612d8e1239c735144ab0399ced';
  static const _apiPartnerHost = 'https://api-partner.spotify.com';

  SpotifyProfileFetcher({
    required SpotifyTransport transport,
    required RuntimeContext ctx,
    required SpotifyTokenStore tokenStore,
    Future<String?> Function()? clientTokenProvider,
  })  : _transport = transport,
        _ctx = ctx,
        _tokenStore = tokenStore,
        _clientTokenProvider = clientTokenProvider;

  static String _buildProfileQueryBody() => jsonEncode(<String, Object?>{
        'variables': <String, Object?>{},
        'operationName': 'profileAttributes',
        'extensions': <String, Object?>{
          'persistedQuery': <String, Object?>{
            'version': 1,
            'sha256Hash': _profileHashV1,
          },
        },
      });

  /// Fetches and caches the currently active user's profile.
  ///
  /// Returns a validated [SpotifyUser] on success, or `null` on failure.
  /// Never fabricates a fallback `'spotify_user'` identity.
  Future<SpotifyUser?> fetchProfile() async {
    try {
      final body = _buildProfileQueryBody();
      final bodyBytes = Uint8List.fromList(utf8.encode(body));

      final result = await _transport.postResult(
        '/pathfinder/v2/query',
        bodyBytes,
        baseHost: _apiPartnerHost,
        contentType: 'application/json;charset=UTF-8',
        priority: NetworkPriority.interactive,
        tag: 'spotify_user_profile',
        ttl: const Duration(seconds: 30),
      );

      switch (result) {
        case NetworkFailure<Uint8List>(:final error):
          dev.log(
            'ProfileFetcher network failure: $error',
            name: 'Auth',
          );
          return null;
        case NetworkSuccess<Uint8List>(:final data):
          if (data.isEmpty) return null;
          final user = parseProfileResponse(utf8.decode(data));

          // Populate RuntimeContext with live values from the profile.
          _ctx.updateFromProfile(
            userCountry: user.country,
            product: user.product,
          );

          // Cache the full profile locally.
          await _tokenStore.saveProfile(
            username: user.id,
            displayName: user.displayName,
            avatarUrl: user.avatarUrl,
            country: user.country,
            product: user.product,
          );

          return user;
      }
    } on FormatException catch (error, stackTrace) {
      dev.log(
        'ProfileFetcher schema failure: $error',
        name: 'Auth',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    } on Object catch (error, stackTrace) {
      dev.log(
        'ProfileFetcher error: $error',
        name: 'Auth',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  /// Pure, non-mutating profile fetch using an explicit Bearer [accessToken].
  ///
  /// NEVER mutates [_tokenStore] or [_ctx], and never triggers the active
  /// session's 401 refresh mutex. Fails fast (returns `null`) if network or
  /// schema validation fails.
  Future<SpotifyUser?> _fetchProfileWithTokenInternal(
    String accessToken,
  ) async {
    final trimmedToken = accessToken.trim();
    if (trimmedToken.isEmpty) {
      return null;
    }

    try {
      final String? clientToken;
      if (_clientTokenProvider case final provider?) {
        clientToken = await provider();
      } else {
        clientToken = await _tokenStore.getClientToken();
      }

      final profile = DeviceProfile.webPlayer;
      final headers = <String, String>{
        'Authorization': 'Bearer $trimmedToken',
        if (clientToken case final ct? when ct.isNotEmpty) 'client-token': ct,
        'Content-Type': 'application/json;charset=UTF-8',
        'accept': 'application/json',
        'accept-language': '${_ctx.acceptLanguage},en;q=0.8',
        'app-platform': profile.appPlatform,
        'spotify-app-version': profile.appVersion,
        'User-Agent': profile.userAgent,
        'Origin': 'https://open.spotify.com',
        'Referer': 'https://open.spotify.com/',
        'Sec-Fetch-Dest': 'empty',
        'Sec-Fetch-Mode': 'cors',
        'Sec-Fetch-Site': 'same-site',
      };

      final response = await http
          .post(
            Uri.parse('$_apiPartnerHost/pathfinder/v2/query'),
            headers: headers,
            body: _buildProfileQueryBody(),
          )
          .timeout(const Duration(seconds: 15));

      if (response.statusCode != 200 || response.body.isEmpty) {
        dev.log(
          'ProfileFetcher(token): HTTP ${response.statusCode}',
          name: 'Auth',
        );
        return null;
      }

      return parseProfileResponse(response.body);
    } on FormatException catch (error, stackTrace) {
      dev.log(
        'ProfileFetcher(token) schema failure: $error',
        name: 'Auth',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    } on Object catch (error, stackTrace) {
      dev.log(
        'ProfileFetcher(token) error: $error',
        name: 'Auth',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  /// Fail-fast parser for Spotify Pathfinder `profileAttributes` responses.
  ///
  /// Throws [FormatException] if `data.me.profile` or canonical `username`/`id`
  /// is absent or empty. Never substitutes a fake `'spotify_user'` literal.
  static SpotifyUser parseProfileResponse(String jsonStr) {
    final decoded = jsonDecode(jsonStr);
    if (decoded is! Map<Object?, Object?>) {
      throw const FormatException('Profile response root must be a JSON object');
    }

    final data = decoded['data'];
    if (data is! Map<Object?, Object?>) {
      throw const FormatException('Profile response missing "data" object');
    }
    final me = data['me'];
    if (me is! Map<Object?, Object?>) {
      throw const FormatException('Profile response missing "data.me" object');
    }
    final profileData = me['profile'];
    if (profileData is! Map<Object?, Object?>) {
      throw const FormatException(
        'Profile response missing "data.me.profile" object',
      );
    }

    final username = switch (profileData['username']) {
      final String value when value.trim().isNotEmpty => value.trim(),
      _ => switch (profileData['id']) {
          final String idValue when idValue.trim().isNotEmpty => idValue.trim(),
          _ => throw const FormatException(
              'Spotify profile payload missing canonical username/id',
            ),
        },
    };

    final displayName = switch (profileData['name']) {
      final String name when name.trim().isNotEmpty => name.trim(),
      _ => username,
    };

    final avatarUrl = _extractAvatarUrl(profileData);
    final country = switch (profileData['country']) {
      final String value when value.trim().isNotEmpty => value.trim(),
      _ => null,
    };
    final product = switch (profileData['product']) {
      final String value when value.trim().isNotEmpty => value.trim(),
      _ => null,
    };

    return SpotifyUser(
      id: username,
      displayName: displayName,
      avatarUrl: avatarUrl,
      country: country,
      product: product,
    );
  }

  static String? _extractAvatarUrl(Map<Object?, Object?> profile) {
    final avatar = profile['avatar'];
    if (avatar is! Map<Object?, Object?>) return null;
    final sources = avatar['sources'];
    if (sources is! List<Object?> || sources.isEmpty) return null;
    final first = sources.first;
    if (first is! Map<Object?, Object?>) return null;
    return switch (first['url']) {
      final String url when url.trim().isNotEmpty => url.trim(),
      _ => null,
    };
  }
}

/// Multi-account pure profile fetch extension on [SpotifyProfileFetcher].
///
/// Provided via extension so existing test doubles that use
/// `implements SpotifyProfileFetcher` remain 100% source-compatible while
/// test doubles that also implement [TokenProfileFetcher] can customize behavior.
extension SpotifyProfileFetcherMultiAccountExtension on SpotifyProfileFetcher {
  bool _isConcreteInstance() {
    try {
      return _isConcreteFetcher;
    } on NoSuchMethodError {
      return false;
    }
  }

  /// Purely fetches the Spotify profile for [accessToken] without mutating
  /// active session storage or `RuntimeContext`.
  Future<SpotifyUser?> fetchProfileWithToken(String accessToken) {
    if (this case final TokenProfileFetcher custom) {
      return custom.fetchProfileWithToken(accessToken);
    }
    if (_isConcreteInstance()) {
      return _fetchProfileWithTokenInternal(accessToken);
    }
    return fetchProfile();
  }
}
