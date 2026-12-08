import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/audio/musify_native_audio_engine.dart';

void main() {
  group('NativeEngineState & NativeEngineStatus', () {
    test('NativeEngineStatus.fromInt maps auth, timeout, and offline codes accurately', () {
      expect(NativeEngineStatus.fromInt(0), equals(NativeEngineStatus.ok));
      expect(
        NativeEngineStatus.fromInt(-6),
        equals(NativeEngineStatus.errorAuth),
      );
      expect(
        NativeEngineStatus.fromInt(-7),
        equals(NativeEngineStatus.errorTimeout),
      );
      expect(
        NativeEngineStatus.fromInt(-8),
        equals(NativeEngineStatus.errorOffline),
      );
      expect(
        NativeEngineStatus.fromInt(-999),
        equals(NativeEngineStatus.errorInvalidState),
      );
    });

    test('NativeEngineState.fromInt maps all engine lifecycle states', () {
      for (final state in NativeEngineState.values) {
        expect(NativeEngineState.fromInt(state.value), equals(state));
      }
      expect(NativeEngineState.fromInt(-1), equals(NativeEngineState.uninitialized));
    });
  });
}
