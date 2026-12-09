import 'package:flutter/material.dart';

/// Shared Figma-precision dark color tokens for the drawer Settings module.
///
/// Enforces zero purple gradients, flat high-contrast OLED dark surfaces,
/// and consistent semantic accents across the Hub and all sub-screens.
abstract final class SettingsColors {
  static const Color scaffold = Color(0xFF121212);
  static const Color groupSurface = Color(0xFF181818);
  static const Color surfaceElevated = Color(0xFF222222);
  static const Color surfacePressed = Color(0xFF262626);
  static const Color border = Color(0xFF262626);
  static const Color divider = Color(0xFF202020);
  static const Color onlineAccent = Color(0xFF1ED760);
  static const Color offlineAccent = Color(0xFFF5A623);
  static const Color cacheNeutral = Color(0xFF8A8A8A);
  static const Color danger = Color(0xFFE91429);
  static const Color textPrimary = Color(0xFFFFFFFF);
  static const Color textSecondary = Color(0xFFB3B3B3);
  static const Color textMuted = Color(0xFF767676);
  static const Color switchTrackOff = Color(0xFF2A2A2A);
  static const Color switchOutlineOff = Color(0xFF424242);
}

/// Consistent spacing, geometry, and typography constants for Settings UI.
abstract final class SettingsMetrics {
  static const double screenHorizontalPadding = 16.0;
  static const double sectionGap = 24.0;
  static const double groupGap = 12.0;
  static const double radiusCard = 8.0;
  static const double radiusBadge = 6.0;
  static const double radiusTag = 4.0;
  static const double radiusSheetTop = 12.0;
  static const double borderWidth = 1.0;
  static const double minRowHeight = 58.0;
  static const double badgeSize = 36.0;
  static const double iconDividerInset = 66.0;
  static const double defaultDividerInset = 16.0;

  static final BorderRadius cardBorderRadius =
      BorderRadius.circular(radiusCard);
  static final BorderRadius badgeBorderRadius =
      BorderRadius.circular(radiusBadge);
  static final BorderRadius tagBorderRadius = BorderRadius.circular(radiusTag);
}

/// Shared display formatters for Settings readouts.
abstract final class SettingsFormatters {
  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0.0 MB';
    final mb = bytes / (1024 * 1024);
    if (mb < 1.0) {
      final kb = (bytes / 1024).round();
      return '$kb KB';
    }
    if (mb >= 1024.0) {
      final gb = mb / 1024.0;
      return '${gb.toStringAsFixed(1)} GB';
    }
    return '${mb.toStringAsFixed(1)} MB';
  }

  static String formatCatalogue(String catalogue) {
    final trimmed = catalogue.trim();
    if (trimmed.isEmpty) return 'Free';
    return trimmed[0].toUpperCase() + trimmed.substring(1).toLowerCase();
  }
}
