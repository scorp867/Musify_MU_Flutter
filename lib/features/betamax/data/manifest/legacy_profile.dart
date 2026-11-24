import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import 'json_parsing_utils.dart';

/// Legacy combined audio/video profile DTO mirroring `p199p.u3v0` (`p3v0`).
@immutable
final class LegacyProfile extends Equatable {
  LegacyProfile({
    required this.id,
    required this.mimeType,
    required this.fileType,
    required this.maxBitrate,
    this.videoBitrate,
    this.videoCodec,
    this.videoResolution,
    this.videoWidth,
    this.videoHeight,
    this.audioBitrate,
    this.audioCodec,
    this.encryptionIndex,
    List<int>? encryptionIndices,
  }) : encryptionIndices = encryptionIndices == null
           ? null
           : UnmodifiableListView<int>(List<int>.from(encryptionIndices));

  factory LegacyProfile.fromJson(Map<String, Object?> json) {
    return LegacyProfile(
      id: JsonParsingUtils.requireInt(json, 'id'),
      videoBitrate: JsonParsingUtils.optionalInt(json, 'video_bitrate'),
      videoCodec: JsonParsingUtils.optionalString(json, 'video_codec'),
      videoResolution: JsonParsingUtils.optionalInt(json, 'video_resolution'),
      videoWidth: JsonParsingUtils.optionalInt(json, 'video_width'),
      videoHeight: JsonParsingUtils.optionalInt(json, 'video_height'),
      audioBitrate: JsonParsingUtils.optionalInt(json, 'audio_bitrate'),
      audioCodec: JsonParsingUtils.optionalString(json, 'audio_codec'),
      mimeType: JsonParsingUtils.requireString(json, 'mime_type'),
      fileType: JsonParsingUtils.requireString(json, 'file_type'),
      maxBitrate: JsonParsingUtils.requireInt(json, 'max_bitrate'),
      encryptionIndex: JsonParsingUtils.optionalInt(json, 'encryption_index'),
      encryptionIndices: JsonParsingUtils.optionalIntList(
        json,
        'encryption_indices',
      ),
    );
  }

  final int id;
  final int? videoBitrate;
  final String? videoCodec;
  final int? videoResolution;
  final int? videoWidth;
  final int? videoHeight;
  final int? audioBitrate;
  final String? audioCodec;
  final String mimeType;
  final String fileType;
  final int maxBitrate;
  final int? encryptionIndex;
  final List<int>? encryptionIndices;

  /// Effective encryption indices combining `encryption_indices` and legacy `encryption_index`.
  List<int> get effectiveEncryptionIndices {
    final indices = encryptionIndices;
    if (indices != null && indices.isNotEmpty) {
      return indices;
    }
    final single = encryptionIndex;
    if (single != null) {
      return <int>[single];
    }
    return const <int>[];
  }

  @override
  List<Object?> get props => <Object?>[
    id,
    videoBitrate,
    videoCodec,
    videoResolution,
    videoWidth,
    videoHeight,
    audioBitrate,
    audioCodec,
    mimeType,
    fileType,
    maxBitrate,
    encryptionIndex,
    encryptionIndices,
  ];
}
