import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';
import 'package:musify_mu/features/auth/domain/entities/saved_account.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';

/// Exhaustive sealed authentication state machine.
@immutable
sealed class AuthState extends Equatable {
  const AuthState();

  @override
  List<Object?> get props => const <Object?>[];
}

/// No active user session.
///
/// - When [savedAccounts] is non-empty, UI renders Spotify's `"Who's listening?"`
///   Account Picker.
/// - When [savedAccounts] is empty, UI renders the Welcome landing screen.
@immutable
final class Unauthenticated extends AuthState {
  final List<SavedAccount> _savedAccounts;

  /// Optional transient user-facing error from a failed picker switch or
  /// permanently revoked account.
  final String? errorMessage;

  /// Monotonically increasing sequence ID for [errorMessage] so `BlocListener`
  /// triggers strictly on new error transitions.
  final int errorEventId;

  const Unauthenticated({
    List<SavedAccount> savedAccounts = const <SavedAccount>[],
    this.errorMessage,
    this.errorEventId = 0,
  }) : _savedAccounts = savedAccounts;

  factory Unauthenticated.fromAccounts({
    required Iterable<SavedAccount> savedAccounts,
    String? errorMessage,
    int errorEventId = 0,
  }) =>
      Unauthenticated(
        savedAccounts: List<SavedAccount>.unmodifiable(savedAccounts),
        errorMessage: errorMessage,
        errorEventId: errorEventId,
      );

  /// Saved accounts sorted descending by `lastAccessTimestampMs`.
  UnmodifiableListView<SavedAccount> get savedAccounts =>
      UnmodifiableListView<SavedAccount>(_savedAccounts);

  bool get hasSavedAccounts => _savedAccounts.isNotEmpty;

  @override
  List<Object?> get props => <Object?>[
        _savedAccounts,
        errorMessage,
        errorEventId,
      ];
}

/// Interactive login or add-account flow is active.
///
/// - When [isExchangingTokens] is `false`, UI shows `SpotifyLoginWebView`.
/// - When [isExchangingTokens] is `true`, tokens were captured and profile
///   verification / session handoff is in progress.
/// - When [previousUser] is non-null, cancelling (`AuthLoginCancelled`) restores
///   [previousUser] seamlessly without losing the outgoing session.
@immutable
final class Authenticating extends AuthState {
  final List<SavedAccount> _savedAccounts;
  final SpotifyUser? previousUser;
  final bool isAddingAccount;
  final bool isExchangingTokens;

  const Authenticating({
    List<SavedAccount> savedAccounts = const <SavedAccount>[],
    this.previousUser,
    this.isAddingAccount = false,
    this.isExchangingTokens = false,
  }) : _savedAccounts = savedAccounts;

  factory Authenticating.fromAccounts({
    required Iterable<SavedAccount> savedAccounts,
    SpotifyUser? previousUser,
    bool isAddingAccount = false,
    bool isExchangingTokens = false,
  }) =>
      Authenticating(
        savedAccounts: List<SavedAccount>.unmodifiable(savedAccounts),
        previousUser: previousUser,
        isAddingAccount: isAddingAccount,
        isExchangingTokens: isExchangingTokens,
      );

  /// Known saved accounts sorted descending by `lastAccessTimestampMs`.
  UnmodifiableListView<SavedAccount> get savedAccounts =>
      UnmodifiableListView<SavedAccount>(_savedAccounts);

  @override
  List<Object?> get props => <Object?>[
        _savedAccounts,
        previousUser,
        isAddingAccount,
        isExchangingTokens,
      ];
}

/// Transition state while validating [targetAccount], tearing down the
/// outgoing session (if any), and committing the target session atomically.
///
/// UI renders Spotify's centered animated 3-dots `AccountSwitcherOverlay`.
@immutable
final class SwitchingAccount extends AuthState {
  final SavedAccount targetAccount;
  final SpotifyUser? previousUser;
  final List<SavedAccount> _savedAccounts;

  const SwitchingAccount({
    required this.targetAccount,
    this.previousUser,
    List<SavedAccount> savedAccounts = const <SavedAccount>[],
  }) : _savedAccounts = savedAccounts;

  factory SwitchingAccount.fromAccounts({
    required SavedAccount targetAccount,
    SpotifyUser? previousUser,
    required Iterable<SavedAccount> savedAccounts,
  }) =>
      SwitchingAccount(
        targetAccount: targetAccount,
        previousUser: previousUser,
        savedAccounts: List<SavedAccount>.unmodifiable(savedAccounts),
      );

  /// Known saved accounts sorted descending by `lastAccessTimestampMs`.
  UnmodifiableListView<SavedAccount> get savedAccounts =>
      UnmodifiableListView<SavedAccount>(_savedAccounts);

  @override
  List<Object?> get props => <Object?>[
        targetAccount,
        previousUser,
        _savedAccounts,
      ];
}

/// User is logged in with an active Spotify session.
@immutable
final class Authenticated extends AuthState {
  final SpotifyUser user;
  final List<SavedAccount> _otherAccounts;

  /// Non-null immediately after completing an account switch so `MainScreen`
  /// displays Spotify's snackbar: `"You’re now logged in as <name>"`.
  final String? switchAnnouncementName;

  /// Monotonically increasing sequence ID for [switchAnnouncementName] so
  /// `BlocListener` fires strictly once per switch completion.
  final int switchAnnouncementId;

  /// Non-null when an attempted account switch failed and we cleanly recovered
  /// back to [user] (e.g. `"No internet connection"` or revoked target).
  final String? transientErrorMessage;

  /// Monotonically increasing sequence ID for [transientErrorMessage] so
  /// `BlocListener` fires strictly once per failure.
  final int transientErrorId;

  const Authenticated({
    required this.user,
    List<SavedAccount> otherAccounts = const <SavedAccount>[],
    this.switchAnnouncementName,
    this.switchAnnouncementId = 0,
    this.transientErrorMessage,
    this.transientErrorId = 0,
  }) : _otherAccounts = otherAccounts;

  factory Authenticated.fromAccounts({
    required SpotifyUser user,
    required Iterable<SavedAccount> otherAccounts,
    String? switchAnnouncementName,
    int switchAnnouncementId = 0,
    String? transientErrorMessage,
    int transientErrorId = 0,
  }) =>
      Authenticated(
        user: user,
        otherAccounts: List<SavedAccount>.unmodifiable(otherAccounts),
        switchAnnouncementName: switchAnnouncementName,
        switchAnnouncementId: switchAnnouncementId,
        transientErrorMessage: transientErrorMessage,
        transientErrorId: transientErrorId,
      );

  /// Other saved accounts (excluding [user]), sorted descending by
  /// `lastAccessTimestampMs`.
  UnmodifiableListView<SavedAccount> get otherAccounts =>
      UnmodifiableListView<SavedAccount>(_otherAccounts);

  @override
  List<Object?> get props => <Object?>[
        user,
        _otherAccounts,
        switchAnnouncementName,
        switchAnnouncementId,
        transientErrorMessage,
        transientErrorId,
      ];
}

/// Auth failed — show error with option to retry or return to previous context.
@immutable
final class AuthError extends AuthState {
  final String message;
  final List<SavedAccount> _savedAccounts;
  final SpotifyUser? previousUser;

  const AuthError(
    this.message, {
    List<SavedAccount> savedAccounts = const <SavedAccount>[],
    this.previousUser,
  }) : _savedAccounts = savedAccounts;

  factory AuthError.fromAccounts(
    String message, {
    required Iterable<SavedAccount> savedAccounts,
    SpotifyUser? previousUser,
  }) =>
      AuthError(
        message,
        savedAccounts: List<SavedAccount>.unmodifiable(savedAccounts),
        previousUser: previousUser,
      );

  /// Known saved accounts sorted descending by `lastAccessTimestampMs`.
  UnmodifiableListView<SavedAccount> get savedAccounts =>
      UnmodifiableListView<SavedAccount>(_savedAccounts);

  @override
  List<Object?> get props => <Object?>[message, _savedAccounts, previousUser];
}
