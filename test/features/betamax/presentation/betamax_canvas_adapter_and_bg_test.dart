import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/betamax/betamax.dart';
import 'package:musify_mu/features/canvas/canvas.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../betamax_fakes.dart';

final class _FakeCanvasPreferenceRepository
    implements CanvasPreferenceRepository {
  _FakeCanvasPreferenceRepository({bool enabled = true})
    : _notifier = ValueNotifier<bool>(enabled);

  final ValueNotifier<bool> _notifier;
  final StreamController<bool> _streamController =
      StreamController<bool>.broadcast();

  @override
  bool get isCanvasEnabled => _notifier.value;

  @override
  ValueListenable<bool> get isCanvasEnabledListenable => _notifier;

  @override
  Stream<bool> get isCanvasEnabledStream => _streamController.stream;

  @override
  Future<void> setCanvasEnabled(bool enabled) async {
    _notifier.value = enabled;
    if (!_streamController.isClosed) {
      _streamController.add(enabled);
    }
  }

  @override
  void dispose() {
    _notifier.dispose();
    unawaited(_streamController.close());
  }
}

void main() {
  setUp(() {
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
  });

  group('BetamaxCanvasEngineAdapter', () {
    test(
      'configures muted looping canvas-video BetamaxPlayer with exact surface metadata',
      () async {
        final bridge = FakeBetamaxPlatformBridge();
        final adapter = BetamaxCanvasEngineAdapter.isolated(
          bridge: bridge,
          slotId: 'canvas-test-slot',
        );

        await adapter.loadAndPlayCanvas(
          url: 'https://canvaz.scdn.co/upload/artist/video.mp4',
          startPositionMs: 2450,
          loop: true,
        );

        expect(adapter.textureIdListenable.value, equals(100));
        expect(adapter.hasFirstFrameListenable.value, isFalse);

        final loadCalls = bridge.callsFor(
          'loadMedia',
          slotId: 'canvas-test-slot',
        );
        expect(loadCalls, hasLength(1));
        final loadArgs = loadCalls.single.args;
        expect(loadArgs['muted'], isTrue);
        expect(loadArgs['repeatMode'], equals(BetamaxRepeatMode.all));
        expect(loadArgs['startPositionMs'], equals(2450));
        expect(loadArgs['autoPlay'], isTrue);

        final attachedSurface = adapter.player.attachedSurfaceListenable.value;
        expect(attachedSurface, isNotNull);
        expect(
          attachedSurface?.configuration,
          equals(VideoSurfaceConfiguration.nowPlayingViewVerticalPortrait),
        );
        expect(attachedSurface?.priority, equals(VideoSurfacePriority.medium));
        expect(
          attachedSurface?.scaleType,
          equals(VideoSurfaceScaleType.aspectFill),
        );
        expect(
          adapter.player.currentPlayable?.media.isAudioOnlyAllowed,
          isFalse,
        );
        expect(
          adapter.player.currentPlayable?.featureOrigin,
          equals('canvas-video'),
        );

        // Emit first frame event -> adapter reflects hasFirstFrameListenable == true.
        bridge.emitEvent(
          const RenderedFirstFramePlatformEvent(
            slotId: 'canvas-test-slot',
            timestampMs: 1000,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(adapter.hasFirstFrameListenable.value, isTrue);

        await adapter.pause();
        expect(
          bridge.callsFor('pause', slotId: 'canvas-test-slot'),
          hasLength(1),
        );

        await adapter.resume();
        expect(
          bridge.callsFor('play', slotId: 'canvas-test-slot'),
          hasLength(1),
        );

        await adapter.stop();
        expect(
          bridge.callsFor('stop', slotId: 'canvas-test-slot'),
          hasLength(1),
        );

        adapter.dispose();
        await Future<void>.delayed(Duration.zero);
        await bridge.close();
      },
    );

    test(
      'Canvas surface predicate isolates canvas-video from non-canvas playables',
      () async {
        final bridge = FakeBetamaxPlatformBridge();
        final sharedSurfaceManager = VideoSurfaceManager();
        final factory = BetamaxPlayerFactory(
          bridge: bridge,
          surfaceManager: sharedSurfaceManager,
        );
        final adapter = BetamaxCanvasEngineAdapter(
          playerFactory: factory,
          surfaceManager: sharedSurfaceManager,
          slotId: 'canvas-shared-slot',
        );

        await adapter.loadAndPlayCanvas(
          url: 'https://canvaz.scdn.co/sample.mp4',
          startPositionMs: 0,
          loop: true,
        );

        final mainPlayable = Playable.create(
          media: PlayableMedia(uri: 'https://example.com/main.mp4'),
          featureOrigin: 'context-player',
        );
        expect(
          sharedSurfaceManager.selectWinningSurface(mainPlayable),
          isNull,
        );

        adapter.dispose();
        await Future<void>.delayed(Duration.zero);
        sharedSurfaceManager.dispose();
        await bridge.close();
      },
    );
  });

  group('CanvasVideoBackground', () {
    testWidgets(
      'starts invisible over cover art, fades in over 400ms on first frame, and obeys vault mask',
      (WidgetTester tester) async {
        final bridge = FakeBetamaxPlatformBridge();
        final adapter = BetamaxCanvasEngineAdapter.isolated(
          bridge: bridge,
          slotId: 'canvas-widget-slot',
        );
        final prefs = _FakeCanvasPreferenceRepository(enabled: true);
        final controller = CanvasPlaybackController(
          engineAdapter: adapter,
          preferenceRepository: prefs,
          randomMsGenerator: (_) => 1200,
        );

        const track = ContextTrack(
          uri: 'spotify:track:canvas1',
          metadata: <String, String>{
            'canvas.type': 'VIDEO_LOOPING_RANDOM',
            'canvas.url': 'https://canvaz.scdn.co/loop.mp4',
            'canvas.id': 'canvas-id-1',
          },
        );

        await controller.updateTrack(track);

        await tester.pumpWidget(
          MaterialApp(
            home: SizedBox(
              width: 300,
              height: 500,
              child: CanvasVideoBackground(
                controller: controller,
                videoSizeListenable: adapter.videoSizeListenable,
                coverArt: const ColoredBox(
                  key: ValueKey<String>('canvas_cover_art'),
                  color: Colors.grey,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('canvas_cover_art')),
          findsOneWidget,
        );
        expect(find.byType(Texture), findsOneWidget);

        // Before first frame, FadeTransition opacity must be 0.0.
        final initialFade = tester.widget<FadeTransition>(
          find.byKey(const ValueKey<String>('canvas_video_fade_transition')),
        );
        expect(initialFade.opacity.value, equals(0.0));

        // Emit first frame and advance through exact 400ms fade.
        bridge.emitEvent(
          const RenderedFirstFramePlatformEvent(
            slotId: 'canvas-widget-slot',
            timestampMs: 2000,
          ),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        final midFade = tester.widget<FadeTransition>(
          find.byKey(const ValueKey<String>('canvas_video_fade_transition')),
        );
        expect(midFade.opacity.value, greaterThan(0.2));
        expect(midFade.opacity.value, lessThan(0.9));

        await tester.pump(const Duration(milliseconds: 250));
        final fullFade = tester.widget<FadeTransition>(
          find.byKey(const ValueKey<String>('canvas_video_fade_transition')),
        );
        expect(fullFade.opacity.value, equals(1.0));

        // Engaging Vault mask immediately suppresses video texture.
        await tester.pumpWidget(
          MaterialApp(
            home: SizedBox(
              width: 300,
              height: 500,
              child: CanvasVideoBackground(
                controller: controller,
                videoSizeListenable: adapter.videoSizeListenable,
                isVaultMasked: true,
                coverArt: const ColoredBox(
                  key: ValueKey<String>('canvas_cover_art'),
                  color: Colors.grey,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(Texture), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('canvas_cover_art')),
          findsOneWidget,
        );

        await tester.runAsync(() async {
          controller.dispose();
          adapter.dispose();
          prefs.dispose();
          await bridge.close();
        });
      },
    );
  });
}
