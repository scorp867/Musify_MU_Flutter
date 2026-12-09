import 'package:equatable/equatable.dart';
import 'package:flutter/material.dart';
import 'package:musify_mu/features/player/domain/models/lyrics/lyrics.dart';
import 'package:musify_mu/features/player/domain/services/lyrics_sync_engine.dart';

/// Controls how optional [LyricsAlternative] scripts are rendered alongside or
/// instead of the track's primary lyrics script.
@immutable
sealed class LyricsScriptMode extends Equatable {
  const LyricsScriptMode();
}

/// Renders only the primary lyrics lines.
@immutable
final class OriginalScriptMode extends LyricsScriptMode {
  const OriginalScriptMode();

  @override
  List<Object?> get props => const <Object?>[];
}

/// Replaces displayed lines with the aligned alternative script at [alternativeIndex]
/// while preserving playback synchronization and seek timestamps.
@immutable
final class AlternativeOnlyScriptMode extends LyricsScriptMode {
  final int alternativeIndex;

  const AlternativeOnlyScriptMode(this.alternativeIndex);

  @override
  List<Object?> get props => <Object?>[alternativeIndex];
}

/// Renders the primary script with the aligned alternative script directly
/// underneath each line (e.g., original kanji + romanized reading).
@immutable
final class InterlinearScriptMode extends LyricsScriptMode {
  final int alternativeIndex;

  const InterlinearScriptMode(this.alternativeIndex);

  @override
  List<Object?> get props => <Object?>[alternativeIndex];
}

/// Resolved presentation text and directionality for a line index given a
/// [LyricsScriptMode].
@immutable
final class ResolvedLineText extends Equatable {
  final String primaryText;
  final bool primaryIsRtl;
  final bool allowSyllableHighlight;
  final String? secondaryText;
  final bool secondaryIsRtl;

  const ResolvedLineText({
    required this.primaryText,
    required this.primaryIsRtl,
    required this.allowSyllableHighlight,
    this.secondaryText,
    this.secondaryIsRtl = false,
  });

  /// Resolves display strings and directionalities for line [index] in [lyrics].
  static ResolvedLineText resolve({
    required TrackLyrics lyrics,
    required int index,
    required LyricsScriptMode mode,
  }) {
    final line = lyrics.lines[index];
    final alts = lyrics.metadata.alternatives;
    final defaultText = line.displayWords;
    final defaultRtl = lyrics.metadata.isRtlLanguage;

    return switch (mode) {
      OriginalScriptMode() => ResolvedLineText(
        primaryText: defaultText,
        primaryIsRtl: defaultRtl,
        allowSyllableHighlight: true,
      ),
      AlternativeOnlyScriptMode(:final alternativeIndex) => () {
        if (alternativeIndex < 0 || alternativeIndex >= alts.length) {
          return ResolvedLineText(
            primaryText: defaultText,
            primaryIsRtl: defaultRtl,
            allowSyllableHighlight: true,
          );
        }
        final alt = alts[alternativeIndex];
        final altLine = alt.lineAt(index);
        if (altLine == null) {
          return ResolvedLineText(
            primaryText: defaultText,
            primaryIsRtl: defaultRtl,
            allowSyllableHighlight: true,
          );
        }
        final resolvedAlt = altLine.trim().isEmpty
            ? LyricLine.instrumentalGlyph
            : altLine;
        return ResolvedLineText(
          primaryText: resolvedAlt,
          primaryIsRtl: alt.isRtlLanguage,
          // Syllable character offsets apply strictly to primary words.
          allowSyllableHighlight: false,
        );
      }(),
      InterlinearScriptMode(:final alternativeIndex) => () {
        if (alternativeIndex < 0 || alternativeIndex >= alts.length) {
          return ResolvedLineText(
            primaryText: defaultText,
            primaryIsRtl: defaultRtl,
            allowSyllableHighlight: true,
          );
        }
        final alt = alts[alternativeIndex];
        final altLine = alt.lineAt(index)?.trim();
        return ResolvedLineText(
          primaryText: defaultText,
          primaryIsRtl: defaultRtl,
          allowSyllableHighlight: true,
          secondaryText: (altLine == null || altLine.isEmpty) ? null : altLine,
          secondaryIsRtl: alt.isRtlLanguage,
        );
      }(),
    };
  }

  /// Resolves the secondary line text at [index], or `null` when none applies.
  static String? secondaryTextAt({
    required TrackLyrics lyrics,
    required int index,
    required LyricsScriptMode mode,
  }) {
    return resolve(lyrics: lyrics, index: index, mode: mode).secondaryText;
  }

  /// Produces the next script mode when cycling through Original / Alternatives
  /// on compact controls.
  static LyricsScriptMode cycleNext({
    required TrackLyrics lyrics,
    required LyricsScriptMode current,
  }) {
    final alts = lyrics.metadata.alternatives;
    if (alts.isEmpty) {
      return const OriginalScriptMode();
    }
    return switch (current) {
      OriginalScriptMode() => const AlternativeOnlyScriptMode(0),
      AlternativeOnlyScriptMode(:final alternativeIndex) =>
        InterlinearScriptMode(alternativeIndex),
      InterlinearScriptMode(:final alternativeIndex) =>
        alternativeIndex + 1 < alts.length
            ? AlternativeOnlyScriptMode(alternativeIndex + 1)
            : const OriginalScriptMode(),
    };
  }

  /// Human-readable short badge label describing [mode].
  static String shortLabel({
    required TrackLyrics lyrics,
    required LyricsScriptMode mode,
  }) {
    final alts = lyrics.metadata.alternatives;
    return switch (mode) {
      OriginalScriptMode() => 'Orig',
      AlternativeOnlyScriptMode(:final alternativeIndex) =>
        alternativeIndex >= 0 && alternativeIndex < alts.length
            ? alts[alternativeIndex].language
            : 'Alt',
      InterlinearScriptMode(:final alternativeIndex) =>
        alternativeIndex >= 0 && alternativeIndex < alts.length
            ? '+${alts[alternativeIndex].language}'
            : '+Alt',
    };
  }

  @override
  List<Object?> get props => <Object?>[
    primaryText,
    primaryIsRtl,
    allowSyllableHighlight,
    secondaryText,
    secondaryIsRtl,
  ];
}

/// Shared lyric line renderer supporting synchronized phase styling,
/// progressive syllable highlighting, `'♪'` instrumental display,
/// bidirectional RTL alignment, optional alternative script sub-line, and
/// seek tap affordance.
class SyncedLyricLineView extends StatelessWidget {
  final LyricLine line;
  final ResolvedLineText resolvedText;
  final LyricsLinePhase phase;
  final int highlightedCharCount;
  final Color highlightColor;
  final Color inactiveColor;
  final Color pastColor;
  final double fontSize;
  final FontWeight activeFontWeight;
  final FontWeight inactiveFontWeight;
  final bool enableActiveScale;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;

  const SyncedLyricLineView({
    super.key,
    required this.line,
    required this.resolvedText,
    required this.phase,
    required this.highlightedCharCount,
    required this.highlightColor,
    required this.inactiveColor,
    required this.pastColor,
    required this.fontSize,
    this.activeFontWeight = FontWeight.w700,
    this.inactiveFontWeight = FontWeight.w700,
    this.enableActiveScale = false,
    this.padding = const EdgeInsets.symmetric(vertical: 8),
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isActive = phase == LyricsLinePhase.active;
    final isRtl = resolvedText.primaryIsRtl;
    final mainDirection = isRtl ? TextDirection.rtl : TextDirection.ltr;
    final mainAlign = isRtl ? TextAlign.right : TextAlign.left;
    final displayText = resolvedText.primaryText;

    final Color resolvedColor = switch (phase) {
      LyricsLinePhase.active => highlightColor,
      LyricsLinePhase.unsynced => highlightColor.withValues(alpha: 0.92),
      LyricsLinePhase.past => pastColor,
      LyricsLinePhase.future => inactiveColor,
    };

    final baseStyle = TextStyle(
      color: resolvedColor,
      fontSize: fontSize,
      fontWeight: isActive ? activeFontWeight : inactiveFontWeight,
      height: 1.32,
      letterSpacing: -0.2,
    );

    final Widget primaryTextWidget;
    if (isActive &&
        resolvedText.allowSyllableHighlight &&
        line is SyllableSyncedLyricLine &&
        !line.isInstrumental &&
        highlightedCharCount < displayText.length) {
      final (sung, upcoming) = LyricsSyncEngine.splitHighlightedText(
        displayText,
        highlightedCharCount,
      );
      final upcomingColor = inactiveColor.withValues(alpha: 0.56);
      primaryTextWidget = Text.rich(
        TextSpan(
          children: <InlineSpan>[
            if (sung.isNotEmpty)
              TextSpan(
                text: sung,
                style: baseStyle.copyWith(color: highlightColor),
              ),
            if (upcoming.isNotEmpty)
              TextSpan(
                text: upcoming,
                style: baseStyle.copyWith(color: upcomingColor),
              ),
          ],
        ),
        textDirection: mainDirection,
        textAlign: mainAlign,
      );
    } else {
      primaryTextWidget = AnimatedDefaultTextStyle(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        style: baseStyle,
        child: Text(
          displayText,
          textDirection: mainDirection,
          textAlign: mainAlign,
        ),
      );
    }

    final secondary = resolvedText.secondaryText?.trim();
    final hasSecondary = secondary != null && secondary.isNotEmpty;
    final altDirection = resolvedText.secondaryIsRtl
        ? TextDirection.rtl
        : TextDirection.ltr;
    final altAlign = resolvedText.secondaryIsRtl
        ? TextAlign.right
        : TextAlign.left;
    final altColor = isActive
        ? highlightColor.withValues(alpha: 0.85)
        : resolvedColor.withValues(alpha: 0.78);

    Widget content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: isRtl
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      children: <Widget>[
        primaryTextWidget,
        if (hasSecondary) ...<Widget>[
          const SizedBox(height: 4),
          AnimatedDefaultTextStyle(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            style: TextStyle(
              color: altColor,
              fontSize: fontSize * 0.72,
              fontWeight: FontWeight.w500,
              height: 1.25,
            ),
            child: Text(
              secondary,
              textDirection: altDirection,
              textAlign: altAlign,
            ),
          ),
        ],
      ],
    );

    if (enableActiveScale) {
      content = AnimatedScale(
        scale: isActive ? 1.0 : 0.96,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
        alignment: isRtl ? Alignment.centerRight : Alignment.centerLeft,
        child: content,
      );
    }

    final padded = Padding(
      padding: padding,
      child: Align(
        alignment: isRtl ? Alignment.centerRight : Alignment.centerLeft,
        child: content,
      ),
    );

    if (onTap == null) {
      return padded;
    }

    return Semantics(
      button: true,
      selected: isActive,
      label: displayText,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44.0),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: onTap,
            child: padded,
          ),
        ),
      ),
    );
  }
}
