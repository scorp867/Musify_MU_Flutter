import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';
import 'package:musify_mu/features/settings/application/settings_cubit.dart';

class SettingsScreen extends StatelessWidget {
  final VoidCallback? onOpenLocalLibrary;

  const SettingsScreen({
    super.key,
    this.onOpenLocalLibrary,
  });

  static const Color _bgDark = Color(0xFF121212);
  static const Color _cardSurface = Color(0xFF1E1E1E);
  static const Color _cardBorder = Color(0xFF2C2C2C);
  static const Color _spotifyGreen = Color(0xFF1ED760);
  static const Color _textPrimary = Color(0xFFFFFFFF);
  static const Color _textSecondary = Color(0xFFB3B3B3);
  static const Color _offlineAmber = Color(0xFFF5A623);
  static const Color _dangerRed = Color(0xFFE91429);

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0.0 MB';
    final mb = bytes / (1024 * 1024);
    if (mb < 1.0) {
      final kb = (bytes / 1024).round();
      return '$kb KB';
    }
    return '${mb.toStringAsFixed(1)} MB';
  }

  static String _formatCatalogue(String catalogue) {
    final trimmed = catalogue.trim();
    if (trimmed.isEmpty) return 'Free';
    return trimmed[0].toUpperCase() + trimmed.substring(1).toLowerCase();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _bgDark,
      appBar: AppBar(
        backgroundColor: _bgDark,
        elevation: 0,
        leading: IconButton(
          key: const ValueKey<String>('settings_back_button'),
          icon: const Icon(Icons.arrow_back_rounded, color: _textPrimary),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: const Text(
          'Settings',
          style: TextStyle(
            color: _textPrimary,
            fontSize: 18,
            fontWeight: FontWeight.w700,
          ),
        ),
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
        child: BlocBuilder<SettingsCubit, SettingsState>(
          builder: (context, state) {
            return switch (state) {
              SettingsLoading() => const Center(
                  child: CircularProgressIndicator(color: _spotifyGreen),
                ),
              SettingsLoaded() => _buildContent(context, state),
            };
          },
        ),
      ),
    );
  }

  Future<void> _showBulkRedownloadDialog(
    BuildContext context, {
    required SettingsCubit cubit,
    required BulkRedownloadPreflight preflight,
    required StreamQualityTier targetTier,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) {
        final sizeLabel = _formatBytes(preflight.totalDownloadBytes);
        final trackWord = preflight.totalTracks == 1 ? 'track' : 'tracks';
        final storageWarning = preflight.hasSufficientStorage
            ? ''
            : ' Your device does not have enough free storage for this update.';

        return AlertDialog(
          backgroundColor: _cardSurface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: const BorderSide(color: _cardBorder),
          ),
          title: const Text(
            'Redownload saved music?',
            style: TextStyle(
              color: _textPrimary,
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
          content: Text(
            'Changing download quality to ${targetTier.label} will redownload '
            '${preflight.totalTracks} $trackWord ($sizeLabel).$storageWarning',
            style: const TextStyle(
              color: _textSecondary,
              fontSize: 14,
              height: 1.4,
            ),
          ),
          actions: [
            TextButton(
              key: const ValueKey<String>('settings_redownload_cancel_button'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text(
                'Not now',
                style: TextStyle(color: _textSecondary),
              ),
            ),
            ElevatedButton(
              key: const ValueKey<String>('settings_redownload_confirm_button'),
              onPressed: preflight.hasSufficientStorage
                  ? () => Navigator.of(dialogContext).pop(true)
                  : null,
              style: ElevatedButton.styleFrom(
                backgroundColor: _spotifyGreen,
                foregroundColor: Colors.black,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              child: const Text(
                'Redownload',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ],
        );
      },
    );

    if (confirmed == true) {
      await cubit.confirmBulkRedownload();
    } else {
      cubit.dismissBulkRedownload();
    }
  }

  Future<void> _confirmRemoveAllDownloads(
    BuildContext context,
    SettingsCubit cubit,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: _cardSurface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: const BorderSide(color: _cardBorder),
          ),
          title: const Text(
            'Remove all downloads?',
            style: TextStyle(
              color: _textPrimary,
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
          content: const Text(
            'All downloaded playlists and tracks will be removed from this device. '
            'You can download them again anytime.',
            style: TextStyle(
              color: _textSecondary,
              fontSize: 14,
              height: 1.4,
            ),
          ),
          actions: [
            TextButton(
              key: const ValueKey<String>(
                'settings_remove_downloads_cancel_button',
              ),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text(
                'Cancel',
                style: TextStyle(color: _textSecondary),
              ),
            ),
            ElevatedButton(
              key: const ValueKey<String>(
                'settings_remove_downloads_confirm_button',
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              style: ElevatedButton.styleFrom(
                backgroundColor: _dangerRed,
                foregroundColor: _textPrimary,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              child: const Text(
                'Remove',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ],
        );
      },
    );

    if (confirmed == true) {
      await cubit.removeAllDownloads();
    }
  }

  Widget _buildContent(BuildContext context, SettingsLoaded state) {
    final cubit = context.read<SettingsCubit>();
    final isOnlineMode = state.isOnlineMode;
    final modeColor = isOnlineMode ? _spotifyGreen : _offlineAmber;
    final modeTitle =
        isOnlineMode ? 'Online Mode Settings' : 'Offline Mode Settings';
    final modeDescription = isOnlineMode
        ? 'Streaming bitrate, download audio quality, and offline playback controls.'
        : 'Offline downloaded playback and local music storage controls. Network streaming is disabled while Offline Mode is active.';

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 36),
      children: [
        Container(
          key: ValueKey<String>(
            isOnlineMode
                ? 'settings_mode_banner_online'
                : 'settings_mode_banner_offline',
          ),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: _cardSurface,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: modeColor.withValues(alpha: 0.45),
              width: 1,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    isOnlineMode
                        ? Icons.wifi_tethering_rounded
                        : Icons.wifi_off_rounded,
                    color: modeColor,
                    size: 20,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      modeTitle,
                      style: const TextStyle(
                        color: _textPrimary,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: modeColor.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      isOnlineMode
                          ? _formatCatalogue(state.accountCatalogue)
                          : 'Offline',
                      style: TextStyle(
                        color: modeColor,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                modeDescription,
                style: const TextStyle(
                  color: _textSecondary,
                  fontSize: 13,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 24),
        if (isOnlineMode) ...[
          const _SectionHeader(
            title: 'Audio Quality',
            subtitle:
                'Choose streaming quality separately for Wi-Fi, cellular, and offline downloads.',
          ),
          const SizedBox(height: 12),
          _QualityGroupCard(
            key: const ValueKey<String>('wifi_quality_group'),
            header: 'Wi-Fi streaming',
            tiers: StreamQualityTier.values,
            selectedTier: state.qualitySettings.wifiQuality,
            isPremiumAccount: state.isPremiumAccount,
            onSelect: cubit.setWifiQuality,
          ),
          const SizedBox(height: 16),
          _QualityGroupCard(
            key: const ValueKey<String>('cellular_quality_group'),
            header: 'Cellular streaming',
            tiers: StreamQualityTier.values,
            selectedTier: state.qualitySettings.cellularQuality,
            isPremiumAccount: state.isPremiumAccount,
            onSelect: cubit.setCellularQuality,
          ),
          const SizedBox(height: 16),
          _QualityGroupCard(
            key: const ValueKey<String>('download_quality_group'),
            header: 'Download audio quality',
            tiers: StreamQualityTier.downloadOptions,
            selectedTier: state.qualitySettings.downloadQuality,
            isPremiumAccount: state.isPremiumAccount,
            onSelect: cubit.setDownloadQuality,
          ),
          const SizedBox(height: 16),
          Material(
            color: _cardSurface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: const BorderSide(color: _cardBorder),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                SwitchListTile(
                  key: const ValueKey<String>('auto_adjust_quality_switch'),
                  value: state.qualitySettings.allowAutoAdjust,
                  onChanged: cubit.setAllowAutoAdjust,
                  activeThumbColor: _spotifyGreen,
                  title: const Text(
                    'Auto-adjust quality',
                    style: TextStyle(
                      color: _textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  subtitle: const Text(
                    'Lowers audio bitrate automatically on slow connections to prevent rebuffering.',
                    style: TextStyle(
                      color: _textSecondary,
                      fontSize: 12,
                      height: 1.35,
                    ),
                  ),
                ),
                const Divider(height: 1, color: _cardBorder),
                SwitchListTile(
                  key: const ValueKey<String>('bg_complete_cache_switch'),
                  value: state.qualitySettings.backgroundCompleteActiveTrack,
                  onChanged: cubit.setBackgroundCompleteActiveTrack,
                  activeThumbColor: _spotifyGreen,
                  title: const Text(
                    'Cache played songs for offline',
                    style: TextStyle(
                      color: _textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  subtitle: const Text(
                    'Downloads remaining audio blocks of songs you play so they stay playable without internet.',
                    style: TextStyle(
                      color: _textSecondary,
                      fontSize: 12,
                      height: 1.35,
                    ),
                  ),
                ),
                const Divider(height: 1, color: _cardBorder),
                SwitchListTile(
                  key: const ValueKey<String>('download_over_cellular_switch'),
                  value: state.qualitySettings.downloadOverCellular,
                  onChanged: cubit.setDownloadOverCellular,
                  activeThumbColor: _spotifyGreen,
                  title: const Text(
                    'Download over cellular',
                    style: TextStyle(
                      color: _textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  subtitle: const Text(
                    'Allows downloading playlists and tracks when connected to cellular data.',
                    style: TextStyle(
                      color: _textSecondary,
                      fontSize: 12,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
        ] else ...[
          const _SectionHeader(
            title: 'Offline Playback',
            subtitle:
                'Downloaded Spotify music and local audio files on your device remain playable here without an internet connection.',
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: _cardSurface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: _cardBorder),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Offline Mode is active',
                  style: TextStyle(
                    color: _textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Tap the logo in the top-right header anytime to switch back to Online Mode and configure streaming or download quality.',
                  style: TextStyle(
                    color: _textSecondary,
                    fontSize: 13,
                    height: 1.4,
                  ),
                ),
                if (onOpenLocalLibrary case final openLocal?) ...[
                  const SizedBox(height: 14),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton(
                      key: const ValueKey<String>('settings_open_local_library'),
                      onPressed: openLocal,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: _textPrimary,
                        side: const BorderSide(color: _cardBorder),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        padding: const EdgeInsets.symmetric(vertical: 12),
                      ),
                      child: const Text('Browse Local Library'),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 24),
        ],
        const _SectionHeader(
          title: 'Storage & Offline Cache',
          subtitle:
              'Downloaded music is pinned separately from temporary playback cache.',
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: _cardSurface,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: _cardBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Downloaded music',
                    style: TextStyle(
                      color: _textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    _formatBytes(state.downloadedBytes),
                    key: const ValueKey<String>(
                      'settings_downloaded_size_label',
                    ),
                    style: const TextStyle(
                      color: _spotifyGreen,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Cached audio (volatile)',
                    style: TextStyle(
                      color: _textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    _formatBytes(state.volatileCacheBytes),
                    key: const ValueKey<String>('settings_cache_size_label'),
                    style: const TextStyle(
                      color: _textSecondary,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              const Text(
                'Clearing cached audio removes temporary playback files without affecting downloaded music.',
                style: TextStyle(
                  color: _textSecondary,
                  fontSize: 12,
                  height: 1.35,
                ),
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  key: const ValueKey<String>('settings_clear_cache_button'),
                  onPressed:
                      state.isClearingCache ? null : cubit.clearAudioCache,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF2A2A2A),
                    foregroundColor: _textPrimary,
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                  child: Text(
                    state.isClearingCache ? 'Clearing...' : 'Clear cached audio',
                  ),
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton(
                  key: const ValueKey<String>(
                    'settings_remove_downloads_button',
                  ),
                  onPressed:
                      state.isRemovingAllDownloads || state.downloadedBytes <= 0
                          ? null
                          : () => _confirmRemoveAllDownloads(context, cubit),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: _dangerRed,
                    disabledForegroundColor: _textSecondary.withValues(
                      alpha: 0.45,
                    ),
                    side: BorderSide(
                      color: state.downloadedBytes > 0
                          ? _dangerRed.withValues(alpha: 0.55)
                          : _cardBorder,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                  child: Text(
                    state.isRemovingAllDownloads
                        ? 'Removing downloads...'
                        : 'Remove all downloads',
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;
  final String subtitle;

  const _SectionHeader({
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(
            color: Color(0xFFFFFFFF),
            fontSize: 17,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          subtitle,
          style: const TextStyle(
            color: Color(0xFFB3B3B3),
            fontSize: 13,
            height: 1.35,
          ),
        ),
      ],
    );
  }
}

class _QualityGroupCard extends StatelessWidget {
  final String header;
  final List<StreamQualityTier> tiers;
  final StreamQualityTier selectedTier;
  final bool isPremiumAccount;
  final ValueChanged<StreamQualityTier> onSelect;

  const _QualityGroupCard({
    super.key,
    required this.header,
    required this.tiers,
    required this.selectedTier,
    required this.isPremiumAccount,
    required this.onSelect,
  });

  static const Color _cardSurface = Color(0xFF1E1E1E);
  static const Color _cardBorder = Color(0xFF2C2C2C);
  static const Color _spotifyGreen = Color(0xFF1ED760);
  static const Color _textPrimary = Color(0xFFFFFFFF);
  static const Color _textSecondary = Color(0xFFB3B3B3);

  @override
  Widget build(BuildContext context) {
    return Material(
      color: _cardSurface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: _cardBorder),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
            child: Text(
              header,
              style: const TextStyle(
                color: _textSecondary,
                fontSize: 12,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.4,
              ),
            ),
          ),
          const Divider(height: 1, color: _cardBorder),
          for (int i = 0; i < tiers.length; i++) ...[
            if (i > 0) const Divider(height: 1, color: _cardBorder),
            _buildTierRow(tiers[i]),
          ],
        ],
      ),
    );
  }

  Widget _buildTierRow(StreamQualityTier tier) {
    final isLocked =
        tier == StreamQualityTier.veryHigh && !isPremiumAccount;
    final isSelected = selectedTier == tier && !isLocked;

    return InkWell(
      key: ValueKey<String>('${header}_${tier.name}'),
      onTap: isLocked ? null : () => onSelect(tier),
      child: Opacity(
        opacity: isLocked ? 0.50 : 1.0,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          tier.label,
                          style: const TextStyle(
                            color: _textPrimary,
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (isLocked) ...[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFF2C2C2C),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: const Text(
                              'Requires Premium',
                              style: TextStyle(
                                color: _textSecondary,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      tier.subtitle,
                      style: const TextStyle(
                        color: _textSecondary,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              if (isLocked)
                const Icon(
                  Icons.lock_outline_rounded,
                  color: _textSecondary,
                  size: 18,
                )
              else
                Icon(
                  isSelected
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_unchecked_rounded,
                  color: isSelected ? _spotifyGreen : _textSecondary,
                  size: 22,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
