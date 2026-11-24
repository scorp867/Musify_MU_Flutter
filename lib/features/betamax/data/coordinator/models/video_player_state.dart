import 'dart:collection';
import 'dart:convert';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../../manifest/json_parsing_utils.dart';

/// Marker sub-object mirroring `p199p.ops0` / `mps0`.
@immutable
final class VideoPlayerMarkerState extends Equatable {
  const VideoPlayerMarkerState({required this.name});

  factory VideoPlayerMarkerState.fromJson(Map<String, Object?> json) {
    return VideoPlayerMarkerState(
      name: JsonParsingUtils.requireString(json, 'name'),
    );
  }

  final String name;

  Map<String, Object?> toJson() => <String, Object?>{'name': name};

  @override
  List<Object?> get props => <Object?>[name];
}

/// Outgoing `sp://videoplayer/v1/state` payload mirroring `p199p.tps0` / `ips0` (all 17 exact wire keys).
@immutable
final class VideoPlayerState extends Equatable {
  VideoPlayerState({
    required this.timestamp,
    this.playbackId,
    this.positionAsOfTimestamp,
    this.duration,
    required this.isBuffering,
    required this.playbackSpeed,
    required this.isPaused,
    this.audioBitrate,
    List<int>? availableAudioBitrates,
    this.marker,
    this.videoSurface,
    this.streamingType,
    this.playbackStack,
    required this.sessionId,
    required this.isVideoOn,
    required this.isBackground,
    this.formerPosition,
  }) : availableAudioBitrates = availableAudioBitrates == null
           ? null
           : UnmodifiableListView<int>(List<int>.from(availableAudioBitrates));

  factory VideoPlayerState.fromJson(Map<String, Object?> json) {
    final markerMap = JsonParsingUtils.optionalMap(json, 'marker');
    return VideoPlayerState(
      timestamp: JsonParsingUtils.requireInt(json, 'timestamp'),
      playbackId: JsonParsingUtils.optionalString(json, 'playback_id'),
      positionAsOfTimestamp: JsonParsingUtils.optionalInt(
        json,
        'position_as_of_timestamp',
      ),
      duration: JsonParsingUtils.optionalInt(json, 'duration'),
      isBuffering: JsonParsingUtils.requireBool(json, 'is_buffering'),
      playbackSpeed: JsonParsingUtils.requireDouble(json, 'playback_speed'),
      isPaused: JsonParsingUtils.requireBool(json, 'is_paused'),
      audioBitrate: JsonParsingUtils.optionalInt(json, 'audio_bitrate'),
      availableAudioBitrates: JsonParsingUtils.optionalIntList(
        json,
        'available_audio_bitrates',
      ),
      marker: markerMap == null
          ? null
          : VideoPlayerMarkerState.fromJson(markerMap),
      videoSurface: JsonParsingUtils.optionalString(json, 'video_surface'),
      streamingType: JsonParsingUtils.optionalString(json, 'streaming_type'),
      playbackStack: JsonParsingUtils.optionalString(json, 'playback_stack'),
      sessionId: JsonParsingUtils.requireString(json, 'session_id'),
      isVideoOn: JsonParsingUtils.requireBool(json, 'is_video_on'),
      isBackground: JsonParsingUtils.requireBool(json, 'is_background'),
      formerPosition: JsonParsingUtils.optionalInt(json, 'former_position'),
    );
  }

  final int timestamp;
  final String? playbackId;
  final int? positionAsOfTimestamp;
  final int? duration;
  final bool isBuffering;
  final double playbackSpeed;
  final bool isPaused;
  final int? audioBitrate;
  final List<int>? availableAudioBitrates;
  final VideoPlayerMarkerState? marker;
  final String? videoSurface;
  final String? streamingType;
  final String? playbackStack;
  final String sessionId;
  final bool isVideoOn;
  final bool isBackground;
  final int? formerPosition;

  /// Serializes all 17 exact `ips0` wire fields.
  Map<String, Object?> toJson() => <String, Object?>{
    'timestamp': timestamp,
    'playback_id': playbackId,
    'position_as_of_timestamp': positionAsOfTimestamp,
    'duration': duration,
    'is_buffering': isBuffering,
    'playback_speed': playbackSpeed,
    'is_paused': isPaused,
    'audio_bitrate': audioBitrate,
    'available_audio_bitrates': availableAudioBitrates == null
        ? null
        : List<int>.from(availableAudioBitrates ?? const <int>[]),
    'marker': marker?.toJson(),
    'video_surface': videoSurface,
    'streaming_type': streamingType,
    'playback_stack': playbackStack,
    'session_id': sessionId,
    'is_video_on': isVideoOn,
    'is_background': isBackground,
    'former_position': formerPosition,
  };

  String toJsonString() => jsonEncode(toJson());

  VideoPlayerState copyWith({
    int? timestamp,
    String? playbackId,
    bool clearPlaybackId = false,
    int? positionAsOfTimestamp,
    bool clearPositionAsOfTimestamp = false,
    int? duration,
    bool clearDuration = false,
    bool? isBuffering,
    double? playbackSpeed,
    bool? isPaused,
    int? audioBitrate,
    bool clearAudioBitrate = false,
    List<int>? availableAudioBitrates,
    bool clearAvailableAudioBitrates = false,
    VideoPlayerMarkerState? marker,
    bool clearMarker = false,
    String? videoSurface,
    bool clearVideoSurface = false,
    String? streamingType,
    bool clearStreamingType = false,
    String? playbackStack,
    bool clearPlaybackStack = false,
    String? sessionId,
    bool? isVideoOn,
    bool? isBackground,
    int? formerPosition,
    bool clearFormerPosition = false,
  }) {
    return VideoPlayerState(
      timestamp: timestamp ?? this.timestamp,
      playbackId: clearPlaybackId ? null : (playbackId ?? this.playbackId),
      positionAsOfTimestamp: clearPositionAsOfTimestamp
          ? null
          : (positionAsOfTimestamp ?? this.positionAsOfTimestamp),
      duration: clearDuration ? null : (duration ?? this.duration),
      isBuffering: isBuffering ?? this.isBuffering,
      playbackSpeed: playbackSpeed ?? this.playbackSpeed,
      isPaused: isPaused ?? this.isPaused,
      audioBitrate: clearAudioBitrate
          ? null
          : (audioBitrate ?? this.audioBitrate),
      availableAudioBitrates: clearAvailableAudioBitrates
          ? null
          : (availableAudioBitrates ?? this.availableAudioBitrates),
      marker: clearMarker ? null : (marker ?? this.marker),
      videoSurface: clearVideoSurface
          ? null
          : (videoSurface ?? this.videoSurface),
      streamingType: clearStreamingType
          ? null
          : (streamingType ?? this.streamingType),
      playbackStack: clearPlaybackStack
          ? null
          : (playbackStack ?? this.playbackStack),
      sessionId: sessionId ?? this.sessionId,
      isVideoOn: isVideoOn ?? this.isVideoOn,
      isBackground: isBackground ?? this.isBackground,
      formerPosition: clearFormerPosition
          ? null
          : (formerPosition ?? this.formerPosition),
    );
  }

  @override
  List<Object?> get props => <Object?>[
    timestamp,
    playbackId,
    positionAsOfTimestamp,
    duration,
    isBuffering,
    playbackSpeed,
    isPaused,
    audioBitrate,
    availableAudioBitrates,
    marker,
    videoSurface,
    streamingType,
    playbackStack,
    sessionId,
    isVideoOn,
    isBackground,
    formerPosition,
  ];
}
