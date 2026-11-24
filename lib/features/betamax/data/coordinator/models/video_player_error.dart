import 'dart:collection';
import 'dart:convert';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../../../domain/exceptions/betamax_error_code.dart';
import '../../../domain/exceptions/betamax_exception.dart';
import '../../../domain/models/playable.dart';
import '../../manifest/json_parsing_utils.dart';

/// Outgoing `sp://videoplayer/v1/error` payload mirroring `p199p.uns0` / `sns0`.
@immutable
final class VideoPlayerError extends Equatable {
  VideoPlayerError({
    required this.type,
    required Map<String, String> data,
  }) : data = UnmodifiableMapView<String, String>(
         Map<String, String>.from(data),
       );

  factory VideoPlayerError.fromJson(Map<String, Object?> json) {
    final type = JsonParsingUtils.requireString(json, 'type');
    final dataMap = JsonParsingUtils.optionalStringMap(json, 'data');
    if (dataMap == null) {
      throw const FormatException('Missing required Map field "data"');
    }
    return VideoPlayerError(type: type, data: dataMap);
  }

  final String type;
  final Map<String, String> data;

  Map<String, Object?> toJson() => <String, Object?>{
    'type': type,
    'data': Map<String, String>.from(data),
  };

  String toJsonString() => jsonEncode(toJson());

  @override
  List<Object?> get props => <Object?>[type, data];
}

/// Exact `p199p.ydl1.m94116k(BetamaxException, sds0)` mapper.
abstract final class VideoPlayerErrorMapper {
  static String mapErrorCodeToType(BetamaxErrorCode code) => switch (code) {
    BetamaxErrorCode.errorGeorestricted => 'video_georestricted',
    BetamaxErrorCode.errorUnsupportedPlatformVersion =>
      'video_unsupported_platform_version',
    BetamaxErrorCode.errorUnsupportedClientVersion =>
      'video_unsupported_client_version',
    BetamaxErrorCode.errorInOfflineMode => 'track_unavailable_offline',
    BetamaxErrorCode.errorManifestDeleted => 'video_manifest_deleted',
    BetamaxErrorCode.errorCountryRestricted => 'video_country_restricted',
    BetamaxErrorCode.errorUnavailable => 'video_unavailable',
    BetamaxErrorCode.errorCatalogueRestricted => 'video_catalogue_restricted',
    BetamaxErrorCode.errorPlaybackStuck => 'playback_stuck',
    BetamaxErrorCode.errorNetworkConnectionFailed ||
    BetamaxErrorCode.errorNetworkConnectionTimeout => 'timeout',
    BetamaxErrorCode.errorUnknown ||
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
    BetamaxErrorCode.errorVideoDecoderInitFailed => 'video_playback_error',
  };

  static VideoPlayerError fromException(
    BetamaxException exception,
    Playable playable,
  ) {
    final type = mapErrorCodeToType(exception.errorCode);
    final data = <String, String>{
      'track_uri': playable.resolvedTrackUri,
      'playback_id': ?playable.media.contextPlaybackId,
    };
    return VideoPlayerError(type: type, data: data);
  }
}
