import 'dart:collection';
import 'dart:convert';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import 'json_parsing_utils.dart';
import 'manifest_content.dart';
import 'seek_panel_variant.dart';
import 'subtitle_variant.dart';

/// Root Spotify JSON manifest DTO mirroring `p199p.rp81` (`pp81`).
@immutable
final class SpotifyJsonManifest extends Equatable {
  SpotifyJsonManifest({
    required List<ManifestContent> contents,
    required this.startTimeMillis,
    required this.endTimeMillis,
    required this.initializationTemplate,
    required this.segmentTemplate,
    required List<String> baseUrls,
    List<String>? subtitleBaseUrls,
    List<String>? subtitleLanguageCodes,
    this.subtitleTemplate,
    this.seekPanels,
    this.subtitles,
  }) : contents = UnmodifiableListView<ManifestContent>(
         List<ManifestContent>.from(contents),
       ),
       baseUrls = UnmodifiableListView<String>(List<String>.from(baseUrls)),
       subtitleBaseUrls = subtitleBaseUrls == null
           ? null
           : UnmodifiableListView<String>(List<String>.from(subtitleBaseUrls)),
       subtitleLanguageCodes = subtitleLanguageCodes == null
           ? null
           : UnmodifiableListView<String>(
               List<String>.from(subtitleLanguageCodes),
             );

  factory SpotifyJsonManifest.fromJsonString(String rawJson) {
    final decoded = jsonDecode(rawJson);
    final map = JsonParsingUtils.requireMap(decoded, 'SpotifyJsonManifest');
    return SpotifyJsonManifest.fromJson(map);
  }

  factory SpotifyJsonManifest.fromJson(Map<String, Object?> json) {
    final rawContents = JsonParsingUtils.requireList(json, 'contents');
    final contents = <ManifestContent>[];
    for (var i = 0; i < rawContents.length; i++) {
      contents.add(
        ManifestContent.fromJson(
          JsonParsingUtils.requireMap(rawContents[i], 'contents[$i]'),
        ),
      );
    }

    final startTimeMillis = JsonParsingUtils.requireInt(
      json,
      'start_time_millis',
    );
    final endTimeMillis = JsonParsingUtils.requireInt(json, 'end_time_millis');
    final initializationTemplate = JsonParsingUtils.requireString(
      json,
      'initialization_template',
    );
    final segmentTemplate = JsonParsingUtils.requireString(
      json,
      'segment_template',
    );
    final baseUrls = JsonParsingUtils.requireStringList(json, 'base_urls');
    final subtitleBaseUrls = JsonParsingUtils.optionalStringList(
      json,
      'subtitle_base_urls',
    );
    final subtitleLanguageCodes = JsonParsingUtils.optionalStringList(
      json,
      'subtitle_language_codes',
    );
    final subtitleTemplate = JsonParsingUtils.optionalString(
      json,
      'subtitle_template',
    );

    final seekPanelsMap = JsonParsingUtils.optionalMap(json, 'seekpanels');
    final subtitlesMap = JsonParsingUtils.optionalMap(json, 'subtitles');

    return SpotifyJsonManifest(
      contents: contents,
      startTimeMillis: startTimeMillis,
      endTimeMillis: endTimeMillis,
      initializationTemplate: initializationTemplate,
      segmentTemplate: segmentTemplate,
      baseUrls: baseUrls,
      subtitleBaseUrls: subtitleBaseUrls,
      subtitleLanguageCodes: subtitleLanguageCodes,
      subtitleTemplate: subtitleTemplate,
      seekPanels: seekPanelsMap == null
          ? null
          : SeekPanelsManifestSection.fromJson(seekPanelsMap),
      subtitles: subtitlesMap == null
          ? null
          : SubtitleManifestSection.fromJson(subtitlesMap),
    );
  }

  final List<ManifestContent> contents;
  final int startTimeMillis;
  final int endTimeMillis;
  final String initializationTemplate;
  final String segmentTemplate;
  final List<String> baseUrls;
  final List<String>? subtitleBaseUrls;
  final List<String>? subtitleLanguageCodes;
  final String? subtitleTemplate;
  final SeekPanelsManifestSection? seekPanels;
  final SubtitleManifestSection? subtitles;

  int get durationMillis => endTimeMillis - startTimeMillis;

  @override
  List<Object?> get props => <Object?>[
    contents,
    startTimeMillis,
    endTimeMillis,
    initializationTemplate,
    segmentTemplate,
    baseUrls,
    subtitleBaseUrls,
    subtitleLanguageCodes,
    subtitleTemplate,
    seekPanels,
    subtitles,
  ];
}
