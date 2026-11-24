import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';

/// Exhaustive sealed events consumed by `AuthBloc`.
@immutable
sealed class AuthEvent extends Equatable {
  const AuthEvent();

  @override
  List<Object?> get props => const <Object?>[];
}

/// Check stored session and encrypted multi-account vault on app launch.
@immutable
final class AuthSessionRestored extends AuthEvent {
  const AuthSessionRestored();
}

/// User initiated login (tapped "Connect with Spotify" or retry).
@immutable
final class AuthLoginRequested extends AuthEvent {
  const AuthLoginRequested();
}

/// User tapped "Add account" from the in-app profile drawer or account picker.
@immutable
final class AuthAddAccountRequested extends AuthEvent {
  const AuthAddAccountRequested();
}

/// User cancelled or dismissed the login WebView (or error view).
///
/// When triggered while adding an account from an active session, restores the
/// previous account seamlessly without losing its session.
@immutable
final class AuthLoginCancelled extends AuthEvent {
  const AuthLoginCancelled();
}

/// WebView captured credentials after successful Spotify login.
///
/// When [accessToken] is empty (for example on mobile browser flows where
/// Spotify sets the `HttpOnly` `sp_dc` cookie on redirect without booting the
/// desktop WebPlayer JS bundle), `AuthBloc` exchanges [spDcCookie] via
/// `SpotifyTokenRefresher.refreshForSpDc` using server-synced TOTP.
@immutable
final class AuthTokensCaptured extends AuthEvent {
  final String spDcCookie;
  final String accessToken;
  final String? clientId;
  final int? accessTokenExpiryMs;

  const AuthTokensCaptured({
    required this.spDcCookie,
    this.accessToken = '',
    this.clientId,
    this.accessTokenExpiryMs,
  });

  @override
  List<Object?> get props => <Object?>[
        spDcCookie,
        accessToken,
        clientId,
        accessTokenExpiryMs,
      ];
}

/// User selected another saved account to switch into (from drawer or picker).
@immutable
final class AuthSwitchAccountRequested extends AuthEvent {
  final String targetUserId;

  const AuthSwitchAccountRequested({required this.targetUserId});

  @override
  List<Object?> get props => <Object?>[targetUserId];
}

/// User initiated logout of the currently active account.
///
/// Mirrors Spotify Android normal logout (`d08.USER_INITIATED`): tears down
/// the active session, removes ONLY the logged-out account from encrypted
/// storage + purges its disk cache, and preserves all other saved accounts.
@immutable
final class AuthLogoutRequested extends AuthEvent {
  const AuthLogoutRequested();
}

/// Internal serialized event fired when proactive refresh timer expires.
@immutable
final class AuthScheduledRefreshTriggered extends AuthEvent {
  final int refreshEpoch;

  const AuthScheduledRefreshTriggered({required this.refreshEpoch});

  @override
  List<Object?> get props => <Object?>[refreshEpoch];
}

/// Internal serialized event fired when connectivity transitions online.
@immutable
final class AuthNetworkRestoredInternal extends AuthEvent {
  const AuthNetworkRestoredInternal();
}

/// Internal serialized event fired when a background profile fetch finishes.
@immutable
final class AuthBackgroundProfileUpdated extends AuthEvent {
  final SpotifyUser profile;
  final int sessionEpoch;

  const AuthBackgroundProfileUpdated({
    required this.profile,
    required this.sessionEpoch,
  });

  @override
  List<Object?> get props => <Object?>[profile, sessionEpoch];
}
