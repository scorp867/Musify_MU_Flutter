import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Repeat mode wire codes matching Android Media3 `Player.RepeatMode` and Betamax bridge contract.
enum BetamaxRepeatMode {
  off(0),
  one(1),
  all(2);

  const BetamaxRepeatMode(this.wireValue);

  final int wireValue;

  static BetamaxRepeatMode fromWireValue(int value) {
    for (final mode in BetamaxRepeatMode.values) {
      if (mode.wireValue == value) {
        return mode;
      }
    }
    throw FormatException('Unknown BetamaxRepeatMode wireValue: $value');
  }
}

/// Audio fade configuration mirroring `p199p.re7` (validated `[0, 6000]` ms).
@immutable
final class AudioFadeConfig extends Equatable {
  static const int minFadeDurationMs = 0;
  static const int maxFadeDurationMs = 6000;

  AudioFadeConfig({
    this.fadeInDurationMs = 0,
    this.fadeOutDurationMs = 0,
  }) {
    if (fadeInDurationMs < minFadeDurationMs ||
        fadeInDurationMs > maxFadeDurationMs) {
      throw ArgumentError.value(
        fadeInDurationMs,
        'fadeInDurationMs',
        'Audio fade-in duration must be in [$minFadeDurationMs, $maxFadeDurationMs] ms',
      );
    }
    if (fadeOutDurationMs < minFadeDurationMs ||
        fadeOutDurationMs > maxFadeDurationMs) {
      throw ArgumentError.value(
        fadeOutDurationMs,
        'fadeOutDurationMs',
        'Audio fade-out duration must be in [$minFadeDurationMs, $maxFadeDurationMs] ms',
      );
    }
  }

  final int fadeInDurationMs;
  final int fadeOutDurationMs;

  @override
  List<Object?> get props => <Object?>[fadeInDurationMs, fadeOutDurationMs];
}

/// Play options mirroring `p199p.a2s0`.
@immutable
final class PlayOptions extends Equatable {
  PlayOptions({
    this.startPositionMs = 0,
    this.endPositionMs,
    this.autoPlay = true,
    this.keepScreenOn = true,
    this.muted = false,
    this.repeatMode = BetamaxRepeatMode.off,
    this.audioFadeConfig,
    this.timeMeasurementBuilderSnapshot,
    this.enableLiveResume = true,
  }) {
    if (startPositionMs < 0) {
      throw ArgumentError.value(
        startPositionMs,
        'startPositionMs',
        'startPositionMs must be non-negative',
      );
    }
    final endPos = endPositionMs;
    if (endPos != null && endPos < 0) {
      throw ArgumentError.value(
        endPos,
        'endPositionMs',
        'endPositionMs must be non-negative when specified',
      );
    }
  }

  final int startPositionMs;
  final int? endPositionMs;
  final bool autoPlay;
  final bool keepScreenOn;
  final bool muted;
  final BetamaxRepeatMode repeatMode;
  final AudioFadeConfig? audioFadeConfig;

  /// Raw Base64 `TimeMeasurementBuilderSnapshot` protobuf payload when provided.
  final String? timeMeasurementBuilderSnapshot;
  final bool enableLiveResume;

  /// Mirrors `a2s0.m25450a`: returns options forced into `autoPlay = true`
  /// when resuming a deferred appload command.
  PlayOptions unpaused() => copyWith(autoPlay: true);

  PlayOptions copyWith({
    int? startPositionMs,
    int? endPositionMs,
    bool clearEndPositionMs = false,
    bool? autoPlay,
    bool? keepScreenOn,
    bool? muted,
    BetamaxRepeatMode? repeatMode,
    AudioFadeConfig? audioFadeConfig,
    bool clearAudioFadeConfig = false,
    String? timeMeasurementBuilderSnapshot,
    bool clearTimeMeasurementBuilderSnapshot = false,
    bool? enableLiveResume,
  }) {
    return PlayOptions(
      startPositionMs: startPositionMs ?? this.startPositionMs,
      endPositionMs:
          clearEndPositionMs ? null : (endPositionMs ?? this.endPositionMs),
      autoPlay: autoPlay ?? this.autoPlay,
      keepScreenOn: keepScreenOn ?? this.keepScreenOn,
      muted: muted ?? this.muted,
      repeatMode: repeatMode ?? this.repeatMode,
      audioFadeConfig: clearAudioFadeConfig
          ? null
          : (audioFadeConfig ?? this.audioFadeConfig),
      timeMeasurementBuilderSnapshot: clearTimeMeasurementBuilderSnapshot
          ? null
          : (timeMeasurementBuilderSnapshot ??
                this.timeMeasurementBuilderSnapshot),
      enableLiveResume: enableLiveResume ?? this.enableLiveResume,
    );
  }

  @override
  List<Object?> get props => <Object?>[
    startPositionMs,
    endPositionMs,
    autoPlay,
    keepScreenOn,
    muted,
    repeatMode,
    audioFadeConfig,
    timeMeasurementBuilderSnapshot,
    enableLiveResume,
  ];
}
