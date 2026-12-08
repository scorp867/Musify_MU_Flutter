import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:musify_mu/core/network/status/network_status.dart';
import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';

abstract class NetworkMonitorService {
  NetworkStatus get currentStatus;
  Stream<NetworkStatus> get statusStream;

  void recordLatency(Duration latency);
  void recordTimeout();
  void recordConnectionError() {}
  void recordSuccess();
  void dispose();
}

/// Optional interface exposing fine-grained OS transport type (`wifi`/`cellular`/`ethernet`/`offline`)
/// without changing the [NetworkMonitorService] contract used across test fakes.
abstract interface class NetworkTransportMonitor {
  NativeNetworkTransportKind get currentTransportKind;
  Stream<NativeNetworkTransportKind> get transportStream;
}

class NetworkMonitorServiceImpl
    implements NetworkMonitorService, NetworkTransportMonitor {
  final Connectivity _connectivity;
  final _statusController = StreamController<NetworkStatus>.broadcast();
  final _transportController =
      StreamController<NativeNetworkTransportKind>.broadcast();

  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  NetworkStatus _currentStatus = NetworkStatus.online;
  NativeNetworkTransportKind _currentTransportKind =
      NativeNetworkTransportKind.unknown;

  final List<int> _recentLatenciesMs = [];
  int _consecutiveTimeouts = 0;
  static const int _maxRecentSamples = 5;
  static const int _slowLatencyThresholdMs = 2500;
  static const int _fastLatencyThresholdMs = 1200;

  NetworkMonitorServiceImpl({Connectivity? connectivity})
      : _connectivity = connectivity ?? Connectivity() {
    _init();
  }

  void _init() {
    _connectivitySubscription = _connectivity.onConnectivityChanged.listen(
      _handleConnectivityChanged,
    );
    // Initial check
    _connectivity.checkConnectivity().then(_handleConnectivityChanged);
  }

  static NativeNetworkTransportKind _mapResultsToTransport(
    List<ConnectivityResult> results,
  ) {
    if (results.isEmpty ||
        results.every((r) => r == ConnectivityResult.none)) {
      return NativeNetworkTransportKind.offline;
    }
    if (results.contains(ConnectivityResult.ethernet)) {
      return NativeNetworkTransportKind.ethernet;
    }
    if (results.contains(ConnectivityResult.wifi)) {
      return NativeNetworkTransportKind.wifi;
    }
    if (results.contains(ConnectivityResult.mobile)) {
      return NativeNetworkTransportKind.cellular;
    }
    return NativeNetworkTransportKind.unknown;
  }

  void _handleConnectivityChanged(List<ConnectivityResult> results) {
    final isNone = results.isEmpty ||
        results.every((r) => r == ConnectivityResult.none);
    final nextTransport = _mapResultsToTransport(results);
    if (_currentTransportKind != nextTransport) {
      _currentTransportKind = nextTransport;
      if (!_transportController.isClosed) {
        _transportController.add(nextTransport);
      }
    }

    if (isNone) {
      _updateStatus(NetworkStatus.offline);
    } else {
      // Reconnected
      if (_currentStatus == NetworkStatus.offline ||
          _currentStatus == NetworkStatus.slow) {
        _updateStatus(NetworkStatus.restored);
      } else {
        _updateStatus(NetworkStatus.online);
      }
    }
  }

  @override
  NetworkStatus get currentStatus => _currentStatus;

  @override
  Stream<NetworkStatus> get statusStream => _statusController.stream;

  @override
  NativeNetworkTransportKind get currentTransportKind => _currentTransportKind;

  @override
  Stream<NativeNetworkTransportKind> get transportStream =>
      _transportController.stream;

  @override
  void recordLatency(Duration latency) {
    if (_currentStatus == NetworkStatus.offline) return;

    final ms = latency.inMilliseconds;
    _recentLatenciesMs.add(ms);
    if (_recentLatenciesMs.length > _maxRecentSamples) {
      _recentLatenciesMs.removeAt(0);
    }

    final averageMs =
        _recentLatenciesMs.reduce((a, b) => a + b) / _recentLatenciesMs.length;

    if (averageMs >= _slowLatencyThresholdMs && _currentStatus == NetworkStatus.online) {
      _updateStatus(NetworkStatus.slow);
    } else if (averageMs <= _fastLatencyThresholdMs &&
        _currentStatus == NetworkStatus.slow) {
      _updateStatus(NetworkStatus.restored);
    }
  }

  @override
  void recordTimeout() {
    if (_currentStatus == NetworkStatus.offline) return;

    _consecutiveTimeouts++;
    if (_consecutiveTimeouts >= 2 && _currentStatus == NetworkStatus.online) {
      _updateStatus(NetworkStatus.slow);
    }
  }

  @override
  void recordConnectionError() {
    _consecutiveTimeouts++;
    if (_currentStatus != NetworkStatus.offline) {
      _updateStatus(NetworkStatus.offline);
    }
  }

  @override
  void recordSuccess() {
    _consecutiveTimeouts = 0;
    if (_currentStatus == NetworkStatus.restored) {
      _updateStatus(NetworkStatus.online);
    }
  }

  void _updateStatus(NetworkStatus newStatus) {
    if (_currentStatus == newStatus) return;
    _currentStatus = newStatus;
    if (!_statusController.isClosed) {
      _statusController.add(newStatus);
    }
  }

  @override
  void dispose() {
    _connectivitySubscription?.cancel();
    _statusController.close();
    _transportController.close();
  }
}
