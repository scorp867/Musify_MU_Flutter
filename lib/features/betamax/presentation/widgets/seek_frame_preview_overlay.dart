import 'package:flutter/material.dart';

import '../../data/seekframe/seek_frame_model.dart';
import '../../data/seekframe/seek_frame_resolver.dart';
import '../theme/betamax_video_tokens.dart';

/// Factory building an [ImageProvider] for a resolved sprite sheet URL.
typedef SeekFrameImageProviderFactory = ImageProvider Function(String spriteUrl);

/// Seekbar thumbnail sprite preview & timestamp overlay mirroring Spotify's
/// `p199p/xd31.java`, `ce31.java` (50ms debounce), `ht81.java` (tile crop),
/// and `res/layout/seek_timestamp.xml`.
class SeekFramePreviewOverlay extends StatefulWidget {
  const SeekFramePreviewOverlay({
    required this.positionMs,
    this.resolver,
    this.targetSize = defaultTargetSize,
    this.imageProviderFactory,
    super.key,
  });

  static const Size defaultTargetSize = Size(160.0, 90.0);

  final SeekFrameResolver? resolver;
  final int positionMs;
  final Size targetSize;
  final SeekFrameImageProviderFactory? imageProviderFactory;

  @override
  State<SeekFramePreviewOverlay> createState() =>
      _SeekFramePreviewOverlayState();
}

class _SeekFramePreviewOverlayState extends State<SeekFramePreviewOverlay> {
  SeekFrameTileRequest? _resolvedTile;

  @override
  void initState() {
    super.initState();
    _scheduleTileResolution();
  }

  @override
  void didUpdateWidget(covariant SeekFramePreviewOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.resolver, widget.resolver)) {
      oldWidget.resolver?.cancelPending();
      _resolvedTile = null;
    }
    if (!identical(oldWidget.resolver, widget.resolver) ||
        oldWidget.positionMs != widget.positionMs ||
        oldWidget.targetSize != widget.targetSize) {
      _scheduleTileResolution();
    }
  }

  @override
  void dispose() {
    widget.resolver?.cancelPending();
    super.dispose();
  }

  void _scheduleTileResolution() {
    final resolver = widget.resolver;
    if (resolver == null || !resolver.hasFrames) {
      if (_resolvedTile != null && mounted) {
        setState(() {
          _resolvedTile = null;
        });
      }
      return;
    }

    if (widget.targetSize.width <= 0.0 || widget.targetSize.height <= 0.0) {
      return;
    }

    resolver.requestTileThrottled(
      positionMs: widget.positionMs < 0 ? 0 : widget.positionMs,
      targetWidth: widget.targetSize.width,
      targetHeight: widget.targetSize.height,
      onResolved: (SeekFrameTileRequest? tile) {
        if (!mounted) {
          return;
        }
        if (_resolvedTile != tile) {
          setState(() {
            _resolvedTile = tile;
          });
        }
      },
    );
  }

  ImageProvider _resolveImageProvider(String spriteUrl) {
    final factory = widget.imageProviderFactory;
    if (factory != null) {
      return factory(spriteUrl);
    }
    return NetworkImage(spriteUrl);
  }

  @override
  Widget build(BuildContext context) {
    final tile = _resolvedTile;
    final formattedTime = BetamaxVideoTokens.formatTimestamp(widget.positionMs);

    return IgnorePointer(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (tile != null) ...<Widget>[
            _SpriteTileFrame(
              tile: tile,
              targetSize: widget.targetSize,
              imageProvider: _resolveImageProvider(tile.spriteUrl),
            ),
            const SizedBox(height: 8.0),
          ],
          DecoratedBox(
            key: const ValueKey<String>('seek_timestamp_badge'),
            decoration: BoxDecoration(
              color: BetamaxVideoTokens.opacityBlack30,
              borderRadius: BorderRadius.circular(4.0),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 28.0),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16.0,
                  vertical: 4.0,
                ),
                child: Text(
                  formattedTime,
                  style: BetamaxVideoTokens.bodySmallBold,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SpriteTileFrame extends StatelessWidget {
  const _SpriteTileFrame({
    required this.tile,
    required this.targetSize,
    required this.imageProvider,
  });

  final SeekFrameTileRequest tile;
  final Size targetSize;
  final ImageProvider imageProvider;

  @override
  Widget build(BuildContext context) {
    final tileW = targetSize.width;
    final tileH = targetSize.height;
    final sheetWidth = tile.cols * tileW;
    final sheetHeight = tile.rows * tileH;
    final offsetX = -tile.col * tileW;
    final offsetY = -tile.row * tileH;

    return DecoratedBox(
      key: const ValueKey<String>('seek_frame_tile_container'),
      decoration: BoxDecoration(
        color: BetamaxVideoTokens.videoBackdrop,
        borderRadius: BorderRadius.circular(6.0),
        border: Border.all(
          color: BetamaxVideoTokens.hairlineWhite,
          width: 1.0,
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(5.0),
        child: SizedBox(
          width: tileW,
          height: tileH,
          child: ClipRect(
            child: OverflowBox(
              alignment: Alignment.topLeft,
              minWidth: sheetWidth,
              maxWidth: sheetWidth,
              minHeight: sheetHeight,
              maxHeight: sheetHeight,
              child: Transform.translate(
                key: const ValueKey<String>('seek_frame_tile_transform'),
                offset: Offset(offsetX, offsetY),
                child: Image(
                  image: imageProvider,
                  width: sheetWidth,
                  height: sheetHeight,
                  fit: BoxFit.fill,
                  gaplessPlayback: true,
                  errorBuilder: (
                    BuildContext context,
                    Object error,
                    StackTrace? stackTrace,
                  ) {
                    return const ColoredBox(
                      color: BetamaxVideoTokens.videoBackdrop,
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
