import 'dart:convert';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../../manifest/json_parsing_utils.dart';

/// Primary advancement reason mirroring `p199p.pky0` (`qgx0` case 14).
enum AdvancePrimaryReason {
  finished('finished'),
  unplayable('unplayable');

  const AdvancePrimaryReason(this.wireValue);

  final String wireValue;

  static AdvancePrimaryReason fromWireValue(String value) {
    for (final reason in AdvancePrimaryReason.values) {
      if (reason.wireValue == value) {
        return reason;
      }
    }
    throw FormatException('Unknown AdvancePrimaryReason: "$value"');
  }
}

/// Exact 13 Spotify unplayable reason literals mirroring `p199p.koe1` (`ytd1.java:160-200`).
enum UnplayableReason {
  notAvailable('not_available'),
  notAvailableOffline('not_available_offline'),
  notAvailableInCurrentRegion('not_available_in_current_region'),

  /// Exact Spotify literal typo verified in `ytd1.java:179`.
  notAvailableInNonPremium('nt_available_in_non_premium'),
  notAvailableByArtistBan('not_available_by_artist_ban'),
  localFileNotFound('local_file_not_found'),
  localFileBadFormat('local_file_bad_format'),
  localFileDrmProtected('local_file_drm_protected'),
  userStreamingDisallowed('user_streaming_disallowed'),
  userCappingReached('user_capping_reached'),
  appInBackground('background'),
  driverDistracted('driver_distracted'),
  missingManifestId('missing_manifest_id');

  const UnplayableReason(this.wireValue);

  final String wireValue;

  static UnplayableReason fromWireValue(String value) {
    for (final reason in UnplayableReason.values) {
      if (reason.wireValue == value) {
        return reason;
      }
    }
    throw FormatException('Unknown UnplayableReason: "$value"');
  }
}

/// Outgoing `sp://videoplayer/v1/advance` payload mirroring `p199p.lsg1` / `jsg1`.
@immutable
final class VideoPlayerAdvanceReason extends Equatable {
  const VideoPlayerAdvanceReason({
    required this.reason,
    this.unplayableReason,
    this.playbackId,
    this.stopPositionMs,
  });

  /// Mirrors `vem.f251287a`: unplayable due to app being backgrounded.
  static const VideoPlayerAdvanceReason backgroundUnplayable =
      VideoPlayerAdvanceReason(
        reason: AdvancePrimaryReason.unplayable,
        unplayableReason: UnplayableReason.appInBackground,
      );

  factory VideoPlayerAdvanceReason.finished({
    String? playbackId,
    int? stopPositionMs,
  }) {
    return VideoPlayerAdvanceReason(
      reason: AdvancePrimaryReason.finished,
      playbackId: playbackId,
      stopPositionMs: stopPositionMs,
    );
  }

  factory VideoPlayerAdvanceReason.unplayable({
    required UnplayableReason unplayableReason,
    String? playbackId,
    int? stopPositionMs,
  }) {
    return VideoPlayerAdvanceReason(
      reason: AdvancePrimaryReason.unplayable,
      unplayableReason: unplayableReason,
      playbackId: playbackId,
      stopPositionMs: stopPositionMs,
    );
  }

  factory VideoPlayerAdvanceReason.fromJson(Map<String, Object?> json) {
    final rawReason = JsonParsingUtils.requireString(json, 'reason');
    final rawUnplayable = JsonParsingUtils.optionalString(
      json,
      'unplayable_reason',
    );
    return VideoPlayerAdvanceReason(
      reason: AdvancePrimaryReason.fromWireValue(rawReason),
      unplayableReason: rawUnplayable == null
          ? null
          : UnplayableReason.fromWireValue(rawUnplayable),
      playbackId: JsonParsingUtils.optionalString(json, 'playback_id'),
      stopPositionMs: JsonParsingUtils.optionalInt(json, 'stop_position'),
    );
  }

  final AdvancePrimaryReason reason;
  final UnplayableReason? unplayableReason;
  final String? playbackId;
  final int? stopPositionMs;

  Map<String, Object?> toJson() => <String, Object?>{
    'reason': reason.wireValue,
    'unplayable_reason': unplayableReason?.wireValue,
    'playback_id': playbackId,
    'stop_position': stopPositionMs,
  };

  String toJsonString() => jsonEncode(toJson());

  @override
  List<Object?> get props => <Object?>[
    reason,
    unplayableReason,
    playbackId,
    stopPositionMs,
  ];
}
