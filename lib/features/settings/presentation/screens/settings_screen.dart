import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';
import 'package:musify_mu/features/settings/application/settings_cubit.dart';
import 'package:musify_mu/features/settings/presentation/screens/about_settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/screens/account_settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/screens/data_saving_settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/screens/media_quality_settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/screens/playback_settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/screens/storage_settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/theme/settings_theme.dart';
import 'package:musify_mu/features/settings/presentation/widgets/settings_components.dart';

class SettingsScreen extends StatelessWidget {
  final VoidCallback? onOpenLocalLibrary;

  const SettingsScreen({
    super.key,
    this.onOpenLocalLibrary,
  });

  void _pushSubScreen(BuildContext context, Widget screen) {
    final cubit = context.read<SettingsCubit>();
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => BlocProvider<SettingsCubit>.value(
          value: cubit,
          child: screen,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: SettingsColors.scaffold,
      appBar: buildSettingsAppBar(
        context,
        title: 'Settings',
        backButtonKey: const ValueKey<String>('settings_back_button'),
        actions: [
          BlocSelector<SettingsCubit, SettingsState, bool?>(
            selector: (state) => switch (state) {
              SettingsLoading() => null,
              SettingsLoaded(:final isOnlineMode) => isOnlineMode,
            },
            builder: (context, isOnlineMode) {
              if (isOnlineMode == null) {
                return const SizedBox.shrink();
              }
              return SettingsModeBadge(isOnlineMode: isOnlineMode);
            },
          ),
        ],
      ),
      body: BlocBuilder<SettingsCubit, SettingsState>(
        builder: (context, state) {
          return switch (state) {
            SettingsLoading() => const Center(
                child: CircularProgressIndicator(
                  color: SettingsColors.onlineAccent,
                ),
              ),
            SettingsLoaded() => _buildHub(context, state),
          };
        },
      ),
    );
  }

  Widget _buildHub(BuildContext context, SettingsLoaded state) {
    final playback = state.playbackSettings;
    final playbackSummary = playback.crossfadeSeconds > 0
        ? 'Crossfade ${playback.crossfadeSeconds}s'
        : playback.gaplessPlayback
            ? 'Gapless playback'
            : 'Audio and queue';

    final downloadedLabel =
        SettingsFormatters.formatBytes(state.downloadedBytes);
    final cachedLabel =
        SettingsFormatters.formatBytes(state.volatileCacheBytes);
    final storageSummary = '$downloadedLabel downloaded, $cachedLabel cache';

    final accountSummary = switch (state.authState) {
      Authenticated(:final user) =>
        '${user.displayName} (${SettingsFormatters.formatCatalogue(state.accountCatalogue)})',
      Authenticating() ||
      SwitchingAccount() ||
      Unauthenticated() ||
      AuthError() ||
      null =>
        '${SettingsFormatters.formatCatalogue(state.accountCatalogue)} plan',
    };

    final qualitySummary =
        'Wi-Fi: ${state.qualitySettings.wifiQuality.label}, '
        'Download: ${state.qualitySettings.downloadQuality.label}';

    final dataSavingSummary = state.playbackSettings.dataSaver
        ? 'Data Saver on'
        : state.qualitySettings.downloadOverCellular
            ? 'Cellular downloads on'
            : 'Wi-Fi downloads only';

    return ListView(
      padding: const EdgeInsets.fromLTRB(
        SettingsMetrics.screenHorizontalPadding,
        12.0,
        SettingsMetrics.screenHorizontalPadding,
        36.0,
      ),
      children: [
        const SettingsSectionHeader(title: 'General settings'),
        SettingsGroup(
          dividerInset: SettingsMetrics.iconDividerInset,
          children: [
            SettingsNavRow(
              key: const ValueKey<String>('settings_hub_playback_row'),
              icon: Icons.play_circle_outline_rounded,
              title: 'Playback',
              subtitle: playbackSummary,
              onTap: () =>
                  _pushSubScreen(context, const PlaybackSettingsScreen()),
            ),
            SettingsNavRow(
              key: const ValueKey<String>('settings_hub_storage_row'),
              icon: Icons.storage_rounded,
              title: 'Storage and cache',
              subtitle: storageSummary,
              onTap: () =>
                  _pushSubScreen(context, const StorageSettingsScreen()),
            ),
            SettingsNavRow(
              key: const ValueKey<String>('settings_hub_about_row'),
              icon: Icons.info_outline_rounded,
              title: 'About and legal',
              subtitle: 'Version, privacy policy, terms',
              onTap: () => _pushSubScreen(context, const AboutSettingsScreen()),
            ),
          ],
        ),
        const SizedBox(height: SettingsMetrics.sectionGap),
        SettingsSectionHeader(
          title: 'Online mode settings',
          isActiveMode: state.isOnlineMode,
          activeAccent: SettingsColors.onlineAccent,
        ),
        SettingsGroup(
          dividerInset: SettingsMetrics.iconDividerInset,
          children: [
            SettingsNavRow(
              key: const ValueKey<String>('settings_hub_account_row'),
              icon: Icons.person_outline_rounded,
              iconAccent: SettingsColors.onlineAccent,
              title: 'Account',
              subtitle: accountSummary,
              onTap: () =>
                  _pushSubScreen(context, const AccountSettingsScreen()),
            ),
            SettingsNavRow(
              key: const ValueKey<String>('settings_hub_media_quality_row'),
              icon: Icons.graphic_eq_rounded,
              iconAccent: SettingsColors.onlineAccent,
              title: 'Media quality',
              subtitle: qualitySummary,
              onTap: () =>
                  _pushSubScreen(context, const MediaQualitySettingsScreen()),
            ),
            SettingsNavRow(
              key: const ValueKey<String>('settings_hub_data_saving_row'),
              icon: Icons.data_saver_on_rounded,
              iconAccent: SettingsColors.onlineAccent,
              title: 'Data-saving and offline',
              subtitle: dataSavingSummary,
              onTap: () =>
                  _pushSubScreen(context, const DataSavingSettingsScreen()),
            ),
          ],
        ),
        const SizedBox(height: SettingsMetrics.sectionGap),
        SettingsSectionHeader(
          title: 'Offline mode settings',
          isActiveMode: !state.isOnlineMode,
          activeAccent: SettingsColors.offlineAccent,
        ),
        const SettingsEmptySectionCard(
          key: ValueKey<String>('settings_offline_empty_card'),
          icon: Icons.offline_pin_outlined,
          title: 'No offline settings yet',
          subtitle: 'Offline-specific options will appear here later.',
        ),
      ],
    );
  }
}
