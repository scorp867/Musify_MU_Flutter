import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import 'json_parsing_utils.dart';

/// Seek-panel variant DTO mirroring `p199p.le31` (`je31`) + `bi20` / `kiu`.
@immutable
final class SeekPanelVariant extends Equatable {
  SeekPanelVariant({
    required this.id,
    this.templateIndex = 0,
    required this.mimeType,
    required this.frameHeight,
    required this.frameWidth,
    required this.rows,
    required this.columns,
    List<String>? panelIds,
    required List<int> frameDurationsTicks,
    this.timescale = 1000,
  }) : panelIds = panelIds == null
           ? null
           : UnmodifiableListView<String>(List<String>.from(panelIds)),
       frameDurationsTicks = UnmodifiableListView<int>(
         List<int>.from(frameDurationsTicks),
       ) {
    if (timescale <= 0) {
      throw ArgumentError.value(timescale, 'timescale', 'Must be positive');
    }
  }

  factory SeekPanelVariant.fromJson(Map<String, Object?> json) {
    final id = JsonParsingUtils.requireString(json, 'id');
    final templateIndex =
        JsonParsingUtils.optionalInt(json, 'template_index') ?? 0;
    final mimeType = JsonParsingUtils.requireString(json, 'mime_type');
    final frameHeight = JsonParsingUtils.requireInt(json, 'frame_height');
    final frameWidth = JsonParsingUtils.requireInt(json, 'frame_width');
    final rows = JsonParsingUtils.requireInt(json, 'rows');
    final columns = JsonParsingUtils.requireInt(json, 'columns');
    final panelIds = JsonParsingUtils.optionalStringList(json, 'panel_ids');

    final (List<int> durations, int scale) = _parseFrames(json);

    return SeekPanelVariant(
      id: id,
      templateIndex: templateIndex,
      mimeType: mimeType,
      frameHeight: frameHeight,
      frameWidth: frameWidth,
      rows: rows,
      columns: columns,
      panelIds: panelIds,
      frameDurationsTicks: durations,
      timescale: scale,
    );
  }

  static (List<int>, int) _parseFrames(Map<String, Object?> json) {
    if (!json.containsKey('frames')) {
      throw const FormatException('Missing required field "frames"');
    }
    final rawFrames = json['frames'];
    if (rawFrames is List<Object?>) {
      final values = <int>[];
      for (var i = 0; i < rawFrames.length; i++) {
        final item = rawFrames[i];
        if (item is! int) {
          throw FormatException(
            'Expected int at "frames[$i]", got ${item.runtimeType}',
          );
        }
        values.add(item);
      }
      return (values, 1000);
    }
    if (rawFrames is Map<Object?, Object?>) {
      final framesMap = JsonParsingUtils.requireMap(rawFrames, 'frames');
      final deltasMap = JsonParsingUtils.requireMap(
        framesMap['frame_deltas_in_seconds'],
        'frames.frame_deltas_in_seconds',
      );
      final values = JsonParsingUtils.requireIntList(deltasMap, 'values');
      final timescale = JsonParsingUtils.requireInt(deltasMap, 'timescale');
      if (timescale <= 0) {
        throw FormatException(
          'SeekPanelVariant timescale must be positive, got $timescale',
        );
      }
      return (values, timescale);
    }
    throw FormatException(
      'Expected Map or List for "frames", got ${rawFrames.runtimeType}',
    );
  }

  final String id;
  final int templateIndex;
  final String mimeType;
  final int frameHeight;
  final int frameWidth;
  final int rows;
  final int columns;
  final List<String>? panelIds;
  final List<int> frameDurationsTicks;
  final int timescale;

  /// Converts tick durations into milliseconds matching `knm.m58002m`.
  List<int> get frameDurationsMs => frameDurationsTicks
      .map((ticks) => ((ticks / timescale) * 1000.0).round())
      .toList(growable: false);

  @override
  List<Object?> get props => <Object?>[
    id,
    templateIndex,
    mimeType,
    frameHeight,
    frameWidth,
    rows,
    columns,
    panelIds,
    frameDurationsTicks,
    timescale,
  ];
}

/// Manifest seekpanels section DTO mirroring `p199p.pe31` (`ne31`).
@immutable
final class SeekPanelsManifestSection extends Equatable {
  SeekPanelsManifestSection({
    required List<String> baseUrls,
    required List<String> templates,
    required List<SeekPanelVariant> variants,
  }) : baseUrls = UnmodifiableListView<String>(List<String>.from(baseUrls)),
       templates = UnmodifiableListView<String>(List<String>.from(templates)),
       variants = UnmodifiableListView<SeekPanelVariant>(
         List<SeekPanelVariant>.from(variants),
       );

  factory SeekPanelsManifestSection.fromJson(Map<String, Object?> json) {
    final baseUrls = JsonParsingUtils.requireStringList(json, 'base_urls');
    final templates = JsonParsingUtils.requireStringList(json, 'templates');
    final rawVariants = JsonParsingUtils.requireList(json, 'variants');
    final variants = <SeekPanelVariant>[];
    for (var i = 0; i < rawVariants.length; i++) {
      final variantMap = JsonParsingUtils.requireMap(
        rawVariants[i],
        'seekpanels.variants[$i]',
      );
      variants.add(SeekPanelVariant.fromJson(variantMap));
    }
    return SeekPanelsManifestSection(
      baseUrls: baseUrls,
      templates: templates,
      variants: variants,
    );
  }

  final List<String> baseUrls;
  final List<String> templates;
  final List<SeekPanelVariant> variants;

  @override
  List<Object?> get props => <Object?>[baseUrls, templates, variants];
}
