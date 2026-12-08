import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:meta/meta.dart';

import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';

/// Immutable UI-facing state exposing reactive selectors over [OfflineAvailabilitySnapshot].
@immutable
final class OfflineAvailabilityState extends Equatable {
  final OfflineAvailabilitySnapshot snapshot;

  const OfflineAvailabilityState({required this.snapshot});

  factory OfflineAvailabilityState.initial(
    OfflineAvailabilityRepository repository,
  ) =>
      OfflineAvailabilityState(snapshot: repository.currentSnapshot);

  String get activeUserId => snapshot.activeUserId;
  OfflineTotalProgress get totalProgress => snapshot.totalProgress;
  NativeStorageStats get storageStats => snapshot.storageStats;

  OfflinePlayability playabilityFor(String trackUri) =>
      snapshot.playabilityFor(trackUri);

  OfflineItemState itemStateFor(String trackUri) =>
      snapshot.itemStateFor(trackUri);

  OfflineContextState contextStateFor(String contextUri) =>
      snapshot.contextStateFor(contextUri);

  @override
  List<Object?> get props => [snapshot];
}

/// Root-provided Cubit exposing granular selectors for track cards, headers,
/// library sync banners, and storage views.
class OfflineAvailabilityCubit extends Cubit<OfflineAvailabilityState> {
  final OfflineAvailabilityRepository _repository;
  StreamSubscription<OfflineAvailabilitySnapshot>? _snapshotSub;

  OfflineAvailabilityCubit({
    required OfflineAvailabilityRepository repository,
  })  : _repository = repository,
        super(OfflineAvailabilityState.initial(repository)) {
    _snapshotSub = _repository.watchSnapshot().listen(_onSnapshotUpdated);
  }

  void _onSnapshotUpdated(OfflineAvailabilitySnapshot snapshot) {
    if (isClosed) return;
    emit(OfflineAvailabilityState(snapshot: snapshot));
  }

  /// Queries immediate native playability for passive volatile cache fallback checks.
  Future<OfflinePlayability> resolveTrackPlayability(String trackUri) =>
      _repository.getTrackPlayability(trackUri);

  @override
  Future<void> close() async {
    await _snapshotSub?.cancel();
    _snapshotSub = null;
    return super.close();
  }
}
