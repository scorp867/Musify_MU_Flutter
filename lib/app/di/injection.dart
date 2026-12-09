import 'dart:async' show StreamSubscription, unawaited;
import 'dart:io' show Platform;

import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;
import 'package:musify_mu/app/di/connect_injection.dart';
import 'package:musify_mu/app/di/mode_persistence.dart';
import 'package:musify_mu/app/di/vault_injection.dart';

export 'package:musify_mu/app/di/connect_injection.dart';
export 'package:musify_mu/app/di/vault_injection.dart';
import 'package:musify_mu/core/audio/android_media_session_bridge.dart';
import 'package:musify_mu/core/audio/musify_native_audio_engine.dart';
import 'package:musify_mu/core/audio/native_playback_session_bridge.dart';
import 'package:musify_mu/core/cache/app_cache_manager.dart';
import 'package:musify_mu/core/color/color_cache.dart';
import 'package:musify_mu/core/color/color_extraction_service.dart';
import 'package:musify_mu/core/config/device_identity_service.dart';
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool_impl.dart';
import 'package:musify_mu/core/kodiak/dataloader/kodiak_disk_cache.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/extended_metadata_client.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/extended_metadata_data_source.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/extended_metadata_plugin_registry.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/plugins/builtin_plugins.dart';
import 'package:musify_mu/core/media/extended_metadata_service.dart';
import 'package:musify_mu/core/media/local_file_image_loader.dart';
import 'package:musify_mu/core/navigation/spotify_navigator.dart';
import 'package:musify_mu/core/navigation/spotify_navigator_impl.dart';
import 'package:musify_mu/core/network/auth/token_refresh_mutex.dart';
import 'package:musify_mu/core/network/client/dio_network_client.dart';
import 'package:musify_mu/core/network/client/network_client.dart';
import 'package:musify_mu/core/network/client/queued_network_client.dart';
import 'package:musify_mu/core/network/spotify/ap_resolve_service.dart';
import 'package:musify_mu/core/network/spotify/auth/auth_session_provider.dart';
import 'package:musify_mu/core/network/spotify/auth/platform_cookie_service.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_client_token.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_refresher.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_store.dart';
import 'package:musify_mu/core/network/spotify/transport/android_transport.dart';
import 'package:musify_mu/core/network/spotify/transport/web_player_transport.dart';
import 'package:musify_mu/core/network/status/bloc/network_status_bloc.dart';
import 'package:musify_mu/core/network/status/network_monitor_service.dart';
import 'package:musify_mu/core/network/status/network_status.dart';
import 'package:musify_mu/core/offline/application/offline_availability_cubit.dart';
import 'package:musify_mu/core/offline/data/repositories/native_offline_availability_repository.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';
import 'package:musify_mu/core/offline/domain/services/offline_download_manager.dart';
import 'package:musify_mu/core/profile/data/active_user_profile_holder.dart';
import 'package:musify_mu/core/profile/data/cache/user_profile_cache.dart';
import 'package:musify_mu/core/profile/data/repositories/user_profile_resolver_impl.dart';
import 'package:musify_mu/core/profile/data/sources/spotify_user_profile_remote_source.dart';
import 'package:musify_mu/core/profile/domain/repositories/user_profile_resolver.dart';
import 'package:musify_mu/core/ubi/data/factory/ubi_event_metadata_factory.dart';
import 'package:musify_mu/core/ubi/data/lifecycle/page_instance_id_holder.dart';
import 'package:musify_mu/core/ubi/data/logging/ubi_logger_impl.dart';
import 'package:musify_mu/core/ubi/domain/logging/ubi_logger.dart';
import 'package:musify_mu/core/ubi/domain/providers/page_instance_id_provider.dart';
import 'package:musify_mu/features/auth/application/auth_bloc.dart';
import 'package:musify_mu/features/auth/application/session_teardown_orchestrator.dart';
import 'package:musify_mu/features/auth/data/account_vault_repository.dart';
import 'package:musify_mu/features/auth/data/spotify_profile_fetcher.dart';
import 'package:musify_mu/features/auth/domain/entities/saved_account.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';
import 'package:musify_mu/features/auth/domain/interfaces/session_teardown_service.dart';
import 'package:musify_mu/features/betamax/betamax.dart';
import 'package:musify_mu/features/browse/application/browse_bloc.dart';
import 'package:musify_mu/features/browse/data/browse_repository.dart';
import 'package:musify_mu/features/browse/domain/repositories/browse_repository.dart';
import 'package:musify_mu/features/browse/domain/usecases/load_browse.dart';
import 'package:musify_mu/features/canvas/canvas.dart';
import 'package:musify_mu/features/connect/application/lifecycle/connect_session_coordinator.dart';
import 'package:musify_mu/features/connect/application/mobius/connect_mobius_controller.dart';
import 'package:musify_mu/features/connect/domain/interfaces/connect_native_gateway.dart';
import 'package:musify_mu/features/connect/domain/services/connect_output_status_policy.dart';
import 'package:musify_mu/features/home_feed/application/home_feed_bloc.dart';
import 'package:musify_mu/features/home_feed/data/home_repository.dart';
import 'package:musify_mu/features/home_feed/domain/repositories/home_repository.dart';
import 'package:musify_mu/features/home_feed/domain/usecases/load_home_feed.dart';
import 'package:musify_mu/features/library/application/library_bloc.dart';
import 'package:musify_mu/features/library/data/cache/library_cache.dart';
import 'package:musify_mu/features/library/data/cache/playlist_detail_cache.dart';
import 'package:musify_mu/features/library/data/repository/library_repository_impl.dart';
import 'package:musify_mu/features/library/data/sources/library_remote_source.dart';
import 'package:musify_mu/features/library/data/sources/playlist_remote_source.dart';
import 'package:musify_mu/features/library/domain/repositories/library_repository.dart';
import 'package:musify_mu/features/library/domain/usecases/load_library.dart';
import 'package:musify_mu/features/local_music/data/database/app_database.dart';
import 'package:musify_mu/features/local_music/data/datasources/device_music_data_source.dart';
import 'package:musify_mu/features/local_music/data/datasources/local_tracks_store.dart';
import 'package:musify_mu/features/local_music/data/repositories/local_music_repository_impl.dart';
import 'package:musify_mu/features/local_music/data/services/local_music_sync_service.dart';
import 'package:musify_mu/features/local_music/domain/repositories/local_music_repository.dart';
import 'package:musify_mu/features/local_music/presentation/bloc/local_music_bloc.dart';
import 'package:musify_mu/features/musicvideos/musicvideos.dart';
import 'package:musify_mu/features/player/application/queue/player_queue_bloc.dart';
import 'package:musify_mu/features/player/application/scroll/now_playing_scroll_bloc.dart';
import 'package:musify_mu/features/player/data/datasources/color_lyrics_client.dart';
import 'package:musify_mu/features/player/data/datasources/scrollsita_client.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_component.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_control_client.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_options_client.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_play_client.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_queue_client.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_state_client.dart';
import 'package:musify_mu/features/player/data/esperanto/esperanto_transport.dart';
import 'package:musify_mu/features/player/data/esperanto/native_esperanto_transport.dart';
import 'package:musify_mu/features/player/data/logging/player_logging_params_factory.dart';
import 'package:musify_mu/features/player/data/repositories/color_lyrics_repository.dart';
import 'package:musify_mu/features/player/data/repositories/scrollsita_repository.dart';
import 'package:musify_mu/features/player/domain/commands/stop_command.dart';
import 'package:musify_mu/features/player/domain/models/player_queue.dart';
import 'package:musify_mu/features/player/domain/models/player_state.dart';
import 'package:musify_mu/features/player/domain/repositories/lyrics_repository.dart';
import 'package:musify_mu/features/player/domain/repositories/scrollsita_repository.dart';
import 'package:musify_mu/features/playlist/data/client/playlist_data_client.dart';
import 'package:musify_mu/features/playlist/data/client/playlist_modification_client.dart';
import 'package:musify_mu/features/playlist/data/client/playlist_play_client.dart';
import 'package:musify_mu/features/playlist/data/coordinator/playlist_play_coordinator.dart';
import 'package:musify_mu/features/playlist/data/decorator/playlist_kodiak_decorator.dart';
import 'package:musify_mu/features/playlist/data/repositories/playlist_repository_impl.dart';
import 'package:musify_mu/features/playlist/domain/repositories/playlist_repository.dart';
import 'package:musify_mu/features/settings/data/repositories/shared_prefs_audio_quality_repository.dart';
import 'package:musify_mu/features/settings/data/repositories/shared_prefs_playback_settings_repository.dart';
import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';
import 'package:musify_mu/features/settings/domain/repositories/audio_quality_repository.dart';
import 'package:musify_mu/features/settings/domain/repositories/playback_settings_repository.dart';
import 'package:musify_mu/features/vault/data/services/playback_privacy_proxy.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:shared_preferences/shared_preferences.dart';

final getIt = GetIt.instance;

Future<void> setupInjection() async {
  // --- Runtime Context ---
  final runtimeContext = RuntimeContext();
  await runtimeContext.init();
  getIt.registerSingleton<RuntimeContext>(runtimeContext);

  // --- Cache Manager ---
  final cacheManager = AppCacheManager();
  await cacheManager.init();
  getIt.registerSingleton<AppCacheManager>(cacheManager);

  // --- Shared Preferences ---
  final sharedPreferences = await SharedPreferences.getInstance();
  getIt.registerSingleton<SharedPreferences>(sharedPreferences);

  // Track lazily materialized audio/video singletons so session teardown resets
  // only initialized instances without instantiating native FFI prematurely on non-Android.
  MusifyNativeAudioEngine? createdNativeAudioEngine;
  ContextPlayerVideoCoordinator? createdVideoCoordinator;
  CanvasPlaybackController? createdCanvasController;
  BetamaxPlayerPool? createdBetamaxPlayerPool;
  http.Client? createdBetamaxHttpClient;

  // --- Token Store, Platform Cookie Service & Multi-Account Vault ---
  final tokenStore = SpotifyTokenStore();
  getIt.registerSingleton<SpotifyTokenStore>(tokenStore);

  getIt.registerLazySingleton<PlatformCookieService>(
    PlatformCookieService.new,
  );

  final accountVault = AccountVaultRepository();
  getIt.registerSingleton<AccountVaultRepository>(accountVault);

  // One-time transparent migration from legacy single-account storage so
  // existing logged-in users upgrade seamlessly without losing their session.
  await accountVault.migrateLegacySingleAccountIfNeeded(tokenStore);

  // Restore cached profile values from secure storage so RuntimeContext
  // and AppCacheManager have correct values before the first network call.
  final cachedProfile = await tokenStore.getCachedProfile();
  if (cachedProfile != null) {
    runtimeContext.updateFromProfile(
      userCountry: cachedProfile.country,
      product: cachedProfile.product,
    );
    await cacheManager.setUser(cachedProfile.username);
  }

  final SpotifyUser? initialUser = cachedProfile != null
      ? SpotifyUser(
          id: cachedProfile.username,
          displayName: cachedProfile.displayName,
          avatarUrl: cachedProfile.avatarUrl,
          country: cachedProfile.country,
          product: cachedProfile.product,
        )
      : null;

  final List<SavedAccount> initialOtherAccounts = initialUser != null
      ? await accountVault.getOtherAccounts(initialUser.id)
      : const <SavedAccount>[];
  final List<SavedAccount> initialSavedAccounts = initialUser == null
      ? await accountVault.getAllAccounts()
      : const <SavedAccount>[];

  final activeUserProfileHolder = ActiveUserProfileHolder(
    initialUser: initialUser,
  );
  getIt.registerSingleton<ActiveUserProfileHolder>(activeUserProfileHolder);

  getIt.registerLazySingleton<OnAudioQuery>(OnAudioQuery.new);

  getIt.registerLazySingleton<AppDatabase>(
    AppDatabase.new,
    dispose: (db) => db.close(),
  );
  getIt.registerLazySingleton<LocalTracksStore>(
    () => LocalTracksStore(getIt()),
  );
  getIt.registerLazySingleton<DeviceMusicDataSource>(
    () => OnAudioQueryDeviceMusicDataSource(getIt()),
  );
  getIt.registerLazySingleton<LocalMusicSyncService>(
    () => LocalMusicSyncService(deviceMusic: getIt(), store: getIt()),
  );
  getIt.registerLazySingleton<LocalMusicRepository>(
    () => LocalMusicRepositoryImpl(
      deviceMusic: getIt(),
      store: getIt(),
      syncService: getIt(),
    ),
    dispose: (repo) {
      if (repo is LocalMusicRepositoryImpl) {
        repo.dispose();
      }
    },
  );

  getIt.registerFactory<LocalMusicBloc>(
    () => LocalMusicBloc(repository: getIt()),
  );

  // --- Spotify Auth & Identity Infrastructure ---
  getIt.registerLazySingleton<DeviceIdentityService>(
    DeviceIdentityService.new,
  );
  getIt.registerLazySingleton<ApResolveService>(
    ApResolveService.new,
  );
  getIt.registerLazySingleton<SpotifyTokenRefresher>(
    () => SpotifyTokenRefresher(tokenStore: getIt<SpotifyTokenStore>()),
  );
  getIt.registerLazySingleton<SpotifyClientTokenFetcher>(
    () => SpotifyClientTokenFetcher(
      getIt<SpotifyTokenStore>(),
      deviceIdentityService: getIt<DeviceIdentityService>(),
    ),
  );
  getIt.registerLazySingleton<AuthSessionProvider>(
    () => SpotifyAuthSessionProvider(
      tokenStore: getIt<SpotifyTokenStore>(),
      tokenRefresher: getIt<SpotifyTokenRefresher>(),
      clientTokenFetcher: getIt<SpotifyClientTokenFetcher>(),
    ),
  );

  // --- Core Network Client, Monitor & Mutex ---
  getIt.registerLazySingleton<NetworkMonitorService>(
    () => NetworkMonitorServiceImpl(),
    dispose: (s) => s.dispose(),
  );
  getIt.registerLazySingleton<DioNetworkClient>(
    () => DioNetworkClient(monitorService: getIt<NetworkMonitorService>()),
  );
  getIt.registerLazySingleton<NetworkClient>(
    () => QueuedNetworkClient(
      delegate: getIt<DioNetworkClient>(),
      monitorService: getIt<NetworkMonitorService>(),
    ),
    dispose: (client) => client.close(),
  );
  getIt.registerLazySingleton<TokenRefreshMutex>(() => TokenRefreshMutex());
  getIt.registerLazySingleton<NetworkStatusBloc>(
    () => NetworkStatusBloc(monitorService: getIt<NetworkMonitorService>()),
    dispose: (bloc) => bloc.close(),
  );

  // --- Spotify Transports ---
  getIt.registerLazySingleton<WebPlayerTransport>(
    () => WebPlayerTransport(
      auth: getIt<AuthSessionProvider>(),
      client: getIt<NetworkClient>(),
      ctx: getIt<RuntimeContext>(),
      refreshMutex: getIt<TokenRefreshMutex>(),
    ),
  );
  getIt.registerLazySingleton<AndroidTransport>(
    () => AndroidTransport(
      auth: getIt<AuthSessionProvider>(),
      client: getIt<NetworkClient>(),
      ctx: getIt<RuntimeContext>(),
      refreshMutex: getIt<TokenRefreshMutex>(),
    ),
  );

  // --- Extended Metadata & Kodiak Infrastructure ---
  getIt.registerLazySingleton<ExtendedMetadataPluginRegistry>(
    () => ExtendedMetadataPluginRegistry(
      createDefaultExtendedMetadataPlugins(),
    ),
  );
  getIt.registerLazySingleton<ExtendedMetadataClient>(
    () => ExtendedMetadataClient(
      transport: getIt<WebPlayerTransport>(),
      ctx: getIt<RuntimeContext>(),
      registry: getIt<ExtendedMetadataPluginRegistry>(),
    ),
  );
  getIt.registerLazySingleton<ExtendedMetadataDataSourceImpl>(
    () => ExtendedMetadataDataSourceImpl(
      client: getIt<ExtendedMetadataClient>(),
    ),
  );
  getIt.registerLazySingleton<KodiakDiskCache>(
    () => KodiakDiskCache(cacheManager: getIt<AppCacheManager>()),
  );
  getIt.registerLazySingleton<DataPool>(
    () => DataPoolImpl(
      dataSource: getIt<ExtendedMetadataDataSourceImpl>(),
      diskCache: getIt<KodiakDiskCache>(),
      networkMonitor: getIt<NetworkMonitorService>(),
    ),
  );

  // --- Native Playback Session & Kodiak Binary Extension Bridge ---
  final nativePlaybackSessionBridge = NativePlaybackSessionBridge(
    authSessionProvider: getIt<AuthSessionProvider>(),
    tokenStore: getIt<SpotifyTokenStore>(),
    runtimeContext: getIt<RuntimeContext>(),
    refreshMutex: getIt<TokenRefreshMutex>(),
    dataPool: getIt<DataPool>(),
    userIdProvider: () => cacheManager.currentUserId,
  );
  await nativePlaybackSessionBridge.init();
  getIt.registerSingleton<NativePlaybackSessionBridge>(
    nativePlaybackSessionBridge,
    dispose: (bridge) => bridge.dispose(),
  );

  // --- Audio Quality Policy Settings ---
  final audioQualityRepository = SharedPrefsAudioQualityRepository(
    sessionBridge: nativePlaybackSessionBridge,
    prefsProvider: () async => sharedPreferences,
  );
  await audioQualityRepository.load();
  getIt.registerSingleton<AudioQualityRepository>(
    audioQualityRepository,
    dispose: (repo) => repo.dispose(),
  );

  // --- General Playback Settings ---
  final playbackSettingsRepository = SharedPrefsPlaybackSettingsRepository(
    prefsProvider: () async => sharedPreferences,
  );
  await playbackSettingsRepository.load();
  getIt.registerSingleton<PlaybackSettingsRepository>(
    playbackSettingsRepository,
    dispose: (repo) => repo.dispose(),
  );

  // --- Offline Availability & Download Management Subsystem ---
  final offlineAvailabilityRepository = NativeOfflineAvailabilityRepository(
    sessionBridge: nativePlaybackSessionBridge,
  );
  await offlineAvailabilityRepository.init();
  getIt.registerSingleton<NativeOfflineAvailabilityRepository>(
    offlineAvailabilityRepository,
    dispose: (repo) => repo.dispose(),
  );
  getIt.registerSingleton<OfflineAvailabilityRepository>(
    offlineAvailabilityRepository,
  );
  getIt.registerSingleton<OfflineDownloadManager>(
    offlineAvailabilityRepository,
  );
  getIt.registerSingleton<OfflineAvailabilityCubit>(
    OfflineAvailabilityCubit(repository: offlineAvailabilityRepository),
    dispose: (cubit) => cubit.close(),
  );

  // --- Online Services ---
  getIt.registerLazySingleton<ExtendedMetadataService>(
    () => ExtendedMetadataService(
      dataPool: getIt<DataPool>(),
      metadataClient: getIt<ExtendedMetadataClient>(),
      cacheManager: getIt<AppCacheManager>(),
    ),
  );
  getIt.registerLazySingleton<ColorCache>(
    () => ColorCache(cacheManager: getIt<AppCacheManager>()),
    dispose: (cache) => cache.dispose(),
  );
  getIt.registerLazySingleton<LocalFileImageLoader>(
    () => LocalFileImageLoader(
      store: getIt<LocalTracksStore>(),
      deviceMusic: getIt<DeviceMusicDataSource>(),
    ),
    dispose: (loader) => loader.dispose(),
  );
  getIt.registerLazySingleton<ColorExtractionService>(
    () => ColorExtractionService(
      cache: getIt<ColorCache>(),
      localFileImageLoader: getIt<LocalFileImageLoader>(),
    ),
  );
  getIt.registerLazySingleton<HomeRepository>(
    () => HomeRepositoryImpl(
      client: getIt<AndroidTransport>(),
      ctx: getIt<RuntimeContext>(),
      cacheManager: getIt<AppCacheManager>(),
      dataPool: getIt<DataPool>(),
    ),
  );
  getIt.registerLazySingleton<ScrollSitaClient>(
    () => ScrollSitaClient(
      transport: getIt<AndroidTransport>(),
      runtimeContext: getIt<RuntimeContext>(),
    ),
  );
  getIt.registerLazySingleton<ScrollSitaRepository>(
    () => ScrollSitaRepositoryImpl(
      client: getIt<ScrollSitaClient>(),
      dataPool: getIt<DataPool>(),
    ),
  );
  getIt.registerLazySingleton<ColorLyricsClient>(
    () => ColorLyricsClient(
      transport: getIt<AndroidTransport>(),
      runtimeContext: getIt<RuntimeContext>(),
    ),
  );
  getIt.registerLazySingleton<LyricsRepository>(
    () => ColorLyricsRepositoryImpl(client: getIt<ColorLyricsClient>()),
  );
  getIt.registerLazySingleton<BrowseRepository>(
    () => BrowseRepositoryImpl(
      client: getIt<WebPlayerTransport>(),
      ctx: getIt<RuntimeContext>(),
      cacheManager: getIt<AppCacheManager>(),
    ),
  );
  getIt.registerLazySingleton<PlaylistRemoteSource>(
    () => PlaylistRemoteSource(client: getIt<WebPlayerTransport>()),
  );
  getIt.registerLazySingleton<PlaylistDetailCache>(
    () => PlaylistDetailCache(cacheManager: getIt<AppCacheManager>()),
  );
  getIt.registerLazySingleton<LibraryCache>(
    () => LibraryCache(cacheManager: getIt<AppCacheManager>()),
  );
  // --- User Profile Resolution Subsystem (USER_PROFILE_V2 / USER_PROFILE / identity/v3) ---
  getIt.registerLazySingleton<UserProfileCache>(
    () => UserProfileCache(cacheManager: getIt<AppCacheManager>()),
  );
  getIt.registerLazySingleton<SpotifyUserProfileRemoteSource>(
    () => SpotifyUserProfileRemoteSource(
      transport: getIt<WebPlayerTransport>(),
      ctx: getIt<RuntimeContext>(),
    ),
  );
  getIt.registerLazySingleton<UserProfileResolver>(
    () => UserProfileResolverImpl(
      remoteSource: getIt<SpotifyUserProfileRemoteSource>(),
      cache: getIt<UserProfileCache>(),
      activeUserProvider: () => getIt<ActiveUserProfileHolder>().current,
    ),
  );

  getIt.registerFactoryParam<LibraryRepository, String, void>(
    (userId, _) => LibraryRepositoryImpl(
      librarySource: LibraryRemoteSource(
        webTransport: getIt<WebPlayerTransport>(),
        androidTransport: getIt<AndroidTransport>(),
        ctx: getIt<RuntimeContext>(),
        userId: userId,
      ),
      playlistSource: getIt<PlaylistRemoteSource>(),
      libraryCache: getIt<LibraryCache>(),
      playlistCache: getIt<PlaylistDetailCache>(),
      metadataService: getIt<ExtendedMetadataService>(),
      userId: userId,
      userProfileResolver: getIt<UserProfileResolver>(),
    ),
  );
  getIt.registerLazySingleton<SpotifyProfileFetcher>(
    () => SpotifyProfileFetcher(
      transport: getIt<WebPlayerTransport>(),
      ctx: getIt<RuntimeContext>(),
      tokenStore: getIt<SpotifyTokenStore>(),
      clientTokenProvider: () =>
          getIt<SpotifyClientTokenFetcher>().getClientToken(),
    ),
  );

  // --- Deterministic Session Teardown Orchestrator ---
  getIt.registerLazySingleton<SessionTeardownService>(
    () => SessionTeardownOrchestrator(
      cookieService: getIt<PlatformCookieService>(),
      tokenStore: getIt<SpotifyTokenStore>(),
      accountVault: getIt<AccountVaultRepository>(),
      cacheManager: getIt<AppCacheManager>(),
      runtimeContext: getIt<RuntimeContext>(),
      dataPool: getIt<DataPool>(),
      nativePlaybackSessionBridge: getIt<NativePlaybackSessionBridge>(),
      clearPendingNetworkRequests: () {
        final client = getIt<NetworkClient>();
        if (client is QueuedNetworkClient) {
          client.clearPending();
        }
      },
      stopPlaybackAndClearQueue: () async {
        if (getIt.isRegistered<ContextPlayerControlClient>()) {
          await getIt<ContextPlayerControlClient>().stop(StopCommand.create());
        }
        if (createdNativeAudioEngine case final audioEngine?) {
          audioEngine.setDuckGain(1.0);
        }
        if (createdVideoCoordinator case final videoCoordinator?) {
          await videoCoordinator.resetForSessionTeardown();
        }
        if (createdCanvasController case final canvasController?) {
          await canvasController.stop();
        }
        if (createdBetamaxPlayerPool case final playerPool?) {
          await playerPool.clear();
        }
        if (getIt.isRegistered<PlayerQueueBloc>()) {
          final queueBloc = getIt<PlayerQueueBloc>();
          queueBloc.dispatch(const QueueUpdatedEvent(PlayerQueue.empty));
          queueBloc.dispatch(PlayerStateChangedEvent(PlayerState.empty));
        }
      },
      teardownConnectSession: () async {
        if (getIt.isRegistered<ConnectSessionCoordinator>()) {
          await getIt<ConnectSessionCoordinator>()
              .teardownActiveSession(wipeSortingDatabase: true);
        }
      },
      clearPlaylistMemoryCache: () {
        if (getIt.isRegistered<PlaylistRepository>()) {
          final repo = getIt<PlaylistRepository>();
          if (repo is PlaylistRepositoryImpl) {
            repo.clearMemoryCache();
          }
        }
      },
      clearLyricsCache: () {
        if (getIt.isRegistered<LyricsRepository>()) {
          final repo = getIt<LyricsRepository>();
          if (repo is ColorLyricsRepositoryImpl) {
            repo.clearCache();
          }
        }
      },
      clearUserProfileCache: () {
        if (getIt.isRegistered<UserProfileResolver>()) {
          getIt<UserProfileResolver>().clearMemoryCache();
        }
        if (getIt.isRegistered<ActiveUserProfileHolder>()) {
          getIt<ActiveUserProfileHolder>().clear();
        }
      },
    ),
  );

  getIt.registerFactory<AuthBloc>(
    () => AuthBloc(
      tokenStore: getIt<SpotifyTokenStore>(),
      refresher: getIt<SpotifyTokenRefresher>(),
      profileFetcher: getIt<SpotifyProfileFetcher>(),
      cacheManager: getIt<AppCacheManager>(),
      accountVault: getIt<AccountVaultRepository>(),
      teardownService: getIt<SessionTeardownService>(),
      runtimeContext: getIt<RuntimeContext>(),
      activeUserProfileHolder: getIt<ActiveUserProfileHolder>(),
      networkMonitor: getIt<NetworkMonitorService>(),
      initialUser: initialUser,
      initialOtherAccounts: initialOtherAccounts,
      initialSavedAccounts: initialSavedAccounts,
    ),
  );

  // --- Mode Persistence & Transport Sync ---
  final modePersistence = ModePersistence();
  getIt.registerSingleton<ModePersistence>(modePersistence);

  void pushTransportToNative() {
    final monitor = getIt<NetworkMonitorService>();
    final transport = switch (monitor) {
      final NetworkTransportMonitor transportMonitor =>
        transportMonitor.currentTransportKind,
      _ => monitor.currentStatus == NetworkStatus.offline
          ? NativeNetworkTransportKind.offline
          : NativeNetworkTransportKind.unknown,
    };
    nativePlaybackSessionBridge.setNetworkTransport(
      transport: transport,
      offlineModeActive: false,
    );
  }

  final appModeController = AppModeController(
    persistence: modePersistence,
  );
  await appModeController.hydrateFromStorage();
  pushTransportToNative();

  final networkMonitor = getIt<NetworkMonitorService>();
  final StreamSubscription<NativeNetworkTransportKind>? transportSyncSub;
  if (networkMonitor case final NetworkTransportMonitor transportMonitor) {
    transportSyncSub = transportMonitor.transportStream.listen(
      (_) => pushTransportToNative(),
    );
  } else {
    transportSyncSub = null;
  }

  getIt.registerSingleton<AppModeController>(
    appModeController,
    dispose: (ctrl) {
      unawaited(transportSyncSub?.cancel());
      ctrl.dispose();
    },
  );

  // --- Use Cases ---
  getIt.registerLazySingleton<LoadHomeFeed>(
    () => LoadHomeFeed(getIt<HomeRepository>()),
  );
  getIt.registerLazySingleton<LoadBrowse>(
    () => LoadBrowse(getIt<BrowseRepository>()),
  );

  // --- Feature BLoC Factories ---
  getIt.registerFactory<HomeFeedBloc>(
    () => HomeFeedBloc(
      loadHomeFeed: getIt<LoadHomeFeed>(),
      networkMonitor: getIt<NetworkMonitorService>(),
    ),
  );
  getIt.registerFactory<BrowseBloc>(
    () => BrowseBloc(
      loadBrowse: getIt<LoadBrowse>(),
      networkMonitor: getIt<NetworkMonitorService>(),
    ),
  );
  getIt.registerFactoryParam<LibraryBloc, String, void>(
    (userId, _) => LibraryBloc(
      loadLibrary: LoadLibrary(getIt<LibraryRepository>(param1: userId)),
      networkMonitor: getIt<NetworkMonitorService>(),
    ),
  );
  getIt.registerFactory<NowPlayingScrollBloc>(
    () => NowPlayingScrollBloc(
      scrollSitaRepository: getIt<ScrollSitaRepository>(),
      lyricsRepository: getIt<LyricsRepository>(),
    ),
  );

  // --- Native Audio Engine ---
  getIt.registerLazySingleton<MusifyNativeAudioEngine>(
    () {
      final engine = MusifyNativeAudioEngine();
      createdNativeAudioEngine = engine;
      return engine;
    },
    dispose: (engine) {
      if (identical(createdNativeAudioEngine, engine)) {
        createdNativeAudioEngine = null;
      }
      engine.dispose();
    },
  );

  // --- Spotify Esperanto Transport, Connect Gateway & ContextPlayer Factory Component (p.t0m) ---
  getIt.registerLazySingleton<NativeEsperantoTransport>(
    () => NativeEsperantoTransport(getIt<MusifyNativeAudioEngine>()),
    dispose: (t) => t.dispose(),
  );
  getIt.registerLazySingleton<EsperantoTransport>(
    () => getIt<NativeEsperantoTransport>(),
  );
  getIt.registerLazySingleton<ConnectNativeGateway>(
    () => getIt<NativeEsperantoTransport>().createConnectGateway(),
    dispose: (gateway) => gateway.dispose(),
  );
  getIt.registerLazySingleton<ContextPlayerComponent>(
    () => ContextPlayerComponent(getIt<EsperantoTransport>()),
  );
  getIt.registerLazySingleton<ContextPlayerControlClient>(
    () => getIt<ContextPlayerComponent>().controlsClient,
  );
  getIt.registerLazySingleton<ContextPlayerOptionsClient>(
    () => getIt<ContextPlayerComponent>().optionsClient,
  );
  getIt.registerLazySingleton<ContextPlayerStateClient>(
    () => getIt<ContextPlayerComponent>().stateClient,
  );
  getIt.registerLazySingleton<ContextPlayerQueueClient>(
    () => getIt<ContextPlayerComponent>().queueClient,
  );
  getIt.registerLazySingleton<ContextPlayerPlayClient>(
    () => getIt<ContextPlayerComponent>().playClient,
  );

  // --- Spotify Playback & Queue BLoC ---
  getIt.registerLazySingleton<PlayerQueueBloc>(
    () => PlayerQueueBloc(
      queueClient: getIt<ContextPlayerQueueClient>(),
      controlClient: getIt<ContextPlayerControlClient>(),
      optionsClient: getIt<ContextPlayerOptionsClient>(),
      stateClient: getIt<ContextPlayerStateClient>(),
      playClient: getIt<ContextPlayerPlayClient>(),
    ),
    dispose: (bloc) => bloc.close(),
  );

  // --- Spotify Betamax Video Engine, Canvas & Music Videos Subsystems ---
  getIt.registerLazySingleton<BetamaxConfig>(
    () => const BetamaxConfig(),
  );
  getIt.registerLazySingleton<BetamaxPlatformBridge>(
    MethodChannelBetamaxPlatformBridge.new,
  );
  getIt.registerLazySingleton<BetamaxPipBridge>(
    MethodChannelBetamaxPipBridge.new,
  );
  getIt.registerLazySingleton<BetamaxPipStateController>(
    () => BetamaxPipStateController(bridge: getIt<BetamaxPipBridge>()),
    dispose: (controller) => controller.dispose(),
  );
  getIt.registerLazySingleton<BetamaxOrientationBridge>(
    MethodChannelBetamaxOrientationBridge.new,
  );
  getIt.registerLazySingleton<VideoSurfaceManager>(
    VideoSurfaceManager.new,
    dispose: (manager) => manager.dispose(),
  );
  getIt.registerLazySingleton<SpotifyManifestParser>(
    () => SpotifyManifestParser(config: getIt<BetamaxConfig>()),
  );
  getIt.registerLazySingleton<SpotifyManifestClient>(
    () {
      final client = http.Client();
      createdBetamaxHttpClient = client;
      return SpotifyManifestClient(
        httpClient: client,
        authHeaderProvider: () async {
          final bridge = getIt<NativePlaybackSessionBridge>();
          final credentials = await bridge.getLiveAuthCredentials();
          final profileHeaders = await bridge.getLiveClientProfileHeaders();
          return BetamaxAuthCredentials(
            accessToken: credentials.accessToken,
            clientToken: credentials.clientToken,
            additionalHeaders: profileHeaders,
          );
        },
        refreshAuthHeaderProvider: () async {
          final bridge = getIt<NativePlaybackSessionBridge>();
          final credentials = await bridge.refreshLiveAuthCredentials();
          final profileHeaders = await bridge.getLiveClientProfileHeaders();
          return BetamaxAuthCredentials(
            accessToken: credentials.accessToken,
            clientToken: credentials.clientToken,
            additionalHeaders: profileHeaders,
          );
        },
        config: getIt<BetamaxConfig>(),
      );
    },
    dispose: (_) {
      createdBetamaxHttpClient?.close();
      createdBetamaxHttpClient = null;
    },
  );
  getIt.registerLazySingleton<BetamaxPlayerFactory>(
    () => BetamaxPlayerFactory(
      bridge: getIt<BetamaxPlatformBridge>(),
      surfaceManager: getIt<VideoSurfaceManager>(),
      config: getIt<BetamaxConfig>(),
      manifestClient: getIt<SpotifyManifestClient>(),
      manifestParser: getIt<SpotifyManifestParser>(),
    ),
  );
  getIt.registerLazySingleton<BetamaxPlayerPool>(
    () {
      final pool = BetamaxPlayerPool(factory: getIt<BetamaxPlayerFactory>());
      createdBetamaxPlayerPool = pool;
      return pool;
    },
    dispose: (pool) {
      if (identical(createdBetamaxPlayerPool, pool)) {
        createdBetamaxPlayerPool = null;
      }
      return pool.dispose();
    },
  );
  getIt.registerLazySingleton<VideoDisablingController>(
    () => VideoDisablingController(
      surfaceManager: getIt<VideoSurfaceManager>(),
    ),
    dispose: (controller) => controller.dispose(),
  );
  getIt.registerLazySingleton<VideoPlayerCosmosGateway>(
    () {
      final transport = getIt<NativeEsperantoTransport>();
      return FfiVideoPlayerCosmosGateway(
        bindings: transport.ffiBindings,
        cpiHandle: transport.cpiHandle,
      );
    },
    dispose: (gateway) => gateway.dispose(),
  );
  getIt.registerLazySingleton<ContextPlayerVideoCoordinator>(
    () {
      final coordinator = ContextPlayerVideoCoordinator(
        gateway: getIt<VideoPlayerCosmosGateway>(),
        playerFactory: getIt<BetamaxPlayerFactory>(),
        disablingController: getIt<VideoDisablingController>(),
        manifestParser: getIt<SpotifyManifestParser>(),
      );
      createdVideoCoordinator = coordinator;
      return coordinator;
    },
    dispose: (coordinator) {
      if (identical(createdVideoCoordinator, coordinator)) {
        createdVideoCoordinator = null;
      }
      return coordinator.dispose();
    },
  );

  // Canvas subsystem (dedicated muted looping Betamax slot)
  getIt.registerLazySingleton<CanvasPreferenceRepository>(
    () => SharedPrefsCanvasPreferenceRepository(getIt<SharedPreferences>()),
    dispose: (repo) => repo.dispose(),
  );
  getIt.registerLazySingleton<CanvasPlaybackEngineAdapter>(
    () => BetamaxCanvasEngineAdapter.isolated(
      bridge: getIt<BetamaxPlatformBridge>(),
      config: getIt<BetamaxConfig>(),
      manifestClient: getIt<SpotifyManifestClient>(),
      manifestParser: getIt<SpotifyManifestParser>(),
    ),
    dispose: (adapter) => adapter.dispose(),
  );
  getIt.registerLazySingleton<CanvasPlaybackController>(
    () {
      final controller = CanvasPlaybackController(
        engineAdapter: getIt<CanvasPlaybackEngineAdapter>(),
        preferenceRepository: getIt<CanvasPreferenceRepository>(),
      );
      createdCanvasController = controller;
      return controller;
    },
    dispose: (controller) {
      if (identical(createdCanvasController, controller)) {
        createdCanvasController = null;
      }
      controller.dispose();
    },
  );

  // Music Videos audio <-> video switch subsystem
  getIt.registerLazySingleton<VideoFirstStateRepository>(
    () => SharedPrefsVideoFirstStateRepository(getIt<SharedPreferences>()),
    dispose: (repo) => repo.dispose(),
  );
  getIt.registerLazySingleton<VideoSwitchController>(
    () => VideoSwitchController(
      controlClient: getIt<ContextPlayerControlClient>(),
      stateRepository: getIt<VideoFirstStateRepository>(),
    ),
    dispose: (controller) => controller.dispose(),
  );

  // --- Spotify Connect Subsystem (1:1 ConnectSubsystem / Mobius Loop) ---
  setupConnectInjection(getIt);

  // --- Spotify Playlist Esperanto Clients & Repository ---
  getIt.registerLazySingleton<PlaylistDataClient>(
    () => PlaylistDataClient(getIt<EsperantoTransport>()),
  );
  getIt.registerLazySingleton<PlaylistModificationClient>(
    () => PlaylistModificationClient(getIt<EsperantoTransport>()),
  );
  getIt.registerLazySingleton<PlaylistPlayClient>(
    () => PlaylistPlayClient(getIt<EsperantoTransport>()),
  );
  getIt.registerLazySingleton<PlaylistKodiakDecorator>(
    () => PlaylistKodiakDecorator(
      metadataService: getIt<ExtendedMetadataService>(),
      offlineRepository: getIt<OfflineAvailabilityRepository>(),
      onPrefetchTrackHeads: (List<String> uris) {
        if (!appModeController.isOnlineMode) return;
        for (final uri in uris.take(10)) {
          nativePlaybackSessionBridge.prefetchTrackHead(uri);
        }
      },
    ),
  );
  getIt.registerLazySingleton<PlaylistRepository>(
    () => PlaylistRepositoryImpl(
      dataClient: getIt<PlaylistDataClient>(),
      modificationClient: getIt<PlaylistModificationClient>(),
      playClient: getIt<PlaylistPlayClient>(),
      contextPlayerPlayClient: getIt<ContextPlayerPlayClient>(),
      remoteSource: getIt.isRegistered<PlaylistRemoteSource>()
          ? getIt<PlaylistRemoteSource>()
          : null,
      cache: getIt.isRegistered<PlaylistDetailCache>()
          ? getIt<PlaylistDetailCache>()
          : null,
      libraryCache: getIt.isRegistered<LibraryCache>()
          ? getIt<LibraryCache>()
          : null,
      kodiakDecorator: getIt<PlaylistKodiakDecorator>(),
      userProfileResolver: getIt<UserProfileResolver>(),
      offlineRepository: getIt<OfflineAvailabilityRepository>(),
      offlineDownloadManager: getIt<OfflineDownloadManager>(),
      currentUsernameProvider: () =>
          switch (getIt<AppCacheManager>().currentUserId) {
        final String userId => userId,
        null => '',
      },
    ),
  );

  // --- UBI & Telemetry Subsystem ---
  final pageInstanceIdHolder = PageInstanceIdHolder();
  getIt.registerSingleton<PageInstanceIdHolder>(pageInstanceIdHolder);
  getIt.registerLazySingleton<PageInstanceIdProvider>(
    () => getIt<PageInstanceIdHolder>(),
  );
  getIt.registerLazySingleton<UbiEventMetadataFactory>(
    () => UbiEventMetadataFactory(getIt<PageInstanceIdProvider>()),
  );
  getIt.registerLazySingleton<UbiLogger>(
    () => UbiLoggerImpl(
      metadataFactory: getIt<UbiEventMetadataFactory>(),
      pageInstanceIdProvider: getIt<PageInstanceIdProvider>(),
    ),
  );
  getIt.registerLazySingleton<PlayerLoggingParamsFactory>(
    () => PlayerLoggingParamsFactory(getIt<PageInstanceIdProvider>()),
  );
  getIt.registerLazySingleton<PlaylistPlayCoordinator>(
    () => PlaylistPlayCoordinator(getIt<PageInstanceIdProvider>()),
  );
  getIt.registerLazySingleton<SpotifyNavigator>(
    () => SpotifyNavigatorImpl(
      ubiLogger: getIt<UbiLogger>(),
      pageInstanceIdHolder: getIt<PageInstanceIdHolder>(),
    ),
  );

  // Warm persistent color extraction cache on startup for instant first-frame hits.
  await getIt<ColorExtractionService>().init();

  // --- Secure Vault Subsystem (Phase 4 / Milestone 5) ---
  setupVaultInjection(getIt);

  // --- Android OS MediaSession, MediaPlaybackService & AudioFocus Bridge ---
  getIt.registerLazySingleton<AndroidMediaSessionBridge>(
    () => AndroidMediaSessionBridge(
      queueController: getIt<PlayerQueueBloc>(),
      controlClient: getIt<ContextPlayerControlClient>(),
      connectController: getIt.isRegistered<ConnectMobiusController>()
          ? getIt<ConnectMobiusController>()
          : null,
      privacyProxy: getIt.isRegistered<PlaybackPrivacyProxy>()
          ? getIt<PlaybackPrivacyProxy>()
          : null,
      outputStatusPolicy: getIt.isRegistered<ConnectOutputStatusPolicy>()
          ? getIt<ConnectOutputStatusPolicy>()
          : ConnectOutputStatusPolicy.instance,
      onDuckVolumeChanged: (double gain, bool _) {
        if (createdNativeAudioEngine case final engine?) {
          engine.setDuckGain(gain);
        } else if (getIt.isRegistered<MusifyNativeAudioEngine>()) {
          getIt<MusifyNativeAudioEngine>().setDuckGain(gain);
        }
        if (createdVideoCoordinator case final videoCoordinator?) {
          for (final slot in <BetamaxPlayer?>[
            videoCoordinator.mainPlayer,
            videoCoordinator.adPlayer,
          ]) {
            if (slot != null) {
              unawaited(slot.setVolume(gain).catchError((Object _) {}));
            }
          }
        }
      },
    ),
    dispose: (bridge) => bridge.dispose(),
  );

  // Subscribe native C++ CosmosTrackPlayer video command bridge on Android so
  // `sp://videoplayer/v1/commands` receives the initial SUBSCRIBED handshake
  // before the first video track starts, and start OS MediaSession/AudioFocus sync.
  // Guarded to Android so host widget tests without `libmusify_audio.so` never fail.
  if (Platform.isAndroid) {
    await getIt<ContextPlayerVideoCoordinator>().start();
    getIt<AndroidMediaSessionBridge>().start();
  }
}
