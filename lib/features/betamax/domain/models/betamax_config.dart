import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Complete Betamax configuration bag mirroring `p199p.h3a` / `p199p.tzz0` / `p199p.b6f0` / `p199p.iya0`.
@immutable
final class BetamaxConfig extends Equatable {
  const BetamaxConfig({
    this.spClientBaseUrl = defaultSpClientBaseUrl,
    this.manifestUrlTemplate = defaultManifestUrlTemplate,
    this.hlsSneaktablesUrlTemplate = defaultHlsSneaktablesUrlTemplate,
    this.widevineAudioLicenseUrl = defaultWidevineAudioLicenseUrl,
    this.widevineVideoLicenseUrl = defaultWidevineVideoLicenseUrl,
    this.minBufferMs = defaultMinBufferMs,
    this.maxBufferMs = defaultMaxBufferMs,
    this.bufferForPlaybackMs = defaultBufferForPlaybackMs,
    this.bufferForPlaybackAfterRebufferMs =
        defaultBufferForPlaybackAfterRebufferMs,
    this.audioOnlyMinBufferMs = defaultAudioOnlyMinBufferMs,
    this.audioOnlyMaxBufferMs = defaultAudioOnlyMaxBufferMs,
    this.targetBufferBytes = defaultTargetBufferBytes,
    this.initialBitrateBps = defaultInitialBitrateBps,
    this.allowedVideoJoiningTimeMs = defaultAllowedVideoJoiningTimeMs,
    this.detachSurfaceTimeoutMs = defaultDetachSurfaceTimeoutMs,
    this.releaseTimeoutMs = defaultReleaseTimeoutMs,
    this.maxDroppedFramesToNotify = defaultMaxDroppedFramesToNotify,
    this.throbberDelayMs = defaultThrobberDelayMs,
    this.qosHeartbeatIntervalMs = defaultQosHeartbeatIntervalMs,
    this.seekFrameDebounceMs = defaultSeekFrameDebounceMs,
    this.maxLiveRetries = defaultMaxLiveRetries,
    this.inlineManifestTargetBitrateBps = defaultInlineManifestTargetBitrateBps,
    this.manifestRequestTimeoutMs = defaultManifestRequestTimeoutMs,
    this.forceWidevineL3 = true,
  });

  static const String defaultSpClientBaseUrl = 'https://spclient.wg.spotify.com';

  /// `b6f0.f22238b` from `tzz0.java:61`.
  static const String defaultManifestUrlTemplate =
      'https://spclient.wg.spotify.com/manifests/v9/{type}/sources/{source_id}/options/gzip+no_h264_high+supports_drm';

  /// `b6f0.f22237a` from `tzz0.java:61`.
  static const String defaultHlsSneaktablesUrlTemplate =
      'https://spclient.wg.spotify.com/sneaktables/v2/hls/1/{audio_id}/master.m3u8';

  /// `iya0.f110004a` from `tzz0.java:62`.
  static const String defaultWidevineAudioLicenseUrl =
      'https://spclient.wg.spotify.com/widevine-license/v1/audio/license';

  /// `iya0.f110005b` from `tzz0.java:62`.
  static const String defaultWidevineVideoLicenseUrl =
      'https://spclient.wg.spotify.com/widevine-license/v1/video/license';

  /// Verified `tzz0.java:69` / `yp81` / `gn81` defaults.
  static const int defaultMinBufferMs = 5000;
  static const int defaultMaxBufferMs = 20000;
  static const int defaultBufferForPlaybackMs = 1500;
  static const int defaultBufferForPlaybackAfterRebufferMs = 2000;
  static const int defaultAudioOnlyMinBufferMs = 420000;
  static const int defaultAudioOnlyMaxBufferMs = 900000;
  static const int defaultTargetBufferBytes = 13107200;
  static const int defaultInitialBitrateBps = 1000000;
  static const int defaultAllowedVideoJoiningTimeMs = 5000;
  static const int defaultDetachSurfaceTimeoutMs = 2000;
  static const int defaultReleaseTimeoutMs = 500;
  static const int defaultMaxDroppedFramesToNotify = 50;
  static const int defaultThrobberDelayMs = 800;
  static const int defaultQosHeartbeatIntervalMs = 5000;
  static const int defaultSeekFrameDebounceMs = 50;
  static const int defaultMaxLiveRetries = 5;
  static const int defaultInlineManifestTargetBitrateBps = 640000;
  static const int defaultManifestRequestTimeoutMs = 15000;

  static const String spotifyVideoSchemePrefix = 'spotify-video://';

  final String spClientBaseUrl;
  final String manifestUrlTemplate;
  final String hlsSneaktablesUrlTemplate;
  final String widevineAudioLicenseUrl;
  final String widevineVideoLicenseUrl;
  final int minBufferMs;
  final int maxBufferMs;
  final int bufferForPlaybackMs;
  final int bufferForPlaybackAfterRebufferMs;
  final int audioOnlyMinBufferMs;
  final int audioOnlyMaxBufferMs;
  final int targetBufferBytes;
  final int initialBitrateBps;
  final int allowedVideoJoiningTimeMs;
  final int detachSurfaceTimeoutMs;
  final int releaseTimeoutMs;
  final int maxDroppedFramesToNotify;
  final int throbberDelayMs;
  final int qosHeartbeatIntervalMs;
  final int seekFrameDebounceMs;
  final int maxLiveRetries;
  final int inlineManifestTargetBitrateBps;
  final int manifestRequestTimeoutMs;
  final bool forceWidevineL3;

  /// Formats [manifestUrlTemplate] substituting `{type}` and `{source_id}` (`fs81.m45066d`).
  Uri buildManifestUri(String sourceId, {String type = 'json'}) {
    final normalizedSourceId = sourceId.startsWith(spotifyVideoSchemePrefix)
        ? sourceId.substring(spotifyVideoSchemePrefix.length)
        : sourceId;
    if (normalizedSourceId.isEmpty) {
      throw ArgumentError.value(
        sourceId,
        'sourceId',
        'Manifest sourceId must not be empty',
      );
    }
    final formatted = manifestUrlTemplate
        .replaceAll('{type}', Uri.encodeComponent(type))
        .replaceAll('{source_id}', Uri.encodeComponent(normalizedSourceId));
    return Uri.parse(formatted);
  }

  /// Formats [hlsSneaktablesUrlTemplate] substituting `{audio_id}`.
  Uri buildHlsSneaktablesUri(String audioId) {
    if (audioId.isEmpty) {
      throw ArgumentError.value(
        audioId,
        'audioId',
        'audioId must not be empty',
      );
    }
    final formatted = hlsSneaktablesUrlTemplate.replaceAll(
      '{audio_id}',
      Uri.encodeComponent(audioId),
    );
    return Uri.parse(formatted);
  }

  @override
  List<Object?> get props => <Object?>[
    spClientBaseUrl,
    manifestUrlTemplate,
    hlsSneaktablesUrlTemplate,
    widevineAudioLicenseUrl,
    widevineVideoLicenseUrl,
    minBufferMs,
    maxBufferMs,
    bufferForPlaybackMs,
    bufferForPlaybackAfterRebufferMs,
    audioOnlyMinBufferMs,
    audioOnlyMaxBufferMs,
    targetBufferBytes,
    initialBitrateBps,
    allowedVideoJoiningTimeMs,
    detachSurfaceTimeoutMs,
    releaseTimeoutMs,
    maxDroppedFramesToNotify,
    throbberDelayMs,
    qosHeartbeatIntervalMs,
    seekFrameDebounceMs,
    maxLiveRetries,
    inlineManifestTargetBitrateBps,
    manifestRequestTimeoutMs,
    forceWidevineL3,
  ];
}
