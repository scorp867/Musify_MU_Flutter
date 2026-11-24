import 'dart:async';

/// Callback invoked once when playback reaches or passes the configured stop position.
typedef StopPositionReachedCallback = void Function(int stopPositionMs);

/// Stop-position tracker mirroring `p199p.m5f0`.
///
/// Uses a single-shot [Timer] scheduled while playing and
/// reconciled on seeks, speed changes, pauses, and position updates.
final class StopPositionTracker {
  StopPositionTracker({StopPositionReachedCallback? onStopPositionReached})
    : _onStopPositionReached = onStopPositionReached;

  StopPositionReachedCallback? _onStopPositionReached;

  void setOnStopPositionReached(StopPositionReachedCallback? callback) {
    _onStopPositionReached = callback;
  }

  int? _stopPositionMs;
  int _lastPositionMs = 0;
  double _playbackSpeed = 1.0;
  bool _isPlaying = false;
  bool _isDisposed = false;
  Timer? _stopTimer;

  int? get stopPositionMs => _stopPositionMs;

  bool get isScheduled => _stopTimer != null;

  /// Updates the active stop position (`m5f0.m62204z`). Passing `null` clears it.
  void setStopPosition(int? stopPositionMs) {
    if (_isDisposed) {
      return;
    }
    if (stopPositionMs != null && stopPositionMs < 0) {
      throw ArgumentError.value(
        stopPositionMs,
        'stopPositionMs',
        'stopPositionMs must be non-negative',
      );
    }
    _stopPositionMs = stopPositionMs;
    _cancelTimer();

    if (stopPositionMs == null) {
      return;
    }
    if (_isPlaying && _lastPositionMs >= stopPositionMs) {
      _fireStop(stopPositionMs);
      return;
    }
    _scheduleIfNeeded();
  }

  /// Updates playback state & position from player callbacks.
  void updatePlaybackState({
    required int positionMs,
    required bool isPlaying,
    required double playbackSpeed,
  }) {
    if (_isDisposed) {
      return;
    }
    _lastPositionMs = positionMs;
    _isPlaying = isPlaying;
    _playbackSpeed = playbackSpeed > 0 ? playbackSpeed : 1.0;
    _cancelTimer();

    final target = _stopPositionMs;
    if (target == null) {
      return;
    }
    if (isPlaying && positionMs >= target) {
      _fireStop(target);
      return;
    }
    _scheduleIfNeeded();
  }

  /// Handles explicit seeks (`a6a.m25782f` updating `m5f0`).
  void onSeekTo(int positionMs) {
    if (_isDisposed) {
      return;
    }
    _lastPositionMs = positionMs;
    _cancelTimer();

    final target = _stopPositionMs;
    if (target == null) {
      return;
    }
    if (positionMs >= target) {
      _fireStop(target);
      return;
    }
    _scheduleIfNeeded();
  }

  /// Resets the stop position tracker (`m5f0.m62189I`).
  void reset() {
    _stopPositionMs = null;
    _isPlaying = false;
    _cancelTimer();
  }

  void dispose() {
    _isDisposed = true;
    reset();
  }

  void _scheduleIfNeeded() {
    final target = _stopPositionMs;
    if (_isDisposed || !_isPlaying || target == null) {
      return;
    }
    final remainingMediaMs = target - _lastPositionMs;
    if (remainingMediaMs <= 0) {
      _fireStop(target);
      return;
    }
    final wallDelayMs = (remainingMediaMs / _playbackSpeed).ceil();
    _stopTimer = Timer(
      Duration(milliseconds: wallDelayMs <= 0 ? 1 : wallDelayMs),
      () {
        _stopTimer = null;
        if (_isDisposed || !_isPlaying) {
          return;
        }
        final activeTarget = _stopPositionMs;
        if (activeTarget != null) {
          _fireStop(activeTarget);
        }
      },
    );
  }

  void _fireStop(int target) {
    _stopPositionMs = null;
    _cancelTimer();
    _onStopPositionReached?.call(target);
  }

  void _cancelTimer() {
    _stopTimer?.cancel();
    _stopTimer = null;
  }
}
