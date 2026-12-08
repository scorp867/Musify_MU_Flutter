library;

import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../../../app/di/injection.dart';
import '../../../../core/offline/application/offline_availability_cubit.dart';
import '../../../../core/offline/domain/services/offline_download_manager.dart';
import '../../../../core/offline/presentation/widgets/offline_download_badge.dart';
import '../../../../core/offline/presentation/widgets/offline_download_button.dart';
import '../../../../core/offline/presentation/widgets/offline_track_card_fader.dart';
import '../../../../core/ui/icons/spotify_encore_icons.dart';
import '../../../../core/widgets/app_network_image.dart';
import '../../domain/models/playlist_item.dart';
import '../extensions/track_item_metadata_presentation.dart';
import 'spotify_swipe_to_queue.dart';

/// 1:1 replica of Spotify's Playlist entity row components
/// (`layout_default_track_row.xml`, `preview_episode_row_playlist_all_songs.xml`, `show_complex_row_search_layout.xml`, `bqa1.java`).
///
/// Features:
/// 1. Authentic Swipe-to-Queue (`bqa1.java`) with 25% trigger threshold, 45% drag clamp,
///    fading green background with playlist_add icon, haptic pulse, and spring snap-back.
/// 2. Multi-Entity Rendering Support:
///    - Track: 48x48 art, 1-line title, 3-bar animated equalizer, download badge, explicit "E" badge, artists string, more button.
///    - Podcast Episode: 64x64 art with play overlay, 2-line title, show name, 2-line description excerpt,
///      publish date, progress bar if listened, and quick action bar (32dp play, add, download, more).
///    - Podcast Show: 64x64 art, 2-line show title, "Podcast • Publisher" subtitle, description, more button.
/// 3. Performance Optimization:
///    - Memory-bounded image decoding via [AppNetworkImage] (memCacheWidth/Height: 96 for track, 128 for podcast)
///    - Cached bitmap recycling to prevent GPU stalls and eliminate scrolling jank.
class PlaylistTrackTile extends StatelessWidget {
  final PlaylistItem item;
  final bool isActiveTrack;
  final bool isPlaying;
  final VoidCallback onTap;
  final VoidCallback onMoreTapped;
  final VoidCallback? onSwipeToQueue;

  const PlaylistTrackTile({
    super.key,
    required this.item,
    required this.isActiveTrack,
    required this.isPlaying,
    required this.onTap,
    required this.onMoreTapped,
    this.onSwipeToQueue,
  });

  @override
  Widget build(BuildContext context) {
    final Widget tileContent = switch (item.itemType) {
      PlaylistItemType.episode => _buildEpisodeTile(context),
      PlaylistItemType.show => _buildShowTile(context),
      PlaylistItemType.track => _buildTrackTile(context),
    };

    final Widget fadedTile = item.itemType == PlaylistItemType.show
        ? OfflineTrackCardFader.context(
            contextUri: item.uri,
            legacyIsDownloaded: item.isDownloaded,
            isPlayable: item.isPlayable,
            child: tileContent,
          )
        : OfflineTrackCardFader.track(
            trackUri: item.uri,
            fallbackPlayability: item.offlinePlayability,
            fallbackItemState: item.offlineItemState,
            legacyIsDownloaded: item.isDownloaded,
            isPlayable: item.isPlayable,
            child: tileContent,
          );

    return SpotifySwipeToQueue(
      onSwipeToQueue: onSwipeToQueue,
      child: fadedTile,
    );
  }

  // =========================================================================
  // 1. Standard Music Track Row (layout_default_track_row.xml & e83.java)
  // =========================================================================
  Widget _buildTrackTile(BuildContext context) {
    final titleColor = isActiveTrack ? const Color(0xFF1DB954) : Colors.white;

    return InkWell(
      onTap: onTap,
      onLongPress: onMoreTapped,
      splashColor: const Color(0x33FFFFFF),
      highlightColor: const Color(0x1FFFFFFF),
      child: Container(
        constraints: const BoxConstraints(minHeight: 56),
        padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
        child: Row(
          children: [
            // 1. Track Artwork (48x48 rounded 4px matching layout_default_track_row.xml)
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: const Color(0xFF282828),
                borderRadius: BorderRadius.circular(4),
              ),
              clipBehavior: Clip.antiAlias,
              child: item.thumbnailUrl.isNotEmpty
                  ? AppNetworkImage(
                      imageUrl: item.thumbnailUrl,
                      width: 48,
                      height: 48,
                      fit: BoxFit.cover,
                      memCacheWidth: 96,
                      memCacheHeight: 96,
                      errorWidget: (context, error, stackTrace) =>
                          _buildPlaceholderCover(
                        SpotifyIcon.track(
                          size: 24,
                          color: const Color(0xFF535353),
                        ),
                      ),
                    )
                  : _buildPlaceholderCover(
                      SpotifyIcon.track(
                        size: 24,
                        color: const Color(0xFF535353),
                      ),
                    ),
            ),
            const SizedBox(width: 12),

            // 2. Metadata Column (Title, Equalizer, Badges, Artists)
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      // Active Playing 3-Bar Animated Equalizer Indicator
                      if (isActiveTrack) ...[
                        Padding(
                          padding: const EdgeInsets.only(right: 6.0),
                          child: _AnimatedEqualizer(isPlaying: isPlaying),
                        ),
                      ],
                      Expanded(
                        child: Text(
                          item.title.isNotEmpty ? item.title : 'Unknown Track',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: titleColor,
                            fontSize: 15,
                            fontWeight: isActiveTrack ? FontWeight.w700 : FontWeight.w500,
                            letterSpacing: -0.2,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Row(
                    children: [
                      // Download Status Badge (p3u.Downloaded -> circular green arrow)
                      OfflineDownloadBadge.track(
                        trackUri: item.uri,
                        fallbackItemState: item.offlineItemState,
                        legacyIsDownloaded: item.isDownloaded,
                        padding: const EdgeInsets.only(right: 5.0),
                        size: 13.0,
                      ),

                      // Explicit "E" Badge (s9l.Explicit -> ic_explicit.xml)
                      if (item.isExplicit) ...[
                        Padding(
                          padding: const EdgeInsets.only(right: 6.0),
                          child: SpotifyIcon.explicit(
                            color: const Color(0xFFB3B3B3),
                            size: 12,
                          ),
                        ),
                      ],

                      // Subtitle / Artists String
                      Expanded(
                        child: Text(
                          item.subtitle.isNotEmpty
                              ? item.subtitle
                              : (item.addedBy.isNotEmpty ? item.addedBy : 'Spotify'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Color(0xFFB3B3B3),
                            fontSize: 13,
                            fontWeight: FontWeight.w400,
                            letterSpacing: -0.1,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),

            // 3. More Options Icon Button (44dp touch area)
            SizedBox(
              width: 44,
              height: 44,
              child: IconButton(
                icon: SpotifyIcon.more(
                  color: const Color(0xFFB3B3B3),
                  size: 20,
                ),
                onPressed: onMoreTapped,
                padding: EdgeInsets.zero,
                tooltip: 'More options',
              ),
            ),
          ],
        ),
      ),
    );
  }

  // =========================================================================
  // 2. Podcast Episode Row (preview_episode_row_playlist_all_songs.xml)
  // =========================================================================
  Widget _buildEpisodeTile(BuildContext context) {
    final titleColor = isActiveTrack ? const Color(0xFF1DB954) : Colors.white;
    final hasListenedProgress = item.playbackPositionMs > 0 && item.durationMs > 0;
    double progressFraction = 0.0;
    if (hasListenedProgress) {
      final rawFraction = item.playbackPositionMs / item.durationMs;
      if (rawFraction < 0.0) {
        progressFraction = 0.0;
      } else if (rawFraction > 1.0) {
        progressFraction = 1.0;
      } else {
        progressFraction = rawFraction;
      }
    }

    return InkWell(
      onTap: onTap,
      onLongPress: onMoreTapped,
      splashColor: const Color(0x33FFFFFF),
      highlightColor: const Color(0x1FFFFFFF),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 10.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Top Section: 64x64 Artwork + Title & Show Subtitle
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 64x64 Episode Artwork with 4dp rounded corners
                Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    color: const Color(0xFF282828),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: item.thumbnailUrl.isNotEmpty
                            ? AppNetworkImage(
                                imageUrl: item.thumbnailUrl,
                                width: 64,
                                height: 64,
                                fit: BoxFit.cover,
                                memCacheWidth: 128,
                                memCacheHeight: 128,
                                errorWidget: (context, error, stackTrace) =>
                                    _buildPlaceholderCover(
                                  SpotifyIcon.podcasts(
                                    size: 24,
                                    color: const Color(0xFF535353),
                                  ),
                                ),
                              )
                            : _buildPlaceholderCover(
                                SpotifyIcon.podcasts(
                                  size: 24,
                                  color: const Color(0xFF535353),
                                ),
                              ),
                      ),
                      if (isActiveTrack)
                        Positioned.fill(
                          child: Container(
                            color: const Color(0x80000000),
                            child: Center(
                              child: _AnimatedEqualizer(isPlaying: isPlaying),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),

                // Episode Title (up to 2 lines) and Show Name
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.title.isNotEmpty ? item.title : 'Unknown Episode',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: titleColor,
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          height: 1.25,
                          letterSpacing: -0.2,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        item.showName.isNotEmpty
                            ? item.showName
                            : (item.subtitle.isNotEmpty ? item.subtitle : 'Podcast'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Color(0xFFB3B3B3),
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),

            // Description Excerpt (EpisodeRowDescriptionView)
            if (item.description.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                item.description,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Color(0xFFA7A7A7),
                  fontSize: 13,
                  height: 1.35,
                ),
              ),
            ],

            // Metadata: Date + Duration + Progress Bar + Quick Action Row
            const SizedBox(height: 8),
            Row(
              children: [
                // Explicit Badge
                if (item.isExplicit) ...[
                  Padding(
                    padding: const EdgeInsets.only(right: 6.0),
                    child: SpotifyIcon.explicit(
                      color: const Color(0xFFB3B3B3),
                      size: 12,
                    ),
                  ),
                ],

                // Published Date & Duration telemetry
                Text(
                  _buildEpisodeTelemetryString(),
                  style: const TextStyle(
                    color: Color(0xFFB3B3B3),
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),

                const Spacer(),

                // Episode Row Quick Actions Section (EpisodeRowQuickActionSectionView)
                // 1. Play circle button (32x32)
                InkWell(
                  onTap: onTap,
                  customBorder: const CircleBorder(),
                  child: Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: isActiveTrack && isPlaying
                          ? const Color(0xFF1DB954)
                          : const Color(0x1AFFFFFF),
                      border: Border.all(
                        color: isActiveTrack && isPlaying
                            ? const Color(0xFF1DB954)
                            : const Color(0x33FFFFFF),
                        width: 1.0,
                      ),
                    ),
                    child: Center(
                      child: isActiveTrack && isPlaying
                          ? SpotifyIcon.pause(
                              color: Colors.black,
                              size: 14,
                            )
                          : SpotifyIcon.play(
                              color: Colors.white,
                              size: 14,
                            ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),

                // 2. Add to Your Episodes (+) Button
                SizedBox(
                  width: 36,
                  height: 36,
                  child: IconButton(
                    icon: SpotifyIcon.plusCircle(
                      color: const Color(0xFFB3B3B3),
                      size: 22,
                    ),
                    onPressed: () {},
                    padding: EdgeInsets.zero,
                    tooltip: 'Save episode',
                  ),
                ),
                const SizedBox(width: 4),

                // 3. Download Episode Button
                _buildEpisodeDownloadButton(context),
                const SizedBox(width: 4),

                // 4. More Options Button
                SizedBox(
                  width: 36,
                  height: 36,
                  child: IconButton(
                    icon: SpotifyIcon.more(
                      color: const Color(0xFFB3B3B3),
                      size: 20,
                    ),
                    onPressed: onMoreTapped,
                    padding: EdgeInsets.zero,
                    tooltip: 'More options',
                  ),
                ),
              ],
            ),

            // Mini playback progress bar if episode was partially listened
            if (hasListenedProgress) ...[
              const SizedBox(height: 6),
              ClipRRect(
                borderRadius: BorderRadius.circular(1.5),
                child: SizedBox(
                  height: 3.0,
                  child: LinearProgressIndicator(
                    value: progressFraction,
                    backgroundColor: const Color(0xFF383838),
                    valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF1DB954)),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // =========================================================================
  // 3. Podcast Show Row (show_complex_row_search_layout.xml)
  // =========================================================================
  Widget _buildShowTile(BuildContext context) {
    return InkWell(
      onTap: onTap,
      onLongPress: onMoreTapped,
      splashColor: const Color(0x33FFFFFF),
      highlightColor: const Color(0x1FFFFFFF),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
        child: Row(
          children: [
            // 64x64 Show Artwork
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: const Color(0xFF282828),
                borderRadius: BorderRadius.circular(4),
              ),
              clipBehavior: Clip.antiAlias,
              child: item.thumbnailUrl.isNotEmpty
                  ? AppNetworkImage(
                      imageUrl: item.thumbnailUrl,
                      width: 64,
                      height: 64,
                      fit: BoxFit.cover,
                      memCacheWidth: 128,
                      memCacheHeight: 128,
                      errorWidget: (context, error, stackTrace) =>
                          _buildPlaceholderCover(
                        SpotifyIcon.podcasts(
                          size: 24,
                          color: const Color(0xFF535353),
                        ),
                      ),
                    )
                  : _buildPlaceholderCover(
                      SpotifyIcon.podcasts(
                        size: 24,
                        color: const Color(0xFF535353),
                      ),
                    ),
            ),
            const SizedBox(width: 12),

            // Show Title & Publisher Metadata
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    item.title.isNotEmpty ? item.title : 'Unknown Show',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      height: 1.25,
                      letterSpacing: -0.2,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    'Podcast • ${item.subtitle.isNotEmpty ? item.subtitle : 'Spotify'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFB3B3B3),
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  if (item.description.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      item.description,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFFA7A7A7),
                        fontSize: 12,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),

            // More Options Button
            SizedBox(
              width: 44,
              height: 44,
              child: IconButton(
                icon: SpotifyIcon.more(
                  color: const Color(0xFFB3B3B3),
                  size: 20,
                ),
                onPressed: onMoreTapped,
                padding: EdgeInsets.zero,
                tooltip: 'More options',
              ),
            ),
          ],
        ),
      ),
    );
  }

  // =========================================================================
  // Helpers
  // =========================================================================
  String _buildEpisodeTelemetryString() {
    final parts = <String>[];
    if (item.publishDate.isNotEmpty) {
      parts.add(item.publishDate);
    }
    if (item.durationMs > 0) {
      final totalMin = (item.durationMs / 60000).round();
      if (totalMin >= 60) {
        final hours = totalMin ~/ 60;
        final mins = totalMin % 60;
        parts.add('${hours}h ${mins}min');
      } else {
        parts.add('$totalMin min');
      }
    }
    return parts.isNotEmpty ? parts.join(' • ') : 'Episode';
  }

  Widget _buildEpisodeDownloadButton(BuildContext context) {
    final cubit = readOptionalOfflineProvider<OfflineAvailabilityCubit>(context);
    if (cubit == null || item.uri.trim().isEmpty) {
      final effective = resolveEffectiveOfflineItemState(
        cubitState: const OfflineItemNotDownloaded(),
        sawCubitState: false,
        fallbackItemState: item.offlineItemState,
        legacyIsDownloaded: item.isDownloaded,
      );
      return OfflineDownloadButton(
        contextState: offlineContextStateFromItemState(effective),
        iconSize: 22.0,
        buttonSize: 36.0,
        onPressed: () => _handleEpisodeDownloadTapped(context, effective),
      );
    }

    return BlocSelector<OfflineAvailabilityCubit, OfflineAvailabilityState,
        OfflineItemState>(
      bloc: cubit,
      selector: (state) => state.itemStateFor(item.uri),
      builder: (context, cubitState) {
        final effective = resolveEffectiveOfflineItemState(
          cubitState: cubitState,
          sawCubitState: cubitState is! OfflineItemNotDownloaded,
          fallbackItemState: item.offlineItemState,
          legacyIsDownloaded: item.isDownloaded,
        );
        return OfflineDownloadButton(
          contextState: offlineContextStateFromItemState(effective),
          iconSize: 22.0,
          buttonSize: 36.0,
          onPressed: () => _handleEpisodeDownloadTapped(context, effective),
        );
      },
    );
  }

  void _handleEpisodeDownloadTapped(
    BuildContext context,
    OfflineItemState currentState,
  ) {
    final manager = readOptionalOfflineProvider<OfflineDownloadManager>(context) ??
        (getIt.isRegistered<OfflineDownloadManager>()
            ? getIt<OfflineDownloadManager>()
            : null);
    if (manager == null || item.uri.trim().isEmpty) return;

    final isActive = currentState is OfflineItemDownloaded ||
        currentState is OfflineItemDownloading ||
        currentState is OfflineItemWaiting ||
        currentState is OfflineItemWaitingForRedownload;
    if (isActive) {
      unawaited(manager.removeTrackDownload(item.uri));
    } else {
      unawaited(manager.downloadTrack(item.uri));
    }
  }

  Widget _buildPlaceholderCover(Widget icon) {
    return Container(
      color: const Color(0xFF282828),
      child: Center(child: icon),
    );
  }
}

/// 1:1 replica of Spotify's animated 3-bar playing equalizer indicator
/// (`PlayIndicatorView.java` & `a4d1.java`).
class _AnimatedEqualizer extends StatefulWidget {
  final bool isPlaying;

  const _AnimatedEqualizer({required this.isPlaying});

  @override
  State<_AnimatedEqualizer> createState() => _AnimatedEqualizerState();
}

class _AnimatedEqualizerState extends State<_AnimatedEqualizer>
    with TickerProviderStateMixin {
  late final AnimationController _controller1;
  late final AnimationController _controller2;
  late final AnimationController _controller3;

  late final Animation<double> _anim1;
  late final Animation<double> _anim2;
  late final Animation<double> _anim3;

  @override
  void initState() {
    super.initState();

    // Bar 1: 480ms cycle, height range 3-12dp
    _controller1 = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 480),
    );
    _anim1 = Tween<double>(begin: 3.0, end: 12.0).animate(
      CurvedAnimation(parent: _controller1, curve: Curves.easeInOutSine),
    );

    // Bar 2: 620ms cycle, height range 5-15dp
    _controller2 = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 620),
    );
    _anim2 = Tween<double>(begin: 5.0, end: 15.0).animate(
      CurvedAnimation(parent: _controller2, curve: Curves.easeInOutCubic),
    );

    // Bar 3: 530ms cycle, height range 4-13dp
    _controller3 = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 530),
    );
    _anim3 = Tween<double>(begin: 4.0, end: 13.0).animate(
      CurvedAnimation(parent: _controller3, curve: Curves.easeInOutQuad),
    );

    if (widget.isPlaying) {
      _startAnimations();
    }
  }

  void _startAnimations() {
    _controller1.repeat(reverse: true);
    _controller2.repeat(reverse: true);
    _controller3.repeat(reverse: true);
  }

  void _stopAnimations() {
    _controller1.stop();
    _controller2.stop();
    _controller3.stop();
  }

  @override
  void didUpdateWidget(covariant _AnimatedEqualizer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isPlaying != oldWidget.isPlaying) {
      if (widget.isPlaying) {
        _startAnimations();
      } else {
        _stopAnimations();
      }
    }
  }

  @override
  void dispose() {
    _controller1.dispose();
    _controller2.dispose();
    _controller3.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 14,
      height: 15,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          AnimatedBuilder(
            animation: _anim1,
            builder: (context, _) => _buildBar(_anim1.value),
          ),
          AnimatedBuilder(
            animation: _anim2,
            builder: (context, _) => _buildBar(_anim2.value),
          ),
          AnimatedBuilder(
            animation: _anim3,
            builder: (context, _) => _buildBar(_anim3.value),
          ),
        ],
      ),
    );
  }

  Widget _buildBar(double height) {
    return Container(
      width: 3.0,
      height: widget.isPlaying ? height : 8.0,
      decoration: BoxDecoration(
        color: const Color(0xFF1DB954),
        borderRadius: BorderRadius.circular(1.0),
      ),
    );
  }
}
