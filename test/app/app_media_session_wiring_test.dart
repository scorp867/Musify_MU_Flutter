import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:musify_mu/app/app.dart';
import 'package:musify_mu/core/audio/android_media_session_bridge.dart';
import 'package:musify_mu/features/player/application/queue/mobius/queue_event.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_control_client.dart';
import 'package:musify_mu/features/player/data/esperanto/esperanto_transport.dart';
import 'package:musify_mu/features/player/domain/commands/pause_command.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';
import 'package:musify_mu/features/player/domain/models/player_response.dart';
import 'package:musify_mu/features/player/domain/models/player_state.dart';

import '../features/vault/integration/integration_test_helpers.dart';

final class _FakeControlClient extends ContextPlayerControlClient {
  _FakeControlClient() : super(InMemoryEsperantoTransport());

  final List<PauseCommand> pauseCommands = <PauseCommand>[];

  @override
  Future<PlayerResponse> pause(PauseCommand command) async {
    pauseCommands.add(command);
    return PlayerResponse.success;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const controlChannelName = AndroidMediaSessionBridge.controlChannelName;
  const eventChannelName = AndroidMediaSessionBridge.eventChannelName;

  late TestVaultHarness harness;
  late _FakeControlClient controlClient;
  late List<MethodCall> recordedCalls;
  late List<(double, bool)> duckUpdates;

  void configureViewport(WidgetTester tester) {
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
  }

  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() condition, {
    int maxPumps = 50,
  }) async {
    for (var i = 0; i < maxPumps && !condition(); i++) {
      await tester.pump(Duration.zero);
      if (!condition()) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
    }
  }

  Future<void> disposeBridgeInWidgetZone(
    WidgetTester tester,
    AndroidMediaSessionBridge bridge,
  ) async {
    var completed = false;
    unawaited(bridge.dispose().whenComplete(() => completed = true));
    await pumpUntil(tester, () => completed);
    expect(completed, isTrue);
  }

  Future<void> emitPlatformEvent(Map<String, Object?> event) async {
    final codec = const StandardMethodCodec();
    final ByteData envelope = codec.encodeSuccessEnvelope(event);
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(eventChannelName, envelope, (_) {});
  }

  setUp(() async {
    harness = TestVaultHarness();
    await harness.setup();
    controlClient = _FakeControlClient();
    recordedCalls = <MethodCall>[];
    duckUpdates = <(double, bool)>[];

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel(controlChannelName),
      (MethodCall call) async {
        recordedCalls.add(call);
        return null;
      },
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel(eventChannelName),
      (MethodCall call) async => null,
    );
  });

  tearDown(() async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel(controlChannelName),
      null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel(eventChannelName),
      null,
    );
    await harness.tearDown();
  });

  testWidgets(
    'MusifyApp starts GetIt-registered AndroidMediaSessionBridge, exposes it, and preserves singleton across unmount',
    (WidgetTester tester) async {
      configureViewport(tester);

      final bridge = AndroidMediaSessionBridge(
        queueController: harness.mobiusController,
        controlClient: controlClient,
        privacyProxy: harness.playbackPrivacyProxy,
        onDuckVolumeChanged: (double gain, bool isDucked) {
          duckUpdates.add((gain, isDucked));
        },
        isAndroidOverride: true,
      );
      GetIt.instance.registerSingleton<AndroidMediaSessionBridge>(
        bridge,
        dispose: (b) => b.dispose(),
      );
      expect(bridge.isStarted, isFalse);

      await tester.pumpWidget(
        MusifyApp(
          createAuthBloc: () => FakeAuthBloc(),
          createLocalMusicBloc: () => FakeLocalMusicBloc(),
        ),
      );
      await tester.pump();

      expect(bridge.isStarted, isTrue);
      expect(bridge.isDisposed, isFalse);

      final element = tester.element(find.byType(MaterialApp));
      expect(
        identical(element.read<AndroidMediaSessionBridge>(), bridge),
        isTrue,
      );

      // Emit active track state -> synced over control channel.
      harness.mobiusController.dispatch(
        PlayerStateChangedEvent(
          PlayerState.builder()
              .track(
                const ContextTrack(
                  uri: 'spotify:track:app-media-1',
                  uid: 'app-media-uid-1',
                  metadata: <String, String>{
                    'title': 'Wired Track',
                    'artist_name': 'Wired Artist',
                  },
                ),
              )
              .isPlaying(true)
              .build(),
        ),
      );
      await pumpUntil(
        tester,
        () => recordedCalls.any((c) => c.method == 'updatePlaybackState'),
      );
      expect(
        recordedCalls.any((c) => c.method == 'updatePlaybackState'),
        isTrue,
      );

      // Becoming noisy & duck events route cleanly through bridge while mounted.
      await emitPlatformEvent(<String, Object?>{
        'action': 'pause',
        'source': 'becoming_noisy',
        'systemInitiated': true,
      });
      await emitPlatformEvent(<String, Object?>{
        'action': 'duckVolume',
        'source': 'audio_focus_duck',
        'gain': 0.25,
        'isDucked': true,
      });
      await pumpUntil(
        tester,
        () => controlClient.pauseCommands.isNotEmpty && duckUpdates.isNotEmpty,
      );

      expect(controlClient.pauseCommands, hasLength(1));
      expect(
        controlClient.pauseCommands.single.pauseOrigin?.featureIdentifier,
        equals('becoming_noisy'),
      );
      expect(
        controlClient.pauseCommands.single.options?.systemInitiated,
        isTrue,
      );
      expect(duckUpdates, equals(<(double, bool)>[(0.25, true)]));

      // Unmounting MusifyApp does not prematurely dispose GetIt-owned bridge.
      await tester.pumpWidget(const SizedBox.shrink());
      expect(bridge.isDisposed, isFalse);

      var pendingDone = false;
      unawaited(bridge.pendingSync.whenComplete(() => pendingDone = true));
      await pumpUntil(tester, () => pendingDone);
      expect(pendingDone, isTrue);

      await disposeBridgeInWidgetZone(tester, bridge);
      expect(bridge.isDisposed, isTrue);
      expect(recordedCalls.last.method, equals('stop'));
    },
  );

  testWidgets(
    'MusifyApp rebinds explicit androidMediaSessionBridge on didUpdateWidget',
    (WidgetTester tester) async {
      configureViewport(tester);

      final bridgeA = AndroidMediaSessionBridge(
        queueController: harness.mobiusController,
        controlClient: controlClient,
        isAndroidOverride: true,
      );
      final bridgeB = AndroidMediaSessionBridge(
        queueController: harness.mobiusController,
        controlClient: controlClient,
        isAndroidOverride: true,
      );

      await tester.pumpWidget(
        MusifyApp(
          createAuthBloc: () => FakeAuthBloc(),
          createLocalMusicBloc: () => FakeLocalMusicBloc(),
          androidMediaSessionBridge: bridgeA,
        ),
      );
      await tester.pump();
      expect(bridgeA.isStarted, isTrue);
      expect(
        identical(
          tester.element(find.byType(MaterialApp)).read<AndroidMediaSessionBridge>(),
          bridgeA,
        ),
        isTrue,
      );

      await tester.pumpWidget(
        MusifyApp(
          createAuthBloc: () => FakeAuthBloc(),
          createLocalMusicBloc: () => FakeLocalMusicBloc(),
          androidMediaSessionBridge: bridgeB,
        ),
      );
      await tester.pump();
      expect(bridgeB.isStarted, isTrue);
      expect(
        identical(
          tester.element(find.byType(MaterialApp)).read<AndroidMediaSessionBridge>(),
          bridgeB,
        ),
        isTrue,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      var doneA = false;
      var doneB = false;
      unawaited(bridgeA.pendingSync.whenComplete(() => doneA = true));
      unawaited(bridgeB.pendingSync.whenComplete(() => doneB = true));
      await pumpUntil(tester, () => doneA && doneB);
      await disposeBridgeInWidgetZone(tester, bridgeA);
      await disposeBridgeInWidgetZone(tester, bridgeB);
    },
  );
}
