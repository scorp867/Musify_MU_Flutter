// 1:1 replica of Spotify VideoAssociation metadata extraction
// (`com/spotify/extendedmetadata/extensions/videoassociationsimpl/proto/VideoAssociations.java`,
// `ContextTrack.Metadata` in `com/spotify/player/model/ContextTrack.java`).

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../../../player/domain/models/context_track.dart';

/// Immutable representation of a track's associated music video / audio link
/// parsed from [ContextTrack.metadata].
@immutable
class VideoAssociation extends Equatable {
  const VideoAssociation({
    required this.trackUri,
    this.videoUri,
    this.manifestId,
    this.audioAssociationUri,
    this.audioAssociationImageSmall,
    this.mediaType,
  });

  /// Vault masking metadata key that suppresses video associations.
  static const String vaultMaskedKey = 'musify_vault_masked';

  /// URI of the track carrying this association metadata.
  final String trackUri;

  /// Linked video track URI (`ContextTrackMetadata.keyVideoAssociation`).
  final String? videoUri;

  /// Linked or active video manifest ID (`associated_video_id` or `media.manifest_id`).
  final String? manifestId;

  /// Linked audio counterpart URI (`ContextTrackMetadata.keyAudioAssociation`).
  final String? audioAssociationUri;

  /// Thumbnail URL for the linked audio counterpart (`audio_association_image_small`).
  final String? audioAssociationImageSmall;

  /// Raw `media.type` value (`audio`, `video`, `mixed`) if present.
  final String? mediaType;

  /// Whether a linked video target (`videoUri` or `manifestId`) is present.
  bool get hasVideoTarget => switch ((videoUri, manifestId)) {
    (final uri?, _) when uri.isNotEmpty => true,
    (_, final id?) when id.isNotEmpty => true,
    _ => false,
  };

  /// Whether a linked audio counterpart URI is present.
  bool get hasAudioTarget => switch (audioAssociationUri) {
    final uri? when uri.isNotEmpty => true,
    _ => false,
  };

  /// Parses [VideoAssociation] from [track.metadata].
  ///
  /// Returns `null` when [track] is vault-masked (`musify_vault_masked == 'true'`)
  /// or carries no video/audio association metadata.
  static VideoAssociation? fromContextTrack(ContextTrack track) {
    return fromMetadata(
      trackUri: track.uri,
      metadata: track.metadata,
    );
  }

  /// Parses [VideoAssociation] directly from a metadata map.
  static VideoAssociation? fromMetadata({
    required String trackUri,
    required Map<String, String> metadata,
  }) {
    if (metadata[vaultMaskedKey] == 'true') {
      return null;
    }

    final associatedVideoId = _nonBlankOrNull(
      metadata[ContextTrackMetadata.keyAssociatedVideoManifestId],
    );
    final videoAssociationUri = _nonBlankOrNull(
      metadata[ContextTrackMetadata.keyVideoAssociation],
    );
    final audioAssociationUri = _nonBlankOrNull(
      metadata[ContextTrackMetadata.keyAudioAssociation],
    );
    final audioAssociationImageSmall = _nonBlankOrNull(
      metadata[ContextTrackMetadata.keyAudioAssociationImageSmall],
    );
    final mediaManifestId = _nonBlankOrNull(
      metadata[ContextTrackMetadata.keyMediaManifestId],
    );
    final mediaType = _nonBlankOrNull(
      metadata[ContextTrackMetadata.keyMediaType],
    )?.toLowerCase();
    final trackPlayer = _nonBlankOrNull(
      metadata[ContextTrackMetadata.keyTrackPlayer],
    )?.toLowerCase();

    final bool mediaSupportsVideo =
        mediaType == ContextTrackMediaType.video ||
        mediaType == ContextTrackMediaType.mixed ||
        trackPlayer == ContextTrackPlayer.video;

    final String? resolvedManifestId = switch (associatedVideoId) {
      final id? => id,
      null => mediaSupportsVideo ? mediaManifestId : null,
    };

    final bool hasAnyAssociation =
        videoAssociationUri != null ||
        resolvedManifestId != null ||
        audioAssociationUri != null ||
        audioAssociationImageSmall != null;

    if (!hasAnyAssociation) {
      return null;
    }

    return VideoAssociation(
      trackUri: trackUri,
      videoUri: videoAssociationUri,
      manifestId: resolvedManifestId,
      audioAssociationUri: audioAssociationUri,
      audioAssociationImageSmall: audioAssociationImageSmall,
      mediaType: mediaType,
    );
  }

  static String? _nonBlankOrNull(String? raw) {
    if (raw case final value?) {
      final trimmed = value.trim();
      if (trimmed.isNotEmpty) {
        return trimmed;
      }
    }
    return null;
  }

  @override
  List<Object?> get props => <Object?>[
    trackUri,
    videoUri,
    manifestId,
    audioAssociationUri,
    audioAssociationImageSmall,
    mediaType,
  ];
}
