import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:musify_mu/app/di/mode_persistence.dart';
import 'package:musify_mu/core/audio/native_playback_session_bridge.dart';
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/core/network/status/bloc/network_status_bloc.dart';
import 'package:musify_mu/core/network/status/network_status.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';
import 'package:musify_mu/core/offline/domain/services/offline_download_manager.dart';
import 'package:musify_mu/features/auth/application/auth_bloc.dart';
import 'package:musify_mu/features/auth/application/auth_event.dart';
import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';
import 'package:musify_mu/features/auth/domain/entities/saved_account.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';
import 'package:musify_mu/features/auth/presentation/widgets/spotify_account_avatar.dart';
import 'package:musify_mu/features/player/presentation/screens/debug_now_playing_screen.dart';
import 'package:musify_mu/features/settings/application/settings_cubit.dart';
import 'package:musify_mu/features/settings/data/repositories/shared_prefs_audio_quality_repository.dart';
import 'package:musify_mu/features/settings/data/repositories/shared_prefs_playback_settings_repository.dart';
import 'package:musify_mu/features/settings/domain/repositories/audio_quality_repository.dart';
import 'package:musify_mu/features/settings/domain/repositories/playback_settings_repository.dart';
import 'package:musify_mu/features/settings/presentation/screens/settings_screen.dart';
import 'package:musify_mu/features/shell/presentation/widgets/spotify_face_pile.dart';
import 'package:musify_mu/features/vault/application/coordinator/vault_coordinator.dart';
import 'package:musify_mu/features/vault/application/gesture/gesture_engine_cubit.dart';
import 'package:musify_mu/features/vault/application/session/vault_session_bloc.dart';
import 'package:musify_mu/features/vault/application/settings/settings_mutation_cubit.dart';
import 'package:musify_mu/features/vault/data/gesture/default_gesture_template.dart';
import 'package:musify_mu/features/vault/data/services/gesture_recognizer_service.dart';
import 'package:musify_mu/features/vault/domain/entities/gesture_template.dart';
import 'package:musify_mu/features/vault/domain/interfaces/i_gesture_recognizer.dart';
import 'package:musify_mu/features/vault/domain/policies/gesture_sensitivity_tier.dart';
import 'package:musify_mu/features/vault/domain/policies/gesture_visibility_policy.dart';
import 'package:musify_mu/features/vault/domain/states/settings_mutation_state.dart';
import 'package:musify_mu/features/vault/domain/states/vault_session_state.dart';
import 'package:musify_mu/features/vault/presentation/widgets/stealth_gesture_pad.dart';

/// Profile side drawer matching Spotify Android's live Encore side drawer
/// (`z561.java`, `d561.java`, `C2546zs.java`, `C1953js.java`, `vde.java`,
/// `ubh.java`) while preserving the Vault [StealthGesturePad] in the open
/// drawer space and Musify MU navigation actions.
class DrawerMenu extends StatefulWidget {
  final VoidCallback? onCloseDrawer;
  final VoidCallback? onVaultGestureMatched;
  final IGestureRecognizer? gestureRecognizer;
  final GestureTemplate? gestureTemplate;
  final GestureSensitivityTierEnum gestureSensitivityTier;
  final GestureVisibilityPolicyEnum gestureVisibilityPolicy;
  final VaultSessionBloc? vaultSessionBloc;
  final GestureEngineCubit? gestureEngineCubit;
  final SettingsMutationCubit? settingsMutationCubit;
  final VaultCoordinator? vaultCoordinator;
  final NetworkStatusBloc? networkStatusBloc;

  static final IGestureRecognizer _sharedRecognizer =
      GestureRecognizerService();

  const DrawerMenu({
    super.key,
    this.onCloseDrawer,
    this.onVaultGestureMatched,
    this.gestureRecognizer,
    this.gestureTemplate,
    this.gestureSensitivityTier = GestureSensitivityTierEnum.balanced84Percent,
    this.gestureVisibilityPolicy = GestureVisibilityPolicyEnum.invisibleStealth,
    this.vaultSessionBloc,
    this.gestureEngineCubit,
    this.settingsMutationCubit,
    this.vaultCoordinator,
    this.networkStatusBloc,
  });

  @override
  State<DrawerMenu> createState() => _DrawerMenuState();
}

class _DrawerMenuState extends State<DrawerMenu> {
  static const Color _drawerSurface = Color(0xFF1F1F1F);
  static const Color _cardSurface = Color(0xFF2A2A2A);
  static const Color _pressSurface = Color(0xFF191919);
  static const Color _tintedSurface = Color(0x1AFFFFFF);
  static const Color _textBase = Color(0xFFFFFFFF);
  static const Color _textSubdued = Color(0xFFB3B3B3);
  static const Color _brightAccent = Color(0xFF1ED760);
  static const Color _announcementBlue = Color(0xFF539DF5);
  static const Color _bottomDividerColor = Color(0x24FFFFFF);

  bool _isSwitcherExpanded = false;
  Future<Object?>? _activeVaultNavigation;

  void _toggleSwitcher() {
    setState(() {
      _isSwitcherExpanded = !_isSwitcherExpanded;
    });
  }

  void _onSwitchAccountTapped(BuildContext context, String targetUserId) {
    setState(() {
      _isSwitcherExpanded = false;
    });
    widget.onCloseDrawer?.call();
    context.read<AuthBloc>().add(
          AuthSwitchAccountRequested(targetUserId: targetUserId),
        );
  }

  void _onAddAccountTapped(BuildContext context) {
    setState(() {
      _isSwitcherExpanded = false;
    });
    widget.onCloseDrawer?.call();
    context.read<AuthBloc>().add(const AuthAddAccountRequested());
  }

  void _onLogoutTapped(BuildContext context) {
    setState(() {
      _isSwitcherExpanded = false;
    });
    widget.onCloseDrawer?.call();
    context.read<AuthBloc>().add(const AuthLogoutRequested());
  }

  void _onSettingsTapped(BuildContext context) {
    widget.onCloseDrawer?.call();
    final qualityRepo = context.read<AudioQualityRepository?>();
    final playbackRepo = context.read<PlaybackSettingsRepository?>();
    final modeController = context.read<AppModeController?>();
    final authBloc = context.read<AuthBloc?>();
    final sessionBridge = context.read<NativePlaybackSessionBridge?>();
    final offlineRepo = context.read<OfflineAvailabilityRepository?>();
    final downloadManager = context.read<OfflineDownloadManager?>();
    final runtimeContext = context.read<RuntimeContext?>();

    SharedPrefsAudioQualityRepository? ownedRepo;
    SharedPrefsPlaybackSettingsRepository? ownedPlaybackRepo;
    AppModeController? ownedModeCtrl;
    final AudioQualityRepository effectiveRepo = qualityRepo ??
        (ownedRepo = SharedPrefsAudioQualityRepository(
          sessionBridge: sessionBridge,
        ));
    final PlaybackSettingsRepository effectivePlaybackRepo = playbackRepo ??
        (ownedPlaybackRepo = SharedPrefsPlaybackSettingsRepository());
    final AppModeController effectiveModeCtrl = modeController ??
        (ownedModeCtrl = AppModeController(persistence: ModePersistence())
          ..hydrateFromStorage());

    Navigator.of(context, rootNavigator: true)
        .push(
      MaterialPageRoute<void>(
        builder: (routeCtx) => BlocProvider<SettingsCubit>(
          create: (_) => SettingsCubit(
            qualityRepository: effectiveRepo,
            playbackSettingsRepository: effectivePlaybackRepo,
            modeController: effectiveModeCtrl,
            authBloc: authBloc,
            sessionBridge: sessionBridge,
            offlineRepository: offlineRepo,
            downloadManager: downloadManager,
            fallbackCatalogue: runtimeContext?.catalogue ?? 'free',
          )..init(),
          child: SettingsScreen(
            onOpenLocalLibrary: () => Navigator.of(routeCtx).pop(),
          ),
        ),
      ),
    )
        .whenComplete(() {
      ownedRepo?.dispose();
      ownedPlaybackRepo?.dispose();
      ownedModeCtrl?.dispose();
    });
  }

  void _onConnectSpotifyTapped(BuildContext context) {
    setState(() {
      _isSwitcherExpanded = false;
    });
    widget.onCloseDrawer?.call();
    context.read<AuthBloc>().add(const AuthLoginRequested());
  }

  static String? _extractActiveUserId(AuthState state) => switch (state) {
        Authenticated(:final user) => user.id,
        Unauthenticated() ||
        Authenticating() ||
        SwitchingAccount() ||
        AuthError() =>
          null,
      };

  @override
  Widget build(BuildContext context) {
    final networkBloc = _resolveNetworkStatusBloc(context);

    return ColoredBox(
      color: _drawerSurface,
      child: SafeArea(
        child: BlocListener<AuthBloc, AuthState>(
          listenWhen: (prev, curr) =>
              _extractActiveUserId(prev) != _extractActiveUserId(curr),
          listener: (context, _) {
            if (_isSwitcherExpanded) {
              setState(() {
                _isSwitcherExpanded = false;
              });
            }
          },
          child: BlocBuilder<AuthBloc, AuthState>(
            buildWhen: (prev, curr) => prev != curr,
            builder: (context, authState) {
              final SpotifyUser? activeUser = switch (authState) {
                Authenticated(:final user) => user,
                Unauthenticated() ||
                Authenticating() ||
                SwitchingAccount() ||
                AuthError() =>
                  null,
              };

              final List<SavedAccount> switchableAccounts = switch (authState) {
                Authenticated(:final otherAccounts) => otherAccounts,
                Unauthenticated(:final savedAccounts) => savedAccounts,
                Authenticating(:final savedAccounts) => savedAccounts,
                SwitchingAccount(:final savedAccounts) => savedAccounts,
                AuthError(:final savedAccounts) => savedAccounts,
              };

              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8.0, 16.0, 8.0, 0.0),
                    child: _buildProfileCard(
                      context: context,
                      activeUser: activeUser,
                      switchableAccounts: switchableAccounts,
                      networkBloc: networkBloc,
                    ),
                  ),
                  _SpotifyDrawerRow(
                    icon: Icons.show_chart_rounded,
                    title: 'Listening stats',
                    subtitle: 'New',
                    subtitleColor: _announcementBlue,
                    onTap: () {},
                  ),
                  _SpotifyDrawerRow(
                    icon: Icons.history_rounded,
                    title: 'Recents',
                    onTap: () {},
                  ),
                  _SpotifyDrawerRow(
                    icon: Icons.campaign_outlined,
                    title: 'Your Updates',
                    onTap: () {},
                  ),
                  _SpotifyDrawerRow(
                    key: const ValueKey<String>('drawer_settings_row'),
                    icon: Icons.settings_outlined,
                    title: 'Settings and privacy',
                    onTap: () => _onSettingsTapped(context),
                  ),
                  _SpotifyDrawerRow(
                    icon: Icons.tune_rounded,
                    title: 'Equalizer',
                    onTap: () {},
                  ),
                  _SpotifyDrawerRow(
                    icon: Icons.bug_report_outlined,
                    title: 'Debug: NowPlaying',
                    onTap: () {
                      Navigator.of(context, rootNavigator: true).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const DebugNowPlayingScreen(),
                        ),
                      );
                    },
                  ),
                  Expanded(
                    child: _buildStealthGesturePad(context),
                  ),
                  if (activeUser != null)
                    _SpotifyDrawerRow(
                      key: const ValueKey<String>('drawer_logout_row'),
                      icon: Icons.logout_rounded,
                      title: 'Log out',
                      color: _textBase,
                      onTap: () => _onLogoutTapped(context),
                    )
                  else
                    _SpotifyDrawerRow(
                      key: const ValueKey<String>('drawer_connect_spotify_row'),
                      icon: Icons.login_rounded,
                      title: 'Connect Spotify',
                      color: _brightAccent,
                      fontWeight: FontWeight.w500,
                      onTap: () => _onConnectSpotifyTapped(context),
                    ),
                  const SizedBox(
                    width: double.infinity,
                    height: 1.0,
                    child: ColoredBox(color: _bottomDividerColor),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildProfileCard({
    required BuildContext context,
    required SpotifyUser? activeUser,
    required List<SavedAccount> switchableAccounts,
    required NetworkStatusBloc? networkBloc,
  }) {
    final bool canExpand =
        activeUser != null || switchableAccounts.isNotEmpty;

    return Material(
      key: const ValueKey<String>('drawer_profile_card'),
      color: _cardSurface,
      borderRadius: BorderRadius.circular(8.0),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 64.0,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: _buildProfileHeaderLeft(
                    activeUser: activeUser,
                    onTap: canExpand ? _toggleSwitcher : null,
                  ),
                ),
                if (canExpand)
                  Semantics(
                    button: true,
                    label: _isSwitcherExpanded
                        ? 'Collapse account switcher'
                        : 'Expand account switcher',
                    child: SizedBox(
                      width: 48.0,
                      height: 64.0,
                      child: InkWell(
                        key: const ValueKey<String>(
                          'drawer_account_switcher_toggle',
                        ),
                        onTap: _toggleSwitcher,
                        borderRadius: BorderRadius.circular(6.0),
                        splashColor: _tintedSurface,
                        highlightColor: _pressSurface,
                        child: Center(
                          child: Icon(
                            _isSwitcherExpanded
                                ? Icons.keyboard_arrow_up
                                : Icons.keyboard_arrow_down,
                            size: 16.0,
                            color: _textBase,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (canExpand && !_isSwitcherExpanded && switchableAccounts.isNotEmpty)
            _buildCollapsedFacePileRow(switchableAccounts),
          if (canExpand && _isSwitcherExpanded)
            _buildExpandedAccountSwitcher(
              context: context,
              switchableAccounts: switchableAccounts,
              networkBloc: networkBloc,
            ),
        ],
      ),
    );
  }

  Widget _buildProfileHeaderLeft({
    required SpotifyUser? activeUser,
    required VoidCallback? onTap,
  }) {
    final String displayName = switch (activeUser) {
      final SpotifyUser user => user.displayName,
      null => 'Musify',
    };
    final String subtitle = activeUser != null ? 'View profile' : 'Offline Mode';

    return Semantics(
      label: activeUser != null
          ? '$displayName, current account'
          : 'Musify, Offline Mode',
      child: InkWell(
        key: const ValueKey<String>('drawer_profile_header'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(6.0),
        splashColor: _tintedSurface,
        highlightColor: _pressSurface,
        child: Padding(
          padding: const EdgeInsets.all(8.0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              SpotifyAccountAvatar(
                avatarUrl: activeUser?.avatarUrl,
                displayName: activeUser != null ? activeUser.displayName : '',
                size: 48.0,
              ),
              const SizedBox(width: 12.0),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: _textBase,
                        fontSize: 20.0,
                        fontWeight: FontWeight.w700,
                        height: 24.0 / 20.0,
                      ),
                    ),
                    const SizedBox(height: 4.0),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: _textSubdued,
                        fontSize: 13.0,
                        fontWeight: FontWeight.w400,
                        height: 17.7 / 13.0,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCollapsedFacePileRow(List<SavedAccount> otherAccounts) {
    final count = otherAccounts.length;
    final subtitleText =
        count == 1 ? 'And 1 more account' : 'And $count more accounts';
    final semanticCount =
        count == 1 ? '1 more account' : '$count more accounts';

    return Semantics(
      button: true,
      label: 'Switch account, $semanticCount',
      child: InkWell(
        key: const ValueKey<String>('drawer_facepile_row'),
        onTap: _toggleSwitcher,
        borderRadius: BorderRadius.circular(6.0),
        splashColor: _tintedSurface,
        highlightColor: _pressSurface,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8.0, 4.0, 8.0, 10.0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              SpotifyFacePile(
                otherAccounts: otherAccounts,
                showPlusBadge: true,
              ),
              const SizedBox(width: 12.0),
              Expanded(
                child: Text(
                  subtitleText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: _textSubdued,
                    fontSize: 13.0,
                    fontWeight: FontWeight.w400,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildExpandedAccountSwitcher({
    required BuildContext context,
    required List<SavedAccount> switchableAccounts,
    required NetworkStatusBloc? networkBloc,
  }) {
    if (networkBloc != null) {
      return BlocSelector<NetworkStatusBloc, NetworkStatusState, bool>(
        bloc: networkBloc,
        selector: (state) => state.status == NetworkStatus.offline,
        builder: (context, isOffline) => _buildExpandedCarouselContent(
          context: context,
          switchableAccounts: switchableAccounts,
          isOffline: isOffline,
        ),
      );
    }

    return _buildExpandedCarouselContent(
      context: context,
      switchableAccounts: switchableAccounts,
      isOffline: false,
    );
  }

  Widget _buildExpandedCarouselContent({
    required BuildContext context,
    required List<SavedAccount> switchableAccounts,
    required bool isOffline,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (isOffline)
          const Padding(
            key: ValueKey<String>('drawer_offline_notice'),
            padding: EdgeInsets.fromLTRB(12.0, 0.0, 12.0, 4.0),
            child: Row(
              children: [
                Icon(
                  Icons.wifi_off_rounded,
                  size: 14.0,
                  color: _textSubdued,
                ),
                SizedBox(width: 6.0),
                Expanded(
                  child: Text(
                    'No internet connection',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: _textSubdued,
                      fontSize: 13.0,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ),
              ],
            ),
          ),
        SizedBox(
          height: 71.1,
          child: ListView.separated(
            key: const ValueKey<String>('drawer_account_carousel'),
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 4.0),
            itemCount: switchableAccounts.length + 1,
            separatorBuilder: (_, _) => const SizedBox(width: 4.0),
            itemBuilder: (context, index) {
              if (index < switchableAccounts.length) {
                final account = switchableAccounts[index];
                return _AccountCarouselTile(
                  key: ValueKey<String>('drawer_account_${account.userId}'),
                  account: account,
                  isOffline: isOffline,
                  onTap: isOffline
                      ? null
                      : () => _onSwitchAccountTapped(context, account.userId),
                );
              }

              return _AddAccountCarouselTile(
                key: const ValueKey<String>('drawer_add_account_tile'),
                isOffline: isOffline,
                onTap: isOffline ? null : () => _onAddAccountTapped(context),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildStealthGesturePad(BuildContext context) {
    final gestureEngine = _resolveGestureEngine(context);
    final settingsCubit = _resolveSettingsMutation(context);

    if (settingsCubit != null) {
      return BlocBuilder<SettingsMutationCubit, SettingsMutationState>(
        bloc: settingsCubit,
        builder: (context, _) {
          return _buildConfiguredPad(context, gestureEngine, settingsCubit);
        },
      );
    }

    return _buildConfiguredPad(context, gestureEngine, settingsCubit);
  }

  Widget _buildConfiguredPad(
    BuildContext context,
    GestureEngineCubit? gestureEngine,
    SettingsMutationCubit? settingsCubit,
  ) {
    final activeConfig = settingsCubit?.currentConfig;

    final GestureTemplate template = switch (widget.gestureTemplate) {
      final provided? => provided,
      null => switch (gestureEngine?.activeTemplate) {
          final engineTemplate? => engineTemplate,
          null => DefaultGestureTemplate.canonicalVShape,
        },
    };

    final GestureSensitivityTierEnum sensitivity =
        widget.gestureSensitivityTier !=
                GestureSensitivityTierEnum.balanced84Percent
            ? widget.gestureSensitivityTier
            : switch (gestureEngine?.sensitivityTier) {
                final engineTier? => engineTier,
                null => switch (activeConfig?.gestureSensitivity) {
                    final configTier? => configTier,
                    null => GestureSensitivityTierEnum.balanced84Percent,
                  },
              };

    final GestureVisibilityPolicyEnum visibility =
        widget.gestureVisibilityPolicy !=
                GestureVisibilityPolicyEnum.invisibleStealth
            ? widget.gestureVisibilityPolicy
            : switch (activeConfig?.gestureVisibility) {
                final configPolicy? => configPolicy,
                null => GestureVisibilityPolicyEnum.invisibleStealth,
              };

    final recognizer = _resolveGestureRecognizer(context);

    return StealthGesturePad(
      onGestureMatched: () => _handleVaultGestureMatched(context),
      recognizer: recognizer,
      activeTemplate: template,
      sensitivityTier: sensitivity,
      visibilityPolicy: visibility,
    );
  }

  IGestureRecognizer _resolveGestureRecognizer(BuildContext context) {
    if (widget.gestureRecognizer case final provided?) {
      return provided;
    }
    try {
      return context.read<IGestureRecognizer>();
    } on ProviderNotFoundException {
      return DrawerMenu._sharedRecognizer;
    }
  }

  NetworkStatusBloc? _resolveNetworkStatusBloc(BuildContext context) {
    if (widget.networkStatusBloc case final provided?) {
      return provided;
    }
    try {
      return context.read<NetworkStatusBloc>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  VaultSessionBloc? _resolveVaultSessionBloc(BuildContext context) {
    if (widget.vaultSessionBloc case final provided?) {
      return provided;
    }
    try {
      return context.read<VaultSessionBloc>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  GestureEngineCubit? _resolveGestureEngine(BuildContext context) {
    if (widget.gestureEngineCubit case final provided?) {
      return provided;
    }
    try {
      return context.read<GestureEngineCubit>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  SettingsMutationCubit? _resolveSettingsMutation(BuildContext context) {
    if (widget.settingsMutationCubit case final provided?) {
      return provided;
    }
    try {
      return context.read<SettingsMutationCubit>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  VaultCoordinator? _resolveVaultCoordinator(BuildContext context) {
    if (widget.vaultCoordinator case final provided?) {
      return provided;
    }
    try {
      return context.read<VaultCoordinator>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  void _handleVaultGestureMatched(BuildContext context) {
    if (widget.onVaultGestureMatched case final callback?) {
      callback();
      return;
    }

    if (_activeVaultNavigation != null) {
      return;
    }

    final coordinator = _resolveVaultCoordinator(context);
    if (coordinator != null) {
      coordinator.onStealthGestureTriggered(context);
      return;
    }

    final sessionBloc = _resolveVaultSessionBloc(context);
    final currentState = sessionBloc?.state;
    final navigator = Navigator.of(context, rootNavigator: true);

    final Future<Object?> navigationFuture;
    if (currentState is VaultActiveSessionState) {
      navigationFuture = navigator.pushNamed<Object?>('/vault/dashboard');
    } else if (currentState is VaultUninitializedState) {
      sessionBloc?.add(const VaultSetupRequested());
      navigationFuture =
          navigator.pushNamed<Object?>('/vault/setup').then((setupResult) {
        if (setupResult == true && mounted) {
          return navigator.pushNamed<Object?>('/vault/dashboard');
        }
        return null;
      });
    } else {
      navigationFuture =
          navigator.pushNamed<Object?>('/vault/auth').then((unlocked) {
        if (unlocked == true && mounted) {
          return navigator.pushNamed<Object?>('/vault/dashboard');
        }
        return null;
      });
    }

    _activeVaultNavigation = navigationFuture;
    navigationFuture.whenComplete(() {
      if (identical(_activeVaultNavigation, navigationFuture)) {
        _activeVaultNavigation = null;
      }
    });
  }
}

class _AccountCarouselTile extends StatelessWidget {
  final SavedAccount account;
  final bool isOffline;
  final VoidCallback? onTap;

  const _AccountCarouselTile({
    super.key,
    required this.account,
    required this.isOffline,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: !isOffline,
      enabled: !isOffline,
      label: 'Switch to ${account.displayName}\u2019s account',
      child: Opacity(
        opacity: isOffline ? 0.4 : 1.0,
        child: SizedBox(
          width: 72.0,
          height: 71.1,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(6.0),
            splashColor: const Color(0x1AFFFFFF),
            highlightColor: const Color(0xFF191919),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 4.0,
                vertical: 8.0,
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  SpotifyAccountAvatar(
                    avatarUrl: account.avatarUrl,
                    displayName: account.displayName,
                    size: 32.0,
                    avatarColor: account.avatarColor,
                  ),
                  const SizedBox(height: 8.0),
                  Text(
                    account.displayName,
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFFFFFFF),
                      fontSize: 11.0,
                      fontWeight: FontWeight.w400,
                      height: 15.1 / 11.0,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AddAccountCarouselTile extends StatelessWidget {
  final bool isOffline;
  final VoidCallback? onTap;

  const _AddAccountCarouselTile({
    super.key,
    required this.isOffline,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: !isOffline,
      enabled: !isOffline,
      label: 'Add account',
      child: Opacity(
        opacity: isOffline ? 0.4 : 1.0,
        child: SizedBox(
          width: 72.0,
          height: 71.1,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(6.0),
            splashColor: const Color(0x1AFFFFFF),
            highlightColor: const Color(0xFF191919),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 4.0,
                vertical: 8.0,
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Container(
                    width: 32.0,
                    height: 32.0,
                    decoration: const BoxDecoration(
                      color: Color(0x1AFFFFFF),
                      shape: BoxShape.circle,
                    ),
                    alignment: Alignment.center,
                    child: const Icon(
                      Icons.add,
                      size: 16.0,
                      color: Color(0xFFB3B3B3),
                    ),
                  ),
                  const SizedBox(height: 8.0),
                  const Text(
                    'Add account',
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Color(0xFFFFFFFF),
                      fontSize: 11.0,
                      fontWeight: FontWeight.w400,
                      height: 15.1 / 11.0,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SpotifyDrawerRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final Color color;
  final Color subtitleColor;
  final FontWeight fontWeight;
  final VoidCallback onTap;

  const _SpotifyDrawerRow({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.color = const Color(0xFFFFFFFF),
    this.subtitleColor = const Color(0xFFB3B3B3),
    this.fontWeight = FontWeight.w400,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4.0),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(6.0),
          splashColor: const Color(0x1AFFFFFF),
          highlightColor: const Color(0xFF191919),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56.0),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12.0),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Icon(icon, color: color, size: 24.0),
                  const SizedBox(width: 12.0),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 16.0,
                            color: color,
                            fontWeight: fontWeight,
                            height: 22.0 / 16.0,
                          ),
                        ),
                        if (subtitle case final sub?)
                          Text(
                            sub,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.0,
                              color: subtitleColor,
                              fontWeight: FontWeight.w400,
                              height: 15.1 / 11.0,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
