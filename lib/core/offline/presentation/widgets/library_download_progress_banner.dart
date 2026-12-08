import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:musify_mu/core/offline/application/offline_availability_cubit.dart';
import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';
import 'package:musify_mu/core/offline/presentation/widgets/offline_download_badge.dart';
import 'package:musify_mu/core/ui/icons/spotify_encore_icons.dart';

/// Library sync progress banner (`DownloadProgressBannerView` parity).
///
/// Renders only while [OfflineTotalProgress.downloading] is `true`. Uses a
/// granular [BlocSelector] on [OfflineAvailabilityCubit] and safely collapses to
/// `SizedBox.shrink()` when no cubit is present in isolated test trees.
class LibraryDownloadProgressBanner extends StatelessWidget {
  static const Color _cardSurface = Color(0xFF1E1E1E);
  static const Color _cardBorder = Color(0xFF2C2C2C);
  static const Color _downloadedGreen = Color(0xFF1ED760);
  static const Color _textPrimary = Color(0xFFFFFFFF);
  static const Color _textSecondary = Color(0xFFB3B3B3);
  static const Color _progressTrack = Color(0xFF333333);

  final OfflineTotalProgress? progressOverride;

  const LibraryDownloadProgressBanner({
    super.key,
    this.progressOverride,
  });

  @override
  Widget build(BuildContext context) {
    if (progressOverride case final override?) {
      return _buildBanner(override);
    }

    final cubit = readOptionalOfflineProvider<OfflineAvailabilityCubit>(context);
    if (cubit == null) {
      return const SizedBox.shrink();
    }

    return BlocSelector<OfflineAvailabilityCubit, OfflineAvailabilityState,
        OfflineTotalProgress>(
      bloc: cubit,
      selector: (state) => state.totalProgress,
      builder: (context, progress) => _buildBanner(progress),
    );
  }

  Widget _buildBanner(OfflineTotalProgress progress) {
    if (!progress.downloading) {
      return const SizedBox.shrink();
    }

    final double? fraction;
    if (progress.percentComplete > 0.0) {
      fraction = (progress.percentComplete / 100.0).clamp(0.0, 1.0);
    } else if (progress.totalTracks > 0 && progress.downloadedTracks > 0) {
      fraction = (progress.downloadedTracks / progress.totalTracks).clamp(
        0.0,
        1.0,
      );
    } else {
      fraction = null;
    }

    final subtitle = progress.totalTracks > 0
        ? '${progress.downloadedTracks} of ${progress.totalTracks} tracks'
        : 'Preparing offline downloads';

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Container(
        key: const ValueKey<String>('library_download_progress_banner'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: _cardSurface,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: _cardBorder),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                SpotifyIcon.download(
                  color: _downloadedGreen,
                  size: 18,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        'Downloading',
                        style: TextStyle(
                          color: _textPrimary,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: const TextStyle(
                          color: _textSecondary,
                          fontSize: 12,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '${progress.percentComplete.round()}%',
                  style: const TextStyle(
                    color: _textPrimary,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: SizedBox(
                height: 3,
                child: LinearProgressIndicator(
                  value: fraction,
                  backgroundColor: _progressTrack,
                  valueColor: const AlwaysStoppedAnimation<Color>(
                    _downloadedGreen,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
