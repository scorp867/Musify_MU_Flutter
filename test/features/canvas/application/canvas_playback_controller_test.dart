import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/canvas/canvas.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LoadInvocation {
  const _LoadInvocation({
    required this.url,
    required this.startPositionMs,
    required this.loop,
  });

  final String url;
  final int startPositionMs;
  final bool loop;
}

class _FakeCanvasEngineAdapter implements CanvasPlaybackEngineAdapter {
  _FakeCanvasEngineAdapter({
    this.autoAssignTextureId,
    this.autoRenderFirstFrame = false,
    this.loadError,
  });

  final int? autoAssignTextureId;
  final bool autoRenderFirstFrame;
  Object? loadError;

  final List<_LoadInvocation> loads = <_LoadInvocation>[];
  int pauseCount = 0;
  int resumeCount = 0;
  int stopCount = 0;
  bool disposed = false;

  final ValueNotifier<int?> _textureId = ValueNotifier<int?>(null);
  final ValueNotifier<bool> _hasFirstFrame = ValueNotifier<bool>(false);

  void emitTextureId(int? id) => _textureId.value = id;
  void emitFirstFrame(bool rendered) => _hasFirstFrame.value = rendered;

  @override
  ValueListenable<int?> get textureIdListenable => _textureId;

  @override
  ValueListenable<bool> get hasFirstFrameListenable => _hasFirstFrame;

  @override
  Future<void> loadAndPlayCanvas({
    required String url,
    required int startPositionMs,
    required bool loop,
  }) async {
    loads.add(
      _LoadInvocation(
        url: url,
        startPositionMs: startPositionMs,
        loop: loop,
      ),
    );
    if (loadError case final error?) {
      throw error;
    }
    if (autoAssignTextureId case final id?) {
      _textureId.value = id;
    }
    if (autoRenderFirstFrame) {
      _hasFirstFrame.value = true;
    }
  }

  @override
  Future<void> pause() async {
    pauseCount += 1;
  }

  @override
  Future<void> resume() async {
    resumeCount += 1;
  }

  @override
  Future<void> stop() async {
    stopCount += 1;
    _textureId.value = null;
    _hasFirstFrame.value = false;
  }

  @override
  void dispose() {
    disposed = true;
    _textureId.dispose();
    _hasFirstFrame.dispose();
  }
}

ContextTrack _videoCanvasTrack({
  String uri = 'spotify:track:alpha',
  String type = 'VIDEO_LOOPING_RANDOM',
  String url = 'https://canvaz.scdn.co/alpha.mp4',
  String id = 'canvas-alpha',
  bool vaultMasked = false,
}) {
  return ContextTrack(
    uri: uri,
    metadata: <String, String>{
      'canvas.type': type,
      'canvas.url': url,
      'canvas.id': id,
      if (vaultMasked) 'musify_vault_masked': 'true',
    },
  );
}

void main() {
  group('CanvasPlaybackController', () {
    late SharedPrefsCanvasPreferenceRepository prefRepo;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      prefRepo = SharedPrefsCanvasPreferenceRepository(prefs);
    });

    tearDown(() {
      prefRepo.dispose();
    });

    test(
      'computes deterministic random [0, 8000) ms offset for VIDEO_LOOPING_RANDOM and transitions Loading -> Ready',
      () async {
        final adapter = _FakeCanvasEngineAdapter();
        addTearDown(adapter.dispose);

        final requestedBounds = <int>[];
        final controller = CanvasPlaybackController(
          engineAdapter: adapter,
          preferenceRepository: prefRepo,
          randomMsGenerator: (int maxExclusive) {
            requestedBounds.add(maxExclusive);
            return 3456;
          },
        );
        addTearDown(controller.dispose);

        expect(controller.state, equals(const CanvasIdle()));

        final track = _videoCanvasTrack();
        await controller.updateTrack(track);

        expect(requestedBounds, equals(<int>[8000]));
        expect(adapter.loads.length, equals(1));
        expect(adapter.loads.single.url, equals('https://canvaz.scdn.co/alpha.mp4'));
        expect(adapter.loads.single.startPositionMs, equals(3456));
        expect(adapter.loads.single.loop, isTrue);

        // Waiting for texture ID allocation.
        expect(controller.state, isA<CanvasLoading>());

        // Texture allocated before first frame.
        adapter.emitTextureId(77);
        expect(
          controller.state,
          equals(
            CanvasReady(
              CanvasMetadata.fromContextTrack(track) as CanvasMetadata,
              textureId: 77,
              isPaused: false,
              hasFirstFrame: false,
            ),
          ),
        );

        // First frame rendered triggers 400ms fade-in readiness.
        adapter.emitFirstFrame(true);
        expect(
          controller.state,
          equals(
            CanvasReady(
              CanvasMetadata.fromContextTrack(track) as CanvasMetadata,
              textureId: 77,
              isPaused: false,
              hasFirstFrame: true,
            ),
          ),
        );
      },
    );

    test('uses 0ms start offset for VIDEO_LOOPING and VIDEO types', () async {
      final adapter = _FakeCanvasEngineAdapter(
        autoAssignTextureId: 12,
        autoRenderFirstFrame: true,
      );
      addTearDown(adapter.dispose);

      var randomCalls = 0;
      final controller = CanvasPlaybackController(
        engineAdapter: adapter,
        preferenceRepository: prefRepo,
        randomMsGenerator: (int _) {
          randomCalls += 1;
          return 4200;
        },
      );
      addTearDown(controller.dispose);

      await controller.updateTrack(_videoCanvasTrack(type: 'VIDEO_LOOPING'));
      expect(randomCalls, equals(0));
      expect(adapter.loads.last.startPositionMs, equals(0));
      expect(adapter.loads.last.loop, isTrue);

      await controller.updateTrack(
        _videoCanvasTrack(
          uri: 'spotify:track:beta',
          type: 'VIDEO',
          url: 'https://canvaz.scdn.co/beta.mp4',
          id: 'canvas-beta',
        ),
      );
      expect(randomCalls, equals(0));
      expect(adapter.loads.last.startPositionMs, equals(0));
      expect(adapter.stopCount, equals(1));
    });

    test('ignores non-video Canvas types (IMAGE, GIF)', () async {
      final adapter = _FakeCanvasEngineAdapter(autoAssignTextureId: 1);
      addTearDown(adapter.dispose);

      final controller = CanvasPlaybackController(
        engineAdapter: adapter,
        preferenceRepository: prefRepo,
      );
      addTearDown(controller.dispose);

      await controller.updateTrack(_videoCanvasTrack(type: 'IMAGE'));
      expect(controller.state, equals(const CanvasIdle()));
      expect(adapter.loads, isEmpty);

      await controller.updateTrack(_videoCanvasTrack(type: 'GIF'));
      expect(controller.state, equals(const CanvasIdle()));
      expect(adapter.loads, isEmpty);
    });

    test(
      'pauses on obscuration or backgrounding and resumes cleanly when visible & foreground again',
      () async {
        final adapter = _FakeCanvasEngineAdapter(
          autoAssignTextureId: 5,
          autoRenderFirstFrame: true,
        );
        addTearDown(adapter.dispose);

        final controller = CanvasPlaybackController(
          engineAdapter: adapter,
          preferenceRepository: prefRepo,
          randomMsGenerator: (_) => 1000,
        );
        addTearDown(controller.dispose);

        await controller.updateTrack(_videoCanvasTrack());
        expect(controller.state, isA<CanvasReady>());

        await controller.setVisible(false);
        expect(adapter.pauseCount, equals(1));
        expect(controller.state, isA<CanvasPaused>());

        // Also backgrounding while already obscured does not double-pause.
        await controller.setAppForeground(false);
        expect(adapter.pauseCount, equals(1));
        expect(controller.state, isA<CanvasPaused>());

        // Becoming visible while still backgrounded keeps Canvas paused.
        await controller.setVisible(true);
        expect(adapter.resumeCount, equals(0));
        expect(controller.state, isA<CanvasPaused>());

        // Returning to foreground resumes playback.
        await controller.setAppForeground(true);
        expect(adapter.resumeCount, equals(1));
        expect(controller.state, isA<CanvasReady>());
      },
    );

    test(
      'defers decoder load when track updates while obscured and loads once visible',
      () async {
        final adapter = _FakeCanvasEngineAdapter(
          autoAssignTextureId: 8,
          autoRenderFirstFrame: true,
        );
        addTearDown(adapter.dispose);

        final controller = CanvasPlaybackController(
          engineAdapter: adapter,
          preferenceRepository: prefRepo,
          initiallyVisible: false,
          randomMsGenerator: (_) => 500,
        );
        addTearDown(controller.dispose);

        await controller.updateTrack(_videoCanvasTrack());
        expect(adapter.loads, isEmpty);
        expect(controller.state, isA<CanvasPaused>());

        await controller.setVisible(true);
        expect(adapter.loads.length, equals(1));
        expect(controller.state, isA<CanvasReady>());
      },
    );

    test('stops and resets on preference disable, vault lock, and track change', () async {
      final adapter = _FakeCanvasEngineAdapter(
        autoAssignTextureId: 9,
        autoRenderFirstFrame: true,
      );
      addTearDown(adapter.dispose);

      final controller = CanvasPlaybackController(
        engineAdapter: adapter,
        preferenceRepository: prefRepo,
        randomMsGenerator: (_) => 250,
      );
      addTearDown(controller.dispose);

      final track = _videoCanvasTrack();
      await controller.updateTrack(track);
      expect(controller.state, isA<CanvasReady>());

      // Disabling Canvas user toggle stops immediately.
      await prefRepo.setCanvasEnabled(false);
      await Future<void>.delayed(Duration.zero);
      expect(adapter.stopCount, equals(1));
      expect(controller.state, equals(const CanvasIdle()));

      // Re-enabling Canvas reloads track.
      await prefRepo.setCanvasEnabled(true);
      await Future<void>.delayed(Duration.zero);
      expect(adapter.loads.length, equals(2));
      expect(controller.state, isA<CanvasReady>());

      // Vault lock via controller stops & resets immediately.
      await controller.setVaultMasked(true);
      expect(adapter.stopCount, equals(2));
      expect(controller.state, equals(const CanvasIdle()));

      // Unlocking restores Canvas.
      await controller.setVaultMasked(false);
      expect(adapter.loads.length, equals(3));
      expect(controller.state, isA<CanvasReady>());

      // Vault-masked track metadata stops & resets immediately.
      await controller.updateTrack(_videoCanvasTrack(vaultMasked: true));
      expect(adapter.stopCount, equals(3));
      expect(controller.state, equals(const CanvasIdle()));
    });

    test('does not reload when identical Canvas track metadata re-emits', () async {
      final adapter = _FakeCanvasEngineAdapter(
        autoAssignTextureId: 4,
        autoRenderFirstFrame: true,
      );
      addTearDown(adapter.dispose);

      final controller = CanvasPlaybackController(
        engineAdapter: adapter,
        preferenceRepository: prefRepo,
        randomMsGenerator: (_) => 100,
      );
      addTearDown(controller.dispose);

      await controller.updateTrack(_videoCanvasTrack());
      await controller.updateTrack(_videoCanvasTrack());

      expect(adapter.loads.length, equals(1));
      expect(adapter.stopCount, equals(0));
    });

    test('emits CanvasError cleanly when engine load throws', () async {
      final adapter = _FakeCanvasEngineAdapter(
        loadError: StateError('codec initialization failed'),
      );
      addTearDown(adapter.dispose);

      final controller = CanvasPlaybackController(
        engineAdapter: adapter,
        preferenceRepository: prefRepo,
        randomMsGenerator: (_) => 0,
      );
      addTearDown(controller.dispose);

      await controller.updateTrack(_videoCanvasTrack());
      expect(controller.state, isA<CanvasError>());
      if (controller.state case CanvasError(:final reason)) {
        expect(reason, contains('codec initialization failed'));
      }
    });

    test('rejects out-of-range randomMsGenerator output loudly', () async {
      final adapter = _FakeCanvasEngineAdapter();
      addTearDown(adapter.dispose);

      final controller = CanvasPlaybackController(
        engineAdapter: adapter,
        preferenceRepository: prefRepo,
        randomMsGenerator: (_) => 8000, // upper bound is exclusive!
      );
      addTearDown(controller.dispose);

      await expectLater(
        () => controller.updateTrack(_videoCanvasTrack()),
        throwsRangeError,
      );
    });
  });
}
