/// Playback source classification mirroring `p199p.dz91`.
enum PlaybackSource {
  unknown('unknown'),
  local('local'),
  live('live'),
  offline('offline'),
  cache('cache'),
  onDemand('on_demand');

  const PlaybackSource(this.wireValue);

  final String wireValue;
}
