import 'dart:async';
import 'dart:developer' as dev;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:musify_mu/app/di/injection.dart';
import 'package:musify_mu/app/di/mode_persistence.dart';
import 'package:musify_mu/app/routes/vault_routes.dart';
import 'package:musify_mu/app/theme/app_theme.dart';
import 'package:musify_mu/core/audio/android_media_session_bridge.dart';
import 'package:musify_mu/core/audio/native_playback_session_bridge.dart';
import 'package:musify_mu/core/color/color_extraction_service.dart';
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool.dart';
import 'package:musify_mu/core/network/status/bloc/network_status_bloc.dart';
import 'package:musify_mu/core/offline/application/offline_availability_cubit.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';
import 'package:musify_mu/core/offline/domain/services/offline_download_manager.dart';
import 'package:musify_mu/core/ubi/data/lifecycle/page_instance_id_holder.dart';
import 'package:musify_mu/core/ubi/domain/logging/ubi_logger.dart';
import 'package:musify_mu/core/ui/scroll/app_scroll_behavior.dart';
import 'package:musify_mu/features/auth/application/auth_bloc.dart';
import 'package:musify_mu/features/betamax/betamax.dart';
import 'package:musify_mu/features/browse/application/browse_bloc.dart';
import 'package:musify_mu/features/canvas/canvas.dart';
import 'package:musify_mu/features/connect/application/lifecycle/connect_session_coordinator.dart';
import 'package:musify_mu/features/connect/application/mobius/connect_mobius_controller.dart';
import 'package:musify_mu/features/connect/domain/interfaces/audio_route_port.dart';
import 'package:musify_mu/features/connect/domain/interfaces/device_environment_port.dart';
import 'package:musify_mu/features/connect/domain/services/connect_output_status_policy.dart';
import 'package:musify_mu/features/home_feed/application/home_feed_bloc.dart';
import 'package:musify_mu/features/library/application/library_bloc.dart';
import 'package:musify_mu/features/local_music/presentation/bloc/local_music_bloc.dart';
import 'package:musify_mu/features/musicvideos/musicvideos.dart';
import 'package:musify_mu/features/player/application/queue/player_queue_bloc.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_control_client.dart';
import 'package:musify_mu/features/player/data/logging/player_logging_params_factory.dart';
import 'package:musify_mu/features/player/domain/commands/pause_command.dart';
import 'package:musify_mu/features/player/domain/commands/resume_command.dart';
import 'package:musify_mu/features/player/domain/models/now_playing_view_model.dart';
import 'package:musify_mu/features/player/domain/repositories/lyrics_repository.dart';
import 'package:musify_mu/features/player/domain/repositories/scrollsita_repository.dart';
import 'package:musify_mu/features/settings/domain/repositories/audio_quality_repository.dart';
import 'package:musify_mu/features/settings/domain/repositories/playback_settings_repository.dart';
import 'package:musify_mu/features/shell/presentation/hidden_drawer_scaffold.dart';
import 'package:musify_mu/features/vault/application/coordinator/vault_coordinator.dart';
import 'package:musify_mu/features/vault/application/gesture/gesture_engine_cubit.dart';
import 'package:musify_mu/features/vault/application/pin_pad/pin_pad_cubit.dart';
import 'package:musify_mu/features/vault/application/screen_privacy/screen_privacy_cubit.dart';
import 'package:musify_mu/features/vault/application/session/vault_session_bloc.dart';
import 'package:musify_mu/features/vault/application/settings/settings_mutation_cubit.dart';
import 'package:musify_mu/features/vault/data/services/playback_privacy_proxy.dart';
import 'package:musify_mu/features/vault/data/services/vault_audio_playback_service.dart';
import 'package:musify_mu/features/vault/domain/interfaces/i_monotonic_clock.dart';
import 'package:musify_mu/features/vault/domain/interfaces/i_vault_auth_service.dart';
import 'package:musify_mu/features/vault/domain/interfaces/i_vault_storage_repository.dart';
import 'package:musify_mu/features/vault/domain/usecases/purge_vault_data_use_case.dart';
import 'package:musify_mu/features/vault/domain/usecases/rotate_pin_use_case.dart';
import 'package:musify_mu/features/vault/domain/usecases/unlock_vault_use_case.dart';

/// Root application composition root wiring Vault, Player Queue, Betamax video
/// coordinator, Canvas, Music Videos switching, PiP overlay, Now Playing
/// repositories (`ScrollSitaRepository`, `LyricsRepository`), and auth-gated
/// Spotify Connect (`ConnectSessionCoordinator` / `p199p/yrq.java` / `p199p/C2406w.java`).
class MusifyApp extends StatefulWidget {
  final AuthBloc Function() createAuthBloc;
  final LocalMusicBloc Function()? createLocalMusicBloc;
  final ConnectMobiusController? connectController;
  final ConnectSessionCoordinator? connectSessionCoordinator;
  final ConnectOutputStatusPolicy? connectOutputStatusPolicy;
  final DeviceEnvironmentPort? deviceEnvironmentPort;
  final AudioRoutePort? audioRoutePort;
  final ScrollSitaRepository? scrollSitaRepository;
  final LyricsRepository? lyricsRepository;
  final ContextPlayerVideoCoordinator? videoCoordinator;
  final VideoSurfaceManager? videoSurfaceManager;
  final VideoDisablingController? videoDisablingController;
  final BetamaxPipBridge? pipBridge;
  final BetamaxPipStateController? pipStateController;
  final BetamaxOrientationBridge? orientationBridge;
  final CanvasPlaybackController? canvasPlaybackController;
  final VideoSwitchController? videoSwitchController;
  final AndroidMediaSessionBridge? androidMediaSessionBridge;

  const MusifyApp({
    super.key,
    required this.createAuthBloc,
    this.createLocalMusicBloc,
    this.connectController,
    this.connectSessionCoordinator,
    this.connectOutputStatusPolicy,
    this.deviceEnvironmentPort,
    this.audioRoutePort,
    this.scrollSitaRepository,
    this.lyricsRepository,
    this.videoCoordinator,
    this.videoSurfaceManager,
    this.videoDisablingController,
    this.pipBridge,
    this.pipStateController,
    this.orientationBridge,
    this.canvasPlaybackController,
    this.videoSwitchController,
    this.androidMediaSessionBridge,
  });

  @override
  State<MusifyApp> createState() => _MusifyAppState();
}

class _MusifyAppState extends State<MusifyApp> with WidgetsBindingObserver {
  AuthBloc? _authBloc;
  ConnectSessionCoordinator? _connectSessionCoordinator;
  VaultCoordinator? _vaultCoordinator;
  PlayerQueueBloc? _boundQueueBloc;
  ConnectMobiusController? _boundConnectController;
  ContextPlayerVideoCoordinator? _videoCoordinator;
  VideoSurfaceManager? _videoSurfaceManager;
  VideoDisablingController? _videoDisablingController;
  BetamaxPipBridge? _pipBridge;
  BetamaxPipStateController? _pipStateController;
  BetamaxOrientationBridge? _orientationBridge;
  CanvasPlaybackController? _canvasPlaybackController;
  VideoSwitchController? _videoSwitchController;
  AndroidMediaSessionBridge? _mediaSessionBridge;
  BetamaxPlayer? _boundActiveVideoPlayer;
  StreamSubscription<PipRemoteAction>? _pipRemoteActionSub;
  BetamaxPipParams? _lastPipParams;
  AppLifecycleState _lastLifecycleState = AppLifecycleState.resumed;

  final GlobalKey _materialAppKey = GlobalKey();
  final ValueNotifier<ConnectMobiusController?> _connectControllerNotifier =
      ValueNotifier<ConnectMobiusController?>(null);
  final List<NavigatorObserver> _navigatorObservers = <NavigatorObserver>[];
  StreamSubscription<VaultNavigationTarget>? _navSubscription;
  final GlobalKey<NavigatorState> _rootNavigatorKey =
      GlobalKey<NavigatorState>();

  ConnectMobiusController? _resolveConnectController() {
    if (widget.connectController case final external?) {
      return external;
    }
    if (!getIt.isRegistered<ConnectMobiusController>()) {
      return null;
    }
    return getIt<ConnectMobiusController>();
  }

  ConnectSessionCoordinator? _resolveConnectSessionCoordinator() {
    if (widget.connectSessionCoordinator case final external?) {
      return external;
    }
    if (!getIt.isRegistered<ConnectSessionCoordinator>()) {
      return null;
    }
    return getIt<ConnectSessionCoordinator>();
  }

  ConnectOutputStatusPolicy _resolveConnectOutputStatusPolicy() {
    if (widget.connectOutputStatusPolicy case final external?) {
      return external;
    }
    if (getIt.isRegistered<ConnectOutputStatusPolicy>()) {
      return getIt<ConnectOutputStatusPolicy>();
    }
    return ConnectOutputStatusPolicy.instance;
  }

  DeviceEnvironmentPort? _resolveDeviceEnvironmentPort() {
    if (widget.deviceEnvironmentPort case final external?) {
      return external;
    }
    if (getIt.isRegistered<DeviceEnvironmentPort>()) {
      return getIt<DeviceEnvironmentPort>();
    }
    return null;
  }

  AudioRoutePort? _resolveAudioRoutePort() {
    if (widget.audioRoutePort case final external?) {
      return external;
    }
    if (getIt.isRegistered<AudioRoutePort>()) {
      return getIt<AudioRoutePort>();
    }
    return null;
  }

  ScrollSitaRepository? _resolveScrollSitaRepository() {
    if (widget.scrollSitaRepository case final external?) {
      return external;
    }
    if (getIt.isRegistered<ScrollSitaRepository>()) {
      return getIt<ScrollSitaRepository>();
    }
    return null;
  }

  LyricsRepository? _resolveLyricsRepository() {
    if (widget.lyricsRepository case final external?) {
      return external;
    }
    if (getIt.isRegistered<LyricsRepository>()) {
      return getIt<LyricsRepository>();
    }
    return null;
  }

  ContextPlayerVideoCoordinator? _resolveVideoCoordinator() {
    if (widget.videoCoordinator case final external?) {
      return external;
    }
    if (getIt.isRegistered<ContextPlayerVideoCoordinator>()) {
      return getIt<ContextPlayerVideoCoordinator>();
    }
    return null;
  }

  VideoSurfaceManager? _resolveVideoSurfaceManager() {
    if (widget.videoSurfaceManager case final external?) {
      return external;
    }
    if (getIt.isRegistered<VideoSurfaceManager>()) {
      return getIt<VideoSurfaceManager>();
    }
    return null;
  }

  VideoDisablingController? _resolveVideoDisablingController() {
    if (widget.videoDisablingController case final external?) {
      return external;
    }
    if (getIt.isRegistered<VideoDisablingController>()) {
      return getIt<VideoDisablingController>();
    }
    return null;
  }

  BetamaxPipBridge? _resolvePipBridge() {
    if (widget.pipBridge case final external?) {
      return external;
    }
    if (getIt.isRegistered<BetamaxPipBridge>()) {
      return getIt<BetamaxPipBridge>();
    }
    return null;
  }

  BetamaxPipStateController? _resolvePipStateController() {
    if (widget.pipStateController case final external?) {
      return external;
    }
    if (getIt.isRegistered<BetamaxPipStateController>()) {
      return getIt<BetamaxPipStateController>();
    }
    return null;
  }

  BetamaxOrientationBridge? _resolveOrientationBridge() {
    if (widget.orientationBridge case final external?) {
      return external;
    }
    if (getIt.isRegistered<BetamaxOrientationBridge>()) {
      return getIt<BetamaxOrientationBridge>();
    }
    return null;
  }

  CanvasPlaybackController? _resolveCanvasPlaybackController() {
    if (widget.canvasPlaybackController case final external?) {
      return external;
    }
    if (getIt.isRegistered<CanvasPlaybackController>()) {
      return getIt<CanvasPlaybackController>();
    }
    return null;
  }

  VideoSwitchController? _resolveVideoSwitchController() {
    if (widget.videoSwitchController case final external?) {
      return external;
    }
    if (getIt.isRegistered<VideoSwitchController>()) {
      return getIt<VideoSwitchController>();
    }
    return null;
  }

  AndroidMediaSessionBridge? _resolveMediaSessionBridge() {
    if (widget.androidMediaSessionBridge case final external?) {
      return external;
    }
    if (getIt.isRegistered<AndroidMediaSessionBridge>()) {
      return getIt<AndroidMediaSessionBridge>();
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    final authBloc = widget.createAuthBloc();
    _authBloc = authBloc;

    final initialConnectController = _resolveConnectController();
    if (!identical(_connectControllerNotifier.value, initialConnectController)) {
      _connectControllerNotifier.value = initialConnectController;
    }
    _bindConnectControllerListener(initialConnectController);

    // Bind auth-gated Connect lifecycle coordinator instead of starting
    // native Connect prematurely before authentication succeeds.
    final coordinator = _resolveConnectSessionCoordinator();
    if (coordinator != null) {
      _connectSessionCoordinator = coordinator;
      coordinator.bindAuthBloc(authBloc);
    }

    if (getIt.isRegistered<VaultRouteObserver>()) {
      _navigatorObservers.add(getIt<VaultRouteObserver>());
    } else if (getIt.isRegistered<ScreenPrivacyCubit>()) {
      _navigatorObservers.add(
        VaultRouteObserver(privacyCubit: getIt<ScreenPrivacyCubit>()),
      );
    }

    if (getIt.isRegistered<VaultCoordinator>()) {
      final vaultCoordinator = getIt<VaultCoordinator>()..initialize();
      _vaultCoordinator = vaultCoordinator;
      _navSubscription =
          vaultCoordinator.navigationStream.listen(_handleVaultNavigation);
    }
    if (getIt.isRegistered<GestureEngineCubit>()) {
      getIt<GestureEngineCubit>().initialize();
    }
    if (getIt.isRegistered<PlaybackPrivacyProxy>()) {
      getIt<PlaybackPrivacyProxy>().initialize();
    }
    if (getIt.isRegistered<SettingsMutationCubit>()) {
      getIt<SettingsMutationCubit>().initialize();
    }
    if (getIt.isRegistered<VaultSessionBloc>()) {
      getIt<VaultSessionBloc>().add(const VaultInitializeRequested());
    }

    _bindVideoSubsystems();
    _bindMediaSessionBridge();
  }

  void _bindMediaSessionBridge() {
    final nextBridge = _resolveMediaSessionBridge();
    _mediaSessionBridge = nextBridge;
    if (nextBridge != null && !nextBridge.isStarted && !nextBridge.isDisposed) {
      nextBridge.start();
    }
  }

  void _bindVideoSubsystems() {
    _videoSurfaceManager = _resolveVideoSurfaceManager();
    _videoDisablingController = _resolveVideoDisablingController();
    _pipBridge = _resolvePipBridge();
    _orientationBridge = _resolveOrientationBridge();
    _canvasPlaybackController = _resolveCanvasPlaybackController();
    _videoSwitchController = _resolveVideoSwitchController();

    final nextCoordinator = _resolveVideoCoordinator();
    if (!identical(_videoCoordinator, nextCoordinator)) {
      _videoCoordinator?.activePlayerListenable.removeListener(
        _onActiveVideoPlayerChanged,
      );
      _videoCoordinator = nextCoordinator;
      if (nextCoordinator != null) {
        nextCoordinator.activePlayerListenable.addListener(
          _onActiveVideoPlayerChanged,
        );
        if (!nextCoordinator.isStarted) {
          unawaited(nextCoordinator.start());
        }
      }
      _rebindActiveVideoPlayer(nextCoordinator?.activePlayer);
    }

    final nextPipController = _resolvePipStateController();
    if (!identical(_pipStateController, nextPipController)) {
      _pipStateController?.isInPipListenable.removeListener(_onPipModeChanged);
      final existingSub = _pipRemoteActionSub;
      _pipRemoteActionSub = null;
      if (existingSub != null) {
        unawaited(existingSub.cancel());
      }
      _pipStateController = nextPipController;
      if (nextPipController != null) {
        nextPipController.isInPipListenable.addListener(_onPipModeChanged);
        _pipRemoteActionSub = nextPipController.remoteActionStream.listen(
          _handlePipRemoteAction,
        );
      }
    }

    final nextQueueBloc = getIt.isRegistered<PlayerQueueBloc>()
        ? getIt<PlayerQueueBloc>()
        : null;
    if (!identical(_boundQueueBloc, nextQueueBloc)) {
      _boundQueueBloc?.removeListener(_onQueueStateChanged);
      _boundQueueBloc = nextQueueBloc;
      nextQueueBloc?.addListener(_onQueueStateChanged);
    }

    _syncActiveTrackAndPipState();
  }

  void _bindConnectControllerListener(ConnectMobiusController? controller) {
    if (identical(_boundConnectController, controller)) {
      return;
    }
    _boundConnectController?.removeListener(_onConnectStateChanged);
    _boundConnectController = controller;
    controller?.addListener(_onConnectStateChanged);
  }

  void _rebindActiveVideoPlayer(BetamaxPlayer? player) {
    if (identical(_boundActiveVideoPlayer, player)) {
      return;
    }
    _boundActiveVideoPlayer?.videoSizeListenable.removeListener(
      _onActiveVideoSizeChanged,
    );
    _boundActiveVideoPlayer = player;
    player?.videoSizeListenable.addListener(_onActiveVideoSizeChanged);
  }

  void _onQueueStateChanged() {
    _syncActiveTrackAndPipState();
  }

  void _onConnectStateChanged() {
    _syncPipParams();
  }

  void _onActiveVideoPlayerChanged() {
    _rebindActiveVideoPlayer(_videoCoordinator?.activePlayer);
    _syncPipParams();
  }

  void _onActiveVideoSizeChanged() {
    _syncPipParams();
  }

  void _onPipModeChanged() {
    final isInPip = _pipStateController?.isInPip == true;
    final isBackgrounded = !isInPip &&
        (_lastLifecycleState == AppLifecycleState.paused ||
            _lastLifecycleState == AppLifecycleState.hidden ||
            _lastLifecycleState == AppLifecycleState.detached);
    _videoDisablingController?.setAppBackgrounded(isBackgrounded);
  }

  void _syncActiveTrackAndPipState() {
    final queueState = _boundQueueBloc?.state;
    _videoDisablingController?.setCurrentTrack(queueState?.nowPlaying);
    _syncPipParams();
  }

  void _syncPipParams() {
    final bridge = _pipBridge;
    if (bridge == null) {
      return;
    }

    final queueState = _boundQueueBloc?.state;
    final vm = NowPlayingViewModel.fromPlayerQueueState(queueState);
    final connectCtrl = _connectControllerNotifier.value;
    final isRemoteOutputActive = connectCtrl != null &&
        _resolveConnectOutputStatusPolicy().isRemoteOutputActive(
          connectCtrl.currentState,
        );
    final activePlayer = _videoCoordinator?.activePlayer;

    final pipEnabled = vm.isVideoFirstMode &&
        !vm.isVaultMasked &&
        !vm.pipDisallowed &&
        !isRemoteOutputActive &&
        activePlayer != null;
    final autoEnterEnabled = pipEnabled && vm.isPlaying;
    final allowSeeking = !vm.isAdvertisement && vm.canSeek;
    final (int ratioNum, int ratioDen) = _resolvePipAspectRatio(
      activePlayer?.videoSizeListenable.value,
    );

    final nextParams = BetamaxPipParams(
      enabled: pipEnabled,
      autoEnterEnabled: autoEnterEnabled,
      isPlaying: vm.isPlaying,
      allowSeeking: allowSeeking,
      aspectRatioNumerator: ratioNum,
      aspectRatioDenominator: ratioDen,
    );
    if (_lastPipParams == nextParams) {
      return;
    }
    _lastPipParams = nextParams;
    unawaited(_dispatchPipParamsUpdate(bridge, nextParams));
  }

  Future<void> _dispatchPipParamsUpdate(
    BetamaxPipBridge bridge,
    BetamaxPipParams params,
  ) async {
    try {
      await bridge.updateParams(params);
    } on MissingPluginException catch (error) {
      dev.log(
        'MusifyApp: PiP channel unavailable on this platform: $error',
        name: 'BetamaxPiP',
      );
    } on PlatformException catch (error, stackTrace) {
      dev.log(
        'MusifyApp: PiP updateParams failed: $error',
        name: 'BetamaxPiP',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  static (int, int) _resolvePipAspectRatio(Size? videoSize) {
    if (videoSize == null ||
        !videoSize.width.isFinite ||
        !videoSize.height.isFinite ||
        videoSize.width <= 0.0 ||
        videoSize.height <= 0.0) {
      return (16, 9);
    }
    final ratio = videoSize.width / videoSize.height;
    // Android PictureInPictureParams restricts aspect ratio to [1/2.39, 2.39].
    if (ratio < 0.42 || ratio > 2.39) {
      return (16, 9);
    }
    final num = videoSize.width.round();
    final den = videoSize.height.round();
    if (num <= 0 || den <= 0) {
      return (16, 9);
    }
    return (num, den);
  }

  void _handlePipRemoteAction(PipRemoteAction action) {
    final queueBloc = _boundQueueBloc;
    final controlClient = getIt.isRegistered<ContextPlayerControlClient>()
        ? getIt<ContextPlayerControlClient>()
        : null;

    switch (action) {
      case PipRemoteAction.play:
        if (controlClient != null) {
          unawaited(controlClient.resume(ResumeCommand.create()));
        } else if (queueBloc != null && !queueBloc.state.isPlaying) {
          queueBloc.dispatch(const TogglePlayPauseEvent());
        }
      case PipRemoteAction.pause:
        if (controlClient != null) {
          unawaited(controlClient.pause(PauseCommand.create()));
        } else if (queueBloc != null && queueBloc.state.isPlaying) {
          queueBloc.dispatch(const TogglePlayPauseEvent());
        }
      case PipRemoteAction.seekBack15:
        _dispatchPipRelativeSeek(
          deltaMs: -15000,
          queueBloc: queueBloc,
          controlClient: controlClient,
        );
      case PipRemoteAction.seekForward15:
        _dispatchPipRelativeSeek(
          deltaMs: 15000,
          queueBloc: queueBloc,
          controlClient: controlClient,
        );
    }
  }

  void _dispatchPipRelativeSeek({
    required int deltaMs,
    required PlayerQueueBloc? queueBloc,
    required ContextPlayerControlClient? controlClient,
  }) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final int currentMs = switch (queueBloc) {
      final bloc? => bloc.state.positionAt(nowMs),
      null => switch (_boundActiveVideoPlayer?.activeSession?.positionMs) {
          final pos? => pos,
          null => 0,
        },
    };
    final int durationMs = switch (queueBloc) {
      final bloc? => bloc.state.durationMs,
      null => switch (_boundActiveVideoPlayer?.activeSession?.durationMs) {
          final dur? => dur,
          null => 0,
        },
    };
    final int rawTarget = math.max(0, currentMs + deltaMs);
    final int targetMs = durationMs > 0 && rawTarget > durationMs
        ? durationMs
        : rawTarget;

    if (queueBloc != null) {
      queueBloc.dispatch(
        SeekToPositionEvent(Duration(milliseconds: targetMs)),
      );
    } else if (controlClient != null) {
      unawaited(controlClient.seekToPosition(targetMs));
    }
  }

  void _handleVaultNavigation(VaultNavigationTarget target) {
    final nav = _rootNavigatorKey.currentState;
    if (nav == null) return;

    switch (target) {
      case VaultNavigationTarget.setupScreen:
        nav.pushNamed(VaultRoutes.setup).then((setupResult) {
          if (setupResult == true) {
            nav.pushNamed(VaultRoutes.dashboard);
          }
        });
      case VaultNavigationTarget.unlockScreen:
        nav.pushNamed(VaultRoutes.auth).then((unlocked) {
          if (unlocked == true) {
            nav.pushNamed(VaultRoutes.dashboard);
          }
        });
      case VaultNavigationTarget.dashboardScreen:
        nav.pushNamed(VaultRoutes.dashboard);
      case VaultNavigationTarget.reauthOverlay:
        // Handled in-place by ReauthBlurOverlay to preserve screen state and uninterrupted playback.
        break;
    }
  }

  @override
  void didUpdateWidget(covariant MusifyApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.connectController != oldWidget.connectController) {
      final resolved = _resolveConnectController();
      if (!identical(_connectControllerNotifier.value, resolved)) {
        _connectControllerNotifier.value = resolved;
      }
      _bindConnectControllerListener(resolved);
    }
    if (widget.connectSessionCoordinator !=
        oldWidget.connectSessionCoordinator) {
      final nextCoordinator = _resolveConnectSessionCoordinator();
      if (!identical(_connectSessionCoordinator, nextCoordinator)) {
        _connectSessionCoordinator?.detachAuthBloc();
        _connectSessionCoordinator = nextCoordinator;
        if (nextCoordinator != null) {
          if (_authBloc case final authBloc?) {
            nextCoordinator.bindAuthBloc(authBloc);
          }
        }
      }
    }
    if (widget.videoCoordinator != oldWidget.videoCoordinator ||
        widget.videoSurfaceManager != oldWidget.videoSurfaceManager ||
        widget.videoDisablingController != oldWidget.videoDisablingController ||
        widget.pipBridge != oldWidget.pipBridge ||
        widget.pipStateController != oldWidget.pipStateController ||
        widget.orientationBridge != oldWidget.orientationBridge ||
        widget.canvasPlaybackController != oldWidget.canvasPlaybackController ||
        widget.videoSwitchController != oldWidget.videoSwitchController) {
      _bindVideoSubsystems();
    }
    if (widget.androidMediaSessionBridge != oldWidget.androidMediaSessionBridge) {
      _bindMediaSessionBridge();
    }
  }

  @override
  void dispose() {
    _boundConnectController?.removeListener(_onConnectStateChanged);
    _boundConnectController = null;
    _boundQueueBloc?.removeListener(_onQueueStateChanged);
    _boundQueueBloc = null;
    _boundActiveVideoPlayer?.videoSizeListenable.removeListener(
      _onActiveVideoSizeChanged,
    );
    _boundActiveVideoPlayer = null;
    _videoCoordinator?.activePlayerListenable.removeListener(
      _onActiveVideoPlayerChanged,
    );
    _videoCoordinator = null;
    _canvasPlaybackController = null;
    _videoSwitchController = null;
    _mediaSessionBridge = null;
    _pipStateController?.isInPipListenable.removeListener(_onPipModeChanged);
    _pipStateController = null;
    if (_pipRemoteActionSub case final sub?) {
      _pipRemoteActionSub = null;
      unawaited(sub.cancel());
    }
    _connectSessionCoordinator?.detachAuthBloc();
    _connectSessionCoordinator = null;
    if (_authBloc case final authBloc?) {
      _authBloc = null;
      unawaited(authBloc.close());
    }
    _navSubscription?.cancel();
    _connectControllerNotifier.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lastLifecycleState = state;
    _vaultCoordinator?.onAppLifecycleStateChanged(state);

    final isInPip = _pipStateController?.isInPip == true;
    final isBackgrounded = !isInPip &&
        (state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden ||
            state == AppLifecycleState.detached);
    _videoDisablingController?.setAppBackgrounded(isBackgrounded);

    if (_canvasPlaybackController case final canvasController?) {
      unawaited(
        canvasController.setAppForeground(state == AppLifecycleState.resumed),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final authBloc = _authBloc;
    if (authBloc == null) {
      throw StateError('MusifyApp AuthBloc was not initialized in initState');
    }

    final videoCoordinator = _videoCoordinator;
    final videoSurfaceManager = _videoSurfaceManager;
    final videoDisablingController = _videoDisablingController;
    final pipBridge = _pipBridge;
    final pipStateController = _pipStateController;
    final orientationBridge = _orientationBridge;
    final canvasPlaybackController = _canvasPlaybackController;
    final videoSwitchController = _videoSwitchController;
    final mediaSessionBridge = _mediaSessionBridge;

    final TransitionBuilder? pipBuilder =
        (pipStateController != null &&
                videoCoordinator != null &&
                videoSurfaceManager != null)
            ? (BuildContext context, Widget? child) {
                return _AppPipOverlayHost(
                  videoCoordinator: videoCoordinator,
                  surfaceManager: videoSurfaceManager,
                  pipStateController: pipStateController,
                  queueBloc: _boundQueueBloc,
                  child: switch (child) {
                    final content? => content,
                    null => const SizedBox.shrink(),
                  },
                );
              }
            : null;

    final Widget themedApp = MaterialApp(
      key: _materialAppKey,
      navigatorKey: _rootNavigatorKey,
      title: 'Musify MU',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.dark,
      scrollBehavior: const AppScrollBehavior(),
      navigatorObservers: _navigatorObservers,
      onGenerateRoute: VaultRoutes.onGenerateRoute,
      builder: pipBuilder,
      home: ValueListenableBuilder<ConnectMobiusController?>(
        valueListenable: _connectControllerNotifier,
        builder: (
          BuildContext context,
          ConnectMobiusController? activeConnectController,
          Widget? child,
        ) {
          return HiddenDrawerScaffold(
            modePersistence: getIt<ModePersistence>(),
            appModeController: getIt.isRegistered<AppModeController>()
                ? getIt<AppModeController>()
                : null,
            createHomeFeedBloc: () => getIt<HomeFeedBloc>(),
            createBrowseBloc: () => getIt<BrowseBloc>(),
            createLibraryBloc: (userId) => getIt<LibraryBloc>(param1: userId),
            connectController: activeConnectController,
          );
        },
      ),
    );

    final Widget app = switch (_connectControllerNotifier.value) {
      final activeConnect? => BlocProvider<ConnectMobiusController>.value(
          value: activeConnect,
          child: themedApp,
        ),
      null => themedApp,
    };

    final createBloc = widget.createLocalMusicBloc;
    final outputStatusPolicy = _resolveConnectOutputStatusPolicy();
    final deviceEnvironmentPort = _resolveDeviceEnvironmentPort();
    final audioRoutePort = _resolveAudioRoutePort();
    final scrollSitaRepository = _resolveScrollSitaRepository();
    final lyricsRepository = _resolveLyricsRepository();

    // Wrap with app-level RepositoryProviders and BLoC providers so downstream
    // presentation widgets resolve dependencies cleanly via context.read<T>().
    return MultiRepositoryProvider(
      providers: [
        RepositoryProvider<DataPool>.value(
          value: getIt<DataPool>(),
        ),
        RepositoryProvider<ColorExtractionService>.value(
          value: getIt<ColorExtractionService>(),
        ),
        if (getIt.isRegistered<AudioQualityRepository>())
          RepositoryProvider<AudioQualityRepository>.value(
            value: getIt<AudioQualityRepository>(),
          ),
        if (getIt.isRegistered<PlaybackSettingsRepository>())
          RepositoryProvider<PlaybackSettingsRepository>.value(
            value: getIt<PlaybackSettingsRepository>(),
          ),
        if (getIt.isRegistered<AppModeController>())
          RepositoryProvider<AppModeController>.value(
            value: getIt<AppModeController>(),
          ),
        if (getIt.isRegistered<NativePlaybackSessionBridge>())
          RepositoryProvider<NativePlaybackSessionBridge>.value(
            value: getIt<NativePlaybackSessionBridge>(),
          ),
        if (getIt.isRegistered<OfflineAvailabilityRepository>())
          RepositoryProvider<OfflineAvailabilityRepository>.value(
            value: getIt<OfflineAvailabilityRepository>(),
          ),
        if (getIt.isRegistered<OfflineDownloadManager>())
          RepositoryProvider<OfflineDownloadManager>.value(
            value: getIt<OfflineDownloadManager>(),
          ),
        if (getIt.isRegistered<RuntimeContext>())
          RepositoryProvider<RuntimeContext>.value(
            value: getIt<RuntimeContext>(),
          ),
        RepositoryProvider<ConnectOutputStatusPolicy>.value(
          value: outputStatusPolicy,
        ),
        if (videoCoordinator != null)
          RepositoryProvider<ContextPlayerVideoCoordinator>.value(
            value: videoCoordinator,
          ),
        if (videoSurfaceManager != null)
          RepositoryProvider<VideoSurfaceManager>.value(
            value: videoSurfaceManager,
          ),
        if (videoDisablingController != null)
          RepositoryProvider<VideoDisablingController>.value(
            value: videoDisablingController,
          ),
        if (pipBridge != null)
          RepositoryProvider<BetamaxPipBridge>.value(
            value: pipBridge,
          ),
        if (pipStateController != null)
          RepositoryProvider<BetamaxPipStateController>.value(
            value: pipStateController,
          ),
        if (orientationBridge != null)
          RepositoryProvider<BetamaxOrientationBridge>.value(
            value: orientationBridge,
          ),
        if (canvasPlaybackController != null)
          RepositoryProvider<CanvasPlaybackController>.value(
            value: canvasPlaybackController,
          ),
        if (videoSwitchController != null)
          RepositoryProvider<VideoSwitchController>.value(
            value: videoSwitchController,
          ),
        if (mediaSessionBridge != null)
          RepositoryProvider<AndroidMediaSessionBridge>.value(
            value: mediaSessionBridge,
          ),
        if (scrollSitaRepository case final repo?)
          RepositoryProvider<ScrollSitaRepository>.value(
            value: repo,
          ),
        if (lyricsRepository case final repo?)
          RepositoryProvider<LyricsRepository>.value(
            value: repo,
          ),
        if (_connectSessionCoordinator case final coordinator?)
          RepositoryProvider<ConnectSessionCoordinator>.value(
            value: coordinator,
          ),
        if (deviceEnvironmentPort != null)
          RepositoryProvider<DeviceEnvironmentPort>.value(
            value: deviceEnvironmentPort,
          ),
        if (audioRoutePort != null)
          RepositoryProvider<AudioRoutePort>.value(
            value: audioRoutePort,
          ),
        if (getIt.isRegistered<UbiLogger>())
          RepositoryProvider<UbiLogger>.value(
            value: getIt<UbiLogger>(),
          ),
        if (getIt.isRegistered<PlayerLoggingParamsFactory>())
          RepositoryProvider<PlayerLoggingParamsFactory>.value(
            value: getIt<PlayerLoggingParamsFactory>(),
          ),
        if (getIt.isRegistered<PageInstanceIdHolder>())
          RepositoryProvider<PageInstanceIdHolder>.value(
            value: getIt<PageInstanceIdHolder>(),
          ),
        if (getIt.isRegistered<IVaultStorageRepository>())
          RepositoryProvider<IVaultStorageRepository>.value(
            value: getIt<IVaultStorageRepository>(),
          ),
        if (getIt.isRegistered<IVaultAuthService>())
          RepositoryProvider<IVaultAuthService>.value(
            value: getIt<IVaultAuthService>(),
          ),
        if (getIt.isRegistered<VaultAudioPlaybackService>())
          RepositoryProvider<VaultAudioPlaybackService>.value(
            value: getIt<VaultAudioPlaybackService>(),
          ),
        if (getIt.isRegistered<IMonotonicClock>())
          RepositoryProvider<IMonotonicClock>.value(
            value: getIt<IMonotonicClock>(),
          ),
        if (getIt.isRegistered<UnlockVaultUseCase>())
          RepositoryProvider<UnlockVaultUseCase>.value(
            value: getIt<UnlockVaultUseCase>(),
          ),
        if (getIt.isRegistered<RotatePinUseCase>())
          RepositoryProvider<RotatePinUseCase>.value(
            value: getIt<RotatePinUseCase>(),
          ),
        if (getIt.isRegistered<PurgeVaultDataUseCase>())
          RepositoryProvider<PurgeVaultDataUseCase>.value(
            value: getIt<PurgeVaultDataUseCase>(),
          ),
        if (getIt.isRegistered<VaultCoordinator>())
          RepositoryProvider<VaultCoordinator>.value(
            value: getIt<VaultCoordinator>(),
          ),
        if (getIt.isRegistered<PlaybackPrivacyProxy>())
          RepositoryProvider<PlaybackPrivacyProxy>.value(
            value: getIt<PlaybackPrivacyProxy>(),
          ),
      ],
      child: MultiBlocProvider(
        providers: [
          BlocProvider<AuthBloc>.value(
            value: authBloc,
          ),
          if (createBloc != null)
            BlocProvider<LocalMusicBloc>(
              create: (_) => createBloc(),
            ),
          BlocProvider<NetworkStatusBloc>.value(
            value: getIt<NetworkStatusBloc>(),
          ),
          BlocProvider<PlayerQueueBloc>.value(
            value: getIt<PlayerQueueBloc>(),
          ),
          if (getIt.isRegistered<OfflineAvailabilityCubit>())
            BlocProvider<OfflineAvailabilityCubit>.value(
              value: getIt<OfflineAvailabilityCubit>(),
            ),
          if (getIt.isRegistered<VaultSessionBloc>())
            BlocProvider<VaultSessionBloc>.value(
              value: getIt<VaultSessionBloc>(),
            ),
          if (getIt.isRegistered<SettingsMutationCubit>())
            BlocProvider<SettingsMutationCubit>.value(
              value: getIt<SettingsMutationCubit>(),
            ),
          if (getIt.isRegistered<ScreenPrivacyCubit>())
            BlocProvider<ScreenPrivacyCubit>.value(
              value: getIt<ScreenPrivacyCubit>(),
            ),
          if (getIt.isRegistered<GestureEngineCubit>())
            BlocProvider<GestureEngineCubit>.value(
              value: getIt<GestureEngineCubit>(),
            ),
          if (getIt.isRegistered<PinPadCubit>())
            BlocProvider<PinPadCubit>.value(
              value: getIt<PinPadCubit>(),
            ),
        ],
        child: app,
      ),
    );
  }
}

/// Root Picture-in-Picture overlay wrapper that tracks the active [BetamaxPlayer]
/// and [PlayerQueueBloc] state without rebuilding the underlying [Navigator] tree.
class _AppPipOverlayHost extends StatelessWidget {
  const _AppPipOverlayHost({
    required this.videoCoordinator,
    required this.surfaceManager,
    required this.pipStateController,
    required this.queueBloc,
    required this.child,
  });

  final ContextPlayerVideoCoordinator videoCoordinator;
  final VideoSurfaceManager surfaceManager;
  final BetamaxPipStateController pipStateController;
  final PlayerQueueBloc? queueBloc;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<BetamaxPlayer?>(
      valueListenable: videoCoordinator.activePlayerListenable,
      child: child,
      builder: (
        BuildContext context,
        BetamaxPlayer? activePlayer,
        Widget? stableChild,
      ) {
        final content = switch (stableChild) {
          final w? => w,
          null => const SizedBox.shrink(),
        };
        if (activePlayer == null) {
          return content;
        }
        final bloc = queueBloc;
        if (bloc == null) {
          return PipVideoOverlay(
            player: activePlayer,
            surfaceManager: surfaceManager,
            isInPipListenable: pipStateController.isInPipListenable,
            child: content,
          );
        }
        return ValueListenableBuilder<PlayerQueueState>(
          valueListenable: bloc,
          child: content,
          builder: (
            BuildContext context,
            PlayerQueueState queueState,
            Widget? innerChild,
          ) {
            final vm = NowPlayingViewModel.fromPlayerQueueState(queueState);
            return PipVideoOverlay(
              player: activePlayer,
              surfaceManager: surfaceManager,
              isInPipListenable: pipStateController.isInPipListenable,
              isAdvertisement: vm.isAdvertisement,
              isVaultMasked: vm.isVaultMasked,
              child: innerChild,
            );
          },
        );
      },
    );
  }
}
