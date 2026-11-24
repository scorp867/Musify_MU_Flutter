/// Video surface priority enum mirroring `p199p.o3h1`.
enum VideoSurfacePriority implements Comparable<VideoSurfacePriority> {
  low(0),
  medium(1),
  high(2);

  const VideoSurfacePriority(this.level);

  final int level;

  @override
  int compareTo(VideoSurfacePriority other) => level.compareTo(other.level);
}
