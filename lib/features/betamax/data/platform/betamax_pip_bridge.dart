import 'package:equatable/equatable.dart';
import 'package:flutter/services.dart';
import 'package:meta/meta.dart';

import '../manifest/json_parsing_utils.dart';

/// Remote actions dispatched from Android Picture-in-Picture controls.
enum PipRemoteAction {
  play('play'),
  pause('pause'),
  seekBack15('seek_back_15'),
  seekForward15('seek_forward_15');

  const PipRemoteAction(this.wireValue);

  final String wireValue;

  static PipRemoteAction fromWireValue(String value) {
    for (final action in PipRemoteAction.values) {
      if (action.wireValue == value) {
        return action;
      }
    }
    throw FormatException('Unknown PipRemoteAction: "$value"');
  }
}

/// Parameters sent to `um.musify.mu/betamax_pip` `updateParams`.
@immutable
final class BetamaxPipParams extends Equatable {
  BetamaxPipParams({
    required this.enabled,
    required this.autoEnterEnabled,
    required this.isPlaying,
    required this.allowSeeking,
    required this.aspectRatioNumerator,
    required this.aspectRatioDenominator,
  }) {
    if (aspectRatioNumerator <= 0 || aspectRatioDenominator <= 0) {
      throw ArgumentError('PiP aspect ratio components must be positive');
    }
  }

  final bool enabled;
  final bool autoEnterEnabled;
  final bool isPlaying;
  final bool allowSeeking;
  final int aspectRatioNumerator;
  final int aspectRatioDenominator;

  Map<String, Object?> toMap() => <String, Object?>{
    'enabled': enabled,
    'autoEnterEnabled': autoEnterEnabled,
    'isPlaying': isPlaying,
    'allowSeeking': allowSeeking,
    'aspectRatioNumerator': aspectRatioNumerator,
    'aspectRatioDenominator': aspectRatioDenominator,
  };

  @override
  List<Object?> get props => <Object?>[
    enabled,
    autoEnterEnabled,
    isPlaying,
    allowSeeking,
    aspectRatioNumerator,
    aspectRatioDenominator,
  ];
}

/// Sealed events emitted by `um.musify.mu/betamax_pip_events`.
@immutable
sealed class BetamaxPipEvent extends Equatable {
  const BetamaxPipEvent();

  static BetamaxPipEvent fromMap(Object? raw) {
    final map = JsonParsingUtils.requireMap(raw, 'BetamaxPipEvent');
    final eventName = JsonParsingUtils.requireString(map, 'event');
    switch (eventName) {
      case 'pipModeChanged':
        return PipModeChangedEvent(
          isInPip: JsonParsingUtils.requireBool(map, 'isInPip'),
        );
      case 'remoteAction':
        return PipRemoteActionEvent(
          action: PipRemoteAction.fromWireValue(
            JsonParsingUtils.requireString(map, 'action'),
          ),
        );
      default:
        throw FormatException('Unknown BetamaxPipEvent type: "$eventName"');
    }
  }
}

@immutable
final class PipModeChangedEvent extends BetamaxPipEvent {
  const PipModeChangedEvent({required this.isInPip});

  final bool isInPip;

  @override
  List<Object?> get props => <Object?>[isInPip];
}

@immutable
final class PipRemoteActionEvent extends BetamaxPipEvent {
  const PipRemoteActionEvent({required this.action});

  final PipRemoteAction action;

  @override
  List<Object?> get props => <Object?>[action];
}

/// Abstract Picture-in-Picture platform bridge (`master_video_contract.md` §2.2).
abstract interface class BetamaxPipBridge {
  Stream<BetamaxPipEvent> get events;

  Future<void> updateParams(BetamaxPipParams params);

  Future<bool> enterPip();
}

/// MethodChannel/EventChannel PiP bridge.
final class MethodChannelBetamaxPipBridge implements BetamaxPipBridge {
  MethodChannelBetamaxPipBridge({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _methodChannel = methodChannel ?? const MethodChannel(methodChannelName),
       _eventChannel = eventChannel ?? const EventChannel(eventChannelName);

  static const String methodChannelName = 'um.musify.mu/betamax_pip';
  static const String eventChannelName = 'um.musify.mu/betamax_pip_events';

  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;
  Stream<BetamaxPipEvent>? _broadcastEvents;

  @override
  Stream<BetamaxPipEvent> get events {
    final existing = _broadcastEvents;
    if (existing != null) {
      return existing;
    }
    final stream = _eventChannel
        .receiveBroadcastStream()
        .map<BetamaxPipEvent>(BetamaxPipEvent.fromMap)
        .asBroadcastStream();
    _broadcastEvents = stream;
    return stream;
  }

  @override
  Future<void> updateParams(BetamaxPipParams params) {
    return _methodChannel.invokeMethod<void>('updateParams', params.toMap());
  }

  @override
  Future<bool> enterPip() async {
    final result = await _methodChannel.invokeMethod<Object?>('enterPip');
    if (result is bool) {
      return result;
    }
    throw FormatException(
      'Expected bool response from enterPip, got ${result.runtimeType}',
    );
  }
}
