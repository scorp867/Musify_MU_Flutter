import 'dart:async';
import 'dart:collection';
import 'dart:developer' as dev;

import 'package:musify_mu/core/profile/data/cache/user_profile_cache.dart';
import 'package:musify_mu/core/profile/data/sources/spotify_user_profile_remote_source.dart';
import 'package:musify_mu/core/profile/domain/entities/resolved_user_profile.dart';
import 'package:musify_mu/core/profile/domain/repositories/user_profile_resolver.dart';

/// Production implementation of [UserProfileResolver] combining:
/// 1. Zero-network active-user fast path via [activeUserProvider].
/// 2. Multi-layer user-scoped memory + disk cache ([UserProfileCache]).
/// 3. Concurrent in-flight request deduplication & coalescing across features.
/// 4. Batched Spotify Extended Metadata (`USER_PROFILE_V2` / `USER_PROFILE`) +
///    `identity/v3` fallback via [SpotifyUserProfileRemoteSource].
/// 5. Epoch-guarded [clearMemoryCache] wired into `SessionTeardownOrchestrator`.
class UserProfileResolverImpl implements UserProfileResolver {
  final SpotifyUserProfileRemoteSource _remoteSource;
  final UserProfileCache _cache;
  final ResolvedUserProfile? Function() _activeUserProvider;

  final Map<String, Future<ResolvedUserProfile?>> _inFlight =
      <String, Future<ResolvedUserProfile?>>{};
  int _sessionEpoch = 0;

  UserProfileResolverImpl({
    required SpotifyUserProfileRemoteSource remoteSource,
    required UserProfileCache cache,
    required ResolvedUserProfile? Function() activeUserProvider,
  })  : _remoteSource = remoteSource,
        _cache = cache,
        _activeUserProvider = activeUserProvider;

  @override
  ResolvedUserProfile? getCachedSync(String usernameOrUri) {
    final canonical = ResolvedUserProfile.normalizeUsername(usernameOrUri);
    if (canonical.isEmpty) {
      return null;
    }

    if (_matchActiveUser(canonical) case final active?) {
      return active;
    }

    return _cache.getFreshSync(canonical);
  }

  @override
  Future<ResolvedUserProfile?> resolve(
    String usernameOrUri, {
    bool allowNetwork = true,
  }) async {
    final canonical = ResolvedUserProfile.normalizeUsername(usernameOrUri);
    if (canonical.isEmpty) {
      return null;
    }
    final batch = await resolveBatch(
      <String>[canonical],
      allowNetwork: allowNetwork,
    );
    return batch[canonical];
  }

  @override
  Future<UnmodifiableMapView<String, ResolvedUserProfile>> resolveBatch(
    Iterable<String> usernamesOrUris, {
    bool allowNetwork = true,
  }) async {
    final requested = <String>{};
    for (final raw in usernamesOrUris) {
      final canonical = ResolvedUserProfile.normalizeUsername(raw);
      if (canonical.isNotEmpty) {
        requested.add(canonical);
      }
    }
    if (requested.isEmpty) {
      return UnmodifiableMapView<String, ResolvedUserProfile>(
        const <String, ResolvedUserProfile>{},
      );
    }

    final resolved = <String, ResolvedUserProfile>{};
    final remaining = <String>[];

    // 1. Active-user fast path (zero disk or network roundtrip).
    for (final username in requested) {
      if (_matchActiveUser(username) case final active?) {
        resolved[username] = active;
      } else {
        remaining.add(username);
      }
    }

    if (remaining.isEmpty) {
      return UnmodifiableMapView<String, ResolvedUserProfile>(
        Map<String, ResolvedUserProfile>.unmodifiable(resolved),
      );
    }

    // 2. Multi-layer user-scoped cache (memory + lazy disk load).
    await _cache.ensureLoaded();

    final uncached = <String>[];
    for (final username in remaining) {
      final cached = allowNetwork
          ? _cache.getFreshSync(username)
          : _cache.getAnySync(username);
      if (cached != null) {
        resolved[username] = cached;
      } else {
        uncached.add(username);
      }
    }

    if (uncached.isEmpty || !allowNetwork) {
      return UnmodifiableMapView<String, ResolvedUserProfile>(
        Map<String, ResolvedUserProfile>.unmodifiable(resolved),
      );
    }

    // 3. Coalesce against already in-flight requests and batch-fetch new misses.
    final epoch = _sessionEpoch;
    final pendingFutures = <String, Future<ResolvedUserProfile?>>{};
    final toFetch = <String>[];
    final ownedCompleters = <String, Completer<ResolvedUserProfile?>>{};

    for (final username in uncached) {
      if (_inFlight[username] case final existingFuture?) {
        pendingFutures[username] = existingFuture;
      } else {
        final completer = Completer<ResolvedUserProfile?>();
        _inFlight[username] = completer.future;
        pendingFutures[username] = completer.future;
        ownedCompleters[username] = completer;
        toFetch.add(username);
      }
    }

    if (toFetch.isNotEmpty) {
      unawaited(
        _executeRemoteBatch(
          usernames: toFetch,
          completers: ownedCompleters,
          epoch: epoch,
        ),
      );
    }

    final awaitedEntries = await Future.wait(
      pendingFutures.entries.map(
        (entry) async => MapEntry<String, ResolvedUserProfile?>(
          entry.key,
          await entry.value,
        ),
      ),
    );

    for (final entry in awaitedEntries) {
      if (entry.value case final profile?) {
        resolved[entry.key] = profile;
      } else if (_cache.getAnySync(entry.key) case final staleCached?) {
        // Offline / transient fallback: preserve previously cached profile
        // rather than regressing to raw alphanumeric username.
        resolved[entry.key] = staleCached;
      }
    }

    return UnmodifiableMapView<String, ResolvedUserProfile>(
      Map<String, ResolvedUserProfile>.unmodifiable(resolved),
    );
  }

  @override
  void clearMemoryCache() {
    _sessionEpoch += 1;
    _inFlight.clear();
    _cache.clearMemoryCache();
  }

  ResolvedUserProfile? _matchActiveUser(String canonicalUsername) {
    final active = _activeUserProvider();
    if (active == null) return null;
    if (active.username == canonicalUsername) {
      return active;
    }
    return null;
  }

  Future<void> _executeRemoteBatch({
    required List<String> usernames,
    required Map<String, Completer<ResolvedUserProfile?>> completers,
    required int epoch,
  }) async {
    try {
      final result = await _remoteSource.fetchBatch(usernames);
      switch (result) {
        case UserProfileBatchFetchSuccess(:final entries):
          if (epoch == _sessionEpoch && entries.isNotEmpty) {
            final toCache =
                <String, ({ResolvedUserProfile profile, int? cacheTtlSeconds})>{};
            for (final entry in entries.entries) {
              toCache[entry.key] = (
                profile: entry.value.profile,
                cacheTtlSeconds: entry.value.cacheTtlSeconds,
              );
            }
            await _cache.putAll(toCache);
          }

          for (final entry in completers.entries) {
            if (!entry.value.isCompleted) {
              entry.value.complete(entries[entry.key]?.profile);
            }
          }

        case UserProfileBatchFetchFailure(:final error, :final statusCode):
          dev.log(
            'UserProfileResolver: batch fetch failed '
            '(status=$statusCode): ${error.message}',
            name: 'UserProfile',
          );
          for (final completer in completers.values) {
            if (!completer.isCompleted) {
              completer.complete(null);
            }
          }
      }
    } on Object catch (error, stackTrace) {
      dev.log(
        'UserProfileResolver: unexpected batch fetch error: $error',
        name: 'UserProfile',
        error: error,
        stackTrace: stackTrace,
      );
      for (final completer in completers.values) {
        if (!completer.isCompleted) {
          completer.complete(null);
        }
      }
    } finally {
      for (final entry in completers.entries) {
        if (identical(_inFlight[entry.key], entry.value.future)) {
          _inFlight.remove(entry.key);
        }
      }
    }
  }
}
