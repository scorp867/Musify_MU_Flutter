import 'package:flutter/material.dart';
import 'package:musify_mu/features/auth/domain/entities/saved_account.dart';
import 'package:musify_mu/features/auth/presentation/widgets/spotify_account_avatar.dart';

/// Post-logout multi-account selector matching Spotify Android's
/// `AccountPickerActivity` (`account_picker_view.xml`, `user_item.xml`,
/// `add_user_item.xml`, `add_account_button_bg.xml`, `C2244rm.java:72-106`).
///
/// Strict Spotify parity:
/// - Background `#FF121212`
/// - Centered title `"Who's listening?"` (`32.0sp`, w700, `#FFFFFFFF`)
/// - Centered subtitle `"Get personalized recommendations, playlists, and more."`
///   (`16.0sp`, w400, `#FFB3B3B3`)
/// - Lazy vertical list with `16.0dp` bottom spacing, zero dividers, zero
///   remove/forget buttons
/// - `64.0 x 64.0dp` circular avatar + `12.0dp` gap + `13.0sp` display name
/// - Trailing `"Add account"` row (`64.0 x 64.0dp` `#12FFFFFF` circle + `24.0dp`
///   `+` icon tinted `#FFA7A7A7` + `12.0dp` gap + `"Add account"`)
class SpotifyAccountPicker extends StatelessWidget {
  final List<SavedAccount> accounts;
  final ValueChanged<SavedAccount> onAccountSelected;
  final VoidCallback onAddAccount;

  const SpotifyAccountPicker({
    super.key,
    required this.accounts,
    required this.onAccountSelected,
    required this.onAddAccount,
  });

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: const Color(0xFF121212),
      child: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16.0, 24.0, 16.0, 0.0),
              child: Text(
                "Who's listening?",
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Color(0xFFFFFFFF),
                  fontSize: 32.0,
                  fontWeight: FontWeight.w700,
                  height: 1.2,
                ),
              ),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(16.0, 10.0, 16.0, 0.0),
              child: Text(
                'Get personalized recommendations, playlists, and more.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Color(0xFFB3B3B3),
                  fontSize: 16.0,
                  fontWeight: FontWeight.w400,
                  height: 1.35,
                ),
              ),
            ),
            const SizedBox(height: 24.0),
            Expanded(
              child: ListView.builder(
                clipBehavior: Clip.none,
                padding: const EdgeInsets.fromLTRB(16.0, 0.0, 16.0, 24.0),
                itemCount: accounts.length + 1,
                itemBuilder: (context, index) {
                  if (index < accounts.length) {
                    final account = accounts[index];
                    return Padding(
                      key: ValueKey<String>(account.userId),
                      padding: const EdgeInsets.only(bottom: 16.0),
                      child: _AccountPickerRow(
                        account: account,
                        onTap: () => onAccountSelected(account),
                      ),
                    );
                  }

                  return Padding(
                    key: const ValueKey<String>('account_picker_add_account'),
                    padding: const EdgeInsets.only(bottom: 16.0),
                    child: _AddAccountPickerRow(onTap: onAddAccount),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AccountPickerRow extends StatelessWidget {
  final SavedAccount account;
  final VoidCallback onTap;

  const _AccountPickerRow({
    required this.account,
    required this.onTap,
  });

  bool _isSingleWord(String name) => !name.trim().contains(RegExp(r'\s+'));

  @override
  Widget build(BuildContext context) {
    final maxLines = _isSingleWord(account.displayName) ? 1 : 2;

    return Semantics(
      button: true,
      label: 'Switch to ${account.displayName}\u2019s account',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(8.0),
          splashColor: const Color(0x1AFFFFFF),
          highlightColor: const Color(0xFF191919),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              SpotifyAccountAvatar(
                avatarUrl: account.avatarUrl,
                displayName: account.displayName,
                size: 64.0,
                avatarColor: account.avatarColor,
              ),
              const SizedBox(width: 12.0),
              Expanded(
                child: Text(
                  account.displayName,
                  maxLines: maxLines,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFFFFFFFF),
                    fontSize: 13.0,
                    fontWeight: FontWeight.w400,
                    height: 1.3,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AddAccountPickerRow extends StatelessWidget {
  final VoidCallback onTap;

  const _AddAccountPickerRow({required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: 'Add account',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(8.0),
          splashColor: const Color(0x1AFFFFFF),
          highlightColor: const Color(0xFF191919),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                width: 64.0,
                height: 64.0,
                decoration: const BoxDecoration(
                  color: Color(0x12FFFFFF),
                  shape: BoxShape.circle,
                ),
                alignment: Alignment.center,
                child: const Icon(
                  Icons.add,
                  size: 24.0,
                  color: Color(0xFFA7A7A7),
                ),
              ),
              const SizedBox(width: 12.0),
              const Expanded(
                child: Text(
                  'Add account',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Color(0xFFFFFFFF),
                    fontSize: 13.0,
                    fontWeight: FontWeight.w400,
                    height: 1.3,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
