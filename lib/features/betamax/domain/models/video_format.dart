import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Active video track format mirroring `p199p.eqg1`.
@immutable
final class VideoFormat extends Equatable {
  const VideoFormat({
    required this.bitrate,
    required this.width,
    required this.height,
    required this.frameRate,
    this.codec,
  });

  final int bitrate;
  final int width;
  final int height;
  final double frameRate;
  final String? codec;

  @override
  List<Object?> get props => <Object?>[bitrate, width, height, frameRate, codec];
}
