import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import 'lyric_line.dart';
import 'lyrics_metadata.dart';

/// Root domain entity representing a track's validated lyrics payload.
///
/// Sealed subclasses guarantee at compile time that unsynced tracks never
/// masquerade as timed tracks, and syllable-synced tracks carry typed syllable
/// models.
@immutable
sealed class TrackLyrics extends Equatable {
  final LyricsMetadata metadata;

  const TrackLyrics({required this.metadata});

  /// Ordered, non-empty list of display lines for this track.
  UnmodifiableListView<LyricLine> get lines;

  /// Whether playback position synchronization is supported.
  bool get isSynced;

  /// Title appropriate for preview headers ("Lyrics preview" vs "Lyrics").
  String get headerTitle =>
      metadata.capStatus.isPreview ? 'Lyrics preview' : 'Lyrics';
}

/// Unsynced static lyrics (`sync_type == 0`).
@immutable
final class UnsyncedLyrics extends TrackLyrics {
  @override
  final UnmodifiableListView<UnsyncedLyricLine> lines;

  UnsyncedLyrics({
    required super.metadata,
    required List<UnsyncedLyricLine> lines,
  }) : lines = UnmodifiableListView<UnsyncedLyricLine>(
         List<UnsyncedLyricLine>.of(lines),
       ) {
    if (lines.isEmpty) {
      throw ArgumentError.value(
        lines,
        'lines',
        'TrackLyrics must contain at least one line',
      );
    }
  }

  @override
  bool get isSynced => false;

  @override
  List<Object?> get props => <Object?>[metadata, lines];
}

/// Common base for synchronized lyrics whose lines are chronologically ordered
/// and directly seekable.
@immutable
sealed class TimedTrackLyrics extends TrackLyrics {
  const TimedTrackLyrics({required super.metadata});

  @override
  UnmodifiableListView<TimedLyricLine> get lines;

  @override
  bool get isSynced => true;
}

/// Line-synced lyrics (`sync_type == 1`).
@immutable
final class LineSyncedLyrics extends TimedTrackLyrics {
  @override
  final UnmodifiableListView<SyncedLyricLine> lines;

  LineSyncedLyrics({
    required super.metadata,
    required List<SyncedLyricLine> lines,
  }) : lines = UnmodifiableListView<SyncedLyricLine>(
         List<SyncedLyricLine>.of(lines),
       ) {
    _validateTimedLines(lines);
  }

  @override
  List<Object?> get props => <Object?>[metadata, lines];
}

/// Syllable-synced lyrics (`sync_type == 2`).
@immutable
final class SyllableSyncedLyrics extends TimedTrackLyrics {
  @override
  final UnmodifiableListView<SyllableSyncedLyricLine> lines;

  SyllableSyncedLyrics({
    required super.metadata,
    required List<SyllableSyncedLyricLine> lines,
  }) : lines = UnmodifiableListView<SyllableSyncedLyricLine>(
         List<SyllableSyncedLyricLine>.of(lines),
       ) {
    _validateTimedLines(lines);
  }

  @override
  List<Object?> get props => <Object?>[metadata, lines];
}

void _validateTimedLines(List<TimedLyricLine> lines) {
  if (lines.isEmpty) {
    throw ArgumentError.value(
      lines,
      'lines',
      'TimedTrackLyrics must contain at least one line',
    );
  }
  for (int i = 1; i < lines.length; i++) {
    if (lines[i].startTime < lines[i - 1].startTime) {
      throw ArgumentError(
        'Timed lyric lines must be non-decreasing by startTime '
        '(line $i: ${lines[i].startTime} < ${lines[i - 1].startTime})',
      );
    }
  }
}

/// Explicit outcome state of loading lyrics for a track, eliminating ambiguity
/// between absent track lyrics (404/empty) and parse/transport failures.
@immutable
sealed class TrackLyricsStatus extends Equatable {
  const TrackLyricsStatus();
}

/// Lyrics fetched and validated cleanly.
@immutable
final class TrackLyricsAvailable extends TrackLyricsStatus {
  final TrackLyrics lyrics;

  const TrackLyricsAvailable(this.lyrics);

  @override
  List<Object?> get props => <Object?>[lyrics];
}

/// Track legitimately has no lyrics available (e.g., instrumental or 404).
@immutable
final class TrackLyricsUnavailable extends TrackLyricsStatus {
  const TrackLyricsUnavailable();

  @override
  List<Object?> get props => const <Object?>[];
}

/// Lyrics fetch or schema validation failed with an explicit error message.
@immutable
final class TrackLyricsFailure extends TrackLyricsStatus {
  final String message;

  const TrackLyricsFailure(this.message);

  @override
  List<Object?> get props => <Object?>[message];
}
