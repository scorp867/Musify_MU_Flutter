import 'package:flutter/services.dart';

/// Orientation lock modes matching `master_video_contract.md` §2.3 (`jw10.java`).
enum BetamaxOrientationMode {
  portrait('portrait'),
  landscape('landscape'),
  sensorLandscape('sensor_landscape'),
  sensorPortrait('sensor_portrait'),
  locked('locked'),
  unspecified('unspecified');

  const BetamaxOrientationMode(this.wireValue);

  final String wireValue;
}

/// Abstract orientation & immersive system-UI bridge (`master_video_contract.md` §2.3).
abstract interface class BetamaxOrientationBridge {
  Future<bool> setOrientation(BetamaxOrientationMode mode);

  Future<void> setImmersiveMode({
    required bool overlayVisible,
    required bool immersive,
  });
}

/// MethodChannel implementation backed by `um.musify.mu/betamax_orientation`.
final class MethodChannelBetamaxOrientationBridge
    implements BetamaxOrientationBridge {
  MethodChannelBetamaxOrientationBridge({MethodChannel? methodChannel})
    : _methodChannel = methodChannel ?? const MethodChannel(methodChannelName);

  static const String methodChannelName = 'um.musify.mu/betamax_orientation';

  final MethodChannel _methodChannel;

  @override
  Future<bool> setOrientation(BetamaxOrientationMode mode) async {
    final result = await _methodChannel.invokeMethod<Object?>(
      'setOrientation',
      <String, Object?>{'mode': mode.wireValue},
    );
    if (result is bool) {
      return result;
    }
    throw FormatException(
      'Expected bool response from setOrientation, got ${result.runtimeType}',
    );
  }

  @override
  Future<void> setImmersiveMode({
    required bool overlayVisible,
    required bool immersive,
  }) {
    return _methodChannel.invokeMethod<void>(
      'setImmersiveMode',
      <String, Object?>{
        'overlayVisible': overlayVisible,
        'immersive': immersive,
      },
    );
  }
}
