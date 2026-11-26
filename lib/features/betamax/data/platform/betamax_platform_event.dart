import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../../domain/exceptions/betamax_error_code.dart';
import '../../domain/models/exo_playback_state.dart';
import '../../domain/models/subtitle_cue.dart';
import '../manifest/json_parsing_utils.dart';

/// Sealed platform event hierarchy mirroring `master_video_contract.md` §2.1 (`um.musify.mu/betamax_events`).
@immutable
sealed class BetamaxPlatformEvent extends Equatable {
  const BetamaxPlatformEvent({required this.slotId});

  final String slotId;

  /// Parses an incoming EventChannel map fail-fast into a [BetamaxPlatformEvent].
  static BetamaxPlatformEvent fromMap(Object? raw) {
    final map = JsonParsingUtils.requireMap(raw, 'BetamaxPlatformEvent');
    final slotId = JsonParsingUtils.requireString(map, 'slotId');
    final eventName = JsonParsingUtils.requireString(map, 'event');

    switch (eventName) {
      case 'playbackState':
        return PlaybackStatePlatformEvent(
          slotId: slotId,
          state: ExoPlaybackState.fromCode(
            JsonParsingUtils.requireInt(map, 'state'),
          ),
          playWhenReady: JsonParsingUtils.requireBool(map, 'playWhenReady'),
          isPlaying: JsonParsingUtils.requireBool(map, 'isPlaying'),
          positionMs: JsonParsingUtils.requireInt(map, 'positionMs'),
          bufferedPositionMs: JsonParsingUtils.requireInt(
            map,
            'bufferedPositionMs',
          ),
          durationMs: JsonParsingUtils.requireInt(map, 'durationMs'),
          playbackSpeed: JsonParsingUtils.requireDouble(map, 'playbackSpeed'),
          timestampMs: JsonParsingUtils.requireInt(map, 'timestampMs'),
        );
      case 'videoSize':
        return VideoSizePlatformEvent(
          slotId: slotId,
          width: JsonParsingUtils.requireInt(map, 'width'),
          height: JsonParsingUtils.requireInt(map, 'height'),
          pixelWidthHeightRatio: JsonParsingUtils.requireDouble(
            map,
            'pixelWidthHeightRatio',
          ),
        );
      case 'renderedFirstFrame':
        return RenderedFirstFramePlatformEvent(
          slotId: slotId,
          timestampMs: JsonParsingUtils.requireInt(map, 'timestampMs'),
        );
      case 'videoFormat':
        return VideoFormatPlatformEvent(
          slotId: slotId,
          bitrate: JsonParsingUtils.requireInt(map, 'bitrate'),
          width: JsonParsingUtils.requireInt(map, 'width'),
          height: JsonParsingUtils.requireInt(map, 'height'),
          frameRate: JsonParsingUtils.requireDouble(map, 'frameRate'),
          codec: JsonParsingUtils.optionalString(map, 'codec'),
          positionMs: JsonParsingUtils.optionalInt(map, 'positionMs'),
          timestampMs: JsonParsingUtils.optionalInt(map, 'timestampMs'),
        );
      case 'audioFormat':
        return AudioFormatPlatformEvent(
          slotId: slotId,
          bitrate: JsonParsingUtils.requireInt(map, 'bitrate'),
          mimeType: JsonParsingUtils.optionalString(map, 'mimeType'),
          codec: JsonParsingUtils.optionalString(map, 'codec'),
          availableBitrates: JsonParsingUtils.requireIntList(
            map,
            'availableBitrates',
          ),
          positionMs: JsonParsingUtils.optionalInt(map, 'positionMs'),
          timestampMs: JsonParsingUtils.optionalInt(map, 'timestampMs'),
        );
      case 'subtitleCues':
        final rawCues = JsonParsingUtils.requireList(map, 'cues');
        final cues = <SubtitleCue>[];
        for (var i = 0; i < rawCues.length; i++) {
          final cueMap = JsonParsingUtils.requireMap(
            rawCues[i],
            'subtitleCues.cues[$i]',
          );
          cues.add(
            SubtitleCue(
              text: JsonParsingUtils.requireString(cueMap, 'text'),
              line: JsonParsingUtils.optionalDouble(cueMap, 'line'),
              position: JsonParsingUtils.optionalDouble(cueMap, 'position'),
              size: JsonParsingUtils.optionalDouble(cueMap, 'size'),
              alignment: JsonParsingUtils.optionalString(cueMap, 'alignment'),
            ),
          );
        }
        return SubtitleCuesPlatformEvent(slotId: slotId, cues: cues);
      case 'positionDiscontinuity':
        return PositionDiscontinuityPlatformEvent(
          slotId: slotId,
          formerPositionMs: JsonParsingUtils.requireInt(map, 'formerPositionMs'),
          newPositionMs: JsonParsingUtils.requireInt(map, 'newPositionMs'),
          reason: JsonParsingUtils.requireInt(map, 'reason'),
          timestampMs: JsonParsingUtils.requireInt(map, 'timestampMs'),
        );
      case 'droppedFrames':
        return DroppedFramesPlatformEvent(
          slotId: slotId,
          count: JsonParsingUtils.requireInt(map, 'count'),
          elapsedMs: JsonParsingUtils.requireInt(map, 'elapsedMs'),
        );
      case 'error':
        return ErrorPlatformEvent(
          slotId: slotId,
          errorCode: BetamaxErrorCode.fromCode(
            JsonParsingUtils.requireInt(map, 'okyCode'),
          ),
          diagnosticCode: JsonParsingUtils.requireInt(map, 'diagnosticCode'),
          message: JsonParsingUtils.requireString(map, 'message'),
          isNetworkError: JsonParsingUtils.requireBool(map, 'isNetworkError'),
          isDrmError: JsonParsingUtils.requireBool(map, 'isDrmError'),
          isAudioOnlyNotAllowed: JsonParsingUtils.requireBool(
            map,
            'isAudioOnlyNotAllowed',
          ),
        );
      default:
        throw FormatException('Unknown BetamaxPlatformEvent type: "$eventName"');
    }
  }
}

@immutable
final class PlaybackStatePlatformEvent extends BetamaxPlatformEvent {
  const PlaybackStatePlatformEvent({
    required super.slotId,
    required this.state,
    required this.playWhenReady,
    required this.isPlaying,
    required this.positionMs,
    required this.bufferedPositionMs,
    required this.durationMs,
    required this.playbackSpeed,
    required this.timestampMs,
  });

  final ExoPlaybackState state;
  final bool playWhenReady;
  final bool isPlaying;
  final int positionMs;
  final int bufferedPositionMs;
  final int durationMs;
  final double playbackSpeed;
  final int timestampMs;

  @override
  List<Object?> get props => <Object?>[
    slotId,
    state,
    playWhenReady,
    isPlaying,
    positionMs,
    bufferedPositionMs,
    durationMs,
    playbackSpeed,
    timestampMs,
  ];
}

@immutable
final class VideoSizePlatformEvent extends BetamaxPlatformEvent {
  const VideoSizePlatformEvent({
    required super.slotId,
    required this.width,
    required this.height,
    required this.pixelWidthHeightRatio,
  });

  final int width;
  final int height;
  final double pixelWidthHeightRatio;

  @override
  List<Object?> get props => <Object?>[
    slotId,
    width,
    height,
    pixelWidthHeightRatio,
  ];
}

@immutable
final class RenderedFirstFramePlatformEvent extends BetamaxPlatformEvent {
  const RenderedFirstFramePlatformEvent({
    required super.slotId,
    required this.timestampMs,
  });

  final int timestampMs;

  @override
  List<Object?> get props => <Object?>[slotId, timestampMs];
}

@immutable
final class VideoFormatPlatformEvent extends BetamaxPlatformEvent {
  const VideoFormatPlatformEvent({
    required super.slotId,
    required this.bitrate,
    required this.width,
    required this.height,
    required this.frameRate,
    this.codec,
    this.positionMs,
    this.timestampMs,
  });

  final int bitrate;
  final int width;
  final int height;
  final double frameRate;
  final String? codec;
  final int? positionMs;
  final int? timestampMs;

  @override
  List<Object?> get props => <Object?>[
    slotId,
    bitrate,
    width,
    height,
    frameRate,
    codec,
    positionMs,
    timestampMs,
  ];
}

@immutable
final class AudioFormatPlatformEvent extends BetamaxPlatformEvent {
  AudioFormatPlatformEvent({
    required super.slotId,
    required this.bitrate,
    this.mimeType,
    this.codec,
    List<int> availableBitrates = const <int>[],
    this.positionMs,
    this.timestampMs,
  }) : availableBitrates = UnmodifiableListView<int>(
         List<int>.from(availableBitrates),
       );

  final int bitrate;
  final String? mimeType;
  final String? codec;
  final List<int> availableBitrates;
  final int? positionMs;
  final int? timestampMs;

  @override
  List<Object?> get props => <Object?>[
    slotId,
    bitrate,
    mimeType,
    codec,
    availableBitrates,
    positionMs,
    timestampMs,
  ];
}

@immutable
final class SubtitleCuesPlatformEvent extends BetamaxPlatformEvent {
  SubtitleCuesPlatformEvent({
    required super.slotId,
    required List<SubtitleCue> cues,
  }) : cues = UnmodifiableListView<SubtitleCue>(List<SubtitleCue>.from(cues));

  final List<SubtitleCue> cues;

  @override
  List<Object?> get props => <Object?>[slotId, cues];
}

@immutable
final class PositionDiscontinuityPlatformEvent extends BetamaxPlatformEvent {
  const PositionDiscontinuityPlatformEvent({
    required super.slotId,
    required this.formerPositionMs,
    required this.newPositionMs,
    required this.reason,
    required this.timestampMs,
  });

  final int formerPositionMs;
  final int newPositionMs;
  final int reason;
  final int timestampMs;

  @override
  List<Object?> get props => <Object?>[
    slotId,
    formerPositionMs,
    newPositionMs,
    reason,
    timestampMs,
  ];
}

@immutable
final class DroppedFramesPlatformEvent extends BetamaxPlatformEvent {
  const DroppedFramesPlatformEvent({
    required super.slotId,
    required this.count,
    required this.elapsedMs,
  });

  final int count;
  final int elapsedMs;

  @override
  List<Object?> get props => <Object?>[slotId, count, elapsedMs];
}

@immutable
final class ErrorPlatformEvent extends BetamaxPlatformEvent {
  const ErrorPlatformEvent({
    required super.slotId,
    required this.errorCode,
    required this.diagnosticCode,
    required this.message,
    required this.isNetworkError,
    required this.isDrmError,
    required this.isAudioOnlyNotAllowed,
  });

  final BetamaxErrorCode errorCode;
  final int diagnosticCode;
  final String message;
  final bool isNetworkError;
  final bool isDrmError;
  final bool isAudioOnlyNotAllowed;

  @override
  List<Object?> get props => <Object?>[
    slotId,
    errorCode,
    diagnosticCode,
    message,
    isNetworkError,
    isDrmError,
    isAudioOnlyNotAllowed,
  ];
}
