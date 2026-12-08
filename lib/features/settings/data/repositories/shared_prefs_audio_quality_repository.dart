import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:musify_mu/core/audio/native_playback_session_bridge.dart';
import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';
import 'package:musify_mu/features/settings/domain/repositories/audio_quality_repository.dart';

/// Persists user audio quality settings in [SharedPreferences] and mirrors
/// every loaded/updated snapshot into native C++ `UserAudioQualityPolicy`.
class SharedPrefsAudioQualityRepository implements AudioQualityRepository {
  static const _kWifiKey = 'audio_quality_wifi_tier';
  static const _kCellularKey = 'audio_quality_cellular_tier';
  static const _kAutoAdjustKey = 'audio_quality_allow_auto_adjust';
  static const _kBgCompleteKey = 'audio_quality_bg_complete_active';

  final NativePlaybackSessionBridge? _sessionBridge;
  final Future<SharedPreferences> Function()? _prefsProvider;
  final _controller = StreamController<AudioQualitySettings>.broadcast();

  AudioQualitySettings _current = const AudioQualitySettings();
  bool _disposed = false;

  SharedPrefsAudioQualityRepository({
    NativePlaybackSessionBridge? sessionBridge,
    Future<SharedPreferences> Function()? prefsProvider,
  })  : _sessionBridge = sessionBridge,
        _prefsProvider = prefsProvider;

  @override
  AudioQualitySettings get current => _current;

  @override
  Stream<AudioQualitySettings> get stream => _controller.stream;

  Future<SharedPreferences> _prefs() {
    if (_prefsProvider case final provider?) {
      return provider();
    }
    return SharedPreferences.getInstance();
  }

  @override
  Future<AudioQualitySettings> load() async {
    final prefs = await _prefs();
    final loaded = AudioQualitySettings(
      wifiQuality: StreamQualityTier.fromNativeCode(prefs.getInt(_kWifiKey)),
      cellularQuality:
          StreamQualityTier.fromNativeCode(prefs.getInt(_kCellularKey)),
      allowAutoAdjust: prefs.getBool(_kAutoAdjustKey) ?? true,
      backgroundCompleteActiveTrack: prefs.getBool(_kBgCompleteKey) ?? true,
    );
    _current = loaded;
    _sessionBridge?.setAudioQualitySettings(loaded);
    if (!_disposed && !_controller.isClosed) {
      _controller.add(loaded);
    }
    return loaded;
  }

  @override
  Future<void> update(AudioQualitySettings settings) async {
    _current = settings;
    _sessionBridge?.setAudioQualitySettings(settings);
    if (!_disposed && !_controller.isClosed) {
      _controller.add(settings);
    }
    final prefs = await _prefs();
    await prefs.setInt(_kWifiKey, settings.wifiQuality.nativeCode);
    await prefs.setInt(_kCellularKey, settings.cellularQuality.nativeCode);
    await prefs.setBool(_kAutoAdjustKey, settings.allowAutoAdjust);
    await prefs.setBool(
      _kBgCompleteKey,
      settings.backgroundCompleteActiveTrack,
    );
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    await _controller.close();
  }
}
