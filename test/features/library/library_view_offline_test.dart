import 'dart:async';
import 'dart:collection';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/network/status/bloc/network_status_bloc.dart';
import 'package:musify_mu/core/network/status/network_monitor_service.dart';
import 'package:musify_mu/core/network/status/network_status.dart';
import 'package:musify_mu/core/offline/application/offline_availability_cubit.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';
import 'package:musify_mu/features/auth/application/auth_bloc.dart';
import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';
import 'package:musify_mu/features/library/application/library_bloc.dart';
import 'package:musify_mu/features/library/domain/repositories/library_repository.dart';
import 'package:musify_mu/features/library/domain/usecases/load_library.dart';
import 'package:musify_mu/features/library/presentation/library_view.dart';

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

final class _FakeLibraryRepository implements LibraryRepository {
  final LibraryViewData data;

  _FakeLibraryRepository(this.data);

  @override
  Stream<LibraryViewData> getLibrary({CancelToken? cancelToken}) async* {
    yield data;
  }

  @override
  Future<LibraryViewData?> fetchFresh({
    bool forceSync = false,
    CancelToken? cancelToken,
  }) async =>
      data;
}

final class _FakeAuthBloc extends Fake implements AuthBloc {
  @override
  AuthState get state => const Unauthenticated();

  @override
  Stream<AuthState> get stream => const Stream<AuthState>.empty();

  @override
  Future<void> close() async {}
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

void main() {
  group('LibraryView Offline Badges, Dimming, and Banner', () {
    testWidgets(
      'displays collection download badges, keeps uncached collections opaque and interactive offline, and renders LibraryDownloadProgressBanner while syncing',
      (tester) async {
        final monitor = _FakeNetworkMonitorService(NetworkStatus.offline);
        final networkBloc = NetworkStatusBloc(monitorService: monitor);
        final offlineRepo = _FakeOfflineRepository();
        final offlineCubit = OfflineAvailabilityCubit(repository: offlineRepo);
        final authBloc = _FakeAuthBloc();

        const downloadedPlaylistUri = 'spotify:playlist:dl_1';
        const uncachedPlaylistUri = 'spotify:playlist:uncached_2';

        final libraryRepo = _FakeLibraryRepository(
          const LibraryViewData(
            items: <LibraryItem>[
              LibraryItem(
                uri: downloadedPlaylistUri,
                type: 'playlist',
                name: 'Downloaded Playlist',
                ownerName: 'Alice',
              ),
              LibraryItem(
                uri: uncachedPlaylistUri,
                type: 'playlist',
                name: 'Uncached Playlist',
                ownerName: 'Bob',
              ),
            ],
          ),
        );
        final libraryBloc = LibraryBloc(
          loadLibrary: LoadLibrary(libraryRepo),
          networkMonitor: monitor,
        )..add(const LibraryLoadRequested());

        addTearDown(() async {
          await libraryBloc.close();
          await networkBloc.close();
          monitor.dispose();
          await offlineCubit.close();
          await offlineRepo.disposeFake();
        });

        offlineRepo.emitSnapshot(
          OfflineAvailabilitySnapshot(
            activeUserId: 'alice',
            contexts: UnmodifiableMapView<String, OfflineContextState>(
              const <String, OfflineContextState>{
                downloadedPlaylistUri: OfflineContextDownloaded(10, 40960),
              },
            ),
            items: UnmodifiableMapView<String, OfflineItemState>(
              const <String, OfflineItemState>{},
            ),
            playabilities: UnmodifiableMapView<String, OfflinePlayability>(
              const <String, OfflinePlayability>{},
            ),
            totalProgress: const OfflineTotalProgress(
              downloading: true,
              percentComplete: 65.0,
              downloadedTracks: 13,
              totalTracks: 20,
              downloadedBytes: 6500,
              totalBytes: 10000,
            ),
            storageStats: NativeStorageStats.empty,
          ),
        );

        await tester.pumpWidget(
          MultiBlocProvider(
            providers: [
              BlocProvider<AuthBloc>.value(value: authBloc),
              BlocProvider<LibraryBloc>.value(value: libraryBloc),
              BlocProvider<NetworkStatusBloc>.value(value: networkBloc),
              BlocProvider<OfflineAvailabilityCubit>.value(value: offlineCubit),
            ],
            child: const MaterialApp(
              home: Scaffold(
                body: LibraryView(),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Active download banner shown
        expect(
          find.byKey(const ValueKey<String>('library_download_progress_banner')),
          findsOneWidget,
        );
        expect(find.text('13 of 20 tracks'), findsOneWidget);
        expect(find.text('65%'), findsOneWidget);

        // Only downloaded collection has the downloaded badge
        expect(
          find.byKey(const ValueKey<String>('offline_badge_downloaded')),
          findsOneWidget,
        );

        // Collections remain opaque (no OfflineTrackCardFader dimming) so users can still open them offline
        expect(
          find.ancestor(
            of: find.text('Downloaded Playlist'),
            matching: find.byWidgetPredicate(
              (w) => w is Opacity && w.opacity < 1.0,
            ),
          ),
          findsNothing,
        );
        expect(
          find.ancestor(
            of: find.text('Uncached Playlist'),
            matching: find.byWidgetPredicate(
              (w) => w is Opacity && w.opacity < 1.0,
            ),
          ),
          findsNothing,
        );
        final uncachedAbsorb = find.ancestor(
          of: find.text('Uncached Playlist'),
          matching: find.byWidgetPredicate(
            (w) => w is AbsorbPointer && w.absorbing,
          ),
        );
        expect(uncachedAbsorb, findsNothing);

        // When total progress finishes & network returns online -> banner hides
        offlineRepo.emitSnapshot(OfflineAvailabilitySnapshot.empty);
        monitor.emitStatus(NetworkStatus.online);
        await tester.pump();
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('library_download_progress_banner')),
          findsNothing,
        );
      },
    );
  });
}
