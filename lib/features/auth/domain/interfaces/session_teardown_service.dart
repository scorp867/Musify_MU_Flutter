import 'package:musify_mu/features/auth/domain/entities/session_end_reason.dart';

/// Deterministic session teardown boundary used by `AuthBloc` whenever an
/// authenticated Spotify session ends or WebView login cookies must be reset.
abstract interface class SessionTeardownService {
  /// Clears active WebView cookies and WebStorage so opening the Spotify login
  /// page for fresh login or "Add account" NEVER auto-relogs the previous user.
  Future<void> clearWebSessionOnly();

  /// Executes deterministic full session teardown for [outgoingUserId] under
  /// [reason].
  ///
  /// - Always stops active playback, tears down Spotify Connect, cancels
  ///   queued user-scoped network requests, clears WebView cookies/WebStorage,
  ///   resets native C++ caches, flushes Kodiak/DataPool/Playlist/Lyrics
  ///   in-memory caches, resets `RuntimeContext`, clears active
  ///   `SpotifyTokenStore` keys silently, and unpins `AppCacheManager`.
  /// - When `reason.purgesAccountFromVault` is `true` (normal Logout or
  ///   permanent revocation), removes ONLY [outgoingUserId] from
  ///   `AccountVaultRepository` and purges its per-user disk cache directory
  ///   while keeping all other saved accounts intact.
  /// - When `reason.preservesAccountInVault` is `true` (Account Switch or
  ///   Add Account handoff), preserves [outgoingUserId] in both
  ///   `AccountVaultRepository` and disk cache.
  Future<void> teardown({
    required SessionEndReason reason,
    required String? outgoingUserId,
  });

  /// Purges per-user disk cache for an account pruned outside an active
  /// session teardown (e.g. max-50 LRU eviction or permanently revoked target
  /// discovered during pre-switch validation).
  Future<void> purgeUserDiskCache(String userId);
}
