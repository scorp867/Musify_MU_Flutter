import 'dart:async';

import '../../data/coordinator/models/video_player_advance_reason.dart';
import '../../data/coordinator/models/video_player_error.dart';
import '../../data/coordinator/models/video_player_state.dart';
import 'video_player_cosmos_gateway.dart';

/// Callback notified if a serialized Cosmos POST throws an error.
typedef CosmosSendErrorCallback =
    void Function(Object error, StackTrace stackTrace);

/// Single-concurrency FIFO async sender mirroring `p199p.uem` (`flatMap(..., 1)`).
///
/// Guarantees strict FIFO ordering of `state`, `advance`, `error`, and `event` POSTs
/// using a chained [Future] tail without raw boolean concurrency locks, and isolates
/// individual POST failures so the queue never stalls.
final class SerializedCosmosSender {
  SerializedCosmosSender({
    required VideoPlayerCosmosGateway gateway,
    this.onError,
  }) : _gateway = gateway;

  final VideoPlayerCosmosGateway _gateway;
  final CosmosSendErrorCallback? onError;

  Future<void> _tail = Future<void>.value();
  bool _isDisposed = false;

  /// Resolves when all currently queued operations have completed.
  Future<void> get idle => _tail;

  /// Enqueues an arbitrary Cosmos POST action onto the serialized FIFO chain.
  Future<int?> enqueue(Future<int> Function() action) {
    if (_isDisposed) {
      return Future<int?>.value(null);
    }

    final completer = Completer<int?>();
    _tail = _tail.then((_) async {
      if (_isDisposed) {
        if (!completer.isCompleted) {
          completer.complete(null);
        }
        return;
      }
      try {
        final result = await action();
        if (!completer.isCompleted) {
          completer.complete(result);
        }
      } catch (error, stackTrace) {
        onError?.call(error, stackTrace);
        if (!completer.isCompleted) {
          completer.complete(null);
        }
      }
    });
    return completer.future;
  }

  Future<int?> postState(VideoPlayerState state) {
    final payload = state.toJsonString();
    return enqueue(() => _gateway.postState(payload));
  }

  Future<int?> postAdvance(VideoPlayerAdvanceReason advance) {
    final payload = advance.toJsonString();
    return enqueue(() => _gateway.postAdvance(payload));
  }

  Future<int?> postError(VideoPlayerError error) {
    final payload = error.toJsonString();
    return enqueue(() => _gateway.postError(payload));
  }

  Future<int?> postEvent(String json) {
    return enqueue(() => _gateway.postEvent(json));
  }

  void dispose() {
    _isDisposed = true;
  }
}
