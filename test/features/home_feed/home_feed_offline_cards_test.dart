import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool.dart';
import 'package:musify_mu/core/kodiak/statement/data_statement.dart';
import 'package:musify_mu/core/network/status/bloc/network_status_bloc.dart';
import 'package:musify_mu/core/network/status/network_monitor_service.dart';
import 'package:musify_mu/core/network/status/network_status.dart';
import 'package:musify_mu/core/offline/application/offline_availability_cubit.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';
import 'package:musify_mu/features/home_feed/domain/models/spotify_entity.dart';
import 'package:musify_mu/features/home_feed/presentation/widgets/cards/square_card.dart';
import 'package:musify_mu/features/home_feed/presentation/widgets/quick_grid_section.dart';
import 'package:musify_mu/features/home_feed/presentation/widgets/sections/episode_list_section.dart';

final class _FakeNetworkMonitorService implements NetworkMonitorService {
  final StreamController<NetworkStatus> _controller =
      StreamController<NetworkStatus>.broadcast();
  NetworkStatus _status;

  _FakeNetworkMonitorService([this._status = NetworkStatus.offline]);

  @override
  NetworkStatus get currentStatus => _status;

  @override
  Stream<NetworkStatus> get statusStream => _controller.stream;

  void emitStatus(NetworkStatus status) {
    _status = status;
    if (!_controller.isClosed) {
      _controller.add(status);
    }
  }

  @override
  void recordConnectionError() {}

  @override
  void recordLatency(Duration latency) {}

  @override
  void recordSuccess() {}

  @override
  void recordTimeout() {}

  @override
  void dispose() {
    _controller.close();
  }
}

final class _FakeOfflineRepository extends Fake
    implements OfflineAvailabilityRepository {
  final StreamController<OfflineAvailabilitySnapshot> _controller =
      StreamController<OfflineAvailabilitySnapshot>.broadcast();
  OfflineAvailabilitySnapshot _snapshot = OfflineAvailabilitySnapshot.empty;

  @override
  OfflineAvailabilitySnapshot get currentSnapshot => _snapshot;

  @override
  Stream<OfflineAvailabilitySnapshot> watchSnapshot() => _controller.stream;

  @override
  Future<OfflinePlayability> getTrackPlayability(String trackUri) async =>
      _snapshot.playabilityFor(trackUri);

  void emitSnapshot(OfflineAvailabilitySnapshot snapshot) {
    _snapshot = snapshot;
    if (!_controller.isClosed) {
      _controller.add(snapshot);
    }
  }

  Future<void> disposeFake() => _controller.close();
}

final class _FakeDataPool extends Fake implements DataPool {
  @override
  Map<String, Trait>? getTraits(String uri) => null;

  @override
  Stream<Map<String, Trait>> watchEntity(String uri) =>
      const Stream<Map<String, Trait>>.empty();

  @override
  Future<void> loadBatch({
    required List<String> uris,
    required DataStatement statement,
  }) async {}
}

void main() {
  group('HomeFeed Offline Track & Episode Cards', () {
    testWidgets(
      'EpisodeListSection, SquareCard, and QuickGridSection fade uncached tracks offline, keep playlist cards opaque, show badge on downloaded items, and restore on online',
      (tester) async {
        final monitor = _FakeNetworkMonitorService(NetworkStatus.offline);
        final networkBloc = NetworkStatusBloc(monitorService: monitor);
        final offlineRepo = _FakeOfflineRepository();
        final offlineCubit = OfflineAvailabilityCubit(repository: offlineRepo);
        final dataPool = _FakeDataPool();
        addTearDown(() async {
          await networkBloc.close();
          monitor.dispose();
          await offlineCubit.close();
          await offlineRepo.disposeFake();
        });

        const downloadedEpisodeUri = 'spotify:episode:ep_dl_1';
        const uncachedTrackUri = 'spotify:track:hf_uncached_1';
        const cachedTrackUri = 'spotify:track:hf_cached_1';
        const uncachedPlaylistUri = 'spotify:playlist:hf_uncached_pl_1';

        offlineRepo.emitSnapshot(
          OfflineAvailabilitySnapshot(
            activeUserId: 'alice',
            contexts: UnmodifiableMapView<String, OfflineContextState>(
              const <String, OfflineContextState>{},
            ),
            items: UnmodifiableMapView<String, OfflineItemState>(
              const <String, OfflineItemState>{
                downloadedEpisodeUri:
                    OfflineItemDownloaded(4096, StreamQualityTier.high),
              },
            ),
            playabilities: UnmodifiableMapView<String, OfflinePlayability>(
              const <String, OfflinePlayability>{
                downloadedEpisodeUri: OfflinePlayability.downloaded,
                cachedTrackUri: OfflinePlayability.cachedComplete,
              },
            ),
            totalProgress: OfflineTotalProgress.idle,
            storageStats: NativeStorageStats.empty,
          ),
        );

        final epEntity = SpotifyEntity(
          uri: downloadedEpisodeUri,
          type: ContentType.episode,
          traits: <String, Trait>{
            'SimpleCardTrait': const SimpleCardTrait(
              title: 'Downloaded Episode',
              subtitle: 'Podcast Show',
            ),
          },
        );
        final uncachedTrack = SpotifyEntity(
          uri: uncachedTrackUri,
          type: ContentType.track,
          traits: <String, Trait>{
            'SimpleCardTrait': const SimpleCardTrait(
              title: 'Uncached Square Track',
              subtitle: 'Artist X',
            ),
          },
        );
        final cachedTrack = SpotifyEntity(
          uri: cachedTrackUri,
          type: ContentType.track,
          traits: <String, Trait>{
            'SimpleCardTrait': const SimpleCardTrait(
              title: 'Cached Quick Track',
              subtitle: 'Artist Y',
            ),
          },
        );
        final uncachedPlaylist = SpotifyEntity(
          uri: uncachedPlaylistUri,
          type: ContentType.playlist,
          traits: <String, Trait>{
            'SimpleCardTrait': const SimpleCardTrait(
              title: 'Uncached Home Playlist',
              subtitle: 'Curated Mix',
            ),
          },
        );

        await tester.pumpWidget(
          RepositoryProvider<DataPool>.value(
            value: dataPool,
            child: MultiBlocProvider(
              providers: [
                BlocProvider<NetworkStatusBloc>.value(value: networkBloc),
                BlocProvider<OfflineAvailabilityCubit>.value(
                  value: offlineCubit,
                ),
              ],
              child: MaterialApp(
                home: Scaffold(
                  body: ListView(
                    children: [
                      EpisodeListSection(
                        title: 'Episodes',
                        items: <SpotifyEntity>[epEntity],
                      ),
                      SquareCard(item: uncachedTrack),
                      QuickGridSection(
                        title: 'Shortcuts',
                        items: <SpotifyEntity>[cachedTrack],
                      ),
                      SquareCard(item: uncachedPlaylist),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        Opacity opacityAncestor(String text) => tester.widget<Opacity>(
              find
                  .ancestor(
                    of: find.text(text),
                    matching: find.byType(Opacity),
                  )
                  .first,
            );

        expect(opacityAncestor('Downloaded Episode').opacity, equals(1.0));
        expect(opacityAncestor('Uncached Square Track').opacity, equals(0.35));
        expect(opacityAncestor('Cached Quick Track').opacity, equals(1.0));

        // Playlist / carousel cards remain unfaded and tappable offline
        expect(
          find.ancestor(
            of: find.text('Uncached Home Playlist'),
            matching: find.byWidgetPredicate(
              (w) => w is Opacity && w.opacity < 1.0,
            ),
          ),
          findsNothing,
        );
        expect(
          find.ancestor(
            of: find.text('Uncached Home Playlist'),
            matching: find.byWidgetPredicate(
              (w) => w is AbsorbPointer && w.absorbing,
            ),
          ),
          findsNothing,
        );

        // Only explicitly downloaded episode displays the downloaded badge
        expect(
          find.byKey(const ValueKey<String>('offline_badge_downloaded')),
          findsOneWidget,
        );

        // Online restores all opacities to 1.0
        monitor.emitStatus(NetworkStatus.online);
        await tester.pump();
        await tester.pump();
        expect(opacityAncestor('Uncached Square Track').opacity, equals(1.0));
      },
    );
  });
}
