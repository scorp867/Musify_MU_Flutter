import 'package:flutter/material.dart';
import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';
import 'package:musify_mu/core/ui/icons/spotify_encore_icons.dart';

/// Maps a per-track [OfflineItemState] to an equivalent [OfflineContextState]
/// so single-item download controls share [OfflineDownloadButton] rendering.
OfflineContextState offlineContextStateFromItemState(OfflineItemState state) {
  return switch (state) {
    OfflineItemNotDownloaded() ||
    OfflineItemExpired() ||
    OfflineItemLimitExceeded() =>
      const OfflineContextNotDownloaded(),
    OfflineItemWaiting(:final reason, :final progressPercent) =>
      OfflineContextWaiting(reason, progressPercent.toDouble()),
    OfflineItemWaitingForRedownload(:final progressPercent) =>
      OfflineContextWaiting(
        OfflineWaitingReason.inQueue,
        progressPercent.toDouble(),
      ),
    OfflineItemDownloading(:final progressPercent) => OfflineContextDownloading(
        OfflineProgress(
          percentComplete: progressPercent.toDouble(),
          downloadedTracks: 0,
          totalTracks: 1,
          downloadedBytes: 0,
          totalBytes: 0,
        ),
      ),
    OfflineItemDownloaded(:final fileSizeBytes) =>
      OfflineContextDownloaded(1, fileSizeBytes),
    OfflineItemError(:final code) => OfflineContextError(code),
  };
}

/// Spotify-parity collection/track download button (`DownloadButtonView` / `q3u`).
///
/// Renders `NotDownloaded`, `Requested`, `Waiting`, `Downloading(percentComplete)`,
/// `Downloaded`, and `Error` states uniformly without pill shapes or infinite
/// animations in waiting/idle states.
class OfflineDownloadButton extends StatelessWidget {
  static const Color _downloadedGreen = Color(0xFF1ED760);
  static const Color _subduedGray = Color(0xFFB3B3B3);
  static const Color _progressTrack = Color(0x40FFFFFF);

  final OfflineContextState contextState;
  final VoidCallback? onPressed;
  final double iconSize;
  final double buttonSize;

  const OfflineDownloadButton({
    super.key,
    required this.contextState,
    required this.onPressed,
    this.iconSize = 24.0,
    this.buttonSize = 40.0,
  });

  @override
  Widget build(BuildContext context) {
    final (Widget icon, String tooltip) = _buildIconAndTooltip(contextState);

    return SizedBox(
      width: buttonSize,
      height: buttonSize,
      child: IconButton(
        icon: icon,
        onPressed: onPressed,
        tooltip: tooltip,
        padding: EdgeInsets.zero,
      ),
    );
  }

  (Widget, String) _buildIconAndTooltip(OfflineContextState state) {
    return switch (state) {
      OfflineContextNotDownloaded() => (
          SpotifyIcon.download(
            key: const ValueKey<String>('offline_download_button_idle'),
            color: _subduedGray,
            size: iconSize,
          ),
          'Download for offline',
        ),
      OfflineContextRequested() => (
          _buildWaitingIcon(0.0),
          'Waiting to download',
        ),
      OfflineContextWaiting(:final reason, :final percentComplete) => (
          _buildWaitingIcon(percentComplete),
          _waitingTooltip(reason),
        ),
      OfflineContextDownloading(:final progress) => (
          _buildDownloadingIcon(progress.percentComplete),
          'Downloading ${progress.percentComplete.round()}%',
        ),
      OfflineContextDownloaded() => (
          SpotifyIcon.downloaded(
            key: const ValueKey<String>('offline_download_button_downloaded'),
            color: _downloadedGreen,
            size: iconSize,
          ),
          'Downloaded',
        ),
      OfflineContextError() => (
          SpotifyIcon.error(
            key: const ValueKey<String>('offline_download_button_error'),
            color: Colors.white,
            size: iconSize,
          ),
          'Download failed',
        ),
    };
  }

  Widget _buildWaitingIcon(double percentComplete) {
    final progressValue = percentComplete > 0.0
        ? (percentComplete / 100.0).clamp(0.0, 1.0)
        : 0.0;
    return SizedBox(
      key: const ValueKey<String>('offline_download_button_waiting'),
      width: iconSize,
      height: iconSize,
      child: Stack(
        alignment: Alignment.center,
        children: [
          CircularProgressIndicator(
            strokeWidth: 1.8,
            value: progressValue,
            valueColor: const AlwaysStoppedAnimation<Color>(_subduedGray),
            backgroundColor: _progressTrack,
          ),
          SpotifyIcon.download(
            color: _subduedGray,
            size: iconSize * 0.55,
          ),
        ],
      ),
    );
  }

  Widget _buildDownloadingIcon(double percentComplete) {
    final progressValue = percentComplete > 0.0
        ? (percentComplete / 100.0).clamp(0.0, 1.0)
        : null;
    return SizedBox(
      key: const ValueKey<String>('offline_download_button_downloading'),
      width: iconSize,
      height: iconSize,
      child: Stack(
        alignment: Alignment.center,
        children: [
          CircularProgressIndicator(
            strokeWidth: 2.2,
            value: progressValue,
            valueColor: const AlwaysStoppedAnimation<Color>(_downloadedGreen),
            backgroundColor: _progressTrack,
          ),
          SpotifyIcon.download(
            color: _downloadedGreen,
            size: iconSize * 0.52,
          ),
        ],
      ),
    );
  }

  static String _waitingTooltip(OfflineWaitingReason reason) {
    return switch (reason) {
      OfflineWaitingReason.none ||
      OfflineWaitingReason.inQueue =>
        'Waiting to download',
      OfflineWaitingReason.offlineMode => 'Waiting: offline mode',
      OfflineWaitingReason.noConnection => 'Waiting for connection',
      OfflineWaitingReason.syncNotAllowed => 'Waiting for Wi-Fi',
    };
  }
}
