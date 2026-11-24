import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../../application/player/betamax_player.dart';
import '../../application/surface/video_surface_entry.dart';
import '../../application/surface/video_surface_manager.dart';
import '../../domain/models/subtitle_cue.dart';
import '../../domain/models/video_surface_configuration.dart';
import '../../domain/models/video_surface_priority.dart';
import '../../domain/models/video_surface_scale_type.dart';
import '../theme/betamax_video_tokens.dart';
import 'subtitle_overlay.dart';

/// Live video rendering surface mirroring `com/spotify/betamax/player/VideoSurfaceView.java`.
///
/// Automatically registers and unregisters a [VideoSurfaceEntry] with [VideoSurfaceManager]
/// on mount, unmount, Vault privacy masking (`isVaultMasked`), and viewport visibility
/// changes via [VisibilityDetector]. Fits the Flutter [Texture] strictly per
/// [VideoSurfaceScaleType], displays Spotify's exact `800ms` delayed buffering throbber,
/// and renders [SubtitleOverlay] only when `configuration.supportsSubtitles == true`.
class VideoSurfaceView extends StatefulWidget {
  const VideoSurfaceView({
    required this.player,
    required this.surfaceManager,
    required this.configuration,
    this.priority = VideoSurfacePriority.medium,
    this.scaleType = VideoSurfaceScaleType.aspectFit,
    this.isVaultMasked = false,
    this.placeholder,
    this.playablePredicate,
    this.onFirstFrameRendered,
    this.surfaceId,
    this.throbberDelay = BetamaxVideoTokens.throbberDelay,
    this.backgroundColor = BetamaxVideoTokens.videoBackdrop,
    this.trackVisibility = true,
    super.key,
  });

  final BetamaxPlayer player;
  final VideoSurfaceManager surfaceManager;
  final VideoSurfaceConfiguration configuration;
  final VideoSurfacePriority priority;
  final VideoSurfaceScaleType scaleType;
  final bool isVaultMasked;
  final Widget? placeholder;
  final PlayablePredicate? playablePredicate;
  final VoidCallback? onFirstFrameRendered;
  final String? surfaceId;
  final Duration throbberDelay;
  final Color backgroundColor;
  final bool trackVisibility;

  @override
  State<VideoSurfaceView> createState() => _VideoSurfaceViewState();
}

class _VideoSurfaceViewState extends State<VideoSurfaceView> {
  static int _nextSurfaceSequence = 0;

  String _surfaceId = '';
  bool _isRegistered = false;
  bool _isDisposed = false;
  bool _isViewportVisible = true;
  bool _showThrobber = false;
  bool _firstFrameNotifiedForCycle = false;
  Timer? _throbberTimer;

  @override
  void initState() {
    super.initState();
    _surfaceId = switch (widget.surfaceId) {
      final explicitId? when explicitId.isNotEmpty => explicitId,
      _ =>
        'betamax-surface-${widget.configuration.identifier}-${++_nextSurfaceSequence}',
    };
    _attachPlayerListeners(widget.player);
    _reconcileRegistration();
    _reconcileBufferingThrobber();
    _checkFirstFrameSignal();
  }

  @override
  void didUpdateWidget(covariant VideoSurfaceView oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (!identical(oldWidget.player, widget.player)) {
      _detachPlayerListeners(oldWidget.player);
      _firstFrameNotifiedForCycle = false;
      _attachPlayerListeners(widget.player);
      _reconcileBufferingThrobber();
      _checkFirstFrameSignal();
    }

    final managerChanged = !identical(
      oldWidget.surfaceManager,
      widget.surfaceManager,
    );
    if (managerChanged && _isRegistered) {
      final oldManager = oldWidget.surfaceManager;
      final id = _surfaceId;
      _isRegistered = false;
      _runSurfaceMutation(() {
        oldManager.unregisterSurface(id);
      });
    }

    if (widget.isVaultMasked) {
      _cancelThrobber();
      _unregisterSurface();
      return;
    }

    if (!_isViewportVisible) {
      _unregisterSurface();
      return;
    }

    if (!_isRegistered || managerChanged) {
      _registerSurface();
      return;
    }

    final configOrScaleChanged =
        oldWidget.configuration != widget.configuration ||
        oldWidget.scaleType != widget.scaleType;
    if (configOrScaleChanged) {
      _registerSurface();
      return;
    }

    if (oldWidget.priority != widget.priority) {
      final nextPriority = widget.priority;
      final manager = widget.surfaceManager;
      final id = _surfaceId;
      _runSurfaceMutation(() {
        if (!_isDisposed && _isRegistered && identical(manager, widget.surfaceManager)) {
          manager.updateSurfacePriority(id, priority: nextPriority);
        }
      });
    }
    if (oldWidget.playablePredicate != widget.playablePredicate) {
      final nextPredicate = widget.playablePredicate;
      final manager = widget.surfaceManager;
      final id = _surfaceId;
      _runSurfaceMutation(() {
        if (!_isDisposed && _isRegistered && identical(manager, widget.surfaceManager)) {
          manager.updateSurfacePredicate(id, playablePredicate: nextPredicate);
        }
      });
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    _cancelThrobber();
    _detachPlayerListeners(widget.player);
    final wasRegistered = _isRegistered;
    _isRegistered = false;
    if (wasRegistered) {
      final manager = widget.surfaceManager;
      final id = _surfaceId;
      _runSurfaceMutation(() {
        manager.unregisterSurface(id);
      });
    }
    super.dispose();
  }

  void _runSurfaceMutation(VoidCallback action) {
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.idle ||
        phase == SchedulerPhase.postFrameCallbacks) {
      action();
      return;
    }
    SchedulerBinding.instance.addPostFrameCallback((Duration _) {
      action();
    });
  }

  void _attachPlayerListeners(BetamaxPlayer player) {
    player.isBufferingListenable.addListener(_reconcileBufferingThrobber);
    player.hasRenderedFirstFrameListenable.addListener(_checkFirstFrameSignal);
  }

  void _detachPlayerListeners(BetamaxPlayer player) {
    player.isBufferingListenable.removeListener(_reconcileBufferingThrobber);
    player.hasRenderedFirstFrameListenable.removeListener(
      _checkFirstFrameSignal,
    );
  }

  void _reconcileRegistration() {
    if (widget.isVaultMasked || !_isViewportVisible) {
      _unregisterSurface();
      return;
    }
    _registerSurface();
  }

  void _registerSurface() {
    _isRegistered = true;
    final manager = widget.surfaceManager;
    final entry = VideoSurfaceEntry(
      surfaceId: _surfaceId,
      configuration: widget.configuration,
      priority: widget.priority,
      scaleType: widget.scaleType,
      isSurfaceValid: true,
      playablePredicate: widget.playablePredicate,
    );
    _runSurfaceMutation(() {
      if (_isDisposed || !mounted || !_isRegistered) {
        return;
      }
      if (widget.isVaultMasked || !_isViewportVisible) {
        return;
      }
      if (!identical(manager, widget.surfaceManager)) {
        return;
      }
      manager.registerSurface(entry);
    });
  }

  void _unregisterSurface() {
    if (!_isRegistered) {
      return;
    }
    _isRegistered = false;
    final manager = widget.surfaceManager;
    final id = _surfaceId;
    _runSurfaceMutation(() {
      if (_isRegistered && !_isDisposed && identical(manager, widget.surfaceManager)) {
        return;
      }
      manager.unregisterSurface(id);
    });
  }

  void _handleVisibilityChanged(VisibilityInfo info) {
    if (!mounted) {
      return;
    }
    final nextVisible = info.visibleFraction > 0.0;
    if (_isViewportVisible == nextVisible) {
      return;
    }
    _isViewportVisible = nextVisible;
    _reconcileRegistration();
  }

  void _reconcileBufferingThrobber() {
    if (!mounted) {
      return;
    }
    final isBuffering = widget.player.isBufferingListenable.value;
    if (!isBuffering || widget.isVaultMasked) {
      _cancelThrobber();
      return;
    }
    if (_showThrobber || _throbberTimer != null) {
      return;
    }
    if (widget.throbberDelay <= Duration.zero) {
      setState(() {
        _showThrobber = true;
      });
      return;
    }
    _throbberTimer = Timer(widget.throbberDelay, () {
      _throbberTimer = null;
      if (!mounted) {
        return;
      }
      if (widget.player.isBufferingListenable.value && !widget.isVaultMasked) {
        setState(() {
          _showThrobber = true;
        });
      }
    });
  }

  void _cancelThrobber() {
    _throbberTimer?.cancel();
    _throbberTimer = null;
    if (_showThrobber && mounted) {
      setState(() {
        _showThrobber = false;
      });
    } else {
      _showThrobber = false;
    }
  }

  void _checkFirstFrameSignal() {
    if (!mounted) {
      return;
    }
    final hasFirstFrame = widget.player.hasRenderedFirstFrameListenable.value;
    if (!hasFirstFrame) {
      _firstFrameNotifiedForCycle = false;
      return;
    }
    if (!widget.player.isBufferingListenable.value) {
      _cancelThrobber();
    }
    if (!_firstFrameNotifiedForCycle && !widget.isVaultMasked) {
      _firstFrameNotifiedForCycle = true;
      widget.onFirstFrameRendered?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final content = widget.isVaultMasked
        ? _buildPlaceholder()
        : _buildLiveVideoStack();

    if (!widget.trackVisibility) {
      return content;
    }

    return VisibilityDetector(
      key: ValueKey<String>('betamax_video_surface_$_surfaceId'),
      onVisibilityChanged: _handleVisibilityChanged,
      child: content,
    );
  }

  Widget _buildPlaceholder() {
    final custom = widget.placeholder;
    if (custom != null) {
      return custom;
    }
    return ColoredBox(color: widget.backgroundColor);
  }

  Widget _buildLiveVideoStack() {
    return ColoredBox(
      color: widget.backgroundColor,
      child: ValueListenableBuilder<VideoSurfaceEntry?>(
        valueListenable: widget.player.attachedSurfaceListenable,
        builder: (
          BuildContext context,
          VideoSurfaceEntry? attachedSurface,
          Widget? _,
        ) {
          final isAttachedToThis =
              attachedSurface != null &&
              attachedSurface.surfaceId == _surfaceId;

          return Stack(
            fit: StackFit.expand,
            children: <Widget>[
              _buildTextureLayer(isAttachedToThis: isAttachedToThis),
              if (widget.configuration.supportsSubtitles && isAttachedToThis)
                ValueListenableBuilder<List<SubtitleCue>>(
                  valueListenable: widget.player.subtitleCuesListenable,
                  builder: (
                    BuildContext context,
                    List<SubtitleCue> cues,
                    Widget? _,
                  ) {
                    return SubtitleOverlay(cues: cues);
                  },
                ),
              if (_showThrobber && isAttachedToThis)
                const Center(
                  key: ValueKey<String>('video_surface_buffering_throbber'),
                  child: SizedBox(
                    width: 36.0,
                    height: 36.0,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      color: BetamaxVideoTokens.textPrimary,
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildTextureLayer({required bool isAttachedToThis}) {
    if (!isAttachedToThis) {
      return _buildPlaceholder();
    }

    return ValueListenableBuilder<int?>(
      valueListenable: widget.player.textureIdListenable,
      builder: (BuildContext context, int? textureId, Widget? _) {
        if (textureId == null) {
          return _buildPlaceholder();
        }
        return ValueListenableBuilder<Size>(
          valueListenable: widget.player.videoSizeListenable,
          builder: (BuildContext context, Size videoSize, Widget? _) {
            final texture = Texture(
              key: ValueKey<String>('betamax_texture_$textureId'),
              textureId: textureId,
              filterQuality: FilterQuality.medium,
            );
            return _fitTexture(texture: texture, videoSize: videoSize);
          },
        );
      },
    );
  }

  Widget _fitTexture({required Widget texture, required Size videoSize}) {
    final hasKnownSize = videoSize.width > 0.0 && videoSize.height > 0.0;
    if (!hasKnownSize) {
      return SizedBox.expand(child: texture);
    }

    final sizedTexture = SizedBox(
      width: videoSize.width,
      height: videoSize.height,
      child: texture,
    );

    return switch (widget.scaleType) {
      VideoSurfaceScaleType.aspectFit => FittedBox(
        fit: BoxFit.contain,
        alignment: Alignment.center,
        child: sizedTexture,
      ),
      VideoSurfaceScaleType.aspectFill => ClipRect(
        child: FittedBox(
          fit: BoxFit.cover,
          alignment: Alignment.center,
          child: sizedTexture,
        ),
      ),
      VideoSurfaceScaleType.aspectFillDisplayAr => ClipRect(
        child: FittedBox(
          fit: BoxFit.cover,
          alignment: Alignment.center,
          child: sizedTexture,
        ),
      ),
      VideoSurfaceScaleType.stretch => FittedBox(
        fit: BoxFit.fill,
        alignment: Alignment.center,
        child: sizedTexture,
      ),
    };
  }
}
