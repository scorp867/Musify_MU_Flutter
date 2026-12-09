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
import 'package:musify_mu/core/offline/domain/services/offline_download_manager.dart';
import 'package:musify_mu/features/player/presentation/models/more_options_entity.dart';
import 'package:musify_mu/features/player/presentation/widgets/more_options_bottom_sheet.dart';
import 'package:musify_mu/features/player/presentation/widgets/queue_track_row.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_entity.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_item.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_metadata.dart';
import 'package:musify_mu/features/playlist/domain/models/track_item_metadata.dart';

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

final class _FakeDownloadManager extends Fake implements OfflineDownloadManager {
  final List<String> trackDownloads = <String>[];
  final List<String> trackRemovals = <String>[];
  final List<(String, List<String>)> contextDownloads =
      <(String, List<String>)>[];
  final List<String> contextRemovals = <String>[];

  @override
  Future<Result<void, OfflineErrorCode>> downloadTrack(String trackUri) async {
    trackDownloads.add(trackUri);
    return const Result<void, OfflineErrorCode>.success(null);
  }

  @override
  Future<Result<void, OfflineErrorCode>> removeTrackDownload(
    String trackUri,
  ) async {
    trackRemovals.add(trackUri);
    return const Result<void, OfflineErrorCode>.success(null);
  }

  @override
  Future<Result<void, OfflineErrorCode>> downloadContext(
    String contextUri, {
    required List<String> trackUris,
  }) async {
    contextDownloads.add((contextUri, trackUris));
    return const Result<void, OfflineErrorCode>.success(null);
  }

  @override
  Future<Result<void, OfflineErrorCode>> removeContextDownload(
    String contextUri,
  ) async {
    contextRemovals.add(contextUri);
    return const Result<void, OfflineErrorCode>.success(null);
  }
}

void main() {
  group('QueueTrackRow & MoreOptionsBottomSheet Offline UI Tests', () {
    testWidgets(
      'QueueTrackRow fades uncached Spotify tracks when offline, keeps downloaded/cached/local at 1.0, and renders download badge',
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

        const uncachedUri = 'spotify:track:q_uncached';
        const downloadedUri = 'spotify:track:q_downloaded';

        offlineRepo.emitSnapshot(
          OfflineAvailabilitySnapshot(
            activeUserId: 'alice',
            contexts: UnmodifiableMapView<String, OfflineContextState>(
              const <String, OfflineContextState>{},
            ),
            items: UnmodifiableMapView<String, OfflineItemState>(
              const <String, OfflineItemState>{
                downloadedUri:
                    OfflineItemDownloaded(2048, StreamQualityTier.high),
              },
            ),
            playabilities: UnmodifiableMapView<String, OfflinePlayability>(
              const <String, OfflinePlayability>{
                downloadedUri: OfflinePlayability.downloaded,
              },
            ),
            totalProgress: OfflineTotalProgress.idle,
            storageStats: NativeStorageStats.empty,
          ),
        );

        var uncachedTapped = 0;
        var downloadedTapped = 0;
        var localTapped = 0;

        await tester.pumpWidget(
          MultiBlocProvider(
            providers: [
              BlocProvider<NetworkStatusBloc>.value(value: networkBloc),
              BlocProvider<OfflineAvailabilityCubit>.value(value: offlineCubit),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: Column(
                  children: [
                    QueueTrackRow(
                      key: const ValueKey<String>('q_uncached'),
                      title: 'Uncached Queue Track',
                      artist: 'Artist 1',
                      index: 0,
                      trackUri: uncachedUri,
                      onTap: () => uncachedTapped++,
                      onRemove: () {},
                      onAddToQueue: () {},
                    ),
                    QueueTrackRow(
                      key: const ValueKey<String>('q_downloaded'),
                      title: 'Downloaded Queue Track',
                      artist: 'Artist 2',
                      index: 1,
                      trackUri: downloadedUri,
                      onTap: () => downloadedTapped++,
                      onRemove: () {},
                      onAddToQueue: () {},
                    ),
                    QueueTrackRow(
                      key: const ValueKey<String>('q_local'),
                      title: 'Local Vault Track',
                      artist: 'Local Artist',
                      index: 2,
                      trackUri: 'file:///vault/local.mp3',
                      isLocalOrVault: true,
                      onTap: () => localTapped++,
                      onRemove: () {},
                      onAddToQueue: () {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        Opacity rowOpacity(String key) => tester.widget<Opacity>(
              find.descendant(
                of: find.byKey(ValueKey<String>(key)),
                matching: find.byType(Opacity),
              ),
            );

        expect(rowOpacity('q_uncached').opacity, equals(0.35));
        expect(rowOpacity('q_downloaded').opacity, equals(1.0));
        expect(rowOpacity('q_local').opacity, equals(1.0));
        expect(
          find.byKey(const ValueKey<String>('offline_badge_downloaded')),
          findsOneWidget,
        );

        await tester.tap(find.text('Uncached Queue Track'), warnIfMissed: false);
        expect(uncachedTapped, equals(0));
        await tester.tap(find.text('Downloaded Queue Track'));
        expect(downloadedTapped, equals(1));
        await tester.tap(find.text('Local Vault Track'));
        expect(localTapped, equals(1));
      },
    );

    testWidgets(
      'MoreOptionsBottomSheet executes Download & Remove download for tracks and playlists',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2400);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() => tester.view.resetPhysicalSize());

        final offlineRepo = _FakeOfflineRepository();
        final offlineCubit = OfflineAvailabilityCubit(repository: offlineRepo);
        final downloadManager = _FakeDownloadManager();
        addTearDown(() async {
          await offlineCubit.close();
          await offlineRepo.disposeFake();
        });

        const track = PlaylistItem(
          uri: 'spotify:track:sheet_t1',
          uid: 'u_sheet_t1',
          rowPosition: 0,
          trackMetadata: TrackItemMetadata(
            title: 'Sheet Track',
            uri: 'spotify:track:sheet_t1',
            artists: ['Sheet Artist'],
          ),
        );
        const playlist = PlaylistEntity(
          metadata: PlaylistMetadata(
            uri: 'spotify:playlist:sheet_pl1',
            name: 'Sheet Playlist',
          ),
          items: <PlaylistItem>[track],
        );

        await tester.pumpWidget(
          MultiRepositoryProvider(
            providers: [
              RepositoryProvider<OfflineDownloadManager>.value(
                value: downloadManager,
              ),
            ],
            child: BlocProvider<OfflineAvailabilityCubit>.value(
              value: offlineCubit,
              child: MaterialApp(
                home: Scaffold(
                  body: Builder(
                    builder: (ctx) => Column(
                      children: [
                        ElevatedButton(
                          onPressed: () => MoreOptionsBottomSheet.show(
                            ctx,
                            entity: const SpotifyTrackOptionsEntity(track),
                          ),
                          child: const Text('Track Sheet'),
                        ),
                        ElevatedButton(
                          onPressed: () => MoreOptionsBottomSheet.show(
                            ctx,
                            entity: const SpotifyPlaylistOptionsEntity(playlist),
                          ),
                          child: const Text('Playlist Sheet'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        // 1. Track download -> calls downloadTrack
        await tester.tap(find.text('Track Sheet'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey<String>('menu_track_download_toggle')),
        );
        await tester.pumpAndSettle();
        expect(
          downloadManager.trackDownloads,
          equals(<String>['spotify:track:sheet_t1']),
        );

        // 2. Track downloaded -> shows Remove download -> calls removeTrackDownload
        offlineRepo.emitSnapshot(
          OfflineAvailabilitySnapshot(
            activeUserId: 'alice',
            contexts: UnmodifiableMapView<String, OfflineContextState>(
              const <String, OfflineContextState>{
                'spotify:playlist:sheet_pl1': OfflineContextDownloaded(1, 2048),
              },
            ),
            items: UnmodifiableMapView<String, OfflineItemState>(
              const <String, OfflineItemState>{
                'spotify:track:sheet_t1':
                    OfflineItemDownloaded(2048, StreamQualityTier.high),
              },
            ),
            playabilities: UnmodifiableMapView<String, OfflinePlayability>(
              const <String, OfflinePlayability>{
                'spotify:track:sheet_t1': OfflinePlayability.downloaded,
              },
            ),
            totalProgress: OfflineTotalProgress.idle,
            storageStats: NativeStorageStats.empty,
          ),
        );
        await tester.pump();

        await tester.tap(find.text('Track Sheet'));
        await tester.pumpAndSettle();
        expect(find.text('Remove download'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey<String>('menu_track_download_toggle')),
        );
        await tester.pumpAndSettle();
        expect(
          downloadManager.trackRemovals,
          equals(<String>['spotify:track:sheet_t1']),
        );

        // 3. Playlist downloaded -> shows Remove download -> prompts confirmation -> calls removeContextDownload
        await tester.tap(find.text('Playlist Sheet'));
        await tester.pumpAndSettle();
        expect(find.text('Remove download'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey<String>('menu_playlist_download_toggle')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Remove from downloads?'), findsOneWidget);
        await tester.tap(find.text('Remove'));
        await tester.pumpAndSettle();
        expect(
          downloadManager.contextRemovals,
          equals(<String>['spotify:playlist:sheet_pl1']),
        );
      },
    );
  });
}
