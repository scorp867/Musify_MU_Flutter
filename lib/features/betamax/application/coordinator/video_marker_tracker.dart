import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../../data/coordinator/models/video_player_command.dart';

/// Validated marker configuration mirroring `p199p.wgf0`.
@immutable
final class ValidatedVideoMarker extends Equatable {
  const ValidatedVideoMarker({
    required this.name,
    required this.alignmentPercent,
    required this.offsetMs,
    this.periodMs,
  });

  final String name;
  final int alignmentPercent;
  final int offsetMs;
  final int? periodMs;

  /// Resolves the absolute trigger timestamp (ms) for a media track of [durationMs].
  int? resolveTriggerTimestampMs(int? durationMs) {
    if (alignmentPercent == 0) {
      return offsetMs;
    }
    if (durationMs == null || durationMs <= 0) {
      return null;
    }
    return ((durationMs * alignmentPercent) / 100.0).round() + offsetMs;
  }

  @override
  List<Object?> get props => <Object?>[name, alignmentPercent, offsetMs, periodMs];
}

/// Marker boundary configuration stored per `playback_id` (`p199p.chf0`).
@immutable
final class PlaybackMarkerConfig extends Equatable {
  PlaybackMarkerConfig({
    required List<ValidatedVideoMarker> markers,
    required this.boundaryStartMs,
    this.boundaryEndMs,
  }) : markers = UnmodifiableListView<ValidatedVideoMarker>(
         List<ValidatedVideoMarker>.from(markers),
       );

  final List<ValidatedVideoMarker> markers;
  final int boundaryStartMs;
  final int? boundaryEndMs;

  @override
  List<Object?> get props => <Object?>[markers, boundaryStartMs, boundaryEndMs];
}

/// Emitted when playback crosses a configured marker boundary (`p199p.ygf0`).
@immutable
final class VideoMarkerCrossing extends Equatable {
  const VideoMarkerCrossing({
    required this.playbackId,
    required this.markerName,
    required this.positionMs,
  });

  final String playbackId;
  final String markerName;
  final int positionMs;

  @override
  List<Object?> get props => <Object?>[playbackId, markerName, positionMs];
}

/// Tracks ad/chapter markers per `playback_id` mirroring `p199p.ehf0` + `lpl.m60956d`.
final class VideoMarkerTracker {
  static const int minPeriodMs = 1000;

  final Map<String, PlaybackMarkerConfig> _configByPlaybackId =
      <String, PlaybackMarkerConfig>{};
  final Map<String, Set<String>> _firedMarkersByPlaybackId =
      <String, Set<String>>{};

  /// Parses & validates markers from a [VideoPlayerCommand] (`lpl.java:189-270`).
  PlaybackMarkerConfig setMarkersFromCommand(VideoPlayerCommand command) {
    final playbackId = command.playbackId ?? '';
    return setMarkers(
      playbackId: playbackId,
      rawMarkers: command.markers ?? const <VideoMarker>[],
      boundaryStartMs: command.markerBoundaryStartInMs ?? 0,
      boundaryEndMs: command.markerBoundaryEndInMs,
    );
  }

  /// Stores validated markers for [playbackId] applying Spotify's `alignment in 0..100`
  /// and `period == null || period >= 1000` rules (`lpl.java:214-221`).
  PlaybackMarkerConfig setMarkers({
    required String playbackId,
    required List<VideoMarker> rawMarkers,
    int boundaryStartMs = 0,
    int? boundaryEndMs,
  }) {
    final validated = <ValidatedVideoMarker>[];
    for (final marker in rawMarkers) {
      final alignment = marker.alignment ?? 0;
      if (alignment < 0 || alignment > 100) {
        continue;
      }
      final period = marker.period;
      if (period != null && period < minPeriodMs) {
        continue;
      }
      validated.add(
        ValidatedVideoMarker(
          name: marker.name,
          alignmentPercent: alignment,
          offsetMs: marker.offset ?? 0,
          periodMs: period,
        ),
      );
    }

    final config = PlaybackMarkerConfig(
      markers: validated,
      boundaryStartMs: boundaryStartMs,
      boundaryEndMs: boundaryEndMs,
    );
    _configByPlaybackId[playbackId] = config;
    _firedMarkersByPlaybackId[playbackId] = <String>{};
    return config;
  }

  PlaybackMarkerConfig? configFor(String playbackId) =>
      _configByPlaybackId[playbackId];

  /// Evaluates [positionMs] for [playbackId] and returns any newly crossed markers.
  List<VideoMarkerCrossing> evaluatePosition({
    required String playbackId,
    required int positionMs,
    required int? durationMs,
  }) {
    final config = _configByPlaybackId[playbackId];
    if (config == null || config.markers.isEmpty) {
      return const <VideoMarkerCrossing>[];
    }
    if (positionMs < config.boundaryStartMs) {
      return const <VideoMarkerCrossing>[];
    }
    final boundaryEnd = config.boundaryEndMs;
    if (boundaryEnd != null && positionMs > boundaryEnd) {
      return const <VideoMarkerCrossing>[];
    }

    final fired = _firedMarkersByPlaybackId.putIfAbsent(
      playbackId,
      () => <String>{},
    );
    final crossings = <VideoMarkerCrossing>[];

    for (final marker in config.markers) {
      final triggerMs = marker.resolveTriggerTimestampMs(durationMs);
      if (triggerMs == null) {
        continue;
      }
      final effectiveTriggerMs = triggerMs < config.boundaryStartMs
          ? config.boundaryStartMs
          : triggerMs;
      if (boundaryEnd != null && effectiveTriggerMs > boundaryEnd) {
        continue;
      }

      final period = marker.periodMs;
      if (period != null && period >= minPeriodMs) {
        if (positionMs >= effectiveTriggerMs) {
          final step = (positionMs - effectiveTriggerMs) ~/ period;
          final key = '${marker.name}#$step';
          if (fired.add(key)) {
            crossings.add(
              VideoMarkerCrossing(
                playbackId: playbackId,
                markerName: marker.name,
                positionMs: positionMs,
              ),
            );
          }
        }
      } else {
        if (positionMs >= effectiveTriggerMs && fired.add(marker.name)) {
          crossings.add(
            VideoMarkerCrossing(
              playbackId: playbackId,
              markerName: marker.name,
              positionMs: positionMs,
            ),
          );
        }
      }
    }

    return crossings;
  }

  /// Resets fired markers for [playbackId] whose trigger timestamp is strictly after [newPositionMs].
  void onSeek({
    required String playbackId,
    required int newPositionMs,
    required int? durationMs,
  }) {
    final config = _configByPlaybackId[playbackId];
    final fired = _firedMarkersByPlaybackId[playbackId];
    if (config == null || fired == null) {
      return;
    }
    for (final marker in config.markers) {
      final triggerMs = marker.resolveTriggerTimestampMs(durationMs);
      if (triggerMs != null && newPositionMs < triggerMs) {
        fired.remove(marker.name);
        fired.removeWhere((key) => key.startsWith('${marker.name}#'));
      }
    }
  }

  void clearPlayback(String playbackId) {
    _configByPlaybackId.remove(playbackId);
    _firedMarkersByPlaybackId.remove(playbackId);
  }

  void clearAll() {
    _configByPlaybackId.clear();
    _firedMarkersByPlaybackId.clear();
  }
}
