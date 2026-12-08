import 'dart:async';
import 'dart:convert';
import 'dart:ffi' hide Size;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/app/app.dart';
import 'package:musify_mu/app/di/injection.dart';
import 'package:musify_mu/app/theme/app_theme.dart';
import 'package:musify_mu/core/audio/musify_ffi_bindings.dart';
import 'package:musify_mu/core/audio/native_playback_session_bridge.dart';
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool_impl.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/extended_metadata_data_source.dart';
import 'package:musify_mu/core/network/auth/token_refresh_mutex.dart';
import 'package:musify_mu/core/network/spotify/auth/auth_session_provider.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_store.dart';
import 'package:musify_mu/features/betamax/betamax.dart';
import 'package:musify_mu/features/canvas/canvas.dart';
import 'package:musify_mu/features/musicvideos/musicvideos.dart';
import 'package:musify_mu/features/player/application/queue/player_queue_bloc.dart';
import 'package:musify_mu/features/player/application/scroll/now_playing_scroll_bloc.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_component.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_control_client.dart';
import 'package:musify_mu/features/player/data/esperanto/esperanto_transport.dart';
import 'package:musify_mu/features/player/data/esperanto/proto/es_response_with_reasons.pb.dart'
    as proto_resp;
import 'package:musify_mu/features/player/data/esperanto/proto/es_signal_request.pb.dart'
    as proto_sig;
import 'package:musify_mu/features/player/domain/models/context_track.dart';
import 'package:musify_mu/features/player/domain/models/player_queue.dart';
import 'package:musify_mu/features/player/domain/models/player_state.dart';
import 'package:musify_mu/features/player/presentation/screens/player_screen.dart';
import 'package:musify_mu/features/player/presentation/widgets/mini_player.dart';
import 'package:musify_mu/features/player/presentation/widgets/player_seek_bar.dart';
import 'package:musify_mu/features/shell/presentation/main_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../../betamax/betamax_fakes.dart';
import '../../vault/integration/integration_test_helpers.dart';

/// 1x1 transparent PNG bytes for deterministic offline SeekFrame sprite tests.
final Uint8List _kTransparentPng = Uint8List.fromList(const <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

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
  final List<BetamaxPipParams> updatedParams = <BetamaxPipParams>[];

  void emit(BetamaxPipEvent event) => _controller.add(event);

  @override
  Stream<BetamaxPipEvent> get events => _controller.stream;

  @override
  Future<bool> enterPip() async => true;

  @override
  Future<void> updateParams(BetamaxPipParams params) async {
    updatedParams.add(params);
  }

  Future<void> close() => _controller.close();
}

final class _RecordingEsperantoTransport implements EsperantoTransport {
  final List<String> recordedSignals = <String>[];
  final List<(String service, String method)> recordedCalls =
      <(String, String)>[];

  @override
  Future<Uint8List> callSingle(
    String service,
    String method,
    Uint8List payload,
  ) async {
    recordedCalls.add((service, method));
    if (method == 'Signal') {
      final req = proto_sig.SignalRequest.fromBuffer(payload);
      recordedSignals.add(req.signalId);
    }
    return Uint8List.fromList(
      proto_resp.ResponseWithReasons(
        error: proto_resp.ResponseWithReasons_Error.OK,
      ).writeToBuffer(),
    );
  }

  @override
  Stream<Uint8List> callStream(
    String service,
    String method,
    Uint8List payload,
  ) => const Stream<Uint8List>.empty();

  @override
  Uint8List callSync(String service, String method, Uint8List payload) =>
      Uint8List(0);
}

final class _SeedRecordingFfiBindings extends Fake implements MusifyFfiBindings {
  final List<(int kind, String uri, int byteLen)> seededExtensions =
      <(int, String, int)>[];

  @override
  int initDartApiDl(Pointer<Void> data) => 0;

  @override
  void setAuthRefreshPort(int port) {}

  @override
  void setRuntimeTimezone(Pointer<Utf8> timezone) {}

  @override
  void setClientProfile({
    required Pointer<Utf8> clientId,
    required Pointer<Utf8> appPlatform,
    required Pointer<Utf8> appVersion,
    required Pointer<Utf8> userAgent,
    required int sendOriginHeaders,
  }) {}

  @override
  void setAuthSession({
    required Pointer<Utf8> accessToken,
    required Pointer<Utf8> clientToken,
    required Pointer<Utf8> spDc,
    required Pointer<Utf8> country,
    required Pointer<Utf8> catalogue,
    required Pointer<Utf8> acceptLanguage,
    required Pointer<Utf8> cacheDir,
  }) {}

  @override
  void metadataSeedExtension(
    int extensionKind,
    Pointer<Utf8> entityUri,
    Pointer<Uint8> payload,
    int payloadLen,
  ) {
    seededExtensions.add((extensionKind, entityUri.toDartString(), payloadLen));
  }
}

final class _SimpleTokenStore implements SpotifyTokenStore {
  String? accessToken = 'live-access-token';
  String? clientToken = 'live-client-token';

  @override
  void addChangeListener(void Function() listener) {}

  @override
  void removeChangeListener(void Function() listener) {}

  @override
  Future<String?> getAccessToken() async => accessToken;

  @override
  Future<String?> getClientToken() async => clientToken;

  @override
  Future<String?> getSpDc() async => 'sp-dc-cookie';

  @override
  Future<void> clearAll() async {}

  @override
  Future<void> deleteClientToken() async {}

  @override
  Future<
      ({
        String? avatarUrl,
        String? country,
        String displayName,
        String? product,
        String username,
      })?> getCachedProfile() async => null;

  @override
  Future<String?> getUsername() async => null;

  @override
  Future<bool> hasSpDc() async => true;

  @override
  Future<bool> hasValidAccessToken() async => true;

  @override
  Future<bool> isAccessTokenExpired() async => false;

  @override
  Future<bool> isClientTokenExpired() async => false;

  @override
  Future<void> saveAccessToken(String token, {int lifetimeMs = 3600000}) async {}

  @override
  Future<void> saveClientToken(
    String token, {
    int lifetimeMs = 86400000,
  }) async {}

  @override
  Future<void> saveProfile({
    required String username,
    required String displayName,
    String? avatarUrl,
    String? country,
    String? product,
  }) async {}

  @override
  Future<void> saveSpDc(String value) async {}

  @override
  Future<void> saveUsername(String username) async {}
}

final class _SimpleAuthProvider implements AuthSessionProvider {
  _SimpleAuthProvider(this._store);

  final _SimpleTokenStore _store;

  @override
  Future<String?> getAccessToken() => _store.getAccessToken();

  @override
  Future<String?> getClientToken() => _store.getClientToken();

  @override
  Future<String?> refreshAccessToken() => _store.getAccessToken();

  @override
  Future<String?> forceRefreshClientToken() => _store.getClientToken();

  @override
  Future<String> getActiveClientId() async =>
      AuthClientProfileConfig.webPlayerClientId;

  @override
  Future<AuthClientProfile> getActiveClientProfile() async =>
      AuthClientProfile.webPlayer;

  @override
  Future<AuthClientProfileConfig> getActiveClientProfileConfig() async =>
      AuthClientProfileConfig.webPlayerDefault;
}

Future<void> _startVideoInCoordinator(
  ContextPlayerVideoCoordinator coordinator,
  FakeVideoPlayerCosmosGateway gateway, {
  required String trackUri,
  String playbackId = 'pb-video-1',
}) async {
  await coordinator.start();
  gateway.emitCommandJson(
    jsonEncode(<String, Object?>{
      'type': 'START',
      'seek_to': 0,
      'initially_paused': false,
      'start_reason': 'play_context',
      'session_id': 'video-session-1',
      'track': <String, Object?>{
        'playback_id': playbackId,
        'context_uri': 'spotify:playlist:video-test',
        'play_origin': <String, Object?>{
          'feature_identifier': 'playlist',
          'view_uri': 'spotify:playlist:video-test',
        },
        'track': <String, Object?>{
          'uri': trackUri,
          'uid': 'uid-video-1',
          'metadata': <String, String>{
            'media.external_url': 'https://cdn.example/mv.mp4',
            'media.type': 'video',
            'track_player': 'video',
            'video_rendering_enabled': 'true',
            'is_backgroundable': 'true',
          },
        },
      },
    }),
  );
  await coordinator.idle;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('NativePlaybackSessionBridge video Kodiak seeding & live auth credentials', () {
    test('forwards extensions 16 (CANVAS_V1), 85 (ORIGINAL_VIDEO), 99 (VIDEO_ASSOCIATIONS) alongside 10, 12, 212 and provides live auth headers', () async {
      final ffi = _SeedRecordingFfiBindings();
      final tokenStore = _SimpleTokenStore();
      final authProvider = _SimpleAuthProvider(tokenStore);
      final dataSource = ExtendedMetadataDataSourceImpl();
      final dataPool = DataPoolImpl(dataSource: dataSource);
      final bridge = NativePlaybackSessionBridge(
        authSessionProvider: authProvider,
        tokenStore: tokenStore,
        runtimeContext: RuntimeContext(),
        refreshMutex: TokenRefreshMutex(),
        dataPool: dataPool,
        ffi: ffi,
        cacheDirResolver: () async => '/tmp/musify_video_bridge_test',
      );
      addTearDown(() {
        bridge.dispose();
        dataPool.dispose();
      });

      await bridge.init();

      final sampleBytes = Uint8List.fromList(const <int>[1, 2, 3, 4]);
      dataPool.ingestRawPayloads(<(int, String), Uint8List>{
        (10, 'spotify:track:t1'): sampleBytes,
        (12, 'spotify:episode:e1'): sampleBytes,
        (16, 'spotify:track:t1'): sampleBytes,
        (85, 'spotify:track:t1'): sampleBytes,
        (99, 'spotify:track:t1'): sampleBytes,
        (212, 'spotify:track:t1'): sampleBytes,
        (999, 'spotify:track:t1'): sampleBytes,
      });

      final seededKinds = ffi.seededExtensions.map((e) => e.$1).toSet();
      expect(seededKinds, equals(<int>{10, 12, 16, 85, 99, 212}));
      expect(seededKinds.contains(999), isFalse);

      final creds = await bridge.getLiveAuthCredentials();
      expect(creds.accessToken, equals('live-access-token'));
      expect(creds.clientToken, equals('live-client-token'));

      final headers = await bridge.getLiveAuthHeaders();
      expect(headers['Authorization'], equals('Bearer live-access-token'));
      expect(headers['client-token'], equals('live-client-token'));
    });
  });

  group('PlayerSeekBar SeekFramePreviewOverlay integration', () {
    testWidgets('shows SeekFramePreviewOverlay only when dragging with an active SeekFrameResolver', (tester) async {
      final collection = SeekFrameCollection(
        variants: <SeekFrameVariant>[
          SeekFrameVariant(
            id: 'small',
            urlTemplate: 'https://seek.example/panel_{index}.jpg',
            mimeType: 'image/jpeg',
            frameWidth: 160,
            frameHeight: 90,
            rows: 2,
            columns: 2,
            frameDurationsMs: const <int>[10000, 10000, 10000, 10000],
          ),
        ],
      );
      final resolver = SeekFrameResolver(collection, throttleMs: 0);
      addTearDown(resolver.dispose);

      Widget buildHost({
        required Duration? dragPosition,
        required SeekFrameResolver? activeResolver,
      }) {
        return MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: Center(
              child: Padding(
                padding: const EdgeInsets.only(top: 160.0),
                child: PlayerSeekBar(
                  duration: const Duration(seconds: 40),
                  position: const Duration(seconds: 12),
                  dragPosition: dragPosition,
                  seekFrameResolver: activeResolver,
                  seekFrameImageProviderFactory: (_) =>
                      MemoryImage(_kTransparentPng),
                  onDragPositionChanged: (_) {},
                ),
              ),
            ),
          ),
        );
      }

      // Idle (not dragging) -> preview hidden.
      await tester.pumpWidget(
        buildHost(dragPosition: null, activeResolver: resolver),
      );
      await tester.pump();
      expect(find.byType(SeekFramePreviewOverlay), findsNothing);

      // Dragging without resolver -> preview hidden.
      await tester.pumpWidget(
        buildHost(
          dragPosition: const Duration(seconds: 15),
          activeResolver: null,
        ),
      );
      await tester.pump();
      expect(find.byType(SeekFramePreviewOverlay), findsNothing);

      // Dragging with resolver -> preview shown with formatted timestamp & sprite tile.
      await tester.pumpWidget(
        buildHost(
          dragPosition: const Duration(seconds: 15),
          activeResolver: resolver,
        ),
      );
      await tester.pump();
      expect(find.byType(SeekFramePreviewOverlay), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('player_seek_bar_frame_preview')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('seek_frame_tile_container')),
        findsOneWidget,
      );
      expect(find.text('0:15'), findsWidgets);
    });
  });

  group('MainScreen MiniPlayer video slot gating vs cover art & Vault suppression', () {
    testWidgets('renders MiniPlayerVideoSlot for active local video and falls back on disabling reasons, audio tracks, and Vault masking', (tester) async {
      tester.view.physicalSize = const Size(1080, 1920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final harness = TestVaultHarness();
      await tester.runAsync(harness.setup);

      final platformBridge = FakeBetamaxPlatformBridge();
      final gateway = FakeVideoPlayerCosmosGateway();
      final surfaceManager = VideoSurfaceManager();
      final disablingController = VideoDisablingController(
        surfaceManager: surfaceManager,
      );
      final playerFactory = BetamaxPlayerFactory(
        bridge: platformBridge,
        surfaceManager: surfaceManager,
      );
      final videoCoordinator = ContextPlayerVideoCoordinator(
        gateway: gateway,
        playerFactory: playerFactory,
        disablingController: disablingController,
      );

      addTearDown(() async {
        await videoCoordinator.dispose();
        disablingController.dispose();
        surfaceManager.dispose();
        gateway.dispose();
        await platformBridge.close();
        await tester.runAsync(harness.tearDown);
      });

      await _startVideoInCoordinator(
        videoCoordinator,
        gateway,
        trackUri: 'spotify:track:miniVideo1234567890123',
      );

      const videoTrack = ContextTrack(
        uri: 'spotify:track:miniVideo1234567890123',
        metadata: <String, String>{
          'title': 'Live Music Video',
          'artist_name': 'Video Artist',
          'track_player': 'video',
          'media.type': 'video',
          'video_rendering_enabled': 'true',
        },
      );
      harness.mobiusController.dispatch(
        const QueueUpdatedEvent(PlayerQueue(track: videoTrack)),
      );
      harness.mobiusController.dispatch(
        PlayerStateChangedEvent(
          PlayerState(track: videoTrack, isPlaying: true),
        ),
      );

      await tester.pumpWidget(
        MusifyApp(
          createAuthBloc: () => FakeAuthBloc(),
          createLocalMusicBloc: () => FakeLocalMusicBloc(),
          videoCoordinator: videoCoordinator,
          videoSurfaceManager: surfaceManager,
          videoDisablingController: disablingController,
        ),
      );
      await tester.pump();
      await tester.pump();

      // 1. Eligible local video -> MiniPlayer renders MiniPlayerVideoSlot + VideoSurfaceView.
      expect(find.byType(MainScreen), findsOneWidget);
      expect(find.byType(MiniPlayer), findsOneWidget);
      final miniPlayerActive = tester.widget<MiniPlayer>(
        find.byType(MiniPlayer),
      );
      expect(miniPlayerActive.mediaSlot, isA<MiniPlayerVideoSlot>());
      expect(
        find.byKey(const ValueKey<String>('mini_player_betamax_surface')),
        findsOneWidget,
      );
      final surfaceWidget = tester.widget<VideoSurfaceView>(
        find.byKey(const ValueKey<String>('mini_player_betamax_surface')),
      );
      expect(
        surfaceWidget.configuration,
        equals(VideoSurfaceConfiguration.nowPlayingBar),
      );
      expect(surfaceWidget.priority, equals(VideoSurfacePriority.low));
      expect(surfaceWidget.scaleType, equals(VideoSurfaceScaleType.aspectFit));

      // 2. Engaging an emg1 disabling reason (driverDistractionMode) -> falls back to MiniPlayerArtworkSlot.
      disablingController.setDriverDistractionMode(true);
      await tester.pump();
      await tester.pump();
      expect(
        tester.widget<MiniPlayer>(find.byType(MiniPlayer)).mediaSlot,
        isA<MiniPlayerArtworkSlot>(),
      );

      // Re-enable -> returns to MiniPlayerVideoSlot.
      disablingController.setDriverDistractionMode(false);
      await tester.pump();
      await tester.pump();
      expect(
        tester.widget<MiniPlayer>(find.byType(MiniPlayer)).mediaSlot,
        isA<MiniPlayerVideoSlot>(),
      );

      // 3. Vault-masked track -> strictly suppresses video slot and renders MiniPlayerArtworkSlot.
      const maskedVideoTrack = ContextTrack(
        uri: 'spotify:track:miniVideo1234567890123',
        metadata: <String, String>{
          'title': 'Decoy Song',
          'artist_name': 'Decoy Artist',
          'musify_vault_masked': 'true',
          'track_player': 'video',
          'media.type': 'video',
          'video_rendering_enabled': 'true',
        },
      );
      harness.mobiusController.dispatch(
        const QueueUpdatedEvent(PlayerQueue(track: maskedVideoTrack)),
      );
      harness.mobiusController.dispatch(
        PlayerStateChangedEvent(
          PlayerState(track: maskedVideoTrack, isPlaying: true),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pump();
      expect(
        tester.widget<MiniPlayer>(find.byType(MiniPlayer)).mediaSlot,
        isA<MiniPlayerArtworkSlot>(),
      );

      // 4. Standard audio track -> MiniPlayerArtworkSlot.
      const audioTrack = ContextTrack(
        uri: 'spotify:track:audioOnly1234567890123',
        metadata: <String, String>{
          'title': 'Audio Track',
          'artist_name': 'Audio Artist',
          'track_player': 'audio',
          'media.type': 'audio',
        },
      );
      harness.mobiusController.dispatch(
        const QueueUpdatedEvent(PlayerQueue(track: audioTrack)),
      );
      harness.mobiusController.dispatch(
        PlayerStateChangedEvent(
          PlayerState(track: audioTrack, isPlaying: true),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pump();
      expect(
        tester.widget<MiniPlayer>(find.byType(MiniPlayer)).mediaSlot,
        isA<MiniPlayerArtworkSlot>(),
      );
    });
  });

  group('PlayerScreen reactive mode routing (Audio/Canvas <-> Video-First Portrait -> Fullscreen)', () {
    testWidgets('routes Audio+Canvas+SwitchToVideo -> VideoFirstNowPlayingView -> FullscreenVideoScreen cleanly', (tester) async {
      tester.view.physicalSize = const Size(480, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await getIt.reset();
      getIt.registerFactory<NowPlayingScrollController>(
        NowPlayingScrollController.new,
      );

      final prefs = await SharedPreferences.getInstance();
      final transport = _RecordingEsperantoTransport();
      final component = ContextPlayerComponent(transport);
      final queueBloc = PlayerQueueBloc(
        queueClient: component.queueClient,
        controlClient: component.controlsClient,
        optionsClient: component.optionsClient,
        stateClient: component.stateClient,
        playClient: component.playClient,
      );

      final platformBridge = FakeBetamaxPlatformBridge();
      final gateway = FakeVideoPlayerCosmosGateway();
      final surfaceManager = VideoSurfaceManager();
      final disablingController = VideoDisablingController(
        surfaceManager: surfaceManager,
      );
      final playerFactory = BetamaxPlayerFactory(
        bridge: platformBridge,
        surfaceManager: surfaceManager,
      );
      final videoCoordinator = ContextPlayerVideoCoordinator(
        gateway: gateway,
        playerFactory: playerFactory,
        disablingController: disablingController,
      );
      final orientationBridge = _FakeOrientationBridge();
      final canvasAdapter = BetamaxCanvasEngineAdapter.isolated(
        bridge: platformBridge,
      );
      final canvasPrefRepo = SharedPrefsCanvasPreferenceRepository(prefs);
      final canvasController = CanvasPlaybackController(
        engineAdapter: canvasAdapter,
        preferenceRepository: canvasPrefRepo,
      );
      final videoFirstRepo = SharedPrefsVideoFirstStateRepository(prefs);
      final switchController = VideoSwitchController(
        controlClient: ContextPlayerControlClient(transport),
        stateRepository: videoFirstRepo,
      );

      addTearDown(() async {
        await queueBloc.close();
        await videoCoordinator.dispose();
        canvasController.dispose();
        canvasAdapter.dispose();
        canvasPrefRepo.dispose();
        switchController.dispose();
        videoFirstRepo.dispose();
        disablingController.dispose();
        surfaceManager.dispose();
        gateway.dispose();
        await platformBridge.close();
        await getIt.reset();
      });

      await _startVideoInCoordinator(
        videoCoordinator,
        gateway,
        trackUri: 'spotify:track:mvSwitch12345678901234',
      );

      // Step 1: Audio mode with Canvas video + Switch to video capability.
      const audioCanvasTrack = ContextTrack(
        uri: 'spotify:track:audioSwitch12345678901',
        metadata: <String, String>{
          'title': 'Starboy',
          'artist_name': 'The Weeknd',
          'album_title': 'Starboy',
          'duration': '230000',
          'track_player': 'audio',
          'media.type': 'audio',
          'canvas.type': 'VIDEO_LOOPING',
          'canvas.url': 'https://canvaz.scdn.co/starboy.mp4',
          'canvas.id': 'canvas-starboy',
          'video_association': 'spotify:track:mvSwitch12345678901234',
        },
      );
      queueBloc.dispatch(
        const QueueUpdatedEvent(PlayerQueue(track: audioCanvasTrack)),
      );
      queueBloc.dispatch(
        PlayerStateChangedEvent(
          PlayerState(
            track: audioCanvasTrack,
            isPlaying: true,
            duration: 230000,
            signals: const <String>['switch-to-video'],
          ),
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: PlayerScreen(
            queueBloc: queueBloc,
            videoCoordinator: videoCoordinator,
            videoSurfaceManager: surfaceManager,
            videoDisablingController: disablingController,
            orientationBridge: orientationBridge,
            canvasPlaybackController: canvasController,
            videoSwitchController: switchController,
          ),
        ),
      );
      await tester.pump();
      // Advance past VideoAudioSwitchButton's 800ms reveal delay + 600ms entrance.
      await tester.pump(const Duration(milliseconds: 1500));

      expect(
        find.byKey(const ValueKey<String>('now_playing_mode_audio_canvas')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('now_playing_canvas_background')),
        findsOneWidget,
      );
      expect(find.byType(VideoFirstNowPlayingView), findsNothing);
      expect(canvasController.activeMetadata?.id, equals('canvas-starboy'));

      // Tap "Switch to video" -> dispatches SignalCommand('switch-to-video').
      final switchToVideoFinder = find.byKey(
        const ValueKey<String>('video_audio_switch_to_video'),
      );
      expect(switchToVideoFinder, findsOneWidget);
      await tester.tap(switchToVideoFinder);
      await tester.pump();
      expect(transport.recordedSignals, contains('switch-to-video'));

      // Step 2: Transition PlayerQueueBloc to Video-First Portrait mode.
      const videoFirstTrack = ContextTrack(
        uri: 'spotify:track:mvSwitch12345678901234',
        metadata: <String, String>{
          'title': 'Starboy (Official Video)',
          'artist_name': 'The Weeknd',
          'album_title': 'Starboy',
          'duration': '230000',
          'track_player': 'video',
          'media.type': 'video',
          'video_rendering_enabled': 'true',
          'audio_association': 'spotify:track:audioSwitch12345678901',
        },
      );
      queueBloc.dispatch(
        const QueueUpdatedEvent(PlayerQueue(track: videoFirstTrack)),
      );
      queueBloc.dispatch(
        PlayerStateChangedEvent(
          PlayerState(
            track: videoFirstTrack,
            isPlaying: true,
            duration: 230000,
            signals: const <String>['switch-to-audio'],
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(
        find.byKey(const ValueKey<String>('now_playing_mode_video_first')),
        findsOneWidget,
      );
      expect(find.byType(VideoFirstNowPlayingView), findsOneWidget);
      expect(canvasController.activeMetadata, isNull);

      // Step 3: Tap expand-to-fullscreen -> pushes FullscreenVideoScreen & locks sensorLandscape.
      final fullscreenButton = find.byKey(
        const ValueKey<String>('overlayFullScreenButton'),
      );
      expect(fullscreenButton, findsOneWidget);
      await tester.tap(fullscreenButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();

      expect(find.byType(FullscreenVideoScreen), findsOneWidget);
      expect(
        orientationBridge.orientationCalls,
        contains(BetamaxOrientationMode.sensorLandscape),
      );

      // Exit fullscreen -> pops route and restores BetamaxOrientationMode.unspecified.
      await tester.tap(
        find.byKey(const ValueKey<String>('fullscreen_exit_button')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();

      expect(find.byType(FullscreenVideoScreen), findsNothing);
      expect(
        orientationBridge.orientationCalls.last,
        equals(BetamaxOrientationMode.unspecified),
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('MusifyApp lifecycle & PiP overlay wiring', () {
    testWidgets('syncs lifecycle to VideoDisablingController/CanvasPlaybackController, updates PiP params, renders PipVideoOverlay, and routes PiP RemoteActions', (tester) async {
      tester.view.physicalSize = const Size(1080, 1920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final harness = TestVaultHarness();
      await tester.runAsync(harness.setup);

      final prefs = await SharedPreferences.getInstance();
      final platformBridge = FakeBetamaxPlatformBridge();
      final gateway = FakeVideoPlayerCosmosGateway();
      final surfaceManager = VideoSurfaceManager();
      final disablingController = VideoDisablingController(
        surfaceManager: surfaceManager,
      );
      final playerFactory = BetamaxPlayerFactory(
        bridge: platformBridge,
        surfaceManager: surfaceManager,
      );
      final videoCoordinator = ContextPlayerVideoCoordinator(
        gateway: gateway,
        playerFactory: playerFactory,
        disablingController: disablingController,
      );
      final pipBridge = _FakePipBridge();
      final pipStateController = BetamaxPipStateController(bridge: pipBridge);
      final canvasAdapter = BetamaxCanvasEngineAdapter.isolated(
        bridge: platformBridge,
      );
      final canvasPrefRepo = SharedPrefsCanvasPreferenceRepository(prefs);
      final canvasController = CanvasPlaybackController(
        engineAdapter: canvasAdapter,
        preferenceRepository: canvasPrefRepo,
      );

      addTearDown(() async {
        pipStateController.dispose();
        await pipBridge.close();
        await videoCoordinator.dispose();
        canvasController.dispose();
        canvasAdapter.dispose();
        canvasPrefRepo.dispose();
        disablingController.dispose();
        surfaceManager.dispose();
        gateway.dispose();
        await platformBridge.close();
        await tester.runAsync(harness.tearDown);
      });

      await _startVideoInCoordinator(
        videoCoordinator,
        gateway,
        trackUri: 'spotify:track:pipVideo12345678901234',
      );

      const videoTrack = ContextTrack(
        uri: 'spotify:track:pipVideo12345678901234',
        metadata: <String, String>{
          'title': 'PiP Music Video',
          'artist_name': 'PiP Artist',
          'duration': '180000',
          'track_player': 'video',
          'media.type': 'video',
          'video_rendering_enabled': 'true',
        },
      );
      harness.mobiusController.dispatch(
        const QueueUpdatedEvent(PlayerQueue(track: videoTrack)),
      );
      harness.mobiusController.dispatch(
        PlayerStateChangedEvent(
          PlayerState(
            track: videoTrack,
            isPlaying: true,
            duration: 180000,
            positionAsOfTimestamp: 30000,
          ),
        ),
      );

      await tester.pumpWidget(
        MusifyApp(
          createAuthBloc: () => FakeAuthBloc(),
          createLocalMusicBloc: () => FakeLocalMusicBloc(),
          videoCoordinator: videoCoordinator,
          videoSurfaceManager: surfaceManager,
          videoDisablingController: disablingController,
          pipBridge: pipBridge,
          pipStateController: pipStateController,
          canvasPlaybackController: canvasController,
        ),
      );
      await tester.pump();
      await tester.pump();

      // PiP params pushed with enabled=true, autoEnterEnabled=true.
      expect(pipBridge.updatedParams, isNotEmpty);
      expect(pipBridge.updatedParams.last.enabled, isTrue);
      expect(pipBridge.updatedParams.last.autoEnterEnabled, isTrue);
      expect(pipBridge.updatedParams.last.isPlaying, isTrue);
      expect(pipBridge.updatedParams.last.allowSeeking, isTrue);

      // Enter PiP -> PipVideoOverlay renders root PiP surface container.
      pipBridge.emit(const PipModeChangedEvent(isInPip: true));
      await tester.pump();
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('pip_video_overlay_container')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('pip_video_surface')),
        findsOneWidget,
      );

      // Exit PiP -> overlay hides cleanly.
      pipBridge.emit(const PipModeChangedEvent(isInPip: false));
      await tester.pump();
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('pip_video_overlay_container')),
        findsNothing,
      );

      // App lifecycle paused -> backgrounded=true & canvas foreground=false.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(disablingController.isBackgrounded, isTrue);
      expect(canvasController.isAppForeground, isFalse);

      // App lifecycle resumed -> backgrounded=false & canvas foreground=true.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(disablingController.isBackgrounded, isFalse);
      expect(canvasController.isAppForeground, isTrue);
    });
  });
}
