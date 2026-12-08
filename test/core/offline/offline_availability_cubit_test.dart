import 'dart:async';
import 'dart:collection';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/offline/application/offline_availability_cubit.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';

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

  void emit(OfflineAvailabilitySnapshot snapshot) {
    _snapshot = snapshot;
    _controller.add(snapshot);
  }

  Future<void> disposeFake() => _controller.close();
}

void main() {
  group('OfflineAvailabilityCubit', () {
    test('exposes selectors and updates reactively from repository snapshot stream', () async {
      final repo = _FakeOfflineRepository();
      final cubit = OfflineAvailabilityCubit(repository: repo);
      addTearDown(() async {
        await cubit.close();
        await repo.disposeFake();
      });

      expect(
        cubit.state.playabilityFor('spotify:track:t1'),
        equals(OfflinePlayability.unavailable),
      );
      expect(
        cubit.state.itemStateFor('spotify:track:t1'),
        equals(const OfflineItemNotDownloaded()),
      );
      expect(
        cubit.state.contextStateFor('spotify:playlist:p1'),
        equals(const OfflineContextNotDownloaded()),
      );
      expect(cubit.state.totalProgress, equals(OfflineTotalProgress.idle));

      repo.emit(
        OfflineAvailabilitySnapshot(
          activeUserId: 'alice',
          contexts: UnmodifiableMapView<String, OfflineContextState>(
            const <String, OfflineContextState>{
              'spotify:playlist:p1': OfflineContextDownloaded(1, 2048),
            },
          ),
          items: UnmodifiableMapView<String, OfflineItemState>(
            const <String, OfflineItemState>{
              'spotify:track:t1': OfflineItemDownloaded(
                2048,
                StreamQualityTier.high,
              ),
            },
          ),
          playabilities: UnmodifiableMapView<String, OfflinePlayability>(
            const <String, OfflinePlayability>{
              'spotify:track:t1': OfflinePlayability.downloaded,
            },
          ),
          totalProgress: const OfflineTotalProgress(
            downloading: false,
            percentComplete: 100.0,
            downloadedTracks: 1,
            totalTracks: 1,
            downloadedBytes: 2048,
            totalBytes: 2048,
          ),
          storageStats: const NativeStorageStats(
            volatileBytes: 512,
            lockedBytes: 2048,
            freeBytes: 50000,
          ),
        ),
      );
      await pumpEventQueue();

      expect(cubit.state.activeUserId, equals('alice'));
      expect(
        cubit.state.playabilityFor('spotify:track:t1'),
        equals(OfflinePlayability.downloaded),
      );
      expect(
        cubit.state.itemStateFor('spotify:track:t1'),
        equals(const OfflineItemDownloaded(2048, StreamQualityTier.high)),
      );
      expect(
        cubit.state.contextStateFor('spotify:playlist:p1'),
        equals(const OfflineContextDownloaded(1, 2048)),
      );
      expect(cubit.state.totalProgress.downloadedTracks, equals(1));
      expect(cubit.state.storageStats.lockedBytes, equals(2048));
      expect(
        await cubit.resolveTrackPlayability('spotify:track:t1'),
        equals(OfflinePlayability.downloaded),
      );
    });
  });
}
