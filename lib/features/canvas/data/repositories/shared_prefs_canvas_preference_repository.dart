// SharedPreferences-backed implementation of Spotify `CanvasPreference`.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/repositories/canvas_preference_repository.dart';

/// Persists the `"canvas_enabled"` preference in [SharedPreferences]
/// with synchronous [ValueListenable] and broadcast [Stream] updates.
class SharedPrefsCanvasPreferenceRepository
    implements CanvasPreferenceRepository {
  SharedPrefsCanvasPreferenceRepository(
    SharedPreferences preferences, {
    String storageKey = CanvasPreferenceRepository.preferenceKey,
  }) : _preferences = preferences,
       _storageKey = storageKey,
       _enabledNotifier = ValueNotifier<bool>(
         _readInitialValue(preferences, storageKey),
       ),
       _enabledStreamController = StreamController<bool>.broadcast();

  final SharedPreferences _preferences;
  final String _storageKey;
  final ValueNotifier<bool> _enabledNotifier;
  final StreamController<bool> _enabledStreamController;
  bool _isDisposed = false;

  static bool _readInitialValue(
    SharedPreferences preferences,
    String storageKey,
  ) {
    final stored = preferences.getBool(storageKey);
    return switch (stored) {
      final value? => value,
      null => CanvasPreferenceRepository.defaultEnabled,
    };
  }

  @override
  bool get isCanvasEnabled => _enabledNotifier.value;

  @override
  ValueListenable<bool> get isCanvasEnabledListenable => _enabledNotifier;

  @override
  Stream<bool> get isCanvasEnabledStream => _enabledStreamController.stream;

  @override
  Future<void> setCanvasEnabled(bool enabled) async {
    if (_isDisposed) {
      throw StateError('SharedPrefsCanvasPreferenceRepository is disposed');
    }
    final persisted = await _preferences.setBool(_storageKey, enabled);
    if (!persisted) {
      throw StateError(
        'Failed to persist Canvas preference "$_storageKey" = $enabled',
      );
    }
    if (_isDisposed) {
      return;
    }
    if (_enabledNotifier.value != enabled) {
      _enabledNotifier.value = enabled;
      if (!_enabledStreamController.isClosed) {
        _enabledStreamController.add(enabled);
      }
    }
  }

  @override
  void dispose() {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    _enabledNotifier.dispose();
    unawaited(_enabledStreamController.close());
  }
}
