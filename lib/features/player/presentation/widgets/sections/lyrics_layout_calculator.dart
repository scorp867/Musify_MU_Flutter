import 'package:flutter/material.dart';
import 'package:musify_mu/features/player/domain/models/lyrics/lyrics.dart';

/// Shared geometry cache for accurately scrolling variable-height wrapped
/// lyric lists to any arbitrary line index (even unmounted far-away lines).
final class LyricsLayoutMetrics {
  final List<double> itemOffsets;
  final List<double> itemHeights;
  final double totalContentHeight;

  const LyricsLayoutMetrics({
    required this.itemOffsets,
    required this.itemHeights,
    required this.totalContentHeight,
  });

  /// Computes cumulative offsets for [lines] at [maxWidth] using [TextPainter].
  factory LyricsLayoutMetrics.measure({
    required List<LyricLine> lines,
    required double maxWidth,
    required TextStyle mainStyle,
    required TextStyle altStyle,
    required double itemVerticalPadding,
    required double lineGap,
    required TextScaler textScaler,
    required bool mainIsRtl,
    String? Function(int index)? alternativeTextAt,
    bool alternativeIsRtl = false,
  }) {
    if (lines.isEmpty || maxWidth <= 0) {
      return const LyricsLayoutMetrics(
        itemOffsets: <double>[],
        itemHeights: <double>[],
        totalContentHeight: 0,
      );
    }

    final mainDir = mainIsRtl ? TextDirection.rtl : TextDirection.ltr;
    final altDir = alternativeIsRtl ? TextDirection.rtl : TextDirection.ltr;
    final offsets = List<double>.filled(lines.length, 0.0, growable: false);
    final heights = List<double>.filled(lines.length, 0.0, growable: false);

    double cursor = 0.0;
    final mainPainter = TextPainter(
      textDirection: mainDir,
      textScaler: textScaler,
    );
    final altPainter = TextPainter(
      textDirection: altDir,
      textScaler: textScaler,
    );

    for (int i = 0; i < lines.length; i++) {
      offsets[i] = cursor;
      final mainText = lines[i].displayWords;
      mainPainter.text = TextSpan(text: mainText, style: mainStyle);
      mainPainter.layout(maxWidth: maxWidth);
      double itemHeight = mainPainter.height + itemVerticalPadding * 2;

      final altText = alternativeTextAt?.call(i)?.trim();
      if (altText != null && altText.isNotEmpty) {
        altPainter.text = TextSpan(text: altText, style: altStyle);
        altPainter.layout(maxWidth: maxWidth);
        itemHeight += 4.0 + altPainter.height;
      }

      heights[i] = itemHeight;
      cursor += itemHeight + lineGap;
    }

    mainPainter.dispose();
    altPainter.dispose();

    return LyricsLayoutMetrics(
      itemOffsets: offsets,
      itemHeights: heights,
      totalContentHeight: cursor,
    );
  }

  /// Target vertical scroll offset centering [index] around [focalFraction] of
  /// [viewportHeight], bounded strictly to `[0.0, maxScrollExtent]`.
  double scrollOffsetForLine({
    required int index,
    required double viewportHeight,
    required double maxScrollExtent,
    double focalFraction = 0.28,
    double headerExtent = 0.0,
  }) {
    if (index < 0 || index >= itemOffsets.length || viewportHeight <= 0) {
      return 0.0;
    }
    final itemCenter =
        headerExtent + itemOffsets[index] + itemHeights[index] * 0.5;
    final desired = itemCenter - viewportHeight * focalFraction;
    if (desired <= 0.0) {
      return 0.0;
    }
    if (desired >= maxScrollExtent) {
      return maxScrollExtent;
    }
    return desired;
  }
}
