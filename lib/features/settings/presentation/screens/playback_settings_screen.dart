import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:musify_mu/features/settings/application/settings_cubit.dart';
import 'package:musify_mu/features/settings/domain/entities/playback_settings.dart';
import 'package:musify_mu/features/settings/presentation/screens/equalizer_settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/theme/settings_theme.dart';
import 'package:musify_mu/features/settings/presentation/widgets/settings_components.dart';

class PlaybackSettingsScreen extends StatelessWidget {
  const PlaybackSettingsScreen({super.key});

  void _openEqualizer(BuildContext context, SettingsCubit cubit) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => BlocProvider<SettingsCubit>.value(
          value: cubit,
          child: const EqualizerSettingsScreen(),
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
        title: 'Playback',
        backButtonKey: const ValueKey<String>('playback_settings_back_button'),
      ),
      body: BlocSelector<SettingsCubit, SettingsState, PlaybackSettings?>(
        selector: (state) => switch (state) {
          SettingsLoading() => null,
          SettingsLoaded(:final playbackSettings) => playbackSettings,
        },
        builder: (context, playback) {
          if (playback == null) {
            return const Center(
              child: CircularProgressIndicator(
                color: SettingsColors.onlineAccent,
              ),
            );
          }

          final cubit = context.read<SettingsCubit>();
          final eqSummary = playback.equalizerEnabled
              ? playback.equalizerPreset.label
              : 'Off';

          return ListView(
            padding: const EdgeInsets.fromLTRB(
              SettingsMetrics.screenHorizontalPadding,
              12.0,
              SettingsMetrics.screenHorizontalPadding,
              32.0,
            ),
            children: [
              const SettingsSectionHeader(title: 'Track transitions'),
              SettingsGroup(
                children: [
                  SettingsToggleRow(
                    switchKey: const ValueKey<String>('playback_gapless_switch'),
                    title: 'Gapless playback',
                    subtitle: 'Remove silence between consecutive tracks',
                    value: playback.gaplessPlayback,
                    onChanged: cubit.setGaplessPlayback,
                  ),
                  _CrossfadeRow(
                    seconds: playback.crossfadeSeconds,
                    onChanged: cubit.setCrossfadeSeconds,
                  ),
                  SettingsToggleRow(
                    switchKey: const ValueKey<String>('playback_automix_switch'),
                    title: 'Automix',
                    subtitle: 'Smooth transitions on supported playlists',
                    value: playback.automix,
                    onChanged: cubit.setAutomix,
                  ),
                ],
              ),
              const SizedBox(height: SettingsMetrics.sectionGap),
              const SettingsSectionHeader(title: 'Audio processing'),
              SettingsGroup(
                children: [
                  SettingsNavRow(
                    key: const ValueKey<String>('playback_equalizer_row'),
                    title: 'Equalizer',
                    subtitle: '5-band frequency tuning',
                    trailingValue: eqSummary,
                    onTap: () => _openEqualizer(context, cubit),
                  ),
                  SettingsToggleRow(
                    switchKey: const ValueKey<String>('playback_mono_switch'),
                    title: 'Mono audio',
                    subtitle: 'Combine left and right audio channels',
                    value: playback.monoAudio,
                    onChanged: cubit.setMonoAudio,
                  ),
                  SettingsToggleRow(
                    switchKey: const ValueKey<String>(
                      'playback_normalization_switch',
                    ),
                    title: 'Volume normalization',
                    subtitle: 'Maintain consistent loudness across tracks',
                    value: playback.volumeNormalization,
                    onChanged: cubit.setVolumeNormalization,
                  ),
                  if (playback.volumeNormalization)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16.0, 10.0, 16.0, 14.0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Volume level',
                            style: TextStyle(
                              color: SettingsColors.textSecondary,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          const SizedBox(height: 8.0),
                          SettingsSegmentedControl<VolumeNormalizationLevel>(
                            options: [
                              for (final level
                                  in VolumeNormalizationLevel.values)
                                (
                                  value: level,
                                  label: level.label,
                                  key: ValueKey<String>(
                                    'norm_level_${level.wireValue}',
                                  ),
                                ),
                            ],
                            selectedValue: playback.normalizationLevel,
                            onChanged: cubit.setNormalizationLevel,
                          ),
                        ],
                      ),
                    ),
                ],
              ),
              const SizedBox(height: SettingsMetrics.sectionGap),
              const SettingsSectionHeader(title: 'Queue'),
              SettingsGroup(
                children: [
                  SettingsToggleRow(
                    switchKey:
                        const ValueKey<String>('playback_autoplay_switch'),
                    title: 'Autoplay',
                    subtitle: 'Continue with similar tracks when queue ends',
                    value: playback.autoplay,
                    onChanged: cubit.setAutoplay,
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

class _CrossfadeRow extends StatelessWidget {
  final int seconds;
  final ValueChanged<int> onChanged;

  const _CrossfadeRow({
    required this.seconds,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final label = seconds == 0 ? 'Off' : '$seconds s';

    return Padding(
      padding: const EdgeInsets.fromLTRB(16.0, 12.0, 16.0, 8.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'Crossfade',
                style: TextStyle(
                  color: SettingsColors.textPrimary,
                  fontSize: 14.5,
                  fontWeight: FontWeight.w500,
                  letterSpacing: -0.1,
                ),
              ),
              Text(
                label,
                key: const ValueKey<String>('playback_crossfade_value_label'),
                style: TextStyle(
                  color: seconds > 0
                      ? SettingsColors.onlineAccent
                      : SettingsColors.textSecondary,
                  fontSize: 13.0,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 2.0),
          const Text(
            'Blend tracks smoothly into one another',
            style: TextStyle(
              color: SettingsColors.textSecondary,
              fontSize: 12.0,
            ),
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 4.0,
              activeTrackColor: SettingsColors.onlineAccent,
              inactiveTrackColor: SettingsColors.surfaceElevated,
              thumbColor: SettingsColors.textPrimary,
              overlayColor:
                  SettingsColors.onlineAccent.withValues(alpha: 0.14),
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7.0),
            ),
            child: Slider(
              key: const ValueKey<String>('playback_crossfade_slider'),
              value: seconds.toDouble(),
              min: PlaybackSettings.minCrossfadeSeconds.toDouble(),
              max: PlaybackSettings.maxCrossfadeSeconds.toDouble(),
              divisions: PlaybackSettings.maxCrossfadeSeconds,
              onChanged: (raw) {
                final rounded = raw.round();
                if (rounded != seconds) {
                  onChanged(rounded);
                }
              },
            ),
          ),
          const Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Off',
                style: TextStyle(
                  color: SettingsColors.textMuted,
                  fontSize: 11.0,
                ),
              ),
              Text(
                '12 s',
                style: TextStyle(
                  color: SettingsColors.textMuted,
                  fontSize: 11.0,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
