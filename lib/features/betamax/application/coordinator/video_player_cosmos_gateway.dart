/// Bidirectional Cosmos gateway mirroring `p199p.tsg1` (`sp://videoplayer/v1`).
///
/// Implemented over native FFI (`MusifyFfiBindings`) in Wave 2 wiring and mocked in unit tests.
abstract interface class VideoPlayerCosmosGateway {
  /// Stream of raw UTF-8 JSON command strings received on `sp://videoplayer/v1/commands`.
  Stream<String> get commandJsonStream;

  /// Triggers the initial subscription handshake (`SUBSCRIBED` command).
  Future<void> subscribe();

  /// POST `sp://videoplayer/v1/state` (`tps0` 17-field JSON). Returns native status code (0 = OK).
  Future<int> postState(String json);

  /// POST `sp://videoplayer/v1/advance` (`lsg1` JSON). Returns native status code (0 = OK).
  Future<int> postAdvance(String json);

  /// POST `sp://videoplayer/v1/error` (`uns0` JSON). Returns native status code (0 = OK).
  Future<int> postError(String json);

  /// POST `sp://videoplayer/v1/event`. Returns native status code (0 = OK).
  Future<int> postEvent(String json);

  /// Updates native ContextPlayer mixed-video audio-only & network availability policy.
  Future<void> updateVideoPolicy({
    required bool mixedVideoEnabled,
    required bool videoNetworkAvailable,
  });

  /// Updates native video configuration (playback speed, subtitle language, closed captions).
  Future<void> updateVideoConfig({
    required double playbackSpeed,
    String? subtitleLang,
    required bool closedCaptions,
  });

  void dispose();
}
