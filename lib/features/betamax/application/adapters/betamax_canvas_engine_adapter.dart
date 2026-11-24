import 'dart:async';
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';

import '../../../canvas/application/canvas_playback_engine_adapter.dart';
import '../../../canvas/domain/models/canvas_metadata.dart';
import '../../data/manifest/spotify_manifest_client.dart';
import '../../data/manifest/spotify_manifest_parser.dart';
import '../../data/platform/betamax_platform_bridge.dart';
import '../../domain/models/betamax_config.dart';
import '../../domain/models/play_options.dart';
import '../../domain/models/playable.dart';
import '../../domain/models/video_surface_configuration.dart';
import '../../domain/models/video_surface_priority.dart';
import '../../domain/models/video_surface_scale_type.dart';
import '../player/betamax_player.dart';
import '../player/betamax_player_factory.dart';
import '../surface/video_surface_entry.dart';
import '../surface/video_surface_manager.dart';

/// Betamax-backed implementation of [CanvasPlaybackEngineAdapter] mirroring
/// Spotify's dedicated `"canvas-video"` Betamax player (`p199p/syc.java`).
///
/// Always configures:
/// - `featureOrigin = 'canvas-video'`,
/// - `muted = true` (isolated from the main audio pipeline),
/// - `repeatMode = BetamaxRepeatMode.all` (`wireValue == 2`) when looping,
/// - `isAudioOnlyAllowed = false` (Canvas never plays audio-only),
/// - surface configuration `VideoSurfaceConfiguration.nowPlayingViewVerticalPortrait`,
///   `VideoSurfaceScaleType.aspectFill`, and `VideoSurfacePriority.medium`.
final class BetamaxCanvasEngineAdapter implements CanvasPlaybackEngineAdapter {
  /// Creates a Canvas engine adapter backed by a dedicated [BetamaxPlayer] from
  /// [playerFactory].
  ///
  /// When [surfaceManager] is supplied (matching the manager bound to
  /// [playerFactory]), this adapter automatically registers and unregisters a
  /// Canvas-scoped [VideoSurfaceEntry] (`playablePredicate` matching
  /// [featureName]) so the Media3 surface stays attached during Canvas playback
  /// without stealing surfaces from non-Canvas playables.
  BetamaxCanvasEngineAdapter({
    required BetamaxPlayerFactory playerFactory,
    VideoSurfaceManager? surfaceManager,
    this.featureName = CanvasMetadata.featureIdentifier,
    String? slotId,
    bool useSimpleCache = true,
  }) : _surfaceManager = surfaceManager,
       _ownedSurfaceManager = null,
       _player = playerFactory.createPlayer(
         featureName: featureName,
         slotId: slotId,
         useSimpleCache: useSimpleCache,
         isAudioOnlyBufferProfile: false,
       ) {
    _surfaceId = 'canvas-surface-${_player.slotId}';
  }

  /// Creates an isolated Canvas engine adapter with its own dedicated
  /// [VideoSurfaceManager] and [BetamaxPlayerFactory] over [bridge].
  factory BetamaxCanvasEngineAdapter.isolated({
    required BetamaxPlatformBridge bridge,
    BetamaxConfig config = const BetamaxConfig(),
    SpotifyManifestClient? manifestClient,
    SpotifyManifestParser? manifestParser,
    int Function()? clockMs,
    String featureName = CanvasMetadata.featureIdentifier,
    String? slotId,
    bool useSimpleCache = true,
  }) {
    final dedicatedSurfaceManager = VideoSurfaceManager();
    final factory = BetamaxPlayerFactory(
      bridge: bridge,
      surfaceManager: dedicatedSurfaceManager,
      config: config,
      manifestClient: manifestClient,
      manifestParser: manifestParser,
      clockMs: clockMs,
    );
    return BetamaxCanvasEngineAdapter._withOwnedSurfaceManager(
      playerFactory: factory,
      ownedSurfaceManager: dedicatedSurfaceManager,
      featureName: featureName,
      slotId: slotId,
      useSimpleCache: useSimpleCache,
    );
  }

  BetamaxCanvasEngineAdapter._withOwnedSurfaceManager({
    required BetamaxPlayerFactory playerFactory,
    required VideoSurfaceManager ownedSurfaceManager,
    required this.featureName,
    String? slotId,
    required bool useSimpleCache,
  }) : _surfaceManager = ownedSurfaceManager,
       _ownedSurfaceManager = ownedSurfaceManager,
       _player = playerFactory.createPlayer(
         featureName: featureName,
         slotId: slotId,
         useSimpleCache: useSimpleCache,
         isAudioOnlyBufferProfile: false,
       ) {
    _surfaceId = 'canvas-surface-${_player.slotId}';
  }

  /// Exact Betamax feature identifier (`'canvas-video'`, `syc.java:398`).
  final String featureName;

  /// Surface configuration used by Canvas playback.
  static const VideoSurfaceConfiguration surfaceConfiguration =
      VideoSurfaceConfiguration.nowPlayingViewVerticalPortrait;

  /// Surface scale type used by Canvas playback (`q3h1.ASPECT_FILL`).
  static const VideoSurfaceScaleType surfaceScaleType =
      VideoSurfaceScaleType.aspectFill;

  /// Surface priority used by Canvas playback.
  static const VideoSurfacePriority surfacePriority =
      VideoSurfacePriority.medium;

  final VideoSurfaceManager? _surfaceManager;
  final VideoSurfaceManager? _ownedSurfaceManager;
  final BetamaxPlayer _player;
  String _surfaceId = '';
  bool _isSurfaceRegistered = false;
  bool _isDisposed = false;

  /// Exposes the underlying dedicated `"canvas-video"` [BetamaxPlayer].
  BetamaxPlayer get player => _player;

  /// Reactive decoded Canvas video dimensions for aspect-fill layout.
  ValueListenable<Size> get videoSizeListenable => _player.videoSizeListenable;

  /// Whether this adapter has been disposed.
  bool get isDisposed => _isDisposed;

  @override
  ValueListenable<int?> get textureIdListenable => _player.textureIdListenable;

  @override
  ValueListenable<bool> get hasFirstFrameListenable =>
      _player.hasRenderedFirstFrameListenable;

  @override
  Future<void> loadAndPlayCanvas({
    required String url,
    required int startPositionMs,
    required bool loop,
  }) async {
    if (_isDisposed) {
      throw StateError('BetamaxCanvasEngineAdapter has been disposed');
    }
    if (url.trim().isEmpty) {
      throw ArgumentError.value(url, 'url', 'Canvas URL must not be empty');
    }
    if (startPositionMs < 0) {
      throw ArgumentError.value(
        startPositionMs,
        'startPositionMs',
        'startPositionMs must be non-negative',
      );
    }

    _registerCanvasSurface();

    final playable = Playable.create(
      media: PlayableMedia(
        uri: url,
        isAudioOnlyAllowed: false,
        isRoyaltyMedia: false,
      ),
      featureOrigin: featureName,
    );

    final options = PlayOptions(
      startPositionMs: startPositionMs,
      autoPlay: true,
      keepScreenOn: false,
      muted: true,
      repeatMode: loop ? BetamaxRepeatMode.all : BetamaxRepeatMode.off,
    );

    await _player.play(playable, options);
  }

  @override
  Future<void> pause() async {
    if (_isDisposed) {
      return;
    }
    await _player.pause();
  }

  @override
  Future<void> resume() async {
    if (_isDisposed) {
      return;
    }
    _registerCanvasSurface();
    await _player.resume();
  }

  @override
  Future<void> stop() async {
    if (_isDisposed) {
      return;
    }
    _unregisterCanvasSurface();
    await _player.stop();
  }

  @override
  void dispose() {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    _unregisterCanvasSurface();
    final ownedManager = _ownedSurfaceManager;
    final disposeFuture = _player.dispose();
    if (ownedManager != null) {
      unawaited(disposeFuture.whenComplete(ownedManager.dispose));
    } else {
      unawaited(disposeFuture);
    }
  }

  void _registerCanvasSurface() {
    final manager = _surfaceManager;
    if (manager == null || _isSurfaceRegistered) {
      return;
    }
    _isSurfaceRegistered = true;
    manager.registerSurface(
      VideoSurfaceEntry(
        surfaceId: _surfaceId,
        configuration: surfaceConfiguration,
        priority: surfacePriority,
        scaleType: surfaceScaleType,
        isSurfaceValid: true,
        playablePredicate: (Playable playable) =>
            playable.featureOrigin == featureName,
      ),
    );
  }

  void _unregisterCanvasSurface() {
    final manager = _surfaceManager;
    if (manager == null || !_isSurfaceRegistered) {
      return;
    }
    _isSurfaceRegistered = false;
    manager.unregisterSurface(_surfaceId);
  }
}
