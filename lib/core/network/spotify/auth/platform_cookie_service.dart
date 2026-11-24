import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

/// Injectable platform bridge wrapping Android's `com.musify.mu/cookies`
/// [MethodChannel] (`MainActivity.kt`).
///
/// Provides access to HttpOnly WebView cookies (`getCookies`), deterministic
/// full WebView session clearing (`clearWebSession`: `CookieManager.removeAllCookies`
/// + `flush` + `WebStorage.deleteAllData`), and native Android `WebView`
/// login configuration (`configureLoginWebView`: third-party cookies, DOM
/// storage, responsive viewport, and single-window challenge navigation).
///
/// On non-Android platforms (including host unit tests unless overridden via
/// [isAndroidProvider]), calls degrade cleanly via explicit platform checks
/// without swallowing Android platform exceptions.
class PlatformCookieService {
  static const String channelName = 'com.musify.mu/cookies';

  final MethodChannel _channel;
  final bool Function() _isAndroidProvider;

  PlatformCookieService({
    MethodChannel? channel,
    bool Function()? isAndroidProvider,
  })  : _channel = switch (channel) {
          final provided? => provided,
          null => const MethodChannel(channelName),
        },
        _isAndroidProvider = switch (isAndroidProvider) {
          final provided? => provided,
          null => _defaultIsAndroid,
        };

  static bool _defaultIsAndroid() => !kIsWeb && Platform.isAndroid;

  /// Reads all cookies (including `HttpOnly` cookies such as `sp_dc`) for [url]
  /// from Android's native `CookieManager`.
  ///
  /// Returns `null` on non-Android platforms or when no cookies exist for [url].
  /// Throws [ArgumentError] if [url] is empty, and propagates any
  /// [PlatformException] raised by the Android bridge.
  Future<String?> getCookies(String url) async {
    if (url.trim().isEmpty) {
      throw ArgumentError.value(url, 'url', 'URL must not be empty');
    }
    if (!_isAndroidProvider()) {
      return null;
    }
    return _channel.invokeMethod<String>('getCookies', url);
  }

  /// Deterministically clears all WebView cookies (and flushes them to disk)
  /// along with all `WebStorage` data on Android.
  ///
  /// Resolves only after Android's `CookieManager.removeAllCookies` callback
  /// completes `flush()` and `WebStorage.deleteAllData()`. No-op on non-Android
  /// platforms; propagates any [PlatformException] raised on Android.
  Future<void> clearWebSession() async {
    if (!_isAndroidProvider()) {
      return;
    }
    await _channel.invokeMethod<bool>('clearWebSession');
  }

  /// Configures the underlying native Android `WebView` identified by
  /// [webViewIdentifier] (`AndroidWebViewController.webViewIdentifier`) for
  /// Spotify authentication and interactive challenge completion:
  /// - Enables first-party and third-party cookies (`CookieManager`).
  /// - Enables `domStorageEnabled`, `useWideViewPort`, and `loadWithOverviewMode`.
  /// - Disables `supportMultipleWindows` so popup/challenge navigations render
  ///   inside the visible WebView instead of dropping silently.
  ///
  /// Returns `false` on non-Android platforms or if the WebView instance is not
  /// attached yet. Throws [ArgumentError] if [webViewIdentifier] is negative.
  Future<bool> configureLoginWebView(int webViewIdentifier) async {
    if (webViewIdentifier < 0) {
      throw ArgumentError.value(
        webViewIdentifier,
        'webViewIdentifier',
        'webViewIdentifier must be non-negative',
      );
    }
    if (!_isAndroidProvider()) {
      return false;
    }
    final configured = await _channel.invokeMethod<bool>(
      'configureLoginWebView',
      <String, Object>{'webViewId': webViewIdentifier},
    );
    return switch (configured) {
      final bool value => value,
      null => false,
    };
  }
}
