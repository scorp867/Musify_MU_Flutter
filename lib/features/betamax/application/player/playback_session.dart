import 'dart:async';
import 'dart:ui' show Size;

import '../../data/manifest/resolved_media_plan.dart';
import '../../data/manifest/spotify_manifest_client.dart';
import '../../data/manifest/spotify_manifest_parser.dart';
import '../../data/platform/betamax_platform_bridge.dart';
import '../../data/platform/betamax_platform_event.dart';
import '../../data/seekframe/seek_frame_resolver.dart';
import '../../domain/exceptions/betamax_error_code.dart';
import '../../domain/exceptions/betamax_exception.dart';
import '../../domain/models/audio_format.dart';
import '../../domain/models/betamax_config.dart';
import '../../domain/models/exo_playback_state.dart';
import '../../domain/models/play_options.dart';
import '../../domain/models/playable.dart';
import '../../domain/models/playback_source.dart';
import '../../domain/models/subtitle.dart';
import '../../domain/models/subtitle_cue.dart';
import '../../domain/models/video_bitrate.dart';
import '../../domain/models/video_format.dart';
import '../surface/video_surface_entry.dart';
import 'playback_listener.dart';

/// Single playable lifecycle controller mirroring `p199p.lgs0`.
///
/// Drives Media3 ExoPlayer over [BetamaxPlatformBridge], maintains the `cis0` state machine,
/// executes live stream auto-retries (up to 5x), guards non-backgroundable video with
/// [BetamaxErrorCode.errorAudioOnlyNotAllowed], recovers eligible background errors into
/// audio-only mode, toggles video/text renderers independently, and hosts [SeekFrameResolver].
final class PlaybackSession {
  PlaybackSession({
    required this.slotId,
    required this.playable,
    required this.playOptions,
    required BetamaxPlatformBridge bridge,
    required List<PlaybackListener> listeners,
    BetamaxConfig config = const BetamaxConfig(),
    SpotifyManifestClient? manifestClient,
    SpotifyManifestParser? manifestParser,
    int Function()? clockMs,
    bool initialVideoDisabled = false,
    bool initialBackgrounded = false,
    double initialPlaybackSpeed = 1.0,
    double initialVolume = 1.0,
    Subtitle? initialSubtitle,
    VideoSurfaceEntry? initialSurface,
    VideoBitrate? initialMaxVideoBitrate,
    this.onVideoSizeChanged,
    this.onSubtitleCuesChanged,
    this.onBufferingChanged,
    this.onFirstFrameRendered,
    this.onSeekFrameResolverChanged,
    this.onAvailableSubtitlesChanged,
  }) : _bridge = bridge,
       _listeners = listeners,
       _config = config,
       _manifestClient = manifestClient,
       _manifestParser = manifestParser ?? SpotifyManifestParser(config: config),
       _clockMs = clockMs ?? _defaultClockMs,
       _coordinatorVideoDisabled = initialVideoDisabled,
       _isBackgrounded = initialBackgrounded,
       _playbackSpeed = initialPlaybackSpeed,
       _volume = initialVolume,
       _selectedSubtitle = initialSubtitle,
       _attachedSurface = initialSurface,
       _maxVideoBitrate = initialMaxVideoBitrate,
       _positionAnchorMs = playOptions.startPositionMs;

  static int _defaultClockMs() => DateTime.now().millisecondsSinceEpoch;

  final String slotId;
  final Playable playable;
  final PlayOptions playOptions;

  final BetamaxPlatformBridge _bridge;
  final List<PlaybackListener> _listeners;
  final BetamaxConfig _config;
  final SpotifyManifestClient? _manifestClient;
  final SpotifyManifestParser _manifestParser;
  final int Function() _clockMs;

  final void Function(Size size)? onVideoSizeChanged;
  final void Function(List<SubtitleCue> cues)? onSubtitleCuesChanged;
  final void Function(bool isBuffering)? onBufferingChanged;
  final void Function(bool hasRenderedFirstFrame)? onFirstFrameRendered;
  final void Function(SeekFrameResolver? resolver)? onSeekFrameResolverChanged;
  final void Function(List<Subtitle> subtitles)? onAvailableSubtitlesChanged;

  StreamSubscription<BetamaxPlatformEvent>? _eventSubscription;
  ManifestRequestCancelToken? _manifestCancelToken;
  SeekFrameResolver? _seekFrameResolver;
  List<Subtitle> _availableSubtitles = const <Subtitle>[];

  ExoPlaybackState _exoState = ExoPlaybackState.idle;
  PlaybackSource _playbackSource = PlaybackSource.unknown;
  bool _playWhenReady = false;
  bool _isPlaying = false;
  bool _isBuffering = false;
  bool _hasStartedPlayback = false;
  bool _hasRenderedFirstFrame = false;
  bool _hasFinished = false;
  bool _isDisposed = false;

  bool _coordinatorVideoDisabled;
  bool _isBackgrounded;
  bool _isVideoRendererDisabled = false;
  bool _hasAttemptedBackgroundRecovery = false;
  int _liveRetryCount = 0;

  int _positionAnchorMs;
  int _positionAnchorTimestampMs = 0;
  int _bufferedPositionMs = 0;
  int? _durationMs;
  double _playbackSpeed;
  double _volume;
  VideoSurfaceEntry? _attachedSurface;
  Subtitle? _selectedSubtitle;
  VideoBitrate? _maxVideoBitrate;
  VideoFormat? _videoFormat;
  AudioFormat? _audioFormat;
  List<SubtitleCue> _subtitleCues = const <SubtitleCue>[];
  Size _videoSize = Size.zero;

  ExoPlaybackState get exoState => _exoState;
  PlaybackSource get playbackSource => _playbackSource;
  bool get playWhenReady => _playWhenReady;
  bool get isPlaying => _isPlaying;
  bool get isBuffering => _isBuffering;
  bool get isPaused => !_playWhenReady && !_hasFinished;
  bool get hasRenderedFirstFrame => _hasRenderedFirstFrame;
  bool get isVideoDisabled => _isVideoRendererDisabled;
  bool get isBackgrounded => _isBackgrounded;
  bool get isFinished => _hasFinished;
  int get positionMs => positionAt(_clockMs());
  int get bufferedPositionMs => _bufferedPositionMs;

  /// Computes the live playback position at [nowMs] (epoch ms) by extrapolating
  /// from the latest authoritative ExoPlayer anchor (`_positionAnchorMs`,
  /// `_positionAnchorTimestampMs`, `_playbackSpeed`).
  int positionAt(int nowMs) {
    final base = _positionAnchorMs < 0 ? 0 : _positionAnchorMs;
    final activelyPlaying =
        _isPlaying && !_isBuffering && _playWhenReady && !_hasFinished;
    if (!activelyPlaying ||
        _positionAnchorTimestampMs <= 0 ||
        nowMs <= _positionAnchorTimestampMs) {
      return _boundToDuration(base);
    }
    final speed = _playbackSpeed > 0.0 ? _playbackSpeed : 1.0;
    final elapsedMs = nowMs - _positionAnchorTimestampMs;
    final extrapolated = base + (elapsedMs * speed).round();
    return _boundToDuration(extrapolated < 0 ? 0 : extrapolated);
  }

  void _updatePositionAnchor({
    required int positionMs,
    required int timestampMs,
  }) {
    _positionAnchorMs = positionMs < 0 ? 0 : positionMs;
    _positionAnchorTimestampMs = timestampMs;
  }

  int _boundToDuration(int rawMs) {
    final dur = _durationMs;
    if (dur != null && dur > 0 && rawMs > dur) {
      return dur;
    }
    return rawMs;
  }
  int? get durationMs => _durationMs;
  double get playbackSpeed => _playbackSpeed;
  double get volume => _volume;
  VideoSurfaceEntry? get attachedSurface => _attachedSurface;
  Subtitle? get selectedSubtitle => _selectedSubtitle;
  VideoFormat? get videoFormat => _videoFormat;
  AudioFormat? get audioFormat => _audioFormat;
  List<SubtitleCue> get subtitleCues => _subtitleCues;
  Size get videoSize => _videoSize;
  SeekFrameResolver? get seekFrameResolver => _seekFrameResolver;
  List<Subtitle> get availableSubtitles => _availableSubtitles;
  int get liveRetryCount => _liveRetryCount;

  /// Starts the session by resolving media, applying renderer/surface state,
  /// and dispatching `loadMedia` to the platform bridge (`lgs0.m60257G0`).
  Future<void> start({ResolvedMediaPlan? preResolvedPlan}) async {
    if (_isDisposed || _hasFinished) {
      return;
    }

    final nowMs = _clockMs();
    _playWhenReady = playOptions.autoPlay;

    _dispatchListeners(
      (listener) => listener.onSessionCreated(
        playable: playable,
        autoPlay: playOptions.autoPlay,
        isBackgrounded: _isBackgrounded,
        playbackSpeed: _playbackSpeed,
        surface: _attachedSurface,
        timestampMs: nowMs,
      ),
    );

    final shouldDisableVideo = _coordinatorVideoDisabled || _isBackgrounded;
    if (shouldDisableVideo && !playable.media.isAudioOnlyAllowed) {
      await _failAudioOnlyNotAllowed(nowMs);
      return;
    }

    _eventSubscription = _bridge.events
        .where((event) => event.slotId == slotId)
        .listen(_handlePlatformEvent);

    final ResolvedMediaPlan mediaPlan;
    try {
      mediaPlan = preResolvedPlan ?? await _resolveMediaPlan();
    } on BetamaxException catch (error) {
      if (_isDisposed || _hasFinished) {
        return;
      }
      final playbackError = error is BetamaxPlaybackException
          ? error
          : BetamaxPlaybackException(
              errorCode: error.errorCode,
              message: error.message,
              cause: error,
            );
      await _handleFatalFailure(playbackError, _clockMs());
      return;
    }

    if (_isDisposed || _hasFinished) {
      return;
    }

    _dispatchListeners(
      (listener) => listener.onPlaybackSourceChanged(
        source: _playbackSource,
        timestampMs: _clockMs(),
      ),
    );

    await _applyVideoRendererState();
    await _applySurfaceAndSubtitleState();

    if (_playbackSpeed != 1.0) {
      await _bridge.setPlaybackSpeed(slotId: slotId, speed: _playbackSpeed);
    }
    if (playOptions.muted) {
      await _bridge.setVolume(slotId: slotId, volume: 0.0);
    } else if (_volume != 1.0) {
      await _bridge.setVolume(slotId: slotId, volume: _volume);
    }
    final maxBitrate = _maxVideoBitrate;
    if (maxBitrate != null) {
      await _bridge.setMaxVideoBitrate(
        slotId: slotId,
        maxBitrateBps: maxBitrate.maxBitrateBps,
        maxWidth: maxBitrate.maxWidth,
        maxHeight: maxBitrate.maxHeight,
      );
    }
    if (playOptions.keepScreenOn) {
      await _bridge.setKeepScreenOn(enabled: true);
    }

    final fadeDurationMs = playOptions.audioFadeConfig?.fadeInDurationMs ?? 0;

    await _bridge.loadMedia(
      slotId: slotId,
      mediaPlan: mediaPlan,
      startPositionMs: playOptions.startPositionMs,
      endPositionMs: playOptions.endPositionMs,
      autoPlay: playOptions.autoPlay,
      repeatMode: playOptions.repeatMode,
      muted: playOptions.muted,
      audioFadeDurationMs: fadeDurationMs,
    );
  }

  Future<void> resume() async {
    if (_isDisposed || _hasFinished) {
      return;
    }
    _playWhenReady = true;
    await _bridge.play(slotId: slotId);
  }

  Future<void> pause() async {
    if (_isDisposed || _hasFinished) {
      return;
    }
    final nowMs = _clockMs();
    _updatePositionAnchor(positionMs: positionAt(nowMs), timestampMs: nowMs);
    _playWhenReady = false;
    _isPlaying = false;
    await _bridge.pause(slotId: slotId);
  }

  Future<void> seekTo(int positionMs) async {
    if (_isDisposed || _hasFinished) {
      return;
    }
    if (positionMs < 0) {
      throw ArgumentError.value(
        positionMs,
        'positionMs',
        'positionMs must be non-negative',
      );
    }
    final nowMs = _clockMs();
    final fromPosition = positionAt(nowMs);
    _dispatchListeners(
      (listener) => listener.onSeekStarted(
        fromPositionMs: fromPosition,
        toPositionMs: positionMs,
        timestampMs: nowMs,
      ),
    );
    _updatePositionAnchor(positionMs: positionMs, timestampMs: nowMs);
    await _bridge.seekTo(slotId: slotId, positionMs: positionMs);
    final completedMs = _clockMs();
    _updatePositionAnchor(positionMs: positionMs, timestampMs: completedMs);
    _dispatchListeners(
      (listener) => listener.onSeekCompleted(
        fromPositionMs: fromPosition,
        toPositionMs: positionMs,
        timestampMs: completedMs,
      ),
    );
  }

  Future<void> setPlaybackSpeed(double speed) async {
    if (_isDisposed || _hasFinished) {
      return;
    }
    if (speed <= 0) {
      throw ArgumentError.value(speed, 'speed', 'speed must be positive');
    }
    final beforeMs = _clockMs();
    _updatePositionAnchor(positionMs: positionAt(beforeMs), timestampMs: beforeMs);
    _playbackSpeed = speed;
    await _bridge.setPlaybackSpeed(slotId: slotId, speed: speed);
    final afterMs = _clockMs();
    final currentPos = positionAt(afterMs);
    _updatePositionAnchor(positionMs: currentPos, timestampMs: afterMs);
    _dispatchListeners(
      (listener) => listener.onPlaybackSpeedChanged(
        speed: speed,
        positionMs: currentPos,
        timestampMs: afterMs,
      ),
    );
  }

  Future<void> setVolume(double volume) async {
    if (_isDisposed || _hasFinished) {
      return;
    }
    if (volume < 0.0 || volume > 1.0) {
      throw ArgumentError.value(volume, 'volume', 'volume must be in [0, 1]');
    }
    _volume = volume;
    await _bridge.setVolume(slotId: slotId, volume: volume);
    final currentPos = positionAt(_clockMs());
    _dispatchListeners(
      (listener) => listener.onVolumeChanged(
        volume: volume,
        positionMs: currentPos,
      ),
    );
  }

  Future<void> setRepeatMode(BetamaxRepeatMode repeatMode) async {
    if (_isDisposed || _hasFinished) {
      return;
    }
    await _bridge.setRepeatMode(slotId: slotId, repeatMode: repeatMode);
  }

  /// Updates the coordinator video-disabling flag (`lgs0.m60274U0` -> `m60280Z0`).
  Future<void> setCoordinatorVideoDisabled(bool disabled) async {
    if (_isDisposed || _hasFinished) {
      return;
    }
    if (_coordinatorVideoDisabled == disabled) {
      return;
    }
    _coordinatorVideoDisabled = disabled;
    await _reconcileVideoDisabledState();
  }

  /// Updates app foreground/background state (`gt5` -> `lgs0.m60253C0` / `m60255E0`).
  Future<void> setBackgrounded(bool isBackgrounded) async {
    if (_isDisposed || _hasFinished) {
      return;
    }
    if (_isBackgrounded == isBackgrounded) {
      return;
    }
    _isBackgrounded = isBackgrounded;
    if (!isBackgrounded) {
      _hasAttemptedBackgroundRecovery = false;
    }
    _dispatchListeners(
      (listener) => listener.onBackgroundStateChanged(
        isBackgrounded: isBackgrounded,
        timestampMs: _clockMs(),
      ),
    );
    await _reconcileVideoDisabledState();
  }

  /// Hot-swaps the attached surface without stopping or recreating playback (`lgs0.m60276V0`).
  Future<void> setSurface(VideoSurfaceEntry? surface) async {
    if (_isDisposed || _hasFinished) {
      return;
    }
    final changed = _attachedSurface?.surfaceId != surface?.surfaceId ||
        _attachedSurface?.configuration != surface?.configuration;
    _attachedSurface = surface;

    await _applySurfaceAndSubtitleState();

    if (changed) {
      final nowMs = _clockMs();
      final currentPos = positionAt(nowMs);
      _dispatchListeners(
        (listener) => listener.onSurfaceChanged(
          surface: surface,
          positionMs: currentPos,
          timestampMs: nowMs,
        ),
      );
    }
  }

  /// Selects or clears the active subtitle track (`lgs0` text track selector).
  Future<void> selectSubtitle(Subtitle? subtitle) async {
    if (_isDisposed || _hasFinished) {
      return;
    }
    _selectedSubtitle = subtitle;
    await _bridge.selectSubtitle(
      slotId: slotId,
      languageCode: subtitle?.languageCode,
      closedCaption: subtitle?.isClosedCaption ?? false,
    );
    final nowMs = _clockMs();
    final currentPos = positionAt(nowMs);
    _dispatchListeners(
      (listener) => listener.onSubtitleChanged(
        subtitle: subtitle,
        positionMs: currentPos,
        timestampMs: nowMs,
      ),
    );
  }

  Future<void> setMaxVideoBitrate(VideoBitrate? bitrate) async {
    if (_isDisposed || _hasFinished) {
      return;
    }
    _maxVideoBitrate = bitrate;
    await _bridge.setMaxVideoBitrate(
      slotId: slotId,
      maxBitrateBps: bitrate?.maxBitrateBps,
      maxWidth: bitrate?.maxWidth,
      maxHeight: bitrate?.maxHeight,
    );
  }

  /// Stops and finishes the session cleanly (`lgs0.m60279Y0`).
  Future<void> stop({
    PlaybackEndReason reason = PlaybackEndReason.endRequested,
  }) async {
    if (_hasFinished) {
      return;
    }
    _manifestCancelToken?.cancel();
    _manifestCancelToken = null;
    await _bridge.stop(slotId: slotId);
    _finishSession(reason, _clockMs());
  }

  Future<void> dispose() async {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    _manifestCancelToken?.cancel();
    _manifestCancelToken = null;
    if (!_hasFinished) {
      _finishSession(PlaybackEndReason.playerReleased, _clockMs());
    }
    await _eventSubscription?.cancel();
    _eventSubscription = null;
    _seekFrameResolver?.dispose();
    _seekFrameResolver = null;
  }

  Future<ResolvedMediaPlan> _resolveMediaPlan() async {
    final uri = playable.media.uri;
    final isLive = playable.media.metadata['media.live'] == 'true';

    if (uri.startsWith(BetamaxConfig.spotifyVideoSchemePrefix)) {
      _playbackSource = isLive ? PlaybackSource.live : PlaybackSource.onDemand;
      final client = _manifestClient;
      if (client == null) {
        throw const ManifestLoadException(
          errorCode: BetamaxErrorCode.errorUnavailable,
          message:
              'SpotifyManifestClient is required to resolve spotify-video:// URIs',
        );
      }
      final cancelToken = ManifestRequestCancelToken();
      _manifestCancelToken = cancelToken;
      final manifest = await client.fetchManifest(
        uri,
        cancelToken: cancelToken,
      );
      _manifestCancelToken = null;

      final seekFrames = _manifestParser.extractSeekFrameCollection(manifest);
      _seekFrameResolver?.dispose();
      _seekFrameResolver = seekFrames.isNotEmpty
          ? SeekFrameResolver(
              seekFrames,
              throttleMs: _config.seekFrameDebounceMs,
            )
          : null;
      onSeekFrameResolverChanged?.call(_seekFrameResolver);

      final drmHeaders = await client.resolveAuthHeaders();
      final adaptivePlan = _manifestParser.buildAdaptiveMediaPlan(
        manifest,
        drmHeaders: drmHeaders,
      );
      _availableSubtitles = List<Subtitle>.unmodifiable(
        adaptivePlan.subtitles.map(
          (track) => Subtitle(
            languageCode: track.languageCode,
            isClosedCaption: track.closedCaption,
            mimeType: track.mimeType,
            url: track.url,
          ),
        ),
      );
      onAvailableSubtitlesChanged?.call(_availableSubtitles);

      return adaptivePlan;
    }

    final spClientHeaders = await _resolveSpClientHeadersIfApplicable(uri);

    if (uri.contains('.m3u8')) {
      _playbackSource = isLive ? PlaybackSource.live : PlaybackSource.onDemand;
      return HlsMediaPlan(url: uri, headers: spClientHeaders);
    }

    if (uri.startsWith('file:') || uri.startsWith('content:')) {
      _playbackSource = PlaybackSource.local;
      return ProgressiveMediaPlan(url: uri);
    }

    _playbackSource = isLive ? PlaybackSource.live : PlaybackSource.onDemand;
    return ProgressiveMediaPlan(url: uri, headers: spClientHeaders);
  }

  Future<Map<String, String>> _resolveSpClientHeadersIfApplicable(
    String uri,
  ) async {
    final client = _manifestClient;
    if (client == null) {
      return const <String, String>{};
    }
    final parsed = Uri.tryParse(uri);
    final spClientHost = Uri.tryParse(_config.spClientBaseUrl)?.host;
    if (parsed == null ||
        spClientHost == null ||
        spClientHost.isEmpty ||
        parsed.host.toLowerCase() != spClientHost.toLowerCase()) {
      return const <String, String>{};
    }
    return client.resolveAuthHeaders();
  }

  Future<void> _reconcileVideoDisabledState() async {
    final shouldDisable = _coordinatorVideoDisabled || _isBackgrounded;
    if (shouldDisable && !playable.media.isAudioOnlyAllowed) {
      await _failAudioOnlyNotAllowed(_clockMs());
      return;
    }
    await _applyVideoRendererState();
  }

  Future<void> _applyVideoRendererState() async {
    final shouldDisable = _coordinatorVideoDisabled || _isBackgrounded;
    final changed = _isVideoRendererDisabled != shouldDisable;
    _isVideoRendererDisabled = shouldDisable;
    await _bridge.setVideoDisabled(slotId: slotId, disabled: shouldDisable);
    if (changed) {
      _dispatchListeners(
        (listener) => listener.onVideoDisabledChanged(
          isVideoDisabled: shouldDisable,
          timestampMs: _clockMs(),
        ),
      );
    }
  }

  Future<void> _applySurfaceAndSubtitleState() async {
    final surface = _attachedSurface;
    await _bridge.setSurfaceAttached(
      slotId: slotId,
      attached: surface != null,
    );
    final disableText = surface == null || !surface.configuration.supportsSubtitles;
    await _bridge.setTextDisabled(slotId: slotId, disabled: disableText);
    final subtitle = _selectedSubtitle;
    if (subtitle != null) {
      await _bridge.selectSubtitle(
        slotId: slotId,
        languageCode: subtitle.languageCode,
        closedCaption: subtitle.isClosedCaption,
      );
    }
  }

  void _handlePlatformEvent(BetamaxPlatformEvent event) {
    if (_isDisposed || _hasFinished) {
      return;
    }
    switch (event) {
      case PlaybackStatePlatformEvent():
        _handlePlaybackStateEvent(event);
      case VideoSizePlatformEvent():
        final ratio = event.pixelWidthHeightRatio > 0
            ? event.pixelWidthHeightRatio
            : 1.0;
        final size = Size(event.width * ratio, event.height.toDouble());
        _videoSize = size;
        onVideoSizeChanged?.call(size);
      case RenderedFirstFramePlatformEvent():
        if (!_hasRenderedFirstFrame) {
          _hasRenderedFirstFrame = true;
          onFirstFrameRendered?.call(true);
        }
        _dispatchListeners(
          (listener) =>
              listener.onRenderedFirstFrame(timestampMs: event.timestampMs),
        );
      case VideoFormatPlatformEvent():
        final format = VideoFormat(
          bitrate: event.bitrate,
          width: event.width,
          height: event.height,
          frameRate: event.frameRate,
          codec: event.codec,
        );
        _videoFormat = format;
        final int eventTs;
        final int eventPos;
        if (event.positionMs case final pos?) {
          eventTs = switch (event.timestampMs) {
            final ts? when ts > 0 => ts,
            _ => _clockMs(),
          };
          _updatePositionAnchor(positionMs: pos, timestampMs: eventTs);
          eventPos = pos;
        } else {
          eventTs = _clockMs();
          eventPos = positionAt(eventTs);
        }
        _dispatchListeners(
          (listener) => listener.onVideoFormatChanged(
            format: format,
            positionMs: eventPos,
            timestampMs: eventTs,
          ),
        );
      case AudioFormatPlatformEvent():
        final format = AudioFormat(
          bitrate: event.bitrate,
          mimeType: event.mimeType,
          codec: event.codec,
          availableBitrates: event.availableBitrates,
        );
        _audioFormat = format;
        final int eventTs;
        final int eventPos;
        if (event.positionMs case final pos?) {
          eventTs = switch (event.timestampMs) {
            final ts? when ts > 0 => ts,
            _ => _clockMs(),
          };
          _updatePositionAnchor(positionMs: pos, timestampMs: eventTs);
          eventPos = pos;
        } else {
          eventTs = _clockMs();
          eventPos = positionAt(eventTs);
        }
        _dispatchListeners(
          (listener) => listener.onAudioFormatChanged(
            format: format,
            positionMs: eventPos,
            timestampMs: eventTs,
          ),
        );
      case SubtitleCuesPlatformEvent():
        _subtitleCues = event.cues;
        onSubtitleCuesChanged?.call(event.cues);
      case PositionDiscontinuityPlatformEvent():
        _updatePositionAnchor(
          positionMs: event.newPositionMs,
          timestampMs: event.timestampMs,
        );
        _dispatchListeners(
          (listener) => listener.onPositionDiscontinuity(
            formerPositionMs: event.formerPositionMs,
            newPositionMs: event.newPositionMs,
            reason: event.reason,
            timestampMs: event.timestampMs,
          ),
        );
      case DroppedFramesPlatformEvent():
        _dispatchListeners(
          (listener) => listener.onDroppedFrames(
            count: event.count,
            elapsedMs: event.elapsedMs,
          ),
        );
      case ErrorPlatformEvent():
        unawaited(_handleErrorPlatformEvent(event));
    }
  }

  void _handlePlaybackStateEvent(PlaybackStatePlatformEvent event) {
    final previousState = _exoState;
    final previousPlayWhenReady = _playWhenReady;
    final previousBuffering = _isBuffering;

    _exoState = event.state;
    _playWhenReady = event.playWhenReady;
    _isPlaying = event.isPlaying;
    _updatePositionAnchor(
      positionMs: event.positionMs,
      timestampMs: event.timestampMs,
    );
    _bufferedPositionMs = event.bufferedPositionMs;
    if (event.durationMs > 0) {
      _durationMs = event.durationMs;
    }
    _playbackSpeed = event.playbackSpeed;

    switch (event.state) {
      case ExoPlaybackState.idle:
        _setBuffering(false);
      case ExoPlaybackState.buffering:
        _setBuffering(true);
        if (!previousBuffering) {
          _dispatchListeners(
            (listener) => listener.onBuffering(
              positionMs: event.positionMs,
              timestampMs: event.timestampMs,
            ),
          );
        }
      case ExoPlaybackState.ready:
        _setBuffering(false);
        if (event.playWhenReady) {
          if (!_hasStartedPlayback) {
            _hasStartedPlayback = true;
            _dispatchListeners(
              (listener) => listener.onPlaybackStarted(
                positionMs: event.positionMs,
                timestampMs: event.timestampMs,
              ),
            );
          }
          _dispatchListeners(
            (listener) => listener.onPlaying(
              positionMs: event.positionMs,
              timestampMs: event.timestampMs,
            ),
          );
        } else if (previousState != ExoPlaybackState.ready ||
            previousPlayWhenReady) {
          _dispatchListeners(
            (listener) => listener.onPaused(
              positionMs: event.positionMs,
              timestampMs: event.timestampMs,
            ),
          );
        }
      case ExoPlaybackState.ended:
        _setBuffering(false);
        _finishSession(PlaybackEndReason.playedToEnd, event.timestampMs);
    }
  }

  Future<void> _handleErrorPlatformEvent(ErrorPlatformEvent event) async {
    if (_isDisposed || _hasFinished) {
      return;
    }

    final nowMs = _clockMs();
    if (event.isAudioOnlyNotAllowed ||
        event.errorCode == BetamaxErrorCode.errorAudioOnlyNotAllowed) {
      await _failAudioOnlyNotAllowed(nowMs, message: event.message);
      return;
    }

    final exception = BetamaxPlaybackException(
      errorCode: event.errorCode,
      message: event.message,
      diagnosticCode: event.diagnosticCode,
    );

    // 1. Live stream auto-retry up to maxLiveRetries (5) per lgs0.mo26498k.
    if (_playbackSource == PlaybackSource.live &&
        _liveRetryCount < _config.maxLiveRetries &&
        event.errorCode != BetamaxErrorCode.errorPlaybackKilled) {
      _liveRetryCount += 1;
      final currentPos = positionAt(nowMs);
      _dispatchListeners(
        (listener) => listener.onRecoverableError(
          error: exception,
          positionMs: currentPos,
          timestampMs: nowMs,
        ),
      );
      await _bridge.retry(slotId: slotId);
      return;
    }

    // 2. Background audio-only recovery fallback (lgs0.java:1592-1598).
    final eligibleForBackgroundRecovery =
        _isBackgrounded &&
        !_hasAttemptedBackgroundRecovery &&
        _playWhenReady &&
        playable.media.isAudioOnlyAllowed &&
        !event.isNetworkError &&
        !event.isDrmError &&
        event.errorCode != BetamaxErrorCode.errorInOfflineMode;

    if (eligibleForBackgroundRecovery) {
      _hasAttemptedBackgroundRecovery = true;
      _isVideoRendererDisabled = true;
      final currentPos = positionAt(nowMs);
      _dispatchListeners(
        (listener) => listener.onRecoverableError(
          error: exception,
          positionMs: currentPos,
          timestampMs: nowMs,
        ),
      );
      await _bridge.setVideoDisabled(slotId: slotId, disabled: true);
      await _bridge.retry(slotId: slotId);
      return;
    }

    await _handleFatalFailure(exception, nowMs);
  }

  Future<void> _failAudioOnlyNotAllowed(
    int timestampMs, {
    String message = 'Audio-only playback is not allowed for this media',
  }) async {
    final exception = BetamaxPlaybackException(
      errorCode: BetamaxErrorCode.errorAudioOnlyNotAllowed,
      message: message,
    );
    await _bridge.stop(slotId: slotId);
    await _handleFatalFailure(exception, timestampMs);
  }

  Future<void> _handleFatalFailure(
    BetamaxPlaybackException exception,
    int timestampMs,
  ) async {
    if (_hasFinished) {
      return;
    }
    final finalPos = positionAt(timestampMs);
    _updatePositionAnchor(positionMs: finalPos, timestampMs: timestampMs);
    _dispatchListeners(
      (listener) => listener.onFatalError(
        error: exception,
        positionMs: finalPos,
        timestampMs: timestampMs,
      ),
    );
    final endReason = exception.errorCode.isNetworkFailure
        ? PlaybackEndReason.errorNetwork
        : PlaybackEndReason.error;
    _finishSession(endReason, timestampMs);
  }

  void _finishSession(PlaybackEndReason reason, int timestampMs) {
    if (_hasFinished) {
      return;
    }
    final finalPos = positionAt(timestampMs);
    _updatePositionAnchor(positionMs: finalPos, timestampMs: timestampMs);
    _hasFinished = true;
    _isPlaying = false;
    _setBuffering(false);
    _dispatchListeners(
      (listener) => listener.onSessionFinished(
        reason: reason,
        positionMs: finalPos,
        timestampMs: timestampMs,
      ),
    );
  }

  void _setBuffering(bool value) {
    if (_isBuffering == value) {
      return;
    }
    _isBuffering = value;
    onBufferingChanged?.call(value);
  }

  void _dispatchListeners(void Function(PlaybackListener listener) action) {
    for (final listener in List<PlaybackListener>.from(_listeners)) {
      action(listener);
    }
  }
}
