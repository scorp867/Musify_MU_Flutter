/// Exact 1:1 replica of Spotify's `p199p.oky` Betamax error code enum.
enum BetamaxErrorCode {
  errorUnknown(0, 'ERROR_UNKNOWN'),
  errorGeorestricted(1, 'ERROR_GEORESTRICTED'),
  errorUnsupportedPlatformVersion(2, 'ERROR_UNSUPPORTED_PLATFORM_VERSION'),
  errorUnsupportedClientVersion(3, 'ERROR_UNSUPPORTED_CLIENT_VERSION'),
  errorInOfflineMode(4, 'ERROR_IN_OFFLINE_MODE'),
  errorManifestDeleted(5, 'ERROR_MANIFEST_DELETED'),
  errorCountryRestricted(6, 'ERROR_COUNTRY_RESTRICTED'),
  errorUnavailable(7, 'ERROR_UNAVAILABLE'),
  errorCatalogueRestricted(8, 'ERROR_CATALOGUE_RESTRICTED'),
  errorPlaybackStuck(11, 'ERROR_PLAYBACK_STUCK'),
  errorRoyaltyMediaUnsupported(12, 'ERROR_ROYALTY_MEDIA_UNSUPPORTED'),
  errorAudioOnlyNotAllowed(13, 'ERROR_AUDIO_ONLY_NOT_ALLOWED'),
  errorDrmUnsupportedOsVersion(14, 'ERROR_DRM_UNSUPPORTED_OS_VERSION'),
  errorDrmUnsupportedScheme(15, 'ERROR_DRM_UNSUPPORTED_SCHEME'),
  errorDrmNoLicenseServer(16, 'ERROR_DRM_NO_LICENSE_SERVER'),
  errorNetworkConnectionFailed(18, 'ERROR_NETWORK_CONNECTION_FAILED'),
  errorGone(19, 'ERROR_GONE'),
  errorNetworkConnectionTimeout(20, 'ERROR_NETWORK_CONNECTION_TIMEOUT'),
  errorPlaybackKilled(21, 'ERROR_PLAYBACK_KILLED'),
  errorInvalidTranscoderClipRange(22, 'ERROR_INVALID_TRANSCODER_CLIP_RANGE'),
  errorInvalidTranscoderSourceUrl(24, 'ERROR_INVALID_TRANSCODER_SOURCE_URL'),
  errorTranscoderDrmCheck(26, 'ERROR_TRANSCODER_DRM_CHECK'),
  errorTranscoderBatchFailed(27, 'ERROR_TRANSCODER_BATCH_FAILED'),
  errorVideoDecoderFailed(28, 'ERROR_VIDEO_DECODER_FAILED'),
  errorVideoSurfaceDetachTimeout(29, 'ERROR_VIDEO_SURFACE_DETACH_TIMEOUT'),
  errorVideoCodecIllegalState(30, 'ERROR_VIDEO_CODEC_ILLEGAL_STATE'),
  errorVideoDecoderInitFailed(31, 'ERROR_VIDEO_DECODER_INIT_FAILED');

  const BetamaxErrorCode(this.code, this.wireName);

  /// Exact byte/int error code from Spotify `p199p.oky.f174424a`.
  final int code;

  /// Exact enum identifier used in QoS/telemetry error events.
  final String wireName;

  /// Whether this error represents a network/connectivity failure.
  bool get isNetworkFailure => switch (this) {
    BetamaxErrorCode.errorNetworkConnectionFailed ||
    BetamaxErrorCode.errorNetworkConnectionTimeout => true,
    BetamaxErrorCode.errorUnknown ||
    BetamaxErrorCode.errorGeorestricted ||
    BetamaxErrorCode.errorUnsupportedPlatformVersion ||
    BetamaxErrorCode.errorUnsupportedClientVersion ||
    BetamaxErrorCode.errorInOfflineMode ||
    BetamaxErrorCode.errorManifestDeleted ||
    BetamaxErrorCode.errorCountryRestricted ||
    BetamaxErrorCode.errorUnavailable ||
    BetamaxErrorCode.errorCatalogueRestricted ||
    BetamaxErrorCode.errorPlaybackStuck ||
    BetamaxErrorCode.errorRoyaltyMediaUnsupported ||
    BetamaxErrorCode.errorAudioOnlyNotAllowed ||
    BetamaxErrorCode.errorDrmUnsupportedOsVersion ||
    BetamaxErrorCode.errorDrmUnsupportedScheme ||
    BetamaxErrorCode.errorDrmNoLicenseServer ||
    BetamaxErrorCode.errorGone ||
    BetamaxErrorCode.errorPlaybackKilled ||
    BetamaxErrorCode.errorInvalidTranscoderClipRange ||
    BetamaxErrorCode.errorInvalidTranscoderSourceUrl ||
    BetamaxErrorCode.errorTranscoderDrmCheck ||
    BetamaxErrorCode.errorTranscoderBatchFailed ||
    BetamaxErrorCode.errorVideoDecoderFailed ||
    BetamaxErrorCode.errorVideoSurfaceDetachTimeout ||
    BetamaxErrorCode.errorVideoCodecIllegalState ||
    BetamaxErrorCode.errorVideoDecoderInitFailed => false,
  };

  /// Parses an integer error code into a [BetamaxErrorCode].
  ///
  /// Throws [FormatException] when [code] is not one of the 27 defined codes.
  static BetamaxErrorCode fromCode(int code) {
    final parsed = tryFromCode(code);
    if (parsed == null) {
      throw FormatException('Unknown BetamaxErrorCode integer value: $code');
    }
    return parsed;
  }

  /// Parses an integer error code or returns `null` if unrecognized.
  static BetamaxErrorCode? tryFromCode(int code) {
    for (final value in BetamaxErrorCode.values) {
      if (value.code == code) {
        return value;
      }
    }
    return null;
  }
}
