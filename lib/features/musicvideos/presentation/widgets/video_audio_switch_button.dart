// 1:1 replica of Spotify "Switch to video" / "Switch to audio" pill control
// (`p199p/tp7.java`, `p199p/sp7.java`, `p199p/C1684ch.java:320-436`,
// `res/drawable/av_rounded_background.xml`, `res/layout/animated_av_button.xml`).

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../connect/presentation/theme/connect_encore_theme.dart';
import '../../domain/models/video_switch_state.dart';

/// Spotify's Encore-styled "Switch to video" / "Switch to audio" control button.
///
/// Replicates:
/// - Solid `#FF000000` background pill (`av_rounded_background.xml`) with
///   `#FFFFFFFF` (`@color/av_btn_white`) icon + `BodySmallBold` label and
///   subtle `1px` `#33FFFFFF` hairline border.
/// - Minimum `48dp` accessible touch target height.
/// - Exact `800ms` initial reveal delay followed by `600ms` alpha + vertical
///   slide entrance animation (`C1684ch.java:397`, `sp7.java:43`).
/// - Exhaustive rendering of [VideoSwitchAvailability] states.
class VideoAudioSwitchButton extends StatefulWidget {
  const VideoAudioSwitchButton({
    required this.availability,
    this.onSwitchToVideo,
    this.onSwitchToAudio,
    this.onRestrictedTap,
    this.isSwitching = false,
    this.animateEntrance = true,
    this.borderRadius = pillCornerRadius,
    super.key,
  });

  /// Exact Spotify initial reveal delay (`C1684ch.java:397`: `postDelayed(..., 800L)`).
  static const Duration revealDelay = Duration(milliseconds: 800);

  /// Exact Spotify alpha & slide entrance duration (`sp7.java:43`: `setDuration(600L)`).
  static const Duration entranceDuration = Duration(milliseconds: 600);

  /// Minimum interactive touch target height (`48dp`).
  static const double minTouchTargetHeight = 48.0;

  /// Exact Spotify pill radius (`av_rounded_background.xml`: `corners android:radius="36dp"`).
  static const double pillCornerRadius = 36.0;

  /// Subtle `1px` translucent white border (`#33FFFFFF`).
  static const Color hairlineBorderColor = Color(0x33FFFFFF);

  /// Dimmed opacity for non-hidden restricted state (`C1684ch.java:384`: `setAlpha(0.3f)`).
  static const double restrictedAlpha = 0.3;

  /// Warning accent tint for age-assurance badge (`animated_av_button.xml:34`).
  static const Color verificationBadgeColor = Color(0xFFFFB74D);

  /// Exact button label strings (`R.string.av_switch_to_video` / `av_switch_to_audio`).
  static const String switchToVideoLabel = 'Switch to video';
  static const String switchToAudioLabel = 'Switch to audio';

  /// Current resolved switch availability state.
  final VideoSwitchAvailability availability;

  /// Invoked when the user taps the active "Switch to video" button.
  final VoidCallback? onSwitchToVideo;

  /// Invoked when the user taps the active "Switch to audio" button.
  final VoidCallback? onSwitchToAudio;

  /// Optional handler invoked when a visible restricted button is tapped
  /// (e.g. to show Spotify's restriction/settings upsell dialog).
  final ValueChanged<VideoSwitchRestricted>? onRestrictedTap;

  /// Whether a switch [SignalCommand] is currently in flight.
  final bool isSwitching;

  /// Enables Spotify's `800ms` delay + `600ms` alpha & vertical slide entrance.
  final bool animateEntrance;

  /// Corner radius of the button surface (defaults to Spotify's `36dp` pill).
  final double borderRadius;

  @override
  State<VideoAudioSwitchButton> createState() => _VideoAudioSwitchButtonState();
}

class _VideoAudioSwitchButtonState extends State<VideoAudioSwitchButton>
    with SingleTickerProviderStateMixin {
  AnimationController? _entranceController;
  Animation<double>? _fadeAnimation;
  Animation<Offset>? _slideAnimation;
  Timer? _revealTimer;

  static bool _isRenderable(VideoSwitchAvailability availability) {
    return switch (availability) {
      VideoSwitchUnavailable() => false,
      CanSwitchToVideo() => true,
      CanSwitchToAudio() => true,
      VideoSwitchRestricted() => !availability.shouldHideButton,
    };
  }

  @override
  void initState() {
    super.initState();
    final controller = AnimationController(
      vsync: this,
      duration: VideoAudioSwitchButton.entranceDuration,
    );
    _entranceController = controller;
    _fadeAnimation = CurvedAnimation(
      parent: controller,
      curve: Curves.easeOutCubic,
    );
    _slideAnimation = Tween<Offset>(
      begin: const Offset(0.0, 0.25),
      end: Offset.zero,
    ).animate(
      CurvedAnimation(
        parent: controller,
        curve: Curves.easeOutCubic,
      ),
    );

    _configureEntranceForCurrentState(controller);
  }

  @override
  void didUpdateWidget(covariant VideoAudioSwitchButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    final controller = _entranceController;
    if (controller == null) {
      return;
    }

    final wasVisible = _isRenderable(oldWidget.availability);
    final isVisible = _isRenderable(widget.availability);

    if (!isVisible) {
      _cancelRevealTimer();
      controller.value = 0.0;
      return;
    }

    if (!widget.animateEntrance) {
      _cancelRevealTimer();
      controller.value = 1.0;
      return;
    }

    if (!wasVisible || oldWidget.animateEntrance != widget.animateEntrance) {
      _scheduleReveal(controller);
    }
  }

  @override
  void dispose() {
    _cancelRevealTimer();
    _entranceController?.dispose();
    _entranceController = null;
    _fadeAnimation = null;
    _slideAnimation = null;
    super.dispose();
  }

  void _configureEntranceForCurrentState(AnimationController controller) {
    if (!_isRenderable(widget.availability)) {
      controller.value = 0.0;
      return;
    }
    if (!widget.animateEntrance) {
      controller.value = 1.0;
      return;
    }
    _scheduleReveal(controller);
  }

  void _scheduleReveal(AnimationController controller) {
    _cancelRevealTimer();
    controller.value = 0.0;
    _revealTimer = Timer(VideoAudioSwitchButton.revealDelay, () {
      _revealTimer = null;
      if (!mounted) {
        return;
      }
      if (_entranceController case final activeController?) {
        unawaited(activeController.forward());
      }
    });
  }

  void _cancelRevealTimer() {
    _revealTimer?.cancel();
    _revealTimer = null;
  }

  @override
  Widget build(BuildContext context) {
    return switch (widget.availability) {
      VideoSwitchUnavailable() => const SizedBox.shrink(),
      CanSwitchToVideo() => _wrapWithEntrance(
        _buildPillButton(
          key: const ValueKey<String>('video_audio_switch_to_video'),
          icon: Icons.smart_display_outlined,
          label: VideoAudioSwitchButton.switchToVideoLabel,
          onTap: widget.isSwitching ? null : widget.onSwitchToVideo,
          dimmed: widget.isSwitching,
          showVerificationBadge: false,
          semanticEnabled: !widget.isSwitching && widget.onSwitchToVideo != null,
        ),
      ),
      CanSwitchToAudio() => _wrapWithEntrance(
        _buildPillButton(
          key: const ValueKey<String>('video_audio_switch_to_audio'),
          icon: Icons.music_note_rounded,
          label: VideoAudioSwitchButton.switchToAudioLabel,
          onTap: widget.isSwitching ? null : widget.onSwitchToAudio,
          dimmed: widget.isSwitching,
          showVerificationBadge: false,
          semanticEnabled: !widget.isSwitching && widget.onSwitchToAudio != null,
        ),
      ),
      final VideoSwitchRestricted restricted => _buildRestricted(restricted),
    };
  }

  Widget _buildRestricted(VideoSwitchRestricted restricted) {
    if (restricted.shouldHideButton) {
      return const SizedBox.shrink();
    }

    final (IconData icon, String label, String keyName) =
        switch (restricted.targetDirection) {
          VideoSwitchDirection.toVideo => (
            Icons.smart_display_outlined,
            VideoAudioSwitchButton.switchToVideoLabel,
            'video_audio_switch_restricted_video',
          ),
          VideoSwitchDirection.toAudio => (
            Icons.music_note_rounded,
            VideoAudioSwitchButton.switchToAudioLabel,
            'video_audio_switch_restricted_audio',
          ),
        };

    final VoidCallback? restrictedCallback = switch (widget.onRestrictedTap) {
      final handler? when !widget.isSwitching => () => handler(restricted),
      _ => null,
    };

    return _wrapWithEntrance(
      Opacity(
        opacity: VideoAudioSwitchButton.restrictedAlpha,
        child: _buildPillButton(
          key: ValueKey<String>(keyName),
          icon: icon,
          label: label,
          onTap: restrictedCallback,
          dimmed: true,
          showVerificationBadge: restricted.requiresAgeAssurance,
          semanticEnabled: restrictedCallback != null,
        ),
      ),
    );
  }

  Widget _wrapWithEntrance(Widget child) {
    final fade = _fadeAnimation;
    final slide = _slideAnimation;
    if (fade == null || slide == null) {
      return child;
    }
    return FadeTransition(
      opacity: fade,
      child: SlideTransition(
        position: slide,
        child: child,
      ),
    );
  }

  Widget _buildPillButton({
    required Key key,
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
    required bool dimmed,
    required bool showVerificationBadge,
    required bool semanticEnabled,
  }) {
    final radius = BorderRadius.circular(widget.borderRadius);
    return Semantics(
      button: true,
      enabled: semanticEnabled,
      label: label,
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: VideoAudioSwitchButton.minTouchTargetHeight,
          minWidth: VideoAudioSwitchButton.minTouchTargetHeight,
        ),
        child: Material(
          key: key,
          color: ConnectEncoreTheme.videoSurfaceBackground,
          shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: const BorderSide(
              color: VideoAudioSwitchButton.hairlineBorderColor,
              width: 1.0,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            borderRadius: radius,
            splashColor: ConnectEncoreTheme.tintedPress,
            highlightColor: ConnectEncoreTheme.tintedBase,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14.0, vertical: 10.0),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Icon(
                    icon,
                    size: 18.0,
                    color: dimmed
                        ? ConnectEncoreTheme.textSubdued
                        : ConnectEncoreTheme.textBase,
                  ),
                  const SizedBox(width: 8.0),
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ConnectEncoreTheme.bodySmall13Bold.copyWith(
                      color: dimmed
                          ? ConnectEncoreTheme.textSubdued
                          : ConnectEncoreTheme.textBase,
                    ),
                  ),
                  if (showVerificationBadge) ...<Widget>[
                    const SizedBox(width: 4.0),
                    const Icon(
                      Icons.error_outline,
                      size: 12.0,
                      color: VideoAudioSwitchButton.verificationBadgeColor,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
