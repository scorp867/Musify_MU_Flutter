import 'package:flutter/material.dart';

/// Full-screen account switching transition view matching Spotify Android's
/// `AccountSwitcherActivity` and `ThreeDotsLoaderView` (`dot_animation.json`,
/// `wra1.java:101-102`).
///
/// Renders a `#121212` screen with a centered `96.0 x 96.0dp` 3-dots animated
/// loader painted directly on the GPU canvas without per-frame widget rebuilds.
class AccountSwitcherOverlay extends StatefulWidget {
  const AccountSwitcherOverlay({super.key});

  @override
  State<AccountSwitcherOverlay> createState() => _AccountSwitcherOverlayState();
}

class _AccountSwitcherOverlayState extends State<AccountSwitcherOverlay>
    with SingleTickerProviderStateMixin {
  static const Duration _cycleDuration = Duration(milliseconds: 1500);

  AnimationController? _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: _cycleDuration,
    )..repeat();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    if (_controller case final controller?) {
      if (disableAnimations && controller.isAnimating) {
        controller.stop();
        controller.value = 0.0;
      } else if (!disableAnimations && !controller.isAnimating) {
        controller.repeat();
      }
    }
  }

  @override
  void dispose() {
    if (_controller case final controller?) {
      controller.dispose();
      _controller = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (controller == null) {
      throw StateError(
        'AccountSwitcherOverlay AnimationController was not initialized',
      );
    }

    return Semantics(
      label: 'Switching account',
      liveRegion: true,
      child: AbsorbPointer(
        child: ColoredBox(
          color: const Color(0xFF121212),
          child: Center(
            child: RepaintBoundary(
              child: SizedBox.square(
                dimension: 96.0,
                child: CustomPaint(
                  painter: _ThreeDotsLoaderPainter(progress: controller),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Custom painter matching Spotify's `dot_animation.json` (`840x840` -> `96dp`,
/// scale `0.114286 dp/unit`):
/// - 3 solid `#FFFFFFFF` circles at `y = 48.09dp` and `x = 29.58, 48.05, 66.52dp`.
/// - Resting diameter `9.6dp` (`r = 4.8dp`); peak pulse scale `1.8x` (`17.28dp`).
/// - Cycle `1500ms`: each dot scales up over `150ms` with `Cubic(0.167, 0.167, 0.667, 1.0)`
///   and down over `250ms` with `Cubic(0.333, 0.0, 0.833, 0.833)`, staggered `+200ms`
///   at `600ms`, `800ms`, and `1000ms`.
class _ThreeDotsLoaderPainter extends CustomPainter {
  static const double _designCanvasSize = 96.0;
  static const double _baseRadius = 4.8;
  static const double _peakScale = 1.8;
  static const double _dotCenterY = 48.09;
  static const List<double> _dotCentersX = <double>[29.58, 48.05, 66.52];

  static const double _totalCycleMs = 1500.0;
  static const double _scaleUpDurationMs = 150.0;
  static const double _scaleDownDurationMs = 250.0;
  static const List<double> _dotStartOffsetsMs = <double>[600.0, 800.0, 1000.0];

  static const Curve _scaleUpCurve = Cubic(0.167, 0.167, 0.667, 1.0);
  static const Curve _scaleDownCurve = Cubic(0.333, 0.0, 0.833, 0.833);

  final Animation<double> progress;
  final Paint _dotPaint = Paint()
    ..color = const Color(0xFFFFFFFF)
    ..style = PaintingStyle.fill
    ..isAntiAlias = true;

  _ThreeDotsLoaderPainter({required this.progress}) : super(repaint: progress);

  double _computeDotScale(double elapsedMs, double startMs) {
    final peakMs = startMs + _scaleUpDurationMs;
    final endMs = peakMs + _scaleDownDurationMs;

    if (elapsedMs < startMs || elapsedMs >= endMs) {
      return 1.0;
    }

    if (elapsedMs < peakMs) {
      final t = (elapsedMs - startMs) / _scaleUpDurationMs;
      final curved = _scaleUpCurve.transform(t);
      return 1.0 + (_peakScale - 1.0) * curved;
    }

    final t = (elapsedMs - peakMs) / _scaleDownDurationMs;
    final curved = _scaleDownCurve.transform(t);
    return _peakScale - (_peakScale - 1.0) * curved;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final scaleFactor = size.shortestSide / _designCanvasSize;
    final elapsedMs = progress.value * _totalCycleMs;
    final centerY = _dotCenterY * scaleFactor;

    for (int i = 0; i < _dotCentersX.length; i++) {
      final dotScale = _computeDotScale(elapsedMs, _dotStartOffsetsMs[i]);
      final radius = _baseRadius * dotScale * scaleFactor;
      final centerX = _dotCentersX[i] * scaleFactor;
      canvas.drawCircle(Offset(centerX, centerY), radius, _dotPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _ThreeDotsLoaderPainter oldDelegate) =>
      oldDelegate.progress != progress;
}
