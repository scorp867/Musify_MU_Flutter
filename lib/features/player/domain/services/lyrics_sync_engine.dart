import 'dart:math' as math;

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../models/lyrics/lyrics.dart';

/// Visual timing phase of an individual lyric line relative to playback cursor.
enum LyricsLinePhase {
  /// Track has no timed sync data (`sync_type == 0`).
  unsynced,

  /// Line completed prior to [LyricsSyncSnapshot.activeLineIndex].
  past,

  /// Line currently synchronized to playback position.
  active,

  /// Upcoming line after [LyricsSyncSnapshot.activeLineIndex].
  future,
}

/// Immutable synchronization snapshot evaluated at a playback position.
@immutable
final class LyricsSyncSnapshot extends Equatable {
  /// Whether playback synchronization is active (`true`) or static (`false`).
  final bool isSynced;

  /// Active line index in [TrackLyrics.lines], or `-1` when unsynced or before
  /// the first line's lookahead threshold.
  final int activeLineIndex;

  /// Number of UTF-16 code units highlighted within the active line.
  final int highlightedCharCount;

  /// Normalized progress `[0.0, 1.0]` within the active line interval.
  final double activeLineProgress;

  const LyricsSyncSnapshot._({
    required this.isSynced,
    required this.activeLineIndex,
    required this.highlightedCharCount,
    required this.activeLineProgress,
  });

  /// Snapshot for static unsynced lyrics.
  const LyricsSyncSnapshot.unsynced()
    : this._(
        isSynced: false,
        activeLineIndex: -1,
        highlightedCharCount: 0,
        activeLineProgress: 0.0,
      );

  /// Snapshot for synchronized tracks (`LineSyncedLyrics` / `SyllableSyncedLyrics`).
  const LyricsSyncSnapshot.synced({
    required int activeLineIndex,
    required int highlightedCharCount,
    required double activeLineProgress,
  }) : this._(
         isSynced: true,
         activeLineIndex: activeLineIndex,
         highlightedCharCount: highlightedCharCount,
         activeLineProgress: activeLineProgress,
       );

  /// Classifies line [index] relative to [activeLineIndex].
  LyricsLinePhase phaseForLine(int index) {
    if (!isSynced) {
      return LyricsLinePhase.unsynced;
    }
    if (activeLineIndex < 0 || index > activeLineIndex) {
      return LyricsLinePhase.future;
    }
    if (index == activeLineIndex) {
      return LyricsLinePhase.active;
    }
    return LyricsLinePhase.past;
  }

  @override
  List<Object?> get props => <Object?>[
    isSynced,
    activeLineIndex,
    highlightedCharCount,
    activeLineProgress,
  ];
}

/// Pure, stateless O(log N) lyrics synchronization engine matching Spotify's
/// `upc0.java` / `s7d0.java` / `y3g.java` timing pipeline.
abstract final class LyricsSyncEngine {
  /// Matches Spotify's `+100ms` lookahead offset so active line highlights and
  /// scroll animations arrive seamlessly on beat.
  static const Duration defaultLookahead = Duration(milliseconds: 100);

  /// Evaluates [lyrics] at playback [position].
  static LyricsSyncSnapshot evaluate(
    TrackLyrics lyrics,
    Duration position, {
    Duration lookahead = defaultLookahead,
  }) {
    final safePos = position.isNegative ? Duration.zero : position;
    return switch (lyrics) {
      UnsyncedLyrics() => const LyricsSyncSnapshot.unsynced(),
      LineSyncedLyrics(:final lines) => _evaluateLineSynced(
        lines,
        safePos,
        lookahead: lookahead,
      ),
      SyllableSyncedLyrics(:final lines) => _evaluateSyllableSynced(
        lines,
        safePos,
        lookahead: lookahead,
      ),
    };
  }

  /// Binary searches sorted [lines] for the active line index at
  /// `position + lookahead`, returning `-1` prior to the first line.
  static int findActiveLineIndex(
    List<TimedLyricLine> lines,
    Duration position, {
    Duration lookahead = defaultLookahead,
  }) {
    if (lines.isEmpty) {
      return -1;
    }
    final safePos = position.isNegative ? Duration.zero : position;
    final effectivePos = safePos + lookahead;
    if (effectivePos < lines.first.startTime) {
      return -1;
    }

    int lo = 0;
    int hi = lines.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >>> 1;
      if (lines[mid].startTime <= effectivePos) {
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return hi;
  }

  /// Splits [text] at [rawCharCount] without bisecting a UTF-16 surrogate pair.
  static (String highlighted, String remaining) splitHighlightedText(
    String text,
    int rawCharCount,
  ) {
    if (rawCharCount <= 0 || text.isEmpty) {
      return ('', text);
    }
    final bounded = math.min(rawCharCount, text.length);
    if (bounded >= text.length) {
      return (text, '');
    }
    int cut = bounded;
    final prevUnit = text.codeUnitAt(cut - 1);
    final currUnit = text.codeUnitAt(cut);
    if (_isHighSurrogate(prevUnit) && _isLowSurrogate(currUnit)) {
      cut += 1;
    }
    return (text.substring(0, cut), text.substring(cut));
  }

  static LyricsSyncSnapshot _evaluateLineSynced(
    List<SyncedLyricLine> lines,
    Duration position, {
    required Duration lookahead,
  }) {
    final activeIdx = findActiveLineIndex(
      lines,
      position,
      lookahead: lookahead,
    );
    if (activeIdx < 0) {
      return const LyricsSyncSnapshot.synced(
        activeLineIndex: -1,
        highlightedCharCount: 0,
        activeLineProgress: 0.0,
      );
    }

    final activeLine = lines[activeIdx];
    final nextStart = activeIdx + 1 < lines.length
        ? lines[activeIdx + 1].startTime
        : null;
    final progress = _intervalProgress(
      position: position,
      start: activeLine.startTime,
      end: nextStart,
    );

    return LyricsSyncSnapshot.synced(
      activeLineIndex: activeIdx,
      highlightedCharCount: activeLine.displayWords.length,
      activeLineProgress: progress,
    );
  }

  static LyricsSyncSnapshot _evaluateSyllableSynced(
    List<SyllableSyncedLyricLine> lines,
    Duration position, {
    required Duration lookahead,
  }) {
    final activeIdx = findActiveLineIndex(
      lines,
      position,
      lookahead: lookahead,
    );
    if (activeIdx < 0) {
      return const LyricsSyncSnapshot.synced(
        activeLineIndex: -1,
        highlightedCharCount: 0,
        activeLineProgress: 0.0,
      );
    }

    final activeLine = lines[activeIdx];
    final displayText = activeLine.displayWords;
    final syllables = activeLine.syllables;
    final nextStart = activeIdx + 1 < lines.length
        ? lines[activeIdx + 1].startTime
        : null;

    if (activeLine.isInstrumental || syllables.isEmpty) {
      final hasReachedLine = position >= activeLine.startTime;
      final highlighted = hasReachedLine ? displayText.length : 0;
      return LyricsSyncSnapshot.synced(
        activeLineIndex: activeIdx,
        highlightedCharCount: highlighted,
        activeLineProgress: _intervalProgress(
          position: position,
          start: activeLine.startTime,
          end: nextStart,
        ),
      );
    }

    int accumulatedChars = 0;
    for (final syllable in syllables) {
      if (syllable.startTime <= position) {
        accumulatedChars += syllable.numChars;
      } else {
        break;
      }
    }

    final safeCharCount = _alignUtf16Boundary(displayText, accumulatedChars);
    final progress = displayText.isEmpty
        ? 1.0
        : safeCharCount / displayText.length;

    return LyricsSyncSnapshot.synced(
      activeLineIndex: activeIdx,
      highlightedCharCount: safeCharCount,
      activeLineProgress: progress,
    );
  }

  static int _alignUtf16Boundary(String text, int rawCount) {
    if (rawCount <= 0 || text.isEmpty) {
      return 0;
    }
    if (rawCount >= text.length) {
      return text.length;
    }
    final prevUnit = text.codeUnitAt(rawCount - 1);
    final currUnit = text.codeUnitAt(rawCount);
    if (_isHighSurrogate(prevUnit) && _isLowSurrogate(currUnit)) {
      return rawCount + 1;
    }
    return rawCount;
  }

  static double _intervalProgress({
    required Duration position,
    required Duration start,
    required Duration? end,
  }) {
    if (position <= start) {
      return 0.0;
    }
    if (end == null || end <= start) {
      return 1.0;
    }
    final elapsedMs = (position - start).inMilliseconds;
    final spanMs = (end - start).inMilliseconds;
    if (elapsedMs >= spanMs) {
      return 1.0;
    }
    return elapsedMs / spanMs;
  }

  static bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;

  static bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;
}
