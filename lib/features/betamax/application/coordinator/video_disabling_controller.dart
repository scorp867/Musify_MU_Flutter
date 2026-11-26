import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../player/domain/models/context_track.dart';
import '../../domain/models/video_disabling_reason.dart';
import '../surface/video_surface_entry.dart';
import '../surface/video_surface_manager.dart';

/// Reactive video disabling & app background controller mirroring `p199p.kmg1` / `qf81` / `gt5`.
///
/// Combines all 6 [VideoDisablingReason] signals and app foreground/background state
/// into reactive [ValueListenable] and [Stream] outputs.
///
/// Mirrors `kmg1.java:38` (`f128373i = BehaviorSubject.createDefault(Boolean.TRUE)`):
/// surface attachment defaults to expected/enabled before the first [VideoSurfaceView]
/// mounts so initial foreground `START` commands never fail with
/// `ERROR_AUDIO_ONLY_NOT_ALLOWED` prior to Flutter's first layout frame.
final class VideoDisablingController implements VideoSurfaceManagerListener {
  VideoDisablingController({
    VideoSurfaceManager? surfaceManager,
    bool initialBackgrounded = false,
  }) : _surfaceManager = surfaceManager,
       _hasObservedSurface =
           surfaceManager != null && surfaceManager.hasRegisteredSurfaces,
       _isBackgroundedNotifier = ValueNotifier<bool>(initialBackgrounded),
       _availabilityNotifier = ValueNotifier<VideoAvailabilityState>(
         const VideoEnabled(),
       ) {
    if (surfaceManager != null) {
      surfaceManager.addListener(this);
    }
  }

  final VideoSurfaceManager? _surfaceManager;
  final ValueNotifier<VideoAvailabilityState> _availabilityNotifier;
  final ValueNotifier<bool> _isBackgroundedNotifier;
  final StreamController<VideoAvailabilityState> _availabilityStreamController =
      StreamController<VideoAvailabilityState>.broadcast();
  final StreamController<bool> _backgroundedStreamController =
      StreamController<bool>.broadcast();

  ContextTrack? _currentTrack;
  bool _hasObservedSurface;
  bool _playbackDeferred = false;
  bool _noSurfaceAttached = false;
  bool _driverDistractionMode = false;
  bool _videoPodcastLocalSwitch = false;
  bool _videoPodcastDataSaver = false;
  bool _isMeteredNetwork = true;
  bool _disabledByContextPlayer = false;
  bool _isDisposed = false;

  ValueListenable<VideoAvailabilityState> get availabilityListenable =>
      _availabilityNotifier;

  Stream<VideoAvailabilityState> get availabilityStream =>
      _availabilityStreamController.stream;

  VideoAvailabilityState get currentAvailability => _availabilityNotifier.value;

  bool get isVideoDisabled => _availabilityNotifier.value.isVideoDisabled;

  /// Whether video is disabled by an explicit policy/context reason other than
  /// transient [VideoDisablingReason.noSurfaceAttached] during foreground start.
  bool get isHardVideoDisabled {
    return switch (_availabilityNotifier.value) {
      VideoEnabled() => false,
      VideoDisabled(:final reasons) => reasons.any(
        (reason) => reason != VideoDisablingReason.noSurfaceAttached,
      ),
    };
  }

  ValueListenable<bool> get isBackgroundedListenable => _isBackgroundedNotifier;

  Stream<bool> get isBackgroundedStream => _backgroundedStreamController.stream;

  bool get isBackgrounded => _isBackgroundedNotifier.value;

  bool get isVideoPodcastLocalSwitchEnabled => _videoPodcastLocalSwitch;

  bool get isVideoPodcastDataSaverEnabled => _videoPodcastDataSaver;

  /// Updates the currently playing [ContextTrack] to evaluate mixed-track podcast rules
  /// (`media.type == 'mixed'`) and `video_rendering_enabled`.
  void setCurrentTrack(ContextTrack? track) {
    if (_isDisposed) {
      return;
    }
    _currentTrack = track;
    final renderingEnabled =
        track?.metadata[ContextTrackMetadata.keyVideoRenderingEnabled];
    if (renderingEnabled == 'false') {
      _disabledByContextPlayer = true;
    } else if (renderingEnabled == 'true') {
      _disabledByContextPlayer = false;
    }
    _recompute();
  }

  void setPlaybackDeferred(bool deferred) {
    if (_isDisposed || _playbackDeferred == deferred) {
      return;
    }
    _playbackDeferred = deferred;
    _recompute();
  }

  void setNoSurfaceAttached(bool noSurface) {
    if (_isDisposed || _noSurfaceAttached == noSurface) {
      return;
    }
    _noSurfaceAttached = noSurface;
    _recompute();
  }

  void setDriverDistractionMode(bool active) {
    if (_isDisposed || _driverDistractionMode == active) {
      return;
    }
    _driverDistractionMode = active;
    _recompute();
  }

  void setVideoPodcastLocalSwitch(bool audioOnly) {
    if (_isDisposed || _videoPodcastLocalSwitch == audioOnly) {
      return;
    }
    _videoPodcastLocalSwitch = audioOnly;
    _recompute();
  }

  void setVideoPodcastDataSaver({
    required bool enabled,
    bool? isMeteredNetwork,
  }) {
    if (_isDisposed) {
      return;
    }
    final nextMetered = isMeteredNetwork ?? _isMeteredNetwork;
    if (_videoPodcastDataSaver == enabled && _isMeteredNetwork == nextMetered) {
      return;
    }
    _videoPodcastDataSaver = enabled;
    _isMeteredNetwork = nextMetered;
    _recompute();
  }

  void setMeteredNetwork(bool isMetered) {
    if (_isDisposed || _isMeteredNetwork == isMetered) {
      return;
    }
    _isMeteredNetwork = isMetered;
    _recompute();
  }

  void setDisabledByContextPlayer(bool disabled) {
    if (_isDisposed || _disabledByContextPlayer == disabled) {
      return;
    }
    _disabledByContextPlayer = disabled;
    _recompute();
  }

  /// Updates foreground/background lifecycle state mirroring `p199p.gt5`.
  void setBackgrounded(bool isBackgrounded) {
    if (_isDisposed || _isBackgroundedNotifier.value == isBackgrounded) {
      return;
    }
    _isBackgroundedNotifier.value = isBackgrounded;
    _backgroundedStreamController.add(isBackgrounded);
  }

  /// Alias for [setBackgrounded] invoked by app lifecycle observers.
  void setAppBackgrounded(bool isBackgrounded) =>
      setBackgrounded(isBackgrounded);

  @override
  void onSurfaceRegistered(VideoSurfaceEntry entry) {
    _syncSurfaceAttachment();
  }

  @override
  void onSurfacesUpdated() {
    _syncSurfaceAttachment();
  }

  @override
  void onSurfaceUnregistered(VideoSurfaceEntry entry) {
    _syncSurfaceAttachment();
  }

  void dispose() {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    _surfaceManager?.removeListener(this);
    _availabilityNotifier.dispose();
    _isBackgroundedNotifier.dispose();
    unawaited(_availabilityStreamController.close());
    unawaited(_backgroundedStreamController.close());
  }

  /// Resets surface observation tracking during session teardown so the next
  /// session starts cleanly per `kmg1.java:38` (`Boolean.TRUE`).
  void resetSurfaceTracking() {
    if (_isDisposed) {
      return;
    }
    final manager = _surfaceManager;
    final hasSurface = manager != null && manager.hasRegisteredSurfaces;
    _hasObservedSurface = hasSurface;
    if (_noSurfaceAttached) {
      _noSurfaceAttached = false;
      _recompute();
    }
  }

  void _syncSurfaceAttachment() {
    final manager = _surfaceManager;
    if (manager == null || _isDisposed) {
      return;
    }
    if (manager.hasRegisteredSurfaces) {
      _hasObservedSurface = true;
      setNoSurfaceAttached(false);
    } else if (_hasObservedSurface) {
      setNoSurfaceAttached(true);
    }
  }

  void _recompute() {
    final reasons = <VideoDisablingReason>{};
    if (_playbackDeferred) {
      reasons.add(VideoDisablingReason.playbackDeferred);
    }
    if (_noSurfaceAttached) {
      reasons.add(VideoDisablingReason.noSurfaceAttached);
    }
    if (_driverDistractionMode) {
      reasons.add(VideoDisablingReason.driverDistractionMode);
    }

    final track = _currentTrack;
    final appliesPodcastRules =
        track == null ||
        track.metadata[ContextTrackMetadata.keyMediaType] ==
            ContextTrackMediaType.mixed;

    if (appliesPodcastRules && _videoPodcastLocalSwitch) {
      reasons.add(VideoDisablingReason.videoPodcastLocalSwitch);
    }
    if (appliesPodcastRules && _videoPodcastDataSaver && _isMeteredNetwork) {
      reasons.add(VideoDisablingReason.videoPodcastDataSaver);
    }
    if (_disabledByContextPlayer) {
      reasons.add(VideoDisablingReason.disabledByContextPlayer);
    }

    final nextState = reasons.isEmpty
        ? const VideoEnabled()
        : VideoDisabled(reasons);

    if (_availabilityNotifier.value != nextState) {
      _availabilityNotifier.value = nextState;
      _availabilityStreamController.add(nextState);
    }
  }
}
