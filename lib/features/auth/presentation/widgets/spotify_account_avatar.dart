import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

/// Circular Spotify-styled user avatar with bounded decoded image dimensions
/// (`memCacheWidth`/`memCacheHeight`) and a clean non-purple initial fallback.
class SpotifyAccountAvatar extends StatelessWidget {
  final String? avatarUrl;
  final String displayName;
  final double size;
  final int? avatarColor;
  final Color fallbackBackgroundColor;

  const SpotifyAccountAvatar({
    super.key,
    required this.avatarUrl,
    required this.displayName,
    required this.size,
    this.avatarColor,
    this.fallbackBackgroundColor = const Color(0xFF535353),
  });

  Color _resolveBackgroundColor() {
    if (avatarColor case final rawColor?) {
      return Color(rawColor | 0xFF000000);
    }
    return fallbackBackgroundColor;
  }

  String? _resolveInitial() {
    final trimmed = displayName.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    return trimmed.characters.first.toUpperCase();
  }

  Widget _buildFallback() {
    final initial = _resolveInitial();
    final fontSize = size * 0.42;

    return ColoredBox(
      color: _resolveBackgroundColor(),
      child: Center(
        child: switch (initial) {
          final String letter => Text(
              letter,
              maxLines: 1,
              style: TextStyle(
                color: const Color(0xFFFFFFFF),
                fontSize: fontSize,
                fontWeight: FontWeight.w700,
                height: 1.0,
              ),
            ),
          null => Icon(
              Icons.person,
              color: const Color(0xFFFFFFFF),
              size: size * 0.5,
            ),
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final fallback = _buildFallback();
    final trimmedUrl = avatarUrl?.trim();
    final cacheDimension = (size * 3).round();

    return SizedBox.square(
      dimension: size,
      child: ClipOval(
        child: switch (trimmedUrl) {
          final String url when url.isNotEmpty => CachedNetworkImage(
              imageUrl: url,
              width: size,
              height: size,
              fit: BoxFit.cover,
              memCacheWidth: cacheDimension,
              memCacheHeight: cacheDimension,
              placeholder: (_, _) => fallback,
              errorWidget: (_, _, _) => fallback,
            ),
          _ => fallback,
        },
      ),
    );
  }
}
