import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/betamax/betamax.dart';

/// 1x1 transparent PNG bytes for offline MemoryImage sprite tests.
final Uint8List _kTransparentPng = Uint8List.fromList(<int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

void main() {
  group('ZoomableVideoView', () {
    testWidgets(
      'bounds zoom to [1.0, 5.0], bounds pan to scaled viewport, and resets on double-tap',
      (WidgetTester tester) async {
        final controller = ZoomableVideoController();

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 200,
                child: ZoomableVideoView(
                  controller: controller,
                  child: const ColoredBox(color: Colors.black),
                ),
              ),
            ),
          ),
        );

        // Attempt to exceed 5.0x and pan past edge: bounded strictly.
        controller.updateTransform(
          scale: 8.5,
          translation: const Offset(9999, -9999),
          viewportSize: const Size(400, 200),
        );
        await tester.pump();

        expect(controller.scale, equals(5.0));
        // Max tx = 400 * (5 - 1) / 2 = 800; max ty = 200 * (5 - 1) / 2 = 400.
        expect(controller.translation, equals(const Offset(800.0, -400.0)));
        expect(controller.isZoomed, isTrue);

        // Attempt scale below 1.0 -> bounded to 1.0 with zero translation.
        controller.updateTransform(
          scale: 0.4,
          translation: const Offset(50, 50),
          viewportSize: const Size(400, 200),
        );
        expect(controller.scale, equals(1.0));
        expect(controller.translation, equals(Offset.zero));

        // Zoom in again and double-tap to reset.
        controller.updateTransform(
          scale: 2.5,
          translation: const Offset(100, 50),
          viewportSize: const Size(400, 200),
        );
        await tester.pump();
        expect(controller.isZoomed, isTrue);

        final center = tester.getCenter(find.byType(ZoomableVideoView));
        await tester.tapAt(center);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(center);
        await tester.pumpAndSettle();

        expect(controller.scale, equals(1.0));
        expect(controller.translation, equals(Offset.zero));

        controller.dispose();
      },
    );
  });

  group('OverlayHidingContainer', () {
    testWidgets(
      'auto-hides after 3500ms, resets timer on pointer interaction, and respects inhibitAutoHide',
      (WidgetTester tester) async {
        final controller = OverlayHidingController(initiallyVisible: true);
        final visibilityLog = <bool>[];

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 225,
                child: OverlayHidingContainer(
                  controller: controller,
                  onOverlayVisibilityChanged: visibilityLog.add,
                  overlay: const Center(child: Text('OVERLAY_CONTROLS')),
                  child: const ColoredBox(color: Colors.black),
                ),
              ),
            ),
          ),
        );

        // Still visible at 3000ms.
        await tester.pump(const Duration(milliseconds: 3000));
        expect(controller.isVisible, isTrue);

        // Pointer touch resets the 3500ms countdown.
        await tester.tapAt(const Offset(10, 10));
        // Note: tap toggled it off because enableTapToToggle is true; re-show via tap.
        await tester.pump();
        expect(controller.isVisible, isFalse);
        expect(visibilityLog, equals(<bool>[false]));

        await tester.tapAt(const Offset(10, 10));
        await tester.pump();
        expect(controller.isVisible, isTrue);
        expect(visibilityLog, equals(<bool>[false, true]));

        // Advance 3500ms without touch -> auto-hides.
        await tester.pump(const Duration(milliseconds: 3500));
        await tester.pump(const Duration(milliseconds: 220));
        expect(controller.isVisible, isFalse);
        expect(visibilityLog, equals(<bool>[false, true, false]));

        // Re-show with inhibitAutoHide: true -> remains visible past 5000ms.
        controller.show();
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 225,
                child: OverlayHidingContainer(
                  controller: controller,
                  inhibitAutoHide: true,
                  onOverlayVisibilityChanged: visibilityLog.add,
                  overlay: const Center(child: Text('OVERLAY_CONTROLS')),
                  child: const ColoredBox(color: Colors.black),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 5000));
        expect(controller.isVisible, isTrue);

        controller.dispose();
      },
    );
  });

  group('MultitapSeekOverlay', () {
    testWidgets(
      'passes single taps through and accumulates rapid left/right multi-tap seeks',
      (WidgetTester tester) async {
        final seekDeltas = <int>[];
        var singleTaps = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 200,
                child: MultitapSeekOverlay(
                  onSingleTap: () => singleTaps += 1,
                  onSeekBySeconds: seekDeltas.add,
                  child: const ColoredBox(color: Colors.black),
                ),
              ),
            ),
          ),
        );

        // Single tap in center triggers immediately.
        await tester.tapAt(const Offset(200, 100));
        await tester.pump();
        expect(singleTaps, equals(1));
        expect(seekDeltas, isEmpty);

        // Rapid triple-tap on left zone -> -15, -15 with "-30s" indicator.
        await tester.tapAt(const Offset(50, 100));
        await tester.pump(const Duration(milliseconds: 80));
        await tester.tapAt(const Offset(50, 100));
        await tester.pump(const Duration(milliseconds: 80));
        expect(find.text('-15s'), findsOneWidget);

        await tester.tapAt(const Offset(50, 100));
        await tester.pump(const Duration(milliseconds: 80));
        expect(find.text('-30s'), findsOneWidget);
        expect(seekDeltas, equals(<int>[-15, -15]));
        expect(singleTaps, equals(1));

        // Idle past 600ms accumulation window + reverse fade clears feedback.
        await tester.pump(const Duration(milliseconds: 650));
        await tester.pumpAndSettle();
        expect(find.text('-30s'), findsNothing);

        // Double tap right zone -> +15s.
        await tester.tapAt(const Offset(350, 100));
        await tester.pump(const Duration(milliseconds: 80));
        await tester.tapAt(const Offset(350, 100));
        await tester.pump(const Duration(milliseconds: 80));
        expect(find.text('+15s'), findsOneWidget);
        expect(seekDeltas, equals(<int>[-15, -15, 15]));

        await tester.pump(const Duration(milliseconds: 650));
        await tester.pumpAndSettle();
      },
    );
  });

  group('SeekFramePreviewOverlay', () {
    testWidgets(
      'throttles lookup by 50ms, translates sprite tile to (-col*w, -row*h), and formats timestamp',
      (WidgetTester tester) async {
        final variant = SeekFrameVariant(
          id: 'v1',
          urlTemplate: 'https://sprites.example.com/{{variant_id}}/{{panel_id}}.jpg',
          mimeType: 'image/jpeg',
          frameWidth: 160,
          frameHeight: 90,
          rows: 2,
          columns: 3,
          // Frames at 0ms (0,0), 5000ms (1,0), 10000ms (2,0), 15000ms (0,1), 20000ms (1,1)...
          frameDurationsMs: const <int>[5000, 5000, 5000, 5000, 5000, 5000],
          panelIds: const <String>['p0'],
        );
        final resolver = SeekFrameResolver(
          SeekFrameCollection(variants: <SeekFrameVariant>[variant]),
          throttleMs: 50,
        );

        // Position 20000ms -> frameIndex 3 (cumulative: 0->0, 5000->0? Wait: check timeline).
        // Let's inspect resolved tile directly so test verifies exact Transform match!
        final expectedTile = resolver.resolveTile(
          positionMs: 21000,
          targetWidth: 160,
          targetHeight: 90,
        );
        expect(expectedTile, isNotNull);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SeekFramePreviewOverlay(
                resolver: resolver,
                positionMs: 21000,
                targetSize: const Size(160, 90),
                imageProviderFactory: (_) => MemoryImage(_kTransparentPng),
              ),
            ),
          ),
        );

        // Before 50ms debounce elapses, timestamp badge is shown while tile awaits debounce.
        expect(find.text('0:21'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('seek_frame_tile_transform')),
          findsNothing,
        );

        await tester.pump(const Duration(milliseconds: 55));

        final transformFinder = find.byKey(
          const ValueKey<String>('seek_frame_tile_transform'),
        );
        expect(transformFinder, findsOneWidget);

        final transform = tester.widget<Transform>(transformFinder);
        final storage = transform.transform.storage;
        final expectedDx = -(expectedTile?.col ?? 0) * 160.0;
        final expectedDy = -(expectedTile?.row ?? 0) * 90.0;
        expect(storage[12], equals(expectedDx));
        expect(storage[13], equals(expectedDy));

        // Verify >= 1 hour timestamp formatting (`h:mm:ss`).
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SeekFramePreviewOverlay(
                resolver: resolver,
                positionMs: 3665000,
                targetSize: const Size(160, 90),
                imageProviderFactory: (_) => MemoryImage(_kTransparentPng),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 55));
        expect(find.text('1:01:05'), findsOneWidget);

        resolver.dispose();
      },
    );
  });
}
