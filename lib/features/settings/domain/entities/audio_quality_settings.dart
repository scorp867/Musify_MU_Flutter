import 'package:equatable/equatable.dart';

/// User-facing streaming bitrate preference matching native `IAudioQualityPolicy`
/// (`StreamQualityTier` wire values `0..4`).
enum StreamQualityTier {
  auto(
    nativeCode: 0,
    label: 'Auto',
    subtitle: 'Adjusts to your network connection',
  ),
  low(
    nativeCode: 1,
    label: 'Low',
    subtitle: 'Uses the lowest available Ogg Vorbis stream (96 kbit/s)',
  ),
  normal(
    nativeCode: 2,
    label: 'Normal',
    subtitle: 'Equivalent to approximately 96 kbit/s',
  ),
  high(
    nativeCode: 3,
    label: 'High',
    subtitle: 'Equivalent to approximately 160 kbit/s',
  ),
  veryHigh(
    nativeCode: 4,
    label: 'Very high',
    subtitle: 'Equivalent to approximately 320 kbit/s',
  );

  final int nativeCode;
  final String label;
  final String subtitle;

  const StreamQualityTier({
    required this.nativeCode,
    required this.label,
    required this.subtitle,
  });

  static StreamQualityTier fromNativeCode(int? code) {
    return switch (code) {
      0 => StreamQualityTier.auto,
      1 => StreamQualityTier.low,
      2 => StreamQualityTier.normal,
      3 => StreamQualityTier.high,
      4 => StreamQualityTier.veryHigh,
      _ => StreamQualityTier.auto,
    };
  }
}

/// Active OS network transport category mirrored to native `NetworkTransportKind`.
enum NativeNetworkTransportKind {
  unknown(0),
  wifi(1),
  cellular(2),
  ethernet(3),
  offline(4);

  final int nativeCode;

  const NativeNetworkTransportKind(this.nativeCode);
}

/// Immutable user preferences governing audio bitrate selection and active caching.
class AudioQualitySettings extends Equatable {
  final StreamQualityTier wifiQuality;
  final StreamQualityTier cellularQuality;
  final bool allowAutoAdjust;
  final bool backgroundCompleteActiveTrack;

  const AudioQualitySettings({
    this.wifiQuality = StreamQualityTier.auto,
    this.cellularQuality = StreamQualityTier.auto,
    this.allowAutoAdjust = true,
    this.backgroundCompleteActiveTrack = true,
  });

  AudioQualitySettings copyWith({
    StreamQualityTier? wifiQuality,
    StreamQualityTier? cellularQuality,
    bool? allowAutoAdjust,
    bool? backgroundCompleteActiveTrack,
  }) {
    return AudioQualitySettings(
      wifiQuality: wifiQuality ?? this.wifiQuality,
      cellularQuality: cellularQuality ?? this.cellularQuality,
      allowAutoAdjust: allowAutoAdjust ?? this.allowAutoAdjust,
      backgroundCompleteActiveTrack:
          backgroundCompleteActiveTrack ?? this.backgroundCompleteActiveTrack,
    );
  }

  /// Returns whether a Spotify account catalogue permits Premium tiers (Very high 320 kbps).
  static bool isPremiumCatalogue(String? catalogue) {
    if (catalogue == null || catalogue.isEmpty) {
      return false;
    }
    final normalized = catalogue.trim().toLowerCase();
    return normalized.startsWith('premium') ||
        normalized == 'duo' ||
        normalized == 'family' ||
        normalized == 'student';
  }

  @override
  List<Object?> get props => [
        wifiQuality,
        cellularQuality,
        allowAutoAdjust,
        backgroundCompleteActiveTrack,
      ];
}
