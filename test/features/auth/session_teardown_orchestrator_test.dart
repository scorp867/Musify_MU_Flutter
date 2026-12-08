import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/audio/native_playback_session_bridge.dart';
import 'package:musify_mu/core/cache/app_cache_manager.dart';
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool.dart';
import 'package:musify_mu/core/kodiak/statement/data_statement.dart';
import 'package:musify_mu/core/kodiak/table/cell_key.dart';
import 'package:musify_mu/core/network/spotify/auth/platform_cookie_service.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_store.dart';
import 'package:musify_mu/features/auth/application/session_teardown_orchestrator.dart';
import 'package:musify_mu/features/auth/data/account_vault_repository.dart';
import 'package:musify_mu/features/auth/domain/entities/saved_account.dart';
import 'package:musify_mu/features/auth/domain/entities/session_end_reason.dart';
import 'package:musify_mu/features/home_feed/domain/models/traits.dart';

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

final class _SpyCookieService extends Fake implements PlatformCookieService {
  final List<String> log;

  _SpyCookieService(this.log);

  @override
  Future<void> clearWebSession() async {
    log.add('cookieService.clearWebSession');
  }
}

final class _SpyCacheManager extends AppCacheManager {
  final List<String> log;
  final List<String> purgedUsers = <String>[];

  _SpyCacheManager(this.log);

  @override
  void clearUser() {
    log.add('cacheManager.clearUser');
    super.clearUser();
  }

  @override
  Future<void> purgeUser(String userId) async {
    log.add('cacheManager.purgeUser:$userId');
    purgedUsers.add(userId);
  }
}

final class _SpyDataPool implements DataPool {
  final List<String> log;

  _SpyDataPool(this.log);

  @override
  void resetForUserChange() {
    log.add('dataPool.resetForUserChange');
  }

  @override
  Future<void> ensureDiskLoaded() async {}

  @override
  T? getTrait<T extends Trait>(String uri) => null;

  @override
  Map<String, Trait>? getTraits(String uri) => null;

  @override
  bool hasRequiredTraits(String uri, DataStatement statement) => false;

  @override
  bool isKindResolved(String uri, int kind) => false;

  @override
  Stream<Map<String, Trait>> watchEntity(String uri) =>
      const Stream<Map<String, Trait>>.empty();

  @override
  void ingestTraits(String uri, Map<String, Trait> traits) {}

  @override
  void ingestBatch(Map<String, Map<String, Trait>> batch) {}

  @override
  void ingestCells(Map<CellKey, Trait> cells) {}

  @override
  void ingestRawPayloads(Map<(int, String), Uint8List> rawPayloads) {}

  @override
  Future<void> loadBatch({
    required List<String> uris,
    required DataStatement statement,
  }) async {}

  @override
  void dispose() {}
}

final class _SpyNativeBridge extends Fake
    implements NativePlaybackSessionBridge {
  final List<String> log;
  final List<String> purgedDownloadUsers = <String>[];

  _SpyNativeBridge(this.log);

  @override
  Future<void> resetUserCaches() async {
    log.add('nativeBridge.resetUserCaches');
  }

  @override
  Future<void> clearNativeAuthSession() async {
    log.add('nativeBridge.clearNativeAuthSession');
  }

  @override
  Future<void> purgeUserDownloads(String userId) async {
    log.add('nativeBridge.purgeUserDownloads:$userId');
    purgedDownloadUsers.add(userId);
  }
}

StoredAccountRecord _makeAccount(String userId, String name, int ts) {
  return StoredAccountRecord.validated(
    account: SavedAccount.validated(
      userId: userId,
      displayName: name,
      lastAccessTimestampMs: ts,
    ),
    spDc: 'AQB_COOKIE_${userId}_123456789',
  );
}

void main() {
  group('SessionTeardownOrchestrator', () {
    test('userInitiatedLogout executes full ordered teardown, removes ONLY active account from vault, and purges ONLY its disk cache', () async {
      final log = <String>[];
      final storage = _InMemorySecureStorage();
      final tokenStore = SpotifyTokenStore(storage: storage);
      final accountVault = AccountVaultRepository(storage: storage);
      final cacheManager = _SpyCacheManager(log);
      final runtimeContext = RuntimeContext(country: 'GB', catalogue: 'premium');
      final dataPool = _SpyDataPool(log);
      final nativeBridge = _SpyNativeBridge(log);
      final cookieService = _SpyCookieService(log);

      await accountVault.upsertAccount(_makeAccount('alice', 'Alice', 2000));
      await accountVault.upsertAccount(_makeAccount('bob', 'Bob', 1000));
      await tokenStore.replaceActiveSession(
        spDc: 'AQB_COOKIE_alice_123456789',
        accessToken: 'TOKEN_A',
        accessTokenExpiryMs: 1700010000000,
        username: 'alice',
        displayName: 'Alice',
        country: 'GB',
        product: 'premium',
      );
      await cacheManager.setUser('alice');

      var tokenStoreNotifyCount = 0;
      tokenStore.addChangeListener(() {
        tokenStoreNotifyCount += 1;
      });

      final orchestrator = SessionTeardownOrchestrator(
        cookieService: cookieService,
        tokenStore: tokenStore,
        accountVault: accountVault,
        cacheManager: cacheManager,
        runtimeContext: runtimeContext,
        dataPool: dataPool,
        nativePlaybackSessionBridge: nativeBridge,
        clearPendingNetworkRequests: () => log.add('network.clearPending'),
        stopPlaybackAndClearQueue: () async => log.add('playback.stop'),
        teardownConnectSession: () async => log.add('connect.teardown'),
        clearPlaylistMemoryCache: () => log.add('playlist.clearMemoryCache'),
        clearLyricsCache: () => log.add('lyrics.clearCache'),
        clearUserProfileCache: () => log.add('userProfile.clearMemoryCache'),
      );

      await orchestrator.teardown(
        reason: SessionEndReason.userInitiatedLogout,
        outgoingUserId: 'alice',
      );

      expect(
        log,
        equals(<String>[
          'connect.teardown',
          'playback.stop',
          'network.clearPending',
          'cookieService.clearWebSession',
          'nativeBridge.resetUserCaches',
          'nativeBridge.clearNativeAuthSession',
          'dataPool.resetForUserChange',
          'playlist.clearMemoryCache',
          'lyrics.clearCache',
          'userProfile.clearMemoryCache',
          'cacheManager.clearUser',
          'cacheManager.purgeUser:alice',
          'nativeBridge.purgeUserDownloads:alice',
        ]),
      );
      expect(nativeBridge.purgedDownloadUsers, equals(<String>['alice']));

      // Silent active token clear never triggered spurious double-sync listener!
      expect(tokenStoreNotifyCount, equals(0));
      expect(await tokenStore.getSpDc(), isNull);
      expect(await tokenStore.getAccessToken(), isNull);

      // RuntimeContext reset to neutral defaults.
      expect(runtimeContext.country, equals(RuntimeContext.defaultCountry));
      expect(runtimeContext.catalogue, equals(RuntimeContext.defaultCatalogue));

      // AppCacheManager unpinned.
      expect(cacheManager.currentUserId, isNull);
      expect(cacheManager.purgedUsers, equals(<String>['alice']));

      // ONLY alice was removed from vault; bob remains intact!
      expect(await accountVault.getRecord('alice'), isNull);
      expect(await accountVault.getRecord('bob'), isNotNull);
    });

    test('accountSwitching executes full teardown while PRESERVING outgoing account in vault AND disk cache', () async {
      final log = <String>[];
      final storage = _InMemorySecureStorage();
      final tokenStore = SpotifyTokenStore(storage: storage);
      final accountVault = AccountVaultRepository(storage: storage);
      final cacheManager = _SpyCacheManager(log);
      final runtimeContext = RuntimeContext(country: 'DE', catalogue: 'premium');
      final dataPool = _SpyDataPool(log);
      final nativeBridge = _SpyNativeBridge(log);
      final cookieService = _SpyCookieService(log);

      await accountVault.upsertAccount(_makeAccount('alice', 'Alice', 2000));
      await accountVault.upsertAccount(_makeAccount('bob', 'Bob', 1000));
      await tokenStore.replaceActiveSession(
        spDc: 'AQB_COOKIE_alice_123456789',
        accessToken: 'TOKEN_A',
        accessTokenExpiryMs: 1700010000000,
        username: 'alice',
        displayName: 'Alice',
      );
      await cacheManager.setUser('alice');

      final orchestrator = SessionTeardownOrchestrator(
        cookieService: cookieService,
        tokenStore: tokenStore,
        accountVault: accountVault,
        cacheManager: cacheManager,
        runtimeContext: runtimeContext,
        dataPool: dataPool,
        nativePlaybackSessionBridge: nativeBridge,
        clearPendingNetworkRequests: () => log.add('network.clearPending'),
        stopPlaybackAndClearQueue: () async => log.add('playback.stop'),
        teardownConnectSession: () async => log.add('connect.teardown'),
        clearPlaylistMemoryCache: () => log.add('playlist.clearMemoryCache'),
        clearLyricsCache: () => log.add('lyrics.clearCache'),
      );

      await orchestrator.teardown(
        reason: SessionEndReason.accountSwitching,
        outgoingUserId: 'alice',
      );

      // All runtime/native/in-memory state cleared, ZERO disk purge!
      expect(log, contains('playback.stop'));
      expect(log, contains('connect.teardown'));
      expect(log, contains('network.clearPending'));
      expect(log, contains('cookieService.clearWebSession'));
      expect(log, contains('nativeBridge.resetUserCaches'));
      expect(log, contains('nativeBridge.clearNativeAuthSession'));
      expect(log, contains('dataPool.resetForUserChange'));
      expect(log, contains('playlist.clearMemoryCache'));
      expect(log, contains('lyrics.clearCache'));
      expect(log, contains('cacheManager.clearUser'));
      expect(cacheManager.purgedUsers, isEmpty);
      expect(nativeBridge.purgedDownloadUsers, isEmpty);

      // BOTH alice and bob remain in encrypted vault!
      expect(await accountVault.getRecord('alice'), isNotNull);
      expect(await accountVault.getRecord('bob'), isNotNull);
      expect(await tokenStore.getSpDc(), isNull);
    });

    test('continues clearing security-critical tokens and vault even if playback stop throws', () async {
      final log = <String>[];
      final storage = _InMemorySecureStorage();
      final tokenStore = SpotifyTokenStore(storage: storage);
      final accountVault = AccountVaultRepository(storage: storage);
      final cacheManager = _SpyCacheManager(log);
      final runtimeContext = RuntimeContext();
      final dataPool = _SpyDataPool(log);
      final nativeBridge = _SpyNativeBridge(log);
      final cookieService = _SpyCookieService(log);

      await accountVault.upsertAccount(_makeAccount('alice', 'Alice', 2000));
      await tokenStore.replaceActiveSession(
        spDc: 'AQB_COOKIE_alice_123456789',
        accessToken: 'TOKEN_A',
        accessTokenExpiryMs: 1700010000000,
        username: 'alice',
        displayName: 'Alice',
      );

      final orchestrator = SessionTeardownOrchestrator(
        cookieService: cookieService,
        tokenStore: tokenStore,
        accountVault: accountVault,
        cacheManager: cacheManager,
        runtimeContext: runtimeContext,
        dataPool: dataPool,
        nativePlaybackSessionBridge: nativeBridge,
        clearPendingNetworkRequests: () => log.add('network.clearPending'),
        stopPlaybackAndClearQueue: () async {
          throw StateError('Simulated playback stop failure');
        },
      );

      await orchestrator.teardown(
        reason: SessionEndReason.userInitiatedLogout,
        outgoingUserId: 'alice',
      );

      expect(await tokenStore.getSpDc(), isNull);
      expect(await accountVault.getRecord('alice'), isNull);
      expect(cacheManager.purgedUsers, equals(<String>['alice']));
      expect(log, contains('cookieService.clearWebSession'));
      expect(log, contains('nativeBridge.resetUserCaches'));
    });

    test('clearWebSessionOnly delegates directly to PlatformCookieService without clearing tokens or vault', () async {
      final log = <String>[];
      final storage = _InMemorySecureStorage();
      final tokenStore = SpotifyTokenStore(storage: storage);
      final accountVault = AccountVaultRepository(storage: storage);
      final cacheManager = _SpyCacheManager(log);
      final runtimeContext = RuntimeContext();
      final dataPool = _SpyDataPool(log);
      final nativeBridge = _SpyNativeBridge(log);
      final cookieService = _SpyCookieService(log);

      await accountVault.upsertAccount(_makeAccount('alice', 'Alice', 2000));
      await tokenStore.replaceActiveSession(
        spDc: 'AQB_COOKIE_alice_123456789',
        accessToken: 'TOKEN_A',
        accessTokenExpiryMs: 1700010000000,
        username: 'alice',
        displayName: 'Alice',
      );

      final orchestrator = SessionTeardownOrchestrator(
        cookieService: cookieService,
        tokenStore: tokenStore,
        accountVault: accountVault,
        cacheManager: cacheManager,
        runtimeContext: runtimeContext,
        dataPool: dataPool,
        nativePlaybackSessionBridge: nativeBridge,
        clearPendingNetworkRequests: () {},
      );

      await orchestrator.clearWebSessionOnly();

      expect(log, equals(<String>['cookieService.clearWebSession']));
      expect(await tokenStore.getAccessToken(), equals('TOKEN_A'));
      expect(await accountVault.getRecord('alice'), isNotNull);
    });

    test('permanentAuthFailure purges outgoing user downloads while addingAccount preserves them', () async {
      final log = <String>[];
      final storage = _InMemorySecureStorage();
      final tokenStore = SpotifyTokenStore(storage: storage);
      final accountVault = AccountVaultRepository(storage: storage);
      final cacheManager = _SpyCacheManager(log);
      final runtimeContext = RuntimeContext();
      final dataPool = _SpyDataPool(log);
      final nativeBridge = _SpyNativeBridge(log);
      final cookieService = _SpyCookieService(log);

      await accountVault.upsertAccount(_makeAccount('alice', 'Alice', 2000));
      final orchestrator = SessionTeardownOrchestrator(
        cookieService: cookieService,
        tokenStore: tokenStore,
        accountVault: accountVault,
        cacheManager: cacheManager,
        runtimeContext: runtimeContext,
        dataPool: dataPool,
        nativePlaybackSessionBridge: nativeBridge,
        clearPendingNetworkRequests: () {},
      );

      await orchestrator.teardown(
        reason: SessionEndReason.addingAccount,
        outgoingUserId: 'alice',
      );
      expect(nativeBridge.purgedDownloadUsers, isEmpty);
      expect(await accountVault.getRecord('alice'), isNotNull);

      await orchestrator.teardown(
        reason: SessionEndReason.permanentAuthFailure,
        outgoingUserId: 'alice',
      );
      expect(nativeBridge.purgedDownloadUsers, equals(<String>['alice']));
      expect(await accountVault.getRecord('alice'), isNull);
    });
  });
}
