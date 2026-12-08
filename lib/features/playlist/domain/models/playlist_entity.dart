library;

import 'package:flutter/foundation.dart';

import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';

import 'playlist_item.dart';
import 'playlist_metadata.dart';
import 'sort_order.dart';

/// 1:1 replica of Spotify's `akb0.java` playlist entity model.
@immutable
class PlaylistEntity {
  final PlaylistMetadata metadata;
  final List<PlaylistItem> items;
  final int totalLength;
  final int unfilteredLength;
  final bool isLoaded;
  final bool hasMore;
  final ProvidedSortOrder sortOrder;
  final bool isShuffled;
  final bool isDownloaded;
  final OfflineContextState offlineContextState;

  const PlaylistEntity({
    required this.metadata,
    this.items = const [],
    this.totalLength = 0,
    this.unfilteredLength = 0,
    this.isLoaded = false,
    this.hasMore = false,
    this.sortOrder = ProvidedSortOrder.custom,
    this.isShuffled = false,
    this.isDownloaded = false,
    this.offlineContextState = const OfflineContextNotDownloaded(),
  });

  String get uri => metadata.uri;
  String get name => metadata.name;
  String get description => metadata.description;
  String get ownerName =>
      metadata.ownerName.isNotEmpty ? metadata.ownerName : metadata.ownerUsername;
  String get ownerAvatarUrl => metadata.ownerAvatarUrl;
  String get pictureUrl => metadata.picture;
  int get followersCount => metadata.followersCount;
  int get totalDurationMs => metadata.totalDurationMs;
  bool get isFollowed => metadata.isFollowed;
  bool get isCollaborative => metadata.isCollaborative;
  bool get canEdit => metadata.canEdit;

  PlaylistEntity copyWith({
    PlaylistMetadata? metadata,
    List<PlaylistItem>? items,
    int? totalLength,
    int? unfilteredLength,
    bool? isLoaded,
    bool? hasMore,
    ProvidedSortOrder? sortOrder,
    bool? isShuffled,
    bool? isDownloaded,
    OfflineContextState? offlineContextState,
  }) {
    return PlaylistEntity(
      metadata: switch (metadata) {
        final value? => value,
        null => this.metadata,
      },
      items: switch (items) {
        final value? => value,
        null => this.items,
      },
      totalLength: switch (totalLength) {
        final value? => value,
        null => this.totalLength,
      },
      unfilteredLength: switch (unfilteredLength) {
        final value? => value,
        null => this.unfilteredLength,
      },
      isLoaded: switch (isLoaded) {
        final value? => value,
        null => this.isLoaded,
      },
      hasMore: switch (hasMore) {
        final value? => value,
        null => this.hasMore,
      },
      sortOrder: switch (sortOrder) {
        final value? => value,
        null => this.sortOrder,
      },
      isShuffled: switch (isShuffled) {
        final value? => value,
        null => this.isShuffled,
      },
      isDownloaded: switch (isDownloaded) {
        final value? => value,
        null => this.isDownloaded,
      },
      offlineContextState: switch (offlineContextState) {
        final value? => value,
        null => this.offlineContextState,
      },
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PlaylistEntity &&
          runtimeType == other.runtimeType &&
          metadata == other.metadata &&
          listEquals(items, other.items) &&
          totalLength == other.totalLength &&
          unfilteredLength == other.unfilteredLength &&
          isLoaded == other.isLoaded &&
          hasMore == other.hasMore &&
          sortOrder == other.sortOrder &&
          isShuffled == other.isShuffled &&
          isDownloaded == other.isDownloaded &&
          offlineContextState == other.offlineContextState);

  @override
  int get hashCode => Object.hash(
        metadata,
        Object.hashAll(items),
        totalLength,
        unfilteredLength,
        isLoaded,
        hasMore,
        sortOrder,
        isShuffled,
        isDownloaded,
        offlineContextState,
      );

  @override
  String toString() =>
      'PlaylistEntity(uri: $uri, name: $name, itemsCount: ${items.length}, total: $totalLength)';
}
