import 'package:flutter/material.dart';

import '../../application/player/betamax_player.dart';
import '../../application/surface/video_surface_entry.dart';
import '../../application/surface/video_surface_manager.dart';
import '../../domain/models/video_surface_configuration.dart';
import '../../domain/models/video_surface_priority.dart';
import '../../domain/models/video_surface_scale_type.dart';
import '../theme/betamax_video_tokens.dart';
import 'multitap_seek_overlay.dart';
import 'overlay_hiding_container.dart';
import 'video_surface_view.dart';
import 'zoomable_video_view.dart';

/// Portrait `16:9` Video-First Now Playing container mirroring Spotify's
/// `VideoFirstV2PageElement` (`p199p/jpg1.java` & `video_first_v2_page_layout.xml`).
///
/// Hosts [VideoSurfaceView] (`nowPlayingViewVerticalPortrait`, `medium`, `aspectFit`)
/// over `@color/black_40` (`#66000000`) with `nowplaying_overlay_gradient`, wrapped
/// inside [ZoomableVideoView], [MultitapSeekOverlay], and [OverlayHidingContainer]
/// with exact Spotify overlay controls (`48dp` minimum touch targets).
class VideoFirstNowPlayingView extends StatefulWidget {
  const VideoFirstNowPlayingView({
    required this.player,
    required this.surfaceManager,
    required this.isPlaying,
    required this.onPlayPause,
    this.isScrubbing = false,
    this.isVaultMasked = false,
    this.hasActiveSubtitle = false,
    this.useSkip15SecondsControls = true,
    this.placeholder,
    this.playablePredicate,
    this.overlayController,
    this.zoomController,
    this.onSecondaryLeftPressed,
    this.onSecondaryRightPressed,
    this.onSeekBySeconds,
    this.onCaptionsPressed,
    this.onSettingsPressed,
    this.onCollapseVideoPressed,
    this.onFullscreenPressed,
    this.onFirstFrameRendered,
    this.onOverlayVisibilityChanged,
    this.trackVisibility = true,
    super.key,
  });

  final BetamaxPlayer player;
  final VideoSurfaceManager surfaceManager;
  final bool isPlaying;
  final bool isScrubbing;
  final bool isVaultMasked;
  final bool hasActiveSubtitle;
  final bool useSkip15SecondsControls;
  final Widget? placeholder;
  final PlayablePredicate? playablePredicate;
  final OverlayHidingController? overlayController;
  final ZoomableVideoController? zoomController;
  final VoidCallback onPlayPause;
  final VoidCallback? onSecondaryLeftPressed;
  final VoidCallback? onSecondaryRightPressed;
  final ValueChanged<int>? onSeekBySeconds;
  final VoidCallback? onCaptionsPressed;
  final VoidCallback? onSettingsPressed;
  final VoidCallback? onCollapseVideoPressed;
  final VoidCallback? onFullscreenPressed;
  final VoidCallback? onFirstFrameRendered;
  final ValueChanged<bool>? onOverlayVisibilityChanged;
  final bool trackVisibility;

  @override
  State<VideoFirstNowPlayingView> createState() =>
      _VideoFirstNowPlayingViewState();
}

class _VideoFirstNowPlayingViewState extends State<VideoFirstNowPlayingView> {
  OverlayHidingController? _internalOverlayController;
  ZoomableVideoController? _internalZoomController;

  OverlayHidingController get _effectiveOverlayController {
    final external = widget.overlayController;
    if (external != null) {
      return external;
    }
    final existing = _internalOverlayController;
    if (existing != null) {
      return existing;
    }
    final created = OverlayHidingController(initiallyVisible: true);
    _internalOverlayController = created;
    return created;
  }

  ZoomableVideoController get _effectiveZoomController {
    final external = widget.zoomController;
    if (external != null) {
      return external;
    }
    final existing = _internalZoomController;
    if (existing != null) {
      return existing;
    }
    final created = ZoomableVideoController();
    _internalZoomController = created;
    return created;
  }

  @override
  void dispose() {
    _internalOverlayController?.dispose();
    _internalOverlayController = null;
    _internalZoomController?.dispose();
    _internalZoomController = null;
    super.dispose();
  }

  void _handleMultitapSeek(int deltaSeconds) {
    final handler = widget.onSeekBySeconds;
    if (handler != null) {
      handler(deltaSeconds);
      return;
    }
    if (deltaSeconds < 0) {
      widget.onSecondaryLeftPressed?.call();
    } else {
      widget.onSecondaryRightPressed?.call();
    }
  }

  void _handleOverlayAction(VoidCallback? action) {
    _effectiveOverlayController.resetAutoHideTimer();
    action?.call();
  }

  @override
  Widget build(BuildContext context) {
    final overlayController = _effectiveOverlayController;
    final zoomController = _effectiveZoomController;

    return ColoredBox(
      color: BetamaxVideoTokens.black40,
      child: AspectRatio(
        aspectRatio: BetamaxVideoTokens.videoAspectRatio16By9,
        child: OverlayHidingContainer(
          controller: overlayController,
          inhibitAutoHide: !widget.isPlaying || widget.isScrubbing,
          enableTapToToggle: false,
          scrimGradient: BetamaxVideoTokens.nowPlayingOverlayGradient,
          onOverlayVisibilityChanged: widget.onOverlayVisibilityChanged,
          overlay: _buildOverlayControls(),
          child: ZoomableVideoView(
            controller: zoomController,
            enabled: !widget.isVaultMasked,
            enableDoubleTapReset: false,
            child: MultitapSeekOverlay(
              enabled: !widget.isVaultMasked,
              onSingleTap: overlayController.toggle,
              onSeekBySeconds: _handleMultitapSeek,
              child: VideoSurfaceView(
                player: widget.player,
                surfaceManager: widget.surfaceManager,
                configuration:
                    VideoSurfaceConfiguration.nowPlayingViewVerticalPortrait,
                priority: VideoSurfacePriority.medium,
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

  Widget _buildOverlayControls() {
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        // Top-end controls: Captions + Video Settings (`video_first_v2_page_layout.xml:111-122`).
        Align(
          alignment: Alignment.topRight,
          child: Padding(
            padding: const EdgeInsets.only(top: 4.0, right: 4.0),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                _OverlayIconButton(
                  key: const ValueKey<String>('overlay_captions_button'),
                  icon: widget.hasActiveSubtitle
                      ? Icons.closed_caption_rounded
                      : Icons.closed_caption_outlined,
                  iconColor: widget.hasActiveSubtitle
                      ? BetamaxVideoTokens.spotifyGreen
                      : BetamaxVideoTokens.textPrimary,
                  tooltip: 'Subtitles & Captions',
                  onPressed: widget.onCaptionsPressed == null
                      ? null
                      : () => _handleOverlayAction(widget.onCaptionsPressed),
                ),
                _OverlayIconButton(
                  key: const ValueKey<String>('video_settings_button'),
                  icon: Icons.settings_outlined,
                  tooltip: 'Video settings',
                  onPressed: widget.onSettingsPressed == null
                      ? null
                      : () => _handleOverlayAction(widget.onSettingsPressed),
                ),
              ],
            ),
          ),
        ),
        // Center transport cluster (`video_first_v2_page_layout.xml:83-103`).
        Align(
          alignment: Alignment.center,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (widget.useSkip15SecondsControls)
                _Skip15OverlayButton(
                  key: const ValueKey<String>(
                    'overlaySecondaryPlaybackButtonLeft',
                  ),
                  isForward: false,
                  onPressed: widget.onSecondaryLeftPressed == null
                      ? null
                      : () =>
                          _handleOverlayAction(widget.onSecondaryLeftPressed),
                )
              else
                _OverlayIconButton(
                  key: const ValueKey<String>(
                    'overlaySecondaryPlaybackButtonLeft',
                  ),
                  icon: Icons.skip_previous_rounded,
                  iconSize: 28.0,
                  tooltip: 'Previous',
                  onPressed: widget.onSecondaryLeftPressed == null
                      ? null
                      : () =>
                          _handleOverlayAction(widget.onSecondaryLeftPressed),
                ),
              const SizedBox(width: 32.0),
              _CenterPlayPauseButton(
                key: const ValueKey<String>('overlayPlayPauseButton'),
                isPlaying: widget.isPlaying,
                onPressed: () => _handleOverlayAction(widget.onPlayPause),
              ),
              const SizedBox(width: 32.0),
              if (widget.useSkip15SecondsControls)
                _Skip15OverlayButton(
                  key: const ValueKey<String>(
                    'overlaySecondaryPlaybackButtonRight',
                  ),
                  isForward: true,
                  onPressed: widget.onSecondaryRightPressed == null
                      ? null
                      : () =>
                          _handleOverlayAction(widget.onSecondaryRightPressed),
                )
              else
                _OverlayIconButton(
                  key: const ValueKey<String>(
                    'overlaySecondaryPlaybackButtonRight',
                  ),
                  icon: Icons.skip_next_rounded,
                  iconSize: 28.0,
                  tooltip: 'Next',
                  onPressed: widget.onSecondaryRightPressed == null
                      ? null
                      : () =>
                          _handleOverlayAction(widget.onSecondaryRightPressed),
                ),
            ],
          ),
        ),
        // Bottom-end controls: Collapse / Switch to Audio + Expand Fullscreen (`lines 134-146`).
        Align(
          alignment: Alignment.bottomRight,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 4.0, right: 4.0),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                _OverlayIconButton(
                  key: const ValueKey<String>('overlayCollapseVideoButton'),
                  icon: Icons.music_note_rounded,
                  tooltip: 'Switch to audio',
                  onPressed: widget.onCollapseVideoPressed == null
                      ? null
                      : () =>
                          _handleOverlayAction(widget.onCollapseVideoPressed),
                ),
                _OverlayIconButton(
                  key: const ValueKey<String>('overlayFullScreenButton'),
                  icon: Icons.fullscreen_rounded,
                  tooltip: 'Fullscreen',
                  onPressed: widget.onFullscreenPressed == null
                      ? null
                      : () => _handleOverlayAction(widget.onFullscreenPressed),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Sticky minimized video header mirroring `@id/minimized_video_view`
/// (`video_first_v2_page_layout.xml`, `cqg1.java`, `fpg1.java`).
///
/// Uses `VideoSurfaceConfiguration.stickyHeader` (`supportsSubtitles = false`),
/// `VideoSurfacePriority.low`, and `nowplaying_minimized_overlay_gradient`
/// (`#00000000` -> `#E6000000`).
class MinimizedVideoStickyHeader extends StatelessWidget {
  const MinimizedVideoStickyHeader({
    required this.player,
    required this.surfaceManager,
    required this.title,
    required this.subtitle,
    required this.isPlaying,
    required this.onPlayPause,
    this.onTap,
    this.isVaultMasked = false,
    this.placeholder,
    this.trackVisibility = true,
    super.key,
  });

  final BetamaxPlayer player;
  final VideoSurfaceManager surfaceManager;
  final String title;
  final String subtitle;
  final bool isPlaying;
  final VoidCallback onPlayPause;
  final VoidCallback? onTap;
  final bool isVaultMasked;
  final Widget? placeholder;
  final bool trackVisibility;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: BetamaxVideoTokens.backgroundBase,
      elevation: 1.0,
      child: InkWell(
        key: const ValueKey<String>('minimized_video_sticky_header'),
        onTap: onTap,
        child: SizedBox(
          height: 64.0,
          child: DecoratedBox(
            decoration: const BoxDecoration(
              gradient: BetamaxVideoTokens.minimizedOverlayGradient,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 12.0,
                vertical: 6.0,
              ),
              child: Row(
                children: <Widget>[
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4.0),
                    child: SizedBox(
                      width: 84.0,
                      height: 48.0,
                      child: VideoSurfaceView(
                        player: player,
                        surfaceManager: surfaceManager,
                        configuration: VideoSurfaceConfiguration.stickyHeader,
                        priority: VideoSurfacePriority.low,
                        scaleType: VideoSurfaceScaleType.aspectFit,
                        isVaultMasked: isVaultMasked,
                        placeholder: placeholder,
                        trackVisibility: trackVisibility,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12.0),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: BetamaxVideoTokens.bodySmallBold.copyWith(
                            fontSize: 14.0,
                          ),
                        ),
                        if (subtitle.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 2.0),
                          Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: BetamaxVideoTokens.captionSubdued,
                          ),
                        ],
                      ],
                    ),
                  ),
                  _OverlayIconButton(
                    key: const ValueKey<String>(
                      'minimized_video_play_pause_button',
                    ),
                    icon: isPlaying
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded,
                    iconSize: 28.0,
                    tooltip: isPlaying ? 'Pause' : 'Play',
                    onPressed: onPlayPause,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _OverlayIconButton extends StatelessWidget {
  const _OverlayIconButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.iconSize = 22.0,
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

class _CenterPlayPauseButton extends StatelessWidget {
  const _CenterPlayPauseButton({
    required this.isPlaying,
    required this.onPressed,
    super.key,
  });

  final bool isPlaying;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: isPlaying ? 'Pause' : 'Play',
      child: Material(
        color: BetamaxVideoTokens.black40,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          child: SizedBox(
            width: 56.0,
            height: 56.0,
            child: Icon(
              isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
              size: 34.0,
              color: BetamaxVideoTokens.textPrimary,
            ),
          ),
        ),
      ),
    );
  }
}

class _Skip15OverlayButton extends StatelessWidget {
  const _Skip15OverlayButton({
    required this.isForward,
    required this.onPressed,
    super.key,
  });

  final bool isForward;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final color = onPressed == null
        ? BetamaxVideoTokens.textSubdued
        : BetamaxVideoTokens.textPrimary;
    final arrow = Icon(Icons.replay_rounded, size: 30.0, color: color);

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
            Padding(
              padding: const EdgeInsets.only(top: 3.0),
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
