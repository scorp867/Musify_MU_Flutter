// 1:1 replica of Spotify Audio <-> Video switch availability & restriction
// resolution (`p199p/jfl1.java:1676-1710`, `p199p/nqs0.java`, `p199p/lh6.java`,
// and native `liborbit-jni-spotify.so` `disallow_signals` @ `0x0eb9fc0`).

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../../../player/domain/models/context_track.dart';
import '../../../player/domain/models/player_state.dart';
import '../../../player/domain/models/restrictions.dart';
import 'video_association.dart';

/// Exact Spotify `ContextPlayer` signal IDs for in-track audio/video switching.
abstract final class VideoSwitchSignals {
  static const String switchToVideo = 'switch-to-video';
  static const String switchToAudio = 'switch-to-audio';
}

/// Exact Spotify `PlayerOptions.modes` keys and values for media switching.
abstract final class VideoSwitchMediaModes {
  static const String mediaKey = 'media';
  static const String videoValue = 'video';
  static const String audioValue = 'audio';
}

/// Exact Spotify `Restrictions.disallowSignals` reason tokens
/// (`p199p/nqs0.java` + native `0x0eb9fc0`).
abstract final class VideoSwitchRestrictionReasons {
  static const String disallowedByAccountManager =
      'disallowed_by_account_manager';
  static const String musicVideoDisabledByUserSetting =
      'disallowed_by_user_setting:music-video-disabled';
  static const String otherVideoDisabledByUserSetting =
      'disallowed_by_user_setting:other-video-disabled';
  static const String notSupportedByDevice = 'not_supported_by_device';
  static const String ageAssuranceRequired = 'age_assurance_required';
  static const String unavailable = 'unavailable';

  static const Set<String> knownReasons = <String>{
    disallowedByAccountManager,
    musicVideoDisabledByUserSetting,
    otherVideoDisabledByUserSetting,
    notSupportedByDevice,
    ageAssuranceRequired,
    unavailable,
  };
}

/// Direction of a requested audio/video mode transition.
enum VideoSwitchDirection {
  toVideo,
  toAudio,
}

/// Exhaustive Dart 3 sealed availability state for the Switch to Video / Audio
/// control.
@immutable
sealed class VideoSwitchAvailability extends Equatable {
  const VideoSwitchAvailability();
}

/// Switching is not applicable for the current track or suppressed by Vault.
final class VideoSwitchUnavailable extends VideoSwitchAvailability {
  const VideoSwitchUnavailable();

  @override
  List<Object?> get props => const <Object?>[];
}

/// Current track is in audio mode and can switch to its associated video.
final class CanSwitchToVideo extends VideoSwitchAvailability {
  const CanSwitchToVideo({
    required this.trackUri,
    this.association,
  });

  final String trackUri;
  final VideoAssociation? association;

  @override
  List<Object?> get props => <Object?>[trackUri, association];
}

/// Current track is in video mode and can switch back to audio.
final class CanSwitchToAudio extends VideoSwitchAvailability {
  const CanSwitchToAudio({
    required this.trackUri,
    this.association,
  });

  final String trackUri;
  final VideoAssociation? association;

  @override
  List<Object?> get props => <Object?>[trackUri, association];
}

/// Switching toward [targetDirection] is disallowed by `ContextPlayer`
/// restrictions (`disallowSignals`).
final class VideoSwitchRestricted extends VideoSwitchAvailability {
  VideoSwitchRestricted({
    required this.targetDirection,
    required Set<String> reasons,
  }) : reasons = Set<String>.unmodifiable(reasons);

  final VideoSwitchDirection targetDirection;
  final Set<String> reasons;

  /// Whether Spotify hides the button entirely rather than dimming it.
  bool get shouldHideButton =>
      reasons.contains(VideoSwitchRestrictionReasons.unavailable);

  /// Whether age verification / assurance is required (`av_verification_badge`).
  bool get requiresAgeAssurance =>
      reasons.contains(VideoSwitchRestrictionReasons.ageAssuranceRequired);

  /// Whether disabled by an explicit user preference.
  bool get isDisabledByUserSetting =>
      reasons.contains(
        VideoSwitchRestrictionReasons.musicVideoDisabledByUserSetting,
      ) ||
      reasons.contains(
        VideoSwitchRestrictionReasons.otherVideoDisabledByUserSetting,
      );

  /// Whether blocked by account manager policy.
  bool get isDisallowedByAccount => reasons.contains(
    VideoSwitchRestrictionReasons.disallowedByAccountManager,
  );

  /// Whether the current device does not support video switching.
  bool get isUnsupportedByDevice =>
      reasons.contains(VideoSwitchRestrictionReasons.notSupportedByDevice);

  @override
  List<Object?> get props => <Object?>[
    targetDirection,
    reasons.toList()..sort(),
  ];
}

/// Pure, deterministic resolver translating Spotify [PlayerState] into
/// [VideoSwitchAvailability] (`jfl1.m54935m`, `nqs0.m66484a`, `lh6.java`).
abstract final class VideoSwitchAvailabilityResolver {
  static const String _vaultMaskedKey = 'musify_vault_masked';
  static const String _roomContextPrefix = 'spotify:room:';
  static const String _listeningPartyContextPrefix =
      'spotify:list:listening-party:';

  /// Resolves switch availability strictly from [playerState].
  static VideoSwitchAvailability resolve(PlayerState playerState) {
    final track = playerState.track;
    if (track == null || track.uri.isEmpty || track.isDelimiter()) {
      return const VideoSwitchUnavailable();
    }

    if (track.metadata[_vaultMaskedKey] == 'true') {
      return const VideoSwitchUnavailable();
    }

    if (_isExcludedSocialContext(playerState, track)) {
      return const VideoSwitchUnavailable();
    }

    final association = VideoAssociation.fromContextTrack(track);
    final mediaMode = playerState.options.modes[VideoSwitchMediaModes.mediaKey]
        ?.trim()
        .toLowerCase();
    final trackPlayer = track.metadata[ContextTrackMetadata.keyTrackPlayer]
        ?.trim()
        .toLowerCase();
    final mediaType = track.metadata[ContextTrackMetadata.keyMediaType]
        ?.trim()
        .toLowerCase();

    final bool isCurrentlyVideo =
        mediaMode == VideoSwitchMediaModes.videoValue ||
        trackPlayer == ContextTrackPlayer.video ||
        mediaType == ContextTrackMediaType.video;

    final toVideoDisallow = _extractReasons(
      playerState.restrictions.disallowSignals[VideoSwitchSignals.switchToVideo],
    );
    final toAudioDisallow = _extractReasons(
      playerState.restrictions.disallowSignals[VideoSwitchSignals.switchToAudio],
    );

    final bool hasSwitchToVideoSignal = playerState.signals.contains(
      VideoSwitchSignals.switchToVideo,
    );
    final bool hasSwitchToAudioSignal = playerState.signals.contains(
      VideoSwitchSignals.switchToAudio,
    );

    // 1. Explicit ContextPlayer capability signals take primary precedence.
    if (hasSwitchToVideoSignal && hasSwitchToAudioSignal) {
      if (isCurrentlyVideo) {
        return _resolveToAudio(
          trackUri: track.uri,
          association: association,
          disallowReasons: toAudioDisallow,
        );
      }
      return _resolveToVideo(
        trackUri: track.uri,
        association: association,
        disallowReasons: toVideoDisallow,
      );
    }

    if (hasSwitchToAudioSignal) {
      return _resolveToAudio(
        trackUri: track.uri,
        association: association,
        disallowReasons: toAudioDisallow,
      );
    }

    if (hasSwitchToVideoSignal) {
      return _resolveToVideo(
        trackUri: track.uri,
        association: association,
        disallowReasons: toVideoDisallow,
      );
    }

    // 2. Explicit disallowSignals still surface restricted states even when
    // the signal is omitted from `playerState.signals` (`jfl1.java:1693`, `nqs0.java`).
    if (isCurrentlyVideo) {
      if (toAudioDisallow.isNotEmpty) {
        return VideoSwitchRestricted(
          targetDirection: VideoSwitchDirection.toAudio,
          reasons: toAudioDisallow,
        );
      }
      if (toVideoDisallow.isNotEmpty) {
        return VideoSwitchRestricted(
          targetDirection: VideoSwitchDirection.toVideo,
          reasons: toVideoDisallow,
        );
      }
    } else {
      if (toVideoDisallow.isNotEmpty) {
        return VideoSwitchRestricted(
          targetDirection: VideoSwitchDirection.toVideo,
          reasons: toVideoDisallow,
        );
      }
      if (toAudioDisallow.isNotEmpty) {
        return VideoSwitchRestricted(
          targetDirection: VideoSwitchDirection.toAudio,
          reasons: toAudioDisallow,
        );
      }
    }

    // 3. Fallback to options.modes['media'] and ContextTrack association metadata
    // when native signals have not been emitted yet.
    if (isCurrentlyVideo) {
      final bool canFallBackToAudio =
          mediaMode == VideoSwitchMediaModes.videoValue ||
          mediaType == ContextTrackMediaType.mixed ||
          (association != null && association.hasAudioTarget);
      if (canFallBackToAudio) {
        return CanSwitchToAudio(
          trackUri: track.uri,
          association: association,
        );
      }
      return const VideoSwitchUnavailable();
    }

    final bool canSwitchFromMetadata =
        mediaType == ContextTrackMediaType.mixed ||
        (association != null && association.hasVideoTarget);
    if (canSwitchFromMetadata) {
      return CanSwitchToVideo(
        trackUri: track.uri,
        association: association,
      );
    }

    return const VideoSwitchUnavailable();
  }

  static VideoSwitchAvailability _resolveToVideo({
    required String trackUri,
    required VideoAssociation? association,
    required Set<String> disallowReasons,
  }) {
    if (disallowReasons.isNotEmpty) {
      return VideoSwitchRestricted(
        targetDirection: VideoSwitchDirection.toVideo,
        reasons: disallowReasons,
      );
    }
    return CanSwitchToVideo(
      trackUri: trackUri,
      association: association,
    );
  }

  static VideoSwitchAvailability _resolveToAudio({
    required String trackUri,
    required VideoAssociation? association,
    required Set<String> disallowReasons,
  }) {
    if (disallowReasons.isNotEmpty) {
      return VideoSwitchRestricted(
        targetDirection: VideoSwitchDirection.toAudio,
        reasons: disallowReasons,
      );
    }
    return CanSwitchToAudio(
      trackUri: trackUri,
      association: association,
    );
  }

  static bool _isExcludedSocialContext(
    PlayerState playerState,
    ContextTrack track,
  ) {
    final trackContextUri = switch (track.metadata[ContextTrackMetadata.keyContextUri]) {
      final raw? => raw.trim(),
      null => '',
    };
    final stateContextUri = playerState.contextUri.trim();
    return _matchesExcludedPrefix(trackContextUri) ||
        _matchesExcludedPrefix(stateContextUri);
  }

  static bool _matchesExcludedPrefix(String uri) {
    return uri.startsWith(_roomContextPrefix) ||
        uri.startsWith(_listeningPartyContextPrefix);
  }

  static Set<String> _extractReasons(RestrictionReasons? restrictionReasons) {
    if (restrictionReasons == null || restrictionReasons.reasons.isEmpty) {
      return const <String>{};
    }
    final normalized = <String>{};
    for (final entry in restrictionReasons.reasons) {
      for (final token in entry.split(',')) {
        final trimmed = token.trim();
        if (trimmed.isNotEmpty) {
          normalized.add(trimmed);
        }
      }
    }
    return normalized;
  }
}
