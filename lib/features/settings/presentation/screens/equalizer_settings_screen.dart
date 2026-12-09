import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:musify_mu/features/settings/application/settings_cubit.dart';
import 'package:musify_mu/features/settings/domain/entities/playback_settings.dart';
import 'package:musify_mu/features/settings/presentation/theme/settings_theme.dart';
import 'package:musify_mu/features/settings/presentation/widgets/settings_components.dart';

class EqualizerSettingsScreen extends StatelessWidget {
  const EqualizerSettingsScreen({super.key});

  static String _formatDb(double value) {
    final prefix = value > 0.0 ? '+' : '';
    return '$prefix${value.toStringAsFixed(1)} dB';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: SettingsColors.scaffold,
      appBar: buildSettingsAppBar(
        context,
        title: 'Equalizer',
        backButtonKey: const ValueKey<String>('equalizer_back_button'),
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
          final isEnabled = playback.equalizerEnabled;

          return ListView(
            padding: const EdgeInsets.fromLTRB(
              SettingsMetrics.screenHorizontalPadding,
              12.0,
              SettingsMetrics.screenHorizontalPadding,
              32.0,
            ),
            children: [
              const SettingsSectionHeader(title: 'Equalizer'),
              SettingsGroup(
                children: [
                  SettingsToggleRow(
                    switchKey: const ValueKey<String>('equalizer_enabled_switch'),
                    title: 'Enable equalizer',
                    subtitle: 'Shape frequency response for your output device',
                    value: isEnabled,
                    onChanged: cubit.setEqualizerEnabled,
                  ),
                ],
              ),
              const SizedBox(height: SettingsMetrics.sectionGap),
              const SettingsSectionHeader(title: 'Presets'),
              _PresetSelectorGrid(
                selectedPreset: playback.equalizerPreset,
                isEnabled: isEnabled,
                onSelect: cubit.selectEqualizerPreset,
              ),
              const SizedBox(height: SettingsMetrics.sectionGap),
              const SettingsSectionHeader(title: 'Frequency bands'),
              Opacity(
                opacity: isEnabled ? 1.0 : 0.45,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(12.0, 18.0, 12.0, 14.0),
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
                      for (int i = 0;
                          i < PlaybackSettings.equalizerBandCount;
                          i++)
                        Expanded(
                          child: _EqualizerBandSlider(
                            key: ValueKey<String>('equalizer_band_$i'),
                            bandIndex: i,
                            frequencyLabel:
                                PlaybackSettings.equalizerBandLabels[i],
                            valueDb: playback.equalizerBandsDb[i],
                            formattedDb: _formatDb(playback.equalizerBandsDb[i]),
                            isEnabled: isEnabled,
                            onChanged: (nextDb) =>
                                cubit.setEqualizerBand(i, nextDb),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: SettingsMetrics.sectionGap),
              const SettingsSectionHeader(title: 'Reset'),
              SettingsGroup(
                children: [
                  SettingsActionRow(
                    key: const ValueKey<String>('equalizer_reset_button'),
                    title: 'Reset bands to flat',
                    subtitle: 'Set all frequency bands back to 0.0 dB',
                    onTap: isEnabled ? cubit.resetEqualizer : null,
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

class _PresetSelectorGrid extends StatelessWidget {
  final EqualizerPreset selectedPreset;
  final bool isEnabled;
  final ValueChanged<EqualizerPreset> onSelect;

  const _PresetSelectorGrid({
    required this.selectedPreset,
    required this.isEnabled,
    required this.onSelect,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12.0),
      decoration: BoxDecoration(
        color: SettingsColors.groupSurface,
        borderRadius: SettingsMetrics.cardBorderRadius,
        border: Border.all(
          color: SettingsColors.border,
          width: SettingsMetrics.borderWidth,
        ),
      ),
      child: Wrap(
        spacing: 8.0,
        runSpacing: 8.0,
        children: [
          for (final preset in EqualizerPreset.values)
            _PresetChip(
              key: ValueKey<String>('eq_preset_${preset.wireValue}'),
              label: preset.label,
              isSelected: selectedPreset == preset,
              isEnabled: isEnabled && preset != EqualizerPreset.custom,
              onTap: () => onSelect(preset),
            ),
        ],
      ),
    );
  }
}

class _PresetChip extends StatelessWidget {
  final String label;
  final bool isSelected;
  final bool isEnabled;
  final VoidCallback onTap;

  const _PresetChip({
    super.key,
    required this.label,
    required this.isSelected,
    required this.isEnabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final bgColor = isSelected
        ? SettingsColors.onlineAccent.withValues(alpha: 0.16)
        : SettingsColors.surfaceElevated;
    final borderColor =
        isSelected ? SettingsColors.onlineAccent : SettingsColors.border;
    final textColor = !isEnabled && !isSelected
        ? SettingsColors.textMuted
        : isSelected
            ? SettingsColors.onlineAccent
            : SettingsColors.textPrimary;

    return Material(
      color: bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: SettingsMetrics.cardBorderRadius,
        side: BorderSide(
          color: borderColor,
          width: SettingsMetrics.borderWidth,
        ),
      ),
      child: InkWell(
        onTap: isEnabled ? onTap : null,
        borderRadius: SettingsMetrics.cardBorderRadius,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 9.0),
          child: Text(
            label,
            style: TextStyle(
              color: textColor,
              fontSize: 12.5,
              fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}

class _EqualizerBandSlider extends StatelessWidget {
  final int bandIndex;
  final String frequencyLabel;
  final double valueDb;
  final String formattedDb;
  final bool isEnabled;
  final ValueChanged<double> onChanged;

  const _EqualizerBandSlider({
    super.key,
    required this.bandIndex,
    required this.frequencyLabel,
    required this.valueDb,
    required this.formattedDb,
    required this.isEnabled,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          formattedDb,
          style: const TextStyle(
            color: SettingsColors.textSecondary,
            fontSize: 11.0,
            fontWeight: FontWeight.w600,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(height: 6.0),
        SizedBox(
          height: 180.0,
          child: RotatedBox(
            quarterTurns: 3,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 4.0,
                activeTrackColor: isEnabled
                    ? SettingsColors.onlineAccent
                    : SettingsColors.textMuted,
                inactiveTrackColor: SettingsColors.surfaceElevated,
                thumbColor: isEnabled
                    ? SettingsColors.textPrimary
                    : SettingsColors.textMuted,
                overlayColor: SettingsColors.onlineAccent.withValues(alpha: 0.14),
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7.0),
              ),
              child: Slider(
                key: ValueKey<String>('equalizer_band_slider_$bandIndex'),
                value: valueDb,
                min: PlaybackSettings.minEqualizerDb,
                max: PlaybackSettings.maxEqualizerDb,
                divisions: 48,
                onChanged: isEnabled
                    ? (raw) {
                        final snapped = (raw * 2.0).round() / 2.0;
                        if (snapped != valueDb) {
                          onChanged(snapped);
                        }
                      }
                    : null,
              ),
            ),
          ),
        ),
        const SizedBox(height: 6.0),
        Text(
          frequencyLabel,
          style: const TextStyle(
            color: SettingsColors.textPrimary,
            fontSize: 11.5,
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }
}
