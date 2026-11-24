import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Video bitrate & resolution ceiling mirroring `p199p.o2h1`.
@immutable
final class VideoBitrate extends Equatable implements Comparable<VideoBitrate> {
  VideoBitrate({
    required this.maxBitrateBps,
    this.maxWidth,
    this.maxHeight,
  }) {
    if (maxBitrateBps <= 0) {
      throw ArgumentError.value(
        maxBitrateBps,
        'maxBitrateBps',
        'maxBitrateBps must be positive',
      );
    }
    final width = maxWidth;
    if (width != null && width <= 0) {
      throw ArgumentError.value(
        width,
        'maxWidth',
        'maxWidth must be positive when specified',
      );
    }
    final height = maxHeight;
    if (height != null && height <= 0) {
      throw ArgumentError.value(
        height,
        'maxHeight',
        'maxHeight must be positive when specified',
      );
    }
  }

  final int maxBitrateBps;
  final int? maxWidth;
  final int? maxHeight;

  @override
  int compareTo(VideoBitrate other) {
    final bitrateCmp = maxBitrateBps.compareTo(other.maxBitrateBps);
    if (bitrateCmp != 0) {
      return bitrateCmp;
    }
    final thisPixels = (maxWidth ?? 0) * (maxHeight ?? 0);
    final otherPixels = (other.maxWidth ?? 0) * (other.maxHeight ?? 0);
    return thisPixels.compareTo(otherPixels);
  }

  @override
  List<Object?> get props => <Object?>[maxBitrateBps, maxWidth, maxHeight];
}
