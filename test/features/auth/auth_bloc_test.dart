import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/cache/app_cache_manager.dart';
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_refresher.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_store.dart';
import 'package:musify_mu/core/network/status/network_monitor_service.dart';
import 'package:musify_mu/core/network/status/network_status.dart';
import 'package:musify_mu/features/auth/application/auth_bloc.dart';
import 'package:musify_mu/features/auth/application/auth_event.dart';
import 'package:musify_mu/features/auth/data/account_vault_repository.dart';
import 'package:musify_mu/features/auth/data/spotify_profile_fetcher.dart';
import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';
import 'package:musify_mu/features/auth/domain/entities/saved_account.dart';
import 'package:musify_mu/features/auth/domain/entities/session_end_reason.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';
import 'package:musify_mu/features/auth/domain/interfaces/session_teardown_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

final class InMemorySecureStorage extends Fake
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

class FakeTokenStore extends SpotifyTokenStore {
  final InMemorySecureStorage _backing;
  bool? tokenExpiredOverride;

  FakeTokenStore({InMemorySecureStorage? backing})
      : this._(backing ?? InMemorySecureStorage());

  FakeTokenStore._(this._backing) : super(storage: _backing);

  InMemorySecureStorage get backing => _backing;

  bool get tokenExpired => switch (tokenExpiredOverride) {
        final v? => v,
        null => false,
      };

  set tokenExpired(bool value) {
    tokenExpiredOverride = value;
  }

  void setRawExpiryMs(int expiryMs) {
    _backing.data['spotify_access_token_expiry'] = expiryMs.toString();
  }

  @override
  Future<bool> isAccessTokenExpired() async {
    if (tokenExpiredOverride case final forced?) {
      return forced;
    }
    return super.isAccessTokenExpired();
  }

  @override
  Future<bool> hasValidAccessToken() async {
    final token = await getAccessToken();
    if (token == null) return false;
    return !(await isAccessTokenExpired());
  }
}

class FakeTokenRefresher implements SpotifyTokenRefresher, SpDcTokenRefresher {
  final FakeTokenStore? tokenStore;
  int refreshCallCount = 0;
  final List<String> refreshedSpDcs = <String>[];
  String? refreshReturnValue = 'new_refreshed_token';
  int? nextExpiryEpochMs;
  TokenRefreshOutcome Function(String rawSpDc)? outcomeProvider;

  FakeTokenRefresher({this.tokenStore});

  @override
  Future<String?> refresh() async {
    refreshCallCount += 1;
    final token = refreshReturnValue;
    final store = tokenStore;
    if (token != null && store != null) {
      await store.saveAccessToken(token);
      if (nextExpiryEpochMs case final expiryMs?) {
        store.setRawExpiryMs(expiryMs);
      }
      store.tokenExpiredOverride = false;
    }
    return token;
  }

  @override
  Future<TokenRefreshOutcome> refreshForSpDc(String rawSpDc) async {
    refreshCallCount += 1;
    final normalized = SpotifyTokenStore.normalizeSpDcValue(rawSpDc);
    refreshedSpDcs.add(normalized);
    if (outcomeProvider case final provider?) {
      return provider(normalized);
    }
    final token = refreshReturnValue;
    if (token == null || token.isEmpty) {
      return const TokenRefreshTransientFailure(reason: 'Stubbed null refresh');
    }
    final expiryMs = switch (nextExpiryEpochMs) {
      final int provided => provided,
      null => DateTime.now().millisecondsSinceEpoch + 3600000,
    };
    if (tokenStore case final store?) {
      store.tokenExpiredOverride = false;
    }
    return TokenRefreshSuccess(
      accessToken: token,
      accessTokenExpiryMs: expiryMs,
      normalizedSpDc: normalized,
      clientId: AuthClientProfileConfig.webPlayerClientId,
    );
  }
}

class FakeProfileFetcher
    implements SpotifyProfileFetcher, TokenProfileFetcher {
  SpotifyUser? nextProfile;
  SpotifyUser? Function(String accessToken)? profileByToken;
  int fetchProfileCalls = 0;
  final List<String> fetchedWithTokens = <String>[];

  @override
  Future<SpotifyUser?> fetchProfile() async {
    fetchProfileCalls += 1;
    return nextProfile;
  }

  @override
  Future<SpotifyUser?> fetchProfileWithToken(String accessToken) async {
    fetchedWithTokens.add(accessToken);
    if (profileByToken case final resolver?) {
      return resolver(accessToken);
    }
    return nextProfile;
  }
}

final class RecordedTeardownCall {
  final SessionEndReason reason;
  final String? outgoingUserId;

  const RecordedTeardownCall({
    required this.reason,
    required this.outgoingUserId,
  });
}

final class FakeSessionTeardownService implements SessionTeardownService {
  final SpotifyTokenStore tokenStore;
  final AccountVaultRepository accountVault;
  final RuntimeContext runtimeContext;

  int clearWebSessionCalls = 0;
  final List<RecordedTeardownCall> teardownCalls = <RecordedTeardownCall>[];
  final List<String> purgedDiskUserIds = <String>[];

  FakeSessionTeardownService({
    required this.tokenStore,
    required this.accountVault,
    required this.runtimeContext,
  });

  @override
  Future<void> clearWebSessionOnly() async {
    clearWebSessionCalls += 1;
  }

  @override
  Future<void> teardown({
    required SessionEndReason reason,
    required String? outgoingUserId,
  }) async {
    teardownCalls.add(
      RecordedTeardownCall(reason: reason, outgoingUserId: outgoingUserId),
    );
    clearWebSessionCalls += 1;
    await tokenStore.clearActiveSession(notify: false);
    if (reason.purgesAccountFromVault && outgoingUserId != null) {
      await accountVault.removeAccount(outgoingUserId);
      purgedDiskUserIds.add(outgoingUserId);
    }
  }

  @override
  Future<void> purgeUserDiskCache(String userId) async {
    purgedDiskUserIds.add(userId);
  }
}

class FakeNetworkMonitor implements NetworkMonitorService {
  final StreamController<NetworkStatus> _controller =
      StreamController<NetworkStatus>.broadcast();
  NetworkStatus _current = NetworkStatus.online;

  @override
  NetworkStatus get currentStatus => _current;

  @override
  Stream<NetworkStatus> get statusStream => _controller.stream;

  void emit(NetworkStatus s) {
    _current = s;
    _controller.add(s);
  }

  @override
  void recordLatency(Duration latency) {}

  @override
  void recordTimeout() {}

  @override
  void recordConnectionError() {}

  @override
  void recordSuccess() {}

  @override
  void dispose() {
    unawaited(_controller.close());
  }
}

final class _CapturedTimer implements Timer {
  final Duration duration;
  final void Function() _callback;
  bool _isActive = true;
  bool _isCanceled = false;

  _CapturedTimer(this.duration, this._callback);

  @override
  bool get isActive => _isActive;

  bool get isCanceled => _isCanceled;

  @override
  int get tick => 0;

  @override
  void cancel() {
    _isActive = false;
    _isCanceled = true;
  }

  void fire() {
    if (!_isActive) {
      return;
    }
    _isActive = false;
    _callback();
  }
}

final class _AuthTestHarness {
  final FakeTokenStore tokenStore;
  final FakeTokenRefresher refresher;
  final FakeProfileFetcher profileFetcher;
  final AppCacheManager cacheManager;
  final AccountVaultRepository accountVault;
  final FakeSessionTeardownService teardownService;
  final RuntimeContext runtimeContext;
  final FakeNetworkMonitor networkMonitor;
  int nowMs;

  _AuthTestHarness({
    required this.tokenStore,
    required this.refresher,
    required this.profileFetcher,
    required this.cacheManager,
    required this.accountVault,
    required this.teardownService,
    required this.runtimeContext,
    required this.networkMonitor,
    this.nowMs = 1700000000000,
  });

  AuthBloc createBloc({
    SpotifyUser? initialUser,
    List<SavedAccount> initialOtherAccounts = const <SavedAccount>[],
    List<SavedAccount> initialSavedAccounts = const <SavedAccount>[],
    bool withVault = true,
  }) {
    return AuthBloc(
      tokenStore: tokenStore,
      refresher: refresher,
      profileFetcher: profileFetcher,
      cacheManager: cacheManager,
      accountVault: withVault ? accountVault : null,
      teardownService: withVault ? teardownService : null,
      runtimeContext: runtimeContext,
      networkMonitor: networkMonitor,
      initialUser: initialUser,
      initialOtherAccounts: initialOtherAccounts,
      initialSavedAccounts: initialSavedAccounts,
      nowMsProvider: () => nowMs,
    );
  }
}

StoredAccountRecord _seedRecord({
  required String userId,
  required String displayName,
  required String spDc,
  required int lastAccessMs,
  String? accessToken,
  int? accessTokenExpiryMs,
  String? country,
  String? product,
  int? lastProfileRefreshMs,
}) {
  return StoredAccountRecord.validated(
    account: SavedAccount.validated(
      userId: userId,
      displayName: displayName,
      country: country,
      product: product,
      lastAccessTimestampMs: lastAccessMs,
      lastProfileRefreshTimestampMs: lastProfileRefreshMs,
    ),
    spDc: spDc,
    accessToken: accessToken,
    accessTokenExpiryMs: accessTokenExpiryMs,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues(<String, Object>{});

  group('AuthBloc cold start and token refresh tests', () {
    _AuthTestHarness? activeHarness;

    _AuthTestHarness harness() {
      if (activeHarness case final h?) {
        return h;
      }
      throw StateError('Harness not initialized');
    }

    setUp(() {
      final storage = InMemorySecureStorage();
      final tokenStore = FakeTokenStore(backing: storage);
      final refresher = FakeTokenRefresher(tokenStore: tokenStore);
      final runtimeContext = RuntimeContext();
      var currentNow = 1700000000000;
      late final _AuthTestHarness created;
      final vault = AccountVaultRepository(
        storage: storage,
        nowMsProvider: () => created.nowMs,
      );
      final teardownService = FakeSessionTeardownService(
        tokenStore: tokenStore,
        accountVault: vault,
        runtimeContext: runtimeContext,
      );
      created = _AuthTestHarness(
        tokenStore: tokenStore,
        refresher: refresher,
        profileFetcher: FakeProfileFetcher(),
        cacheManager: AppCacheManager(),
        accountVault: vault,
        teardownService: teardownService,
        runtimeContext: runtimeContext,
        networkMonitor: FakeNetworkMonitor(),
        nowMs: currentNow,
      );
      activeHarness = created;
    });

    tearDown(() {
      if (activeHarness case final h?) {
        h.networkMonitor.dispose();
      }
      activeHarness = null;
    });

    test('initial state is Authenticated directly if initialUser is passed (no flash)', () async {
      final h = harness();
      const initialUser = SpotifyUser(id: 'test_user', displayName: 'Test User');
      final bloc = h.createBloc(initialUser: initialUser);

      expect(bloc.state, isA<Authenticated>());
      expect((bloc.state as Authenticated).user.id, equals('test_user'));
      await bloc.close();
    });

    test('AuthSessionRestored with expired token keeps user Authenticated and refreshes silently without emitting Authenticating', () async {
      final h = harness();
      await h.tokenStore.saveSpDc('sp_dc=valid_cookie_1234567890');
      await h.tokenStore.saveProfile(
        username: 'user_123',
        displayName: 'Cached Name',
      );
      h.tokenStore.tokenExpired = true;

      final bloc = h.createBloc();

      final states = <AuthState>[];
      final sub = bloc.stream.listen(states.add);

      bloc.add(const AuthSessionRestored());
      await pumpEventQueue();

      expect(states.any((s) => s is Authenticating), isFalse);
      expect(bloc.state, isA<Authenticated>());
      expect((bloc.state as Authenticated).user.id, equals('user_123'));
      expect(h.refresher.refreshCallCount, equals(1));
      // Also transparently migrated into encrypted multi-account vault!
      final migrated = await h.accountVault.getRecord('user_123');
      expect(migrated, isNotNull);
      expect(migrated?.account.displayName, equals('Cached Name'));

      await sub.cancel();
      await bloc.close();
    });

    test('network restoration triggers silent token refresh when token is expired', () async {
      final h = harness();
      const initialUser =
          SpotifyUser(id: 'user_123', displayName: 'Cached Name');
      h.tokenStore.tokenExpired = true;

      final bloc = h.createBloc(initialUser: initialUser);

      expect(h.refresher.refreshCallCount, equals(0));

      h.networkMonitor.emit(NetworkStatus.restored);
      await pumpEventQueue();

      expect(h.refresher.refreshCallCount, equals(1));

      await bloc.close();
    });

    test('computeRefreshDelay calculates dynamic delay from expiresAtMs minus 5m lead window', () {
      const nowMs = 1700000000000;

      expect(
        AuthBloc.computeRefreshDelay(expiresAtMs: null, nowMs: nowMs),
        equals(AuthBloc.fallbackRefreshDelay),
      );

      final thirtyFiveMinLater =
          nowMs + const Duration(minutes: 35).inMilliseconds;
      expect(
        AuthBloc.computeRefreshDelay(
          expiresAtMs: thirtyFiveMinLater,
          nowMs: nowMs,
        ),
        equals(const Duration(minutes: 30)),
      );

      final twoMinLater = nowMs + const Duration(minutes: 2).inMilliseconds;
      expect(
        AuthBloc.computeRefreshDelay(expiresAtMs: twoMinLater, nowMs: nowMs),
        equals(AuthBloc.minimumRefreshDelay),
      );

      expect(
        AuthBloc.computeRefreshDelay(expiresAtMs: nowMs - 5000, nowMs: nowMs),
        equals(AuthBloc.minimumRefreshDelay),
      );
    });

    test('proactively schedules and executes token refresh from persisted expiresAtMs', () async {
      final h = harness();
      const baseNowMs = 1700000000000;
      h.nowMs = baseNowMs;
      final capturedTimers = <_CapturedTimer>[];

      await runZoned<Future<void>>(
        () async {
          await h.tokenStore.saveSpDc('sp_dc=valid_cookie_for_timer');
          await h.tokenStore.saveProfile(
            username: 'user_timer',
            displayName: 'Timer User',
          );
          await h.tokenStore.saveAccessToken('initial_token');
          h.tokenStore.setRawExpiryMs(
            baseNowMs + const Duration(minutes: 10).inMilliseconds,
          );
          h.tokenStore.tokenExpiredOverride = false;

          final bloc = h.createBloc();

          bloc.add(const AuthSessionRestored());
          await pumpEventQueue();

          expect(bloc.state, isA<Authenticated>());
          expect(h.refresher.refreshCallCount, equals(0));
          expect(capturedTimers, hasLength(1));
          expect(
            capturedTimers.first.duration,
            equals(const Duration(minutes: 5)),
          );
          expect(capturedTimers.first.isActive, isTrue);

          h.refresher.nextExpiryEpochMs =
              baseNowMs + const Duration(minutes: 65).inMilliseconds;

          capturedTimers.first.fire();
          await pumpEventQueue();

          expect(h.refresher.refreshCallCount, equals(1));
          expect(capturedTimers, hasLength(2));
          expect(
            capturedTimers[1].duration,
            equals(const Duration(minutes: 60)),
          );
          expect(capturedTimers[1].isActive, isTrue);

          bloc.add(const AuthLogoutRequested());
          await pumpEventQueue();

          expect(bloc.state, isA<Unauthenticated>());
          expect(capturedTimers[1].isCanceled, isTrue);
          expect(capturedTimers[1].isActive, isFalse);
          expect(await h.tokenStore.getSpDc(), isNull);

          await bloc.close();
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            if (duration == Duration.zero) {
              return parent.createTimer(zone, duration, callback);
            }
            final timer = _CapturedTimer(duration, callback);
            capturedTimers.add(timer);
            return timer;
          },
        ),
      );
    });
  });

  group('AuthBloc Spotify-parity Multi-Account Switching & Logout', () {
    _AuthTestHarness? activeHarness;

    _AuthTestHarness harness() {
      if (activeHarness case final h?) {
        return h;
      }
      throw StateError('Harness not initialized');
    }

    setUp(() {
      final storage = InMemorySecureStorage();
      final tokenStore = FakeTokenStore(backing: storage);
      final refresher = FakeTokenRefresher(tokenStore: tokenStore);
      final runtimeContext = RuntimeContext();
      late final _AuthTestHarness created;
      final vault = AccountVaultRepository(
        storage: storage,
        nowMsProvider: () => created.nowMs,
      );
      final teardownService = FakeSessionTeardownService(
        tokenStore: tokenStore,
        accountVault: vault,
        runtimeContext: runtimeContext,
      );
      created = _AuthTestHarness(
        tokenStore: tokenStore,
        refresher: refresher,
        profileFetcher: FakeProfileFetcher(),
        cacheManager: AppCacheManager(),
        accountVault: vault,
        teardownService: teardownService,
        runtimeContext: runtimeContext,
        networkMonitor: FakeNetworkMonitor(),
      );
      activeHarness = created;
    });

    tearDown(() {
      if (activeHarness case final h?) {
        h.networkMonitor.dispose();
      }
      activeHarness = null;
    });

    test('Normal Logout removes ONLY active account, purges its cache, and preserves other saved accounts for Account Picker', () async {
      final h = harness();
      final recordA = _seedRecord(
        userId: 'alice',
        displayName: 'Alice',
        spDc: 'AQB_ALICE_COOKIE_123456',
        lastAccessMs: 2000,
      );
      final recordB = _seedRecord(
        userId: 'bob',
        displayName: 'Bob',
        spDc: 'AQB_BOB_COOKIE_654321',
        lastAccessMs: 1000,
      );
      await h.accountVault.upsertAccount(recordA);
      await h.accountVault.upsertAccount(recordB);
      await h.tokenStore.replaceActiveSession(
        spDc: recordA.spDc,
        accessToken: 'TOKEN_A',
        accessTokenExpiryMs: h.nowMs + 3600000,
        username: 'alice',
        displayName: 'Alice',
      );

      final bloc = h.createBloc(
        initialUser: recordA.account.toSpotifyUser(),
        initialOtherAccounts: <SavedAccount>[recordB.account],
      );

      bloc.add(const AuthLogoutRequested());
      await pumpEventQueue();

      expect(h.teardownService.teardownCalls, hasLength(1));
      expect(
        h.teardownService.teardownCalls.single.reason,
        equals(SessionEndReason.userInitiatedLogout),
      );
      expect(
        h.teardownService.teardownCalls.single.outgoingUserId,
        equals('alice'),
      );
      expect(h.teardownService.purgedDiskUserIds, equals(<String>['alice']));
      expect(await h.accountVault.getRecord('alice'), isNull);
      expect(await h.accountVault.getRecord('bob'), isNotNull);

      expect(bloc.state, isA<Unauthenticated>());
      if (bloc.state case final Unauthenticated unauth) {
        expect(unauth.hasSavedAccounts, isTrue);
        expect(
          unauth.savedAccounts.map((a) => a.userId).toList(),
          equals(<String>['bob']),
        );
      }

      await bloc.close();
    });

    test('Normal Logout with last remaining account emits Unauthenticated(savedAccounts: empty) for Welcome screen', () async {
      final h = harness();
      final recordA = _seedRecord(
        userId: 'alice',
        displayName: 'Alice',
        spDc: 'AQB_ALICE_COOKIE_123456',
        lastAccessMs: 2000,
      );
      await h.accountVault.upsertAccount(recordA);

      final bloc = h.createBloc(initialUser: recordA.account.toSpotifyUser());

      bloc.add(const AuthLogoutRequested());
      await pumpEventQueue();

      expect(bloc.state, isA<Unauthenticated>());
      if (bloc.state case final Unauthenticated unauth) {
        expect(unauth.hasSavedAccounts, isFalse);
        expect(unauth.savedAccounts, isEmpty);
      }

      await bloc.close();
    });

    test('Account Switch A -> B validates B BEFORE tearing down A, keeps A in vault & cache, writes B atomically once, and emits switch announcement', () async {
      final h = harness();
      h.nowMs = 1700000500000;
      final recordA = _seedRecord(
        userId: 'alice',
        displayName: 'Alice',
        spDc: 'AQB_ALICE_COOKIE_123456',
        lastAccessMs: 1700000100000,
        country: 'US',
        product: 'premium',
        lastProfileRefreshMs: 1700000490000,
      );
      final recordB = _seedRecord(
        userId: 'bob',
        displayName: 'Bob',
        spDc: 'AQB_BOB_COOKIE_654321',
        lastAccessMs: 1700000200000,
        country: 'GB',
        product: 'free',
        lastProfileRefreshMs: 1700000490000,
      );
      await h.accountVault.upsertAccount(recordA);
      await h.accountVault.upsertAccount(recordB);
      await h.tokenStore.replaceActiveSession(
        spDc: recordA.spDc,
        accessToken: 'TOKEN_A',
        accessTokenExpiryMs: h.nowMs + 3600000,
        username: 'alice',
        displayName: 'Alice',
        country: 'US',
        product: 'premium',
      );

      final callOrder = <String>[];
      h.refresher.outcomeProvider = (rawSpDc) {
        callOrder.add('refresh:$rawSpDc');
        // Teardown must NOT have occurred yet!
        expect(h.teardownService.teardownCalls, isEmpty);
        return TokenRefreshSuccess(
          accessToken: 'FRESH_TOKEN_B',
          accessTokenExpiryMs: h.nowMs + 3600000,
          normalizedSpDc: rawSpDc,
          clientId: AuthClientProfileConfig.webPlayerClientId,
        );
      };

      var storeNotifyCount = 0;
      String? cacheUserAtNotify;
      h.tokenStore.addChangeListener(() {
        storeNotifyCount += 1;
        cacheUserAtNotify = h.cacheManager.currentUserId;
        callOrder.add('store_notify');
      });

      final bloc = h.createBloc(
        initialUser: recordA.account.toSpotifyUser(),
        initialOtherAccounts: <SavedAccount>[recordB.account],
      );
      final emitted = <AuthState>[];
      final sub = bloc.stream.listen(emitted.add);

      bloc.add(const AuthSwitchAccountRequested(targetUserId: 'bob'));
      await pumpEventQueue();

      expect(emitted.first, isA<SwitchingAccount>());
      if (emitted.first case final SwitchingAccount switching) {
        expect(switching.targetAccount.userId, equals('bob'));
        expect(switching.previousUser?.id, equals('alice'));
      }

      expect(bloc.state, isA<Authenticated>());
      if (bloc.state case final Authenticated auth) {
        expect(auth.user.id, equals('bob'));
        expect(auth.user.displayName, equals('Bob'));
        expect(auth.switchAnnouncementName, equals('Bob'));
        expect(auth.switchAnnouncementId, equals(1));
        expect(
          auth.otherAccounts.map((a) => a.userId).toList(),
          equals(<String>['alice']),
        );
      }

      // Teardown ran with accountSwitching (A kept in vault AND disk cache kept!).
      expect(h.teardownService.teardownCalls, hasLength(1));
      expect(
        h.teardownService.teardownCalls.single.reason,
        equals(SessionEndReason.accountSwitching),
      );
      expect(h.teardownService.purgedDiskUserIds, isEmpty);
      expect(await h.accountVault.getRecord('alice'), isNotNull);
      expect(await h.accountVault.getRecord('bob'), isNotNull);
      expect(
        (await h.accountVault.getRecord('alice'))?.account.lastAccessTimestampMs,
        equals(h.nowMs),
      );

      // Atomic batch write emitted exactly ONE store change notification,
      // and AppCacheManager was already bound to Account B when it fired!
      expect(storeNotifyCount, equals(1));
      expect(cacheUserAtNotify, equals('bob'));
      expect(
        callOrder,
        equals(<String>['refresh:AQB_BOB_COOKIE_654321', 'store_notify']),
      );
      expect(await h.tokenStore.getAccessToken(), equals('FRESH_TOKEN_B'));
      expect(h.runtimeContext.country, equals('GB'));
      expect(h.runtimeContext.catalogue, equals('free'));

      await sub.cancel();
      await bloc.close();
    });

    test('Account Switch target PermanentAuthFailure prunes ONLY target B and recovers to A without tearing down A', () async {
      final h = harness();
      final recordA = _seedRecord(
        userId: 'alice',
        displayName: 'Alice',
        spDc: 'AQB_ALICE_COOKIE_123456',
        lastAccessMs: 2000,
      );
      final recordB = _seedRecord(
        userId: 'bob',
        displayName: 'Bob',
        spDc: 'AQB_BOB_REVOKED_COOKIE',
        lastAccessMs: 1000,
      );
      await h.accountVault.upsertAccount(recordA);
      await h.accountVault.upsertAccount(recordB);
      await h.tokenStore.replaceActiveSession(
        spDc: recordA.spDc,
        accessToken: 'TOKEN_A',
        accessTokenExpiryMs: h.nowMs + 3600000,
        username: 'alice',
        displayName: 'Alice',
      );

      h.refresher.outcomeProvider = (_) => const TokenRefreshPermanentFailure(
            reason: 'HTTP 401',
            statusCode: 401,
          );

      final bloc = h.createBloc(
        initialUser: recordA.account.toSpotifyUser(),
        initialOtherAccounts: <SavedAccount>[recordB.account],
      );

      bloc.add(const AuthSwitchAccountRequested(targetUserId: 'bob'));
      await pumpEventQueue();

      // Outgoing Account A was NEVER torn down and its tokens remain intact!
      expect(h.teardownService.teardownCalls, isEmpty);
      expect(await h.tokenStore.getAccessToken(), equals('TOKEN_A'));

      // Target B was pruned from vault and disk cache purged.
      expect(await h.accountVault.getRecord('bob'), isNull);
      expect(await h.accountVault.getRecord('alice'), isNotNull);
      expect(h.teardownService.purgedDiskUserIds, equals(<String>['bob']));

      expect(bloc.state, isA<Authenticated>());
      if (bloc.state case final Authenticated auth) {
        expect(auth.user.id, equals('alice'));
        expect(auth.otherAccounts, isEmpty);
        expect(auth.transientErrorMessage, contains('Bob'));
        expect(auth.transientErrorId, equals(1));
      }

      await bloc.close();
    });

    test('Account Switch target TransientNetworkFailure keeps B in vault and recovers cleanly with offline message', () async {
      final h = harness();
      final recordA = _seedRecord(
        userId: 'alice',
        displayName: 'Alice',
        spDc: 'AQB_ALICE_COOKIE_123456',
        lastAccessMs: 2000,
      );
      final recordB = _seedRecord(
        userId: 'bob',
        displayName: 'Bob',
        spDc: 'AQB_BOB_COOKIE_654321',
        lastAccessMs: 1000,
      );
      await h.accountVault.upsertAccount(recordA);
      await h.accountVault.upsertAccount(recordB);

      h.refresher.outcomeProvider = (_) =>
          const TokenRefreshTransientFailure(reason: 'SocketException');

      final bloc = h.createBloc(
        initialUser: recordA.account.toSpotifyUser(),
        initialOtherAccounts: <SavedAccount>[recordB.account],
      );

      bloc.add(const AuthSwitchAccountRequested(targetUserId: 'bob'));
      await pumpEventQueue();

      expect(h.teardownService.teardownCalls, isEmpty);
      expect(h.teardownService.purgedDiskUserIds, isEmpty);
      expect(await h.accountVault.getRecord('bob'), isNotNull);

      expect(bloc.state, isA<Authenticated>());
      if (bloc.state case final Authenticated auth) {
        expect(auth.user.id, equals('alice'));
        expect(
          auth.otherAccounts.map((a) => a.userId).toList(),
          equals(<String>['bob']),
        );
        expect(auth.transientErrorMessage, equals('No internet connection'));
      }

      await bloc.close();
    });

    test('Add Account preserves outgoing Account A and recovers seamlessly on AuthLoginCancelled', () async {
      final h = harness();
      final recordA = _seedRecord(
        userId: 'alice',
        displayName: 'Alice',
        spDc: 'AQB_ALICE_COOKIE_123456',
        lastAccessMs: 1000,
      );
      await h.accountVault.upsertAccount(recordA);
      await h.tokenStore.replaceActiveSession(
        spDc: recordA.spDc,
        accessToken: 'TOKEN_A',
        accessTokenExpiryMs: h.nowMs + 3600000,
        username: 'alice',
        displayName: 'Alice',
      );

      final bloc = h.createBloc(initialUser: recordA.account.toSpotifyUser());

      bloc.add(const AuthAddAccountRequested());
      await pumpEventQueue();

      expect(h.teardownService.clearWebSessionCalls, equals(1));
      expect(h.teardownService.teardownCalls, isEmpty);
      expect(bloc.state, isA<Authenticating>());
      if (bloc.state case final Authenticating auth) {
        expect(auth.isAddingAccount, isTrue);
        expect(auth.isExchangingTokens, isFalse);
        expect(auth.previousUser?.id, equals('alice'));
      }

      // User cancels WebView -> seamless recovery back to Alice!
      bloc.add(const AuthLoginCancelled());
      await pumpEventQueue();

      expect(bloc.state, isA<Authenticated>());
      if (bloc.state case final Authenticated restored) {
        expect(restored.user.id, equals('alice'));
      }
      expect(await h.tokenStore.getAccessToken(), equals('TOKEN_A'));

      await bloc.close();
    });

    test('AuthTokensCaptured fails fast with AuthError when profile fetch fails (NEVER fabricates spotify_user) and preserves previousUser for cancel recovery', () async {
      final h = harness();
      final recordA = _seedRecord(
        userId: 'alice',
        displayName: 'Alice',
        spDc: 'AQB_ALICE_COOKIE_123456',
        lastAccessMs: 1000,
      );
      await h.accountVault.upsertAccount(recordA);
      await h.tokenStore.replaceActiveSession(
        spDc: recordA.spDc,
        accessToken: 'TOKEN_A',
        accessTokenExpiryMs: h.nowMs + 3600000,
        username: 'alice',
        displayName: 'Alice',
      );
      h.profileFetcher.nextProfile = null;

      final bloc = h.createBloc(initialUser: recordA.account.toSpotifyUser());
      bloc.add(const AuthAddAccountRequested());
      await pumpEventQueue();

      bloc.add(
        const AuthTokensCaptured(
          spDcCookie: 'AQB_NEW_ACCOUNT_COOKIE_999',
          accessToken: 'NEW_TOKEN_FAIL',
        ),
      );
      await pumpEventQueue();

      expect(bloc.state, isA<AuthError>());
      if (bloc.state case final AuthError error) {
        expect(error.previousUser?.id, equals('alice'));
      }
      // Active store was NOT corrupted!
      expect(await h.tokenStore.getAccessToken(), equals('TOKEN_A'));
      expect(h.teardownService.teardownCalls, isEmpty);

      // Cancel from error still restores Alice seamlessly!
      bloc.add(const AuthLoginCancelled());
      await pumpEventQueue();
      expect(bloc.state, isA<Authenticated>());
      expect((bloc.state as Authenticated).user.id, equals('alice'));

      await bloc.close();
    });

    test('Add Account -> AuthTokensCaptured for new Account B tears down A (preserving A), commits B, and emits Authenticated(B, otherAccounts: [A])', () async {
      final h = harness();
      final recordA = _seedRecord(
        userId: 'alice',
        displayName: 'Alice',
        spDc: 'AQB_ALICE_COOKIE_123456',
        lastAccessMs: 1000,
      );
      await h.accountVault.upsertAccount(recordA);
      await h.tokenStore.replaceActiveSession(
        spDc: recordA.spDc,
        accessToken: 'TOKEN_A',
        accessTokenExpiryMs: h.nowMs + 3600000,
        username: 'alice',
        displayName: 'Alice',
      );
      h.profileFetcher.profileByToken = (token) => token == 'TOKEN_B_NEW'
          ? const SpotifyUser(
              id: 'bob',
              displayName: 'Bob',
              country: 'CA',
              product: 'premium',
            )
          : null;

      final bloc = h.createBloc(initialUser: recordA.account.toSpotifyUser());
      bloc.add(const AuthAddAccountRequested());
      await pumpEventQueue();

      bloc.add(
        const AuthTokensCaptured(
          spDcCookie: 'sp_dc=AQB_BOB_COOKIE_999999',
          accessToken: 'TOKEN_B_NEW',
        ),
      );
      await pumpEventQueue();

      expect(h.teardownService.teardownCalls, hasLength(1));
      expect(
        h.teardownService.teardownCalls.single.reason,
        equals(SessionEndReason.addingAccount),
      );
      expect(
        h.teardownService.teardownCalls.single.outgoingUserId,
        equals('alice'),
      );
      expect(h.teardownService.purgedDiskUserIds, isEmpty);

      expect(bloc.state, isA<Authenticated>());
      if (bloc.state case final Authenticated auth) {
        expect(auth.user.id, equals('bob'));
        expect(auth.switchAnnouncementName, equals('Bob'));
        expect(
          auth.otherAccounts.map((a) => a.userId).toList(),
          equals(<String>['alice']),
        );
      }
      expect(await h.tokenStore.getSpDc(), equals('AQB_BOB_COOKIE_999999'));
      expect(await h.tokenStore.getAccessToken(), equals('TOKEN_B_NEW'));
      expect(h.runtimeContext.country, equals('CA'));

      await bloc.close();
    });
  });
}
