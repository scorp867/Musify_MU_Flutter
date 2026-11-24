// 1:1 domain repository contract for Spotify `CanvasPreference` user toggle
// (`com/spotify/canvas/settings/canvas/impl/events/proto/CanvasPreference.java`).

import 'package:flutter/foundation.dart';

/// Persists and observes the user's Canvas playback preference.
abstract interface class CanvasPreferenceRepository {
  /// Persistence key for the Canvas toggle (`"canvas_enabled"`).
  static const String preferenceKey = 'canvas_enabled';

  /// Default Spotify Canvas setting (`true`).
  static const bool defaultEnabled = true;

  /// Current synchronous value of whether Canvas is enabled.
  bool get isCanvasEnabled;

  /// Reactive listenable emitting whenever Canvas enablement changes.
  ValueListenable<bool> get isCanvasEnabledListenable;

  /// Broadcast stream emitting whenever Canvas enablement changes.
  Stream<bool> get isCanvasEnabledStream;

  /// Persists [enabled] and notifies listeners.
  Future<void> setCanvasEnabled(bool enabled);

  /// Releases stream and notifier resources owned by this repository.
  void dispose();
}
