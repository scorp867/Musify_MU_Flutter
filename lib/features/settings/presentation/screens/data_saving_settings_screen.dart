import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:musify_mu/features/settings/application/settings_cubit.dart';
import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';
import 'package:musify_mu/features/settings/domain/entities/playback_settings.dart';
import 'package:musify_mu/features/settings/presentation/theme/settings_theme.dart';
import 'package:musify_mu/features/settings/presentation/widgets/settings_components.dart';

class DataSavingSettingsScreen extends StatelessWidget {
  const DataSavingSettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: SettingsColors.scaffold,
      appBar: buildSettingsAppBar(
        context,
        title: 'Data-saving and offline',
        backButtonKey:
            const ValueKey<String>('data_saving_settings_back_button'),
      ),
      body: BlocSelector<
          SettingsCubit,
          SettingsState,
          ({
            AudioQualitySettings quality,
            PlaybackSettings playback,
          })?>(
        selector: (state) => switch (state) {
          SettingsLoading() => null,
          SettingsLoaded(:final qualitySettings, :final playbackSettings) => (
              quality: qualitySettings,
              playback: playbackSettings,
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
              const SettingsSectionHeader(title: 'Data saver'),
              SettingsGroup(
                children: [
                  SettingsToggleRow(
                    switchKey: const ValueKey<String>('data_saver_switch'),
                    title: 'Data Saver',
                    subtitle: 'Limit streaming bitrate to conserve mobile data',
                    value: data.playback.dataSaver,
                    onChanged: cubit.setDataSaver,
                  ),
                  SettingsToggleRow(
                    switchKey: const ValueKey<String>(
                      'download_over_cellular_switch',
                    ),
                    title: 'Download over cellular',
                    subtitle: 'Allow playlist downloads outside Wi-Fi',
                    value: data.quality.downloadOverCellular,
                    onChanged: cubit.setDownloadOverCellular,
                  ),
                ],
              ),
              const SizedBox(height: SettingsMetrics.sectionGap),
              const SettingsSectionHeader(title: 'Offline caching'),
              SettingsGroup(
                children: [
                  SettingsToggleRow(
                    switchKey: const ValueKey<String>(
                      'bg_complete_cache_switch',
                    ),
                    title: 'Cache played songs',
                    subtitle: 'Save played tracks for offline replay',
                    value: data.quality.backgroundCompleteActiveTrack,
                    onChanged: cubit.setBackgroundCompleteActiveTrack,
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
