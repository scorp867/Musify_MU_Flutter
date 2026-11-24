import 'package:flutter/material.dart';
import 'package:musify_mu/features/auth/domain/entities/saved_account.dart';
import 'package:musify_mu/features/auth/presentation/widgets/spotify_account_avatar.dart';

/// Collapsed FacePile accessory matching Spotify Android's
/// `AccountSwitcherFacePileElement` (`vde.java:365-390`, `ubh.java:419-441`,
/// `lo6.java:122-155`, `bhw.java:156-175`):
/// - Circle diameter: `32.0dp` (`zdw.Small`)
/// - Up to 2 other saved account avatars + optional `32.0dp` Plus circle
///   (`#1AFFFFFF` fill + `16.0dp` Plus icon)
/// - Reversed stacking order so the Plus circle sits frontmost/rightmost and
///   avatars stack behind it
/// - Horizontal overlap: `4.8dp` (`15%` of `32dp` -> `27.2dp` step)
/// - Cutout moat between circles: `2.24dp` (`7%` of `32dp`) transparent clip
///   cutout so the surface behind shows cleanly between overlapping circles
class SpotifyFacePile extends StatelessWidget {
  static const double circleDiameter = 32.0;
  static const double overlap = 4.8;
  static const double horizontalStep = circleDiameter - overlap; // 27.2dp
  static const double cutoutMoat = 2.24;
  static const int maxVisibleAvatars = 2;

  final List<SavedAccount> otherAccounts;
  final bool showPlusBadge;

  const SpotifyFacePile({
    super.key,
    required this.otherAccounts,
    this.showPlusBadge = true,
  });

  @override
  Widget build(BuildContext context) {
    final visibleAccounts = otherAccounts.length > maxVisibleAvatars
        ? otherAccounts.sublist(0, maxVisibleAvatars)
        : otherAccounts;

    final int totalCircles = visibleAccounts.length + (showPlusBadge ? 1 : 0);
    if (totalCircles == 0) {
      return const SizedBox.shrink();
    }

    final totalWidth = circleDiameter + (totalCircles - 1) * horizontalStep;

    // Build items left-to-right from back to front:
    // index 0..visibleAccounts.length-1 are avatars (farthest back on the left),
    // last index (rightmost) is the Plus badge sitting frontmost.
    final children = <Widget>[];
    for (int i = 0; i < visibleAccounts.length; i++) {
      final account = visibleAccounts[i];
      final hasFrontNeighbor = (i + 1) < totalCircles;
      Widget avatar = SpotifyAccountAvatar(
        key: ValueKey<String>('facepile_${account.userId}'),
        avatarUrl: account.avatarUrl,
        displayName: account.displayName,
        size: circleDiameter,
        avatarColor: account.avatarColor,
      );

      if (hasFrontNeighbor) {
        avatar = ClipPath(
          clipper: const _FacePileMoatClipper(
            diameter: circleDiameter,
            step: horizontalStep,
            moat: cutoutMoat,
          ),
          child: avatar,
        );
      }

      children.add(
        Positioned(
          left: i * horizontalStep,
          top: 0.0,
          child: avatar,
        ),
      );
    }

    if (showPlusBadge) {
      children.add(
        Positioned(
          left: visibleAccounts.length * horizontalStep,
          top: 0.0,
          child: Container(
            key: const ValueKey<String>('facepile_plus_badge'),
            width: circleDiameter,
            height: circleDiameter,
            decoration: const BoxDecoration(
              color: Color(0x1AFFFFFF),
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: const Icon(
              Icons.add,
              size: 16.0,
              color: Color(0xFFB3B3B3),
            ),
          ),
        ),
      );
    }

    return SizedBox(
      width: totalWidth,
      height: circleDiameter,
      child: Stack(
        clipBehavior: Clip.none,
        children: children,
      ),
    );
  }
}

/// Cuts a transparent crescent moat of width [moat] where the front neighbor
/// circle at `x + step` overlaps this circle, matching Spotify Compose's
/// `BlendMode.Clear` offscreen cutout (`bhw.java:158-174`).
class _FacePileMoatClipper extends CustomClipper<Path> {
  final double diameter;
  final double step;
  final double moat;

  const _FacePileMoatClipper({
    required this.diameter,
    required this.step,
    required this.moat,
  });

  @override
  Path getClip(Size size) {
    final radius = diameter / 2.0;
    final circlePath = Path()
      ..addOval(Rect.fromLTWH(0.0, 0.0, diameter, diameter));
    final frontCutoutPath = Path()
      ..addOval(
        Rect.fromCircle(
          center: Offset(radius + step, radius),
          radius: radius + moat,
        ),
      );
    return Path.combine(PathOperation.difference, circlePath, frontCutoutPath);
  }

  @override
  bool shouldReclip(covariant _FacePileMoatClipper oldClipper) =>
      oldClipper.diameter != diameter ||
      oldClipper.step != step ||
      oldClipper.moat != moat;
}
