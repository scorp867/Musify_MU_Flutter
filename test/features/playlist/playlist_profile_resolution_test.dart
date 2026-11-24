import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/profile/domain/entities/resolved_user_profile.dart';
import 'package:musify_mu/core/profile/domain/repositories/user_profile_resolver.dart';
import 'package:musify_mu/core/protocol/generated/spotify/collection/collection_paging.pb.dart'
    as col_pb;
import 'package:musify_mu/core/protocol/generated/spotify/playlist/playlist_detail.pb.dart'
    as detail_pb;
import 'package:musify_mu/core/protocol/generated/spotify/playlist/rootlist.pb.dart'
    as rootlist_pb;
import 'package:musify_mu/features/library/data/cache/library_cache.dart';
import 'package:musify_mu/features/library/data/cache/playlist_detail_cache.dart';
import 'package:musify_mu/features/library/data/sources/playlist_remote_source.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_play_client.dart';
import 'package:musify_mu/features/player/data/esperanto/esperanto_transport.dart';
import 'package:musify_mu/features/playlist/data/client/playlist_data_client.dart';
import 'package:musify_mu/features/playlist/data/client/playlist_modification_client.dart';
import 'package:musify_mu/features/playlist/data/client/playlist_play_client.dart';
import 'package:musify_mu/features/playlist/data/repositories/playlist_repository_impl.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_entity.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_header_type.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_item.dart';
import 'package:musify_mu/features/playlist/domain/policies/playlist_curation_policy.dart';

final class _NoopTransport implements EsperantoTransport {
  @override
  Stream<Uint8List> callStream(String service, String method, Uint8List payload) =>
      const Stream<Uint8List>.empty();

  @override
  Future<Uint8List> callSingle(
    String service,
    String method,
    Uint8List payload,
  ) async =>
      Uint8List(0);

  @override
  Uint8List callSync(String service, String method, Uint8List payload) =>
      Uint8List(0);
}

final class _FakePlaylistRemoteSource extends Fake
    implements PlaylistRemoteSource {
  Uint8List? bytes;

  @override
  Future<Uint8List?> fetchFull(String playlistId, {dynamic cancelToken}) async =>
      bytes;
}

final class _FakePlaylistDetailCache extends Fake
    implements PlaylistDetailCache {
  final Map<String, Uint8List> raw = <String, Uint8List>{};

  @override
  Future<Uint8List?> getRawBytes(String playlistId) async => raw[playlistId];

  @override
  Future<void> put({
    required String playlistId,
    required String revision,
    required List<String> trackUris,
    String? coverUrl,
    bool isCustomCover = false,
    List<String> mosaicImageUrls = const [],
    Uint8List? rawBytes,
  }) async {
    if (rawBytes != null) {
      raw[playlistId] = rawBytes;
    }
  }
}

final class _FakeLibraryCache extends Fake implements LibraryCache {
  final Map<String, Uint8List> structs = <String, Uint8List>{};

  @override
  Future<Uint8List?> getStructureBytes(String key) async => structs[key];
}

final class _FakeUserProfileResolver implements UserProfileResolver {
  final Map<String, ResolvedUserProfile> syncProfiles;
  final Map<String, ResolvedUserProfile> asyncProfiles;
  final List<Set<String>> batchCalls = <Set<String>>[];

  _FakeUserProfileResolver({
    this.syncProfiles = const <String, ResolvedUserProfile>{},
    this.asyncProfiles = const <String, ResolvedUserProfile>{},
  });

  @override
  ResolvedUserProfile? getCachedSync(String usernameOrUri) =>
      syncProfiles[ResolvedUserProfile.normalizeUsername(usernameOrUri)];

  @override
  Future<ResolvedUserProfile?> resolve(
    String usernameOrUri, {
    bool allowNetwork = true,
  }) async {
    final canonical = ResolvedUserProfile.normalizeUsername(usernameOrUri);
    return syncProfiles[canonical] ??
        (allowNetwork ? asyncProfiles[canonical] : null);
  }

  @override
  Future<UnmodifiableMapView<String, ResolvedUserProfile>> resolveBatch(
    Iterable<String> usernamesOrUris, {
    bool allowNetwork = true,
  }) async {
    final normalized = usernamesOrUris
        .map(ResolvedUserProfile.normalizeUsername)
        .where((u) => u.isNotEmpty)
        .toSet();
    batchCalls.add(normalized);
    final result = <String, ResolvedUserProfile>{};
    for (final u in normalized) {
      if (syncProfiles[u] case final syncHit?) {
        result[u] = syncHit;
      } else if (allowNetwork) {
        if (asyncProfiles[u] case final asyncHit?) {
          result[u] = asyncHit;
        }
      }
    }
    return UnmodifiableMapView<String, ResolvedUserProfile>(result);
  }

  @override
  void clearMemoryCache() {}
}

void main() {
  group('PlaylistRepositoryImpl UserProfileResolver integration', () {
    test('resolves ownerName, ownerAvatarUrl, and addedBy while preserving canonical ownerUsername & PlaylistCurationPolicy', () async {
      final transport = _NoopTransport();
      final remote = _FakePlaylistRemoteSource();
      final cache = _FakePlaylistDetailCache();
      final resolver = _FakeUserProfileResolver(
        syncProfiles: <String, ResolvedUserProfile>{
          '31activeuser99': const ResolvedUserProfile(
            username: '31activeuser99',
            displayName: 'Syed Umair',
            avatarUrl: 'https://i.scdn.co/syed.jpg',
          ),
        },
        asyncProfiles: <String, ResolvedUserProfile>{
          '31curator_raw_id': const ResolvedUserProfile(
            username: '31curator_raw_id',
            displayName: 'Maya Lin',
            avatarUrl: 'https://i.scdn.co/maya.jpg',
          ),
        },
      );

      final playlistBytes = detail_pb.PlaylistResponse(
        ownerUsername: '31curator_raw_id',
        attributes: rootlist_pb.ListAttributes(
          name: 'Late Night Coding',
          description: 'Focus beats',
        ),
        contents: rootlist_pb.ListItems(
          items: [
            rootlist_pb.Item(
              uri: 'spotify:track:t1',
              attributes: rootlist_pb.ItemAttributes(addedBy: '31activeuser99'),
            ),
            rootlist_pb.Item(
              uri: 'spotify:track:t2',
              attributes: rootlist_pb.ItemAttributes(addedBy: '31curator_raw_id'),
            ),
          ],
        ),
        length: 2,
        upToDate: true,
      ).writeToBuffer();
      remote.bytes = Uint8List.fromList(playlistBytes);

      final repo = PlaylistRepositoryImpl(
        dataClient: PlaylistDataClient(transport),
        modificationClient: PlaylistModificationClient(transport),
        playClient: PlaylistPlayClient(transport),
        contextPlayerPlayClient: ContextPlayerPlayClient(transport),
        remoteSource: remote,
        cache: cache,
        userProfileResolver: resolver,
        currentUsernameProvider: () => '31activeuser99',
      );

      final emissions = <PlaylistEntity>[];
      await for (final entity in repo.subscribe('spotify:playlist:abc123')) {
        emissions.add(entity);
      }

      expect(emissions, hasLength(1));
      final resolved = emissions.single;
      // Canonical ownerUsername preserved; displayName & avatarUrl resolved!
      expect(resolved.metadata.ownerUsername, equals('31curator_raw_id'));
      expect(resolved.metadata.ownerName, equals('Maya Lin'));
      expect(resolved.metadata.ownerAvatarUrl, equals('https://i.scdn.co/maya.jpg'));
      expect(resolved.metadata.isEditorial, isFalse);
      expect(resolved.metadata.headerType, equals(PlaylistHeaderType.followed));

      // addedBy resolved to display names while PlaylistSectionType stayed accurate!
      expect(resolved.items[0].addedBy, equals('Syed Umair'));
      expect(resolved.items[0].sectionType, equals(PlaylistSectionType.youAdded));
      expect(resolved.items[1].addedBy, equals('Maya Lin'));
      expect(resolved.items[1].sectionType, equals(PlaylistSectionType.includes));
    });

    test('resolves Liked Songs ownerName & ownerAvatarUrl via active-user fast path without leaking raw userId', () async {
      final transport = _NoopTransport();
      final libCache = _FakeLibraryCache();
      libCache.structs['col_collection'] = Uint8List.fromList(
        col_pb.PageResponse(
          items: [
            col_pb.CollectionItem(uri: 'spotify:track:liked_1'),
          ],
        ).writeToBuffer(),
      );

      final resolver = _FakeUserProfileResolver(
        syncProfiles: <String, ResolvedUserProfile>{
          '31raw_alphanumeric_id': const ResolvedUserProfile(
            username: '31raw_alphanumeric_id',
            displayName: 'Syed Umair',
            avatarUrl: 'https://i.scdn.co/syed_liked.jpg',
          ),
        },
      );

      final repo = PlaylistRepositoryImpl(
        dataClient: PlaylistDataClient(transport),
        modificationClient: PlaylistModificationClient(transport),
        playClient: PlaylistPlayClient(transport),
        contextPlayerPlayClient: ContextPlayerPlayClient(transport),
        libraryCache: libCache,
        userProfileResolver: resolver,
        currentUsernameProvider: () => '31raw_alphanumeric_id',
      );

      final entity = await repo.getPlaylist('spotify:collection:tracks');
      expect(entity.name, equals('Liked Songs'));
      expect(entity.metadata.ownerUsername, equals('31raw_alphanumeric_id'));
      expect(entity.metadata.ownerName, equals('Syed Umair'));
      expect(
        entity.metadata.ownerAvatarUrl,
        equals('https://i.scdn.co/syed_liked.jpg'),
      );
      expect(entity.items.single.addedBy, equals('Syed Umair'));
      expect(entity.metadata.isEditorial, isFalse);
      expect(entity.metadata.headerType, equals(PlaylistHeaderType.userOwned));
    });

    test('preserves PlaylistCurationPolicy.isEditorial when ownerUsername is spotify', () async {
      final transport = _NoopTransport();
      final remote = _FakePlaylistRemoteSource();
      final resolver = _FakeUserProfileResolver(
        asyncProfiles: <String, ResolvedUserProfile>{
          'spotify': const ResolvedUserProfile(
            username: 'spotify',
            displayName: 'Spotify',
            avatarUrl: 'https://i.scdn.co/spotify.jpg',
          ),
        },
      );

      remote.bytes = Uint8List.fromList(
        detail_pb.PlaylistResponse(
          ownerUsername: 'spotify',
          attributes: rootlist_pb.ListAttributes(name: 'Today\'s Top Hits'),
          length: 0,
          upToDate: true,
        ).writeToBuffer(),
      );

      final repo = PlaylistRepositoryImpl(
        dataClient: PlaylistDataClient(transport),
        modificationClient: PlaylistModificationClient(transport),
        playClient: PlaylistPlayClient(transport),
        contextPlayerPlayClient: ContextPlayerPlayClient(transport),
        remoteSource: remote,
        userProfileResolver: resolver,
        currentUsernameProvider: () => '31activeuser99',
      );

      final entity = await repo.getPlaylist('spotify:playlist:37i9dQZF1DXcBWIGoYBM5M');
      expect(entity.metadata.ownerUsername, equals('spotify'));
      expect(entity.metadata.ownerName, equals('Spotify'));
      expect(entity.metadata.isEditorial, isTrue);
      expect(entity.metadata.headerType, equals(PlaylistHeaderType.editorial));
    });

    test('cached subscribe path with null kodiakDecorator passes ONLY canonical usernames (never resolved display names) to resolveBatch', () async {
      final transport = _NoopTransport();
      final cache = _FakePlaylistDetailCache();
      final resolver = _FakeUserProfileResolver(
        syncProfiles: <String, ResolvedUserProfile>{
          '31activeuser99': const ResolvedUserProfile(
            username: '31activeuser99',
            displayName: 'Syed Umair',
            avatarUrl: 'https://i.scdn.co/syed.jpg',
          ),
        },
        asyncProfiles: <String, ResolvedUserProfile>{
          '31curator_raw_id': const ResolvedUserProfile(
            username: '31curator_raw_id',
            displayName: 'Maya Lin',
            avatarUrl: 'https://i.scdn.co/maya.jpg',
          ),
        },
      );

      cache.raw['cached_playlist_1'] = Uint8List.fromList(
        detail_pb.PlaylistResponse(
          ownerUsername: '31curator_raw_id',
          attributes: rootlist_pb.ListAttributes(name: 'Cached Mix'),
          contents: rootlist_pb.ListItems(
            items: [
              rootlist_pb.Item(
                uri: 'spotify:track:t1',
                attributes: rootlist_pb.ItemAttributes(addedBy: '31activeuser99'),
              ),
            ],
          ),
          length: 1,
          upToDate: true,
        ).writeToBuffer(),
      );

      final repo = PlaylistRepositoryImpl(
        dataClient: PlaylistDataClient(transport),
        modificationClient: PlaylistModificationClient(transport),
        playClient: PlaylistPlayClient(transport),
        contextPlayerPlayClient: ContextPlayerPlayClient(transport),
        cache: cache,
        userProfileResolver: resolver,
        currentUsernameProvider: () => '31activeuser99',
      );

      final emissions = <PlaylistEntity>[];
      await for (final entity in repo.subscribe('spotify:playlist:cached_playlist_1')) {
        emissions.add(entity);
      }

      // First emission enriched active user's addedBy synchronously; second
      // emission resolved remote curator asynchronously.
      expect(emissions, hasLength(2));
      expect(emissions.first.items.single.addedBy, equals('Syed Umair'));
      expect(emissions.last.metadata.ownerName, equals('Maya Lin'));
      expect(emissions.last.items.single.addedBy, equals('Syed Umair'));

      // Critical regression check: resolveBatch received ONLY canonical
      // usernames — NEVER the already-resolved display name 'Syed Umair'!
      expect(resolver.batchCalls, hasLength(1));
      expect(
        resolver.batchCalls.single,
        equals(<String>{'31curator_raw_id', '31activeuser99'}),
      );
      expect(resolver.batchCalls.single.contains('Syed Umair'), isFalse);
    });
  });
}
