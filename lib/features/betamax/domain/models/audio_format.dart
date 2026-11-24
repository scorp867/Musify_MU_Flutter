import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Active audio track format mirroring `p199p.mf7`.
@immutable
final class AudioFormat extends Equatable {
  AudioFormat({
    required this.bitrate,
    this.mimeType,
    this.codec,
    List<int> availableBitrates = const <int>[],
  }) : availableBitrates = UnmodifiableListView<int>(
         List<int>.from(availableBitrates),
       );

  final int bitrate;
  final String? mimeType;
  final String? codec;
  final List<int> availableBitrates;

  @override
  List<Object?> get props => <Object?>[
    bitrate,
    mimeType,
    codec,
    availableBitrates,
  ];
}
