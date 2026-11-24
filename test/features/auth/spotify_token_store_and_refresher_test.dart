import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:musify_mu/core/network/spotify/auth/spotify_token_refresher.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_store.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_totp.dart';
import 'package:musify_mu/features/auth/data/account_vault_repository.dart';
import 'package:musify_mu/features/auth/data/spotify_profile_fetcher.dart';

final class _InMemorySecureStorage extends Fake
    implements FlutterSecureStorage {
  final Map<String, String> data = <String, String>{};

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
    }
  }

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    return data[key];
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    data.remove(key);
  }
}

final class _StubTotp implements SpotifyTotp {
  int ensureFreshCalls = 0;
  int refreshCipherCalls = 0;

  @override
  int get version => 61;

  @override
  String generate(int timestampMs) => '654321';

  @override
  Future<void> loadFromCache() async {}

  @override
  Future<void> ensureFreshCipher() async {
    ensureFreshCalls += 1;
  }

  @override
  Future<void> refreshCipher() async {
    refreshCipherCalls += 1;
  }
}

final class _StubHttpClient extends http.BaseClient {
  final Future<http.Response> Function(http.BaseRequest request) handler;
  int tokenEndpointCalls = 0;

  _StubHttpClient(this.handler);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path == '/api/token') {
      tokenEndpointCalls += 1;
    }
    final response = await handler(request);
    return http.StreamedResponse(
      Stream<List<int>>.value(response.bodyBytes),
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  }
}

void main() {
  group('SpotifyTokenStore atomic active session operations', () {
    test('replaceActiveSession fires change listener ONCE and wipes stale optional fields', () async {
      final storage = _InMemorySecureStorage();
      final store = SpotifyTokenStore(storage: storage);

      await store.replaceActiveSession(
        spDc: 'sp_dc=AQB_ACCOUNT_A_COOKIE_12345',
        accessToken: 'TOKEN_A',
        accessTokenExpiryMs: 1700010000000,
        activeClientId: AuthClientProfileConfig.androidClientId,
        username: 'user_a',
        displayName: 'Alice',
        avatarUrl: 'https://i.scdn.co/alice.jpg',
        country: 'US',
        product: 'premium',
      );
      await store.saveClientToken('OLD_CLIENT_TOKEN');

      var notifyCount = 0;
      store.addChangeListener(() {
        notifyCount += 1;
      });

      // Switch to Account B with null avatar/country/product and null clientId.
      await store.replaceActiveSession(
        spDc: 'AQB_ACCOUNT_B_COOKIE_67890',
        accessToken: 'TOKEN_B',
        accessTokenExpiryMs: 1700020000000,
        username: 'user_b',
        displayName: 'Bob',
      );

      expect(notifyCount, equals(1));
      expect(await store.getSpDc(), equals('AQB_ACCOUNT_B_COOKIE_67890'));
      expect(await store.getAccessToken(), equals('TOKEN_B'));
      expect(await store.getAccessTokenExpiryMs(), equals(1700020000000));
      expect(await store.getClientToken(), isNull);
      expect(
        await store.getActiveClientId(),
        equals(AuthClientProfileConfig.webPlayerClientId),
      );
      final cached = await store.getCachedProfile();
      expect(cached, isNotNull);
      if (cached case final profile?) {
        expect(profile.username, equals('user_b'));
        expect(profile.displayName, equals('Bob'));
        expect(profile.avatarUrl, isNull);
        expect(profile.country, isNull);
        expect(profile.product, isNull);
      }
    });

    test('clearActiveSession(notify: false) clears active keys without notifying or touching vault key', () async {
      final storage = _InMemorySecureStorage();
      storage.data[AccountVaultRepository.storageKey] = '{"version":1,"accounts":{}}';
      final store = SpotifyTokenStore(storage: storage);
      await store.replaceActiveSession(
        spDc: 'AQB_ACCOUNT_A_COOKIE_12345',
        accessToken: 'TOKEN_A',
        accessTokenExpiryMs: 1700010000000,
        username: 'user_a',
        displayName: 'Alice',
      );

      var notifyCount = 0;
      store.addChangeListener(() {
        notifyCount += 1;
      });

      await store.clearActiveSession(notify: false);

      expect(notifyCount, equals(0));
      expect(await store.getSpDc(), isNull);
      expect(await store.getAccessToken(), isNull);
      expect(await store.getCachedProfile(), isNull);
      // Vault key must remain completely untouched.
      expect(
        storage.data[AccountVaultRepository.storageKey],
        equals('{"version":1,"accounts":{}}'),
      );
    });
  });

  group('SpotifyTokenRefresher.refreshForSpDc pure validation', () {
    test('returns TokenRefreshSuccess without mutating active SpotifyTokenStore', () async {
      final storage = _InMemorySecureStorage();
      final store = SpotifyTokenStore(storage: storage);
      await store.replaceActiveSession(
        spDc: 'AQB_ACTIVE_ACCOUNT_A_123456',
        accessToken: 'ACTIVE_TOKEN_A',
        accessTokenExpiryMs: 1700010000000,
        username: 'user_a',
        displayName: 'Alice',
      );
      final totp = _StubTotp();
      final refresher = SpotifyTokenRefresher(tokenStore: store, totp: totp);
      final futureExpiryMs = DateTime.now().millisecondsSinceEpoch + 3600000;

      final client = _StubHttpClient((request) async {
        if (request.method == 'HEAD') {
          return http.Response('', 200);
        }
        expect(
          request.headers['Cookie'],
          equals('sp_dc=AQB_TARGET_ACCOUNT_B_987654'),
        );
        return http.Response(
          jsonEncode(<String, Object?>{
            'accessToken': 'TARGET_TOKEN_B',
            'isAnonymous': false,
            'clientId': AuthClientProfileConfig.webPlayerClientId,
            'accessTokenExpirationTimestampMs': futureExpiryMs,
          }),
          200,
        );
      });

      final outcome = await http.runWithClient(
        () => refresher.refreshForSpDc('sp_dc=AQB_TARGET_ACCOUNT_B_987654'),
        () => client,
      );

      expect(outcome, isA<TokenRefreshSuccess>());
      if (outcome case final TokenRefreshSuccess success) {
        expect(success.accessToken, equals('TARGET_TOKEN_B'));
        expect(success.accessTokenExpiryMs, equals(futureExpiryMs));
        expect(success.normalizedSpDc, equals('AQB_TARGET_ACCOUNT_B_987654'));
      }
      // Active store must NOT have been mutated!
      expect(await store.getSpDc(), equals('AQB_ACTIVE_ACCOUNT_A_123456'));
      expect(await store.getAccessToken(), equals('ACTIVE_TOKEN_A'));
    });

    test('retries TOTP cipher once then returns TokenRefreshPermanentFailure on HTTP 401 or anonymous', () async {
      final storage = _InMemorySecureStorage();
      final store = SpotifyTokenStore(storage: storage);
      final totp = _StubTotp();
      final refresher = SpotifyTokenRefresher(tokenStore: store, totp: totp);

      final client401 = _StubHttpClient((request) async {
        if (request.method == 'HEAD') return http.Response('', 200);
        return http.Response('Unauthorized', 401);
      });

      final outcome401 = await http.runWithClient(
        () => refresher.refreshForSpDc('AQB_REVOKED_COOKIE_123456789'),
        () => client401,
      );
      expect(outcome401, isA<TokenRefreshPermanentFailure>());
      expect(totp.refreshCipherCalls, equals(1));
      expect(client401.tokenEndpointCalls, equals(2));

      final totpAnon = _StubTotp();
      final refresherAnon = SpotifyTokenRefresher(
        tokenStore: store,
        totp: totpAnon,
      );
      final clientAnon = _StubHttpClient((request) async {
        if (request.method == 'HEAD') return http.Response('', 200);
        return http.Response(
          jsonEncode(<String, Object?>{
            'accessToken': 'ANON_TOKEN',
            'isAnonymous': true,
          }),
          200,
        );
      });
      final outcomeAnon = await http.runWithClient(
        () => refresherAnon.refreshForSpDc('AQB_ANON_COOKIE_1234567890'),
        () => clientAnon,
      );
      expect(outcomeAnon, isA<TokenRefreshPermanentFailure>());
      expect(totpAnon.refreshCipherCalls, equals(1));
    });

    test('returns TokenRefreshTransientFailure on SocketException or HTTP 503 without burning TOTP retry', () async {
      final storage = _InMemorySecureStorage();
      final store = SpotifyTokenStore(storage: storage);
      final totp = _StubTotp();
      final refresher = SpotifyTokenRefresher(tokenStore: store, totp: totp);

      final offlineClient = _StubHttpClient((request) async {
        throw const SocketException('Failed host lookup');
      });

      final offlineOutcome = await http.runWithClient(
        () => refresher.refreshForSpDc('AQB_VALID_COOKIE_1234567890'),
        () => offlineClient,
      );
      expect(offlineOutcome, isA<TokenRefreshTransientFailure>());
      expect(totp.refreshCipherCalls, equals(0));
      expect(offlineClient.tokenEndpointCalls, equals(1));

      final server503Client = _StubHttpClient((request) async {
        if (request.method == 'HEAD') return http.Response('', 200);
        return http.Response('Service Unavailable', 503);
      });
      final serverOutcome = await http.runWithClient(
        () => refresher.refreshForSpDc('AQB_VALID_COOKIE_1234567890'),
        () => server503Client,
      );
      expect(serverOutcome, isA<TokenRefreshTransientFailure>());
      expect(totp.refreshCipherCalls, equals(0));
    });
  });

  group('SpotifyProfileFetcher fail-fast parsing', () {
    test('parses valid Pathfinder profile payload', () {
      final user = SpotifyProfileFetcher.parseProfileResponse(
        jsonEncode(<String, Object?>{
          'data': <String, Object?>{
            'me': <String, Object?>{
              'profile': <String, Object?>{
                'username': 'canonical_user_42',
                'name': 'Jane Doe',
                'country': 'US',
                'product': 'premium',
                'avatar': <String, Object?>{
                  'sources': <Object?>[
                    <String, Object?>{'url': 'https://i.scdn.co/jane.jpg'},
                  ],
                },
              },
            },
          },
        }),
      );
      expect(user.id, equals('canonical_user_42'));
      expect(user.displayName, equals('Jane Doe'));
      expect(user.avatarUrl, equals('https://i.scdn.co/jane.jpg'));
      expect(user.country, equals('US'));
      expect(user.product, equals('premium'));
    });

    test('throws FormatException when username and id are missing (never fabricates spotify_user)', () {
      expect(
        () => SpotifyProfileFetcher.parseProfileResponse(
          jsonEncode(<String, Object?>{
            'data': <String, Object?>{
              'me': <String, Object?>{
                'profile': <String, Object?>{
                  'name': 'Ghost',
                },
              },
            },
          }),
        ),
        throwsA(isA<FormatException>()),
      );
    });
  });
}
