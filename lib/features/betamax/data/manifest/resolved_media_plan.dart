import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Resolved DRM configuration passed across the MethodChannel mediaPlan contract.
@immutable
final class ResolvedDrmConfig extends Equatable {
  ResolvedDrmConfig({
    required this.videoLicenseUrl,
    required this.audioLicenseUrl,
    Map<String, String> headers = const <String, String>{},
    this.forceL3 = true,
  }) : headers = UnmodifiableMapView<String, String>(
         Map<String, String>.from(headers),
       );

  final String videoLicenseUrl;
  final String audioLicenseUrl;
  final Map<String, String> headers;
  final bool forceL3;

  Map<String, Object?> toMethodChannelMap() => <String, Object?>{
    'videoLicenseUrl': videoLicenseUrl,
    'audioLicenseUrl': audioLicenseUrl,
    'headers': Map<String, String>.from(headers),
    'forceL3': forceL3,
  };

  @override
  List<Object?> get props => <Object?>[
    videoLicenseUrl,
    audioLicenseUrl,
    headers,
    forceL3,
  ];
}

/// Resolved video profile entry for `"spotify_adaptive"` MethodChannel `mediaPlan`.
@immutable
final class ResolvedVideoProfile extends Equatable {
  const ResolvedVideoProfile({
    required this.id,
    required this.bitrate,
    required this.codec,
    required this.width,
    required this.height,
    required this.mimeType,
    required this.initUrl,
    required this.segmentTemplateUrl,
    this.maxBitrate,
    this.keyIdBase64,
    this.psshBase64,
    this.encryptionScheme,
    this.licenseServerUrl,
  });

  final int id;
  final int bitrate;
  final int? maxBitrate;
  final String codec;
  final int width;
  final int height;
  final String mimeType;
  final String initUrl;
  final String segmentTemplateUrl;
  final String? keyIdBase64;
  final String? psshBase64;
  final String? encryptionScheme;
  final String? licenseServerUrl;

  Map<String, Object?> toMethodChannelMap() => <String, Object?>{
    'id': id,
    'bitrate': bitrate,
    'maxBitrate': maxBitrate,
    'codec': codec,
    'width': width,
    'height': height,
    'mimeType': mimeType,
    'initUrl': initUrl,
    'segmentTemplateUrl': segmentTemplateUrl,
    'keyIdBase64': keyIdBase64,
    'psshBase64': psshBase64,
    'encryptionScheme': encryptionScheme,
    'licenseServerUrl': licenseServerUrl,
  };

  @override
  List<Object?> get props => <Object?>[
    id,
    bitrate,
    maxBitrate,
    codec,
    width,
    height,
    mimeType,
    initUrl,
    segmentTemplateUrl,
    keyIdBase64,
    psshBase64,
    encryptionScheme,
    licenseServerUrl,
  ];
}

/// Resolved audio profile entry for `"spotify_adaptive"` MethodChannel `mediaPlan`.
@immutable
final class ResolvedAudioProfile extends Equatable {
  const ResolvedAudioProfile({
    required this.id,
    required this.bitrate,
    required this.codec,
    required this.mimeType,
    required this.initUrl,
    required this.segmentTemplateUrl,
    this.maxBitrate,
    this.language,
    this.originalLanguage = false,
    this.keyIdBase64,
    this.psshBase64,
    this.encryptionScheme,
    this.licenseServerUrl,
  });

  final int id;
  final int bitrate;
  final int? maxBitrate;
  final String codec;
  final String mimeType;
  final String? language;
  final bool originalLanguage;
  final String initUrl;
  final String segmentTemplateUrl;
  final String? keyIdBase64;
  final String? psshBase64;
  final String? encryptionScheme;
  final String? licenseServerUrl;

  Map<String, Object?> toMethodChannelMap() => <String, Object?>{
    'id': id,
    'bitrate': bitrate,
    'maxBitrate': maxBitrate,
    'codec': codec,
    'mimeType': mimeType,
    'language': language,
    'originalLanguage': originalLanguage,
    'initUrl': initUrl,
    'segmentTemplateUrl': segmentTemplateUrl,
    'keyIdBase64': keyIdBase64,
    'psshBase64': psshBase64,
    'encryptionScheme': encryptionScheme,
    'licenseServerUrl': licenseServerUrl,
  };

  @override
  List<Object?> get props => <Object?>[
    id,
    bitrate,
    maxBitrate,
    codec,
    mimeType,
    language,
    originalLanguage,
    initUrl,
    segmentTemplateUrl,
    keyIdBase64,
    psshBase64,
    encryptionScheme,
    licenseServerUrl,
  ];
}

/// Resolved subtitle track entry for MethodChannel `mediaPlan`.
@immutable
final class ResolvedSubtitleTrack extends Equatable {
  const ResolvedSubtitleTrack({
    required this.url,
    required this.languageCode,
    required this.mimeType,
    required this.closedCaption,
  });

  final String url;
  final String languageCode;
  final String mimeType;
  final bool closedCaption;

  Map<String, Object?> toMethodChannelMap() => <String, Object?>{
    'url': url,
    'languageCode': languageCode,
    'mimeType': mimeType,
    'closedCaption': closedCaption,
  };

  @override
  List<Object?> get props => <Object?>[
    url,
    languageCode,
    mimeType,
    closedCaption,
  ];
}

/// Sealed media plan matching `master_video_contract.md` §2.1 `loadMedia.mediaPlan`.
@immutable
sealed class ResolvedMediaPlan extends Equatable {
  const ResolvedMediaPlan();

  /// Serializes this plan to the exact MethodChannel `mediaPlan` contract map.
  Map<String, Object?> toMethodChannelMap();
}

/// Spotify adaptive JSON manifest plan (`sourceType = "spotify_adaptive"`).
@immutable
final class SpotifyAdaptiveMediaPlan extends ResolvedMediaPlan {
  SpotifyAdaptiveMediaPlan({
    required this.durationMs,
    required this.segmentLengthSec,
    required List<String> baseUrls,
    required List<ResolvedVideoProfile> videoProfiles,
    required List<ResolvedAudioProfile> audioProfiles,
    List<ResolvedSubtitleTrack> subtitles = const <ResolvedSubtitleTrack>[],
    this.drm,
    Map<String, String> headers = const <String, String>{},
    this.originalLoudness,
    this.volumeGainApplied,
  }) : baseUrls = UnmodifiableListView<String>(List<String>.from(baseUrls)),
       videoProfiles = UnmodifiableListView<ResolvedVideoProfile>(
         List<ResolvedVideoProfile>.from(videoProfiles),
       ),
       audioProfiles = UnmodifiableListView<ResolvedAudioProfile>(
         List<ResolvedAudioProfile>.from(audioProfiles),
       ),
       subtitles = UnmodifiableListView<ResolvedSubtitleTrack>(
         List<ResolvedSubtitleTrack>.from(subtitles),
       ),
       headers = UnmodifiableMapView<String, String>(
         Map<String, String>.from(headers),
       );

  final int durationMs;
  final int segmentLengthSec;
  final List<String> baseUrls;
  final List<ResolvedVideoProfile> videoProfiles;
  final List<ResolvedAudioProfile> audioProfiles;
  final List<ResolvedSubtitleTrack> subtitles;
  final ResolvedDrmConfig? drm;
  final Map<String, String> headers;
  final double? originalLoudness;
  final double? volumeGainApplied;

  @override
  Map<String, Object?> toMethodChannelMap() => <String, Object?>{
    'sourceType': 'spotify_adaptive',
    'durationMs': durationMs,
    'segmentLengthSec': segmentLengthSec,
    'baseUrls': List<String>.from(baseUrls),
    'videoProfiles': videoProfiles
        .map((profile) => profile.toMethodChannelMap())
        .toList(growable: false),
    'audioProfiles': audioProfiles
        .map((profile) => profile.toMethodChannelMap())
        .toList(growable: false),
    'subtitles': subtitles
        .map((subtitle) => subtitle.toMethodChannelMap())
        .toList(growable: false),
    'drm': drm?.toMethodChannelMap(),
    'headers': Map<String, String>.from(headers),
    'originalLoudness': originalLoudness,
    'volumeGainApplied': volumeGainApplied,
  };

  @override
  List<Object?> get props => <Object?>[
    durationMs,
    segmentLengthSec,
    baseUrls,
    videoProfiles,
    audioProfiles,
    subtitles,
    drm,
    headers,
    originalLoudness,
    volumeGainApplied,
  ];
}

/// HLS `.m3u8` / Sneaktables media plan (`sourceType = "hls"`).
@immutable
final class HlsMediaPlan extends ResolvedMediaPlan {
  HlsMediaPlan({
    required this.url,
    Map<String, String> headers = const <String, String>{},
    this.drm,
    List<ResolvedSubtitleTrack> subtitles = const <ResolvedSubtitleTrack>[],
  }) : headers = UnmodifiableMapView<String, String>(
         Map<String, String>.from(headers),
       ),
       subtitles = UnmodifiableListView<ResolvedSubtitleTrack>(
         List<ResolvedSubtitleTrack>.from(subtitles),
       );

  final String url;
  final Map<String, String> headers;
  final ResolvedDrmConfig? drm;
  final List<ResolvedSubtitleTrack> subtitles;

  @override
  Map<String, Object?> toMethodChannelMap() => <String, Object?>{
    'sourceType': 'hls',
    'url': url,
    'headers': Map<String, String>.from(headers),
    'drm': drm?.toMethodChannelMap(),
    'subtitles': subtitles
        .map((subtitle) => subtitle.toMethodChannelMap())
        .toList(growable: false),
  };

  @override
  List<Object?> get props => <Object?>[url, headers, drm, subtitles];
}

/// Progressive MP4 / WebM / local URI media plan (`sourceType = "progressive"`).
@immutable
final class ProgressiveMediaPlan extends ResolvedMediaPlan {
  ProgressiveMediaPlan({
    required this.url,
    Map<String, String> headers = const <String, String>{},
    this.drm,
    List<ResolvedSubtitleTrack> subtitles = const <ResolvedSubtitleTrack>[],
  }) : headers = UnmodifiableMapView<String, String>(
         Map<String, String>.from(headers),
       ),
       subtitles = UnmodifiableListView<ResolvedSubtitleTrack>(
         List<ResolvedSubtitleTrack>.from(subtitles),
       );

  final String url;
  final Map<String, String> headers;
  final ResolvedDrmConfig? drm;
  final List<ResolvedSubtitleTrack> subtitles;

  @override
  Map<String, Object?> toMethodChannelMap() => <String, Object?>{
    'sourceType': 'progressive',
    'url': url,
    'headers': Map<String, String>.from(headers),
    'drm': drm?.toMethodChannelMap(),
    'subtitles': subtitles
        .map((subtitle) => subtitle.toMethodChannelMap())
        .toList(growable: false),
  };

  @override
  List<Object?> get props => <Object?>[url, headers, drm, subtitles];
}
