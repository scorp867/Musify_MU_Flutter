import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/cache/app_cache_manager.dart';
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/core/network/spotify/auth/platform_cookie_service.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_refresher.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_store.dart';
import 'package:musify_mu/features/auth/application/auth_bloc.dart';
import 'package:musify_mu/features/auth/application/auth_event.dart';
import 'package:musify_mu/features/auth/data/account_vault_repository.dart';
import 'package:musify_mu/features/auth/data/spotify_profile_fetcher.dart';
import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';
import 'package:musify_mu/features/auth/presentation/widgets/spotify_login_webview.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

final class _FakeCookieService implements PlatformCookieService {
  int clearCalls = 0;
  int configureCalls = 0;
  final Map<String, String> cookiesByUrl = <String, String>{};

  @override
  Future<void> clearWebSession() async {
    clearCalls += 1;
  }

  @override
  Future<bool> configureLoginWebView(int webViewIdentifier) async {
    configureCalls += 1;
    return true;
  }

  @override
  Future<String?> getCookies(String url) async {
    return cookiesByUrl[url];
  }
}

final class _FakeWebViewPlatform extends WebViewPlatform {
  late _FakePlatformWebViewController lastController;
  late _FakePlatformNavigationDelegate lastDelegate;
  int clearCookiesCalls = 0;

  @override
  PlatformWebViewController createPlatformWebViewController(
    PlatformWebViewControllerCreationParams params,
  ) {
    lastController = _FakePlatformWebViewController(params);
    return lastController;
  }

  @override
  PlatformNavigationDelegate createPlatformNavigationDelegate(
    PlatformNavigationDelegateCreationParams params,
  ) {
    lastDelegate = _FakePlatformNavigationDelegate(params);
    return lastDelegate;
  }

  @override
  PlatformWebViewWidget createPlatformWebViewWidget(
    PlatformWebViewWidgetCreationParams params,
  ) {
    return _FakePlatformWebViewWidget(params);
  }

  @override
  PlatformWebViewCookieManager createPlatformCookieManager(
    PlatformWebViewCookieManagerCreationParams params,
  ) {
    return _FakePlatformCookieManager(params, this);
  }
}

final class _FakePlatformCookieManager extends PlatformWebViewCookieManager {
  final _FakeWebViewPlatform _owner;

  _FakePlatformCookieManager(super.params, this._owner)
      : super.implementation();

  @override
  Future<bool> clearCookies() async {
    _owner.clearCookiesCalls += 1;
    return true;
  }
}

final class _FakePlatformWebViewWidget extends PlatformWebViewWidget {
  _FakePlatformWebViewWidget(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) {
    return const SizedBox(
      key: ValueKey<String>('fake_native_webview_surface'),
      width: double.infinity,
      height: double.infinity,
    );
  }
}

final class _FakePlatformNavigationDelegate extends PlatformNavigationDelegate {
  NavigationRequestCallback? onNavigationRequest;
  PageEventCallback? onPageStarted;
  PageEventCallback? onPageFinished;
  ProgressCallback? onProgress;
  WebResourceErrorCallback? onWebResourceError;
  UrlChangeCallback? onUrlChange;

  _FakePlatformNavigationDelegate(super.params) : super.implementation();

  @override
  Future<void> setOnNavigationRequest(
    NavigationRequestCallback onNavigationRequest,
  ) async {
    this.onNavigationRequest = onNavigationRequest;
  }

  @override
  Future<void> setOnPageStarted(PageEventCallback onPageStarted) async {
    this.onPageStarted = onPageStarted;
  }

  @override
  Future<void> setOnPageFinished(PageEventCallback onPageFinished) async {
    this.onPageFinished = onPageFinished;
  }

  @override
  Future<void> setOnProgress(ProgressCallback onProgress) async {
    this.onProgress = onProgress;
  }

  @override
  Future<void> setOnWebResourceError(
    WebResourceErrorCallback onWebResourceError,
  ) async {
    this.onWebResourceError = onWebResourceError;
  }

  @override
  Future<void> setOnUrlChange(UrlChangeCallback onUrlChange) async {
    this.onUrlChange = onUrlChange;
  }
}

final class _FakePlatformWebViewController extends PlatformWebViewController {
  String rawUserAgent =
      'Mozilla/5.0 (Linux; Android 15; V2126 Build/AP3A.240905.015.A2; wv) '
      'AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 '
      'Chrome/159.0.8154.18 Mobile Safari/537.36';
  String? appliedUserAgent;
  final List<Uri> loadedUris = <Uri>[];
  final List<String> executedScripts = <String>[];
  int clearCacheCalls = 0;
  int clearLocalStorageCalls = 0;
  bool shouldFailNextLoad = false;

  _FakePlatformWebViewController(super.params) : super.implementation();

  @override
  Future<void> setJavaScriptMode(JavaScriptMode javaScriptMode) async {}

  @override
  Future<void> addJavaScriptChannel(
    JavaScriptChannelParams javaScriptChannelParams,
  ) async {}

  @override
  Future<void> setOnConsoleMessage(
    void Function(JavaScriptConsoleMessage consoleMessage) onConsoleMessage,
  ) async {}

  @override
  Future<void> setPlatformNavigationDelegate(
    PlatformNavigationDelegate handler,
  ) async {}

  @override
  Future<void> clearCache() async {
    clearCacheCalls += 1;
  }

  @override
  Future<void> clearLocalStorage() async {
    clearLocalStorageCalls += 1;
  }

  @override
  Future<String?> getUserAgent() async => rawUserAgent;

  @override
  Future<void> setUserAgent(String? userAgent) async {
    appliedUserAgent = userAgent;
  }

  @override
  Future<void> loadRequest(LoadRequestParams params) async {
    if (shouldFailNextLoad) {
      shouldFailNextLoad = false;
      throw StateError('Simulated network load failure');
    }
    loadedUris.add(params.uri);
  }

  @override
  Future<void> runJavaScript(String javaScript) async {
    executedScripts.add(javaScript);
  }

  @override
  Future<Object> runJavaScriptReturningResult(String javaScript) async {
    return '';
  }
}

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
  }) async =>
      data[key];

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

final class _StubSpDcRefresher
    implements SpotifyTokenRefresher, SpDcTokenRefresher {
  TokenRefreshOutcome outcome;
  final List<String> requestedSpDcs = <String>[];

  _StubSpDcRefresher(this.outcome);

  @override
  Future<String?> refresh() async => null;

  @override
  Future<TokenRefreshOutcome> refreshForSpDc(String rawSpDc) async {
    requestedSpDcs.add(rawSpDc);
    return outcome;
  }
}

final class _StubProfileFetcher
    implements SpotifyProfileFetcher, TokenProfileFetcher {
  final SpotifyUser? user;
  final List<String> tokens = <String>[];

  _StubProfileFetcher(this.user);

  @override
  Future<SpotifyUser?> fetchProfile() async => user;

  @override
  Future<SpotifyUser?> fetchProfileWithToken(String accessToken) async {
    tokens.add(accessToken);
    return user;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SpotifyLoginWebView static helpers', () {
    test('normalizeMobileBrowserUserAgent strips only wv and Version markers while preserving Android OS and Chrome version', () {
      const rawWebViewUa =
          'Mozilla/5.0 (Linux; Android 15; V2126 Build/AP3A.240905.015.A2; wv) '
          'AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 '
          'Chrome/159.0.8154.18 Mobile Safari/537.36';

      expect(
        SpotifyLoginWebView.normalizeMobileBrowserUserAgent(rawWebViewUa),
        equals(
          'Mozilla/5.0 (Linux; Android 15; V2126 Build/AP3A.240905.015.A2) '
          'AppleWebKit/537.36 (KHTML, like Gecko) '
          'Chrome/159.0.8154.18 Mobile Safari/537.36',
        ),
      );

      const reducedUa =
          'Mozilla/5.0 (Linux; Android 10; K; wv) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Version/4.0 Chrome/159.0.0.0 Mobile Safari/537.36';
      expect(
        SpotifyLoginWebView.normalizeMobileBrowserUserAgent(reducedUa),
        equals(
          'Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/159.0.0.0 Mobile Safari/537.36',
        ),
      );

      expect(SpotifyLoginWebView.normalizeMobileBrowserUserAgent(null), isNull);
      expect(SpotifyLoginWebView.normalizeMobileBrowserUserAgent('   '), isNull);
    });

    test('URL classifiers keep accounts and challenge origins untouched and detect post-login destinations', () {
      expect(
        SpotifyLoginWebView.isSpotifyWebPlayerUrl(
          'https://accounts.spotify.com/en/login',
        ),
        isFalse,
      );
      expect(
        SpotifyLoginWebView.isSpotifyWebPlayerUrl(
          'https://challenge.spotifycdn.com/_next/static/app.js',
        ),
        isFalse,
      );
      expect(
        SpotifyLoginWebView.isSpotifyWebPlayerUrl(
          'https://open.spotify.com/?flow_ctx=abc',
        ),
        isTrue,
      );

      expect(
        SpotifyLoginWebView.isPostLoginDestinationUrl(
          'https://accounts.spotify.com/en/login',
        ),
        isFalse,
      );
      expect(
        SpotifyLoginWebView.isPostLoginDestinationUrl(
          'https://challenge.spotifycdn.com/challenge',
        ),
        isFalse,
      );
      expect(
        SpotifyLoginWebView.isPostLoginDestinationUrl(
          'https://open.spotify.com/',
        ),
        isTrue,
      );
      expect(
        SpotifyLoginWebView.isPostLoginDestinationUrl(
          'https://accounts.spotify.com/en/status',
        ),
        isTrue,
      );
    });

    test('extractSpDcCookie parses valid sp_dc cookies and rejects malformed values', () {
      expect(
        SpotifyLoginWebView.extractSpDcCookie(
          'sp_t=123; sp_dc=AQB_VALID_COOKIE_VALUE_12345; sp_landing=abc',
        ),
        equals('sp_dc=AQB_VALID_COOKIE_VALUE_12345'),
      );
      expect(
        SpotifyLoginWebView.extractSpDcCookie('sp_dc=short'),
        isNull,
      );
      expect(
        SpotifyLoginWebView.extractSpDcCookie(null),
        isNull,
      );
    });
  });

  group('SpotifyLoginWebView widget lifecycle', () {
    late _FakeWebViewPlatform fakePlatform;
    WebViewPlatform? previousPlatform;

    setUp(() {
      previousPlatform = WebViewPlatform.instance;
      fakePlatform = _FakeWebViewPlatform();
      WebViewPlatform.instance = fakePlatform;
    });

    tearDown(() {
      if (previousPlatform case final prev?) {
        WebViewPlatform.instance = prev;
      }
    });

    testWidgets('clears cookies, normalizes User-Agent, never injects JS on accounts or challenge domains, and completes on sp_dc redirect', (tester) async {
      final cookieService = _FakeCookieService();
      String? capturedSpDc;
      String? capturedBearer;
      var cancelCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SpotifyLoginWebView(
              cookieService: cookieService,
              onLoginSuccess: (spDc, bearer, {clientId, accessTokenExpiryMs}) {
                capturedSpDc = spDc;
                capturedBearer = bearer;
              },
              onCancel: () => cancelCalls += 1,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(cookieService.clearCalls, equals(1));
      expect(fakePlatform.clearCookiesCalls, equals(1));
      expect(fakePlatform.lastController.clearCacheCalls, equals(1));
      expect(fakePlatform.lastController.clearLocalStorageCalls, equals(1));
      expect(
        fakePlatform.lastController.appliedUserAgent,
        equals(
          'Mozilla/5.0 (Linux; Android 15; V2126 Build/AP3A.240905.015.A2) '
          'AppleWebKit/537.36 (KHTML, like Gecko) '
          'Chrome/159.0.8154.18 Mobile Safari/537.36',
        ),
      );
      expect(
        fakePlatform.lastController.loadedUris.single.toString(),
        equals(SpotifyLoginWebView.loginUrl),
      );

      // Simulate loading accounts.spotify.com followed by challenge.spotifycdn.com
      fakePlatform.lastDelegate.onPageStarted?.call(
        SpotifyLoginWebView.loginUrl,
      );
      fakePlatform.lastDelegate.onPageFinished?.call(
        SpotifyLoginWebView.loginUrl,
      );
      await tester.pump();

      // Initial blocking spinner is gone so the user can interact with login/challenge!
      expect(
        find.byKey(const ValueKey<String>('spotify_login_webview_initial_loader')),
        findsNothing,
      );
      expect(fakePlatform.lastController.executedScripts, isEmpty);

      // Challenge page loads - still zero JS tampering and unobstructed WebView!
      fakePlatform.lastDelegate.onPageStarted?.call(
        'https://challenge.spotifycdn.com/challenge',
      );
      fakePlatform.lastDelegate.onProgress?.call(50);
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('spotify_login_webview_progress')),
        findsOneWidget,
      );
      expect(fakePlatform.lastController.executedScripts, isEmpty);

      fakePlatform.lastDelegate.onPageFinished?.call(
        'https://challenge.spotifycdn.com/challenge',
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('spotify_login_webview_progress')),
        findsNothing,
      );

      // Block custom-scheme deep links (spotify:// or intent://) from leaving the app
      final customSchemeDecision = await fakePlatform.lastDelegate
          .onNavigationRequest!(
        const NavigationRequest(
          url: 'intent://open.spotify.com/#Intent;scheme=https;package=com.spotify.music;end',
          isMainFrame: true,
        ),
      );
      expect(customSchemeDecision, equals(NavigationDecision.prevent));

      // Now user completes login + challenge -> CookieManager has sp_dc and redirects to open.spotify.com
      cookieService.cookiesByUrl['https://open.spotify.com'] =
          'sp_t=xyz; sp_dc=AQB_FRESH_MOBILE_SP_DC_987654321';
      fakePlatform.lastDelegate.onPageFinished?.call(
        'https://open.spotify.com/',
      );
      await tester.pump();
      await tester.pump();

      expect(
        capturedSpDc,
        equals('sp_dc=AQB_FRESH_MOBILE_SP_DC_987654321'),
      );
      expect(capturedBearer, equals(''));
      expect(cancelCalls, equals(0));
    });

    testWidgets('renders retry surface on main-frame error and reloads cleanly on Try again', (tester) async {
      final cookieService = _FakeCookieService();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SpotifyLoginWebView(
              cookieService: cookieService,
              onLoginSuccess: (_, _, {clientId, accessTokenExpiryMs}) {},
              onCancel: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(fakePlatform.lastController.loadedUris, hasLength(1));

      fakePlatform.lastDelegate.onWebResourceError?.call(
        const WebResourceError(
          errorCode: -2,
          description: 'ERR_INTERNET_DISCONNECTED',
          isForMainFrame: true,
          url: 'https://accounts.spotify.com/en/login',
        ),
      );
      await tester.pump();

      final retryButton = find.byKey(
        const ValueKey<String>('spotify_login_webview_retry'),
      );
      expect(retryButton, findsOneWidget);

      await tester.tap(retryButton);
      await tester.pump();
      await tester.pump();

      expect(fakePlatform.lastController.loadedUris, hasLength(2));
    });
  });

  group('AuthBloc sp_dc-only AuthTokensCaptured exchange', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
    });

    test('exchanges sp_dc via SpotifyTokenRefresher.refreshForSpDc when accessToken is empty and emits Authenticated', () async {
      final storage = _InMemorySecureStorage();
      final tokenStore = SpotifyTokenStore(storage: storage);
      final refresher = _StubSpDcRefresher(
        const TokenRefreshSuccess(
          accessToken: 'EXCHANGED_BEARER_TOKEN_123',
          accessTokenExpiryMs: 4102444800000,
          normalizedSpDc: 'AQB_MOBILE_SP_DC_COOKIE_7777',
          clientId: 'd8a5ed958d274c2e8ee717e6a4b0971d',
        ),
      );
      final profileFetcher = _StubProfileFetcher(
        const SpotifyUser(
          id: 'umair_spotify',
          displayName: 'Umair',
          country: 'IN',
          product: 'premium',
        ),
      );
      final vault = AccountVaultRepository(storage: storage);
      final cacheManager = AppCacheManager();
      final runtimeContext = RuntimeContext();

      final bloc = AuthBloc(
        tokenStore: tokenStore,
        refresher: refresher,
        profileFetcher: profileFetcher,
        cacheManager: cacheManager,
        accountVault: vault,
        runtimeContext: runtimeContext,
        nowMsProvider: () => 1795515000000,
      );

      bloc.add(
        const AuthTokensCaptured(
          spDcCookie: 'sp_dc=AQB_MOBILE_SP_DC_COOKIE_7777',
        ),
      );
      await pumpEventQueue();

      expect(
        refresher.requestedSpDcs,
        equals(<String>['AQB_MOBILE_SP_DC_COOKIE_7777']),
      );
      expect(
        profileFetcher.tokens,
        equals(<String>['EXCHANGED_BEARER_TOKEN_123']),
      );
      expect(bloc.state, isA<Authenticated>());
      if (bloc.state case final Authenticated auth) {
        expect(auth.user.id, equals('umair_spotify'));
        expect(auth.user.displayName, equals('Umair'));
      }
      expect(
        await tokenStore.getSpDc(),
        equals('AQB_MOBILE_SP_DC_COOKIE_7777'),
      );
      expect(
        await tokenStore.getAccessToken(),
        equals('EXCHANGED_BEARER_TOKEN_123'),
      );
      expect(runtimeContext.country, equals('IN'));
      expect(runtimeContext.catalogue, equals('premium'));

      await bloc.close();
    });

    test('preserves outgoing user and emits AuthError when sp_dc exchange fails transiently', () async {
      final storage = _InMemorySecureStorage();
      final tokenStore = SpotifyTokenStore(storage: storage);
      const alice = SpotifyUser(
        id: 'alice',
        displayName: 'Alice',
        country: 'US',
        product: 'free',
      );
      await tokenStore.replaceActiveSession(
        spDc: 'AQB_ALICE_EXISTING_COOKIE_111',
        accessToken: 'ALICE_TOKEN',
        accessTokenExpiryMs: 4102444800000,
        username: 'alice',
        displayName: 'Alice',
      );

      final refresher = _StubSpDcRefresher(
        const TokenRefreshTransientFailure(reason: 'Network timeout'),
      );
      final profileFetcher = _StubProfileFetcher(null);

      final bloc = AuthBloc(
        tokenStore: tokenStore,
        refresher: refresher,
        profileFetcher: profileFetcher,
        cacheManager: AppCacheManager(),
        initialUser: alice,
        nowMsProvider: () => 1795515000000,
      );

      bloc.add(const AuthAddAccountRequested());
      await pumpEventQueue();

      bloc.add(
        const AuthTokensCaptured(
          spDcCookie: 'sp_dc=AQB_NEW_COOKIE_FAILS_EXCHANGE',
        ),
      );
      await pumpEventQueue();

      expect(bloc.state, isA<AuthError>());
      if (bloc.state case final AuthError error) {
        expect(error.previousUser?.id, equals('alice'));
      }
      expect(await tokenStore.getAccessToken(), equals('ALICE_TOKEN'));

      await bloc.close();
    });
  });
}
