import 'package:flutter/material.dart';

/// Exact Spotify Encore dark-theme tokens, gradients, and animation timings
/// verified from decompiled `nowplaying*`, `betamax`, `canvas`, `subtitles`,
/// and `pip` resources (`research_04_ui_surfaces.md`).
@immutable
abstract final class BetamaxVideoTokens {
  // ===========================================================================
  // Colors
  // ===========================================================================

  /// Primary dark background (`@color/gray_7` / `?attr/pasteColorBackground`).
  static const Color backgroundBase = Color(0xFF121212);

  /// Elevated dark card / button / chip surface (`#FF282828`).
  static const Color surfaceElevated = Color(0xFF282828);

  /// Modal bottom sheet surface (`#FF1F1F1F`).
  static const Color sheetSurface = Color(0xFF1F1F1F);

  /// Pure black video surface backing (`@color/black`).
  static const Color videoBackdrop = Color(0xFF000000);

  /// Portrait Video-First 16:9 container backdrop (`@color/black_40`).
  static const Color black40 = Color(0x66000000);

  /// Seek timestamp scrim (`@color/opacity_black_30`).
  static const Color opacityBlack30 = Color(0x4D000000);

  /// NowPlaying overlay gradient center step (`@color/opacity_black_20`).
  static const Color opacityBlack20 = Color(0x33000000);

  /// Dark overlay gradient top step (`@color/opacity_black_50`).
  static const Color opacityBlack50 = Color(0x80000000);

  /// Dark overlay gradient middle step (`@color/opacity_black_70`).
  static const Color opacityBlack70 = Color(0xB3000000);

  /// Minimized video sticky header gradient bottom step (`@color/opacity_black_90`).
  static const Color opacityBlack90 = Color(0xE6000000);

  /// `OverlayHidingGradientBackgroundView` top start color (`@color/bg_gradient_start_color`).
  static const Color gradientStartDark = Color(0x4D121212);

  /// `OverlayHidingGradientBackgroundView` bottom end color (`@color/bg_gradient_end_color`).
  static const Color gradientEndDark = Color(0xFF121212);

  /// Cover art placeholder tint (`@color/bg_cover_art_placeholder`).
  static const Color coverArtPlaceholder = Color(0xFF444444);

  /// Drag handle pill color (`#FF535353`).
  static const Color dragHandle = Color(0xFF535353);

  /// Primary foreground / icon / text color (`#FFFFFFFF`).
  static const Color textPrimary = Color(0xFFFFFFFF);

  /// Subdued secondary text / icon color (`#FFB3B3B3`).
  static const Color textSubdued = Color(0xFFB3B3B3);

  /// Subtle hairline border (`#33FFFFFF`).
  static const Color hairlineWhite = Color(0x33FFFFFF);

  /// Subtle translucent white pill/track fill (`#1AFFFFFF`).
  static const Color tintedBase = Color(0x1AFFFFFF);

  /// Spotify Encore green accent (`#FF1ED760`).
  static const Color spotifyGreen = Color(0xFF1ED760);

  /// Spotify `a1d` default caption foreground (`-1`).
  static const Color subtitleForeground = Color(0xFFFFFFFF);

  /// Spotify `a1d` default caption background (`-16777216`).
  static const Color subtitleBackground = Color(0xFF000000);

  // ===========================================================================
  // Gradients (`res/drawable/nowplaying_*_gradient.xml` & `OverlayHidingGradientBackgroundView`)
  // ===========================================================================

  /// `nowplaying_overlay_gradient.xml`: `#00000000` -> `#33000000` @ 32% -> `#FF121212`.
  static const LinearGradient nowPlayingOverlayGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: <Color>[Color(0x00000000), opacityBlack20, backgroundBase],
    stops: <double>[0.0, 0.32, 1.0],
  );

  /// `nowplaying_minimized_overlay_gradient.xml`: `#00000000` -> `#00000000` @ 50% -> `#E6000000`.
  static const LinearGradient minimizedOverlayGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: <Color>[Color(0x00000000), Color(0x00000000), opacityBlack90],
    stops: <double>[0.0, 0.5, 1.0],
  );

  /// `nowplaying_overlay_gradient_dark.xml`: `#80000000` -> `#B3000000` @ 55% -> `#FF000000`.
  static const LinearGradient overlayDarkGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: <Color>[opacityBlack50, opacityBlack70, videoBackdrop],
    stops: <double>[0.0, 0.55, 1.0],
  );

  /// `OverlayHidingGradientBackgroundView.java`: `#4D121212` -> `#FF121212`.
  static const LinearGradient overlayHidingGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: <Color>[gradientStartDark, gradientEndDark],
  );

  // ===========================================================================
  // Timings & Dimensions
  // ===========================================================================

  /// Delayed buffering spinner threshold (`VideoSurfaceView.java`: `800L` ms).
  static const Duration throbberDelay = Duration(milliseconds: 800);

  /// Control overlay auto-hide countdown (`OverlayHidingFrameLayout.f4918t`: `3500` ms).
  static const Duration overlayAutoHideDuration = Duration(milliseconds: 3500);

  /// Control opacity fade duration (`OverlayHidingFrameLayout.f4917i`: `150` ms).
  static const Duration overlayControlsFadeDuration = Duration(
    milliseconds: 150,
  );

  /// Scrim fade-in transition (`OverlayHidingFrameLayout.java:193`: `20` ms).
  static const Duration overlayScrimFadeInDuration = Duration(milliseconds: 20);

  /// Scrim fade-out transition (`OverlayHidingFrameLayout.java:196`: `200` ms).
  static const Duration overlayScrimFadeOutDuration = Duration(
    milliseconds: 200,
  );

  /// Canvas first-frame alpha reveal (`ucl1.java:49`: `400L` ms).
  static const Duration canvasFirstFrameFadeDuration = Duration(
    milliseconds: 400,
  );

  /// Consecutive multi-tap seek accumulation window (`600` ms).
  static const Duration multitapSeekAccumulationWindow = Duration(
    milliseconds: 600,
  );

  /// Minimum interactive touch target (`48dp`).
  static const double minTouchTargetSize = 48.0;

  /// Exact PiP ad badge corner radius (`pip_ad_label_background.xml`: `6dp`).
  static const double pipAdLabelCornerRadius = 6.0;

  /// Exact PiP ad badge bottom-start margin (`fragment_pip.xml`: `12dp`).
  static const double pipAdLabelMargin = 12.0;

  /// Portrait Video-First aspect ratio (`H,16:9`).
  static const double videoAspectRatio16By9 = 16.0 / 9.0;

  /// Spotify video playback speed presets.
  static const List<double> playbackSpeedPresets = <double>[
    0.5,
    0.75,
    1.0,
    1.25,
    1.5,
    1.75,
    2.0,
    2.5,
    3.0,
  ];

  // ===========================================================================
  // Typography
  // ===========================================================================

  static const TextStyle bodySmallBold = TextStyle(
    color: textPrimary,
    fontSize: 13.0,
    fontWeight: FontWeight.w700,
    height: 1.25,
    fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
  );

  static const TextStyle bodyMediumBold = TextStyle(
    color: textPrimary,
    fontSize: 15.0,
    fontWeight: FontWeight.w700,
    height: 1.25,
  );

  static const TextStyle captionSubdued = TextStyle(
    color: textSubdued,
    fontSize: 12.0,
    fontWeight: FontWeight.w400,
    height: 1.2,
  );

  static const TextStyle captionTabular = TextStyle(
    color: textPrimary,
    fontSize: 12.0,
    fontWeight: FontWeight.w600,
    height: 1.2,
    fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
  );

  static const TextStyle subtitleCueText = TextStyle(
    color: subtitleForeground,
    fontSize: 15.0,
    fontWeight: FontWeight.w500,
    height: 1.3,
  );

  static const TextStyle sheetHeader = TextStyle(
    color: textPrimary,
    fontSize: 18.0,
    fontWeight: FontWeight.w700,
    height: 1.25,
  );

  // ===========================================================================
  // Formatting Helpers
  // ===========================================================================

  /// Formats [milliseconds] as `mm:ss` when under 1 hour, or `h:mm:ss` otherwise.
  static String formatTimestamp(int milliseconds) {
    final safeMs = milliseconds < 0 ? 0 : milliseconds;
    final totalSeconds = safeMs ~/ 1000;
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    final secStr = seconds.toString().padLeft(2, '0');
    if (hours > 0) {
      final minStr = minutes.toString().padLeft(2, '0');
      return '$hours:$minStr:$secStr';
    }
    return '$minutes:$secStr';
  }

  /// Formats a speed multiplier (e.g. `1.0` -> `'1x'`, `1.25` -> `'1.25x'`, `1.5` -> `'1.5x'`).
  static String formatPlaybackSpeed(double speed) {
    final roundedInt = speed.roundToDouble();
    if ((speed - roundedInt).abs() < 0.001) {
      return '${speed.round()}x';
    }
    final formatted = speed.toStringAsFixed(2);
    if (formatted.endsWith('0')) {
      return '${formatted.substring(0, formatted.length - 1)}x';
    }
    return '${formatted}x';
  }
}
