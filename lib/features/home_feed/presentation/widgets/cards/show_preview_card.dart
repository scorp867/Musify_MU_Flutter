import 'dart:developer' as dev;
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:musify_mu/core/color/color_extraction_service.dart';
import 'package:musify_mu/core/navigation/spotify_uri_navigator.dart';
import 'package:musify_mu/core/offline/presentation/widgets/offline_download_badge.dart';
import 'package:musify_mu/core/offline/presentation/widgets/offline_track_card_fader.dart';
import 'package:musify_mu/core/widgets/app_network_image.dart';
import 'package:musify_mu/features/home_feed/domain/models/spotify_entity.dart';
import 'package:musify_mu/features/home_feed/presentation/extensions/spotify_entity_presentation.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';

/// Renders a podcast show preview card matching Spotify Android layout:
///   ┌────────────────────────────────────────────────────────┐
///   │ [88x88 Art]  Show Title (max 2 lines)                ⋮ │
///   │              Publisher / Host                          │
///   │                                                        │
///   │ Show description preview (optional)                    │
///   │                                                        │
///   │ [🔊 Preview show]                              ⊕   ▶   │
///   └────────────────────────────────────────────────────────┘
class ShowPreviewCard extends StatefulWidget {
  final SpotifyEntity item;

  const ShowPreviewCard({super.key, required this.item});

  @override
  State<ShowPreviewCard> createState() => _ShowPreviewCardState();
}

class _ShowPreviewCardState extends State<ShowPreviewCard> {
  Color? _extractedColor;
  String? _activeColorUrl;

  @override
  void initState() {
    super.initState();
    _resolveColor();
  }

  @override
  void didUpdateWidget(ShowPreviewCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.cardImageUrl != widget.item.cardImageUrl ||
        oldWidget.item.previewImageUrl != widget.item.previewImageUrl ||
        oldWidget.item.backgroundColorHex != widget.item.backgroundColorHex) {
      _extractedColor = null;
      _activeColorUrl = null;
      _resolveColor();
    }
  }

  void _resolveColor() {
    final colorHex = widget.item.backgroundColorHex;
    if (colorHex != null && colorHex.isNotEmpty) {
      _activeColorUrl = null;
      _extractedColor = null;
      return;
    }

    final url = widget.item.cardImageUrl ?? widget.item.previewImageUrl;
    if (url == null || url.isEmpty) {
      _activeColorUrl = null;
      _extractedColor = null;
      return;
    }
    _activeColorUrl = url;

    ColorExtractionService? service;
    try {
      service = context.read<ColorExtractionService>();
    } catch (e, stack) {
      dev.log('Failed to read ColorExtractionService: $e', name: 'ShowPreviewCard', error: e, stackTrace: stack);
    }

    if (service != null) {
      final cached = service.getCached(url);
      if (cached != null) {
        _extractedColor = _sanitizeColor(cached.primary);
        return;
      }

      service.extractFromUrl(url).then((color) {
        if (mounted && _activeColorUrl == url) {
          setState(() {
            _extractedColor = _sanitizeColor(color.primary);
          });
        }
      }).catchError((e, stack) {
        dev.log('Failed to extract color from url: $e', name: 'ShowPreviewCard', error: e, stackTrace: stack);
      });
    }
  }

  static Color _sanitizeColor(Color color) {
    final hsl = HSLColor.fromColor(color);
    if (hsl.hue >= 260 && hsl.hue <= 325) {
      final newSat = hsl.saturation * 0.7;
      final clampedSat = newSat > 1.0 ? 1.0 : (newSat < 0.0 ? 0.0 : newSat);
      return hsl
          .withHue(230)
          .withSaturation(clampedSat)
          .toColor();
    }
    return color;
  }

  Color _cardBackgroundColor() {
    if (widget.item.backgroundColorHex != null &&
        widget.item.backgroundColorHex!.isNotEmpty) {
      try {
        final hex = widget.item.backgroundColorHex!.replaceAll('#', '').trim();
        final String argbHex;
        if (hex.length == 6) {
          argbHex = 'FF$hex';
        } else if (hex.length == 8) {
          argbHex = '${hex.substring(6, 8)}${hex.substring(0, 6)}';
        } else {
          argbHex = hex;
        }
        final base = Color(int.parse(argbHex, radix: 16));
        return Color.lerp(base, const Color(0xFF1E1E1E), 0.7) ?? const Color(0xFF282828);
      } catch (e, stack) {
        dev.log('Failed to parse hex color: $e', name: 'ShowPreviewCard', error: e, stackTrace: stack);
      }
    }
    if (_extractedColor != null) {
      return Color.lerp(_extractedColor!, const Color(0xFF1E1E1E), 0.7) ??
          const Color(0xFF282828);
    }
    return const Color(0xFF282828);
  }

  void _playWithMetadata() {
    final previewTrait = widget.item.getTrait<PreviewCardTrait>();
    final title = widget.item.cardTitle.isNotEmpty
        ? widget.item.cardTitle
        : (previewTrait?.title.isNotEmpty == true ? previewTrait!.title : 'Show');
    final artworkUrl = widget.item.cardImageUrl ??
        widget.item.previewImageUrl ??
        previewTrait?.imageUrl;
    final track = ContextTrack.builder(widget.item.uri)
        .metadata({
          ContextTrackMetadata.keyTitle: title,
          ContextTrackMetadata.keyArtistName: widget.item.cardSubtitle,
          if (artworkUrl != null && artworkUrl.isNotEmpty)
            ContextTrackMetadata.keyImageUrl: artworkUrl,
        })
        .build();
    SpotifyUriNavigator.playUri(context, widget.item.uri, track: track);
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final previewTrait = item.getTrait<PreviewCardTrait>();
    final simpleTrait = item.getTrait<SimpleCardTrait>();

    final title = item.cardTitle.isNotEmpty
        ? item.cardTitle
        : (previewTrait?.title.isNotEmpty == true
            ? previewTrait!.title
            : 'Show');

    final publisher = previewTrait?.creatorName.isNotEmpty == true
        ? previewTrait!.creatorName
        : (item.cardSubtitle.isNotEmpty
            ? item.cardSubtitle
            : (simpleTrait?.subtitle ?? 'Podcast'));

    final description = previewTrait?.description.isNotEmpty == true
        ? previewTrait!.description
        : '';

    final artworkUrl = item.cardImageUrl ??
        item.previewImageUrl ??
        previewTrait?.imageUrl;

    final bgColor = _cardBackgroundColor();

    return OfflineTrackCardFader.context(
      contextUri: widget.item.uri,
      child: GestureDetector(
        onTap: () => SpotifyUriNavigator.openUri(context, widget.item.uri),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: SizedBox(
                      width: 88,
                      height: 88,
                      child: artworkUrl != null && artworkUrl.isNotEmpty
                          ? AppNetworkImage(
                              imageUrl: artworkUrl,
                              fit: BoxFit.cover,
                              memCacheWidth: 176,
                              memCacheHeight: 176,
                              errorWidget: (_, _, _) => Container(
                                color: const Color(0xFF333333),
                                child: const Icon(
                                  Icons.podcasts,
                                  color: Colors.white24,
                                  size: 36,
                                ),
                              ),
                            )
                          : Container(
                              color: const Color(0xFF333333),
                              child: const Icon(
                                Icons.podcasts,
                                color: Colors.white24,
                                size: 36,
                              ),
                            ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Text(
                                title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                  height: 1.25,
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(
                              Icons.more_vert,
                              color: Colors.grey.shade400,
                              size: 20,
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            OfflineDownloadBadge.context(
                              contextUri: widget.item.uri,
                              padding: const EdgeInsets.only(right: 5),
                              size: 12,
                            ),
                            if (publisher.isNotEmpty)
                              Expanded(
                                child: Text(
                                  publisher,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Colors.grey.shade400,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),

              if (description.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  description,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.grey.shade300,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
              ],

              const SizedBox(height: 12),

              Row(
                children: [
                  GestureDetector(
                    onTap: _playWithMetadata,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.08),
                        border: Border.all(color: Colors.white.withValues(alpha: 0.3)),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.volume_up_outlined,
                            color: Colors.white.withValues(alpha: 0.9),
                            size: 16,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            previewTrait?.previewLabel.isNotEmpty == true
                                ? previewTrait!.previewLabel
                                : 'Preview show',
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.9),
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const Spacer(),
                  Icon(
                    Icons.add_circle_outline_rounded,
                    color: Colors.white.withValues(alpha: 0.8),
                    size: 26,
                  ),
                  const SizedBox(width: 14),
                  GestureDetector(
                    onTap: _playWithMetadata,
                    child: Container(
                      width: 36,
                      height: 36,
                      decoration: const BoxDecoration(
                        color: Colors.white,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.play_arrow_rounded,
                        color: Colors.black,
                        size: 24,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
