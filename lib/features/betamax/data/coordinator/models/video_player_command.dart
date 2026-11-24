import 'dart:collection';
import 'dart:convert';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../../../../player/domain/commands/options/logging_params.dart';
import '../../../../player/domain/models/context_track.dart';
import '../../../../player/domain/models/play_origin.dart';
import '../../manifest/json_parsing_utils.dart';

/// Exact 11 command types mirroring `p199p.qsg1`.
enum VideoPlayerCommandType {
  subscribed('SUBSCRIBED'),
  start('START'),
  stop('STOP'),
  pause('PAUSE'),
  resume('RESUME'),
  seekTo('SEEK_TO'),
  setStopPosition('SET_STOP_POSITION'),
  setMarkers('SET_MARKERS'),
  prefetchTracks('PREFETCH_TRACKS'),
  config('CONFIG'),
  unknown('UNKNOWN');

  const VideoPlayerCommandType(this.wireName);

  final String wireName;

  /// Parses wire command name case-insensitively matching `ssg1.java:151`.
  /// Unrecognized command strings map to [VideoPlayerCommandType.unknown].
  static VideoPlayerCommandType fromWireName(String raw) {
    final upper = raw.toUpperCase();
    for (final value in VideoPlayerCommandType.values) {
      if (value.wireName == upper) {
        return value;
      }
    }
    return VideoPlayerCommandType.unknown;
  }
}

/// Track with PlayOrigin wrapper mirroring `p199p.v9d1` / `w9d1` / `k9d1` case 2.
@immutable
final class TrackWithPlayOrigin extends Equatable {
  const TrackWithPlayOrigin({
    required this.track,
    this.playOrigin = const PlayOrigin(),
    this.playbackId,
    this.contextUri,
  });

  factory TrackWithPlayOrigin.fromJson(Map<String, Object?> json) {
    final trackMap = JsonParsingUtils.requireMap(json['track'], 'track.track');
    final originMap = JsonParsingUtils.optionalMap(json, 'play_origin');
    return TrackWithPlayOrigin(
      track: _parseContextTrack(trackMap),
      playOrigin: originMap == null
          ? const PlayOrigin()
          : _parsePlayOrigin(originMap),
      playbackId: JsonParsingUtils.optionalString(json, 'playback_id'),
      contextUri: JsonParsingUtils.optionalString(json, 'context_uri'),
    );
  }

  final ContextTrack track;
  final PlayOrigin playOrigin;
  final String? playbackId;
  final String? contextUri;

  @override
  List<Object?> get props => <Object?>[track, playOrigin, playbackId, contextUri];
}

/// Player options subset mirroring `p199p.fql` (`dql`).
@immutable
final class VideoPlayerOptions extends Equatable {
  const VideoPlayerOptions({
    this.shufflingContext = false,
    this.repeatingContext = false,
    this.repeatingTrack = false,
  });

  factory VideoPlayerOptions.fromJson(Map<String, Object?> json) {
    return VideoPlayerOptions(
      shufflingContext:
          JsonParsingUtils.optionalBool(json, 'shuffling_context') ?? false,
      repeatingContext:
          JsonParsingUtils.optionalBool(json, 'repeating_context') ?? false,
      repeatingTrack:
          JsonParsingUtils.optionalBool(json, 'repeating_track') ?? false,
    );
  }

  final bool shufflingContext;
  final bool repeatingContext;
  final bool repeatingTrack;

  @override
  List<Object?> get props => <Object?>[
    shufflingContext,
    repeatingContext,
    repeatingTrack,
  ];
}

/// Runtime video player configuration mirroring `p199p.hpl` / `ipl` / `tkl` case 14.
@immutable
final class VideoPlayerConfiguration extends Equatable {
  const VideoPlayerConfiguration({
    this.subtitleLanguage,
    this.subtitleClosedCaptions,
    this.playbackSpeed,
  });

  factory VideoPlayerConfiguration.fromJson(Map<String, Object?> json) {
    return VideoPlayerConfiguration(
      subtitleLanguage: JsonParsingUtils.optionalString(
        json,
        'video.subtitles',
      ),
      subtitleClosedCaptions: JsonParsingUtils.optionalBool(
        json,
        'video.subtitles_cc',
      ),
      playbackSpeed: JsonParsingUtils.optionalDouble(
        json,
        'audio.episode.speed',
      ),
    );
  }

  final String? subtitleLanguage;
  final bool? subtitleClosedCaptions;
  final double? playbackSpeed;

  @override
  List<Object?> get props => <Object?>[
    subtitleLanguage,
    subtitleClosedCaptions,
    playbackSpeed,
  ];
}

/// Ad/chapter marker definition mirroring `p199p.psg1` / `rsg1` / `mrg1` case 4.
@immutable
final class VideoMarker extends Equatable {
  const VideoMarker({
    required this.name,
    this.alignment,
    this.offset,
    this.period,
  });

  factory VideoMarker.fromJson(Map<String, Object?> json) {
    return VideoMarker(
      name: JsonParsingUtils.requireString(json, 'name'),
      alignment: JsonParsingUtils.optionalInt(json, 'alignment'),
      offset: JsonParsingUtils.optionalInt(json, 'offset'),
      period: JsonParsingUtils.optionalInt(json, 'period'),
    );
  }

  final String name;

  /// Percentage alignment `0..100` (`alignment`).
  final int? alignment;

  /// Start offset in ms (`offset`).
  final int? offset;

  /// Duration / period in ms (`period`; Spotify enforces `>= 1000` when specified).
  final int? period;

  @override
  List<Object?> get props => <Object?>[name, alignment, offset, period];
}

/// Complete 22-field command model mirroring `VideoPlayerCommand.java`, `ssg1.java`, and `mrg1.java` case 5.
@immutable
final class VideoPlayerCommand extends Equatable {
  VideoPlayerCommand({
    required this.type,
    this.seekToInMs = 0,
    this.endPositionInMs,
    this.stopPositionInMs,
    this.trackWithPlayOrigin,
    List<TrackWithPlayOrigin>? futureTrackWithPlayOrigins,
    this.playerOptions,
    this.initiallyPaused = false,
    this.systemInitiated = false,
    this.clientOffline = false,
    this.startReason = defaultStartReason,
    this.sessionId,
    this.loggingParams,
    this.systemInitiatedTimeMs,
    List<ContextTrack>? prefetchTracks,
    this.configuration,
    this.timeMeasurementBuilderSnapshot,
    this.markerBoundaryStartInMs,
    this.markerBoundaryEndInMs,
    List<VideoMarker>? markers,
    this.isListPlayer = false,
    this.automaticallySyncToLiveHead = true,
  }) : futureTrackWithPlayOrigins = futureTrackWithPlayOrigins == null
           ? null
           : UnmodifiableListView<TrackWithPlayOrigin>(
               List<TrackWithPlayOrigin>.from(futureTrackWithPlayOrigins),
             ),
       prefetchTracks = prefetchTracks == null
           ? null
           : UnmodifiableListView<ContextTrack>(
               List<ContextTrack>.from(prefetchTracks),
             ),
       markers = markers == null
           ? null
           : UnmodifiableListView<VideoMarker>(
               List<VideoMarker>.from(markers),
             );

  static const String defaultStartReason = 'unknown';

  factory VideoPlayerCommand.fromJsonString(String rawJson) {
    final decoded = jsonDecode(rawJson);
    final map = JsonParsingUtils.requireMap(decoded, 'VideoPlayerCommand');
    return VideoPlayerCommand.fromJson(map);
  }

  /// Exact `ssg1.java` / `mrg1.java` case 5 JSON deserializer.
  ///
  /// Prioritizes `"position"` over `"seek_to"` when non-null (`ssg1.java:86-96`).
  factory VideoPlayerCommand.fromJson(Map<String, Object?> json) {
    final rawType = JsonParsingUtils.requireString(json, 'type');
    final type = VideoPlayerCommandType.fromWireName(rawType);

    final position = JsonParsingUtils.optionalInt(json, 'position');
    final seekTo = JsonParsingUtils.optionalInt(json, 'seek_to');
    final int resolvedSeekToMs;
    if (position != null) {
      resolvedSeekToMs = position;
    } else if (seekTo != null) {
      resolvedSeekToMs = seekTo;
    } else {
      resolvedSeekToMs = 0;
    }

    final trackMap = JsonParsingUtils.optionalMap(json, 'track');
    final rawFuture = JsonParsingUtils.optionalList(json, 'future');
    List<TrackWithPlayOrigin>? futureTracks;
    if (rawFuture != null) {
      futureTracks = <TrackWithPlayOrigin>[];
      for (var i = 0; i < rawFuture.length; i++) {
        futureTracks.add(
          TrackWithPlayOrigin.fromJson(
            JsonParsingUtils.requireMap(rawFuture[i], 'future[$i]'),
          ),
        );
      }
    }

    final optionsMap = JsonParsingUtils.optionalMap(json, 'player_options');
    final loggingMap = JsonParsingUtils.optionalMap(json, 'logging_params');

    final rawPrefetch = JsonParsingUtils.optionalList(json, 'tracks');
    List<ContextTrack>? prefetchTracks;
    if (rawPrefetch != null) {
      prefetchTracks = <ContextTrack>[];
      for (var i = 0; i < rawPrefetch.length; i++) {
        prefetchTracks.add(
          _parseContextTrack(
            JsonParsingUtils.requireMap(rawPrefetch[i], 'tracks[$i]'),
          ),
        );
      }
    }

    final configMap = JsonParsingUtils.optionalMap(json, 'config');

    final rawMarkers = JsonParsingUtils.optionalList(json, 'markers');
    List<VideoMarker>? markers;
    if (rawMarkers != null) {
      markers = <VideoMarker>[];
      for (var i = 0; i < rawMarkers.length; i++) {
        markers.add(
          VideoMarker.fromJson(
            JsonParsingUtils.requireMap(rawMarkers[i], 'markers[$i]'),
          ),
        );
      }
    }

    final startReason = JsonParsingUtils.optionalString(json, 'start_reason');

    return VideoPlayerCommand(
      type: type,
      seekToInMs: resolvedSeekToMs,
      endPositionInMs: JsonParsingUtils.optionalInt(json, 'end_position'),
      stopPositionInMs: JsonParsingUtils.optionalInt(json, 'stop_position'),
      trackWithPlayOrigin: trackMap == null
          ? null
          : TrackWithPlayOrigin.fromJson(trackMap),
      futureTrackWithPlayOrigins: futureTracks,
      playerOptions: optionsMap == null
          ? null
          : VideoPlayerOptions.fromJson(optionsMap),
      initiallyPaused:
          JsonParsingUtils.optionalBool(json, 'initially_paused') ?? false,
      systemInitiated:
          JsonParsingUtils.optionalBool(json, 'system_initiated') ?? false,
      clientOffline:
          JsonParsingUtils.optionalBool(json, 'client_offline') ?? false,
      startReason: startReason ?? defaultStartReason,
      sessionId: JsonParsingUtils.optionalString(json, 'session_id'),
      loggingParams: loggingMap == null ? null : _parseLoggingParams(loggingMap),
      systemInitiatedTimeMs: JsonParsingUtils.optionalInt(
        json,
        'system_initiated_time',
      ),
      prefetchTracks: prefetchTracks,
      configuration: configMap == null
          ? null
          : VideoPlayerConfiguration.fromJson(configMap),
      timeMeasurementBuilderSnapshot: JsonParsingUtils.optionalString(
        json,
        'timekeeper_builder',
      ),
      markerBoundaryStartInMs: JsonParsingUtils.optionalInt(
        json,
        'marker_boundary_start',
      ),
      markerBoundaryEndInMs: JsonParsingUtils.optionalInt(
        json,
        'marker_boundary_end',
      ),
      markers: markers,
      isListPlayer:
          JsonParsingUtils.optionalBool(json, 'is_list_player') ?? false,
      automaticallySyncToLiveHead:
          JsonParsingUtils.optionalBool(
            json,
            'automatically_sync_to_live_head',
          ) ??
          true,
    );
  }

  final VideoPlayerCommandType type;
  final int seekToInMs;
  final int? endPositionInMs;
  final int? stopPositionInMs;
  final TrackWithPlayOrigin? trackWithPlayOrigin;
  final List<TrackWithPlayOrigin>? futureTrackWithPlayOrigins;
  final VideoPlayerOptions? playerOptions;
  final bool initiallyPaused;
  final bool systemInitiated;
  final bool clientOffline;
  final String startReason;
  final String? sessionId;
  final LoggingParams? loggingParams;
  final int? systemInitiatedTimeMs;
  final List<ContextTrack>? prefetchTracks;
  final VideoPlayerConfiguration? configuration;
  final String? timeMeasurementBuilderSnapshot;
  final int? markerBoundaryStartInMs;
  final int? markerBoundaryEndInMs;
  final List<VideoMarker>? markers;
  final bool isListPlayer;
  final bool automaticallySyncToLiveHead;

  /// Resolves `playback_id` matching `bik1.m30953w(cmd)`.
  String? get playbackId => trackWithPlayOrigin?.playbackId;

  /// Whether the command targets an advertisement track (`ContextTrackMetadata.keyIsAdvertisement`).
  bool get isAdvertisement {
    final track = trackWithPlayOrigin?.track;
    if (track == null) {
      return false;
    }
    return track.metadata[ContextTrackMetadata.keyIsAdvertisement] == 'true';
  }

  @override
  List<Object?> get props => <Object?>[
    type,
    seekToInMs,
    endPositionInMs,
    stopPositionInMs,
    trackWithPlayOrigin,
    futureTrackWithPlayOrigins,
    playerOptions,
    initiallyPaused,
    systemInitiated,
    clientOffline,
    startReason,
    sessionId,
    loggingParams,
    systemInitiatedTimeMs,
    prefetchTracks,
    configuration,
    timeMeasurementBuilderSnapshot,
    markerBoundaryStartInMs,
    markerBoundaryEndInMs,
    markers,
    isListPlayer,
    automaticallySyncToLiveHead,
  ];
}

ContextTrack _parseContextTrack(Map<String, Object?> json) {
  final uri = JsonParsingUtils.requireString(json, 'uri');
  final uid = JsonParsingUtils.optionalString(json, 'uid') ?? '';
  final provider = JsonParsingUtils.optionalString(json, 'provider') ?? '';
  final metadata =
      JsonParsingUtils.optionalStringMap(json, 'metadata') ??
      const <String, String>{};
  return ContextTrack(
    uri: uri,
    uid: uid,
    metadata: Map<String, String>.unmodifiable(metadata),
    provider: provider,
  );
}

PlayOrigin _parsePlayOrigin(Map<String, Object?> json) {
  final featureClasses = JsonParsingUtils.optionalStringList(
    json,
    'feature_classes',
  );
  return PlayOrigin(
    featureIdentifier:
        JsonParsingUtils.optionalString(json, 'feature_identifier') ?? '',
    featureVersion:
        JsonParsingUtils.optionalString(json, 'feature_version') ?? '',
    viewUri: JsonParsingUtils.optionalString(json, 'view_uri') ?? '',
    externalReferrer:
        JsonParsingUtils.optionalString(json, 'external_referrer') ?? '',
    referrerIdentifier:
        JsonParsingUtils.optionalString(json, 'referrer_identifier') ?? '',
    deviceIdentifier:
        JsonParsingUtils.optionalString(json, 'device_identifier') ?? '',
    featureClasses: featureClasses == null
        ? const <String>{}
        : UnmodifiableSetView<String>(featureClasses.toSet()),
    restrictionIdentifier:
        JsonParsingUtils.optionalString(json, 'restriction_identifier') ?? '',
  );
}

LoggingParams _parseLoggingParams(Map<String, Object?> json) {
  final pageInstanceIds = JsonParsingUtils.optionalStringList(
    json,
    'page_instance_ids',
  );
  final interactionIds = JsonParsingUtils.optionalStringList(
    json,
    'interaction_ids',
  );
  return LoggingParams(
    commandInitiatedTime: JsonParsingUtils.optionalInt(
      json,
      'command_initiated_time',
    ),
    commandReceivedTime: JsonParsingUtils.optionalInt(
      json,
      'command_received_time',
    ),
    pageInstanceIds: pageInstanceIds == null
        ? const <String>{}
        : UnmodifiableSetView<String>(pageInstanceIds.toSet()),
    interactionIds: interactionIds == null
        ? const <String>{}
        : UnmodifiableSetView<String>(interactionIds.toSet()),
    commandId: JsonParsingUtils.optionalString(json, 'command_id'),
  );
}
