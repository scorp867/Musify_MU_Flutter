import 'dart:async';

import '../../domain/models/betamax_config.dart';
import 'seek_frame_model.dart';

/// Seek-frame sprite resolver & 50ms scrub throttle mirroring `p199p.xd31` / `fe31` / `ce31` / `knm.m58002m`.
final class SeekFrameResolver {
  SeekFrameResolver(
    this.collection, {
    int throttleMs = BetamaxConfig.defaultSeekFrameDebounceMs,
  }) : _throttleDuration = Duration(milliseconds: throttleMs),
       _timelineByVariantId = _buildTimelines(collection) {
    if (throttleMs < 0) {
      throw ArgumentError.value(
        throttleMs,
        'throttleMs',
        'throttleMs must be non-negative',
      );
    }
  }

  final SeekFrameCollection collection;
  final Duration _throttleDuration;
  final Map<String, _VariantTimeline> _timelineByVariantId;

  Timer? _throttleTimer;
  _PendingRequest? _pendingRequest;
  bool _isDisposed = false;

  bool get hasFrames => collection.isNotEmpty;

  /// Selects the best resolution tier for the requested preview box ([targetWidth], [targetHeight]).
  ///
  /// Prefers the smallest variant whose dimensions cover or best approach the target box;
  /// falls back to the highest-resolution variant if all variants are smaller.
  SeekFrameVariant? selectBestVariant({
    required double targetWidth,
    required double targetHeight,
  }) {
    if (collection.isEmpty) {
      return null;
    }
    if (targetWidth <= 0 || targetHeight <= 0) {
      throw ArgumentError('Target preview dimensions must be positive');
    }

    final sorted = List<SeekFrameVariant>.from(collection.variants)
      ..sort(
        (a, b) =>
            (a.frameWidth * a.frameHeight).compareTo(b.frameWidth * b.frameHeight),
      );

    for (final variant in sorted) {
      if (variant.frameWidth >= targetWidth &&
          variant.frameHeight >= targetHeight) {
        return variant;
      }
    }
    return sorted.last;
  }

  /// Synchronously resolves the [SeekFrameTileRequest] at [positionMs] for the best matching tier.
  SeekFrameTileRequest? resolveTile({
    required int positionMs,
    required double targetWidth,
    required double targetHeight,
  }) {
    if (positionMs < 0) {
      return null;
    }
    final variant = selectBestVariant(
      targetWidth: targetWidth,
      targetHeight: targetHeight,
    );
    if (variant == null) {
      return null;
    }
    return resolveTileForVariant(variant: variant, positionMs: positionMs);
  }

  /// Synchronously resolves the [SeekFrameTileRequest] for a specific [variant] at [positionMs].
  SeekFrameTileRequest? resolveTileForVariant({
    required SeekFrameVariant variant,
    required int positionMs,
  }) {
    if (positionMs < 0) {
      return null;
    }
    final timeline = _timelineByVariantId[variant.id];
    if (timeline == null || timeline.timestampsMs.isEmpty) {
      return null;
    }

    final entryIndex = _binarySearchFloor(timeline.timestampsMs, positionMs);
    if (entryIndex < 0) {
      return null;
    }

    final snappedTimestampMs = timeline.timestampsMs[entryIndex];
    final frameIndex = timeline.frameIndices[entryIndex];
    final framesPerPanel = variant.framesPerPanel;
    final panelIndex = frameIndex ~/ framesPerPanel;
    final localIndex = frameIndex % framesPerPanel;
    final col = localIndex % variant.columns;
    final row = localIndex ~/ variant.columns;

    final panelId = panelIndex < variant.panelIds.length
        ? variant.panelIds[panelIndex]
        : panelIndex.toString();

    final spriteUrl = variant.urlTemplate
        .replaceAll('{{variant_id}}', variant.id)
        .replaceAll('{{panel_id}}', panelId);

    return SeekFrameTileRequest(
      spriteUrl: spriteUrl,
      col: col,
      row: row,
      cols: variant.columns,
      rows: variant.rows,
      tileWidth: variant.frameWidth,
      tileHeight: variant.frameHeight,
      snappedTimestampMs: snappedTimestampMs,
      frameIndex: frameIndex,
      panelIndex: panelIndex,
    );
  }

  /// Schedules a 50ms-throttled scrub lookup (`ce31.f36306b = 50`).
  ///
  /// Rapid scrub updates coalesce onto the latest requested position and deliver
  /// via [onResolved] once the throttle window expires.
  void requestTileThrottled({
    required int positionMs,
    required double targetWidth,
    required double targetHeight,
    required void Function(SeekFrameTileRequest? tile) onResolved,
  }) {
    if (_isDisposed) {
      return;
    }
    _pendingRequest = _PendingRequest(
      positionMs: positionMs,
      targetWidth: targetWidth,
      targetHeight: targetHeight,
      onResolved: onResolved,
    );

    if (_throttleDuration == Duration.zero) {
      _flushPending();
      return;
    }

    if (_throttleTimer != null) {
      return;
    }
    _throttleTimer = Timer(_throttleDuration, _flushPending);
  }

  /// Cancels any pending throttled scrub lookup.
  void cancelPending() {
    _throttleTimer?.cancel();
    _throttleTimer = null;
    _pendingRequest = null;
  }

  void dispose() {
    _isDisposed = true;
    cancelPending();
  }

  void _flushPending() {
    _throttleTimer = null;
    if (_isDisposed) {
      _pendingRequest = null;
      return;
    }
    final pending = _pendingRequest;
    _pendingRequest = null;
    if (pending == null) {
      return;
    }
    final tile = resolveTile(
      positionMs: pending.positionMs,
      targetWidth: pending.targetWidth,
      targetHeight: pending.targetHeight,
    );
    pending.onResolved(tile);
  }

  static Map<String, _VariantTimeline> _buildTimelines(
    SeekFrameCollection collection,
  ) {
    final result = <String, _VariantTimeline>{};
    for (final variant in collection.variants) {
      final timestamps = <int>[];
      final frameIndices = <int>[];

      if (variant.frameDurationsMs.isNotEmpty) {
        var cumulativeMs = 0;
        timestamps.add(0);
        frameIndices.add(0);

        for (var i = 0; i < variant.frameDurationsMs.length; i++) {
          cumulativeMs += variant.frameDurationsMs[i];
          if (timestamps.last == cumulativeMs) {
            frameIndices[frameIndices.length - 1] = i;
          } else {
            timestamps.add(cumulativeMs);
            frameIndices.add(i);
          }
        }
      }

      result[variant.id] = _VariantTimeline(
        timestampsMs: timestamps,
        frameIndices: frameIndices,
      );
    }
    return result;
  }

  /// Binary search returning the largest index `i` such that `sorted[i] <= target`.
  static int _binarySearchFloor(List<int> sorted, int target) {
    var low = 0;
    var high = sorted.length - 1;
    var result = -1;
    while (low <= high) {
      final mid = low + ((high - low) >> 1);
      final value = sorted[mid];
      if (value <= target) {
        result = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return result;
  }
}

final class _VariantTimeline {
  const _VariantTimeline({
    required this.timestampsMs,
    required this.frameIndices,
  });

  final List<int> timestampsMs;
  final List<int> frameIndices;
}

final class _PendingRequest {
  const _PendingRequest({
    required this.positionMs,
    required this.targetWidth,
    required this.targetHeight,
    required this.onResolved,
  });

  final int positionMs;
  final double targetWidth;
  final double targetHeight;
  final void Function(SeekFrameTileRequest? tile) onResolved;
}
