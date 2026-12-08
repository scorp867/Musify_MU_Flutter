import 'dart:developer' as dev;

import 'package:musify_mu/core/audio/native_playback_session_bridge.dart';
import 'package:musify_mu/core/cache/app_cache_manager.dart';
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool.dart';
import 'package:musify_mu/core/network/spotify/auth/platform_cookie_service.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_store.dart';
import 'package:musify_mu/features/auth/data/account_vault_repository.dart';
import 'package:musify_mu/features/auth/domain/entities/session_end_reason.dart';
import 'package:musify_mu/features/auth/domain/interfaces/session_teardown_service.dart';

/// Deterministic session teardown orchestrator executed on Logout, Account
/// Switch, Add Account handoff, and Permanent Auth Revocation.
///
/// Enforces a strict, race-free ordering across playback, Connect, network,
/// active token storage, runtime profile, WebView cookies/WebStorage, native
/// C++ caches, Kodiak/Dart in-memory caches, per-user disk cache, and
/// encrypted multi-account storage:
///
/// 1. Tear down Spotify Connect session FIRST (Mobius, NSD, RemoteVolume,
///    gateway, `DevicePickerSortingDatabase`, and detaching Connect's remote
///    mirrored playback state so `ContextPlayerImpl` returns to `kLocal`).
/// 2. Stop active local playback & clear queue state (guaranteed `kLocal` so
///    outgoing tracks cannot re-emit from remote mirrored teardown).
/// 3. Cancel queued & in-flight user-scoped HTTP requests.
/// 4. Clear active `SpotifyTokenStore` keys silently (`notify: false`) BEFORE
///    resetting `RuntimeContext` so `NativePlaybackSessionBridge` can never
///    re-push outgoing credentials.
/// 5. Reset `RuntimeContext` profile (`country` -> `'US'`, `catalogue` -> `'free'`).
/// 6. Clear WebView cookies & `WebStorage` via `PlatformCookieService`.
/// 7. Reset native C++ user caches (`musify_reset_user_caches`) and clear
///    native `AuthSessionStore` (FIFO-serialized after step 5).
/// 8. Flush Dart in-memory caches (`DataPool`, `PlaylistRepositoryImpl`,
///    `ColorLyricsRepositoryImpl`).
/// 9. Unpin `AppCacheManager` (`clearUser()`, bumping generation).
/// 10. Apply [SessionEndReason] policy:
///     - `userInitiatedLogout` / `permanentAuthFailure`: remove ONLY
///       `outgoingUserId` from `AccountVaultRepository` and purge ONLY
///       `cache/v2/{outgoingUserId}` (keeping all other saved accounts intact).
///     - `accountSwitching` / `addingAccount`: preserve `outgoingUserId` in
///       both `AccountVaultRepository` and disk cache.
///
/// Device/local-scoped persistence (`AppDatabase`, `VaultDatabase`,
/// `DeviceIdentityService`, `SpotifyTotp`, `ModePersistence`) is NEVER wiped.
class SessionTeardownOrchestrator implements SessionTeardownService {
  final PlatformCookieService _cookieService;
  final SpotifyTokenStore _tokenStore;
  final AccountVaultRepository _accountVault;
  final AppCacheManager _cacheManager;
  final RuntimeContext _runtimeContext;
  final DataPool _dataPool;
  final NativePlaybackSessionBridge _nativePlaybackSessionBridge;
  final void Function() _clearPendingNetworkRequests;
  final Future<void> Function()? _stopPlaybackAndClearQueue;
  final Future<void> Function()? _teardownConnectSession;
  final void Function()? _clearPlaylistMemoryCache;
  final void Function()? _clearLyricsCache;
  final void Function()? _clearUserProfileCache;

  const SessionTeardownOrchestrator({
    required PlatformCookieService cookieService,
    required SpotifyTokenStore tokenStore,
    required AccountVaultRepository accountVault,
    required AppCacheManager cacheManager,
    required RuntimeContext runtimeContext,
    required DataPool dataPool,
    required NativePlaybackSessionBridge nativePlaybackSessionBridge,
    required void Function() clearPendingNetworkRequests,
    Future<void> Function()? stopPlaybackAndClearQueue,
    Future<void> Function()? teardownConnectSession,
    void Function()? clearPlaylistMemoryCache,
    void Function()? clearLyricsCache,
    void Function()? clearUserProfileCache,
  })  : _cookieService = cookieService,
        _tokenStore = tokenStore,
        _accountVault = accountVault,
        _cacheManager = cacheManager,
        _runtimeContext = runtimeContext,
        _dataPool = dataPool,
        _nativePlaybackSessionBridge = nativePlaybackSessionBridge,
        _clearPendingNetworkRequests = clearPendingNetworkRequests,
        _stopPlaybackAndClearQueue = stopPlaybackAndClearQueue,
        _teardownConnectSession = teardownConnectSession,
        _clearPlaylistMemoryCache = clearPlaylistMemoryCache,
        _clearLyricsCache = clearLyricsCache,
        _clearUserProfileCache = clearUserProfileCache;

  @override
  Future<void> clearWebSessionOnly() async {
    await _runStep('clearWebSessionOnly', _cookieService.clearWebSession);
  }

  @override
  Future<void> teardown({
    required SessionEndReason reason,
    required String? outgoingUserId,
  }) async {
    dev.log(
      'SessionTeardownOrchestrator: starting teardown '
      '(reason=${reason.name}, outgoingUserId=$outgoingUserId)',
      name: 'Auth',
    );

    // 1. Tear down Spotify Connect session FIRST so ConnectSubsystem::stop()
    //    detaches remote mirrored state (returning ContextPlayerImpl to kLocal)
    //    and wipes DevicePickerSortingDatabase before local playback stop.
    if (_teardownConnectSession case final teardownConnect?) {
      await _runStep('teardownConnectSession', teardownConnect);
    }

    // 2. Stop active local playback and clear queue UI state (now guaranteed
    //    kLocal so outgoing tracks/queue cannot be re-emitted).
    if (_stopPlaybackAndClearQueue case final stopPlayback?) {
      await _runStep('stopPlaybackAndClearQueue', stopPlayback);
    }

    // 3. Cancel queued & in-flight user-scoped network requests.
    _runSyncStep('clearPendingNetworkRequests', _clearPendingNetworkRequests);

    // 4. Clear active token store silently BEFORE resetting RuntimeContext so
    //    no listener can observe half-cleared credentials and re-push them.
    await _runStep(
      'clearActiveSessionTokens',
      () => _tokenStore.clearActiveSession(notify: false),
    );

    // 5. Reset RuntimeContext country/catalogue back to neutral defaults.
    _runSyncStep('resetRuntimeContextProfile', _runtimeContext.resetProfile);

    // 6. Clear Android WebView cookies & WebStorage so next login prompts fresh.
    await _runStep('clearWebSession', _cookieService.clearWebSession);

    // 7. Reset C++ user-scoped playback/DRM/metadata caches & clear native auth.
    await _runStep(
      'resetNativeUserCaches',
      _nativePlaybackSessionBridge.resetUserCaches,
    );
    await _runStep(
      'clearNativeAuthSession',
      _nativePlaybackSessionBridge.clearNativeAuthSession,
    );

    // 8. Flush Dart in-memory user-scoped caches.
    _runSyncStep('resetDataPool', _dataPool.resetForUserChange);
    if (_clearPlaylistMemoryCache case final clearPlaylists?) {
      _runSyncStep('clearPlaylistMemoryCache', clearPlaylists);
    }
    if (_clearLyricsCache case final clearLyrics?) {
      _runSyncStep('clearLyricsCache', clearLyrics);
    }
    if (_clearUserProfileCache case final clearUserProfiles?) {
      _runSyncStep('clearUserProfileCache', clearUserProfiles);
    }

    // 9. Unpin AppCacheManager & bump generation for all feature caches.
    _runSyncStep('clearCacheManagerUser', _cacheManager.clearUser);

    // 10. Exhaustive vault & per-user disk cache policy by SessionEndReason.
    switch (reason) {
      case SessionEndReason.userInitiatedLogout:
      case SessionEndReason.permanentAuthFailure:
        if (outgoingUserId case final userId? when userId.trim().isNotEmpty) {
          final normalizedId = userId.trim();
          await _runStep(
            'removeOutgoingAccountFromVault',
            () => _accountVault.removeAccount(normalizedId),
          );
          await _runStep(
            'purgeOutgoingUserDiskCache',
            () => _cacheManager.purgeUser(normalizedId),
          );
          await _runStep(
            'purgeOutgoingUserDownloads',
            () => _nativePlaybackSessionBridge.purgeUserDownloads(normalizedId),
          );
        }
      case SessionEndReason.accountSwitching:
      case SessionEndReason.addingAccount:
        // Intentionally preserve outgoing account in AccountVaultRepository,
        // keep cache/v2/{outgoingUserId}, and preserve native offline download
        // pins intact for instant switch-back.
        break;
    }

    dev.log(
      'SessionTeardownOrchestrator: teardown complete '
      '(reason=${reason.name}, outgoingUserId=$outgoingUserId)',
      name: 'Auth',
    );
  }

  @override
  Future<void> purgeUserDiskCache(String userId) async {
    final trimmed = userId.trim();
    if (trimmed.isEmpty) {
      return;
    }
    await _runStep(
      'purgeUserDiskCache($trimmed)',
      () => _cacheManager.purgeUser(trimmed),
    );
    await _runStep(
      'purgeUserDownloads($trimmed)',
      () => _nativePlaybackSessionBridge.purgeUserDownloads(trimmed),
    );
  }

  Future<void> _runStep(
    String stepName,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } on Object catch (error, stackTrace) {
      dev.log(
        'SessionTeardownOrchestrator: step "$stepName" failed: $error',
        name: 'Auth',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _runSyncStep(String stepName, void Function() action) {
    try {
      action();
    } on Object catch (error, stackTrace) {
      dev.log(
        'SessionTeardownOrchestrator: step "$stepName" failed: $error',
        name: 'Auth',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}
