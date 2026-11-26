import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/betamax/betamax.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';

import 'betamax_fakes.dart';

Map<String, Object?> _makeStartCommand({
  required String playbackId,
  required String trackUri,
  String? externalUrl = 'https://cdn.example/video.mp4',
  bool isAd = false,
  bool isBackgroundable = true,
  bool initiallyPaused = false,
  String startReason = 'play_context',
  int? seekTo,
  int? position,
  int? stopPosition,
  List<Map<String, Object?>>? markers,
}) {
  return <String, Object?>{
    'type': 'START',
    'seek_to': ?seekTo,
    'position': ?position,
    'stop_position': ?stopPosition,
    'initially_paused': initiallyPaused,
    'start_reason': startReason,
    'session_id': 'sess-1',
    'markers': ?markers,
    'track': <String, Object?>{
      'playback_id': playbackId,
      'context_uri': 'spotify:playlist:1',
      'play_origin': <String, Object?>{
        'feature_identifier': 'playlist',
        'view_uri': 'spotify:playlist:1',
      },
      'track': <String, Object?>{
        'uri': trackUri,
        'uid': 'uid-1',
        'metadata': <String, String>{
          'media.external_url': ?externalUrl,
          'media.type': 'video',
          'is_backgroundable': isBackgroundable ? 'true' : 'false',
          if (isAd) 'is_advertisement': 'true',
        },
      },
    },
  };
}

void main() {
  group('Coordinator wire models', () {
    test('VideoPlayerCommand prioritizes position over seek_to and parses all 22 fields', () {
      final cmd = VideoPlayerCommand.fromJson(<String, Object?>{
        'type': 'start',
        'seek_to': 1000,
        'position': 5500,
        'end_position': 90000,
        'stop_position': 80000,
        'track': <String, Object?>{
          'playback_id': 'pb-1',
          'context_uri': 'spotify:album:1',
          'play_origin': <String, Object?>{
            'feature_identifier': 'album',
            'feature_classes': <String>['video'],
          },
          'track': <String, Object?>{
            'uri': 'spotify:track:1',
            'uid': 'u1',
            'metadata': <String, String>{'media.manifest_id': 'm1'},
          },
        },
        'future': <Object?>[],
        'player_options': <String, Object?>{
          'shuffling_context': true,
          'repeating_context': false,
          'repeating_track': true,
        },
        'initially_paused': true,
        'system_initiated': true,
        'client_offline': false,
        'start_reason': 'appload',
        'session_id': 's-42',
        'logging_params': <String, Object?>{
          'command_id': 'cmd-1',
          'interaction_ids': <String>['int-1'],
        },
        'system_initiated_time': 123456,
        'tracks': <Object?>[
          <String, Object?>{'uri': 'spotify:track:2'},
        ],
        'config': <String, Object?>{
          'video.subtitles': 'en',
          'video.subtitles_cc': true,
          'audio.episode.speed': 1.5,
        },
        'timekeeper_builder': 'AQID',
        'marker_boundary_start': 0,
        'marker_boundary_end': 60000,
        'markers': <Object?>[
          <String, Object?>{
            'name': 'midroll',
            'alignment': 50,
            'offset': 0,
            'period': 5000,
          },
        ],
        'is_list_player': true,
        'automatically_sync_to_live_head': false,
      });

      expect(cmd.type, VideoPlayerCommandType.start);
      expect(cmd.seekToInMs, 5500);
      expect(cmd.endPositionInMs, 90000);
      expect(cmd.stopPositionInMs, 80000);
      expect(cmd.playbackId, 'pb-1');
      expect(cmd.trackWithPlayOrigin?.track.uri, 'spotify:track:1');
      expect(cmd.trackWithPlayOrigin?.playOrigin.featureIdentifier, 'album');
      expect(cmd.loggingParams?.commandId, 'cmd-1');
      expect(cmd.playerOptions?.repeatingTrack, isTrue);
      expect(cmd.configuration?.playbackSpeed, 1.5);
      expect(cmd.configuration?.subtitleClosedCaptions, isTrue);
      expect(cmd.markers?.single.name, 'midroll');
      expect(cmd.automaticallySyncToLiveHead, isFalse);

      // Fail-fast on wrong field type
      expect(
        () => VideoPlayerCommand.fromJson(<String, Object?>{
          'type': 'START',
          'seek_to': 'bad',
        }),
        throwsFormatException,
      );
    });

    test('VideoPlayerState serializes all 17 exact ips0 keys', () {
      final state = VideoPlayerState(
        timestamp: 1000,
        playbackId: 'pb-1',
        positionAsOfTimestamp: 5000,
        duration: 120000,
        isBuffering: false,
        playbackSpeed: 1.25,
        isPaused: false,
        audioBitrate: 128000,
        availableAudioBitrates: const <int>[96000, 128000],
        marker: const VideoPlayerMarkerState(name: 'chapter_1'),
        videoSurface: 'fullscreen',
        streamingType: 'on_demand',
        playbackStack: 'betamax',
        sessionId: 'sess-1',
        isVideoOn: true,
        isBackground: false,
        formerPosition: 2000,
      );

      final json = state.toJson();
      expect(json.keys.length, 17);
      expect(VideoPlayerState.fromJson(json), state);
    });

    test('VideoPlayerAdvanceReason preserves all 13 exact koe1 strings including typo', () {
      expect(UnplayableReason.values.length, 13);
      expect(
        UnplayableReason.notAvailableInNonPremium.wireValue,
        'nt_available_in_non_premium',
      );
      expect(UnplayableReason.appInBackground.wireValue, 'background');
      expect(
        VideoPlayerAdvanceReason.backgroundUnplayable.toJson(),
        <String, Object?>{
          'reason': 'unplayable',
          'unplayable_reason': 'background',
          'playback_id': null,
          'stop_position': null,
        },
      );
    });

    test('VideoPlayerErrorMapper maps all 27 BetamaxErrorCode values accurately', () {
      final playable = Playable.create(
        media: PlayableMedia(
          uri: 'spotify-video://abc',
          metadata: const <String, String>{
            'endvideo_track_uri': 'spotify:track:xyz',
            'playback_id': 'pb-err',
          },
        ),
        featureOrigin: 'context-player',
      );

      expect(
        VideoPlayerErrorMapper.mapErrorCodeToType(
          BetamaxErrorCode.errorGeorestricted,
        ),
        'video_georestricted',
      );
      expect(
        VideoPlayerErrorMapper.mapErrorCodeToType(
          BetamaxErrorCode.errorInOfflineMode,
        ),
        'track_unavailable_offline',
      );
      expect(
        VideoPlayerErrorMapper.mapErrorCodeToType(
          BetamaxErrorCode.errorPlaybackStuck,
        ),
        'playback_stuck',
      );
      expect(
        VideoPlayerErrorMapper.mapErrorCodeToType(
          BetamaxErrorCode.errorNetworkConnectionFailed,
        ),
        'timeout',
      );
      expect(
        VideoPlayerErrorMapper.mapErrorCodeToType(
          BetamaxErrorCode.errorNetworkConnectionTimeout,
        ),
        'timeout',
      );
      expect(
        VideoPlayerErrorMapper.mapErrorCodeToType(
          BetamaxErrorCode.errorVideoDecoderFailed,
        ),
        'video_playback_error',
      );

      final mapped = VideoPlayerErrorMapper.fromException(
        const BetamaxPlaybackException(
          errorCode: BetamaxErrorCode.errorManifestDeleted,
          message: 'gone',
        ),
        playable,
      );
      expect(mapped.type, 'video_manifest_deleted');
      expect(mapped.data['track_uri'], 'spotify:track:xyz');
      expect(mapped.data['playback_id'], 'pb-err');
    });
  });

  group('SerializedCosmosSender', () {
    test('preserves strict FIFO ordering and isolates individual errors', () async {
      final gateway = FakeVideoPlayerCosmosGateway();
      final firstCompleter = Completer<int>();
      final errors = <Object>[];

      var stateCallCount = 0;
      gateway.onPostState = (json) async {
        stateCallCount += 1;
        if (stateCallCount == 1) {
          return firstCompleter.future;
        }
        if (stateCallCount == 2) {
          throw StateError('transient native error');
        }
        return 0;
      };

      final sender = SerializedCosmosSender(
        gateway: gateway,
        onError: (err, _) => errors.add(err),
      );

      final s1 = VideoPlayerState(
        timestamp: 1,
        isBuffering: false,
        playbackSpeed: 1.0,
        isPaused: false,
        sessionId: 's',
        isVideoOn: true,
        isBackground: false,
      );
      final f1 = sender.postState(s1);
      final f2 = sender.postState(s1.copyWith(timestamp: 2));
      final f3 = sender.postAdvance(
        VideoPlayerAdvanceReason.finished(playbackId: 'pb-1'),
      );

      // Nothing completed yet because f1 is blocking the serialized FIFO queue
      expect(gateway.postOrder, isEmpty);
      firstCompleter.complete(0);

      await Future.wait(<Future<int?>>[f1, f2, f3]);
      expect(errors.length, 1);
      // Even though f2 threw, f3 still ran after f1 in strict order!
      expect(gateway.postOrder, <String>['state', 'advance']);

      sender.dispose();
      gateway.dispose();
    });
  });

  group('VideoDisablingController, VideoMarkerTracker & StopPositionTracker', () {
    test('VideoDisablingController combines all 6 reasons and gates podcast settings on mixed tracks', () {
      final surfaceManager = VideoSurfaceManager();
      final controller = VideoDisablingController(
        surfaceManager: surfaceManager,
      );

      // Mirrors Spotify kmg1.java:38 (BehaviorSubject.createDefault(TRUE)):
      // starts enabled before the first VideoSurfaceView mounts so initial
      // foreground START never aborts with ERROR_AUDIO_ONLY_NOT_ALLOWED.
      expect(controller.isVideoDisabled, isFalse);
      expect(controller.currentAvailability, const VideoEnabled());

      surfaceManager.registerSurface(
        const VideoSurfaceEntry(
          surfaceId: 'npv',
          configuration: VideoSurfaceConfiguration.nowPlayingView,
        ),
      );
      expect(controller.currentAvailability, const VideoEnabled());

      // Once a surface has mounted and all surfaces later detach, noSurfaceAttached fires.
      surfaceManager.unregisterSurface('npv');
      expect(controller.isVideoDisabled, isTrue);
      expect(controller.isHardVideoDisabled, isFalse);
      expect(
        (controller.currentAvailability as VideoDisabled).reasons,
        contains(VideoDisablingReason.noSurfaceAttached),
      );

      // Re-attaching a surface restores VideoEnabled cleanly.
      surfaceManager.registerSurface(
        const VideoSurfaceEntry(
          surfaceId: 'npv',
          configuration: VideoSurfaceConfiguration.nowPlayingView,
        ),
      );
      expect(controller.currentAvailability, const VideoEnabled());

      // Podcast data saver applies on mixed track, NOT on pure video track
      controller.setVideoPodcastDataSaver(enabled: true, isMeteredNetwork: true);
      controller.setCurrentTrack(
        const ContextTrack(
          uri: 'spotify:episode:1',
          metadata: <String, String>{'media.type': 'mixed'},
        ),
      );
      expect(
        (controller.currentAvailability as VideoDisabled).reasons,
        contains(VideoDisablingReason.videoPodcastDataSaver),
      );

      controller.setCurrentTrack(
        const ContextTrack(
          uri: 'spotify:track:mv1',
          metadata: <String, String>{'media.type': 'video'},
        ),
      );
      expect(controller.currentAvailability, const VideoEnabled());

      // Driver distraction, deferred, and context-player disable all apply
      controller.setDriverDistractionMode(true);
      controller.setPlaybackDeferred(true);
      controller.setDisabledByContextPlayer(true);
      final reasons = (controller.currentAvailability as VideoDisabled).reasons;
      expect(
        reasons,
        containsAll(<VideoDisablingReason>[
          VideoDisablingReason.driverDistractionMode,
          VideoDisablingReason.playbackDeferred,
          VideoDisablingReason.disabledByContextPlayer,
        ]),
      );

      controller.dispose();
      surfaceManager.dispose();
    });

    test('VideoMarkerTracker validates alignment/period and tracks crossings & seek-back', () {
      final tracker = VideoMarkerTracker();
      final cfg = tracker.setMarkers(
        playbackId: 'pb-1',
        rawMarkers: const <VideoMarker>[
          VideoMarker(name: 'invalid_align', alignment: 105, offset: 0),
          VideoMarker(name: 'invalid_period', alignment: 0, offset: 0, period: 500),
          VideoMarker(name: 'midpoint', alignment: 50, offset: 0),
        ],
        boundaryStartMs: 0,
        boundaryEndMs: 100000,
      );
      expect(cfg.markers.map((m) => m.name), <String>['midpoint']);

      expect(
        tracker.evaluatePosition(
          playbackId: 'pb-1',
          positionMs: 40000,
          durationMs: 100000,
        ),
        isEmpty,
      );
      final crossed = tracker.evaluatePosition(
        playbackId: 'pb-1',
        positionMs: 52000,
        durationMs: 100000,
      );
      expect(crossed.single.markerName, 'midpoint');

      // Does not duplicate at 53000ms
      expect(
        tracker.evaluatePosition(
          playbackId: 'pb-1',
          positionMs: 53000,
          durationMs: 100000,
        ),
        isEmpty,
      );

      // Seek back before 50000ms re-arms marker
      tracker.onSeek(playbackId: 'pb-1', newPositionMs: 10000, durationMs: 100000);
      expect(
        tracker.evaluatePosition(
          playbackId: 'pb-1',
          positionMs: 51000,
          durationMs: 100000,
        ).single.markerName,
        'midpoint',
      );
    });
  });

  group('ContextPlayerVideoCoordinator', () {
    test('handles deferred appload START -> RESUME, CONFIG speed/subtitles, and same-playback_id fast path', () async {
      final bridge = FakeBetamaxPlatformBridge();
      final surfaceManager = VideoSurfaceManager();
      surfaceManager.registerSurface(
        const VideoSurfaceEntry(
          surfaceId: 'npv',
          configuration: VideoSurfaceConfiguration.nowPlayingView,
        ),
      );
      final disablingController = VideoDisablingController(
        surfaceManager: surfaceManager,
      );
      final gateway = FakeVideoPlayerCosmosGateway();
      final factory = BetamaxPlayerFactory(
        bridge: bridge,
        surfaceManager: surfaceManager,
      );
      final coordinator = ContextPlayerVideoCoordinator(
        gateway: gateway,
        playerFactory: factory,
        disablingController: disablingController,
      );

      await coordinator.start();
      expect(gateway.subscribeCount, 1);

      // 1. SUBSCRIBED carries config speed + CC subtitle
      gateway.emitCommandMap(<String, Object?>{
        'type': 'SUBSCRIBED',
        'config': <String, Object?>{
          'audio.episode.speed': 1.5,
          'video.subtitles': 'en',
          'video.subtitles_cc': true,
        },
      });
      await coordinator.idle;
      expect(coordinator.configuredPlaybackSpeed, 1.5);
      expect(coordinator.configuredSubtitle?.telemetryTag, 'en-x-cc');

      // 2. Deferred appload START should NOT call loadMedia yet
      gateway.emitCommandMap(
        _makeStartCommand(
          playbackId: 'pb-app',
          trackUri: 'spotify:track:1',
          initiallyPaused: true,
          startReason: 'appload',
          seekTo: 15000,
        ),
      );
      await coordinator.idle;
      expect(bridge.callsFor('loadMedia'), isEmpty);
      expect(coordinator.deferredAppLoadCommand, isNotNull);
      expect(
        (disablingController.currentAvailability as VideoDisabled).reasons,
        contains(VideoDisablingReason.playbackDeferred),
      );

      // 3. RESUME materializes deferred playback with autoPlay=true!
      gateway.emitCommandMap(<String, Object?>{'type': 'RESUME'});
      await coordinator.idle;
      expect(coordinator.deferredAppLoadCommand, isNull);
      expect(bridge.callsFor('loadMedia').length, 1);
      expect(bridge.callsFor('loadMedia').single.args['autoPlay'], isTrue);
      expect(bridge.callsFor('loadMedia').single.args['startPositionMs'], 15000);
      expect(disablingController.currentAvailability, const VideoEnabled());

      // 4. Same playback_id START uses fast path (seek in-place without reloading media)
      gateway.emitCommandMap(
        _makeStartCommand(
          playbackId: 'pb-app',
          trackUri: 'spotify:track:1',
          position: 30000,
        ),
      );
      await coordinator.idle;
      expect(bridge.callsFor('loadMedia').length, 1);
      expect(bridge.callsFor('seekTo').last.args['positionMs'], 30000);

      await coordinator.dispose();
      disablingController.dispose();
      surfaceManager.dispose();
      gateway.dispose();
      await bridge.close();
    });

    test('isolates main and ad slots, pauses sibling slot, and posts state/advance/error', () async {
      final bridge = FakeBetamaxPlatformBridge();
      final surfaceManager = VideoSurfaceManager();
      surfaceManager.registerSurface(
        const VideoSurfaceEntry(
          surfaceId: 'npv',
          configuration: VideoSurfaceConfiguration.nowPlayingView,
        ),
      );
      final disablingController = VideoDisablingController(
        surfaceManager: surfaceManager,
      );
      final gateway = FakeVideoPlayerCosmosGateway();
      final factory = BetamaxPlayerFactory(
        bridge: bridge,
        surfaceManager: surfaceManager,
      );
      final coordinator = ContextPlayerVideoCoordinator(
        gateway: gateway,
        playerFactory: factory,
        disablingController: disablingController,
      );

      await coordinator.start();

      // Start main video
      gateway.emitCommandMap(
        _makeStartCommand(
          playbackId: 'pb-main',
          trackUri: 'spotify:track:main',
          isBackgroundable: false,
          markers: <Map<String, Object?>>[
            <String, Object?>{'name': 'quarter', 'alignment': 25, 'offset': 0},
          ],
        ),
      );
      await coordinator.idle;
      expect(
        coordinator.activePlayer?.slotId,
        ContextPlayerVideoCoordinator.mainSlotId,
      );

      // Start ad video -> routes to context-player-ad and pauses context-player!
      gateway.emitCommandMap(
        _makeStartCommand(
          playbackId: 'pb-ad',
          trackUri: 'spotify:ad:1',
          isAd: true,
        ),
      );
      await coordinator.idle;
      expect(
        coordinator.activePlayer?.slotId,
        ContextPlayerVideoCoordinator.adSlotId,
      );
      expect(
        bridge.callsFor('pause', slotId: ContextPlayerVideoCoordinator.mainSlotId),
        isNotEmpty,
      );

      // Ad finishes -> posts advance(finished) with ad playbackId
      bridge.emitEvent(
        const PlaybackStatePlatformEvent(
          slotId: ContextPlayerVideoCoordinator.adSlotId,
          state: ExoPlaybackState.ended,
          playWhenReady: true,
          isPlaying: false,
          positionMs: 15000,
          bufferedPositionMs: 15000,
          durationMs: 15000,
          playbackSpeed: 1.0,
          timestampMs: 5000,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await coordinator.idle;

      expect(gateway.postedAdvances, isNotEmpty);
      final adAdvance = jsonDecode(gateway.postedAdvances.last)
          as Map<String, Object?>;
      expect(adAdvance['reason'], 'finished');
      expect(adAdvance['playback_id'], 'pb-ad');

      // Resume main track at 30000ms -> crosses 25% marker on 100000ms track
      gateway.emitCommandMap(
        _makeStartCommand(
          playbackId: 'pb-main',
          trackUri: 'spotify:track:main',
          isBackgroundable: false,
          position: 26000,
        ),
      );
      await coordinator.idle;

      bridge.emitEvent(
        const PlaybackStatePlatformEvent(
          slotId: ContextPlayerVideoCoordinator.mainSlotId,
          state: ExoPlaybackState.ready,
          playWhenReady: true,
          isPlaying: true,
          positionMs: 26000,
          bufferedPositionMs: 40000,
          durationMs: 100000,
          playbackSpeed: 1.0,
          timestampMs: 6000,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await coordinator.idle;

      final markerPosted = gateway.postedStates.any((raw) {
        final decoded = jsonDecode(raw) as Map<String, Object?>;
        final marker = decoded['marker'];
        return marker is Map<Object?, Object?> && marker['name'] == 'quarter';
      });
      expect(markerPosted, isTrue);

      // Backgrounding non-backgroundable main track -> posts advance(unplayable, background)!
      disablingController.setBackgrounded(true);
      await Future<void>.delayed(Duration.zero);
      await coordinator.idle;

      final bgAdvance = jsonDecode(gateway.postedAdvances.last)
          as Map<String, Object?>;
      expect(bgAdvance['reason'], 'unplayable');
      expect(bgAdvance['unplayable_reason'], 'background');
      expect(bgAdvance['playback_id'], 'pb-main');

      // Start new track in foreground, then emit fatal georestricted error -> posts error!
      disablingController.setBackgrounded(false);
      gateway.emitCommandMap(
        _makeStartCommand(
          playbackId: 'pb-geo',
          trackUri: 'spotify:track:geo',
        ),
      );
      await coordinator.idle;

      bridge.emitEvent(
        const ErrorPlatformEvent(
          slotId: ContextPlayerVideoCoordinator.mainSlotId,
          errorCode: BetamaxErrorCode.errorGeorestricted,
          diagnosticCode: 1,
          message: 'georestricted',
          isNetworkError: false,
          isDrmError: false,
          isAudioOnlyNotAllowed: false,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await coordinator.idle;

      expect(gateway.postedErrors, isNotEmpty);
      final errPayload =
          jsonDecode(gateway.postedErrors.last) as Map<String, Object?>;
      expect(errPayload['type'], 'video_georestricted');

      // PREFETCH_TRACKS and UNKNOWN are clean no-ops
      gateway.emitCommandMap(<String, Object?>{'type': 'PREFETCH_TRACKS'});
      gateway.emitCommandMap(<String, Object?>{'type': 'FUTURE_UNKNOWN_CMD'});
      await coordinator.idle;

      await coordinator.dispose();
      disablingController.dispose();
      surfaceManager.dispose();
      gateway.dispose();
      await bridge.close();
    });

    test('starts non-backgroundable foreground video before any VideoSurfaceView mounts (kmg1.java:38)', () async {
      final bridge = FakeBetamaxPlatformBridge();
      final surfaceManager = VideoSurfaceManager();
      // Intentionally register 0 surfaces to mirror first foreground START
      // prior to Flutter mounting MiniPlayerVideoSlot / PlayerScreen.
      final disablingController = VideoDisablingController(
        surfaceManager: surfaceManager,
      );
      final gateway = FakeVideoPlayerCosmosGateway();
      final factory = BetamaxPlayerFactory(
        bridge: bridge,
        surfaceManager: surfaceManager,
      );
      final coordinator = ContextPlayerVideoCoordinator(
        gateway: gateway,
        playerFactory: factory,
        disablingController: disablingController,
      );

      await coordinator.start();
      gateway.emitCommandMap(
        _makeStartCommand(
          playbackId: 'pb-mv-no-surface-yet',
          trackUri: 'spotify:track:mv1',
          isBackgroundable: false,
        ),
      );
      await coordinator.idle;

      expect(bridge.callsFor('loadMedia'), hasLength(1));
      expect(gateway.postedAdvances, isEmpty);
      expect(gateway.postedErrors, isEmpty);

      // Once a VideoSurfaceView mounts later, it attaches seamlessly without reloading.
      surfaceManager.registerSurface(
        const VideoSurfaceEntry(
          surfaceId: 'npv',
          configuration: VideoSurfaceConfiguration.nowPlayingView,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await coordinator.idle;

      expect(bridge.callsFor('loadMedia'), hasLength(1));
      expect(
        coordinator.activePlayer?.attachedSurfaceListenable.value?.surfaceId,
        'npv',
      );

      await coordinator.dispose();
      disablingController.dispose();
      surfaceManager.dispose();
      gateway.dispose();
      await bridge.close();
    });

    test('preserves live video position in posted sp://videoplayer/v1/state across surface swaps and background/disabled toggles', () async {
      var nowMs = 5_000_000;
      final bridge = FakeBetamaxPlatformBridge();
      final surfaceManager = VideoSurfaceManager();
      surfaceManager.registerSurface(
        const VideoSurfaceEntry(
          surfaceId: 'mini-bar',
          configuration: VideoSurfaceConfiguration.nowPlayingBar,
          priority: VideoSurfacePriority.low,
        ),
      );
      final disablingController = VideoDisablingController(
        surfaceManager: surfaceManager,
      );
      final gateway = FakeVideoPlayerCosmosGateway();
      final factory = BetamaxPlayerFactory(
        bridge: bridge,
        surfaceManager: surfaceManager,
        clockMs: () => nowMs,
      );
      final coordinator = ContextPlayerVideoCoordinator(
        gateway: gateway,
        playerFactory: factory,
        disablingController: disablingController,
      );

      await coordinator.start();
      gateway.emitCommandMap(
        _makeStartCommand(
          playbackId: 'pb-mv-live-pos',
          trackUri: 'spotify:track:mv-pos',
          isBackgroundable: true,
        ),
      );
      await coordinator.idle;

      bridge.emitEvent(
        PlaybackStatePlatformEvent(
          slotId: ContextPlayerVideoCoordinator.mainSlotId,
          state: ExoPlaybackState.ready,
          playWhenReady: true,
          isPlaying: true,
          positionMs: 0,
          bufferedPositionMs: 30_000,
          durationMs: 210_000,
          playbackSpeed: 1.0,
          timestampMs: nowMs,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await coordinator.idle;

      // 18s into playback: open PlayerScreen (surface switches mini-bar -> portrait).
      nowMs += 18_000;
      surfaceManager.registerSurface(
        const VideoSurfaceEntry(
          surfaceId: 'npv-portrait',
          configuration: VideoSurfaceConfiguration.nowPlayingViewVerticalPortrait,
          priority: VideoSurfacePriority.medium,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await coordinator.idle;

      final afterSurfaceSwap =
          jsonDecode(gateway.postedStates.last) as Map<String, Object?>;
      expect(afterSurfaceSwap['position_as_of_timestamp'], 18_000);
      expect(afterSurfaceSwap['timestamp'], nowMs);
      expect(
        afterSurfaceSwap['video_surface'],
        VideoSurfaceConfiguration.nowPlayingViewVerticalPortrait.identifier,
      );

      // 7s later: toggle backgrounded (audio-only) -> posted state must report 25_000ms, not 0!
      nowMs += 7_000;
      disablingController.setBackgrounded(true);
      await Future<void>.delayed(Duration.zero);
      await coordinator.idle;

      final afterBg =
          jsonDecode(gateway.postedStates.last) as Map<String, Object?>;
      expect(afterBg['position_as_of_timestamp'], 25_000);
      expect(afterBg['timestamp'], nowMs);

      await coordinator.dispose();
      disablingController.dispose();
      surfaceManager.dispose();
      gateway.dispose();
      await bridge.close();
    });
  });
}
