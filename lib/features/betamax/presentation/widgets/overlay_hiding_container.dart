import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/betamax_video_tokens.dart';

/// Imperative controller for [OverlayHidingContainer] mirroring
/// `OverlayHidingFrameLayout.java` (`show`, `hide`, `toggle`, `resetAutoHideTimer`).
final class OverlayHidingController extends ChangeNotifier {
  OverlayHidingController({bool initiallyVisible = true})
    : _isVisible = initiallyVisible;

  bool _isVisible;
  int _resetGeneration = 0;

  bool get isVisible => _isVisible;
  int get resetGeneration => _resetGeneration;

  void show() {
    _resetGeneration += 1;
    _isVisible = true;
    notifyListeners();
  }

  void hide() {
    if (!_isVisible) {
      return;
    }
    _isVisible = false;
    notifyListeners();
  }

  void toggle() {
    if (_isVisible) {
      hide();
    } else {
      show();
    }
  }

  /// Resets the `3500ms` auto-hide countdown when the overlay is visible.
  void resetAutoHideTimer() {
    if (!_isVisible) {
      return;
    }
    _resetGeneration += 1;
    notifyListeners();
  }
}

/// Auto-hiding video control overlay container mirroring Spotify's
/// `OverlayHidingFrameLayout.java` and `OverlayHidingGradientBackgroundView.java`.
///
/// Exact forensic timing parity:
/// - **`3500ms`** auto-hide timeout (`f4918t`), reset on every pointer touch.
/// - **`150ms`** control opacity fade (`f4917i`).
/// - **`20ms` fade-in / `200ms` fade-out** gradient scrim transition (`lines 193, 196`).
/// - Inhibits auto-hide whenever [inhibitAutoHide] (e.g. `isPaused || isScrubbing`) is `true`.
class OverlayHidingContainer extends StatefulWidget {
  const OverlayHidingContainer({
    required this.child,
    required this.overlay,
    this.controller,
    this.initiallyVisible = true,
    this.inhibitAutoHide = false,
    this.enableTapToToggle = true,
    this.autoHideDuration = BetamaxVideoTokens.overlayAutoHideDuration,
    this.controlsFadeDuration = BetamaxVideoTokens.overlayControlsFadeDuration,
    this.scrimFadeInDuration = BetamaxVideoTokens.overlayScrimFadeInDuration,
    this.scrimFadeOutDuration = BetamaxVideoTokens.overlayScrimFadeOutDuration,
    this.scrimGradient = BetamaxVideoTokens.overlayHidingGradient,
    this.onOverlayVisibilityChanged,
    super.key,
  });

  final Widget child;
  final Widget overlay;
  final OverlayHidingController? controller;
  final bool initiallyVisible;
  final bool inhibitAutoHide;
  final bool enableTapToToggle;
  final Duration autoHideDuration;
  final Duration controlsFadeDuration;
  final Duration scrimFadeInDuration;
  final Duration scrimFadeOutDuration;
  final Gradient scrimGradient;
  final ValueChanged<bool>? onOverlayVisibilityChanged;

  @override
  State<OverlayHidingContainer> createState() => _OverlayHidingContainerState();
}

class _OverlayHidingContainerState extends State<OverlayHidingContainer>
    with TickerProviderStateMixin {
  OverlayHidingController? _internalController;
  AnimationController? _controlsFadeController;
  AnimationController? _scrimFadeController;
  Timer? _autoHideTimer;
  bool _lastReportedVisibility = true;

  OverlayHidingController get _effectiveController {
    final external = widget.controller;
    if (external != null) {
      return external;
    }
    final existing = _internalController;
    if (existing != null) {
      return existing;
    }
    final created = OverlayHidingController(
      initiallyVisible: widget.initiallyVisible,
    );
    _internalController = created;
    return created;
  }

  @override
  void initState() {
    super.initState();
    final controller = _effectiveController;
    final initialValue = controller.isVisible ? 1.0 : 0.0;
    _lastReportedVisibility = controller.isVisible;

    _controlsFadeController = AnimationController(
      vsync: this,
      value: initialValue,
      duration: widget.controlsFadeDuration,
    );
    _scrimFadeController = AnimationController(
      vsync: this,
      value: initialValue,
      duration: widget.scrimFadeInDuration,
      reverseDuration: widget.scrimFadeOutDuration,
    );

    controller.addListener(_onControllerChanged);
    if (controller.isVisible) {
      _armAutoHideTimer();
    }
  }

  @override
  void didUpdateWidget(covariant OverlayHidingContainer oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (!identical(oldWidget.controller, widget.controller)) {
      final previous = oldWidget.controller ?? _internalController;
      previous?.removeListener(_onControllerChanged);
      if (widget.controller != null && _internalController != null) {
        _internalController?.dispose();
        _internalController = null;
      }
      _effectiveController.addListener(_onControllerChanged);
      _syncToVisibility(_effectiveController.isVisible);
    }

    if (oldWidget.controlsFadeDuration != widget.controlsFadeDuration) {
      _controlsFadeController?.duration = widget.controlsFadeDuration;
    }
    if (oldWidget.scrimFadeInDuration != widget.scrimFadeInDuration) {
      _scrimFadeController?.duration = widget.scrimFadeInDuration;
    }
    if (oldWidget.scrimFadeOutDuration != widget.scrimFadeOutDuration) {
      _scrimFadeController?.reverseDuration = widget.scrimFadeOutDuration;
    }

    if (oldWidget.inhibitAutoHide != widget.inhibitAutoHide) {
      if (widget.inhibitAutoHide) {
        _cancelAutoHideTimer();
      } else if (_effectiveController.isVisible) {
        _armAutoHideTimer();
      }
    }
  }

  @override
  void dispose() {
    _cancelAutoHideTimer();
    _effectiveController.removeListener(_onControllerChanged);
    _controlsFadeController?.dispose();
    _controlsFadeController = null;
    _scrimFadeController?.dispose();
    _scrimFadeController = null;
    _internalController?.dispose();
    _internalController = null;
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) {
      return;
    }
    _syncToVisibility(_effectiveController.isVisible);
  }

  void _syncToVisibility(bool visible) {
    final controlsController = _controlsFadeController;
    final scrimController = _scrimFadeController;

    if (visible) {
      if (controlsController != null) {
        unawaited(controlsController.forward());
      }
      if (scrimController != null) {
        unawaited(scrimController.forward());
      }
      _armAutoHideTimer();
    } else {
      _cancelAutoHideTimer();
      if (controlsController != null) {
        unawaited(controlsController.reverse());
      }
      if (scrimController != null) {
        unawaited(scrimController.reverse());
      }
    }

    if (_lastReportedVisibility != visible) {
      _lastReportedVisibility = visible;
      widget.onOverlayVisibilityChanged?.call(visible);
    }
    if (mounted) {
      setState(() {});
    }
  }

  void _armAutoHideTimer() {
    _cancelAutoHideTimer();
    if (widget.inhibitAutoHide || !_effectiveController.isVisible) {
      return;
    }
    _autoHideTimer = Timer(widget.autoHideDuration, () {
      _autoHideTimer = null;
      if (!mounted || widget.inhibitAutoHide) {
        return;
      }
      _effectiveController.hide();
    });
  }

  void _cancelAutoHideTimer() {
    _autoHideTimer?.cancel();
    _autoHideTimer = null;
  }

  void _handlePointerInteraction(PointerEvent _) {
    if (_effectiveController.isVisible) {
      _armAutoHideTimer();
    }
  }

  @override
  Widget build(BuildContext context) {
    final isVisible = _effectiveController.isVisible;
    final controlsAnimation = _controlsFadeController;
    final scrimAnimation = _scrimFadeController;

    Widget content = Stack(
      fit: StackFit.expand,
      children: <Widget>[
        widget.child,
        if (scrimAnimation != null)
          IgnorePointer(
            child: FadeTransition(
              opacity: scrimAnimation,
              child: DecoratedBox(
                key: const ValueKey<String>('overlay_hiding_scrim'),
                decoration: BoxDecoration(gradient: widget.scrimGradient),
              ),
            ),
          ),
        if (controlsAnimation != null)
          IgnorePointer(
            ignoring: !isVisible,
            child: FadeTransition(
              opacity: controlsAnimation,
              child: widget.overlay,
            ),
          ),
      ],
    );

    if (widget.enableTapToToggle) {
      content = GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: _effectiveController.toggle,
        child: content,
      );
    }

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _handlePointerInteraction,
      child: content,
    );
  }
}
