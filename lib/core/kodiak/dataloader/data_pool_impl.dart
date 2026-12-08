import 'dart:async';
import 'dart:typed_data';

import 'package:musify_mu/core/kodiak/dataloader/data_pool.dart';
import 'package:musify_mu/core/kodiak/dataloader/kodiak_disk_cache.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/extended_metadata_data_source.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/extended_metadata_plugin_registry.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/plugins/builtin_plugins.dart';
import 'package:musify_mu/core/kodiak/statement/data_statement.dart';
import 'package:musify_mu/core/kodiak/table/cell_key.dart';
import 'package:musify_mu/core/kodiak/table/data_source_subscription.dart';
import 'package:musify_mu/core/kodiak/table/table_key.dart';
import 'package:musify_mu/core/network/status/network_monitor_service.dart';
import 'package:musify_mu/core/network/status/network_status.dart';
import 'package:musify_mu/features/home_feed/domain/models/traits.dart';

typedef RawPayloadObserver =
    void Function(int extensionKind, String entityUri, Uint8List payload);

/// Concrete implementation of Kodiak DataPool.
/// Direct 1:1 equivalent to Spotify Android's `p.s3n` (`DataPoolImpl`).
class DataPoolImpl implements DataPool {
  final ExtendedMetadataDataSourceImpl _dataSource;
  final KodiakDiskCache? _diskCache;
  final NetworkMonitorService? _networkMonitor;
  final ExtendedMetadataPluginRegistry? _pluginRegistry;
  RawPayloadObserver? _onRawPayloadIngested;

  /// In-memory trait store: URI -> { TraitTypeName -> Trait }
  /// Direct equivalent to Spotify Android `s3n.i` (`iur0`).
  final Map<String, Map<String, Trait>> _store = {};

  /// Raw binary extension payloads keyed by `(extensionKind, entityUri)`.
  final Map<(int, String), Uint8List> _rawPayloads = {};

  /// Tracks resolved extension kinds per URI to avoid duplicate querying.
  final Map<String, Set<int>> _resolvedKinds = {};

  /// Reactive stream controllers per URI for live UI updates.
  final Map<String, StreamController<Map<String, Trait>>> _controllers = {};

  /// Active subscription to the ExtendedMetadataDataSource (`s3n.h`).
  DataSourceSubscription? _subscription;

  /// Pending batched cell keys to query (`s3n.j`).
  final Set<CellKey> _pendingBatch = {};

  /// Failed cell keys awaiting network restoration to retry.
  final Set<CellKey> _failedRetryKeys = {};

  StreamSubscription<NetworkStatus>? _networkSubscription;
  Timer? _debounceTimer;
  Timer? _retryDebounceTimer;
  Future<void>? _diskLoadFuture;
  bool _diskLoadedSuccessfully = false;
  int _resetEpoch = 0;
  bool _isDisposed = false;

  ExtendedMetadataPluginRegistry get _effectiveRegistry {
    if (_pluginRegistry case final reg?) return reg;
    if (_dataSource.client?.registry case final clientReg?) return clientReg;
    return _fallbackRegistry;
  }

  static final _fallbackRegistry = ExtendedMetadataPluginRegistry(
    createDefaultExtendedMetadataPlugins(),
  );

  DataPoolImpl({
    required ExtendedMetadataDataSourceImpl dataSource,
    KodiakDiskCache? diskCache,
    NetworkMonitorService? networkMonitor,
    ExtendedMetadataPluginRegistry? registry,
    RawPayloadObserver? onRawPayloadIngested,
  }) : _dataSource = dataSource,
       _diskCache = diskCache,
       _networkMonitor = networkMonitor,
       _pluginRegistry = registry,
       _onRawPayloadIngested = onRawPayloadIngested {
    _subscription = _dataSource.subscribe(
      _onDataSourceUpdated,
      onNetworkFailure: _onNetworkFailure,
    );
    _initNetworkListener();
  }

  /// Kodiak extension kinds forwarded to native C++ `TrackInfoProvider`
  /// (`10` = `TRACK_V4`, `12` = `EPISODE_V4`, `16` = `CANVAS_V1`,
  /// `85` = `ORIGINAL_VIDEO`, `98` = `AUDIO_ASSOCIATIONS`,
  /// `99` = `VIDEO_ASSOCIATIONS`, `212` = `PLAYBACK_TRAIT`).
  static const Set<int> _nativeSeededExtensionKinds = <int>{
    10,
    12,
    16,
    85,
    98,
    99,
    212,
  };

  /// Registers or clears a binary payload observer (used to seed C++
  /// `TrackInfoProvider` with playback-relevant extensions `10`, `12`, `16`,
  /// `85`, `99`, `212`).
  /// Immediately replays any already-cached playback payloads.
  void setRawPayloadObserver(RawPayloadObserver? observer) {
    _onRawPayloadIngested = observer;
    if (observer != null && _rawPayloads.isNotEmpty) {
      for (final entry in _rawPayloads.entries) {
        _emitRawPayload(entry.key.$1, entry.key.$2, entry.value);
      }
    }
  }

  void _emitRawPayload(int kind, String uri, Uint8List bytes) {
    final observer = _onRawPayloadIngested;
    if (observer == null || uri.isEmpty || bytes.isEmpty) return;
    if (_nativeSeededExtensionKinds.contains(kind)) {
      observer(kind, uri, bytes);
    }
  }

  @override
  Future<void> ensureDiskLoaded() {
    if (_diskLoadedSuccessfully) {
      return _diskLoadFuture ?? Future<void>.value();
    }
    return _diskLoadFuture ??= _loadDiskCache().whenComplete(() {
      if (!_diskLoadedSuccessfully) {
        _diskLoadFuture = null;
      }
    });
  }

  Future<void> _loadDiskCache() async {
    final diskCache = _diskCache;
    if (diskCache == null) {
      _diskLoadedSuccessfully = true;
      return;
    }
    final loadEpoch = _resetEpoch;

    final cached = await diskCache.load(_effectiveRegistry);
    if (_isDisposed || loadEpoch != _resetEpoch) return;
    if (diskCache.hasActiveUser) {
      _diskLoadedSuccessfully = true;
    }
    if (cached == null) return;

    final hydratedCells = <CellKey, Trait>{};
    for (final entry in cached.traits.entries) {
      final uri = entry.key;
      final existing = _store.putIfAbsent(uri, () => {});
      existing.addAll(entry.value);
      for (final trait in entry.value.values) {
        hydratedCells[CellKey(TableKey(trait.runtimeType), uri)] = trait;
      }
    }
    if (hydratedCells.isNotEmpty) {
      _dataSource.f(hydratedCells);
    }
    if (cached.rawPayloads.isNotEmpty) {
      _rawPayloads.addAll(cached.rawPayloads);
      _dataSource.ingestRawPayloads(cached.rawPayloads);
      for (final entry in cached.rawPayloads.entries) {
        _emitRawPayload(entry.key.$1, entry.key.$2, entry.value);
      }
    }
    for (final entry in cached.resolvedKinds.entries) {
      final existing = _resolvedKinds.putIfAbsent(entry.key, () => {});
      existing.addAll(entry.value);
    }
  }

  @override
  T? getTrait<T extends Trait>(String uri) {
    final uriTraits = _store[uri];
    if (uriTraits != null) {
      final t = uriTraits[T.toString()];
      if (t is T) return t;
    }

    final cellKey = CellKey(TableKey<T>(), uri);
    final trait = _dataSource.getTrait<T>(cellKey);
    if (trait != null) {
      _store.putIfAbsent(uri, () => {})[T.toString()] = trait;
      return trait;
    }

    return null;
  }

  @override
  Map<String, Trait>? getTraits(String uri) => _store[uri];

  @override
  bool hasRequiredTraits(String uri, DataStatement statement) {
    final uriTraits = _store[uri];
    if (uriTraits == null) return false;

    for (final req in statement.requiredRequirements) {
      if (!uriTraits.containsKey(req.traitType.toString())) {
        return false;
      }
    }
    return true;
  }

  @override
  bool isKindResolved(String uri, int kind) {
    final resolved = _resolvedKinds[uri];
    return resolved != null && resolved.contains(kind);
  }

  @override
  Stream<Map<String, Trait>> watchEntity(String uri) {
    final controller = _controllers.putIfAbsent(
      uri,
      () => StreamController<Map<String, Trait>>.broadcast(),
    );

    final current = _store[uri];
    if (current != null) {
      final snapshot = Map<String, Trait>.unmodifiable(current);
      Timer.run(() {
        if (!controller.isClosed) controller.add(snapshot);
      });
    }
    return controller.stream;
  }

  @override
  void ingestTraits(String uri, Map<String, Trait> traits) {
    if (uri.isEmpty || traits.isEmpty) return;

    final existing = _store.putIfAbsent(uri, () => {});
    existing.addAll(traits);
    _notify(uri);
    _schedulePersist();
  }

  @override
  void ingestBatch(Map<String, Map<String, Trait>> batch) {
    for (final entry in batch.entries) {
      if (entry.key.isEmpty || entry.value.isEmpty) continue;
      final existing = _store.putIfAbsent(entry.key, () => {});
      existing.addAll(entry.value);
      _notify(entry.key);
    }
    _schedulePersist();
  }

  @override
  void ingestCells(Map<CellKey, Trait> cells) {
    _dataSource.f(cells);
    for (final entry in cells.entries) {
      final uri = entry.key.entityUri;
      final trait = entry.value;
      _store.putIfAbsent(uri, () => {})[trait.runtimeType.toString()] = trait;
      final plugin = _effectiveRegistry.pluginForType(
        entry.key.table.traitType,
      );
      if (plugin != null) {
        _resolvedKinds
            .putIfAbsent(uri, () => {})
            .add(plugin.extensionKindValue);
      }
      _failedRetryKeys.remove(entry.key);
      _notify(uri);
    }
    _schedulePersist();
  }

  @override
  void ingestRawPayloads(Map<(int, String), Uint8List> rawPayloads) {
    if (rawPayloads.isEmpty) return;
    _dataSource.ingestRawPayloads(rawPayloads);
    for (final entry in rawPayloads.entries) {
      final key = entry.key;
      _rawPayloads[key] = entry.value;
      if (key.$2.isNotEmpty) {
        _resolvedKinds.putIfAbsent(key.$2, () => {}).add(key.$1);
      }
      _emitRawPayload(key.$1, key.$2, entry.value);
    }
    _schedulePersist();
  }

  @override
  Future<void> loadBatch({
    required List<String> uris,
    required DataStatement statement,
  }) async {
    final loadEpoch = _resetEpoch;
    await ensureDiskLoaded();
    if (_isDisposed || loadEpoch != _resetEpoch) return;

    final keysToRequest = <CellKey>{};

    for (final uri in uris) {
      if (uri.isEmpty) continue;

      final existingTraits = _store[uri];
      final resolvedForUri = _resolvedKinds[uri];

      for (final req in statement.requirements) {
        final traitName = req.traitType.toString();
        final kind = req.extensionKindValue;

        final hasTrait =
            existingTraits != null && existingTraits.containsKey(traitName);
        final isResolved =
            resolvedForUri != null && resolvedForUri.contains(kind);

        if (!hasTrait && !isResolved) {
          final cellKey = CellKey(TableKey(req.traitType), uri);
          keysToRequest.add(cellKey);
        }
      }
    }

    if (keysToRequest.isEmpty) return;

    _pendingBatch.addAll(keysToRequest);
    _scheduleBatch();
  }

  void _scheduleBatch() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(milliseconds: 16), () {
      if (_isDisposed || _pendingBatch.isEmpty) return;

      final batch = Set<CellKey>.of(_pendingBatch);
      _pendingBatch.clear();

      _subscription?.request(batch);
      _schedulePersist();
    });
  }

  void _onDataSourceUpdated(List<CellKey> updatedKeys) {
    if (_isDisposed) return;

    final touchedUris = <String>{};
    if (_dataSource.rawPayloads.isNotEmpty) {
      for (final entry in _dataSource.rawPayloads.entries) {
        final key = entry.key;
        final isNew = !_rawPayloads.containsKey(key);
        _rawPayloads[key] = entry.value;
        if (isNew) {
          _emitRawPayload(key.$1, key.$2, entry.value);
        }
      }
    }

    for (final cellKey in updatedKeys) {
      final uri = cellKey.entityUri;
      final plugin = _effectiveRegistry.pluginForType(
        cellKey.table.traitType,
      );
      final trait = _dataSource.getTrait(cellKey);
      if (trait != null) {
        _store.putIfAbsent(uri, () => {})[trait.runtimeType.toString()] = trait;
        if (plugin != null) {
          _resolvedKinds
              .putIfAbsent(uri, () => {})
              .add(plugin.extensionKindValue);
        }
        _failedRetryKeys.remove(cellKey);
        touchedUris.add(uri);
      } else if (_dataSource.unavailableCells.contains(cellKey)) {
        if (plugin != null) {
          _resolvedKinds
              .putIfAbsent(uri, () => {})
              .add(plugin.extensionKindValue);
        }
        _failedRetryKeys.remove(cellKey);
      }
    }

    for (final uri in touchedUris) {
      _notify(uri);
    }

    _schedulePersist();
  }

  void _onNetworkFailure(Set<CellKey> failedKeys) {
    if (_isDisposed) return;
    _failedRetryKeys.addAll(failedKeys);
  }

  void _initNetworkListener() {
    final monitor = _networkMonitor;
    if (monitor == null) return;

    _networkSubscription = monitor.statusStream.listen((status) {
      if (_isDisposed) return;
      if (status == NetworkStatus.restored || status == NetworkStatus.online) {
        _scheduleRetry();
      }
    });
  }

  void _scheduleRetry() {
    _retryDebounceTimer?.cancel();
    _retryDebounceTimer = Timer(const Duration(milliseconds: 250), () {
      if (_isDisposed || _failedRetryKeys.isEmpty) return;
      final retryBatch = Set<CellKey>.of(_failedRetryKeys);
      _failedRetryKeys.clear();
      _subscription?.request(retryBatch);
    });
  }

  void _schedulePersist() {
    _diskCache?.scheduleSave(
      rawPayloads: _rawPayloads,
      resolvedKinds: _resolvedKinds,
    );
  }

  void _notify(String uri) {
    final controller = _controllers[uri];
    if (controller != null && !controller.isClosed) {
      final traits = _store[uri];
      controller.add(
        traits != null ? Map.unmodifiable(traits) : const <String, Trait>{},
      );
    }
  }

  @override
  void resetForUserChange() {
    if (_isDisposed) return;

    _resetEpoch++;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _retryDebounceTimer?.cancel();
    _retryDebounceTimer = null;

    // Cancel any pending debounced disk save before user cache dir switches.
    _diskCache?.dispose();
    _diskLoadFuture = null;
    _diskLoadedSuccessfully = false;

    // Dispose active subscription so any in-flight HTTP batches from the
    // outgoing user are discarded, then re-subscribe for the incoming session.
    _subscription?.dispose();

    _dataSource.resetForUserChange();
    _store.clear();
    _rawPayloads.clear();
    _resolvedKinds.clear();
    _pendingBatch.clear();
    _failedRetryKeys.clear();

    for (final c in _controllers.values) {
      if (!c.isClosed) {
        unawaited(c.close());
      }
    }
    _controllers.clear();

    _subscription = _dataSource.subscribe(
      _onDataSourceUpdated,
      onNetworkFailure: _onNetworkFailure,
    );
  }

  @override
  void dispose() {
    _isDisposed = true;
    _onRawPayloadIngested = null;
    _debounceTimer?.cancel();
    _retryDebounceTimer?.cancel();
    _networkSubscription?.cancel();
    _subscription?.dispose();
    _diskCache?.dispose();
    for (final c in _controllers.values) {
      c.close();
    }
    _controllers.clear();
    _store.clear();
    _rawPayloads.clear();
    _resolvedKinds.clear();
    _pendingBatch.clear();
    _failedRetryKeys.clear();
  }
}
