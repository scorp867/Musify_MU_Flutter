import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';
import 'package:musify_mu/features/settings/application/settings_cubit.dart';
import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';
import 'package:musify_mu/features/settings/presentation/theme/settings_theme.dart';
import 'package:musify_mu/features/settings/presentation/widgets/settings_components.dart';

class MediaQualitySettingsScreen extends StatelessWidget {
  const MediaQualitySettingsScreen({super.key});

  Future<void> _showBulkRedownloadDialog(
    BuildContext context, {
    required SettingsCubit cubit,
    required BulkRedownloadPreflight preflight,
    required StreamQualityTier targetTier,
  }) async {
    final sizeLabel = SettingsFormatters.formatBytes(
      preflight.totalDownloadBytes,
    );
    final trackWord = preflight.totalTracks == 1 ? 'track' : 'tracks';
    final storageWarning = preflight.hasSufficientStorage
        ? ''
        : ' Your device does not have enough free storage for this update.';

    final confirmed = await showSettingsConfirmDialog(
      context,
      title: 'Redownload saved music?',
      message:
          'Changing download quality to ${targetTier.label} will redownload '
          '${preflight.totalTracks} $trackWord ($sizeLabel).$storageWarning',
      cancelLabel: 'Not now',
      confirmLabel: 'Redownload',
      cancelKey: const ValueKey<String>('settings_redownload_cancel_button'),
      confirmKey: const ValueKey<String>('settings_redownload_confirm_button'),
      confirmEnabled: preflight.hasSufficientStorage,
    );

    if (confirmed) {
      await cubit.confirmBulkRedownload();
    } else {
      cubit.dismissBulkRedownload();
    }
  }

  Future<void> _pickWifiQuality(
    BuildContext context,
    SettingsCubit cubit,
    AudioQualitySettings quality,
    bool isPremium,
  ) async {
    final selected = await showQualityPickerSheet(
      context,
      title: 'Wi-Fi streaming',
      keyPrefix: 'Wi-Fi streaming',
      tiers: StreamQualityTier.values,
      selectedTier: quality.wifiQuality,
      isPremiumAccount: isPremium,
      note: 'Quality changes apply to the next streamed track.',
    );
    if (selected != null) {
      await cubit.setWifiQuality(selected);
    }
  }

  Future<void> _pickCellularQuality(
    BuildContext context,
    SettingsCubit cubit,
    AudioQualitySettings quality,
    bool isPremium,
  ) async {
    final selected = await showQualityPickerSheet(
      context,
      title: 'Cellular streaming',
      keyPrefix: 'Cellular streaming',
      tiers: StreamQualityTier.values,
      selectedTier: quality.cellularQuality,
      isPremiumAccount: isPremium,
      note: 'Quality changes apply to the next streamed track.',
    );
    if (selected != null) {
      await cubit.setCellularQuality(selected);
    }
  }

  Future<void> _pickDownloadQuality(
    BuildContext context,
    SettingsCubit cubit,
    AudioQualitySettings quality,
    bool isPremium,
  ) async {
    final selected = await showQualityPickerSheet(
      context,
      title: 'Download audio quality',
      keyPrefix: 'Download audio quality',
      tiers: StreamQualityTier.downloadOptions,
      selectedTier: quality.downloadQuality,
      isPremiumAccount: isPremium,
      note: 'Higher bitrates use more device storage.',
    );
    if (selected != null) {
      await cubit.setDownloadQuality(selected);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: SettingsColors.scaffold,
      appBar: buildSettingsAppBar(
        context,
        title: 'Media quality',
        backButtonKey:
            const ValueKey<String>('media_quality_settings_back_button'),
      ),
      body: BlocListener<SettingsCubit, SettingsState>(
        listenWhen: (previous, current) {
          if (current is! SettingsLoaded) return false;
          final nextPreflight = current.pendingRedownloadPreflight;
          if (nextPreflight == null) return false;
          if (previous is! SettingsLoaded) return true;
          return previous.pendingRedownloadPreflight != nextPreflight;
        },
        listener: (context, state) {
          if (state is! SettingsLoaded) return;
          final preflight = state.pendingRedownloadPreflight;
          final targetTier = state.pendingRedownloadTier;
          if (preflight == null || targetTier == null) return;
          unawaited(
            _showBulkRedownloadDialog(
              context,
              cubit: context.read<SettingsCubit>(),
              preflight: preflight,
              targetTier: targetTier,
            ),
          );
        },
        child: BlocSelector<
            SettingsCubit,
            SettingsState,
            ({AudioQualitySettings quality, bool isPremium})?>(
          selector: (state) => switch (state) {
            SettingsLoading() => null,
            SettingsLoaded(:final qualitySettings, :final isPremiumAccount) => (
                quality: qualitySettings,
                isPremium: isPremiumAccount,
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

            return ListView(
              padding: const EdgeInsets.fromLTRB(
                SettingsMetrics.screenHorizontalPadding,
                12.0,
                SettingsMetrics.screenHorizontalPadding,
                32.0,
              ),
              children: [
                const SettingsSectionHeader(title: 'Audio streaming'),
                SettingsGroup(
                  children: [
                    SettingsNavRow(
                      key: const ValueKey<String>('settings_wifi_quality_row'),
                      title: 'Wi-Fi streaming',
                      subtitle: data.quality.wifiQuality.subtitle,
                      trailingValue: data.quality.wifiQuality.label,
                      onTap: () => _pickWifiQuality(
                        context,
                        cubit,
                        data.quality,
                        data.isPremium,
                      ),
                    ),
                    SettingsNavRow(
                      key: const ValueKey<String>(
                        'settings_cellular_quality_row',
                      ),
                      title: 'Cellular streaming',
                      subtitle: data.quality.cellularQuality.subtitle,
                      trailingValue: data.quality.cellularQuality.label,
                      onTap: () => _pickCellularQuality(
                        context,
                        cubit,
                        data.quality,
                        data.isPremium,
                      ),
                    ),
                    SettingsToggleRow(
                      switchKey: const ValueKey<String>(
                        'auto_adjust_quality_switch',
                      ),
                      title: 'Auto-adjust quality',
                      subtitle: 'Lower bitrate automatically on slow networks',
                      value: data.quality.allowAutoAdjust,
                      onChanged: cubit.setAllowAutoAdjust,
                    ),
                  ],
                ),
                const SizedBox(height: SettingsMetrics.sectionGap),
                const SettingsSectionHeader(title: 'Downloads'),
                SettingsGroup(
                  children: [
                    SettingsNavRow(
                      key: const ValueKey<String>(
                        'settings_download_quality_row',
                      ),
                      title: 'Download audio quality',
                      subtitle: data.quality.downloadQuality.subtitle,
                      trailingValue: data.quality.downloadQuality.label,
                      onTap: () => _pickDownloadQuality(
                        context,
                        cubit,
                        data.quality,
                        data.isPremium,
                      ),
                    ),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
