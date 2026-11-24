import 'dart:collection';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/media/extended_metadata_service.dart';
import 'package:musify_mu/core/profile/domain/entities/resolved_user_profile.dart';
import 'package:musify_mu/core/profile/domain/repositories/user_profile_resolver.dart';
import 'package:musify_mu/core/protocol/generated/spotify/collection/collection_paging.pb.dart'
    as col_pb;
import 'package:musify_mu/core/protocol/generated/spotify/playlist/rootlist.pb.dart'
    as rootlist_pb;
import 'package:musify_mu/features/library/data/cache/library_cache.dart';
import 'package:musify_mu/features/library/data/cache/playlist_detail_cache.dart';
import 'package:musify_mu/features/library/data/repository/library_repository_impl.dart';
import 'package:musify_mu/features/library/data/sources/library_remote_source.dart';
import 'package:musify_mu/features/library/data/sources/playlist_remote_source.dart';
import 'package:musify_mu/features/library/domain/models/library_view_data.dart';
import 'package:musify_mu/features/player/presentation/models/more_options_entity.dart';

final class _FakeLibraryRemoteSource extends Fake
    implements LibraryRemoteSource {
  Uint8List? rootlistBytes;
  final Map<String, Uint8List> collections = <String, Uint8List>{};

  @override
  Future<Uint8List?> fetchRootlist({CancelToken? cancelToken}) async =>
      rootlistBytes;

  @override
  Future<Uint8List?> fetchCollection(
    String setName, {
    CancelToken? cancelToken,
  }) async =>
      collections[setName] ?? Uint8List(0);
}

final class _FakePlaylistRemoteSource extends Fake
    implements PlaylistRemoteSource {
  @override
  Future<Uint8List?> fetchFull(String playlistId, {CancelToken? cancelToken}) async =>
      null;
}

final class _FakeLibraryCache extends Fake implements LibraryCache {
  final Map<String, Uint8List> structures = <String, Uint8List>{};

  @override
  Future<void> loadDecorations() async {}

  @override
  Future<Uint8List?> getStructureBytes(String key) async => structures[key];

  @override
  Future<void> putStructureBytes(String key, Uint8List bytes) async {
    structures[key] = bytes;
  }
}

final class _FakePlaylistDetailCache extends Fake
    implements PlaylistDetailCache {
  @override
  Future<PlaylistCacheEntry?> get(String playlistId) async => null;

  @override
  Future<String?> getRevision(String playlistId) async => null;

  @override
  Future<Set<String>> cachedIds() async => const <String>{};
}

final class _FakeMetadataService extends Fake
    implements ExtendedMetadataService {}

final class _RecordingProfileResolver implements UserProfileResolver {
  final Map<String, ResolvedUserProfile> cachedOnly;
  final Map<String, ResolvedUserProfile> remoteProfiles;
  final List<({Set<String> usernames, bool allowNetwork})> batchRequests =
      <({Set<String> usernames, bool allowNetwork})>[];

  _RecordingProfileResolver({
    this.cachedOnly = const <String, ResolvedUserProfile>{},
    this.remoteProfiles = const <String, ResolvedUserProfile>{},
  });

  @override
  ResolvedUserProfile? getCachedSync(String usernameOrUri) =>
      cachedOnly[ResolvedUserProfile.normalizeUsername(usernameOrUri)];

  @override
  Future<ResolvedUserProfile?> resolve(
    String usernameOrUri, {
    bool allowNetwork = true,
  }) async {
    final canonical = ResolvedUserProfile.normalizeUsername(usernameOrUri);
    if (cachedOnly[canonical] case final cached?) {
      return cached;
    }
    if (!allowNetwork) return null;
    return remoteProfiles[canonical];
  }

  @override
  Future<UnmodifiableMapView<String, ResolvedUserProfile>> resolveBatch(
    Iterable<String> usernamesOrUris, {
    bool allowNetwork = true,
  }) async {
    final set = usernamesOrUris
        .map(ResolvedUserProfile.normalizeUsername)
        .where((u) => u.isNotEmpty)
        .toSet();
    batchRequests.add((usernames: set, allowNetwork: allowNetwork));
    final out = <String, ResolvedUserProfile>{};
    for (final u in set) {
      if (cachedOnly[u] case final cached?) {
        out[u] = cached;
      } else if (allowNetwork) {
        if (remoteProfiles[u] case final remote?) {
          out[u] = remote;
        }
      }
    }
    return UnmodifiableMapView<String, ResolvedUserProfile>(out);
  }

  @override
  void clearMemoryCache() {}
}

Uint8List _buildRootlistBytes() {
  final rootlist = rootlist_pb.SelectedListContent(
    contents: rootlist_pb.ListItems(
      items: [
        rootlist_pb.Item(uri: 'spotify:playlist:p_own'),
        rootlist_pb.Item(uri: 'spotify:playlist:p_friend'),
        rootlist_pb.Item(uri: 'spotify:playlist:p_spotify'),
      ],
      metaItems: [
        rootlist_pb.MetaItem(
          ownerUsername: '31raw_active_user',
          attributes: rootlist_pb.ListAttributes(name: 'My Mix'),
        ),
        rootlist_pb.MetaItem(
          ownerUsername: '31raw_friend_user',
          attributes: rootlist_pb.ListAttributes(name: 'Road Trip'),
        ),
        rootlist_pb.MetaItem(
          ownerUsername: 'spotify',
          attributes: rootlist_pb.ListAttributes(name: 'Discover Weekly'),
        ),
      ],
    ),
  );
  return Uint8List.fromList(rootlist.writeToBuffer());
}

Uint8List _buildLikedSongsCollectionBytes() {
  return Uint8List.fromList(
    col_pb.PageResponse(
      items: [
        col_pb.CollectionItem(uri: 'spotify:track:liked_song_1'),
        col_pb.CollectionItem(uri: 'spotify:track:liked_song_2'),
      ],
    ).writeToBuffer(),
  );
}

void main() {
  group('LibraryRepositoryImpl UserProfileResolver integration', () {
    test('batch-resolves playlist owners and Liked Songs owner without leaking raw alphanumeric userId into Library or MoreOptions', () async {
      final remote = _FakeLibraryRemoteSource()
        ..rootlistBytes = _buildRootlistBytes()
        ..collections['collection'] = _buildLikedSongsCollectionBytes();
      final libCache = _FakeLibraryCache()
        ..structures['rootlist'] = _buildRootlistBytes()
        ..structures['col_collection'] = _buildLikedSongsCollectionBytes();

      final resolver = _RecordingProfileResolver(
        cachedOnly: <String, ResolvedUserProfile>{
          '31raw_active_user': const ResolvedUserProfile(
            username: '31raw_active_user',
            displayName: 'Syed Umair',
          ),
        },
        remoteProfiles: <String, ResolvedUserProfile>{
          '31raw_friend_user': const ResolvedUserProfile(
            username: '31raw_friend_user',
            displayName: 'Alex Rivera',
          ),
          'spotify': const ResolvedUserProfile(
            username: 'spotify',
            displayName: 'Spotify',
          ),
        },
      );

      final repo = LibraryRepositoryImpl(
        librarySource: remote,
        playlistSource: _FakePlaylistRemoteSource(),
        libraryCache: libCache,
        playlistCache: _FakePlaylistDetailCache(),
        metadataService: _FakeMetadataService(),
        userId: '31raw_active_user',
        userProfileResolver: resolver,
      );

      final emissions = <LibraryViewData>[];
      await for (final view in repo.getLibrary()) {
        emissions.add(view);
      }

      // 1. Cached emission ran with allowNetwork: false (active user already resolved!)
      expect(emissions, hasLength(2));
      expect(resolver.batchRequests[0].allowNetwork, isFalse);
      final cachedLiked = emissions.first.items
          .firstWhere((i) => i.uri == 'spotify:collection:tracks');
      expect(cachedLiked.ownerName, equals('Syed Umair'));

      // 2. Fresh emission batch-resolved ALL unique playlist owners in ONE batch call!
      expect(resolver.batchRequests[1].allowNetwork, isTrue);
      expect(
        resolver.batchRequests[1].usernames,
        equals(<String>{'31raw_active_user', '31raw_friend_user', 'spotify'}),
      );

      final freshItems = emissions.last.items;
      final likedSongs =
          freshItems.firstWhere((i) => i.uri == 'spotify:collection:tracks');
      final ownPlaylist =
          freshItems.firstWhere((i) => i.uri == 'spotify:playlist:p_own');
      final friendPlaylist =
          freshItems.firstWhere((i) => i.uri == 'spotify:playlist:p_friend');
      final editorialPlaylist =
          freshItems.firstWhere((i) => i.uri == 'spotify:playlist:p_spotify');

      expect(likedSongs.ownerName, equals('Syed Umair'));
      expect(likedSongs.ownerUsername, equals('31raw_active_user'));
      expect(ownPlaylist.ownerName, equals('Syed Umair'));
      expect(ownPlaylist.ownerUsername, equals('31raw_active_user'));
      expect(friendPlaylist.ownerName, equals('Alex Rivera'));
      expect(friendPlaylist.ownerUsername, equals('31raw_friend_user'));
      expect(editorialPlaylist.ownerName, equals('Spotify'));
      expect(editorialPlaylist.ownerUsername, equals('spotify'));

      // MoreOptionsEntity gets resolved display names for BOTH Liked Songs & playlists!
      expect(
        LibraryItemOptionsEntity(likedSongs).subtitle,
        equals('Syed Umair'),
      );
      expect(
        LibraryItemOptionsEntity(friendPlaylist).subtitle,
        equals('Alex Rivera'),
      );
    });
  });
}
