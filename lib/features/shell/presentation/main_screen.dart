import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:musify_mu/app/di/mode_persistence.dart';
import 'package:musify_mu/core/color/color_extraction_service.dart';
import 'package:musify_mu/core/network/status/bloc/network_status_bloc.dart';
import 'package:musify_mu/core/ubi/domain/logging/ubi_logger.dart';
import 'package:musify_mu/core/ubi/domain/models/bottom_tab_ubi_elements.dart';
import 'package:musify_mu/core/ui/animations/mode_transition.dart';
import 'package:musify_mu/core/ui/widgets/app_header.dart';
import 'package:musify_mu/core/ui/widgets/auth_gated_bloc_provider.dart';
import 'package:musify_mu/core/ui/widgets/connect_spotify_prompt.dart';
import 'package:musify_mu/features/auth/application/auth_bloc.dart';
import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';
import 'package:musify_mu/features/auth/presentation/widgets/account_switcher_overlay.dart';
import 'package:musify_mu/features/betamax/betamax.dart';
import 'package:musify_mu/features/browse/application/browse_bloc.dart';
import 'package:musify_mu/features/browse/presentation/browse_view.dart';
import 'package:musify_mu/features/browse/presentation/offline_browse_view.dart';
import 'package:musify_mu/features/connect/application/mobius/connect_mobius_controller.dart';
import 'package:musify_mu/features/connect/domain/services/connect_output_status_policy.dart';
import 'package:musify_mu/features/connect/presentation/screens/device_picker_sheet.dart';
import 'package:musify_mu/features/connect/presentation/theme/connect_encore_theme.dart';
import 'package:musify_mu/features/connect/presentation/widgets/connect_device_label.dart';
import 'package:musify_mu/features/connect/presentation/widgets/connect_state_icon.dart';
import 'package:musify_mu/features/home/presentation/home_tab.dart';
import 'package:musify_mu/features/home_feed/application/home_feed_bloc.dart';
import 'package:musify_mu/features/library/application/library_bloc.dart';
import 'package:musify_mu/features/library/presentation/library_view.dart';
import 'package:musify_mu/features/library/presentation/offline_library_view.dart';
import 'package:musify_mu/features/player/application/queue/player_queue_bloc.dart';
import 'package:musify_mu/features/player/data/queue/context_track_extensions.dart';
import 'package:musify_mu/features/player/domain/models/now_playing_view_model.dart';
import 'package:musify_mu/features/player/presentation/widgets/mini_player.dart';
import 'package:musify_mu/features/player/presentation/widgets/player_artwork.dart';
import 'package:musify_mu/features/shell/presentation/widgets/bottom_navigation.dart';
import 'package:musify_mu/features/shell/presentation/widgets/network_status_bottom_bar.dart';

/// InheritedWidget propagating active tab index and online mode state
/// to all nested tab Navigators without breaking stateful routes.
class _MainTabScope extends InheritedWidget {
  final int currentIndex;
  final bool isOnlineMode;
  final bool isDrawerOpen;
  final bool iconVisible;
  final GlobalKey iconKey;

  const _MainTabScope({
    required this.currentIndex,
    required this.isOnlineMode,
    required this.isDrawerOpen,
    required this.iconVisible,
    required this.iconKey,
    required super.child,
  });

  static _MainTabScope of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<_MainTabScope>();
    if (scope == null) {
      throw StateError('No _MainTabScope found in widget tree context');
    }
    return scope;
  }

  @override
  bool updateShouldNotify(_MainTabScope oldWidget) =>
      currentIndex != oldWidget.currentIndex ||
      isOnlineMode != oldWidget.isOnlineMode ||
      isDrawerOpen != oldWidget.isDrawerOpen ||
      iconVisible != oldWidget.iconVisible;
}

/// Main tab shell forwarding composition-root Connect state
/// ([ConnectMobiusController], `p199p/yrq.java`) to [MiniPlayer], rendering
/// the remote-active fallback Connect bar when remote playback is active while
/// local `nowPlaying` is empty (`#47 §5`), and listening to [AuthBloc] state
/// transitions to reset navigation stacks, close the drawer, and show Spotify's
/// post-switch confirmation or error snackbars.
class MainScreen extends StatefulWidget {
  final VoidCallback onMenuPressed;
  final VoidCallback? onCloseDrawer;
  final bool isDrawerOpen;
  final ModePersistence modePersistence;
  final AppModeController? appModeController;
  final HomeFeedBloc Function() createHomeFeedBloc;
  final BrowseBloc Function() createBrowseBloc;
  final LibraryBloc Function(String userId) createLibraryBloc;
  final ConnectMobiusController? connectController;
  final PlayerQueueMobiusController? queueBloc;
  final ConnectOutputStatusPolicy? outputStatusPolicy;
  final UbiLogger? ubiLogger;
  final ContextPlayerVideoCoordinator? videoCoordinator;
  final VideoSurfaceManager? videoSurfaceManager;
  final VideoDisablingController? videoDisablingController;

  const MainScreen({
    super.key,
    required this.onMenuPressed,
    this.onCloseDrawer,
    required this.isDrawerOpen,
    required this.modePersistence,
    this.appModeController,
    required this.createHomeFeedBloc,
    required this.createBrowseBloc,
    required this.createLibraryBloc,
    this.connectController,
    this.queueBloc,
    this.outputStatusPolicy,
    this.ubiLogger,
    this.videoCoordinator,
    this.videoSurfaceManager,
    this.videoDisablingController,
  });

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> {
  int _currentIndex = 0;
  final GlobalKey _iconKey = GlobalKey();
  bool _isOnlineMode = false;
  bool _modeLoaded = false;
  bool _iconVisible = true;

  int _lastSwitchAnnouncementId = 0;
  int _lastTransientErrorId = 0;
  int _lastUnauthErrorId = 0;

  /// Dedicated navigator keys for nested tab routing (Option B).
  /// Enables playlist and detail screens to push within the active tab,
  /// extending behind the persistent MiniPlayer and bottom navigation bar.
  final List<GlobalKey<NavigatorState>> _navigatorKeys = [
    GlobalKey<NavigatorState>(),
    GlobalKey<NavigatorState>(),
    GlobalKey<NavigatorState>(),
  ];

  /// Tracks which tabs have been visited so we only build them on first visit.
  /// This prevents e.g. browsita from firing before casita.
  final Set<int> _visitedTabs = {0};

  PlayerQueueMobiusController? _resolveQueueBloc() {
    if (widget.queueBloc case final explicit?) {
      return explicit;
    }
    return context.read<PlayerQueueBloc?>();
  }

  ConnectMobiusController? _resolveConnectController() {
    if (widget.connectController case final explicit?) {
      return explicit;
    }
    return context.read<ConnectMobiusController?>();
  }

  ConnectOutputStatusPolicy _resolveOutputStatusPolicy() {
    if (widget.outputStatusPolicy case final explicit?) {
      return explicit;
    }
    if (context.read<ConnectOutputStatusPolicy?>() case final provided?) {
      return provided;
    }
    return ConnectOutputStatusPolicy.instance;
  }

  UbiLogger? _resolveUbiLogger() {
    if (widget.ubiLogger case final explicit?) {
      return explicit;
    }
    return context.read<UbiLogger?>();
  }

  ContextPlayerVideoCoordinator? _resolveVideoCoordinator() {
    if (widget.videoCoordinator case final explicit?) {
      return explicit;
    }
    return context.read<ContextPlayerVideoCoordinator?>();
  }

  VideoSurfaceManager? _resolveVideoSurfaceManager() {
    if (widget.videoSurfaceManager case final explicit?) {
      return explicit;
    }
    return context.read<VideoSurfaceManager?>();
  }

  VideoDisablingController? _resolveVideoDisablingController() {
    if (widget.videoDisablingController case final explicit?) {
      return explicit;
    }
    return context.read<VideoDisablingController?>();
  }

  static bool _isVideoEnabledForMiniPlayer(
    VideoAvailabilityState availability,
    VideoSurfaceManager surfaceManager,
  ) {
    return switch (availability) {
      VideoEnabled() => true,
      VideoDisabled(:final reasons) =>
        reasons.length == 1 &&
            reasons.contains(VideoDisablingReason.noSurfaceAttached) &&
            !surfaceManager.hasRegisteredSurfaces,
    };
  }

  @override
  void initState() {
    super.initState();
    _loadSavedMode();
  }

  Future<void> _loadSavedMode() async {
    final savedMode = await widget.modePersistence.loadMode();
    final ctrl = widget.appModeController;
    if (savedMode != null) {
      ctrl?.applyModeInMemory(savedMode);
    } else if (ctrl != null) {
      ctrl.applyModeInMemory(_isOnlineMode);
    }
    if (savedMode != null && mounted) {
      setState(() {
        _isOnlineMode = savedMode;
      });
    }
    if (mounted) {
      setState(() => _modeLoaded = true);
    }
  }

  Future<void> _saveMode(bool isOnline) async {
    final ctrl = widget.appModeController;
    if (ctrl != null) {
      await ctrl.setOnlineMode(isOnline);
    } else {
      await widget.modePersistence.saveMode(isOnline);
    }
  }

  static bool _shouldResetNavigationOnAuthTransition(
    AuthState prev,
    AuthState curr,
  ) {
    if (prev is Authenticated && curr is Authenticated) {
      return prev.user.id != curr.user.id;
    }
    if (prev is Authenticated && curr is Unauthenticated) {
      return true;
    }
    if (prev is! SwitchingAccount && curr is SwitchingAccount) {
      return true;
    }
    if (prev is! Authenticating && curr is Authenticating) {
      return true;
    }
    return false;
  }

  static bool _hasNewSwitchAnnouncement(AuthState prev, AuthState curr) {
    if (curr case Authenticated(
      :final switchAnnouncementName?,
      :final switchAnnouncementId,
    )) {
      if (switchAnnouncementName.isEmpty) {
        return false;
      }
      return switch (prev) {
        Authenticated(switchAnnouncementId: final prevId) =>
          prevId != switchAnnouncementId,
        Unauthenticated() ||
        Authenticating() ||
        SwitchingAccount() ||
        AuthError() =>
          true,
      };
    }
    return false;
  }

  static bool _hasNewErrorSnackbar(AuthState prev, AuthState curr) {
    return switch (curr) {
      Authenticated(
        :final transientErrorMessage?,
        :final transientErrorId,
      ) =>
        transientErrorMessage.isNotEmpty &&
            switch (prev) {
              Authenticated(transientErrorId: final prevId) =>
                prevId != transientErrorId,
              Unauthenticated() ||
              Authenticating() ||
              SwitchingAccount() ||
              AuthError() =>
                true,
            },
      Unauthenticated(
        :final errorMessage?,
        :final errorEventId,
      ) =>
        errorMessage.isNotEmpty &&
            switch (prev) {
              Unauthenticated(errorEventId: final prevId) =>
                prevId != errorEventId,
              Authenticated() ||
              Authenticating() ||
              SwitchingAccount() ||
              AuthError() =>
                true,
            },
      Authenticated() ||
      Unauthenticated() ||
      Authenticating() ||
      SwitchingAccount() ||
      AuthError() =>
        false,
    };
  }

  void _resetShellForAuthTransition(AuthState curr) {
    _closeDrawerIfPossible();
    for (final key in _navigatorKeys) {
      key.currentState?.popUntil((route) => route.isFirst);
    }

    final bool activateOnlineMode =
        !_isOnlineMode && (curr is Authenticating || curr is SwitchingAccount);

    setState(() {
      _currentIndex = 0;
      _visitedTabs
        ..clear()
        ..add(0);
      if (activateOnlineMode) {
        _isOnlineMode = true;
      }
    });

    if (activateOnlineMode) {
      unawaited(_saveMode(true));
    }
  }

  void _handleAuthSnackbar(BuildContext context, AuthState curr) {
    switch (curr) {
      case Authenticated(
          :final switchAnnouncementName,
          :final switchAnnouncementId,
          :final transientErrorMessage,
          :final transientErrorId,
        ):
        if (switchAnnouncementName != null &&
            switchAnnouncementName.isNotEmpty &&
            switchAnnouncementId != _lastSwitchAnnouncementId) {
          _lastSwitchAnnouncementId = switchAnnouncementId;
          _showSwitchSuccessSnackbar(context, switchAnnouncementName);
        }
        if (transientErrorMessage != null &&
            transientErrorMessage.isNotEmpty &&
            transientErrorId != _lastTransientErrorId) {
          _lastTransientErrorId = transientErrorId;
          _showErrorSnackbar(context, transientErrorMessage);
        }
      case Unauthenticated(:final errorMessage, :final errorEventId):
        if (errorMessage != null &&
            errorMessage.isNotEmpty &&
            errorEventId != _lastUnauthErrorId) {
          _lastUnauthErrorId = errorEventId;
          _showErrorSnackbar(context, errorMessage);
        }
      case Authenticating() || SwitchingAccount() || AuthError():
        break;
    }
  }

  void _closeDrawerIfPossible() {
    if (widget.onCloseDrawer case final closeDrawer?) {
      closeDrawer();
      return;
    }
    if (widget.isDrawerOpen) {
      widget.onMenuPressed();
    }
  }

  void _showSwitchSuccessSnackbar(BuildContext context, String displayName) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) {
      return;
    }
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            'You\u2019re now logged in as $displayName',
            style: const TextStyle(
              color: Color(0xFF000000),
              fontSize: 14.0,
              fontWeight: FontWeight.w500,
            ),
          ),
          backgroundColor: const Color(0xFFFFFFFF),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8.0),
          ),
          margin: const EdgeInsets.fromLTRB(16.0, 0.0, 16.0, 16.0),
          duration: const Duration(seconds: 3),
        ),
      );
  }

  void _showErrorSnackbar(BuildContext context, String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) {
      return;
    }
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            message,
            style: const TextStyle(
              color: Color(0xFFFFFFFF),
              fontSize: 14.0,
              fontWeight: FontWeight.w500,
            ),
          ),
          backgroundColor: const Color(0xFF2A2A2A),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8.0),
          ),
          margin: const EdgeInsets.fromLTRB(16.0, 0.0, 16.0, 16.0),
          duration: const Duration(seconds: 4),
        ),
      );
  }

  void _toggleMode() {
    if (!_iconVisible) return;

    final targetMode = _isOnlineMode ? 'Offline' : 'Online';

    ModeTransition.start(
      context,
      iconKey: _iconKey,
      targetModeName: targetMode,
      isCurrentlyFlipped: !_isOnlineMode,
      onHideOriginal: () {
        setState(() => _iconVisible = false);
      },
      onShowOriginal: () {
        if (mounted) setState(() => _iconVisible = true);
      },
      onReady: () async {
        if (!mounted) return;
        for (final key in _navigatorKeys) {
          key.currentState?.popUntil((route) => route.isFirst);
        }
        setState(() {
          _isOnlineMode = !_isOnlineMode;
          _visitedTabs
            ..clear()
            ..add(_currentIndex);
        });
        await _saveMode(_isOnlineMode);
      },
    );
  }

  Widget _buildBottomPlayerOrRemoteFallback(BuildContext context) {
    final queueController = _resolveQueueBloc();
    final connectController = _resolveConnectController();
    final policy = _resolveOutputStatusPolicy();
    final colorService = context.read<ColorExtractionService?>();
    final videoCoordinator = _resolveVideoCoordinator();
    final surfaceManager = _resolveVideoSurfaceManager();
    final disablingController = _resolveVideoDisablingController();

    if (queueController != null) {
      return ValueListenableBuilder<QueueModel>(
        valueListenable: queueController,
        builder: (context, queueState, _) {
          final track = queueState.nowPlaying;
          if (track != null) {
            final vm = NowPlayingViewModel.fromPlayerQueueState(queueState);
            final isMasked = vm.isVaultMasked;
            final isVideoCandidate =
                !isMasked && (vm.isVideo || vm.isVideoFirstMode);

            Widget buildMiniPlayer(MiniPlayerMediaSlot mediaSlot) {
              return MiniPlayer(
                title: track.title,
                artist: track.artist,
                imageUrl: track.imageUrl,
                isPlaying: queueState.isPlaying,
                queueBloc: queueController,
                currentTrack: track,
                colorService: colorService,
                connectController: connectController,
                outputStatusPolicy: policy,
                mediaSlot: mediaSlot,
              );
            }

            if (!isVideoCandidate ||
                videoCoordinator == null ||
                surfaceManager == null ||
                disablingController == null) {
              return buildMiniPlayer(const MiniPlayerArtworkSlot());
            }

            Widget buildWithVideoState(ConnectState? connectState) {
              final isRemoteOutputActive = connectState != null &&
                  policy.isRemoteOutputActive(connectState);
              return ValueListenableBuilder<BetamaxPlayer?>(
                valueListenable: videoCoordinator.activePlayerListenable,
                builder: (context, activePlayer, _) {
                  return ValueListenableBuilder<VideoAvailabilityState>(
                    valueListenable: disablingController.availabilityListenable,
                    builder: (context, availability, _) {
                      final canRenderVideo = !isRemoteOutputActive &&
                          activePlayer != null &&
                          _isVideoEnabledForMiniPlayer(
                            availability,
                            surfaceManager,
                          );
                      if (!canRenderVideo) {
                        return buildMiniPlayer(const MiniPlayerArtworkSlot());
                      }
                      final placeholderImageUrl =
                          switch (track.thumbnailImageUrl) {
                        final url? when url.isNotEmpty => url,
                        _ => track.imageUrl,
                      };
                      return buildMiniPlayer(
                        MiniPlayerVideoSlot(
                          videoBuilder: (BuildContext slotContext) {
                            return VideoSurfaceView(
                              key: const ValueKey<String>(
                                'mini_player_betamax_surface',
                              ),
                              player: activePlayer,
                              surfaceManager: surfaceManager,
                              configuration:
                                  VideoSurfaceConfiguration.nowPlayingBar,
                              priority: VideoSurfacePriority.low,
                              scaleType: VideoSurfaceScaleType.aspectFit,
                              isVaultMasked: isMasked,
                              placeholder: PlayerArtworkImage(
                                imageUrl: placeholderImageUrl,
                              ),
                            );
                          },
                        ),
                      );
                    },
                  );
                },
              );
            }

            if (connectController case final activeConnect?) {
              return ValueListenableBuilder<ConnectState>(
                valueListenable: activeConnect,
                builder: (context, connectState, _) {
                  return buildWithVideoState(connectState);
                },
              );
            }
            return buildWithVideoState(null);
          }
          return _buildRemoteActiveFallbackIfNeeded(
            connectController: connectController,
            policy: policy,
          );
        },
      );
    }

    return _buildRemoteActiveFallbackIfNeeded(
      connectController: connectController,
      policy: policy,
    );
  }

  Widget _buildRemoteActiveFallbackIfNeeded({
    required ConnectMobiusController? connectController,
    required ConnectOutputStatusPolicy policy,
  }) {
    if (connectController == null) {
      return const SizedBox.shrink();
    }
    return ValueListenableBuilder<ConnectState>(
      valueListenable: connectController,
      builder: (context, connectState, _) {
        if (!policy.isRemoteOutputActive(connectState)) {
          return const SizedBox.shrink();
        }
        return _RemoteActiveConnectFallbackBar(
          connectState: connectState,
          controller: connectController,
          policy: policy,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_modeLoaded) {
      return const Scaffold(
        backgroundColor: Color(0xFF121212),
        body: SizedBox.shrink(),
      );
    }

    return MultiBlocListener(
      listeners: [
        BlocListener<AuthBloc, AuthState>(
          listenWhen: _shouldResetNavigationOnAuthTransition,
          listener: (_, curr) => _resetShellForAuthTransition(curr),
        ),
        BlocListener<AuthBloc, AuthState>(
          listenWhen: (prev, curr) =>
              _hasNewSwitchAnnouncement(prev, curr) ||
              _hasNewErrorSnackbar(prev, curr),
          listener: _handleAuthSnackbar,
        ),
      ],
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: const SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: Brightness.light,
          statusBarBrightness: Brightness.dark,
          systemStatusBarContrastEnforced: false,
          systemNavigationBarColor: Colors.transparent,
          systemNavigationBarDividerColor: Colors.transparent,
          systemNavigationBarIconBrightness: Brightness.light,
          systemNavigationBarContrastEnforced: false,
        ),
        child: PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, result) {
            if (didPop) return;

            if (widget.isDrawerOpen) {
              _closeDrawerIfPossible();
              return;
            }

            final currentNav = _navigatorKeys[_currentIndex].currentState;
            if (currentNav != null && currentNav.canPop()) {
              currentNav.pop();
              return;
            }

            if (_currentIndex != 0) {
              setState(() {
                _currentIndex = 0;
                _visitedTabs.add(0);
              });
            } else {
              SystemNavigator.pop();
            }
          },
          child: Stack(
            children: [
              Scaffold(
                extendBody: true,
                body: _MainTabScope(
                  currentIndex: _currentIndex,
                  isOnlineMode: _isOnlineMode,
                  isDrawerOpen: widget.isDrawerOpen,
                  iconVisible: _iconVisible,
                  iconKey: _iconKey,
                  child: Stack(
                    children: [
                      IndexedStack(
                        index: _currentIndex,
                        children: [
                          if (_visitedTabs.contains(0))
                            Navigator(
                              key: _navigatorKeys[0],
                              onGenerateRoute: (settings) =>
                                  MaterialPageRoute<void>(
                                settings: settings,
                                builder: (context) => _HomeTabWrapper(
                                  onMenuPressed: widget.onMenuPressed,
                                  onToggleMode: _toggleMode,
                                  createHomeFeedBloc: widget.createHomeFeedBloc,
                                ),
                              ),
                            )
                          else
                            const SizedBox.shrink(),
                          if (_visitedTabs.contains(1))
                            Navigator(
                              key: _navigatorKeys[1],
                              onGenerateRoute: (settings) =>
                                  MaterialPageRoute<void>(
                                settings: settings,
                                builder: (context) => _BrowseTabWrapper(
                                  onMenuPressed: widget.onMenuPressed,
                                  onToggleMode: _toggleMode,
                                  createBrowseBloc: widget.createBrowseBloc,
                                ),
                              ),
                            )
                          else
                            const SizedBox.shrink(),
                          if (_visitedTabs.contains(2))
                            Navigator(
                              key: _navigatorKeys[2],
                              onGenerateRoute: (settings) =>
                                  MaterialPageRoute<void>(
                                settings: settings,
                                builder: (context) => _LibraryTabWrapper(
                                  onMenuPressed: widget.onMenuPressed,
                                  onToggleMode: _toggleMode,
                                  createLibraryBloc: widget.createLibraryBloc,
                                ),
                              ),
                            )
                          else
                            const SizedBox.shrink(),
                        ],
                      ),
                      if (widget.isDrawerOpen)
                        GestureDetector(
                          onTap: _closeDrawerIfPossible,
                          child: Container(color: Colors.transparent),
                        ),
                    ],
                  ),
                ),
                bottomNavigationBar:
                    BlocBuilder<NetworkStatusBloc, NetworkStatusState>(
                  builder: (context, networkState) {
                    final isNetworkVisible = networkState.isVisible;

                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        RepaintBoundary(
                          child: _buildBottomPlayerOrRemoteFallback(context),
                        ),
                        RepaintBoundary(
                          child: AppBottomNavigation(
                            currentIndex: _currentIndex,
                            isNetworkBarVisible: isNetworkVisible,
                            onTap: (index) {
                              final ubiLogger = _resolveUbiLogger();
                              if (_currentIndex == index) {
                                if (ubiLogger != null) {
                                  final element = switch (index) {
                                    0 => const HomeTabUbiElement.quickScroll(),
                                    1 =>
                                      const SearchTabUbiElement.quickScroll(),
                                    2 =>
                                      const YourLibraryTabUbiElement.quickScroll(),
                                    _ => const TabBarUbiElement(
                                      actionName: 'quick_scroll',
                                    ),
                                  };
                                  ubiLogger.logInteraction(element);
                                }
                                _navigatorKeys[index]
                                    .currentState
                                    ?.popUntil((route) => route.isFirst);
                              } else {
                                if (ubiLogger != null) {
                                  final element = switch (index) {
                                    0 => const HomeTabUbiElement.navigate(),
                                    1 => const SearchTabUbiElement.navigate(),
                                    2 =>
                                      const YourLibraryTabUbiElement.navigate(),
                                    _ => const TabBarUbiElement(
                                      actionName: 'ui_navigate',
                                    ),
                                  };
                                  ubiLogger.logInteraction(element);
                                }
                                setState(() {
                                  _currentIndex = index;
                                  _visitedTabs.add(index);
                                });
                              }
                            },
                          ),
                        ),
                        const NetworkStatusBottomBar(),
                      ],
                    );
                  },
                ),
              ),
              BlocSelector<AuthBloc, AuthState, bool>(
                selector: (state) => switch (state) {
                  SwitchingAccount() => true,
                  Authenticating(:final isExchangingTokens) =>
                    isExchangingTokens,
                  Unauthenticated() || Authenticated() || AuthError() => false,
                },
                builder: (context, isSwitching) {
                  if (!isSwitching) {
                    return const SizedBox.shrink();
                  }
                  return const Positioned.fill(
                    child: AccountSwitcherOverlay(),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RemoteActiveConnectFallbackBar extends StatelessWidget {
  const _RemoteActiveConnectFallbackBar({
    required this.connectState,
    required this.controller,
    required this.policy,
  });

  final ConnectState connectState;
  final ConnectMobiusController controller;
  final ConnectOutputStatusPolicy policy;

  @override
  Widget build(BuildContext context) {
    final ConnectIconState iconState = resolveConnectIconState(
      connectState,
      policy: policy,
    );
    final ConnectLabelState labelState = resolveConnectLabelState(
      connectState,
      policy: policy,
    );
    final String statusText = policy.resolveBannerStatusText(connectState);

    void openPicker() {
      DevicePickerSheet.show(
        context,
        controller: controller,
      );
    }

    return Container(
      key: const ValueKey<String>('remote_active_connect_fallback_bar'),
      margin: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 4.0),
      height: ConnectEncoreTheme.miniPlayerDefaultHeight,
      decoration: BoxDecoration(
        color: ConnectEncoreTheme.miniPlayerDefaultBackground,
        borderRadius: BorderRadius.circular(
          ConnectEncoreTheme.miniPlayerDefaultRadius,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),
            blurRadius: 12.0,
            offset: const Offset(0.0, 4.0),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: openPicker,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12.0),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                ConnectStateIcon(
                  iconState: iconState,
                  size: 24.0,
                ),
                const SizedBox(width: 12.0),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        statusText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ConnectEncoreTheme.bodySmall13Bold.copyWith(
                          color: ConnectEncoreTheme.textBase,
                        ),
                      ),
                      const SizedBox(height: 2.0),
                      ConnectDeviceLabel(
                        labelState: labelState,
                        textStyle: ConnectEncoreTheme.caption11Regular.copyWith(
                          fontWeight: FontWeight.w500,
                        ),
                        showBadgeIcon: true,
                      ),
                    ],
                  ),
                ),
                SizedBox.square(
                  dimension: ConnectEncoreTheme.miniPlayerActionButtonSize,
                  child: IconButton(
                    key: const ValueKey<String>(
                      'remote_fallback_open_picker_button',
                    ),
                    padding: const EdgeInsets.all(8.0),
                    tooltip: 'Devices',
                    icon: ConnectStateIcon(
                      iconState: iconState,
                      size: 24.0,
                    ),
                    onPressed: openPicker,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _HomeTabWrapper extends StatelessWidget {
  final VoidCallback onMenuPressed;
  final VoidCallback onToggleMode;
  final HomeFeedBloc Function() createHomeFeedBloc;

  const _HomeTabWrapper({
    required this.onMenuPressed,
    required this.onToggleMode,
    required this.createHomeFeedBloc,
  });

  @override
  Widget build(BuildContext context) {
    final scope = _MainTabScope.of(context);
    final isOnline = scope.isOnlineMode;
    final isActive = scope.currentIndex == 0;

    return HomeTab(
      isOnlineMode: isOnline,
      isActive: isActive,
      onMenuPressed: onMenuPressed,
      onToggleMode: onToggleMode,
      iconKey: scope.iconKey,
      iconVisible: scope.iconVisible,
      createHomeFeedBloc: createHomeFeedBloc,
    );
  }
}

class _BrowseTabWrapper extends StatelessWidget {
  final VoidCallback onMenuPressed;
  final VoidCallback onToggleMode;
  final BrowseBloc Function() createBrowseBloc;

  const _BrowseTabWrapper({
    required this.onMenuPressed,
    required this.onToggleMode,
    required this.createBrowseBloc,
  });

  @override
  Widget build(BuildContext context) {
    final scope = _MainTabScope.of(context);
    final isOnline = scope.isOnlineMode;
    final isActive = scope.currentIndex == 1;

    return _BrowseTab(
      isOnlineMode: isOnline,
      isActive: isActive,
      onMenuPressed: onMenuPressed,
      onToggleMode: onToggleMode,
      createBrowseBloc: createBrowseBloc,
    );
  }
}

class _LibraryTabWrapper extends StatelessWidget {
  final VoidCallback onMenuPressed;
  final VoidCallback onToggleMode;
  final LibraryBloc Function(String userId) createLibraryBloc;

  const _LibraryTabWrapper({
    required this.onMenuPressed,
    required this.onToggleMode,
    required this.createLibraryBloc,
  });

  @override
  Widget build(BuildContext context) {
    final scope = _MainTabScope.of(context);
    final isOnline = scope.isOnlineMode;
    final isActive = scope.currentIndex == 2;

    return _LibraryTab(
      isOnlineMode: isOnline,
      isActive: isActive,
      onMenuPressed: onMenuPressed,
      onToggleMode: onToggleMode,
      createLibraryBloc: createLibraryBloc,
    );
  }
}

/// Browse tab: online shows Spotify categories, offline shows local file search.
class _BrowseTab extends StatelessWidget {
  final bool isOnlineMode;
  final bool isActive;
  final VoidCallback onMenuPressed;
  final VoidCallback onToggleMode;
  final BrowseBloc Function() createBrowseBloc;

  const _BrowseTab({
    required this.isOnlineMode,
    this.isActive = true,
    required this.onMenuPressed,
    required this.onToggleMode,
    required this.createBrowseBloc,
  });

  @override
  Widget build(BuildContext context) {
    if (!isOnlineMode) {
      return OfflineBrowseView(
        onMenuPressed: onMenuPressed,
        onToggleMode: onToggleMode,
      );
    }

    return AuthGatedBlocProvider<BrowseBloc>(
      createBloc: (_) => createBrowseBloc()..add(const BrowseLoadRequested()),
      placeholder: Scaffold(
        backgroundColor: const Color(0xFF121212),
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              AppHeader(
                leading: GestureDetector(
                  onTap: onMenuPressed,
                  child: const CircleAvatar(
                    radius: 20,
                    backgroundColor: Color(0xFF535353),
                    child: Icon(Icons.person, color: Colors.white),
                  ),
                ),
                title: 'Search',
                trailing: [
                  GestureDetector(
                    onTap: onToggleMode,
                    child: Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Image.asset(
                        'assets/images/app_icon.jpg',
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                ],
              ),
              const Expanded(
                child: ConnectSpotifyPrompt(
                  icon: Icons.search_rounded,
                  title: 'Search millions of songs',
                  subtitle:
                      'Connect your Spotify account to browse\ncategories and discover new music.',
                ),
              ),
            ],
          ),
        ),
      ),
      child: Container(
        color: const Color(0xFF121212),
        child: SafeArea(
          bottom: false,
          child: BrowseView(
            onMenuPressed: onMenuPressed,
            onToggleMode: onToggleMode,
            isActive: isActive,
          ),
        ),
      ),
    );
  }
}

/// Library tab: online shows Spotify playlists, offline shows local music library.
class _LibraryTab extends StatelessWidget {
  final bool isOnlineMode;
  final bool isActive;
  final VoidCallback onMenuPressed;
  final VoidCallback onToggleMode;
  final LibraryBloc Function(String userId) createLibraryBloc;

  const _LibraryTab({
    required this.isOnlineMode,
    this.isActive = true,
    required this.onMenuPressed,
    required this.onToggleMode,
    required this.createLibraryBloc,
  });

  @override
  Widget build(BuildContext context) {
    if (!isOnlineMode) {
      return OfflineLibraryView(
        onMenuPressed: onMenuPressed,
        onToggleMode: onToggleMode,
      );
    }

    return AuthGatedBlocProvider<LibraryBloc>(
      createBloc: (userId) =>
          createLibraryBloc(userId)..add(const LibraryLoadRequested()),
      placeholder: Scaffold(
        backgroundColor: const Color(0xFF121212),
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              AppHeader(
                leading: GestureDetector(
                  onTap: onMenuPressed,
                  child: const CircleAvatar(
                    radius: 20,
                    backgroundColor: Color(0xFF535353),
                    child: Icon(Icons.person, color: Colors.white),
                  ),
                ),
                title: 'Your Library',
                trailing: [
                  GestureDetector(
                    onTap: onToggleMode,
                    child: Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Image.asset(
                        'assets/images/app_icon.jpg',
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                ],
              ),
              const Expanded(
                child: ConnectSpotifyPrompt(
                  icon: Icons.library_music_rounded,
                  title: 'Your playlists, all in one place',
                  subtitle:
                      'Connect your Spotify account to access\nyour playlists, saved albums, and artists.',
                ),
              ),
            ],
          ),
        ),
      ),
      child: Container(
        color: const Color(0xFF121212),
        child: SafeArea(
          bottom: false,
          child: LibraryView(
            onMenuPressed: onMenuPressed,
            onToggleMode: onToggleMode,
            isActive: isActive,
          ),
        ),
      ),
    );
  }
}
