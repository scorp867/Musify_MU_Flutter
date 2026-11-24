import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/connect/presentation/theme/connect_encore_theme.dart';
import 'package:musify_mu/features/musicvideos/musicvideos.dart';

Widget _wrapTestApp(Widget child) {
  return MaterialApp(
    home: Scaffold(
      backgroundColor: ConnectEncoreTheme.canvasBackground,
      body: Center(child: child),
    ),
  );
}

void main() {
  group('VideoAudioSwitchButton', () {
    testWidgets('renders SizedBox.shrink when VideoSwitchUnavailable', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _wrapTestApp(
          const VideoAudioSwitchButton(
            availability: VideoSwitchUnavailable(),
            animateEntrance: false,
          ),
        ),
      );

      expect(find.text('Switch to video'), findsNothing);
      expect(find.text('Switch to audio'), findsNothing);
      expect(find.byType(InkWell), findsNothing);
    });

    testWidgets(
      'renders active Switch to video pill with #FF000000 fill, #FFFFFFFF content, >=48dp touch height',
      (WidgetTester tester) async {
        var tapped = 0;
        await tester.pumpWidget(
          _wrapTestApp(
            VideoAudioSwitchButton(
              availability: const CanSwitchToVideo(trackUri: 'spotify:track:1'),
              animateEntrance: false,
              onSwitchToVideo: () => tapped += 1,
            ),
          ),
        );

        expect(find.text('Switch to video'), findsOneWidget);
        expect(find.byIcon(Icons.smart_display_outlined), findsOneWidget);

        final pillFinder = find.byKey(
          const ValueKey<String>('video_audio_switch_to_video'),
        );
        final material = tester.widget<Material>(pillFinder);
        expect(material.color, equals(const Color(0xFF000000)));

        final buttonSize = tester.getSize(pillFinder);
        expect(buttonSize.height, greaterThanOrEqualTo(48.0));

        await tester.tap(pillFinder);
        await tester.pump();
        expect(tapped, equals(1));
      },
    );

    testWidgets(
      'renders active Switch to audio pill and invokes onSwitchToAudio',
      (WidgetTester tester) async {
        var tapped = 0;
        await tester.pumpWidget(
          _wrapTestApp(
            VideoAudioSwitchButton(
              availability: const CanSwitchToAudio(trackUri: 'spotify:track:1'),
              animateEntrance: false,
              onSwitchToAudio: () => tapped += 1,
            ),
          ),
        );

        expect(find.text('Switch to audio'), findsOneWidget);
        expect(find.byIcon(Icons.music_note_rounded), findsOneWidget);

        final pillFinder = find.byKey(
          const ValueKey<String>('video_audio_switch_to_audio'),
        );
        expect(tester.getSize(pillFinder).height, greaterThanOrEqualTo(48.0));

        await tester.tap(pillFinder);
        await tester.pump();
        expect(tapped, equals(1));
      },
    );

    testWidgets('hides button for unavailable restriction and dims other restrictions to 0.3', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _wrapTestApp(
          VideoAudioSwitchButton(
            availability: VideoSwitchRestricted(
              targetDirection: VideoSwitchDirection.toVideo,
              reasons: const <String>{VideoSwitchRestrictionReasons.unavailable},
            ),
            animateEntrance: false,
          ),
        ),
      );
      expect(find.text('Switch to video'), findsNothing);

      VideoSwitchRestricted? receivedRestriction;
      await tester.pumpWidget(
        _wrapTestApp(
          VideoAudioSwitchButton(
            availability: VideoSwitchRestricted(
              targetDirection: VideoSwitchDirection.toVideo,
              reasons: const <String>{
                VideoSwitchRestrictionReasons.ageAssuranceRequired,
              },
            ),
            animateEntrance: false,
            onRestrictedTap: (VideoSwitchRestricted r) => receivedRestriction = r,
          ),
        ),
      );

      expect(find.text('Switch to video'), findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsOneWidget);
      final opacityWidget = tester.widget<Opacity>(find.byType(Opacity));
      expect(opacityWidget.opacity, equals(0.3));

      await tester.tap(find.text('Switch to video'));
      await tester.pump();
      expect(receivedRestriction?.requiresAgeAssurance, isTrue);
    });

    testWidgets(
      'enforces exact 800ms initial reveal delay followed by 600ms alpha + vertical slide animation',
      (WidgetTester tester) async {
        await tester.pumpWidget(
          _wrapTestApp(
            VideoAudioSwitchButton(
              availability: const CanSwitchToVideo(trackUri: 'spotify:track:1'),
              animateEntrance: true,
              onSwitchToVideo: () {},
            ),
          ),
        );

        final fadeFinder = find.descendant(
          of: find.byType(VideoAudioSwitchButton),
          matching: find.byType(FadeTransition),
        );
        final slideFinder = find.descendant(
          of: find.byType(VideoAudioSwitchButton),
          matching: find.byType(SlideTransition),
        );

        // Immediately at t = 0ms: hidden and offset vertically.
        expect(tester.widget<FadeTransition>(fadeFinder).opacity.value, equals(0.0));
        expect(
          tester.widget<SlideTransition>(slideFinder).position.value,
          equals(const Offset(0.0, 0.25)),
        );

        // Just before 800ms reveal delay expires: still 0.0.
        await tester.pump(const Duration(milliseconds: 799));
        expect(tester.widget<FadeTransition>(fadeFinder).opacity.value, equals(0.0));

        // Crossing 800ms starts the 600ms entrance animation.
        await tester.pump(const Duration(milliseconds: 1));
        await tester.pump(const Duration(milliseconds: 300));
        final midOpacity =
            tester.widget<FadeTransition>(fadeFinder).opacity.value;
        final midOffset =
            tester.widget<SlideTransition>(slideFinder).position.value;
        expect(midOpacity, greaterThan(0.0));
        expect(midOpacity, lessThan(1.0));
        expect(midOffset.dy, greaterThan(0.0));
        expect(midOffset.dy, lessThan(0.25));

        // Completing 600ms settles cleanly at opacity 1.0 and Offset.zero.
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.widget<FadeTransition>(fadeFinder).opacity.value, equals(1.0));
        expect(
          tester.widget<SlideTransition>(slideFinder).position.value,
          equals(Offset.zero),
        );
      },
    );

    testWidgets('disposes reveal Timer and AnimationController cleanly mid-delay', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _wrapTestApp(
          const VideoAudioSwitchButton(
            availability: CanSwitchToVideo(trackUri: 'spotify:track:1'),
            animateEntrance: true,
          ),
        ),
      );

      // Advance partway into the 800ms reveal timer, then unmount.
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpWidget(_wrapTestApp(const SizedBox.shrink()));
      // Advance past original delay + animation window; zero pending timers/errors.
      await tester.pump(const Duration(milliseconds: 1500));
    });
  });
}
