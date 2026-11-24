import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:musify_mu/features/auth/application/auth_bloc.dart';
import 'package:musify_mu/features/auth/application/auth_event.dart';
import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';
import 'package:musify_mu/features/auth/presentation/widgets/account_switcher_overlay.dart';
import 'package:musify_mu/features/auth/presentation/widgets/spotify_account_picker.dart';
import 'package:musify_mu/features/auth/presentation/widgets/spotify_login_webview.dart';
import 'package:musify_mu/features/auth/presentation/widgets/spotify_welcome_landing.dart';
import 'package:musify_mu/features/home_feed/application/home_feed_bloc.dart';
import 'package:musify_mu/features/home_feed/presentation/home_feed_view.dart';

/// Auth-driven online Home view backed strictly by [AuthBloc] as the single
/// source of truth.
///
/// - [Authenticated]: mounts a user-keyed (`ValueKey(user.id)`) [HomeFeedBloc]
///   and [HomeFeedView] so account switches deterministically recreate the feed.
/// - [SwitchingAccount] or [Authenticating] with `isExchangingTokens == true`:
///   renders [AccountSwitcherOverlay].
/// - [Authenticating] with `isExchangingTokens == false`: renders
///   [SpotifyLoginWebView] wired to `AuthTokensCaptured` / `AuthLoginCancelled`.
/// - [Unauthenticated]: renders [SpotifyAccountPicker] (`"Who's listening?"`)
///   when saved accounts exist, else [SpotifyWelcomeLanding].
/// - [AuthError]: renders retry and optional cancel/back controls.
class OnlineHomeScreen extends StatelessWidget {
  final Widget? headerTitleRow;
  final bool isActive;
  final HomeFeedBloc Function() createHomeFeedBloc;

  const OnlineHomeScreen({
    super.key,
    this.headerTitleRow,
    this.isActive = true,
    required this.createHomeFeedBloc,
  });

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<AuthBloc, AuthState>(
      builder: (context, state) {
        return switch (state) {
          Authenticated(:final user) => BlocProvider<HomeFeedBloc>(
              key: ValueKey<String>(user.id),
              create: (_) =>
                  createHomeFeedBloc()..add(const HomeFeedLoadRequested()),
              child: ColoredBox(
                color: const Color(0xFF121212),
                child: HomeFeedView(
                  key: ValueKey<String>('home_feed_${user.id}'),
                  headerTitleRow: headerTitleRow,
                  isActive: isActive,
                ),
              ),
            ),
          SwitchingAccount() => const AccountSwitcherOverlay(),
          Authenticating(isExchangingTokens: true) =>
            const AccountSwitcherOverlay(),
          Authenticating(
            isExchangingTokens: false,
            :final isAddingAccount,
          ) =>
            _withOptionalHeader(
              SpotifyLoginWebView(
                key: ValueKey<String>(
                  isAddingAccount ? 'webview_add_account' : 'webview_login',
                ),
                title: isAddingAccount ? 'Add account' : 'Connect to Spotify',
                onLoginSuccess: (
                  spDcCookie,
                  bearerToken, {
                  clientId,
                  accessTokenExpiryMs,
                }) {
                  context.read<AuthBloc>().add(
                        AuthTokensCaptured(
                          spDcCookie: spDcCookie,
                          accessToken: bearerToken,
                          clientId: clientId,
                          accessTokenExpiryMs: accessTokenExpiryMs,
                        ),
                      );
                },
                onCancel: () {
                  context.read<AuthBloc>().add(const AuthLoginCancelled());
                },
              ),
            ),
          Unauthenticated(:final savedAccounts, :final hasSavedAccounts) =>
            _withOptionalHeader(
              hasSavedAccounts
                  ? SpotifyAccountPicker(
                      key: const ValueKey<String>('spotify_account_picker'),
                      accounts: savedAccounts,
                      onAccountSelected: (account) {
                        context.read<AuthBloc>().add(
                              AuthSwitchAccountRequested(
                                targetUserId: account.userId,
                              ),
                            );
                      },
                      onAddAccount: () {
                        context
                            .read<AuthBloc>()
                            .add(const AuthAddAccountRequested());
                      },
                    )
                  : SpotifyWelcomeLanding(
                      key: const ValueKey<String>('spotify_welcome_landing'),
                      onConnect: () {
                        context
                            .read<AuthBloc>()
                            .add(const AuthLoginRequested());
                      },
                    ),
            ),
          AuthError(:final message, :final previousUser) => _withOptionalHeader(
              _AuthErrorView(
                message: message,
                onRetry: () {
                  context.read<AuthBloc>().add(
                        previousUser != null
                            ? const AuthAddAccountRequested()
                            : const AuthLoginRequested(),
                      );
                },
                onCancel: previousUser != null
                    ? () {
                        context
                            .read<AuthBloc>()
                            .add(const AuthLoginCancelled());
                      }
                    : null,
              ),
            ),
        };
      },
    );
  }

  Widget _withOptionalHeader(Widget body) {
    if (headerTitleRow case final header?) {
      return Column(
        children: [
          header,
          Expanded(child: body),
        ],
      );
    }
    return body;
  }
}

class _AuthErrorView extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;
  final VoidCallback? onCancel;

  const _AuthErrorView({
    required this.message,
    required this.onRetry,
    this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: const Color(0xFF121212),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.error_outline_rounded,
                color: Color(0xFFF3727F),
                size: 48.0,
              ),
              const SizedBox(height: 16.0),
              Text(
                message,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Color(0xFFB3B3B3),
                  fontSize: 15.0,
                ),
              ),
              const SizedBox(height: 24.0),
              TextButton(
                onPressed: onRetry,
                child: const Text(
                  'Try again',
                  style: TextStyle(
                    color: Color(0xFF1ED760),
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (onCancel case final cancelCallback?) ...[
                const SizedBox(height: 8.0),
                TextButton(
                  onPressed: cancelCallback,
                  child: const Text(
                    'Back',
                    style: TextStyle(
                      color: Color(0xFFB3B3B3),
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
