import 'dart:collection';

import 'package:musify_mu/core/profile/domain/entities/resolved_user_profile.dart';

/// Domain contract for resolving canonical Spotify usernames (e.g. playlist
/// `owner_username`, `added_by`, or `spotify:user:<username>`) into human
/// display names and profile avatars.
abstract interface class UserProfileResolver {
  /// Synchronously returns an active-user or in-memory cached
  /// [ResolvedUserProfile] for [usernameOrUri] with zero network or disk I/O,
  /// or `null` on cache miss.
  ResolvedUserProfile? getCachedSync(String usernameOrUri);

  /// Resolves a single canonical username or `spotify:user:<username>` URI.
  ///
  /// Uses the active-user fast path first, then fresh memory/disk cache, then
  /// deduplicated remote lookup (unless [allowNetwork] is `false`).
  Future<ResolvedUserProfile?> resolve(
    String usernameOrUri, {
    bool allowNetwork = true,
  });

  /// Resolves a batch of canonical usernames / user URIs into an unmodifiable
  /// map keyed by canonical username.
  ///
  /// Satisfies active-user and cached entries immediately, coalesces
  /// concurrent in-flight lookups, and fetches only uncached misses in batched
  /// requests (when [allowNetwork] is `true`).
  Future<UnmodifiableMapView<String, ResolvedUserProfile>> resolveBatch(
    Iterable<String> usernamesOrUris, {
    bool allowNetwork = true,
  });

  /// Clears user-scoped in-memory profile caches and invalidates in-flight
  /// cache writes on logout or account switch.
  void clearMemoryCache();
}
