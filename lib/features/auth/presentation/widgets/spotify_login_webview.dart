import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:musify_mu/core/network/spotify/auth/platform_cookie_service.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

/// Exhaustive UI/lifecycle states for [SpotifyLoginWebView].
@immutable
sealed class _WebViewLoadState {
  const _WebViewLoadState();
}

/// Clearing cookies/storage and configuring native WebView before loading URL.
@immutable
final class _PreparingWebView extends _WebViewLoadState {
  const _PreparingWebView();
}

/// Initial `accounts.spotify.com` main frame is loading for the first time.
@immutable
final class _LoadingInitialPage extends _WebViewLoadState {
  final int progress;

  const _LoadingInitialPage({this.progress = 0});
}

/// Interactive login or challenge surface is visible to the user.
///
/// Renders only a non-intrusive 2dp top progress bar while [progress] < 100 so
/// `accounts.spotify.com` and `challenge.spotifycdn.com` controls are never
/// obscured by a centered spinner.
@immutable
final class _ShowingInteractivePage extends _WebViewLoadState {
  final int progress;

  const _ShowingInteractivePage({this.progress = 100});
}

/// Main frame failed to load due to a network/resource error; offers retry.
@immutable
final class _MainFrameLoadFailed extends _WebViewLoadState {
  final String message;

  const _MainFrameLoadFailed({required this.message});
}

/// Authenticated `sp_dc` session has been captured and forwarded to [AuthBloc].
@immutable
final class _SessionCaptured extends _WebViewLoadState {
  const _SessionCaptured();
}

/// Inline WebView that loads Spotify's login and challenge flow.
///
/// Key guarantees:
/// - Deterministically clears Android `CookieManager` + `WebStorage` + WebView
///   cache/localStorage BEFORE loading `accounts.spotify.com` so Add Account
///   and post-Logout logins never auto-relog a previous account.
/// - Enables Android third-party cookies, responsive mobile viewport, and
///   single-window navigation so `challenge.spotifycdn.com` and reCAPTCHA
///   Enterprise render cleanly in-app for the user to complete.
/// - Preserves the device's genuine Android Chrome engine/OS User-Agent
///   (stripping only the embedded `; wv` / `Version/x.x` WebView markers)
///   instead of spoofing a desktop Windows OS that contradicts client hints.
/// - Never tampers with `window.fetch` on `accounts.spotify.com` or
///   `challenge.spotifycdn.com`; JS interception is strictly scoped to
///   `open.spotify.com` after login completes.
/// - Captures `sp_dc` immediately on redirect to `open.spotify.com` (or blocks
///   post-login `spotify:` / `intent:` deep-link redirects from leaving the app)
///   so `AuthBloc` can exchange `sp_dc` via server-synced TOTP without waiting
///   for a desktop WebPlayer bundle.
class SpotifyLoginWebView extends StatefulWidget {
  static const String loginUrl =
      'https://accounts.spotify.com/en/login?continue=https%3A%2F%2Fopen.spotify.com%2F';

  /// Called when `sp_dc` (and optional Bearer token) have been captured.
  final void Function(
    String spDcCookie,
    String bearerToken, {
    String? clientId,
    int? accessTokenExpiryMs,
  }) onLoginSuccess;

  /// Called when the user closes or presses back to cancel login.
  final VoidCallback onCancel;

  /// Header title shown in the inline WebView bar.
  final String title;

  /// Injectable cookie service for clearing/reading/configuring native Android
  /// WebView state. Defaults to [PlatformCookieService].
  final PlatformCookieService? cookieService;

  const SpotifyLoginWebView({
    super.key,
    required this.onLoginSuccess,
    required this.onCancel,
    this.title = 'Connect to Spotify',
    this.cookieService,
  });

  /// Normalizes an Android `WebSettings` User-Agent string into the matching
  /// standard mobile Chrome format for the exact same Android release and
  /// Chromium version (removing only `; wv` and `Version/x.x ` tokens).
  ///
  /// Returns `null` when [rawUserAgent] is null or blank.
  static String? normalizeMobileBrowserUserAgent(String? rawUserAgent) {
    if (rawUserAgent == null) {
      return null;
    }
    final trimmed = rawUserAgent.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    final withoutWv = trimmed
        .replaceAll(RegExp(r';\s*wv\)'), ')')
        .replaceAll(RegExp(r'\bwv;\s*'), '')
        .replaceAll(RegExp(r'\sVersion/\d+\.\d+\s+'), ' ');
    final collapsed = withoutWv.replaceAll(RegExp(r'\s{2,}'), ' ').trim();
    return collapsed.isEmpty ? null : collapsed;
  }

  /// Returns `true` strictly when [rawUrl] is an `https://open.spotify.com` URL.
  static bool isSpotifyWebPlayerUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null) {
      return false;
    }
    return uri.scheme == 'https' &&
        uri.host.toLowerCase() == 'open.spotify.com';
  }

  /// Returns `true` when [rawUrl] is a post-authentication destination where
  /// Spotify's `.spotify.com` `sp_dc` cookie has been issued.
  static bool isPostLoginDestinationUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null || uri.scheme != 'https') {
      return false;
    }
    final host = uri.host.toLowerCase();
    if (host == 'open.spotify.com') {
      return true;
    }
    if (host == 'accounts.spotify.com') {
      final path = uri.path.toLowerCase();
      return path == '/status' || path.endsWith('/status');
    }
    return false;
  }

  /// Extracts a valid `sp_dc=<value>` cookie header from [cookieHeader], or
  /// returns `null` when absent/malformed.
  static String? extractSpDcCookie(String? cookieHeader) {
    if (cookieHeader == null || cookieHeader.isEmpty) {
      return null;
    }
    for (final part in cookieHeader.split(';')) {
      final trimmed = part.trim();
      if (trimmed.startsWith('sp_dc=')) {
        final value = trimmed.substring(6).trim();
        if (value.length >= 14) {
          return 'sp_dc=$value';
        }
      }
    }
    return null;
  }

  @override
  State<SpotifyLoginWebView> createState() => _SpotifyLoginWebViewState();
}

class _SpotifyLoginWebViewState extends State<SpotifyLoginWebView> {
  /// JS fetch interceptor injected ONLY on `open.spotify.com` after login.
  static const String _fetchInterceptorJs = '''
    (function() {
      if (window._muIntercept) return;
      window._muIntercept = true;
      window._muTokenSent = false;

      const origFetch = window.fetch;
      window.fetch = async function(...args) {
        if (!window._muTokenSent) {
          try {
            const opts = args[1] ? args[1] : {};
            let token = null;

            const check = (h) => {
              if (!h) return;
              if (typeof Headers !== 'undefined' && h instanceof Headers) {
                token = h.get('Authorization');
              } else if (typeof h === 'object') {
                for (const k of Object.keys(h)) {
                  if (k.toLowerCase() === 'authorization') token = h[k];
                }
              }
            };

            check(opts.headers);
            if (!token && typeof Request !== 'undefined' && args[0] instanceof Request) {
              check(args[0].headers);
            }

            if (token && token.startsWith('Bearer ') && !window._muTokenSent) {
              window._muTokenSent = true;
              MuBridge.postMessage(JSON.stringify({
                type: 'token',
                value: token.substring(7),
              }));
            }
          } catch (err) {
            console.debug('MuBridge fetch inspect skipped');
          }
        }
        return origFetch.apply(this, args);
      };
    })();
  ''';

  WebViewController? _controller;
  PlatformCookieService? _cookieService;
  _WebViewLoadState _loadState = const _PreparingWebView();
  String? _capturedToken;
  String? _capturedClientId;
  int? _capturedExpiryMs;
  int _loadEpoch = 0;

  PlatformCookieService get _requireCookieService {
    if (_cookieService case final service?) {
      return service;
    }
    throw StateError(
      'SpotifyLoginWebView PlatformCookieService not initialized',
    );
  }

  WebViewController get _requireController {
    if (_controller case final controller?) {
      return controller;
    }
    throw StateError('SpotifyLoginWebView WebViewController not initialized');
  }

  @override
  void initState() {
    super.initState();

    _cookieService = switch (widget.cookieService) {
      final provided? => provided,
      null => PlatformCookieService(),
    };

    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel(
        'MuBridge',
        onMessageReceived: _onJsBridgeMessage,
      )
      ..setOnConsoleMessage(_onConsoleMessage)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: _onNavigationRequest,
          onProgress: _onProgressChanged,
          onPageStarted: _onPageStarted,
          onPageFinished: _onPageFinished,
          onUrlChange: _onUrlChanged,
          onWebResourceError: _onWebResourceError,
        ),
      );

    _controller = controller;
    unawaited(_prepareAndLoadLoginPage(controller, resetCookies: true));
  }

  void _onConsoleMessage(JavaScriptConsoleMessage consoleMessage) {
    // Log diagnostic source/level only without echoing tokens or PII.
    final levelName = switch (consoleMessage.level) {
      JavaScriptLogLevel.error => 'ERROR',
      JavaScriptLogLevel.warning => 'WARN',
      JavaScriptLogLevel.debug => 'DEBUG',
      JavaScriptLogLevel.log => 'LOG',
      JavaScriptLogLevel.info => 'INFO',
    };
    if (consoleMessage.level == JavaScriptLogLevel.error ||
        consoleMessage.level == JavaScriptLogLevel.warning) {
      final sanitized = consoleMessage.message.length > 180
          ? '${consoleMessage.message.substring(0, 180)}...'
          : consoleMessage.message;
      dev.log(
        'WebView[$levelName]: $sanitized',
        name: 'AuthWebView',
      );
    }
  }

  NavigationDecision _onNavigationRequest(NavigationRequest request) {
    if (_loadState is _SessionCaptured) {
      return NavigationDecision.prevent;
    }

    final uri = Uri.tryParse(request.url);
    if (uri == null) {
      return NavigationDecision.prevent;
    }

    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'http') {
      // Prevent `spotify://`, `intent://`, or `market://` deep links on mobile
      // `open.spotify.com` from leaving Musify_MU or showing an unknown-scheme
      // error page; check if `sp_dc` has already been issued.
      unawaited(_checkAndCompleteFromCookies());
      return NavigationDecision.prevent;
    }

    if (SpotifyLoginWebView.isPostLoginDestinationUrl(request.url)) {
      unawaited(_checkForLoginRedirect(request.url));
    }

    return NavigationDecision.navigate;
  }

  void _onProgressChanged(int progress) {
    if (!mounted || _loadState is _SessionCaptured) {
      return;
    }
    final bounded = progress < 0
        ? 0
        : (progress > 100 ? 100 : progress);

    switch (_loadState) {
      case _PreparingWebView():
      case _MainFrameLoadFailed():
      case _SessionCaptured():
        return;
      case _LoadingInitialPage():
        setState(() {
          if (bounded >= 65) {
            _loadState = _ShowingInteractivePage(progress: bounded);
          } else {
            _loadState = _LoadingInitialPage(progress: bounded);
          }
        });
      case _ShowingInteractivePage():
        setState(() {
          _loadState = _ShowingInteractivePage(progress: bounded);
        });
    }
  }

  void _onPageStarted(String url) {
    if (!mounted || _loadState is _SessionCaptured) {
      return;
    }
    switch (_loadState) {
      case _PreparingWebView():
      case _MainFrameLoadFailed():
        setState(() {
          _loadState = const _LoadingInitialPage(progress: 10);
        });
      case _LoadingInitialPage():
        break;
      case _ShowingInteractivePage():
        setState(() {
          _loadState = const _ShowingInteractivePage(progress: 15);
        });
      case _SessionCaptured():
        return;
    }

    // Never tamper with `window.fetch` on `accounts.spotify.com` or
    // `challenge.spotifycdn.com`; scope interception strictly to WebPlayer.
    if (SpotifyLoginWebView.isSpotifyWebPlayerUrl(url)) {
      unawaited(_runJsSafely(_fetchInterceptorJs));
      unawaited(_checkForLoginRedirect(url));
    }
  }

  void _onPageFinished(String url) {
    if (!mounted || _loadState is _SessionCaptured) {
      return;
    }
    if (_loadState is! _MainFrameLoadFailed) {
      setState(() {
        _loadState = const _ShowingInteractivePage(progress: 100);
      });
    }

    if (SpotifyLoginWebView.isSpotifyWebPlayerUrl(url)) {
      unawaited(_runJsSafely(_fetchInterceptorJs));
    }
    if (SpotifyLoginWebView.isPostLoginDestinationUrl(url)) {
      unawaited(_checkForLoginRedirect(url));
    }
  }

  void _onUrlChanged(UrlChange change) {
    final url = change.url;
    if (url == null || _loadState is _SessionCaptured) {
      return;
    }
    if (SpotifyLoginWebView.isPostLoginDestinationUrl(url)) {
      unawaited(_checkForLoginRedirect(url));
    }
  }

  void _onWebResourceError(WebResourceError error) {
    if (!mounted || _loadState is _SessionCaptured) {
      return;
    }
    if (error.isForMainFrame != true) {
      return;
    }
    final failingUrl = error.url;
    if (failingUrl != null) {
      final parsed = Uri.tryParse(failingUrl);
      if (parsed != null &&
          parsed.scheme.toLowerCase() != 'https' &&
          parsed.scheme.toLowerCase() != 'http') {
        return;
      }
      if (SpotifyLoginWebView.isPostLoginDestinationUrl(failingUrl)) {
        unawaited(_checkAndCompleteFromCookies());
        return;
      }
    }

    dev.log(
      'SpotifyLoginWebView: main-frame load error '
      '(code=${error.errorCode}, type=${error.errorType}): ${error.description}',
      name: 'AuthWebView',
    );
    setState(() {
      _loadState = const _MainFrameLoadFailed(
        message:
            'Could not load Spotify sign-in. Check your internet connection and try again.',
      );
    });
  }

  Future<void> _prepareAndLoadLoginPage(
    WebViewController controller, {
    required bool resetCookies,
  }) async {
    final epoch = _loadEpoch + 1;
    _loadEpoch = epoch;

    if (mounted) {
      setState(() {
        _loadState = const _PreparingWebView();
      });
    }

    if (resetCookies) {
      try {
        await _requireCookieService.clearWebSession();
      } on PlatformException catch (error, stackTrace) {
        dev.log(
          'SpotifyLoginWebView: native clearWebSession failed: $error',
          name: 'AuthWebView',
          error: error,
          stackTrace: stackTrace,
        );
      }

      try {
        await WebViewCookieManager().clearCookies();
      } on Object catch (error, stackTrace) {
        dev.log(
          'SpotifyLoginWebView: WebViewCookieManager.clearCookies failed: $error',
          name: 'AuthWebView',
          error: error,
          stackTrace: stackTrace,
        );
      }

      try {
        await controller.clearCache();
        await controller.clearLocalStorage();
      } on Object catch (error, stackTrace) {
        dev.log(
          'SpotifyLoginWebView: WebView cache/storage clear failed: $error',
          name: 'AuthWebView',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    if (!mounted || epoch != _loadEpoch) {
      return;
    }

    await _configureAndroidWebViewCapabilities(controller);

    if (!mounted || epoch != _loadEpoch) {
      return;
    }

    try {
      final rawUa = await controller.getUserAgent();
      final normalizedUa =
          SpotifyLoginWebView.normalizeMobileBrowserUserAgent(rawUa);
      if (normalizedUa != null && normalizedUa != rawUa) {
        await controller.setUserAgent(normalizedUa);
      }
    } on Object catch (error, stackTrace) {
      dev.log(
        'SpotifyLoginWebView: User-Agent normalization skipped: $error',
        name: 'AuthWebView',
        error: error,
        stackTrace: stackTrace,
      );
    }

    if (!mounted || epoch != _loadEpoch) {
      return;
    }

    setState(() {
      _loadState = const _LoadingInitialPage(progress: 5);
    });

    try {
      await controller.loadRequest(Uri.parse(SpotifyLoginWebView.loginUrl));
    } on Object catch (error, stackTrace) {
      dev.log(
        'SpotifyLoginWebView: loadRequest failed: $error',
        name: 'AuthWebView',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted && epoch == _loadEpoch && _loadState is! _SessionCaptured) {
        setState(() {
          _loadState = const _MainFrameLoadFailed(
            message:
                'Could not start Spotify sign-in. Please try again.',
          );
        });
      }
    }
  }

  Future<void> _configureAndroidWebViewCapabilities(
    WebViewController controller,
  ) async {
    final platformController = controller.platform;
    if (platformController is! AndroidWebViewController) {
      return;
    }

    try {
      await platformController.setUseWideViewPort(true);
    } on Object catch (error, stackTrace) {
      dev.log(
        'SpotifyLoginWebView: setUseWideViewPort failed: $error',
        name: 'AuthWebView',
        error: error,
        stackTrace: stackTrace,
      );
    }

    try {
      final androidCookieManager = WebViewCookieManager().platform;
      if (androidCookieManager is AndroidWebViewCookieManager) {
        await androidCookieManager.setAcceptThirdPartyCookies(
          platformController,
          true,
        );
      }
    } on Object catch (error, stackTrace) {
      dev.log(
        'SpotifyLoginWebView: setAcceptThirdPartyCookies failed: $error',
        name: 'AuthWebView',
        error: error,
        stackTrace: stackTrace,
      );
    }

    try {
      await _requireCookieService.configureLoginWebView(
        platformController.webViewIdentifier,
      );
    } on Object catch (error, stackTrace) {
      dev.log(
        'SpotifyLoginWebView: native configureLoginWebView failed: $error',
        name: 'AuthWebView',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _runJsSafely(String script) async {
    if (!mounted || _loadState is _SessionCaptured) {
      return;
    }
    try {
      await _requireController.runJavaScript(script);
    } on Object catch (error, stackTrace) {
      dev.log(
        'SpotifyLoginWebView: runJavaScript failed: $error',
        name: 'AuthWebView',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _onJsBridgeMessage(JavaScriptMessage message) {
    if (_loadState is _SessionCaptured) {
      return;
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(message.message);
    } on FormatException catch (error, stackTrace) {
      dev.log(
        'SpotifyLoginWebView: invalid JS bridge JSON: $error',
        name: 'AuthWebView',
        error: error,
        stackTrace: stackTrace,
      );
      return;
    }

    if (decoded is! Map<String, Object?>) {
      return;
    }

    final type = decoded['type'];
    if (type == 'token') {
      final rawValue = decoded['value'];
      if (rawValue is String && rawValue.trim().isNotEmpty) {
        _capturedToken = rawValue.trim();
        unawaited(_checkAndCompleteFromCookies());
      }
      return;
    }

    if (type == 'session') {
      final isAnonymous = decoded['isAnonymous'];
      if (isAnonymous == true) {
        return;
      }

      final rawToken = decoded['token'];
      if (rawToken is String && rawToken.trim().isNotEmpty) {
        _capturedToken = rawToken.trim();
      }

      final rawClientId = decoded['clientId'];
      if (rawClientId is String && rawClientId.trim().isNotEmpty) {
        _capturedClientId = rawClientId.trim();
      }

      final rawExpiry = decoded['accessTokenExpirationTimestampMs'];
      if (rawExpiry is int && rawExpiry > 0) {
        _capturedExpiryMs = rawExpiry;
      }

      unawaited(_checkAndCompleteFromCookies());
    }
  }

  Future<void> _checkForLoginRedirect(String url) async {
    if (_loadState is _SessionCaptured) {
      return;
    }
    if (!SpotifyLoginWebView.isPostLoginDestinationUrl(url)) {
      return;
    }
    await _checkAndCompleteFromCookies();
  }

  Future<void> _checkAndCompleteFromCookies() async {
    if (!mounted || _loadState is _SessionCaptured) {
      return;
    }

    final spDc = await _extractSpDcCookie();
    if (!mounted || _loadState is _SessionCaptured || spDc == null) {
      return;
    }

    setState(() {
      _loadState = const _SessionCaptured();
    });

    final tokenToDeliver = switch (_capturedToken) {
      final String captured when captured.isNotEmpty => captured,
      _ => '',
    };

    widget.onLoginSuccess(
      spDc,
      tokenToDeliver,
      clientId: _capturedClientId,
      accessTokenExpiryMs: _capturedExpiryMs,
    );
  }

  Future<String?> _extractSpDcCookie() async {
    try {
      final openCookies = await _requireCookieService
          .getCookies('https://open.spotify.com');
      final fromOpen = SpotifyLoginWebView.extractSpDcCookie(openCookies);
      if (fromOpen != null) {
        return fromOpen;
      }

      final accountCookies = await _requireCookieService
          .getCookies('https://accounts.spotify.com');
      final fromAccounts =
          SpotifyLoginWebView.extractSpDcCookie(accountCookies);
      if (fromAccounts != null) {
        return fromAccounts;
      }

      if (!mounted) {
        return null;
      }

      final rawCookies = await _requireController
          .runJavaScriptReturningResult('document.cookie');
      if (rawCookies is String) {
        return SpotifyLoginWebView.extractSpDcCookie(
          rawCookies.replaceAll('"', ''),
        );
      }
    } on Object catch (error, stackTrace) {
      dev.log(
        'SpotifyLoginWebView: failed extracting sp_dc cookie: $error',
        name: 'AuthWebView',
        error: error,
        stackTrace: stackTrace,
      );
    }
    return null;
  }

  void _handleRetry() {
    if (_controller case final controller?) {
      unawaited(_prepareAndLoadLoginPage(controller, resetCookies: false));
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _requireController;
    final state = _loadState;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          widget.onCancel();
        }
      },
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8.0, 8.0, 8.0, 0.0),
            child: Row(
              children: [
                IconButton(
                  key: const ValueKey<String>('spotify_login_webview_close'),
                  constraints: const BoxConstraints(
                    minWidth: 48.0,
                    minHeight: 48.0,
                  ),
                  onPressed: widget.onCancel,
                  tooltip: 'Close',
                  icon: const Icon(
                    Icons.close,
                    color: Color(0xFFB3B3B3),
                    size: 22.0,
                  ),
                ),
                Expanded(
                  child: Text(
                    widget.title,
                    style: const TextStyle(
                      color: Color(0xFFFFFFFF),
                      fontSize: 15.0,
                      fontWeight: FontWeight.w600,
                    ),
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 48.0),
              ],
            ),
          ),
          Expanded(
            child: Container(
              margin: const EdgeInsets.fromLTRB(12.0, 8.0, 12.0, 12.0),
              decoration: BoxDecoration(
                color: const Color(0xFF121212),
                borderRadius: BorderRadius.circular(12.0),
                border: Border.all(
                  color: const Color(0x14FFFFFF),
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                children: [
                  WebViewWidget(controller: controller),
                  switch (state) {
                    _PreparingWebView() || _LoadingInitialPage() =>
                      const ColoredBox(
                        color: Color(0xFF121212),
                        child: Center(
                          child: CircularProgressIndicator(
                            key: ValueKey<String>(
                              'spotify_login_webview_initial_loader',
                            ),
                            color: Color(0xFF1ED760),
                            strokeWidth: 2.5,
                          ),
                        ),
                      ),
                    _ShowingInteractivePage(:final progress) => progress < 100
                        ? Align(
                            alignment: Alignment.topCenter,
                            child: LinearProgressIndicator(
                              key: const ValueKey<String>(
                                'spotify_login_webview_progress',
                              ),
                              value: progress > 0 ? progress / 100.0 : null,
                              minHeight: 2.0,
                              backgroundColor: const Color(0x00000000),
                              color: const Color(0xFF1ED760),
                            ),
                          )
                        : const SizedBox.shrink(),
                    _MainFrameLoadFailed(:final message) => _WebViewErrorSurface(
                        message: message,
                        onRetry: _handleRetry,
                      ),
                    _SessionCaptured() => const ColoredBox(
                        color: Color(0xFF121212),
                        child: Center(
                          child: CircularProgressIndicator(
                            color: Color(0xFF1ED760),
                            strokeWidth: 2.5,
                          ),
                        ),
                      ),
                  },
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _WebViewErrorSurface extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;

  const _WebViewErrorSurface({
    required this.message,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: const Color(0xFF121212),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.wifi_off_rounded,
                color: Color(0xFFB3B3B3),
                size: 40.0,
              ),
              const SizedBox(height: 16.0),
              Text(
                message,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Color(0xFFB3B3B3),
                  fontSize: 14.0,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 20.0),
              SizedBox(
                height: 48.0,
                child: OutlinedButton(
                  key: const ValueKey<String>('spotify_login_webview_retry'),
                  onPressed: onRetry,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFFFFFFF),
                    side: const BorderSide(color: Color(0x33FFFFFF)),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8.0),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 24.0),
                  ),
                  child: const Text(
                    'Try again',
                    style: TextStyle(
                      fontSize: 14.0,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
