import 'package:equatable/equatable.dart';
import 'package:flutter/services.dart';
import 'package:meta/meta.dart';

import '../../domain/models/play_options.dart';
import '../manifest/json_parsing_utils.dart';
import '../manifest/resolved_media_plan.dart';
import 'betamax_platform_event.dart';

/// Position query snapshot returned by `getPosition`.
@immutable
final class BetamaxPositionSnapshot extends Equatable {
  const BetamaxPositionSnapshot({
    required this.positionMs,
    required this.bufferedPositionMs,
    required this.durationMs,
  });

  factory BetamaxPositionSnapshot.fromMap(Object? raw) {
    final map = JsonParsingUtils.requireMap(raw, 'BetamaxPositionSnapshot');
    return BetamaxPositionSnapshot(
      positionMs: JsonParsingUtils.requireInt(map, 'positionMs'),
      bufferedPositionMs: JsonParsingUtils.requireInt(
        map,
        'bufferedPositionMs',
      ),
      durationMs: JsonParsingUtils.requireInt(map, 'durationMs'),
    );
  }

  final int positionMs;
  final int bufferedPositionMs;
  final int durationMs;

  @override
  List<Object?> get props => <Object?>[
    positionMs,
    bufferedPositionMs,
    durationMs,
  ];
}

/// Abstract platform bridge mirroring `master_video_contract.md` §2.1.
abstract interface class BetamaxPlatformBridge {
  Stream<BetamaxPlatformEvent> get events;

  Future<int> createSlot({
    required String slotId,
    bool useSimpleCache = true,
    bool isAudioOnlyBufferProfile = false,
  });

  Future<void> disposeSlot({required String slotId});

  Future<void> loadMedia({
    required String slotId,
    required ResolvedMediaPlan mediaPlan,
    required int startPositionMs,
    int? endPositionMs,
    required bool autoPlay,
    required BetamaxRepeatMode repeatMode,
    required bool muted,
    int audioFadeDurationMs = 0,
  });

  Future<void> play({required String slotId});

  Future<void> pause({required String slotId});

  Future<void> stop({required String slotId});

  Future<void> retry({required String slotId});

  Future<void> seekTo({required String slotId, required int positionMs});

  Future<void> setPlaybackSpeed({required String slotId, required double speed});

  Future<void> setVolume({required String slotId, required double volume});

  Future<void> setRepeatMode({
    required String slotId,
    required BetamaxRepeatMode repeatMode,
  });

  Future<void> setVideoDisabled({
    required String slotId,
    required bool disabled,
  });

  Future<void> setTextDisabled({
    required String slotId,
    required bool disabled,
  });

  Future<void> selectSubtitle({
    required String slotId,
    String? languageCode,
    required bool closedCaption,
  });

  Future<void> setMaxVideoBitrate({
    required String slotId,
    int? maxBitrateBps,
    int? maxWidth,
    int? maxHeight,
  });

  Future<void> setSurfaceAttached({
    required String slotId,
    required bool attached,
  });

  Future<BetamaxPositionSnapshot> getPosition({required String slotId});

  Future<void> setKeepScreenOn({required bool enabled});
}

/// MethodChannel/EventChannel implementation backed by `um.musify.mu/betamax_player`
/// and `um.musify.mu/betamax_events`.
final class MethodChannelBetamaxPlatformBridge implements BetamaxPlatformBridge {
  MethodChannelBetamaxPlatformBridge({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _methodChannel = methodChannel ?? const MethodChannel(methodChannelName),
       _eventChannel = eventChannel ?? const EventChannel(eventChannelName);

  static const String methodChannelName = 'um.musify.mu/betamax_player';
  static const String eventChannelName = 'um.musify.mu/betamax_events';

  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;
  Stream<BetamaxPlatformEvent>? _broadcastEvents;

  @override
  Stream<BetamaxPlatformEvent> get events {
    final existing = _broadcastEvents;
    if (existing != null) {
      return existing;
    }
    final stream = _eventChannel
        .receiveBroadcastStream()
        .map<BetamaxPlatformEvent>(BetamaxPlatformEvent.fromMap)
        .asBroadcastStream();
    _broadcastEvents = stream;
    return stream;
  }

  @override
  Future<int> createSlot({
    required String slotId,
    bool useSimpleCache = true,
    bool isAudioOnlyBufferProfile = false,
  }) async {
    final result = await _methodChannel.invokeMethod<Object?>(
      'createSlot',
      <String, Object?>{
        'slotId': slotId,
        'useSimpleCache': useSimpleCache,
        'isAudioOnlyBufferProfile': isAudioOnlyBufferProfile,
      },
    );
    final map = JsonParsingUtils.requireMap(result, 'createSlot');
    return JsonParsingUtils.requireInt(map, 'textureId');
  }

  @override
  Future<void> disposeSlot({required String slotId}) {
    return _methodChannel.invokeMethod<void>(
      'disposeSlot',
      <String, Object?>{'slotId': slotId},
    );
  }

  @override
  Future<void> loadMedia({
    required String slotId,
    required ResolvedMediaPlan mediaPlan,
    required int startPositionMs,
    int? endPositionMs,
    required bool autoPlay,
    required BetamaxRepeatMode repeatMode,
    required bool muted,
    int audioFadeDurationMs = 0,
  }) {
    return _methodChannel.invokeMethod<void>(
      'loadMedia',
      <String, Object?>{
        'slotId': slotId,
        'mediaPlan': mediaPlan.toMethodChannelMap(),
        'startPositionMs': startPositionMs,
        'endPositionMs': endPositionMs,
        'autoPlay': autoPlay,
        'repeatMode': repeatMode.wireValue,
        'muted': muted,
        'audioFadeDurationMs': audioFadeDurationMs,
      },
    );
  }

  @override
  Future<void> play({required String slotId}) {
    return _methodChannel.invokeMethod<void>(
      'play',
      <String, Object?>{'slotId': slotId},
    );
  }

  @override
  Future<void> pause({required String slotId}) {
    return _methodChannel.invokeMethod<void>(
      'pause',
      <String, Object?>{'slotId': slotId},
    );
  }

  @override
  Future<void> stop({required String slotId}) {
    return _methodChannel.invokeMethod<void>(
      'stop',
      <String, Object?>{'slotId': slotId},
    );
  }

  @override
  Future<void> retry({required String slotId}) {
    return _methodChannel.invokeMethod<void>(
      'retry',
      <String, Object?>{'slotId': slotId},
    );
  }

  @override
  Future<void> seekTo({required String slotId, required int positionMs}) {
    return _methodChannel.invokeMethod<void>(
      'seekTo',
      <String, Object?>{'slotId': slotId, 'positionMs': positionMs},
    );
  }

  @override
  Future<void> setPlaybackSpeed({
    required String slotId,
    required double speed,
  }) {
    return _methodChannel.invokeMethod<void>(
      'setPlaybackSpeed',
      <String, Object?>{'slotId': slotId, 'speed': speed},
    );
  }

  @override
  Future<void> setVolume({required String slotId, required double volume}) {
    if (volume < 0.0 || volume > 1.0) {
      throw ArgumentError.value(
        volume,
        'volume',
        'Volume must be in [0.0, 1.0]',
      );
    }
    return _methodChannel.invokeMethod<void>(
      'setVolume',
      <String, Object?>{'slotId': slotId, 'volume': volume},
    );
  }

  @override
  Future<void> setRepeatMode({
    required String slotId,
    required BetamaxRepeatMode repeatMode,
  }) {
    return _methodChannel.invokeMethod<void>(
      'setRepeatMode',
      <String, Object?>{'slotId': slotId, 'repeatMode': repeatMode.wireValue},
    );
  }

  @override
  Future<void> setVideoDisabled({
    required String slotId,
    required bool disabled,
  }) {
    return _methodChannel.invokeMethod<void>(
      'setVideoDisabled',
      <String, Object?>{'slotId': slotId, 'disabled': disabled},
    );
  }

  @override
  Future<void> setTextDisabled({
    required String slotId,
    required bool disabled,
  }) {
    return _methodChannel.invokeMethod<void>(
      'setTextDisabled',
      <String, Object?>{'slotId': slotId, 'disabled': disabled},
    );
  }

  @override
  Future<void> selectSubtitle({
    required String slotId,
    String? languageCode,
    required bool closedCaption,
  }) {
    return _methodChannel.invokeMethod<void>(
      'selectSubtitle',
      <String, Object?>{
        'slotId': slotId,
        'languageCode': languageCode,
        'closedCaption': closedCaption,
      },
    );
  }

  @override
  Future<void> setMaxVideoBitrate({
    required String slotId,
    int? maxBitrateBps,
    int? maxWidth,
    int? maxHeight,
  }) {
    return _methodChannel.invokeMethod<void>(
      'setMaxVideoBitrate',
      <String, Object?>{
        'slotId': slotId,
        'maxBitrateBps': maxBitrateBps,
        'maxWidth': maxWidth,
        'maxHeight': maxHeight,
      },
    );
  }

  @override
  Future<void> setSurfaceAttached({
    required String slotId,
    required bool attached,
  }) {
    return _methodChannel.invokeMethod<void>(
      'setSurfaceAttached',
      <String, Object?>{'slotId': slotId, 'attached': attached},
    );
  }

  @override
  Future<BetamaxPositionSnapshot> getPosition({required String slotId}) async {
    final result = await _methodChannel.invokeMethod<Object?>(
      'getPosition',
      <String, Object?>{'slotId': slotId},
    );
    return BetamaxPositionSnapshot.fromMap(result);
  }

  @override
  Future<void> setKeepScreenOn({required bool enabled}) {
    return _methodChannel.invokeMethod<void>(
      'setKeepScreenOn',
      <String, Object?>{'enabled': enabled},
    );
  }
}
