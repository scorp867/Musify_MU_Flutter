import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../../domain/models/playable.dart';
import '../../domain/models/video_surface_configuration.dart';
import '../../domain/models/video_surface_priority.dart';
import '../../domain/models/video_surface_scale_type.dart';

/// Optional predicate gating whether a surface is eligible for a given [Playable] (`p199p.r8s0`).
typedef PlayablePredicate = bool Function(Playable playable);

/// Callback invoked when a surface gains or loses active player attachment.
typedef SurfaceAttachedChangedCallback = void Function(bool isAttached);

/// Registered video surface handle managed by `VideoSurfaceManager`.
@immutable
final class VideoSurfaceEntry extends Equatable {
  const VideoSurfaceEntry({
    required this.surfaceId,
    required this.configuration,
    this.priority = VideoSurfacePriority.medium,
    this.scaleType = VideoSurfaceScaleType.aspectFit,
    this.isSurfaceValid = true,
    this.playablePredicate,
    this.onAttachedChanged,
  });

  final String surfaceId;
  final VideoSurfaceConfiguration configuration;
  final VideoSurfacePriority priority;
  final VideoSurfaceScaleType scaleType;
  final bool isSurfaceValid;
  final PlayablePredicate? playablePredicate;
  final SurfaceAttachedChangedCallback? onAttachedChanged;

  bool acceptsPlayable(Playable? playable) {
    final predicate = playablePredicate;
    if (predicate == null || playable == null) {
      return true;
    }
    return predicate(playable);
  }

  VideoSurfaceEntry copyWith({
    VideoSurfaceConfiguration? configuration,
    VideoSurfacePriority? priority,
    VideoSurfaceScaleType? scaleType,
    bool? isSurfaceValid,
    PlayablePredicate? playablePredicate,
    bool clearPlayablePredicate = false,
    SurfaceAttachedChangedCallback? onAttachedChanged,
    bool clearOnAttachedChanged = false,
  }) {
    return VideoSurfaceEntry(
      surfaceId: surfaceId,
      configuration: configuration ?? this.configuration,
      priority: priority ?? this.priority,
      scaleType: scaleType ?? this.scaleType,
      isSurfaceValid: isSurfaceValid ?? this.isSurfaceValid,
      playablePredicate: clearPlayablePredicate
          ? null
          : (playablePredicate ?? this.playablePredicate),
      onAttachedChanged: clearOnAttachedChanged
          ? null
          : (onAttachedChanged ?? this.onAttachedChanged),
    );
  }

  @override
  List<Object?> get props => <Object?>[
    surfaceId,
    configuration,
    priority,
    scaleType,
    isSurfaceValid,
  ];
}
