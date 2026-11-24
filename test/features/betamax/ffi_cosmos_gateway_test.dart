import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/betamax/betamax.dart';

void main() {
  group('FfiVideoPlayerCosmosGateway', () {
    test(
      'registers ReceivePort on construction, forwards String & Uint8List commands, and unregisters on dispose',
      () async {
        final registeredPorts = <int>[];
        final testPort = ReceivePort('test_videoplayer_commands');

        final gateway = FfiVideoPlayerCosmosGateway.forTesting(
          commandPort: testPort,
          setCommandPort: registeredPorts.add,
          subscribe: () => 0,
          postState: (_, _) => 0,
          postAdvance: (_, _) => 0,
          postError: (_, _) => 0,
          postEvent: (_, _) => 0,
          updateVideoPolicy: ({
            required bool mixedVideoEnabled,
            required bool videoNetworkAvailable,
          }) {},
          updateVideoConfig: ({
            required double playbackSpeed,
            String? subtitleLang,
            required bool closedCaptions,
          }) {},
        );

        expect(registeredPorts, equals(<int>[testPort.sendPort.nativePort]));
        expect(gateway.nativeCommandPort, equals(testPort.sendPort.nativePort));
        expect(gateway.isDisposed, isFalse);

        final received = <String>[];
        final sub = gateway.commandJsonStream.listen(received.add);

        testPort.sendPort.send('{"type":"SUBSCRIBED","config":{}}');
        testPort.sendPort.send(
          Uint8List.fromList(utf8.encode('{"type":"RESUME","title":"日本語"}')),
        );
        // Empty string payloads are ignored.
        testPort.sendPort.send('');

        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(
          received,
          equals(<String>[
            '{"type":"SUBSCRIBED","config":{}}',
            '{"type":"RESUME","title":"日本語"}',
          ]),
        );

        await sub.cancel();
        gateway.dispose();
        // Idempotent second dispose does not re-unregister.
        gateway.dispose();

        expect(gateway.isDisposed, isTrue);
        expect(
          registeredPorts,
          equals(<int>[testPort.sendPort.nativePort, 0]),
        );
      },
    );

    test(
      'forwards subscribe, postState/Advance/Error/Event with exact UTF-8 byte lengths, policy, and config',
      () async {
        var subscribeCalls = 0;
        final statePosts = <(String, int)>[];
        final advancePosts = <(String, int)>[];
        final errorPosts = <(String, int)>[];
        final eventPosts = <(String, int)>[];
        final policies = <(bool, bool)>[];
        final configs = <(double, String?, bool)>[];

        final gateway = FfiVideoPlayerCosmosGateway.forTesting(
          setCommandPort: (_) {},
          subscribe: () {
            subscribeCalls += 1;
            return 0;
          },
          postState: (String json, int byteLen) {
            statePosts.add((json, byteLen));
            return 0;
          },
          postAdvance: (String json, int byteLen) {
            advancePosts.add((json, byteLen));
            return -2;
          },
          postError: (String json, int byteLen) {
            errorPosts.add((json, byteLen));
            return 0;
          },
          postEvent: (String json, int byteLen) {
            eventPosts.add((json, byteLen));
            return 0;
          },
          updateVideoPolicy: ({
            required bool mixedVideoEnabled,
            required bool videoNetworkAvailable,
          }) {
            policies.add((mixedVideoEnabled, videoNetworkAvailable));
          },
          updateVideoConfig: ({
            required double playbackSpeed,
            String? subtitleLang,
            required bool closedCaptions,
          }) {
            configs.add((playbackSpeed, subtitleLang, closedCaptions));
          },
        );

        await gateway.subscribe();
        expect(subscribeCalls, equals(1));

        // Multi-byte UTF-8 JSON verifies exact UTF-8 byte count vs Dart UTF-16 length.
        const multiByteJson = '{"track":"Café 音楽"}';
        final expectedBytes = utf8.encode(multiByteJson).length;
        expect(expectedBytes, greaterThan(multiByteJson.length));

        expect(await gateway.postState(multiByteJson), equals(0));
        expect(await gateway.postAdvance('{"reason":"finished"}'), equals(-2));
        expect(await gateway.postError('{"type":"timeout"}'), equals(0));
        expect(await gateway.postEvent('{}'), equals(0));

        expect(statePosts, equals(<(String, int)>[(multiByteJson, expectedBytes)]));
        expect(
          advancePosts,
          equals(<(String, int)>[('{"reason":"finished"}', 21)]),
        );
        expect(
          errorPosts,
          equals(<(String, int)>[('{"type":"timeout"}', 18)]),
        );
        expect(eventPosts, equals(<(String, int)>[('{}', 2)]));

        await gateway.updateVideoPolicy(
          mixedVideoEnabled: false,
          videoNetworkAvailable: true,
        );
        await gateway.updateVideoConfig(
          playbackSpeed: 1.5,
          subtitleLang: 'en',
          closedCaptions: true,
        );
        await gateway.updateVideoConfig(
          playbackSpeed: 1.0,
          subtitleLang: null,
          closedCaptions: false,
        );

        expect(policies, equals(<(bool, bool)>[(false, true)]));
        expect(
          configs,
          equals(<(double, String?, bool)>[
            (1.5, 'en', true),
            (1.0, null, false),
          ]),
        );

        await expectLater(
          gateway.updateVideoConfig(
            playbackSpeed: 0.0,
            subtitleLang: 'en',
            closedCaptions: false,
          ),
          throwsArgumentError,
        );

        gateway.dispose();

        // After dispose, post* returns -3 (invalid handle) and subscribe throws StateError.
        expect(await gateway.postState('{}'), equals(-3));
        expect(await gateway.postAdvance('{}'), equals(-3));
        expect(await gateway.postError('{}'), equals(-3));
        expect(await gateway.postEvent('{}'), equals(-3));
        await expectLater(gateway.subscribe(), throwsStateError);
      },
    );

    test('subscribe throws StateError when native status is non-zero', () async {
      final gateway = FfiVideoPlayerCosmosGateway.forTesting(
        setCommandPort: (_) {},
        subscribe: () => -3,
        postState: (_, _) => 0,
        postAdvance: (_, _) => 0,
        postError: (_, _) => 0,
        postEvent: (_, _) => 0,
        updateVideoPolicy: ({
          required bool mixedVideoEnabled,
          required bool videoNetworkAvailable,
        }) {},
        updateVideoConfig: ({
          required double playbackSpeed,
          String? subtitleLang,
          required bool closedCaptions,
        }) {},
      );

      await expectLater(gateway.subscribe(), throwsStateError);
      gateway.dispose();
    });
  });
}
