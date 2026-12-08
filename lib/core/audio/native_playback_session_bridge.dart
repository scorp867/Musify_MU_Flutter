import 'dart:async';
import 'dart:developer' as dev;
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show immutable, visibleForTesting;
import 'package:path_provider/path_provider.dart';

import '../config/runtime_context.dart';
import '../kodiak/dataloader/data_pool.dart';
import '../kodiak/dataloader/data_pool_impl.dart';
import '../network/auth/token_refresh_mutex.dart';
import '../network/spotify/auth/auth_session_provider.dart';
import '../network/spotify/auth/spotify_token_store.dart';
import '../../features/settings/domain/entities/audio_quality_settings.dart';
import 'musify_ffi_bindings.dart';

/// Structured native auth refresh reason codes posted on `auth_refresh_port_`
/// by C++ `AuthSessionStore::requestTokenRefreshAndWait` (`#47 §1`, `#57`).
enum NativeAuthRefreshReason {
  /// Standard HTTP 401 access token rejection (`1`).
  accessToken401(1),

  /// `client-token-error` response header requiring forced client-token refresh (`2`).
  clientTokenError(2),

  /// Dealer WebSocket HTTP 401/403 upgrade rejection (`3`).
  dealerWs401(3);

  final int code;

  const NativeAuthRefreshReason(this.code);

  static NativeAuthRefreshReason? tryFromCode(int code) {
    if (code == 1) return NativeAuthRefreshReason.accessToken401;
    if (code == 2) return NativeAuthRefreshReason.clientTokenError;
    if (code == 3) return NativeAuthRefreshReason.dealerWs401;
    return null;
  }
}

/// Typed failure emitted when a native-initiated auth refresh cannot complete.
@immutable
final class NativeAuthRefreshFailure {
  final NativeAuthRefreshReason reason;
  final Object error;
  final StackTrace stackTrace;
  final DateTime timestamp;

  const NativeAuthRefreshFailure({
    required this.reason,
    required this.error,
    required this.stackTrace,
    required this.timestamp,
  });
}

enum _BridgeLifecycle {
  uninitialized,
  initializing,
  active,
  disposed,
}

@immutable
final class _NativeSessionSnapshot {
  final AuthClientProfileConfig profileConfig;
  final String accessToken;
  final String clientToken;
  final String spDc;
  final String country;
  final String catalogue;
  final String acceptLanguage;
  final String timezone;
  final String cacheDir;

  const _NativeSessionSnapshot({
    required this.profileConfig,
    required this.accessToken,
    required this.clientToken,
    required this.spDc,
    required this.country,
    required this.catalogue,
    required this.acceptLanguage,
    required this.timezone,
    required this.cacheDir,
  });

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is _NativeSessionSnapshot &&
        other.profileConfig == profileConfig &&
        other.accessToken == accessToken &&
        other.clientToken == clientToken &&
        other.spDc == spDc &&
        other.country == country &&
        other.catalogue == catalogue &&
        other.acceptLanguage == acceptLanguage &&
        other.timezone == timezone &&
        other.cacheDir == cacheDir;
  }

  @override
  int get hashCode => Object.hash(
        profileConfig,
        accessToken,
        clientToken,
        spDc,
        country,
        catalogue,
        acceptLanguage,
        timezone,
        cacheDir,
      );
}

/// Bridges Dart authentication, active client header profile, market context,
/// cache directory, and Kodiak binary metadata extensions (`10`, `12`, `16`,
/// `85`, `99`, `212`) into `libmusify_audio.so`.
///
/// Responsibilities:
/// 1. Pushes active [AuthClientProfileConfig] via `musify_set_client_profile`
///    strictly before `(accessToken, clientToken, spDc, country, catalogue,
///    acceptLanguage, cacheDir)` via `musify_set_auth_session` so native
///    listeners woken by session updates always observe the coherent profile.
/// 2. Listens on a Dart `ReceivePort` registered with `musify_set_auth_refresh_port`
///    and dispatches structured reason codes (`1 = access_token_401`,
///    `2 = client_token_error`, `3 = dealer_ws_401`) through a coalesced
///    sequential queue.
/// 3. Attaches a `RawPayloadObserver` on `DataPoolImpl` so playback-relevant
///    Kodiak protobuf payloads (`TrackV4` = 10, `EpisodeV4` = 12,
///    `CanvasV1` = 16, `OriginalVideo` = 85, `VideoAssociations` = 99,
///    `PlaybackTrait` = 212) are seeded directly into C++ `TrackInfoProvider`
///    for instant `< 30ms` head chunk and video metadata resolution without
///    polluting `ContextTrack.metadata`.
class NativePlaybackSessionBridge {
  /// Kodiak extension kinds forwarded to native C++ `musify_metadata_seed_extension`:
  /// `10` (`TRACK_V4`), `12` (`EPISODE_V4`), `16` (`CANVAS_V1`),
  /// `85` (`ORIGINAL_VIDEO`), `98` (`AUDIO_ASSOCIATIONS`),
  /// `99` (`VIDEO_ASSOCIATIONS`), `212` (`PLAYBACK_TRAIT`).
  static const Set<int> seededExtensionKinds = <int>{
    10,
    12,
    16,
    85,
    98,
    99,
    212,
  };
  final AuthSessionProvider _authSessionProvider;
  final SpotifyTokenStore _tokenStore;
  final RuntimeContext _runtimeContext;
  final TokenRefreshMutex _refreshMutex;
  final DataPool _dataPool;
  final Future<String> Function()? _cacheDirResolver;
  final String? Function()? _userIdProvider;

  MusifyFfiBindings? _ffi;
  ReceivePort? _authRefreshPort;
  StreamSubscription<Object?>? _authRefreshSub;
  ReceivePort? _offlineEventPort;
  StreamSubscription<Object?>? _offlineEventSub;
  String _resolvedCacheDir = '';
  String _lastPushedOfflineUserId = '';
  _BridgeLifecycle _lifecycle = _BridgeLifecycle.uninitialized;

  Future<void> _syncTail = Future<void>.value();
  Future<void> _refreshTail = Future<void>.value();
  Future<void>? _inFlightAccessTokenRefresh;
  Future<void>? _inFlightClientTokenRefresh;
  Future<void>? _kodiakDiskWarmFuture;
  _NativeSessionSnapshot? _lastPushedSnapshot;
  bool _credentialSyncScheduled = false;

  final StreamController<NativeAuthRefreshFailure> _refreshFailureController =
      StreamController<NativeAuthRefreshFailure>.broadcast();
  final StreamController<String> _offlineEventController =
      StreamController<String>.broadcast();
  final StreamController<String> _offlineUserController =
      StreamController<String>.broadcast();

  NativePlaybackSessionBridge({
    required AuthSessionProvider authSessionProvider,
    required SpotifyTokenStore tokenStore,
    required RuntimeContext runtimeContext,
    required TokenRefreshMutex refreshMutex,
    required DataPool dataPool,
    MusifyFfiBindings? ffi,
    Future<String> Function()? cacheDirResolver,
    String? Function()? userIdProvider,
  })  : _authSessionProvider = authSessionProvider,
        _tokenStore = tokenStore,
        _runtimeContext = runtimeContext,
        _refreshMutex = refreshMutex,
        _dataPool = dataPool,
        _ffi = ffi,
        _cacheDirResolver = cacheDirResolver,
        _userIdProvider = userIdProvider;

  /// Broadcast stream of typed failures raised while servicing native auth
  /// refresh requests on `auth_refresh_port_`.
  Stream<NativeAuthRefreshFailure> get refreshFailures =>
      _refreshFailureController.stream;

  /// Whether the native bridge has completed [init] and is active.
  bool get isBridgeActive => _lifecycle == _BridgeLifecycle.active;

  /// Broadcast stream of JSON event payloads posted from native `OfflineDownloadManager`.
  Stream<String> get offlineEventStrings => _offlineEventController.stream;

  /// Broadcast stream emitting the normalized active user ID whenever the native
  /// offline user scope changes (or `''` when cleared on teardown).
  Stream<String> get activeOfflineUserChanges => _offlineUserController.stream;

  @visibleForTesting
  SendPort? get authRefreshSendPort {
    if (_authRefreshPort case final port?) {
      return port.sendPort;
    }
    return null;
  }

  @visibleForTesting
  SendPort? get offlineEventSendPort {
    if (_offlineEventPort case final port?) {
      return port.sendPort;
    }
    return null;
  }

  Future<void> init() async {
    if (_lifecycle != _BridgeLifecycle.uninitialized) return;
    if (_ffi == null && !Platform.isAndroid) {
      return;
    }

    _lifecycle = _BridgeLifecycle.initializing;
    final ffi = switch (_ffi) {
      final providedFfi? => providedFfi,
      null => MusifyFfiBindings.instance,
    };
    _ffi = ffi;

    ffi.initDartApiDl(NativeApi.initializeApiDLData);

    final resolvedCacheDir = await _resolveNativeCacheDirectory();
    if (_lifecycle != _BridgeLifecycle.initializing) {
      return;
    }
    _resolvedCacheDir = resolvedCacheDir;
    _lifecycle = _BridgeLifecycle.active;

    final refreshPort = ReceivePort('musify_auth_refresh');
    _authRefreshPort = refreshPort;
    ffi.setAuthRefreshPort(refreshPort.sendPort.nativePort);
    _authRefreshSub = refreshPort.listen(_onNativeAuthRefreshRequested);

    _tokenStore.addChangeListener(_handleCredentialsChanged);
    _runtimeContext.addChangeListener(_handleCredentialsChanged);

    final pool = _dataPool;
    if (pool is DataPoolImpl) {
      pool.setRawPayloadObserver(_seedExtensionToNative);
    }

    await _ensureKodiakDiskWarmed();
    if (_lifecycle != _BridgeLifecycle.active) {
      return;
    }

    await syncSessionToNative();
  }

  Future<void> _ensureKodiakDiskWarmed() {
    if (_kodiakDiskWarmFuture case final existing?) {
      return existing;
    }
    final completer = Completer<void>();
    final future = completer.future;
    _kodiakDiskWarmFuture = future;

    _dataPool.ensureDiskLoaded().then(
      (_) {
        if (!completer.isCompleted) {
          completer.complete();
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (identical(_kodiakDiskWarmFuture, future)) {
          _kodiakDiskWarmFuture = null;
        }
        dev.log(
          '[PLAYBACK][CONNECT] NativePlaybackSessionBridge: Kodiak disk cache warm-up failed: $error',
          name: 'NativePlaybackSessionBridge',
          error: error,
          stackTrace: stackTrace,
        );
        if (!completer.isCompleted) {
          completer.complete();
        }
      },
    );

    return future;
  }

  Future<String> _resolveNativeCacheDirectory() async {
    if (_cacheDirResolver case final customResolver?) {
      return customResolver();
    }
    final supportDir = await getApplicationSupportDirectory();
    final persistentDir = Directory(
      '${supportDir.path}${Platform.pathSeparator}musify_native_audio',
    );
    if (!await persistentDir.exists()) {
      await persistentDir.create(recursive: true);
    }

    // One-time best-effort migration from legacy temp cache directory.
    try {
      final tempDir = await getTemporaryDirectory();
      final legacyDir = Directory(
        '${tempDir.path}${Platform.pathSeparator}musify_native_audio',
      );
      if (await legacyDir.exists()) {
        for (final sub in const <String>['heads', 'streams', 'keys', 'tracks']) {
          final srcSub = Directory(
            '${legacyDir.path}${Platform.pathSeparator}$sub',
          );
          if (!await srcSub.exists()) continue;
          final dstSub = Directory(
            '${persistentDir.path}${Platform.pathSeparator}$sub',
          );
          if (!await dstSub.exists()) {
            await dstSub.create(recursive: true);
          }
          await for (final entity in srcSub.list(followLinks: false)) {
            if (entity is! File) continue;
            final baseName = entity.uri.pathSegments.last;
            final target = File(
              '${dstSub.path}${Platform.pathSeparator}$baseName',
            );
            if (!await target.exists()) {
              try {
                await entity.rename(target.path);
              } catch (_) {
                await entity.copy(target.path);
                await entity.delete();
              }
            } else {
              await entity.delete();
            }
          }
        }
      }
    } catch (error) {
      dev.log(
        'NativePlaybackSessionBridge: cache migration skipped: $error',
        name: 'NativePlaybackSessionBridge',
      );
    }

    return persistentDir.path;
  }

  void _handleCredentialsChanged() {
    if (_lifecycle != _BridgeLifecycle.active) return;
    if (_credentialSyncScheduled) return;
    _credentialSyncScheduled = true;
    scheduleMicrotask(() {
      _credentialSyncScheduled = false;
      if (_lifecycle != _BridgeLifecycle.active) return;
      unawaited(
        syncSessionToNative().then(
          (_) {},
          onError: (Object error, StackTrace stackTrace) {
            dev.log(
              'NativePlaybackSessionBridge: credential-change sync failed: $error',
              name: 'NativePlaybackSessionBridge',
              error: error,
              stackTrace: stackTrace,
            );
          },
        ),
      );
    });
  }

  /// Alias for [syncSessionToNative] for Wave 3 login/session lifecycle wiring.
  Future<void> syncAuthSession() => syncSessionToNative();

  /// Reads the active [AuthClientProfileConfig] and credentials from Dart
  /// storage and pushes them to native `AuthSessionStore` in deterministic
  /// FIFO order.
  Future<void> syncSessionToNative() {
    if (_lifecycle != _BridgeLifecycle.active) {
      return Future<void>.value();
    }
    return _enqueueSync(() => _executeSyncSessionToNative(force: false));
  }

  /// Deterministically clears credentials in native `AuthSessionStore` and
  /// resets the native client profile to [AuthClientProfileConfig.webPlayerDefault]
  /// with neutral/empty market context (used during logout and account switch).
  Future<void> clearNativeAuthSession() {
    if (_lifecycle != _BridgeLifecycle.active) {
      return Future<void>.value();
    }
    return _enqueueSync(_executeClearNativeAuthSession);
  }

  /// Thread-safely clears all user-scoped native C++ caches (`TrackInfoProvider`,
  /// `StorageResolveClient`, `PlayPlayLicenseClient` key state,
  /// `HeadFileManager`, and `DiskCache`) and resets Kodiak warm-up state in
  /// strict FIFO order relative to native session updates.
  /// Pushes updated user audio quality policy preferences to C++ `IAudioQualityPolicy`.
  void setAudioQualitySettings(AudioQualitySettings settings) {
    if (_lifecycle != _BridgeLifecycle.active) return;
    final ffi = _ffi;
    if (ffi == null) return;
    ffi.setAudioQualitySettings(
      wifiTier: settings.wifiQuality.nativeCode,
      cellularTier: settings.cellularQuality.nativeCode,
      allowAutoAdjust: settings.allowAutoAdjust,
      backgroundCompleteActive: settings.backgroundCompleteActiveTrack,
    );
  }

  /// Updates OS network transport (`Wifi`/`Cellular`/`Ethernet`/`Offline`) and app mode
  /// (`offlineModeActive`) inside native `IAudioQualityPolicy` and `NativeTrafficController`.
  void setNetworkTransport({
    required NativeNetworkTransportKind transport,
    required bool offlineModeActive,
  }) {
    if (_lifecycle != _BridgeLifecycle.active) return;
    final ffi = _ffi;
    if (ffi == null) return;
    ffi.setNetworkTransport(
      transportKind: transport.nativeCode,
      offlineModeActive: offlineModeActive,
    );
  }

  /// Asynchronously prefetches Chunk 0 Ogg Vorbis head file for [trackUri] if already seeded.
  void prefetchTrackHead(String trackUri) {
    if (_lifecycle != _BridgeLifecycle.active || trackUri.isEmpty) return;
    final ffi = _ffi;
    if (ffi == null) return;
    Pointer<Utf8> uriPtr = nullptr;
    try {
      uriPtr = trackUri.toNativeUtf8();
      ffi.prefetchTrackHead(uriPtr);
    } finally {
      if (uriPtr != nullptr) calloc.free(uriPtr);
    }
  }

  /// Returns total persisted native audio cache size in bytes.
  int getNativeAudioCacheBytes() {
    if (_lifecycle != _BridgeLifecycle.active) return 0;
    final ffi = _ffi;
    if (ffi == null) return 0;
    return ffi.getNativeAudioCacheBytes();
  }

  /// Clears all persisted native audio heads, stream blocks, PlayPlay keys, and track records.
  void clearNativeAudioCache() {
    if (_lifecycle != _BridgeLifecycle.active) return;
    final ffi = _ffi;
    if (ffi == null) return;
    ffi.clearNativeAudioCache();
  }

  /// Registers the Dart `ReceivePort` for native offline delta/snapshot JSON events.
  ///
  /// Idempotent while active; returns `false` if the bridge is not active.
  bool startOfflineEventPort() {
    if (_lifecycle != _BridgeLifecycle.active) return false;
    final ffi = _ffi;
    if (ffi == null) return false;
    if (_offlineEventPort != null) return true;

    final port = ReceivePort('musify_offline_events');
    _offlineEventPort = port;
    _offlineEventSub = port.listen(_onNativeOfflineEventReceived);
    ffi.offlineRegisterPort(port.sendPort.nativePort);
    return true;
  }

  /// Updates the active user ID for native offline pin manifests in FIFO order.
  Future<void> setOfflineUser(String userId) {
    if (_lifecycle != _BridgeLifecycle.active) {
      return Future<void>.value();
    }
    final normalized = userId.trim();
    return _enqueueSync(() async {
      final ffi = _ffi;
      if (ffi == null || _lifecycle != _BridgeLifecycle.active) return;
      if (normalized == _lastPushedOfflineUserId) return;
      _pushOfflineSetUser(ffi, normalized);
    });
  }

  /// Permanently purges pinned offline download manifests & locked tracks for [userId].
  ///
  /// Invoked strictly on user-initiated logout, permanent auth failure, or LRU eviction.
  Future<void> purgeUserDownloads(String userId) {
    if (_lifecycle != _BridgeLifecycle.active) {
      return Future<void>.value();
    }
    final normalized = userId.trim();
    if (normalized.isEmpty) {
      return Future<void>.value();
    }
    return _enqueueSync(() async {
      final ffi = _ffi;
      if (ffi == null || _lifecycle != _BridgeLifecycle.active) return;
      _pushOfflinePurgeUser(ffi, normalized);
    });
  }

  /// Pushes offline download quality tier & cellular download policy to native C++.
  void setOfflinePolicy({
    required StreamQualityTier downloadQuality,
    required bool allowCellular,
  }) {
    if (_lifecycle != _BridgeLifecycle.active) return;
    final ffi = _ffi;
    if (ffi == null) return;
    ffi.offlineSetPolicy(
      downloadTier: downloadQuality.nativeCode,
      allowCellular: allowCellular,
    );
  }

  /// Registers or reconciles an offline context download in native C++.
  ///
  /// Returns native error code (`0` on success).
  int offlineAddContext(String contextUri, List<String> trackUris) {
    if (_lifecycle != _BridgeLifecycle.active || contextUri.trim().isEmpty) {
      return -1;
    }
    final ffi = _ffi;
    if (ffi == null) return -1;

    final itemPtrs = <Pointer<Utf8>>[];
    Pointer<Utf8> contextPtr = nullptr;
    Pointer<Pointer<Utf8>> arrayPtr = nullptr;
    try {
      contextPtr = contextUri.toNativeUtf8();
      if (trackUris.isNotEmpty) {
        arrayPtr = calloc<Pointer<Utf8>>(trackUris.length);
        for (var i = 0; i < trackUris.length; i++) {
          final itemPtr = trackUris[i].toNativeUtf8();
          itemPtrs.add(itemPtr);
          arrayPtr[i] = itemPtr;
        }
      }
      return ffi.offlineAddContext(contextPtr, arrayPtr, trackUris.length);
    } finally {
      for (final ptr in itemPtrs) {
        calloc.free(ptr);
      }
      if (arrayPtr != nullptr) calloc.free(arrayPtr);
      if (contextPtr != nullptr) calloc.free(contextPtr);
    }
  }

  /// Removes an offline context download from the active user's pin manifest.
  ///
  /// Returns native error code (`0` on success).
  int offlineRemoveContext(String contextUri) {
    if (_lifecycle != _BridgeLifecycle.active || contextUri.trim().isEmpty) {
      return -1;
    }
    final ffi = _ffi;
    if (ffi == null) return -1;

    Pointer<Utf8> contextPtr = nullptr;
    try {
      contextPtr = contextUri.toNativeUtf8();
      return ffi.offlineRemoveContext(contextPtr);
    } finally {
      if (contextPtr != nullptr) calloc.free(contextPtr);
    }
  }

  /// Removes all offline downloads for the active user.
  void offlineRemoveAll() {
    if (_lifecycle != _BridgeLifecycle.active) return;
    final ffi = _ffi;
    if (ffi == null) return;
    ffi.offlineRemoveAll();
  }

  /// Queries immediate native playability code (`0=Unavailable`, `1=CachedComplete`, `2=Downloaded`).
  int offlineGetTrackPlayability(String trackUri) {
    if (_lifecycle != _BridgeLifecycle.active || trackUri.trim().isEmpty) {
      return 0;
    }
    final ffi = _ffi;
    if (ffi == null) return 0;

    Pointer<Utf8> uriPtr = nullptr;
    try {
      uriPtr = trackUri.toNativeUtf8();
      return ffi.offlineGetTrackPlayability(uriPtr);
    } finally {
      if (uriPtr != nullptr) calloc.free(uriPtr);
    }
  }

  /// Queries the full current offline snapshot JSON from native C++ and frees the native string.
  String? getOfflineSnapshotJson() {
    if (_lifecycle != _BridgeLifecycle.active) return null;
    final ffi = _ffi;
    if (ffi == null) return null;

    final strPtr = ffi.offlineGetSnapshotJson();
    if (strPtr == nullptr) return null;
    try {
      return strPtr.toDartString();
    } finally {
      ffi.freeString(strPtr);
    }
  }

  /// Reads native storage telemetry (`volatileBytes`, `lockedBytes`, `freeBytes`).
  ({int volatileBytes, int lockedBytes, int freeBytes})
      getOfflineStorageStats() {
    if (_lifecycle != _BridgeLifecycle.active) {
      return (volatileBytes: 0, lockedBytes: 0, freeBytes: 0);
    }
    final ffi = _ffi;
    if (ffi == null) {
      return (volatileBytes: 0, lockedBytes: 0, freeBytes: 0);
    }

    final volatilePtr = calloc<Uint64>();
    final lockedPtr = calloc<Uint64>();
    final freePtr = calloc<Uint64>();
    try {
      ffi.offlineGetStorageStats(volatilePtr, lockedPtr, freePtr);
      return (
        volatileBytes: volatilePtr.value,
        lockedBytes: lockedPtr.value,
        freeBytes: freePtr.value,
      );
    } finally {
      calloc.free(freePtr);
      calloc.free(lockedPtr);
      calloc.free(volatilePtr);
    }
  }

  /// Deletes ONLY volatile/unlocked audio cache files while preserving pinned offline downloads.
  void clearUnlockedAudioCache() {
    if (_lifecycle != _BridgeLifecycle.active) return;
    final ffi = _ffi;
    if (ffi == null) return;
    ffi.clearUnlockedAudioCache();
  }

  /// Queries estimated bulk redownload storage requirements JSON for [targetTier].
  String? offlineBulkRedownloadPreflight(StreamQualityTier targetTier) {
    if (_lifecycle != _BridgeLifecycle.active) return null;
    final ffi = _ffi;
    if (ffi == null) return null;

    final strPtr = ffi.offlineBulkRedownloadPreflight(targetTier.nativeCode);
    if (strPtr == nullptr) return null;
    try {
      return strPtr.toDartString();
    } finally {
      ffi.freeString(strPtr);
    }
  }

  /// Starts bulk redownload of existing pinned tracks at [targetTier].
  int offlineBulkRedownloadStart(StreamQualityTier targetTier) {
    if (_lifecycle != _BridgeLifecycle.active) return -1;
    final ffi = _ffi;
    if (ffi == null) return -1;
    return ffi.offlineBulkRedownloadStart(targetTier.nativeCode);
  }

  /// Cancels any in-progress bulk redownload job.
  void offlineBulkRedownloadCancel() {
    if (_lifecycle != _BridgeLifecycle.active) return;
    final ffi = _ffi;
    if (ffi == null) return;
    ffi.offlineBulkRedownloadCancel();
  }

  Future<void> resetUserCaches() {
    if (_lifecycle != _BridgeLifecycle.active) {
      return Future<void>.value();
    }
    return _enqueueSync(_executeResetUserCaches);
  }

  Future<void> _enqueueSync(Future<void> Function() task) {
    final previousTail = _syncTail;
    final tailCompleter = Completer<void>();
    final resultCompleter = Completer<void>();
    _syncTail = tailCompleter.future;

    () async {
      await previousTail;
      if (_lifecycle != _BridgeLifecycle.active) {
        if (!resultCompleter.isCompleted) {
          resultCompleter.complete();
        }
        return;
      }
      try {
        await task();
        if (!resultCompleter.isCompleted) {
          resultCompleter.complete();
        }
      } catch (error, stackTrace) {
        if (!resultCompleter.isCompleted) {
          resultCompleter.completeError(error, stackTrace);
        }
      }
    }()
        .whenComplete(() {
      if (!tailCompleter.isCompleted) {
        tailCompleter.complete();
      }
    });

    return resultCompleter.future;
  }

  Future<void> _executeSyncSessionToNative({required bool force}) async {
    if (_lifecycle != _BridgeLifecycle.active) return;
    final ffi = _ffi;
    if (ffi == null) return;

    final rawAccessToken = await _tokenStore.getAccessToken();
    final rawClientToken = await _tokenStore.getClientToken();
    final rawSpDc = await _tokenStore.getSpDc();

    if (_lifecycle != _BridgeLifecycle.active) return;

    final accessToken = switch (rawAccessToken) {
      final token? => token,
      null => '',
    };
    final clientToken = switch (rawClientToken) {
      final token? => token,
      null => '',
    };
    final spDc = switch (rawSpDc) {
      final cookie? => cookie,
      null => '',
    };

    final hasCredentials =
        accessToken.isNotEmpty || clientToken.isNotEmpty || spDc.isNotEmpty;

    final AuthClientProfileConfig profileConfig;
    final String country;
    final String catalogue;
    if (hasCredentials) {
      await _ensureKodiakDiskWarmed();
      if (_lifecycle != _BridgeLifecycle.active) return;
      profileConfig = await _authSessionProvider.getActiveClientProfileConfig();
      if (_lifecycle != _BridgeLifecycle.active) return;
      country = _runtimeContext.country;
      catalogue = _runtimeContext.catalogue;
    } else {
      profileConfig = AuthClientProfileConfig.webPlayerDefault;
      country = '';
      catalogue = '';
    }

    final resolvedUserId = await _resolveActiveOfflineUserId();
    if (_lifecycle != _BridgeLifecycle.active) return;

    final snapshot = _NativeSessionSnapshot(
      profileConfig: profileConfig,
      accessToken: accessToken,
      clientToken: clientToken,
      spDc: spDc,
      country: country,
      catalogue: catalogue,
      acceptLanguage: _runtimeContext.acceptLanguage,
      timezone: _runtimeContext.timezone,
      cacheDir: _resolvedCacheDir,
    );
    if (!force &&
        _lastPushedSnapshot == snapshot &&
        resolvedUserId == _lastPushedOfflineUserId) {
      return;
    }

    // Push client profile and device timezone strictly BEFORE auth session so any
    // native listener woken by `musify_set_auth_session` observes coherent state.
    if (_lastPushedSnapshot != snapshot || force) {
      _pushRuntimeTimezoneToNative(ffi);
      _pushClientProfileToNative(ffi, profileConfig);
      _pushAuthSessionToNative(
        ffi: ffi,
        accessToken: accessToken,
        clientToken: clientToken,
        spDc: spDc,
        country: country,
        catalogue: catalogue,
      );
      _lastPushedSnapshot = snapshot;
    }

    if (resolvedUserId != _lastPushedOfflineUserId) {
      _pushOfflineSetUser(ffi, resolvedUserId);
    }
  }

  Future<String> _resolveActiveOfflineUserId() async {
    if (_userIdProvider case final provider?) {
      final raw = provider();
      if (raw != null && raw.trim().isNotEmpty) {
        return raw.trim();
      }
    }
    final storedUsername = await _tokenStore.getUsername();
    if (storedUsername != null && storedUsername.trim().isNotEmpty) {
      return storedUsername.trim();
    }
    final cachedProfile = await _tokenStore.getCachedProfile();
    if (cachedProfile != null && cachedProfile.username.trim().isNotEmpty) {
      return cachedProfile.username.trim();
    }
    return '';
  }

  Future<void> _executeClearNativeAuthSession() async {
    if (_lifecycle != _BridgeLifecycle.active) return;
    final ffi = _ffi;
    if (ffi == null) return;

    _kodiakDiskWarmFuture = null;
    final clearedSnapshot = _NativeSessionSnapshot(
      profileConfig: AuthClientProfileConfig.webPlayerDefault,
      accessToken: '',
      clientToken: '',
      spDc: '',
      country: '',
      catalogue: '',
      acceptLanguage: _runtimeContext.acceptLanguage,
      timezone: _runtimeContext.timezone,
      cacheDir: _resolvedCacheDir,
    );

    _pushRuntimeTimezoneToNative(ffi);
    _pushClientProfileToNative(ffi, AuthClientProfileConfig.webPlayerDefault);
    _pushAuthSessionToNative(
      ffi: ffi,
      accessToken: '',
      clientToken: '',
      spDc: '',
      country: '',
      catalogue: '',
    );
    _lastPushedSnapshot = clearedSnapshot;

    if (_lastPushedOfflineUserId.isNotEmpty) {
      _pushOfflineSetUser(ffi, '');
    }
  }

  void _pushOfflineSetUser(MusifyFfiBindings ffi, String userId) {
    Pointer<Utf8> userPtr = nullptr;
    try {
      userPtr = userId.toNativeUtf8();
      ffi.offlineSetUser(userPtr);
      _lastPushedOfflineUserId = userId;
      if (!_offlineUserController.isClosed) {
        _offlineUserController.add(userId);
      }
    } finally {
      if (userPtr != nullptr) calloc.free(userPtr);
    }
  }

  void _pushOfflinePurgeUser(MusifyFfiBindings ffi, String userId) {
    Pointer<Utf8> userPtr = nullptr;
    try {
      userPtr = userId.toNativeUtf8();
      ffi.offlinePurgeUser(userPtr);
      if (_lastPushedOfflineUserId == userId) {
        _lastPushedOfflineUserId = '';
      }
    } finally {
      if (userPtr != nullptr) calloc.free(userPtr);
    }
  }

  void _onNativeOfflineEventReceived(Object? message) {
    if (_lifecycle != _BridgeLifecycle.active) return;
    if (message case final String jsonPayload when jsonPayload.isNotEmpty) {
      if (!_offlineEventController.isClosed) {
        _offlineEventController.add(jsonPayload);
      }
    } else {
      dev.log(
        'NativePlaybackSessionBridge: ignoring invalid offline event payload: $message',
        name: 'NativePlaybackSessionBridge',
      );
    }
  }

  Future<void> _executeResetUserCaches() async {
    if (_lifecycle != _BridgeLifecycle.active) return;
    final ffi = _ffi;
    if (ffi == null) return;
    _kodiakDiskWarmFuture = null;
    ffi.resetUserCaches();
  }

  void _pushRuntimeTimezoneToNative(MusifyFfiBindings ffi) {
    final tz = _runtimeContext.timezone.trim();
    if (tz.isEmpty) {
      return;
    }
    Pointer<Utf8> tzPtr = nullptr;
    try {
      tzPtr = tz.toNativeUtf8();
      ffi.setRuntimeTimezone(tzPtr);
    } finally {
      if (tzPtr != nullptr) calloc.free(tzPtr);
    }
  }

  void _pushClientProfileToNative(
    MusifyFfiBindings ffi,
    AuthClientProfileConfig profileConfig,
  ) {
    Pointer<Utf8> clientIdPtr = nullptr;
    Pointer<Utf8> appPlatformPtr = nullptr;
    Pointer<Utf8> appVersionPtr = nullptr;
    Pointer<Utf8> userAgentPtr = nullptr;

    try {
      clientIdPtr = profileConfig.clientId.toNativeUtf8();
      appPlatformPtr = profileConfig.appPlatform.toNativeUtf8();
      appVersionPtr = profileConfig.appVersion.toNativeUtf8();
      userAgentPtr = profileConfig.userAgent.toNativeUtf8();

      ffi.setClientProfile(
        clientId: clientIdPtr,
        appPlatform: appPlatformPtr,
        appVersion: appVersionPtr,
        userAgent: userAgentPtr,
        sendOriginHeaders: profileConfig.sendOriginHeaders ? 1 : 0,
      );
    } finally {
      if (userAgentPtr != nullptr) calloc.free(userAgentPtr);
      if (appVersionPtr != nullptr) calloc.free(appVersionPtr);
      if (appPlatformPtr != nullptr) calloc.free(appPlatformPtr);
      if (clientIdPtr != nullptr) calloc.free(clientIdPtr);
    }
  }

  void _pushAuthSessionToNative({
    required MusifyFfiBindings ffi,
    required String accessToken,
    required String clientToken,
    required String spDc,
    required String country,
    required String catalogue,
  }) {
    Pointer<Utf8> accessPtr = nullptr;
    Pointer<Utf8> clientPtr = nullptr;
    Pointer<Utf8> spDcPtr = nullptr;
    Pointer<Utf8> countryPtr = nullptr;
    Pointer<Utf8> cataloguePtr = nullptr;
    Pointer<Utf8> langPtr = nullptr;
    Pointer<Utf8> cachePtr = nullptr;

    try {
      accessPtr = accessToken.toNativeUtf8();
      clientPtr = clientToken.toNativeUtf8();
      spDcPtr = spDc.toNativeUtf8();
      countryPtr = country.toNativeUtf8();
      cataloguePtr = catalogue.toNativeUtf8();
      langPtr = _runtimeContext.acceptLanguage.toNativeUtf8();
      cachePtr = _resolvedCacheDir.toNativeUtf8();

      ffi.setAuthSession(
        accessToken: accessPtr,
        clientToken: clientPtr,
        spDc: spDcPtr,
        country: countryPtr,
        catalogue: cataloguePtr,
        acceptLanguage: langPtr,
        cacheDir: cachePtr,
      );
    } finally {
      if (cachePtr != nullptr) calloc.free(cachePtr);
      if (langPtr != nullptr) calloc.free(langPtr);
      if (cataloguePtr != nullptr) calloc.free(cataloguePtr);
      if (countryPtr != nullptr) calloc.free(countryPtr);
      if (spDcPtr != nullptr) calloc.free(spDcPtr);
      if (clientPtr != nullptr) calloc.free(clientPtr);
      if (accessPtr != nullptr) calloc.free(accessPtr);
    }
  }

  void _onNativeAuthRefreshRequested(Object? message) {
    if (_lifecycle != _BridgeLifecycle.active) return;

    final NativeAuthRefreshReason? reason = switch (message) {
      final int code => NativeAuthRefreshReason.tryFromCode(code),
      _ => null,
    };

    if (reason == null) {
      dev.log(
        'NativePlaybackSessionBridge: unrecognized auth refresh reason payload: $message',
        name: 'NativePlaybackSessionBridge',
      );
      return;
    }

    unawaited(handleNativeAuthRefresh(reason));
  }

  /// Processes a structured native auth refresh signal (`1|2|3`) through a
  /// coalesced sequential queue so concurrent signals never stampede token
  /// endpoints or interleave native session writes.
  Future<void> handleNativeAuthRefresh(NativeAuthRefreshReason reason) {
    if (_lifecycle != _BridgeLifecycle.active) {
      return Future<void>.value();
    }

    switch (reason) {
      case NativeAuthRefreshReason.clientTokenError:
        if (_inFlightClientTokenRefresh case final inFlight?) {
          return inFlight;
        }
        final future = _enqueueRefresh(
          () => _executeClientTokenRefresh(reason),
        );
        _inFlightClientTokenRefresh = future;
        return future.whenComplete(() {
          if (identical(_inFlightClientTokenRefresh, future)) {
            _inFlightClientTokenRefresh = null;
          }
        });
      case NativeAuthRefreshReason.accessToken401:
      case NativeAuthRefreshReason.dealerWs401:
        if (_inFlightAccessTokenRefresh case final inFlight?) {
          return inFlight;
        }
        final future = _enqueueRefresh(
          () => _executeAccessTokenRefresh(reason),
        );
        _inFlightAccessTokenRefresh = future;
        return future.whenComplete(() {
          if (identical(_inFlightAccessTokenRefresh, future)) {
            _inFlightAccessTokenRefresh = null;
          }
        });
    }
  }

  Future<void> _enqueueRefresh(Future<void> Function() task) {
    final previousTail = _refreshTail;
    final tailCompleter = Completer<void>();
    _refreshTail = tailCompleter.future;

    () async {
      await previousTail;
      if (_lifecycle != _BridgeLifecycle.active) {
        return;
      }
      await task();
    }()
        .whenComplete(() {
      if (!tailCompleter.isCompleted) {
        tailCompleter.complete();
      }
    });

    return tailCompleter.future;
  }

  Future<void> _executeClientTokenRefresh(
    NativeAuthRefreshReason reason,
  ) async {
    try {
      final refreshedClientToken =
          await _authSessionProvider.forceRefreshClientToken();
      if (_lifecycle != _BridgeLifecycle.active) return;

      if (refreshedClientToken == null || refreshedClientToken.isEmpty) {
        _recordRefreshFailure(
          reason: reason,
          error: StateError(
            'forceRefreshClientToken returned an empty client token',
          ),
          stackTrace: StackTrace.current,
        );
        return;
      }

      await _enqueueSync(() => _executeSyncSessionToNative(force: true));
    } catch (error, stackTrace) {
      _recordRefreshFailure(
        reason: reason,
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _executeAccessTokenRefresh(
    NativeAuthRefreshReason reason,
  ) async {
    try {
      final refreshedAccessToken = await _refreshMutex.lock(
        _authSessionProvider.refreshAccessToken,
      );
      if (_lifecycle != _BridgeLifecycle.active) return;

      if (refreshedAccessToken == null || refreshedAccessToken.isEmpty) {
        _recordRefreshFailure(
          reason: reason,
          error: StateError(
            'refreshAccessToken returned an empty access token (reason=${reason.name})',
          ),
          stackTrace: StackTrace.current,
        );
        return;
      }

      await _authSessionProvider.getClientToken();
      if (_lifecycle != _BridgeLifecycle.active) return;

      await _enqueueSync(() => _executeSyncSessionToNative(force: true));
    } catch (error, stackTrace) {
      _recordRefreshFailure(
        reason: reason,
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _recordRefreshFailure({
    required NativeAuthRefreshReason reason,
    required Object error,
    required StackTrace stackTrace,
  }) {
    dev.log(
      'NativePlaybackSessionBridge: auth refresh failed '
      '(reason=${reason.name}, code=${reason.code}): $error',
      name: 'NativePlaybackSessionBridge',
      error: error,
      stackTrace: stackTrace,
    );
    if (!_refreshFailureController.isClosed) {
      _refreshFailureController.add(
        NativeAuthRefreshFailure(
          reason: reason,
          error: error,
          stackTrace: stackTrace,
          timestamp: DateTime.now(),
        ),
      );
    }
  }

  /// Returns live Spotify OAuth bearer token and optional client token from
  /// the active [AuthSessionProvider] so Betamax manifest & DRM clients share
  /// the single auth pipeline without duplicating refresh logic.
  Future<({String accessToken, String? clientToken})>
      getLiveAuthCredentials() async {
    final rawAccessToken = await _authSessionProvider.getAccessToken();
    final rawClientToken = await _authSessionProvider.getClientToken();
    return (
      accessToken: switch (rawAccessToken) {
        final token? => token,
        null => '',
      },
      clientToken: switch (rawClientToken) {
        final token? when token.isNotEmpty => token,
        _ => null,
      },
    );
  }

  /// Builds live HTTP auth headers (`Authorization`, optional `client-token`)
  /// from the active [AuthSessionProvider].
  Future<Map<String, String>> getLiveAuthHeaders() async {
    final credentials = await getLiveAuthCredentials();
    return <String, String>{
      if (credentials.accessToken.isNotEmpty)
        'Authorization': 'Bearer ${credentials.accessToken}',
      if (credentials.clientToken case final token? when token.isNotEmpty)
        'client-token': token,
    };
  }

  /// Returns live Spotify client profile headers (`User-Agent`, `app-platform`,
  /// `spotify-app-version`, plus web-player `Origin`/`Referer` when required)
  /// for Betamax spclient manifest and Widevine requests.
  Future<Map<String, String>> getLiveClientProfileHeaders() async {
    final profile = await _authSessionProvider.getActiveClientProfileConfig();
    return <String, String>{
      if (profile.userAgent.isNotEmpty) 'User-Agent': profile.userAgent,
      if (profile.appPlatform.isNotEmpty) 'app-platform': profile.appPlatform,
      if (profile.appVersion.isNotEmpty)
        'spotify-app-version': profile.appVersion,
      if (profile.sendOriginHeaders) ...const <String, String>{
        'Origin': 'https://open.spotify.com',
        'Referer': 'https://open.spotify.com/',
      },
    };
  }

  /// Forces an access-token refresh through the serialized auth mutex, syncs
  /// native state, and returns the updated live credentials for Betamax 401 retry.
  Future<({String accessToken, String? clientToken})>
      refreshLiveAuthCredentials() async {
    await _refreshMutex.lock(_authSessionProvider.refreshAccessToken);
    await _authSessionProvider.getClientToken();
    if (_lifecycle == _BridgeLifecycle.active) {
      await _enqueueSync(() => _executeSyncSessionToNative(force: true));
    }
    return getLiveAuthCredentials();
  }

  void _seedExtensionToNative(
    int extensionKind,
    String entityUri,
    Uint8List payload,
  ) {
    if (_lifecycle != _BridgeLifecycle.active ||
        !seededExtensionKinds.contains(extensionKind) ||
        entityUri.isEmpty ||
        payload.isEmpty) {
      return;
    }
    final ffi = _ffi;
    if (ffi == null) return;

    Pointer<Utf8> uriPtr = nullptr;
    Pointer<Uint8> payloadPtr = nullptr;
    try {
      uriPtr = entityUri.toNativeUtf8();
      payloadPtr = calloc<Uint8>(payload.length);
      payloadPtr.asTypedList(payload.length).setAll(0, payload);
      ffi.metadataSeedExtension(
        extensionKind,
        uriPtr,
        payloadPtr,
        payload.length,
      );
    } finally {
      if (payloadPtr != nullptr) calloc.free(payloadPtr);
      if (uriPtr != nullptr) calloc.free(uriPtr);
    }
  }

  void dispose() {
    if (_lifecycle == _BridgeLifecycle.disposed) return;
    final wasActive = _lifecycle == _BridgeLifecycle.active;
    _lifecycle = _BridgeLifecycle.disposed;
    _kodiakDiskWarmFuture = null;
    _lastPushedSnapshot = null;
    _credentialSyncScheduled = false;

    if (wasActive) {
      _tokenStore.removeChangeListener(_handleCredentialsChanged);
      _runtimeContext.removeChangeListener(_handleCredentialsChanged);

      final pool = _dataPool;
      if (pool is DataPoolImpl) {
        pool.setRawPayloadObserver(null);
      }

      if (_ffi case final ffi?) {
        ffi.setAuthRefreshPort(0);
        if (_offlineEventPort != null) {
          ffi.offlineRegisterPort(0);
        }
      }
    }
    _lastPushedOfflineUserId = '';

    if (_authRefreshSub case final sub?) {
      _authRefreshSub = null;
      unawaited(sub.cancel());
    }
    if (_authRefreshPort case final port?) {
      _authRefreshPort = null;
      port.close();
    }
    if (_offlineEventSub case final sub?) {
      _offlineEventSub = null;
      unawaited(sub.cancel());
    }
    if (_offlineEventPort case final port?) {
      _offlineEventPort = null;
      port.close();
    }
    if (!_refreshFailureController.isClosed) {
      unawaited(_refreshFailureController.close());
    }
    if (!_offlineEventController.isClosed) {
      unawaited(_offlineEventController.close());
    }
    if (!_offlineUserController.isClosed) {
      unawaited(_offlineUserController.close());
    }
  }
}
