// 1:1 replica of Spotify Video-First user behaviour & persisted per-list state
// (`p199p/ki4.java`, `p199p/ji4.java`, `com/spotify/musicvideos/listvideofirstimpl/VideoFirstProto$State`,
// `VideoFirstProto$UserState`, `p199p/wog1.java`).

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// User video-first mode behaviour (`ki4` `video_behaviour`, default `STICKY_VIDEO_ONLY`).
enum VideoFirstBehaviour {
  /// Default Spotify mode: stays in video mode while the user explicitly selected video.
  stickyVideoOnly('sticky_video_only'),

  /// Always prefers audio playback when entering contexts with linked videos.
  alwaysAudio('always_audio'),

  /// Always prefers video playback when linked music videos are available.
  alwaysVideo('always_video');

  const VideoFirstBehaviour(this.wireValue);

  final String wireValue;

  /// Parses serialized [wireValue] into [VideoFirstBehaviour], throwing
  /// [FormatException] on corrupted unknown tokens.
  static VideoFirstBehaviour parseStrict(String raw) {
    final normalized = raw.trim().toLowerCase();
    return switch (normalized) {
      'sticky_video_only' => VideoFirstBehaviour.stickyVideoOnly,
      'always_audio' => VideoFirstBehaviour.alwaysAudio,
      'always_video' => VideoFirstBehaviour.alwaysVideo,
      _ => throw FormatException(
        'Unknown VideoFirstBehaviour token: "$raw"',
      ),
    };
  }
}

/// Immutable user state persisted for Video-First list toggles & switch hints
/// (`VideoFirstProto$State` / `VideoFirstProto$UserState` in `wog1.java`).
@immutable
class VideoFirstUserState extends Equatable {
  VideoFirstUserState({
    this.behaviour = VideoFirstBehaviour.stickyVideoOnly,
    Map<String, bool> listVideoFirstEnabled = const <String, bool>{},
    this.preferVideoMode = false,
    this.switchButtonIntroShownCount = 0,
    this.hasTappedSwitchToVideo = false,
  }) : listVideoFirstEnabled = Map<String, bool>.unmodifiable(
         listVideoFirstEnabled,
       );

  /// Maximum number of times the animated intro expansion runs before settling
  /// (`lh6.java:190`: `switchButtonIntroShownCount < 3`).
  static const int maxSwitchIntroCount = 3;

  static final VideoFirstUserState initial = VideoFirstUserState();

  /// Active video-first behaviour policy (`STICKY_VIDEO_ONLY` by default).
  final VideoFirstBehaviour behaviour;

  /// Per-list/context video-first toggle map (`VideoFirstProto$UserState.listEnabled_`).
  final Map<String, bool> listVideoFirstEnabled;

  /// Whether the user's most recent manual toggle selected video mode.
  final bool preferVideoMode;

  /// Number of times the animated switch-to-video reveal intro has been displayed.
  final int switchButtonIntroShownCount;

  /// Whether the user has tapped "Switch to video" at least once (`xqa1.f278124b`).
  final bool hasTappedSwitchToVideo;

  /// Whether the switch-to-video pill should run its introductory animation.
  bool get shouldAnimateSwitchIntro =>
      switchButtonIntroShownCount < maxSwitchIntroCount &&
      !hasTappedSwitchToVideo;

  /// Looks up whether video-first mode is enabled for [contextUri].
  bool isVideoFirstEnabledForList(String contextUri) {
    final stored = listVideoFirstEnabled[contextUri];
    if (stored case final explicitValue?) {
      return explicitValue;
    }
    return switch (behaviour) {
      VideoFirstBehaviour.alwaysVideo => true,
      VideoFirstBehaviour.alwaysAudio => false,
      VideoFirstBehaviour.stickyVideoOnly => preferVideoMode,
    };
  }

  VideoFirstUserState copyWith({
    VideoFirstBehaviour? behaviour,
    Map<String, bool>? listVideoFirstEnabled,
    bool? preferVideoMode,
    int? switchButtonIntroShownCount,
    bool? hasTappedSwitchToVideo,
  }) {
    return VideoFirstUserState(
      behaviour: switch (behaviour) {
        final next? => next,
        null => this.behaviour,
      },
      listVideoFirstEnabled: switch (listVideoFirstEnabled) {
        final next? => next,
        null => this.listVideoFirstEnabled,
      },
      preferVideoMode: switch (preferVideoMode) {
        final next? => next,
        null => this.preferVideoMode,
      },
      switchButtonIntroShownCount: switch (switchButtonIntroShownCount) {
        final next? => next,
        null => this.switchButtonIntroShownCount,
      },
      hasTappedSwitchToVideo: switch (hasTappedSwitchToVideo) {
        final next? => next,
        null => this.hasTappedSwitchToVideo,
      },
    );
  }

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'behaviour': behaviour.wireValue,
      'listVideoFirstEnabled': listVideoFirstEnabled,
      'preferVideoMode': preferVideoMode,
      'switchButtonIntroShownCount': switchButtonIntroShownCount,
      'hasTappedSwitchToVideo': hasTappedSwitchToVideo,
    };
  }

  /// Strictly deserializes persisted JSON; throws [FormatException] if corrupted.
  static VideoFirstUserState fromJson(Map<String, Object?> json) {
    final rawBehaviour = json['behaviour'];
    if (rawBehaviour is! String) {
      throw const FormatException('Missing or invalid "behaviour" field');
    }
    final behaviour = VideoFirstBehaviour.parseStrict(rawBehaviour);

    final rawListMap = json['listVideoFirstEnabled'];
    if (rawListMap is! Map<Object?, Object?>) {
      throw const FormatException(
        'Missing or invalid "listVideoFirstEnabled" map',
      );
    }
    final parsedListMap = <String, bool>{};
    for (final entry in rawListMap.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String || value is! bool) {
        throw const FormatException(
          'Invalid entry inside "listVideoFirstEnabled"',
        );
      }
      parsedListMap[key] = value;
    }

    final preferVideoMode = json['preferVideoMode'];
    if (preferVideoMode is! bool) {
      throw const FormatException('Missing or invalid "preferVideoMode" field');
    }

    final introCount = json['switchButtonIntroShownCount'];
    if (introCount is! int || introCount < 0) {
      throw const FormatException(
        'Missing or invalid "switchButtonIntroShownCount" field',
      );
    }

    final hasTapped = json['hasTappedSwitchToVideo'];
    if (hasTapped is! bool) {
      throw const FormatException(
        'Missing or invalid "hasTappedSwitchToVideo" field',
      );
    }

    return VideoFirstUserState(
      behaviour: behaviour,
      listVideoFirstEnabled: parsedListMap,
      preferVideoMode: preferVideoMode,
      switchButtonIntroShownCount: introCount,
      hasTappedSwitchToVideo: hasTapped,
    );
  }

  @override
  List<Object?> get props => <Object?>[
    behaviour,
    listVideoFirstEnabled,
    preferVideoMode,
    switchButtonIntroShownCount,
    hasTappedSwitchToVideo,
  ];
}
