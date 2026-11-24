// Exhaustive Dart 3 sealed state hierarchy for Canvas video playback
// (`p199p/syc.java`, `p199p/ucl1.java`).

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../domain/models/canvas_metadata.dart';

/// Lifecycle state emitted by `CanvasPlaybackController`.
@immutable
sealed class CanvasPlaybackState extends Equatable {
  const CanvasPlaybackState();
}

/// No Canvas video is active (no track, non-video Canvas, user preference
/// disabled, or Vault masking engaged).
final class CanvasIdle extends CanvasPlaybackState {
  const CanvasIdle();

  @override
  List<Object?> get props => const <Object?>[];
}

/// A video Canvas is loading and awaiting texture allocation / playback setup.
final class CanvasLoading extends CanvasPlaybackState {
  const CanvasLoading(this.metadata);

  final CanvasMetadata metadata;

  @override
  List<Object?> get props => <Object?>[metadata];
}

/// A video Canvas has an attached texture surface and is ready to display.
///
/// UI surfaces fade in over `400ms` (`ucl1.java:49`) once [hasFirstFrame]
/// becomes `true`.
final class CanvasReady extends CanvasPlaybackState {
  const CanvasReady(
    this.metadata, {
    required this.textureId,
    required this.isPaused,
    this.hasFirstFrame = true,
  });

  final CanvasMetadata metadata;
  final int textureId;
  final bool isPaused;
  final bool hasFirstFrame;

  @override
  List<Object?> get props => <Object?>[
    metadata,
    textureId,
    isPaused,
    hasFirstFrame,
  ];
}

/// Canvas video playback is suspended because the surface is obscured,
/// scrolled off-screen, or the application is backgrounded (`syc.java:225-244,446-481`).
final class CanvasPaused extends CanvasPlaybackState {
  const CanvasPaused(
    this.metadata, {
    this.textureId,
  });

  final CanvasMetadata metadata;
  final int? textureId;

  @override
  List<Object?> get props => <Object?>[metadata, textureId];
}

/// Canvas playback failed; UI surfaces fall back cleanly to static cover art
/// (`syc.java:295-346`).
final class CanvasError extends CanvasPlaybackState {
  const CanvasError(this.metadata, this.reason);

  final CanvasMetadata metadata;
  final String reason;

  @override
  List<Object?> get props => <Object?>[metadata, reason];
}
