import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../application/player/betamax_player.dart';
import '../../application/surface/video_surface_manager.dart';
import '../../data/platform/betamax_pip_bridge.dart';
import '../../domain/models/video_surface_configuration.dart';
import '../../domain/models/video_surface_priority.dart';
import '../../domain/models/video_surface_scale_type.dart';
import '../theme/betamax_video_tokens.dart';
import 'video_surface_view.dart';

/// Reactive controller adapting [BetamaxPipBridge.events] into a
/// [ValueListenable<bool>] (`isInPipListenable`) and [remoteActionStream].
final class BetamaxPipStateController {
  BetamaxPipStateController({
    required BetamaxPipBridge bridge,
    bool initialIsInPip = false,
  }) : _isInPipNotifier = ValueNotifier<bool>(initialIsInPip) {
    _subscription = bridge.events.listen(_onPipEvent);
  }

  final ValueNotifier<bool> _isInPipNotifier;
  final StreamController<PipRemoteAction> _remoteActionController =
      StreamController<PipRemoteAction>.broadcast();
  StreamSubscription<BetamaxPipEvent>? _subscription;
  bool _isDisposed = false;

  ValueListenable<bool> get isInPipListenable => _isInPipNotifier;
  bool get isInPip => _isInPipNotifier.value;
  Stream<PipRemoteAction> get remoteActionStream =>
      _remoteActionController.stream;

  void _onPipEvent(BetamaxPipEvent event) {
    if (_isDisposed) {
      return;
    }
    switch (event) {
      case PipModeChangedEvent(:final isInPip):
        if (_isInPipNotifier.value != isInPip) {
          _isInPipNotifier.value = isInPip;
        }
      case PipRemoteActionEvent(:final action):
        if (!_remoteActionController.isClosed) {
          _remoteActionController.add(action);
        }
    }
  }

  void dispose() {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    final sub = _subscription;
    _subscription = null;
    if (sub != null) {
      unawaited(sub.cancel());
    }
    _isInPipNotifier.dispose();
    if (!_remoteActionController.isClosed) {
      unawaited(_remoteActionController.close());
    }
  }
}

/// Picture-in-Picture full-bounds video surface mirroring Spotify's
/// `PipFragment` (`p199p/u8r0.java`) and `res/layout/fragment_pip.xml`.
///
/// Observes either [isInPipListenable] or [pipBridge] events; when in PiP mode,
/// renders a full-bounds `#FF000000` surface with:
/// - `VideoSurfaceView(configuration: pictureInPicture, priority: high, scaleType: aspectFit)`
///   (subtitles suppressed via `pictureInPicture.supportsSubtitles == false`), and
/// - optional `Ad` badge (`#FF000000`, `6dp` corner radius, `12dp` bottom-start
///   margin) when [isAdvertisement] is `true`.
class PipVideoOverlay extends StatefulWidget {
  const PipVideoOverlay({
    required this.player,
    required this.surfaceManager,
    this.pipBridge,
    this.isInPipListenable,
    this.initialIsInPip = false,
    this.isAdvertisement = false,
    this.isVaultMasked = false,
    this.adLabelText = 'Ad',
    this.child,
    this.placeholder,
    this.onRemoteAction,
    this.trackVisibility = true,
    super.key,
  });

  final BetamaxPlayer player;
  final VideoSurfaceManager surfaceManager;
  final BetamaxPipBridge? pipBridge;
  final ValueListenable<bool>? isInPipListenable;
  final bool initialIsInPip;
  final bool isAdvertisement;
  final bool isVaultMasked;
  final String adLabelText;
  final Widget? child;
  final Widget? placeholder;
  final ValueChanged<PipRemoteAction>? onRemoteAction;
  final bool trackVisibility;

  @override
  State<PipVideoOverlay> createState() => _PipVideoOverlayState();
}

class _PipVideoOverlayState extends State<PipVideoOverlay> {
  StreamSubscription<BetamaxPipEvent>? _bridgeSubscription;
  bool _bridgeIsInPip = false;

  @override
  void initState() {
    super.initState();
    _bridgeIsInPip = widget.initialIsInPip;
    _attachSources();
  }

  @override
  void didUpdateWidget(covariant PipVideoOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.pipBridge, widget.pipBridge) ||
        !identical(oldWidget.isInPipListenable, widget.isInPipListenable)) {
      _detachSources(oldWidget);
      _attachSources();
    }
  }

  @override
  void dispose() {
    _detachSources(widget);
    super.dispose();
  }

  void _attachSources() {
    final listenable = widget.isInPipListenable;
    if (listenable != null) {
      listenable.addListener(_onListenableChanged);
    }
    final bridge = widget.pipBridge;
    if (bridge != null) {
      _bridgeSubscription = bridge.events.listen(_onPipEvent);
    }
  }

  void _detachSources(PipVideoOverlay target) {
    target.isInPipListenable?.removeListener(_onListenableChanged);
    final sub = _bridgeSubscription;
    _bridgeSubscription = null;
    if (sub != null) {
      unawaited(sub.cancel());
    }
  }

  void _onListenableChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _onPipEvent(BetamaxPipEvent event) {
    if (!mounted) {
      return;
    }
    switch (event) {
      case PipModeChangedEvent(:final isInPip):
        if (_bridgeIsInPip != isInPip) {
          setState(() {
            _bridgeIsInPip = isInPip;
          });
        }
      case PipRemoteActionEvent(:final action):
        widget.onRemoteAction?.call(action);
    }
  }

  bool get _isInPip {
    final listenable = widget.isInPipListenable;
    if (listenable != null) {
      return listenable.value;
    }
    return _bridgeIsInPip;
  }

  @override
  Widget build(BuildContext context) {
    final underlyingChild = widget.child;
    if (!_isInPip) {
      return underlyingChild ?? const SizedBox.shrink();
    }

    final pipView = ColoredBox(
      key: const ValueKey<String>('pip_video_overlay_container'),
      color: BetamaxVideoTokens.videoBackdrop,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          VideoSurfaceView(
            key: const ValueKey<String>('pip_video_surface'),
            player: widget.player,
            surfaceManager: widget.surfaceManager,
            configuration: VideoSurfaceConfiguration.pictureInPicture,
            priority: VideoSurfacePriority.high,
            scaleType: VideoSurfaceScaleType.aspectFit,
            isVaultMasked: widget.isVaultMasked,
            placeholder: widget.placeholder,
            trackVisibility: widget.trackVisibility,
          ),
          if (widget.isAdvertisement && !widget.isVaultMasked)
            Align(
              alignment: AlignmentDirectional.bottomStart,
              child: Padding(
                padding: const EdgeInsetsDirectional.only(
                  start: BetamaxVideoTokens.pipAdLabelMargin,
                  bottom: BetamaxVideoTokens.pipAdLabelMargin,
                ),
                child: DecoratedBox(
                  key: const ValueKey<String>('pip_ad_label'),
                  decoration: BoxDecoration(
                    color: BetamaxVideoTokens.videoBackdrop,
                    borderRadius: BorderRadius.circular(
                      BetamaxVideoTokens.pipAdLabelCornerRadius,
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8.0,
                      vertical: 3.0,
                    ),
                    child: Text(
                      widget.adLabelText,
                      style: BetamaxVideoTokens.bodySmallBold,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );

    if (underlyingChild == null) {
      return pipView;
    }

    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        underlyingChild,
        Positioned.fill(child: pipView),
      ],
    );
  }
}
