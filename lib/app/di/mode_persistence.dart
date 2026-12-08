import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueListenable, ValueNotifier;
import 'package:shared_preferences/shared_preferences.dart';

/// Encapsulates reading/writing the online-vs-offline mode preference.
///
/// Registered in [setupInjection] so that presentation code never touches
/// [SharedPreferences] directly.
class ModePersistence {
  static const _kModeKey = 'app_mode_online';

  Future<bool?> loadMode() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_kModeKey);
  }

  Future<void> saveMode(bool isOnline) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kModeKey, isOnline);
  }
}

/// Shared reactive controller tracking which internal app mode is active
/// (`Online` vs `Offline`) so navigation drawers, headers, settings screens,
/// and native audio policies stay synchronized without polling.
class AppModeController extends ChangeNotifier {
  final ModePersistence _persistence;
  final ValueNotifier<bool> _isOnlineMode;
  final void Function(bool isOnlineMode)? _onModeChanged;

  AppModeController({
    required ModePersistence persistence,
    bool initialOnlineMode = false,
    void Function(bool isOnlineMode)? onModeChanged,
  })  : _persistence = persistence,
        _isOnlineMode = ValueNotifier<bool>(initialOnlineMode),
        _onModeChanged = onModeChanged;

  ValueListenable<bool> get listenable => _isOnlineMode;
  bool get isOnlineMode => _isOnlineMode.value;

  Future<bool?> hydrateFromStorage() async {
    final saved = await _persistence.loadMode();
    if (saved != null) {
      applyModeInMemory(saved);
    } else {
      _onModeChanged?.call(_isOnlineMode.value);
    }
    return saved;
  }

  void applyModeInMemory(bool isOnline) {
    final changed = _isOnlineMode.value != isOnline;
    if (changed) {
      _isOnlineMode.value = isOnline;
      notifyListeners();
    }
    _onModeChanged?.call(isOnline);
  }

  Future<void> setOnlineMode(bool isOnline) async {
    applyModeInMemory(isOnline);
    await _persistence.saveMode(isOnline);
  }

  @override
  void dispose() {
    _isOnlineMode.dispose();
    super.dispose();
  }
}
