import 'dart:collection';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Exact 6 video-disabling reasons mirroring `p199p.emg1`.
enum VideoDisablingReason {
  playbackDeferred,
  noSurfaceAttached,
  driverDistractionMode,
  videoPodcastLocalSwitch,
  videoPodcastDataSaver,
  disabledByContextPlayer,
}

/// Sealed video availability state mirroring `p199p.zxg1` (`yxg1` vs `xxg1`).
@immutable
sealed class VideoAvailabilityState extends Equatable {
  const VideoAvailabilityState();

  bool get isVideoDisabled => switch (this) {
    VideoEnabled() => false,
    VideoDisabled() => true,
  };
}

/// Video rendering is enabled (`yxg1`).
@immutable
final class VideoEnabled extends VideoAvailabilityState {
  const VideoEnabled();

  @override
  List<Object?> get props => const <Object?>[];
}

/// Video rendering is suppressed for one or more [reasons] (`xxg1`).
@immutable
final class VideoDisabled extends VideoAvailabilityState {
  VideoDisabled(Set<VideoDisablingReason> reasons)
    : reasons = UnmodifiableSetView<VideoDisablingReason>(
        Set<VideoDisablingReason>.from(reasons),
      ) {
    if (reasons.isEmpty) {
      throw ArgumentError.value(
        reasons,
        'reasons',
        'VideoDisabled requires at least one VideoDisablingReason',
      );
    }
  }

  final Set<VideoDisablingReason> reasons;

  @override
  List<Object?> get props => <Object?>[reasons];
}
