import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Immutable domain representation of a resolved Spotify user profile
/// (`username -> displayName, avatarUrl, color`).
///
/// Mirrors Spotify Android's `k8f1.java:116-128` / `tm20.java:1174-1212`:
/// - [username] is always the canonical non-empty Spotify username.
/// - [displayName] is `null` when Spotify returned an absent/empty `name`
///   field; [effectiveDisplayName] falls back cleanly to [username].
/// - [color] is a 32-bit ARGB color with opaque alpha (`0xFF000000 | rgb`)
///   when present.
@immutable
final class ResolvedUserProfile extends Equatable {
  static const String _userUriPrefix = 'spotify:user:';

  final String username;
  final String? displayName;
  final String? avatarUrl;
  final int? color;
  final String? socialHandle;
  final String? accountId;

  const ResolvedUserProfile({
    required this.username,
    this.displayName,
    this.avatarUrl,
    this.color,
    this.socialHandle,
    this.accountId,
  }) : assert(username != '', 'ResolvedUserProfile.username must not be empty');

  /// Validated factory enforcing non-empty canonical [username] at runtime
  /// (including release builds) and normalizing blank optional strings to null.
  factory ResolvedUserProfile.validated({
    required String username,
    String? displayName,
    String? avatarUrl,
    int? color,
    String? socialHandle,
    String? accountId,
  }) {
    final normalizedUsername = normalizeUsername(username);
    if (normalizedUsername.isEmpty) {
      throw ArgumentError.value(
        username,
        'username',
        'Canonical username must not be empty',
      );
    }
    return ResolvedUserProfile(
      username: normalizedUsername,
      displayName: _normalizeOptional(displayName),
      avatarUrl: _normalizeOptional(avatarUrl),
      color: switch (color) {
        final int raw => 0xFF000000 | (raw & 0x00FFFFFF),
        null => null,
      },
      socialHandle: _normalizeOptional(socialHandle),
      accountId: _normalizeOptional(accountId),
    );
  }

  /// True when Spotify provided a non-empty human display name distinct from
  /// an absent/blank field (`tm20.java:1206-1210`).
  bool get hasDisplayName => switch (displayName) {
        final String name when name.isNotEmpty => true,
        _ => false,
      };

  /// User-facing label matching Spotify `k8f1.java:124-127`: returns
  /// [displayName] when non-empty, otherwise canonical [username].
  String get effectiveDisplayName => switch (displayName) {
        final String name when name.isNotEmpty => name,
        _ => username,
      };

  /// Normalizes a raw canonical username or `spotify:user:<encoded>` URI into
  /// a canonical unprefixed username string.
  static String normalizeUsername(String rawUsernameOrUri) {
    final trimmed = rawUsernameOrUri.trim();
    if (trimmed.isEmpty) {
      return '';
    }
    if (trimmed.toLowerCase().startsWith(_userUriPrefix)) {
      final rawSegment = trimmed.substring(_userUriPrefix.length).trim();
      if (rawSegment.isEmpty) {
        return '';
      }
      try {
        return Uri.decodeComponent(rawSegment).trim();
      } on ArgumentError {
        return rawSegment;
      }
    }
    return trimmed;
  }

  /// Formats a canonical username into Spotify's extended-metadata entity URI
  /// (`yr81.java:14-20`, `ihf1.java:118`, `b3x.java:255`).
  static String toUserUri(String usernameOrUri) {
    final canonical = normalizeUsername(usernameOrUri);
    if (canonical.isEmpty) {
      throw ArgumentError.value(
        usernameOrUri,
        'usernameOrUri',
        'Cannot build spotify:user URI for empty username',
      );
    }
    return '$_userUriPrefix${Uri.encodeComponent(canonical)}';
  }

  static String? _normalizeOptional(String? value) {
    if (value == null) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  @override
  List<Object?> get props => <Object?>[
        username,
        displayName,
        avatarUrl,
        color,
        socialHandle,
        accountId,
      ];
}
