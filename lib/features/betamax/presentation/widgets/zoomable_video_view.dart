import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Imperative controller for [ZoomableVideoView] mirroring `ZoomableView.java`.
final class ZoomableVideoController extends ChangeNotifier {
  double _scale = ZoomableVideoView.defaultMinScale;
  Offset _translation = Offset.zero;

  double get scale => _scale;
  Offset get translation => _translation;
  bool get isZoomed => _scale > ZoomableVideoView.defaultMinScale + 0.001;

  /// Updates scale and bounded translation, notifying listeners only when changed.
  void updateTransform({
    required double scale,
    required Offset translation,
    required Size viewportSize,
    double minScale = ZoomableVideoView.defaultMinScale,
    double maxScale = ZoomableVideoView.defaultMaxScale,
  }) {
    final boundedScale = math.max(minScale, math.min(scale, maxScale));
    final boundedTranslation = boundTranslation(
      translation: translation,
      scale: boundedScale,
      viewportSize: viewportSize,
      minScale: minScale,
    );
    if (_scale == boundedScale && _translation == boundedTranslation) {
      return;
    }
    _scale = boundedScale;
    _translation = boundedTranslation;
    notifyListeners();
  }

  /// Resets zoom and pan back to `1.0x` centered (`ZoomableView.reset`).
  void reset() {
    if (_scale == ZoomableVideoView.defaultMinScale &&
        _translation == Offset.zero) {
      return;
    }
    _scale = ZoomableVideoView.defaultMinScale;
    _translation = Offset.zero;
    notifyListeners();
  }

  /// Bounds `(translationX, translationY)` within scaled viewport dimensions
  /// matching `ZoomableView.m16086z` so the video can never be panned offscreen.
  static Offset boundTranslation({
    required Offset translation,
    required double scale,
    required Size viewportSize,
    double minScale = ZoomableVideoView.defaultMinScale,
  }) {
    if (scale <= minScale ||
        viewportSize.width <= 0.0 ||
        viewportSize.height <= 0.0) {
      return Offset.zero;
    }
    final maxTx = (viewportSize.width * (scale - 1.0)) / 2.0;
    final maxTy = (viewportSize.height * (scale - 1.0)) / 2.0;
    final tx = math.max(-maxTx, math.min(translation.dx, maxTx));
    final ty = math.max(-maxTy, math.min(translation.dy, maxTy));
    return Offset(tx, ty);
  }
}

/// Pinch-to-zoom (`[1.0, 5.0]`) and viewport-bounded pan container mirroring
/// Spotify's `ZoomableView.java`, `p199p/vwj1.java`, and `p199p/p52.java`.
class ZoomableVideoView extends StatefulWidget {
  const ZoomableVideoView({
    required this.child,
    this.controller,
    this.minScale = defaultMinScale,
    this.maxScale = defaultMaxScale,
    this.enabled = true,
    this.enableDoubleTapReset = true,
    this.onZoomChanged,
    super.key,
  });

  /// Exact Spotify `vwj1.java:27` lower scale bound (`1.0f`).
  static const double defaultMinScale = 1.0;

  /// Exact Spotify `vwj1.java:27` upper scale bound (`5.0f`).
  static const double defaultMaxScale = 5.0;

  final Widget child;
  final ZoomableVideoController? controller;
  final double minScale;
  final double maxScale;
  final bool enabled;
  final bool enableDoubleTapReset;
  final ValueChanged<double>? onZoomChanged;

  @override
  State<ZoomableVideoView> createState() => _ZoomableVideoViewState();
}

class _ZoomableVideoViewState extends State<ZoomableVideoView> {
  ZoomableVideoController? _internalController;
  double _gestureStartScale = ZoomableVideoView.defaultMinScale;
  Offset _gestureStartTranslation = Offset.zero;
  Offset _gestureStartFocalPoint = Offset.zero;
  Size _viewportSize = Size.zero;

  ZoomableVideoController get _effectiveController {
    final external = widget.controller;
    if (external != null) {
      return external;
    }
    final existing = _internalController;
    if (existing != null) {
      return existing;
    }
    final created = ZoomableVideoController();
    _internalController = created;
    return created;
  }

  @override
  void initState() {
    super.initState();
    _effectiveController.addListener(_onControllerChanged);
  }

  @override
  void didUpdateWidget(covariant ZoomableVideoView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      final oldController = oldWidget.controller ?? _internalController;
      oldController?.removeListener(_onControllerChanged);
      if (widget.controller != null && _internalController != null) {
        _internalController?.dispose();
        _internalController = null;
      }
      _effectiveController.addListener(_onControllerChanged);
    }
    if (!widget.enabled && _effectiveController.isZoomed) {
      _effectiveController.reset();
    }
  }

  @override
  void dispose() {
    _effectiveController.removeListener(_onControllerChanged);
    _internalController?.dispose();
    _internalController = null;
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) {
      return;
    }
    widget.onZoomChanged?.call(_effectiveController.scale);
    setState(() {});
  }

  void _handleScaleStart(ScaleStartDetails details) {
    if (!widget.enabled) {
      return;
    }
    final controller = _effectiveController;
    _gestureStartScale = controller.scale;
    _gestureStartTranslation = controller.translation;
    _gestureStartFocalPoint = details.localFocalPoint;
  }

  void _handleScaleUpdate(ScaleUpdateDetails details) {
    if (!widget.enabled) {
      return;
    }
    final controller = _effectiveController;
    final rawScale = _gestureStartScale * details.scale;
    final nextScale = math.max(
      widget.minScale,
      math.min(rawScale, widget.maxScale),
    );
    final focalDelta = details.localFocalPoint - _gestureStartFocalPoint;
    final rawTranslation = _gestureStartTranslation + focalDelta;

    controller.updateTransform(
      scale: nextScale,
      translation: rawTranslation,
      viewportSize: _viewportSize,
      minScale: widget.minScale,
      maxScale: widget.maxScale,
    );
  }

  void _handleDoubleTap() {
    if (!widget.enabled || !widget.enableDoubleTapReset) {
      return;
    }
    _effectiveController.reset();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _effectiveController;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        _viewportSize = constraints.biggest;
        final boundedTranslation = ZoomableVideoController.boundTranslation(
          translation: controller.translation,
          scale: controller.scale,
          viewportSize: _viewportSize,
          minScale: widget.minScale,
        );

        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onScaleStart: widget.enabled ? _handleScaleStart : null,
          onScaleUpdate: widget.enabled ? _handleScaleUpdate : null,
          onDoubleTap:
              (widget.enabled && widget.enableDoubleTapReset)
                  ? _handleDoubleTap
                  : null,
          child: ClipRect(
            child: Transform.translate(
              offset: boundedTranslation,
              child: Transform.scale(
                scale: controller.scale,
                alignment: Alignment.center,
                child: widget.child,
              ),
            ),
          ),
        );
      },
    );
  }
}
