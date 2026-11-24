import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/betamax_video_tokens.dart';

enum _SeekZone { left, center, right }

/// Rapid multi-tap left/right seek gesture layer mirroring Spotify's
/// `@id/multitap_seek_overlay` (`horizontal_video_content.xml`, `do50.java`).
///
/// - Rapid multi-taps in the left zone emit `-15s` (`-stepSeconds`) and accumulate
///   consecutively within `600ms` (`"-15s"`, `"-30s"`, `"-45s"`).
/// - Rapid multi-taps in the right zone emit `+15s` (`+stepSeconds`) and accumulate
///   consecutively within `600ms` (`"+15s"`, `"+30s"`, `"+45s"`).
/// - Single taps pass cleanly through to [onSingleTap] (e.g. toggling [OverlayHidingContainer]).
class MultitapSeekOverlay extends StatefulWidget {
  const MultitapSeekOverlay({
    required this.onSeekBySeconds,
    this.child,
    this.onSingleTap,
    this.stepSeconds = defaultStepSeconds,
    this.doubleTapWindow = defaultDoubleTapWindow,
    this.accumulationWindow =
        BetamaxVideoTokens.multitapSeekAccumulationWindow,
    this.edgeZoneFraction = defaultEdgeZoneFraction,
    this.enabled = true,
    super.key,
  });

  static const int defaultStepSeconds = 15;
  static const Duration defaultDoubleTapWindow = Duration(milliseconds: 250);
  static const double defaultEdgeZoneFraction = 0.4;

  final Widget? child;
  final ValueChanged<int> onSeekBySeconds;
  final VoidCallback? onSingleTap;
  final int stepSeconds;
  final Duration doubleTapWindow;
  final Duration accumulationWindow;
  final double edgeZoneFraction;
  final bool enabled;

  @override
  State<MultitapSeekOverlay> createState() => _MultitapSeekOverlayState();
}

class _MultitapSeekOverlayState extends State<MultitapSeekOverlay>
    with SingleTickerProviderStateMixin {
  AnimationController? _rippleController;
  Timer? _singleTapTimer;
  Timer? _accumulationTimer;

  _SeekZone? _pendingTapZone;
  _SeekZone? _activeSeekZone;
  int _accumulatedSeconds = 0;

  @override
  void initState() {
    super.initState();
    _rippleController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
      reverseDuration: const Duration(milliseconds: 220),
    );
  }

  @override
  void dispose() {
    _cancelSingleTapTimer();
    _cancelAccumulationTimer();
    _rippleController?.dispose();
    _rippleController = null;
    super.dispose();
  }

  void _cancelSingleTapTimer() {
    _singleTapTimer?.cancel();
    _singleTapTimer = null;
  }

  void _cancelAccumulationTimer() {
    _accumulationTimer?.cancel();
    _accumulationTimer = null;
  }

  _SeekZone _resolveZone(double dx, double width) {
    if (width <= 0.0) {
      return _SeekZone.center;
    }
    final fraction = dx / width;
    if (fraction < widget.edgeZoneFraction) {
      return _SeekZone.left;
    }
    if (fraction > (1.0 - widget.edgeZoneFraction)) {
      return _SeekZone.right;
    }
    return _SeekZone.center;
  }

  void _handleTapUp(TapUpDetails details, double width) {
    if (!widget.enabled) {
      widget.onSingleTap?.call();
      return;
    }

    final zone = _resolveZone(details.localPosition.dx, width);
    if (zone == _SeekZone.center) {
      _cancelSingleTapTimer();
      _pendingTapZone = null;
      widget.onSingleTap?.call();
      return;
    }

    // Continuing an active multi-tap seek burst on the same side.
    if (_activeSeekZone == zone) {
      _triggerSeekBurst(zone: zone, resetAccumulation: false);
      return;
    }

    // Second tap within the double-tap window on the same side initiates a seek burst.
    if (_singleTapTimer != null && _pendingTapZone == zone) {
      _cancelSingleTapTimer();
      _pendingTapZone = null;
      _triggerSeekBurst(zone: zone, resetAccumulation: true);
      return;
    }

    // First tap on left/right: defer single-tap callback until double-tap window expires.
    _cancelSingleTapTimer();
    _pendingTapZone = zone;
    _singleTapTimer = Timer(widget.doubleTapWindow, () {
      _singleTapTimer = null;
      _pendingTapZone = null;
      if (mounted) {
        widget.onSingleTap?.call();
      }
    });
  }

  void _triggerSeekBurst({
    required _SeekZone zone,
    required bool resetAccumulation,
  }) {
    final delta = zone == _SeekZone.left
        ? -widget.stepSeconds
        : widget.stepSeconds;
    final nextAccumulated = resetAccumulation
        ? widget.stepSeconds
        : _accumulatedSeconds + widget.stepSeconds;

    setState(() {
      _activeSeekZone = zone;
      _accumulatedSeconds = nextAccumulated;
    });

    if (_rippleController case final controller?) {
      unawaited(controller.forward(from: resetAccumulation ? 0.0 : 0.4));
    }

    _cancelAccumulationTimer();
    _accumulationTimer = Timer(widget.accumulationWindow, () {
      _accumulationTimer = null;
      if (!mounted) {
        return;
      }
      if (_rippleController case final controller?) {
        unawaited(
          controller.reverse().whenComplete(() {
            if (mounted && _accumulationTimer == null) {
              setState(() {
                _activeSeekZone = null;
                _accumulatedSeconds = 0;
              });
            }
          }),
        );
      } else {
        setState(() {
          _activeSeekZone = null;
          _accumulatedSeconds = 0;
        });
      }
    });

    widget.onSeekBySeconds(delta);
  }

  @override
  Widget build(BuildContext context) {
    final activeZone = _activeSeekZone;
    final rippleAnimation = _rippleController;

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final width = constraints.maxWidth;
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTapUp: (TapUpDetails details) => _handleTapUp(details, width),
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              ?widget.child,
              if (activeZone != null &&
                  _accumulatedSeconds > 0 &&
                  rippleAnimation != null)
                IgnorePointer(
                  child: FadeTransition(
                    opacity: rippleAnimation,
                    child: _SeekFeedbackRipple(
                      isLeft: activeZone == _SeekZone.left,
                      accumulatedSeconds: _accumulatedSeconds,
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _SeekFeedbackRipple extends StatelessWidget {
  const _SeekFeedbackRipple({
    required this.isLeft,
    required this.accumulatedSeconds,
  });

  final bool isLeft;
  final int accumulatedSeconds;

  @override
  Widget build(BuildContext context) {
    final label = isLeft
        ? '-${accumulatedSeconds}s'
        : '+${accumulatedSeconds}s';
    final icon = isLeft
        ? Icons.fast_rewind_rounded
        : Icons.fast_forward_rounded;

    return Align(
      alignment: isLeft ? Alignment.centerLeft : Alignment.centerRight,
      child: FractionallySizedBox(
        widthFactor: 0.42,
        heightFactor: 1.0,
        child: DecoratedBox(
          key: ValueKey<String>(
            isLeft ? 'multitap_seek_ripple_left' : 'multitap_seek_ripple_right',
          ),
          decoration: BoxDecoration(
            color: BetamaxVideoTokens.black40,
            borderRadius: isLeft
                ? const BorderRadius.horizontal(right: Radius.circular(120.0))
                : const BorderRadius.horizontal(left: Radius.circular(120.0)),
          ),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  icon,
                  size: 32.0,
                  color: BetamaxVideoTokens.textPrimary,
                ),
                const SizedBox(height: 6.0),
                Text(
                  label,
                  style: BetamaxVideoTokens.bodySmallBold.copyWith(
                    fontSize: 15.0,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
