import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/audio/musify_ffi_bindings.dart';
import 'package:musify_mu/core/audio/native_playback_session_bridge.dart';
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool.dart';
import 'package:musify_mu/core/kodiak/statement/data_statement.dart';
import 'package:musify_mu/core/kodiak/table/cell_key.dart';
import 'package:musify_mu/core/network/auth/token_refresh_mutex.dart';
import 'package:musify_mu/core/network/spotify/auth/auth_session_provider.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_store.dart';
import 'package:musify_mu/features/home_feed/domain/models/traits.dart';

final class _RecordedClientProfileCall {
  final String clientId;
  final String appPlatform;
  final String appVersion;
  final String userAgent;
  final int sendOriginHeaders;

  const _RecordedClientProfileCall({
    required this.clientId,
    required this.appPlatform,
    required this.appVersion,
    required this.userAgent,
    required this.sendOriginHeaders,
  });
}

final class _RecordedAuthSessionCall {
  final String accessToken;
  final String clientToken;
  final String spDc;
  final String country;
  final String catalogue;
  final String acceptLanguage;
  final String cacheDir;

  const _RecordedAuthSessionCall({
    required this.accessToken,
    required this.clientToken,
    required this.spDc,
    required this.country,
    required this.catalogue,
    required this.acceptLanguage,
    required this.cacheDir,
  });
}

final class _BridgeFakeFfiBindings extends Fake implements MusifyFfiBindings {
  final List<String> callOrder = <String>[];
  final List<_RecordedClientProfileCall> clientProfiles =
      <_RecordedClientProfileCall>[];
  final List<_RecordedAuthSessionCall> authSessions =
      <_RecordedAuthSessionCall>[];
  int authRefreshPort = 0;
  int resetUserCachesCalls = 0;
  final List<(int, int, int, int)> qualitySettingsCalls =
      <(int, int, int, int)>[];
  final List<(int, int)> networkTransportCalls = <(int, int)>[];
  final List<String> prefetchedTrackUris = <String>[];
  int nativeCacheBytes = 4096;
  int clearCacheCalls = 0;

  int offlinePort = 0;
  final List<String> offlineSetUsers = <String>[];
  final List<String> offlinePurgedUsers = <String>[];
  final List<(int, bool)> offlinePolicies = <(int, bool)>[];
  final List<(String, List<String>)> offlineAddedContexts =
      <(String, List<String>)>[];
  final List<String> offlineRemovedContexts = <String>[];
  int offlineRemoveAllCalls = 0;
  final Map<String, int> playabilityByUri = <String, int>{};
  String snapshotJsonResponse = '{"type":"snapshot","userId":"u1","contexts":[],"items":[],"total":{"downloading":false,"percent":0,"downloadedTracks":0,"totalTracks":0,"downloadedBytes":0,"totalBytes":0},"storage":{"volatileBytes":1024,"lockedBytes":2048,"freeBytes":99999}}';
  int volatileBytes = 1024;
  int lockedBytes = 2048;
  int freeStorageBytes = 99999;
  int clearUnlockedCalls = 0;
  String preflightJsonResponse = '{"hasSufficientStorage":true,"totalDownloadBytes":500000,"totalTracks":3,"downloadsInProgress":false}';
  final List<int> bulkRedownloadStartTiers = <int>[];
  int bulkRedownloadCancelCalls = 0;
  int nextAddContextResult = 0;
  int nextRemoveContextResult = 0;
  int nextBulkStartResult = 0;
  final Set<int> freedStringAddresses = <int>{};
  final List<Pointer<Utf8>> allocatedNativeStrings = <Pointer<Utf8>>[];

  @override
  void freeString(Pointer<Utf8> str) {
    freedStringAddresses.add(str.address);
    calloc.free(str);
  }

  @override
  int offlineRegisterPort(int dartPort) {
    offlinePort = dartPort;
    callOrder.add('offlineRegisterPort:$dartPort');
    return 0;
  }

  @override
  void offlineSetUser(Pointer<Utf8> userId) {
    final value = userId.toDartString();
    offlineSetUsers.add(value);
    callOrder.add('offlineSetUser:$value');
  }

  @override
  void offlinePurgeUser(Pointer<Utf8> userId) {
    final value = userId.toDartString();
    offlinePurgedUsers.add(value);
    callOrder.add('offlinePurgeUser:$value');
  }

  @override
  void offlineSetPolicy({
    required int downloadTier,
    required bool allowCellular,
  }) {
    offlinePolicies.add((downloadTier, allowCellular));
  }

  @override
  int offlineAddContext(
    Pointer<Utf8> contextUri,
    Pointer<Pointer<Utf8>> trackUris,
    int count,
  ) {
    final tracks = <String>[];
    for (var i = 0; i < count; i++) {
      tracks.add(trackUris[i].toDartString());
    }
    offlineAddedContexts.add((contextUri.toDartString(), tracks));
    return nextAddContextResult;
  }

  @override
  int offlineRemoveContext(Pointer<Utf8> contextUri) {
    offlineRemovedContexts.add(contextUri.toDartString());
    return nextRemoveContextResult;
  }

  @override
  void offlineRemoveAll() {
    offlineRemoveAllCalls += 1;
    lockedBytes = 0;
  }

  @override
  int offlineGetTrackPlayability(Pointer<Utf8> trackUri) =>
      playabilityByUri[trackUri.toDartString()] ?? 0;

  @override
  Pointer<Utf8> offlineGetSnapshotJson() {
    final ptr = snapshotJsonResponse.toNativeUtf8();
    allocatedNativeStrings.add(ptr);
    return ptr;
  }

  @override
  void offlineGetStorageStats(
    Pointer<Uint64> outVolatileBytes,
    Pointer<Uint64> outLockedBytes,
    Pointer<Uint64> outFreeBytes,
  ) {
    outVolatileBytes.value = volatileBytes;
    outLockedBytes.value = lockedBytes;
    outFreeBytes.value = freeStorageBytes;
  }

  @override
  void clearUnlockedAudioCache() {
    clearUnlockedCalls += 1;
    volatileBytes = 0;
  }

  @override
  Pointer<Utf8> offlineBulkRedownloadPreflight(int targetTier) {
    final ptr = preflightJsonResponse.toNativeUtf8();
    allocatedNativeStrings.add(ptr);
    return ptr;
  }

  @override
  int offlineBulkRedownloadStart(int targetTier) {
    bulkRedownloadStartTiers.add(targetTier);
    return nextBulkStartResult;
  }

  @override
  void offlineBulkRedownloadCancel() {
    bulkRedownloadCancelCalls += 1;
  }

  @override
  void setAudioQualitySettings({
    required int wifiTier,
    required int cellularTier,
    required bool allowAutoAdjust,
    required bool backgroundCompleteActive,
  }) {
    qualitySettingsCalls.add((
      wifiTier,
      cellularTier,
      allowAutoAdjust ? 1 : 0,
      backgroundCompleteActive ? 1 : 0,
    ));
  }

  @override
  void setNetworkTransport({
    required int transportKind,
    required bool offlineModeActive,
  }) {
    networkTransportCalls.add((transportKind, offlineModeActive ? 1 : 0));
  }

  @override
  void prefetchTrackHead(Pointer<Utf8> trackUri) {
    prefetchedTrackUris.add(trackUri.toDartString());
  }

  @override
  int getNativeAudioCacheBytes() => nativeCacheBytes;

  @override
  void clearNativeAudioCache() {
    clearCacheCalls += 1;
    nativeCacheBytes = 0;
  }

  @override
  void resetUserCaches() {
    resetUserCachesCalls += 1;
    callOrder.add('resetUserCaches');
  }

  @override
  int initDartApiDl(Pointer<Void> data) {
    callOrder.add('initDartApiDl');
    return 0;
  }

  @override
  void setAuthRefreshPort(int port) {
    authRefreshPort = port;
    callOrder.add('setAuthRefreshPort:$port');
  }

  @override
  void setRuntimeTimezone(Pointer<Utf8> timezone) {}

  @override
  void setClientProfile({
    required Pointer<Utf8> clientId,
    required Pointer<Utf8> appPlatform,
    required Pointer<Utf8> appVersion,
    required Pointer<Utf8> userAgent,
    required int sendOriginHeaders,
  }) {
    callOrder.add('setClientProfile');
    clientProfiles.add(
      _RecordedClientProfileCall(
        clientId: clientId.toDartString(),
        appPlatform: appPlatform.toDartString(),
        appVersion: appVersion.toDartString(),
        userAgent: userAgent.toDartString(),
        sendOriginHeaders: sendOriginHeaders,
      ),
    );
  }

  @override
  void setAuthSession({
    required Pointer<Utf8> accessToken,
    required Pointer<Utf8> clientToken,
    required Pointer<Utf8> spDc,
    required Pointer<Utf8> country,
    required Pointer<Utf8> catalogue,
    required Pointer<Utf8> acceptLanguage,
    required Pointer<Utf8> cacheDir,
  }) {
    callOrder.add('setAuthSession');
    authSessions.add(
      _RecordedAuthSessionCall(
        accessToken: accessToken.toDartString(),
        clientToken: clientToken.toDartString(),
        spDc: spDc.toDartString(),
        country: country.toDartString(),
        catalogue: catalogue.toDartString(),
        acceptLanguage: acceptLanguage.toDartString(),
        cacheDir: cacheDir.toDartString(),
      ),
    );
  }
}

final class _FakeTokenStore implements SpotifyTokenStore {
  final Set<void Function()> _listeners = <void Function()>{};
  String? accessToken = 'initial_access_token';
  String? clientToken = 'initial_client_token';
  String? spDc = 'initial_sp_dc_cookie';

  @override
  void addChangeListener(void Function() listener) {
    _listeners.add(listener);
  }

  @override
  void removeChangeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  int get listenerCount => _listeners.length;

  void notify() {
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }

  @override
  Future<String?> getAccessToken() async => accessToken;

  @override
  Future<String?> getClientToken() async => clientToken;

  @override
  Future<String?> getSpDc() async => spDc;

  @override
  Future<void> clearAll() async {
    accessToken = null;
    clientToken = null;
    spDc = null;
  }

  @override
  Future<void> deleteClientToken() async {
    clientToken = null;
  }

  @override
  Future<
      ({
        String? avatarUrl,
        String? country,
        String displayName,
        String? product,
        String username,
      })?> getCachedProfile() async => null;

  String? username;
  @override
  Future<String?> getUsername() async => username;

  @override
  Future<bool> hasSpDc() async => spDc != null;

  @override
  Future<bool> hasValidAccessToken() async => accessToken != null;

  @override
  Future<bool> isAccessTokenExpired() async => false;

  @override
  Future<bool> isClientTokenExpired() async => false;

  @override
  Future<void> saveAccessToken(String token, {int lifetimeMs = 3600000}) async {
    accessToken = token;
  }

  @override
  Future<void> saveClientToken(
    String token, {
    int lifetimeMs = 86400000,
  }) async {
    clientToken = token;
  }

  @override
  Future<void> saveProfile({
    required String username,
    required String displayName,
    String? avatarUrl,
    String? country,
    String? product,
  }) async {}

  @override
  Future<void> saveSpDc(String value) async {
    spDc = value;
  }

  @override
  Future<void> saveUsername(String username) async {}
}

final class _FakeAuthSessionProvider implements AuthSessionProvider {
  final _FakeTokenStore tokenStore;
  AuthClientProfileConfig profileConfig =
      AuthClientProfileConfig.webPlayerDefault;

  int refreshAccessTokenCalls = 0;
  int getClientTokenCalls = 0;
  int forceRefreshClientTokenCalls = 0;

  String? nextRefreshedAccessToken = 'refreshed_access_token';
  String? nextClientToken = 'fresh_client_token';
  String? nextForcedClientToken = 'forced_client_token';

  _FakeAuthSessionProvider(this.tokenStore);

  @override
  Future<String?> getAccessToken() async => tokenStore.accessToken;

  @override
  Future<String?> getClientToken() async {
    getClientTokenCalls += 1;
    if (nextClientToken != null) {
      tokenStore.clientToken = nextClientToken;
    }
    return tokenStore.clientToken;
  }

  @override
  Future<String?> refreshAccessToken() async {
    refreshAccessTokenCalls += 1;
    tokenStore.accessToken = nextRefreshedAccessToken;
    return nextRefreshedAccessToken;
  }

  @override
  Future<String?> forceRefreshClientToken() async {
    forceRefreshClientTokenCalls += 1;
    tokenStore.clientToken = nextForcedClientToken;
    return nextForcedClientToken;
  }

  @override
  Future<String> getActiveClientId() async => profileConfig.clientId;

  @override
  Future<AuthClientProfile> getActiveClientProfile() async =>
      profileConfig.profile;

  @override
  Future<AuthClientProfileConfig> getActiveClientProfileConfig() async =>
      profileConfig;
}

final class _NoopDataPool implements DataPool {
  final List<String>? eventLog;
  int ensureDiskLoadedCalls = 0;
  bool failNextEnsureDiskLoaded = false;

  _NoopDataPool({this.eventLog});

  @override
  void resetForUserChange() {}

  @override
  void dispose() {}

  @override
  Future<void> ensureDiskLoaded() async {
    ensureDiskLoadedCalls += 1;
    eventLog?.add('ensureDiskLoaded');
    if (failNextEnsureDiskLoaded) {
      failNextEnsureDiskLoaded = false;
      throw StateError('disk warm-up failed');
    }
  }

  @override
  T? getTrait<T extends Trait>(String uri) => null;

  @override
  Map<String, Trait>? getTraits(String uri) => null;

  @override
  bool hasRequiredTraits(String uri, DataStatement statement) => false;

  @override
  void ingestBatch(Map<String, Map<String, Trait>> batch) {}

  @override
  void ingestCells(Map<CellKey, Trait> cells) {}

  @override
  void ingestRawPayloads(Map<(int, String), Uint8List> rawPayloads) {}

  @override
  void ingestTraits(String uri, Map<String, Trait> traits) {}

  @override
  bool isKindResolved(String uri, int kind) => false;

  @override
  Future<void> loadBatch({
    required List<String> uris,
    required DataStatement statement,
  }) async {}

  @override
  Stream<Map<String, Trait>> watchEntity(String uri) =>
      const Stream<Map<String, Trait>>.empty();
}

void main() {
  group('NativePlaybackSessionBridge', () {
    test('NativeAuthRefreshReason.tryFromCode maps reason codes 1, 2, 3 and rejects unknown codes', () {
      expect(
        NativeAuthRefreshReason.tryFromCode(1),
        equals(NativeAuthRefreshReason.accessToken401),
      );
      expect(
        NativeAuthRefreshReason.tryFromCode(2),
        equals(NativeAuthRefreshReason.clientTokenError),
      );
      expect(
        NativeAuthRefreshReason.tryFromCode(3),
        equals(NativeAuthRefreshReason.dealerWs401),
      );
      expect(NativeAuthRefreshReason.tryFromCode(0), isNull);
      expect(NativeAuthRefreshReason.tryFromCode(4), isNull);
      expect(NativeAuthRefreshReason.tryFromCode(-1), isNull);
    });

    test('init() and syncSessionToNative() push setClientProfile strictly before setAuthSession, and clearNativeAuthSession() resets cleanly', () async {
      final ffi = _BridgeFakeFfiBindings();
      final tokenStore = _FakeTokenStore();
      final authProvider = _FakeAuthSessionProvider(tokenStore);
      final runtimeContext = RuntimeContext(
        country: 'DE',
        catalogue: 'premium',
        acceptLanguage: 'de-DE',
      );
      final bridge = NativePlaybackSessionBridge(
        authSessionProvider: authProvider,
        tokenStore: tokenStore,
        runtimeContext: runtimeContext,
        refreshMutex: TokenRefreshMutex(),
        dataPool: _NoopDataPool(),
        ffi: ffi,
        cacheDirResolver: () async => '/tmp/musify_test_cache',
      );

      await bridge.init();

      expect(ffi.authRefreshPort, isNonZero);
      expect(tokenStore.listenerCount, equals(1));
      expect(
        ffi.callOrder,
        containsAllInOrder(<String>[
          'initDartApiDl',
          'setClientProfile',
          'setAuthSession',
        ]),
      );
      expect(ffi.clientProfiles, hasLength(1));
      expect(
        ffi.clientProfiles.single.clientId,
        equals(AuthClientProfileConfig.webPlayerClientId),
      );
      expect(ffi.clientProfiles.single.appPlatform, equals('WebPlayer'));
      expect(ffi.clientProfiles.single.sendOriginHeaders, equals(1));

      expect(ffi.authSessions, hasLength(1));
      expect(
        ffi.authSessions.single.accessToken,
        equals('initial_access_token'),
      );
      expect(
        ffi.authSessions.single.clientToken,
        equals('initial_client_token'),
      );
      expect(ffi.authSessions.single.spDc, equals('initial_sp_dc_cookie'));
      expect(ffi.authSessions.single.country, equals('DE'));
      expect(ffi.authSessions.single.catalogue, equals('premium'));
      expect(ffi.authSessions.single.acceptLanguage, equals('de-DE'));
      expect(
        ffi.authSessions.single.cacheDir,
        equals('/tmp/musify_test_cache'),
      );

      // Switch to Android profile and syncAuthSession()
      authProvider.profileConfig = AuthClientProfileConfig.androidDefault;
      tokenStore.accessToken = 'android_at';
      tokenStore.clientToken = 'android_ct';
      await bridge.syncAuthSession();

      expect(ffi.clientProfiles.last.clientId, equals('9a8d2f0ce77a4e248bb71fefcb557637'));
      expect(ffi.clientProfiles.last.appPlatform, equals('Android'));
      expect(ffi.clientProfiles.last.sendOriginHeaders, equals(0));
      expect(ffi.authSessions.last.accessToken, equals('android_at'));
      expect(ffi.authSessions.last.clientToken, equals('android_ct'));

      // clearNativeAuthSession resets profile to webPlayerDefault and clears tokens + market/catalogue
      await bridge.clearNativeAuthSession();
      expect(
        ffi.clientProfiles.last.clientId,
        equals(AuthClientProfileConfig.webPlayerClientId),
      );
      expect(ffi.clientProfiles.last.sendOriginHeaders, equals(1));
      expect(ffi.authSessions.last.accessToken, isEmpty);
      expect(ffi.authSessions.last.clientToken, isEmpty);
      expect(ffi.authSessions.last.spDc, isEmpty);
      expect(ffi.authSessions.last.country, isEmpty);
      expect(ffi.authSessions.last.catalogue, isEmpty);

      // resetUserCaches invokes FFI reset in FIFO order
      await bridge.resetUserCaches();
      expect(ffi.resetUserCachesCalls, equals(1));
      expect(ffi.callOrder.last, equals('resetUserCaches'));

      bridge.dispose();
      expect(ffi.authRefreshPort, equals(0));
      expect(tokenStore.listenerCount, equals(0));
    });

    test('dispatches native auth refresh reason codes 1 (accessToken401), 2 (clientTokenError), and 3 (dealerWs401) and surfaces failures', () async {
      final ffi = _BridgeFakeFfiBindings();
      final tokenStore = _FakeTokenStore();
      final authProvider = _FakeAuthSessionProvider(tokenStore);
      final bridge = NativePlaybackSessionBridge(
        authSessionProvider: authProvider,
        tokenStore: tokenStore,
        runtimeContext: RuntimeContext(),
        refreshMutex: TokenRefreshMutex(),
        dataPool: _NoopDataPool(),
        ffi: ffi,
        cacheDirResolver: () async => '/tmp/musify_test_cache',
      );
      addTearDown(bridge.dispose);

      await bridge.init();
      final failures = <NativeAuthRefreshFailure>[];
      final failureSub = bridge.refreshFailures.listen(failures.add);
      addTearDown(failureSub.cancel);

      // Reason 1: access_token_401 -> refreshAccessToken() + getClientToken() + sync
      authProvider.nextRefreshedAccessToken = 'at_after_401';
      authProvider.nextClientToken = 'ct_after_401';
      await bridge.handleNativeAuthRefresh(
        NativeAuthRefreshReason.accessToken401,
      );
      expect(authProvider.refreshAccessTokenCalls, equals(1));
      expect(authProvider.getClientTokenCalls, equals(1));
      expect(authProvider.forceRefreshClientTokenCalls, equals(0));
      expect(ffi.authSessions.last.accessToken, equals('at_after_401'));
      expect(ffi.authSessions.last.clientToken, equals('ct_after_401'));

      // Reason 2: client_token_error -> forceRefreshClientToken() ONLY + sync
      authProvider.nextForcedClientToken = 'ct_forced_after_error';
      await bridge.handleNativeAuthRefresh(
        NativeAuthRefreshReason.clientTokenError,
      );
      expect(authProvider.refreshAccessTokenCalls, equals(1));
      expect(authProvider.forceRefreshClientTokenCalls, equals(1));
      expect(ffi.authSessions.last.clientToken, equals('ct_forced_after_error'));

      // Reason 3 via ReceivePort (dealer_ws_401) -> refreshAccessToken() + getClientToken() + sync
      authProvider.nextRefreshedAccessToken = 'at_after_dealer_401';
      authProvider.nextClientToken = 'ct_after_dealer_401';
      final sendPort = bridge.authRefreshSendPort;
      expect(sendPort, isNotNull);
      if (sendPort != null) {
        sendPort.send(3);
      }
      await pumpEventQueue();
      expect(authProvider.refreshAccessTokenCalls, equals(2));
      expect(authProvider.getClientTokenCalls, equals(2));
      expect(ffi.authSessions.last.accessToken, equals('at_after_dealer_401'));

      // Failure case: empty token emits NativeAuthRefreshFailure
      authProvider.nextForcedClientToken = '';
      await bridge.handleNativeAuthRefresh(
        NativeAuthRefreshReason.clientTokenError,
      );
      expect(failures, hasLength(1));
      expect(
        failures.single.reason,
        equals(NativeAuthRefreshReason.clientTokenError),
      );
    });

    test('warms Kodiak disk cache via DataPool.ensureDiskLoaded() strictly before syncSessionToNative() and retries cleanly after error', () async {
      final ffi = _BridgeFakeFfiBindings();
      final tokenStore = _FakeTokenStore();
      final authProvider = _FakeAuthSessionProvider(tokenStore);
      final dataPool = _NoopDataPool(eventLog: ffi.callOrder);
      final bridge = NativePlaybackSessionBridge(
        authSessionProvider: authProvider,
        tokenStore: tokenStore,
        runtimeContext: RuntimeContext(),
        refreshMutex: TokenRefreshMutex(),
        dataPool: dataPool,
        ffi: ffi,
        cacheDirResolver: () async => '/tmp/musify_test_cache',
      );
      addTearDown(bridge.dispose);

      await bridge.init();
      expect(dataPool.ensureDiskLoadedCalls, equals(1));
      expect(
        ffi.callOrder,
        containsAllInOrder(<String>[
          'ensureDiskLoaded',
          'setClientProfile',
          'setAuthSession',
        ]),
      );

      // Subsequent syncs coalesce onto the completed warm-up future without re-loading disk.
      await bridge.syncSessionToNative();
      expect(dataPool.ensureDiskLoadedCalls, equals(1));

      // Separate bridge where initial disk warm-up fails: resets future and retries on next sync.
      final ffi2 = _BridgeFakeFfiBindings();
      final dataPool2 = _NoopDataPool(eventLog: ffi2.callOrder)
        ..failNextEnsureDiskLoaded = true;
      final bridge2 = NativePlaybackSessionBridge(
        authSessionProvider: authProvider,
        tokenStore: tokenStore,
        runtimeContext: RuntimeContext(),
        refreshMutex: TokenRefreshMutex(),
        dataPool: dataPool2,
        ffi: ffi2,
        cacheDirResolver: () async => '/tmp/musify_test_cache',
      );
      addTearDown(bridge2.dispose);

      await bridge2.init();
      // Initial init failed warm-up -> reset future -> _executeSyncSessionToNative retried immediately!
      expect(dataPool2.ensureDiskLoadedCalls, equals(2));
      expect(ffi2.authSessions, hasLength(1));
    });

    test('coalesces burst credential + RuntimeContext changes and re-warms Kodiak after resetUserCaches()', () async {
      final ffi = _BridgeFakeFfiBindings();
      final tokenStore = _FakeTokenStore();
      final authProvider = _FakeAuthSessionProvider(tokenStore);
      final runtimeContext = RuntimeContext(
        country: 'US',
        catalogue: 'free',
        acceptLanguage: 'en-US',
      );
      final dataPool = _NoopDataPool(eventLog: ffi.callOrder);
      final bridge = NativePlaybackSessionBridge(
        authSessionProvider: authProvider,
        tokenStore: tokenStore,
        runtimeContext: runtimeContext,
        refreshMutex: TokenRefreshMutex(),
        dataPool: dataPool,
        ffi: ffi,
        cacheDirResolver: () async => '/tmp/musify_test_cache',
      );
      addTearDown(bridge.dispose);

      await bridge.init();
      expect(ffi.authSessions, hasLength(1));
      expect(dataPool.ensureDiskLoadedCalls, equals(1));

      // Clear + reset caches for account switch
      await bridge.clearNativeAuthSession();
      await bridge.resetUserCaches();
      expect(ffi.authSessions, hasLength(2));
      expect(ffi.authSessions.last.country, isEmpty);
      expect(ffi.authSessions.last.catalogue, isEmpty);
      expect(ffi.resetUserCachesCalls, equals(1));

      // Atomic account switch burst: tokenStore + runtimeContext + explicit sync
      tokenStore.accessToken = 'user_b_at';
      tokenStore.clientToken = 'user_b_ct';
      tokenStore.spDc = 'user_b_sp_dc';
      tokenStore.notify();
      runtimeContext.updateFromProfile(userCountry: 'JP', product: 'premium');
      await bridge.syncSessionToNative();
      await pumpEventQueue();

      // Must push Account B exactly ONCE (no double-sync!) and re-warm Kodiak disk cache
      expect(ffi.authSessions, hasLength(3));
      expect(ffi.authSessions.last.accessToken, equals('user_b_at'));
      expect(ffi.authSessions.last.country, equals('JP'));
      expect(ffi.authSessions.last.catalogue, equals('premium'));
      expect(dataPool.ensureDiskLoadedCalls, equals(2));
    });

    test('getLiveClientProfileHeaders() includes Origin and Referer only when profile.sendOriginHeaders is true', () async {
      final ffi = _BridgeFakeFfiBindings();
      final tokenStore = _FakeTokenStore();
      final authProvider = _FakeAuthSessionProvider(tokenStore);
      final bridge = NativePlaybackSessionBridge(
        authSessionProvider: authProvider,
        tokenStore: tokenStore,
        runtimeContext: RuntimeContext(),
        refreshMutex: TokenRefreshMutex(),
        dataPool: _NoopDataPool(),
        ffi: ffi,
        cacheDirResolver: () async => '/tmp/musify_test_cache',
      );
      addTearDown(bridge.dispose);

      authProvider.profileConfig = AuthClientProfileConfig.webPlayerDefault;
      final webHeaders = await bridge.getLiveClientProfileHeaders();
      expect(webHeaders['app-platform'], equals('WebPlayer'));
      expect(webHeaders['Origin'], equals('https://open.spotify.com'));
      expect(webHeaders['Referer'], equals('https://open.spotify.com/'));

      authProvider.profileConfig = AuthClientProfileConfig.androidDefault;
      final androidHeaders = await bridge.getLiveClientProfileHeaders();
      expect(androidHeaders['app-platform'], equals('Android'));
      expect(androidHeaders.containsKey('Origin'), isFalse);
      expect(androidHeaders.containsKey('Referer'), isFalse);
    });

    test('forwards audio quality settings, network transport, head prefetch, and cache controls to FFI', () async {
      final ffi = _BridgeFakeFfiBindings();
      final tokenStore = _FakeTokenStore();
      final authProvider = _FakeAuthSessionProvider(tokenStore);
      final bridge = NativePlaybackSessionBridge(
        authSessionProvider: authProvider,
        tokenStore: tokenStore,
        runtimeContext: RuntimeContext(),
        refreshMutex: TokenRefreshMutex(),
        dataPool: _NoopDataPool(),
        ffi: ffi,
        cacheDirResolver: () async => '/tmp/musify_test_cache',
      );
      addTearDown(bridge.dispose);

      await bridge.init();

      const quality = AudioQualitySettings(
        wifiQuality: StreamQualityTier.veryHigh,
        cellularQuality: StreamQualityTier.normal,
        allowAutoAdjust: false,
        backgroundCompleteActiveTrack: true,
      );
      bridge.setAudioQualitySettings(quality);
      expect(ffi.qualitySettingsCalls, equals(<(int, int, int, int)>[(4, 2, 0, 1)]));

      bridge.setNetworkTransport(
        transport: NativeNetworkTransportKind.cellular,
        offlineModeActive: true,
      );
      expect(ffi.networkTransportCalls, equals(<(int, int)>[(2, 1)]));

      bridge.prefetchTrackHead('spotify:track:abc');
      expect(ffi.prefetchedTrackUris, equals(<String>['spotify:track:abc']));

      expect(bridge.getNativeAudioCacheBytes(), equals(4096));
      bridge.clearNativeAudioCache();
      expect(ffi.clearCacheCalls, equals(1));
      expect(bridge.getNativeAudioCacheBytes(), equals(0));
    });

    test('wraps all 14 offline FFI symbols, syncs active user without purging on account switch, and cleans up ReceivePort', () async {
      final ffi = _BridgeFakeFfiBindings();
      final tokenStore = _FakeTokenStore()..username = 'alice_id';
      final authProvider = _FakeAuthSessionProvider(tokenStore);
      final bridge = NativePlaybackSessionBridge(
        authSessionProvider: authProvider,
        tokenStore: tokenStore,
        runtimeContext: RuntimeContext(),
        refreshMutex: TokenRefreshMutex(),
        dataPool: _NoopDataPool(),
        ffi: ffi,
        cacheDirResolver: () async => '/tmp/musify_test_cache',
      );
      addTearDown(bridge.dispose);

      await bridge.init();
      expect(ffi.offlineSetUsers, equals(<String>['alice_id']));
      expect(ffi.offlinePurgedUsers, isEmpty);

      // Register offline ReceivePort and deliver JSON event
      expect(bridge.startOfflineEventPort(), isTrue);
      expect(ffi.offlinePort, isNonZero);

      final receivedEvents = <String>[];
      final sub = bridge.offlineEventStrings.listen(receivedEvents.add);
      addTearDown(sub.cancel);

      final sendPort = bridge.offlineEventSendPort;
      expect(sendPort, isNotNull);
      sendPort!.send('{"type":"storage","volatileBytes":10,"lockedBytes":20,"freeBytes":30}');
      await pumpEventQueue();
      expect(
        receivedEvents,
        equals(<String>[
          '{"type":"storage","volatileBytes":10,"lockedBytes":20,"freeBytes":30}',
        ]),
      );

      // Forward policy, add/remove context, playability, snapshot, storage stats, clear unlocked, preflight/start/cancel
      bridge.setOfflinePolicy(
        downloadQuality: StreamQualityTier.veryHigh,
        allowCellular: true,
      );
      expect(ffi.offlinePolicies, equals(<(int, bool)>[(4, true)]));

      expect(
        bridge.offlineAddContext('spotify:playlist:p1', <String>[
          'spotify:track:t1',
          'spotify:track:t2',
        ]),
        equals(0),
      );
      expect(ffi.offlineAddedContexts.single.$1, equals('spotify:playlist:p1'));
      expect(
        ffi.offlineAddedContexts.single.$2,
        equals(<String>['spotify:track:t1', 'spotify:track:t2']),
      );

      ffi.playabilityByUri['spotify:track:t1'] = 2;
      expect(bridge.offlineGetTrackPlayability('spotify:track:t1'), equals(2));

      final snapshotJson = bridge.getOfflineSnapshotJson();
      expect(snapshotJson, contains('"userId":"u1"'));
      expect(
        ffi.freedStringAddresses.contains(ffi.allocatedNativeStrings.first.address),
        isTrue,
      );

      final stats = bridge.getOfflineStorageStats();
      expect(stats.volatileBytes, equals(1024));
      expect(stats.lockedBytes, equals(2048));
      expect(stats.freeBytes, equals(99999));

      bridge.clearUnlockedAudioCache();
      expect(ffi.clearUnlockedCalls, equals(1));
      expect(bridge.getOfflineStorageStats().volatileBytes, equals(0));
      expect(bridge.getOfflineStorageStats().lockedBytes, equals(2048));

      final preflightJson = bridge.offlineBulkRedownloadPreflight(
        StreamQualityTier.veryHigh,
      );
      expect(preflightJson, contains('"totalTracks":3'));
      expect(
        ffi.freedStringAddresses.contains(ffi.allocatedNativeStrings.last.address),
        isTrue,
      );

      expect(bridge.offlineBulkRedownloadStart(StreamQualityTier.veryHigh), equals(0));
      expect(ffi.bulkRedownloadStartTiers, equals(<int>[4]));
      bridge.offlineBulkRedownloadCancel();
      expect(ffi.bulkRedownloadCancelCalls, equals(1));

      expect(bridge.offlineRemoveContext('spotify:playlist:p1'), equals(0));
      expect(ffi.offlineRemovedContexts, equals(<String>['spotify:playlist:p1']));
      bridge.offlineRemoveAll();
      expect(ffi.offlineRemoveAllCalls, equals(1));

      // Account switch detaches native user without purging downloads
      await bridge.clearNativeAuthSession();
      expect(ffi.offlineSetUsers, equals(<String>['alice_id', '']));
      expect(ffi.offlinePurgedUsers, isEmpty);

      // Explicit purgeUserDownloads purges only target user
      await bridge.purgeUserDownloads('alice_id');
      expect(ffi.offlinePurgedUsers, equals(<String>['alice_id']));

      bridge.dispose();
      expect(ffi.offlinePort, equals(0));
    });
  });
}
