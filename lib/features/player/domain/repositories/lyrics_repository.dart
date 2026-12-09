import '../models/lyrics/lyrics.dart';

/// Domain repository contract for track lyrics.
abstract interface class LyricsRepository {
  /// Fetches validated lyrics metadata and lines for the given track ID,
  /// returning `null` when the track has no lyrics payload available.
  ///
  /// Throws [FormatException] when an upstream payload violates schema
  /// invariants or propagates transport errors on network failure.
  Future<TrackLyrics?> getLyrics(String trackId);
}
