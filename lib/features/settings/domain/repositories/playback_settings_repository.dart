import 'package:musify_mu/features/settings/domain/entities/playback_settings.dart';

/// Storage contract for general playback, equalizer, and data-saver preferences.
abstract interface class PlaybackSettingsRepository {
  PlaybackSettings get current;
  Stream<PlaybackSettings> get stream;

  Future<PlaybackSettings> load();
  Future<void> update(PlaybackSettings settings);
  Future<void> dispose();
}
