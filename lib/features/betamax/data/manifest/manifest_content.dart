import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import 'audio_profile.dart';
import 'encryption_info.dart';
import 'json_parsing_utils.dart';
import 'legacy_profile.dart';
import 'video_profile.dart';

/// Measured loudness metadata mirroring `p199p.n2g0` / `o2g0`.
@immutable
final class MeasuredLoudness extends Equatable {
  const MeasuredLoudness({
    required this.loudness,
    this.truePeak = 0.0,
    this.maxMomentaryLoudness = 0.0,
  });

  factory MeasuredLoudness.fromJson(Object raw) {
    if (raw is num) {
      return MeasuredLoudness(loudness: raw.toDouble());
    }
    final map = JsonParsingUtils.requireMap(raw, 'original_loudness');
    return MeasuredLoudness(
      loudness: _parseLoudnessValue(map['loudness'], 'loudness'),
      truePeak: _parseLoudnessValue(map['true_peak'], 'true_peak'),
      maxMomentaryLoudness: _parseLoudnessValue(
        map['max_momentary_loudness'],
        'max_momentary_loudness',
      ),
    );
  }

  static double _parseLoudnessValue(Object? raw, String field) {
    if (raw == null) {
      return 0.0;
    }
    if (raw is num) {
      return raw.isNaN ? 0.0 : raw.toDouble();
    }
    if (raw is String) {
      if (raw == 'Infinity') {
        return double.maxFinite;
      }
      if (raw == '-Infinity') {
        return -double.maxFinite;
      }
      final parsed = double.tryParse(raw);
      if (parsed == null) {
        throw FormatException('Invalid loudness value "$raw" for "$field"');
      }
      return parsed.isNaN ? 0.0 : parsed;
    }
    throw FormatException(
      'Expected num or String for "$field", got ${raw.runtimeType}',
    );
  }

  final double loudness;
  final double truePeak;
  final double maxMomentaryLoudness;

  @override
  List<Object?> get props => <Object?>[loudness, truePeak, maxMomentaryLoudness];
}

/// Manifest content period DTO mirroring `p199p.bvk` (`utk`).
@immutable
final class ManifestContent extends Equatable {
  ManifestContent({
    required this.segmentLength,
    required this.startTimeMillis,
    required this.endTimeMillis,
    List<LegacyProfile> profiles = const <LegacyProfile>[],
    List<VideoProfile> videoProfiles = const <VideoProfile>[],
    List<AudioProfile> audioProfiles = const <AudioProfile>[],
    List<EncryptionInfo> encryptionInfos = const <EncryptionInfo>[],
    this.volumeGainApplied,
    this.originalLoudness,
  }) : profiles = UnmodifiableListView<LegacyProfile>(
         List<LegacyProfile>.from(profiles),
       ),
       videoProfiles = UnmodifiableListView<VideoProfile>(
         List<VideoProfile>.from(videoProfiles),
       ),
       audioProfiles = UnmodifiableListView<AudioProfile>(
         List<AudioProfile>.from(audioProfiles),
       ),
       encryptionInfos = UnmodifiableListView<EncryptionInfo>(
         List<EncryptionInfo>.from(encryptionInfos),
       );

  factory ManifestContent.fromJson(Map<String, Object?> json) {
    final segmentLength = JsonParsingUtils.requireInt(json, 'segment_length');
    final startTimeMillis = JsonParsingUtils.requireInt(
      json,
      'start_time_millis',
    );
    final endTimeMillis = JsonParsingUtils.requireInt(json, 'end_time_millis');

    final rawLegacy = JsonParsingUtils.optionalList(json, 'profiles');
    final legacyProfiles = <LegacyProfile>[];
    if (rawLegacy != null) {
      for (var i = 0; i < rawLegacy.length; i++) {
        legacyProfiles.add(
          LegacyProfile.fromJson(
            JsonParsingUtils.requireMap(rawLegacy[i], 'profiles[$i]'),
          ),
        );
      }
    }

    final rawVideo = JsonParsingUtils.optionalList(json, 'video_profiles');
    final videoProfiles = <VideoProfile>[];
    if (rawVideo != null) {
      for (var i = 0; i < rawVideo.length; i++) {
        videoProfiles.add(
          VideoProfile.fromJson(
            JsonParsingUtils.requireMap(rawVideo[i], 'video_profiles[$i]'),
          ),
        );
      }
    }

    final rawAudio = JsonParsingUtils.optionalList(json, 'audio_profiles');
    final audioProfiles = <AudioProfile>[];
    if (rawAudio != null) {
      for (var i = 0; i < rawAudio.length; i++) {
        audioProfiles.add(
          AudioProfile.fromJson(
            JsonParsingUtils.requireMap(rawAudio[i], 'audio_profiles[$i]'),
          ),
        );
      }
    }

    final rawEncryption = JsonParsingUtils.optionalList(
      json,
      'encryption_infos',
    );
    final encryptionInfos = <EncryptionInfo>[];
    if (rawEncryption != null) {
      for (var i = 0; i < rawEncryption.length; i++) {
        encryptionInfos.add(
          EncryptionInfo.fromJson(
            JsonParsingUtils.requireMap(
              rawEncryption[i],
              'encryption_infos[$i]',
            ),
          ),
        );
      }
    }

    final volumeGainApplied = JsonParsingUtils.optionalDouble(
      json,
      'volume_gain_applied',
    );

    MeasuredLoudness? originalLoudness;
    if (json.containsKey('original_loudness') &&
        json['original_loudness'] != null) {
      final rawLoudness = json['original_loudness'];
      if (rawLoudness != null) {
        originalLoudness = MeasuredLoudness.fromJson(rawLoudness);
      }
    }

    return ManifestContent(
      segmentLength: segmentLength,
      startTimeMillis: startTimeMillis,
      endTimeMillis: endTimeMillis,
      profiles: legacyProfiles,
      videoProfiles: videoProfiles,
      audioProfiles: audioProfiles,
      encryptionInfos: encryptionInfos,
      volumeGainApplied: volumeGainApplied,
      originalLoudness: originalLoudness,
    );
  }

  final int segmentLength;
  final int startTimeMillis;
  final int endTimeMillis;
  final List<LegacyProfile> profiles;
  final List<VideoProfile> videoProfiles;
  final List<AudioProfile> audioProfiles;
  final List<EncryptionInfo> encryptionInfos;
  final double? volumeGainApplied;
  final MeasuredLoudness? originalLoudness;

  int get durationMillis => endTimeMillis - startTimeMillis;

  @override
  List<Object?> get props => <Object?>[
    segmentLength,
    startTimeMillis,
    endTimeMillis,
    profiles,
    videoProfiles,
    audioProfiles,
    encryptionInfos,
    volumeGainApplied,
    originalLoudness,
  ];
}
