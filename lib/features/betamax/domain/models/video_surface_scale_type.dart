/// Video surface scaling mode mirroring `p199p.q3h1`.
enum VideoSurfaceScaleType {
  aspectFit(16),
  aspectFill(32),
  aspectFillDisplayAr(48),
  stretch(64);

  const VideoSurfaceScaleType(this.code);

  final int code;

  static VideoSurfaceScaleType fromCode(int code) {
    for (final scaleType in VideoSurfaceScaleType.values) {
      if (scaleType.code == code) {
        return scaleType;
      }
    }
    throw FormatException('Unknown VideoSurfaceScaleType code: $code');
  }
}
