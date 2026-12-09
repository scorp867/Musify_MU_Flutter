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
import 'package:musify_mu/core/offline/presentation/widgets/library_download_progress_banner.dart';
import 'package:musify_mu/core/offline/presentation/widgets/offline_download_badge.dart';
import 'package:musify_mu/core/offline/presentation/widgets/offline_download_button.dart';
import 'package:musify_mu/core/offline/presentation/widgets/offline_remove_download_dialog.dart';
import 'package:musify_mu/core/offline/presentation/widgets/offline_track_card_fader.dart';
import 'package:musify_mu/core/ui/icons/spotify_encore_icons.dart';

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
  final Map<String, OfflinePlayability> directPlayabilities =
      <String, OfflinePlayability>{};
  int resolveCallCount = 0;

  @override
  OfflineAvailabilitySnapshot get currentSnapshot => _snapshot;

  @override
  Stream<OfflineAvailabilitySnapshot> watchSnapshot() => _controller.stream;

  @override
  Future<OfflinePlayability> getTrackPlayability(String trackUri) async {
    resolveCallCount++;
    return directPlayabilities[trackUri] ?? _snapshot.playabilityFor(trackUri);
  }

  void emitSnapshot(OfflineAvailabilitySnapshot snapshot) {
    _snapshot = snapshot;
    if (!_controller.isClosed) {
      _controller.add(snapshot);
    }
  }

  Future<void> disposeFake() => _controller.close();
}

OfflineAvailabilitySnapshot _snapshot({
  Map<String, OfflineContextState> contexts = const {},
  Map<String, OfflineItemState> items = const {},
  Map<String, OfflinePlayability> playabilities = const {},
  OfflineTotalProgress totalProgress = OfflineTotalProgress.idle,
}) {
  return OfflineAvailabilitySnapshot(
    activeUserId: 'alice',
    contexts: UnmodifiableMapView<String, OfflineContextState>(contexts),
    items: UnmodifiableMapView<String, OfflineItemState>(items),
    playabilities: UnmodifiableMapView<String, OfflinePlayability>(playabilities),
    totalProgress: totalProgress,
    storageStats: NativeStorageStats.empty,
  );
}

void main() {
  group('OfflineDownloadBadge', () {
    testWidgets('renders explicit sync states and hides non-downloaded/cached states',
        (tester) async {
      final repo = _FakeOfflineRepository();
      final cubit = OfflineAvailabilityCubit(repository: repo);
      addTearDown(() async {
        await cubit.close();
        await repo.disposeFake();
      });

      const uri = 'spotify:track:badge_1';

      await tester.pumpWidget(
        BlocProvider<OfflineAvailabilityCubit>.value(
          value: cubit,
          child: const MaterialApp(
            home: Scaffold(
              body: OfflineDownloadBadge.track(trackUri: uri),
            ),
          ),
        ),
      );

      // 1. NotDownloaded -> hidden
      expect(find.byType(SpotifyIcon), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      // 2. Passively cached (CachedComplete + NotDownloaded) -> STILL hidden!
      repo.emitSnapshot(
        _snapshot(
          playabilities: const {uri: OfflinePlayability.cachedComplete},
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(SpotifyIcon), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      // 3. Waiting -> subdued download arrow (#B3B3B3)
      repo.emitSnapshot(
        _snapshot(
          items: const {
            uri: OfflineItemWaiting(OfflineWaitingReason.noConnection, 0),
          },
        ),
      );
      await tester.pump();
      await tester.pump();
      final waitingIcon = tester.widget<SpotifyIcon>(
        find.byKey(const ValueKey<String>('offline_badge_waiting')),
      );
      expect(waitingIcon.color, equals(const Color(0xFFB3B3B3)));

      // 4. Downloading -> compact CircularProgressIndicator
      repo.emitSnapshot(
        _snapshot(
          items: const {uri: OfflineItemDownloading(45)},
        ),
      );
      await tester.pump();
      await tester.pump();
      final spinner = tester.widget<CircularProgressIndicator>(
        find.byType(CircularProgressIndicator),
      );
      expect(spinner.value, closeTo(0.45, 0.001));

      // 5. Downloaded -> green downloaded icon (#1ED760)
      repo.emitSnapshot(
        _snapshot(
          items: const {
            uri: OfflineItemDownloaded(4096, StreamQualityTier.high),
          },
          playabilities: const {uri: OfflinePlayability.downloaded},
        ),
      );
      await tester.pump();
      await tester.pump();
      final downloadedIcon = tester.widget<SpotifyIcon>(
        find.byKey(const ValueKey<String>('offline_badge_downloaded')),
      );
      expect(downloadedIcon.color, equals(const Color(0xFF1ED760)));
      expect(
        downloadedIcon.paths,
        contains(SpotifyEncoreIcons.downloadedPath),
      );

      // 6. Error -> warning exclamation icon
      repo.emitSnapshot(
        _snapshot(
          items: const {uri: OfflineItemError(OfflineErrorCode.diskFull)},
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('offline_badge_error')),
        findsOneWidget,
      );

      // 7. Expired / LimitExceeded -> hidden
      repo.emitSnapshot(
        _snapshot(items: const {uri: OfflineItemExpired()}),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(SpotifyIcon), findsNothing);

      repo.emitSnapshot(
        _snapshot(items: const {uri: OfflineItemLimitExceeded()}),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(SpotifyIcon), findsNothing);
    });
  });

  group('OfflineTrackCardFader', () {
    testWidgets(
      'fades only uncached tracks when NetworkStatus.offline, disables taps on faded cards, keeps cachedComplete & downloaded at 1.0 and interactive, and restores on online',
      (tester) async {
        final monitor = _FakeNetworkMonitorService(NetworkStatus.online);
        final networkBloc = NetworkStatusBloc(monitorService: monitor);
        final repo = _FakeOfflineRepository();
        final cubit = OfflineAvailabilityCubit(repository: repo);
        addTearDown(() async {
          await networkBloc.close();
          monitor.dispose();
          await cubit.close();
          await repo.disposeFake();
        });

        const uncachedUri = 'spotify:track:uncached';
        const cachedUri = 'spotify:track:cached_complete';
        const downloadedUri = 'spotify:track:downloaded';

        repo.emitSnapshot(
          _snapshot(
            items: const {
              downloadedUri: OfflineItemDownloaded(2048, StreamQualityTier.high),
            },
            playabilities: const {
              cachedUri: OfflinePlayability.cachedComplete,
              downloadedUri: OfflinePlayability.downloaded,
            },
          ),
        );

        var uncachedTapped = 0;

        await tester.pumpWidget(
          MultiBlocProvider(
            providers: [
              BlocProvider<NetworkStatusBloc>.value(value: networkBloc),
              BlocProvider<OfflineAvailabilityCubit>.value(value: cubit),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: Column(
                  children: [
                    OfflineTrackCardFader.track(
                      key: const ValueKey<String>('fader_uncached'),
                      trackUri: uncachedUri,
                      child: GestureDetector(
                        onTap: () => uncachedTapped++,
                        child: const Text('Uncached Track'),
                      ),
                    ),
                    const OfflineTrackCardFader.track(
                      key: ValueKey<String>('fader_cached'),
                      trackUri: cachedUri,
                      child: Text('Cached Complete Track'),
                    ),
                    const OfflineTrackCardFader.track(
                      key: ValueKey<String>('fader_downloaded'),
                      trackUri: downloadedUri,
                      child: Text('Downloaded Track'),
                    ),
                    const OfflineTrackCardFader.track(
                      key: ValueKey<String>('fader_local'),
                      trackUri: '/storage/emulated/0/Music/local.mp3',
                      isAlwaysOfflineAvailable: true,
                      child: Text('Local File'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        Opacity opacityOf(String key) => tester.widget<Opacity>(
              find.descendant(
                of: find.byKey(ValueKey<String>(key)),
                matching: find.byType(Opacity),
              ),
            );

        // Online: all 1.0
        expect(opacityOf('fader_uncached').opacity, equals(1.0));
        expect(opacityOf('fader_cached').opacity, equals(1.0));
        expect(opacityOf('fader_downloaded').opacity, equals(1.0));
        expect(opacityOf('fader_local').opacity, equals(1.0));

        // Network offline: uncached fades to 0.35; cachedComplete, downloaded, local stay 1.0
        monitor.emitStatus(NetworkStatus.offline);
        await tester.pump();
        await tester.pump();

        expect(opacityOf('fader_uncached').opacity, equals(0.35));
        expect(opacityOf('fader_cached').opacity, equals(1.0));
        expect(opacityOf('fader_downloaded').opacity, equals(1.0));
        expect(opacityOf('fader_local').opacity, equals(1.0));

        // Taps on faded card are absorbed while offline
        await tester.tap(find.text('Uncached Track'), warnIfMissed: false);
        expect(uncachedTapped, equals(0));

        // Network restored / online: restores 1.0 immediately and becomes tappable again
        monitor.emitStatus(NetworkStatus.online);
        await tester.pump();
        await tester.pump();
        expect(opacityOf('fader_uncached').opacity, equals(1.0));
        await tester.tap(find.text('Uncached Track'));
        expect(uncachedTapped, equals(1));
      },
    );

    testWidgets(
      'resolves cold-restarted CachedComplete playability post-frame without mutating state in build()',
      (tester) async {
        final monitor = _FakeNetworkMonitorService(NetworkStatus.offline);
        final networkBloc = NetworkStatusBloc(monitorService: monitor);
        final repo = _FakeOfflineRepository();
        repo.directPlayabilities['spotify:track:cold_cached'] =
            OfflinePlayability.cachedComplete;
        final cubit = OfflineAvailabilityCubit(repository: repo);
        addTearDown(() async {
          await networkBloc.close();
          monitor.dispose();
          await cubit.close();
          await repo.disposeFake();
        });

        await tester.pumpWidget(
          MultiBlocProvider(
            providers: [
              BlocProvider<NetworkStatusBloc>.value(value: networkBloc),
              BlocProvider<OfflineAvailabilityCubit>.value(value: cubit),
            ],
            child: const MaterialApp(
              home: Scaffold(
                body: OfflineTrackCardFader.track(
                  trackUri: 'spotify:track:cold_cached',
                  child: Text('Cold Cached Track'),
                ),
              ),
            ),
          ),
        );

        await tester.pump();
        await tester.pump();

        expect(repo.resolveCallCount, greaterThanOrEqualTo(1));
        final opacity = tester.widget<Opacity>(find.byType(Opacity));
        expect(opacity.opacity, equals(1.0));
      },
    );
  });

  group('OfflineDownloadButton, OfflineRemoveDownloadDialog, and LibraryDownloadProgressBanner',
      () {
    testWidgets('OfflineDownloadButton maps all OfflineContextState variants',
        (tester) async {
      for (final state in <OfflineContextState>[
        const OfflineContextNotDownloaded(),
        const OfflineContextRequested(),
        const OfflineContextWaiting(OfflineWaitingReason.inQueue, 15.0),
        const OfflineContextDownloading(
          OfflineProgress(
            percentComplete: 60.0,
            downloadedTracks: 3,
            totalTracks: 5,
            downloadedBytes: 300,
            totalBytes: 500,
          ),
        ),
        const OfflineContextDownloaded(5, 500),
        const OfflineContextError(OfflineErrorCode.generic),
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: OfflineDownloadButton(
                contextState: state,
                onPressed: () {},
              ),
            ),
          ),
        );
        expect(find.byType(IconButton), findsOneWidget);
      }
    });

    testWidgets('OfflineRemoveDownloadDialog returns true on Remove and false on Cancel',
        (tester) async {
      bool? lastResult;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () async {
                  lastResult = await OfflineRemoveDownloadDialog.show(ctx);
                },
                child: const Text('Prompt'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Prompt'));
      await tester.pumpAndSettle();

      expect(find.text('Remove from downloads?'), findsOneWidget);
      expect(
        find.text("You won't be able to play this offline."),
        findsOneWidget,
      );

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(lastResult, isFalse);

      await tester.tap(find.text('Prompt'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove'));
      await tester.pumpAndSettle();
      expect(lastResult, isTrue);
    });

    testWidgets('LibraryDownloadProgressBanner shows only when downloading is active',
        (tester) async {
      final repo = _FakeOfflineRepository();
      final cubit = OfflineAvailabilityCubit(repository: repo);
      addTearDown(() async {
        await cubit.close();
        await repo.disposeFake();
      });

      await tester.pumpWidget(
        BlocProvider<OfflineAvailabilityCubit>.value(
          value: cubit,
          child: const MaterialApp(
            home: Scaffold(
              body: LibraryDownloadProgressBanner(),
            ),
          ),
        ),
      );

      expect(
        find.byKey(const ValueKey<String>('library_download_progress_banner')),
        findsNothing,
      );

      repo.emitSnapshot(
        _snapshot(
          totalProgress: const OfflineTotalProgress(
            downloading: true,
            percentComplete: 42.0,
            downloadedTracks: 4,
            totalTracks: 10,
            downloadedBytes: 4000,
            totalBytes: 10000,
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey<String>('library_download_progress_banner')),
        findsOneWidget,
      );
      expect(find.text('Downloading'), findsOneWidget);
      expect(find.text('4 of 10 tracks'), findsOneWidget);
      expect(find.text('42%'), findsOneWidget);
    });
  });
}
