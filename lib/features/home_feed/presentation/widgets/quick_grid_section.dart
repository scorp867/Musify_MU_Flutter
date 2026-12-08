import 'package:flutter/material.dart';
import 'package:musify_mu/core/navigation/spotify_uri_navigator.dart';
import 'package:musify_mu/core/offline/presentation/widgets/offline_download_badge.dart';
import 'package:musify_mu/core/offline/presentation/widgets/offline_track_card_fader.dart';
import 'package:musify_mu/core/widgets/app_network_image.dart';
import 'package:musify_mu/features/home_feed/domain/models/spotify_entity.dart';
import 'package:musify_mu/features/home_feed/presentation/extensions/spotify_entity_presentation.dart';

/// 2-column compact grid — used for shortcuts (recently played quick access).
/// Mimics Spotify's top quick-access grid with small rectangular cards.
class QuickGridSection extends StatelessWidget {
  final String title;
  final List<SpotifyEntity> items;

  const QuickGridSection({
    super.key,
    required this.title,
    required this.items,
  });

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();

    final gridItems = items;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (title.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
            child: Text(
              title,
              style: const TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.bold,
                color: Colors.white,
                letterSpacing: -0.3,
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: ExcludeSemantics(
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: gridItems.map((item) => _QuickGridTile(item: item)).toList(),
            ),
          ),
        ),
      ],
    );
  }
}

class _QuickGridTile extends StatelessWidget {
  final SpotifyEntity item;
  const _QuickGridTile({required this.item});

  @override
  Widget build(BuildContext context) {
    final width = (MediaQuery.of(context).size.width - 40) / 2;
    final title = item.shortcutTitle;
    final imageUrl = item.shortcutImageUrl;
    final isSingleAudio = item.isSingleAudioEntity;

    final tile = GestureDetector(
      onTap: () => SpotifyUriNavigator.openUri(context, item.uri),
      child: Container(
        width: width,
        height: 56,
        decoration: BoxDecoration(
          color: const Color(0xFF282828),
          borderRadius: BorderRadius.circular(6),
        ),
        clipBehavior: Clip.antiAlias,
        child: Row(
          children: [
            // Thumbnail
            SizedBox(
              width: 56,
              height: 56,
              child: imageUrl != null
                  ? AppNetworkImage(
                      imageUrl: imageUrl,
                      fit: BoxFit.cover,
                      memCacheWidth: 112,
                      memCacheHeight: 112,
                      errorWidget: (_, _, _) => _placeholder(),
                    )
                  : _placeholder(),
            ),
            const SizedBox(width: 10),
            // Title
            Expanded(
              child: Text(
                title,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (isSingleAudio)
              OfflineDownloadBadge.track(
                trackUri: item.uri,
                padding: const EdgeInsets.only(left: 4),
                size: 12,
              )
            else
              OfflineDownloadBadge.context(
                contextUri: item.uri,
                padding: const EdgeInsets.only(left: 4),
                size: 12,
              ),
            const SizedBox(width: 8),
          ],
        ),
      ),
    );

    if (isSingleAudio) {
      return OfflineTrackCardFader.track(
        trackUri: item.uri,
        child: tile,
      );
    }
    return OfflineTrackCardFader.context(
      contextUri: item.uri,
      child: tile,
    );
  }

  Widget _placeholder() {
    return Container(
      color: const Color(0xFF383838),
      child: Icon(Icons.music_note, color: Colors.grey.shade600, size: 20),
    );
  }
}
