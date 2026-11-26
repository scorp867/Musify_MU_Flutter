import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify_mu/features/betamax/betamax.dart';

import 'betamax_fakes.dart';

final class _RecordingPlaybackListener extends PlaybackListener {
  final List<String> log = <String>[];
  final List<BetamaxException> recoverableErrors = <BetamaxException>[];
  final List<BetamaxPlaybackException> fatalErrors =
      <BetamaxPlaybackException>[];
  final List<PlaybackEndReason> endReasons = <PlaybackEndReason>[];

  @override
  void onSessionCreated({
    required Playable playable,
    required bool autoPlay,
    required bool isBackgrounded,
    required double playbackSpeed,
    VideoSurfaceEntry? surface,
    required int timestampMs,
  }) {
    log.add('created:${surface?.surfaceId ?? 'none'}');
  }

  @override
  void onPlaybackStarted({required int positionMs, required int timestampMs}) {
    log.add('started:$positionMs');
  }

  @override
  void onPlaying({required int positionMs, required int timestampMs}) {
    log.add('playing:$positionMs');
  }

  @override
  void onPaused({required int positionMs, required int timestampMs}) {
    log.add('paused:$positionMs');
  }

  @override
  void onBuffering({required int positionMs, required int timestampMs}) {
    log.add('buffering:$positionMs');
  }

  @override
  void onSurfaceChanged({
    required VideoSurfaceEntry? surface,
    required int positionMs,
    required int timestampMs,
  }) {
    log.add('surface:${surface?.surfaceId ?? 'none'}');
  }

  @override
  void onRecoverableError({
    required BetamaxException error,
    required int positionMs,
    required int timestampMs,
  }) {
    recoverableErrors.add(error);
    log.add('recoverable:${error.errorCode.wireName}');
  }

  @override
  void onFatalError({
    required BetamaxPlaybackException error,
    required int positionMs,
    required int timestampMs,
  }) {
    fatalErrors.add(error);
    log.add('fatal:${error.errorCode.wireName}');
  }

  @override
  void onSessionFinished({
    required PlaybackEndReason reason,
    required int positionMs,
    required int timestampMs,
  }) {
    endReasons.add(reason);
    log.add('finished:${reason.heartbeatWireValue}');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('VideoSurfaceManager', () {
    test('orders HIGH > MEDIUM > LOW, prefers valid surfaces, and filters by predicate', () {
      final manager = VideoSurfaceManager();
      final low = const VideoSurfaceEntry(
        surfaceId: 'sidebar',
        configuration: VideoSurfaceConfiguration.nowPlayingSidebar,
        priority: VideoSurfacePriority.low,
      );
      final medium = const VideoSurfaceEntry(
        surfaceId: 'npv',
        configuration: VideoSurfaceConfiguration.nowPlayingView,
        priority: VideoSurfacePriority.medium,
      );
      final highInvalid = const VideoSurfaceEntry(
        surfaceId: 'fullscreen',
        configuration: VideoSurfaceConfiguration.fullscreen,
        priority: VideoSurfacePriority.high,
        isSurfaceValid: false,
      );

      manager.registerSurface(low);
      manager.registerSurface(medium);
      manager.registerSurface(highInvalid);

      // Prefer valid medium surface over invalid high surface
      expect(manager.selectWinningSurface(null)?.surfaceId, 'npv');

      // Once fullscreen becomes valid, it wins immediately
      manager.updateSurfaceValidity('fullscreen', isSurfaceValid: true);
      expect(manager.selectWinningSurface(null)?.surfaceId, 'fullscreen');

      // Playable predicate filtering
      final playable = Playable.create(
        media: PlayableMedia(uri: 'https://cdn.example/video.mp4'),
        featureOrigin: 'npv',
      );
      manager.updateSurfacePredicate(
        'fullscreen',
        playablePredicate: (p) => p.featureOrigin == 'pip',
      );
      expect(manager.selectWinningSurface(playable)?.surfaceId, 'npv');

      manager.unregisterSurface('npv');
      expect(manager.selectWinningSurface(playable)?.surfaceId, 'sidebar');
      manager.dispose();
    });
  });

  group('BetamaxPlayer & PlaybackSession', () {
    test('hot-swaps surfaces without stopping or rebuffering and toggles subtitle renderer', () async {
      final bridge = FakeBetamaxPlatformBridge();
      final surfaceManager = VideoSurfaceManager();
      final listener = _RecordingPlaybackListener();

      final attachedLog = <String>[];
      final miniBar = VideoSurfaceEntry(
        surfaceId: 'mini-bar',
        configuration: VideoSurfaceConfiguration.nowPlayingBar,
        priority: VideoSurfacePriority.medium,
        onAttachedChanged: (attached) => attachedLog.add('mini:$attached'),
      );
      final fullscreen = VideoSurfaceEntry(
        surfaceId: 'fullscreen',
        configuration: VideoSurfaceConfiguration.fullscreen,
        priority: VideoSurfacePriority.high,
        onAttachedChanged: (attached) => attachedLog.add('full:$attached'),
      );
      surfaceManager.registerSurface(miniBar);

      final player = BetamaxPlayer(
        slotId: 'slot-main',
        bridge: bridge,
        surfaceManager: surfaceManager,
        initialListeners: <PlaybackListener>[listener],
      );

      final playable = Playable.create(
        media: PlayableMedia(uri: 'https://cdn.example/video.mp4'),
        featureOrigin: 'context-player',
      );
      await player.play(playable, PlayOptions());

      expect(player.textureIdListenable.value, 100);
      expect(player.attachedSurfaceListenable.value?.surfaceId, 'mini-bar');
      // nowPlayingBar.supportsSubtitles == false -> text disabled = true
      expect(bridge.callsFor('setTextDisabled').last.args['disabled'], isTrue);

      // Register higher-priority fullscreen surface -> hot-swap without stop/loadMedia!
      final loadCountBefore = bridge.callsFor('loadMedia').length;
      final stopCountBefore = bridge.callsFor('stop').length;
      surfaceManager.registerSurface(fullscreen);
      await Future<void>.delayed(Duration.zero);

      expect(player.attachedSurfaceListenable.value?.surfaceId, 'fullscreen');
      expect(bridge.callsFor('loadMedia').length, loadCountBefore);
      expect(bridge.callsFor('stop').length, stopCountBefore);
      // fullscreen.supportsSubtitles == true -> text disabled = false
      expect(bridge.callsFor('setTextDisabled').last.args['disabled'], isFalse);
      expect(attachedLog, <String>['mini:true', 'mini:false', 'full:true']);

      // Emit video size, first frame, subtitle cues, and buffering events
      bridge.emitEvent(
        const VideoSizePlatformEvent(
          slotId: 'slot-main',
          width: 1920,
          height: 1080,
          pixelWidthHeightRatio: 1.0,
        ),
      );
      bridge.emitEvent(
        const RenderedFirstFramePlatformEvent(
          slotId: 'slot-main',
          timestampMs: 1200,
        ),
      );
      bridge.emitEvent(
        SubtitleCuesPlatformEvent(
          slotId: 'slot-main',
          cues: const <SubtitleCue>[SubtitleCue(text: 'Hello world')],
        ),
      );
      bridge.emitEvent(
        const PlaybackStatePlatformEvent(
          slotId: 'slot-main',
          state: ExoPlaybackState.buffering,
          playWhenReady: true,
          isPlaying: false,
          positionMs: 500,
          bufferedPositionMs: 1000,
          durationMs: 60000,
          playbackSpeed: 1.0,
          timestampMs: 1300,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(player.videoSizeListenable.value, const Size(1920, 1080));
      expect(player.hasRenderedFirstFrameListenable.value, isTrue);
      expect(player.subtitleCuesListenable.value.single.text, 'Hello world');
      expect(player.isBufferingListenable.value, isTrue);

      await player.dispose();
      surfaceManager.dispose();
      await bridge.close();
    });

    test('retries live streams up to 5 times then fails fatally on 6th error', () async {
      final bridge = FakeBetamaxPlatformBridge();
      final surfaceManager = VideoSurfaceManager();
      final listener = _RecordingPlaybackListener();

      final player = BetamaxPlayer(
        slotId: 'live-slot',
        bridge: bridge,
        surfaceManager: surfaceManager,
        initialListeners: <PlaybackListener>[listener],
      );

      final livePlayable = Playable.create(
        media: PlayableMedia(
          uri: 'https://cdn.example/live.m3u8',
          metadata: const <String, String>{'media.live': 'true'},
        ),
        featureOrigin: 'live',
      );
      await player.play(livePlayable, PlayOptions());

      for (var i = 0; i < 6; i++) {
        bridge.emitEvent(
          const ErrorPlatformEvent(
            slotId: 'live-slot',
            errorCode: BetamaxErrorCode.errorNetworkConnectionFailed,
            diagnosticCode: 10,
            message: 'network hiccup',
            isNetworkError: true,
            isDrmError: false,
            isAudioOnlyNotAllowed: false,
          ),
        );
        await Future<void>.delayed(Duration.zero);
      }

      expect(bridge.callsFor('retry', slotId: 'live-slot').length, 5);
      expect(listener.recoverableErrors.length, 5);
      expect(listener.fatalErrors.length, 1);
      expect(listener.endReasons, <PlaybackEndReason>[
        PlaybackEndReason.errorNetwork,
      ]);

      await player.dispose();
      surfaceManager.dispose();
      await bridge.close();
    });

    test('guards non-backgroundable video with ERROR_AUDIO_ONLY_NOT_ALLOWED and auto-recovers backgroundable video', () async {
      final bridge = FakeBetamaxPlatformBridge();
      final surfaceManager = VideoSurfaceManager();
      final listener = _RecordingPlaybackListener();

      final player = BetamaxPlayer(
        slotId: 'bg-slot',
        bridge: bridge,
        surfaceManager: surfaceManager,
        initialListeners: <PlaybackListener>[listener],
      );

      // 1. Non-backgroundable video -> fails immediately on backgrounding
      final nonBgPlayable = Playable.create(
        media: PlayableMedia(
          uri: 'https://cdn.example/mv.mp4',
          isAudioOnlyAllowed: false,
        ),
        featureOrigin: 'context-player',
      );
      await player.play(nonBgPlayable, PlayOptions());
      await player.setBackgrounded(true);

      expect(listener.fatalErrors.length, 1);
      expect(
        listener.fatalErrors.single.errorCode,
        BetamaxErrorCode.errorAudioOnlyNotAllowed,
      );

      // 2. Backgroundable podcast video -> disables video renderer and recovers decoder error via retry()
      await player.setBackgrounded(false);
      listener.fatalErrors.clear();
      listener.recoverableErrors.clear();
      final bgPlayable = Playable.create(
        media: PlayableMedia(
          uri: 'https://cdn.example/podcast.mp4',
          isAudioOnlyAllowed: true,
        ),
        featureOrigin: 'context-player',
      );
      await player.play(bgPlayable, PlayOptions());
      await player.setBackgrounded(true);
      expect(
        bridge.callsFor('setVideoDisabled', slotId: 'bg-slot').last.args['disabled'],
        isTrue,
      );

      bridge.emitEvent(
        const ErrorPlatformEvent(
          slotId: 'bg-slot',
          errorCode: BetamaxErrorCode.errorVideoDecoderFailed,
          diagnosticCode: 28,
          message: 'decoder surface lost',
          isNetworkError: false,
          isDrmError: false,
          isAudioOnlyNotAllowed: false,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(listener.recoverableErrors.length, 1);
      expect(listener.fatalErrors, isEmpty);
      expect(bridge.callsFor('retry', slotId: 'bg-slot').length, 1);

      await player.dispose();
      surfaceManager.dispose();
      await bridge.close();
    });

    test('forwards live auth and client-profile headers into Widevine DRM license plan', () async {
      final bridge = FakeBetamaxPlatformBridge();
      final surfaceManager = VideoSurfaceManager();
      final keyId = base64Encode(List<int>.generate(16, (i) => i + 1));
      final mockHttp = MockClient((request) async {
        final manifestJson = <String, Object?>{
          'contents': <Object?>[
            <String, Object?>{
              'segment_length': 4,
              'start_time_millis': 0,
              'end_time_millis': 60000,
              'video_profiles': <Object?>[
                <String, Object?>{
                  'id': 101,
                  'bitrate': 1200000,
                  'codec': 'avc1.64001f',
                  'resolution': 720,
                  'width': 1280,
                  'height': 720,
                  'mime_type': 'video/mp4',
                  'key_id': keyId,
                  'file_type': 'mp4',
                  'max_bitrate': 1500000,
                  'encryption_indices': <int>[0],
                },
              ],
              'audio_profiles': <Object?>[
                <String, Object?>{
                  'id': 201,
                  'bitrate': 128000,
                  'codec': 'mp4a.40.2',
                  'mime_type': 'audio/mp4',
                  'key_id': keyId,
                  'file_type': 'm4a',
                  'max_bitrate': 160000,
                  'encryption_indices': <int>[0],
                },
              ],
              'encryption_infos': <Object?>[
                <String, Object?>{
                  'key_system': 'widevine',
                  'encryption_scheme': 'cenc/cbcs',
                  'license_server_endpoint': '/widevine-license/v1/video/license',
                },
              ],
            },
          ],
          'start_time_millis': 0,
          'end_time_millis': 60000,
          'base_urls': <String>['https://video-fa.scdn.co/v1/'],
          'initialization_template': 'init-{{profile_id}}.{{file_type}}',
          'segment_template': 'seg-{{profile_id}}-{{segment_timestamp}}.{{file_type}}',
        };
        return http.Response(jsonEncode(manifestJson), 200);
      });

      final manifestClient = SpotifyManifestClient(
        httpClient: mockHttp,
        authHeaderProvider: () async => const BetamaxAuthCredentials(
          accessToken: 'live-oauth-token',
          clientToken: 'live-client-token',
          additionalHeaders: <String, String>{
            'User-Agent': 'Spotify/9.0.0 Android/34',
            'app-platform': 'Android',
            'spotify-app-version': '9.0.0',
          },
        ),
      );

      final player = BetamaxPlayer(
        slotId: 'drm-slot',
        bridge: bridge,
        surfaceManager: surfaceManager,
        manifestClient: manifestClient,
      );

      final playable = Playable.create(
        media: PlayableMedia(uri: 'spotify-video://abc123manifest'),
        featureOrigin: 'context-player',
      );
      await player.play(playable, PlayOptions());

      final loadCall = bridge.callsFor('loadMedia', slotId: 'drm-slot').single;
      final mediaPlan = loadCall.args['mediaPlan'] as SpotifyAdaptiveMediaPlan;
      final drm = mediaPlan.drm;
      expect(drm, isNotNull);
      expect(drm?.forceL3, isTrue);
      expect(
        drm?.videoLicenseUrl,
        'https://spclient.wg.spotify.com/widevine-license/v1/video/license',
      );
      expect(
        drm?.audioLicenseUrl,
        'https://spclient.wg.spotify.com/widevine-license/v1/audio/license',
      );
      expect(drm?.headers['Authorization'], 'Bearer live-oauth-token');
      expect(drm?.headers['client-token'], 'live-client-token');
      expect(drm?.headers['User-Agent'], 'Spotify/9.0.0 Android/34');
      expect(drm?.headers['app-platform'], 'Android');
      expect(drm?.headers['spotify-app-version'], '9.0.0');

      final channelMap = mediaPlan.toMethodChannelMap();
      expect(channelMap['sourceType'], 'spotify_adaptive');
      final channelDrm = channelMap['drm'] as Map<String, Object?>;
      final channelHeaders = channelDrm['headers'] as Map<String, Object?>;
      expect(channelHeaders['Authorization'], 'Bearer live-oauth-token');
      expect(channelHeaders['client-token'], 'live-client-token');

      await player.dispose();
      surfaceManager.dispose();
      await bridge.close();
      mockHttp.close();
    });
  });

  group('QosHeartbeatReporter', () {
    test('schedules heartbeats while playing, cancels on pause/buffering, and accumulates session stats', () async {
      var fakeNow = 1000;
      final heartbeats = <QosHeartbeatEvent>[];
      QosSessionReport? finalReport;

      final reporter = QosHeartbeatReporter(
        heartbeatIntervalMs: 30,
        clockMs: () => fakeNow,
        onHeartbeat: heartbeats.add,
        onSessionReport: (report) => finalReport = report,
        drmType: 'widevine',
      );

      final playable = Playable.create(
        media: PlayableMedia(uri: 'spotify-video://abc'),
        featureOrigin: 'context-player',
        playbackId: 'pb-qos',
      );
      const npvSurface = VideoSurfaceEntry(
        surfaceId: 'npv',
        configuration: VideoSurfaceConfiguration.nowPlayingView,
      );
      const fsSurface = VideoSurfaceEntry(
        surfaceId: 'fs',
        configuration: VideoSurfaceConfiguration.fullscreen,
      );

      reporter.onSessionCreated(
        playable: playable,
        autoPlay: true,
        isBackgrounded: false,
        playbackSpeed: 1.0,
        surface: npvSurface,
        timestampMs: 1000,
      );
      reporter.onRenderedFirstFrame(timestampMs: 1350);
      reporter.onPlaybackStarted(positionMs: 0, timestampMs: 1400);
      expect(reporter.isHeartbeatScheduled, isTrue);

      fakeNow = 1450;
      await Future<void>.delayed(const Duration(milliseconds: 45));
      expect(heartbeats, isNotEmpty);
      expect(heartbeats.first.surfaceState, 'now-playing-view');

      // Switch surface while playing -> splits watch duration accurately
      reporter.onSurfaceChanged(
        surface: fsSurface,
        positionMs: 1000,
        timestampMs: 2400,
      );
      reporter.onVideoFormatChanged(
        format: const VideoFormat(
          bitrate: 800000,
          width: 640,
          height: 360,
          frameRate: 30.0,
        ),
        positionMs: 1000,
        timestampMs: 2400,
      );
      reporter.onVideoFormatChanged(
        format: const VideoFormat(
          bitrate: 2400000,
          width: 1920,
          height: 1080,
          frameRate: 30.0,
        ),
        positionMs: 1500,
        timestampMs: 2900,
      );
      reporter.onDroppedFrames(count: 4, elapsedMs: 500);

      // Buffering cancels heartbeat and increments buffering counter
      reporter.onBuffering(positionMs: 2000, timestampMs: 3400);
      expect(reporter.isHeartbeatScheduled, isFalse);

      // Resume playing after 600ms buffering
      reporter.onPlaying(positionMs: 2000, timestampMs: 4000);
      expect(reporter.isHeartbeatScheduled, isTrue);

      // Pause cancels heartbeat
      reporter.onPaused(positionMs: 3000, timestampMs: 5000);
      expect(reporter.isHeartbeatScheduled, isFalse);

      reporter.onSessionFinished(
        reason: PlaybackEndReason.playedToEnd,
        positionMs: 3000,
        timestampMs: 5000,
      );

      expect(finalReport, isNotNull);
      expect(finalReport?.pttffMs, 350);
      expect(finalReport?.invalidPttffReason, isNull);
      expect(finalReport?.perSurfaceWatchDurationMs['now-playing-view'], 1000);
      expect(finalReport?.perSurfaceWatchDurationMs['fullscreen'], 2000);
      expect(finalReport?.bufferingCount, 1);
      expect(finalReport?.totalBufferingDurationMs, 600);
      expect(finalReport?.videoBitrateSwitchCount, 1);
      expect(finalReport?.droppedFramesCount, 4);
      expect(finalReport?.drmType, 'widevine');

      reporter.dispose();
    });

    test('marks invalidPttffReason when paused before first frame', () {
      final reporter = QosHeartbeatReporter();
      reporter.onSessionCreated(
        playable: Playable.create(
          media: PlayableMedia(uri: 'https://cdn.example/a.mp4'),
          featureOrigin: 'test',
        ),
        autoPlay: true,
        isBackgrounded: false,
        playbackSpeed: 1.0,
        timestampMs: 100,
      );
      reporter.onPaused(positionMs: 0, timestampMs: 200);
      reporter.onRenderedFirstFrame(timestampMs: 400);
      final report = reporter.buildCurrentReport(PlaybackEndReason.endRequested);
      expect(report.pttffMs, isNull);
      expect(report.invalidPttffReason, 'has paused during loading');
      reporter.dispose();
    });
  });

  group('BetamaxPlayerPool', () {
    test('reuses cached players by (feature, uri) and evicts LRU on overflow', () async {
      final bridge = FakeBetamaxPlatformBridge();
      final surfaceManager = VideoSurfaceManager();
      final factory = BetamaxPlayerFactory(
        bridge: bridge,
        surfaceManager: surfaceManager,
      );
      final pool = BetamaxPlayerPool(factory: factory, maxEntries: 2);

      final p1 = await pool.acquire(
        featureName: 'canvas',
        playableUri: 'https://cdn.example/1.mp4',
      );
      final p2 = await pool.acquire(
        featureName: 'canvas',
        playableUri: 'https://cdn.example/2.mp4',
      );
      // Touch p1 so p2 becomes LRU
      final p1Again = await pool.acquire(
        featureName: 'canvas',
        playableUri: 'https://cdn.example/1.mp4',
      );
      expect(identical(p1, p1Again), isTrue);

      // Adding p3 should evict & dispose p2
      final p3 = await pool.acquire(
        featureName: 'canvas',
        playableUri: 'https://cdn.example/3.mp4',
      );
      expect(pool.length, 2);
      expect(p2.isDisposed, isTrue);
      expect(p1.isDisposed, isFalse);
      expect(p3.isDisposed, isFalse);

      await pool.dispose();
      surfaceManager.dispose();
      await bridge.close();
    });
  });

  group('Platform bridges & event parsers', () {
    test('BetamaxPlatformEvent.fromMap parses all 9 event types and rejects unknown event', () {
      expect(
        BetamaxPlatformEvent.fromMap(<String, Object?>{
          'slotId': 's1',
          'event': 'playbackState',
          'state': 3,
          'playWhenReady': true,
          'isPlaying': true,
          'positionMs': 1000,
          'bufferedPositionMs': 5000,
          'durationMs': 30000,
          'playbackSpeed': 1.25,
          'timestampMs': 9999,
        }),
        isA<PlaybackStatePlatformEvent>(),
      );
      expect(
        BetamaxPlatformEvent.fromMap(<String, Object?>{
          'slotId': 's1',
          'event': 'videoSize',
          'width': 1280,
          'height': 720,
          'pixelWidthHeightRatio': 1.0,
        }),
        isA<VideoSizePlatformEvent>(),
      );
      expect(
        BetamaxPlatformEvent.fromMap(<String, Object?>{
          'slotId': 's1',
          'event': 'renderedFirstFrame',
          'timestampMs': 500,
        }),
        isA<RenderedFirstFramePlatformEvent>(),
      );
      expect(
        BetamaxPlatformEvent.fromMap(<String, Object?>{
          'slotId': 's1',
          'event': 'videoFormat',
          'bitrate': 1000000,
          'width': 1280,
          'height': 720,
          'frameRate': 24.0,
          'codec': 'avc1',
        }),
        isA<VideoFormatPlatformEvent>(),
      );
      expect(
        BetamaxPlatformEvent.fromMap(<String, Object?>{
          'slotId': 's1',
          'event': 'audioFormat',
          'bitrate': 128000,
          'mimeType': 'audio/mp4',
          'codec': 'mp4a',
          'availableBitrates': <int>[96000, 128000],
        }),
        isA<AudioFormatPlatformEvent>(),
      );
      expect(
        BetamaxPlatformEvent.fromMap(<String, Object?>{
          'slotId': 's1',
          'event': 'subtitleCues',
          'cues': <Object?>[
            <String, Object?>{'text': 'Line 1', 'line': 0.8},
          ],
        }),
        isA<SubtitleCuesPlatformEvent>(),
      );
      expect(
        BetamaxPlatformEvent.fromMap(<String, Object?>{
          'slotId': 's1',
          'event': 'positionDiscontinuity',
          'formerPositionMs': 1000,
          'newPositionMs': 5000,
          'reason': 1,
          'timestampMs': 2000,
        }),
        isA<PositionDiscontinuityPlatformEvent>(),
      );
      expect(
        BetamaxPlatformEvent.fromMap(<String, Object?>{
          'slotId': 's1',
          'event': 'droppedFrames',
          'count': 5,
          'elapsedMs': 250,
        }),
        isA<DroppedFramesPlatformEvent>(),
      );
      expect(
        BetamaxPlatformEvent.fromMap(<String, Object?>{
          'slotId': 's1',
          'event': 'error',
          'okyCode': 28,
          'diagnosticCode': 100,
          'message': 'decoder failed',
          'isNetworkError': false,
          'isDrmError': false,
          'isAudioOnlyNotAllowed': false,
        }),
        isA<ErrorPlatformEvent>(),
      );
      expect(
        () => BetamaxPlatformEvent.fromMap(<String, Object?>{
          'slotId': 's1',
          'event': 'unknownEvent',
        }),
        throwsFormatException,
      );
    });

    test('MethodChannel bridges invoke exact channel names and methods', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final invoked = <String>[];

      messenger.setMockMethodCallHandler(
        const MethodChannel(MethodChannelBetamaxPlatformBridge.methodChannelName),
        (call) async {
          invoked.add('player:${call.method}');
          if (call.method == 'createSlot') {
            return <String, Object?>{'textureId': 77};
          }
          if (call.method == 'getPosition') {
            return <String, Object?>{
              'positionMs': 1234,
              'bufferedPositionMs': 5678,
              'durationMs': 99999,
            };
          }
          return null;
        },
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel(MethodChannelBetamaxPipBridge.methodChannelName),
        (call) async {
          invoked.add('pip:${call.method}');
          if (call.method == 'enterPip') {
            return true;
          }
          return null;
        },
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel(
          MethodChannelBetamaxOrientationBridge.methodChannelName,
        ),
        (call) async {
          invoked.add('orientation:${call.method}');
          if (call.method == 'setOrientation') {
            return true;
          }
          return null;
        },
      );

      final playerBridge = MethodChannelBetamaxPlatformBridge();
      final texId = await playerBridge.createSlot(slotId: 's1');
      expect(texId, 77);
      final pos = await playerBridge.getPosition(slotId: 's1');
      expect(pos.positionMs, 1234);

      final pipBridge = MethodChannelBetamaxPipBridge();
      await pipBridge.updateParams(
        BetamaxPipParams(
          enabled: true,
          autoEnterEnabled: true,
          isPlaying: true,
          allowSeeking: true,
          aspectRatioNumerator: 16,
          aspectRatioDenominator: 9,
        ),
      );
      expect(await pipBridge.enterPip(), isTrue);

      final orientationBridge = MethodChannelBetamaxOrientationBridge();
      expect(
        await orientationBridge.setOrientation(
          BetamaxOrientationMode.sensorLandscape,
        ),
        isTrue,
      );
      await orientationBridge.setImmersiveMode(
        overlayVisible: false,
        immersive: true,
      );

      expect(invoked, <String>[
        'player:createSlot',
        'player:getPosition',
        'pip:updateParams',
        'pip:enterPip',
        'orientation:setOrientation',
        'orientation:setImmersiveMode',
      ]);

      // Clean up mock handlers
      messenger.setMockMethodCallHandler(
        const MethodChannel(MethodChannelBetamaxPlatformBridge.methodChannelName),
        null,
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel(MethodChannelBetamaxPipBridge.methodChannelName),
        null,
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel(
          MethodChannelBetamaxOrientationBridge.methodChannelName,
        ),
        null,
      );
    });

    test('extrapolates live position across surface swaps, format changes, speed changes, and pause without resetting to zero', () async {
      var nowMs = 1_000_000;
      final bridge = FakeBetamaxPlatformBridge();
      final surfaceManager = VideoSurfaceManager();
      final surfacePositions = <int>[];
      final audioPositions = <int>[];
      final speedPositions = <int>[];

      final observer = _PositionCapturingListener(
        onSurfacePos: surfacePositions.add,
        onAudioPos: audioPositions.add,
        onSpeedPos: speedPositions.add,
      );

      final miniBar = const VideoSurfaceEntry(
        surfaceId: 'mini-bar',
        configuration: VideoSurfaceConfiguration.nowPlayingBar,
        priority: VideoSurfacePriority.low,
      );
      final portrait = const VideoSurfaceEntry(
        surfaceId: 'npv-portrait',
        configuration: VideoSurfaceConfiguration.nowPlayingViewVerticalPortrait,
        priority: VideoSurfacePriority.medium,
      );
      surfaceManager.registerSurface(miniBar);

      final player = BetamaxPlayer(
        slotId: 'slot-pos',
        bridge: bridge,
        surfaceManager: surfaceManager,
        clockMs: () => nowMs,
        initialListeners: <PlaybackListener>[observer],
      );

      final playable = Playable.create(
        media: PlayableMedia(uri: 'https://cdn.example/mv.mp4'),
        featureOrigin: 'context-player',
      );
      final session = await player.play(playable, PlayOptions());

      // ExoPlayer enters READY + isPlaying at position 0ms, t = 1_000_000ms.
      bridge.emitEvent(
        PlaybackStatePlatformEvent(
          slotId: 'slot-pos',
          state: ExoPlaybackState.ready,
          playWhenReady: true,
          isPlaying: true,
          positionMs: 0,
          bufferedPositionMs: 20_000,
          durationMs: 180_000,
          playbackSpeed: 1.0,
          timestampMs: nowMs,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      // 15 seconds pass; user opens PlayerScreen -> surface hot-swaps mini-bar -> portrait.
      nowMs += 15_000;
      surfaceManager.registerSurface(portrait);
      await Future<void>.delayed(Duration.zero);
      expect(surfacePositions.last, 15_000);
      expect(session.positionMs, 15_000);

      // 5 more seconds pass; ABR switches audio format with authoritative ExoPlayer position 20_120ms.
      nowMs += 5_000;
      bridge.emitEvent(
        AudioFormatPlatformEvent(
          slotId: 'slot-pos',
          bitrate: 128000,
          mimeType: 'audio/mp4',
          codec: 'mp4a.40.2',
          availableBitrates: const <int>[96000, 128000],
          positionMs: 20_120,
          timestampMs: nowMs,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(audioPositions.last, 20_120);

      // 4 more seconds pass; user changes speed to 2.0x -> anchor snapshots at 24_120ms.
      nowMs += 4_000;
      await player.setPlaybackSpeed(2.0);
      expect(speedPositions.last, 24_120);

      // 3 more seconds pass at 2.0x (+6_000ms); user closes PlayerScreen back to mini-bar.
      nowMs += 3_000;
      surfaceManager.unregisterSurface('npv-portrait');
      await Future<void>.delayed(Duration.zero);
      expect(surfacePositions.last, 30_120);

      // Pause freezes anchor at 30_120ms; advancing clock by 10s must not drift while paused.
      await player.pause();
      nowMs += 10_000;
      expect(session.positionMs, 30_120);

      await player.dispose();
      surfaceManager.dispose();
      await bridge.close();
    });
  });
}

final class _PositionCapturingListener extends PlaybackListener {
  _PositionCapturingListener({
    required this.onSurfacePos,
    required this.onAudioPos,
    required this.onSpeedPos,
  });

  final void Function(int positionMs) onSurfacePos;
  final void Function(int positionMs) onAudioPos;
  final void Function(int positionMs) onSpeedPos;

  @override
  void onSurfaceChanged({
    required VideoSurfaceEntry? surface,
    required int positionMs,
    required int timestampMs,
  }) {
    onSurfacePos(positionMs);
  }

  @override
  void onAudioFormatChanged({
    required AudioFormat format,
    required int positionMs,
    required int timestampMs,
  }) {
    onAudioPos(positionMs);
  }

  @override
  void onPlaybackSpeedChanged({
    required double speed,
    required int positionMs,
    required int timestampMs,
  }) {
    onSpeedPos(positionMs);
  }
}
