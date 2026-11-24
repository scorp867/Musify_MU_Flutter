import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import 'json_parsing_utils.dart';

/// Manifest subtitle variant DTO mirroring `p199p.aaa1` (`y9a1`).
@immutable
final class SubtitleVariant extends Equatable {
  const SubtitleVariant({
    required this.path,
    required this.languageCode,
    required this.closedCaption,
    this.type,
    this.supplier,
    this.generationType,
  });

  factory SubtitleVariant.fromJson(Map<String, Object?> json) {
    return SubtitleVariant(
      path: JsonParsingUtils.requireString(json, 'path'),
      languageCode: JsonParsingUtils.requireString(json, 'language_code'),
      closedCaption: JsonParsingUtils.requireBool(json, 'closed_caption'),
      type: JsonParsingUtils.optionalString(json, 'type'),
      supplier: JsonParsingUtils.optionalString(json, 'supplier'),
      generationType: JsonParsingUtils.optionalString(json, 'generation_type'),
    );
  }

  final String path;
  final String languageCode;
  final bool closedCaption;
  final String? type;
  final String? supplier;
  final String? generationType;

  @override
  List<Object?> get props => <Object?>[
    path,
    languageCode,
    closedCaption,
    type,
    supplier,
    generationType,
  ];
}

/// Manifest subtitles section DTO mirroring `p199p.eaa1` (`caa1`).
@immutable
final class SubtitleManifestSection extends Equatable {
  SubtitleManifestSection({
    required List<String> baseUrls,
    required List<SubtitleVariant> variants,
  }) : baseUrls = UnmodifiableListView<String>(List<String>.from(baseUrls)),
       variants = UnmodifiableListView<SubtitleVariant>(
         List<SubtitleVariant>.from(variants),
       );

  factory SubtitleManifestSection.fromJson(Map<String, Object?> json) {
    final baseUrls = JsonParsingUtils.requireStringList(json, 'base_urls');
    final rawVariants = JsonParsingUtils.requireList(json, 'variants');
    final variants = <SubtitleVariant>[];
    for (var i = 0; i < rawVariants.length; i++) {
      final map = JsonParsingUtils.requireMap(
        rawVariants[i],
        'subtitles.variants[$i]',
      );
      variants.add(SubtitleVariant.fromJson(map));
    }
    return SubtitleManifestSection(baseUrls: baseUrls, variants: variants);
  }

  final List<String> baseUrls;
  final List<SubtitleVariant> variants;

  @override
  List<Object?> get props => <Object?>[baseUrls, variants];
}
