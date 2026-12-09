import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool.dart';
import 'package:musify_mu/features/home_feed/domain/models/traits.dart';
import 'package:musify_mu/features/player/domain/models/lyrics/lyrics.dart';
import 'package:musify_mu/features/player/domain/services/lyrics_sync_engine.dart';

import 'lyrics_color_parser.dart';
import 'lyrics_layout_calculator.dart';
import 'synced_lyric_line_view.dart';

/// Compact live-synced Lyrics preview card in the Now Playing scroll deck.
///
/// Preserves the minimal original header + 5-line typography silhouette while
/// advancing smoothly with playback via [positionListenable].
class PlayerLyricsSection extends StatefulWidget {
  final VoidCallback? onTapHeader;
  final VoidCallback? onShowFullscreen;
  final Color? backgroundColor;
  final TrackLyrics? lyrics;
  final DataPool? dataPool;
  final String trackUri;
  final int activeLineIndex;
  final ValueListenable<Duration>? positionListenable;

  const PlayerLyricsSection({
    super.key,
    this.onTapHeader,
    this.onShowFullscreen,
    this.backgroundColor,
    this.lyrics,
    this.dataPool,
    this.trackUri = '',
    this.activeLineIndex = -1,
    this.positionListenable,
  });

  @override
  State<PlayerLyricsSection> createState() => _PlayerLyricsSectionState();
}

class _PlayerLyricsSectionState extends State<PlayerLyricsSection> {
  static const double _maxBodyHeight = 204.0;
  static const double _lineFontSize = 18.0;
  static const double _lineVerticalPadding = 4.0;
  static const double _lineGap = 4.0;

  final ScrollController _scrollController = ScrollController();

  late LyricsSyncSnapshot _snapshot;
  LyricsLayoutMetrics? _cachedMetrics;
  double? _lastMeasuredWidth;
  TextScaler? _lastTextScaler;
  TrackLyrics? _lastMeasuredLyrics;

  VoidCallback get _openLyricsAction => switch (widget.onShowFullscreen) {
    final cb? => cb,
    null => switch (widget.onTapHeader) {
      final headerCb? => headerCb,
      null => _noop,
    },
  };

  static void _noop() {}

  @override
  void initState() {
    super.initState();
    _snapshot = _computeSnapshot();
    widget.positionListenable?.addListener(_onPositionTick);
    _scheduleScrollToActiveLine(animate: false);
  }

  @override
  void didUpdateWidget(covariant PlayerLyricsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.positionListenable != widget.positionListenable) {
      oldWidget.positionListenable?.removeListener(_onPositionTick);
      widget.positionListenable?.addListener(_onPositionTick);
    }
    final trackChanged = oldWidget.trackUri != widget.trackUri;
    if (trackChanged) {
      _cachedMetrics = null;
      if (_scrollController.hasClients) {
        _scrollController.jumpTo(0.0);
      }
    }
    if (trackChanged ||
        oldWidget.lyrics != widget.lyrics ||
        oldWidget.activeLineIndex != widget.activeLineIndex ||
        oldWidget.positionListenable != widget.positionListenable) {
      final nextSnapshot = _computeSnapshot();
      final lineChanged =
          nextSnapshot.activeLineIndex != _snapshot.activeLineIndex;
      _snapshot = nextSnapshot;
      _cachedMetrics = null;
      if (lineChanged || trackChanged || oldWidget.lyrics != widget.lyrics) {
        _scheduleScrollToActiveLine(animate: !trackChanged);
      }
    }
  }

  @override
  void dispose() {
    widget.positionListenable?.removeListener(_onPositionTick);
    _scrollController.dispose();
    super.dispose();
  }

  LyricsSyncSnapshot _computeSnapshot() {
    final currentLyrics = widget.lyrics;
    if (currentLyrics == null) {
      return const LyricsSyncSnapshot.unsynced();
    }
    if (widget.positionListenable case final listenable?) {
      return LyricsSyncEngine.evaluate(currentLyrics, listenable.value);
    }
    if (!currentLyrics.isSynced) {
      return const LyricsSyncSnapshot.unsynced();
    }
    final idx = widget.activeLineIndex;
    if (idx < 0 || idx >= currentLyrics.lines.length) {
      return const LyricsSyncSnapshot.synced(
        activeLineIndex: -1,
        highlightedCharCount: 0,
        activeLineProgress: 0.0,
      );
    }
    return LyricsSyncSnapshot.synced(
      activeLineIndex: idx,
      highlightedCharCount: currentLyrics.lines[idx].displayWords.length,
      activeLineProgress: 1.0,
    );
  }

  void _onPositionTick() {
    final nextSnapshot = _computeSnapshot();
    if (nextSnapshot.activeLineIndex == _snapshot.activeLineIndex &&
        nextSnapshot.highlightedCharCount == _snapshot.highlightedCharCount &&
        nextSnapshot.isSynced == _snapshot.isSynced) {
      return;
    }
    final lineChanged =
        nextSnapshot.activeLineIndex != _snapshot.activeLineIndex;
    setState(() {
      _snapshot = nextSnapshot;
    });
    if (lineChanged) {
      _scheduleScrollToActiveLine(animate: true);
    }
  }

  void _ensureMetrics({
    required TrackLyrics lyrics,
    required double maxWidth,
    required TextScaler textScaler,
  }) {
    if (_cachedMetrics != null &&
        _lastMeasuredLyrics == lyrics &&
        _lastMeasuredWidth == maxWidth &&
        _lastTextScaler == textScaler) {
      return;
    }

    _lastMeasuredLyrics = lyrics;
    _lastMeasuredWidth = maxWidth;
    _lastTextScaler = textScaler;

    const mainStyle = TextStyle(
      fontSize: _lineFontSize,
      fontWeight: FontWeight.w700,
      height: 1.32,
      letterSpacing: -0.2,
    );
    final altStyle = TextStyle(
      fontSize: _lineFontSize * 0.72,
      fontWeight: FontWeight.w500,
      height: 1.25,
    );

    _cachedMetrics = LyricsLayoutMetrics.measure(
      lines: lyrics.lines,
      maxWidth: maxWidth,
      mainStyle: mainStyle,
      altStyle: altStyle,
      itemVerticalPadding: _lineVerticalPadding,
      lineGap: _lineGap,
      textScaler: textScaler,
      mainIsRtl: lyrics.metadata.isRtlLanguage,
    );
  }

  void _scheduleScrollToActiveLine({required bool animate}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) {
        return;
      }
      final lyrics = widget.lyrics;
      final metrics = _cachedMetrics;
      if (lyrics == null || metrics == null || !lyrics.isSynced) {
        return;
      }
      final targetIndex = _snapshot.activeLineIndex < 0
          ? 0
          : _snapshot.activeLineIndex;
      final position = _scrollController.position;
      final target = metrics.scrollOffsetForLine(
        index: targetIndex,
        viewportHeight: position.viewportDimension,
        maxScrollExtent: position.maxScrollExtent,
        focalFraction: 0.28,
        headerExtent: 4.0,
      );
      if ((position.pixels - target).abs() < 1.0) {
        return;
      }
      if (!animate) {
        _scrollController.jumpTo(target);
        return;
      }
      unawaited(
        _scrollController.animateTo(
          target,
          duration: const Duration(milliseconds: 360),
          curve: Curves.easeOutCubic,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    return VisualIdentityTraitBuilder(
      dataPool: widget.dataPool,
      trackUri: widget.trackUri,
      builder: _buildCard,
    );
  }

  Widget _buildCard(BuildContext context, VisualIdentityTrait? visual) {
    final currentLyrics = widget.lyrics;
    final palette = LyricsPaletteResolver.resolve(
      visualIdentity: visual,
      lyrics: currentLyrics,
      fallbackBackgroundColor: widget.backgroundColor,
    );

    final hasLyrics = currentLyrics != null;
    final titleText = switch (currentLyrics) {
      final value? => value.headerTitle,
      null => 'Lyrics preview',
    };

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: hasLyrics ? _openLyricsAction : widget.onTapHeader,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: <Color>[palette.startBackground, palette.endBackground],
            ),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                titleText,
                style: TextStyle(
                  color: palette.highlightColor,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.2,
                ),
              ),
              const SizedBox(height: 14),
              if (hasLyrics) ...<Widget>[
                _buildSyncedWindow(currentLyrics, palette),
                const SizedBox(height: 14),
                FilledButton(
                  onPressed: _openLyricsAction,
                  style: FilledButton.styleFrom(
                    backgroundColor: palette.actionBackground,
                    foregroundColor: palette.actionForeground,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 10,
                    ),
                    minimumSize: const Size(0, 44),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Text(
                    'Show lyrics',
                    style: TextStyle(
                      color: palette.actionForeground,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ] else
                _buildUnavailableMessage(palette),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSyncedWindow(
    TrackLyrics lyrics,
    LyricsSurfacePalette palette,
  ) {
    final textScaler = MediaQuery.textScalerOf(context);
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: _maxBodyHeight),
      child: LayoutBuilder(
        builder: (context, constraints) {
          _ensureMetrics(
            lyrics: lyrics,
            maxWidth: constraints.maxWidth,
            textScaler: textScaler,
          );
          final listView = ListView.builder(
            controller: _scrollController,
            physics: const NeverScrollableScrollPhysics(),
            shrinkWrap: true,
            padding: const EdgeInsets.only(top: 4, bottom: 12),
            itemCount: lyrics.lines.length,
            itemBuilder: (context, index) {
              final line = lyrics.lines[index];
              final resolved = ResolvedLineText.resolve(
                lyrics: lyrics,
                index: index,
                mode: const OriginalScriptMode(),
              );
              return Padding(
                key: ValueKey<String>(
                  'compact_lyric_${widget.trackUri}_$index',
                ),
                padding: const EdgeInsets.only(bottom: _lineGap),
                child: SyncedLyricLineView(
                  line: line,
                  resolvedText: resolved,
                  phase: _snapshot.phaseForLine(index),
                  highlightedCharCount: _snapshot.highlightedCharCount,
                  highlightColor: palette.highlightColor,
                  inactiveColor: palette.inactiveColor,
                  pastColor: palette.pastColor,
                  fontSize: _lineFontSize,
                  activeFontWeight: FontWeight.w800,
                  inactiveFontWeight: FontWeight.w700,
                  padding: const EdgeInsets.symmetric(
                    vertical: _lineVerticalPadding,
                  ),
                ),
              );
            },
          );

          if (!lyrics.isSynced) {
            return listView;
          }

          return ShaderMask(
            shaderCallback: (bounds) => const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: <Color>[
                Colors.transparent,
                Colors.white,
                Colors.white,
                Colors.transparent,
              ],
              stops: <double>[0.0, 0.03, 0.86, 1.0],
            ).createShader(bounds),
            blendMode: BlendMode.dstIn,
            child: listView,
          );
        },
      ),
    );
  }

  Widget _buildUnavailableMessage(LyricsSurfacePalette palette) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          "Lyrics aren't available for this track yet.",
          style: TextStyle(
            color: palette.highlightColor,
            fontSize: 15,
            height: 1.35,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          'Enjoy the music and check back later for lyrics.',
          style: TextStyle(
            color: palette.inactiveColor,
            fontSize: 13,
            height: 1.4,
          ),
        ),
      ],
    );
  }
}
