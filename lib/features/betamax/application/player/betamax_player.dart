import 'dart:async';
import 'dart:collection';
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';

import '../../data/manifest/resolved_media_plan.dart';
import '../../data/manifest/spotify_manifest_client.dart';
import '../../data/manifest/spotify_manifest_parser.dart';
import '../../data/platform/betamax_platform_bridge.dart';
import '../../data/seekframe/seek_frame_resolver.dart';
import '../../domain/models/betamax_config.dart';
import '../../domain/models/play_options.dart';
import '../../domain/models/playable.dart';
import '../../domain/models/subtitle.dart';
import '../../domain/models/subtitle_cue.dart';
import '../../domain/models/video_bitrate.dart';
import '../surface/video_surface_entry.dart';
import '../surface/video_surface_manager.dart';
import 'playback_listener.dart';
import 'playback_session.dart';

/// Public video player controller mirroring `p199p.u5a` (implements `k3h1`).
///
/// Owns a Media3 ExoPlayer slot on [BetamaxPlatformBridge], subscribes to [VideoSurfaceManager],
/// and hot-swaps surface attachment across active views without stopping or rebuffering playback.
final class BetamaxPlayer implements VideoSurfaceManagerListener {
  BetamaxPlayer({
    required this.slotId,
    required BetamaxPlatformBridge bridge,
    required VideoSurfaceManager surfaceManager,
    BetamaxConfig config = const BetamaxConfig(),
    SpotifyManifestClient? manifestClient,
    SpotifyManifestParser? manifestParser,
    this.useSimpleCache = true,
    this.isAudioOnlyBufferProfile = false,
    int Function()? clockMs,
    List<PlaybackListener> initialListeners = const <PlaybackListener>[],
  }) : _bridge = bridge,
       _surfaceManager = surfaceManager,
       _config = config,
       _manifestClient = manifestClient,
       _manifestParser = manifestParser ?? SpotifyManifestParser(config: config),
       _clockMs = clockMs {
    _listeners.addAll(initialListeners);
    _surfaceManager.addListener(this);
  }

  final String slotId;
  final BetamaxPlatformBridge _bridge;
  final VideoSurfaceManager _surfaceManager;
  final BetamaxConfig _config;
  final SpotifyManifestClient? _manifestClient;
  final SpotifyManifestParser _manifestParser;
  final bool useSimpleCache;
  final bool isAudioOnlyBufferProfile;
  final int Function()? _clockMs;

  final List<PlaybackListener> _listeners = <PlaybackListener>[];

  final ValueNotifier<int?> _textureIdNotifier = ValueNotifier<int?>(null);
  final ValueNotifier<Size> _videoSizeNotifier = ValueNotifier<Size>(Size.zero);
  final ValueNotifier<List<SubtitleCue>> _subtitleCuesNotifier =
      ValueNotifier<List<SubtitleCue>>(const <SubtitleCue>[]);
  final ValueNotifier<bool> _isBufferingNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _hasRenderedFirstFrameNotifier =
      ValueNotifier<bool>(false);
  final ValueNotifier<VideoSurfaceEntry?> _attachedSurfaceNotifier =
      ValueNotifier<VideoSurfaceEntry?>(null);
  final ValueNotifier<SeekFrameResolver?> _seekFrameResolverNotifier =
      ValueNotifier<SeekFrameResolver?>(null);
  final ValueNotifier<List<Subtitle>> _availableSubtitlesNotifier =
      ValueNotifier<List<Subtitle>>(const <Subtitle>[]);
  final ValueNotifier<Subtitle?> _selectedSubtitleNotifier =
      ValueNotifier<Subtitle?>(null);
  final ValueNotifier<double> _playbackSpeedNotifier =
      ValueNotifier<double>(1.0);

  PlaybackSession? _activeSession;
  Future<int>? _slotInitFuture;
  bool _isSlotCreated = false;
  bool _isDisposed = false;

  bool _videoDisabled = false;
  bool _isBackgrounded = false;
  double _playbackSpeed = 1.0;
  double _volume = 1.0;
  Subtitle? _selectedSubtitle;
  VideoBitrate? _maxVideoBitrate;

  ValueListenable<int?> get textureIdListenable => _textureIdNotifier;
  ValueListenable<Size> get videoSizeListenable => _videoSizeNotifier;
  ValueListenable<List<SubtitleCue>> get subtitleCuesListenable =>
      _subtitleCuesNotifier;
  ValueListenable<bool> get isBufferingListenable => _isBufferingNotifier;
  ValueListenable<bool> get hasRenderedFirstFrameListenable =>
      _hasRenderedFirstFrameNotifier;
  ValueListenable<VideoSurfaceEntry?> get attachedSurfaceListenable =>
      _attachedSurfaceNotifier;
  ValueListenable<SeekFrameResolver?> get seekFrameResolverListenable =>
      _seekFrameResolverNotifier;
  ValueListenable<List<Subtitle>> get availableSubtitlesListenable =>
      _availableSubtitlesNotifier;
  ValueListenable<Subtitle?> get selectedSubtitleListenable =>
      _selectedSubtitleNotifier;
  ValueListenable<double> get playbackSpeedListenable =>
      _playbackSpeedNotifier;

  PlaybackSession? get activeSession => _activeSession;
  Playable? get currentPlayable => _activeSession?.playable;
  SeekFrameResolver? get seekFrameResolver => _activeSession?.seekFrameResolver;
  List<Subtitle> get availableSubtitles => _availableSubtitlesNotifier.value;
  bool get isDisposed => _isDisposed;
  bool get isVideoDisabled => _videoDisabled;
  bool get isBackgrounded => _isBackgrounded;
  double get playbackSpeed => _playbackSpeed;
  Subtitle? get selectedSubtitle => _selectedSubtitle;

  void addListener(PlaybackListener listener) {
    if (_isDisposed) {
      return;
    }
    if (!_listeners.contains(listener)) {
      _listeners.add(listener);
    }
  }

  void removeListener(PlaybackListener listener) {
    _listeners.remove(listener);
  }

  /// Lazily creates the native Media3 ExoPlayer & Flutter texture slot.
  Future<int> ensureInitialized() {
    if (_isDisposed) {
      throw StateError('BetamaxPlayer($slotId) has already been disposed');
    }
    final existing = _slotInitFuture;
    if (existing != null) {
      return existing;
    }
    final future = _bridge
        .createSlot(
          slotId: slotId,
          useSimpleCache: useSimpleCache,
          isAudioOnlyBufferProfile: isAudioOnlyBufferProfile,
        )
        .then((textureId) {
          if (!_isDisposed) {
            _isSlotCreated = true;
            _textureIdNotifier.value = textureId;
          }
          return textureId;
        });
    _slotInitFuture = future;
    return future;
  }

  /// Starts playback of [playable] with [options], tearing down any prior session cleanly.
  Future<PlaybackSession> play(
    Playable playable,
    PlayOptions options, {
    ResolvedMediaPlan? preResolvedPlan,
  }) async {
    if (_isDisposed) {
      throw StateError('BetamaxPlayer($slotId) has already been disposed');
    }

    await ensureInitialized();

    final previous = _activeSession;
    if (previous != null) {
      _activeSession = null;
      await previous.stop(reason: PlaybackEndReason.endRequested);
      await previous.dispose();
    }

    _videoSizeNotifier.value = Size.zero;
    _subtitleCuesNotifier.value = const <SubtitleCue>[];
    _isBufferingNotifier.value = false;
    _hasRenderedFirstFrameNotifier.value = false;
    _seekFrameResolverNotifier.value = null;
    _availableSubtitlesNotifier.value = const <Subtitle>[];

    final winningSurface = _surfaceManager.selectWinningSurface(playable);
    _updateAttachedSurfaceCallbacks(winningSurface);

    final session = PlaybackSession(
      slotId: slotId,
      playable: playable,
      playOptions: options,
      bridge: _bridge,
      listeners: _listeners,
      config: _config,
      manifestClient: _manifestClient,
      manifestParser: _manifestParser,
      clockMs: _clockMs,
      initialVideoDisabled: _videoDisabled,
      initialBackgrounded: _isBackgrounded,
      initialPlaybackSpeed: _playbackSpeed,
      initialVolume: _volume,
      initialSubtitle: _selectedSubtitle,
      initialSurface: winningSurface,
      initialMaxVideoBitrate: _maxVideoBitrate,
      onVideoSizeChanged: (size) {
        if (!_isDisposed) {
          _videoSizeNotifier.value = size;
        }
      },
      onSubtitleCuesChanged: (cues) {
        if (!_isDisposed) {
          _subtitleCuesNotifier.value = UnmodifiableListView<SubtitleCue>(cues);
        }
      },
      onBufferingChanged: (isBuffering) {
        if (!_isDisposed) {
          _isBufferingNotifier.value = isBuffering;
        }
      },
      onFirstFrameRendered: (hasRendered) {
        if (!_isDisposed) {
          _hasRenderedFirstFrameNotifier.value = hasRendered;
        }
      },
      onSeekFrameResolverChanged: (resolver) {
        if (!_isDisposed) {
          _seekFrameResolverNotifier.value = resolver;
        }
      },
      onAvailableSubtitlesChanged: (subtitles) {
        if (!_isDisposed) {
          _availableSubtitlesNotifier.value =
              UnmodifiableListView<Subtitle>(subtitles);
        }
      },
    );

    _activeSession = session;
    await session.start(preResolvedPlan: preResolvedPlan);
    return session;
  }

  Future<void> resume() async {
    final session = _activeSession;
    if (session == null || _isDisposed) {
      return;
    }
    await session.resume();
  }

  Future<void> pause() async {
    final session = _activeSession;
    if (session == null || _isDisposed) {
      return;
    }
    await session.pause();
  }

  Future<void> stop() async {
    final session = _activeSession;
    if (session == null || _isDisposed) {
      return;
    }
    await session.stop(reason: PlaybackEndReason.endRequested);
    await session.dispose();
    if (identical(_activeSession, session)) {
      _activeSession = null;
    }
    _isBufferingNotifier.value = false;
    _hasRenderedFirstFrameNotifier.value = false;
    _subtitleCuesNotifier.value = const <SubtitleCue>[];
    _seekFrameResolverNotifier.value = null;
    _availableSubtitlesNotifier.value = const <Subtitle>[];
  }

  Future<void> seekTo(int positionMs) async {
    final session = _activeSession;
    if (session == null || _isDisposed) {
      return;
    }
    await session.seekTo(positionMs);
  }

  Future<void> setPlaybackSpeed(double speed) async {
    if (speed <= 0) {
      throw ArgumentError.value(speed, 'speed', 'speed must be positive');
    }
    _playbackSpeed = speed;
    if (!_isDisposed) {
      _playbackSpeedNotifier.value = speed;
    }
    final session = _activeSession;
    if (session != null && !_isDisposed) {
      await session.setPlaybackSpeed(speed);
    }
  }

  Future<void> setVolume(double volume) async {
    if (volume < 0.0 || volume > 1.0) {
      throw ArgumentError.value(volume, 'volume', 'volume must be in [0, 1]');
    }
    _volume = volume;
    final session = _activeSession;
    if (session != null && !_isDisposed) {
      await session.setVolume(volume);
    }
  }

  Future<void> setRepeatMode(BetamaxRepeatMode repeatMode) async {
    final session = _activeSession;
    if (session != null && !_isDisposed) {
      await session.setRepeatMode(repeatMode);
    }
  }

  Future<void> setVideoDisabled(bool disabled) async {
    _videoDisabled = disabled;
    final session = _activeSession;
    if (session != null && !_isDisposed) {
      await session.setCoordinatorVideoDisabled(disabled);
    }
  }

  Future<void> setBackgrounded(bool isBackgrounded) async {
    _isBackgrounded = isBackgrounded;
    final session = _activeSession;
    if (session != null && !_isDisposed) {
      await session.setBackgrounded(isBackgrounded);
    }
  }

  Future<void> selectSubtitle(Subtitle? subtitle) async {
    _selectedSubtitle = subtitle;
    if (!_isDisposed) {
      _selectedSubtitleNotifier.value = subtitle;
    }
    final session = _activeSession;
    if (session != null && !_isDisposed) {
      await session.selectSubtitle(subtitle);
    }
  }

  Future<void> setMaxVideoBitrate(VideoBitrate? bitrate) async {
    _maxVideoBitrate = bitrate;
    final session = _activeSession;
    if (session != null && !_isDisposed) {
      await session.setMaxVideoBitrate(bitrate);
    }
  }

  Future<BetamaxPositionSnapshot?> queryPosition() async {
    if (!_isSlotCreated || _isDisposed) {
      return null;
    }
    return _bridge.getPosition(slotId: slotId);
  }

  @override
  void onSurfaceRegistered(VideoSurfaceEntry entry) {
    unawaited(_reconcileSurface());
  }

  @override
  void onSurfacesUpdated() {
    unawaited(_reconcileSurface());
  }

  @override
  void onSurfaceUnregistered(VideoSurfaceEntry entry) {
    unawaited(_reconcileSurface());
  }

  Future<void> dispose() async {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    _surfaceManager.removeListener(this);

    final attached = _attachedSurfaceNotifier.value;
    if (attached != null) {
      attached.onAttachedChanged?.call(false);
    }

    final session = _activeSession;
    _activeSession = null;
    if (session != null) {
      await session.dispose();
    }

    if (_isSlotCreated) {
      _isSlotCreated = false;
      await _bridge.disposeSlot(slotId: slotId);
    }

    _listeners.clear();
    _textureIdNotifier.dispose();
    _videoSizeNotifier.dispose();
    _subtitleCuesNotifier.dispose();
    _isBufferingNotifier.dispose();
    _hasRenderedFirstFrameNotifier.dispose();
    _attachedSurfaceNotifier.dispose();
    _seekFrameResolverNotifier.dispose();
    _availableSubtitlesNotifier.dispose();
    _selectedSubtitleNotifier.dispose();
    _playbackSpeedNotifier.dispose();
  }

  Future<void> _reconcileSurface() async {
    if (_isDisposed) {
      return;
    }
    final session = _activeSession;
    final winning = _surfaceManager.selectWinningSurface(session?.playable);
    final changed = _updateAttachedSurfaceCallbacks(winning);
    if (session != null && changed) {
      await session.setSurface(winning);
    }
  }

  bool _updateAttachedSurfaceCallbacks(VideoSurfaceEntry? next) {
    final previous = _attachedSurfaceNotifier.value;
    final changed = previous?.surfaceId != next?.surfaceId ||
        previous?.configuration != next?.configuration;
    if (!changed) {
      return false;
    }
    if (previous != null && previous.surfaceId != next?.surfaceId) {
      previous.onAttachedChanged?.call(false);
    }
    _attachedSurfaceNotifier.value = next;
    if (next != null && previous?.surfaceId != next.surfaceId) {
      next.onAttachedChanged?.call(true);
    }
    return true;
  }
}
