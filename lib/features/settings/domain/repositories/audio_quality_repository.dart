import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';

/// Abstract storage and synchronization contract for user audio quality preferences.
abstract interface class AudioQualityRepository {
  AudioQualitySettings get current;
  Stream<AudioQualitySettings> get stream;

  Future<AudioQualitySettings> load();
  Future<void> update(AudioQualitySettings settings);
  Future<void> dispose();
}
