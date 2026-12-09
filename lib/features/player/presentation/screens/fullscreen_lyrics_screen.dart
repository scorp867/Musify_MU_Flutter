import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool.dart';
import 'package:musify_mu/features/player/domain/models/lyrics/lyrics.dart';
import 'package:musify_mu/features/player/domain/models/now_playing_view_model.dart';
import 'package:musify_mu/features/player/domain/services/lyrics_sync_engine.dart';

import '../widgets/player_artwork.dart';
import '../widgets/player_seek_bar.dart';
import '../widgets/sections/lyrics_color_parser.dart';
import '../widgets/sections/lyrics_layout_calculator.dart';
import '../widgets/sections/synced_lyric_line_view.dart';

/// Live snapshot binding active track metadata, transport state, and lyrics to
/// [FullscreenLyricsScreen] without closing on track changes.
@immutable
final class FullscreenLyricsViewData extends Equatable {
  final String trackUri;
  final String title;
  final String artist;
  final String? imageUrl;
  final Duration duration;
  final NowPlayingTransportPhase transportPhase;
  final bool canSkipNext;
  final bool canSkipPrevious;
  final TrackLyrics? lyrics;
  final Color? fallbackBackgroundColor;

  const FullscreenLyricsViewData({
    required this.trackUri,
    required this.title,
    required this.artist,
    this.imageUrl,
    required this.duration,
    required this.transportPhase,
    required this.canSkipNext,
    required this.canSkipPrevious,
    this.lyrics,
    this.fallbackBackgroundColor,
  });

  @override
  List<Object?> get props => <Object?>[
    trackUri,
    title,
    artist,
    imageUrl,
    duration,
    transportPhase,
    canSkipNext,
    canSkipPrevious,
    lyrics,
    fallbackBackgroundColor,
  ];
}

/// Dedicated fullscreen synchronized lyrics view modeled after Spotify's
/// `LyricsFullscreenPageActivity` (`t0m1.java`, `l0m1.java`, `tdn.java`,
/// `t1m1.java`, `du80.java`).
class FullscreenLyricsScreen extends StatelessWidget {
  final ValueListenable<FullscreenLyricsViewData> viewDataListenable;
  final ValueListenable<Duration> positionListenable;
  final ValueListenable<Duration?> dragPositionListenable;
  final ValueChanged<Duration?> onDragPositionChanged;
  final ValueChanged<Duration> onSeek;
  final VoidCallback onPlayPause;
  final VoidCallback? onNext;
  final VoidCallback? onPrevious;
  final DataPool? dataPool;

  const FullscreenLyricsScreen({
    super.key,
    required this.viewDataListenable,
    required this.positionListenable,
    required this.dragPositionListenable,
    required this.onDragPositionChanged,
    required this.onSeek,
    required this.onPlayPause,
    this.onNext,
    this.onPrevious,
    this.dataPool,
  });

  /// Pushes [FullscreenLyricsScreen] onto the root navigator with a smooth
  /// upward transition matching Now Playing sheet presentation.
  static Future<void> show(
    BuildContext context, {
    required ValueListenable<FullscreenLyricsViewData> viewDataListenable,
    required ValueListenable<Duration> positionListenable,
    required ValueListenable<Duration?> dragPositionListenable,
    required ValueChanged<Duration?> onDragPositionChanged,
    required ValueChanged<Duration> onSeek,
    required VoidCallback onPlayPause,
    VoidCallback? onNext,
    VoidCallback? onPrevious,
    DataPool? dataPool,
  }) {
    return Navigator.of(context, rootNavigator: true).push<void>(
      PageRouteBuilder<void>(
        // Keep underlying PlayerScreen's TickerMode unmuted so its 100ms
        // clock-interpolated position ticker keeps updating live playback.
        opaque: false,
        transitionDuration: const Duration(milliseconds: 280),
        reverseTransitionDuration: const Duration(milliseconds: 240),
        pageBuilder: (context, animation, secondaryAnimation) {
          return FullscreenLyricsScreen(
            viewDataListenable: viewDataListenable,
            positionListenable: positionListenable,
            dragPositionListenable: dragPositionListenable,
            onDragPositionChanged: onDragPositionChanged,
            onSeek: onSeek,
            onPlayPause: onPlayPause,
            onNext: onNext,
            onPrevious: onPrevious,
            dataPool: dataPool,
          );
        },
        transitionsBuilder: (context, animation, secondaryAnimation, child) {
          const curve = Cubic(0.3, 0.0, 0.0, 1.0);
          final slide = Tween<Offset>(
            begin: const Offset(0.0, 0.08),
            end: Offset.zero,
          ).animate(CurvedAnimation(parent: animation, curve: curve));
          return FadeTransition(
            opacity: animation,
            child: SlideTransition(position: slide, child: child),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<FullscreenLyricsViewData>(
      valueListenable: viewDataListenable,
      builder: (context, data, _) {
        return VisualIdentityTraitBuilder(
          dataPool: dataPool,
          trackUri: data.trackUri,
          builder: (context, visual) {
            final palette = LyricsPaletteResolver.resolve(
              visualIdentity: visual,
              lyrics: data.lyrics,
              fallbackBackgroundColor: data.fallbackBackgroundColor,
            );
            return _FullscreenLyricsViewport(
              data: data,
              palette: palette,
              positionListenable: positionListenable,
              dragPositionListenable: dragPositionListenable,
              onDragPositionChanged: onDragPositionChanged,
              onSeek: onSeek,
              onPlayPause: onPlayPause,
              onNext: onNext,
              onPrevious: onPrevious,
            );
          },
        );
      },
    );
  }
}

class _FullscreenLyricsViewport extends StatefulWidget {
  final FullscreenLyricsViewData data;
  final LyricsSurfacePalette palette;
  final ValueListenable<Duration> positionListenable;
  final ValueListenable<Duration?> dragPositionListenable;
  final ValueChanged<Duration?> onDragPositionChanged;
  final ValueChanged<Duration> onSeek;
  final VoidCallback onPlayPause;
  final VoidCallback? onNext;
  final VoidCallback? onPrevious;

  const _FullscreenLyricsViewport({
    required this.data,
    required this.palette,
    required this.positionListenable,
    required this.dragPositionListenable,
    required this.onDragPositionChanged,
    required this.onSeek,
    required this.onPlayPause,
    this.onNext,
    this.onPrevious,
  });

  @override
  State<_FullscreenLyricsViewport> createState() =>
      _FullscreenLyricsViewportState();
}

class _FullscreenLyricsViewportState extends State<_FullscreenLyricsViewport> {
  static const double _lineFontSize = 26.0;
  static const double _lineVerticalPadding = 12.0;
  static const double _lineGap = 6.0;
  static const double _horizontalListPadding = 24.0;
  static const double _listTopPadding = 24.0;

  final ScrollController _scrollController = ScrollController();
  final ValueNotifier<bool> _showSyncButtonNotifier = ValueNotifier<bool>(
    false,
  );

  LyricsScriptMode _scriptMode = const OriginalScriptMode();
  late LyricsSyncSnapshot _snapshot;
  bool _isAutoScrollPaused = false;
  int _scrollAnimationGeneration = 0;

  LyricsLayoutMetrics? _cachedMetrics;
  TrackLyrics? _lastMeasuredLyrics;
  double? _lastMeasuredWidth;
  LyricsScriptMode? _lastMeasuredMode;
  TextScaler? _lastTextScaler;

  @override
  void initState() {
    super.initState();
    _snapshot = _computeSnapshot();
    widget.positionListenable.addListener(_onPositionTick);
    _scheduleScrollToActiveLine(animate: false);
  }

  @override
  void didUpdateWidget(covariant _FullscreenLyricsViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.positionListenable != widget.positionListenable) {
      oldWidget.positionListenable.removeListener(_onPositionTick);
      widget.positionListenable.addListener(_onPositionTick);
    }

    final trackChanged = oldWidget.data.trackUri != widget.data.trackUri;
    final lyricsChanged = oldWidget.data.lyrics != widget.data.lyrics;

    if (trackChanged) {
      _scriptMode = const OriginalScriptMode();
      _isAutoScrollPaused = false;
      _showSyncButtonNotifier.value = false;
      _cachedMetrics = null;
    }

    if (trackChanged || lyricsChanged) {
      _snapshot = _computeSnapshot();
      _cachedMetrics = null;
      _scheduleScrollToActiveLine(animate: !trackChanged);
    }
  }

  @override
  void dispose() {
    widget.positionListenable.removeListener(_onPositionTick);
    _showSyncButtonNotifier.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  LyricsSyncSnapshot _computeSnapshot() {
    final lyrics = widget.data.lyrics;
    if (lyrics == null) {
      return const LyricsSyncSnapshot.unsynced();
    }
    return LyricsSyncEngine.evaluate(lyrics, widget.positionListenable.value);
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
    if (lineChanged && !_isAutoScrollPaused) {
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
        _lastMeasuredMode == _scriptMode &&
        _lastTextScaler == textScaler) {
      return;
    }

    _lastMeasuredLyrics = lyrics;
    _lastMeasuredWidth = maxWidth;
    _lastMeasuredMode = _scriptMode;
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

    final alts = lyrics.metadata.alternatives;
    final altIsRtl = switch (_scriptMode) {
      InterlinearScriptMode(:final alternativeIndex)
          when alternativeIndex >= 0 && alternativeIndex < alts.length =>
        alts[alternativeIndex].isRtlLanguage,
      _ => false,
    };
    final mainIsRtl = switch (_scriptMode) {
      AlternativeOnlyScriptMode(:final alternativeIndex)
          when alternativeIndex >= 0 && alternativeIndex < alts.length =>
        alts[alternativeIndex].isRtlLanguage,
      _ => lyrics.metadata.isRtlLanguage,
    };

    _cachedMetrics = LyricsLayoutMetrics.measure(
      lines: lyrics.lines,
      maxWidth: maxWidth,
      mainStyle: mainStyle,
      altStyle: altStyle,
      itemVerticalPadding: _lineVerticalPadding,
      lineGap: _lineGap,
      textScaler: textScaler,
      mainIsRtl: mainIsRtl,
      alternativeTextAt: (index) => ResolvedLineText.secondaryTextAt(
        lyrics: lyrics,
        index: index,
        mode: _scriptMode,
      ),
      alternativeIsRtl: altIsRtl,
    );
  }

  void _scheduleScrollToActiveLine({required bool animate}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) {
        return;
      }
      final lyrics = widget.data.lyrics;
      final metrics = _cachedMetrics;
      if (lyrics == null || metrics == null) {
        return;
      }
      if (!lyrics.isSynced) {
        if (!animate && _scrollController.position.pixels != 0.0) {
          _scrollController.jumpTo(0.0);
        }
        return;
      }

      final targetIndex = _snapshot.activeLineIndex < 0
          ? 0
          : _snapshot.activeLineIndex;
      final position = _scrollController.position;
      final targetOffset = metrics.scrollOffsetForLine(
        index: targetIndex,
        viewportHeight: position.viewportDimension,
        maxScrollExtent: position.maxScrollExtent,
        focalFraction: 0.28,
        headerExtent: _listTopPadding,
      );

      if ((position.pixels - targetOffset).abs() < 1.0) {
        return;
      }

      if (!animate) {
        _scrollController.jumpTo(targetOffset);
        return;
      }

      final generation = ++_scrollAnimationGeneration;
      unawaited(
        _scrollController
            .animateTo(
              targetOffset,
              duration: const Duration(milliseconds: 420),
              curve: Curves.easeOutCubic,
            )
            .whenComplete(() {
              if (generation == _scrollAnimationGeneration) {
                _scrollAnimationGeneration++;
              }
            }),
      );
    });
  }

  void _onResumeSync() {
    setState(() {
      _isAutoScrollPaused = false;
    });
    _showSyncButtonNotifier.value = false;
    _scheduleScrollToActiveLine(animate: true);
  }

  void _onTapSyncedLine(TimedLyricLine line) {
    unawaited(HapticFeedback.selectionClick());
    setState(() {
      _isAutoScrollPaused = false;
    });
    _showSyncButtonNotifier.value = false;
    widget.onSeek(line.startTime);
  }

  bool _handleUserScrollNotification(UserScrollNotification notification) {
    final lyrics = widget.data.lyrics;
    if (lyrics == null || !lyrics.isSynced) {
      return false;
    }
    if (notification.direction != ScrollDirection.idle &&
        !_isAutoScrollPaused) {
      _isAutoScrollPaused = true;
      _showSyncButtonNotifier.value = true;
    }
    return false;
  }

  Future<void> _openScriptSelector(TrackLyrics lyrics) async {
    final alternatives = lyrics.metadata.alternatives;
    if (alternatives.isEmpty) {
      return;
    }

    final palette = widget.palette;
    final selected = await showModalBottomSheet<LyricsScriptMode>(
      context: context,
      backgroundColor: const Color(0xFF181818),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Text(
                    'Lyrics script',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                _ScriptOptionTile(
                  label: lyrics.metadata.language != null
                      ? 'Original (${lyrics.metadata.language})'
                      : 'Original script',
                  selected: _scriptMode is OriginalScriptMode,
                  accentColor: palette.actionBackground,
                  onTap: () => Navigator.of(
                    sheetContext,
                  ).pop(const OriginalScriptMode()),
                ),
                for (int i = 0; i < alternatives.length; i++) ...<Widget>[
                  _ScriptOptionTile(
                    label: '${alternatives[i].language} only',
                    selected: _scriptMode == AlternativeOnlyScriptMode(i),
                    accentColor: palette.actionBackground,
                    onTap: () => Navigator.of(
                      sheetContext,
                    ).pop(AlternativeOnlyScriptMode(i)),
                  ),
                  _ScriptOptionTile(
                    label: 'Original + ${alternatives[i].language}',
                    selected: _scriptMode == InterlinearScriptMode(i),
                    accentColor: palette.actionBackground,
                    onTap: () => Navigator.of(
                      sheetContext,
                    ).pop(InterlinearScriptMode(i)),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );

    if (!mounted || selected == null || selected == _scriptMode) {
      return;
    }

    setState(() {
      _scriptMode = selected;
      _cachedMetrics = null;
    });
    if (!_isAutoScrollPaused) {
      _scheduleScrollToActiveLine(animate: false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = widget.palette;
    final data = widget.data;
    final currentLyrics = data.lyrics;
    final gradientBottom = Color.lerp(
      palette.endBackground,
      Colors.black,
      0.35,
    );

    return Scaffold(
      backgroundColor: palette.startBackground,
      body: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              palette.startBackground,
              gradientBottom ?? palette.endBackground,
            ],
          ),
        ),
        child: Column(
          children: <Widget>[
            _buildHeader(context, data, currentLyrics, palette),
            Expanded(
              child: _buildLyricsBody(context, data, currentLyrics, palette),
            ),
            _buildTransportBar(context, data, palette),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(
    BuildContext context,
    FullscreenLyricsViewData data,
    TrackLyrics? lyrics,
    LyricsSurfacePalette palette,
  ) {
    final hasAlternatives =
        lyrics != null && lyrics.metadata.alternatives.isNotEmpty;
    final titleColor = palette.highlightColor;
    final subtitleColor = palette.inactiveColor.withValues(alpha: 0.90);

    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 48,
              height: 48,
              child: IconButton(
                onPressed: () => Navigator.of(context).maybePop(),
                tooltip: 'Close lyrics',
                icon: Icon(
                  Icons.keyboard_arrow_down_rounded,
                  color: titleColor,
                  size: 30,
                ),
              ),
            ),
            const SizedBox(width: 4),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: PlayerArtworkImage(
                imageUrl: data.imageUrl,
                artworkWidth: 40,
                artworkHeight: 40,
                size: 120,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    data.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: titleColor,
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(
                    data.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: subtitleColor,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
            if (hasAlternatives) ...<Widget>[
              const SizedBox(width: 4),
              SizedBox(
                width: 48,
                height: 48,
                child: IconButton(
                  onPressed: () => _openScriptSelector(lyrics),
                  tooltip: 'Switch lyrics script',
                  icon: Icon(
                    Icons.translate_rounded,
                    color: titleColor,
                    size: 22,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildLyricsBody(
    BuildContext context,
    FullscreenLyricsViewData data,
    TrackLyrics? lyrics,
    LyricsSurfacePalette palette,
  ) {
    if (lyrics == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Text(
            'No lyrics available for this track.',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: palette.inactiveColor,
              fontSize: 18,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      );
    }

    final textScaler = MediaQuery.textScalerOf(context);
    return Stack(
      children: <Widget>[
        ShaderMask(
          shaderCallback: (bounds) => const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              Colors.transparent,
              Colors.white,
              Colors.white,
              Colors.transparent,
            ],
            stops: <double>[0.0, 0.03, 0.90, 1.0],
          ).createShader(bounds),
          blendMode: BlendMode.dstIn,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final contentWidth =
                  constraints.maxWidth - _horizontalListPadding * 2;
              _ensureMetrics(
                lyrics: lyrics,
                maxWidth: contentWidth,
                textScaler: textScaler,
              );

              return NotificationListener<UserScrollNotification>(
                onNotification: _handleUserScrollNotification,
                child: ListView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.fromLTRB(
                    _horizontalListPadding,
                    _listTopPadding,
                    _horizontalListPadding,
                    96,
                  ),
                  itemCount: lyrics.lines.length + 1,
                  itemBuilder: (context, index) {
                    if (index == lyrics.lines.length) {
                      return _buildFooterMetadata(lyrics, palette);
                    }
                    final line = lyrics.lines[index];
                    final resolved = ResolvedLineText.resolve(
                      lyrics: lyrics,
                      index: index,
                      mode: _scriptMode,
                    );
                    final VoidCallback? onTap = switch (line) {
                      final TimedLyricLine timed => () => _onTapSyncedLine(
                        timed,
                      ),
                      UnsyncedLyricLine() => null,
                    };

                    return Padding(
                      key: ValueKey<String>(
                        'fullscreen_lyric_${data.trackUri}_$index',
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
                        enableActiveScale: lyrics.isSynced,
                        padding: const EdgeInsets.symmetric(
                          vertical: _lineVerticalPadding,
                        ),
                        onTap: onTap,
                      ),
                    );
                  },
                ),
              );
            },
          ),
        ),
        if (lyrics.isSynced)
          Positioned(
            right: 20,
            bottom: 16,
            child: ValueListenableBuilder<bool>(
              valueListenable: _showSyncButtonNotifier,
              builder: (context, visible, _) {
                return AnimatedSwitcher(
                  duration: const Duration(milliseconds: 200),
                  child: visible
                      ? ElevatedButton.icon(
                          key: const ValueKey<String>('fullscreen_sync_button'),
                          onPressed: _onResumeSync,
                          icon: Icon(
                            Icons.sync_rounded,
                            size: 18,
                            color: palette.actionForeground,
                          ),
                          label: Text(
                            'Sync',
                            style: TextStyle(
                              color: palette.actionForeground,
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: palette.actionBackground,
                            foregroundColor: palette.actionForeground,
                            minimumSize: const Size(0, 44),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 10,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                            elevation: 4,
                          ),
                        )
                      : const SizedBox.shrink(),
                );
              },
            ),
          ),
      ],
    );
  }

  Widget _buildFooterMetadata(
    TrackLyrics lyrics,
    LyricsSurfacePalette palette,
  ) {
    final attribution = lyrics.metadata.provider?.attributionLabel;
    final isPreview = lyrics.metadata.capStatus.isPreview;
    final hasVocalRemoval = lyrics.metadata.hasVocalRemoval;
    if (attribution == null && !isPreview && !hasVocalRemoval) {
      return const SizedBox(height: 16);
    }

    final footerColor = palette.inactiveColor.withValues(alpha: 0.78);
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: lyrics.metadata.isRtlLanguage
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        children: <Widget>[
          if (attribution != null)
            Text(
              attribution,
              style: TextStyle(
                color: footerColor,
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          if (isPreview) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              'Preview lyrics - full track sync restricted by provider',
              style: TextStyle(
                color: footerColor,
                fontSize: 12,
              ),
            ),
          ],
          if (hasVocalRemoval) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              'Vocal removal metadata available',
              style: TextStyle(
                color: footerColor,
                fontSize: 12,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTransportBar(
    BuildContext context,
    FullscreenLyricsViewData data,
    LyricsSurfacePalette palette,
  ) {
    final isPlaying = switch (data.transportPhase) {
      NowPlayingTransportPhase.playing ||
      NowPlayingTransportPhase.bufferingUnplayedSegment => true,
      NowPlayingTransportPhase.paused => false,
    };

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ValueListenableBuilder<Duration?>(
              valueListenable: widget.dragPositionListenable,
              builder: (context, dragPos, _) {
                return ValueListenableBuilder<Duration>(
                  valueListenable: widget.positionListenable,
                  builder: (context, pos, _) {
                    final effectivePos = switch (dragPos) {
                      final d? => d,
                      null => pos,
                    };
                    return PlayerSeekBar(
                      duration: data.duration,
                      position: effectivePos,
                      dragPosition: dragPos,
                      transportPhase: data.transportPhase,
                      onDragPositionChanged: widget.onDragPositionChanged,
                      onSeek: widget.onSeek,
                    );
                  },
                );
              },
            ),
            const SizedBox(height: 6),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                SizedBox(
                  width: 48,
                  height: 48,
                  child: IconButton(
                    onPressed: data.canSkipPrevious ? widget.onPrevious : null,
                    tooltip: 'Previous track',
                    icon: Icon(
                      Icons.skip_previous_rounded,
                      color: data.canSkipPrevious
                          ? palette.highlightColor
                          : palette.inactiveColor.withValues(alpha: 0.4),
                      size: 32,
                    ),
                  ),
                ),
                const SizedBox(width: 24),
                Material(
                  color: palette.actionBackground,
                  shape: const CircleBorder(),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: widget.onPlayPause,
                    child: SizedBox(
                      width: 56,
                      height: 56,
                      child:
                          data.transportPhase ==
                              NowPlayingTransportPhase.bufferingUnplayedSegment
                          ? Padding(
                              padding: const EdgeInsets.all(16),
                              child: CircularProgressIndicator(
                                strokeWidth: 2.5,
                                color: palette.actionForeground,
                              ),
                            )
                          : Icon(
                              isPlaying
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                              color: palette.actionForeground,
                              size: 32,
                            ),
                    ),
                  ),
                ),
                const SizedBox(width: 24),
                SizedBox(
                  width: 48,
                  height: 48,
                  child: IconButton(
                    onPressed: data.canSkipNext ? widget.onNext : null,
                    tooltip: 'Next track',
                    icon: Icon(
                      Icons.skip_next_rounded,
                      color: data.canSkipNext
                          ? palette.highlightColor
                          : palette.inactiveColor.withValues(alpha: 0.4),
                      size: 32,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ScriptOptionTile extends StatelessWidget {
  final String label;
  final bool selected;
  final Color accentColor;
  final VoidCallback onTap;

  const _ScriptOptionTile({
    required this.label,
    required this.selected,
    required this.accentColor,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return ListTile(
      minTileHeight: 48,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      title: Text(
        label,
        style: TextStyle(
          color: Colors.white,
          fontSize: 15,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
        ),
      ),
      trailing: selected
          ? const Icon(Icons.check_rounded, color: Color(0xFF1ED760), size: 22)
          : null,
      onTap: onTap,
    );
  }
}
