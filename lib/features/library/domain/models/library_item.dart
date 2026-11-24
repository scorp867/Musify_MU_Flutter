import 'package:equatable/equatable.dart';

/// A single item in the user's library (playlist, artist, show, album).
class LibraryItem extends Equatable {
  final String uri;
  final String type;
  final String name;
  final String? imageUrl;

  /// Canonical Spotify username of the playlist owner (preserved for policy
  /// checks and profile resolution).
  final String? ownerUsername;

  /// Human-facing owner display name rendered in Library (`"Playlist • <owner>"`)
  /// and `MoreOptionsBottomSheet`.
  final String? ownerName;
  final DateTime? addedAt;
  final bool isPinned;
  final int? trackCount;

  /// First 4 unique album art URLs for client-side mosaic rendering.
  /// Non-empty only for playlists without a custom cover.
  final List<String> mosaicImageUrls;

  const LibraryItem({
    required this.uri,
    required this.type,
    required this.name,
    this.imageUrl,
    this.ownerUsername,
    this.ownerName,
    this.addedAt,
    this.isPinned = false,
    this.trackCount,
    this.mosaicImageUrls = const [],
  });

  @override
  List<Object?> get props => [
        uri,
        type,
        name,
        imageUrl,
        ownerUsername,
        ownerName,
        addedAt,
        isPinned,
        trackCount,
        mosaicImageUrls,
      ];

  /// Creates a copy with updated fields.
  LibraryItem copyWith({
    String? name,
    String? imageUrl,
    String? ownerUsername,
    String? ownerName,
    bool? isPinned,
    int? trackCount,
    List<String>? mosaicImageUrls,
  }) {
    return LibraryItem(
      uri: uri,
      type: type,
      name: switch (name) {
        final String next => next,
        null => this.name,
      },
      imageUrl: switch (imageUrl) {
        final String next => next,
        null => this.imageUrl,
      },
      ownerUsername: switch (ownerUsername) {
        final String next => next,
        null => this.ownerUsername,
      },
      ownerName: switch (ownerName) {
        final String next => next,
        null => this.ownerName,
      },
      addedAt: addedAt,
      isPinned: switch (isPinned) {
        final bool next => next,
        null => this.isPinned,
      },
      trackCount: switch (trackCount) {
        final int next => next,
        null => this.trackCount,
      },
      mosaicImageUrls: switch (mosaicImageUrls) {
        final List<String> next => next,
        null => this.mosaicImageUrls,
      },
    );
  }
}
