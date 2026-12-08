import 'package:musify_mu/core/kodiak/statement/data_requirement.dart';
import 'package:musify_mu/core/kodiak/statement/data_statement.dart';
import 'package:musify_mu/core/media/extended_metadata_service.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';
import 'package:musify_mu/features/home_feed/domain/models/traits.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_entity.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_item.dart';
import 'package:musify_mu/features/playlist/domain/models/track_item_metadata.dart';

/// Kodiak DataStatement declaration for Spotify playlist rows (`skr0.java` / `ybm0.java`).
const playlistTrackDataStatement = DataStatement([
  DataRequirement(
    extensionKindValue: 10,
    priority: DataPriority.required,
    traitType: TrackV4,
  ),
  DataRequirement(
    extensionKindValue: 12,
    priority: DataPriority.optional,
    traitType: EpisodeV4,
  ),
  DataRequirement(
    extensionKindValue: 179,
    priority: DataPriority.optional,
    traitType: VisualIdentityTrait,
  ),
  DataRequirement(
    extensionKindValue: 178,
    priority: DataPriority.optional,
    traitType: IdentityTrait,
  ),
  DataRequirement(
    extensionKindValue: 194,
    priority: DataPriority.optional,
    traitType: ConsumptionExperienceTrait,
  ),
]);

/// Decorates playlist items with `TrackV4` and `EpisodeV4` metadata in a single flight request
/// and stamps live offline download states when an [OfflineAvailabilityRepository] is attached.
class PlaylistKodiakDecorator {
  static const CoverImage _emptyCover = CoverImage();

  final ExtendedMetadataService _metadataService;
  final void Function(List<String> trackUris)? _onPrefetchTrackHeads;
  final OfflineAvailabilityRepository? _offlineRepository;

  const PlaylistKodiakDecorator({
    required ExtendedMetadataService metadataService,
    void Function(List<String> trackUris)? onPrefetchTrackHeads,
    OfflineAvailabilityRepository? offlineRepository,
  })  : _metadataService = metadataService,
        _onPrefetchTrackHeads = onPrefetchTrackHeads,
        _offlineRepository = offlineRepository;

  /// Enriches [playlist] purely from the local `DataPool` / `KodiakDiskCache`
  /// without performing any network I/O. Ideal for instant offline rendering
  /// and zero-latency playback startup.
  Future<PlaylistEntity> decorateFromCache(PlaylistEntity playlist) async {
    if (playlist.items.isEmpty) {
      return applyOfflineStates(playlist);
    }

    await _metadataService.ensureLoaded();

    final tracks = <String, TrackV4>{};
    final episodes = <String, EpisodeV4>{};

    for (final item in playlist.items) {
      final uri = item.uri;
      if (uri.isEmpty) continue;
      if (uri.startsWith('spotify:episode:')) {
        if (_metadataService.getCachedEpisode(uri) case final cachedEp?) {
          episodes[uri] = cachedEp;
        }
      } else if (uri.startsWith('spotify:track:')) {
        if (_metadataService.getCachedTrack(uri) case final cachedTrack?) {
          tracks[uri] = cachedTrack;
        }
      }
    }

    if (tracks.isEmpty && episodes.isEmpty) {
      return applyOfflineStates(playlist);
    }

    _triggerHeadPrefetch(playlist);
    return applyOfflineStates(_applyResolved(playlist, tracks, episodes));
  }

  Future<PlaylistEntity> decorate(PlaylistEntity playlist) async {
    if (playlist.items.isEmpty) {
      return applyOfflineStates(playlist);
    }

    final uris = playlist.items
        .map((item) => item.uri)
        .where((uri) => uri.isNotEmpty)
        .toList(growable: false);

    if (uris.isEmpty) {
      return applyOfflineStates(playlist);
    }

    final resolved = await _metadataService.fetchEntitiesSingleRequest(uris);
    if (resolved.tracks.isEmpty && resolved.episodes.isEmpty) {
      return applyOfflineStates(playlist);
    }

    _triggerHeadPrefetch(playlist);
    return applyOfflineStates(
      _applyResolved(playlist, resolved.tracks, resolved.episodes),
    );
  }

  /// Stamps live [OfflineContextState], [OfflineItemState], and [OfflinePlayability]
  /// from [OfflineAvailabilityRepository] onto [playlist].
  PlaylistEntity applyOfflineStates(
    PlaylistEntity playlist, {
    OfflineAvailabilitySnapshot? snapshotOverride,
  }) {
    final snapshot = switch (snapshotOverride) {
      final provided? => provided,
      null => _offlineRepository?.currentSnapshot,
    };
    if (snapshot == null) {
      return playlist;
    }
    return applyOfflineSnapshot(playlist, snapshot);
  }

  /// Pure function applying [snapshot] offline availability & download states
  /// onto [playlist] and all its items.
  static PlaylistEntity applyOfflineSnapshot(
    PlaylistEntity playlist,
    OfflineAvailabilitySnapshot snapshot,
  ) {
    final contextState = snapshot.contextStateFor(playlist.uri);
    final isContextDownloaded = contextState is OfflineContextDownloaded;

    var itemsChanged = false;
    final updatedItems = List<PlaylistItem>.generate(
      playlist.items.length,
      (index) {
        final item = playlist.items[index];
        final itemState = snapshot.itemStateFor(item.uri);
        final playability = snapshot.playabilityFor(item.uri);
        final isDownloaded = itemState.isDownloaded;
        final nativeCode = itemState.nativeCode;
        if (item.offlineItemState == itemState &&
            item.offlinePlayability == playability &&
            item.isDownloaded == isDownloaded &&
            item.offlineState == nativeCode) {
          return item;
        }
        itemsChanged = true;
        return item.copyWith(
          offlineItemState: itemState,
          offlinePlayability: playability,
          isDownloaded: isDownloaded,
          offlineState: nativeCode,
        );
      },
      growable: false,
    );

    if (!itemsChanged &&
        playlist.offlineContextState == contextState &&
        playlist.isDownloaded == isContextDownloaded) {
      return playlist;
    }

    return playlist.copyWith(
      offlineContextState: contextState,
      isDownloaded: isContextDownloaded,
      items: itemsChanged ? List<PlaylistItem>.unmodifiable(updatedItems) : null,
    );
  }

  void _triggerHeadPrefetch(PlaylistEntity playlist) {
    final cb = _onPrefetchTrackHeads;
    if (cb == null || playlist.items.isEmpty) return;
    final playableUris = playlist.items
        .where((item) =>
            item.uri.startsWith('spotify:track:') ||
            item.uri.startsWith('spotify:episode:'))
        .map((item) => item.uri)
        .take(10)
        .toList(growable: false);
    if (playableUris.isNotEmpty) {
      cb(playableUris);
    }
  }

  PlaylistEntity _applyResolved(
    PlaylistEntity playlist,
    Map<String, TrackV4> tracks,
    Map<String, EpisodeV4> episodes,
  ) {
    final enrichedItems = <PlaylistItem>[];
    var calculatedTotalDurationMs = 0;
    String? derivedFirstCover;

    for (final item in playlist.items) {
      final existingMeta = item.trackMetadata;
      final TrackItemMetadata? enriched;
      if (tracks[item.uri] case final trackV4?) {
        enriched = _fromTrack(item, trackV4, existingMeta);
      } else if (episodes[item.uri] case final episodeV4?) {
        enriched = _fromEpisode(item, episodeV4, existingMeta);
      } else {
        enriched = existingMeta;
      }

      if (enriched != null) {
        calculatedTotalDurationMs += enriched.durationMs;
        if (derivedFirstCover == null) {
          final cover = enriched.coverUrlForSize(ImageSize.large);
          if (cover.isNotEmpty) derivedFirstCover = cover;
        }
      }

      enrichedItems.add(
        identical(enriched, existingMeta)
            ? item
            : item.copyWith(trackMetadata: enriched),
      );
    }

    final String coverPicture;
    if (playlist.pictureUrl.isNotEmpty) {
      coverPicture = playlist.pictureUrl;
    } else if (derivedFirstCover case final derived?) {
      coverPicture = derived;
    } else {
      coverPicture = '';
    }

    final updatedMetadata = playlist.metadata.copyWith(
      totalDurationMs: calculatedTotalDurationMs > 0
          ? calculatedTotalDurationMs
          : playlist.metadata.totalDurationMs,
      picture: coverPicture,
    );

    return playlist.copyWith(
      metadata: updatedMetadata,
      items: List<PlaylistItem>.unmodifiable(enrichedItems),
    );
  }

  static TrackItemMetadata _fromTrack(
    PlaylistItem item,
    TrackV4 track,
    TrackItemMetadata? existing,
  ) {
    final artistNames = track.artists
        .map((a) => a.name)
        .where((n) => n.isNotEmpty)
        .toList(growable: false);
    final artistUris = track.artists
        .map((a) => a.uri)
        .where((u) => u.isNotEmpty)
        .toList(growable: false);

    return TrackItemMetadata(
      coverImage: existing != null ? existing.coverImage : _emptyCover,
      title: track.name.isNotEmpty
          ? track.name
          : (existing != null ? existing.title : ''),
      uri: item.uri,
      isPlayable: existing != null ? existing.isPlayable : true,
      isExplicit: track.isExplicit,
      is19Plus: existing != null ? existing.is19Plus : false,
      durationMs: track.duration > 0
          ? track.duration
          : (existing != null ? existing.durationMs : 0),
      albumName: track.albumName.isNotEmpty
          ? track.albumName
          : (existing != null ? existing.albumName : ''),
      albumUri: track.albumUri.isNotEmpty
          ? track.albumUri
          : (existing != null ? existing.albumUri : ''),
      albumCoverImage: track.albumCover != _emptyCover
          ? track.albumCover
          : (existing != null ? existing.albumCoverImage : _emptyCover),
      artists: artistNames.isNotEmpty
          ? List<String>.unmodifiable(artistNames)
          : (existing != null ? existing.artists : const <String>[]),
      artistUris: artistUris.isNotEmpty
          ? List<String>.unmodifiable(artistUris)
          : (existing != null ? existing.artistUris : const <String>[]),
      offlineState: item.offlineItemState.nativeCode,
      canonicalUri: track.id.isNotEmpty
          ? 'spotify:track:${track.id}'
          : (existing != null ? existing.canonicalUri : ''),
    );
  }

  static TrackItemMetadata _fromEpisode(
    PlaylistItem item,
    EpisodeV4 episode,
    TrackItemMetadata? existing,
  ) {
    final String showName;
    if (episode.show case final show? when show.name.isNotEmpty) {
      showName = show.name;
    } else {
      showName = existing != null ? existing.showName : '';
    }

    final publish = episode.publishTime;
    final publishDate = publish.year > 0
        ? _formatPublishDate(publish)
        : (existing != null ? existing.publishDate : '');

    return TrackItemMetadata(
      coverImage: episode.coverImage != _emptyCover
          ? episode.coverImage
          : (existing != null ? existing.coverImage : _emptyCover),
      title: episode.name.isNotEmpty
          ? episode.name
          : (existing != null ? existing.title : ''),
      uri: item.uri,
      isPlayable: existing != null ? existing.isPlayable : true,
      isExplicit: episode.isExplicit,
      is19Plus: existing != null ? existing.is19Plus : false,
      durationMs: episode.duration > 0
          ? episode.duration
          : (existing != null ? existing.durationMs : 0),
      albumCoverImage: existing != null ? existing.albumCoverImage : _emptyCover,
      offlineState: item.offlineItemState.nativeCode,
      canonicalUri: episode.uri.isNotEmpty ? episode.uri : item.uri,
      isEpisode: true,
      description: episode.description.isNotEmpty
          ? episode.description
          : (existing != null ? existing.description : ''),
      publishDate: publishDate,
      playbackPositionMs: existing != null ? existing.playbackPositionMs : 0,
      showName: showName,
    );
  }

  static String _formatPublishDate(EpisodePublishDate d) {
    const months = <String>[
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    if (d.month >= 1 && d.month <= 12 && d.day > 0) {
      return '${months[d.month - 1]} ${d.day}';
    }
    return '${d.year}';
  }
}
