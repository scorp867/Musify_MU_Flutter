import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/app/di/injection.dart';
import 'package:musify_mu/core/network/status/bloc/network_status_bloc.dart';
import 'package:musify_mu/core/network/status/network_monitor_service.dart';
import 'package:musify_mu/core/network/status/network_status.dart';
import 'package:musify_mu/core/offline/application/offline_availability_cubit.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';
import 'package:musify_mu/core/offline/domain/services/offline_download_manager.dart';
import 'package:musify_mu/core/ui/icons/spotify_encore_icons.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_control_client.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_options_client.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_state_client.dart';
import 'package:musify_mu/features/player/domain/models/player_state.dart';
import 'package:musify_mu/features/playlist/application/mobius/playlist_effect_handler.dart';
import 'package:musify_mu/features/playlist/application/mobius/playlist_mobius_loop.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_entity.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_item.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_metadata.dart';
import 'package:musify_mu/features/playlist/domain/models/sort_order.dart';
import 'package:musify_mu/features/playlist/domain/models/track_item_metadata.dart';
import 'package:musify_mu/features/playlist/domain/repositories/playlist_repository.dart';
import 'package:musify_mu/features/playlist/presentation/components/playlist_action_row.dart';
import 'package:musify_mu/features/playlist/presentation/components/playlist_track_tile.dart';
import 'package:musify_mu/features/playlist/presentation/playlist_screen.dart';

final class _FakeNetworkMonitorService implements NetworkMonitorService {
  final StreamController<NetworkStatus> _controller =
      StreamController<NetworkStatus>.broadcast();
  NetworkStatus _status;

  _FakeNetworkMonitorService([this._status = NetworkStatus.online]);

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

final class _FakePlaylistRepo extends Fake implements PlaylistRepository {
  final StreamController<PlaylistEntity> _controller =
      StreamController<PlaylistEntity>.broadcast();
  late PlaylistEntity current;

  @override
  Stream<PlaylistEntity> subscribe(
    String playlistUri, {
    ProvidedSortOrder sortOrder = ProvidedSortOrder.custom,
  }) async* {
    yield current;
    yield* _controller.stream;
  }

  @override
  Future<PlaylistEntity> getPlaylist(
    String playlistUri, {
    ProvidedSortOrder sortOrder = ProvidedSortOrder.custom,
  }) async =>
      current;

  void emit(PlaylistEntity entity) {
    current = entity;
    if (!_controller.isClosed) {
      _controller.add(entity);
    }
  }

  Future<void> disposeFake() => _controller.close();
}

final class _FakeDownloadManager extends Fake implements OfflineDownloadManager {
  final List<(String, List<String>)> downloads = <(String, List<String>)>[];
  final List<String> removals = <String>[];

  @override
  Future<Result<void, OfflineErrorCode>> downloadContext(
    String contextUri, {
    required List<String> trackUris,
  }) async {
    downloads.add((contextUri, trackUris));
    return const Result<void, OfflineErrorCode>.success(null);
  }

  @override
  Future<Result<void, OfflineErrorCode>> removeContextDownload(
    String contextUri,
  ) async {
    removals.add(contextUri);
    return const Result<void, OfflineErrorCode>.success(null);
  }
}

final class _FakeOptionsClient extends Fake
    implements ContextPlayerOptionsClient {}

final class _FakeControlClient extends Fake
    implements ContextPlayerControlClient {}

final class _FakeStateClient extends Fake implements ContextPlayerStateClient {
  @override
  Stream<PlayerState> getStateStream({
    int targetNextTracksCap = 10,
    int targetPrevTracksCap = 10,
  }) =>
      const Stream<PlayerState>.empty();
}

void main() {
  group('Playlist Offline Track Card & Action Row Tests', () {
    testWidgets(
      'PlaylistTrackTile fades only uncached tracks when offline, keeps cachedComplete & downloaded at 1.0, and shows badge only for explicit states',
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

        const uncachedItem = PlaylistItem(
          uri: 'spotify:track:uncached',
          uid: 'u1',
          rowPosition: 0,
          offlineItemState: OfflineItemNotDownloaded(),
          offlinePlayability: OfflinePlayability.unavailable,
          trackMetadata: TrackItemMetadata(
            title: 'Uncached Song',
            uri: 'spotify:track:uncached',
            artists: ['Artist A'],
          ),
        );
        const cachedItem = PlaylistItem(
          uri: 'spotify:track:cached',
          uid: 'u2',
          rowPosition: 1,
          offlineItemState: OfflineItemNotDownloaded(),
          offlinePlayability: OfflinePlayability.cachedComplete,
          trackMetadata: TrackItemMetadata(
            title: 'Cached Song',
            uri: 'spotify:track:cached',
            artists: ['Artist B'],
          ),
        );
        const downloadedItem = PlaylistItem(
          uri: 'spotify:track:downloaded',
          uid: 'u3',
          rowPosition: 2,
          isDownloaded: true,
          offlineItemState: OfflineItemDownloaded(2048, StreamQualityTier.high),
          offlinePlayability: OfflinePlayability.downloaded,
          trackMetadata: TrackItemMetadata(
            title: 'Downloaded Song',
            uri: 'spotify:track:downloaded',
            artists: ['Artist C'],
          ),
        );

        var uncachedTapped = 0;
        var uncachedMoreTapped = 0;
        var uncachedSwiped = 0;
        var cachedTapped = 0;
        var downloadedTapped = 0;

        await tester.pumpWidget(
          MultiBlocProvider(
            providers: [
              BlocProvider<NetworkStatusBloc>.value(value: networkBloc),
              BlocProvider<OfflineAvailabilityCubit>.value(value: offlineCubit),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: ListView(
                  children: [
                    PlaylistTrackTile(
                      key: const ValueKey<String>('tile_uncached'),
                      item: uncachedItem,
                      isActiveTrack: false,
                      isPlaying: false,
                      onTap: () => uncachedTapped++,
                      onMoreTapped: () => uncachedMoreTapped++,
                      onSwipeToQueue: () => uncachedSwiped++,
                    ),
                    PlaylistTrackTile(
                      key: const ValueKey<String>('tile_cached'),
                      item: cachedItem,
                      isActiveTrack: false,
                      isPlaying: false,
                      onTap: () => cachedTapped++,
                      onMoreTapped: () {},
                    ),
                    PlaylistTrackTile(
                      key: const ValueKey<String>('tile_downloaded'),
                      item: downloadedItem,
                      isActiveTrack: false,
                      isPlaying: false,
                      onTap: () => downloadedTapped++,
                      onMoreTapped: () {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        await tester.pump();

        Opacity tileOpacity(String key) => tester.widget<Opacity>(
              find.descendant(
                of: find.byKey(ValueKey<String>(key)),
                matching: find.byType(Opacity),
              ),
            );

        expect(tileOpacity('tile_uncached').opacity, equals(0.35));
        expect(tileOpacity('tile_cached').opacity, equals(1.0));
        expect(tileOpacity('tile_downloaded').opacity, equals(1.0));

        // Only downloadedItem shows the Downloaded badge (cachedComplete has NO badge!)
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is SpotifyIcon &&
                w.paths.contains(SpotifyEncoreIcons.downloadedPath),
          ),
          findsOneWidget,
        );

        // Taps, more-button, and swipe-to-queue on faded offline track are absorbed,
        // while cachedComplete and downloaded tracks remain tappable offline.
        await tester.tap(find.text('Uncached Song'), warnIfMissed: false);
        expect(uncachedTapped, equals(0));
        expect(uncachedMoreTapped, equals(0));
        await tester.drag(
          find.byKey(const ValueKey<String>('tile_uncached')),
          const Offset(240, 0),
          warnIfMissed: false,
        );
        await tester.pumpAndSettle();
        expect(uncachedSwiped, equals(0));

        await tester.tap(find.text('Cached Song'));
        expect(cachedTapped, equals(1));
        await tester.tap(find.text('Downloaded Song'));
        expect(downloadedTapped, equals(1));

        // Network returns online -> opacity restores immediately and becomes tappable
        monitor.emitStatus(NetworkStatus.online);
        await tester.pump();
        await tester.pump();
        expect(tileOpacity('tile_uncached').opacity, equals(1.0));
        await tester.tap(find.text('Uncached Song'));
        expect(uncachedTapped, equals(1));
      },
    );

    testWidgets(
      'PlaylistActionRow maps OfflineContextState into OfflineDownloadButton states',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PlaylistActionRow(
                isOwner: false,
                isFollowed: false,
                isDownloaded: false,
                offlineContextState: const OfflineContextDownloading(
                  OfflineProgress(
                    percentComplete: 50.0,
                    downloadedTracks: 1,
                    totalTracks: 2,
                    downloadedBytes: 100,
                    totalBytes: 200,
                  ),
                ),
                isShuffleEnabled: false,
                isPlaying: false,
                onFollowTapped: () {},
                onDownloadTapped: () {},
                onShareTapped: () {},
                onShuffleTapped: () {},
              ),
            ),
          ),
        );

        expect(
          find.byKey(const ValueKey<String>('offline_download_button_downloading')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'PlaylistScreen prompts Remove from downloads? before removing active download',
      (tester) async {
        await getIt.reset();
        addTearDown(() async => getIt.reset());

        const playlistUri = 'spotify:playlist:confirm_test';
        final basePlaylist = PlaylistEntity(
          metadata: const PlaylistMetadata(
            uri: playlistUri,
            name: 'Offline Test Playlist',
          ),
          items: const <PlaylistItem>[
            PlaylistItem(
              uri: 'spotify:track:t1',
              uid: 'u1',
              rowPosition: 0,
              trackMetadata: TrackItemMetadata(
                title: 'Track 1',
                uri: 'spotify:track:t1',
                artists: ['Artist 1'],
              ),
            ),
          ],
          isLoaded: true,
        );

        final playlistRepo = _FakePlaylistRepo()..current = basePlaylist;
        final downloadManager = _FakeDownloadManager();
        final offlineRepo = _FakeOfflineRepository();
        final offlineCubit = OfflineAvailabilityCubit(repository: offlineRepo);
        final monitor = _FakeNetworkMonitorService(NetworkStatus.online);
        final networkBloc = NetworkStatusBloc(monitorService: monitor);

        final loop = PlaylistMobiusLoop(
          playlistUri: playlistUri,
          repository: playlistRepo,
          effectHandler: PlaylistMobiusEffectHandler(
            repository: playlistRepo,
            optionsClient: _FakeOptionsClient(),
            controlClient: _FakeControlClient(),
            downloadManager: downloadManager,
          ),
          playerStateClient: _FakeStateClient(),
        );

        addTearDown(() async {
          loop.dispose();
          await playlistRepo.disposeFake();
          await offlineCubit.close();
          await offlineRepo.disposeFake();
          await networkBloc.close();
          monitor.dispose();
        });

        await tester.pumpWidget(
          RepositoryProvider<OfflineDownloadManager>.value(
            value: downloadManager,
            child: MultiBlocProvider(
              providers: [
                BlocProvider<NetworkStatusBloc>.value(value: networkBloc),
                BlocProvider<OfflineAvailabilityCubit>.value(
                  value: offlineCubit,
                ),
              ],
              child: MaterialApp(
                home: PlaylistScreen(
                  playlistUri: playlistUri,
                  loopOverride: loop,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // 1. NotDownloaded -> tapping download triggers downloadContext immediately without dialog
        await tester.tap(
          find.byKey(const ValueKey<String>('offline_download_button_idle')),
        );
        await tester.pump();
        expect(find.text('Remove from downloads?'), findsNothing);
        expect(downloadManager.downloads, hasLength(1));

        // 2. Emit Downloaded context state -> tapping download shows confirmation dialog
        offlineRepo.emitSnapshot(
          OfflineAvailabilitySnapshot(
            activeUserId: 'alice',
            contexts: UnmodifiableMapView<String, OfflineContextState>(
              const <String, OfflineContextState>{
                playlistUri: OfflineContextDownloaded(1, 2048),
              },
            ),
            items: UnmodifiableMapView<String, OfflineItemState>(
              const <String, OfflineItemState>{},
            ),
            playabilities: UnmodifiableMapView<String, OfflinePlayability>(
              const <String, OfflinePlayability>{},
            ),
            totalProgress: OfflineTotalProgress.idle,
            storageStats: NativeStorageStats.empty,
          ),
        );
        await tester.pump();
        await tester.pump();

        await tester.tap(
          find.byKey(const ValueKey<String>('offline_download_button_downloaded')),
        );
        await tester.pumpAndSettle();

        expect(find.text('Remove from downloads?'), findsOneWidget);
        expect(
          find.text("You won't be able to play this offline."),
          findsOneWidget,
        );

        // Cancel -> does NOT remove
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(downloadManager.removals, isEmpty);

        // Tap again & Remove -> calls removeContextDownload
        await tester.tap(
          find.byKey(const ValueKey<String>('offline_download_button_downloaded')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Remove'));
        await tester.pumpAndSettle();
        expect(downloadManager.removals, equals(<String>[playlistUri]));
      },
    );
  });
}
