import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';

/// Immutable domain representation of a saved Spotify account exposed to
/// `AuthState` and presentation surfaces (Profile Drawer switcher, FacePile,
/// and "Who's listening?" Account Picker).
///
/// Sensitive credentials (`sp_dc`, access tokens) are intentionally excluded
/// from this entity and remain encapsulated inside `AccountVaultRepository`.
@immutable
final class SavedAccount extends Equatable {
  /// Canonical Spotify username / user identifier (map key in vault).
  final String userId;

  /// User-facing display name (defaults to [userId] at parser boundary when
  /// Spotify omits a separate display name).
  final String displayName;

  /// Optional profile avatar image URL.
  final String? avatarUrl;

  /// Optional ISO 3166-1 alpha-2 country code.
  final String? country;

  /// Optional subscription tier (`"premium"`, `"free"`, etc.).
  final String? product;

  /// Epoch milliseconds when this account was last active or accessed.
  /// Used for descending MRU ordering and max-50 LRU eviction.
  final int lastAccessTimestampMs;

  /// Epoch milliseconds when profile metadata was last fetched from Spotify.
  /// Mirrors Spotify's 8-hour profile refresh TTL (`C2544zq.java:53`).
  final int? lastProfileRefreshTimestampMs;

  /// Optional Spotify profile accent color (`Identity$UserProfile.color`).
  final int? avatarColor;

  const SavedAccount({
    required this.userId,
    required this.displayName,
    this.avatarUrl,
    this.country,
    this.product,
    required this.lastAccessTimestampMs,
    this.lastProfileRefreshTimestampMs,
    this.avatarColor,
  })  : assert(userId != '', 'SavedAccount.userId must not be empty'),
        assert(displayName != '', 'SavedAccount.displayName must not be empty'),
        assert(
          lastAccessTimestampMs >= 0,
          'SavedAccount.lastAccessTimestampMs must be non-negative',
        );

  /// Validated factory enforcing non-empty canonical fields at runtime
  /// (including release builds).
  factory SavedAccount.validated({
    required String userId,
    required String displayName,
    String? avatarUrl,
    String? country,
    String? product,
    required int lastAccessTimestampMs,
    int? lastProfileRefreshTimestampMs,
    int? avatarColor,
  }) {
    final trimmedId = userId.trim();
    if (trimmedId.isEmpty) {
      throw ArgumentError.value(userId, 'userId', 'Must not be empty');
    }
    final trimmedName = displayName.trim();
    if (trimmedName.isEmpty) {
      throw ArgumentError.value(
        displayName,
        'displayName',
        'Must not be empty',
      );
    }
    if (lastAccessTimestampMs < 0) {
      throw ArgumentError.value(
        lastAccessTimestampMs,
        'lastAccessTimestampMs',
        'Must be non-negative',
      );
    }
    final normalizedAvatar = switch (avatarUrl?.trim()) {
      final String value when value.isNotEmpty => value,
      _ => null,
    };
    final normalizedCountry = switch (country?.trim()) {
      final String value when value.isNotEmpty => value,
      _ => null,
    };
    final normalizedProduct = switch (product?.trim()) {
      final String value when value.isNotEmpty => value,
      _ => null,
    };
    return SavedAccount(
      userId: trimmedId,
      displayName: trimmedName,
      avatarUrl: normalizedAvatar,
      country: normalizedCountry,
      product: normalizedProduct,
      lastAccessTimestampMs: lastAccessTimestampMs,
      lastProfileRefreshTimestampMs: lastProfileRefreshTimestampMs,
      avatarColor: avatarColor,
    );
  }

  /// Creates a validated [SavedAccount] snapshot from an authenticated
  /// [SpotifyUser].
  factory SavedAccount.fromSpotifyUser(
    SpotifyUser user, {
    required int lastAccessTimestampMs,
    int? lastProfileRefreshTimestampMs,
    int? avatarColor,
  }) {
    return SavedAccount.validated(
      userId: user.id,
      displayName: user.displayName,
      avatarUrl: user.avatarUrl,
      country: user.country,
      product: user.product,
      lastAccessTimestampMs: lastAccessTimestampMs,
      lastProfileRefreshTimestampMs: lastProfileRefreshTimestampMs,
      avatarColor: avatarColor,
    );
  }

  bool get isPremium => product == 'premium';

  SpotifyUser toSpotifyUser() => SpotifyUser(
        id: userId,
        displayName: displayName,
        avatarUrl: avatarUrl,
        country: country,
        product: product,
      );

  SavedAccount copyWith({
    String? displayName,
    String? avatarUrl,
    bool clearAvatarUrl = false,
    String? country,
    bool clearCountry = false,
    String? product,
    bool clearProduct = false,
    int? lastAccessTimestampMs,
    int? lastProfileRefreshTimestampMs,
    int? avatarColor,
    bool clearAvatarColor = false,
  }) {
    return SavedAccount.validated(
      userId: userId,
      displayName: switch (displayName) {
        final String next => next,
        null => this.displayName,
      },
      avatarUrl: clearAvatarUrl
          ? null
          : switch (avatarUrl) {
              final String next => next,
              null => this.avatarUrl,
            },
      country: clearCountry
          ? null
          : switch (country) {
              final String next => next,
              null => this.country,
            },
      product: clearProduct
          ? null
          : switch (product) {
              final String next => next,
              null => this.product,
            },
      lastAccessTimestampMs: switch (lastAccessTimestampMs) {
        final int next => next,
        null => this.lastAccessTimestampMs,
      },
      lastProfileRefreshTimestampMs: switch (lastProfileRefreshTimestampMs) {
        final int next => next,
        null => this.lastProfileRefreshTimestampMs,
      },
      avatarColor: clearAvatarColor
          ? null
          : switch (avatarColor) {
              final int next => next,
              null => this.avatarColor,
            },
    );
  }

  @override
  List<Object?> get props => <Object?>[
        userId,
        displayName,
        avatarUrl,
        country,
        product,
        lastAccessTimestampMs,
        lastProfileRefreshTimestampMs,
        avatarColor,
      ];
}
