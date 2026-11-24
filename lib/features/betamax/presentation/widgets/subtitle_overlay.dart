import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models/subtitle.dart';
import '../../domain/models/subtitle_cue.dart';
import '../theme/betamax_video_tokens.dart';

/// Preference keys matching Spotify's Esperanto subtitle persistence (`o1d.java`, `m1d.java`).
abstract final class SubtitlePreferenceKeys {
  static const String subtitlesKey = 'video.subtitles';
  static const String closedCaptionsKey = 'video.subtitles_cc';

  /// Persists [subtitle] (or clears when `null`) to [prefs].
  static Future<void> persistSubtitleSelection(
    SharedPreferences prefs,
    Subtitle? subtitle,
  ) async {
    if (subtitle == null) {
      await prefs.remove(subtitlesKey);
      await prefs.setBool(closedCaptionsKey, false);
      return;
    }
    await prefs.setString(subtitlesKey, subtitle.languageCode);
    await prefs.setBool(closedCaptionsKey, subtitle.isClosedCaption);
  }

  /// Restores the previously persisted subtitle preference from [prefs], or `null` when off.
  static Subtitle? loadSavedSubtitle(SharedPreferences prefs) {
    final languageCode = prefs.getString(subtitlesKey);
    if (languageCode == null || languageCode.trim().isEmpty) {
      return null;
    }
    final isClosedCaption = prefs.getBool(closedCaptionsKey) == true;
    return Subtitle(
      languageCode: languageCode.trim(),
      isClosedCaption: isClosedCaption,
    );
  }
}

/// Renders active Media3 [SubtitleCue]s with Spotify's exact `a1d` default caption styling
/// (`#FFFFFFFF` foreground text over `#FF000000` opaque background box, `8dp x 3dp` padding),
/// honoring cue `alignment`, `line`, `position`, and `size` (`subtitle_view.xml`, `c9a1.java`).
class SubtitleOverlay extends StatelessWidget {
  const SubtitleOverlay({
    required this.cues,
    this.padding = const EdgeInsets.symmetric(horizontal: 16.0, vertical: 12.0),
    this.textStyle,
    this.foregroundColor = BetamaxVideoTokens.subtitleForeground,
    this.backgroundColor = BetamaxVideoTokens.subtitleBackground,
    super.key,
  });

  final List<SubtitleCue> cues;
  final EdgeInsetsGeometry padding;
  final TextStyle? textStyle;
  final Color foregroundColor;
  final Color backgroundColor;

  @override
  Widget build(BuildContext context) {
    if (cues.isEmpty) {
      return const SizedBox.shrink();
    }

    final resolvedStyle = switch (textStyle) {
      final custom? => custom.copyWith(color: foregroundColor),
      null => BetamaxVideoTokens.subtitleCueText.copyWith(
        color: foregroundColor,
      ),
    };

    final hasExplicitPositioning = cues.any(
      (cue) => cue.line != null || cue.position != null,
    );

    if (!hasExplicitPositioning) {
      return IgnorePointer(
        child: Padding(
          padding: padding,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (var index = 0; index < cues.length; index++)
                  _buildStackedCue(
                    cue: cues[index],
                    index: index,
                    style: resolvedStyle,
                  ),
              ],
            ),
          ),
        ),
      );
    }

    return IgnorePointer(
      child: Padding(
        padding: padding,
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final maxWidth = constraints.maxWidth;
            final maxHeight = constraints.maxHeight;
            return Stack(
              fit: StackFit.expand,
              children: <Widget>[
                for (var index = 0; index < cues.length; index++)
                  _buildPositionedCue(
                    cue: cues[index],
                    index: index,
                    style: resolvedStyle,
                    maxWidth: maxWidth,
                    maxHeight: maxHeight,
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildStackedCue({
    required SubtitleCue cue,
    required int index,
    required TextStyle style,
  }) {
    final textAlign = _resolveTextAlign(cue.alignment);
    final alignment = _resolveHorizontalAlignment(cue.alignment);
    final sizeFraction = _resolveSizeFraction(cue.size);

    return Padding(
      key: ValueKey<String>('subtitle_cue_${index}_${cue.text}'),
      padding: EdgeInsets.only(top: index == 0 ? 0.0 : 4.0),
      child: Align(
        alignment: alignment,
        child: FractionallySizedBox(
          widthFactor: sizeFraction,
          child: Align(
            alignment: alignment,
            child: _CueBox(
              text: cue.text,
              textAlign: textAlign,
              style: style,
              backgroundColor: backgroundColor,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPositionedCue({
    required SubtitleCue cue,
    required int index,
    required TextStyle style,
    required double maxWidth,
    required double maxHeight,
  }) {
    final textAlign = _resolveTextAlign(cue.alignment);
    final sizeFraction = _resolveSizeFraction(cue.size);
    final boxWidth = sizeFraction == null
        ? maxWidth
        : math.max(0.0, math.min(maxWidth * sizeFraction, maxWidth));

    final rawLine = cue.line;
    final double verticalFraction;
    if (rawLine == null) {
      verticalFraction = 0.88;
    } else if (rawLine < 0.0) {
      // Negative line numbers anchor from bottom (WebVTT / Media3 convention).
      verticalFraction = math.max(0.0, math.min(1.0 + (rawLine * 0.08), 0.92));
    } else if (rawLine <= 1.0) {
      verticalFraction = math.max(0.0, math.min(rawLine, 0.92));
    } else {
      // Integer line index fallback (e.g. 0..10 lines down from top).
      verticalFraction = math.max(0.0, math.min(rawLine * 0.08, 0.92));
    }

    final rawPosition = cue.position;
    final horizontalFraction = rawPosition == null
        ? 0.5
        : math.max(0.0, math.min(rawPosition, 1.0));

    final left = math.max(
      0.0,
      math.min(
        (maxWidth * horizontalFraction) - (boxWidth / 2.0),
        maxWidth - boxWidth,
      ),
    );
    final top = math.max(0.0, math.min(maxHeight * verticalFraction, maxHeight));

    return Positioned(
      key: ValueKey<String>('subtitle_cue_pos_${index}_${cue.text}'),
      left: left,
      top: top,
      width: boxWidth,
      child: Align(
        alignment: _resolveHorizontalAlignment(cue.alignment),
        child: _CueBox(
          text: cue.text,
          textAlign: textAlign,
          style: style,
          backgroundColor: backgroundColor,
        ),
      ),
    );
  }

  static TextAlign _resolveTextAlign(String? alignment) {
    if (alignment == null) {
      return TextAlign.center;
    }
    final normalized = alignment.trim().toLowerCase();
    if (normalized == 'left' ||
        normalized == 'start' ||
        normalized == 'align_normal') {
      return TextAlign.left;
    }
    if (normalized == 'right' ||
        normalized == 'end' ||
        normalized == 'align_opposite') {
      return TextAlign.right;
    }
    return TextAlign.center;
  }

  static Alignment _resolveHorizontalAlignment(String? alignment) {
    final textAlign = _resolveTextAlign(alignment);
    return switch (textAlign) {
      TextAlign.left || TextAlign.start => Alignment.centerLeft,
      TextAlign.right || TextAlign.end => Alignment.centerRight,
      TextAlign.center || TextAlign.justify => Alignment.center,
    };
  }

  static double? _resolveSizeFraction(double? size) {
    if (size == null || size <= 0.0) {
      return null;
    }
    return math.max(0.1, math.min(size, 1.0));
  }
}

class _CueBox extends StatelessWidget {
  const _CueBox({
    required this.text,
    required this.textAlign,
    required this.style,
    required this.backgroundColor,
  });

  final String text;
  final TextAlign textAlign;
  final TextStyle style;
  final Color backgroundColor;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(2.0),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 3.0),
        child: Text(
          text,
          textAlign: textAlign,
          style: style,
        ),
      ),
    );
  }
}

/// Spotify Encore dark modal bottom sheet for choosing Off or any available [Subtitle]
/// track (`y7a1.java`, `v89.java`), persisting `"video.subtitles"` and `"video.subtitles_cc"`.
class SubtitleSelectorSheet extends StatelessWidget {
  const SubtitleSelectorSheet({
    required this.availableSubtitles,
    required this.onSubtitleSelected,
    this.selectedSubtitle,
    this.sharedPreferences,
    this.popOnSelect = true,
    super.key,
  });

  final List<Subtitle> availableSubtitles;
  final Subtitle? selectedSubtitle;
  final ValueChanged<Subtitle?> onSubtitleSelected;
  final SharedPreferences? sharedPreferences;
  final bool popOnSelect;

  /// Presents [SubtitleSelectorSheet] as an Encore dark modal bottom sheet.
  static Future<void> show(
    BuildContext context, {
    required List<Subtitle> availableSubtitles,
    required ValueChanged<Subtitle?> onSubtitleSelected,
    Subtitle? selectedSubtitle,
    SharedPreferences? sharedPreferences,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      backgroundColor: BetamaxVideoTokens.backgroundBase,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16.0)),
      ),
      builder: (BuildContext sheetContext) {
        return SubtitleSelectorSheet(
          availableSubtitles: availableSubtitles,
          selectedSubtitle: selectedSubtitle,
          onSubtitleSelected: onSubtitleSelected,
          sharedPreferences: sharedPreferences,
        );
      },
    );
  }

  Future<void> _selectSubtitle(BuildContext context, Subtitle? subtitle) async {
    final prefs = sharedPreferences ?? await SharedPreferences.getInstance();
    await SubtitlePreferenceKeys.persistSubtitleSelection(prefs, subtitle);
    onSubtitleSelected(subtitle);
    if (popOnSelect && context.mounted) {
      Navigator.of(context).maybePop();
    }
  }

  bool _isSelected(Subtitle candidate) {
    final current = selectedSubtitle;
    if (current == null) {
      return false;
    }
    return current.languageCode == candidate.languageCode &&
        current.isClosedCaption == candidate.isClosedCaption;
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Material(
        color: BetamaxVideoTokens.backgroundBase,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16.0)),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.only(top: 10.0, bottom: 16.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Center(
                child: Container(
                  width: 36.0,
                  height: 4.0,
                  decoration: BoxDecoration(
                    color: BetamaxVideoTokens.dragHandle,
                    borderRadius: BorderRadius.circular(2.0),
                  ),
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(20.0, 16.0, 20.0, 8.0),
                child: Text(
                  'Subtitles & Captions',
                  style: BetamaxVideoTokens.sheetHeader,
                ),
              ),
              const Divider(
                height: 1.0,
                thickness: 1.0,
                color: BetamaxVideoTokens.tintedBase,
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: <Widget>[
                    _SubtitleOptionTile(
                      key: const ValueKey<String>('subtitle_option_off'),
                      label: 'Off',
                      isClosedCaption: false,
                      isSelected: selectedSubtitle == null,
                      onTap: () => _selectSubtitle(context, null),
                    ),
                    for (final subtitle in availableSubtitles)
                      _SubtitleOptionTile(
                        key: ValueKey<String>(
                          'subtitle_option_${subtitle.telemetryTag}',
                        ),
                        label: _formatLanguageLabel(subtitle.languageCode),
                        isClosedCaption: subtitle.isClosedCaption,
                        isSelected: _isSelected(subtitle),
                        onTap: () => _selectSubtitle(context, subtitle),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _formatLanguageLabel(String languageCode) {
    final normalized = languageCode.trim();
    if (normalized.isEmpty) {
      return 'Unknown';
    }
    return switch (normalized.toLowerCase()) {
      'en' || 'en-us' => 'English',
      'en-gb' => 'English (UK)',
      'es' || 'es-es' => 'Spanish',
      'es-419' => 'Spanish (Latin America)',
      'fr' => 'French',
      'de' => 'German',
      'pt' || 'pt-br' => 'Portuguese',
      'it' => 'Italian',
      'ja' => 'Japanese',
      'ko' => 'Korean',
      'zh' || 'zh-hans' => 'Chinese (Simplified)',
      'zh-hant' => 'Chinese (Traditional)',
      'hi' => 'Hindi',
      'ar' => 'Arabic',
      _ => normalized.toUpperCase(),
    };
  }
}

class _SubtitleOptionTile extends StatelessWidget {
  const _SubtitleOptionTile({
    required this.label,
    required this.isClosedCaption,
    required this.isSelected,
    required this.onTap,
    super.key,
  });

  final String label;
  final bool isClosedCaption;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: BetamaxVideoTokens.minTouchTargetSize,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 12.0),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Row(
                  children: <Widget>[
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BetamaxVideoTokens.bodyMediumBold.copyWith(
                          color: isSelected
                              ? BetamaxVideoTokens.spotifyGreen
                              : BetamaxVideoTokens.textPrimary,
                          fontWeight: isSelected
                              ? FontWeight.w700
                              : FontWeight.w500,
                        ),
                      ),
                    ),
                    if (isClosedCaption) ...<Widget>[
                      const SizedBox(width: 8.0),
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: BetamaxVideoTokens.surfaceElevated,
                          borderRadius: BorderRadius.circular(4.0),
                          border: Border.all(
                            color: BetamaxVideoTokens.hairlineWhite,
                          ),
                        ),
                        child: const Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: 6.0,
                            vertical: 2.0,
                          ),
                          child: Text(
                            'CC',
                            style: TextStyle(
                              color: BetamaxVideoTokens.textPrimary,
                              fontSize: 10.0,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (isSelected)
                const Icon(
                  Icons.check_rounded,
                  size: 22.0,
                  color: BetamaxVideoTokens.spotifyGreen,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
