/// ExoPlayer playback state enum mirroring `p199p.cis0` (`Player.STATE_*`).
enum ExoPlaybackState {
  idle(1),
  buffering(2),
  ready(3),
  ended(4);

  const ExoPlaybackState(this.code);

  final int code;

  static ExoPlaybackState fromCode(int code) {
    for (final state in ExoPlaybackState.values) {
      if (state.code == code) {
        return state;
      }
    }
    throw FormatException('Unknown ExoPlaybackState code: $code');
  }
}
