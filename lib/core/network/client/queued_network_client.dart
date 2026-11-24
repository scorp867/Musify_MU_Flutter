import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:musify_mu/core/network/client/network_client.dart';
import 'package:musify_mu/core/network/priority/network_priority.dart';
import 'package:musify_mu/core/network/queue/network_traffic_controller.dart';
import 'package:musify_mu/core/network/result/network_result.dart';
import 'package:musify_mu/core/network/status/network_monitor_service.dart';

/// Decorator over [NetworkClient] that routes all outgoing HTTP requests
/// through a centralized [NetworkTrafficController].
///
/// Ensures all requests:
/// - Pause gracefully when offline rather than failing immediately.
/// - Prioritize playback (P0) over interactive (P1) and background (P2).
/// - Evict stale queries via TTL or superseding tags.
/// - Drain with controlled concurrency on network reconnection.
/// - Cancel cleanly on logout or account switch via [clearPending].
class QueuedNetworkClient implements NetworkClient {
  final NetworkClient _delegate;
  final NetworkTrafficController _controller;
  final Set<CancelToken> _activeRequestTokens = <CancelToken>{};

  QueuedNetworkClient({
    required NetworkClient delegate,
    required NetworkMonitorService monitorService,
    NetworkTrafficController? controller,
  })  : _delegate = delegate,
        _controller = switch (controller) {
          final provided? => provided,
          null => NetworkTrafficController(monitorService: monitorService),
        };

  NetworkTrafficController get controller => _controller;
  NetworkClient get delegate => _delegate;

  /// Cancels all queued and in-flight user-scoped requests cleanly on logout
  /// or account switch while keeping the client ready for the next session.
  void clearPending() {
    _controller.clearPending();
    final tokens = List<CancelToken>.of(_activeRequestTokens);
    _activeRequestTokens.clear();
    for (final token in tokens) {
      if (!token.isCancelled) {
        token.cancel('Pending network requests cleared for user change');
      }
    }
  }

  CancelToken _createScopedToken(CancelToken? callerToken) {
    final scoped = CancelToken();
    if (callerToken != null) {
      if (callerToken.isCancelled) {
        if (callerToken.cancelError case final cancelError?) {
          scoped.cancel(cancelError.error);
        } else {
          scoped.cancel('Cancelled by caller');
        }
        return scoped;
      }
      unawaited(
        callerToken.whenCancel.then((error) {
          if (!scoped.isCancelled) {
            scoped.cancel(error.error);
          }
        }),
      );
    }
    _activeRequestTokens.add(scoped);
    return scoped;
  }

  @override
  Future<NetworkResult<Uint8List>> get(
    Uri uri, {
    Map<String, String>? headers,
    CancelToken? cancelToken,
    NetworkPriority priority = NetworkPriority.interactive,
    Duration? timeout,
    String? tag,
    Duration? ttl,
    bool bufferIfOffline = false,
  }) {
    final scopedToken = _createScopedToken(cancelToken);
    return _controller
        .dispatch<Uint8List>(
          priority: priority,
          tag: tag,
          ttl: ttl,
          cancelToken: scopedToken,
          bufferIfOffline: bufferIfOffline,
          execution: () => _delegate.get(
            uri,
            headers: headers,
            cancelToken: scopedToken,
            priority: priority,
            timeout: timeout,
            tag: tag,
            ttl: ttl,
            bufferIfOffline: bufferIfOffline,
          ),
        )
        .whenComplete(() {
      _activeRequestTokens.remove(scopedToken);
    });
  }

  @override
  Future<NetworkResult<Uint8List>> post(
    Uri uri,
    Uint8List body, {
    Map<String, String>? headers,
    CancelToken? cancelToken,
    NetworkPriority priority = NetworkPriority.interactive,
    String contentType = 'application/x-protobuf',
    Duration? timeout,
    String? tag,
    Duration? ttl,
    bool bufferIfOffline = false,
  }) {
    final scopedToken = _createScopedToken(cancelToken);
    return _controller
        .dispatch<Uint8List>(
          priority: priority,
          tag: tag,
          ttl: ttl,
          cancelToken: scopedToken,
          bufferIfOffline: bufferIfOffline,
          execution: () => _delegate.post(
            uri,
            body,
            headers: headers,
            cancelToken: scopedToken,
            priority: priority,
            contentType: contentType,
            timeout: timeout,
            tag: tag,
            ttl: ttl,
            bufferIfOffline: bufferIfOffline,
          ),
        )
        .whenComplete(() {
      _activeRequestTokens.remove(scopedToken);
    });
  }

  @override
  Future<NetworkResult<Map<String, List<String>>>> head(
    Uri uri, {
    Map<String, String>? headers,
    Duration? timeout,
    bool bufferIfOffline = false,
  }) {
    final scopedToken = _createScopedToken(null);
    return _controller
        .dispatch<Map<String, List<String>>>(
          priority: NetworkPriority.interactive,
          cancelToken: scopedToken,
          bufferIfOffline: bufferIfOffline,
          execution: () => _delegate.head(
            uri,
            headers: headers,
            timeout: timeout,
            bufferIfOffline: bufferIfOffline,
          ),
        )
        .whenComplete(() {
      _activeRequestTokens.remove(scopedToken);
    });
  }

  @override
  void close({bool force = false}) {
    clearPending();
    _controller.dispose();
    _delegate.close(force: force);
  }
}
