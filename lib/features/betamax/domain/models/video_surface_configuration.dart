/// Video surface configuration enum mirroring `p199p.mql` / `p199p.j3h1`.
enum VideoSurfaceConfiguration {
  nowPlayingBar('now-playing-bar', false),
  nowPlayingSidebar('now-playing-sidebar', false),
  fullscreen('fullscreen', true),
  nowPlayingView('now-playing-view', true),
  nowPlayingViewVerticalPortrait('now-playing-view-vertical-portrait', true),
  pictureInPicture('picture-in-picture', false),
  stickyHeader('sticky-header', false);

  const VideoSurfaceConfiguration(this.identifier, this.supportsSubtitles);

  /// Exact wire identifier sent in `PlayerState.video_surface` and QoS telemetry.
  final String identifier;

  /// Exact `mql.mo54109a()` subtitle-rendering capability flag.
  final bool supportsSubtitles;

  static VideoSurfaceConfiguration fromIdentifier(String identifier) {
    for (final config in VideoSurfaceConfiguration.values) {
      if (config.identifier == identifier) {
        return config;
      }
    }
    throw FormatException(
      'Unknown VideoSurfaceConfiguration identifier: "$identifier"',
    );
  }
}
