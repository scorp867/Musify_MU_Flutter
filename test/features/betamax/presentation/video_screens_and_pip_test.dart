import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/betamax/betamax.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../betamax_fakes.dart';

final class _FakeOrientationBridge implements BetamaxOrientationBridge {
  final List<BetamaxOrientationMode> orientationCalls =
      <BetamaxOrientationMode>[];
  final List<({bool overlayVisible, bool immersive})> immersiveCalls =
      <({bool overlayVisible, bool immersive})>[];

  @override
  Future<bool> setOrientation(BetamaxOrientationMode mode) async {
    orientationCalls.add(mode);
    return true;
  }

  @override
  Future<void> setImmersiveMode({
    required bool overlayVisible,
    required bool immersive,
  }) async {
    immersiveCalls.add((overlayVisible: overlayVisible, immersive: immersive));
  }
}

final class _FakePipBridge implements BetamaxPipBridge {
  final StreamController<BetamaxPipEvent> _controller =
      StreamController<BetamaxPipEvent>.broadcast();

  void emit(BetamaxPipEvent event) => _controller.add(event);

  @override
  Stream<BetamaxPipEvent> get events => _controller.stream;

  @override
  Future<bool> enterPip() async => true;

  @override
  Future<void> updateParams(BetamaxPipParams params) async {}

  Future<void> close() => _controller.close();
}

void main() {
  setUp(() {
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
  });

  group('VideoSettingsSheet', () {
    testWidgets(
      'displays speed presets, triggers subtitles, and toggles audio-only podcasts switch',
      (WidgetTester tester) async {
        double? selectedSpeed;
        var subtitlesTapped = false;
        bool? audioOnlyToggled;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: VideoSettingsSheet(
                currentPlaybackSpeed: 1.0,
                selectedSubtitle: const Subtitle(
                  languageCode: 'en',
                  isClosedCaption: true,
                ),
                streamAudioOnlyForPodcasts: false,
                onPlaybackSpeedSelected: (double s) => selectedSpeed = s,
                onSubtitlesPressed: () => subtitlesTapped = true,
                onStreamAudioOnlyChanged: (bool v) => audioOnlyToggled = v,
              ),
            ),
          ),
        );

        for (final preset in BetamaxVideoTokens.playbackSpeedPresets) {
          final label = BetamaxVideoTokens.formatPlaybackSpeed(preset);
          expect(find.text(label), findsOneWidget);
        }

        await tester.tap(
          find.byKey(const ValueKey<String>('video_speed_chip_1.5x')),
        );
        expect(selectedSpeed, equals(1.5));

        expect(find.text('EN (CC)'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey<String>('video_settings_subtitles_row')),
        );
        expect(subtitlesTapped, isTrue);

        await tester.tap(
          find.byKey(
            const ValueKey<String>('video_settings_audio_only_podcasts_switch'),
          ),
        );
        expect(audioOnlyToggled, isTrue);
      },
    );
  });

  group('VideoFirstNowPlayingView & MinimizedVideoStickyHeader', () {
    testWidgets(
      'renders 16:9 portrait video with medium priority and 48dp+ interactive overlay buttons',
      (WidgetTester tester) async {
        final bridge = FakeBetamaxPlatformBridge();
        final surfaceManager = VideoSurfaceManager();
        final player = BetamaxPlayer(
          slotId: 'vf-slot',
          bridge: bridge,
          surfaceManager: surfaceManager,
        );

        var playPauseTaps = 0;
        var captionsTaps = 0;
        var settingsTaps = 0;
        var collapseTaps = 0;
        var fullscreenTaps = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Column(
                children: <Widget>[
                  VideoFirstNowPlayingView(
                    player: player,
                    surfaceManager: surfaceManager,
                    isPlaying: false,
                    onPlayPause: () => playPauseTaps += 1,
                    onSecondaryLeftPressed: () {},
                    onSecondaryRightPressed: () {},
                    onCaptionsPressed: () => captionsTaps += 1,
                    onSettingsPressed: () => settingsTaps += 1,
                    onCollapseVideoPressed: () => collapseTaps += 1,
                    onFullscreenPressed: () => fullscreenTaps += 1,
                  ),
                  MinimizedVideoStickyHeader(
                    player: player,
                    surfaceManager: surfaceManager,
                    title: 'Music Video Track',
                    subtitle: 'Artist Name',
                    isPlaying: false,
                    onPlayPause: () {},
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();

        // Both portrait (medium) and stickyHeader (low) registered; portrait wins.
        expect(surfaceManager.registeredSurfaces, hasLength(2));
        expect(
          surfaceManager.winningSurfaceListenable.value?.configuration,
          equals(VideoSurfaceConfiguration.nowPlayingViewVerticalPortrait),
        );
        expect(
          surfaceManager.winningSurfaceListenable.value?.priority,
          equals(VideoSurfacePriority.medium),
        );

        // Verify minimum 48dp touch targets on all portrait overlay buttons.
        for (final keyName in <String>[
          'overlayPlayPauseButton',
          'overlaySecondaryPlaybackButtonLeft',
          'overlaySecondaryPlaybackButtonRight',
          'overlay_captions_button',
          'video_settings_button',
          'overlayCollapseVideoButton',
          'overlayFullScreenButton',
        ]) {
          final size = tester.getSize(find.byKey(ValueKey<String>(keyName)));
          expect(size.width, greaterThanOrEqualTo(48.0), reason: keyName);
          expect(size.height, greaterThanOrEqualTo(48.0), reason: keyName);
        }

        await tester.tap(
          find.byKey(const ValueKey<String>('overlayPlayPauseButton')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('overlay_captions_button')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('video_settings_button')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('overlayCollapseVideoButton')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('overlayFullScreenButton')),
        );
        await tester.pump();

        expect(playPauseTaps, equals(1));
        expect(captionsTaps, equals(1));
        expect(settingsTaps, equals(1));
        expect(collapseTaps, equals(1));
        expect(fullscreenTaps, equals(1));

        await player.dispose();
        surfaceManager.dispose();
        await bridge.close();
      },
    );
  });

  group('FullscreenVideoScreen', () {
    testWidgets(
      'locks sensorLandscape & immersive mode on mount, updates on overlay hide, and restores on dispose',
      (WidgetTester tester) async {
        final bridge = FakeBetamaxPlatformBridge();
        final surfaceManager = VideoSurfaceManager();
        final orientationBridge = _FakeOrientationBridge();
        final player = BetamaxPlayer(
          slotId: 'fs-slot',
          bridge: bridge,
          surfaceManager: surfaceManager,
        );

        await player.play(
          Playable.create(
            media: PlayableMedia(uri: 'https://example.com/fs.mp4'),
            featureOrigin: 'fullscreen',
          ),
          PlayOptions(),
        );

        var switchedToAudio = false;
        var exitedFullscreen = false;

        tester.view.physicalSize = const Size(840, 390);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: FullscreenVideoScreen(
              player: player,
              surfaceManager: surfaceManager,
              orientationBridge: orientationBridge,
              playbackState: const FullscreenVideoPlaybackState(
                trackTitle: 'Live Concert Video',
                contextTitle: 'PLAYING FROM ALBUM',
                isPlaying: true,
                positionMs: 30000,
                durationMs: 180000,
                playbackSpeed: 1.25,
                hasActiveSubtitle: true,
              ),
              onPlayPause: () {},
              onPreviousTrack: () {},
              onNextTrack: () {},
              onSpeedPressed: () {},
              onCaptionsPressed: () {},
              onSwitchToAudio: () => switchedToAudio = true,
              onExitFullscreen: () => exitedFullscreen = true,
            ),
          ),
        );
        await tester.pump();

        expect(
          orientationBridge.orientationCalls,
          equals(<BetamaxOrientationMode>[
            BetamaxOrientationMode.sensorLandscape,
          ]),
        );
        expect(
          orientationBridge.immersiveCalls,
          equals(<({bool overlayVisible, bool immersive})>[
            (overlayVisible: true, immersive: true),
          ]),
        );

        expect(
          surfaceManager.winningSurfaceListenable.value?.configuration,
          equals(VideoSurfaceConfiguration.fullscreen),
        );
        expect(
          surfaceManager.winningSurfaceListenable.value?.priority,
          equals(VideoSurfacePriority.high),
        );

        expect(find.text('Live Concert Video'), findsOneWidget);
        expect(find.text('1.25x'), findsOneWidget);

        await tester.tap(
          find.byKey(
            const ValueKey<String>('fullscreen_switch_to_audio_button'),
          ),
        );
        expect(switchedToAudio, isTrue);

        // Wait 3500ms for overlay auto-hide -> immersive mode switches to overlayVisible: false.
        await tester.pump(const Duration(milliseconds: 3600));
        expect(
          orientationBridge.immersiveCalls.last,
          equals((overlayVisible: false, immersive: true)),
        );

        // Tap center to bring overlay back and exit fullscreen.
        await tester.tapAt(const Offset(420, 195));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.tap(
          find.byKey(const ValueKey<String>('fullscreen_exit_button')),
        );
        expect(exitedFullscreen, isTrue);

        // Pop / unmount restores unspecified orientation & non-immersive system UI.
        await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        await tester.pump();

        expect(
          orientationBridge.orientationCalls.last,
          equals(BetamaxOrientationMode.unspecified),
        );
        expect(
          orientationBridge.immersiveCalls.last,
          equals((overlayVisible: true, immersive: false)),
        );

        await tester.runAsync(() async {
          await player.dispose();
          surfaceManager.dispose();
          await bridge.close();
        });
      },
    );
  });

  group('PipVideoOverlay', () {
    testWidgets(
      'swaps to high-priority pictureInPicture surface without subtitles and renders Ad badge when ad',
      (WidgetTester tester) async {
        final bridge = FakeBetamaxPlatformBridge();
        final surfaceManager = VideoSurfaceManager();
        final pipBridge = _FakePipBridge();
        final pipStateController = BetamaxPipStateController(bridge: pipBridge);
        final player = BetamaxPlayer(
          slotId: 'pip-slot',
          bridge: bridge,
          surfaceManager: surfaceManager,
        );

        await player.play(
          Playable.create(
            media: PlayableMedia(uri: 'https://example.com/ad.mp4'),
            featureOrigin: 'pip-test',
          ),
          PlayOptions(),
        );
        bridge.emitEvent(
          SubtitleCuesPlatformEvent(
            slotId: 'pip-slot',
            cues: const <SubtitleCue>[
              SubtitleCue(text: 'Should Not Render In PiP'),
            ],
          ),
        );

        final receivedActions = <PipRemoteAction>[];

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PipVideoOverlay(
                player: player,
                surfaceManager: surfaceManager,
                pipBridge: pipBridge,
                isInPipListenable: pipStateController.isInPipListenable,
                isAdvertisement: true,
                onRemoteAction: receivedActions.add,
                child: const Text('MAIN_APP_CONTENT'),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('MAIN_APP_CONTENT'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('pip_video_overlay_container')),
          findsNothing,
        );

        // Enter PiP via platform event.
        pipBridge.emit(const PipModeChangedEvent(isInPip: true));
        await tester.pump();
        await tester.pump();
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('pip_video_overlay_container')),
          findsOneWidget,
        );
        expect(find.byType(Texture), findsOneWidget);
        expect(find.text('Should Not Render In PiP'), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('pip_ad_label')),
          findsOneWidget,
        );
        expect(find.text('Ad'), findsOneWidget);

        expect(
          surfaceManager.winningSurfaceListenable.value?.configuration,
          equals(VideoSurfaceConfiguration.pictureInPicture),
        );
        expect(
          surfaceManager.winningSurfaceListenable.value?.priority,
          equals(VideoSurfacePriority.high),
        );

        // Remote action forwarded cleanly.
        pipBridge.emit(
          const PipRemoteActionEvent(action: PipRemoteAction.seekForward15),
        );
        await tester.pump();
        await tester.pump();
        expect(
          receivedActions,
          equals(<PipRemoteAction>[PipRemoteAction.seekForward15]),
        );

        // Exit PiP restores child and unregisters PiP surface.
        pipBridge.emit(const PipModeChangedEvent(isInPip: false));
        await tester.pump();
        await tester.pump();
        expect(
          find.byKey(const ValueKey<String>('pip_video_overlay_container')),
          findsNothing,
        );
        expect(surfaceManager.hasRegisteredSurfaces, isFalse);

        await tester.runAsync(() async {
          pipStateController.dispose();
          await player.dispose();
          surfaceManager.dispose();
          await pipBridge.close();
          await bridge.close();
        });
      },
    );
  });
}
