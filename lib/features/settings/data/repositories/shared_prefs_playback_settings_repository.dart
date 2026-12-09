import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:musify_mu/features/settings/domain/entities/playback_settings.dart';
import 'package:musify_mu/features/settings/domain/repositories/playback_settings_repository.dart';

/// Persists [PlaybackSettings] in [SharedPreferences].
class SharedPrefsPlaybackSettingsRepository
    implements PlaybackSettingsRepository {
  static const _kGaplessKey = 'playback_gapless_enabled';
  static const _kCrossfadeKey = 'playback_crossfade_seconds';
  static const _kAutomixKey = 'playback_automix_enabled';
  static const _kMonoAudioKey = 'playback_mono_audio_enabled';
  static const _kNormalizationEnabledKey = 'playback_volume_norm_enabled';
  static const _kNormalizationLevelKey = 'playback_volume_norm_level';
  static const _kAutoplayKey = 'playback_autoplay_enabled';
  static const _kDataSaverKey = 'online_data_saver_enabled';
  static const _kEqEnabledKey = 'playback_eq_enabled';
  static const _kEqPresetKey = 'playback_eq_preset';
  static const _kEqBandsKey = 'playback_eq_bands_db';

  final Future<SharedPreferences> Function()? _prefsProvider;
  final _controller = StreamController<PlaybackSettings>.broadcast();

  PlaybackSettings _current = const PlaybackSettings.defaults();
  bool _disposed = false;

  SharedPrefsPlaybackSettingsRepository({
    Future<SharedPreferences> Function()? prefsProvider,
  }) : _prefsProvider = prefsProvider;

  @override
  PlaybackSettings get current => _current;

  @override
  Stream<PlaybackSettings> get stream => _controller.stream;

  Future<SharedPreferences> _prefs() {
    if (_prefsProvider case final provider?) {
      return provider();
    }
    return SharedPreferences.getInstance();
  }

  static int _parseCrossfade(int? raw) {
    if (raw == null) return 0;
    if (raw < PlaybackSettings.minCrossfadeSeconds ||
        raw > PlaybackSettings.maxCrossfadeSeconds) {
      throw FormatException(
        'Persisted crossfade seconds out of range [0..12]: $raw',
      );
    }
    return raw;
  }

  static VolumeNormalizationLevel _parseNormalizationLevel(String? raw) {
    if (raw == null) return VolumeNormalizationLevel.normal;
    return VolumeNormalizationLevel.fromWireValue(raw);
  }

  static EqualizerPreset _parseEqualizerPreset(String? raw) {
    if (raw == null) return EqualizerPreset.flat;
    return EqualizerPreset.fromWireValue(raw);
  }

  static List<double> _parseEqualizerBands(String? raw) {
    if (raw == null) {
      return PlaybackSettings.defaultEqualizerBandsDb;
    }
    final decoded = jsonDecode(raw);
    if (decoded is! List) {
      throw const FormatException(
        'Persisted equalizer bands must decode to a JSON array',
      );
    }
    if (decoded.length != PlaybackSettings.equalizerBandCount) {
      throw FormatException(
        'Expected ${PlaybackSettings.equalizerBandCount} persisted equalizer '
        'bands, got ${decoded.length}',
      );
    }
    final parsed = List<double>.filled(
      PlaybackSettings.equalizerBandCount,
      0.0,
      growable: false,
    );
    for (int i = 0; i < decoded.length; i++) {
      final item = decoded[i];
      if (item is! num) {
        throw FormatException(
          'Equalizer band $i must be numeric, got ${item.runtimeType}',
        );
      }
      final val = item.toDouble();
      if (!val.isFinite ||
          val < PlaybackSettings.minEqualizerDb ||
          val > PlaybackSettings.maxEqualizerDb) {
        throw FormatException(
          'Persisted equalizer band $i ($val dB) out of range '
          '[${PlaybackSettings.minEqualizerDb}, ${PlaybackSettings.maxEqualizerDb}]',
        );
      }
      parsed[i] = val;
    }
    return parsed;
  }

  @override
  Future<PlaybackSettings> load() async {
    final prefs = await _prefs();
    final loaded = PlaybackSettings(
      gaplessPlayback: switch (prefs.getBool(_kGaplessKey)) {
        final value? => value,
        null => true,
      },
      crossfadeSeconds: _parseCrossfade(prefs.getInt(_kCrossfadeKey)),
      automix: switch (prefs.getBool(_kAutomixKey)) {
        final value? => value,
        null => true,
      },
      monoAudio: switch (prefs.getBool(_kMonoAudioKey)) {
        final value? => value,
        null => false,
      },
      volumeNormalization: switch (prefs.getBool(_kNormalizationEnabledKey)) {
        final value? => value,
        null => true,
      },
      normalizationLevel: _parseNormalizationLevel(
        prefs.getString(_kNormalizationLevelKey),
      ),
      autoplay: switch (prefs.getBool(_kAutoplayKey)) {
        final value? => value,
        null => true,
      },
      dataSaver: switch (prefs.getBool(_kDataSaverKey)) {
        final value? => value,
        null => false,
      },
      equalizerEnabled: switch (prefs.getBool(_kEqEnabledKey)) {
        final value? => value,
        null => false,
      },
      equalizerPreset: _parseEqualizerPreset(prefs.getString(_kEqPresetKey)),
      equalizerBandsDb: _parseEqualizerBands(prefs.getString(_kEqBandsKey)),
    );
    _current = loaded;
    if (!_disposed && !_controller.isClosed) {
      _controller.add(loaded);
    }
    return loaded;
  }

  @override
  Future<void> update(PlaybackSettings settings) async {
    _current = settings;
    if (!_disposed && !_controller.isClosed) {
      _controller.add(settings);
    }
    final prefs = await _prefs();
    await prefs.setBool(_kGaplessKey, settings.gaplessPlayback);
    await prefs.setInt(_kCrossfadeKey, settings.crossfadeSeconds);
    await prefs.setBool(_kAutomixKey, settings.automix);
    await prefs.setBool(_kMonoAudioKey, settings.monoAudio);
    await prefs.setBool(
      _kNormalizationEnabledKey,
      settings.volumeNormalization,
    );
    await prefs.setString(
      _kNormalizationLevelKey,
      settings.normalizationLevel.wireValue,
    );
    await prefs.setBool(_kAutoplayKey, settings.autoplay);
    await prefs.setBool(_kDataSaverKey, settings.dataSaver);
    await prefs.setBool(_kEqEnabledKey, settings.equalizerEnabled);
    await prefs.setString(_kEqPresetKey, settings.equalizerPreset.wireValue);
    await prefs.setString(_kEqBandsKey, jsonEncode(settings.equalizerBandsDb));
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    await _controller.close();
  }
}
