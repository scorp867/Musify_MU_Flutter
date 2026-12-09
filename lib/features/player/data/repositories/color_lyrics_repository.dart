import 'dart:ui';

import 'package:musify_mu/features/player/data/datasources/color_lyrics_client.dart';
import 'package:musify_mu/features/player/data/mappers/color_lyrics_mapper.dart';
import 'package:musify_mu/features/player/domain/models/lyrics/lyrics.dart';
import 'package:musify_mu/features/player/domain/policies/spotify_track_eligibility_policy.dart';
import 'package:musify_mu/features/player/domain/repositories/lyrics_repository.dart';

/// Repository implementation mapping Spotify `color-lyrics/v2` protobuf responses
/// into domain [TrackLyrics] with epoch-guarded memory caching.
class ColorLyricsRepositoryImpl implements LyricsRepository {
  final ColorLyricsClient _client;
  final Map<String, _CachedLyricsEntry> _cache = {};
  int _cacheEpoch = 0;

  ColorLyricsRepositoryImpl({required ColorLyricsClient client})
    : _client = client;

  @override
  Future<TrackLyrics?> getLyrics(String trackId) async {
    final cleanId = SpotifyTrackEligibilityPolicy.extractCanonicalSpotifyTrackId(
      trackId,
    );
    if (cleanId == null) {
      throw ArgumentError.value(
        trackId,
        'trackId',
        'Cannot fetch lyrics for an empty or ineligible track identifier',
      );
    }

    if (_cache[cleanId] case final cached?) {
      return cached.lyrics;
    }

    final epochAtStart = _cacheEpoch;
    final response = await _client.getColorLyrics(trackId: cleanId);
    final mapped = response != null
        ? ColorLyricsMapper.fromProto(response)
        : null;

    if (response != null && epochAtStart == _cacheEpoch) {
      _cache[cleanId] = _CachedLyricsEntry(mapped);
    }
    return mapped;
  }

  /// Decodes a signed 32-bit ARGB color integer into [Color].
  static Color parseProtoColor(
    int rawValue, {
    Color defaultColor = const Color(0xFF242424),
  }) {
    return ColorLyricsMapper.parseProtoColor(
      rawValue,
      defaultColor: defaultColor,
    );
  }

  /// Evicts cached track lyrics and invalidates in-flight responses from prior
  /// sessions so stale account/session payloads are never committed after reset.
  void clearCache() {
    _cacheEpoch++;
    _cache.clear();
  }
}

final class _CachedLyricsEntry {
  final TrackLyrics? lyrics;

  const _CachedLyricsEntry(this.lyrics);
}
