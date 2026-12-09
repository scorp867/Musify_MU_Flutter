import 'package:equatable/equatable.dart';
import 'package:musify_mu/features/player/domain/models/lyrics/lyrics.dart';
import 'package:musify_mu/features/player/domain/models/scroll_card_descriptor.dart';

/// State hierarchy for [NowPlayingScrollController].
sealed class NowPlayingScrollState extends Equatable {
  const NowPlayingScrollState();

  @override
  List<Object?> get props => [];
}

/// Initial state before any track is resolved.
final class NowPlayingScrollInitial extends NowPlayingScrollState {
  const NowPlayingScrollInitial();
}

/// Loading state while ScrollSita and lyrics are resolved for [trackId].
final class NowPlayingScrollLoading extends NowPlayingScrollState {
  final String? trackId;
  final List<ScrollCardDescriptor> currentCards;
  final TrackLyricsStatus currentLyricsStatus;

  const NowPlayingScrollLoading({
    this.trackId,
    this.currentCards = const [],
    this.currentLyricsStatus = const TrackLyricsUnavailable(),
  });

  /// Convenience getter for loaded domain lyrics carried during transition.
  TrackLyrics? get currentLyrics => switch (currentLyricsStatus) {
    TrackLyricsAvailable(:final lyrics) => lyrics,
    TrackLyricsUnavailable() || TrackLyricsFailure() => null,
  };

  @override
  List<Object?> get props => [trackId, currentCards, currentLyricsStatus];
}

/// Loaded state carrying ScrollSita cards and explicit [lyricsStatus].
final class NowPlayingScrollLoaded extends NowPlayingScrollState {
  final String? trackId;
  final List<ScrollCardDescriptor> cards;
  final TrackLyricsStatus lyricsStatus;

  const NowPlayingScrollLoaded({
    this.trackId,
    this.cards = const [],
    this.lyricsStatus = const TrackLyricsUnavailable(),
  });

  /// Resolved domain lyrics when [lyricsStatus] is [TrackLyricsAvailable].
  TrackLyrics? get lyrics => switch (lyricsStatus) {
    TrackLyricsAvailable(:final lyrics) => lyrics,
    TrackLyricsUnavailable() || TrackLyricsFailure() => null,
  };

  bool get hasLyrics => lyrics != null;

  @override
  List<Object?> get props => [trackId, cards, lyricsStatus];
}

/// Failure state when all NowPlaying metadata requests failed.
final class NowPlayingScrollFailure extends NowPlayingScrollState {
  final String? trackId;
  final String message;
  final List<ScrollCardDescriptor> fallbackCards;

  const NowPlayingScrollFailure({
    this.trackId,
    required this.message,
    this.fallbackCards = const [],
  });

  @override
  List<Object?> get props => [trackId, message, fallbackCards];
}
