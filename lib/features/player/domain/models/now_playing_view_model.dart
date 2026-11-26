// ============================================================================
// 1:1 Replica of Spotify Now Playing View Model (`com.spotify.nowplaying`)
// Sources:
// - Decompiled Java:
//   - `p199p/o2l1.java:1289-1291` (`EsContextPlayerState.duration` -> `PlayerState.duration`)
//   - `p199p/e9o0.java:133-145` (duration/position resolution for Now Playing)
//   - `p199p/wi21.java`, `p199p/ock1.java:191-196` (non-music URI eligibility)
// ============================================================================

library;

import 'package:flutter/foundation.dart';
import 'package:musify_mu/features/canvas/domain/models/canvas_metadata.dart';
import 'package:musify_mu/features/musicvideos/domain/models/video_switch_state.dart';
import 'package:musify_mu/features/player/application/queue/player_queue_state.dart';
import 'package:musify_mu/features/player/data/queue/context_track_extensions.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';
import 'package:musify_mu/features/player/domain/models/player_state.dart';
import 'package:musify_mu/features/player/domain/policies/spotify_track_eligibility_policy.dart';
import 'package:musify_mu/features/player/presentation/widgets/queue_controls_layout.dart';

/// Explicit state machine representing the transport and stream readiness phase
/// of the Now Playing track.
enum NowPlayingTransportPhase {
  paused,
  playing,
  bufferingUnplayedSegment,
}

/// Strongly-typed, immutable view model representing the complete visual state of
/// Spotify's Now Playing View (NPV). Matches Spotify Android `com.spotify.nowplaying`
/// Component-Model architecture.
@immutable
class NowPlayingViewModel {
  final String trackUri;
  final String trackId;
  final bool isSpotifySong;
  final String title;
  final String artist;
  final String album;
  final String? imageUrl;
  final Duration duration;
  final Duration position;
  final bool isPlaying;
  final NowPlayingTransportPhase transportPhase;
  final bool isFavorite;
  final QueueShuffleMode shuffleMode;
  final QueueRepeatMode repeatMode;
  final String artistUri;
  final bool canSeek;
  final bool canSkipNext;
  final bool canSkipPrev;
  final bool isVaultMasked;
  final bool isVideo;
  final bool isVideoFirstMode;
  final String mediaType;
  final String? videoManifestId;
  final bool isVideoRenderingEnabled;
  final bool pipDisallowed;
  final bool isAdvertisement;
  final VideoSwitchAvailability videoSwitchAvailability;
  final CanvasMetadata? canvasMetadata;

  const NowPlayingViewModel({
    required this.trackUri,
    required this.trackId,
    this.isSpotifySong = false,
    required this.title,
    required this.artist,
    required this.album,
    this.imageUrl,
    required this.duration,
    required this.position,
    required this.isPlaying,
    this.transportPhase = NowPlayingTransportPhase.paused,
    this.isFavorite = false,
    this.shuffleMode = QueueShuffleMode.none,
    this.repeatMode = QueueRepeatMode.none,
    this.artistUri = '',
    this.canSeek = true,
    this.canSkipNext = true,
    this.canSkipPrev = true,
    this.isVaultMasked = false,
    this.isVideo = false,
    this.isVideoFirstMode = false,
    this.mediaType = ContextTrackMediaType.audio,
    this.videoManifestId,
    this.isVideoRenderingEnabled = false,
    this.pipDisallowed = false,
    this.isAdvertisement = false,
    this.videoSwitchAvailability = const VideoSwitchUnavailable(),
    this.canvasMetadata,
  });

  /// URI prefixes that must never trigger ScrollSita or lyrics network fetches.
  /// Matches Spotify's wi21.java blocklist + ock1.m68144T episode filter.
  static const List<String> nonMusicUriPrefixes = [
    'spotify:ad:',
    'spotify:interruption:',
    'spotify:delimiter',
    'spotify:local:',
    'spotify:meta:',
    'spotify:episode:',
    'spotify:podcast-chapter:',
    'spotify:clip:',
    'vault:',
    'musify:vault:',
    'file://',
    'content://',
  ];

  static String extractTrackId(
    ContextTrack? track, {
    PlayerState? playerState,
  }) {
    return switch (SpotifyTrackEligibilityPolicy.extractEligibleSpotifyTrackId(
      track,
      playerState: playerState,
    )) {
      final id? => id,
      null => '',
    };
  }

  factory NowPlayingViewModel.fromPlayerQueueState(
    PlayerQueueState? state, {
    ContextTrack? fallbackTrack,
    String? fallbackTitle,
    String? fallbackArtist,
    String? fallbackAlbum,
    Duration? fallbackDuration,
    String? fallbackImageUrl,
  }) {
    final track = switch (state?.nowPlaying) {
      final t? => t,
      null => switch (state?.currentTrack) {
        final t? => t,
        null => fallbackTrack,
      },
    };

    final isVaultMasked = track?.metadata['musify_vault_masked'] == 'true' ||
        state?.nowPlaying?.metadata['musify_vault_masked'] == 'true';

    final title = switch (track?.title) {
      final t? when t.isNotEmpty => t,
      _ => switch (state?.title) {
          final t? when t.isNotEmpty => t,
          _ => isVaultMasked
              ? ''
              : switch (fallbackTitle) {
                  final t? when t.isNotEmpty => t,
                  _ => '',
                },
        },
    };

    final artist = switch (track?.artist) {
      final a? when a.isNotEmpty => a,
      _ => switch (state?.artist) {
          final a? when a.isNotEmpty => a,
          _ => isVaultMasked
              ? ''
              : switch (fallbackArtist) {
                  final a? when a.isNotEmpty => a,
                  _ => '',
                },
        },
    };

    final album = switch (track?.album) {
      final a? when a.isNotEmpty => a,
      _ => switch (state?.album) {
          final a? when a.isNotEmpty => a,
          _ => isVaultMasked
              ? ''
              : switch (fallbackAlbum) {
                  final a? when a.isNotEmpty => a,
                  _ => '',
                },
        },
    };

    final duration = switch (state) {
      final q? when q.durationMs > 0 => q.currentDuration,
      _ => switch (track?.duration) {
          final dur? when dur > Duration.zero => dur,
          _ => switch (fallbackDuration) {
              final dur? when dur > Duration.zero => dur,
              _ => Duration.zero,
            },
        },
    };

    final imageUrl = isVaultMasked
        ? null
        : switch (track?.imageUrl) {
            final url? when url.isNotEmpty => url,
            _ => switch (state?.imageUrl) {
                final url? when url.isNotEmpty => url,
                _ => fallbackImageUrl,
              },
          };

    final isPlaying = switch (state?.isPlaying) {
      final playing? => playing,
      null => false,
    };

    final transportPhase = switch (state) {
      final q? when q.isPaused => NowPlayingTransportPhase.paused,
      final q? when q.isBuffering =>
        NowPlayingTransportPhase.bufferingUnplayedSegment,
      final q? when q.isPlaying => NowPlayingTransportPhase.playing,
      _ => NowPlayingTransportPhase.paused,
    };

    final shuffleMode = switch (state?.isShuffling) {
      true => QueueShuffleMode.all,
      false => QueueShuffleMode.none,
      null => QueueShuffleMode.none,
    };

    final repeatMode = switch (state) {
      final q? when q.repeatTrack => QueueRepeatMode.one,
      final q? when q.repeatContext => QueueRepeatMode.all,
      _ => QueueRepeatMode.none,
    };

    final trackUri = switch (track?.uri) {
      final uri? when uri.isNotEmpty => uri,
      _ => '',
    };

    final trackId = extractTrackId(track, playerState: state?.playerState);
    final isSpotifySong = trackId.isNotEmpty;

    final artistUri = isSpotifySong
        ? switch (SpotifyTrackEligibilityPolicy.resolveCanonicalSpotifyArtistUri(
            track?.metadata[ContextTrackMetadata.keyArtistUri],
          )) {
            final uri? => uri,
            null => '',
          }
        : '';

    final canSeek = switch (state?.restrictions) {
      final r? => r.disallowSeekingReasons.isEmpty,
      null => switch (state?.playerState?.restrictions) {
          final r? => r.disallowSeekingReasons.isEmpty,
          null => true,
        },
    };
    final canSkipNext = switch (state?.canSkipNext) {
      final can? => can,
      null => true,
    };
    final canSkipPrev = switch (state?.canSkipPrevious) {
      final can? => can,
      null => true,
    };

    final trackPlayer = switch (track?.metadata[ContextTrackMetadata.keyTrackPlayer]) {
      final raw? => raw.trim().toLowerCase(),
      null => '',
    };
    final rawMediaType = switch (track?.metadata[ContextTrackMetadata.keyMediaType]) {
      final raw? => raw.trim().toLowerCase(),
      null => '',
    };
    final mediaType = isVaultMasked
        ? ContextTrackMediaType.audio
        : switch (rawMediaType) {
            ContextTrackMediaType.video => ContextTrackMediaType.video,
            ContextTrackMediaType.mixed => ContextTrackMediaType.mixed,
            ContextTrackMediaType.audio || _ => ContextTrackMediaType.audio,
          };

    final isVideoRenderingEnabled = !isVaultMasked &&
        track?.metadata[ContextTrackMetadata.keyVideoRenderingEnabled]
                ?.trim()
                .toLowerCase() ==
            'true';

    final isVideo = !isVaultMasked &&
        (trackPlayer == ContextTrackPlayer.video ||
            mediaType == ContextTrackMediaType.video);

    final mediaMode = switch (
        state?.playerState?.options.modes[VideoSwitchMediaModes.mediaKey]
    ) {
      final raw? => raw.trim().toLowerCase(),
      null => '',
    };
    final isVideoFirstMode = !isVaultMasked &&
        ((trackPlayer == ContextTrackPlayer.video && isVideoRenderingEnabled) ||
            mediaMode == VideoSwitchMediaModes.videoValue);

    final videoManifestId = isVaultMasked
        ? null
        : switch (track?.metadata[ContextTrackMetadata.keyMediaManifestId]) {
            final id? when id.trim().isNotEmpty => id.trim(),
            _ => null,
          };

    final pipDisallowed = isVaultMasked ||
        track?.metadata[ContextTrackMetadata.keyPipDisallowed]
                ?.trim()
                .toLowerCase() ==
            'true';

    final isAdvertisement = !isVaultMasked &&
        (track?.metadata[ContextTrackMetadata.keyIsAdvertisement]
                    ?.trim()
                    .toLowerCase() ==
                'true' ||
            trackUri.startsWith('spotify:ad:'));

    final VideoSwitchAvailability videoSwitchAvailability;
    if (isVaultMasked) {
      videoSwitchAvailability = const VideoSwitchUnavailable();
    } else if (state?.playerState case final ps?) {
      final effectivePlayerState = ps.track == null && track != null
          ? ps.toBuilder().track(track).build()
          : ps;
      videoSwitchAvailability =
          VideoSwitchAvailabilityResolver.resolve(effectivePlayerState);
    } else if (track != null) {
      videoSwitchAvailability = VideoSwitchAvailabilityResolver.resolve(
        PlayerState(track: track),
      );
    } else {
      videoSwitchAvailability = const VideoSwitchUnavailable();
    }

    final canvasMetadata = isVaultMasked || track == null
        ? null
        : CanvasMetadata.fromContextTrack(track);

    return NowPlayingViewModel(
      trackUri: trackUri,
      trackId: trackId,
      isSpotifySong: isSpotifySong,
      title: title,
      artist: artist,
      album: album,
      imageUrl: imageUrl,
      duration: duration,
      position: switch (state?.currentPosition) {
        final pos? => pos,
        null => Duration.zero,
      },
      isPlaying: isPlaying,
      transportPhase: transportPhase,
      isFavorite: false,
      shuffleMode: shuffleMode,
      repeatMode: repeatMode,
      artistUri: artistUri,
      canSeek: canSeek,
      canSkipNext: canSkipNext,
      canSkipPrev: canSkipPrev,
      isVaultMasked: isVaultMasked,
      isVideo: isVideo,
      isVideoFirstMode: isVideoFirstMode,
      mediaType: mediaType,
      videoManifestId: videoManifestId,
      isVideoRenderingEnabled: isVideoRenderingEnabled,
      pipDisallowed: pipDisallowed,
      isAdvertisement: isAdvertisement,
      videoSwitchAvailability: videoSwitchAvailability,
      canvasMetadata: canvasMetadata,
    );
  }

  NowPlayingViewModel copyWith({
    String? trackUri,
    String? trackId,
    bool? isSpotifySong,
    String? title,
    String? artist,
    String? album,
    String? imageUrl,
    Duration? duration,
    Duration? position,
    bool? isPlaying,
    NowPlayingTransportPhase? transportPhase,
    bool? isFavorite,
    QueueShuffleMode? shuffleMode,
    QueueRepeatMode? repeatMode,
    String? artistUri,
    bool? canSeek,
    bool? canSkipNext,
    bool? canSkipPrev,
    bool? isVaultMasked,
    bool? isVideo,
    bool? isVideoFirstMode,
    String? mediaType,
    String? videoManifestId,
    bool? isVideoRenderingEnabled,
    bool? pipDisallowed,
    bool? isAdvertisement,
    VideoSwitchAvailability? videoSwitchAvailability,
    CanvasMetadata? canvasMetadata,
  }) {
    return NowPlayingViewModel(
      trackUri: switch (trackUri) {
        final u? => u,
        null => this.trackUri,
      },
      trackId: switch (trackId) {
        final id? => id,
        null => this.trackId,
      },
      isSpotifySong: switch (isSpotifySong) {
        final flag? => flag,
        null => this.isSpotifySong,
      },
      title: switch (title) {
        final t? => t,
        null => this.title,
      },
      artist: switch (artist) {
        final a? => a,
        null => this.artist,
      },
      album: switch (album) {
        final al? => al,
        null => this.album,
      },
      imageUrl: switch (imageUrl) {
        final img? => img,
        null => this.imageUrl,
      },
      duration: switch (duration) {
        final d? => d,
        null => this.duration,
      },
      position: switch (position) {
        final p? => p,
        null => this.position,
      },
      isPlaying: switch (isPlaying) {
        final p? => p,
        null => this.isPlaying,
      },
      transportPhase: switch (transportPhase) {
        final tp? => tp,
        null => this.transportPhase,
      },
      isFavorite: switch (isFavorite) {
        final f? => f,
        null => this.isFavorite,
      },
      shuffleMode: switch (shuffleMode) {
        final s? => s,
        null => this.shuffleMode,
      },
      repeatMode: switch (repeatMode) {
        final r? => r,
        null => this.repeatMode,
      },
      artistUri: switch (artistUri) {
        final a? => a,
        null => this.artistUri,
      },
      canSeek: switch (canSeek) {
        final c? => c,
        null => this.canSeek,
      },
      canSkipNext: switch (canSkipNext) {
        final c? => c,
        null => this.canSkipNext,
      },
      canSkipPrev: switch (canSkipPrev) {
        final c? => c,
        null => this.canSkipPrev,
      },
      isVaultMasked: switch (isVaultMasked) {
        final m? => m,
        null => this.isVaultMasked,
      },
      isVideo: switch (isVideo) {
        final v? => v,
        null => this.isVideo,
      },
      isVideoFirstMode: switch (isVideoFirstMode) {
        final v? => v,
        null => this.isVideoFirstMode,
      },
      mediaType: switch (mediaType) {
        final m? => m,
        null => this.mediaType,
      },
      videoManifestId: switch (videoManifestId) {
        final id? => id,
        null => this.videoManifestId,
      },
      isVideoRenderingEnabled: switch (isVideoRenderingEnabled) {
        final e? => e,
        null => this.isVideoRenderingEnabled,
      },
      pipDisallowed: switch (pipDisallowed) {
        final d? => d,
        null => this.pipDisallowed,
      },
      isAdvertisement: switch (isAdvertisement) {
        final a? => a,
        null => this.isAdvertisement,
      },
      videoSwitchAvailability: switch (videoSwitchAvailability) {
        final avail? => avail,
        null => this.videoSwitchAvailability,
      },
      canvasMetadata: switch (canvasMetadata) {
        final c? => c,
        null => this.canvasMetadata,
      },
    );
  }
}
