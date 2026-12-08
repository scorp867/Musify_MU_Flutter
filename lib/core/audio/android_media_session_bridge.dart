import 'dart:async';
import 'dart:developer' as dev;
import 'dart:io';

import 'package:flutter/foundation.dart' show immutable, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:musify_mu/features/connect/application/mobius/connect_mobius_controller.dart';
import 'package:musify_mu/features/connect/domain/services/connect_output_status_policy.dart';
import 'package:musify_mu/features/player/application/queue/mobius/player_queue_mobius_controller.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_control_client.dart';
import 'package:musify_mu/features/player/data/queue/context_track_extensions.dart';
import 'package:musify_mu/features/player/domain/commands/skip_to_next_track_command.dart';
import 'package:musify_mu/features/player/domain/commands/skip_to_prev_track_command.dart';
import 'package:musify_mu/features/player/domain/commands/stop_command.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';
import 'package:musify_mu/features/player/domain/models/player_state.dart';
import 'package:musify_mu/features/player/domain/policies/spotify_track_eligibility_policy.dart';
import 'package:musify_mu/features/vault/data/services/playback_privacy_proxy.dart';
import 'package:musify_mu/features/vault/domain/policies/metadata_visibility_policy.dart';
import 'package:musify_mu/features/vault/domain/states/playback_privacy_mode.dart';

/// Callback invoked when Android `AudioFocusCoordinator` ducks or restores
/// local output volume (`AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK` / `AUDIOFOCUS_GAIN`).
typedef DuckVolumeChangedCallback = FutureOr<void> Function(
  double gain,
  bool isDucked,
);

/// Canonical transport phase mirrored to Kotlin [LocalMediaSessionManager] and
/// [MediaPlaybackService].
enum AndroidMediaTransportState {
  playing('playing'),
  paused('paused'),
  buffering('buffering'),
  stopped('stopped');

  final String wireName;

  const AndroidMediaTransportState(this.wireName);
}

@immutable
final class _MediaPlaybackPayload {
  final AndroidMediaTransportState state;
  final int positionMs;
  final int anchorPositionMs;
  final int anchorTimestampMs;
  final int durationMs;
  final double playbackSpeed;
  final bool canPlay;
  final bool canPause;
  final bool canSkipNext;
  final bool canSkipPrevious;
  final bool canSeek;
  final bool isRemoteSession;
  final bool isLocalFile;

  const _MediaPlaybackPayload({
    required this.state,
    required this.positionMs,
    required this.anchorPositionMs,
    required this.anchorTimestampMs,
    required this.durationMs,
    required this.playbackSpeed,
    required this.canPlay,
    required this.canPause,
    required this.canSkipNext,
    required this.canSkipPrevious,
    required this.canSeek,
    required this.isRemoteSession,
    required this.isLocalFile,
  });

  Map<String, Object?> toPlatformMap() => <String, Object?>{
        'playbackState': state.wireName,
        'positionMs': positionMs,
        'durationMs': durationMs,
        'playbackSpeed': playbackSpeed,
        'timestampMs': anchorTimestampMs,
        'canPlay': canPlay,
        'canPause': canPause,
        'canSkipNext': canSkipNext,
        'canSkipPrevious': canSkipPrevious,
        'canSeek': canSeek,
        'isRemoteSession': isRemoteSession,
        'isLocalFile': isLocalFile,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is _MediaPlaybackPayload &&
          other.state == state &&
          other.anchorPositionMs == anchorPositionMs &&
          other.anchorTimestampMs == anchorTimestampMs &&
          other.durationMs == durationMs &&
          other.playbackSpeed == playbackSpeed &&
          other.canPlay == canPlay &&
          other.canPause == canPause &&
          other.canSkipNext == canSkipNext &&
          other.canSkipPrevious == canSkipPrevious &&
          other.canSeek == canSeek &&
          other.isRemoteSession == isRemoteSession &&
          other.isLocalFile == isLocalFile);

  @override
  int get hashCode => Object.hash(
        state,
        anchorPositionMs,
        anchorTimestampMs,
        durationMs,
        playbackSpeed,
        canPlay,
        canPause,
        canSkipNext,
        canSkipPrevious,
        canSeek,
        isRemoteSession,
        isLocalFile,
      );
}

@immutable
final class _MediaMetadataPayload {
  final String trackId;
  final String title;
  final String artist;
  final String album;
  final int durationMs;
  final String? artworkUri;
  final String? localFilePath;
  final bool isVaultMasked;
  final bool isVaultTrack;

  const _MediaMetadataPayload({
    required this.trackId,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationMs,
    required this.artworkUri,
    required this.localFilePath,
    required this.isVaultMasked,
    required this.isVaultTrack,
  });

  static const _MediaMetadataPayload empty = _MediaMetadataPayload(
    trackId: '',
    title: '',
    artist: '',
    album: '',
    durationMs: 0,
    artworkUri: null,
    localFilePath: null,
    isVaultMasked: false,
    isVaultTrack: false,
  );

  Map<String, Object?> toPlatformMap() => <String, Object?>{
        'trackId': trackId,
        'title': title,
        'artist': artist,
        'album': album,
        'durationMs': durationMs,
        'artworkUri': artworkUri,
        'localFilePath': localFilePath,
        'isVaultMasked': isVaultMasked,
        'isVaultTrack': isVaultTrack,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is _MediaMetadataPayload &&
          other.trackId == trackId &&
          other.title == title &&
          other.artist == artist &&
          other.album == album &&
          other.durationMs == durationMs &&
          other.artworkUri == artworkUri &&
          other.localFilePath == localFilePath &&
          other.isVaultMasked == isVaultMasked &&
          other.isVaultTrack == isVaultTrack);

  @override
  int get hashCode => Object.hash(
        trackId,
        title,
        artist,
        album,
        durationMs,
        artworkUri,
        localFilePath,
        isVaultMasked,
        isVaultTrack,
      );
}

/// Coordinates Android OS `MediaPlaybackService`, `LocalMediaSessionManager`,
/// `AudioFocusCoordinator`, and `ACTION_AUDIO_BECOMING_NOISY` with Dart's
/// [PlayerQueueMobiusController], [ContextPlayerControlClient],
/// [PlaybackPrivacyProxy], and [ConnectMobiusController].
///
/// Key invariants:
/// - Never leaks real Secure Vault track metadata, paths, or artwork to lockscreen,
///   notification, Android Auto, or Bluetooth AVRCP when decoy masking is active.
/// - Yields local MediaSession/AudioFocus/ForegroundService when a remote Connect
///   device is active (preventing conflict with `SystemVolumeBridge`).
/// - Routes all OS media callbacks, AudioFocus pauses/resumes, and BecomingNoisy
///   events cleanly through [ContextPlayerControlClient].
final class AndroidMediaSessionBridge {
  static const String controlChannelName =
      'um.musify.mu/media_session_control';
  static const String eventChannelName = 'um.musify.mu/media_session_events';
  static const String maskedVaultTrackId = 'musify:vault:masked';
  static const String _vaultNomediaMarker = 'vault_media/.nomedia';

  final PlayerQueueMobiusController _queueController;
  final ContextPlayerControlClient _controlClient;
  final ConnectMobiusController? _connectController;
  final PlaybackPrivacyProxy? _privacyProxy;
  final ConnectOutputStatusPolicy _outputStatusPolicy;
  final DuckVolumeChangedCallback? _onDuckVolumeChanged;
  final MethodChannel _controlChannel;
  final EventChannel _eventChannel;
  final bool _isAndroid;
  final bool _autoRequestNotificationPermission;
  final int Function() _nowEpochMsProvider;

  StreamSubscription<QueueModel>? _queueSub;
  StreamSubscription<PlaybackPrivacyState>? _privacySub;
  StreamSubscription<ConnectState>? _connectSub;
  StreamSubscription<Object?>? _eventSub;

  Future<void> _syncChain = Future<void>.value();
  _MediaMetadataPayload? _lastPushedMetadata;
  _MediaPlaybackPayload? _lastPushedPlayback;
  bool? _lastRemoteSessionHint;
  bool _isStarted = false;
  bool _isDisposed = false;
  bool _isDucked = false;
  bool _notificationPermissionPrompted = false;

  AndroidMediaSessionBridge({
    required PlayerQueueMobiusController queueController,
    required ContextPlayerControlClient controlClient,
    ConnectMobiusController? connectController,
    PlaybackPrivacyProxy? privacyProxy,
    ConnectOutputStatusPolicy outputStatusPolicy =
        ConnectOutputStatusPolicy.instance,
    DuckVolumeChangedCallback? onDuckVolumeChanged,
    MethodChannel? controlChannel,
    EventChannel? eventChannel,
    bool? isAndroidOverride,
    bool autoRequestNotificationPermission = false,
    int Function()? nowEpochMsProvider,
  })  : _queueController = queueController,
        _controlClient = controlClient,
        _connectController = connectController,
        _privacyProxy = privacyProxy,
        _outputStatusPolicy = outputStatusPolicy,
        _onDuckVolumeChanged = onDuckVolumeChanged,
        _controlChannel = switch (controlChannel) {
          final provided? => provided,
          null => const MethodChannel(controlChannelName),
        },
        _eventChannel = switch (eventChannel) {
          final provided? => provided,
          null => const EventChannel(eventChannelName),
        },
        _isAndroid = switch (isAndroidOverride) {
          final override? => override,
          null => Platform.isAndroid,
        },
        _autoRequestNotificationPermission = autoRequestNotificationPermission,
        _nowEpochMsProvider = switch (nowEpochMsProvider) {
          final provider? => provider,
          null => _defaultNowEpochMs,
        };

  static int _defaultNowEpochMs() => DateTime.now().millisecondsSinceEpoch;

  bool get isStarted => _isStarted;

  bool get isDisposed => _isDisposed;

  bool get isDucked => _isDucked;

  @visibleForTesting
  Future<void> get pendingSync => _syncChain;

  /// Starts observing player queue, vault privacy, Connect output status, and
  /// incoming Android OS media/focus/noisy events.
  void start() {
    if (_isDisposed || _isStarted || !_isAndroid) {
      return;
    }
    _isStarted = true;

    _eventSub = _eventChannel.receiveBroadcastStream().listen(
          _onPlatformEvent,
          onError: _onEventStreamError,
        );

    _queueSub = _queueController.stream.listen(
      (_) => _scheduleSync(),
      onError: (Object error, StackTrace stackTrace) {
        dev.log(
          'AndroidMediaSessionBridge queue stream error: $error',
          name: 'AndroidMediaSessionBridge',
          error: error,
          stackTrace: stackTrace,
        );
      },
    );

    if (_privacyProxy case final proxy?) {
      _privacySub = proxy.stateStream.listen(
        (_) => _scheduleSync(),
        onError: (Object error, StackTrace stackTrace) {
          dev.log(
            'AndroidMediaSessionBridge privacy stream error: $error',
            name: 'AndroidMediaSessionBridge',
            error: error,
            stackTrace: stackTrace,
          );
        },
      );
    }

    if (_connectController case final connect?) {
      _connectSub = connect.stream.listen(
        (_) => _scheduleSync(),
        onError: (Object error, StackTrace stackTrace) {
          dev.log(
            'AndroidMediaSessionBridge connect stream error: $error',
            name: 'AndroidMediaSessionBridge',
            error: error,
            stackTrace: stackTrace,
          );
        },
      );
    }

    _scheduleSync();
  }

  /// Queries whether Android `POST_NOTIFICATIONS` permission is granted.
  Future<bool> hasNotificationPermission() async {
    if (!_isAndroid || _isDisposed) {
      return true;
    }
    try {
      final granted = await _controlChannel.invokeMethod<bool>(
        'hasNotificationPermission',
      );
      return granted ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (error, stackTrace) {
      dev.log(
        'hasNotificationPermission failed: $error',
        name: 'AndroidMediaSessionBridge',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  /// Requests Android 13+ (`POST_NOTIFICATIONS`) permission when needed.
  Future<bool> requestNotificationPermission() async {
    if (!_isAndroid || _isDisposed) {
      return true;
    }
    try {
      final granted = await _controlChannel.invokeMethod<bool>(
        'requestNotificationPermission',
      );
      return granted ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (error, stackTrace) {
      dev.log(
        'requestNotificationPermission failed: $error',
        name: 'AndroidMediaSessionBridge',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  /// Stops listeners, restores ducked volume if active, and deactivates the
  /// native Android `MediaPlaybackService` / `LocalMediaSessionManager`.
  Future<void> dispose() async {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    final wasStarted = _isStarted;
    _isStarted = false;

    final subs = <StreamSubscription<Object?>>[
      ?_queueSub,
      ?_privacySub,
      ?_connectSub,
      ?_eventSub,
    ];
    _queueSub = null;
    _privacySub = null;
    _connectSub = null;
    _eventSub = null;

    for (final sub in subs) {
      try {
        await sub.cancel();
      } catch (_) {}
    }

    if (_isDucked) {
      _isDucked = false;
      _invokeDuckCallback(1.0, false);
    }

    await _syncChain;

    if (wasStarted && _isAndroid) {
      try {
        await _controlChannel.invokeMethod<Object>('stop');
      } on MissingPluginException {
        // Channel may already be detached on engine teardown.
      } on PlatformException catch (error, stackTrace) {
        dev.log(
          'AndroidMediaSessionBridge stop failed during dispose: $error',
          name: 'AndroidMediaSessionBridge',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
  }

  void _scheduleSync() {
    if (_isDisposed || !_isStarted || !_isAndroid) {
      return;
    }
    _syncChain = _syncChain.then((_) => _performSync());
  }

  Future<void> _performSync() async {
    if (_isDisposed || !_isStarted || !_isAndroid) {
      return;
    }

    final queueModel = _queueController.model;
    final isRemote = _isRemoteOutputActive(queueModel);
    final metadataPayload = _buildMetadataPayload(queueModel);
    final playbackPayload = _buildPlaybackPayload(
      queueModel,
      isRemoteSession: isRemote,
    );

    if (_autoRequestNotificationPermission &&
        !_notificationPermissionPrompted &&
        !isRemote &&
        (playbackPayload.state == AndroidMediaTransportState.playing ||
            playbackPayload.state == AndroidMediaTransportState.buffering)) {
      _notificationPermissionPrompted = true;
      unawaited(requestNotificationPermission());
    }

    try {
      if (_lastRemoteSessionHint != isRemote) {
        _lastRemoteSessionHint = isRemote;
        await _controlChannel.invokeMethod<Object>(
          'setRemoteSessionActive',
          <String, Object?>{'active': isRemote},
        );
      }

      if (_lastPushedMetadata != metadataPayload) {
        _lastPushedMetadata = metadataPayload;
        await _controlChannel.invokeMethod<Object>(
          'updateMetadata',
          metadataPayload.toPlatformMap(),
        );
      }

      if (_lastPushedPlayback != playbackPayload) {
        _lastPushedPlayback = playbackPayload;
        await _controlChannel.invokeMethod<Object>(
          'updatePlaybackState',
          playbackPayload.toPlatformMap(),
        );
      }
    } on MissingPluginException {
      // Safe no-op in headless/detached widget trees.
    } on PlatformException catch (error, stackTrace) {
      dev.log(
        'AndroidMediaSessionBridge platform sync failed: $error',
        name: 'AndroidMediaSessionBridge',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  bool _isRemoteOutputActive(QueueModel queueModel) {
    if (queueModel.isVaultContextActive) {
      return false;
    }
    final connect = _connectController;
    if (connect == null) {
      return false;
    }
    return _outputStatusPolicy.isRemoteOutputActive(connect.currentState);
  }

  _MediaMetadataPayload _buildMetadataPayload(QueueModel queueModel) {
    final track = queueModel.nowPlaying;
    if (track == null || track.isDelimiter()) {
      return _MediaMetadataPayload.empty;
    }

    final isVaultTrack = SpotifyTrackEligibilityPolicy.isVaultTrack(track) ||
        queueModel.isVaultContextActive;
    final privacyProxy = _privacyProxy;

    final ContextTrack effectiveTrack;
    if (isVaultTrack && privacyProxy != null) {
      effectiveTrack = privacyProxy.projectTrack(track);
    } else {
      effectiveTrack = track;
    }

    final bool configForcesMask = isVaultTrack &&
        (privacyProxy == null ||
            privacyProxy.isDecoyActive ||
            privacyProxy.isExecutingLockStrategy ||
            privacyProxy.cachedConfig.metadataVisibility ==
                MetadataVisibilityPolicyEnum.maskWithPlaceholder);

    final bool isVaultMasked =
        effectiveTrack.metadata['musify_vault_masked'] == 'true' ||
            track.metadata['musify_vault_masked'] == 'true' ||
            configForcesMask;

    final int durationMs = queueModel.trackDurationMs > 0
        ? queueModel.trackDurationMs
        : effectiveTrack.duration.inMilliseconds;

    if (isVaultMasked) {
      final config = privacyProxy?.cachedConfig;
      final bool isProjectedDecoy = privacyProxy != null &&
          effectiveTrack.metadata['musify_vault_masked'] == 'true';
      final decoyTitle = _firstNonEmpty(
        isProjectedDecoy ? effectiveTrack.title : '',
        config?.decoyTitle,
        'System Audio',
      );
      final decoyArtist = _firstNonEmpty(
        isProjectedDecoy ? effectiveTrack.artist : '',
        config?.decoyArtist,
        'Media Service',
      );
      final decoyAlbum = _firstNonEmpty(
        isProjectedDecoy ? effectiveTrack.album : '',
        config?.decoyAlbum,
        'Internal Playback',
      );

      return _MediaMetadataPayload(
        trackId: maskedVaultTrackId,
        title: decoyTitle,
        artist: decoyArtist,
        album: decoyAlbum,
        durationMs: durationMs < 0 ? 0 : durationMs,
        artworkUri: null,
        localFilePath: null,
        isVaultMasked: true,
        isVaultTrack: true,
      );
    }

    final rawArtUri = effectiveTrack.imageUrl ?? effectiveTrack.thumbnailImageUrl;
    final safeArtUri = _sanitizeArtworkUri(rawArtUri);
    final safeLocalPath = _resolveSafeLocalFilePath(effectiveTrack);

    return _MediaMetadataPayload(
      trackId: effectiveTrack.uri.isNotEmpty
          ? effectiveTrack.uri
          : effectiveTrack.uid,
      title: effectiveTrack.title,
      artist: effectiveTrack.artist,
      album: effectiveTrack.album,
      durationMs: durationMs < 0 ? 0 : durationMs,
      artworkUri: safeArtUri,
      localFilePath: safeLocalPath,
      isVaultMasked: false,
      isVaultTrack: isVaultTrack,
    );
  }

  _MediaPlaybackPayload _buildPlaybackPayload(
    QueueModel queueModel, {
    required bool isRemoteSession,
  }) {
    final PlayerState? ps = queueModel.playerState;
    final track = queueModel.nowPlaying;

    final AndroidMediaTransportState transportState;
    if (track == null || track.isDelimiter() || ps == null) {
      transportState = AndroidMediaTransportState.stopped;
    } else if (ps.isPaused) {
      transportState = AndroidMediaTransportState.paused;
    } else if (ps.isBuffering) {
      transportState = AndroidMediaTransportState.buffering;
    } else if (ps.isPlaying) {
      transportState = AndroidMediaTransportState.playing;
    } else {
      transportState = AndroidMediaTransportState.stopped;
    }

    final int nowMs = _nowEpochMsProvider();
    final int durationMs = queueModel.trackDurationMs > 0
        ? queueModel.trackDurationMs
        : 0;
    final int positionMs = transportState == AndroidMediaTransportState.stopped
        ? 0
        : queueModel.positionAt(nowMs);

    final double rawSpeed = switch (ps?.playbackSpeed) {
      final s? when s.isFinite && s > 0.0 => s,
      _ => switch (ps?.options.playbackSpeed) {
          final optSpeed? when optSpeed.isFinite && optSpeed > 0.0 => optSpeed,
          _ => 1.0,
        },
    };
    final double effectiveSpeed = rawSpeed.clamp(0.25, 4.0);

    final restrictions = queueModel.restrictions ?? ps?.restrictions;
    final canPlay = restrictions?.disallowResumingReasons.isEmpty ?? true;
    final canPause = restrictions?.disallowPausingReasons.isEmpty ?? true;
    final canSkipNext = queueModel.canSkipNext;
    final canSkipPrevious = queueModel.canSkipPrevious;
    final canSeek = restrictions?.disallowSeekingReasons.isEmpty ?? true;

    final isLocalFile = (track != null &&
            SpotifyTrackEligibilityPolicy.isLocalTrack(track)) ||
        SpotifyTrackEligibilityPolicy.isLocalContext(ps);

    return _MediaPlaybackPayload(
      state: transportState,
      positionMs: positionMs < 0 ? 0 : positionMs,
      anchorPositionMs: ps?.positionAsOfTimestamp ?? 0,
      anchorTimestampMs: ps?.timestamp ?? 0,
      durationMs: durationMs,
      playbackSpeed: effectiveSpeed,
      canPlay: canPlay,
      canPause: canPause,
      canSkipNext: canSkipNext,
      canSkipPrevious: canSkipPrevious,
      canSeek: canSeek,
      isRemoteSession: isRemoteSession,
      isLocalFile: isLocalFile,
    );
  }

  void _onPlatformEvent(Object? rawEvent) {
    if (_isDisposed || !_isStarted) {
      return;
    }
    if (rawEvent is! Map<Object?, Object?>) {
      dev.log(
        'AndroidMediaSessionBridge: ignoring non-map event $rawEvent',
        name: 'AndroidMediaSessionBridge',
      );
      return;
    }
    final action = rawEvent['action'];
    if (action is! String || action.isEmpty) {
      return;
    }
    final source = switch (rawEvent['source']) {
      final String s when s.isNotEmpty => s,
      _ => 'media_session',
    };
    final systemInitiated = switch (rawEvent['systemInitiated']) {
      final bool b => b,
      _ => false,
    };

    if (action == 'duckVolume') {
      final rawGain = rawEvent['gain'];
      final rawDucked = rawEvent['isDucked'];
      if (rawGain is num && rawGain.isFinite) {
        final clampedGain = rawGain.toDouble().clamp(0.0, 1.0);
        final isDucked = rawDucked is bool ? rawDucked : clampedGain < 0.999;
        _isDucked = isDucked;
        _invokeDuckCallback(clampedGain, isDucked);
      }
      return;
    }

    if (_isRemoteOutputActive(_queueController.model) && action != 'stop') {
      return;
    }

    switch (action) {
      case 'play':
        final origin =
            source == 'audio_focus_gain' ? 'audio_focus' : source;
        unawaited(
          _runControlAction(
            action,
            () => _controlClient.resumeOrigin(
              origin,
              systemInitiated: systemInitiated,
            ),
          ),
        );
      case 'pause':
        unawaited(
          _runControlAction(
            action,
            () => _controlClient.pauseOrigin(
              source,
              systemInitiated: systemInitiated,
            ),
          ),
        );
      case 'skipToNext':
        unawaited(
          _runControlAction(
            action,
            () => _controlClient.skipToNext(SkipToNextTrackCommand.create()),
          ),
        );
      case 'skipToPrevious':
        unawaited(
          _runControlAction(
            action,
            () => _controlClient.skipToPrev(SkipToPrevTrackCommand.create()),
          ),
        );
      case 'seekTo':
        final rawPos = rawEvent['positionMs'];
        if (rawPos is int && rawPos >= 0) {
          unawaited(
            _runControlAction(
              action,
              () => _controlClient.seekToPosition(rawPos),
            ),
          );
        }
      case 'stop':
        unawaited(
          _runControlAction(
            action,
            () => _controlClient.stop(StopCommand.create()),
          ),
        );
      default:
        dev.log(
          'AndroidMediaSessionBridge: unknown platform action $action',
          name: 'AndroidMediaSessionBridge',
        );
    }
  }

  Future<void> _runControlAction(
    String actionName,
    Future<Object?> Function() invocation,
  ) async {
    try {
      await invocation();
    } catch (error, stackTrace) {
      dev.log(
        'AndroidMediaSessionBridge failed dispatching $actionName: $error',
        name: 'AndroidMediaSessionBridge',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _invokeDuckCallback(double gain, bool isDucked) {
    final cb = _onDuckVolumeChanged;
    if (cb == null) return;
    try {
      final result = cb(gain, isDucked);
      if (result is Future<void>) {
        unawaited(
          result.then(
            (_) {},
            onError: (Object error, StackTrace stackTrace) {
              dev.log(
                'AndroidMediaSessionBridge duck callback error: $error',
                name: 'AndroidMediaSessionBridge',
                error: error,
                stackTrace: stackTrace,
              );
            },
          ),
        );
      }
    } catch (error, stackTrace) {
      dev.log(
        'AndroidMediaSessionBridge duck callback threw: $error',
        name: 'AndroidMediaSessionBridge',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _onEventStreamError(Object error, StackTrace stackTrace) {
    dev.log(
      'AndroidMediaSessionBridge media_session_events error: $error',
      name: 'AndroidMediaSessionBridge',
      error: error,
      stackTrace: stackTrace,
    );
  }

  static bool _isVaultIsolatedPath(String value) {
    var current = value;
    for (var i = 0; i < 2; i++) {
      try {
        final decoded = Uri.decodeComponent(current);
        if (decoded == current) break;
        current = decoded;
      } on ArgumentError {
        break;
      }
    }
    final normalized = current
        .replaceAll(r'\', '/')
        .replaceAll(RegExp(r'/+'), '/')
        .toLowerCase();
    return normalized.contains(_vaultNomediaMarker);
  }

  static String? _sanitizeArtworkUri(String? rawUrl) {
    if (rawUrl == null) return null;
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty || _isVaultIsolatedPath(trimmed)) {
      return null;
    }
    if (trimmed.startsWith('spotify:image:')) {
      final id = trimmed.split(':').last;
      return id.isNotEmpty ? 'https://i.scdn.co/image/$id' : null;
    }
    return trimmed;
  }

  static String? _resolveSafeLocalFilePath(ContextTrack track) {
    final metaPath =
        track.metadata[ContextTrackMetadata.keyLocalFilePath]?.trim();
    if (metaPath != null &&
        metaPath.isNotEmpty &&
        !_isVaultIsolatedPath(metaPath)) {
      return metaPath;
    }
    final uri = track.uri.trim();
    if (uri.startsWith('file://') && !_isVaultIsolatedPath(uri)) {
      final parsed = Uri.tryParse(uri);
      final path = parsed?.toFilePath();
      if (path != null && path.isNotEmpty && !_isVaultIsolatedPath(path)) {
        return path;
      }
    }
    return null;
  }

  static String _firstNonEmpty(String primary, String? secondary, String fallback) {
    final p = primary.trim();
    if (p.isNotEmpty) return p;
    final s = secondary?.trim();
    if (s != null && s.isNotEmpty) return s;
    return fallback;
  }
}
