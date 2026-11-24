import 'dart:async';
import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../../domain/models/audio_format.dart';
import '../../domain/models/betamax_config.dart';
import '../../domain/models/playable.dart';
import '../../domain/models/video_format.dart';
import '../surface/video_surface_entry.dart';
import 'playback_listener.dart';

/// Periodic QoS heartbeat payload mirroring `p199p.h4a`.
@immutable
final class QosHeartbeatEvent extends Equatable {
  const QosHeartbeatEvent({
    required this.playbackId,
    required this.positionMs,
    required this.timestampMs,
    required this.playbackSpeed,
    required this.volume,
    required this.surfaceState,
    required this.isBuffering,
    this.videoBitrate,
    this.audioBitrate,
  });

  final String playbackId;
  final int positionMs;
  final int timestampMs;
  final double playbackSpeed;
  final double volume;
  final String surfaceState;
  final bool isBuffering;
  final int? videoBitrate;
  final int? audioBitrate;

  @override
  List<Object?> get props => <Object?>[
    playbackId,
    positionMs,
    timestampMs,
    playbackSpeed,
    volume,
    surfaceState,
    isBuffering,
    videoBitrate,
    audioBitrate,
  ];
}

/// End-of-session QoS stats summary mirroring `p199p.n5a` (`BetamaxPlaybackSession`).
@immutable
final class QosSessionReport extends Equatable {
  QosSessionReport({
    required this.playbackId,
    required this.endReason,
    required Map<String, int> perSurfaceWatchDurationMs,
    required this.bufferingCount,
    required this.totalBufferingDurationMs,
    required this.videoBitrateSwitchCount,
    required this.audioBitrateSwitchCount,
    required this.droppedFramesCount,
    this.pttffMs,
    this.invalidPttffReason,
    required this.drmType,
    required this.playbackOrchestration,
  }) : perSurfaceWatchDurationMs = UnmodifiableMapView<String, int>(
         Map<String, int>.from(perSurfaceWatchDurationMs),
       );

  final String playbackId;
  final PlaybackEndReason endReason;
  final Map<String, int> perSurfaceWatchDurationMs;
  final int bufferingCount;
  final int totalBufferingDurationMs;
  final int videoBitrateSwitchCount;
  final int audioBitrateSwitchCount;
  final int droppedFramesCount;
  final int? pttffMs;
  final String? invalidPttffReason;
  final String drmType;
  final String playbackOrchestration;

  @override
  List<Object?> get props => <Object?>[
    playbackId,
    endReason,
    perSurfaceWatchDurationMs,
    bufferingCount,
    totalBufferingDurationMs,
    videoBitrateSwitchCount,
    audioBitrateSwitchCount,
    droppedFramesCount,
    pttffMs,
    invalidPttffReason,
    drmType,
    playbackOrchestration,
  ];
}

/// Real-time 5,000ms QoS heartbeat scheduler (`h4a`) and session stats accumulator (`n5a`).
///
/// Uses single-shot chained [Timer] scheduling so timers
/// are deterministically cancelled on pause, buffering, stop, and dispose.
final class QosHeartbeatReporter extends PlaybackListener {
  QosHeartbeatReporter({
    int heartbeatIntervalMs = BetamaxConfig.defaultQosHeartbeatIntervalMs,
    int Function()? clockMs,
    int Function()? positionProviderMs,
    this.onHeartbeat,
    this.onSessionReport,
    this.drmType = 'unknown',
    this.playbackOrchestration = 'standalone',
  }) : _heartbeatInterval = Duration(milliseconds: heartbeatIntervalMs),
       _clockMs = clockMs ?? _defaultClockMs,
       _positionProviderMs = positionProviderMs {
    if (heartbeatIntervalMs <= 0) {
      throw ArgumentError.value(
        heartbeatIntervalMs,
        'heartbeatIntervalMs',
        'heartbeatIntervalMs must be positive',
      );
    }
  }

  static int _defaultClockMs() => DateTime.now().millisecondsSinceEpoch;

  final Duration _heartbeatInterval;
  final int Function() _clockMs;
  final int Function()? _positionProviderMs;
  final void Function(QosHeartbeatEvent event)? onHeartbeat;
  final void Function(QosSessionReport report)? onSessionReport;

  String drmType;
  String playbackOrchestration;

  final Map<String, int> _perSurfaceWatchDurationMs = <String, int>{};

  Timer? _nextHeartbeatTimer;
  bool _isDisposed = false;

  String _playbackId = '';
  int? _sessionCreatedTimestampMs;
  int? _pttffMs;
  String? _invalidPttffReason;
  bool _hasRenderedFirstFrame = false;

  bool _isPlaying = false;
  bool _isBuffering = false;
  bool _isBackgrounded = false;
  int? _playingSegmentStartMs;
  int? _bufferingStartMs;

  int _lastKnownPositionMs = 0;
  double _playbackSpeed = 1.0;
  double _volume = 1.0;
  VideoSurfaceEntry? _activeSurface;
  int? _lastVideoBitrate;
  int? _lastAudioBitrate;

  int _bufferingCount = 0;
  int _totalBufferingDurationMs = 0;
  int _videoBitrateSwitchCount = 0;
  int _audioBitrateSwitchCount = 0;
  int _droppedFramesCount = 0;

  bool get isHeartbeatScheduled => _nextHeartbeatTimer != null;

  @override
  void onSessionCreated({
    required Playable playable,
    required bool autoPlay,
    required bool isBackgrounded,
    required double playbackSpeed,
    VideoSurfaceEntry? surface,
    required int timestampMs,
  }) {
    _cancelHeartbeat();
    _playbackId = playable.playbackId;
    _sessionCreatedTimestampMs = timestampMs;
    _pttffMs = null;
    _invalidPttffReason = null;
    _hasRenderedFirstFrame = false;
    _isPlaying = false;
    _isBuffering = false;
    _isBackgrounded = isBackgrounded;
    _playingSegmentStartMs = null;
    _bufferingStartMs = null;
    _playbackSpeed = playbackSpeed;
    _activeSurface = surface;
    _lastVideoBitrate = null;
    _lastAudioBitrate = null;
    _bufferingCount = 0;
    _totalBufferingDurationMs = 0;
    _videoBitrateSwitchCount = 0;
    _audioBitrateSwitchCount = 0;
    _droppedFramesCount = 0;
    _perSurfaceWatchDurationMs.clear();

    final orchestration = playable.media.metadata['orchestration_stack'];
    if (orchestration != null && orchestration.isNotEmpty) {
      playbackOrchestration = orchestration;
    }
  }

  @override
  void onPlaybackStarted({
    required int positionMs,
    required int timestampMs,
  }) {
    _lastKnownPositionMs = positionMs;
    _endBufferingWindow(timestampMs);
    _startPlayingWindow(timestampMs);
    _scheduleNextHeartbeat();
  }

  @override
  void onPlaying({
    required int positionMs,
    required int timestampMs,
  }) {
    _lastKnownPositionMs = positionMs;
    _endBufferingWindow(timestampMs);
    _startPlayingWindow(timestampMs);
    _scheduleNextHeartbeat();
  }

  @override
  void onPaused({
    required int positionMs,
    required int timestampMs,
  }) {
    _lastKnownPositionMs = positionMs;
    if (!_hasRenderedFirstFrame && _invalidPttffReason == null) {
      _invalidPttffReason = 'has paused during loading';
    }
    _endPlayingWindow(timestampMs);
    _cancelHeartbeat();
  }

  @override
  void onBuffering({
    required int positionMs,
    required int timestampMs,
  }) {
    _lastKnownPositionMs = positionMs;
    _endPlayingWindow(timestampMs);
    _cancelHeartbeat();
    if (!_isBuffering) {
      _isBuffering = true;
      _bufferingCount += 1;
      _bufferingStartMs = timestampMs;
    }
  }

  @override
  void onSeekStarted({
    required int fromPositionMs,
    required int toPositionMs,
    required int timestampMs,
  }) {
    _lastKnownPositionMs = fromPositionMs;
  }

  @override
  void onSeekCompleted({
    required int fromPositionMs,
    required int toPositionMs,
    required int timestampMs,
  }) {
    _lastKnownPositionMs = toPositionMs;
    if (_isPlaying && !_isBuffering) {
      _scheduleNextHeartbeat();
    }
  }

  @override
  void onPlaybackSpeedChanged({
    required double speed,
    required int positionMs,
    required int timestampMs,
  }) {
    _playbackSpeed = speed;
    _lastKnownPositionMs = positionMs;
    if (_isPlaying && !_isBuffering) {
      _emitHeartbeat(timestampMs);
    }
  }

  @override
  void onVolumeChanged({
    required double volume,
    required int positionMs,
  }) {
    _volume = volume;
    _lastKnownPositionMs = positionMs;
  }

  @override
  void onVideoFormatChanged({
    required VideoFormat format,
    required int positionMs,
    required int timestampMs,
  }) {
    _lastKnownPositionMs = positionMs;
    final previous = _lastVideoBitrate;
    if (previous != null && previous != format.bitrate) {
      _videoBitrateSwitchCount += 1;
    }
    _lastVideoBitrate = format.bitrate;
  }

  @override
  void onAudioFormatChanged({
    required AudioFormat format,
    required int positionMs,
    required int timestampMs,
  }) {
    _lastKnownPositionMs = positionMs;
    final previous = _lastAudioBitrate;
    if (previous != null && previous != format.bitrate) {
      _audioBitrateSwitchCount += 1;
    }
    _lastAudioBitrate = format.bitrate;
  }

  @override
  void onSurfaceChanged({
    required VideoSurfaceEntry? surface,
    required int positionMs,
    required int timestampMs,
  }) {
    _lastKnownPositionMs = positionMs;
    final wasPlaying = _isPlaying;
    if (wasPlaying) {
      _endPlayingWindow(timestampMs);
    }
    _activeSurface = surface;
    if (wasPlaying) {
      _startPlayingWindow(timestampMs);
    }
  }

  @override
  void onBackgroundStateChanged({
    required bool isBackgrounded,
    required int timestampMs,
  }) {
    final wasPlaying = _isPlaying;
    if (wasPlaying) {
      _endPlayingWindow(timestampMs);
    }
    _isBackgrounded = isBackgrounded;
    if (wasPlaying) {
      _startPlayingWindow(timestampMs);
    }
  }

  @override
  void onRenderedFirstFrame({required int timestampMs}) {
    if (_hasRenderedFirstFrame) {
      return;
    }
    _hasRenderedFirstFrame = true;
    final startedAt = _sessionCreatedTimestampMs;
    if (startedAt != null && _invalidPttffReason == null) {
      final delta = timestampMs - startedAt;
      _pttffMs = delta >= 0 ? delta : 0;
    }
  }

  @override
  void onDroppedFrames({
    required int count,
    required int elapsedMs,
  }) {
    if (count > 0) {
      _droppedFramesCount += count;
    }
  }

  @override
  void onSessionFinished({
    required PlaybackEndReason reason,
    required int positionMs,
    required int timestampMs,
  }) {
    _lastKnownPositionMs = positionMs;
    _endPlayingWindow(timestampMs);
    _endBufferingWindow(timestampMs);
    _cancelHeartbeat();

    final report = buildCurrentReport(reason);
    onSessionReport?.call(report);
  }

  /// Builds a snapshot [QosSessionReport] of accumulated session stats.
  QosSessionReport buildCurrentReport(PlaybackEndReason endReason) {
    return QosSessionReport(
      playbackId: _playbackId,
      endReason: endReason,
      perSurfaceWatchDurationMs: _perSurfaceWatchDurationMs,
      bufferingCount: _bufferingCount,
      totalBufferingDurationMs: _totalBufferingDurationMs,
      videoBitrateSwitchCount: _videoBitrateSwitchCount,
      audioBitrateSwitchCount: _audioBitrateSwitchCount,
      droppedFramesCount: _droppedFramesCount,
      pttffMs: _pttffMs,
      invalidPttffReason: _invalidPttffReason,
      drmType: drmType,
      playbackOrchestration: playbackOrchestration,
    );
  }

  void dispose() {
    _isDisposed = true;
    _cancelHeartbeat();
  }

  String _currentSurfaceKey() {
    if (_isBackgrounded) {
      return 'backgrounded';
    }
    final surface = _activeSurface;
    if (surface == null) {
      return 'none';
    }
    return surface.configuration.identifier;
  }

  void _startPlayingWindow(int timestampMs) {
    if (_isPlaying) {
      return;
    }
    _isPlaying = true;
    _playingSegmentStartMs = timestampMs;
  }

  void _endPlayingWindow(int timestampMs) {
    if (!_isPlaying) {
      return;
    }
    _isPlaying = false;
    final startMs = _playingSegmentStartMs;
    _playingSegmentStartMs = null;
    if (startMs != null && timestampMs > startMs) {
      final key = _currentSurfaceKey();
      final existing = _perSurfaceWatchDurationMs[key] ?? 0;
      _perSurfaceWatchDurationMs[key] = existing + (timestampMs - startMs);
    }
  }

  void _endBufferingWindow(int timestampMs) {
    if (!_isBuffering) {
      return;
    }
    _isBuffering = false;
    final startMs = _bufferingStartMs;
    _bufferingStartMs = null;
    if (startMs != null && timestampMs > startMs) {
      _totalBufferingDurationMs += timestampMs - startMs;
    }
  }

  void _scheduleNextHeartbeat() {
    if (_isDisposed || !_isPlaying || _isBuffering) {
      return;
    }
    _cancelHeartbeat();
    _nextHeartbeatTimer = Timer(_heartbeatInterval, _onHeartbeatTimerFired);
  }

  void _onHeartbeatTimerFired() {
    _nextHeartbeatTimer = null;
    if (_isDisposed || !_isPlaying || _isBuffering) {
      return;
    }
    final nowMs = _clockMs();
    _emitHeartbeat(nowMs);
    _scheduleNextHeartbeat();
  }

  void _emitHeartbeat(int timestampMs) {
    final posProvider = _positionProviderMs;
    final currentPos = posProvider == null ? _lastKnownPositionMs : posProvider();
    _lastKnownPositionMs = currentPos;

    onHeartbeat?.call(
      QosHeartbeatEvent(
        playbackId: _playbackId,
        positionMs: currentPos,
        timestampMs: timestampMs,
        playbackSpeed: _playbackSpeed,
        volume: _volume,
        surfaceState: _currentSurfaceKey(),
        isBuffering: _isBuffering,
        videoBitrate: _lastVideoBitrate,
        audioBitrate: _lastAudioBitrate,
      ),
    );
  }

  void _cancelHeartbeat() {
    _nextHeartbeatTimer?.cancel();
    _nextHeartbeatTimer = null;
  }
}
