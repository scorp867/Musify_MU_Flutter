import 'dart:async';
import 'dart:developer' as dev;

import 'package:bloc_concurrency/bloc_concurrency.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:musify_mu/core/cache/app_cache_manager.dart';
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_refresher.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_store.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_totp.dart';
import 'package:musify_mu/core/network/status/network_monitor_service.dart';
import 'package:musify_mu/core/network/status/network_status.dart';
import 'package:musify_mu/core/profile/data/active_user_profile_holder.dart';
import 'package:musify_mu/features/auth/application/auth_event.dart';
import 'package:musify_mu/features/auth/data/account_vault_repository.dart';
import 'package:musify_mu/features/auth/data/spotify_profile_fetcher.dart';
import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';
import 'package:musify_mu/features/auth/domain/entities/saved_account.dart';
import 'package:musify_mu/features/auth/domain/entities/session_end_reason.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';
import 'package:musify_mu/features/auth/domain/interfaces/session_teardown_service.dart';

/// Manages the app-wide Spotify authentication and multi-account switching
/// state machine with 100% Spotify Android parity (`#20`, `#21`).
///
/// Key invariants:
/// - All state and credential mutations execute inside `sequential()` handlers
///   so scheduled refreshes, network restorations, switches, add-account flows,
///   and logouts can never race.
/// - Account switching validates and refreshes target Account B purely BEFORE
///   tearing down outgoing Account A (`C1952jr.java:70`).
/// - Normal Logout removes ONLY the active account from encrypted storage and
///   purges its disk cache, preserving all other saved accounts so UI routes
///   to `"Who's listening?"` when `>= 1` accounts remain.
/// - Add Account preserves outgoing Account A until the new account's profile
///   is verified, recovering Account A seamlessly on cancel (`fa21.java:393`).
/// - Never fabricates a fallback `'spotify_user'` identity.
class AuthBloc extends Bloc<AuthEvent, AuthState> {
  static const Duration refreshLeadWindow = Duration(minutes: 5);
  static const Duration minimumRefreshDelay = Duration(seconds: 30);
  static const Duration fallbackRefreshDelay = Duration(minutes: 50);
  static const int _defaultTokenLifetimeMs = 3600000;

  final SpotifyTokenStore _tokenStore;
  final SpotifyTokenRefresher _refresher;
  final SpotifyProfileFetcher _profileFetcher;
  final AppCacheManager _cacheManager;
  final AccountVaultRepository? _accountVault;
  final SessionTeardownService? _teardownService;
  final RuntimeContext? _runtimeContext;
  final ActiveUserProfileHolder? _activeUserProfileHolder;
  final NetworkMonitorService? _networkMonitor;
  final int Function() _nowMsProvider;

  StreamSubscription<NetworkStatus>? _networkSubscription;
  Timer? _refreshTimer;
  int _sessionEpoch = 0;
  int _refreshScheduleEpoch = 0;
  int _announcementSequence = 0;
  int _errorSequence = 0;

  AuthBloc({
    required SpotifyTokenStore tokenStore,
    required SpotifyTokenRefresher refresher,
    required SpotifyProfileFetcher profileFetcher,
    required AppCacheManager cacheManager,
    AccountVaultRepository? accountVault,
    SessionTeardownService? teardownService,
    RuntimeContext? runtimeContext,
    ActiveUserProfileHolder? activeUserProfileHolder,
    NetworkMonitorService? networkMonitor,
    SpotifyUser? initialUser,
    List<SavedAccount> initialOtherAccounts = const <SavedAccount>[],
    List<SavedAccount> initialSavedAccounts = const <SavedAccount>[],
    int Function()? nowMsProvider,
  })  : _tokenStore = tokenStore,
        _refresher = refresher,
        _profileFetcher = profileFetcher,
        _cacheManager = cacheManager,
        _accountVault = accountVault,
        _teardownService = teardownService,
        _runtimeContext = runtimeContext,
        _activeUserProfileHolder = activeUserProfileHolder,
        _networkMonitor = networkMonitor,
        _nowMsProvider = switch (nowMsProvider) {
          final provider? => provider,
          null => _defaultNowMs,
        },
        super(
          initialUser != null
              ? Authenticated.fromAccounts(
                  user: initialUser,
                  otherAccounts: initialOtherAccounts,
                )
              : Unauthenticated.fromAccounts(
                  savedAccounts: initialSavedAccounts,
                ),
        ) {
    if (initialUser != null) {
      _activeUserProfileHolder?.updateFromSpotifyUser(initialUser);
    }
    on<AuthSessionRestored>(_onSessionRestored, transformer: sequential());
    on<AuthLoginRequested>(_onLoginRequested, transformer: sequential());
    on<AuthAddAccountRequested>(
      _onAddAccountRequested,
      transformer: sequential(),
    );
    on<AuthLoginCancelled>(_onLoginCancelled, transformer: sequential());
    on<AuthTokensCaptured>(_onTokensCaptured, transformer: sequential());
    on<AuthSwitchAccountRequested>(
      _onSwitchAccountRequested,
      transformer: sequential(),
    );
    on<AuthLogoutRequested>(_onLogoutRequested, transformer: sequential());
    on<AuthScheduledRefreshTriggered>(
      _onScheduledRefreshTriggered,
      transformer: sequential(),
    );
    on<AuthNetworkRestoredInternal>(
      _onNetworkRestoredInternal,
      transformer: sequential(),
    );
    on<AuthBackgroundProfileUpdated>(
      _onBackgroundProfileUpdated,
      transformer: sequential(),
    );

    if (_networkMonitor case final monitor?) {
      _networkSubscription = monitor.statusStream.listen(
        (status) {
          if (!isClosed &&
              (status == NetworkStatus.online ||
                  status == NetworkStatus.restored)) {
            add(const AuthNetworkRestoredInternal());
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          dev.log(
            'AuthBloc: network status stream error: $error',
            name: 'Auth',
            error: error,
            stackTrace: stackTrace,
          );
        },
      );
    }
  }

  static int _defaultNowMs() => DateTime.now().millisecondsSinceEpoch;

  /// Computes the delay until the next proactive access-token refresh given
  /// the token's [expiresAtMs] epoch timestamp and current [nowMs].
  static Duration computeRefreshDelay({
    required int? expiresAtMs,
    required int nowMs,
  }) {
    if (expiresAtMs == null) {
      return fallbackRefreshDelay;
    }
    final remainingUntilLeadMs =
        expiresAtMs - nowMs - refreshLeadWindow.inMilliseconds;
    if (remainingUntilLeadMs <= 0) {
      return minimumRefreshDelay;
    }
    if (remainingUntilLeadMs < minimumRefreshDelay.inMilliseconds) {
      return minimumRefreshDelay;
    }
    return Duration(milliseconds: remainingUntilLeadMs);
  }

  @override
  void onChange(Change<AuthState> change) {
    super.onChange(change);
    switch (change.nextState) {
      case Authenticated(:final user):
        _activeUserProfileHolder?.updateFromSpotifyUser(user);
      case Unauthenticated():
        _activeUserProfileHolder?.clear();
      case Authenticating():
      case SwitchingAccount():
      case AuthError():
        break;
    }
  }

  @override
  Future<void> close() async {
    _cancelRefreshSchedule();
    if (_networkSubscription case final sub?) {
      _networkSubscription = null;
      await sub.cancel();
    }
    return super.close();
  }

  // ---------------------------------------------------------------------------
  // Event Handlers (all strictly serialized via sequential())
  // ---------------------------------------------------------------------------

  Future<void> _onSessionRestored(
    AuthSessionRestored event,
    Emitter<AuthState> emit,
  ) async {
    await SpotifyTotp().loadFromCache();

    final nowMs = _nowMsProvider();
    if (_accountVault case final vault?) {
      await vault.migrateLegacySingleAccountIfNeeded(
        _tokenStore,
        nowMs: nowMs,
      );
    }

    final activeSpDc = await _tokenStore.getSpDc();
    if (activeSpDc == null) {
      _cancelRefreshSchedule();
      _sessionEpoch += 1;
      final savedAccounts = await _loadAllSavedAccounts();
      emit(Unauthenticated.fromAccounts(savedAccounts: savedAccounts));
      return;
    }

    final cached = await _tokenStore.getCachedProfile();
    SpotifyUser activeUser;

    if (cached != null) {
      await _cacheManager.setUser(cached.username);
      _runtimeContext?.updateFromProfile(
        userCountry: cached.country,
        product: cached.product,
      );
      activeUser = SpotifyUser(
        id: cached.username,
        displayName: cached.displayName,
        avatarUrl: cached.avatarUrl,
        country: cached.country,
        product: cached.product,
      );
      final otherAccounts = await _loadOtherAccounts(activeUser.id);
      emit(
        Authenticated.fromAccounts(
          user: activeUser,
          otherAccounts: otherAccounts,
        ),
      );
    } else {
      // Has sp_dc but no cached profile yet: ensure valid token then fetch profile.
      final hasValid = await _tokenStore.hasValidAccessToken();
      if (!hasValid) {
        final refreshOutcome = await _refreshActiveSessionToken(
          activeUserId: null,
        );
        switch (refreshOutcome) {
          case TokenRefreshPermanentFailure():
            await _executeTeardown(
              reason: SessionEndReason.permanentAuthFailure,
              outgoingUserId: null,
            );
            final remaining = await _loadAllSavedAccounts();
            emit(
              Unauthenticated.fromAccounts(
                savedAccounts: remaining,
                errorMessage:
                    'Your Spotify session expired. Please log in again.',
                errorEventId: _nextErrorId(),
              ),
            );
            return;
          case TokenRefreshTransientFailure():
            final savedAccounts = await _loadAllSavedAccounts();
            emit(
              AuthError.fromAccounts(
                'No internet connection. Please check your connection and try again.',
                savedAccounts: savedAccounts,
              ),
            );
            return;
          case TokenRefreshSuccess():
            break;
        }
      }

      final fetched = await _profileFetcher.fetchProfile();
      if (fetched == null) {
        final savedAccounts = await _loadAllSavedAccounts();
        emit(
          AuthError.fromAccounts(
            'Could not verify your Spotify account profile. Please try again.',
            savedAccounts: savedAccounts,
          ),
        );
        return;
      }

      await _cacheManager.setUser(fetched.id);
      _runtimeContext?.updateFromProfile(
        userCountry: fetched.country,
        product: fetched.product,
      );
      await _persistActiveUserToVault(fetched, refreshedProfileAtMs: nowMs);
      activeUser = fetched;
      final otherAccounts = await _loadOtherAccounts(activeUser.id);
      emit(
        Authenticated.fromAccounts(
          user: activeUser,
          otherAccounts: otherAccounts,
        ),
      );
    }

    final hasValidToken = await _tokenStore.hasValidAccessToken();
    if (hasValidToken) {
      await _scheduleTokenRefresh();
      await _maybeTriggerBackgroundProfileRefresh(activeUser.id);
      return;
    }

    // Token expired: refresh silently without flashing Authenticating.
    final outcome = await _refreshActiveSessionToken(
      activeUserId: activeUser.id,
    );
    switch (outcome) {
      case TokenRefreshSuccess():
        await _scheduleTokenRefresh();
        await _maybeTriggerBackgroundProfileRefresh(activeUser.id);
      case TokenRefreshPermanentFailure():
        await _handlePermanentActiveSessionRevocation(
          revokedUserId: activeUser.id,
          emit: emit,
        );
      case TokenRefreshTransientFailure(:final reason):
        dev.log(
          'Auth: Cold-start token refresh deferred ($reason); keeping cached session',
          name: 'Auth',
        );
    }
  }

  Future<void> _onLoginRequested(
    AuthLoginRequested event,
    Emitter<AuthState> emit,
  ) async {
    final SpotifyUser? previousUser = switch (state) {
      AuthError(:final previousUser) => previousUser,
      Authenticating(:final previousUser) => previousUser,
      Authenticated() => null,
      Unauthenticated() => null,
      SwitchingAccount() => null,
    };

    await _clearWebSessionSafe();
    final savedAccounts = await _loadAllSavedAccounts();
    emit(
      Authenticating.fromAccounts(
        savedAccounts: savedAccounts,
        previousUser: previousUser,
        isAddingAccount: previousUser != null,
        isExchangingTokens: false,
      ),
    );
  }

  Future<void> _onAddAccountRequested(
    AuthAddAccountRequested event,
    Emitter<AuthState> emit,
  ) async {
    final SpotifyUser? outgoingUser = switch (state) {
      Authenticated(:final user) => user,
      Authenticating(:final previousUser) => previousUser,
      AuthError(:final previousUser) => previousUser,
      Unauthenticated() => null,
      SwitchingAccount(:final previousUser) => previousUser,
    };

    if (outgoingUser != null) {
      await _touchOrPersistOutgoingAccount(outgoingUser);
    }

    // Clear ONLY WebView cookies & WebStorage so Spotify prompts for fresh
    // credentials while keeping outgoing Account A's active session intact for
    // instant recovery if the user cancels.
    await _clearWebSessionSafe();

    final savedAccounts = await _loadAllSavedAccounts();
    emit(
      Authenticating.fromAccounts(
        savedAccounts: savedAccounts,
        previousUser: outgoingUser,
        isAddingAccount: true,
        isExchangingTokens: false,
      ),
    );
  }

  Future<void> _onLoginCancelled(
    AuthLoginCancelled event,
    Emitter<AuthState> emit,
  ) async {
    final SpotifyUser? previousUser = switch (state) {
      Authenticating(:final previousUser) => previousUser,
      AuthError(:final previousUser) => previousUser,
      Authenticated() => null,
      Unauthenticated() => null,
      SwitchingAccount() => null,
    };

    if (state is Authenticated) {
      return;
    }

    if (previousUser != null) {
      await _cacheManager.setUser(previousUser.id);
      _runtimeContext?.updateFromProfile(
        userCountry: previousUser.country,
        product: previousUser.product,
      );
      final otherAccounts = await _loadOtherAccounts(previousUser.id);
      emit(
        Authenticated.fromAccounts(
          user: previousUser,
          otherAccounts: otherAccounts,
        ),
      );
      await _scheduleTokenRefresh();
      return;
    }

    final savedAccounts = await _loadAllSavedAccounts();
    emit(Unauthenticated.fromAccounts(savedAccounts: savedAccounts));
  }

  Future<void> _onTokensCaptured(
    AuthTokensCaptured event,
    Emitter<AuthState> emit,
  ) async {
    final SpotifyUser? previousUser = switch (state) {
      Authenticated(:final user) => user,
      Authenticating(:final previousUser) => previousUser,
      AuthError(:final previousUser) => previousUser,
      Unauthenticated() => null,
      SwitchingAccount(:final previousUser) => previousUser,
    };
    final bool isAdding = switch (state) {
      Authenticating(:final isAddingAccount) => isAddingAccount,
      Authenticated() => true,
      AuthError(:final previousUser) => previousUser != null,
      Unauthenticated() => false,
      SwitchingAccount(:final previousUser) => previousUser != null,
    };

    final savedBefore = await _loadAllSavedAccounts();
    emit(
      Authenticating.fromAccounts(
        savedAccounts: savedBefore,
        previousUser: previousUser,
        isAddingAccount: isAdding,
        isExchangingTokens: true,
      ),
    );

    try {
      var normalizedSpDc =
          SpotifyTokenStore.normalizeSpDcValue(event.spDcCookie);
      var resolvedToken = event.accessToken.trim();
      var resolvedClientId = event.clientId?.trim();
      var resolvedExpiryMs = event.accessTokenExpiryMs;

      if (normalizedSpDc.isEmpty) {
        emit(
          AuthError.fromAccounts(
            'Spotify login returned incomplete credentials. Please try again.',
            savedAccounts: savedBefore,
            previousUser: previousUser,
          ),
        );
        return;
      }

      // When the mobile WebView captures `sp_dc` upon redirect to
      // `open.spotify.com` without an inline desktop Bearer token, exchange
      // `sp_dc` purely via server-synced TOTP (`SpotifyTokenRefresher`).
      if (resolvedToken.isEmpty) {
        final refreshOutcome = await _refresher.refreshForSpDc(normalizedSpDc);
        switch (refreshOutcome) {
          case TokenRefreshSuccess(
              :final accessToken,
              :final accessTokenExpiryMs,
              normalizedSpDc: final refreshedSpDc,
              :final clientId,
            ):
            resolvedToken = accessToken.trim();
            normalizedSpDc = refreshedSpDc;
            if (resolvedClientId == null || resolvedClientId.isEmpty) {
              resolvedClientId = clientId?.trim();
            }
            if (resolvedExpiryMs == null || resolvedExpiryMs <= 0) {
              resolvedExpiryMs = accessTokenExpiryMs;
            }
          case TokenRefreshPermanentFailure(:final reason, :final statusCode):
            dev.log(
              'Auth: Post-WebView sp_dc token exchange failed permanently '
              '(status=$statusCode: $reason)',
              name: 'Auth',
            );
            emit(
              AuthError.fromAccounts(
                'Spotify login session could not be verified. Please try again.',
                savedAccounts: savedBefore,
                previousUser: previousUser,
              ),
            );
            return;
          case TokenRefreshTransientFailure(:final reason, :final statusCode):
            dev.log(
              'Auth: Post-WebView sp_dc token exchange transient failure '
              '(status=$statusCode: $reason)',
              name: 'Auth',
            );
            emit(
              AuthError.fromAccounts(
                'No internet connection. Please check your connection and try again.',
                savedAccounts: savedBefore,
                previousUser: previousUser,
              ),
            );
            return;
        }
      }

      if (resolvedToken.isEmpty) {
        emit(
          AuthError.fromAccounts(
            'Spotify login returned incomplete credentials. Please try again.',
            savedAccounts: savedBefore,
            previousUser: previousUser,
          ),
        );
        return;
      }

      // Fetch profile PURELY with captured token BEFORE mutating active store
      // or tearing down outgoing Account A. Fail fast - NEVER emit fake user.
      final profile =
          await _profileFetcher.fetchProfileWithToken(resolvedToken);
      if (profile == null) {
        emit(
          AuthError.fromAccounts(
            'Could not verify your Spotify profile. Please try again.',
            savedAccounts: savedBefore,
            previousUser: previousUser,
          ),
        );
        return;
      }

      final nowMs = _nowMsProvider();
      final expiryMs = switch (resolvedExpiryMs) {
        final int provided when provided > nowMs => provided,
        _ => nowMs + _defaultTokenLifetimeMs,
      };
      final activeClientId = switch (resolvedClientId) {
        final String cid when cid.isNotEmpty => cid,
        _ => AuthClientProfileConfig.webPlayerClientId,
      };

      final isSwitchingUsers =
          previousUser != null && previousUser.id != profile.id;

      if (isSwitchingUsers) {
        await _touchOrPersistOutgoingAccount(previousUser);
        await _executeTeardown(
          reason: SessionEndReason.addingAccount,
          outgoingUserId: previousUser.id,
        );
      } else {
        _cancelRefreshSchedule();
        _sessionEpoch += 1;
      }

      // Deduplicate in-place by canonical profile.id and enforce max-50 LRU.
      if (_accountVault case final vault?) {
        final record = StoredAccountRecord.validated(
          account: SavedAccount.fromSpotifyUser(
            profile,
            lastAccessTimestampMs: nowMs,
            lastProfileRefreshTimestampMs: nowMs,
          ),
          spDc: normalizedSpDc,
          accessToken: resolvedToken,
          accessTokenExpiryMs: expiryMs,
          activeClientId: activeClientId,
        );
        final evictedUserIds = await vault.upsertAccount(record);
        for (final evictedId in evictedUserIds) {
          await _purgeUserDiskCacheSafe(evictedId);
        }
      }

      // Bind AppCacheManager user BEFORE replaceActiveSession fires
      // _notifyChanged() so synchronous listeners see the incoming userId.
      await _cacheManager.setUser(profile.id);

      // Commit new active session atomically (single _notifyChanged()), then
      // update RuntimeContext synchronously right after so microtask-coalesced
      // NativePlaybackSessionBridge reads all 9 newly written keys cleanly.
      await _tokenStore.replaceActiveSession(
        spDc: normalizedSpDc,
        accessToken: resolvedToken,
        accessTokenExpiryMs: expiryMs,
        activeClientId: activeClientId,
        username: profile.id,
        displayName: profile.displayName,
        avatarUrl: profile.avatarUrl,
        country: profile.country,
        product: profile.product,
      );

      _runtimeContext?.updateFromProfile(
        userCountry: profile.country,
        product: profile.product,
      );

      final otherAccounts = await _loadOtherAccounts(profile.id);
      if (isSwitchingUsers) {
        emit(
          Authenticated.fromAccounts(
            user: profile,
            otherAccounts: otherAccounts,
            switchAnnouncementName: profile.displayName,
            switchAnnouncementId: _nextAnnouncementId(),
          ),
        );
      } else {
        emit(
          Authenticated.fromAccounts(
            user: profile,
            otherAccounts: otherAccounts,
          ),
        );
      }

      await _scheduleTokenRefresh();
    } on Object catch (error, stackTrace) {
      dev.log(
        'Auth: Token capture failed: $error',
        name: 'Auth',
        error: error,
        stackTrace: stackTrace,
      );
      emit(
        AuthError.fromAccounts(
          'Login failed. Please try again.',
          savedAccounts: savedBefore,
          previousUser: previousUser,
        ),
      );
    }
  }

  Future<void> _onSwitchAccountRequested(
    AuthSwitchAccountRequested event,
    Emitter<AuthState> emit,
  ) async {
    final SpotifyUser? outgoingUser = switch (state) {
      Authenticated(:final user) => user,
      Unauthenticated() => null,
      Authenticating(:final previousUser) => previousUser,
      AuthError(:final previousUser) => previousUser,
      SwitchingAccount(:final previousUser) => previousUser,
    };

    final targetId = event.targetUserId.trim();
    if (targetId.isEmpty) {
      return;
    }
    if (outgoingUser != null && outgoingUser.id == targetId) {
      return;
    }

    final vault = _accountVault;
    if (vault == null) {
      return;
    }

    final targetRecord = await vault.getRecord(targetId);
    if (targetRecord == null) {
      await _emitSwitchRecovery(
        outgoingUser: outgoingUser,
        errorMessage: 'Selected account is no longer available.',
        emit: emit,
      );
      return;
    }

    // Step 1: Update outgoing Account A's lastAccessTimestampMs in vault.
    if (outgoingUser != null) {
      await _touchOrPersistOutgoingAccount(outgoingUser);
    }

    // Step 2: Emit SwitchingAccount transition loader.
    final allSaved = await _loadAllSavedAccounts();
    emit(
      SwitchingAccount.fromAccounts(
        targetAccount: targetRecord.account,
        previousUser: outgoingUser,
        savedAccounts: allSaved,
      ),
    );

    // Step 3: Validate & refresh target Account B BEFORE tearing down Account A!
    final outcome = await _refresher.refreshForSpDc(targetRecord.spDc);
    switch (outcome) {
      case TokenRefreshPermanentFailure(:final reason, :final statusCode):
        dev.log(
          'Auth: Target account ${targetRecord.account.userId} failed '
          'permanently (status=$statusCode: $reason); pruning from vault',
          name: 'Auth',
        );
        // Mirrors Spotify C2544zq.java:43-46: prune permanently invalid target.
        await vault.removeAccount(targetRecord.account.userId);
        await _purgeUserDiskCacheSafe(targetRecord.account.userId);
        await _emitSwitchRecovery(
          outgoingUser: outgoingUser,
          errorMessage:
              "${targetRecord.account.displayName}'s session expired. Please log in again.",
          emit: emit,
        );
        return;

      case TokenRefreshTransientFailure(:final reason):
        dev.log(
          'Auth: Target account ${targetRecord.account.userId} transient '
          'failure ($reason); preserving vault entry and recovering',
          name: 'Auth',
        );
        // Do NOT delete target account on transient/offline failure.
        await _emitSwitchRecovery(
          outgoingUser: outgoingUser,
          errorMessage: 'No internet connection',
          emit: emit,
        );
        return;

      case TokenRefreshSuccess(
          :final accessToken,
          :final accessTokenExpiryMs,
          :final normalizedSpDc,
          :final clientId,
        ):
        // Step 4: Tear down outgoing Account A while preserving A in vault + disk cache.
        await _executeTeardown(
          reason: SessionEndReason.accountSwitching,
          outgoingUserId: outgoingUser?.id,
        );

        // Step 5: Persist updated target B record & commit atomically in ONE batch.
        final nowMs = _nowMsProvider();
        final effectiveClientId = switch (clientId) {
          final String cid when cid.trim().isNotEmpty => cid.trim(),
          _ => targetRecord.activeClientId,
        };
        final updatedRecord = targetRecord.copyWith(
          account: targetRecord.account.copyWith(
            lastAccessTimestampMs: nowMs,
          ),
          spDc: normalizedSpDc,
          accessToken: accessToken,
          accessTokenExpiryMs: accessTokenExpiryMs,
          activeClientId: effectiveClientId,
        );
        await vault.upsertAccount(updatedRecord);

        // Bind AppCacheManager user BEFORE replaceActiveSession fires
        // _notifyChanged() so synchronous listeners see Account B's userId.
        await _cacheManager.setUser(updatedRecord.account.userId);

        await _tokenStore.replaceActiveSession(
          spDc: normalizedSpDc,
          accessToken: accessToken,
          accessTokenExpiryMs: accessTokenExpiryMs,
          activeClientId: effectiveClientId,
          username: updatedRecord.account.userId,
          displayName: updatedRecord.account.displayName,
          avatarUrl: updatedRecord.account.avatarUrl,
          country: updatedRecord.account.country,
          product: updatedRecord.account.product,
        );

        // Update RuntimeContext synchronously right AFTER replaceActiveSession
        // completes so NativePlaybackSessionBridge never reads mid-batch writes
        // and coalesces the update cleanly in the same microtask.
        _runtimeContext?.updateFromProfile(
          userCountry: updatedRecord.account.country,
          product: updatedRecord.account.product,
        );

        // Step 6: Emit Authenticated state, schedule proactive refresh timer,
        // and trigger background profile refresh (8h TTL).
        final otherAccounts =
            await _loadOtherAccounts(updatedRecord.account.userId);
        emit(
          Authenticated.fromAccounts(
            user: updatedRecord.account.toSpotifyUser(),
            otherAccounts: otherAccounts,
            switchAnnouncementName: updatedRecord.account.displayName,
            switchAnnouncementId: _nextAnnouncementId(),
          ),
        );

        await _scheduleTokenRefresh();
        await _maybeTriggerBackgroundProfileRefresh(
          updatedRecord.account.userId,
        );
    }
  }

  Future<void> _onLogoutRequested(
    AuthLogoutRequested event,
    Emitter<AuthState> emit,
  ) async {
    final String? outgoingUserId = switch (state) {
      Authenticated(:final user) => user.id,
      Unauthenticated() => await _tokenStore.getUsername(),
      Authenticating() => await _tokenStore.getUsername(),
      SwitchingAccount() => await _tokenStore.getUsername(),
      AuthError() => await _tokenStore.getUsername(),
    };

    await _executeTeardown(
      reason: SessionEndReason.userInitiatedLogout,
      outgoingUserId: outgoingUserId,
    );

    final remaining = await _loadAllSavedAccounts();
    emit(Unauthenticated.fromAccounts(savedAccounts: remaining));
  }

  Future<void> _onScheduledRefreshTriggered(
    AuthScheduledRefreshTriggered event,
    Emitter<AuthState> emit,
  ) async {
    if (event.refreshEpoch != _refreshScheduleEpoch) {
      return;
    }
    final current = state;
    if (current is! Authenticated) {
      return;
    }

    final outcome = await _refreshActiveSessionToken(
      activeUserId: current.user.id,
    );
    if (event.refreshEpoch != _refreshScheduleEpoch ||
        state is! Authenticated) {
      return;
    }

    switch (outcome) {
      case TokenRefreshSuccess():
        await _scheduleTokenRefresh();
      case TokenRefreshPermanentFailure():
        await _handlePermanentActiveSessionRevocation(
          revokedUserId: current.user.id,
          emit: emit,
        );
      case TokenRefreshTransientFailure(:final reason):
        dev.log(
          'Auth: Scheduled token refresh deferred ($reason); awaiting network or next API call',
          name: 'Auth',
        );
    }
  }

  Future<void> _onNetworkRestoredInternal(
    AuthNetworkRestoredInternal event,
    Emitter<AuthState> emit,
  ) async {
    final current = state;
    if (current is! Authenticated) {
      return;
    }

    try {
      final hasValidToken = await _tokenStore.hasValidAccessToken();
      if (hasValidToken) {
        return;
      }

      dev.log(
        'Auth: Network restored, refreshing expired token',
        name: 'Auth',
      );
      final outcome = await _refreshActiveSessionToken(
        activeUserId: current.user.id,
      );
      if (state is! Authenticated) {
        return;
      }

      switch (outcome) {
        case TokenRefreshSuccess():
          await _scheduleTokenRefresh();
          await _maybeTriggerBackgroundProfileRefresh(current.user.id);
        case TokenRefreshPermanentFailure():
          await _handlePermanentActiveSessionRevocation(
            revokedUserId: current.user.id,
            emit: emit,
          );
        case TokenRefreshTransientFailure(:final reason):
          dev.log(
            'Auth: Network restoration refresh deferred: $reason',
            name: 'Auth',
          );
      }
    } on Object catch (error, stackTrace) {
      dev.log(
        'Auth: Network restoration refresh failed: $error',
        name: 'Auth',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _onBackgroundProfileUpdated(
    AuthBackgroundProfileUpdated event,
    Emitter<AuthState> emit,
  ) async {
    if (event.sessionEpoch != _sessionEpoch) {
      return;
    }
    final current = state;
    if (current is! Authenticated || current.user.id != event.profile.id) {
      return;
    }

    final nowMs = _nowMsProvider();
    if (_accountVault case final vault?) {
      await vault.updateProfile(
        userId: event.profile.id,
        displayName: event.profile.displayName,
        avatarUrl: event.profile.avatarUrl,
        country: event.profile.country,
        product: event.profile.product,
        refreshedAtMs: nowMs,
      );
    }

    if (event.profile == current.user) {
      return;
    }

    final otherAccounts = await _loadOtherAccounts(event.profile.id);
    emit(
      Authenticated.fromAccounts(
        user: event.profile,
        otherAccounts: otherAccounts,
        switchAnnouncementName: null,
        switchAnnouncementId: current.switchAnnouncementId,
        transientErrorMessage: null,
        transientErrorId: current.transientErrorId,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Internal Helpers
  // ---------------------------------------------------------------------------

  int _nextAnnouncementId() {
    _announcementSequence += 1;
    return _announcementSequence;
  }

  int _nextErrorId() {
    _errorSequence += 1;
    return _errorSequence;
  }

  Future<List<SavedAccount>> _loadAllSavedAccounts() async {
    if (_accountVault case final vault?) {
      return vault.getAllAccounts();
    }
    return const <SavedAccount>[];
  }

  Future<List<SavedAccount>> _loadOtherAccounts(String activeUserId) async {
    if (_accountVault case final vault?) {
      return vault.getOtherAccounts(activeUserId);
    }
    return const <SavedAccount>[];
  }

  Future<void> _clearWebSessionSafe() async {
    if (_teardownService case final teardown?) {
      await teardown.clearWebSessionOnly();
    }
  }

  Future<void> _purgeUserDiskCacheSafe(String userId) async {
    if (_teardownService case final teardown?) {
      await teardown.purgeUserDiskCache(userId);
    }
  }

  Future<void> _executeTeardown({
    required SessionEndReason reason,
    required String? outgoingUserId,
  }) async {
    _cancelRefreshSchedule();
    _sessionEpoch += 1;

    if (_teardownService case final teardown?) {
      await teardown.teardown(
        reason: reason,
        outgoingUserId: outgoingUserId,
      );
      return;
    }

    // Minimal harness fallback (tests without full SessionTeardownOrchestrator).
    if (reason.purgesAccountFromVault && outgoingUserId != null) {
      await _accountVault?.removeAccount(outgoingUserId);
    }
    await _tokenStore.clearActiveSession(notify: true);
  }

  Future<void> _handlePermanentActiveSessionRevocation({
    required String revokedUserId,
    required Emitter<AuthState> emit,
  }) async {
    await _executeTeardown(
      reason: SessionEndReason.permanentAuthFailure,
      outgoingUserId: revokedUserId,
    );
    final remaining = await _loadAllSavedAccounts();
    emit(
      Unauthenticated.fromAccounts(
        savedAccounts: remaining,
        errorMessage: 'Your Spotify session expired. Please log in again.',
        errorEventId: _nextErrorId(),
      ),
    );
  }

  Future<void> _emitSwitchRecovery({
    required SpotifyUser? outgoingUser,
    required String errorMessage,
    required Emitter<AuthState> emit,
  }) async {
    if (outgoingUser != null) {
      final otherAccounts = await _loadOtherAccounts(outgoingUser.id);
      emit(
        Authenticated.fromAccounts(
          user: outgoingUser,
          otherAccounts: otherAccounts,
          transientErrorMessage: errorMessage,
          transientErrorId: _nextErrorId(),
        ),
      );
      return;
    }

    final remaining = await _loadAllSavedAccounts();
    emit(
      Unauthenticated.fromAccounts(
        savedAccounts: remaining,
        errorMessage: errorMessage,
        errorEventId: _nextErrorId(),
      ),
    );
  }

  Future<void> _touchOrPersistOutgoingAccount(SpotifyUser outgoingUser) async {
    final vault = _accountVault;
    if (vault == null) return;

    final nowMs = _nowMsProvider();
    final touched = await vault.touchLastAccess(
      outgoingUser.id,
      timestampMs: nowMs,
    );
    if (touched != null) {
      return;
    }
    await _persistActiveUserToVault(outgoingUser, lastAccessMs: nowMs);
  }

  Future<void> _persistActiveUserToVault(
    SpotifyUser user, {
    int? lastAccessMs,
    int? refreshedProfileAtMs,
  }) async {
    final vault = _accountVault;
    if (vault == null) return;

    final spDc = await _tokenStore.getSpDc();
    if (spDc == null || spDc.trim().isEmpty) return;

    final accessToken = await _tokenStore.getAccessToken();
    final expiryMs = await _tokenStore.getAccessTokenExpiryMs();
    final activeClientId = await _tokenStore.getActiveClientId();
    final nowMs = switch (lastAccessMs) {
      final int provided => provided,
      null => _nowMsProvider(),
    };

    final record = StoredAccountRecord.validated(
      account: SavedAccount.fromSpotifyUser(
        user,
        lastAccessTimestampMs: nowMs,
        lastProfileRefreshTimestampMs: refreshedProfileAtMs,
      ),
      spDc: spDc,
      accessToken: accessToken,
      accessTokenExpiryMs: expiryMs,
      activeClientId: activeClientId,
    );
    final evictedUserIds = await vault.upsertAccount(record);
    for (final evictedId in evictedUserIds) {
      await _purgeUserDiskCacheSafe(evictedId);
    }
  }

  /// Refreshes the currently active session's access token, updating both
  /// [_tokenStore] and [_accountVault] atomically on success.
  Future<TokenRefreshOutcome> _refreshActiveSessionToken({
    required String? activeUserId,
  }) async {
    String? spDc = await _tokenStore.getSpDc();
    if (spDc == null && activeUserId != null && _accountVault != null) {
      final record = await _accountVault.getRecord(activeUserId);
      spDc = record?.spDc;
    }

    if (spDc == null ||
        spDc.trim().isEmpty ||
        !_refresher.supportsPureSpDcRefresh) {
      // Compatibility path for minimal test doubles that only implement refresh().
      final token = await _refresher.refresh();
      if (token != null && token.isNotEmpty) {
        final expiryMs = switch (await _tokenStore.getAccessTokenExpiryMs()) {
          final int stored => stored,
          null => _nowMsProvider() + _defaultTokenLifetimeMs,
        };
        if (activeUserId != null && _accountVault != null) {
          await _accountVault.updateTokens(
            userId: activeUserId,
            accessToken: token,
            accessTokenExpiryMs: expiryMs,
          );
        }
        return TokenRefreshSuccess(
          accessToken: token,
          accessTokenExpiryMs: expiryMs,
          normalizedSpDc: switch (spDc) {
            final String value => SpotifyTokenStore.normalizeSpDcValue(value),
            null => '',
          },
        );
      }
      return const TokenRefreshTransientFailure(
        reason: 'Token refresh returned null',
      );
    }

    final outcome = await _refresher.refreshForSpDc(spDc);
    if (outcome
        case TokenRefreshSuccess(
          :final accessToken,
          :final accessTokenExpiryMs,
          :final normalizedSpDc,
          :final clientId,
        )) {
      await _tokenStore.saveAccessTokenWithExpiry(
        accessToken: accessToken,
        accessTokenExpiryMs: accessTokenExpiryMs,
        activeClientId: clientId,
      );
      if (activeUserId != null && _accountVault != null) {
        await _accountVault.updateTokens(
          userId: activeUserId,
          accessToken: accessToken,
          accessTokenExpiryMs: accessTokenExpiryMs,
          activeClientId: clientId,
          spDc: normalizedSpDc,
        );
      }
    }
    return outcome;
  }

  /// Refreshes profile metadata in the background if the 8-hour TTL has elapsed
  /// (or no vault refresh timestamp is recorded yet).
  Future<void> _maybeTriggerBackgroundProfileRefresh(String userId) async {
    if (_accountVault case final vault?) {
      final record = await vault.getRecord(userId);
      if (record != null &&
          !AccountVaultRepository.isProfileStale(
            record.account,
            _nowMsProvider(),
          )) {
        return;
      }
    }

    final epoch = _sessionEpoch;
    unawaited(
      _profileFetcher.fetchProfile().then(
        (profile) {
          if (profile != null && !isClosed && epoch == _sessionEpoch) {
            add(
              AuthBackgroundProfileUpdated(
                profile: profile,
                sessionEpoch: epoch,
              ),
            );
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          dev.log(
            'Auth: Background profile refresh failed: $error',
            name: 'Auth',
            error: error,
            stackTrace: stackTrace,
          );
        },
      ),
    );
  }

  void _cancelRefreshSchedule() {
    _refreshScheduleEpoch += 1;
    _refreshTimer?.cancel();
    _refreshTimer = null;
  }

  /// Schedules the next token refresh based on persisted `expiresAtMs`
  /// minus [refreshLeadWindow] (5 minutes).
  Future<void> _scheduleTokenRefresh() async {
    _cancelRefreshSchedule();
    final epoch = _refreshScheduleEpoch;

    int? expiresAtMs;
    try {
      expiresAtMs = await _tokenStore.getAccessTokenExpiryMs();
    } on Object catch (error, stackTrace) {
      dev.log(
        'Auth: Failed reading access token expiry: $error',
        name: 'Auth',
        error: error,
        stackTrace: stackTrace,
      );
      expiresAtMs = null;
    }

    if (isClosed ||
        epoch != _refreshScheduleEpoch ||
        state is! Authenticated) {
      return;
    }

    final delay = computeRefreshDelay(
      expiresAtMs: expiresAtMs,
      nowMs: _nowMsProvider(),
    );
    dev.log(
      'Auth: Scheduling next access token refresh in ${delay.inSeconds}s '
      '(expiresAtMs=$expiresAtMs)',
      name: 'Auth',
    );
    _refreshTimer = Timer(delay, () {
      _refreshTimer = null;
      if (!isClosed && epoch == _refreshScheduleEpoch) {
        add(AuthScheduledRefreshTriggered(refreshEpoch: epoch));
      }
    });
  }
}
