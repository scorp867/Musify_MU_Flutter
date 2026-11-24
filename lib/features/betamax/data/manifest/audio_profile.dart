import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import 'json_parsing_utils.dart';

/// Manifest audio profile DTO mirroring `p199p.el7` (`cl7`).
@immutable
final class AudioProfile extends Equatable {
  AudioProfile({
    required this.id,
    required this.bitrate,
    required this.codec,
    required this.mimeType,
    required this.fileType,
    required this.maxBitrate,
    this.keyId,
    List<int>? encryptionIndices,
    this.language,
    this.originalLanguage,
  }) : encryptionIndices = encryptionIndices == null
           ? null
           : UnmodifiableListView<int>(List<int>.from(encryptionIndices));

  factory AudioProfile.fromJson(Map<String, Object?> json) {
    return AudioProfile(
      id: JsonParsingUtils.requireInt(json, 'id'),
      bitrate: JsonParsingUtils.requireInt(json, 'bitrate'),
      codec: JsonParsingUtils.requireString(json, 'codec'),
      mimeType: JsonParsingUtils.requireString(json, 'mime_type'),
      keyId: JsonParsingUtils.optionalString(json, 'key_id'),
      fileType: JsonParsingUtils.requireString(json, 'file_type'),
      maxBitrate: JsonParsingUtils.requireInt(json, 'max_bitrate'),
      encryptionIndices: JsonParsingUtils.optionalIntList(
        json,
        'encryption_indices',
      ),
      language: JsonParsingUtils.optionalString(json, 'language'),
      originalLanguage: JsonParsingUtils.optionalBool(
        json,
        'original_language',
      ),
    );
  }

  final int id;
  final int bitrate;
  final String codec;
  final String mimeType;
  final String? keyId;
  final String fileType;
  final int maxBitrate;
  final List<int>? encryptionIndices;
  final String? language;
  final bool? originalLanguage;

  @override
  List<Object?> get props => <Object?>[
    id,
    bitrate,
    codec,
    mimeType,
    keyId,
    fileType,
    maxBitrate,
    encryptionIndices,
    language,
    originalLanguage,
  ];
}
