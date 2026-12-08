import 'dart:collection';

import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';

export 'package:musify_mu/core/offline/domain/entities/offline_states.dart';

/// Read/watch contract for offline availability, sync progress, playability, and storage telemetry.
abstract interface class OfflineAvailabilityRepository {
  OfflineAvailabilitySnapshot get currentSnapshot;

  Stream<OfflineAvailabilitySnapshot> watchSnapshot();
  Stream<OfflineContextState> watchContextState(String contextUri);
  Stream<UnmodifiableMapView<String, OfflineItemState>> watchItemsState(
    Iterable<String> trackUris,
  );
  Stream<OfflineItemState> watchItemState(String trackUri);
  Stream<OfflinePlayability> watchTrackPlayability(String trackUri);
  Stream<OfflineTotalProgress> watchTotalProgress();
  Stream<NativeStorageStats> watchStorageStats();

  Future<OfflinePlayability> getTrackPlayability(String trackUri);
  Future<OfflineContextState> getContextState(String contextUri);
  Future<OfflineItemState> getItemState(String trackUri);
}
