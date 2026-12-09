import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';
import 'package:musify_mu/features/auth/domain/entities/saved_account.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';
import 'package:musify_mu/features/auth/presentation/widgets/spotify_account_avatar.dart';
import 'package:musify_mu/features/settings/application/settings_cubit.dart';
import 'package:musify_mu/features/settings/presentation/theme/settings_theme.dart';
import 'package:musify_mu/features/settings/presentation/widgets/settings_components.dart';

class AccountSettingsScreen extends StatelessWidget {
  const AccountSettingsScreen({super.key});

  Future<void> _confirmLogout(BuildContext context, SettingsCubit cubit) async {
    final confirmed = await showSettingsConfirmDialog(
      context,
      title: 'Log out?',
      message: 'You will need to reconnect your Spotify account to stream online.',
      cancelLabel: 'Cancel',
      confirmLabel: 'Log out',
      cancelKey: const ValueKey<String>('settings_logout_cancel_button'),
      confirmKey: const ValueKey<String>('settings_logout_confirm_button'),
      isDestructive: true,
    );
    if (confirmed) {
      cubit.logout();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: SettingsColors.scaffold,
      appBar: buildSettingsAppBar(
        context,
        title: 'Account',
        backButtonKey: const ValueKey<String>('account_settings_back_button'),
      ),
      body: BlocListener<SettingsCubit, SettingsState>(
        listenWhen: (previous, current) {
          if (previous is! SettingsLoaded || current is! SettingsLoaded) {
            return false;
          }
          return previous.authState is Authenticated &&
              current.authState is Unauthenticated;
        },
        listener: (context, _) {
          Navigator.of(context).popUntil((route) => route.isFirst);
        },
        child: BlocSelector<
            SettingsCubit,
            SettingsState,
            ({
              AuthState? authState,
              String accountCatalogue,
              bool isPremiumAccount,
            })?>(
          selector: (state) => switch (state) {
            SettingsLoading() => null,
            SettingsLoaded(
              :final authState,
              :final accountCatalogue,
              :final isPremiumAccount,
            ) =>
              (
                authState: authState,
                accountCatalogue: accountCatalogue,
                isPremiumAccount: isPremiumAccount,
              ),
          },
          builder: (context, data) {
            if (data == null) {
              return const Center(
                child: CircularProgressIndicator(
                  color: SettingsColors.onlineAccent,
                ),
              );
            }

            final cubit = context.read<SettingsCubit>();
            final hasAuthControl = cubit.hasAuthSessionControl;
            final planLabel =
                SettingsFormatters.formatCatalogue(data.accountCatalogue);
            final planSubtitle = data.isPremiumAccount
                ? 'Very high audio (320 kbps) unlocked'
                : 'Standard audio up to 160 kbps';

            final (
              SpotifyUser? activeUser,
              List<SavedAccount> otherAccounts,
              bool isTransitioning,
            ) = switch (data.authState) {
              Authenticated(:final user, :final otherAccounts) => (
                  user,
                  otherAccounts,
                  false,
                ),
              Authenticating() => (null, const <SavedAccount>[], true),
              SwitchingAccount() => (null, const <SavedAccount>[], true),
              Unauthenticated(:final savedAccounts) => (
                  null,
                  savedAccounts,
                  false,
                ),
              AuthError(:final savedAccounts) => (
                  null,
                  savedAccounts,
                  false,
                ),
              null => (null, const <SavedAccount>[], false),
            };

            return ListView(
              padding: const EdgeInsets.fromLTRB(
                SettingsMetrics.screenHorizontalPadding,
                12.0,
                SettingsMetrics.screenHorizontalPadding,
                32.0,
              ),
              children: [
                const SettingsSectionHeader(title: 'Profile'),
                _ProfileCard(
                  activeUser: activeUser,
                  isTransitioning: isTransitioning,
                  planLabel: planLabel,
                ),
                const SizedBox(height: SettingsMetrics.sectionGap),
                const SettingsSectionHeader(title: 'Your plan'),
                SettingsGroup(
                  children: [
                    SettingsReadoutRow(
                      label: 'Subscription',
                      value: planLabel,
                      valueKey:
                          const ValueKey<String>('settings_account_plan_label'),
                      valueColor: data.isPremiumAccount
                          ? SettingsColors.onlineAccent
                          : SettingsColors.textSecondary,
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16.0, 0.0, 16.0, 14.0),
                      child: Text(
                        planSubtitle,
                        style: const TextStyle(
                          color: SettingsColors.textSecondary,
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                  ],
                ),
                if (hasAuthControl) ...[
                  if (otherAccounts.isNotEmpty) ...[
                    const SizedBox(height: SettingsMetrics.sectionGap),
                    const SettingsSectionHeader(title: 'Switch account'),
                    SettingsGroup(
                      dividerInset: SettingsMetrics.iconDividerInset,
                      children: [
                        for (final account in otherAccounts)
                          _SavedAccountRow(
                            key: ValueKey<String>(
                              'account_switch_${account.userId}',
                            ),
                            account: account,
                            onTap: isTransitioning
                                ? null
                                : () => cubit.switchAccount(account.userId),
                          ),
                      ],
                    ),
                  ],
                  const SizedBox(height: SettingsMetrics.sectionGap),
                  const SettingsSectionHeader(title: 'Session'),
                  SettingsGroup(
                    children: [
                      if (activeUser != null) ...[
                        SettingsActionRow(
                          key: const ValueKey<String>(
                            'settings_add_account_button',
                          ),
                          title: 'Add another account',
                          subtitle: 'Sign in with a second Spotify profile',
                          onTap: isTransitioning ? null : cubit.addAccount,
                        ),
                        SettingsActionRow(
                          key: const ValueKey<String>('settings_logout_button'),
                          title: 'Log out',
                          subtitle: 'Disconnect the active Spotify session',
                          isDestructive: true,
                          onTap: isTransitioning
                              ? null
                              : () => _confirmLogout(context, cubit),
                        ),
                      ] else
                        SettingsActionRow(
                          key: const ValueKey<String>(
                            'settings_connect_spotify_button',
                          ),
                          title: 'Connect Spotify',
                          subtitle: 'Sign in to enable online streaming',
                          onTap: isTransitioning ? null : cubit.connectSpotify,
                        ),
                    ],
                  ),
                ],
              ],
            );
          },
        ),
      ),
    );
  }
}

class _ProfileCard extends StatelessWidget {
  final SpotifyUser? activeUser;
  final bool isTransitioning;
  final String planLabel;

  const _ProfileCard({
    required this.activeUser,
    required this.isTransitioning,
    required this.planLabel,
  });

  @override
  Widget build(BuildContext context) {
    final user = activeUser;

    return Container(
      padding: const EdgeInsets.all(16.0),
      decoration: BoxDecoration(
        color: SettingsColors.groupSurface,
        borderRadius: SettingsMetrics.cardBorderRadius,
        border: Border.all(
          color: SettingsColors.border,
          width: SettingsMetrics.borderWidth,
        ),
      ),
      child: Row(
        children: [
          if (user != null)
            SpotifyAccountAvatar(
              avatarUrl: user.avatarUrl,
              displayName: user.displayName,
              size: 48.0,
            )
          else
            Container(
              width: 48.0,
              height: 48.0,
              decoration: BoxDecoration(
                color: SettingsColors.surfaceElevated,
                borderRadius: SettingsMetrics.badgeBorderRadius,
              ),
              child: const Icon(
                Icons.person_outline_rounded,
                color: SettingsColors.textSecondary,
                size: 24.0,
              ),
            ),
          const SizedBox(width: 14.0),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  user != null
                      ? user.displayName
                      : isTransitioning
                          ? 'Updating session...'
                          : 'Not connected',
                  style: const TextStyle(
                    color: SettingsColors.textPrimary,
                    fontSize: 15.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 3.0),
                Text(
                  switch (user) {
                    final u? => switch (u.email) {
                        final mail? when mail.isNotEmpty =>
                          '$mail (${switch (u.country) { final c? when c.isNotEmpty => c, _ => planLabel }})',
                        _ => '@${u.id}',
                      },
                    null => 'Sign in to access Spotify profile details',
                  },
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: SettingsColors.textSecondary,
                    fontSize: 12.5,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SavedAccountRow extends StatelessWidget {
  final SavedAccount account;
  final VoidCallback? onTap;

  const _SavedAccountRow({
    super.key,
    required this.account,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        highlightColor: SettingsColors.surfacePressed.withValues(alpha: 0.6),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14.0, vertical: 12.0),
          child: Row(
            children: [
              SpotifyAccountAvatar(
                avatarUrl: account.avatarUrl,
                displayName: account.displayName,
                size: 36.0,
                avatarColor: account.avatarColor,
              ),
              const SizedBox(width: 14.0),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      account.displayName,
                      style: const TextStyle(
                        color: SettingsColors.textPrimary,
                        fontSize: 14.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    Text(
                      '@${account.userId}',
                      style: const TextStyle(
                        color: SettingsColors.textSecondary,
                        fontSize: 12.0,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(
                Icons.swap_horiz_rounded,
                size: 20.0,
                color: SettingsColors.textMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
