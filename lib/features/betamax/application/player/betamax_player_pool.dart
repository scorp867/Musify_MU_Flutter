import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import 'betamax_player.dart';
import 'betamax_player_factory.dart';
import 'playback_listener.dart';

/// Cache key mirroring `p199p.z5a(featureName, playableUri)`.
@immutable
final class BetamaxPlayerPoolKey extends Equatable {
  const BetamaxPlayerPoolKey({
    required this.featureName,
    required this.playableUri,
  });

  final String featureName;
  final String playableUri;

  @override
  List<Object?> get props => <Object?>[featureName, playableUri];
}

/// LRU player pool mirroring `p199p.y5a` / `x5a`.
///
/// Reuses prepared [BetamaxPlayer] instances keyed by `(featureName, playableUri)`
/// and disposes evicted least-recently-used players when capacity is exceeded.
final class BetamaxPlayerPool {
  BetamaxPlayerPool({
    required BetamaxPlayerFactory factory,
    this.maxEntries = defaultMaxEntries,
  }) : _factory = factory {
    if (maxEntries <= 0) {
      throw ArgumentError.value(
        maxEntries,
        'maxEntries',
        'maxEntries must be positive',
      );
    }
  }

  static const int defaultMaxEntries = 4;

  final BetamaxPlayerFactory _factory;
  final int maxEntries;
  final LinkedHashMap<BetamaxPlayerPoolKey, BetamaxPlayer> _entries =
      LinkedHashMap<BetamaxPlayerPoolKey, BetamaxPlayer>();

  bool _isDisposed = false;

  int get length => _entries.length;

  bool contains(BetamaxPlayerPoolKey key) => _entries.containsKey(key);

  /// Acquires an existing pooled [BetamaxPlayer] (promoting it to MRU) or constructs
  /// a new one via [BetamaxPlayerFactory], evicting the LRU entry when full.
  Future<BetamaxPlayer> acquire({
    required String featureName,
    required String playableUri,
    bool useSimpleCache = true,
    bool isAudioOnlyBufferProfile = false,
    List<PlaybackListener> listeners = const <PlaybackListener>[],
  }) async {
    if (_isDisposed) {
      throw StateError('BetamaxPlayerPool has already been disposed');
    }
    final key = BetamaxPlayerPoolKey(
      featureName: featureName,
      playableUri: playableUri,
    );
    final existing = _entries.remove(key);
    if (existing != null && !existing.isDisposed) {
      _entries[key] = existing;
      return existing;
    }

    final created = _factory.createPlayer(
      featureName: featureName,
      useSimpleCache: useSimpleCache,
      isAudioOnlyBufferProfile: isAudioOnlyBufferProfile,
      listeners: listeners,
    );
    _entries[key] = created;

    while (_entries.length > maxEntries) {
      final oldestKey = _entries.keys.first;
      final evicted = _entries.remove(oldestKey);
      if (evicted != null) {
        await evicted.dispose();
      }
    }

    return created;
  }

  /// Removes and disposes a specific entry from the pool.
  Future<void> evict(BetamaxPlayerPoolKey key) async {
    final removed = _entries.remove(key);
    if (removed != null) {
      await removed.dispose();
    }
  }

  /// Disposes and removes all pooled players.
  Future<void> clear() async {
    final players = List<BetamaxPlayer>.from(_entries.values);
    _entries.clear();
    for (final player in players) {
      await player.dispose();
    }
  }

  Future<void> dispose() async {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    await clear();
  }
}
