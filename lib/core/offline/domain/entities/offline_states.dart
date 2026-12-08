import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';

export 'package:musify_mu/core/offline/domain/entities/offline_result.dart';
export 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart'
    show StreamQualityTier;

/// Strict local offline playability axis reported by native `DiskCache` / `FileStreamerImpl`.
///
/// Mirrors Spotify's strict separation between uncached/head-only/partial streams,
/// volatile complete cache (`OfflinePlayableCache`), and pinned explicit downloads.
enum OfflinePlayability {
  /// Uncached, head-only (`heads/`), or partial `.blk` prefix - never playable offline.
  unavailable(0),

  /// Complete stream + valid `.ppk` + `TrackInfo` in volatile LRU cache (no Downloaded mark).
  cachedComplete(1),

  /// Explicitly pinned in active user manifest (`pins.bin`) and complete (shows Downloaded mark).
  downloaded(2);

  final int nativeCode;

  const OfflinePlayability(this.nativeCode);

  bool get isPlayableOffline => this != OfflinePlayability.unavailable;
  bool get isDownloaded => this == OfflinePlayability.downloaded;

  static OfflinePlayability fromNativeCode(int code) {
    return switch (code) {
      0 => OfflinePlayability.unavailable,
      1 => OfflinePlayability.cachedComplete,
      2 => OfflinePlayability.downloaded,
      _ => throw FormatException(
          'Unknown OfflinePlayability nativeCode: $code',
        ),
    };
  }
}

/// Deterministic queue/pause reason while an item or context is waiting to download.
enum OfflineWaitingReason {
  none(0),
  inQueue(1),
  offlineMode(2),
  noConnection(3),
  syncNotAllowed(4);

  final int nativeCode;

  const OfflineWaitingReason(this.nativeCode);

  static OfflineWaitingReason fromNativeCode(int code) {
    return switch (code) {
      0 => OfflineWaitingReason.none,
      1 => OfflineWaitingReason.inQueue,
      2 => OfflineWaitingReason.offlineMode,
      3 => OfflineWaitingReason.noConnection,
      4 => OfflineWaitingReason.syncNotAllowed,
      _ => throw FormatException(
          'Unknown OfflineWaitingReason nativeCode: $code',
        ),
    };
  }
}

/// Typed offline error codes aligned 1:1 with native `OfflineDownloadManager` & `EsOffline$Error`.
enum OfflineErrorCode {
  diskFull(8),
  expired(14),
  tooManyTracks(19),
  notAllowed(23),
  connectionDisabled(36),
  deviceLimitReached(7028),
  generic(-1);

  final int nativeCode;

  const OfflineErrorCode(this.nativeCode);

  static OfflineErrorCode fromNativeCode(int code) {
    return switch (code) {
      8 => OfflineErrorCode.diskFull,
      14 => OfflineErrorCode.expired,
      19 => OfflineErrorCode.tooManyTracks,
      23 => OfflineErrorCode.notAllowed,
      36 => OfflineErrorCode.connectionDisabled,
      7028 => OfflineErrorCode.deviceLimitReached,
      -1 => OfflineErrorCode.generic,
      _ => throw FormatException('Unknown OfflineErrorCode nativeCode: $code'),
    };
  }

  /// Maps C FFI integer return codes (`0` = success handled by caller) to [OfflineErrorCode].
  static OfflineErrorCode fromNativeReturnCode(int code) {
    return switch (code) {
      8 => OfflineErrorCode.diskFull,
      14 => OfflineErrorCode.expired,
      19 => OfflineErrorCode.tooManyTracks,
      23 => OfflineErrorCode.notAllowed,
      36 => OfflineErrorCode.connectionDisabled,
      7028 => OfflineErrorCode.deviceLimitReached,
      _ => OfflineErrorCode.generic,
    };
  }
}

/// Exhaustive sealed per-track offline download state (`EsOffline$Item$State`).
@immutable
sealed class OfflineItemState extends Equatable {
  const OfflineItemState();

  int get nativeCode;
  bool get isDownloaded => this is OfflineItemDownloaded;
}

final class OfflineItemNotDownloaded extends OfflineItemState {
  const OfflineItemNotDownloaded();

  @override
  int get nativeCode => 0;

  @override
  List<Object?> get props => const [];
}

final class OfflineItemWaiting extends OfflineItemState {
  final OfflineWaitingReason reason;
  final int progressPercent;

  const OfflineItemWaiting(this.reason, this.progressPercent)
      : assert(progressPercent >= 0 && progressPercent <= 100);

  @override
  int get nativeCode => 6;

  @override
  List<Object?> get props => [reason, progressPercent];
}

final class OfflineItemDownloading extends OfflineItemState {
  final int progressPercent;

  const OfflineItemDownloading(this.progressPercent)
      : assert(progressPercent >= 0 && progressPercent <= 100);

  @override
  int get nativeCode => 5;

  @override
  List<Object?> get props => [progressPercent];
}

final class OfflineItemDownloaded extends OfflineItemState {
  final int fileSizeBytes;
  final StreamQualityTier tier;

  const OfflineItemDownloaded(this.fileSizeBytes, this.tier)
      : assert(fileSizeBytes >= 0);

  @override
  int get nativeCode => 3;

  @override
  List<Object?> get props => [fileSizeBytes, tier];
}

final class OfflineItemWaitingForRedownload extends OfflineItemState {
  final int progressPercent;

  const OfflineItemWaitingForRedownload(this.progressPercent)
      : assert(progressPercent >= 0 && progressPercent <= 100);

  @override
  int get nativeCode => 4;

  @override
  List<Object?> get props => [progressPercent];
}

final class OfflineItemExpired extends OfflineItemState {
  const OfflineItemExpired();

  @override
  int get nativeCode => 2;

  @override
  List<Object?> get props => const [];
}

final class OfflineItemLimitExceeded extends OfflineItemState {
  const OfflineItemLimitExceeded();

  @override
  int get nativeCode => 7;

  @override
  List<Object?> get props => const [];
}

final class OfflineItemError extends OfflineItemState {
  final OfflineErrorCode code;

  const OfflineItemError(this.code);

  @override
  int get nativeCode => 1;

  @override
  List<Object?> get props => [code];
}

/// Progress snapshot for an actively syncing offline context.
@immutable
final class OfflineProgress extends Equatable {
  final double percentComplete;
  final int downloadedTracks;
  final int totalTracks;
  final int downloadedBytes;
  final int totalBytes;

  const OfflineProgress({
    required this.percentComplete,
    required this.downloadedTracks,
    required this.totalTracks,
    required this.downloadedBytes,
    required this.totalBytes,
  })  : assert(percentComplete >= 0.0 && percentComplete <= 100.0),
        assert(downloadedTracks >= 0),
        assert(totalTracks >= 0),
        assert(downloadedBytes >= 0),
        assert(totalBytes >= 0);

  @override
  List<Object?> get props => [
        percentComplete,
        downloadedTracks,
        totalTracks,
        downloadedBytes,
        totalBytes,
      ];
}

/// Exhaustive sealed per-context (playlist/album/collection/single-track) download state.
@immutable
sealed class OfflineContextState extends Equatable {
  const OfflineContextState();

  int get nativeCode;
}

final class OfflineContextNotDownloaded extends OfflineContextState {
  const OfflineContextNotDownloaded();

  @override
  int get nativeCode => 0;

  @override
  List<Object?> get props => const [];
}

final class OfflineContextRequested extends OfflineContextState {
  const OfflineContextRequested();

  @override
  int get nativeCode => 2;

  @override
  List<Object?> get props => const [];
}

final class OfflineContextWaiting extends OfflineContextState {
  final OfflineWaitingReason reason;
  final double percentComplete;

  const OfflineContextWaiting(this.reason, this.percentComplete)
      : assert(percentComplete >= 0.0 && percentComplete <= 100.0);

  @override
  int get nativeCode => 5;

  @override
  List<Object?> get props => [reason, percentComplete];
}

final class OfflineContextDownloading extends OfflineContextState {
  final OfflineProgress progress;

  const OfflineContextDownloading(this.progress);

  @override
  int get nativeCode => 4;

  @override
  List<Object?> get props => [progress];
}

final class OfflineContextDownloaded extends OfflineContextState {
  final int totalTracks;
  final int totalBytes;

  const OfflineContextDownloaded(this.totalTracks, this.totalBytes)
      : assert(totalTracks >= 0),
        assert(totalBytes >= 0);

  @override
  int get nativeCode => 3;

  @override
  List<Object?> get props => [totalTracks, totalBytes];
}

final class OfflineContextError extends OfflineContextState {
  final OfflineErrorCode code;

  const OfflineContextError(this.code);

  @override
  int get nativeCode => 1;

  @override
  List<Object?> get props => [code];
}

/// Global download queue telemetry across all contexts for the active user.
@immutable
final class OfflineTotalProgress extends Equatable {
  static const OfflineTotalProgress idle = OfflineTotalProgress(
    downloading: false,
    percentComplete: 0.0,
    downloadedTracks: 0,
    totalTracks: 0,
    downloadedBytes: 0,
    totalBytes: 0,
  );

  final bool downloading;
  final double percentComplete;
  final int downloadedTracks;
  final int totalTracks;
  final int downloadedBytes;
  final int totalBytes;

  const OfflineTotalProgress({
    required this.downloading,
    required this.percentComplete,
    required this.downloadedTracks,
    required this.totalTracks,
    required this.downloadedBytes,
    required this.totalBytes,
  })  : assert(percentComplete >= 0.0 && percentComplete <= 100.0),
        assert(downloadedTracks >= 0),
        assert(totalTracks >= 0),
        assert(downloadedBytes >= 0),
        assert(totalBytes >= 0);

  @override
  List<Object?> get props => [
        downloading,
        percentComplete,
        downloadedTracks,
        totalTracks,
        downloadedBytes,
        totalBytes,
      ];
}

/// Native audio disk storage telemetry split cleanly between volatile cache and pinned downloads.
@immutable
final class NativeStorageStats extends Equatable {
  static const NativeStorageStats empty = NativeStorageStats(
    volatileBytes: 0,
    lockedBytes: 0,
    freeBytes: 0,
  );

  final int volatileBytes;
  final int lockedBytes;
  final int freeBytes;

  const NativeStorageStats({
    required this.volatileBytes,
    required this.lockedBytes,
    required this.freeBytes,
  })  : assert(volatileBytes >= 0),
        assert(lockedBytes >= 0),
        assert(freeBytes >= 0);

  int get totalCacheBytes => volatileBytes + lockedBytes;

  @override
  List<Object?> get props => [volatileBytes, lockedBytes, freeBytes];
}

/// Preflight estimation returned before bulk redownloading tracks at a higher quality tier.
@immutable
final class BulkRedownloadPreflight extends Equatable {
  final bool hasSufficientStorage;
  final int totalDownloadBytes;
  final int totalTracks;
  final bool downloadsInProgress;

  const BulkRedownloadPreflight({
    required this.hasSufficientStorage,
    required this.totalDownloadBytes,
    required this.totalTracks,
    required this.downloadsInProgress,
  })  : assert(totalDownloadBytes >= 0),
        assert(totalTracks >= 0);

  @override
  List<Object?> get props => [
        hasSufficientStorage,
        totalDownloadBytes,
        totalTracks,
        downloadsInProgress,
      ];
}

/// Coherent immutable snapshot of native offline availability and storage state.
@immutable
final class OfflineAvailabilitySnapshot extends Equatable {
  static final OfflineAvailabilitySnapshot empty =
      OfflineAvailabilitySnapshot(
    activeUserId: '',
    contexts: UnmodifiableMapView<String, OfflineContextState>(
      const <String, OfflineContextState>{},
    ),
    items: UnmodifiableMapView<String, OfflineItemState>(
      const <String, OfflineItemState>{},
    ),
    playabilities: UnmodifiableMapView<String, OfflinePlayability>(
      const <String, OfflinePlayability>{},
    ),
    totalProgress: OfflineTotalProgress.idle,
    storageStats: NativeStorageStats.empty,
  );

  final String activeUserId;
  final UnmodifiableMapView<String, OfflineContextState> contexts;
  final UnmodifiableMapView<String, OfflineItemState> items;
  final UnmodifiableMapView<String, OfflinePlayability> playabilities;
  final OfflineTotalProgress totalProgress;
  final NativeStorageStats storageStats;

  const OfflineAvailabilitySnapshot({
    required this.activeUserId,
    required this.contexts,
    required this.items,
    required this.playabilities,
    required this.totalProgress,
    required this.storageStats,
  });

  OfflinePlayability playabilityFor(String trackUri) {
    return switch (playabilities[trackUri]) {
      final playability? => playability,
      null => OfflinePlayability.unavailable,
    };
  }

  OfflineItemState itemStateFor(String trackUri) {
    return switch (items[trackUri]) {
      final itemState? => itemState,
      null => const OfflineItemNotDownloaded(),
    };
  }

  OfflineContextState contextStateFor(String contextUri) {
    return switch (contexts[contextUri]) {
      final contextState? => contextState,
      null => const OfflineContextNotDownloaded(),
    };
  }

  @override
  List<Object?> get props => [
        activeUserId,
        contexts,
        items,
        playabilities,
        totalProgress,
        storageStats,
      ];
}
