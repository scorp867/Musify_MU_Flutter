import 'package:musify_mu/core/profile/domain/entities/resolved_user_profile.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';

/// Lightweight synchronous holder of the currently authenticated user's
/// [ResolvedUserProfile] for the zero-network active-user fast path inside
/// `UserProfileResolverImpl`.
///
/// Updated deterministically on app bootstrap (`injection.dart`), `AuthBloc`
/// session transitions, and cleared on `SessionTeardownOrchestrator.teardown`.
class ActiveUserProfileHolder {
  ResolvedUserProfile? _current;

  ActiveUserProfileHolder({SpotifyUser? initialUser}) {
    if (initialUser != null) {
      updateFromSpotifyUser(initialUser);
    }
  }

  /// Synchronously returns the active user's [ResolvedUserProfile], or `null`
  /// when unauthenticated.
  ResolvedUserProfile? get current => _current;

  /// Updates the active user snapshot from an authenticated [SpotifyUser].
  void updateFromSpotifyUser(SpotifyUser user) {
    final trimmedId = user.id.trim();
    if (trimmedId.isEmpty) {
      return;
    }
    _current = ResolvedUserProfile.validated(
      username: trimmedId,
      displayName: user.displayName,
      avatarUrl: user.avatarUrl,
    );
  }

  /// Clears the active user snapshot on logout or session teardown.
  void clear() {
    _current = null;
  }
}
