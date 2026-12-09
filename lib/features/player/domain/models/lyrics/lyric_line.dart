import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Syllable timing segment within a [SyllableSyncedLyricLine].
@immutable
final class LyricSyllable extends Equatable {
  final Duration startTime;
  final int numChars;

  LyricSyllable({
    required this.startTime,
    required this.numChars,
  }) {
    if (startTime.isNegative) {
      throw ArgumentError.value(
        startTime,
        'startTime',
        'Syllable startTime must not be negative',
      );
    }
    if (numChars < 0) {
      throw ArgumentError.value(
        numChars,
        'numChars',
        'Syllable numChars must not be negative',
      );
    }
  }

  @override
  List<Object?> get props => <Object?>[startTime, numChars];
}

/// Sealed lyric line hierarchy making illegal timestamp/syllable combinations
/// unrepresentable at compile time.
@immutable
sealed class LyricLine extends Equatable {
  const LyricLine();

  /// Display symbol rendered for empty/instrumental lyric intervals.
  static const String instrumentalGlyph = '\u266A';

  /// Raw line text from the lyrics payload.
  String get words;

  /// Whether this line represents an empty/instrumental pause line.
  bool get isInstrumental => words.trim().isEmpty;

  /// Display text substituting [instrumentalGlyph] for blank lines.
  String get displayWords => isInstrumental ? instrumentalGlyph : words;
}

/// Static lyric line with no synchronization timestamp.
@immutable
final class UnsyncedLyricLine extends LyricLine {
  @override
  final String words;

  const UnsyncedLyricLine({required this.words});

  @override
  List<Object?> get props => <Object?>[words];
}

/// Common abstraction for lyric lines that carry a seekable start timestamp.
@immutable
sealed class TimedLyricLine extends LyricLine {
  const TimedLyricLine();

  Duration get startTime;
}

/// Line-level synchronized lyric line.
@immutable
final class SyncedLyricLine extends TimedLyricLine {
  @override
  final Duration startTime;
  @override
  final String words;

  SyncedLyricLine({
    required this.startTime,
    required this.words,
  }) {
    if (startTime.isNegative) {
      throw ArgumentError.value(
        startTime,
        'startTime',
        'Line startTime must not be negative',
      );
    }
  }

  @override
  List<Object?> get props => <Object?>[startTime, words];
}

/// Syllable-level synchronized lyric line carrying ordered syllable segments.
@immutable
final class SyllableSyncedLyricLine extends TimedLyricLine {
  @override
  final Duration startTime;
  @override
  final String words;
  final UnmodifiableListView<LyricSyllable> syllables;

  SyllableSyncedLyricLine({
    required this.startTime,
    required this.words,
    required List<LyricSyllable> syllables,
  }) : syllables = UnmodifiableListView<LyricSyllable>(
         List<LyricSyllable>.of(syllables),
       ) {
    if (startTime.isNegative) {
      throw ArgumentError.value(
        startTime,
        'startTime',
        'Line startTime must not be negative',
      );
    }
  }

  @override
  List<Object?> get props => <Object?>[startTime, words, syllables];
}
