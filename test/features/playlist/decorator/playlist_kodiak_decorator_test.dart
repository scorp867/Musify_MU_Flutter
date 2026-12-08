import 'dart:collection';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/media/extended_metadata_service.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';
import 'package:musify_mu/features/home_feed/domain/models/traits.dart';
import 'package:musify_mu/features/playlist/data/decorator/playlist_kodiak_decorator.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_entity.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_item.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_metadata.dart';
import 'package:musify_mu/features/playlist/domain/models/track_item_metadata.dart';

class _MockExtendedMetadataService extends Fake
    implements ExtendedMetadataService {
  final Map<String, TrackV4> cannedTracks;
  int singleRequestCallCount = 0;
  List<String> lastRequestedUris = [];

  _MockExtendedMetadataService(this.cannedTracks);

  @override
  Future<({Map<String, TrackV4> tracks, Map<String, EpisodeV4> episodes})>
      fetchEntitiesSingleRequest(List<String> uris) async {
    singleRequestCallCount++;
    lastRequestedUris = List.from(uris);
    return (
      tracks: cannedTracks,
      episodes: const <String, EpisodeV4>{},
    );
  }
}

class _FakeOfflineAvailabilityRepository extends Fake
    implements OfflineAvailabilityRepository {
  OfflineAvailabilitySnapshot snapshot;

  _FakeOfflineAvailabilityRepository(this.snapshot);

  @override
  OfflineAvailabilitySnapshot get currentSnapshot => snapshot;
}

void main() {
  group('PlaylistKodiakDecorator Single Flight Decoration Tests', () {
    test(
      'Decorates playlist items, recalculates totalDurationMs in a single request, and stamps live offline states',
      () async {
        final canned = <String, TrackV4>{
          'spotify:track:track1': TrackV4(
            id: 'track1',
            name: 'Starboy',
            artists: const [
              TrackV4Artist(uri: 'spotify:artist:1', name: 'The Weeknd'),
              TrackV4Artist(uri: 'spotify:artist:2', name: 'Daft Punk'),
            ],
            albumName: 'Starboy',
            albumUri: 'spotify:album:starboy',
            albumCover: const CoverImage(
              defaultUrl: 'https://i.scdn.co/image/starboy',
              largeUrl: 'https://i.scdn.co/image/starboy',
            ),
            duration: 230480,
          ),
          'spotify:track:track2': TrackV4(
            id: 'track2',
            name: 'Blinding Lights',
            artists: const [
              TrackV4Artist(uri: 'spotify:artist:1', name: 'The Weeknd'),
            ],
            albumName: 'After Hours',
            albumUri: 'spotify:album:afterhours',
            albumCover: const CoverImage(
              defaultUrl: 'https://i.scdn.co/image/blindinglights',
              largeUrl: 'https://i.scdn.co/image/blindinglights',
            ),
            duration: 200000,
          ),
        };

        final offlineRepo = _FakeOfflineAvailabilityRepository(
          OfflineAvailabilitySnapshot(
            activeUserId: 'user_1',
            contexts: UnmodifiableMapView<String, OfflineContextState>(
              const <String, OfflineContextState>{
                'spotify:playlist:test_uri': OfflineContextDownloaded(2, 5000000),
              },
            ),
            items: UnmodifiableMapView<String, OfflineItemState>(
              const <String, OfflineItemState>{
                'spotify:track:track1': OfflineItemDownloaded(
                  2500000,
                  StreamQualityTier.high,
                ),
                'spotify:track:track2': OfflineItemDownloading(45),
              },
            ),
            playabilities: UnmodifiableMapView<String, OfflinePlayability>(
              const <String, OfflinePlayability>{
                'spotify:track:track1': OfflinePlayability.downloaded,
              },
            ),
            totalProgress: OfflineTotalProgress.idle,
            storageStats: NativeStorageStats.empty,
          ),
        );

        final mockService = _MockExtendedMetadataService(canned);
        final decorator = PlaylistKodiakDecorator(
          metadataService: mockService,
          offlineRepository: offlineRepo,
        );

        final initialPlaylist = PlaylistEntity(
          metadata: const PlaylistMetadata(
            uri: 'spotify:playlist:test_uri',
            name: 'Weekend Hits',
            picture: '',
            totalDurationMs: 0,
          ),
          items: const [
            PlaylistItem(
              uri: 'spotify:track:track1',
              uid: '1-spotify:track:track1',
              rowPosition: 0,
              trackMetadata: TrackItemMetadata(
                title: 'Placeholder 1',
                uri: 'spotify:track:track1',
              ),
            ),
            PlaylistItem(
              uri: 'spotify:track:track2',
              uid: '2-spotify:track:track2',
              rowPosition: 1,
              trackMetadata: TrackItemMetadata(
                title: 'Placeholder 2',
                uri: 'spotify:track:track2',
              ),
            ),
          ],
          isLoaded: true,
        );

        final decorated = await decorator.decorate(initialPlaylist);

        // Verifies exact 1 single flight request made
        expect(mockService.singleRequestCallCount, equals(1));
        expect(
          mockService.lastRequestedUris,
          equals(['spotify:track:track1', 'spotify:track:track2']),
        );

        // Verifies enriched metadata fields
        expect(decorated.items[0].trackMetadata?.title, equals('Starboy'));
        expect(
          decorated.items[0].trackMetadata?.artists,
          equals(['The Weeknd', 'Daft Punk']),
        );
        expect(decorated.items[0].trackMetadata?.albumName, equals('Starboy'));
        expect(
          decorated.items[0].trackMetadata?.albumCoverImage.largeUrl,
          equals('https://i.scdn.co/image/starboy'),
        );
        expect(decorated.items[0].trackMetadata?.durationMs, equals(230480));

        expect(
          decorated.items[1].trackMetadata?.title,
          equals('Blinding Lights'),
        );
        expect(
          decorated.items[1].trackMetadata?.artists,
          equals(['The Weeknd']),
        );
        expect(decorated.items[1].trackMetadata?.durationMs, equals(200000));

        // Verifies recalculated duration and derived cover
        expect(decorated.metadata.totalDurationMs, equals(430480));
        expect(
          decorated.metadata.picture,
          equals('https://i.scdn.co/image/starboy'),
        );

        // Verifies live offline state stamping
        expect(decorated.isDownloaded, isTrue);
        expect(
          decorated.offlineContextState,
          equals(const OfflineContextDownloaded(2, 5000000)),
        );
        expect(decorated.items[0].isDownloaded, isTrue);
        expect(
          decorated.items[0].offlinePlayability,
          equals(OfflinePlayability.downloaded),
        );
        expect(decorated.items[1].isDownloaded, isFalse);
        expect(
          decorated.items[1].offlineItemState,
          equals(const OfflineItemDownloading(45)),
        );
        expect(
          decorated.items[1].offlinePlayability,
          equals(OfflinePlayability.unavailable),
        );
      },
    );
  });
}
