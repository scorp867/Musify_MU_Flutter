import 'package:flutter/material.dart';

import '../../domain/models/subtitle.dart';
import '../theme/betamax_video_tokens.dart';

/// Dark Spotify Encore video settings sheet (`#FF121212` / `#FF282828`) providing:
/// - Playback Speed selector (`0.5x` .. `3.0x`),
/// - Subtitles / Captions trigger, and
/// - `"Stream audio only for video podcasts"` toggle.
class VideoSettingsSheet extends StatelessWidget {
  const VideoSettingsSheet({
    required this.currentPlaybackSpeed,
    required this.onPlaybackSpeedSelected,
    required this.streamAudioOnlyForPodcasts,
    required this.onStreamAudioOnlyChanged,
    this.selectedSubtitle,
    this.onSubtitlesPressed,
    this.speedPresets = BetamaxVideoTokens.playbackSpeedPresets,
    super.key,
  });

  final double currentPlaybackSpeed;
  final ValueChanged<double> onPlaybackSpeedSelected;
  final Subtitle? selectedSubtitle;
  final VoidCallback? onSubtitlesPressed;
  final bool streamAudioOnlyForPodcasts;
  final ValueChanged<bool> onStreamAudioOnlyChanged;
  final List<double> speedPresets;

  /// Presents [VideoSettingsSheet] as a dark Encore modal bottom sheet.
  static Future<void> show(
    BuildContext context, {
    required double currentPlaybackSpeed,
    required ValueChanged<double> onPlaybackSpeedSelected,
    required bool streamAudioOnlyForPodcasts,
    required ValueChanged<bool> onStreamAudioOnlyChanged,
    Subtitle? selectedSubtitle,
    VoidCallback? onSubtitlesPressed,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      backgroundColor: BetamaxVideoTokens.backgroundBase,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16.0)),
      ),
      builder: (BuildContext sheetContext) {
        return VideoSettingsSheet(
          currentPlaybackSpeed: currentPlaybackSpeed,
          onPlaybackSpeedSelected: onPlaybackSpeedSelected,
          selectedSubtitle: selectedSubtitle,
          onSubtitlesPressed: onSubtitlesPressed,
          streamAudioOnlyForPodcasts: streamAudioOnlyForPodcasts,
          onStreamAudioOnlyChanged: onStreamAudioOnlyChanged,
        );
      },
    );
  }

  bool _isActiveSpeed(double candidate) =>
      (currentPlaybackSpeed - candidate).abs() < 0.01;

  String _subtitleStatusLabel() {
    final sub = selectedSubtitle;
    if (sub == null) {
      return 'Off';
    }
    return sub.isClosedCaption
        ? '${sub.languageCode.toUpperCase()} (CC)'
        : sub.languageCode.toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Material(
        color: BetamaxVideoTokens.backgroundBase,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16.0)),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.only(top: 10.0, bottom: 20.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Center(
                child: Container(
                  width: 36.0,
                  height: 4.0,
                  decoration: BoxDecoration(
                    color: BetamaxVideoTokens.dragHandle,
                    borderRadius: BorderRadius.circular(2.0),
                  ),
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(20.0, 16.0, 20.0, 12.0),
                child: Text(
                  'Video settings',
                  style: BetamaxVideoTokens.sheetHeader,
                ),
              ),
              const Divider(
                height: 1.0,
                thickness: 1.0,
                color: BetamaxVideoTokens.tintedBase,
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(20.0, 16.0, 20.0, 10.0),
                child: Text(
                  'Playback speed',
                  style: BetamaxVideoTokens.bodyMediumBold,
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20.0),
                child: Wrap(
                  spacing: 8.0,
                  runSpacing: 8.0,
                  children: <Widget>[
                    for (final speed in speedPresets)
                      _SpeedChip(
                        key: ValueKey<String>(
                          'video_speed_chip_${BetamaxVideoTokens.formatPlaybackSpeed(speed)}',
                        ),
                        label: BetamaxVideoTokens.formatPlaybackSpeed(speed),
                        isSelected: _isActiveSpeed(speed),
                        onTap: () => onPlaybackSpeedSelected(speed),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 16.0),
              const Divider(
                height: 1.0,
                thickness: 1.0,
                color: BetamaxVideoTokens.tintedBase,
              ),
              InkWell(
                key: const ValueKey<String>('video_settings_subtitles_row'),
                onTap: onSubtitlesPressed,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minHeight: BetamaxVideoTokens.minTouchTargetSize,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20.0,
                      vertical: 14.0,
                    ),
                    child: Row(
                      children: <Widget>[
                        const Icon(
                          Icons.closed_caption_outlined,
                          size: 22.0,
                          color: BetamaxVideoTokens.textPrimary,
                        ),
                        const SizedBox(width: 14.0),
                        const Expanded(
                          child: Text(
                            'Subtitles & Captions',
                            style: BetamaxVideoTokens.bodyMediumBold,
                          ),
                        ),
                        Text(
                          _subtitleStatusLabel(),
                          style: BetamaxVideoTokens.captionSubdued.copyWith(
                            fontSize: 13.0,
                          ),
                        ),
                        const SizedBox(width: 6.0),
                        const Icon(
                          Icons.chevron_right_rounded,
                          size: 22.0,
                          color: BetamaxVideoTokens.textSubdued,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const Divider(
                height: 1.0,
                thickness: 1.0,
                color: BetamaxVideoTokens.tintedBase,
              ),
              ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: BetamaxVideoTokens.minTouchTargetSize,
                ),
                child: SwitchListTile(
                  key: const ValueKey<String>(
                    'video_settings_audio_only_podcasts_switch',
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 20.0,
                    vertical: 4.0,
                  ),
                  activeThumbColor: BetamaxVideoTokens.textPrimary,
                  activeTrackColor: BetamaxVideoTokens.spotifyGreen,
                  inactiveThumbColor: BetamaxVideoTokens.textSubdued,
                  inactiveTrackColor: BetamaxVideoTokens.surfaceElevated,
                  title: const Text(
                    'Stream audio only for video podcasts',
                    style: BetamaxVideoTokens.bodyMediumBold,
                  ),
                  subtitle: const Text(
                    'Save data by playing audio only when possible',
                    style: BetamaxVideoTokens.captionSubdued,
                  ),
                  value: streamAudioOnlyForPodcasts,
                  onChanged: onStreamAudioOnlyChanged,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SpeedChip extends StatelessWidget {
  const _SpeedChip({
    required this.label,
    required this.isSelected,
    required this.onTap,
    super.key,
  });

  final String label;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: isSelected
          ? BetamaxVideoTokens.spotifyGreen
          : BetamaxVideoTokens.surfaceElevated,
      borderRadius: BorderRadius.circular(24.0),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: 56.0,
            minHeight: BetamaxVideoTokens.minTouchTargetSize,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14.0),
            child: Center(
              widthFactor: 1.0,
              child: Text(
                label,
                style: BetamaxVideoTokens.bodySmallBold.copyWith(
                  color: isSelected
                      ? BetamaxVideoTokens.videoBackdrop
                      : BetamaxVideoTokens.textPrimary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
