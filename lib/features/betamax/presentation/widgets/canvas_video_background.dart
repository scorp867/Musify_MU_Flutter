import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../../../canvas/application/canvas_playback_controller.dart';
import '../../../canvas/application/canvas_playback_state.dart';
import '../theme/betamax_video_tokens.dart';

/// Looping muted Spotify Canvas background mirroring `p199p/syc.java`,
/// `p199p/ucl1.java`, and `res/layout/canvas_video_content.xml`.
///
/// - Renders [coverArt] fallback beneath a muted `ASPECT_FILL` [Texture] driven
///   by [CanvasPlaybackController].
/// - Starts invisible (`opacity = 0.0`, wrapped in [IgnorePointer]) and fades
///   smoothly to `1.0` over Spotify's exact **`400ms`** upon first rendered frame.
/// - Integrates [VisibilityDetector] calling `controller.setVisible(...)` so
///   offscreen or scrolled-away Canvas items pause immediately.
/// - Enforces Vault privacy masking (`isVaultMasked`): suppresses video rendering
///   and shows [coverArt] only.
class CanvasVideoBackground extends StatefulWidget {
  const CanvasVideoBackground({
    required this.controller,
    required this.coverArt,
    this.videoSizeListenable,
    this.isVaultMasked = false,
    this.dimOverlayOpacity = 0.0,
    this.trackVisibility = true,
    this.visibilityKey,
    super.key,
  });

  final CanvasPlaybackController controller;
  final Widget coverArt;
  final ValueListenable<Size>? videoSizeListenable;
  final bool isVaultMasked;
  final double dimOverlayOpacity;
  final bool trackVisibility;
  final Key? visibilityKey;

  @override
  State<CanvasVideoBackground> createState() => _CanvasVideoBackgroundState();
}

class _CanvasVideoBackgroundState extends State<CanvasVideoBackground>
    with SingleTickerProviderStateMixin {
  static int _nextCanvasKeySeq = 0;

  AnimationController? _fadeController;
  Key _resolvedVisibilityKey = const ValueKey<String>('canvas_video_bg_0');
  int? _lastRevealedTextureId;

  @override
  void initState() {
    super.initState();
    _resolvedVisibilityKey = switch (widget.visibilityKey) {
      final key? => key,
      null => ValueKey<String>('canvas_video_bg_${++_nextCanvasKeySeq}'),
    };

    _fadeController = AnimationController(
      vsync: this,
      value: 0.0,
      duration: CanvasPlaybackController.firstFrameFadeDuration,
    );

    widget.controller.stateListenable.addListener(_onStateChanged);
    _reconcileVaultMask();
    _syncAnimationWithState(widget.controller.state);
  }

  @override
  void didUpdateWidget(covariant CanvasVideoBackground oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.stateListenable.removeListener(_onStateChanged);
      _lastRevealedTextureId = null;
      _fadeController?.value = 0.0;
      widget.controller.stateListenable.addListener(_onStateChanged);
      _reconcileVaultMask();
      _syncAnimationWithState(widget.controller.state);
      return;
    }

    if (oldWidget.isVaultMasked != widget.isVaultMasked) {
      _reconcileVaultMask();
      _syncAnimationWithState(widget.controller.state);
    }
  }

  @override
  void dispose() {
    widget.controller.stateListenable.removeListener(_onStateChanged);
    _fadeController?.dispose();
    _fadeController = null;
    super.dispose();
  }

  void _reconcileVaultMask() {
    if (widget.controller.isVaultMasked != widget.isVaultMasked) {
      unawaited(widget.controller.setVaultMasked(widget.isVaultMasked));
    }
  }

  void _onStateChanged() {
    if (!mounted) {
      return;
    }
    _syncAnimationWithState(widget.controller.state);
  }

  void _syncAnimationWithState(CanvasPlaybackState state) {
    final fade = _fadeController;
    if (fade == null) {
      return;
    }
    if (widget.isVaultMasked) {
      _lastRevealedTextureId = null;
      fade.value = 0.0;
      return;
    }

    switch (state) {
      case CanvasIdle() || CanvasLoading() || CanvasError():
        _lastRevealedTextureId = null;
        fade.value = 0.0;
      case CanvasReady(:final textureId, :final hasFirstFrame):
        if (!hasFirstFrame) {
          _lastRevealedTextureId = null;
          fade.value = 0.0;
        } else if (_lastRevealedTextureId != textureId) {
          _lastRevealedTextureId = textureId;
          unawaited(fade.forward(from: 0.0));
        } else if (fade.status == AnimationStatus.dismissed) {
          unawaited(fade.forward());
        }
      case CanvasPaused(:final textureId):
        if (textureId == null) {
          _lastRevealedTextureId = null;
          fade.value = 0.0;
        }
    }
  }

  void _handleVisibilityChanged(VisibilityInfo info) {
    if (!mounted) {
      return;
    }
    unawaited(widget.controller.setVisible(info.visibleFraction > 0.0));
  }

  @override
  Widget build(BuildContext context) {
    final content = Stack(
      fit: StackFit.expand,
      children: <Widget>[
        Positioned.fill(child: widget.coverArt),
        if (!widget.isVaultMasked)
          Positioned.fill(
            child: IgnorePointer(
              child: ValueListenableBuilder<CanvasPlaybackState>(
                valueListenable: widget.controller.stateListenable,
                builder: (
                  BuildContext context,
                  CanvasPlaybackState state,
                  Widget? _,
                ) {
                  return _buildVideoLayer(state);
                },
              ),
            ),
          ),
        if (widget.dimOverlayOpacity > 0.0)
          Positioned.fill(
            child: IgnorePointer(
              child: Opacity(
                opacity: widget.dimOverlayOpacity,
                child: const ColoredBox(color: BetamaxVideoTokens.videoBackdrop),
              ),
            ),
          ),
      ],
    );

    if (!widget.trackVisibility) {
      return content;
    }

    return VisibilityDetector(
      key: _resolvedVisibilityKey,
      onVisibilityChanged: _handleVisibilityChanged,
      child: content,
    );
  }

  Widget _buildVideoLayer(CanvasPlaybackState state) {
    final fade = _fadeController;
    if (fade == null) {
      return const SizedBox.shrink();
    }

    final int? textureId = switch (state) {
      CanvasIdle() => null,
      CanvasLoading() => null,
      CanvasError() => null,
      CanvasReady(:final textureId) => textureId,
      CanvasPaused(:final textureId) => textureId,
    };

    if (textureId == null) {
      return const SizedBox.shrink();
    }

    final textureWidget = Texture(
      key: ValueKey<String>('canvas_video_texture_$textureId'),
      textureId: textureId,
      filterQuality: FilterQuality.medium,
    );

    final sizeListenable = widget.videoSizeListenable;
    final fittedTexture = sizeListenable == null
        ? SizedBox.expand(child: textureWidget)
        : ValueListenableBuilder<Size>(
            valueListenable: sizeListenable,
            builder: (BuildContext context, Size videoSize, Widget? _) {
              if (videoSize.width <= 0.0 || videoSize.height <= 0.0) {
                return SizedBox.expand(child: textureWidget);
              }
              return ClipRect(
                child: FittedBox(
                  fit: BoxFit.cover,
                  alignment: Alignment.center,
                  child: SizedBox(
                    width: videoSize.width,
                    height: videoSize.height,
                    child: textureWidget,
                  ),
                ),
              );
            },
          );

    return FadeTransition(
      key: const ValueKey<String>('canvas_video_fade_transition'),
      opacity: fade,
      child: fittedTexture,
    );
  }
}
