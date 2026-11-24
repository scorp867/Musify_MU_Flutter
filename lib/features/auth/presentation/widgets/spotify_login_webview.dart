import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:musify_mu/core/network/spotify/auth/platform_cookie_service.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// Inline WebView that loads Spotify's login page.
///
/// Deterministically clears Android `CookieManager` + `WebStorage` + WebView
/// cache/localStorage BEFORE loading `accounts.spotify.com` so Add Account and
/// post-Logout logins never auto-relog a previous account.
///
/// Captures the `sp_dc` cookie and Bearer token (from both `fetch` headers and
/// `/api/token` JSON payloads) after successful login.
class SpotifyLoginWebView extends StatefulWidget {
  /// Called when both `sp_dc` cookie and Bearer token have been captured.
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

  /// Injectable cookie service for clearing/reading native Android WebView
  /// cookies. Defaults to [PlatformCookieService].
  final PlatformCookieService? cookieService;

  const SpotifyLoginWebView({
    super.key,
    required this.onLoginSuccess,
    required this.onCancel,
    this.title = 'Connect to Spotify',
    this.cookieService,
  });

  @override
  State<SpotifyLoginWebView> createState() => _SpotifyLoginWebViewState();
}

class _SpotifyLoginWebViewState extends State<SpotifyLoginWebView> {
  static const String _loginUrl =
      'https://accounts.spotify.com/en/login?continue=https://open.spotify.com/';

  /// JS fetch interceptor — captures the first Bearer token from network calls.
  static const String _fetchInterceptorJs = '''
    (function() {
      if (window._muIntercept) return;
      window._muIntercept = true;
      window._muTokenSent = false;

      const origFetch = window.fetch;
      window.fetch = async function(...args) {
        try {
          if (!window._muTokenSent) {
            const opts = args[1] || {};
            let token = null;

            const check = (h) => {
              if (!h) return;
              if (h instanceof Headers) {
                token = h.get('Authorization');
              } else if (typeof h === 'object') {
                for (const k of Object.keys(h)) {
                  if (k.toLowerCase() === 'authorization') token = h[k];
                }
              }
            };

            check(opts.headers);
            if (!token && args[0] instanceof Request) {
              check(args[0].headers);
            }

            if (token && token.startsWith('Bearer ') && !window._muTokenSent) {
              window._muTokenSent = true;
              MuBridge.postMessage(JSON.stringify({
                type: 'token',
                value: token.substring(7),
              }));
            }
          }
        } catch (_) {}
        return origFetch.apply(this, args);
      };
    })();
  ''';

  WebViewController? _controller;
  PlatformCookieService? _cookieService;
  bool _isLoading = true;
  String? _capturedSpDc;
  String? _capturedToken;
  String? _capturedClientId;
  int? _capturedExpiryMs;
  bool _loginCompleted = false;

  PlatformCookieService get _requireCookieService {
    if (_cookieService case final service?) {
      return service;
    }
    throw StateError('SpotifyLoginWebView PlatformCookieService not initialized');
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
      ..setUserAgent(
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
        'AppleWebKit/537.36 (KHTML, like Gecko) '
        'Chrome/146.0.0.0 Safari/537.36',
      )
      ..addJavaScriptChannel(
        'MuBridge',
        onMessageReceived: _onJsBridgeMessage,
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (_) {
            if (mounted) {
              setState(() => _isLoading = true);
            }
            unawaited(_runJsSafely(_fetchInterceptorJs));
          },
          onPageFinished: (url) {
            if (mounted) {
              setState(() => _isLoading = false);
            }
            unawaited(_runJsSafely(_fetchInterceptorJs));
            unawaited(_checkForLoginRedirect(url));
          },
        ),
      );

    _controller = controller;
    unawaited(_prepareAndLoadLoginPage(controller));
  }

  Future<void> _prepareAndLoadLoginPage(WebViewController controller) async {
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

    if (!mounted) {
      return;
    }

    await controller.loadRequest(Uri.parse(_loginUrl));
  }

  Future<void> _runJsSafely(String script) async {
    if (!mounted) {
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
    if (_loginCompleted) {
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
      if (rawValue is String && rawValue.isNotEmpty) {
        _capturedToken = rawValue;
        _tryComplete();
      }
      return;
    }

    if (type == 'session') {
      final isAnonymous = decoded['isAnonymous'];
      if (isAnonymous == true) {
        return;
      }

      final rawToken = decoded['token'];
      if (rawToken is String && rawToken.isNotEmpty) {
        _capturedToken = rawToken;
      }

      final rawClientId = decoded['clientId'];
      if (rawClientId is String && rawClientId.isNotEmpty) {
        _capturedClientId = rawClientId;
      }

      final rawExpiry = decoded['accessTokenExpirationTimestampMs'];
      if (rawExpiry is int && rawExpiry > 0) {
        _capturedExpiryMs = rawExpiry;
      }

      _tryComplete();
    }
  }

  /// Detects when Spotify redirects to `open.spotify.com` after login, extracts
  /// the HttpOnly `sp_dc` cookie from Android's `CookieManager`, and queries
  /// `/api/token` for an authenticated Bearer token.
  Future<void> _checkForLoginRedirect(String url) async {
    if (_loginCompleted) {
      return;
    }
    if (!url.startsWith('https://open.spotify.com')) {
      return;
    }

    await _extractSpDcCookie();
    if (!mounted || _loginCompleted) {
      return;
    }

    await _runJsSafely('''
      (function() {
        var xhr = new XMLHttpRequest();
        xhr.open('GET', 'https://open.spotify.com/api/token?reason=init&productType=web-player', true);
        xhr.withCredentials = true;
        xhr.onload = function() {
          if (xhr.status === 200) {
            try {
              var data = JSON.parse(xhr.responseText);
              MuBridge.postMessage(JSON.stringify({
                type: 'session',
                token: data.accessToken || '',
                clientId: data.clientId || '',
                accessTokenExpirationTimestampMs:
                    typeof data.accessTokenExpirationTimestampMs === 'number'
                        ? data.accessTokenExpirationTimestampMs
                        : null,
                isAnonymous: Boolean(data.isAnonymous),
              }));
            } catch(e) {}
          }
        };
        xhr.send();
      })();
    ''');
  }

  Future<void> _extractSpDcCookie() async {
    try {
      final cookieStr = await _requireCookieService
          .getCookies('https://open.spotify.com');
      if (!mounted) {
        return;
      }
      if (cookieStr != null && _parseAndStoreSpDc(cookieStr)) {
        return;
      }

      final rawCookies = await _requireController
          .runJavaScriptReturningResult('document.cookie');
      if (!mounted) {
        return;
      }
      if (rawCookies is String) {
        _parseAndStoreSpDc(rawCookies.replaceAll('"', ''));
      }
    } on Object catch (error, stackTrace) {
      dev.log(
        'SpotifyLoginWebView: failed extracting sp_dc cookie: $error',
        name: 'AuthWebView',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  bool _parseAndStoreSpDc(String cookieHeader) {
    for (final part in cookieHeader.split(';')) {
      final trimmed = part.trim();
      if (trimmed.startsWith('sp_dc=')) {
        final value = trimmed.substring(6);
        if (value.isNotEmpty && value.length > 10) {
          _capturedSpDc = 'sp_dc=$value';
          _tryComplete();
          return true;
        }
      }
    }
    return false;
  }

  void _tryComplete() {
    if (_loginCompleted) {
      return;
    }

    if ((_capturedSpDc, _capturedToken) case (final spDc?, final token?)) {
      _loginCompleted = true;
      widget.onLoginSuccess(
        spDc,
        token,
        clientId: _capturedClientId,
        accessTokenExpiryMs: _capturedExpiryMs,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _requireController;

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
                color: const Color(0xFF1A1A1A),
                borderRadius: BorderRadius.circular(12.0),
                border: Border.all(
                  color: const Color(0x14FFFFFF),
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                children: [
                  WebViewWidget(controller: controller),
                  if (_isLoading)
                    const Center(
                      child: CircularProgressIndicator(
                        color: Color(0xFF1ED760),
                        strokeWidth: 2.5,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
