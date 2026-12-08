import 'dart:collection';
import 'dart:convert';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';

/// Strict fail-fast boundary DTO hierarchy for JSON payloads posted from native C++
/// `OfflineDownloadManager` via `NativePort` or synchronous query functions.
@immutable
sealed class OfflineNativeEventDto extends Equatable {
  const OfflineNativeEventDto();

  /// Parses any native offline port JSON event (`snapshot`, `item`, `context`, `total`, `storage`).
  static OfflineNativeEventDto parseEventJson(String rawJson) {
    final map = _decodeJsonMap(rawJson, context: 'offline event');
    final type = _requireNonEmptyString(map, 'type');
    return switch (type) {
      'snapshot' => _parseSnapshotMap(map),
      'item' => _parseItemDeltaMap(map),
      'context' => _parseContextDeltaMap(map),
      'total' => OfflineTotalDeltaEventDto(_parseTotalProgressMap(map)),
      'storage' => OfflineStorageDeltaEventDto(_parseStorageStatsMap(map)),
      _ => throw FormatException('Unknown offline native event type: "$type"'),
    };
  }

  /// Parses `musify_offline_get_snapshot_json()` JSON string strictly.
  static OfflineSnapshotEventDto parseSnapshotJson(String rawJson) {
    final map = _decodeJsonMap(rawJson, context: 'snapshot');
    if (map.containsKey('type')) {
      final type = _requireNonEmptyString(map, 'type');
      if (type != 'snapshot') {
        throw FormatException(
          'Expected snapshot event type, received "$type"',
        );
      }
    }
    return _parseSnapshotMap(map);
  }

  /// Parses `musify_offline_bulk_redownload_preflight()` JSON string strictly.
  static BulkRedownloadPreflight parsePreflightJson(String rawJson) {
    final map = _decodeJsonMap(rawJson, context: 'bulk redownload preflight');
    return BulkRedownloadPreflight(
      hasSufficientStorage: _requireBool(map, 'hasSufficientStorage'),
      totalDownloadBytes: _requireNonNegativeInt(map, 'totalDownloadBytes'),
      totalTracks: _requireNonNegativeInt(map, 'totalTracks'),
      downloadsInProgress: _requireBool(map, 'downloadsInProgress'),
    );
  }
}

final class OfflineSnapshotEventDto extends OfflineNativeEventDto {
  final String userId;
  final UnmodifiableMapView<String, OfflineContextState> contexts;
  final UnmodifiableMapView<String, OfflineItemState> items;
  final UnmodifiableMapView<String, OfflinePlayability> playabilities;
  final OfflineTotalProgress totalProgress;
  final NativeStorageStats storageStats;

  const OfflineSnapshotEventDto({
    required this.userId,
    required this.contexts,
    required this.items,
    required this.playabilities,
    required this.totalProgress,
    required this.storageStats,
  });

  OfflineAvailabilitySnapshot toSnapshot() {
    return OfflineAvailabilitySnapshot(
      activeUserId: userId,
      contexts: contexts,
      items: items,
      playabilities: playabilities,
      totalProgress: totalProgress,
      storageStats: storageStats,
    );
  }

  @override
  List<Object?> get props => [
        userId,
        contexts,
        items,
        playabilities,
        totalProgress,
        storageStats,
      ];
}

final class OfflineItemDeltaEventDto extends OfflineNativeEventDto {
  final String trackUri;
  final OfflineItemState state;
  final OfflinePlayability playability;

  const OfflineItemDeltaEventDto({
    required this.trackUri,
    required this.state,
    required this.playability,
  });

  @override
  List<Object?> get props => [trackUri, state, playability];
}

final class OfflineContextDeltaEventDto extends OfflineNativeEventDto {
  final String contextUri;
  final OfflineContextState state;

  const OfflineContextDeltaEventDto({
    required this.contextUri,
    required this.state,
  });

  @override
  List<Object?> get props => [contextUri, state];
}

final class OfflineTotalDeltaEventDto extends OfflineNativeEventDto {
  final OfflineTotalProgress totalProgress;

  const OfflineTotalDeltaEventDto(this.totalProgress);

  @override
  List<Object?> get props => [totalProgress];
}

final class OfflineStorageDeltaEventDto extends OfflineNativeEventDto {
  final NativeStorageStats storageStats;

  const OfflineStorageDeltaEventDto(this.storageStats);

  @override
  List<Object?> get props => [storageStats];
}

// ---------------------------------------------------------------------------
// Strict Boundary Parsing Helpers (zero `??` fallbacks, zero `dynamic` leaks)
// ---------------------------------------------------------------------------

Map<String, Object?> _decodeJsonMap(
  String rawJson, {
  required String context,
}) {
  if (rawJson.trim().isEmpty) {
    throw FormatException('Empty JSON payload for $context');
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(rawJson);
  } on FormatException catch (error) {
    throw FormatException('Malformed JSON for $context: ${error.message}');
  }
  return _asTypedMap(decoded, context: context);
}

Map<String, Object?> _asTypedMap(
  Object? raw, {
  required String context,
}) {
  if (raw is! Map<Object?, Object?>) {
    throw FormatException('Expected JSON object for $context');
  }
  final result = <String, Object?>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String) {
      throw FormatException('Expected String key in JSON object for $context');
    }
    result[key] = entry.value;
  }
  return result;
}

List<Object?> _requireList(Map<String, Object?> map, String key) {
  if (!map.containsKey(key)) {
    throw FormatException('Missing required list field "$key"');
  }
  final value = map[key];
  if (value is! List<Object?>) {
    throw FormatException('Field "$key" must be a JSON array');
  }
  return value;
}

Map<String, Object?> _requireMapField(Map<String, Object?> map, String key) {
  if (!map.containsKey(key)) {
    throw FormatException('Missing required object field "$key"');
  }
  return _asTypedMap(map[key], context: key);
}

String _requireString(Map<String, Object?> map, String key) {
  if (!map.containsKey(key)) {
    throw FormatException('Missing required string field "$key"');
  }
  final value = map[key];
  if (value is! String) {
    throw FormatException('Field "$key" must be a string');
  }
  return value;
}

String _requireNonEmptyString(Map<String, Object?> map, String key) {
  final value = _requireString(map, key);
  if (value.trim().isEmpty) {
    throw FormatException('Field "$key" must not be empty');
  }
  return value;
}

int _requireInt(Map<String, Object?> map, String key) {
  if (!map.containsKey(key)) {
    throw FormatException('Missing required int field "$key"');
  }
  final value = map[key];
  if (value is! int) {
    throw FormatException('Field "$key" must be an int');
  }
  return value;
}

int _requireNonNegativeInt(Map<String, Object?> map, String key) {
  final value = _requireInt(map, key);
  if (value < 0) {
    throw FormatException('Field "$key" must be >= 0, got $value');
  }
  return value;
}

int _requireProgressPercent(Map<String, Object?> map, String key) {
  final value = _requireInt(map, key);
  if (value < 0 || value > 100) {
    throw FormatException('Field "$key" must be in 0..100, got $value');
  }
  return value;
}

double _requirePercentDouble(Map<String, Object?> map, String key) {
  if (!map.containsKey(key)) {
    throw FormatException('Missing required number field "$key"');
  }
  final value = map[key];
  if (value is! num) {
    throw FormatException('Field "$key" must be a number');
  }
  final asDouble = value.toDouble();
  if (!asDouble.isFinite || asDouble < 0.0 || asDouble > 100.0) {
    throw FormatException(
      'Field "$key" must be a finite number in 0..100, got $asDouble',
    );
  }
  return asDouble;
}

bool _requireBool(Map<String, Object?> map, String key) {
  if (!map.containsKey(key)) {
    throw FormatException('Missing required bool field "$key"');
  }
  final value = map[key];
  if (value is! bool) {
    throw FormatException('Field "$key" must be a bool');
  }
  return value;
}

StreamQualityTier _parseTierStrict(int code) {
  return switch (code) {
    0 => StreamQualityTier.auto,
    1 => StreamQualityTier.low,
    2 => StreamQualityTier.normal,
    3 => StreamQualityTier.high,
    4 => StreamQualityTier.veryHigh,
    _ => throw FormatException('Unknown StreamQualityTier nativeCode: $code'),
  };
}

OfflineErrorCode _parseErrorCodeInErrorState(int rawCode) {
  if (rawCode == 0) {
    return OfflineErrorCode.generic;
  }
  return OfflineErrorCode.fromNativeCode(rawCode);
}

void _validateNonErrorCode(int rawCode) {
  if (rawCode == 0) return;
  // Still validate unknown integers fail fast at boundary.
  OfflineErrorCode.fromNativeCode(rawCode);
}

OfflineSnapshotEventDto _parseSnapshotMap(Map<String, Object?> map) {
  final userId = _requireString(map, 'userId');
  final rawContexts = _requireList(map, 'contexts');
  final rawItems = _requireList(map, 'items');
  final totalMap = _requireMapField(map, 'total');
  final storageMap = _requireMapField(map, 'storage');

  final contexts = <String, OfflineContextState>{};
  for (var i = 0; i < rawContexts.length; i++) {
    final dto = _parseContextDeltaMap(
      _asTypedMap(rawContexts[i], context: 'contexts[$i]'),
    );
    contexts[dto.contextUri] = dto.state;
  }

  final items = <String, OfflineItemState>{};
  final playabilities = <String, OfflinePlayability>{};
  for (var i = 0; i < rawItems.length; i++) {
    final dto = _parseItemDeltaMap(
      _asTypedMap(rawItems[i], context: 'items[$i]'),
    );
    items[dto.trackUri] = dto.state;
    playabilities[dto.trackUri] = dto.playability;
  }

  return OfflineSnapshotEventDto(
    userId: userId,
    contexts: UnmodifiableMapView<String, OfflineContextState>(contexts),
    items: UnmodifiableMapView<String, OfflineItemState>(items),
    playabilities: UnmodifiableMapView<String, OfflinePlayability>(playabilities),
    totalProgress: _parseTotalProgressMap(totalMap),
    storageStats: _parseStorageStatsMap(storageMap),
  );
}

OfflineItemDeltaEventDto _parseItemDeltaMap(Map<String, Object?> map) {
  final trackUri = _requireNonEmptyString(map, 'trackUri');
  final stateCode = _requireInt(map, 'state');
  final progress = _requireProgressPercent(map, 'progress');
  final sizeBytes = _requireNonNegativeInt(map, 'sizeBytes');
  final tier = _parseTierStrict(_requireInt(map, 'tier'));
  final playability = OfflinePlayability.fromNativeCode(
    _requireInt(map, 'playability'),
  );
  final errorCodeRaw = _requireInt(map, 'errorCode');

  final OfflineWaitingReason? optionalWaitingReason;
  if (map.containsKey('waitingReason')) {
    optionalWaitingReason = OfflineWaitingReason.fromNativeCode(
      _requireInt(map, 'waitingReason'),
    );
  } else {
    optionalWaitingReason = null;
  }

  final OfflineItemState itemState = switch (stateCode) {
    0 => () {
        _validateNonErrorCode(errorCodeRaw);
        return const OfflineItemNotDownloaded();
      }(),
    1 => OfflineItemError(_parseErrorCodeInErrorState(errorCodeRaw)),
    2 => () {
        _validateNonErrorCode(errorCodeRaw);
        return const OfflineItemExpired();
      }(),
    3 => () {
        _validateNonErrorCode(errorCodeRaw);
        return OfflineItemDownloaded(sizeBytes, tier);
      }(),
    4 => () {
        _validateNonErrorCode(errorCodeRaw);
        return OfflineItemWaitingForRedownload(progress);
      }(),
    5 => () {
        _validateNonErrorCode(errorCodeRaw);
        return OfflineItemDownloading(progress);
      }(),
    6 => () {
        _validateNonErrorCode(errorCodeRaw);
        final reason = switch (optionalWaitingReason) {
          final parsed? => parsed,
          null => OfflineWaitingReason.inQueue,
        };
        return OfflineItemWaiting(reason, progress);
      }(),
    7 => () {
        _validateNonErrorCode(errorCodeRaw);
        return const OfflineItemLimitExceeded();
      }(),
    _ => throw FormatException('Unknown OfflineItemState nativeCode: $stateCode'),
  };

  return OfflineItemDeltaEventDto(
    trackUri: trackUri,
    state: itemState,
    playability: playability,
  );
}

OfflineContextDeltaEventDto _parseContextDeltaMap(Map<String, Object?> map) {
  final contextUri = _requireNonEmptyString(map, 'contextUri');
  final stateCode = _requireInt(map, 'state');
  final percent = _requirePercentDouble(map, 'percent');
  final downloadedTracks = _requireNonNegativeInt(map, 'downloadedTracks');
  final totalTracks = _requireNonNegativeInt(map, 'totalTracks');
  final downloadedBytes = _requireNonNegativeInt(map, 'downloadedBytes');
  final totalBytes = _requireNonNegativeInt(map, 'totalBytes');
  final waitingReason = OfflineWaitingReason.fromNativeCode(
    _requireInt(map, 'waitingReason'),
  );
  final errorCodeRaw = _requireInt(map, 'errorCode');

  final OfflineContextState contextState = switch (stateCode) {
    0 => () {
        _validateNonErrorCode(errorCodeRaw);
        return const OfflineContextNotDownloaded();
      }(),
    1 => OfflineContextError(_parseErrorCodeInErrorState(errorCodeRaw)),
    2 => () {
        _validateNonErrorCode(errorCodeRaw);
        return const OfflineContextRequested();
      }(),
    3 => () {
        _validateNonErrorCode(errorCodeRaw);
        return OfflineContextDownloaded(totalTracks, totalBytes);
      }(),
    4 => () {
        _validateNonErrorCode(errorCodeRaw);
        return OfflineContextDownloading(
          OfflineProgress(
            percentComplete: percent,
            downloadedTracks: downloadedTracks,
            totalTracks: totalTracks,
            downloadedBytes: downloadedBytes,
            totalBytes: totalBytes,
          ),
        );
      }(),
    5 => () {
        _validateNonErrorCode(errorCodeRaw);
        return OfflineContextWaiting(waitingReason, percent);
      }(),
    _ => throw FormatException(
        'Unknown OfflineContextState nativeCode: $stateCode',
      ),
  };

  return OfflineContextDeltaEventDto(
    contextUri: contextUri,
    state: contextState,
  );
}

OfflineTotalProgress _parseTotalProgressMap(Map<String, Object?> map) {
  return OfflineTotalProgress(
    downloading: _requireBool(map, 'downloading'),
    percentComplete: _requirePercentDouble(map, 'percent'),
    downloadedTracks: _requireNonNegativeInt(map, 'downloadedTracks'),
    totalTracks: _requireNonNegativeInt(map, 'totalTracks'),
    downloadedBytes: _requireNonNegativeInt(map, 'downloadedBytes'),
    totalBytes: _requireNonNegativeInt(map, 'totalBytes'),
  );
}

NativeStorageStats _parseStorageStatsMap(Map<String, Object?> map) {
  return NativeStorageStats(
    volatileBytes: _requireNonNegativeInt(map, 'volatileBytes'),
    lockedBytes: _requireNonNegativeInt(map, 'lockedBytes'),
    freeBytes: _requireNonNegativeInt(map, 'freeBytes'),
  );
}
