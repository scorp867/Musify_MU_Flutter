import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import 'json_parsing_utils.dart';

/// Manifest video profile DTO mirroring `p199p.swg1` (`qwg1`).
@immutable
final class VideoProfile extends Equatable {
  VideoProfile({
    required this.id,
    required this.bitrate,
    required this.codec,
    required this.resolution,
    required this.width,
    required this.height,
    required this.mimeType,
    required this.fileType,
    required this.maxBitrate,
    this.keyId,
    List<int>? encryptionIndices,
  }) : encryptionIndices = encryptionIndices == null
           ? null
           : UnmodifiableListView<int>(List<int>.from(encryptionIndices));

  factory VideoProfile.fromJson(Map<String, Object?> json) {
    return VideoProfile(
      id: JsonParsingUtils.requireInt(json, 'id'),
      bitrate: JsonParsingUtils.requireInt(json, 'bitrate'),
      codec: JsonParsingUtils.requireString(json, 'codec'),
      resolution: JsonParsingUtils.requireInt(json, 'resolution'),
      width: JsonParsingUtils.requireInt(json, 'width'),
      height: JsonParsingUtils.requireInt(json, 'height'),
      mimeType: JsonParsingUtils.requireString(json, 'mime_type'),
      keyId: JsonParsingUtils.optionalString(json, 'key_id'),
      fileType: JsonParsingUtils.requireString(json, 'file_type'),
      maxBitrate: JsonParsingUtils.requireInt(json, 'max_bitrate'),
      encryptionIndices: JsonParsingUtils.optionalIntList(
        json,
        'encryption_indices',
      ),
    );
  }

  final int id;
  final int bitrate;
  final String codec;
  final int resolution;
  final int width;
  final int height;
  final String mimeType;
  final String? keyId;
  final String fileType;
  final int maxBitrate;
  final List<int>? encryptionIndices;

  @override
  List<Object?> get props => <Object?>[
    id,
    bitrate,
    codec,
    resolution,
    width,
    height,
    mimeType,
    keyId,
    fileType,
    maxBitrate,
    encryptionIndices,
  ];
}
