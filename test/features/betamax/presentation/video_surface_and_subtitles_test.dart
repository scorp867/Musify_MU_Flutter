import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/betamax/betamax.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../betamax_fakes.dart';

void main() {
  setUp(() {
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('VideoSurfaceView', () {
    testWidgets(
      'auto-registers/unregisters, renders Texture per ScaleType, fires 800ms delayed throbber, and gates subtitles',
      (WidgetTester tester) async {
        final bridge = FakeBetamaxPlatformBridge();
        final surfaceManager = VideoSurfaceManager();
        final player = BetamaxPlayer(
          slotId: 'video-ui-slot',
          bridge: bridge,
          surfaceManager: surfaceManager,
        );

        var firstFrameCount = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 320,
                height: 180,
                child: VideoSurfaceView(
                  player: player,
                  surfaceManager: surfaceManager,
                  configuration:
                      VideoSurfaceConfiguration.nowPlayingViewVerticalPortrait,
                  priority: VideoSurfacePriority.medium,
                  scaleType: VideoSurfaceScaleType.aspectFit,
                  onFirstFrameRendered: () => firstFrameCount += 1,
                  placeholder: const Text('PLACEHOLDER'),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(surfaceManager.hasRegisteredSurfaces, isTrue);
        expect(find.text('PLACEHOLDER'), findsOneWidget);

        await player.play(
          Playable.create(
            media: PlayableMedia(uri: 'https://example.com/video.mp4'),
            featureOrigin: 'now-playing',
          ),
          PlayOptions(),
        );
        await tester.pump();

        expect(find.byType(Texture), findsOneWidget);
        expect(find.text('PLACEHOLDER'), findsNothing);

        // Video size update -> BoxFit.contain for aspectFit.
        bridge.emitEvent(
          const VideoSizePlatformEvent(
            slotId: 'video-ui-slot',
            width: 1920,
            height: 1080,
            pixelWidthHeightRatio: 1.0,
          ),
        );
        await tester.pump();
        await tester.pump();
        final fitted = tester.widget<FittedBox>(find.byType(FittedBox));
        expect(fitted.fit, equals(BoxFit.contain));

        // Subtitle cue appears because nowPlayingViewVerticalPortrait.supportsSubtitles == true.
        bridge.emitEvent(
          SubtitleCuesPlatformEvent(
            slotId: 'video-ui-slot',
            cues: const <SubtitleCue>[SubtitleCue(text: 'Hello Spotify Video')],
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(find.text('Hello Spotify Video'), findsOneWidget);

        // 800ms delayed buffering throbber: hidden at 700ms, visible at 800ms.
        bridge.emitEvent(
          const PlaybackStatePlatformEvent(
            slotId: 'video-ui-slot',
            state: ExoPlaybackState.buffering,
            playWhenReady: true,
            isPlaying: false,
            positionMs: 1000,
            bufferedPositionMs: 1000,
            durationMs: 60000,
            playbackSpeed: 1.0,
            timestampMs: 100,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 700));
        expect(
          find.byKey(const ValueKey<String>('video_surface_buffering_throbber')),
          findsNothing,
        );

        await tester.pump(const Duration(milliseconds: 120));
        expect(
          find.byKey(const ValueKey<String>('video_surface_buffering_throbber')),
          findsOneWidget,
        );

        // Playing + first frame cancels throbber and fires onFirstFrameRendered once.
        bridge.emitEvent(
          const PlaybackStatePlatformEvent(
            slotId: 'video-ui-slot',
            state: ExoPlaybackState.ready,
            playWhenReady: true,
            isPlaying: true,
            positionMs: 1000,
            bufferedPositionMs: 5000,
            durationMs: 60000,
            playbackSpeed: 1.0,
            timestampMs: 200,
          ),
        );
        bridge.emitEvent(
          const RenderedFirstFramePlatformEvent(
            slotId: 'video-ui-slot',
            timestampMs: 210,
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('video_surface_buffering_throbber')),
          findsNothing,
        );
        expect(firstFrameCount, equals(1));

        // Switching to nowPlayingBar suppresses SubtitleOverlay (supportsSubtitles == false).
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 320,
                height: 180,
                child: VideoSurfaceView(
                  player: player,
                  surfaceManager: surfaceManager,
                  configuration: VideoSurfaceConfiguration.nowPlayingBar,
                  priority: VideoSurfacePriority.low,
                  scaleType: VideoSurfaceScaleType.aspectFill,
                  placeholder: const Text('PLACEHOLDER'),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Hello Spotify Video'), findsNothing);
        expect(
          tester.widget<FittedBox>(find.byType(FittedBox)).fit,
          BoxFit.cover,
        );

        // Vault mask unregisters surface and renders placeholder ONLY.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 320,
                height: 180,
                child: VideoSurfaceView(
                  player: player,
                  surfaceManager: surfaceManager,
                  configuration:
                      VideoSurfaceConfiguration.nowPlayingViewVerticalPortrait,
                  isVaultMasked: true,
                  placeholder: const Text('VAULT_PLACEHOLDER'),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(surfaceManager.hasRegisteredSurfaces, isFalse);
        expect(find.byType(Texture), findsNothing);
        expect(find.text('VAULT_PLACEHOLDER'), findsOneWidget);

        // Unmounting cleans up cleanly.
        await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        await tester.pump();
        expect(surfaceManager.hasRegisteredSurfaces, isFalse);

        await tester.runAsync(() async {
          await player.dispose();
          surfaceManager.dispose();
          await bridge.close();
        });
      },
    );
  });

  group('SubtitleOverlay & SubtitleSelectorSheet', () {
    testWidgets(
      'renders Spotify a1d white-on-black caption box honoring alignment/line/position/size',
      (WidgetTester tester) async {
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 225,
                child: SubtitleOverlay(
                  cues: <SubtitleCue>[
                    SubtitleCue(
                      text: 'Line one cue',
                      alignment: 'left',
                      line: 0.75,
                      position: 0.5,
                      size: 0.8,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        final textWidget = tester.widget<Text>(find.text('Line one cue'));
        expect(textWidget.textAlign, equals(TextAlign.left));
        expect(textWidget.style?.color, equals(const Color(0xFFFFFFFF)));

        final box = tester.widget<DecoratedBox>(
          find.ancestor(
            of: find.text('Line one cue'),
            matching: find.byType(DecoratedBox),
          ),
        );
        final decoration = box.decoration as BoxDecoration;
        expect(decoration.color, equals(const Color(0xFF000000)));
      },
    );

    testWidgets(
      'SubtitleSelectorSheet persists video.subtitles and video.subtitles_cc and fires callback',
      (WidgetTester tester) async {
        final prefs = await SharedPreferences.getInstance();
        Subtitle? picked;

        const enCc = Subtitle(languageCode: 'en', isClosedCaption: true);
        const es = Subtitle(languageCode: 'es', isClosedCaption: false);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SubtitleSelectorSheet(
                availableSubtitles: const <Subtitle>[enCc, es],
                selectedSubtitle: null,
                sharedPreferences: prefs,
                popOnSelect: false,
                onSubtitleSelected: (Subtitle? sub) => picked = sub,
              ),
            ),
          ),
        );

        expect(find.text('Off'), findsOneWidget);
        expect(find.text('English'), findsOneWidget);
        expect(find.text('CC'), findsOneWidget);
        expect(find.text('Spanish'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('subtitle_option_en-x-cc')),
        );
        await tester.pumpAndSettle();

        expect(picked, equals(enCc));
        expect(prefs.getString('video.subtitles'), equals('en'));
        expect(prefs.getBool('video.subtitles_cc'), isTrue);
        expect(SubtitlePreferenceKeys.loadSavedSubtitle(prefs), equals(enCc));

        await tester.tap(
          find.byKey(const ValueKey<String>('subtitle_option_off')),
        );
        await tester.pumpAndSettle();

        expect(picked, isNull);
        expect(prefs.getString('video.subtitles'), isNull);
        expect(prefs.getBool('video.subtitles_cc'), isFalse);
      },
    );
  });
}
