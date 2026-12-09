import 'package:equatable/equatable.dart';
import 'package:flutter/material.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool.dart';
import 'package:musify_mu/features/home_feed/domain/models/traits.dart';
import 'package:musify_mu/features/home_feed/presentation/extensions/spotify_entity_presentation.dart';
import 'package:musify_mu/features/player/data/mappers/color_lyrics_mapper.dart';
import 'package:musify_mu/features/player/domain/models/lyrics/lyrics.dart';

/// Parses a protobuf signed-32-bit ARGB color integer into a Flutter [Color].
Color parseProtoColor(
  int rawValue, {
  Color defaultColor = const Color(0xFF242424),
}) {
  return ColorLyricsMapper.parseProtoColor(
    rawValue,
    defaultColor: defaultColor,
  );
}

/// Resolved palette tokens used by both [PlayerLyricsSection] and
/// [FullscreenLyricsScreen], preserving Musify's `VisualIdentityTrait`-first
/// color resolution hierarchy.
@immutable
final class LyricsSurfacePalette extends Equatable {
  final Color startBackground;
  final Color endBackground;
  final Color highlightColor;
  final Color inactiveColor;
  final Color pastColor;
  final Color actionBackground;
  final Color actionForeground;

  const LyricsSurfacePalette({
    required this.startBackground,
    required this.endBackground,
    required this.highlightColor,
    required this.inactiveColor,
    required this.pastColor,
    required this.actionBackground,
    required this.actionForeground,
  });

  @override
  List<Object?> get props => <Object?>[
    startBackground,
    endBackground,
    highlightColor,
    inactiveColor,
    pastColor,
    actionBackground,
    actionForeground,
  ];
}

/// Resolves [LyricsSurfacePalette] using the established priority hierarchy:
/// 1. First-party [VisualIdentityTrait] (`higherContrast` -> `preferredCardPalette`)
/// 2. Endpoint [LyricsColorScheme] (`ColorData` fallback)
/// 3. Caller [fallbackBackgroundColor] or Spotify default slate surface.
abstract final class LyricsPaletteResolver {
  static const Color defaultStartColor = Color(0xFF353535);
  static const Color defaultEndColor = Color(0xFF565656);
  static const Color defaultInactiveColor = Color(0xFFCDCDCD);

  static LyricsSurfacePalette resolve({
    VisualIdentityTrait? visualIdentity,
    TrackLyrics? lyrics,
    Color? fallbackBackgroundColor,
  }) {
    final palette = visualIdentity?.preferredCardPalette;
    final Color startBg;
    final Color endBg;
    final Color highlightColor;
    final Color inactiveColor;

    if (palette != null) {
      startBg = palette.backgroundBaseColor;
      endBg = palette.backgroundTintedBaseColor;
      highlightColor = palette.textBaseColor;
      inactiveColor = palette.textSubduedColor;
    } else if (lyrics?.metadata.colorScheme case final scheme?) {
      startBg = scheme.background;
      endBg = switch (Color.lerp(scheme.background, Colors.black, 0.18)) {
        final c? => c,
        null => scheme.background,
      };
      highlightColor = scheme.highlightText;
      inactiveColor = scheme.text;
    } else {
      startBg = switch (fallbackBackgroundColor) {
        final bg? => bg,
        null => defaultStartColor,
      };
      endBg = switch (fallbackBackgroundColor) {
        final bg? => switch (Color.lerp(bg, Colors.black, 0.18)) {
          final c? => c,
          null => bg,
        },
        null => defaultEndColor,
      };
      highlightColor = Colors.white;
      inactiveColor = defaultInactiveColor;
    }

    final isLightSurface =
        ThemeData.estimateBrightnessForColor(startBg) == Brightness.light;
    final pastColor = highlightColor.withValues(alpha: 0.48);
    final actionBg = isLightSurface
        ? Colors.black.withValues(alpha: 0.88)
        : Colors.white;
    final actionFg = isLightSurface ? Colors.white : Colors.black;

    return LyricsSurfacePalette(
      startBackground: startBg,
      endBackground: endBg,
      highlightColor: highlightColor,
      inactiveColor: inactiveColor,
      pastColor: pastColor,
      actionBackground: actionBg,
      actionForeground: actionFg,
    );
  }
}

/// Shared reactive helper connecting [DataPool] entity watches to
/// [VisualIdentityTrait] without duplicating stream boilerplate or recreating
/// streams inside `build()`.
class VisualIdentityTraitBuilder extends StatefulWidget {
  final DataPool? dataPool;
  final String trackUri;
  final Widget Function(BuildContext context, VisualIdentityTrait? visual)
  builder;

  const VisualIdentityTraitBuilder({
    super.key,
    required this.dataPool,
    required this.trackUri,
    required this.builder,
  });

  @override
  State<VisualIdentityTraitBuilder> createState() =>
      _VisualIdentityTraitBuilderState();
}

class _VisualIdentityTraitBuilderState
    extends State<VisualIdentityTraitBuilder> {
  Stream<Map<String, Trait>>? _entityStream;
  VisualIdentityTrait? _initialTrait;

  @override
  void initState() {
    super.initState();
    _bindStream();
  }

  @override
  void didUpdateWidget(covariant VisualIdentityTraitBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.dataPool, widget.dataPool) ||
        oldWidget.trackUri.trim() != widget.trackUri.trim()) {
      _bindStream();
    }
  }

  void _bindStream() {
    final pool = widget.dataPool;
    final uri = widget.trackUri.trim();
    if (pool == null || uri.isEmpty) {
      _entityStream = null;
      _initialTrait = null;
      return;
    }
    _initialTrait = pool.getTrait<VisualIdentityTrait>(uri);
    _entityStream = pool.watchEntity(uri);
  }

  @override
  Widget build(BuildContext context) {
    final stream = _entityStream;
    if (stream == null) {
      return widget.builder(context, null);
    }

    return StreamBuilder<Map<String, Trait>>(
      stream: stream,
      builder: (context, snapshot) {
        final liveTrait = snapshot.data?['$VisualIdentityTrait'];
        final resolved = liveTrait is VisualIdentityTrait
            ? liveTrait
            : _initialTrait;
        return widget.builder(context, resolved);
      },
    );
  }
}
