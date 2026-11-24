import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';
import 'package:uuid/uuid.dart';

/// Immutable media descriptor mirroring `p199p.ufs0`.
@immutable
final class PlayableMedia extends Equatable {
  PlayableMedia({
    required this.uri,
    this.isAudioOnlyAllowed = false,
    this.isRoyaltyMedia = false,
    Map<String, String> metadata = const <String, String>{},
  }) : metadata = UnmodifiableMapView<String, String>(
         Map<String, String>.from(metadata),
       );

  /// Media URI (e.g., `spotify-video://<manifest_id>`, HLS `.m3u8`, or progressive URL).
  final String uri;

  /// Whether playback may continue audio-only when backgrounded or video is disabled.
  final bool isAudioOnlyAllowed;

  /// Whether royalty stream accounting applies (`metadata_keys.internal.is_royalty_media`).
  final bool isRoyaltyMedia;

  /// Unmodifiable metadata map (`playback_id`, `feature_tracking_id`, `endvideo_track_uri`, etc.).
  final Map<String, String> metadata;

  /// Convenience accessor for `metadata['playback_id']`.
  String? get contextPlaybackId => metadata['playback_id'];

  /// Convenience accessor for `metadata['endvideo_track_uri']`.
  String? get trackUri => metadata['endvideo_track_uri'];

  PlayableMedia copyWith({
    String? uri,
    bool? isAudioOnlyAllowed,
    bool? isRoyaltyMedia,
    Map<String, String>? metadata,
  }) {
    return PlayableMedia(
      uri: uri ?? this.uri,
      isAudioOnlyAllowed: isAudioOnlyAllowed ?? this.isAudioOnlyAllowed,
      isRoyaltyMedia: isRoyaltyMedia ?? this.isRoyaltyMedia,
      metadata: metadata ?? this.metadata,
    );
  }

  @override
  List<Object?> get props => <Object?>[
    uri,
    isAudioOnlyAllowed,
    isRoyaltyMedia,
    metadata,
  ];
}

/// Active playable wrapper mirroring `p199p.sds0`.
@immutable
final class Playable extends Equatable {
  const Playable({
    required this.media,
    required this.featureOrigin,
    required this.playbackId,
  });

  /// Creates a [Playable] generating a fresh UUID v4 [playbackId] when omitted.
  factory Playable.create({
    required PlayableMedia media,
    required String featureOrigin,
    String? playbackId,
  }) {
    final resolvedId = playbackId ?? const Uuid().v4();
    return Playable(
      media: media,
      featureOrigin: featureOrigin,
      playbackId: resolvedId,
    );
  }

  final PlayableMedia media;
  final String featureOrigin;
  final String playbackId;

  /// Resolves the track URI matching `ibl1.m51868s(sds0)`: prefers `endvideo_track_uri` metadata,
  /// then `media.uri`.
  String get resolvedTrackUri {
    final fromMetadata = media.metadata['endvideo_track_uri'];
    if (fromMetadata != null && fromMetadata.isNotEmpty) {
      return fromMetadata;
    }
    return media.uri;
  }

  @override
  List<Object?> get props => <Object?>[media, featureOrigin, playbackId];
}
