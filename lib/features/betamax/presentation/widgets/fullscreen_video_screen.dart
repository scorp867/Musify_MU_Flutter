import 'dart:async';
import 'dart:math' as math;

import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../application/player/betamax_player.dart';
import '../../application/surface/video_surface_entry.dart';
import '../../application/surface/video_surface_manager.dart';
import '../../data/platform/betamax_orientation_bridge.dart';
import '../../data/seekframe/seek_frame_resolver.dart';
import '../../domain/models/video_surface_configuration.dart';
import '../../domain/models/video_surface_priority.dart';
import '../../domain/models/video_surface_scale_type.dart';
import '../theme/betamax_video_tokens.dart';
import 'multitap_seek_overlay.dart';
import 'overlay_hiding_container.dart';
import 'seek_frame_preview_overlay.dart';
import 'video_surface_view.dart';
import 'zoomable_video_view.dart';

/// Immutable playback snapshot rendered by [FullscreenVideoScreen].
@immutable
final class FullscreenVideoPlaybackState extends Equatable {
  const FullscreenVideoPlaybackState({
    required this.trackTitle,
    this.contextTitle = '',
    this.isPlaying = false,
    this.positionMs = 0,
    this.durationMs = 0,
    this.playbackSpeed = 1.0,
    this.hasActiveSubtitle = false,
    this.canSwitchToAudio = true,
  });

  final String trackTitle;
  final String contextTitle;
  final bool isPlaying;
  final int positionMs;
  final int durationMs;
  final double playbackSpeed;
  final bool hasActiveSubtitle;
  final bool canSwitchToAudio;

  @override
  List<Object?> get props => <Object?>[
    trackTitle,
    contextTitle,
    isPlaying,
    positionMs,
    durationMs,
    playbackSpeed,
    hasActiveSubtitle,
    canSwitchToAudio,
  ];
}

/// Fullscreen landscape video player route mirroring Spotify's
/// `video_first_v2_page_layout_land.xml` and `video_first_overlay_land.xml`.
///
/// - Locks phone orientation via `BetamaxOrientationBridge.setOrientation(sensorLandscape)`
///   on mount and toggles immersive system bars via `setImmersiveMode` whenever
///   [OverlayHidingContainer] shows or hides controls.
/// - Restores `BetamaxOrientationMode.unspecified` and `immersive: false` on pop/dispose.
/// - Hosts `VideoSurfaceView(configuration: fullscreen, priority: high, scaleType: aspectFit)`
///   inside [ZoomableVideoView] + [MultitapSeekOverlay] + [OverlayHidingContainer].
/// - Displays header, 5-button center transport, seekbar with live
///   [SeekFramePreviewOverlay], speed chip, captions button, Switch to Audio button,
///   and exit-fullscreen button (all minimum `48dp` touch targets).
class FullscreenVideoScreen extends StatefulWidget {
  const FullscreenVideoScreen({
    required this.player,
    required this.surfaceManager,
    required this.orientationBridge,
    required this.onPlayPause,
    this.playbackState = const FullscreenVideoPlaybackState(trackTitle: ''),
    this.playbackStateListenable,
    this.seekFrameResolver,
    this.seekFrameImageProviderFactory,
    this.isVaultMasked = false,
    this.initiallyShowOverlay = true,
    this.placeholder,
    this.playablePredicate,
    this.onPreviousTrack,
    this.onNextTrack,
    this.onSeekTo,
    this.onSeekBySeconds,
    this.onSpeedPressed,
    this.onCaptionsPressed,
    this.onSettingsPressed,
    this.onSwitchToAudio,
    this.onExitFullscreen,
    this.onFirstFrameRendered,
    this.trackVisibility = true,
    super.key,
  });

  final BetamaxPlayer player;
  final VideoSurfaceManager surfaceManager;
  final BetamaxOrientationBridge orientationBridge;
  final FullscreenVideoPlaybackState playbackState;
  final ValueListenable<FullscreenVideoPlaybackState>? playbackStateListenable;
  final SeekFrameResolver? seekFrameResolver;
  final SeekFrameImageProviderFactory? seekFrameImageProviderFactory;
  final bool isVaultMasked;
  final bool initiallyShowOverlay;
  final Widget? placeholder;
  final PlayablePredicate? playablePredicate;
  final VoidCallback onPlayPause;
  final VoidCallback? onPreviousTrack;
  final VoidCallback? onNextTrack;
  final ValueChanged<int>? onSeekTo;
  final ValueChanged<int>? onSeekBySeconds;
  final VoidCallback? onSpeedPressed;
  final VoidCallback? onCaptionsPressed;
  final VoidCallback? onSettingsPressed;
  final VoidCallback? onSwitchToAudio;
  final VoidCallback? onExitFullscreen;
  final VoidCallback? onFirstFrameRendered;
  final bool trackVisibility;

  @override
  State<FullscreenVideoScreen> createState() => _FullscreenVideoScreenState();
}

class _FullscreenVideoScreenState extends State<FullscreenVideoScreen> {
  OverlayHidingController? _overlayController;
  ZoomableVideoController? _zoomController;

  bool _isScrubbing = false;
  int _scrubPositionMs = 0;
  bool _restoredSystemUi = false;

  @override
  void initState() {
    super.initState();
    _overlayController = OverlayHidingController(
      initiallyVisible: widget.initiallyShowOverlay,
    );
    _zoomController = ZoomableVideoController();

    unawaited(
      widget.orientationBridge.setOrientation(
        BetamaxOrientationMode.sensorLandscape,
      ),
    );
    unawaited(
      widget.orientationBridge.setImmersiveMode(
        overlayVisible: widget.initiallyShowOverlay,
        immersive: true,
      ),
    );
  }

  @override
  void dispose() {
    _restoreOrientationAndSystemUi();
    _overlayController?.dispose();
    _overlayController = null;
    _zoomController?.dispose();
    _zoomController = null;
    super.dispose();
  }

  void _restoreOrientationAndSystemUi() {
    if (_restoredSystemUi) {
      return;
    }
    _restoredSystemUi = true;
    unawaited(
      widget.orientationBridge.setOrientation(
        BetamaxOrientationMode.unspecified,
      ),
    );
    unawaited(
      widget.orientationBridge.setImmersiveMode(
        overlayVisible: true,
        immersive: false,
      ),
    );
  }

  void _handleOverlayVisibilityChanged(bool visible) {
    if (_restoredSystemUi) {
      return;
    }
    unawaited(
      widget.orientationBridge.setImmersiveMode(
        overlayVisible: visible,
        immersive: true,
      ),
    );
  }

  void _handleExitFullscreen() {
    _restoreOrientationAndSystemUi();
    final callback = widget.onExitFullscreen;
    if (callback != null) {
      callback();
      return;
    }
    if (mounted) {
      Navigator.of(context).maybePop();
    }
  }

  void _handleSeekBySeconds(
    int deltaSeconds,
    FullscreenVideoPlaybackState state,
  ) {
    final handler = widget.onSeekBySeconds;
    if (handler != null) {
      handler(deltaSeconds);
      return;
    }
    final targetRaw = state.positionMs + (deltaSeconds * 1000);
    final maxMs = state.durationMs > 0 ? state.durationMs : targetRaw;
    final targetMs = math.max(0, math.min(targetRaw, maxMs));
    _dispatchSeekTo(targetMs);
  }

  void _dispatchSeekTo(int positionMs) {
    final handler = widget.onSeekTo;
    if (handler != null) {
      handler(positionMs);
      return;
    }
    unawaited(widget.player.seekTo(positionMs));
  }

  void _resetAutoHide() {
    _overlayController?.resetAutoHideTimer();
  }

  @override
  Widget build(BuildContext context) {
    final listenable = widget.playbackStateListenable;
    if (listenable == null) {
      return _buildScaffold(widget.playbackState);
    }
    return ValueListenableBuilder<FullscreenVideoPlaybackState>(
      valueListenable: listenable,
      builder: (
        BuildContext context,
        FullscreenVideoPlaybackState state,
        Widget? _,
      ) {
        return _buildScaffold(state);
      },
    );
  }

  Widget _buildScaffold(FullscreenVideoPlaybackState state) {
    final overlayController = _overlayController;
    final zoomController = _zoomController;
    final activeSeekResolver =
        widget.seekFrameResolver ?? widget.player.seekFrameResolver;

    return PopScope(
      onPopInvokedWithResult: (bool didPop, Object? _) {
        if (didPop) {
          _restoreOrientationAndSystemUi();
        }
      },
      child: Scaffold(
        backgroundColor: BetamaxVideoTokens.videoBackdrop,
        body: OverlayHidingContainer(
          controller: overlayController,
          initiallyVisible: widget.initiallyShowOverlay,
          inhibitAutoHide: !state.isPlaying || _isScrubbing,
          enableTapToToggle: false,
          scrimGradient: BetamaxVideoTokens.overlayDarkGradient,
          onOverlayVisibilityChanged: _handleOverlayVisibilityChanged,
          overlay: SafeArea(
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                Align(
                  alignment: Alignment.topCenter,
                  child: _buildHeader(state),
                ),
                if (!_isScrubbing)
                  Align(
                    alignment: Alignment.center,
                    child: _buildCenterTransport(state),
                  ),
                if (_isScrubbing)
                  Align(
                    alignment: const Alignment(0.0, 0.25),
                    child: SeekFramePreviewOverlay(
                      key: const ValueKey<String>(
                        'fullscreen_seek_frame_preview',
                      ),
                      resolver: activeSeekResolver,
                      positionMs: _scrubPositionMs,
                      imageProviderFactory:
                          widget.seekFrameImageProviderFactory,
                    ),
                  ),
                Align(
                  alignment: Alignment.bottomCenter,
                  child: _buildBottomBar(state),
                ),
              ],
            ),
          ),
          child: ZoomableVideoView(
            controller: zoomController,
            enabled: !widget.isVaultMasked,
            enableDoubleTapReset: false,
            child: MultitapSeekOverlay(
              enabled: !widget.isVaultMasked,
              onSingleTap: overlayController?.toggle,
              onSeekBySeconds: (int delta) => _handleSeekBySeconds(delta, state),
              child: VideoSurfaceView(
                player: widget.player,
                surfaceManager: widget.surfaceManager,
                configuration: VideoSurfaceConfiguration.fullscreen,
                priority: VideoSurfacePriority.high,
                scaleType: VideoSurfaceScaleType.aspectFit,
                isVaultMasked: widget.isVaultMasked,
                placeholder: widget.placeholder,
                playablePredicate: widget.playablePredicate,
                onFirstFrameRendered: widget.onFirstFrameRendered,
                trackVisibility: widget.trackVisibility,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(FullscreenVideoPlaybackState state) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8.0, 6.0, 8.0, 0.0),
      child: Row(
        children: <Widget>[
          _FullscreenIconButton(
            key: const ValueKey<String>('fullscreen_dismiss_button'),
            icon: Icons.keyboard_arrow_down_rounded,
            iconSize: 30.0,
            tooltip: 'Dismiss fullscreen',
            onPressed: _handleExitFullscreen,
          ),
          const SizedBox(width: 8.0),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (state.contextTitle.isNotEmpty)
                  Text(
                    state.contextTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BetamaxVideoTokens.captionSubdued,
                  ),
                Text(
                  state.trackTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: BetamaxVideoTokens.bodyMediumBold,
                ),
              ],
            ),
          ),
          if (widget.onSettingsPressed != null)
            _FullscreenIconButton(
              key: const ValueKey<String>('fullscreen_settings_button'),
              icon: Icons.settings_outlined,
              tooltip: 'Video settings',
              onPressed: () {
                _resetAutoHide();
                widget.onSettingsPressed?.call();
              },
            ),
        ],
      ),
    );
  }

  Widget _buildCenterTransport(FullscreenVideoPlaybackState state) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _FullscreenIconButton(
          key: const ValueKey<String>('fullscreen_prev_button'),
          icon: Icons.skip_previous_rounded,
          iconSize: 30.0,
          tooltip: 'Previous',
          onPressed: widget.onPreviousTrack == null
              ? null
              : () {
                  _resetAutoHide();
                  widget.onPreviousTrack?.call();
                },
        ),
        const SizedBox(width: 16.0),
        _FullscreenSkip15Button(
          key: const ValueKey<String>('fullscreen_rewind_15_button'),
          isForward: false,
          onPressed: () {
            _resetAutoHide();
            _handleSeekBySeconds(-15, state);
          },
        ),
        const SizedBox(width: 24.0),
        Semantics(
          button: true,
          label: state.isPlaying ? 'Pause' : 'Play',
          child: Material(
            key: const ValueKey<String>('fullscreen_play_pause_button'),
            color: BetamaxVideoTokens.black40,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () {
                _resetAutoHide();
                widget.onPlayPause();
              },
              child: SizedBox(
                width: 60.0,
                height: 60.0,
                child: Icon(
                  state.isPlaying
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                  size: 38.0,
                  color: BetamaxVideoTokens.textPrimary,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 24.0),
        _FullscreenSkip15Button(
          key: const ValueKey<String>('fullscreen_forward_15_button'),
          isForward: true,
          onPressed: () {
            _resetAutoHide();
            _handleSeekBySeconds(15, state);
          },
        ),
        const SizedBox(width: 16.0),
        _FullscreenIconButton(
          key: const ValueKey<String>('fullscreen_next_button'),
          icon: Icons.skip_next_rounded,
          iconSize: 30.0,
          tooltip: 'Next',
          onPressed: widget.onNextTrack == null
              ? null
              : () {
                  _resetAutoHide();
                  widget.onNextTrack?.call();
                },
        ),
      ],
    );
  }

  Widget _buildBottomBar(FullscreenVideoPlaybackState state) {
    final maxDurationMs = state.durationMs > 0 ? state.durationMs : 1;
    final rawPositionMs = _isScrubbing ? _scrubPositionMs : state.positionMs;
    final boundedPosMs = math.max(0, math.min(rawPositionMs, maxDurationMs));
    final speedLabel = BetamaxVideoTokens.formatPlaybackSpeed(
      state.playbackSpeed,
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(16.0, 0.0, 12.0, 8.0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                BetamaxVideoTokens.formatTimestamp(boundedPosMs),
                style: BetamaxVideoTokens.captionTabular,
              ),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3.0,
                    activeTrackColor: BetamaxVideoTokens.textPrimary,
                    inactiveTrackColor: BetamaxVideoTokens.tintedBase,
                    thumbColor: BetamaxVideoTokens.textPrimary,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 6.0,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 14.0,
                    ),
                  ),
                  child: Slider(
                    key: const ValueKey<String>('fullscreen_seekbar'),
                    min: 0.0,
                    max: maxDurationMs.toDouble(),
                    value: boundedPosMs.toDouble(),
                    onChangeStart: (double value) {
                      setState(() {
                        _isScrubbing = true;
                        _scrubPositionMs = value.round();
                      });
                    },
                    onChanged: (double value) {
                      setState(() {
                        _scrubPositionMs = value.round();
                      });
                    },
                    onChangeEnd: (double value) {
                      final targetMs = value.round();
                      setState(() {
                        _isScrubbing = false;
                        _scrubPositionMs = targetMs;
                      });
                      _resetAutoHide();
                      _dispatchSeekTo(targetMs);
                    },
                  ),
                ),
              ),
              Text(
                BetamaxVideoTokens.formatTimestamp(state.durationMs),
                style: BetamaxVideoTokens.captionTabular.copyWith(
                  color: BetamaxVideoTokens.textSubdued,
                ),
              ),
            ],
          ),
          Row(
            children: <Widget>[
              Material(
                key: const ValueKey<String>('fullscreen_speed_chip'),
                color: BetamaxVideoTokens.tintedBase,
                borderRadius: BorderRadius.circular(24.0),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: widget.onSpeedPressed == null
                      ? null
                      : () {
                          _resetAutoHide();
                          widget.onSpeedPressed?.call();
                        },
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minWidth: BetamaxVideoTokens.minTouchTargetSize,
                      minHeight: BetamaxVideoTokens.minTouchTargetSize,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14.0),
                      child: Center(
                        widthFactor: 1.0,
                        child: Text(
                          speedLabel,
                          style: BetamaxVideoTokens.bodySmallBold,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8.0),
              _FullscreenIconButton(
                key: const ValueKey<String>('fullscreen_captions_button'),
                icon: state.hasActiveSubtitle
                    ? Icons.closed_caption_rounded
                    : Icons.closed_caption_outlined,
                iconColor: state.hasActiveSubtitle
                    ? BetamaxVideoTokens.spotifyGreen
                    : BetamaxVideoTokens.textPrimary,
                tooltip: 'Subtitles & Captions',
                onPressed: widget.onCaptionsPressed == null
                    ? null
                    : () {
                        _resetAutoHide();
                        widget.onCaptionsPressed?.call();
                      },
              ),
              const Spacer(),
              if (state.canSwitchToAudio && widget.onSwitchToAudio != null)
                Material(
                  key: const ValueKey<String>(
                    'fullscreen_switch_to_audio_button',
                  ),
                  color: BetamaxVideoTokens.videoBackdrop,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(36.0),
                    side: const BorderSide(
                      color: BetamaxVideoTokens.hairlineWhite,
                      width: 1.0,
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () {
                      _resetAutoHide();
                      widget.onSwitchToAudio?.call();
                    },
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minHeight: BetamaxVideoTokens.minTouchTargetSize,
                      ),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 14.0),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Icon(
                              Icons.music_note_rounded,
                              size: 18.0,
                              color: BetamaxVideoTokens.textPrimary,
                            ),
                            SizedBox(width: 6.0),
                            Text(
                              'Switch to audio',
                              style: BetamaxVideoTokens.bodySmallBold,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              const SizedBox(width: 8.0),
              _FullscreenIconButton(
                key: const ValueKey<String>('fullscreen_exit_button'),
                icon: Icons.fullscreen_exit_rounded,
                iconSize: 26.0,
                tooltip: 'Exit fullscreen',
                onPressed: _handleExitFullscreen,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _FullscreenIconButton extends StatelessWidget {
  const _FullscreenIconButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.iconSize = 24.0,
    this.iconColor = BetamaxVideoTokens.textPrimary,
    super.key,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final double iconSize;
  final Color iconColor;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: BetamaxVideoTokens.minTouchTargetSize,
      height: BetamaxVideoTokens.minTouchTargetSize,
      child: IconButton(
        tooltip: tooltip,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(
          minWidth: BetamaxVideoTokens.minTouchTargetSize,
          minHeight: BetamaxVideoTokens.minTouchTargetSize,
        ),
        icon: Icon(
          icon,
          size: iconSize,
          color: onPressed == null
              ? BetamaxVideoTokens.textSubdued
              : iconColor,
        ),
        onPressed: onPressed,
      ),
    );
  }
}

class _FullscreenSkip15Button extends StatelessWidget {
  const _FullscreenSkip15Button({
    required this.isForward,
    required this.onPressed,
    super.key,
  });

  final bool isForward;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    const color = BetamaxVideoTokens.textPrimary;
    const arrow = Icon(Icons.replay_rounded, size: 32.0, color: color);

    return SizedBox(
      width: BetamaxVideoTokens.minTouchTargetSize,
      height: BetamaxVideoTokens.minTouchTargetSize,
      child: IconButton(
        tooltip: isForward ? 'Forward 15 seconds' : 'Rewind 15 seconds',
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(
          minWidth: BetamaxVideoTokens.minTouchTargetSize,
          minHeight: BetamaxVideoTokens.minTouchTargetSize,
        ),
        onPressed: onPressed,
        icon: Stack(
          alignment: Alignment.center,
          children: <Widget>[
            if (isForward) Transform.flip(flipX: true, child: arrow) else arrow,
            const Padding(
              padding: EdgeInsets.only(top: 3.0),
              child: Text(
                '15',
                style: TextStyle(
                  color: color,
                  fontSize: 9.0,
                  fontWeight: FontWeight.w800,
                  height: 1.0,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
