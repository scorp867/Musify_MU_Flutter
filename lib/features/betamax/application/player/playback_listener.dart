import '../../domain/exceptions/betamax_exception.dart';
import '../../domain/models/audio_format.dart';
import '../../domain/models/playable.dart';
import '../../domain/models/playback_source.dart';
import '../../domain/models/subtitle.dart';
import '../../domain/models/video_format.dart';
import '../surface/video_surface_entry.dart';

/// Session completion reasons mapped to both `h4a` and `n5a` telemetry strings.
enum PlaybackEndReason {
  playedToEnd('played_to_end', 'played-to-end'),
  endRequested('end_requested', 'requested-end'),
  error('error', 'error'),
  errorNetwork('error_network', 'network-error'),
  errorOther('error_other', 'unexpected-exit'),
  playerReleased('player_released', 'shutdown');

  const PlaybackEndReason(this.heartbeatWireValue, this.sessionWireValue);

  final String heartbeatWireValue;
  final String sessionWireValue;
}

/// Callback contract mirroring Spotify's `p199p.ids0` & `p199p.rz70`.
abstract class PlaybackListener {
  void onSessionCreated({
    required Playable playable,
    required bool autoPlay,
    required bool isBackgrounded,
    required double playbackSpeed,
    VideoSurfaceEntry? surface,
    required int timestampMs,
  }) {}

  void onPlaybackStarted({
    required int positionMs,
    required int timestampMs,
  }) {}

  void onPlaying({
    required int positionMs,
    required int timestampMs,
  }) {}

  void onPaused({
    required int positionMs,
    required int timestampMs,
  }) {}

  void onBuffering({
    required int positionMs,
    required int timestampMs,
  }) {}

  void onSeekStarted({
    required int fromPositionMs,
    required int toPositionMs,
    required int timestampMs,
  }) {}

  void onSeekCompleted({
    required int fromPositionMs,
    required int toPositionMs,
    required int timestampMs,
  }) {}

  void onPlaybackSpeedChanged({
    required double speed,
    required int positionMs,
    required int timestampMs,
  }) {}

  void onVolumeChanged({
    required double volume,
    required int positionMs,
  }) {}

  void onVideoFormatChanged({
    required VideoFormat format,
    required int positionMs,
    required int timestampMs,
  }) {}

  void onAudioFormatChanged({
    required AudioFormat format,
    required int positionMs,
    required int timestampMs,
  }) {}

  void onSubtitleChanged({
    required Subtitle? subtitle,
    required int positionMs,
    required int timestampMs,
  }) {}

  void onSurfaceChanged({
    required VideoSurfaceEntry? surface,
    required int positionMs,
    required int timestampMs,
  }) {}

  void onPlaybackSourceChanged({
    required PlaybackSource source,
    required int timestampMs,
  }) {}

  void onRenderedFirstFrame({required int timestampMs}) {}

  void onBackgroundStateChanged({
    required bool isBackgrounded,
    required int timestampMs,
  }) {}

  void onVideoDisabledChanged({
    required bool isVideoDisabled,
    required int timestampMs,
  }) {}

  void onDroppedFrames({
    required int count,
    required int elapsedMs,
  }) {}

  void onPositionDiscontinuity({
    required int formerPositionMs,
    required int newPositionMs,
    required int reason,
    required int timestampMs,
  }) {}

  void onRecoverableError({
    required BetamaxException error,
    required int positionMs,
    required int timestampMs,
  }) {}

  void onFatalError({
    required BetamaxPlaybackException error,
    required int positionMs,
    required int timestampMs,
  }) {}

  void onSessionFinished({
    required PlaybackEndReason reason,
    required int positionMs,
    required int timestampMs,
  }) {}
}
