import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;

import '../../../player/domain/models/context_track.dart';
import '../../data/coordinator/models/video_player_advance_reason.dart';
import '../../data/coordinator/models/video_player_command.dart';
import '../../data/coordinator/models/video_player_error.dart';
import '../../data/coordinator/models/video_player_state.dart';
import '../../data/manifest/spotify_manifest_parser.dart';
import '../../domain/exceptions/betamax_error_code.dart';
import '../../domain/exceptions/betamax_exception.dart';
import '../../domain/models/audio_format.dart';
import '../../domain/models/play_options.dart';
import '../../domain/models/playable.dart';
import '../../domain/models/playback_source.dart';
import '../../domain/models/subtitle.dart';
import '../player/betamax_player.dart';
import '../player/betamax_player_factory.dart';
import '../player/playback_listener.dart';
import '../surface/video_surface_entry.dart';
import 'serialized_cosmos_sender.dart';
import 'stop_position_tracker.dart';
import 'video_disabling_controller.dart';
import 'video_marker_tracker.dart';
import 'video_player_cosmos_gateway.dart';

/// Error callback invoked when an incoming `sp://videoplayer/v1/commands` payload
/// fails JSON deserialization.
typedef CoordinatorCommandParseErrorCallback =
    void Function(String rawJson, Object error, StackTrace stackTrace);

/// Full ContextPlayer <-> Betamax coordinator mirroring
/// `p199p.vsg1`, `pce1`, `gtg` case 11, `lpl`, `a6a`, `bqs0`, and `b1o0`.
final class ContextPlayerVideoCoordinator {
  ContextPlayerVideoCoordinator({
    required VideoPlayerCosmosGateway gateway,
    required BetamaxPlayerFactory playerFactory,
    required VideoDisablingController disablingController,
    SpotifyManifestParser manifestParser = const SpotifyManifestParser(),
    VideoMarkerTracker? markerTracker,
    this.enableAdSlot = true,
    this.deferAppLoadPlayback = true,
    this.suppressListPlayerRoyalty = false,
    this.onCommandParseError,
    CosmosSendErrorCallback? onCosmosSendError,
  }) : _gateway = gateway,
       _playerFactory = playerFactory,
       _disablingController = disablingController,
       _manifestParser = manifestParser,
       _markerTracker = markerTracker ?? VideoMarkerTracker(),
       _cosmosSender = SerializedCosmosSender(
         gateway: gateway,
         onError: onCosmosSendError,
       ) {
    _stopPositionTracker.setOnStopPositionReached(_handleStopPositionReached);
  }

  static const String mainSlotId = 'context-player';
  static const String adSlotId = 'context-player-ad';
  static const String playbackStackName = 'betamax';

  final VideoPlayerCosmosGateway _gateway;
  final BetamaxPlayerFactory _playerFactory;
  final VideoDisablingController _disablingController;
  final SpotifyManifestParser _manifestParser;
  final VideoMarkerTracker _markerTracker;
  final SerializedCosmosSender _cosmosSender;

  final bool enableAdSlot;
  final bool deferAppLoadPlayback;
  final bool suppressListPlayerRoyalty;
  final CoordinatorCommandParseErrorCallback? onCommandParseError;

  final StopPositionTracker _stopPositionTracker = StopPositionTracker();

  StreamSubscription<String>? _commandSubscription;
  Future<void> _commandQueue = Future<void>.value();

  BetamaxPlayer? _mainPlayer;
  BetamaxPlayer? _adPlayer;

  BetamaxPlayer? _activePlayer;
  final ValueNotifier<BetamaxPlayer?> _activePlayerNotifier =
      ValueNotifier<BetamaxPlayer?>(null);
  VideoPlayerCommand? _deferredAppLoadCommand;
  String _currentSessionId = '';
  double _configuredPlaybackSpeed = 1.0;
  Subtitle? _configuredSubtitle;

  bool _isStarted = false;
  bool _isDisposed = false;

  BetamaxPlayer? get mainPlayer => _mainPlayer;
  BetamaxPlayer? get adPlayer => _adPlayer;
  BetamaxPlayer? get activePlayer => _activePlayer;
  ValueListenable<BetamaxPlayer?> get activePlayerListenable =>
      _activePlayerNotifier;
  bool get isStarted => _isStarted;
  VideoPlayerCommand? get deferredAppLoadCommand => _deferredAppLoadCommand;
  VideoMarkerTracker get markerTracker => _markerTracker;
  StopPositionTracker get stopPositionTracker => _stopPositionTracker;
  SerializedCosmosSender get cosmosSender => _cosmosSender;
  double get configuredPlaybackSpeed => _configuredPlaybackSpeed;
  Subtitle? get configuredSubtitle => _configuredSubtitle;

  /// Resolves when all currently received commands and outgoing Cosmos POSTs finish.
  Future<void> get idle async {
    await _commandQueue;
    await _cosmosSender.idle;
  }

  /// Subscribes to `sp://videoplayer/v1/commands` and begins coordinating playback.
  Future<void> start() async {
    if (_isDisposed || _isStarted) {
      return;
    }
    _isStarted = true;
    _disablingController.availabilityListenable.addListener(
      _handleAvailabilityChanged,
    );
    _disablingController.isBackgroundedListenable.addListener(
      _handleBackgroundedChanged,
    );
    _commandSubscription = _gateway.commandJsonStream.listen(_enqueueRawCommand);
    await _gateway.subscribe();
  }

  /// Dispatches a parsed [VideoPlayerCommand] directly through the serialized command queue.
  Future<void> handleCommand(VideoPlayerCommand command) {
    if (_isDisposed) {
      return Future<void>.value();
    }
    final completer = Completer<void>();
    _commandQueue = _commandQueue.then((_) async {
      if (_isDisposed) {
        if (!completer.isCompleted) {
          completer.complete();
        }
        return;
      }
      try {
        await _dispatchCommand(command);
      } finally {
        if (!completer.isCompleted) {
          completer.complete();
        }
      }
    });
    return completer.future;
  }

  /// Updates playback speed and subtitle configuration across active player
  /// slots and forwards the configuration to native C++ `ContextPlayerImpl`.
  Future<void> updateVideoConfig({
    required double playbackSpeed,
    Subtitle? subtitle,
  }) async {
    if (_isDisposed) {
      return;
    }
    _configuredPlaybackSpeed = playbackSpeed;
    _configuredSubtitle = subtitle;
    if (_mainPlayer case final main?) {
      await main.setPlaybackSpeed(playbackSpeed);
      await main.selectSubtitle(subtitle);
    }
    if (_adPlayer case final ad?) {
      await ad.setPlaybackSpeed(playbackSpeed);
      await ad.selectSubtitle(subtitle);
    }
    await _gateway.updateVideoConfig(
      playbackSpeed: playbackSpeed,
      subtitleLang: subtitle?.languageCode,
      closedCaptions: subtitle?.isClosedCaption == true,
    );
  }

  /// Forwards mixed-video and network availability policy updates to native C++.
  Future<void> updateVideoPolicy({
    required bool mixedVideoEnabled,
    required bool videoNetworkAvailable,
  }) async {
    if (_isDisposed) {
      return;
    }
    await _gateway.updateVideoPolicy(
      mixedVideoEnabled: mixedVideoEnabled,
      videoNetworkAvailable: videoNetworkAvailable,
    );
  }

  /// Stops active playback slots and resets session-scoped state during logout
  /// or account switch while preserving the Cosmos command subscription for the
  /// incoming user session.
  Future<void> resetForSessionTeardown() async {
    if (_isDisposed) {
      return;
    }
    _deferredAppLoadCommand = null;
    _disablingController.setPlaybackDeferred(false);
    _disablingController.setCurrentTrack(null);
    _disablingController.resetSurfaceTracking();
    _stopPositionTracker.reset();
    _markerTracker.clearAll();
    _currentSessionId = '';
    if (_mainPlayer case final main?) {
      await main.stop();
    }
    if (_adPlayer case final ad?) {
      await ad.stop();
    }
    _setActivePlayer(null);
  }

  void _setActivePlayer(BetamaxPlayer? player) {
    _activePlayer = player;
    if (!_isDisposed && !identical(_activePlayerNotifier.value, player)) {
      _activePlayerNotifier.value = player;
    }
  }

  Future<void> dispose() async {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    _disablingController.availabilityListenable.removeListener(
      _handleAvailabilityChanged,
    );
    _disablingController.isBackgroundedListenable.removeListener(
      _handleBackgroundedChanged,
    );
    await _commandSubscription?.cancel();
    _commandSubscription = null;
    _stopPositionTracker.dispose();
    _markerTracker.clearAll();
    _cosmosSender.dispose();

    final main = _mainPlayer;
    _mainPlayer = null;
    if (main != null) {
      await main.dispose();
    }
    final ad = _adPlayer;
    _adPlayer = null;
    if (ad != null) {
      await ad.dispose();
    }
    _activePlayer = null;
    _activePlayerNotifier.dispose();
    _deferredAppLoadCommand = null;
  }

  void _enqueueRawCommand(String rawJson) {
    if (_isDisposed) {
      return;
    }
    final VideoPlayerCommand command;
    try {
      command = VideoPlayerCommand.fromJsonString(rawJson);
    } catch (error, stackTrace) {
      onCommandParseError?.call(rawJson, error, stackTrace);
      return;
    }
    unawaited(handleCommand(command));
  }

  Future<void> _dispatchCommand(VideoPlayerCommand command) async {
    switch (command.type) {
      case VideoPlayerCommandType.subscribed:
      case VideoPlayerCommandType.config:
        await _handleConfigCommand(command);
      case VideoPlayerCommandType.start:
        await _handleStartCommand(command);
      case VideoPlayerCommandType.stop:
        await _handleStopCommand(command);
      case VideoPlayerCommandType.pause:
        await _handlePauseCommand(command);
      case VideoPlayerCommandType.resume:
        await _handleResumeCommand(command);
      case VideoPlayerCommandType.seekTo:
        await _handleSeekToCommand(command);
      case VideoPlayerCommandType.setStopPosition:
        _stopPositionTracker.setStopPosition(command.stopPositionInMs);
      case VideoPlayerCommandType.setMarkers:
        _markerTracker.setMarkersFromCommand(command);
      case VideoPlayerCommandType.prefetchTracks:
        // Intentional no-op matching gtg.java (prefetch runs via MediaPrefetch Esperanto).
        return;
      case VideoPlayerCommandType.unknown:
        return;
    }
  }

  Future<void> _handleConfigCommand(VideoPlayerCommand command) async {
    final config = command.configuration;
    final speed = config?.playbackSpeed ?? 1.0;
    _configuredPlaybackSpeed = speed;

    Subtitle? subtitle;
    if (config != null) {
      final lang = config.subtitleLanguage ?? '';
      final isCc = config.subtitleClosedCaptions ?? false;
      final combined = '$lang${isCc ? Subtitle.closedCaptionSuffix : ''}';
      if (lang.isNotEmpty) {
        subtitle = Subtitle.fromLanguageTag(combined);
      }
    }
    _configuredSubtitle = subtitle;

    final main = _mainPlayer;
    if (main != null) {
      await main.setPlaybackSpeed(speed);
      await main.selectSubtitle(subtitle);
    }
    final ad = _adPlayer;
    if (ad != null) {
      await ad.setPlaybackSpeed(speed);
      await ad.selectSubtitle(subtitle);
    }
  }

  Future<void> _handleStartCommand(VideoPlayerCommand command) async {
    _ensureSlotsInitialized();
    _stopPositionTracker.reset();

    if (command.sessionId != null) {
      _currentSessionId = command.sessionId ?? '';
    }
    if (command.configuration != null) {
      await _handleConfigCommand(command);
    }
    if (_deferredAppLoadCommand != null) {
      _deferredAppLoadCommand = null;
      _disablingController.setPlaybackDeferred(false);
    }

    final targetPlayer = _resolveTargetSlot(command);
    final siblingPlayer = _resolveSiblingSlot(targetPlayer);

    // Same-playback_id fast path (`gtg.java:228-258`).
    final incomingPlaybackId = command.playbackId;
    final activePlaybackId =
        targetPlayer.currentPlayable?.media.contextPlaybackId;
    if (incomingPlaybackId != null &&
        incomingPlaybackId.isNotEmpty &&
        incomingPlaybackId == activePlaybackId) {
      if (command.markers != null ||
          command.markerBoundaryStartInMs != null ||
          command.markerBoundaryEndInMs != null) {
        _markerTracker.setMarkersFromCommand(command);
      }
      if (command.seekToInMs >= 0) {
        await _pauseSibling(siblingPlayer);
        _setActivePlayer(targetPlayer);
        await targetPlayer.setVideoDisabled(
          _disablingController.isHardVideoDisabled,
        );
        if (!command.initiallyPaused) {
          await targetPlayer.resume();
        }
        await targetPlayer.seekTo(command.seekToInMs);
        _stopPositionTracker.onSeekTo(command.seekToInMs);
      }
      final stopPos = command.stopPositionInMs;
      if (stopPos != null) {
        _stopPositionTracker.setStopPosition(stopPos);
      }
      return;
    }

    // Deferred app-load path (`gtg.java:261-266`).
    if (deferAppLoadPlayback &&
        command.initiallyPaused &&
        command.startReason == 'appload') {
      _markerTracker.setMarkersFromCommand(command);
      _deferredAppLoadCommand = command;
      _disablingController.setPlaybackDeferred(true);
      return;
    }

    await _startNewPlayback(
      command: command,
      targetPlayer: targetPlayer,
      siblingPlayer: siblingPlayer,
      forceAutoPlay: false,
    );
  }

  Future<void> _handleStopCommand(VideoPlayerCommand command) async {
    if (_deferredAppLoadCommand != null) {
      _deferredAppLoadCommand = null;
      _disablingController.setPlaybackDeferred(false);
    }
    _stopPositionTracker.reset();

    final target = _resolveCommandSlotOrActive(command);
    if (target != null) {
      await target.stop();
    }
  }

  Future<void> _handlePauseCommand(VideoPlayerCommand command) async {
    final target = _resolveCommandSlotOrActive(command);
    if (target != null) {
      await target.pause();
    }
  }

  Future<void> _handleResumeCommand(VideoPlayerCommand command) async {
    final deferred = _deferredAppLoadCommand;
    if (deferred != null) {
      _deferredAppLoadCommand = null;
      _disablingController.setPlaybackDeferred(false);
      _ensureSlotsInitialized();
      final targetPlayer = _resolveTargetSlot(deferred);
      final siblingPlayer = _resolveSiblingSlot(targetPlayer);
      await _startNewPlayback(
        command: deferred,
        targetPlayer: targetPlayer,
        siblingPlayer: siblingPlayer,
        forceAutoPlay: true,
      );
      return;
    }

    final target = _resolveCommandSlotOrActive(command);
    if (target != null) {
      await _pauseSibling(_resolveSiblingSlot(target));
      _setActivePlayer(target);
      await target.resume();
    }
  }

  Future<void> _handleSeekToCommand(VideoPlayerCommand command) async {
    final target = _resolveCommandSlotOrActive(command);
    if (target == null) {
      return;
    }
    final positionMs = command.seekToInMs < 0 ? 0 : command.seekToInMs;
    final playbackId = target.currentPlayable?.media.contextPlaybackId;
    if (playbackId != null) {
      _markerTracker.onSeek(
        playbackId: playbackId,
        newPositionMs: positionMs,
        durationMs: target.activeSession?.durationMs,
      );
    }
    await target.seekTo(positionMs);
    _stopPositionTracker.onSeekTo(positionMs);
  }

  Future<void> _startNewPlayback({
    required VideoPlayerCommand command,
    required BetamaxPlayer targetPlayer,
    required BetamaxPlayer? siblingPlayer,
    required bool forceAutoPlay,
  }) async {
    final trackWithOrigin = command.trackWithPlayOrigin;
    final track = trackWithOrigin?.track;
    _disablingController.setCurrentTrack(track);

    if (trackWithOrigin == null || track == null) {
      await _cosmosSender.postAdvance(
        VideoPlayerAdvanceReason.unplayable(
          unplayableReason: UnplayableReason.missingManifestId,
          playbackId: command.playbackId,
        ),
      );
      return;
    }

    final resolvedUri = _manifestParser.resolveMediaSourceUri(track.metadata);
    if (resolvedUri == null || resolvedUri.isEmpty) {
      await _cosmosSender.postAdvance(
        VideoPlayerAdvanceReason.unplayable(
          unplayableReason: UnplayableReason.missingManifestId,
          playbackId: command.playbackId,
        ),
      );
      return;
    }

    await _pauseSibling(siblingPlayer);
    _setActivePlayer(targetPlayer);

    final isAdvertisement = command.isAdvertisement;
    final isAudioOnlyAllowed = _isAudioOnlyAllowed(track);
    final isRoyaltyMedia =
        !isAdvertisement &&
        !(command.isListPlayer && suppressListPlayerRoyalty);

    final playableMetadata = _buildPlayableMetadata(
      command: command,
      trackWithOrigin: trackWithOrigin,
      isRoyaltyMedia: isRoyaltyMedia,
    );

    final playable = Playable.create(
      media: PlayableMedia(
        uri: resolvedUri,
        isAudioOnlyAllowed: isAudioOnlyAllowed,
        isRoyaltyMedia: isRoyaltyMedia,
        metadata: playableMetadata,
      ),
      featureOrigin: trackWithOrigin.playOrigin.featureIdentifier.isNotEmpty
          ? trackWithOrigin.playOrigin.featureIdentifier
          : targetPlayer.slotId,
      playbackId: command.playbackId,
    );

    final isLive =
        track.metadata[ContextTrackMetadata.keyMediaLive] == 'true';
    final baseOptions = _buildPlayOptions(command: command, isLive: isLive);
    final options = forceAutoPlay ? baseOptions.unpaused() : baseOptions;

    _markerTracker.setMarkersFromCommand(command);

    await targetPlayer.setVideoDisabled(
      _disablingController.isHardVideoDisabled,
    );
    await targetPlayer.setBackgrounded(_disablingController.isBackgrounded);
    await targetPlayer.setPlaybackSpeed(_configuredPlaybackSpeed);
    await targetPlayer.selectSubtitle(_configuredSubtitle);

    await targetPlayer.play(playable, options);

    final stopPos = command.stopPositionInMs;
    if (stopPos != null) {
      _stopPositionTracker.setStopPosition(stopPos);
    }
  }

  void _ensureSlotsInitialized() {
    if (_mainPlayer == null) {
      final observer = _SlotObserver(coordinator: this, slotId: mainSlotId);
      final player = _playerFactory.createPlayer(
        featureName: mainSlotId,
        slotId: mainSlotId,
        listeners: <PlaybackListener>[observer],
      );
      observer.player = player;
      _mainPlayer = player;
    }
    if (enableAdSlot && _adPlayer == null) {
      final observer = _SlotObserver(coordinator: this, slotId: adSlotId);
      final player = _playerFactory.createPlayer(
        featureName: adSlotId,
        slotId: adSlotId,
        listeners: <PlaybackListener>[observer],
      );
      observer.player = player;
      _adPlayer = player;
    }
  }

  BetamaxPlayer _resolveTargetSlot(VideoPlayerCommand command) {
    final ad = _adPlayer;
    if (enableAdSlot && command.isAdvertisement && ad != null) {
      return ad;
    }
    final main = _mainPlayer;
    if (main == null) {
      throw StateError('Main player slot was not initialized');
    }
    return main;
  }

  BetamaxPlayer? _resolveCommandSlotOrActive(VideoPlayerCommand command) {
    if (command.trackWithPlayOrigin != null) {
      if (enableAdSlot && command.isAdvertisement && _adPlayer != null) {
        return _adPlayer;
      }
      if (_mainPlayer != null) {
        return _mainPlayer;
      }
    }
    return _activePlayer ?? _mainPlayer;
  }

  BetamaxPlayer? _resolveSiblingSlot(BetamaxPlayer target) {
    if (identical(target, _mainPlayer)) {
      return _adPlayer;
    }
    if (identical(target, _adPlayer)) {
      return _mainPlayer;
    }
    return null;
  }

  Future<void> _pauseSibling(BetamaxPlayer? sibling) async {
    if (sibling != null && sibling.activeSession != null) {
      await sibling.pause();
    }
  }

  void _handleAvailabilityChanged() {
    if (_isDisposed) {
      return;
    }
    final disabled = _disablingController.isVideoDisabled;
    final active = _activePlayer;
    if (active != null) {
      unawaited(active.setVideoDisabled(disabled));
    }
  }

  void _handleBackgroundedChanged() {
    if (_isDisposed) {
      return;
    }
    final isBackgrounded = _disablingController.isBackgrounded;
    final main = _mainPlayer;
    if (main != null) {
      unawaited(main.setBackgrounded(isBackgrounded));
    }
    final ad = _adPlayer;
    if (ad != null) {
      unawaited(ad.setBackgrounded(isBackgrounded));
    }
  }

  void _handleStopPositionReached(int stopPositionMs) {
    final active = _activePlayer;
    final playbackId = active?.currentPlayable?.media.contextPlaybackId;
    if (active != null) {
      unawaited(active.pause());
    }
    unawaited(
      _cosmosSender.postAdvance(
        VideoPlayerAdvanceReason.finished(
          playbackId: playbackId,
          stopPositionMs: stopPositionMs,
        ),
      ),
    );
  }

  void _emitStateSnapshot(
    BetamaxPlayer player, {
    required int timestampMs,
    int? positionOverrideMs,
    bool? isBufferingOverride,
    bool? isPausedOverride,
    int? formerPositionMs,
    VideoPlayerMarkerState? marker,
  }) {
    if (_isDisposed || !identical(player, _activePlayer)) {
      return;
    }
    final session = player.activeSession;
    if (session == null) {
      return;
    }
    final positionMs = positionOverrideMs ?? session.positionAt(timestampMs);
    final isBuffering = isBufferingOverride ?? session.isBuffering;
    final isPaused = isPausedOverride ?? session.isPaused;
    final playbackId = session.playable.media.contextPlaybackId;

    final state = VideoPlayerState(
      timestamp: timestampMs,
      playbackId: playbackId,
      positionAsOfTimestamp: positionMs,
      duration: session.durationMs,
      isBuffering: isBuffering,
      playbackSpeed: session.playbackSpeed,
      isPaused: isPaused,
      audioBitrate: session.audioFormat?.bitrate,
      availableAudioBitrates: session.audioFormat?.availableBitrates,
      marker: marker,
      videoSurface: session.attachedSurface?.configuration.identifier,
      streamingType: session.playbackSource == PlaybackSource.unknown
          ? null
          : session.playbackSource.wireValue,
      playbackStack: playbackStackName,
      sessionId: _currentSessionId,
      isVideoOn: !session.isVideoDisabled,
      isBackground: session.isBackgrounded,
      formerPosition: formerPositionMs,
    );

    unawaited(_cosmosSender.postState(state));

    if (marker == null && playbackId != null && playbackId.isNotEmpty) {
      final crossings = _markerTracker.evaluatePosition(
        playbackId: playbackId,
        positionMs: positionMs,
        durationMs: session.durationMs,
      );
      for (final crossing in crossings) {
        final markerState = state.copyWith(
          marker: VideoPlayerMarkerState(name: crossing.markerName),
        );
        unawaited(_cosmosSender.postState(markerState));
      }
    }
  }

  void _handleSlotFinished(
    BetamaxPlayer player, {
    required PlaybackEndReason reason,
    required int positionMs,
    required int timestampMs,
  }) {
    if (_isDisposed || !identical(player, _activePlayer)) {
      return;
    }
    _stopPositionTracker.reset();
    if (reason == PlaybackEndReason.playedToEnd) {
      final playbackId = player.currentPlayable?.media.contextPlaybackId;
      unawaited(
        _cosmosSender.postAdvance(
          VideoPlayerAdvanceReason.finished(playbackId: playbackId),
        ),
      );
    }
  }

  void _handleSlotFatalError(
    BetamaxPlayer player, {
    required BetamaxPlaybackException error,
    required int positionMs,
    required int timestampMs,
  }) {
    if (_isDisposed || !identical(player, _activePlayer)) {
      return;
    }
    _stopPositionTracker.reset();
    final playable = player.currentPlayable;
    if (playable == null) {
      return;
    }
    if (error.errorCode == BetamaxErrorCode.errorAudioOnlyNotAllowed) {
      unawaited(
        _cosmosSender.postAdvance(
          VideoPlayerAdvanceReason.unplayable(
            unplayableReason: UnplayableReason.appInBackground,
            playbackId: playable.media.contextPlaybackId,
          ),
        ),
      );
      return;
    }
    final wireError = VideoPlayerErrorMapper.fromException(error, playable);
    unawaited(_cosmosSender.postError(wireError));
  }

  static bool _isAudioOnlyAllowed(ContextTrack track) {
    final backgroundable =
        track.metadata[ContextTrackMetadata.keyIsBackgroundable];
    if (backgroundable == 'true') {
      return true;
    }
    if (backgroundable == 'false') {
      return false;
    }
    return track.metadata[ContextTrackMetadata.keyMediaType] ==
        ContextTrackMediaType.mixed;
  }

  static Map<String, String> _buildPlayableMetadata({
    required VideoPlayerCommand command,
    required TrackWithPlayOrigin trackWithOrigin,
    required bool isRoyaltyMedia,
  }) {
    final map = Map<String, String>.from(trackWithOrigin.track.metadata);
    final playbackId = trackWithOrigin.playbackId;
    if (playbackId != null && playbackId.isNotEmpty) {
      map['playback_id'] = playbackId;
    }
    map['endvideo_track_uri'] = trackWithOrigin.track.uri;
    final contextUri = trackWithOrigin.contextUri;
    if (contextUri != null && contextUri.isNotEmpty) {
      map['endvideo_context_uri'] = contextUri;
    }
    if (trackWithOrigin.playOrigin.featureIdentifier.isNotEmpty) {
      map['feature_tracking_id'] = trackWithOrigin.playOrigin.featureIdentifier;
    }
    map['metadata_keys.internal.is_royalty_media'] = isRoyaltyMedia.toString();
    map['orchestration_stack'] = playbackStackName;
    if (command.sessionId case final sessionId?) {
      map['session_id'] = sessionId;
    }
    return map;
  }

  static PlayOptions _buildPlayOptions({
    required VideoPlayerCommand command,
    required bool isLive,
  }) {
    final autoPlay = !command.initiallyPaused;
    final rawStartMs = command.seekToInMs < 0 ? 0 : command.seekToInMs;
    final int startPositionMs;
    final int? endPositionMs;
    if (isLive && command.automaticallySyncToLiveHead) {
      startPositionMs = 0;
      endPositionMs = null;
    } else {
      startPositionMs = rawStartMs;
      endPositionMs = command.endPositionInMs;
    }

    final repeatTrack = command.playerOptions?.repeatingTrack ?? false;
    return PlayOptions(
      startPositionMs: startPositionMs,
      endPositionMs: endPositionMs,
      autoPlay: autoPlay,
      keepScreenOn: true,
      repeatMode: repeatTrack ? BetamaxRepeatMode.one : BetamaxRepeatMode.off,
      timeMeasurementBuilderSnapshot: command.timeMeasurementBuilderSnapshot,
      enableLiveResume: command.automaticallySyncToLiveHead,
    );
  }
}

final class _SlotObserver extends PlaybackListener {
  _SlotObserver({required this.coordinator, required this.slotId});

  final ContextPlayerVideoCoordinator coordinator;
  final String slotId;
  BetamaxPlayer? player;

  @override
  void onPlaybackStarted({required int positionMs, required int timestampMs}) {
    final p = player;
    if (p == null) {
      return;
    }
    coordinator._stopPositionTracker.updatePlaybackState(
      positionMs: positionMs,
      isPlaying: true,
      playbackSpeed: p.playbackSpeed,
    );
    coordinator._emitStateSnapshot(
      p,
      timestampMs: timestampMs,
      positionOverrideMs: positionMs,
      isBufferingOverride: false,
      isPausedOverride: false,
    );
  }

  @override
  void onPlaying({required int positionMs, required int timestampMs}) {
    final p = player;
    if (p == null) {
      return;
    }
    coordinator._stopPositionTracker.updatePlaybackState(
      positionMs: positionMs,
      isPlaying: true,
      playbackSpeed: p.playbackSpeed,
    );
    coordinator._emitStateSnapshot(
      p,
      timestampMs: timestampMs,
      positionOverrideMs: positionMs,
      isBufferingOverride: false,
      isPausedOverride: false,
    );
  }

  @override
  void onPaused({required int positionMs, required int timestampMs}) {
    final p = player;
    if (p == null) {
      return;
    }
    coordinator._stopPositionTracker.updatePlaybackState(
      positionMs: positionMs,
      isPlaying: false,
      playbackSpeed: p.playbackSpeed,
    );
    coordinator._emitStateSnapshot(
      p,
      timestampMs: timestampMs,
      positionOverrideMs: positionMs,
      isBufferingOverride: false,
      isPausedOverride: true,
    );
  }

  @override
  void onBuffering({required int positionMs, required int timestampMs}) {
    final p = player;
    if (p == null) {
      return;
    }
    coordinator._stopPositionTracker.updatePlaybackState(
      positionMs: positionMs,
      isPlaying: false,
      playbackSpeed: p.playbackSpeed,
    );
    coordinator._emitStateSnapshot(
      p,
      timestampMs: timestampMs,
      positionOverrideMs: positionMs,
      isBufferingOverride: true,
    );
  }

  @override
  void onSeekCompleted({
    required int fromPositionMs,
    required int toPositionMs,
    required int timestampMs,
  }) {
    final p = player;
    if (p == null) {
      return;
    }
    coordinator._emitStateSnapshot(
      p,
      timestampMs: timestampMs,
      positionOverrideMs: toPositionMs,
      formerPositionMs: fromPositionMs,
    );
  }

  @override
  void onPositionDiscontinuity({
    required int formerPositionMs,
    required int newPositionMs,
    required int reason,
    required int timestampMs,
  }) {
    final p = player;
    if (p == null) {
      return;
    }
    coordinator._emitStateSnapshot(
      p,
      timestampMs: timestampMs,
      positionOverrideMs: newPositionMs,
      formerPositionMs: formerPositionMs,
    );
  }

  @override
  void onPlaybackSpeedChanged({
    required double speed,
    required int positionMs,
    required int timestampMs,
  }) {
    final p = player;
    if (p == null) {
      return;
    }
    coordinator._stopPositionTracker.updatePlaybackState(
      positionMs: positionMs,
      isPlaying: p.activeSession?.isPlaying ?? false,
      playbackSpeed: speed,
    );
    coordinator._emitStateSnapshot(
      p,
      timestampMs: timestampMs,
      positionOverrideMs: positionMs,
    );
  }

  @override
  void onAudioFormatChanged({
    required AudioFormat format,
    required int positionMs,
    required int timestampMs,
  }) {
    final p = player;
    if (p == null) {
      return;
    }
    coordinator._emitStateSnapshot(
      p,
      timestampMs: timestampMs,
      positionOverrideMs: positionMs,
    );
  }

  @override
  void onSurfaceChanged({
    required VideoSurfaceEntry? surface,
    required int positionMs,
    required int timestampMs,
  }) {
    final p = player;
    if (p == null) {
      return;
    }
    coordinator._emitStateSnapshot(
      p,
      timestampMs: timestampMs,
      positionOverrideMs: positionMs,
    );
  }

  @override
  void onVideoDisabledChanged({
    required bool isVideoDisabled,
    required int timestampMs,
  }) {
    final p = player;
    if (p == null) {
      return;
    }
    coordinator._emitStateSnapshot(p, timestampMs: timestampMs);
  }

  @override
  void onBackgroundStateChanged({
    required bool isBackgrounded,
    required int timestampMs,
  }) {
    final p = player;
    if (p == null) {
      return;
    }
    coordinator._emitStateSnapshot(p, timestampMs: timestampMs);
  }

  @override
  void onFatalError({
    required BetamaxPlaybackException error,
    required int positionMs,
    required int timestampMs,
  }) {
    final p = player;
    if (p == null) {
      return;
    }
    coordinator._handleSlotFatalError(
      p,
      error: error,
      positionMs: positionMs,
      timestampMs: timestampMs,
    );
  }

  @override
  void onSessionFinished({
    required PlaybackEndReason reason,
    required int positionMs,
    required int timestampMs,
  }) {
    final p = player;
    if (p == null) {
      return;
    }
    coordinator._handleSlotFinished(
      p,
      reason: reason,
      positionMs: positionMs,
      timestampMs: timestampMs,
    );
  }
}
