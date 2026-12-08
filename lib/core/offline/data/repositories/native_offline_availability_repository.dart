import 'dart:async';
import 'dart:collection';
import 'dart:developer' as dev;

import 'package:flutter/foundation.dart' show mapEquals;

import 'package:musify_mu/core/audio/native_playback_session_bridge.dart';
import 'package:musify_mu/core/offline/data/dtos/offline_native_event_dto.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';
import 'package:musify_mu/core/offline/domain/services/offline_download_manager.dart';

/// Native-backed SSOT repository & download manager consuming C++ `NativePort`
/// delta/snapshot events and forwarding download commands via [NativePlaybackSessionBridge].
class NativeOfflineAvailabilityRepository
    implements OfflineAvailabilityRepository, OfflineDownloadManager {
  final NativePlaybackSessionBridge _sessionBridge;
  final StreamController<OfflineAvailabilitySnapshot> _snapshotController =
      StreamController<OfflineAvailabilitySnapshot>.broadcast();

  StreamSubscription<String>? _eventSub;
  StreamSubscription<String>? _userChangeSub;
  OfflineAvailabilitySnapshot _snapshot = OfflineAvailabilitySnapshot.empty;
  Future<void> _mutationTail = Future<void>.value();
  bool _initialized = false;
  bool _disposed = false;

  NativeOfflineAvailabilityRepository({
    required NativePlaybackSessionBridge sessionBridge,
  }) : _sessionBridge = sessionBridge;

  @override
  OfflineAvailabilitySnapshot get currentSnapshot => _snapshot;

  /// Binds native `ReceivePort` event listeners and hydrates initial offline snapshot.
  ///
  /// Safe and idempotent in non-Android test environments where the native
  /// library is absent (`sessionBridge.isBridgeActive == false`).
  Future<void> init() async {
    if (_disposed || _initialized) return;
    _initialized = true;

    _eventSub = _sessionBridge.offlineEventStrings.listen(_onNativeEventJson);
    _userChangeSub = _sessionBridge.activeOfflineUserChanges.listen(
      (_) => refreshFromNative(),
    );

    if (!_sessionBridge.isBridgeActive) {
      return;
    }

    _sessionBridge.startOfflineEventPort();
    refreshFromNative();
  }

  /// Synchronously pulls the latest snapshot JSON and storage stats from native.
  void refreshFromNative() {
    if (_disposed || !_sessionBridge.isBridgeActive) return;

    final rawSnapshot = _sessionBridge.getOfflineSnapshotJson();
    if (rawSnapshot != null && rawSnapshot.trim().isNotEmpty) {
      try {
        final dto = OfflineNativeEventDto.parseSnapshotJson(rawSnapshot);
        _publishSnapshot(dto.toSnapshot());
        return;
      } on FormatException catch (error, stackTrace) {
        dev.log(
          'NativeOfflineAvailabilityRepository: failed parsing snapshot JSON: $error',
          name: 'Offline',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    final stats = _sessionBridge.getOfflineStorageStats();
    _publishSnapshot(
      OfflineAvailabilitySnapshot(
        activeUserId: _snapshot.activeUserId,
        contexts: _snapshot.contexts,
        items: _snapshot.items,
        playabilities: _snapshot.playabilities,
        totalProgress: _snapshot.totalProgress,
        storageStats: NativeStorageStats(
          volatileBytes: stats.volatileBytes,
          lockedBytes: stats.lockedBytes,
          freeBytes: stats.freeBytes,
        ),
      ),
    );
  }

  void _onNativeEventJson(String rawJson) {
    if (_disposed) return;
    final OfflineNativeEventDto event;
    try {
      event = OfflineNativeEventDto.parseEventJson(rawJson);
    } on FormatException catch (error, stackTrace) {
      dev.log(
        'NativeOfflineAvailabilityRepository: rejected malformed native event: $error',
        name: 'Offline',
        error: error,
        stackTrace: stackTrace,
      );
      return;
    }

    switch (event) {
      case OfflineSnapshotEventDto():
        _publishSnapshot(event.toSnapshot());

      case OfflineItemDeltaEventDto(
          :final trackUri,
          :final state,
          :final playability,
        ):
        final nextItems = Map<String, OfflineItemState>.of(_snapshot.items);
        if (state is OfflineItemNotDownloaded) {
          nextItems.remove(trackUri);
        } else {
          nextItems[trackUri] = state;
        }
        final nextPlayabilities = Map<String, OfflinePlayability>.of(
          _snapshot.playabilities,
        );
        if (playability == OfflinePlayability.unavailable) {
          nextPlayabilities.remove(trackUri);
        } else {
          nextPlayabilities[trackUri] = playability;
        }
        _publishSnapshot(
          OfflineAvailabilitySnapshot(
            activeUserId: _snapshot.activeUserId,
            contexts: _snapshot.contexts,
            items: UnmodifiableMapView<String, OfflineItemState>(nextItems),
            playabilities: UnmodifiableMapView<String, OfflinePlayability>(
              nextPlayabilities,
            ),
            totalProgress: _snapshot.totalProgress,
            storageStats: _snapshot.storageStats,
          ),
        );

      case OfflineContextDeltaEventDto(:final contextUri, :final state):
        final nextContexts = Map<String, OfflineContextState>.of(
          _snapshot.contexts,
        );
        if (state is OfflineContextNotDownloaded) {
          nextContexts.remove(contextUri);
        } else {
          nextContexts[contextUri] = state;
        }
        _publishSnapshot(
          OfflineAvailabilitySnapshot(
            activeUserId: _snapshot.activeUserId,
            contexts: UnmodifiableMapView<String, OfflineContextState>(
              nextContexts,
            ),
            items: _snapshot.items,
            playabilities: _snapshot.playabilities,
            totalProgress: _snapshot.totalProgress,
            storageStats: _snapshot.storageStats,
          ),
        );

      case OfflineTotalDeltaEventDto(:final totalProgress):
        _publishSnapshot(
          OfflineAvailabilitySnapshot(
            activeUserId: _snapshot.activeUserId,
            contexts: _snapshot.contexts,
            items: _snapshot.items,
            playabilities: _snapshot.playabilities,
            totalProgress: totalProgress,
            storageStats: _snapshot.storageStats,
          ),
        );

      case OfflineStorageDeltaEventDto(:final storageStats):
        _publishSnapshot(
          OfflineAvailabilitySnapshot(
            activeUserId: _snapshot.activeUserId,
            contexts: _snapshot.contexts,
            items: _snapshot.items,
            playabilities: _snapshot.playabilities,
            totalProgress: _snapshot.totalProgress,
            storageStats: storageStats,
          ),
        );
    }
  }

  void _publishSnapshot(OfflineAvailabilitySnapshot next) {
    if (_disposed || next == _snapshot) return;
    _snapshot = next;
    if (!_snapshotController.isClosed) {
      _snapshotController.add(next);
    }
  }

  Stream<T> _watchDerived<T>(
    T Function(OfflineAvailabilitySnapshot snapshot) selector, {
    bool Function(T a, T b)? equals,
  }) {
    final compare = switch (equals) {
      final fn? => fn,
      null => (T a, T b) => a == b,
    };
    return Stream<T>.multi(
      (controller) {
        if (_disposed || _snapshotController.isClosed) {
          controller.close();
          return;
        }
        var lastEmitted = selector(_snapshot);
        controller.add(lastEmitted);

        final sub = _snapshotController.stream.listen(
          (snapshot) {
            final nextValue = selector(snapshot);
            if (!compare(lastEmitted, nextValue)) {
              lastEmitted = nextValue;
              controller.add(nextValue);
            }
          },
          onError: controller.addError,
          onDone: controller.close,
        );
        controller.onCancel = sub.cancel;
      },
      isBroadcast: true,
    );
  }

  @override
  Stream<OfflineAvailabilitySnapshot> watchSnapshot() =>
      _watchDerived((s) => s);

  @override
  Stream<OfflineContextState> watchContextState(String contextUri) =>
      _watchDerived((s) => s.contextStateFor(contextUri));

  @override
  Stream<UnmodifiableMapView<String, OfflineItemState>> watchItemsState(
    Iterable<String> trackUris,
  ) {
    final uriSet = Set<String>.unmodifiable(
      trackUris.where((u) => u.trim().isNotEmpty),
    );
    return _watchDerived<UnmodifiableMapView<String, OfflineItemState>>(
      (s) {
        final filtered = <String, OfflineItemState>{};
        for (final uri in uriSet) {
          if (s.items[uri] case final itemState?) {
            filtered[uri] = itemState;
          }
        }
        return UnmodifiableMapView<String, OfflineItemState>(filtered);
      },
      equals: mapEquals,
    );
  }

  @override
  Stream<OfflineItemState> watchItemState(String trackUri) =>
      _watchDerived((s) => s.itemStateFor(trackUri));

  @override
  Stream<OfflinePlayability> watchTrackPlayability(String trackUri) =>
      _watchDerived((s) => s.playabilityFor(trackUri));

  @override
  Stream<OfflineTotalProgress> watchTotalProgress() =>
      _watchDerived((s) => s.totalProgress);

  @override
  Stream<NativeStorageStats> watchStorageStats() =>
      _watchDerived((s) => s.storageStats);

  @override
  Future<OfflinePlayability> getTrackPlayability(String trackUri) async {
    final normalized = trackUri.trim();
    if (normalized.isEmpty) {
      return OfflinePlayability.unavailable;
    }
    if (_snapshot.playabilities[normalized] case final cached?) {
      return cached;
    }
    if (!_sessionBridge.isBridgeActive) {
      return OfflinePlayability.unavailable;
    }
    final code = _sessionBridge.offlineGetTrackPlayability(normalized);
    return OfflinePlayability.fromNativeCode(code);
  }

  @override
  Future<OfflineContextState> getContextState(String contextUri) async =>
      _snapshot.contextStateFor(contextUri);

  @override
  Future<OfflineItemState> getItemState(String trackUri) async =>
      _snapshot.itemStateFor(trackUri);

  Future<T> _enqueueMutation<T>(Future<T> Function() action) {
    final previous = _mutationTail;
    final tailCompleter = Completer<void>();
    final resultCompleter = Completer<T>();
    _mutationTail = tailCompleter.future;

    () async {
      await previous;
      try {
        final result = await action();
        if (!resultCompleter.isCompleted) {
          resultCompleter.complete(result);
        }
      } catch (error, stackTrace) {
        if (!resultCompleter.isCompleted) {
          resultCompleter.completeError(error, stackTrace);
        }
      }
    }()
        .whenComplete(() {
      if (!tailCompleter.isCompleted) {
        tailCompleter.complete();
      }
    });

    return resultCompleter.future;
  }

  @override
  Future<Result<void, OfflineErrorCode>> downloadContext(
    String contextUri, {
    required List<String> trackUris,
  }) {
    return _enqueueMutation(() async {
      final normalized = contextUri.trim();
      if (_disposed || normalized.isEmpty || !_sessionBridge.isBridgeActive) {
        return const Result<void, OfflineErrorCode>.failure(
          OfflineErrorCode.notAllowed,
        );
      }
      final rc = _sessionBridge.offlineAddContext(normalized, trackUris);
      if (rc == 0) {
        refreshFromNative();
        return const Result<void, OfflineErrorCode>.success(null);
      }
      return Result<void, OfflineErrorCode>.failure(
        OfflineErrorCode.fromNativeReturnCode(rc),
      );
    });
  }

  @override
  Future<Result<void, OfflineErrorCode>> downloadTrack(String trackUri) =>
      downloadContext(trackUri, trackUris: <String>[trackUri]);

  @override
  Future<Result<void, OfflineErrorCode>> removeContextDownload(
    String contextUri,
  ) {
    return _enqueueMutation(() async {
      final normalized = contextUri.trim();
      if (_disposed || normalized.isEmpty || !_sessionBridge.isBridgeActive) {
        return const Result<void, OfflineErrorCode>.failure(
          OfflineErrorCode.notAllowed,
        );
      }
      final rc = _sessionBridge.offlineRemoveContext(normalized);
      if (rc == 0) {
        refreshFromNative();
        return const Result<void, OfflineErrorCode>.success(null);
      }
      return Result<void, OfflineErrorCode>.failure(
        OfflineErrorCode.fromNativeReturnCode(rc),
      );
    });
  }

  @override
  Future<Result<void, OfflineErrorCode>> removeTrackDownload(String trackUri) =>
      removeContextDownload(trackUri);

  @override
  Future<Result<void, OfflineErrorCode>> removeAllDownloads() {
    return _enqueueMutation(() async {
      if (_disposed || !_sessionBridge.isBridgeActive) {
        return const Result<void, OfflineErrorCode>.failure(
          OfflineErrorCode.notAllowed,
        );
      }
      _sessionBridge.offlineRemoveAll();
      refreshFromNative();
      return const Result<void, OfflineErrorCode>.success(null);
    });
  }

  @override
  Future<BulkRedownloadPreflight> preflightBulkRedownload(
    StreamQualityTier targetTier,
  ) async {
    if (_disposed || !_sessionBridge.isBridgeActive) {
      return const BulkRedownloadPreflight(
        hasSufficientStorage: true,
        totalDownloadBytes: 0,
        totalTracks: 0,
        downloadsInProgress: false,
      );
    }
    final raw = _sessionBridge.offlineBulkRedownloadPreflight(targetTier);
    if (raw == null) {
      throw FormatException(
        'Native offlineBulkRedownloadPreflight returned null for ${targetTier.name}',
      );
    }
    return OfflineNativeEventDto.parsePreflightJson(raw);
  }

  @override
  Future<Result<void, OfflineErrorCode>> startBulkRedownload(
    StreamQualityTier targetTier,
  ) {
    return _enqueueMutation(() async {
      if (_disposed || !_sessionBridge.isBridgeActive) {
        return const Result<void, OfflineErrorCode>.failure(
          OfflineErrorCode.notAllowed,
        );
      }
      final rc = _sessionBridge.offlineBulkRedownloadStart(targetTier);
      if (rc == 0) {
        refreshFromNative();
        return const Result<void, OfflineErrorCode>.success(null);
      }
      return Result<void, OfflineErrorCode>.failure(
        OfflineErrorCode.fromNativeReturnCode(rc),
      );
    });
  }

  @override
  Future<void> cancelBulkRedownload() {
    return _enqueueMutation(() async {
      if (_disposed || !_sessionBridge.isBridgeActive) return;
      _sessionBridge.offlineBulkRedownloadCancel();
      refreshFromNative();
    });
  }

  @override
  Future<NativeStorageStats> clearVolatileAudioCache() {
    return _enqueueMutation(() async {
      if (_disposed || !_sessionBridge.isBridgeActive) {
        return NativeStorageStats.empty;
      }
      _sessionBridge.clearUnlockedAudioCache();
      refreshFromNative();
      return _snapshot.storageStats;
    });
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _eventSub?.cancel();
    _eventSub = null;
    await _userChangeSub?.cancel();
    _userChangeSub = null;
    if (!_snapshotController.isClosed) {
      await _snapshotController.close();
    }
  }
}
