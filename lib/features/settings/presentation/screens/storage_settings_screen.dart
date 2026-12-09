import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:musify_mu/features/settings/application/settings_cubit.dart';
import 'package:musify_mu/features/settings/presentation/theme/settings_theme.dart';
import 'package:musify_mu/features/settings/presentation/widgets/settings_components.dart';

class StorageSettingsScreen extends StatelessWidget {
  const StorageSettingsScreen({super.key});

  Future<void> _confirmRemoveAllDownloads(
    BuildContext context,
    SettingsCubit cubit,
  ) async {
    final confirmed = await showSettingsConfirmDialog(
      context,
      title: 'Remove all downloads?',
      message:
          'All downloaded playlists and tracks will be removed from this device. You can download them again anytime.',
      cancelLabel: 'Cancel',
      confirmLabel: 'Remove',
      cancelKey: const ValueKey<String>('settings_remove_downloads_cancel_button'),
      confirmKey:
          const ValueKey<String>('settings_remove_downloads_confirm_button'),
      isDestructive: true,
    );
    if (confirmed) {
      await cubit.removeAllDownloads();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: SettingsColors.scaffold,
      appBar: buildSettingsAppBar(
        context,
        title: 'Storage and cache',
        backButtonKey: const ValueKey<String>('storage_settings_back_button'),
      ),
      body: BlocSelector<
          SettingsCubit,
          SettingsState,
          ({
            int downloadedBytes,
            int volatileCacheBytes,
            int freeStorageBytes,
            bool isClearingCache,
            bool isRemovingAllDownloads,
          })?>(
        selector: (state) => switch (state) {
          SettingsLoading() => null,
          SettingsLoaded(
            :final downloadedBytes,
            :final volatileCacheBytes,
            :final freeStorageBytes,
            :final isClearingCache,
            :final isRemovingAllDownloads,
          ) =>
            (
              downloadedBytes: downloadedBytes,
              volatileCacheBytes: volatileCacheBytes,
              freeStorageBytes: freeStorageBytes,
              isClearingCache: isClearingCache,
              isRemovingAllDownloads: isRemovingAllDownloads,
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
              const SettingsSectionHeader(title: 'Storage breakdown'),
              SettingsGroup(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16.0, 16.0, 16.0, 10.0),
                    child: _StorageBreakdownBar(
                      downloadedBytes: data.downloadedBytes,
                      cacheBytes: data.volatileCacheBytes,
                      freeBytes: data.freeStorageBytes,
                    ),
                  ),
                  SettingsReadoutRow(
                    label: 'Downloaded music',
                    value: SettingsFormatters.formatBytes(data.downloadedBytes),
                    valueKey: const ValueKey<String>(
                      'settings_downloaded_size_label',
                    ),
                    indicatorColor: SettingsColors.onlineAccent,
                    valueColor: SettingsColors.onlineAccent,
                  ),
                  SettingsReadoutRow(
                    label: 'Cached audio',
                    value: SettingsFormatters.formatBytes(
                      data.volatileCacheBytes,
                    ),
                    valueKey:
                        const ValueKey<String>('settings_cache_size_label'),
                    indicatorColor: SettingsColors.cacheNeutral,
                  ),
                  SettingsReadoutRow(
                    label: 'Free on device',
                    value:
                        SettingsFormatters.formatBytes(data.freeStorageBytes),
                    valueKey:
                        const ValueKey<String>('settings_free_size_label'),
                    indicatorColor: SettingsColors.border,
                  ),
                ],
              ),
              const SizedBox(height: SettingsMetrics.sectionGap),
              const SettingsSectionHeader(title: 'Manage storage'),
              SettingsGroup(
                children: [
                  SettingsActionRow(
                    key: const ValueKey<String>('settings_clear_cache_button'),
                    title: data.isClearingCache
                        ? 'Clearing cached audio...'
                        : 'Clear cached audio',
                    subtitle: 'Removes temporary playback cache only',
                    isBusy: data.isClearingCache,
                    onTap: data.isClearingCache ? null : cubit.clearAudioCache,
                  ),
                  SettingsActionRow(
                    key: const ValueKey<String>(
                      'settings_remove_downloads_button',
                    ),
                    title: data.isRemovingAllDownloads
                        ? 'Removing downloads...'
                        : 'Remove all downloads',
                    subtitle: 'Deletes downloaded tracks from this device',
                    isDestructive: true,
                    isBusy: data.isRemovingAllDownloads,
                    onTap: data.isRemovingAllDownloads ||
                            data.downloadedBytes <= 0
                        ? null
                        : () => _confirmRemoveAllDownloads(context, cubit),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}

class _StorageBreakdownBar extends StatelessWidget {
  final int downloadedBytes;
  final int cacheBytes;
  final int freeBytes;

  const _StorageBreakdownBar({
    required this.downloadedBytes,
    required this.cacheBytes,
    required this.freeBytes,
  });

  @override
  Widget build(BuildContext context) {
    final total = downloadedBytes + cacheBytes + freeBytes;
    final downloadedFlex =
        total <= 0 ? 0 : ((downloadedBytes / total) * 1000).round();
    final cacheFlex = total <= 0 ? 0 : ((cacheBytes / total) * 1000).round();
    final rawFreeFlex = 1000 - downloadedFlex - cacheFlex;
    final freeFlex = rawFreeFlex < 0 ? 0 : rawFreeFlex;

    return ClipRRect(
      borderRadius: SettingsMetrics.tagBorderRadius,
      child: SizedBox(
        height: 8.0,
        child: total <= 0
            ? const ColoredBox(color: SettingsColors.surfaceElevated)
            : Row(
                children: [
                  if (downloadedFlex > 0)
                    Expanded(
                      flex: downloadedFlex,
                      child: const ColoredBox(
                        color: SettingsColors.onlineAccent,
                      ),
                    ),
                  if (cacheFlex > 0)
                    Expanded(
                      flex: cacheFlex,
                      child: const ColoredBox(
                        color: SettingsColors.cacheNeutral,
                      ),
                    ),
                  if (freeFlex > 0)
                    Expanded(
                      flex: freeFlex,
                      child: const ColoredBox(
                        color: SettingsColors.surfaceElevated,
                      ),
                    ),
                ],
              ),
      ),
    );
  }
}
