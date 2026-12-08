import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/network/status/bloc/network_status_bloc.dart';
import 'package:musify_mu/core/network/status/network_monitor_service.dart';
import 'package:musify_mu/core/network/status/network_status.dart';
import 'package:musify_mu/core/offline/application/offline_availability_cubit.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';
import 'package:musify_mu/features/home_feed/domain/models/spotify_entity.dart';
import 'package:musify_mu/features/home_feed/presentation/widgets/sections/play_link_section.dart';
import 'package:musify_mu/features/vault/domain/entities/private_playlist.dart';
import 'package:musify_mu/features/vault/domain/entities/private_track_ref.dart';
import 'package:musify_mu/features/vault/domain/entities/vault_result.dart';
import 'package:musify_mu/features/vault/domain/interfaces/i_monotonic_clock.dart';
import 'package:musify_mu/features/vault/domain/interfaces/i_screen_privacy_controller.dart';
import 'package:musify_mu/features/vault/domain/interfaces/i_vault_storage_repository.dart';
import 'package:musify_mu/features/vault/domain/states/screen_privacy_state.dart';
import 'package:musify_mu/features/vault/presentation/screens/private_playlist_detail_screen.dart';
import 'package:musify_mu/features/vault/application/screen_privacy/screen_privacy_cubit.dart';

final class _FakeMonotonicClock implements IMonotonicClock {
  @override
  int get currentMonotonicMs => 10000;

  @override
  int get elapsedMilliseconds => 10000;

  @override
  Stopwatch createStopwatch() => Stopwatch();
}

final class _FakeNetworkMonitorService implements NetworkMonitorService {
  final StreamController<NetworkStatus> _controller =
      StreamController<NetworkStatus>.broadcast();
  final NetworkStatus _status;

  _FakeNetworkMonitorService([this._status = NetworkStatus.offline]);

  @override
  NetworkStatus get currentStatus => _status;

  @override
  Stream<NetworkStatus> get statusStream => _controller.stream;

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

final class _FakeScreenPrivacyController implements IScreenPrivacyController {
  @override
  ScreenPrivacyStateEnum get currentState =>
      ScreenPrivacyStateEnum.publicUnrestricted;

  @override
  Stream<ScreenPrivacyStateEnum> get stateStream =>
      const Stream<ScreenPrivacyStateEnum>.empty();

  @override
  Future<void> disableSecureFlag() async {}

  @override
  Future<void> enableSecureFlag() async {}
}

final class _FakeVaultStorageRepository extends Fake
    implements IVaultStorageRepository {
  final PrivatePlaylist playlist;

  _FakeVaultStorageRepository(this.playlist);

  @override
  Future<VaultResult<PrivatePlaylist>> getPlaylistById(String id) async =>
      VaultResult.success(playlist);
}

void main() {
  group('Vault & HomeFeed Offline Card Tests', () {
    testWidgets(
      'PrivatePlaylistDetailScreen fades uncached Spotify tracks offline while preserving localReference/localSandbox at 1.0',
      (tester) async {
        final monitor = _FakeNetworkMonitorService(NetworkStatus.offline);
        final networkBloc = NetworkStatusBloc(monitorService: monitor);
        final offlineRepo = _FakeOfflineRepository();
        final offlineCubit = OfflineAvailabilityCubit(repository: offlineRepo);
        final privacyCubit = ScreenPrivacyCubit(
          privacyController: _FakeScreenPrivacyController(),
          monotonicClock: _FakeMonotonicClock(),
        );

        const downloadedSpotifyUri = 'spotify:track:vault_sp_dl';
        const uncachedSpotifyUri = 'spotify:track:vault_sp_uncached';

        offlineRepo.emitSnapshot(
          OfflineAvailabilitySnapshot(
            activeUserId: 'alice',
            contexts: UnmodifiableMapView<String, OfflineContextState>(
              const <String, OfflineContextState>{},
            ),
            items: UnmodifiableMapView<String, OfflineItemState>(
              const <String, OfflineItemState>{
                downloadedSpotifyUri:
                    OfflineItemDownloaded(2048, StreamQualityTier.high),
              },
            ),
            playabilities: UnmodifiableMapView<String, OfflinePlayability>(
              const <String, OfflinePlayability>{
                downloadedSpotifyUri: OfflinePlayability.downloaded,
              },
            ),
            totalProgress: OfflineTotalProgress.idle,
            storageStats: NativeStorageStats.empty,
          ),
        );

        final playlist = PrivatePlaylist(
          id: 'vault_pl_1',
          name: 'Mixed Vault',
          description: 'Mixed',
          totalDurationMs: 360000,
          createdAtEpochMs: 1000,
          updatedAtEpochMs: 1000,
          trackRefs: <PrivateTrackRef>[
            PrivateTrackRef(
              id: 'tr_sp_uncached',
              playlistId: 'vault_pl_1',
              trackUri: uncachedSpotifyUri,
              title: 'Uncached Vault Spotify',
              artistName: 'Artist S1',
              albumTitle: 'Album 1',
              durationMs: 120000,
              sourceType: TrackSourceTypeEnum.spotify,
              sortOrder: 0,
              addedAtEpochMs: 1000,
            ),
            PrivateTrackRef(
              id: 'tr_sp_dl',
              playlistId: 'vault_pl_1',
              trackUri: downloadedSpotifyUri,
              title: 'Downloaded Vault Spotify',
              artistName: 'Artist S2',
              albumTitle: 'Album 2',
              durationMs: 120000,
              sourceType: TrackSourceTypeEnum.spotify,
              sortOrder: 1,
              addedAtEpochMs: 1000,
            ),
            PrivateTrackRef(
              id: 'tr_local_ref',
              playlistId: 'vault_pl_1',
              trackUri: '/storage/emulated/0/Music/ref.mp3',
              title: 'Local Reference Track',
              artistName: 'Artist Ref',
              albumTitle: 'Local',
              durationMs: 120000,
              sourceType: TrackSourceTypeEnum.localReference,
              sortOrder: 2,
              addedAtEpochMs: 1000,
            ),
            PrivateTrackRef(
              id: 'tr_local_sandbox',
              playlistId: 'vault_pl_1',
              trackUri: '/data/user/0/vault_media/.nomedia/sb.mp3',
              title: 'Local Sandbox Track',
              artistName: 'Artist SB',
              albumTitle: 'Sandbox',
              durationMs: 120000,
              sourceType: TrackSourceTypeEnum.localSandbox,
              localRelativePath: 'sb.mp3',
              sortOrder: 3,
              addedAtEpochMs: 1000,
            ),
          ],
        );

        final storageRepo = _FakeVaultStorageRepository(playlist);
        addTearDown(() async {
          await privacyCubit.close();
          await networkBloc.close();
          monitor.dispose();
          await offlineCubit.close();
          await offlineRepo.disposeFake();
        });

        await tester.pumpWidget(
          MultiBlocProvider(
            providers: [
              BlocProvider<NetworkStatusBloc>.value(value: networkBloc),
              BlocProvider<OfflineAvailabilityCubit>.value(value: offlineCubit),
            ],
            child: MaterialApp(
              home: PrivatePlaylistDetailScreen(
                playlistId: 'vault_pl_1',
                storageRepository: storageRepo,
                screenPrivacyCubit: privacyCubit,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Scroll down to ensure all track rows are built
        final uncachedOpacityFinder = find.ancestor(
          of: find.byKey(const ValueKey<String>('vault_track_tr_sp_uncached')),
          matching: find.byType(Opacity),
        );
        expect(
          tester.widget<Opacity>(uncachedOpacityFinder.first).opacity,
          equals(0.35),
        );

        final downloadedOpacityFinder = find.ancestor(
          of: find.byKey(const ValueKey<String>('vault_track_tr_sp_dl')),
          matching: find.byType(Opacity),
        );
        expect(
          tester.widget<Opacity>(downloadedOpacityFinder.first).opacity,
          equals(1.0),
        );
        expect(
          find.byKey(const ValueKey<String>('offline_badge_downloaded')),
          findsOneWidget,
        );

        // Local reference and local sandbox have NO fader Opacity dimming (full 1.0 contrast)
        expect(
          find.ancestor(
            of: find.byKey(const ValueKey<String>('vault_track_tr_local_ref')),
            matching: find.byType(Opacity),
          ),
          findsNothing,
        );
        expect(
          find.ancestor(
            of: find.byKey(
              const ValueKey<String>('vault_track_tr_local_sandbox'),
            ),
            matching: find.byType(Opacity),
          ),
          findsNothing,
        );
      },
    );

    testWidgets(
      'PlayLinkSection fades uncached track card when offline and shows download badge when downloaded',
      (tester) async {
        final monitor = _FakeNetworkMonitorService(NetworkStatus.offline);
        final networkBloc = NetworkStatusBloc(monitorService: monitor);
        final offlineRepo = _FakeOfflineRepository();
        final offlineCubit = OfflineAvailabilityCubit(repository: offlineRepo);
        addTearDown(() async {
          await networkBloc.close();
          monitor.dispose();
          await offlineCubit.close();
          await offlineRepo.disposeFake();
        });

        final entity = SpotifyEntity(
          uri: 'spotify:track:home_track_1',
          type: ContentType.track,
          traits: <String, Trait>{
            'SimpleCardTrait': const SimpleCardTrait(
              title: 'Home Track',
              subtitle: 'Home Artist',
            ),
          },
        );

        await tester.pumpWidget(
          MultiBlocProvider(
            providers: [
              BlocProvider<NetworkStatusBloc>.value(value: networkBloc),
              BlocProvider<OfflineAvailabilityCubit>.value(value: offlineCubit),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: PlayLinkSection(
                  title: 'Quick Play',
                  items: <SpotifyEntity>[entity],
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(tester.widget<Opacity>(find.byType(Opacity)).opacity, 0.35);
        expect(
          find.byKey(const ValueKey<String>('offline_badge_downloaded')),
          findsNothing,
        );

        offlineRepo.emitSnapshot(
          OfflineAvailabilitySnapshot(
            activeUserId: 'alice',
            contexts: UnmodifiableMapView<String, OfflineContextState>(
              const <String, OfflineContextState>{},
            ),
            items: UnmodifiableMapView<String, OfflineItemState>(
              const <String, OfflineItemState>{
                'spotify:track:home_track_1':
                    OfflineItemDownloaded(1024, StreamQualityTier.high),
              },
            ),
            playabilities: UnmodifiableMapView<String, OfflinePlayability>(
              const <String, OfflinePlayability>{
                'spotify:track:home_track_1': OfflinePlayability.downloaded,
              },
            ),
            totalProgress: OfflineTotalProgress.idle,
            storageStats: NativeStorageStats.empty,
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(tester.widget<Opacity>(find.byType(Opacity)).opacity, 1.0);
        expect(
          find.byKey(const ValueKey<String>('offline_badge_downloaded')),
          findsOneWidget,
        );
      },
    );
  });
}
