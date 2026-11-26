import 'dart:convert';
import 'dart:typed_data';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../../../player/domain/models/context_track.dart';
import '../../domain/models/betamax_config.dart';
import '../../domain/models/subtitle.dart';
import '../seekframe/seek_frame_model.dart';
import 'encryption_info.dart';
import 'json_parsing_utils.dart';
import 'resolved_media_plan.dart';
import 'spotify_json_manifest.dart';

/// Inline stream candidate parsed from `media.manifest` JSON array (`p199p.zrg1` / `mqk1.m63647l`).
@immutable
final class InlineManifestStream extends Equatable {
  const InlineManifestStream({
    required this.url,
    required this.bitrate,
    this.encryption,
    this.mimeType,
  });

  final String url;
  final int bitrate;
  final String? encryption;
  final String? mimeType;

  @override
  List<Object?> get props => <Object?>[url, bitrate, encryption, mimeType];
}

/// Spotify manifest parser, PSSH synthesizer, and source priority resolver
/// mirroring `p199p.g121`, `p199p.grm.m47870u`, `p199p.lpl.m60954b`, and `p199p.mqk1.m63647l`.
final class SpotifyManifestParser {
  const SpotifyManifestParser({
    this.config = const BetamaxConfig(),
    this.androidApiLevel = defaultAndroidApiLevel,
  });

  /// Widevine scheme UUID (`gbu.f81757a`).
  static const String widevineUuid = 'edef8ba9-79d6-4ace-a3c8-27dcd51d21ed';

  /// Spotify common PSSH UUID (`gbu.f81758b`).
  static const String commonPsshUuid = 'd4a32b78-46e3-4a7b-9f2c-7e1b5c8d0e9a';

  /// ISO BMFF `'pssh'` atom type code (`0x70737368` = `1886614376`).
  static const int psshBoxType = 0x70737368;

  /// Supported inline `media.manifest` MIME types (`mpl.f153072a`).
  static const Set<String> supportedInlineMimeTypes = <String>{
    'video/webm',
    'video/mp4',
    'video/3gpp',
  };

  /// Excluded adaptive DASH container MIME types mirroring `lq81.f142168a`
  /// (`g121.java:620, 927`). MPEG-TS profiles have no DASH init segment on CDN.
  static const Set<String> excludedAdaptiveMimeTypes = <String>{
    'video/mp2t',
    'audio/mp2t',
  };

  /// Android API level threshold for CBCS support (`g121.java:491`).
  static const int cbcsMinAndroidApiLevel = 25;

  /// Default API level assumed for modern Android devices (API 34).
  static const int defaultAndroidApiLevel = 34;

  final BetamaxConfig config;
  final int androidApiLevel;

  /// Parses raw JSON string into a [SpotifyJsonManifest].
  SpotifyJsonManifest parseManifestJson(String rawJson) {
    return SpotifyJsonManifest.fromJsonString(rawJson);
  }

  /// Resolves a [SpotifyJsonManifest] into a [SpotifyAdaptiveMediaPlan] ready for
  /// `MethodChannel("um.musify.mu/betamax_player").loadMedia`.
  SpotifyAdaptiveMediaPlan buildAdaptiveMediaPlan(
    SpotifyJsonManifest manifest, {
    Map<String, String> headers = const <String, String>{},
    Map<String, String> drmHeaders = const <String, String>{},
  }) {
    if (manifest.contents.isEmpty) {
      throw const FormatException(
        'SpotifyJsonManifest must contain at least one content period',
      );
    }
    if (manifest.baseUrls.isEmpty) {
      throw const FormatException(
        'SpotifyJsonManifest must contain at least one base_url',
      );
    }

    final content = manifest.contents.first;
    final filteredEncryption = filterWidevineEncryptionInfos(
      content.encryptionInfos,
      androidApiLevel: androidApiLevel,
    );

    final resolvedVideoProfiles = <ResolvedVideoProfile>[];
    final resolvedAudioProfiles = <ResolvedAudioProfile>[];

    if (content.videoProfiles.isNotEmpty || content.audioProfiles.isNotEmpty) {
      for (final profile in content.videoProfiles) {
        if (_isExcludedAdaptiveMimeType(profile.mimeType)) {
          continue;
        }
        final indices = profile.encryptionIndices;
        final selectedEnc = _selectEncryptionForProfile(
          indices,
          filteredEncryption,
        );
        // Mirror g121.java:621-631, 778-788: drop encrypted profiles whose
        // encryption_indices do not match any supported Widevine entry.
        if (indices != null && indices.isNotEmpty && selectedEnc == null) {
          continue;
        }
        final resolvedPssh = _resolveProfilePsshBase64(
          encryptionInfo: selectedEnc,
          keyIdBase64: profile.keyId,
        );
        final resolvedLicenseUrl = selectedEnc == null
            ? null
            : _resolveLicenseServerUrl(selectedEnc.licenseServerEndpoint);
        resolvedVideoProfiles.add(
          ResolvedVideoProfile(
            id: profile.id,
            bitrate: profile.bitrate,
            maxBitrate: profile.maxBitrate,
            codec: profile.codec,
            width: profile.width,
            height: profile.height,
            mimeType: profile.mimeType,
            initUrl: substituteMediaTemplate(
              manifest.initializationTemplate,
              fileType: profile.fileType,
              profileId: profile.id,
            ),
            segmentTemplateUrl: substituteMediaTemplate(
              manifest.segmentTemplate,
              fileType: profile.fileType,
              profileId: profile.id,
            ),
            keyIdBase64: profile.keyId,
            psshBase64: resolvedPssh,
            encryptionScheme: selectedEnc?.encryptionScheme,
            licenseServerUrl: resolvedLicenseUrl,
          ),
        );
      }

      for (final profile in content.audioProfiles) {
        if (_isExcludedAdaptiveMimeType(profile.mimeType)) {
          continue;
        }
        final indices = profile.encryptionIndices;
        final selectedEnc = _selectEncryptionForProfile(
          indices,
          filteredEncryption,
        );
        // Mirror g121.java:928-938, 979-993: drop encrypted audio profiles
        // that have no supported Widevine encryption entry.
        if (indices != null && indices.isNotEmpty && selectedEnc == null) {
          continue;
        }
        final resolvedPssh = _resolveProfilePsshBase64(
          encryptionInfo: selectedEnc,
          keyIdBase64: profile.keyId,
        );
        final resolvedLicenseUrl = selectedEnc == null
            ? null
            : _resolveLicenseServerUrl(selectedEnc.licenseServerEndpoint);
        resolvedAudioProfiles.add(
          ResolvedAudioProfile(
            id: profile.id,
            bitrate: profile.bitrate,
            maxBitrate: profile.maxBitrate,
            codec: profile.codec,
            mimeType: profile.mimeType,
            language: profile.language,
            originalLanguage: profile.originalLanguage == true,
            initUrl: substituteMediaTemplate(
              manifest.initializationTemplate,
              fileType: profile.fileType,
              profileId: profile.id,
            ),
            segmentTemplateUrl: substituteMediaTemplate(
              manifest.segmentTemplate,
              fileType: profile.fileType,
              profileId: profile.id,
            ),
            keyIdBase64: profile.keyId,
            psshBase64: resolvedPssh,
            encryptionScheme: selectedEnc?.encryptionScheme,
            licenseServerUrl: resolvedLicenseUrl,
          ),
        );
      }
    } else {
      for (final legacy in content.profiles) {
        if (_isExcludedAdaptiveMimeType(legacy.mimeType)) {
          continue;
        }
        final indices = legacy.effectiveEncryptionIndices;
        final selectedEnc = _selectEncryptionForProfile(
          indices,
          filteredEncryption,
        );
        if (indices.isNotEmpty && selectedEnc == null) {
          continue;
        }
        final resolvedPssh = _resolveProfilePsshBase64(
          encryptionInfo: selectedEnc,
          keyIdBase64: null,
        );
        final resolvedLicenseUrl = selectedEnc == null
            ? null
            : _resolveLicenseServerUrl(selectedEnc.licenseServerEndpoint);
        final initUrl = substituteMediaTemplate(
          manifest.initializationTemplate,
          fileType: legacy.fileType,
          profileId: legacy.id,
        );
        final segmentUrl = substituteMediaTemplate(
          manifest.segmentTemplate,
          fileType: legacy.fileType,
          profileId: legacy.id,
        );

        final videoBitrate = legacy.videoBitrate;
        final videoCodec = legacy.videoCodec;
        final videoWidth = legacy.videoWidth;
        final videoHeight = legacy.videoHeight;
        if (videoBitrate != null &&
            videoCodec != null &&
            videoWidth != null &&
            videoHeight != null) {
          resolvedVideoProfiles.add(
            ResolvedVideoProfile(
              id: legacy.id,
              bitrate: videoBitrate,
              maxBitrate: legacy.maxBitrate,
              codec: videoCodec,
              width: videoWidth,
              height: videoHeight,
              mimeType: legacy.mimeType,
              initUrl: initUrl,
              segmentTemplateUrl: segmentUrl,
              psshBase64: resolvedPssh,
              encryptionScheme: selectedEnc?.encryptionScheme,
              licenseServerUrl: resolvedLicenseUrl,
            ),
          );
        }

        final audioBitrate = legacy.audioBitrate;
        final audioCodec = legacy.audioCodec;
        if (audioBitrate != null && audioCodec != null) {
          resolvedAudioProfiles.add(
            ResolvedAudioProfile(
              id: legacy.id,
              bitrate: audioBitrate,
              maxBitrate: legacy.maxBitrate,
              codec: audioCodec,
              mimeType: legacy.mimeType,
              originalLanguage: true,
              initUrl: initUrl,
              segmentTemplateUrl: segmentUrl,
              psshBase64: resolvedPssh,
              encryptionScheme: selectedEnc?.encryptionScheme,
              licenseServerUrl: resolvedLicenseUrl,
            ),
          );
        }
      }
    }

    final resolvedSubtitles = resolveSubtitles(manifest);
    final drmConfig = _buildDrmConfig(
      filteredEncryption: filteredEncryption,
      drmHeaders: drmHeaders,
    );

    final durationMs = content.durationMillis > 0
        ? content.durationMillis
        : manifest.durationMillis;

    return SpotifyAdaptiveMediaPlan(
      durationMs: durationMs,
      segmentLengthSec: content.segmentLength,
      baseUrls: manifest.baseUrls,
      videoProfiles: resolvedVideoProfiles,
      audioProfiles: resolvedAudioProfiles,
      subtitles: resolvedSubtitles,
      drm: drmConfig,
      headers: headers,
      originalLoudness: content.originalLoudness?.loudness,
      volumeGainApplied: content.volumeGainApplied,
    );
  }

  /// Extracts a [SeekFrameCollection] from a parsed [SpotifyJsonManifest].
  SeekFrameCollection extractSeekFrameCollection(SpotifyJsonManifest manifest) {
    final seekPanels = manifest.seekPanels;
    if (seekPanels == null ||
        seekPanels.baseUrls.isEmpty ||
        seekPanels.templates.isEmpty ||
        seekPanels.variants.isEmpty) {
      return SeekFrameCollection(variants: const <SeekFrameVariant>[]);
    }

    final primaryBaseUrl = seekPanels.baseUrls.first;
    final variants = <SeekFrameVariant>[];
    for (final dto in seekPanels.variants) {
      if (dto.templateIndex < 0 ||
          dto.templateIndex >= seekPanels.templates.length) {
        throw FormatException(
          'SeekPanelVariant "${dto.id}" template_index ${dto.templateIndex} '
          'out of range [0, ${seekPanels.templates.length - 1}]',
        );
      }
      final combinedTemplate = '$primaryBaseUrl${seekPanels.templates[dto.templateIndex]}';
      variants.add(
        SeekFrameVariant(
          id: dto.id,
          urlTemplate: combinedTemplate,
          mimeType: dto.mimeType,
          frameWidth: dto.frameWidth,
          frameHeight: dto.frameHeight,
          rows: dto.rows,
          columns: dto.columns,
          frameDurationsMs: dto.frameDurationsMs,
          panelIds: dto.panelIds ?? const <String>[],
        ),
      );
    }

    return SeekFrameCollection(variants: variants);
  }

  /// Applies Spotify's exact Widevine CBCS vs CTR filter (`g121.java:446-495`).
  ///
  /// Returns a map keyed by original encryption index in [encryptionInfos].
  static Map<int, EncryptionInfo> filterWidevineEncryptionInfos(
    List<EncryptionInfo> encryptionInfos, {
    int androidApiLevel = defaultAndroidApiLevel,
  }) {
    final widevineEntries = encryptionInfos
        .where((info) => info.keySystem == EncryptionInfo.widevineKeySystem)
        .toList(growable: false);

    final hasCtr = widevineEntries.any(
      (info) => info.encryptionScheme == EncryptionInfo.schemeCencCtr,
    );
    final hasCbcs = widevineEntries.any(
      (info) => info.encryptionScheme == EncryptionInfo.schemeCencCbcs,
    );
    final hasBothCtrAndCbcs = hasCtr && hasCbcs;

    final filtered = <int, EncryptionInfo>{};
    for (var i = 0; i < encryptionInfos.length; i++) {
      final info = encryptionInfos[i];
      if (info.keySystem != EncryptionInfo.widevineKeySystem) {
        continue;
      }
      if (info.encryptionScheme == EncryptionInfo.schemeCencCbcs &&
          androidApiLevel < cbcsMinAndroidApiLevel) {
        continue;
      }
      if (hasBothCtrAndCbcs &&
          info.encryptionScheme == EncryptionInfo.schemeCencCtr &&
          androidApiLevel >= cbcsMinAndroidApiLevel) {
        continue;
      }
      filtered[i] = info;
    }
    return filtered;
  }

  /// Substitutes `{{file_type}}` and `{{profile_id}}` in initialization/segment templates
  /// (`g121.java:750-751`).
  static String substituteMediaTemplate(
    String template, {
    required String fileType,
    required int profileId,
  }) {
    return template
        .replaceAll('{{file_type}}', fileType)
        .replaceAll('{{profile_id}}', profileId.toString());
  }

  /// Substitutes `{{language_code}}` in legacy subtitle templates.
  static String substituteSubtitleTemplate(
    String template, {
    required String languageCode,
  }) {
    return template.replaceAll('{{language_code}}', languageCode);
  }

  /// Resolves subtitle tracks from either `subtitles` (`eaa1`) or legacy
  /// `subtitle_base_urls` + `subtitle_language_codes` + `subtitle_template`.
  static List<ResolvedSubtitleTrack> resolveSubtitles(
    SpotifyJsonManifest manifest,
  ) {
    final structured = manifest.subtitles;
    if (structured != null && structured.baseUrls.isNotEmpty) {
      final baseUrl = structured.baseUrls.first;
      return structured.variants
          .map(
            (variant) => ResolvedSubtitleTrack(
              url: '$baseUrl${variant.path}',
              languageCode: variant.languageCode,
              mimeType: resolveSubtitleMimeType(variant.type),
              closedCaption: variant.closedCaption,
            ),
          )
          .toList(growable: false);
    }

    final baseUrls = manifest.subtitleBaseUrls;
    final languageCodes = manifest.subtitleLanguageCodes;
    final template = manifest.subtitleTemplate;
    if (baseUrls == null ||
        baseUrls.isEmpty ||
        languageCodes == null ||
        languageCodes.isEmpty ||
        template == null ||
        template.isEmpty) {
      return const <ResolvedSubtitleTrack>[];
    }

    final primaryBase = baseUrls.first;
    final tracks = <ResolvedSubtitleTrack>[];
    for (final rawCode in languageCodes) {
      final subtitle = Subtitle.fromLanguageTag(rawCode);
      final path = substituteSubtitleTemplate(template, languageCode: rawCode);
      tracks.add(
        ResolvedSubtitleTrack(
          url: '$primaryBase$path',
          languageCode: subtitle.languageCode,
          mimeType: 'text/vtt',
          closedCaption: subtitle.isClosedCaption,
        ),
      );
    }
    return tracks;
  }

  /// Maps Spotify manifest subtitle type to ExoPlayer MIME type (`lq81.m60977b`).
  static String resolveSubtitleMimeType(String? rawType) {
    if (rawType == null || rawType.isEmpty) {
      return 'text/vtt';
    }
    final normalized = rawType.toLowerCase();
    if (normalized == 'ttml' || normalized == 'application/ttml+xml') {
      return 'application/ttml+xml';
    }
    if (normalized == 'wvtt' || normalized == 'application/x-mp4-vtt') {
      return 'application/x-mp4-vtt';
    }
    if (normalized == 'application/x-rawcc' || normalized == 'cea-708') {
      return 'application/cea-708';
    }
    if (normalized == 'cea-608') {
      return 'application/cea-608';
    }
    if (normalized == 'vtt' ||
        normalized == 'webvtt' ||
        normalized == 'text/vtt') {
      return 'text/vtt';
    }
    return rawType;
  }

  /// Synthesizes an ISO BMFF `pssh` atom matching `grm.m47870u(uuid, keyIds, data)`.
  static Uint8List buildPsshBox({
    required String systemUuid,
    List<Uint8List>? keyIds,
    Uint8List? initData,
  }) {
    final systemBytes = parseUuidBytes(systemUuid);
    if (keyIds != null) {
      for (final keyId in keyIds) {
        if (keyId.length != 16) {
          throw ArgumentError.value(
            keyId.length,
            'keyIds',
            'Each PSSH keyId must be exactly 16 bytes',
          );
        }
      }
    }

    final dataLength = initData == null ? 0 : initData.length;
    var totalSize = 32 + dataLength;
    if (keyIds != null) {
      totalSize += 4 + (keyIds.length * 16);
    }

    final buffer = Uint8List(totalSize);
    final view = ByteData.view(buffer.buffer);
    var offset = 0;

    view.setUint32(offset, totalSize, Endian.big);
    offset += 4;
    view.setUint32(offset, psshBoxType, Endian.big);
    offset += 4;
    view.setUint32(offset, keyIds != null ? 0x01000000 : 0, Endian.big);
    offset += 4;

    buffer.setRange(offset, offset + 16, systemBytes);
    offset += 16;

    if (keyIds != null) {
      view.setUint32(offset, keyIds.length, Endian.big);
      offset += 4;
      for (final keyId in keyIds) {
        buffer.setRange(offset, offset + 16, keyId);
        offset += 16;
      }
    }

    view.setUint32(offset, dataLength, Endian.big);
    offset += 4;

    if (initData != null && dataLength > 0) {
      buffer.setRange(offset, offset + dataLength, initData);
    }

    return buffer;
  }

  /// Synthesizes Spotify's common PSSH box (`gbu.f81758b`) from a base64 16-byte `key_id`
  /// matching `g121.m45772k`.
  static Uint8List buildCommonPsshFromKeyIdBase64(String keyIdBase64) {
    final decoded = _decodeKeyId16(keyIdBase64);
    return buildPsshBox(
      systemUuid: commonPsshUuid,
      keyIds: <Uint8List>[decoded],
    );
  }

  /// Synthesizes a Widevine v1 PSSH box (`gbu.f81757a`) from a base64 16-byte `key_id`,
  /// embedding the `WidevinePsshData` protobuf (`0x12 0x10 <keyId>`) so Android
  /// `FrameworkMediaDrm` / `PsshAtomUtil.parseSchemeSpecificData` extracts a valid key_id.
  static Uint8List buildWidevinePsshFromKeyIdBase64(String keyIdBase64) {
    final decoded = _decodeKeyId16(keyIdBase64);
    final widevinePsshData = Uint8List(18);
    widevinePsshData[0] = 0x12; // field 2 (key_id), wire type 2 (length-delimited)
    widevinePsshData[1] = 0x10; // length = 16 bytes
    widevinePsshData.setRange(2, 18, decoded);
    return buildPsshBox(
      systemUuid: widevineUuid,
      keyIds: <Uint8List>[decoded],
      initData: widevinePsshData,
    );
  }

  /// Converts a hyphenated UUID string into 16 big-endian bytes.
  static Uint8List parseUuidBytes(String uuid) {
    final hex = uuid.replaceAll('-', '');
    if (hex.length != 32) {
      throw FormatException('Invalid UUID string "$uuid"');
    }
    final bytes = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      final part = hex.substring(i * 2, i * 2 + 2);
      final parsed = int.tryParse(part, radix: 16);
      if (parsed == null) {
        throw FormatException('Invalid hex in UUID "$uuid"');
      }
      bytes[i] = parsed;
    }
    return bytes;
  }

  /// Exact `lpl.m60954b` URL source priority resolver:
  /// 1. `media.manifest_id` -> `"spotify-video://<id>"`
  /// 2. `media.manifest` inline JSON array -> stream matching `video/webm|video/mp4|video/3gpp`
  ///    with `bitrate > 0` closest to [targetBitrateBps] (`640000` default)
  /// 3. `media.external_url`
  String? resolveMediaSourceUri(
    Map<String, String> trackMetadata, {
    int? targetBitrateBps,
  }) {
    final manifestId = trackMetadata[ContextTrackMetadata.keyMediaManifestId];
    if (manifestId != null && manifestId.isNotEmpty) {
      return '${BetamaxConfig.spotifyVideoSchemePrefix}$manifestId';
    }

    final inlineManifestJson =
        trackMetadata[ContextTrackMetadata.keyMediaManifest];
    if (inlineManifestJson != null && inlineManifestJson.isNotEmpty) {
      final streams = parseInlineManifestStreams(inlineManifestJson);
      final target = targetBitrateBps ?? config.inlineManifestTargetBitrateBps;
      InlineManifestStream? best;
      int? bestDiff;
      for (final stream in streams) {
        final mime = stream.mimeType;
        if (mime == null || !supportedInlineMimeTypes.contains(mime)) {
          continue;
        }
        if (stream.bitrate <= 0 || stream.url.isEmpty) {
          continue;
        }
        final diff = (target - stream.bitrate).abs();
        if (bestDiff == null || diff <= bestDiff) {
          best = stream;
          bestDiff = diff;
        }
      }
      if (best != null) {
        return best.url;
      }
    }

    final externalUrl = trackMetadata[ContextTrackMetadata.keyMediaExternalUrl];
    if (externalUrl != null && externalUrl.isNotEmpty) {
      return externalUrl;
    }

    return null;
  }

  /// Exact `mqk1.m63647l` inline `media.manifest` JSON array parser.
  static List<InlineManifestStream> parseInlineManifestStreams(String rawJson) {
    final trimmed = rawJson.trim();
    if (trimmed.isEmpty) {
      return const <InlineManifestStream>[];
    }
    final decoded = jsonDecode(trimmed);
    if (decoded is! List<Object?>) {
      throw FormatException(
        'Expected JSON array for media.manifest, got ${decoded.runtimeType}',
      );
    }
    final streams = <InlineManifestStream>[];
    for (var i = 0; i < decoded.length; i++) {
      final map = JsonParsingUtils.requireMap(decoded[i], 'media.manifest[$i]');
      final url = JsonParsingUtils.requireString(map, 'url');
      final bitrate = JsonParsingUtils.optionalInt(map, 'bitrate') ?? -1;
      final rawEncryption = JsonParsingUtils.optionalString(map, 'encryption');
      final rawMimeType = JsonParsingUtils.optionalString(map, 'mimeType');
      streams.add(
        InlineManifestStream(
          url: url,
          bitrate: bitrate,
          encryption: (rawEncryption == null || rawEncryption.isEmpty)
              ? null
              : rawEncryption,
          mimeType: (rawMimeType == null || rawMimeType.isEmpty)
              ? null
              : rawMimeType,
        ),
      );
    }
    return streams;
  }

  EncryptionInfo? _selectEncryptionForProfile(
    List<int>? indices,
    Map<int, EncryptionInfo> filteredEncryption,
  ) {
    if (indices == null || indices.isEmpty) {
      return null;
    }
    for (final index in indices) {
      final candidate = filteredEncryption[index];
      if (candidate != null) {
        return candidate;
      }
    }
    return null;
  }

  static bool _isExcludedAdaptiveMimeType(String mimeType) {
    return excludedAdaptiveMimeTypes.contains(mimeType.trim().toLowerCase());
  }

  String? _resolveProfilePsshBase64({
    required EncryptionInfo? encryptionInfo,
    required String? keyIdBase64,
  }) {
    if (encryptionInfo == null) {
      return null;
    }
    final existingData = encryptionInfo.encryptionData;
    if (existingData != null && existingData.isNotEmpty) {
      return existingData;
    }
    if (keyIdBase64 != null && keyIdBase64.isNotEmpty) {
      final decoded = base64Decode(keyIdBase64);
      if (decoded.length == 16) {
        return base64Encode(buildWidevinePsshFromKeyIdBase64(keyIdBase64));
      }
    }
    return null;
  }

  String _resolveLicenseServerUrl(String endpoint) {
    final trimmed = endpoint.trim();
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }
    if (trimmed.startsWith('/')) {
      return '${config.spClientBaseUrl}$trimmed';
    }
    return '${config.spClientBaseUrl}/$trimmed';
  }

  ResolvedDrmConfig? _buildDrmConfig({
    required Map<int, EncryptionInfo> filteredEncryption,
    required Map<String, String> drmHeaders,
  }) {
    if (filteredEncryption.isEmpty) {
      return null;
    }
    final primary = filteredEncryption.values.first;
    final resolvedVideoLicenseUrl = _resolveLicenseServerUrl(
      primary.licenseServerEndpoint,
    );

    return ResolvedDrmConfig(
      videoLicenseUrl: resolvedVideoLicenseUrl,
      audioLicenseUrl: config.widevineAudioLicenseUrl,
      headers: drmHeaders,
      forceL3: config.forceWidevineL3,
    );
  }

  static Uint8List _decodeKeyId16(String keyIdBase64) {
    final decoded = base64Decode(keyIdBase64);
    if (decoded.length != 16) {
      throw FormatException(
        'Expected 16-byte base64 key_id, got ${decoded.length} bytes',
      );
    }
    return Uint8List.fromList(decoded);
  }
}
