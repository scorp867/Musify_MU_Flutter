import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../../domain/models/playable.dart';
import '../../domain/models/video_surface_priority.dart';
import 'video_surface_entry.dart';

/// Listener notified when registered surfaces change (`p199p.k3h1`).
abstract interface class VideoSurfaceManagerListener {
  void onSurfaceRegistered(VideoSurfaceEntry entry);

  void onSurfacesUpdated();

  void onSurfaceUnregistered(VideoSurfaceEntry entry);
}

/// Priority-sorted video surface arbitration registry mirroring `p199p.m3h1`.
///
/// Surfaces are ordered by `VideoSurfacePriority` (`high(2) > medium(1) > low(0)`),
/// with most-recently registered surfaces breaking equal-priority ties (`m3h1.java:42`).
/// Selection filters by `playablePredicate` and prefers `isSurfaceValid == true`,
/// falling back to the highest-priority matching surface if none are valid yet (`m3h1.java:86-102`).
final class VideoSurfaceManager {
  final List<VideoSurfaceEntry> _surfaces = <VideoSurfaceEntry>[];
  final LinkedHashSet<VideoSurfaceManagerListener> _listeners =
      LinkedHashSet<VideoSurfaceManagerListener>();
  final ValueNotifier<VideoSurfaceEntry?> _highestPrioritySurface =
      ValueNotifier<VideoSurfaceEntry?>(null);

  bool _isDisposed = false;

  /// Reactive listenable emitting the currently winning surface (ignoring playable predicates).
  ValueListenable<VideoSurfaceEntry?> get winningSurfaceListenable =>
      _highestPrioritySurface;

  /// Snapshot of all currently registered surfaces ordered from highest to lowest priority.
  List<VideoSurfaceEntry> get registeredSurfaces =>
      UnmodifiableListView<VideoSurfaceEntry>(_surfaces);

  bool get hasRegisteredSurfaces => _surfaces.isNotEmpty;

  void addListener(VideoSurfaceManagerListener listener) {
    if (_isDisposed) {
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(VideoSurfaceManagerListener listener) {
    _listeners.remove(listener);
  }

  /// Registers a surface entry (or updates an existing entry with the same `surfaceId`).
  void registerSurface(VideoSurfaceEntry entry) {
    if (_isDisposed) {
      return;
    }
    final existingIndex = _surfaces.indexWhere(
      (existing) => existing.surfaceId == entry.surfaceId,
    );
    if (existingIndex >= 0) {
      _surfaces.removeAt(existingIndex);
    }
    // Mirrors m3h1.java:42 — insert at head then stable-sort descending by priority.
    _surfaces.insert(0, entry);
    _sortSurfaces();
    _syncDefaultWinner();

    for (final listener in List<VideoSurfaceManagerListener>.from(_listeners)) {
      listener.onSurfaceRegistered(entry);
    }
  }

  /// Unregisters the surface identified by [surfaceId].
  void unregisterSurface(String surfaceId) {
    if (_isDisposed) {
      return;
    }
    final index = _surfaces.indexWhere((entry) => entry.surfaceId == surfaceId);
    if (index < 0) {
      return;
    }
    final removed = _surfaces.removeAt(index);
    _syncDefaultWinner();

    for (final listener in List<VideoSurfaceManagerListener>.from(_listeners)) {
      listener.onSurfaceUnregistered(removed);
    }
  }

  /// Updates surface validity (`SurfaceHolder.Callback` equivalent) and triggers re-arbitration.
  void updateSurfaceValidity(String surfaceId, {required bool isSurfaceValid}) {
    if (_isDisposed) {
      return;
    }
    final index = _surfaces.indexWhere((entry) => entry.surfaceId == surfaceId);
    if (index < 0) {
      return;
    }
    final current = _surfaces[index];
    if (current.isSurfaceValid == isSurfaceValid) {
      return;
    }
    _surfaces[index] = current.copyWith(isSurfaceValid: isSurfaceValid);
    _syncDefaultWinner();
    _notifyUpdated();
  }

  /// Updates surface priority and re-sorts the registry.
  void updateSurfacePriority(
    String surfaceId, {
    required VideoSurfacePriority priority,
  }) {
    if (_isDisposed) {
      return;
    }
    final index = _surfaces.indexWhere((entry) => entry.surfaceId == surfaceId);
    if (index < 0) {
      return;
    }
    final current = _surfaces[index];
    if (current.priority == priority) {
      return;
    }
    _surfaces[index] = current.copyWith(priority: priority);
    _sortSurfaces();
    _syncDefaultWinner();
    _notifyUpdated();
  }

  /// Updates a surface's [PlayablePredicate] and triggers re-arbitration.
  void updateSurfacePredicate(
    String surfaceId, {
    PlayablePredicate? playablePredicate,
  }) {
    if (_isDisposed) {
      return;
    }
    final index = _surfaces.indexWhere((entry) => entry.surfaceId == surfaceId);
    if (index < 0) {
      return;
    }
    _surfaces[index] = _surfaces[index].copyWith(
      playablePredicate: playablePredicate,
      clearPlayablePredicate: playablePredicate == null,
    );
    _syncDefaultWinner();
    _notifyUpdated();
  }

  /// Selects the winning surface for [playable] mirroring `m3h1.m61988b(sds0)`.
  VideoSurfaceEntry? selectWinningSurface(Playable? playable) {
    final eligible = <VideoSurfaceEntry>[];
    for (final entry in _surfaces) {
      if (entry.acceptsPlayable(playable)) {
        eligible.add(entry);
      }
    }
    if (eligible.isEmpty) {
      return null;
    }
    for (final entry in eligible) {
      if (entry.isSurfaceValid) {
        return entry;
      }
    }
    return eligible.first;
  }

  void dispose() {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    _surfaces.clear();
    _listeners.clear();
    _highestPrioritySurface.dispose();
  }

  void _sortSurfaces() {
    // Dart List.sort is not guaranteed stable for all lengths; use merge-like indexed sort
    // to preserve insertion recency order among equal-priority entries.
    final indexed = <(int, VideoSurfaceEntry)>[
      for (var i = 0; i < _surfaces.length; i++) (i, _surfaces[i]),
    ];
    indexed.sort((a, b) {
      final priorityCompare = b.$2.priority.level.compareTo(a.$2.priority.level);
      if (priorityCompare != 0) {
        return priorityCompare;
      }
      return a.$1.compareTo(b.$1);
    });
    _surfaces
      ..clear()
      ..addAll(indexed.map((pair) => pair.$2));
  }

  void _syncDefaultWinner() {
    _highestPrioritySurface.value = selectWinningSurface(null);
  }

  void _notifyUpdated() {
    for (final listener in List<VideoSurfaceManagerListener>.from(_listeners)) {
      listener.onSurfacesUpdated();
    }
  }
}
