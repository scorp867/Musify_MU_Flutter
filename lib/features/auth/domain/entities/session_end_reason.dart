/// Deterministic reason why an authenticated Spotify session is ending.
///
/// Mirrors Spotify Android `p199p/d08.java:76-125` and `p199p/rol1.java:957-962`:
/// - [preservesAccountInVault] is `true` ONLY for account-switching and
///   add-account flows, keeping the outgoing account saved in encrypted
///   multi-account storage and preserving its per-user disk cache.
/// - [purgesAccountFromVault] is `true` on user-initiated logout and permanent
///   credential revocation, removing ONLY the outgoing account from encrypted
///   storage and purging its per-user disk cache while keeping all other saved
///   accounts intact.
enum SessionEndReason {
  /// User tapped "Log out" in the profile drawer.
  userInitiatedLogout,

  /// User switched from active Account A to another saved Account B.
  accountSwitching,

  /// User completed login for a new account while another account was active.
  addingAccount,

  /// Active account credentials were permanently revoked (HTTP 401/403 or
  /// anonymous token after TOTP refresh).
  permanentAuthFailure;

  /// Mirrors Spotify `rol1.m76572l(d08)` — true strictly for switch / add flows.
  bool get preservesAccountInVault => switch (this) {
        SessionEndReason.accountSwitching => true,
        SessionEndReason.addingAccount => true,
        SessionEndReason.userInitiatedLogout => false,
        SessionEndReason.permanentAuthFailure => false,
      };

  /// True when the outgoing account must be pruned from multi-account storage
  /// and its per-user disk cache directory must be purged.
  bool get purgesAccountFromVault => !preservesAccountInVault;
}
