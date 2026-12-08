import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';

export 'package:musify_mu/core/offline/domain/entities/offline_states.dart';

/// Mutation contract for explicit offline downloads, bulk redownloads, and volatile cache clearing.
abstract interface class OfflineDownloadManager {
  Future<Result<void, OfflineErrorCode>> downloadContext(
    String contextUri, {
    required List<String> trackUris,
  });

  Future<Result<void, OfflineErrorCode>> downloadTrack(String trackUri);

  Future<Result<void, OfflineErrorCode>> removeContextDownload(
    String contextUri,
  );

  Future<Result<void, OfflineErrorCode>> removeTrackDownload(String trackUri);

  Future<Result<void, OfflineErrorCode>> removeAllDownloads();

  Future<BulkRedownloadPreflight> preflightBulkRedownload(
    StreamQualityTier targetTier,
  );

  Future<Result<void, OfflineErrorCode>> startBulkRedownload(
    StreamQualityTier targetTier,
  );

  Future<void> cancelBulkRedownload();

  Future<NativeStorageStats> clearVolatileAudioCache();

  Future<void> dispose();
}
