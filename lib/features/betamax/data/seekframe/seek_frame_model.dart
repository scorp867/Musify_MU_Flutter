import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Domain seek-frame variant mirroring `p199p.me31`.
@immutable
final class SeekFrameVariant extends Equatable {
  SeekFrameVariant({
    required this.id,
    required this.urlTemplate,
    required this.mimeType,
    required this.frameWidth,
    required this.frameHeight,
    required this.rows,
    required this.columns,
    required List<int> frameDurationsMs,
    List<String> panelIds = const <String>[],
  }) : frameDurationsMs = UnmodifiableListView<int>(
         List<int>.from(frameDurationsMs),
       ),
       panelIds = UnmodifiableListView<String>(List<String>.from(panelIds)) {
    if (frameWidth <= 0 || frameHeight <= 0) {
      throw ArgumentError('SeekFrameVariant dimensions must be positive');
    }
    if (rows <= 0 || columns <= 0) {
      throw ArgumentError('SeekFrameVariant rows and columns must be positive');
    }
  }

  final String id;
  final String urlTemplate;
  final String mimeType;
  final int frameWidth;
  final int frameHeight;
  final int rows;
  final int columns;
  final List<int> frameDurationsMs;
  final List<String> panelIds;

  int get framesPerPanel => rows * columns;

  @override
  List<Object?> get props => <Object?>[
    id,
    urlTemplate,
    mimeType,
    frameWidth,
    frameHeight,
    rows,
    columns,
    frameDurationsMs,
    panelIds,
  ];
}

/// Domain seek-frame collection mirroring `p199p.qe31`.
@immutable
final class SeekFrameCollection extends Equatable {
  SeekFrameCollection({
    required List<SeekFrameVariant> variants,
  }) : variants = UnmodifiableListView<SeekFrameVariant>(
         List<SeekFrameVariant>.from(variants),
       );

  final List<SeekFrameVariant> variants;

  bool get isEmpty => variants.isEmpty;
  bool get isNotEmpty => variants.isNotEmpty;

  @override
  List<Object?> get props => <Object?>[variants];
}

/// Resolved sprite tile coordinate request mirroring `p199p.td31` / `ht81` input.
@immutable
final class SeekFrameTileRequest extends Equatable {
  const SeekFrameTileRequest({
    required this.spriteUrl,
    required this.col,
    required this.row,
    required this.cols,
    required this.rows,
    required this.tileWidth,
    required this.tileHeight,
    required this.snappedTimestampMs,
    required this.frameIndex,
    required this.panelIndex,
  });

  final String spriteUrl;
  final int col;
  final int row;
  final int cols;
  final int rows;
  final int tileWidth;
  final int tileHeight;
  final int snappedTimestampMs;
  final int frameIndex;
  final int panelIndex;

  @override
  List<Object?> get props => <Object?>[
    spriteUrl,
    col,
    row,
    cols,
    rows,
    tileWidth,
    tileHeight,
    snappedTimestampMs,
    frameIndex,
    panelIndex,
  ];
}
