import 'dart:convert';
import 'dart:developer' as dev;
import 'dart:io';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';
import 'package:musify_mu/core/cache/app_cache_manager.dart';
import 'package:musify_mu/core/profile/domain/entities/resolved_user_profile.dart';

/// Immutable persisted cache entry holding a [ResolvedUserProfile] and its
/// server-driven expiration epoch timestamp (`#45 §2`).
@immutable
final class CachedUserProfileEntry extends Equatable {
  final ResolvedUserProfile profile;
  final int cachedAtMs;
  final int expiresAtMs;

  const CachedUserProfileEntry({
    required this.profile,
    required this.cachedAtMs,
    required this.expiresAtMs,
  });

  bool isFreshAt(int nowMs) => nowMs < expiresAtMs;

  /// Fail-fast JSON parser enforcing schema integrity at the disk cache
  /// boundary. Throws [FormatException] on missing/corrupt required fields.
  factory CachedUserProfileEntry.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) {
      throw const FormatException(
        'CachedUserProfileEntry payload must be a JSON object',
      );
    }

    final username = _requireNonEmptyString(raw, 'u');
    final cachedAtMs = _requireNonNegativeInt(raw, 'c');
    final expiresAtMs = _requireNonNegativeInt(raw, 'e');

    final displayName = _readOptionalString(raw, 'n');
    final avatarUrl = _readOptionalString(raw, 'a');
    final color = _readOptionalInt(raw, 'k');
    final socialHandle = _readOptionalString(raw, 'h');
    final accountId = _readOptionalString(raw, 'i');

    return CachedUserProfileEntry(
      profile: ResolvedUserProfile.validated(
        username: username,
        displayName: displayName,
        avatarUrl: avatarUrl,
        color: color,
        socialHandle: socialHandle,
        accountId: accountId,
      ),
      cachedAtMs: cachedAtMs,
      expiresAtMs: expiresAtMs,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'u': profile.username,
        if (profile.displayName case final String name) 'n': name,
        if (profile.avatarUrl case final String avatar) 'a': avatar,
        if (profile.color case final int c) 'k': c,
        if (profile.socialHandle case final String handle) 'h': handle,
        if (profile.accountId case final String id) 'i': id,
        'c': cachedAtMs,
        'e': expiresAtMs,
      };

  static String _requireNonEmptyString(
    Map<Object?, Object?> json,
    String key,
  ) {
    final value = json[key];
    if (value is! String || value.trim().isEmpty) {
      throw FormatException(
        'CachedUserProfileEntry missing or invalid string "$key"',
      );
    }
    return value.trim();
  }

  static int _requireNonNegativeInt(
    Map<Object?, Object?> json,
    String key,
  ) {
    final value = json[key];
    if (value is! int || value < 0) {
      throw FormatException(
        'CachedUserProfileEntry missing or invalid non-negative int "$key"',
      );
    }
    return value;
  }

  static String? _readOptionalString(
    Map<Object?, Object?> json,
    String key,
  ) {
    final value = json[key];
    if (value == null) return null;
    if (value is! String) {
      throw FormatException(
        'CachedUserProfileEntry field "$key" must be a string or null',
      );
    }
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static int? _readOptionalInt(
    Map<Object?, Object?> json,
    String key,
  ) {
    final value = json[key];
    if (value == null) return null;
    if (value is! int) {
      throw FormatException(
        'CachedUserProfileEntry field "$key" must be an int or null',
      );
    }
    return value;
  }

  @override
  List<Object?> get props => <Object?>[profile, cachedAtMs, expiresAtMs];
}

/// Multi-layer user-scoped cache for resolved Spotify user profiles.
///
/// - Layer 1: O(1) in-memory map flushed automatically on `AppCacheManager`
///   generation changes AND explicitly via [clearMemoryCache] during
///   `SessionTeardownOrchestrator.teardown`.
/// - Layer 2: User-scoped JSON disk file under
///   `{appSupportDir}/cache/v2/{userId}/user_profiles/profiles_v1.json`.
/// - Honors per-entity server TTL (`EntityExtensionDataHeader.cacheTtlInSeconds`,
///   bounded cleanly between 60s and 24h) and defaults to Spotify's 8-hour TTL
///   (`C2544zq.java:53`) when server TTL is absent (e.g. `identity/v3`).
class UserProfileCache {
  static const String cacheNamespace = 'user_profiles';
  static const String cacheFileName = 'profiles_v1.json';
  static const int schemaVersion = 1;

  /// Default 8-hour TTL matching Spotify Android (`C2544zq.java:53`).
  static const int defaultTtlSeconds = 8 * 60 * 60;

  /// Upper bound on server-provided TTL (24 hours).
  static const int maxTtlSeconds = 24 * 60 * 60;

  /// Lower bound on positive server-provided TTL (60 seconds).
  static const int minTtlSeconds = 60;

  final AppCacheManager _cacheManager;
  final int Function() _nowMsProvider;

  final Map<String, CachedUserProfileEntry> _memory =
      <String, CachedUserProfileEntry>{};
  int _loadedGeneration = -1;
  bool _loadedFromDisk = false;
  Future<void>? _loadFuture;
  Future<void> _persistTail = Future<void>.value();

  UserProfileCache({
    required AppCacheManager cacheManager,
    int Function()? nowMsProvider,
  })  : _cacheManager = cacheManager,
        _nowMsProvider = switch (nowMsProvider) {
          final provider? => provider,
          null => _defaultNowMs,
        };

  static int _defaultNowMs() => DateTime.now().millisecondsSinceEpoch;

  /// Resolves effective TTL seconds from an optional server-provided value.
  static int resolveTtlSeconds(int? serverTtlSeconds) {
    if (serverTtlSeconds == null || serverTtlSeconds <= 0) {
      return defaultTtlSeconds;
    }
    if (serverTtlSeconds < minTtlSeconds) {
      return minTtlSeconds;
    }
    if (serverTtlSeconds > maxTtlSeconds) {
      return maxTtlSeconds;
    }
    return serverTtlSeconds;
  }

  /// Synchronously returns a fresh in-memory cached profile for [username],
  /// or `null` if absent, expired, or invalidated by a user switch.
  ResolvedUserProfile? getFreshSync(String username) {
    _invalidateIfGenerationChanged();
    final canonical = ResolvedUserProfile.normalizeUsername(username);
    if (canonical.isEmpty) return null;
    final entry = _memory[canonical];
    if (entry == null) return null;
    if (!entry.isFreshAt(_nowMsProvider())) {
      return null;
    }
    return entry.profile;
  }

  /// Synchronously returns any in-memory cached profile (even if stale/expired)
  /// for offline graceful degradation.
  ResolvedUserProfile? getAnySync(String username) {
    _invalidateIfGenerationChanged();
    final canonical = ResolvedUserProfile.normalizeUsername(username);
    if (canonical.isEmpty) return null;
    return _memory[canonical]?.profile;
  }

  /// Ensures persisted profiles for the active user are loaded from disk once
  /// per `AppCacheManager.generation`.
  Future<void> ensureLoaded() async {
    _invalidateIfGenerationChanged();
    if (_loadedFromDisk && _loadedGeneration == _cacheManager.generation) {
      return;
    }
    if (_loadFuture case final existing?) {
      return existing;
    }

    final loadGen = _cacheManager.generation;
    final future = _loadFromDisk(loadGen);
    _loadFuture = future;
    try {
      await future;
    } finally {
      if (identical(_loadFuture, future)) {
        _loadFuture = null;
      }
    }
  }

  /// Stores [entries] (canonical username -> `(profile, cacheTtlSeconds)`) in
  /// memory and persists the user-scoped cache to disk.
  Future<void> putAll(
    Map<String, ({ResolvedUserProfile profile, int? cacheTtlSeconds})> entries,
  ) async {
    if (entries.isEmpty) return;
    _invalidateIfGenerationChanged();

    final nowMs = _nowMsProvider();
    final writeGen = _cacheManager.generation;
    _loadedGeneration = writeGen;

    for (final entry in entries.entries) {
      final canonical = ResolvedUserProfile.normalizeUsername(entry.key);
      if (canonical.isEmpty) continue;
      final ttlSeconds = resolveTtlSeconds(entry.value.cacheTtlSeconds);
      final cached = CachedUserProfileEntry(
        profile: entry.value.profile,
        cachedAtMs: nowMs,
        expiresAtMs: nowMs + (ttlSeconds * 1000),
      );
      _memory[canonical] = cached;
      if (entry.value.profile.username != canonical) {
        _memory[entry.value.profile.username] = cached;
      }
    }

    await _enqueuePersist(writeGen);
  }

  /// Flushes all in-memory entries immediately on logout or account switch.
  void clearMemoryCache() {
    _memory.clear();
    _loadedFromDisk = false;
    _loadedGeneration = -1;
    _loadFuture = null;
  }

  void _invalidateIfGenerationChanged() {
    if (_loadedGeneration != -1 &&
        _loadedGeneration != _cacheManager.generation) {
      _memory.clear();
      _loadedFromDisk = false;
      _loadedGeneration = -1;
      _loadFuture = null;
    }
  }

  Future<void> _loadFromDisk(int targetGeneration) async {
    if (!_cacheManager.hasUser) {
      _loadedGeneration = targetGeneration;
      _loadedFromDisk = true;
      return;
    }

    try {
      final dir = await _cacheManager.featureDir(cacheNamespace);
      if (_cacheManager.generation != targetGeneration) {
        return;
      }
      final file = File('${dir.path}${Platform.pathSeparator}$cacheFileName');
      if (!await file.exists()) {
        _loadedGeneration = targetGeneration;
        _loadedFromDisk = true;
        return;
      }

      final raw = await file.readAsString();
      if (_cacheManager.generation != targetGeneration) {
        return;
      }
      if (raw.trim().isEmpty) {
        _loadedGeneration = targetGeneration;
        _loadedFromDisk = true;
        return;
      }

      final Object? decoded;
      try {
        decoded = jsonDecode(raw);
      } on FormatException catch (error, stackTrace) {
        dev.log(
          'UserProfileCache: Corrupt disk JSON, deleting cache file: $error',
          name: 'UserProfile',
          error: error,
          stackTrace: stackTrace,
        );
        await _safeDelete(file);
        _loadedGeneration = targetGeneration;
        _loadedFromDisk = true;
        return;
      }

      if (decoded is! Map<Object?, Object?>) {
        await _safeDelete(file);
        _loadedGeneration = targetGeneration;
        _loadedFromDisk = true;
        return;
      }

      final rawProfiles = decoded['profiles'];
      if (rawProfiles is! Map<Object?, Object?>) {
        await _safeDelete(file);
        _loadedGeneration = targetGeneration;
        _loadedFromDisk = true;
        return;
      }

      var prunedAny = false;
      for (final entry in rawProfiles.entries) {
        try {
          final parsed = CachedUserProfileEntry.fromJson(entry.value);
          // Do not overwrite fresher entries written in memory while disk loaded.
          final existing = _memory[parsed.profile.username];
          if (existing == null || parsed.cachedAtMs > existing.cachedAtMs) {
            _memory[parsed.profile.username] = parsed;
          }
        } on FormatException catch (error) {
          prunedAny = true;
          dev.log(
            'UserProfileCache: Pruning corrupt entry "${entry.key}": '
            '${error.message}',
            name: 'UserProfile',
          );
        } on ArgumentError catch (error) {
          prunedAny = true;
          dev.log(
            'UserProfileCache: Pruning invalid entry "${entry.key}": $error',
            name: 'UserProfile',
          );
        }
      }

      _loadedGeneration = targetGeneration;
      _loadedFromDisk = true;

      if (prunedAny) {
        await _enqueuePersist(targetGeneration);
      }
    } on Object catch (error, stackTrace) {
      dev.log(
        'UserProfileCache: Disk load failed: $error',
        name: 'UserProfile',
        error: error,
        stackTrace: stackTrace,
      );
      if (_cacheManager.generation == targetGeneration) {
        _loadedGeneration = targetGeneration;
        _loadedFromDisk = true;
      }
    }
  }

  Future<void> _enqueuePersist(int expectedGeneration) {
    final next = _persistTail.then((_) => _persistNow(expectedGeneration));
    _persistTail = next.then((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<void> _persistNow(int expectedGeneration) async {
    if (!_cacheManager.hasUser ||
        _cacheManager.generation != expectedGeneration) {
      return;
    }

    try {
      final nowMs = _nowMsProvider();
      final serialized = <String, Object?>{};
      for (final entry in _memory.entries) {
        if (entry.value.isFreshAt(nowMs)) {
          serialized[entry.key] = entry.value.toJson();
        }
      }

      final dir = await _cacheManager.featureDir(cacheNamespace);
      if (_cacheManager.generation != expectedGeneration) {
        return;
      }
      final file = File('${dir.path}${Platform.pathSeparator}$cacheFileName');
      final payload = jsonEncode(<String, Object?>{
        'version': schemaVersion,
        'profiles': serialized,
      });
      await file.writeAsString(payload, flush: true);
    } on Object catch (error, stackTrace) {
      dev.log(
        'UserProfileCache: Disk persist failed: $error',
        name: 'UserProfile',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _safeDelete(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } on PathNotFoundException {
      // Already deleted concurrently.
    }
  }
}
