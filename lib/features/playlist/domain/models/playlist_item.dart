import 'package:flutter/foundation.dart';

import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';
import 'package:musify_mu/features/home_feed/domain/models/traits/image_size.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_item_type.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_section_type.dart';
import 'package:musify_mu/features/playlist/domain/models/track_item_metadata.dart';

export 'playlist_item_type.dart';
export 'playlist_section_type.dart';

/// 1:1 Spotify playlist item model (`p.amb0`).
@immutable
final class PlaylistItem {
  final String uri;
  final String uid;
  final int rowPosition;
  final String addedBy;
  final int addedAt;
  final TrackItemMetadata? trackMetadata;
  final bool isHearted;
  final bool isDownloaded;
  final int offlineState;
  final OfflineItemState offlineItemState;
  final OfflinePlayability offlinePlayability;
  final PlaylistSectionType sectionType;

  const PlaylistItem({
    required this.uri,
    required this.uid,
    required this.rowPosition,
    this.addedBy = '',
    this.addedAt = 0,
    this.trackMetadata,
    this.isHearted = false,
    this.isDownloaded = false,
    this.offlineState = 0,
    this.offlineItemState = const OfflineItemNotDownloaded(),
    this.offlinePlayability = OfflinePlayability.unavailable,
    this.sectionType = PlaylistSectionType.standard,
  });

  /// 1:1 with `amb0.m27460a`: resolves cover URL for [size].
  String coverUrlForSize(ImageSize size) {
    final meta = trackMetadata;
    if (meta == null) return '';
    return meta.coverUrlForSize(size);
  }

  /// Entity type matching Spotify URI scheme and metadata (`qcb0.java`).
  PlaylistItemType get itemType {
    final meta = trackMetadata;
    if (uri.startsWith('spotify:episode:') ||
        (meta != null && meta.isEpisode)) {
      return PlaylistItemType.episode;
    }
    if (uri.startsWith('spotify:show:') || (meta != null && meta.isShow)) {
      return PlaylistItemType.show;
    }
    return PlaylistItemType.track;
  }

  bool get isEpisode => itemType == PlaylistItemType.episode;
  bool get isShow => itemType == PlaylistItemType.show;
  bool get isTrack => itemType == PlaylistItemType.track;
  bool get isPlayable => switch (trackMetadata) {
        final meta? => meta.isPlayable,
        null => true,
      };
  bool get isOfflineAvailable => offlinePlayability.isPlayableOffline;

  PlaylistItem copyWith({
    String? uri,
    String? uid,
    int? rowPosition,
    String? addedBy,
    int? addedAt,
    TrackItemMetadata? trackMetadata,
    bool? isHearted,
    bool? isDownloaded,
    int? offlineState,
    OfflineItemState? offlineItemState,
    OfflinePlayability? offlinePlayability,
    PlaylistSectionType? sectionType,
  }) {
    return PlaylistItem(
      uri: switch (uri) {
        final value? => value,
        null => this.uri,
      },
      uid: switch (uid) {
        final value? => value,
        null => this.uid,
      },
      rowPosition: switch (rowPosition) {
        final value? => value,
        null => this.rowPosition,
      },
      addedBy: switch (addedBy) {
        final value? => value,
        null => this.addedBy,
      },
      addedAt: switch (addedAt) {
        final value? => value,
        null => this.addedAt,
      },
      trackMetadata: switch (trackMetadata) {
        final value? => value,
        null => this.trackMetadata,
      },
      isHearted: switch (isHearted) {
        final value? => value,
        null => this.isHearted,
      },
      isDownloaded: switch (isDownloaded) {
        final value? => value,
        null => this.isDownloaded,
      },
      offlineState: switch (offlineState) {
        final value? => value,
        null => this.offlineState,
      },
      offlineItemState: switch (offlineItemState) {
        final value? => value,
        null => this.offlineItemState,
      },
      offlinePlayability: switch (offlinePlayability) {
        final value? => value,
        null => this.offlinePlayability,
      },
      sectionType: switch (sectionType) {
        final value? => value,
        null => this.sectionType,
      },
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PlaylistItem &&
          uri == other.uri &&
          uid == other.uid &&
          rowPosition == other.rowPosition &&
          addedBy == other.addedBy &&
          addedAt == other.addedAt &&
          trackMetadata == other.trackMetadata &&
          isHearted == other.isHearted &&
          isDownloaded == other.isDownloaded &&
          offlineState == other.offlineState &&
          offlineItemState == other.offlineItemState &&
          offlinePlayability == other.offlinePlayability &&
          sectionType == other.sectionType);

  @override
  int get hashCode => Object.hash(
        uri,
        uid,
        rowPosition,
        addedBy,
        addedAt,
        trackMetadata,
        isHearted,
        isDownloaded,
        offlineState,
        offlineItemState,
        offlinePlayability,
        sectionType,
      );
}
