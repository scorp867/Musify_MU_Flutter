import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:musify_mu/app/di/mode_persistence.dart';
import 'package:musify_mu/core/audio/native_playback_session_bridge.dart';
import 'package:musify_mu/features/auth/application/auth_bloc.dart';
import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';
import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';
import 'package:musify_mu/features/settings/domain/repositories/audio_quality_repository.dart';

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
  final bool isOnlineMode;
  final bool isPremiumAccount;
  final String accountCatalogue;
  final int nativeCacheBytes;
  final bool isClearingCache;

  const SettingsLoaded({
    required this.qualitySettings,
    required this.isOnlineMode,
    required this.isPremiumAccount,
    required this.accountCatalogue,
    required this.nativeCacheBytes,
    this.isClearingCache = false,
  });

  SettingsLoaded copyWith({
    AudioQualitySettings? qualitySettings,
    bool? isOnlineMode,
    bool? isPremiumAccount,
    String? accountCatalogue,
    int? nativeCacheBytes,
    bool? isClearingCache,
  }) {
    return SettingsLoaded(
      qualitySettings: qualitySettings ?? this.qualitySettings,
      isOnlineMode: isOnlineMode ?? this.isOnlineMode,
      isPremiumAccount: isPremiumAccount ?? this.isPremiumAccount,
      accountCatalogue: accountCatalogue ?? this.accountCatalogue,
      nativeCacheBytes: nativeCacheBytes ?? this.nativeCacheBytes,
      isClearingCache: isClearingCache ?? this.isClearingCache,
    );
  }

  @override
  List<Object?> get props => [
        qualitySettings,
        isOnlineMode,
        isPremiumAccount,
        accountCatalogue,
        nativeCacheBytes,
        isClearingCache,
      ];
}

class SettingsCubit extends Cubit<SettingsState> {
  final AudioQualityRepository _qualityRepository;
  final AppModeController _modeController;
  final AuthBloc? _authBloc;
  final NativePlaybackSessionBridge? _sessionBridge;
  final String _fallbackCatalogue;

  StreamSubscription<AudioQualitySettings>? _qualitySub;
  StreamSubscription<AuthState>? _authSub;

  SettingsCubit({
    required AudioQualityRepository qualityRepository,
    required AppModeController modeController,
    AuthBloc? authBloc,
    NativePlaybackSessionBridge? sessionBridge,
    String fallbackCatalogue = 'free',
  })  : _qualityRepository = qualityRepository,
        _modeController = modeController,
        _authBloc = authBloc,
        _sessionBridge = sessionBridge,
        _fallbackCatalogue = fallbackCatalogue,
        super(const SettingsLoading()) {
    _modeController.addListener(_onModeChanged);
    _qualitySub = _qualityRepository.stream.listen(_onQualityChanged);
    _authSub = _authBloc?.stream.listen((_) => _onAuthChanged());
  }

  Future<void> init() async {
    final settings = await _qualityRepository.load();
    if (isClosed) return;
    _emitLoaded(quality: settings);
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

  Future<void> switchAppMode(bool isOnlineMode) async {
    await _modeController.setOnlineMode(isOnlineMode);
  }

  void refreshCacheSize() {
    final current = state;
    if (current is! SettingsLoaded) return;
    emit(current.copyWith(nativeCacheBytes: _readCacheBytes()));
  }

  Future<void> clearAudioCache() async {
    final current = state;
    if (current is! SettingsLoaded || current.isClearingCache) return;
    emit(current.copyWith(isClearingCache: true));
    _sessionBridge?.clearNativeAudioCache();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    if (isClosed) return;
    _emitLoaded(quality: current.qualitySettings);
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

  int _readCacheBytes() {
    return _sessionBridge?.getNativeAudioCacheBytes() ?? 0;
  }

  void _emitLoaded({AudioQualitySettings? quality}) {
    final (catalogue, isPremium) = _resolveEntitlement();
    final effectiveSettings = quality ?? _qualityRepository.current;
    emit(
      SettingsLoaded(
        qualitySettings: effectiveSettings,
        isOnlineMode: _modeController.isOnlineMode,
        isPremiumAccount: isPremium,
        accountCatalogue: catalogue,
        nativeCacheBytes: _readCacheBytes(),
        isClearingCache: false,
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

  void _onAuthChanged() {
    final current = state;
    if (current is SettingsLoaded) {
      final (catalogue, isPremium) = _resolveEntitlement();
      emit(
        current.copyWith(
          isPremiumAccount: isPremium,
          accountCatalogue: catalogue,
        ),
      );
    }
  }

  @override
  Future<void> close() async {
    _modeController.removeListener(_onModeChanged);
    await _qualitySub?.cancel();
    await _authSub?.cancel();
    return super.close();
  }
}
