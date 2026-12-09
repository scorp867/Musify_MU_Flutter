import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:musify_mu/app/di/mode_persistence.dart';
import 'package:musify_mu/core/audio/native_playback_session_bridge.dart';
import 'package:musify_mu/core/offline/data/dtos/offline_native_event_dto.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';
import 'package:musify_mu/core/offline/domain/services/offline_download_manager.dart';
import 'package:musify_mu/features/auth/application/auth_bloc.dart';
import 'package:musify_mu/features/auth/application/auth_event.dart';
import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';
import 'package:musify_mu/features/settings/data/repositories/shared_prefs_playback_settings_repository.dart';
import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';
import 'package:musify_mu/features/settings/domain/entities/playback_settings.dart';
import 'package:musify_mu/features/settings/domain/repositories/audio_quality_repository.dart';
import 'package:musify_mu/features/settings/domain/repositories/playback_settings_repository.dart';

sealed class SettingsState extends Equatable {
  const SettingsState();

  @override
  List<Object?> get props => const [];
}

final class SettingsLoading extends SettingsState {
  const SettingsLoading();
}

final class SettingsLoaded extends SettingsState {
  final AudioQualitySettings qualitySettings;
  final PlaybackSettings playbackSettings;
  final bool isOnlineMode;
  final bool isPremiumAccount;
  final String accountCatalogue;
  final AuthState? authState;
  final int volatileCacheBytes;
  final int downloadedBytes;
  final int freeStorageBytes;
  final bool isClearingCache;
  final bool isRemovingAllDownloads;
  final BulkRedownloadPreflight? pendingRedownloadPreflight;
  final StreamQualityTier? pendingRedownloadTier;
  final bool isStartingRedownload;

  const SettingsLoaded({
    required this.qualitySettings,
    this.playbackSettings = const PlaybackSettings.defaults(),
    required this.isOnlineMode,
    required this.isPremiumAccount,
    required this.accountCatalogue,
    this.authState,
    this.volatileCacheBytes = 0,
    this.downloadedBytes = 0,
    this.freeStorageBytes = 0,
    this.isClearingCache = false,
    this.isRemovingAllDownloads = false,
    this.pendingRedownloadPreflight,
    this.pendingRedownloadTier,
    this.isStartingRedownload = false,
  });

  int get nativeCacheBytes => volatileCacheBytes;

  SettingsLoaded copyWith({
    AudioQualitySettings? qualitySettings,
    PlaybackSettings? playbackSettings,
    bool? isOnlineMode,
    bool? isPremiumAccount,
    String? accountCatalogue,
    AuthState? authState,
    int? volatileCacheBytes,
    int? downloadedBytes,
    int? freeStorageBytes,
    bool? isClearingCache,
    bool? isRemovingAllDownloads,
    BulkRedownloadPreflight? pendingRedownloadPreflight,
    StreamQualityTier? pendingRedownloadTier,
    bool clearPendingRedownload = false,
    bool? isStartingRedownload,
  }) {
    return SettingsLoaded(
      qualitySettings: switch (qualitySettings) {
        final value? => value,
        null => this.qualitySettings,
      },
      playbackSettings: switch (playbackSettings) {
        final value? => value,
        null => this.playbackSettings,
      },
      isOnlineMode: switch (isOnlineMode) {
        final value? => value,
        null => this.isOnlineMode,
      },
      isPremiumAccount: switch (isPremiumAccount) {
        final value? => value,
        null => this.isPremiumAccount,
      },
      accountCatalogue: switch (accountCatalogue) {
        final value? => value,
        null => this.accountCatalogue,
      },
      authState: switch (authState) {
        final value? => value,
        null => this.authState,
      },
      volatileCacheBytes: switch (volatileCacheBytes) {
        final value? => value,
        null => this.volatileCacheBytes,
      },
      downloadedBytes: switch (downloadedBytes) {
        final value? => value,
        null => this.downloadedBytes,
      },
      freeStorageBytes: switch (freeStorageBytes) {
        final value? => value,
        null => this.freeStorageBytes,
      },
      isClearingCache: switch (isClearingCache) {
        final value? => value,
        null => this.isClearingCache,
      },
      isRemovingAllDownloads: switch (isRemovingAllDownloads) {
        final value? => value,
        null => this.isRemovingAllDownloads,
      },
      pendingRedownloadPreflight: clearPendingRedownload
          ? null
          : switch (pendingRedownloadPreflight) {
              final value? => value,
              null => this.pendingRedownloadPreflight,
            },
      pendingRedownloadTier: clearPendingRedownload
          ? null
          : switch (pendingRedownloadTier) {
              final value? => value,
              null => this.pendingRedownloadTier,
            },
      isStartingRedownload: switch (isStartingRedownload) {
        final value? => value,
        null => this.isStartingRedownload,
      },
    );
  }

  @override
  List<Object?> get props => [
        qualitySettings,
        playbackSettings,
        isOnlineMode,
        isPremiumAccount,
        accountCatalogue,
        authState,
        volatileCacheBytes,
        downloadedBytes,
        freeStorageBytes,
        isClearingCache,
        isRemovingAllDownloads,
        pendingRedownloadPreflight,
        pendingRedownloadTier,
        isStartingRedownload,
      ];
}

class SettingsCubit extends Cubit<SettingsState> {
  final AudioQualityRepository _qualityRepository;
  final PlaybackSettingsRepository _playbackRepository;
  final bool _ownsPlaybackRepository;
  final AppModeController _modeController;
  final AuthBloc? _authBloc;
  final NativePlaybackSessionBridge? _sessionBridge;
  final OfflineAvailabilityRepository? _offlineRepository;
  final OfflineDownloadManager? _downloadManager;
  final String _fallbackCatalogue;

  StreamSubscription<AudioQualitySettings>? _qualitySub;
  StreamSubscription<PlaybackSettings>? _playbackSub;
  StreamSubscription<AuthState>? _authSub;
  StreamSubscription<NativeStorageStats>? _storageSub;

  SettingsCubit({
    required AudioQualityRepository qualityRepository,
    PlaybackSettingsRepository? playbackSettingsRepository,
    required AppModeController modeController,
    AuthBloc? authBloc,
    NativePlaybackSessionBridge? sessionBridge,
    OfflineAvailabilityRepository? offlineRepository,
    OfflineDownloadManager? downloadManager,
    String fallbackCatalogue = 'free',
  })  : _qualityRepository = qualityRepository,
        _playbackRepository = switch (playbackSettingsRepository) {
          final repo? => repo,
          null => SharedPrefsPlaybackSettingsRepository(),
        },
        _ownsPlaybackRepository = playbackSettingsRepository == null,
        _modeController = modeController,
        _authBloc = authBloc,
        _sessionBridge = sessionBridge,
        _offlineRepository = offlineRepository,
        _downloadManager = downloadManager,
        _fallbackCatalogue = fallbackCatalogue,
        super(const SettingsLoading()) {
    _modeController.addListener(_onModeChanged);
    _qualitySub = _qualityRepository.stream.listen(_onQualityChanged);
    _playbackSub = _playbackRepository.stream.listen(_onPlaybackChanged);
    _authSub = _authBloc?.stream.listen((_) => _onAuthChanged());
    _storageSub = _offlineRepository
        ?.watchStorageStats()
        .listen(_onStorageStatsChanged);
  }

  bool get hasAuthSessionControl => _authBloc != null;

  Future<void> init() async {
    final quality = await _qualityRepository.load();
    final playback = await _playbackRepository.load();
    if (isClosed) return;
    _emitLoaded(quality: quality, playback: playback);
  }

  Future<void> setWifiQuality(StreamQualityTier tier) async {
    final current = state;
    if (current is! SettingsLoaded) return;
    if (tier == StreamQualityTier.veryHigh && !current.isPremiumAccount) {
      return;
    }
    await _qualityRepository.update(
      current.qualitySettings.copyWith(wifiQuality: tier),
    );
  }

  Future<void> setCellularQuality(StreamQualityTier tier) async {
    final current = state;
    if (current is! SettingsLoaded) return;
    if (tier == StreamQualityTier.veryHigh && !current.isPremiumAccount) {
      return;
    }
    await _qualityRepository.update(
      current.qualitySettings.copyWith(cellularQuality: tier),
    );
  }

  Future<void> setDownloadQuality(StreamQualityTier tier) async {
    final current = state;
    if (current is! SettingsLoaded) return;
    if (tier == StreamQualityTier.auto) return;
    if (tier == StreamQualityTier.veryHigh && !current.isPremiumAccount) {
      return;
    }

    final previousTier = current.qualitySettings.downloadQuality;
    await _qualityRepository.update(
      current.qualitySettings.copyWith(downloadQuality: tier),
    );
    if (isClosed) return;

    if (tier.nativeCode > previousTier.nativeCode &&
        current.downloadedBytes > 0) {
      final preflight = await _runRedownloadPreflight(tier);
      if (isClosed || preflight == null || preflight.totalTracks == 0) return;
      final latest = state;
      if (latest is SettingsLoaded) {
        emit(
          latest.copyWith(
            pendingRedownloadPreflight: preflight,
            pendingRedownloadTier: tier,
          ),
        );
      }
    }
  }

  Future<void> setDownloadOverCellular(bool enabled) async {
    final current = state;
    if (current is! SettingsLoaded) return;
    await _qualityRepository.update(
      current.qualitySettings.copyWith(downloadOverCellular: enabled),
    );
  }

  Future<void> setAllowAutoAdjust(bool enabled) async {
    final current = state;
    if (current is! SettingsLoaded) return;
    await _qualityRepository.update(
      current.qualitySettings.copyWith(allowAutoAdjust: enabled),
    );
  }

  Future<void> setBackgroundCompleteActiveTrack(bool enabled) async {
    final current = state;
    if (current is! SettingsLoaded) return;
    await _qualityRepository.update(
      current.qualitySettings.copyWith(backgroundCompleteActiveTrack: enabled),
    );
  }

  Future<void> _updatePlayback(
    PlaybackSettings Function(PlaybackSettings current) transform,
  ) async {
    final current = state;
    if (current is! SettingsLoaded) return;
    final next = transform(current.playbackSettings);
    await _playbackRepository.update(next);
  }

  Future<void> setGaplessPlayback(bool enabled) =>
      _updatePlayback((s) => s.copyWith(gaplessPlayback: enabled));

  Future<void> setCrossfadeSeconds(int seconds) {
    if (seconds < PlaybackSettings.minCrossfadeSeconds ||
        seconds > PlaybackSettings.maxCrossfadeSeconds) {
      throw RangeError.range(
        seconds,
        PlaybackSettings.minCrossfadeSeconds,
        PlaybackSettings.maxCrossfadeSeconds,
        'seconds',
      );
    }
    return _updatePlayback((s) => s.copyWith(crossfadeSeconds: seconds));
  }

  Future<void> setAutomix(bool enabled) =>
      _updatePlayback((s) => s.copyWith(automix: enabled));

  Future<void> setMonoAudio(bool enabled) =>
      _updatePlayback((s) => s.copyWith(monoAudio: enabled));

  Future<void> setVolumeNormalization(bool enabled) =>
      _updatePlayback((s) => s.copyWith(volumeNormalization: enabled));

  Future<void> setNormalizationLevel(VolumeNormalizationLevel level) =>
      _updatePlayback((s) => s.copyWith(normalizationLevel: level));

  Future<void> setAutoplay(bool enabled) =>
      _updatePlayback((s) => s.copyWith(autoplay: enabled));

  Future<void> setDataSaver(bool enabled) =>
      _updatePlayback((s) => s.copyWith(dataSaver: enabled));

  Future<void> setEqualizerEnabled(bool enabled) =>
      _updatePlayback((s) => s.copyWith(equalizerEnabled: enabled));

  Future<void> selectEqualizerPreset(EqualizerPreset preset) {
    return _updatePlayback((s) {
      if (preset == EqualizerPreset.custom) {
        return s.copyWith(equalizerPreset: preset);
      }
      return s.copyWith(
        equalizerPreset: preset,
        equalizerBandsDb: preset.bandsDb,
      );
    });
  }

  Future<void> setEqualizerBand(int bandIndex, double decibels) {
    if (bandIndex < 0 || bandIndex >= PlaybackSettings.equalizerBandCount) {
      throw RangeError.index(
        bandIndex,
        PlaybackSettings.defaultEqualizerBandsDb,
        'bandIndex',
      );
    }
    if (!decibels.isFinite ||
        decibels < PlaybackSettings.minEqualizerDb ||
        decibels > PlaybackSettings.maxEqualizerDb) {
      throw RangeError(
        'decibels ($decibels) must be within '
        '[${PlaybackSettings.minEqualizerDb}, ${PlaybackSettings.maxEqualizerDb}]',
      );
    }
    return _updatePlayback((s) {
      final updatedBands = List<double>.of(
        s.equalizerBandsDb,
        growable: false,
      );
      updatedBands[bandIndex] = decibels;
      return s.copyWith(
        equalizerPreset: EqualizerPreset.custom,
        equalizerBandsDb: updatedBands,
      );
    });
  }

  Future<void> resetEqualizer() => _updatePlayback(
        (s) => s.copyWith(
          equalizerPreset: EqualizerPreset.flat,
          equalizerBandsDb: EqualizerPreset.flat.bandsDb,
        ),
      );

  void switchAccount(String targetUserId) {
    _authBloc?.add(AuthSwitchAccountRequested(targetUserId: targetUserId));
  }

  void addAccount() {
    _authBloc?.add(const AuthAddAccountRequested());
  }

  void logout() {
    _authBloc?.add(const AuthLogoutRequested());
  }

  void connectSpotify() {
    _authBloc?.add(const AuthLoginRequested());
  }

  Future<void> switchAppMode(bool isOnlineMode) async {
    await _modeController.setOnlineMode(isOnlineMode);
  }

  void refreshCacheSize() {
    final current = state;
    if (current is! SettingsLoaded) return;
    final stats = _readStorageStats();
    emit(
      current.copyWith(
        volatileCacheBytes: stats.volatileBytes,
        downloadedBytes: stats.lockedBytes,
        freeStorageBytes: stats.freeBytes,
      ),
    );
  }

  Future<void> clearAudioCache() async {
    final current = state;
    if (current is! SettingsLoaded || current.isClearingCache) return;
    emit(current.copyWith(isClearingCache: true));

    final NativeStorageStats updatedStats;
    if (_downloadManager case final manager?) {
      updatedStats = await manager.clearVolatileAudioCache();
    } else {
      _sessionBridge?.clearUnlockedAudioCache();
      updatedStats = _readStorageStats();
    }

    if (isClosed) return;
    final latest = state;
    if (latest is SettingsLoaded) {
      emit(
        latest.copyWith(
          volatileCacheBytes: updatedStats.volatileBytes,
          downloadedBytes: updatedStats.lockedBytes,
          freeStorageBytes: updatedStats.freeBytes,
          isClearingCache: false,
        ),
      );
    }
  }

  Future<void> removeAllDownloads() async {
    final current = state;
    if (current is! SettingsLoaded || current.isRemovingAllDownloads) return;
    emit(current.copyWith(isRemovingAllDownloads: true));

    if (_downloadManager case final manager?) {
      await manager.removeAllDownloads();
    } else {
      _sessionBridge?.offlineRemoveAll();
    }

    if (isClosed) return;
    final stats = _readStorageStats();
    final latest = state;
    if (latest is SettingsLoaded) {
      emit(
        latest.copyWith(
          volatileCacheBytes: stats.volatileBytes,
          downloadedBytes: stats.lockedBytes,
          freeStorageBytes: stats.freeBytes,
          isRemovingAllDownloads: false,
        ),
      );
    }
  }

  Future<void> confirmBulkRedownload() async {
    if (isClosed) return;
    final current = state;
    if (current is! SettingsLoaded) return;
    final targetTier = current.pendingRedownloadTier;
    if (targetTier == null) return;

    emit(
      current.copyWith(
        clearPendingRedownload: true,
        isStartingRedownload: true,
      ),
    );

    if (_downloadManager case final manager?) {
      await manager.startBulkRedownload(targetTier);
    } else {
      _sessionBridge?.offlineBulkRedownloadStart(targetTier);
    }

    if (isClosed) return;
    final latest = state;
    if (latest is SettingsLoaded) {
      emit(latest.copyWith(isStartingRedownload: false));
    }
  }

  void dismissBulkRedownload() {
    if (isClosed) return;
    final current = state;
    if (current is! SettingsLoaded) return;
    emit(current.copyWith(clearPendingRedownload: true));
  }

  Future<BulkRedownloadPreflight?> _runRedownloadPreflight(
    StreamQualityTier targetTier,
  ) async {
    if (_downloadManager case final manager?) {
      return manager.preflightBulkRedownload(targetTier);
    }
    if (_sessionBridge case final bridge? when bridge.isBridgeActive) {
      final raw = bridge.offlineBulkRedownloadPreflight(targetTier);
      if (raw == null || raw.trim().isEmpty) return null;
      return OfflineNativeEventDto.parsePreflightJson(raw);
    }
    return null;
  }

  (String catalogue, bool isPremium) _resolveEntitlement() {
    final authState = _authBloc?.state;
    String? product;
    if (authState is Authenticated) {
      product = authState.user.product;
    }
    final resolved =
        (product != null && product.isNotEmpty) ? product : _fallbackCatalogue;
    return (resolved, AudioQualitySettings.isPremiumCatalogue(resolved));
  }

  NativeStorageStats _readStorageStats() {
    if (_offlineRepository case final repo?) {
      return repo.currentSnapshot.storageStats;
    }
    if (_sessionBridge case final bridge?) {
      final stats = bridge.getOfflineStorageStats();
      return NativeStorageStats(
        volatileBytes: stats.volatileBytes,
        lockedBytes: stats.lockedBytes,
        freeBytes: stats.freeBytes,
      );
    }
    return NativeStorageStats.empty;
  }

  void _emitLoaded({
    AudioQualitySettings? quality,
    PlaybackSettings? playback,
  }) {
    final (catalogue, isPremium) = _resolveEntitlement();
    final effectiveSettings = switch (quality) {
      final q? => q,
      null => _qualityRepository.current,
    };
    final effectivePlayback = switch (playback) {
      final p? => p,
      null => _playbackRepository.current,
    };
    final stats = _readStorageStats();
    emit(
      SettingsLoaded(
        qualitySettings: effectiveSettings,
        playbackSettings: effectivePlayback,
        isOnlineMode: _modeController.isOnlineMode,
        isPremiumAccount: isPremium,
        accountCatalogue: catalogue,
        authState: _authBloc?.state,
        volatileCacheBytes: stats.volatileBytes,
        downloadedBytes: stats.lockedBytes,
        freeStorageBytes: stats.freeBytes,
      ),
    );
  }

  void _onModeChanged() {
    final current = state;
    if (current is SettingsLoaded) {
      emit(current.copyWith(isOnlineMode: _modeController.isOnlineMode));
    }
  }

  void _onQualityChanged(AudioQualitySettings settings) {
    final current = state;
    if (current is SettingsLoaded) {
      emit(current.copyWith(qualitySettings: settings));
    } else {
      _emitLoaded(quality: settings);
    }
  }

  void _onPlaybackChanged(PlaybackSettings settings) {
    final current = state;
    if (current is SettingsLoaded) {
      emit(current.copyWith(playbackSettings: settings));
    } else {
      _emitLoaded(playback: settings);
    }
  }

  void _onAuthChanged() {
    final current = state;
    if (current is SettingsLoaded) {
      final (catalogue, isPremium) = _resolveEntitlement();
      emit(
        current.copyWith(
          isPremiumAccount: isPremium,
          accountCatalogue: catalogue,
          authState: _authBloc?.state,
        ),
      );
    }
  }

  void _onStorageStatsChanged(NativeStorageStats stats) {
    final current = state;
    if (current is SettingsLoaded) {
      emit(
        current.copyWith(
          volatileCacheBytes: stats.volatileBytes,
          downloadedBytes: stats.lockedBytes,
          freeStorageBytes: stats.freeBytes,
        ),
      );
    }
  }

  @override
  Future<void> close() async {
    _modeController.removeListener(_onModeChanged);
    await _qualitySub?.cancel();
    await _playbackSub?.cancel();
    await _authSub?.cancel();
    await _storageSub?.cancel();
    if (_ownsPlaybackRepository) {
      await _playbackRepository.dispose();
    }
    return super.close();
  }
}
