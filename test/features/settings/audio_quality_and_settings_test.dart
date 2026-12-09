import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:musify_mu/app/di/mode_persistence.dart';
import 'package:musify_mu/core/audio/native_playback_session_bridge.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';
import 'package:musify_mu/core/offline/domain/services/offline_download_manager.dart';
import 'package:musify_mu/features/legal/presentation/screens/privacy_policy_screen.dart';
import 'package:musify_mu/features/legal/presentation/screens/terms_conditions_screen.dart';
import 'package:musify_mu/features/settings/application/settings_cubit.dart';
import 'package:musify_mu/features/settings/data/repositories/shared_prefs_audio_quality_repository.dart';
import 'package:musify_mu/features/settings/data/repositories/shared_prefs_playback_settings_repository.dart';
import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';
import 'package:musify_mu/features/settings/domain/entities/playback_settings.dart';
import 'package:musify_mu/features/settings/presentation/screens/about_settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/screens/account_settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/screens/data_saving_settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/screens/equalizer_settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/screens/media_quality_settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/screens/playback_settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/screens/settings_screen.dart';
import 'package:musify_mu/features/settings/presentation/screens/storage_settings_screen.dart';

class _InMemoryModePersistence implements ModePersistence {
  bool? _value;

  _InMemoryModePersistence({bool? initialMode}) : _value = initialMode;

  @override
  Future<bool?> loadMode() async => _value;

  @override
  Future<void> saveMode(bool isOnline) async {
    _value = isOnline;
  }
}

final class _FakeBridge extends Fake implements NativePlaybackSessionBridge {
  final List<AudioQualitySettings> qualityCalls = <AudioQualitySettings>[];
  final List<(StreamQualityTier tier, bool allowCellular)> offlinePolicyCalls =
      <(StreamQualityTier, bool)>[];

  @override
  void setAudioQualitySettings(AudioQualitySettings settings) {
    qualityCalls.add(settings);
  }

  @override
  void setOfflinePolicy({
    required StreamQualityTier downloadQuality,
    required bool allowCellular,
  }) {
    offlinePolicyCalls.add((downloadQuality, allowCellular));
  }
}

final class _FakeOfflineManager extends Fake
    implements OfflineAvailabilityRepository, OfflineDownloadManager {
  final StreamController<NativeStorageStats> _storageController =
      StreamController<NativeStorageStats>.broadcast();
  NativeStorageStats stats = const NativeStorageStats(
    volatileBytes: 2 * 1024 * 1024,
    lockedBytes: 10 * 1024 * 1024,
    freeBytes: 500 * 1024 * 1024,
  );
  BulkRedownloadPreflight nextPreflight = const BulkRedownloadPreflight(
    hasSufficientStorage: true,
    totalDownloadBytes: 15 * 1024 * 1024,
    totalTracks: 5,
    downloadsInProgress: false,
  );

  int clearVolatileCalls = 0;
  int removeAllCalls = 0;
  final List<StreamQualityTier> preflightCalls = <StreamQualityTier>[];
  final List<StreamQualityTier> bulkStartCalls = <StreamQualityTier>[];

  _FakeOfflineManager();

  @override
  OfflineAvailabilitySnapshot get currentSnapshot =>
      OfflineAvailabilitySnapshot(
        activeUserId: 'alice',
        contexts: UnmodifiableMapView<String, OfflineContextState>(const {}),
        items: UnmodifiableMapView<String, OfflineItemState>(const {}),
        playabilities: UnmodifiableMapView<String, OfflinePlayability>(const {}),
        totalProgress: OfflineTotalProgress.idle,
        storageStats: stats,
      );

  @override
  Stream<NativeStorageStats> watchStorageStats() => _storageController.stream;

  @override
  Future<NativeStorageStats> clearVolatileAudioCache() async {
    clearVolatileCalls += 1;
    stats = NativeStorageStats(
      volatileBytes: 0,
      lockedBytes: stats.lockedBytes,
      freeBytes: stats.freeBytes,
    );
    _storageController.add(stats);
    return stats;
  }

  @override
  Future<Result<void, OfflineErrorCode>> removeAllDownloads() async {
    removeAllCalls += 1;
    stats = NativeStorageStats(
      volatileBytes: stats.volatileBytes,
      lockedBytes: 0,
      freeBytes: stats.freeBytes,
    );
    _storageController.add(stats);
    return const Result<void, OfflineErrorCode>.success(null);
  }

  @override
  Future<BulkRedownloadPreflight> preflightBulkRedownload(
    StreamQualityTier targetTier,
  ) async {
    preflightCalls.add(targetTier);
    return nextPreflight;
  }

  @override
  Future<Result<void, OfflineErrorCode>> startBulkRedownload(
    StreamQualityTier targetTier,
  ) async {
    bulkStartCalls.add(targetTier);
    return const Result<void, OfflineErrorCode>.success(null);
  }

  @override
  Future<void> dispose() => _storageController.close();
}

Future<SettingsCubit> _createSettingsCubit(
  WidgetTester tester, {
  bool initialOnlineMode = true,
  String fallbackCatalogue = 'free',
  _FakeOfflineManager? offlineMgr,
}) async {
  final qualityRepo = SharedPrefsAudioQualityRepository();
  final playbackRepo = SharedPrefsPlaybackSettingsRepository();
  final modeCtrl = AppModeController(
    persistence: _InMemoryModePersistence(initialMode: initialOnlineMode),
    initialOnlineMode: initialOnlineMode,
  );
  final cubit = SettingsCubit(
    qualityRepository: qualityRepo,
    playbackSettingsRepository: playbackRepo,
    modeController: modeCtrl,
    offlineRepository: offlineMgr,
    downloadManager: offlineMgr,
    fallbackCatalogue: fallbackCatalogue,
  );
  addTearDown(() async {
    await cubit.close();
    modeCtrl.dispose();
    await qualityRepo.dispose();
    await playbackRepo.dispose();
  });
  await cubit.init();
  return cubit;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('AudioQualitySettings & Repository', () {
    test(
        'persists and restores Wi-Fi, Cellular, download quality, cellular download, auto-adjust, and bg caching flags and mirrors offline policy',
        () async {
      final bridge = _FakeBridge();
      final repo = SharedPrefsAudioQualityRepository(sessionBridge: bridge);
      final initial = await repo.load();
      expect(initial.wifiQuality, StreamQualityTier.auto);
      expect(initial.cellularQuality, StreamQualityTier.auto);
      expect(initial.downloadQuality, StreamQualityTier.high);
      expect(initial.downloadOverCellular, isFalse);
      expect(initial.allowAutoAdjust, isTrue);
      expect(initial.backgroundCompleteActiveTrack, isTrue);
      expect(
        bridge.offlinePolicyCalls.single,
        equals((StreamQualityTier.high, false)),
      );

      const updated = AudioQualitySettings(
        wifiQuality: StreamQualityTier.veryHigh,
        cellularQuality: StreamQualityTier.normal,
        downloadQuality: StreamQualityTier.veryHigh,
        downloadOverCellular: true,
        allowAutoAdjust: false,
        backgroundCompleteActiveTrack: false,
      );
      await repo.update(updated);
      expect(
        bridge.offlinePolicyCalls.last,
        equals((StreamQualityTier.veryHigh, true)),
      );

      final repo2 = SharedPrefsAudioQualityRepository();
      final reloaded = await repo2.load();
      expect(reloaded, updated);

      await repo.dispose();
      await repo2.dispose();
    });

    test('identifies Premium vs Free catalogues accurately', () {
      expect(AudioQualitySettings.isPremiumCatalogue('premium'), isTrue);
      expect(AudioQualitySettings.isPremiumCatalogue('premium-student'), isTrue);
      expect(AudioQualitySettings.isPremiumCatalogue('duo'), isTrue);
      expect(AudioQualitySettings.isPremiumCatalogue('family'), isTrue);
      expect(AudioQualitySettings.isPremiumCatalogue('free'), isFalse);
      expect(AudioQualitySettings.isPremiumCatalogue(null), isFalse);
    });
  });

  group('PlaybackSettings & Repository', () {
    test('validates invariants and rejects invalid crossfade or band bounds', () {
      expect(
        () => PlaybackSettings(crossfadeSeconds: 13),
        throwsA(isA<RangeError>()),
      );
      expect(
        () => PlaybackSettings(equalizerBandsDb: const <double>[0.0, 1.0]),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => PlaybackSettings(
          equalizerBandsDb: const <double>[15.0, 0.0, 0.0, 0.0, 0.0],
        ),
        throwsA(isA<RangeError>()),
      );
    });

    test('persists and restores playback, equalizer, and data saver fields',
        () async {
      final repo = SharedPrefsPlaybackSettingsRepository();
      final initial = await repo.load();
      expect(initial, const PlaybackSettings.defaults());

      final updated = PlaybackSettings(
        gaplessPlayback: false,
        crossfadeSeconds: 6,
        automix: false,
        monoAudio: true,
        volumeNormalization: false,
        normalizationLevel: VolumeNormalizationLevel.loud,
        autoplay: false,
        dataSaver: true,
        equalizerEnabled: true,
        equalizerPreset: EqualizerPreset.rock,
        equalizerBandsDb: EqualizerPreset.rock.bandsDb,
      );
      await repo.update(updated);

      final repo2 = SharedPrefsPlaybackSettingsRepository();
      final reloaded = await repo2.load();
      expect(reloaded, updated);

      await repo.dispose();
      await repo2.dispose();
    });

    test('throws FormatException on malformed persisted equalizer bands',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'playback_eq_bands_db': 'not-valid-json',
      });
      final repo = SharedPrefsPlaybackSettingsRepository();
      addTearDown(repo.dispose);
      await expectLater(repo.load(), throwsA(isA<FormatException>()));
    });
  });

  group('SettingsHub Navigation, Bottom Sheet Quality & Sub-Screens', () {
    testWidgets(
        'Hub shows General, Online, and empty Offline sections regardless of active mode',
        (tester) async {
      final cubit = await _createSettingsCubit(
        tester,
        initialOnlineMode: false,
        fallbackCatalogue: 'free',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: BlocProvider<SettingsCubit>.value(
            value: cubit,
            child: const SettingsScreen(),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey<String>('settings_mode_badge_offline')),
        findsOneWidget,
      );
      expect(find.text('GENERAL SETTINGS'), findsOneWidget);
      expect(find.text('ONLINE MODE SETTINGS'), findsOneWidget);
      expect(find.text('OFFLINE MODE SETTINGS'), findsOneWidget);

      expect(
        find.byKey(const ValueKey<String>('settings_hub_playback_row')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('settings_hub_storage_row')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('settings_hub_about_row')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('settings_hub_account_row')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('settings_hub_media_quality_row')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('settings_hub_data_saving_row')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('settings_offline_empty_card')),
        findsOneWidget,
      );
    });

    testWidgets(
        'Media quality opens bottom sheet picker, gates Very high on Free account, and updates Data Saver switches',
        (tester) async {
      final cubit = await _createSettingsCubit(
        tester,
        initialOnlineMode: true,
        fallbackCatalogue: 'free',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: BlocProvider<SettingsCubit>.value(
            value: cubit,
            child: const SettingsScreen(),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(
        find.byKey(const ValueKey<String>('settings_hub_media_quality_row')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(MediaQualitySettingsScreen), findsOneWidget);

      // Open Wi-Fi streaming bottom sheet and verify Very high is locked on Free.
      await tester.tap(
        find.byKey(const ValueKey<String>('settings_wifi_quality_row')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Requires Premium'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('Wi-Fi streaming_veryHigh')),
      );
      await tester.pump();
      expect(
        (cubit.state as SettingsLoaded).qualitySettings.wifiQuality,
        StreamQualityTier.auto,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('Wi-Fi streaming_high')),
      );
      await tester.pumpAndSettle();
      expect(
        (cubit.state as SettingsLoaded).qualitySettings.wifiQuality,
        StreamQualityTier.high,
      );

      // Navigate back to Hub and open Data-saving and offline.
      await tester.tap(
        find.byKey(
          const ValueKey<String>('media_quality_settings_back_button'),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('settings_hub_data_saving_row')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(DataSavingSettingsScreen), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('data_saver_switch')));
      await tester.pumpAndSettle();
      expect(
        (cubit.state as SettingsLoaded).playbackSettings.dataSaver,
        isTrue,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('download_over_cellular_switch')),
      );
      await tester.pumpAndSettle();
      expect(
        (cubit.state as SettingsLoaded).qualitySettings.downloadOverCellular,
        isTrue,
      );
    });

    testWidgets(
        'Storage clears volatile cache without touching downloads, and MediaQuality triggers bulk redownload dialog for Premium',
        (tester) async {
      final offlineMgr = _FakeOfflineManager();
      addTearDown(offlineMgr.dispose);
      final cubit = await _createSettingsCubit(
        tester,
        initialOnlineMode: true,
        fallbackCatalogue: 'premium',
        offlineMgr: offlineMgr,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: BlocProvider<SettingsCubit>.value(
            value: cubit,
            child: const SettingsScreen(),
          ),
        ),
      );
      await tester.pump();

      // Open Storage and cache from Hub.
      await tester.tap(
        find.byKey(const ValueKey<String>('settings_hub_storage_row')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(StorageSettingsScreen), findsOneWidget);
      expect(find.text('10.0 MB'), findsOneWidget);
      expect(find.text('2.0 MB'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('settings_clear_cache_button')),
      );
      await tester.pumpAndSettle();
      expect(offlineMgr.clearVolatileCalls, equals(1));
      expect(find.text('0.0 MB'), findsOneWidget);
      expect(find.text('10.0 MB'), findsOneWidget);

      // Navigate back and verify Premium Download quality triggers bulk redownload dialog.
      await tester.tap(
        find.byKey(const ValueKey<String>('storage_settings_back_button')),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('settings_hub_media_quality_row')),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('settings_download_quality_row')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Requires Premium'), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey<String>('Download audio quality_veryHigh')),
      );
      await tester.pumpAndSettle();
      expect(offlineMgr.preflightCalls, equals([StreamQualityTier.veryHigh]));
      expect(find.text('Redownload saved music?'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('settings_redownload_confirm_button')),
      );
      await tester.pumpAndSettle();
      expect(offlineMgr.bulkStartCalls, equals([StreamQualityTier.veryHigh]));

      // Return to Hub -> Storage and verify Remove all downloads confirmation.
      await tester.tap(
        find.byKey(
          const ValueKey<String>('media_quality_settings_back_button'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('settings_hub_storage_row')),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('settings_remove_downloads_button')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Remove all downloads?'), findsOneWidget);

      await tester.tap(
        find.byKey(
          const ValueKey<String>('settings_remove_downloads_confirm_button'),
        ),
      );
      await tester.pumpAndSettle();
      expect(offlineMgr.removeAllCalls, equals(1));
    });

    testWidgets(
        'Playback, Equalizer, Account, and Legal screens navigate cleanly and persist changes',
        (tester) async {
      final cubit = await _createSettingsCubit(
        tester,
        initialOnlineMode: true,
        fallbackCatalogue: 'premium',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: BlocProvider<SettingsCubit>.value(
            value: cubit,
            child: const SettingsScreen(),
          ),
        ),
      );
      await tester.pump();

      // Playback & Equalizer
      await tester.tap(
        find.byKey(const ValueKey<String>('settings_hub_playback_row')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(PlaybackSettingsScreen), findsOneWidget);

      final monoSwitch = find.byKey(const ValueKey<String>('playback_mono_switch'));
      await tester.scrollUntilVisible(monoSwitch, 150);
      await tester.ensureVisible(monoSwitch);
      await tester.pumpAndSettle();
      await tester.tap(monoSwitch);
      await tester.pumpAndSettle();
      expect(
        (cubit.state as SettingsLoaded).playbackSettings.monoAudio,
        isTrue,
      );

      final normLoud = find.byKey(const ValueKey<String>('norm_level_loud'));
      await tester.scrollUntilVisible(normLoud, 150);
      await tester.ensureVisible(normLoud);
      await tester.pumpAndSettle();
      await tester.tap(normLoud);
      await tester.pumpAndSettle();
      expect(
        (cubit.state as SettingsLoaded).playbackSettings.normalizationLevel,
        VolumeNormalizationLevel.loud,
      );

      final eqRow = find.byKey(const ValueKey<String>('playback_equalizer_row'));
      await tester.scrollUntilVisible(eqRow, -150);
      await tester.ensureVisible(eqRow);
      await tester.pumpAndSettle();
      await tester.tap(eqRow);
      await tester.pumpAndSettle();
      expect(find.byType(EqualizerSettingsScreen), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('equalizer_enabled_switch')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('eq_preset_rock')));
      await tester.pumpAndSettle();
      final eqState = (cubit.state as SettingsLoaded).playbackSettings;
      expect(eqState.equalizerEnabled, isTrue);
      expect(eqState.equalizerPreset, EqualizerPreset.rock);
      expect(eqState.equalizerBandsDb, EqualizerPreset.rock.bandsDb);

      await tester.tap(
        find.byKey(const ValueKey<String>('equalizer_back_button')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('playback_settings_back_button')),
      );
      await tester.pumpAndSettle();

      // About -> Privacy Policy & Terms and Conditions
      await tester.tap(
        find.byKey(const ValueKey<String>('settings_hub_about_row')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AboutSettingsScreen), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('settings_privacy_policy_row')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(PrivacyPolicyScreen), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('privacy_policy_back_button')),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('settings_terms_conditions_row')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(TermsConditionsScreen), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('terms_conditions_back_button')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('about_settings_back_button')),
      );
      await tester.pumpAndSettle();

      // Account screen
      await tester.tap(
        find.byKey(const ValueKey<String>('settings_hub_account_row')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AccountSettingsScreen), findsOneWidget);
      expect(find.text('Premium'), findsOneWidget);
    });
  });
}
