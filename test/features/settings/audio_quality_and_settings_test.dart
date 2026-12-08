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
import 'package:musify_mu/features/settings/application/settings_cubit.dart';
import 'package:musify_mu/features/settings/data/repositories/shared_prefs_audio_quality_repository.dart';
import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';
import 'package:musify_mu/features/settings/presentation/screens/settings_screen.dart';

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('AudioQualitySettings & Repository', () {
    test('persists and restores Wi-Fi, Cellular, download quality, cellular download, auto-adjust, and bg caching flags and mirrors offline policy', () async {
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

  group('SettingsScreen Mode Banner, Download Policy & Storage Split', () {
    testWidgets('shows Online Mode Settings banner, download controls, and gates Very high on free account',
        (tester) async {
      final repo = SharedPrefsAudioQualityRepository();
      final modeCtrl = AppModeController(
        persistence: _InMemoryModePersistence(initialMode: true),
        initialOnlineMode: true,
      );
      final cubit = SettingsCubit(
        qualityRepository: repo,
        modeController: modeCtrl,
        fallbackCatalogue: 'free',
      );
      addTearDown(() async {
        await cubit.close();
        modeCtrl.dispose();
        await repo.dispose();
      });
      await cubit.init();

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
        find.byKey(const ValueKey<String>('settings_mode_banner_online')),
        findsOneWidget,
      );
      expect(find.text('Online Mode Settings'), findsOneWidget);
      expect(find.text('Requires Premium'), findsAtLeastNWidgets(1));

      // Tapping locked Very high on free account does not select it.
      await tester.tap(
        find.byKey(const ValueKey<String>('Wi-Fi streaming_veryHigh')),
      );
      await tester.pump();
      expect(repo.current.wifiQuality, StreamQualityTier.auto);

      // Selecting High works normally and persists.
      await tester.tap(
        find.byKey(const ValueKey<String>('Wi-Fi streaming_high')),
      );
      await tester.pumpAndSettle();
      expect(repo.current.wifiQuality, StreamQualityTier.high);

      // Scroll Cellular Very high into view and verify it is also gated.
      final cellVeryHigh = find.byKey(
        const ValueKey<String>('Cellular streaming_veryHigh'),
      );
      await tester.scrollUntilVisible(cellVeryHigh, 200);
      await tester.ensureVisible(cellVeryHigh);
      await tester.pumpAndSettle();
      expect(find.text('Requires Premium'), findsAtLeastNWidgets(1));
      await tester.tap(cellVeryHigh);
      await tester.pump();
      expect(repo.current.cellularQuality, StreamQualityTier.auto);

      // Download quality & Download over cellular controls are visible in Online mode.
      final dlVeryHigh = find.byKey(
        const ValueKey<String>('Download audio quality_veryHigh'),
      );
      await tester.scrollUntilVisible(dlVeryHigh, 200);
      await tester.ensureVisible(dlVeryHigh);
      await tester.pumpAndSettle();
      await tester.tap(dlVeryHigh);
      await tester.pump();
      expect(repo.current.downloadQuality, StreamQualityTier.high);

      final dlNormal = find.byKey(
        const ValueKey<String>('Download audio quality_normal'),
      );
      await tester.scrollUntilVisible(dlNormal, -100);
      await tester.ensureVisible(dlNormal);
      await tester.pumpAndSettle();
      await tester.tap(dlNormal);
      await tester.pumpAndSettle();
      expect(repo.current.downloadQuality, StreamQualityTier.normal);

      final dlCellularSwitch = find.byKey(
        const ValueKey<String>('download_over_cellular_switch'),
      );
      await tester.scrollUntilVisible(dlCellularSwitch, 200);
      await tester.ensureVisible(dlCellularSwitch);
      await tester.pumpAndSettle();
      await tester.tap(dlCellularSwitch);
      await tester.pumpAndSettle();
      expect(repo.current.downloadOverCellular, isTrue);
    });

    testWidgets('shows Offline Mode Settings banner and allows Very high + bulk redownload + split storage controls when online+premium',
        (tester) async {
      final repo = SharedPrefsAudioQualityRepository();
      final modeCtrl = AppModeController(
        persistence: _InMemoryModePersistence(initialMode: false),
        initialOnlineMode: false,
      );
      final offlineMgr = _FakeOfflineManager();
      final cubit = SettingsCubit(
        qualityRepository: repo,
        modeController: modeCtrl,
        offlineRepository: offlineMgr,
        downloadManager: offlineMgr,
        fallbackCatalogue: 'premium',
      );
      addTearDown(() async {
        await cubit.close();
        modeCtrl.dispose();
        await repo.dispose();
        await offlineMgr.dispose();
      });
      await cubit.init();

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
        find.byKey(const ValueKey<String>('settings_mode_banner_offline')),
        findsOneWidget,
      );
      expect(find.text('Offline Mode Settings'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('wifi_quality_group')),
        findsNothing,
      );

      // Verify split storage readout in Offline Mode too
      expect(find.text('Downloaded music'), findsOneWidget);
      expect(find.text('10.0 MB'), findsOneWidget);
      expect(find.text('Cached audio (volatile)'), findsOneWidget);
      expect(find.text('2.0 MB'), findsOneWidget);

      // Clear cached audio deletes volatile cache ONLY while preserving 10.0 MB downloads.
      final clearBtn = find.byKey(
        const ValueKey<String>('settings_clear_cache_button'),
      );
      await tester.scrollUntilVisible(clearBtn, 200);
      await tester.ensureVisible(clearBtn);
      await tester.pumpAndSettle();
      await tester.tap(clearBtn);
      await tester.pumpAndSettle();
      expect(offlineMgr.clearVolatileCalls, equals(1));
      expect(find.text('0.0 MB'), findsOneWidget);
      expect(find.text('10.0 MB'), findsOneWidget);

      // Switch to Online Mode dynamically updates SettingsScreen banner & quality options.
      await modeCtrl.setOnlineMode(true);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('Online Mode Settings'), -200);
      expect(find.text('Online Mode Settings'), findsOneWidget);
      expect(find.text('Requires Premium'), findsNothing);

      // Increasing Download audio quality while downloads exist runs preflight & dialog.
      final dlVeryHigh = find.byKey(
        const ValueKey<String>('Download audio quality_veryHigh'),
      );
      await tester.scrollUntilVisible(dlVeryHigh, 200);
      await tester.ensureVisible(dlVeryHigh);
      await tester.pumpAndSettle();
      await tester.tap(dlVeryHigh);
      await tester.pumpAndSettle();
      expect(repo.current.downloadQuality, StreamQualityTier.veryHigh);
      expect(offlineMgr.preflightCalls, equals([StreamQualityTier.veryHigh]));
      expect(find.text('Redownload saved music?'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('settings_redownload_confirm_button')),
      );
      await tester.pumpAndSettle();
      expect(offlineMgr.bulkStartCalls, equals([StreamQualityTier.veryHigh]));

      // Remove all downloads prompts confirmation and invokes removeAllDownloads.
      final removeAllBtn = find.byKey(
        const ValueKey<String>('settings_remove_downloads_button'),
      );
      await tester.scrollUntilVisible(removeAllBtn, 200);
      await tester.ensureVisible(removeAllBtn);
      await tester.pumpAndSettle();
      await tester.tap(removeAllBtn);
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
  });
}
