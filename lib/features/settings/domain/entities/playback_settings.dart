import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Loudness target applied when volume normalization is active.
enum VolumeNormalizationLevel {
  quiet(
    wireValue: 'quiet',
    label: 'Quiet',
    description: 'Lower overall loudness with wide dynamic range',
  ),
  normal(
    wireValue: 'normal',
    label: 'Normal',
    description: 'Balanced loudness across tracks',
  ),
  loud(
    wireValue: 'loud',
    label: 'Loud',
    description: 'Higher perceived volume for noisy environments',
  );

  final String wireValue;
  final String label;
  final String description;

  const VolumeNormalizationLevel({
    required this.wireValue,
    required this.label,
    required this.description,
  });

  static VolumeNormalizationLevel fromWireValue(String value) {
    return switch (value) {
      'quiet' => VolumeNormalizationLevel.quiet,
      'normal' => VolumeNormalizationLevel.normal,
      'loud' => VolumeNormalizationLevel.loud,
      _ => throw FormatException(
          'Unknown VolumeNormalizationLevel wire value: "$value"',
        ),
    };
  }
}

/// 5-band graphic equalizer presets (`60 Hz`, `230 Hz`, `910 Hz`, `3.6 kHz`, `14 kHz`).
enum EqualizerPreset {
  flat(
    wireValue: 'flat',
    label: 'Flat',
    bandsDb: <double>[0.0, 0.0, 0.0, 0.0, 0.0],
  ),
  bassBoost(
    wireValue: 'bass_boost',
    label: 'Bass Boost',
    bandsDb: <double>[5.5, 3.5, 0.0, 0.0, 1.0],
  ),
  vocal(
    wireValue: 'vocal',
    label: 'Vocal',
    bandsDb: <double>[-2.0, 0.5, 4.0, 3.0, 0.5],
  ),
  rock(
    wireValue: 'rock',
    label: 'Rock',
    bandsDb: <double>[4.5, 2.0, -1.0, 2.5, 4.5],
  ),
  electronic(
    wireValue: 'electronic',
    label: 'Electronic',
    bandsDb: <double>[5.0, 3.0, -1.5, 2.0, 4.0],
  ),
  acoustic(
    wireValue: 'acoustic',
    label: 'Acoustic',
    bandsDb: <double>[2.5, 1.5, 1.0, 2.5, 3.0],
  ),
  custom(
    wireValue: 'custom',
    label: 'Custom',
    bandsDb: <double>[0.0, 0.0, 0.0, 0.0, 0.0],
  );

  final String wireValue;
  final String label;
  final List<double> bandsDb;

  const EqualizerPreset({
    required this.wireValue,
    required this.label,
    required this.bandsDb,
  });

  static EqualizerPreset fromWireValue(String value) {
    return switch (value) {
      'flat' => EqualizerPreset.flat,
      'bass_boost' => EqualizerPreset.bassBoost,
      'vocal' => EqualizerPreset.vocal,
      'rock' => EqualizerPreset.rock,
      'electronic' => EqualizerPreset.electronic,
      'acoustic' => EqualizerPreset.acoustic,
      'custom' => EqualizerPreset.custom,
      _ => throw FormatException(
          'Unknown EqualizerPreset wire value: "$value"',
        ),
    };
  }
}

/// Immutable user preferences for general playback, equalizer, and data saver.
@immutable
final class PlaybackSettings extends Equatable {
  static const int minCrossfadeSeconds = 0;
  static const int maxCrossfadeSeconds = 12;
  static const int equalizerBandCount = 5;
  static const double minEqualizerDb = -12.0;
  static const double maxEqualizerDb = 12.0;
  static const List<String> equalizerBandLabels = <String>[
    '60 Hz',
    '230 Hz',
    '910 Hz',
    '3.6 kHz',
    '14 kHz',
  ];
  static const List<double> defaultEqualizerBandsDb = <double>[
    0.0,
    0.0,
    0.0,
    0.0,
    0.0,
  ];

  final bool gaplessPlayback;
  final int crossfadeSeconds;
  final bool automix;
  final bool monoAudio;
  final bool volumeNormalization;
  final VolumeNormalizationLevel normalizationLevel;
  final bool autoplay;
  final bool dataSaver;
  final bool equalizerEnabled;
  final EqualizerPreset equalizerPreset;
  final List<double> equalizerBandsDb;

  const PlaybackSettings._internal({
    required this.gaplessPlayback,
    required this.crossfadeSeconds,
    required this.automix,
    required this.monoAudio,
    required this.volumeNormalization,
    required this.normalizationLevel,
    required this.autoplay,
    required this.dataSaver,
    required this.equalizerEnabled,
    required this.equalizerPreset,
    required this.equalizerBandsDb,
  });

  const PlaybackSettings.defaults()
      : gaplessPlayback = true,
        crossfadeSeconds = 0,
        automix = true,
        monoAudio = false,
        volumeNormalization = true,
        normalizationLevel = VolumeNormalizationLevel.normal,
        autoplay = true,
        dataSaver = false,
        equalizerEnabled = false,
        equalizerPreset = EqualizerPreset.flat,
        equalizerBandsDb = defaultEqualizerBandsDb;

  factory PlaybackSettings({
    bool gaplessPlayback = true,
    int crossfadeSeconds = 0,
    bool automix = true,
    bool monoAudio = false,
    bool volumeNormalization = true,
    VolumeNormalizationLevel normalizationLevel = VolumeNormalizationLevel.normal,
    bool autoplay = true,
    bool dataSaver = false,
    bool equalizerEnabled = false,
    EqualizerPreset equalizerPreset = EqualizerPreset.flat,
    List<double> equalizerBandsDb = defaultEqualizerBandsDb,
  }) {
    if (crossfadeSeconds < minCrossfadeSeconds ||
        crossfadeSeconds > maxCrossfadeSeconds) {
      throw RangeError.range(
        crossfadeSeconds,
        minCrossfadeSeconds,
        maxCrossfadeSeconds,
        'crossfadeSeconds',
      );
    }
    return PlaybackSettings._internal(
      gaplessPlayback: gaplessPlayback,
      crossfadeSeconds: crossfadeSeconds,
      automix: automix,
      monoAudio: monoAudio,
      volumeNormalization: volumeNormalization,
      normalizationLevel: normalizationLevel,
      autoplay: autoplay,
      dataSaver: dataSaver,
      equalizerEnabled: equalizerEnabled,
      equalizerPreset: equalizerPreset,
      equalizerBandsDb: List<double>.unmodifiable(
        _validatedBands(equalizerBandsDb),
      ),
    );
  }

  static List<double> _validatedBands(List<double> bands) {
    if (bands.length != equalizerBandCount) {
      throw ArgumentError.value(
        bands.length,
        'equalizerBandsDb',
        'Expected exactly $equalizerBandCount equalizer bands',
      );
    }
    final copy = List<double>.filled(equalizerBandCount, 0.0, growable: false);
    for (int i = 0; i < equalizerBandCount; i++) {
      final value = bands[i];
      if (!value.isFinite ||
          value < minEqualizerDb ||
          value > maxEqualizerDb) {
        throw RangeError(
          'Equalizer band $i ($value dB) must be within '
          '[$minEqualizerDb, $maxEqualizerDb]',
        );
      }
      copy[i] = value;
    }
    return copy;
  }

  PlaybackSettings copyWith({
    bool? gaplessPlayback,
    int? crossfadeSeconds,
    bool? automix,
    bool? monoAudio,
    bool? volumeNormalization,
    VolumeNormalizationLevel? normalizationLevel,
    bool? autoplay,
    bool? dataSaver,
    bool? equalizerEnabled,
    EqualizerPreset? equalizerPreset,
    List<double>? equalizerBandsDb,
  }) {
    return PlaybackSettings(
      gaplessPlayback: switch (gaplessPlayback) {
        final value? => value,
        null => this.gaplessPlayback,
      },
      crossfadeSeconds: switch (crossfadeSeconds) {
        final value? => value,
        null => this.crossfadeSeconds,
      },
      automix: switch (automix) {
        final value? => value,
        null => this.automix,
      },
      monoAudio: switch (monoAudio) {
        final value? => value,
        null => this.monoAudio,
      },
      volumeNormalization: switch (volumeNormalization) {
        final value? => value,
        null => this.volumeNormalization,
      },
      normalizationLevel: switch (normalizationLevel) {
        final value? => value,
        null => this.normalizationLevel,
      },
      autoplay: switch (autoplay) {
        final value? => value,
        null => this.autoplay,
      },
      dataSaver: switch (dataSaver) {
        final value? => value,
        null => this.dataSaver,
      },
      equalizerEnabled: switch (equalizerEnabled) {
        final value? => value,
        null => this.equalizerEnabled,
      },
      equalizerPreset: switch (equalizerPreset) {
        final value? => value,
        null => this.equalizerPreset,
      },
      equalizerBandsDb: switch (equalizerBandsDb) {
        final value? => value,
        null => this.equalizerBandsDb,
      },
    );
  }

  @override
  List<Object?> get props => [
        gaplessPlayback,
        crossfadeSeconds,
        automix,
        monoAudio,
        volumeNormalization,
        normalizationLevel,
        autoplay,
        dataSaver,
        equalizerEnabled,
        equalizerPreset,
        equalizerBandsDb,
      ];
}
